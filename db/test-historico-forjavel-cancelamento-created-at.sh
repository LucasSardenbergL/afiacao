#!/usr/bin/env bash
# Prova PG17 da migration 20261225131000_historico_forjavel_cancelamento_e_created_at.sql
# (avisos do scanner f579f2dc3481a0ca, ea4ada55237374db_20656882 e ea4ada55237374db_6718a205).
#   bash db/test-historico-forjavel-cancelamento-created-at.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5494 bash db/test-historico-forjavel-cancelamento-created-at.sh
#
# Roteiro: corpos de PRODUÇÃO (fixture) → a bateria mostra os furos → migration 2x → bateria toda verde →
# sabotagens, uma camada por vez. Cada rodada compara o CONJUNTO de casos que divergem do esperado com o
# conjunto que DEVIA divergir: o mesmo confere prova o dente (os vermelhos) e o controle (o resto verde).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/hist-forjavel.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5495}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="$REPO_ROOT/supabase/migrations/20261225131000_historico_forjavel_cancelamento_e_created_at.sql"
ANTES="$REPO_ROOT/db/fixtures/historico-forjavel-prod-antes.sql"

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
CREATE TABLE public.pedido_compra_sugerido (id bigint PRIMARY KEY, status text NOT NULL, cancelado_por text, cancelado_em timestamptz,
  justificativa_cancelamento text, status_envio_portal text, portal_proximo_retry_em timestamptz, atualizado_em timestamptz,
  horario_disparo_real timestamptz, omie_pedido_compra_id text);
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
-- ACL de prod: cancelar = {authenticated, service_role}; carimba_autoria = só o dono. Triggers como em prod (pg_get_triggerdef).
REVOKE ALL ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION private.carimba_autoria() FROM PUBLIC;
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cliente_grupos FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cliente_grupo_membros FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.acoes_execucoes FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE UPDATE ON public.carteira_coverage FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();

-- Semeadura sem usuário (escrita do servidor): o trigger não carimba nada.
INSERT INTO public.profiles VALUES ('$U', 'Bia'), ('$W', 'Ana');
INSERT INTO public.pedido_compra_sugerido (id, status, cancelado_por, cancelado_em, justificativa_cancelamento, status_envio_portal, atualizado_em, horario_disparo_real) VALUES
  (1, 'pendente_aprovacao', NULL, NULL, NULL, NULL, '2026-01-01 10:00+00', NULL),
  (2, 'cancelado_humano', 'ana', '2026-01-02 10:00+00', 'motivo da ana', 'nao_aplicavel', '2026-01-02 10:00+00', NULL),
  (3, 'disparado', NULL, NULL, NULL, NULL, '2026-01-01 10:00+00', '2026-01-03 10:00+00'),
  (4, 'aprovado_aguardando_disparo', NULL, NULL, NULL, 'enviando_portal', '2026-01-01 10:00+00', NULL),
  (5, 'cancelado', NULL, NULL, NULL, NULL, '2026-01-01 10:00+00', NULL),
  (6, 'cancelado_humano', NULL, NULL, NULL, 'erro_retentavel', '2026-01-01 10:00+00', NULL),
  (7, 'aprovado_aguardando_disparo', NULL, NULL, NULL, 'erro_retentavel', '2026-01-01 10:00+00', NULL);
INSERT INTO public.cliente_grupos (id, nome, created_by, created_at) VALUES ('00000000-0000-0000-0000-00000000c001', 'grupo', '$W', '2026-06-01 00:00+00');
INSERT INTO public.cliente_grupo_membros (id, grupo_id, documento, confirmed_by, confirmed_at, created_at)
  VALUES ('00000000-0000-0000-0000-00000000c002', '00000000-0000-0000-0000-00000000c001', '111', '$W', '2026-06-01 00:00+00', '2026-06-01 00:00+00');
INSERT INTO public.pedidos_programados (id, arquivo_path, created_by, created_at) VALUES ('00000000-0000-0000-0000-00000000c003', 'a.pdf', '$W', '2026-06-01 00:00+00');
INSERT INTO public.carteira_coverage (id, covering_user_id, covered_user_id, created_by, created_at)
  VALUES ('00000000-0000-0000-0000-00000000c004', '$W', '$U', '$W', '2026-06-01 00:00+00');
INSERT INTO public.acoes_execucoes (id, acao, executado_por, executado_por_nome, iniciado_em)
  VALUES ('00000000-0000-0000-0000-00000000c005', 'sync', '$W', 'Ana', '2026-06-01 00:00+00');

-- Como ficou o pedido: quem cancelou, quando (em relação ao relógio da transação), por quê e se a linha foi tocada.
CREATE FUNCTION public.t_pedido(p_id bigint) RETURNS text LANGUAGE sql AS \$f\$
  SELECT format('%s por=%s em=%s motivo=%s portal=%s tocado=%s', status, COALESCE(cancelado_por, '-'),
    CASE WHEN cancelado_em IS NULL THEN '-' WHEN cancelado_em = now() THEN 'agora' ELSE to_char(cancelado_em, 'YYYY-MM-DD') END,
    COALESCE(justificativa_cancelamento, '-'), COALESCE(status_envio_portal, '-'),
    CASE WHEN atualizado_em = now() THEN 'sim' ELSE 'nao' END)
  FROM public.pedido_compra_sugerido WHERE id = p_id \$f\$;
-- Resposta da RPC resumida: 'ok' ou os 48 primeiros caracteres do erro (o relógio da transação vira <agora>).
CREATE FUNCTION public.t_resp(r jsonb) RETURNS text LANGUAGE sql AS \$f\$ SELECT COALESCE(r->>'status', 'erro: ' || left(replace(r->>'error', to_char(now() AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI'), '<agora>'), 48)) \$f\$;
-- created_at: é o relógio da transação, o valor semeado, ou o que o cliente mandou?
CREATE FUNCTION public.t_data(d timestamptz) RETURNS text LANGUAGE sql AS \$f\$
  SELECT CASE WHEN d = now() THEN 'agora' WHEN d = '2026-06-01 00:00+00' THEN 'semeada' WHEN d = '2020-01-01 00:00+00' THEN 'FORJADA' ELSE d::text END \$f\$;
SQL

# caso <nome> <uid|-> <sql que devolve UMA linha de texto>  → acrescenta "nome|resultado" em $SAIDA. Transação desfeita.
caso() {
  local nome="$1" uid="$2" sql="$3" out
  [ "$uid" = "-" ] && uid=""
  out="$(P -qtA <<SQL
BEGIN;
SET LOCAL timezone = 'UTC';
SET LOCAL test.uid = '$uid';
SET LOCAL test.role = '$([ -n "$uid" ] && echo authenticated || echo service_role)';
$([ -n "$uid" ] && echo "SET LOCAL ROLE authenticated;")
$sql
ROLLBACK;
SQL
)"
  echo "$nome|$(printf '%s' "$out" | tr '\n' ' ')" >> "$SAIDA"
}

G=00000000-0000-0000-0000-00000000c001; M=00000000-0000-0000-0000-00000000c002
PP=00000000-0000-0000-0000-00000000c003; CV=00000000-0000-0000-0000-00000000c004; AX=00000000-0000-0000-0000-00000000c005
C="public.cancelar_pedido_sugerido"

bateria() {
  SAIDA="$1"; : > "$SAIDA"
  # ── cancelamento: o segundo não reescreve o primeiro ──
  caso canc_de_novo_nao_reescreve   "$U" "SELECT public.t_resp($C(2, 'bia', 'motivo da bia')) || ' => ' || public.t_pedido(2)"
  caso canc_duas_vezes_seguidas     "$U" "SELECT public.t_resp($C(1, 'ana', 'primeiro')) || ' / ' || public.t_resp($C(1, 'bia', 'segundo')) || ' => ' || public.t_pedido(1)"
  caso canc_de_novo_sem_autor       "$U" "SELECT public.t_resp($C(6, 'bia', 'x')) || ' => ' || public.t_pedido(6)"
  # ── controles: o primeiro cancelamento e os vetos antigos seguem iguais ──
  caso canc_primeiro_funciona       "$U" "SELECT public.t_resp($C(1, 'bia', 'motivo da bia')) || ' => ' || public.t_pedido(1)"
  caso canc_aprovado_com_erro       "$U" "SELECT public.t_resp($C(7, 'bia', 'm')) || ' => ' || public.t_pedido(7)"
  caso canc_do_cancelado_automatico "$U" "SELECT public.t_resp($C(5, 'bia', 'm')) || ' => ' || public.t_pedido(5)"
  caso canc_disparado_recusa        "$U" "SELECT public.t_resp($C(3, 'bia', 'm')) || ' => ' || public.t_pedido(3)"
  caso canc_envio_em_curso_recusa   "$U" "SELECT public.t_resp($C(4, 'bia', 'm')) || ' => ' || public.t_pedido(4)"
  caso canc_inexistente             "$U" "SELECT public.t_resp($C(99, 'bia', 'm'))"
  # ── created_at: logado não escolhe no INSERT nem troca no UPDATE ──
  caso grupo_insert_data_forjada    "$U" "INSERT INTO public.cliente_grupos (nome, created_at) VALUES ('n', '2020-01-01 00:00+00') RETURNING public.t_data(created_at) || ' por=' || (created_by = '$U')"
  caso grupo_update_data_forjada    "$U" "UPDATE public.cliente_grupos SET created_at = '2020-01-01 00:00+00', nome = 'novo' WHERE id = '$G' RETURNING public.t_data(created_at) || ' nome=' || nome || ' por_w=' || (created_by = '$W')"
  caso membro_insert_data_forjada   "$U" "INSERT INTO public.cliente_grupo_membros (grupo_id, documento, created_at) VALUES ('$G', '222', '2020-01-01 00:00+00') RETURNING public.t_data(created_at) || ' conf=' || (confirmed_by = '$U')"
  caso membro_update_data_forjada   "$U" "UPDATE public.cliente_grupo_membros SET created_at = '2020-01-01 00:00+00', note = 'obs' WHERE id = '$M' RETURNING public.t_data(created_at) || ' note=' || note || ' conf_w=' || (confirmed_by = '$W')"
  caso pedprog_insert_data_forjada  "$U" "INSERT INTO public.pedidos_programados (arquivo_path, created_by, created_at) VALUES ('b.pdf', '$W', '2020-01-01 00:00+00') RETURNING public.t_data(created_at) || ' por=' || (created_by = '$U')"
  caso pedprog_update_data_forjada  "$U" "UPDATE public.pedidos_programados SET created_at = '2020-01-01 00:00+00', status = 'cancelado' WHERE id = '$PP' RETURNING public.t_data(created_at) || ' status=' || status"
  caso cobertura_update_data_forjada "$U" "UPDATE public.carteira_coverage SET created_at = '2020-01-01 00:00+00', active = false WHERE id = '$CV' RETURNING public.t_data(created_at) || ' ativo=' || active"
  # ── controles: escrita comum, escrita do servidor e a tabela sem created_at ──
  caso grupo_insert_sem_data        "$U" "INSERT INTO public.cliente_grupos (nome) VALUES ('n') RETURNING public.t_data(created_at)"
  caso grupo_update_comum           "$U" "UPDATE public.cliente_grupos SET notas = 'x' WHERE id = '$G' RETURNING public.t_data(created_at) || ' notas=' || notas"
  caso membro_troca_vinculo         "$U" "UPDATE public.cliente_grupo_membros SET relation_type = 'matriz' WHERE id = '$M' RETURNING public.t_data(created_at) || ' conf=' || (confirmed_by = '$U')"
  caso servidor_insert_com_data     -    "INSERT INTO public.cliente_grupos (nome, created_at) VALUES ('n', '2020-01-01 00:00+00') RETURNING public.t_data(created_at)"
  caso servidor_update_com_data     -    "UPDATE public.cliente_grupos SET created_at = '2020-01-01 00:00+00' WHERE id = '$G' RETURNING public.t_data(created_at)"
  caso servidor_membro_com_data     -    "INSERT INTO public.cliente_grupo_membros (grupo_id, documento, created_at) VALUES ('$G', '333', '2020-01-01 00:00+00') RETURNING public.t_data(created_at)"
  caso acoes_insert_logado          "$U" "INSERT INTO public.acoes_execucoes (acao, executado_por) VALUES ('sync', '$U') RETURNING acao || ' nome=' || executado_por_nome"
  caso acoes_update_logado          "$U" "UPDATE public.acoes_execucoes SET status = 'ok', acao = 'outra' WHERE id = '$AX' RETURNING acao || ' status=' || status"
}

cat > "$RODADA/esperado.txt" <<'EOF'
canc_de_novo_nao_reescreve|erro: pedido já estava cancelado por ana em 02/01/2026 => cancelado_humano por=ana em=2026-01-02 motivo=motivo da ana portal=nao_aplicavel tocado=nao
canc_duas_vezes_seguidas|ok / erro: pedido já estava cancelado por ana em <agora> —  => cancelado_humano por=ana em=agora motivo=primeiro portal=nao_aplicavel tocado=sim
canc_de_novo_sem_autor|erro: pedido já estava cancelado — nada foi alterado => cancelado_humano por=- em=- motivo=- portal=erro_retentavel tocado=nao
canc_primeiro_funciona|ok => cancelado_humano por=bia em=agora motivo=motivo da bia portal=nao_aplicavel tocado=sim
canc_aprovado_com_erro|ok => cancelado_humano por=bia em=agora motivo=m portal=nao_aplicavel tocado=sim
canc_do_cancelado_automatico|ok => cancelado_humano por=bia em=agora motivo=m portal=nao_aplicavel tocado=sim
canc_disparado_recusa|erro: pedido já foi disparado em 2026-01-03 10:00:00+0 => disparado por=- em=- motivo=- portal=- tocado=nao
canc_envio_em_curso_recusa|erro: envio ao portal em enviando_portal — cancelar ag => aprovado_aguardando_disparo por=- em=- motivo=- portal=enviando_portal tocado=nao
canc_inexistente|erro: pedido não encontrado
grupo_insert_data_forjada|agora por=true
grupo_update_data_forjada|semeada nome=novo por_w=true
membro_insert_data_forjada|agora conf=true
membro_update_data_forjada|semeada note=obs conf_w=true
pedprog_insert_data_forjada|agora por=true
pedprog_update_data_forjada|semeada status=cancelado
cobertura_update_data_forjada|semeada ativo=false
grupo_insert_sem_data|agora
grupo_update_comum|semeada notas=x
membro_troca_vinculo|semeada conf=true
servidor_insert_com_data|FORJADA
servidor_update_com_data|FORJADA
servidor_membro_com_data|FORJADA
acoes_insert_logado|sync nome=Bia
acoes_update_logado|sync status=ok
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

FURO_CANC="canc_de_novo_nao_reescreve canc_duas_vezes_seguidas canc_de_novo_sem_autor"
FURO_INS="grupo_insert_data_forjada membro_insert_data_forjada pedprog_insert_data_forjada"
FURO_UPD="grupo_update_data_forjada membro_update_data_forjada pedprog_update_data_forjada cobertura_update_data_forjada"

echo "── ANTES: corpos de produção (os furos existem) ──"
bateria "$RODADA/antes.txt"; confere "corpos de producao" "$RODADA/antes.txt" "$FURO_CANC $FURO_INS $FURO_UPD"

echo "── migration real, duas vezes (idempotente) ──"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
echo "  md5 novos: $(P -qtA -c "SELECT string_agg(proname || '=' || md5(prosrc), ' ' ORDER BY proname) FROM pg_proc WHERE proname IN ('cancelar_pedido_sugerido', 'carimba_autoria')")"

echo "── DEPOIS: tudo como esperado ──"
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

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
restaura() { P -q -f "$ANTES" >/dev/null; P -q --single-transaction -f "$MIG" >/dev/null; }

echo "── PRE anti-deriva e PÓS (a migration recusa estado errado) ──"
recusa "PRE: cancelar com corpo desconhecido" \
  "CREATE OR REPLACE FUNCTION public.cancelar_pedido_sugerido(p_pedido_id bigint, p_usuario text, p_justificativa text) RETURNS jsonb LANGUAGE sql AS 'SELECT NULL::jsonb'" \
  "PRE: cancelar_pedido_sugerido viva nao e a revisada" "SELECT 1"
restaura
recusa "PRE: carimba com corpo desconhecido" \
  "CREATE OR REPLACE FUNCTION private.carimba_autoria() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS 'BEGIN RETURN NEW; END'" \
  "PRE: carimba_autoria viva nao e a revisada" "SELECT 1"
restaura
recusa "POS: tabela presa sem a coluna" \
  "ALTER TABLE public.pedidos_programados RENAME COLUMN created_at TO criado_em" \
  "POS: public.pedidos_programados sem created_at" \
  "ALTER TABLE public.pedidos_programados RENAME COLUMN criado_em TO created_at"
recusa "POS: trigger desligado" \
  "ALTER TABLE public.cliente_grupos DISABLE TRIGGER carimba_autoria" \
  "POS: public.cliente_grupos sem o trigger" \
  "ALTER TABLE public.cliente_grupos ENABLE TRIGGER carimba_autoria"
recusa "POS: anon executa o cancelamento" \
  "GRANT EXECUTE ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) TO anon" \
  "POS: anon executa cancelar_pedido_sugerido" \
  "REVOKE EXECUTE ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) FROM anon"

# ── Sabotagens: uma camada por vez, cada uma partindo da migration verdadeira ──
# sabota <rótulo> <função: cancelar|carimba> <expressão sed> <casos que devem ficar vermelhos>
sabota() {
  local rotulo="$1" qual="$2" expr="$3" devem="$4" arq="$RODADA/sab.sql" ini
  if [ "$qual" = cancelar ]; then ini='^CREATE OR REPLACE FUNCTION public.cancelar_pedido_sugerido'; else ini='^CREATE OR REPLACE FUNCTION private.carimba_autoria'; fi
  sed -n "/$ini/,/^\\\$function\\\$;/p" "$MIG" > "$RODADA/orig.sql"
  [ -s "$RODADA/orig.sql" ] || { echo "  ❌ $rotulo — não achei o corpo na migration"; FAIL=$((FAIL+1)); return; }
  sed "$expr" "$RODADA/orig.sql" > "$arq"
  if cmp -s "$RODADA/orig.sql" "$arq"; then
    echo "  ❌ $rotulo — a sabotagem não alterou o corpo (sed sem efeito)"; FAIL=$((FAIL+1)); return
  fi
  P -q -f "$arq" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$rotulo" "$RODADA/sab.txt" "$devem"
  P -q -f "$RODADA/orig.sql" >/dev/null
}
echo "── SABOTAGENS (cada uma deve deixar vermelhos só os casos dela) ──"
sabota "S1 UPDATE volta a pegar cancelado_humano (o bug original)" cancelar \
  "s/'concluido_recebido', 'cancelado_humano')/'concluido_recebido')/" "$FURO_CANC"
sabota "S2 sem a mensagem propria (cai em 'mudou de estado')" cancelar \
  "s/IF v_status = 'cancelado_humano' THEN/IF false THEN/" "$FURO_CANC"
sabota "S3 mensagem sem quem e quando" cancelar \
  "s/COALESCE(' por ' || NULLIF(btrim(v_canc_por), ''), '') ||/'' ||/" "canc_de_novo_nao_reescreve canc_duas_vezes_seguidas"
sabota "S4 created_at so preso no INSERT" carimba \
  "s/THEN now() ELSE OLD.created_at END/THEN now() ELSE NEW.created_at END/" "$FURO_UPD"
sabota "S5 created_at so preso no UPDATE" carimba \
  "s/WHEN 'INSERT' THEN now() ELSE OLD.created_at END/WHEN 'INSERT' THEN NEW.created_at ELSE OLD.created_at END/" "$FURO_INS"
sabota "S6 cliente_grupo_membros fora da lista" carimba \
  "s/IN ('cliente_grupos', 'cliente_grupo_membros', 'pedidos_programados', 'carteira_coverage')/IN ('cliente_grupos', 'pedidos_programados', 'carteira_coverage')/" \
  "membro_insert_data_forjada membro_update_data_forjada"
sabota "S7 prende tambem a escrita do servidor" carimba \
  "s/IF v_uid IS NULL THEN RETURN NEW; END IF;/IF v_uid IS NULL AND TG_TABLE_NAME NOT IN ('cliente_grupos', 'cliente_grupo_membros') THEN RETURN NEW; END IF;/" \
  "servidor_insert_com_data servidor_update_com_data servidor_membro_com_data"

echo "── restaura a migration verdadeira e reconfere ──"
restaura
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
