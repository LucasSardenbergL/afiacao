#!/usr/bin/env bash
# Prova PG17 da migration 20261225230000_seg_updated_at_forjavel_na_criacao.sql (aviso do scanner ea4ada55237374db_6718a205).
#   bash db/test-seg-updated-at-forjavel-na-criacao.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5492 bash db/test-seg-updated-at-forjavel-na-criacao.sh
#
# Roteiro: estado de PRODUÇÃO (fixture + a migration 20261225131000, já aplicada lá) → a bateria mostra o furo →
# migration 2x → bateria verde → a mesma bateria sem os gatilhos antigos de updated_at → mutilações que a migration
# recusa → sabotagens, uma camada por vez. Cada rodada compara o CONJUNTO de casos que divergem do esperado com o
# conjunto que DEVIA divergir: o mesmo confere prova o dente (os vermelhos) e o controle (o resto verde).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/upd-forjavel.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5493}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261225230000_seg_updated_at_forjavel_na_criacao.sql"
ANTERIOR="$REPO_ROOT/supabase/migrations/20261225131000_historico_forjavel_cancelamento_e_created_at.sql"
ANTES="$REPO_ROOT/db/fixtures/historico-forjavel-prod-antes.sql"
MD5_PROD=54330e8483cc284998678de072b66ee1   # md5(prosrc) de private.carimba_autoria em prod (psql-ro, 2026-12-25)

U=00000000-0000-0000-0000-0000000000a1   # quem escreve logado
W=00000000-0000-0000-0000-0000000000a2   # quem criou as linhas semeadas

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<SQL
ALTER DATABASE prove SET timezone = 'UTC';
SET timezone = 'UTC';
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('test.uid',  true), '')::uuid \$f\$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('test.role', true), '') \$f\$;
CREATE SCHEMA IF NOT EXISTS private;

-- Colunas, defaults e NOT NULL como em prod (information_schema, psql-ro, 2026-12-25).
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, name text);
CREATE TABLE public.cliente_grupos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), nome text NOT NULL, notas text, ativo boolean NOT NULL DEFAULT true,
  created_by uuid, created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.cliente_grupo_membros (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), grupo_id uuid NOT NULL, documento text NOT NULL,
  relation_type text NOT NULL DEFAULT 'incerto', valid_from date, valid_to date, confirmed_by uuid, confirmed_at timestamptz DEFAULT now(),
  note text, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.pedidos_programados (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), arquivo_path text NOT NULL, status text NOT NULL DEFAULT 'extraindo',
  created_by uuid NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.carteira_coverage (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), covering_user_id uuid NOT NULL, covered_user_id uuid NOT NULL,
  active boolean NOT NULL DEFAULT true, created_by uuid NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.acoes_execucoes (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), acao text NOT NULL, origem text NOT NULL DEFAULT 'manual',
  executado_por uuid, executado_por_nome text, iniciado_em timestamptz NOT NULL DEFAULT now(), status text NOT NULL DEFAULT 'executando');
GRANT ALL ON ALL TABLES IN SCHEMA public TO authenticated;
SQL
P -q -f "$ANTES" >/dev/null
P -q <<SQL
SET timezone = 'UTC';
-- ACL de prod: cancelar = {authenticated, service_role}; carimba_autoria = só o dono.
REVOKE ALL ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION private.carimba_autoria() FROM PUBLIC;
-- Triggers como em prod (pg_get_triggerdef), inclusive os de updated_at, que só rodam no UPDATE.
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cliente_grupos FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cliente_grupo_membros FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.acoes_execucoes FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE UPDATE ON public.carteira_coverage FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS \$f\$ BEGIN NEW.updated_at = now(); RETURN NEW; END; \$f\$;
CREATE FUNCTION public.cliente_grupos_set_updated_at() RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS \$f\$ begin new.updated_at = now(); return new; end; \$f\$;
CREATE TRIGGER trg_cliente_grupos_updated_at BEFORE UPDATE ON public.cliente_grupos FOR EACH ROW EXECUTE FUNCTION public.cliente_grupos_set_updated_at();
CREATE TRIGGER upd_pp BEFORE UPDATE ON public.pedidos_programados FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();

-- Semeadura sem usuário (escrita do servidor): o trigger não carimba nada.
INSERT INTO public.profiles VALUES ('$U', 'Bia'), ('$W', 'Ana');
INSERT INTO public.cliente_grupos (id, nome, created_by, created_at, updated_at) VALUES ('00000000-0000-0000-0000-00000000c001', 'grupo', '$W', '2026-06-01 00:00+00', '2026-06-01 00:00+00');
INSERT INTO public.cliente_grupo_membros (id, grupo_id, documento, confirmed_by, confirmed_at, created_at)
  VALUES ('00000000-0000-0000-0000-00000000c002', '00000000-0000-0000-0000-00000000c001', '111', '$W', '2026-06-01 00:00+00', '2026-06-01 00:00+00');
INSERT INTO public.pedidos_programados (id, arquivo_path, created_by, created_at, updated_at) VALUES ('00000000-0000-0000-0000-00000000c003', 'a.pdf', '$W', '2026-06-01 00:00+00', '2026-06-01 00:00+00');
INSERT INTO public.carteira_coverage (id, covering_user_id, covered_user_id, created_by, created_at)
  VALUES ('00000000-0000-0000-0000-00000000c004', '$W', '$U', '$W', '2026-06-01 00:00+00');
INSERT INTO public.acoes_execucoes (id, acao, executado_por, executado_por_nome, iniciado_em)
  VALUES ('00000000-0000-0000-0000-00000000c005', 'sync', '$W', 'Ana', '2026-06-01 00:00+00');

-- A data é o relógio da transação, o valor semeado, ou o que o cliente mandou?
CREATE FUNCTION public.t_data(d timestamptz) RETURNS text LANGUAGE sql AS \$f\$
  SELECT CASE WHEN d = now() THEN 'agora' WHEN d = '2026-06-01 00:00+00' THEN 'semeada' WHEN d = '2020-01-01 00:00+00' THEN 'FORJADA' ELSE d::text END \$f\$;
SQL

# A migration anterior, REAL, leva a função ao corpo que está em produção. Sem isso a prova partiria de outro predecessor.
P -q --single-transaction -f "$ANTERIOR" >/dev/null
MD5_LOCAL="$(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.carimba_autoria()'::regprocedure")"
[ "$MD5_LOCAL" = "$MD5_PROD" ] || { echo "HARNESS VERMELHO: o ponto de partida (md5 $MD5_LOCAL) nao e o corpo de producao ($MD5_PROD)"; exit 1; }

# caso <nome> <uid|-> <sql que devolve UMA linha de texto>  → acrescenta "nome|resultado" em $SAIDA. Transação desfeita.
# Escrita que o banco recusa vira QUEBROU (sem depender do texto do erro, que muda com o locale).
caso() {
  local nome="$1" uid="$2" sql="$3" out
  [ "$uid" = "-" ] && uid=""
  if out="$(P -qtA 2>/dev/null <<SQL
BEGIN;
SET LOCAL timezone = 'UTC';
SET LOCAL test.uid = '$uid';
SET LOCAL test.role = '$([ -n "$uid" ] && echo authenticated || echo service_role)';
$([ -n "$uid" ] && echo "SET LOCAL ROLE authenticated;")
$sql
ROLLBACK;
SQL
)"; then :; else out="QUEBROU"; fi
  echo "$nome|$(printf '%s' "$out" | tr '\n' ' ')" >> "$SAIDA"
}

G=00000000-0000-0000-0000-00000000c001; M=00000000-0000-0000-0000-00000000c002
PP=00000000-0000-0000-0000-00000000c003; CV=00000000-0000-0000-0000-00000000c004; AX=00000000-0000-0000-0000-00000000c005
F="'2020-01-01 00:00+00'"

bateria() {
  SAIDA="$1"; : > "$SAIDA"
  # ── updated_at na criação: logado não escolhe ──
  caso grupo_cria_upd_forjada     "$U" "INSERT INTO public.cliente_grupos (nome, updated_at) VALUES ('n', $F) RETURNING public.t_data(updated_at) || ' criada=' || public.t_data(created_at)"
  caso pedprog_cria_upd_forjada   "$U" "INSERT INTO public.pedidos_programados (arquivo_path, created_by, updated_at) VALUES ('b.pdf', '$U', $F) RETURNING public.t_data(updated_at) || ' criada=' || public.t_data(created_at)"
  caso grupo_cria_as_duas         "$U" "INSERT INTO public.cliente_grupos (nome, created_at, updated_at) VALUES ('n', $F, $F) RETURNING public.t_data(updated_at) || ' criada=' || public.t_data(created_at) || ' por=' || (created_by = '$U')"
  # ── updated_at na alteração: logado não escolhe (com os gatilhos antigos isto já era assim) ──
  caso grupo_altera_upd_forjada   "$U" "UPDATE public.cliente_grupos SET updated_at = $F, nome = 'novo' WHERE id = '$G' RETURNING public.t_data(updated_at) || ' nome=' || nome || ' criada=' || public.t_data(created_at)"
  caso pedprog_altera_upd_forjada "$U" "UPDATE public.pedidos_programados SET updated_at = $F, status = 'cancelado' WHERE id = '$PP' RETURNING public.t_data(updated_at) || ' status=' || status || ' criada=' || public.t_data(created_at)"
  # ── controles: escrita comum ──
  caso grupo_cria_comum           "$U" "INSERT INTO public.cliente_grupos (nome) VALUES ('n') RETURNING public.t_data(updated_at) || ' criada=' || public.t_data(created_at)"
  caso grupo_altera_comum         "$U" "UPDATE public.cliente_grupos SET notas = 'x' WHERE id = '$G' RETURNING public.t_data(updated_at) || ' notas=' || notas"
  caso pedprog_altera_comum       "$U" "UPDATE public.pedidos_programados SET status = 'pronto' WHERE id = '$PP' RETURNING public.t_data(updated_at) || ' status=' || status"
  # ── controles: escrita do servidor não é carimbada ──
  caso servidor_cria_grupo        -    "INSERT INTO public.cliente_grupos (nome, updated_at) VALUES ('n', $F) RETURNING public.t_data(updated_at)"
  caso servidor_cria_pedprog      -    "INSERT INTO public.pedidos_programados (arquivo_path, created_by, updated_at) VALUES ('c.pdf', '$W', $F) RETURNING public.t_data(updated_at)"
  caso servidor_altera_grupo      -    "UPDATE public.cliente_grupos SET updated_at = $F WHERE id = '$G' RETURNING public.t_data(updated_at)"
  # ── controles: as tabelas SEM updated_at continuam aceitando escrita logada (a função é late-bound) ──
  caso membro_cria                "$U" "INSERT INTO public.cliente_grupo_membros (grupo_id, documento, created_at) VALUES ('$G', '222', $F) RETURNING public.t_data(created_at) || ' conf=' || (confirmed_by = '$U')"
  caso membro_altera              "$U" "UPDATE public.cliente_grupo_membros SET note = 'obs' WHERE id = '$M' RETURNING public.t_data(created_at) || ' note=' || note"
  caso cobertura_altera           "$U" "UPDATE public.carteira_coverage SET created_at = $F, active = false WHERE id = '$CV' RETURNING public.t_data(created_at) || ' ativo=' || active"
  caso acoes_cria                 "$U" "INSERT INTO public.acoes_execucoes (acao, executado_por) VALUES ('sync', '$U') RETURNING acao || ' nome=' || executado_por_nome"
  caso acoes_altera               "$U" "UPDATE public.acoes_execucoes SET status = 'ok', acao = 'outra' WHERE id = '$AX' RETURNING acao || ' status=' || status"
}

cat > "$RODADA/esperado.txt" <<'EOF'
grupo_cria_upd_forjada|agora criada=agora
pedprog_cria_upd_forjada|agora criada=agora
grupo_cria_as_duas|agora criada=agora por=true
grupo_altera_upd_forjada|agora nome=novo criada=semeada
pedprog_altera_upd_forjada|agora status=cancelado criada=semeada
grupo_cria_comum|agora criada=agora
grupo_altera_comum|agora notas=x
pedprog_altera_comum|agora status=pronto
servidor_cria_grupo|FORJADA
servidor_cria_pedprog|FORJADA
servidor_altera_grupo|agora
membro_cria|agora conf=true
membro_altera|semeada note=obs
cobertura_altera|semeada ativo=false
acoes_cria|sync nome=Bia
acoes_altera|sync status=ok
EOF

PASS=0; FAIL=0
# confere <rótulo> <arquivo> <casos que DEVEM divergir do esperado, separados por espaço (vazio = nenhum)>
confere() {
  local rotulo="$1" arq="$2" devem divergiram
  # shellcheck disable=SC2086  # a divisão em palavras é o que se quer: $3 é a lista de casos separada por espaço
  devem="$(printf '%s\n' $3 | sed '/^$/d' | sort | tr '\n' ' ')"
  [ "$(wc -l < "$arq" | tr -d ' ')" = "$(wc -l < "$RODADA/esperado.txt" | tr -d ' ')" ] || { echo "  ❌ $rotulo — a bateria não rodou inteira"; FAIL=$((FAIL+1)); return; }
  divergiram="$({ diff "$RODADA/esperado.txt" "$arq" || true; } | sed -n 's/^> \([^|]*\)|.*/\1/p' | sort | tr '\n' ' ')"
  if [ "$divergiram" = "$devem" ]; then
    echo "  ✅ $rotulo — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — deviam divergir [${devem:-nenhum}], divergiram [${divergiram:-nenhum}]"
    { diff "$RODADA/esperado.txt" "$arq" || true; } | sed 's/^/      /'
    FAIL=$((FAIL+1))
  fi
}

FURO_CRIA="grupo_cria_upd_forjada pedprog_cria_upd_forjada grupo_cria_as_duas"
ALTERA="grupo_altera_upd_forjada pedprog_altera_upd_forjada grupo_altera_comum pedprog_altera_comum"   # toda alteração logada
# Sem os gatilhos antigos, a escrita do SERVIDOR no UPDATE deixa de ser carimbada (carimba_autoria não toca quem não tem usuário).
SEM_ANTIGOS="servidor_altera_grupo"
antigos() {  # antigos <ENABLE|DISABLE>
  P -q -c "ALTER TABLE public.cliente_grupos $1 TRIGGER trg_cliente_grupos_updated_at; ALTER TABLE public.pedidos_programados $1 TRIGGER upd_pp;" >/dev/null
}

echo "── ANTES: corpo de produção (o furo existe só na criação) ──"
bateria "$RODADA/antes.txt"; confere "corpo de producao" "$RODADA/antes.txt" "$FURO_CRIA"

echo "── migration real, duas vezes (idempotente) ──"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
echo "  md5 novo: $(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.carimba_autoria()'::regprocedure")"

echo "── DEPOIS: tudo como esperado ──"
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

echo "── segunda camada: sem os gatilhos antigos de updated_at, a escrita logada segue presa ──"
antigos DISABLE
bateria "$RODADA/sem-antigos.txt"; confere "sem os gatilhos antigos" "$RODADA/sem-antigos.txt" "$SEM_ANTIGOS"
antigos ENABLE

# recusa <rótulo> <SQL que estraga o estado> <trecho ASCII esperado na recusa> <SQL que desfaz>
recusa() {
  local rotulo="$1" estraga="$2" trecho="$3" desfaz="$4"
  P -q -c "$estraga" >/dev/null
  if P -q --single-transaction -f "$MIG" > "$RODADA/rec.log" 2>&1; then
    echo "  ❌ $rotulo — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$trecho" "$RODADA/rec.log"; then
    echo "  ✅ $rotulo — recusou"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1))
  fi
  P -q -c "$desfaz" >/dev/null
}
restaura() { P -q -f "$ANTES" >/dev/null; P -q --single-transaction -f "$ANTERIOR" >/dev/null; P -q --single-transaction -f "$MIG" >/dev/null; }

echo "── PRE anti-deriva e PÓS (a migration recusa estado errado) ──"
recusa "PRE: carimba com corpo desconhecido" \
  "CREATE OR REPLACE FUNCTION private.carimba_autoria() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS 'BEGIN RETURN NEW; END'" \
  "PRE: carimba_autoria viva nao e a revisada" "SELECT 1"
restaura
recusa "POS: tabela presa sem a coluna" \
  "ALTER TABLE public.pedidos_programados RENAME COLUMN updated_at TO atualizado_em" \
  "POS: public.pedidos_programados sem updated_at" \
  "ALTER TABLE public.pedidos_programados RENAME COLUMN atualizado_em TO updated_at"
recusa "POS: trigger desligado" \
  "ALTER TABLE public.cliente_grupos DISABLE TRIGGER carimba_autoria" \
  "POS: public.cliente_grupos sem o trigger" \
  "ALTER TABLE public.cliente_grupos ENABLE TRIGGER carimba_autoria"
recusa "POS: trigger so no UPDATE (a criacao ficaria de fora)" \
  "DROP TRIGGER carimba_autoria ON public.pedidos_programados; CREATE TRIGGER carimba_autoria BEFORE UPDATE ON public.pedidos_programados FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria()" \
  "POS: public.pedidos_programados sem o trigger" \
  "DROP TRIGGER carimba_autoria ON public.pedidos_programados; CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria()"
recusa "POS: authenticated executa a funcao" \
  "GRANT EXECUTE ON FUNCTION private.carimba_autoria() TO authenticated" \
  "POS: anon/authenticated executam carimba_autoria" \
  "REVOKE EXECUTE ON FUNCTION private.carimba_autoria() FROM authenticated"
restaura

# ── Sabotagens: uma camada por vez, cada uma partindo da migration verdadeira ──
# sabota <rótulo> <expressão sed> <casos que devem ficar vermelhos> [sem-antigos]
sabota() {
  local rotulo="$1" expr="$2" devem="$3" modo="${4:-}" arq="$RODADA/sab.sql"
  # shellcheck disable=SC2016  # o \$function\$ é texto literal do SQL, não variável do shell
  sed -n '/^CREATE OR REPLACE FUNCTION private.carimba_autoria/,/^\$function\$;/p' "$MIG" > "$RODADA/orig.sql"
  [ -s "$RODADA/orig.sql" ] || { echo "  ❌ $rotulo — não achei o corpo na migration"; FAIL=$((FAIL+1)); return; }
  sed "$expr" "$RODADA/orig.sql" > "$arq"
  if cmp -s "$RODADA/orig.sql" "$arq"; then
    echo "  ❌ $rotulo — a sabotagem não alterou o corpo (sed sem efeito)"; FAIL=$((FAIL+1)); return
  fi
  P -q -f "$arq" >/dev/null
  [ "$modo" = sem-antigos ] && antigos DISABLE
  bateria "$RODADA/sab.txt"; confere "$rotulo" "$RODADA/sab.txt" "$devem"
  [ "$modo" = sem-antigos ] && antigos ENABLE
  P -q -f "$RODADA/orig.sql" >/dev/null
}
echo "── SABOTAGENS (cada uma deve deixar vermelhos só os casos dela) ──"
sabota "S1 sem a linha que prende (o furo original)" \
  "s/NEW.updated_at := now();/NULL;/" "$FURO_CRIA"
sabota "S2 pedidos_programados fora da lista" \
  "s/IN ('cliente_grupos', 'pedidos_programados') THEN/IN ('cliente_grupos') THEN/" "pedprog_cria_upd_forjada"
sabota "S3 cliente_grupos fora da lista" \
  "s/IN ('cliente_grupos', 'pedidos_programados') THEN/IN ('pedidos_programados') THEN/" "grupo_cria_upd_forjada grupo_cria_as_duas"
sabota "S4 lista inclui tabela sem a coluna (escrita logada quebra)" \
  "s/IN ('cliente_grupos', 'pedidos_programados') THEN/IN ('cliente_grupos', 'pedidos_programados', 'cliente_grupo_membros') THEN/" "membro_cria membro_altera"
sabota "S5 prende tambem a escrita do servidor" \
  "s/IF v_uid IS NULL THEN RETURN NEW; END IF;/IF v_uid IS NULL AND TG_TABLE_NAME <> 'cliente_grupos' THEN RETURN NEW; END IF;/" "servidor_cria_grupo"
sabota "S6 so prende na criacao, com os gatilhos antigos ligados (camada redundante: nada muda)" \
  "s/NEW.updated_at := now();/IF TG_OP = 'INSERT' THEN NEW.updated_at := now(); END IF;/" ""
sabota "S7 so prende na criacao, sem os gatilhos antigos" \
  "s/NEW.updated_at := now();/IF TG_OP = 'INSERT' THEN NEW.updated_at := now(); END IF;/" "$ALTERA $SEM_ANTIGOS" sem-antigos
sabota "S8 so prende na alteracao" \
  "s/NEW.updated_at := now();/IF TG_OP = 'UPDATE' THEN NEW.updated_at := now(); END IF;/" "$FURO_CRIA"

echo "── restaura a migration verdadeira e reconfere ──"
restaura
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
