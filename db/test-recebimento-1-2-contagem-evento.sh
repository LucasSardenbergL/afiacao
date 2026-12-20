#!/usr/bin/env bash
# test-recebimento-1-2-contagem-evento.sh — prova EXECUTADA do PR 1.2 do Recebimento
# (db/2026-12-20-recebimento-1-2-contagem-evento.sql). Money-path (estoque/fiscal).
#
# PG17 descartável com o schema da PROD (psql-ro 2026-12-20: default privileges do Supabase que dão
# ALL/EXECUTE a anon/authenticated/service_role; a guarda de conversão do 1.1 com o corpo da prod),
# aplica o 1.3 REAL e o 1.7 REAL (pré-requisitos) e o 1.2 REAL 2×. Prova, sob SET ROLE + GUC do sub:
#   · A — aplica 2× (idempotente), PRE e PÓS; PRE recusa contagem sem evento;
#   · G — fronteira: staff com vínculo; anon/customer/employee sem vínculo/de outro armazém recusados;
#     escrita direta em eventos fechada a authenticated e service_role; RLS de leitura por armazém
#     (tabela e view de lotes);
#   · C — a contagem: registrar, replay (repetido), conteúdo/conferente diferente (REC29), embalagem,
#     exata → conferido, excedente, estorno (por lote, nunca negativo), estorno total ≠ pendente,
#     esperada desconhecida (REC11), divergência preservada;
#   · I — a invariante coluna ≡ SUM(eventos): cliente não escreve a coluna nem o status (só
#     'divergencia'); dono/service só gravam a soma; INSERT direto do dono materializa; evento imutável,
#     não some (FK RESTRICT), não trunca; lote direto recusado; mesmo event_id 2× pelo dono = 23505;
#   · F — congelamento: evento novo em NF congelada (REC20) / com lock vivo (REC21) recusado; replay de
#     evento já gravado aceito como 'repetido'; finalização, desfecho e a leitura da edge (service_role)
#     enxergam o MESMO número;
#   · X — duas sessões, com a espera PROVADA: eventos distintos no mesmo item somam; o mesmo event_id em
#     duas sessões conta 1×; contagem × finalização nos dois sentidos; replay que espera a gravação +
#     finalização da outra sessão devolve 'repetido' (não REC20); contagem × reporte de divergência nos
#     dois sentidos, sem deadlock, com a divergência preservada.
# --falsificar: controle verde + sabotagens num ESPELHO em tmp, cada uma exigindo VERMELHO no assert
# específico pelo resultado errado esperado. Exit: 0 verde · 1 vermelho · 3 infra.
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8 (CLAUDE.md, #1483).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-20-recebimento-1-2-contagem-evento.sql"
SQL_13="$REPO_ROOT/db/2026-12-19-recebimento-1-3-conferencia-congelada.sql"
SQL_17="$REPO_ROOT/db/2026-12-19-recebimento-1-7-rls-armazem.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5496}"
SLUG="recebimento-1-2-evento"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
for f in "$SQL_REAL" "$SQL_13" "$SQL_17"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null

DBN="prove"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DBN" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

# ── a prod (psql-ro 2026-12-20) ──
cat > "$WORK/prereq.sql" <<'SQL'
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public, auth TO anon, authenticated, service_role;
CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE FUNCTION public.has_role(_user_id uuid, _role app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
  SET search_path TO 'public' AS $function$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $function$;
CREATE TABLE public.warehouses (id uuid PRIMARY KEY, code text NOT NULL, name text NOT NULL, is_active boolean NOT NULL DEFAULT true);
CREATE TABLE public.nfe_recebimentos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  warehouse_id uuid REFERENCES public.warehouses(id),
  status varchar DEFAULT 'pendente',
  omie_nfe_id bigint, omie_id_receb bigint, chave_acesso varchar,
  conferente_id uuid, conferido_at timestamptz, efetivado_at timestamptz, observacoes text,
  alterar_recebimento_ok boolean DEFAULT false, alterar_etapa_ok boolean DEFAULT false,
  concluir_recebimento_ok boolean DEFAULT false, efetivacao_erro text,
  efetivacao_tentativas integer DEFAULT 0, efetivacao_lock_at timestamptz
);
CREATE TABLE public.nfe_recebimento_itens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  sequencia integer NOT NULL,
  unidade_estoque varchar, quantidade_convertida numeric,
  quantidade_conferida integer NOT NULL DEFAULT 0,
  quantidade_esperada integer,
  status_item varchar NOT NULL DEFAULT 'pendente',
  observacao_divergencia text,
  conversao_status text, conversao_id uuid, conversao_evidencia jsonb
);
CREATE TABLE public.nfe_lotes_escaneados (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_item_id uuid NOT NULL REFERENCES public.nfe_recebimento_itens(id) ON DELETE CASCADE,
  numero_lote varchar
);
CREATE TABLE public.nfe_efetivacao_tentativas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  tentativa integer NOT NULL, operacao text NOT NULL, sucesso boolean, erro text,
  created_at timestamptz NOT NULL DEFAULT now(), fase text NOT NULL DEFAULT 'resultado',
  detalhe jsonb, executado_por uuid, versao text,
  CONSTRAINT nfe_efetivacao_tentativas_fase_sucesso_check
    CHECK (fase IN ('intencao', 'resultado') AND ((fase = 'intencao') = (sucesso IS NULL)))
);
DO $rls$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('nfe_recebimentos', 'SELECT'), ('nfe_recebimentos', 'INSERT'), ('nfe_recebimentos', 'UPDATE'),
      ('nfe_recebimento_itens', 'SELECT'), ('nfe_recebimento_itens', 'INSERT'), ('nfe_recebimento_itens', 'UPDATE'), ('nfe_recebimento_itens', 'DELETE'),
      ('nfe_lotes_escaneados', 'SELECT'), ('nfe_lotes_escaneados', 'INSERT'), ('nfe_lotes_escaneados', 'UPDATE'),
      ('nfe_efetivacao_tentativas', 'SELECT')) x(t, cmd) LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', r.t);
    EXECUTE format($p$CREATE POLICY %I ON public.%I FOR %s TO authenticated %s %s$p$,
      'Staff can ' || CASE r.cmd WHEN 'SELECT' THEN 'view' ELSE lower(r.cmd) END || ' ' || r.t, r.t, r.cmd,
      CASE WHEN r.cmd IN ('SELECT', 'UPDATE', 'DELETE') THEN $u$USING ((SELECT has_role(auth.uid(), 'master'::app_role)) OR (SELECT has_role(auth.uid(), 'employee'::app_role)))$u$ ELSE '' END,
      CASE WHEN r.cmd IN ('INSERT', 'UPDATE') THEN $u$WITH CHECK ((SELECT has_role(auth.uid(), 'master'::app_role)) OR (SELECT has_role(auth.uid(), 'employee'::app_role)))$u$ ELSE '' END);
  END LOOP;
END
$rls$;
CREATE POLICY "Service role full access nfe_recebimentos" ON public.nfe_recebimentos FOR ALL TO service_role USING (true) WITH CHECK (true);
CREATE POLICY "Service role full access nfe_recebimento_itens" ON public.nfe_recebimento_itens FOR ALL TO service_role USING (true) WITH CHECK (true);
INSERT INTO public.warehouses VALUES
  ('00000000-0000-0000-0000-0000000000cc', 'CC', 'Colacor', true),
  ('00000000-0000-0000-0000-0000000000b0', 'OB', 'Oben', true);
INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-00000000000a'), ('00000000-0000-0000-0000-0000000000e1'),
  ('00000000-0000-0000-0000-0000000000e2'), ('00000000-0000-0000-0000-0000000000e3'),
  ('00000000-0000-0000-0000-0000000000c1');
INSERT INTO public.user_roles VALUES ('00000000-0000-0000-0000-00000000000a', 'master'),
  ('00000000-0000-0000-0000-0000000000e1', 'employee'), ('00000000-0000-0000-0000-0000000000c1', 'customer');
SQL
# A guarda de conversão do 1.1 com o corpo da PROD (pg_get_functiondef, psql-ro 2026-12-20): o PRE do 1.2 pina.
cat > "$WORK/conversao.sql" <<'SQL'
CREATE OR REPLACE FUNCTION public.nfe_recebimento_itens_guarda_conversao()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF OLD.conversao_status IS NULL THEN
    RETURN NEW;
  END IF;
  IF NEW.unidade_estoque IS DISTINCT FROM OLD.unidade_estoque
     OR NEW.quantidade_convertida IS DISTINCT FROM OLD.quantidade_convertida
     OR NEW.quantidade_esperada IS DISTINCT FROM OLD.quantidade_esperada
     OR NEW.conversao_status IS DISTINCT FROM OLD.conversao_status
     OR NEW.conversao_id IS DISTINCT FROM OLD.conversao_id
     OR NEW.conversao_evidencia IS DISTINCT FROM OLD.conversao_evidencia THEN
    RAISE EXCEPTION 'decisao de conversao do item % e imutavel depois do import', OLD.id
      USING ERRCODE = 'REC12';
  END IF;
  IF NEW.quantidade_esperada IS NULL
     AND (NEW.quantidade_conferida IS DISTINCT FROM OLD.quantidade_conferida
          OR (NEW.status_item = 'conferido' AND NEW.status_item IS DISTINCT FROM OLD.status_item)) THEN
    RAISE EXCEPTION 'item % sem quantidade esperada (conversao %): nao pode ser contado nem conferido no app', OLD.id, OLD.conversao_status
      USING ERRCODE = 'REC11';
  END IF;
  RETURN NEW;
END
$function$;
CREATE TRIGGER trg_nfe_recebimento_itens_guarda_conversao
  BEFORE UPDATE ON public.nfe_recebimento_itens
  FOR EACH ROW EXECUTE FUNCTION public.nfe_recebimento_itens_guarda_conversao();
SQL

PASS=0; FAIL=0; FALHAS=""
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); FALHAS="$FALHAS $1"; echo "  FAIL $1 — $2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1" "esperado [$3], veio [$2]"; fi; }
MS="00000000-0000-0000-0000-00000000000a"; E1="00000000-0000-0000-0000-0000000000e1"
E2="00000000-0000-0000-0000-0000000000e2"; E3="00000000-0000-0000-0000-0000000000e3"; CU="00000000-0000-0000-0000-0000000000c1"
WCC="00000000-0000-0000-0000-0000000000cc"; WOB="00000000-0000-0000-0000-0000000000b0"
u() { printf '00000000-0000-0000-0000-%012d' "$1"; }
como() { # <papel> <uid|-> <sql>
  local pre="SET ROLE $1;"
  [ "$2" != "-" ] && pre="$pre SET request.jwt.claim.sub = '$2';"
  Pq -c "$pre $3" 2>&1 || true
}
# Negativo: passa só com a SQLSTATE ESPERADA (outra qualquer, ou nenhuma, = vermelho).
espera() { # <id> <papel> <uid|-> <sqlstate> <sql>
  local out pre="SET ROLE $2;"
  [ "$3" != "-" ] && pre="$pre SET request.jwt.claim.sub = '$3';"
  out="$(P -tA -c "$pre DO \$t\$ BEGIN $5; RAISE EXCEPTION USING ERRCODE = 'ZZ999', MESSAGE = 'passou sem erro'; EXCEPTION WHEN SQLSTATE '$4' THEN RAISE NOTICE 'pegou-o-esperado'; END \$t\$" 2>&1 || true)"
  case "$out" in *pegou-o-esperado*) ok "$1 (SQLSTATE $4)";; *) bad "$1" "esperava SQLSTATE $4: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-220)";; esac
}
afeta() { como "$1" "$2" "WITH x AS ($3 RETURNING 1) SELECT count(*) FROM x"; }
# registrar_contagem → "resultado|quantidade_conferida|status_item" (ou o erro)
rsql() { # <ev> <nf> <item> <qtd> [args nomeados]
  echo "SELECT r->>'resultado' || '|' || (r->>'quantidade_conferida') || '|' || (r->>'status_item') FROM registrar_contagem('$1', '$2', '$3', $4${5:+, $5}) r"
}
reg() { # <papel> <uid> <ev> <nf> <item> <qtd> [args nomeados]
  como "$1" "$2" "$(rsql "$3" "$4" "$5" "$6" "${7:-}")"
}
pspc() { # PERFORM de registrar_contagem (para espera, dentro do DO)
  echo "PERFORM registrar_contagem('$1', '$2', '$3', $4${5:+, $5})"
}
ssql() { # SELECT de registrar_contagem (SQL puro, para a sessão A)
  echo "SELECT registrar_contagem('$1', '$2', '$3', $4${5:+, $5})"
}
qc() { Pq -c "SELECT quantidade_conferida || '|' || status_item FROM nfe_recebimento_itens WHERE id = '$1'"; }
soma() { Pq -c "SELECT coalesce(sum(quantidade), 0) FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$1'"; }
nf() { P -q -c "INSERT INTO nfe_recebimentos (id, warehouse_id, status) VALUES ('$1', '${3:-$WOB}', '$2')" >/dev/null; }
item() { # <id> <nf> <seq> <esperada|NULL>
  P -q -c "INSERT INTO nfe_recebimento_itens (id, nfe_recebimento_id, sequencia, quantidade_esperada) VALUES ('$1', '$2', $3, $4)" >/dev/null
}
forca() { P -q -c "UPDATE nfe_recebimentos SET status = '$2' WHERE id = '$1'" >/dev/null; }  # como dono
trava() { P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = $2 WHERE id = '$1'" >/dev/null; }
VIVO="now() - interval '1 minute'"
segura() { # <app> <papel> <uid> <sql> <arq saída>
  PGAPPNAME="A_$1" P -qtA -c "BEGIN; SET ROLE $2; SET request.jwt.claim.sub = '$3'; $4; $(pgh_segura_sql "B_$1" 1 10) SELECT 'ESPERA=' || n FROM pg_temp.pgh_espera; COMMIT;" >"$5" 2>&1 &
  PID_A=$!
  pgh_espera_segurar "A_$1" "$PID_A" P -tA -q
}
espera_de() { grep -o 'ESPERA=[0-9]*' "$1" | head -1 | cut -d= -f2; }
comoB() { # <app> <papel> <uid> <sql> — a sessão B, identificada para o laço da A
  local pre="SET ROLE $2;"
  [ "$3" != "-" ] && pre="$pre SET request.jwt.claim.sub = '$3';"
  PGAPPNAME="B_$1" Pq -c "$pre $4" 2>&1 || true
}

prepara_db() {
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q -f "$WORK/prereq.sql" >/dev/null
  P -q -f "$WORK/conversao.sql" >/dev/null
  P -q -1 -f "$SQL_13" >/dev/null 2>&1 || { echo "INFRA: o 1.3 (pré-requisito) não aplicou"; exit 3; }
  P -q -1 -f "$SQL_17" >/dev/null 2>&1 || { echo "INFRA: o 1.7 (pré-requisito) não aplicou"; exit 3; }
}
MD5_PRE="    IF v_md5 IS NOT NULL AND v_md5 IS DISTINCT FROM r.md5_este THEN"
MD5_POS="    IF v_md5 IS DISTINCT FROM r.md5_este THEN"

suite() { # <arquivo sql> <rótulo>
  local SQL="$1" ROT="$2" out pa N I
  PASS=0; FAIL=0; FALHAS=""
  prepara_db
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") · LC_ALL=$LC_ALL ═══"

  # PRE: contagem sem evento (backfill pendente) aborta ANTES de criar qualquer coisa.
  nf "$(u 90)" em_conferencia; item "$(u 9001)" "$(u 90)" 1 5
  P -q -c "UPDATE nfe_recebimento_itens SET quantidade_conferida = 3 WHERE id = '$(u 9001)'" >/dev/null
  out="$(P -q -1 -f "$SQL" 2>&1 || true)"
  case "$out" in *"PRE FALHOU: há item com contagem"*) ok "P1 PRE aborta com contagem sem evento";; *) bad "P1" "aplicou com contagem sem evento ou falhou por outra causa: $(printf '%s' "$out" | grep -v NOTICE | tr '\n' ' ' | cut -c1-200)";; esac
  P -q -c "DELETE FROM nfe_recebimento_itens WHERE id = '$(u 9001)'; DELETE FROM nfe_recebimentos WHERE id = '$(u 90)'" >/dev/null

  if P -q -1 -f "$SQL" >"$WORK/a1.log" 2>&1 && P -q -1 -f "$SQL" >"$WORK/a2.log" 2>&1; then
    ok "A00 aplica 2× (idempotente) com PRE e PÓS"
  else
    bad "A00" "apply falhou: $(cat "$WORK/a1.log" "$WORK/a2.log" | grep -v -e NOTICE -e "^CONTEXT" | tr '\n' ' ' | cut -c1-300)"
    echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"; return
  fi

  # ── dados: E2 só OB (concedido pelo master), E3 sem vínculo ──
  P -q -c "INSERT INTO user_roles VALUES ('$E2', 'employee'), ('$E3', 'employee')" >/dev/null
  P -q -c "INSERT INTO recebimento_staff_armazens (user_id, warehouse_id, concedido_por) VALUES ('$E2', '$WOB', '$MS')" >/dev/null
  N="$(u 1)"; I="$(u 101)"                       # NF OB pendente, item esperada 10
  nf "$N" pendente; item "$I" "$N" 1 10
  NC="$(u 2)"; IC="$(u 201)"                     # NF CC
  nf "$NC" em_conferencia "$WCC"; item "$IC" "$NC" 1 10

  # ── G: fronteira ──
  espera "G1 employee sem vínculo não registra" authenticated "$E3" 42501 "$(pspc "$(u 9101)" "$N" "$I" 1)"
  espera "G2 customer não registra" authenticated "$CU" 42501 "$(pspc "$(u 9102)" "$N" "$I" 1)"
  espera "G3 anon não executa a RPC" anon - 42501 "$(pspc "$(u 9103)" "$N" "$I" 1)"
  espera "G4 employee de OB não registra na NF de CC" authenticated "$E2" 42501 "$(pspc "$(u 9104)" "$NC" "$IC" 1)"
  espera "G5 item de outra NF (p_nfe errado)" authenticated "$E1" REC26 "$(pspc "$(u 9105)" "$N" "$IC" 1)"
  espera "G6 authenticated não insere evento direto" authenticated "$MS" 42501 \
    "INSERT INTO nfe_conferencia_eventos (event_id, nfe_recebimento_id, nfe_recebimento_item_id, quantidade, conferente_id) VALUES ('$(u 9106)', '$N', '$I', 1, '$MS')"
  espera "G7 service_role não insere evento direto" service_role - 42501 \
    "INSERT INTO nfe_conferencia_eventos (event_id, nfe_recebimento_id, nfe_recebimento_item_id, quantidade, conferente_id) VALUES ('$(u 9107)', '$N', '$I', 1, '$MS')"
  eq "G8 nada foi gravado pelas recusas" "$(soma "$I")|$(soma "$IC")" "0|0"

  # ── C: a contagem ──
  eq "C1 registra +1 (NF pendente vira em_conferencia)" "$(reg authenticated "$E2" "$(u 1001)" "$N" "$I" 1)" "registrado|1|em_conferencia"
  eq "C1b NF promovida" "$(Pq -c "SELECT status FROM nfe_recebimentos WHERE id = '$N'")" "em_conferencia"
  eq "C2 replay do mesmo evento: repetido, conta 1×" "$(reg authenticated "$E2" "$(u 1001)" "$N" "$I" 1)" "repetido|1|em_conferencia"
  espera "C3 mesmo event_id com outra quantidade" authenticated "$E2" REC29 "$(pspc "$(u 1001)" "$N" "$I" 2)"
  espera "C4 mesmo event_id por outro conferente" authenticated "$E1" REC29 "$(pspc "$(u 1001)" "$N" "$I" 1)"
  eq "C5 embalagem 2 × 3 un. = 6" "$(reg authenticated "$E2" "$(u 1002)" "$N" "$I" 6 "p_embalagens => 2, p_unidades_por_embalagem => 3, p_lote => ' L1 ', p_validade => '2027-01-01'")" "registrado|7|em_conferencia"
  eq "C5b o lote foi normalizado (sem espaços) e a view agrega" "$(como authenticated "$E2" "SELECT lote || ':' || saldo FROM nfe_conferencia_lotes WHERE nfe_recebimento_item_id = '$I'")" "L1:6"
  espera "C6 embalagem incoerente (2 × 3 ≠ 5)" authenticated "$E2" 23514 "$(pspc "$(u 1003)" "$N" "$I" 5 "p_embalagens => 2, p_unidades_por_embalagem => 3")"
  espera "C7 embalagem pela metade (só embalagens)" authenticated "$E2" 23514 "$(pspc "$(u 1004)" "$N" "$I" 2 "p_embalagens => 2")"
  eq "C8 chega à esperada: conferido" "$(reg authenticated "$E2" "$(u 1005)" "$N" "$I" 3 "p_lote => 'L2'")" "registrado|10|conferido"
  eq "C9 excedente fica em conferência" "$(reg authenticated "$E2" "$(u 1006)" "$N" "$I" 2 "p_lote => 'L2'")" "registrado|12|em_conferencia"
  eq "C10 estorno volta à esperada" "$(reg authenticated "$E2" "$(u 1007)" "$N" "$I" -2 "p_lote => 'L2', p_total_visto => 12, p_saldo_visto => 5, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$I')")" "registrado|10|conferido"
  espera "C11a estorno maior que o lote (L2 tem 3)" authenticated "$E2" REC30 "$(pspc "$(u 1008)" "$N" "$I" -4 "p_lote => 'L2', p_total_visto => 10, p_saldo_visto => 3, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$I')")"
  espera "C11b estorno sem lote do que foi contado com lote (sem lote tem 1)" authenticated "$E2" REC30 "$(pspc "$(u 1009)" "$N" "$I" -2 "p_total_visto => 10, p_saldo_visto => 1, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$I')")"
  eq "C11c as recusas não mudaram nada" "$(qc "$I")" "10|conferido"
  I2="$(u 102)"; item "$I2" "$N" 2 4
  espera "C11d estorno sem o total visto: REC32" authenticated "$E2" REC32 "$(pspc "$(u 1016)" "$N" "$I" -1 "p_lote => 'L2'")"
  espera "C11e estorno com total VELHO (viu 12, agora 10): REC32 — tela velha não tira de novo" authenticated "$E2" REC32 "$(pspc "$(u 1017)" "$N" "$I" -1 "p_lote => 'L2', p_total_visto => 12, p_saldo_visto => 3, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$I')")"
  espera "C11g estorno com saldo do grupo VELHO (total certo, L2 viu 5, agora 3): REC32" authenticated "$E2" REC32 "$(pspc "$(u 1018)" "$N" "$I" -1 "p_lote => 'L2', p_total_visto => 10, p_saldo_visto => 5, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$I')")"
  espera "C11h estorno sem o saldo visto: REC32" authenticated "$E2" REC32 "$(pspc "$(u 1019)" "$N" "$I" -1 "p_lote => 'L2', p_total_visto => 10")"
  R0="$(Pq -c "SELECT count(*) FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$I'")"
  eq "C11i1 estorno válido (revisão $R0)" "$(reg authenticated "$E2" "$(u 1030)" "$N" "$I" -1 "p_lote => 'L2', p_total_visto => 10, p_saldo_visto => 3, p_revisao_vista => $R0")" "registrado|9|em_conferencia"
  eq "C11i2 +1 legítimo no MESMO lote: total e saldo voltam" "$(reg authenticated "$E2" "$(u 1031)" "$N" "$I" 1 "p_lote => 'L2'")" "registrado|10|conferido"
  espera "C11i3 estorno atrasado com total e saldo iguais mas revisão VELHA: REC32" authenticated "$E2" REC32 "$(pspc "$(u 1032)" "$N" "$I" -1 "p_lote => 'L2', p_total_visto => 10, p_saldo_visto => 3, p_revisao_vista => $R0")"
  eq "C11f as recusas REC32 não mudaram nada" "$(qc "$I")|$(soma "$I")" "10|conferido|10"
  eq "C12a +4 no 2º item" "$(reg authenticated "$E2" "$(u 1010)" "$N" "$I2" 4)" "registrado|4|conferido"
  eq "C12b estorno total: 0, mas NÃO volta a pendente" "$(reg authenticated "$E2" "$(u 1011)" "$N" "$I2" -4 "p_total_visto => 4, p_saldo_visto => 4, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$I2')")" "registrado|0|em_conferencia"
  I3="$(u 103)"; item "$I3" "$N" 3 NULL
  espera "C13 esperada desconhecida não conta" authenticated "$E2" REC11 "$(pspc "$(u 1012)" "$N" "$I3" 1)"
  I4="$(u 104)"; item "$I4" "$N" 4 2
  eq "C14a reporte de divergência pela tela (status 'divergencia')" "$(afeta authenticated "$E2" "UPDATE nfe_recebimento_itens SET status_item = 'divergencia', observacao_divergencia = 'avaria' WHERE id = '$I4'")" "1"
  eq "C14b contagem não apaga a divergência, nem chegando à esperada" "$(reg authenticated "$E2" "$(u 1013)" "$N" "$I4" 2)" "registrado|2|divergencia"

  # ── I: a invariante coluna ≡ SUM(eventos) ──
  espera "I1a cliente não escreve a coluna (outro valor)" authenticated "$E2" REC28 "UPDATE nfe_recebimento_itens SET quantidade_conferida = 9 WHERE id = '$I'"
  espera "I1b cliente não promove o item a conferido" authenticated "$E2" REC28 "UPDATE nfe_recebimento_itens SET status_item = 'conferido' WHERE id = '$I2'"
  espera "I1c front antigo: mesmo número + 'conferido' num item em divergência" authenticated "$E2" REC28 "UPDATE nfe_recebimento_itens SET quantidade_conferida = 2, status_item = 'conferido' WHERE id = '$I4'"
  eq "I1d a divergência continua" "$(qc "$I4")" "2|divergencia"
  I5="$(u 105)"; item "$I5" "$N" 5 1
  eq "I1e prep: item conferido por evento" "$(reg authenticated "$E2" "$(u 1020)" "$N" "$I5" 1)" "registrado|1|conferido"
  espera "I1e front antigo: MESMO número e MESMO status (no-op aparente) é recusado" authenticated "$E2" REC28 "UPDATE nfe_recebimento_itens SET quantidade_conferida = 1, status_item = 'conferido' WHERE id = '$I5'"
  I6="$(u 106)"; item "$I6" "$N" 6 1
  espera "I8a id do item é imutável, até para o dono (item sem evento: só o trigger guarda)" postgres - REC28 "UPDATE nfe_recebimento_itens SET id = '$(u 107)' WHERE id = '$I6'"
  espera "I8b item contado não troca de NF (guarda_item do 1.3)" postgres - REC26 "UPDATE nfe_recebimento_itens SET nfe_recebimento_id = '$NC' WHERE id = '$I5'"
  espera "I2 dono não grava a coluna ≠ soma" postgres - REC28 "UPDATE nfe_recebimento_itens SET quantidade_conferida = 11 WHERE id = '$I'"
  espera "I3 service_role não grava a coluna ≠ soma" service_role - REC28 "UPDATE nfe_recebimento_itens SET quantidade_conferida = 11 WHERE id = '$I'"
  P -q -c "INSERT INTO nfe_conferencia_eventos (event_id, nfe_recebimento_id, nfe_recebimento_item_id, quantidade, conferente_id) VALUES ('$(u 1014)', '$N', '$I2', 1, '$MS')" >/dev/null 2>&1 || true
  eq "I4 INSERT direto do dono materializa (coluna = soma)" "$(qc "$I2")|$(soma "$I2")" "1|em_conferencia|1"
  espera "I5 mesmo event_id 2× pelo dono: a PK recusa" postgres - 23505 \
    "INSERT INTO nfe_conferencia_eventos (event_id, nfe_recebimento_id, nfe_recebimento_item_id, quantidade, conferente_id) VALUES ('$(u 1014)', '$N', '$I2', 1, '$MS')"
  eq "I5b a coluna não dobrou" "$(qc "$I2")|$(soma "$I2")" "1|em_conferencia|1"
  espera "I6a evento é imutável (UPDATE)" postgres - REC28 "UPDATE nfe_conferencia_eventos SET quantidade = 5 WHERE event_id = '$(u 1001)'"
  espera "I6b evento não some (DELETE)" postgres - REC28 "DELETE FROM nfe_conferencia_eventos WHERE event_id = '$(u 1001)'"
  espera "I6c eventos não são truncados" postgres - REC28 "TRUNCATE nfe_conferencia_eventos"
  espera "I7a item contado não é apagado (FK RESTRICT)" authenticated "$E2" 23503 "DELETE FROM nfe_recebimento_itens WHERE id = '$I2'"
  espera "I7b nem o dono apaga a NF contada (cascata barrada)" postgres - 23503 "DELETE FROM nfe_recebimentos WHERE id = '$N'"
  espera "I8 lote direto pelo cliente (front antigo)" authenticated "$E2" REC28 "INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote) VALUES ('$I', 'LX')"
  espera "I9 item não nasce com contagem" postgres - REC28 "INSERT INTO nfe_recebimento_itens (nfe_recebimento_id, sequencia, quantidade_esperada, quantidade_conferida) VALUES ('$N', 9, 1, 1)"

  # ── R: leitura por armazém ──
  reg authenticated "$E1" "$(u 1015)" "$NC" "$IC" 1 "p_lote => 'LC'" >/dev/null
  eq "R1 master vê os eventos dos 2 armazéns" "$(como authenticated "$MS" "SELECT count(DISTINCT nfe_recebimento_id) FROM nfe_conferencia_eventos")" "2"
  eq "R2 employee de OB vê só os de OB" "$(como authenticated "$E2" "SELECT count(*) FILTER (WHERE nfe_recebimento_id <> '$N') FROM nfe_conferencia_eventos")" "0"
  eq "R3 employee de OB não vê o lote de CC na view" "$(como authenticated "$E2" "SELECT count(*) FROM nfe_conferencia_lotes WHERE nfe_recebimento_id = '$NC'")" "0"
  eq "R4 employee sem vínculo: 0 eventos" "$(como authenticated "$E3" "SELECT count(*) FROM nfe_conferencia_eventos")" "0"
  espera "R5 anon não lê eventos" anon - 42501 "PERFORM count(*) FROM nfe_conferencia_eventos"
  espera "R6 anon não lê a view de lotes" anon - 42501 "PERFORM count(*) FROM nfe_conferencia_lotes"

  # ── F: congelamento e o MESMO número para os três leitores ──
  NF="$(u 3)"; IF1="$(u 301)"; nf "$NF" em_conferencia; item "$IF1" "$NF" 1 3
  reg authenticated "$E2" "$(u 3001)" "$NF" "$IF1" 3 >/dev/null
  eq "F1 finaliza conferido" "$(como authenticated "$E2" "SELECT finalizar_conferencia('$NF', 'conferido')")" "conferido"
  eq "F2 o ledger da finalização, a edge (service_role) e a soma veem o mesmo número" \
    "$(Pq -c "SELECT detalhe->>'unidades' FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = '$NF' AND operacao = 'finalizar_conferencia'")|$(como service_role - "SELECT quantidade_conferida FROM nfe_recebimento_itens WHERE id = '$IF1'")|$(soma "$IF1")" "3|3|3"
  espera "F3 evento novo em NF congelada" authenticated "$E2" REC20 "$(pspc "$(u 3002)" "$NF" "$IF1" 1)"
  eq "F4 replay de evento já gravado, com a NF congelada: repetido" "$(reg authenticated "$E2" "$(u 3001)" "$NF" "$IF1" 3)" "repetido|3|conferido"
  espera "F5 nem o dono insere evento em NF congelada" postgres - REC20 \
    "INSERT INTO nfe_conferencia_eventos (event_id, nfe_recebimento_id, nfe_recebimento_item_id, quantidade, conferente_id) VALUES ('$(u 3003)', '$NF', '$IF1', 1, '$MS')"
  NL="$(u 4)"; IL="$(u 401)"; nf "$NL" em_conferencia; item "$IL" "$NL" 1 3
  reg authenticated "$E2" "$(u 4001)" "$NL" "$IL" 1 >/dev/null
  trava "$NL" "$VIVO"
  espera "F6 evento novo com lock de efetivação vivo" authenticated "$E2" REC21 "$(pspc "$(u 4002)" "$NL" "$IL" 1)"
  eq "F7 replay com lock vivo: repetido, nada escrito" "$(reg authenticated "$E2" "$(u 4001)" "$NL" "$IL" 1)" "repetido|1|em_conferencia"
  eq "F8 desfecho lê a soma (item de 3 com 1)" "$(Pq -c "SELECT nfe_conferencia_desfecho('$NL')")" "incompleta: 0 de 1 itens conferidos com a quantidade esperada"

  # ── X: duas sessões, com a espera PROVADA ──
  NX="$(u 5)"; IX="$(u 501)"; nf "$NX" em_conferencia; item "$IX" "$NX" 1 10
  segura x1 authenticated "$E2" "$(ssql "$(u 5001)" "$NX" "$IX" 1)" "$WORK/x1a.log"; pa=$PID_A
  eq "X1 eventos distintos no mesmo item, ao mesmo tempo: somam" "$(comoB x1 authenticated "$E1" "$(rsql "$(u 5002)" "$NX" "$IX" 2)")" "registrado|3|em_conferencia"
  wait "$pa" || true
  eq "X1w a 2ª sessão ESPEROU" "$(espera_de "$WORK/x1a.log")" "1"
  segura x2 authenticated "$E2" "$(ssql "$(u 5003)" "$NX" "$IX" 4)" "$WORK/x2a.log"; pa=$PID_A
  eq "X2 o mesmo event_id em duas sessões: conta 1×" "$(comoB x2 authenticated "$E2" "$(rsql "$(u 5003)" "$NX" "$IX" 4)")" "repetido|7|em_conferencia"
  wait "$pa" || true
  eq "X2w a 2ª sessão ESPEROU" "$(espera_de "$WORK/x2a.log")" "1"
  eq "X2s coluna = soma depois das corridas" "$(qc "$IX")|$(soma "$IX")" "7|em_conferencia|7"
  # contagem → finalização: a finalização espera e vê a contagem que fechou a NF.
  segura x3 authenticated "$E2" "$(ssql "$(u 5004)" "$NX" "$IX" 3)" "$WORK/x3a.log"; pa=$PID_A
  eq "X3 finalização espera a contagem e vê conferido" "$(comoB x3 authenticated "$E1" "SELECT finalizar_conferencia('$NX')")" "conferido"
  wait "$pa" || true
  eq "X3w a finalização ESPEROU" "$(espera_de "$WORK/x3a.log")" "1"
  # finalização → contagem: a contagem espera e encontra a NF congelada.
  NY="$(u 6)"; IY="$(u 601)"; nf "$NY" em_conferencia; item "$IY" "$NY" 1 2
  reg authenticated "$E2" "$(u 6001)" "$NY" "$IY" 2 >/dev/null
  segura x4 authenticated "$E2" "SELECT finalizar_conferencia('$NY')" "$WORK/x4a.log"; pa=$PID_A
  out="$(comoB x4 authenticated "$E1" "$(rsql "$(u 6002)" "$NY" "$IY" 1)")"
  wait "$pa" || true
  case "$out" in *"conferencia congelada"*) ok "X4 contagem espera a finalização e encontra a NF congelada";; *) bad "X4" "esperava REC20, veio: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)";; esac
  eq "X4w a contagem ESPEROU" "$(espera_de "$WORK/x4a.log")" "1"
  # replay × (gravação + finalização) da outra sessão (Codex P1.6): devolve 'repetido', não REC20.
  NZ="$(u 7)"; IZ="$(u 701)"; nf "$NZ" em_conferencia; item "$IZ" "$NZ" 1 2
  segura x5 authenticated "$E2" "$(ssql "$(u 7001)" "$NZ" "$IZ" 2); SELECT finalizar_conferencia('$NZ')" "$WORK/x5a.log"; pa=$PID_A
  eq "X5 replay que espera gravação + finalização: repetido" "$(comoB x5 authenticated "$E2" "$(rsql "$(u 7001)" "$NZ" "$IZ" 2)")" "repetido|2|conferido"
  wait "$pa" || true
  eq "X5w o replay ESPEROU" "$(espera_de "$WORK/x5a.log")" "1"
  # contagem × reporte de divergência, nos dois sentidos: sem deadlock, divergência preservada.
  NW="$(u 8)"; IW="$(u 801)"; nf "$NW" em_conferencia; item "$IW" "$NW" 1 2
  segura x6 authenticated "$E2" "UPDATE nfe_recebimento_itens SET status_item = 'divergencia' WHERE id = '$IW'" "$WORK/x6a.log"; pa=$PID_A
  eq "X6 divergência → contagem: a contagem espera e preserva a divergência" "$(comoB x6 authenticated "$E1" "$(rsql "$(u 8001)" "$NW" "$IW" 2)")" "registrado|2|divergencia"
  wait "$pa" || true
  eq "X6w a contagem ESPEROU" "$(espera_de "$WORK/x6a.log")" "1"
  IW2="$(u 802)"; item "$IW2" "$NW" 2 2
  segura x7 authenticated "$E2" "$(ssql "$(u 8002)" "$NW" "$IW2" 2)" "$WORK/x7a.log"; pa=$PID_A
  eq "X7 contagem → divergência: o reporte espera e vence" "$(comoB x7 authenticated "$E1" "WITH x AS (UPDATE nfe_recebimento_itens SET status_item = 'divergencia' WHERE id = '$IW2' RETURNING status_item) SELECT status_item FROM x")" "divergencia"
  wait "$pa" || true
  eq "X7w o reporte ESPEROU" "$(espera_de "$WORK/x7a.log")" "1"
  eq "X7s o item ficou 2 + divergencia" "$(qc "$IW2")" "2|divergencia"

  # ── N: anulação — a decisão TERMINAL do estorno de resultado incerto (Codex review 3, P0) ──
  NA="$(u 95)"; IA="$(u 9501)"; nf "$NA" em_conferencia; item "$IA" "$NA" 1 5
  reg authenticated "$E2" "$(u 9601)" "$NA" "$IA" 5 >/dev/null
  anu() { como authenticated "$E2" "SELECT r->>'resultado' || '|' || (r->>'quantidade_conferida') FROM anular_evento_pendente('$1', '$NA', '$IA') r"; }
  eq "N1 anular evento que não chegou: anulado" "$(anu "$(u 9602)")" "anulado|5"
  espera "N2 o evento anulado chega depois: REC31" authenticated "$E2" REC31 "$(pspc "$(u 9602)" "$NA" "$IA" -1 "p_total_visto => 5, p_saldo_visto => 5, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$IA')")"
  eq "N2b nada mudou" "$(qc "$IA")|$(soma "$IA")" "5|conferido|5"
  eq "N3 anular de novo: anulado (idempotente)" "$(anu "$(u 9602)")" "anulado|5"
  eq "N4 anular evento aplicado: aplicado" "$(anu "$(u 9601)")" "aplicado|5"
  espera "N5 anon não anula" anon - 42501 "PERFORM anular_evento_pendente('$(u 9603)', '$NA', '$IA')"
  espera "N5b employee sem vínculo não anula" authenticated "$E3" 42501 "PERFORM anular_evento_pendente('$(u 9603)', '$NA', '$IA')"
  espera "N6 cliente não lê as lápides" authenticated "$E2" 42501 "PERFORM count(*) FROM nfe_conferencia_eventos_anulados"
  espera "N7 nem o dono grava direto um evento anulado" postgres - REC31 "INSERT INTO nfe_conferencia_eventos (event_id, nfe_recebimento_id, nfe_recebimento_item_id, quantidade, conferente_id) VALUES ('$(u 9602)', '$NA', '$IA', -1, '$MS')"
  # Corrida 1: a RPC em voo segura o item; a anulação ESPERA e vê o evento → aplicado.
  segura n8 authenticated "$E2" "$(ssql "$(u 9604)" "$NA" "$IA" -1 "p_total_visto => 5, p_saldo_visto => 5, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$IA')")" "$WORK/n8a.log"; pa=$PID_A
  eq "N8 anulação espera a RPC em voo e vê o evento: aplicado" "$(comoB n8 authenticated "$E2" "SELECT r->>'resultado' || '|' || (r->>'quantidade_conferida') FROM anular_evento_pendente('$(u 9604)', '$NA', '$IA') r")" "aplicado|4"
  wait "$pa" || true
  eq "N8w a anulação ESPEROU" "$(espera_de "$WORK/n8a.log")" "1"
  # Corrida 2: a anulação segura o item; a RPC que chega depois ESPERA e é recusada (nunca aplica tarde).
  segura n9 authenticated "$E2" "SELECT anular_evento_pendente('$(u 9605)', '$NA', '$IA')" "$WORK/n9a.log"; pa=$PID_A
  eq "N9 RPC atrasada depois da anulação: recusada" "$(comoB n9 authenticated "$E2" "$(rsql "$(u 9605)" "$NA" "$IA" -1 "p_total_visto => 4, p_saldo_visto => 4, p_revisao_vista => (SELECT count(*)::int FROM nfe_conferencia_eventos WHERE nfe_recebimento_item_id = '$IA')")" | grep -o 'foi anulado pelo conferente' | head -1)" "foi anulado pelo conferente"
  wait "$pa" || true
  eq "N9w a RPC ESPEROU" "$(espera_de "$WORK/n9a.log")" "1"
  eq "N9s coluna = soma, sem o evento anulado" "$(qc "$IA")|$(soma "$IA")" "4|em_conferencia|4"
  # Corrida 3: a anulação aponta OUTRO item para o mesmo event_id — a trava por event_id ainda serializa.
  IB="$(u 9502)"; item "$IB" "$NA" 2 5
  segura n10 authenticated "$E2" "$(ssql "$(u 9606)" "$NA" "$IA" 1)" "$WORK/n10a.log"; pa=$PID_A
  eq "N10 anulação com item divergente espera a RPC e recusa (nunca lápide + evento)" "$(comoB n10 authenticated "$E2" "SELECT anular_evento_pendente('$(u 9606)', '$NA', '$IB')" | grep -o 'e de outro item' | head -1)" "e de outro item"
  wait "$pa" || true
  eq "N10w a anulação ESPEROU" "$(espera_de "$WORK/n10a.log")" "1"
  eq "N10s o evento existe e não há lápide para ele" "$(Pq -c "SELECT (SELECT count(*) FROM nfe_conferencia_eventos WHERE event_id = '$(u 9606)') || '|' || (SELECT count(*) FROM nfe_conferencia_eventos_anulados WHERE event_id = '$(u 9606)')")" "1|0"

  # ── Z: a invariante em TODO item, depois de tudo ──
  eq "Z1 nenhum item com coluna ≠ soma dos eventos" "$(Pq -c "SELECT count(*) FROM nfe_recebimento_itens i WHERE i.quantidade_conferida IS DISTINCT FROM (SELECT coalesce(sum(e.quantidade), 0) FROM nfe_conferencia_eventos e WHERE e.nfe_recebimento_item_id = i.id)")" "0"

  echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"
}

# --md5: aplica com o pin neutralizado e imprime o md5(prosrc) de cada função deste arquivo (para fixar
# os pins depois de mudar um corpo). Nunca é prova.
if [ "${1:-}" = "--md5" ]; then
  prepara_db
  cp "$SQL_REAL" "$WORK/md5.sql"
  ANC="$MD5_PRE" SUB="    IF false THEN" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$WORK/md5.sql"
  ANC="$MD5_POS" SUB="    IF false THEN" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$WORK/md5.sql"
  P -q -1 -f "$WORK/md5.sql" >/dev/null
  Pq -c "SELECT p.proname || ' ' || md5(p.prosrc) FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('nfe_conferencia_guarda_evento', 'nfe_conferencia_materializa_evento', 'nfe_conferencia_item_por_evento', 'nfe_lotes_so_por_evento', 'registrar_contagem', 'anular_evento_pendente') ORDER BY 1"
  exit 0
fi

if [ "$MODO" = normal ]; then
  suite "$SQL_REAL" "REAL"
  echo "PASS=$PASS FAIL=$FAIL"
  if [ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]; then echo "RESULTADO: VERDE"; exit 0; fi
  echo "RESULTADO: VERMELHO"; exit 1
fi

suite "$SQL_REAL" "CONTROLE"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ] || { echo "CONTROLE VERMELHO — falsificação sem linha de base"; exit 1; }

# `nome:ASSERT` — o assert que TEM de ficar vermelho, pelo resultado errado ESPERADO (frag_de).
# Fora da lista, por construção (medido 2026-12-20): tirar a checagem de congelamento do guarda_evento
# (F5), ou dela E da RPC (F3), segue VERDE — todo evento materializa no item, e o guarda_item do 1.3
# recusa o UPDATE do item de NF congelada (REC20). São camadas redundantes; a final é a do 1.3.
# Sabotagem de CORPO de função neutraliza o pin md5 do PRE/PÓS (senão o PÓS pegaria tudo como A00 e a
# camada de comportamento não seria provada); `md5_pos_pega` prova que o PÓS pega sozinho.
SABOTAGENS="
pk_removida:I5
pk_e_releituras_removidas:X2
sem_materializacao:C1
cliente_escreve_coluna:I1e
cliente_status_livre:I1b
dono_sem_soma:I2
estorno_sem_saldo_lote:C11a
contagem_apaga_divergencia:C14b
estorno_total_pendente:C12b
sem_releitura_pos_trava:X5
replay_ignora_conferente:C4
evento_mutavel:I6a
fk_cascata:A00
grant_service_insert:A00
rls_eventos_aberta:R2
pos_policy_pega:A00
view_sem_security_invoker:A00
md5_pos_pega:A00
pre_sem_backfill:P1
anulado_entra:N2
estorno_sem_total:C11e
saldo_sem_conferir:C11g
revisao_sem_conferir:C11i3
anular_sem_trava_evento:N10
lapide_legivel:N6
id_mutavel:I8a
fk_update_sem_restrict:A00
"
frag_de() {
  case "$1" in
    pk_removida) echo "passou sem erro" ;;
    pk_e_releituras_removidas) echo "veio [registrado|" ;;
    sem_materializacao) echo "veio [registrado|0|pendente]" ;;
    cliente_escreve_coluna|cliente_status_livre|dono_sem_soma|evento_mutavel|replay_ignora_conferente|guarda_evento_sem_congelamento) echo "passou sem erro" ;;
    rpc_sem_congelamento) echo "passou sem erro" ;;
    estorno_sem_saldo_lote) echo "passou sem erro" ;;
    contagem_apaga_divergencia) echo "veio [registrado|2|conferido]" ;;
    estorno_total_pendente) echo "veio [registrado|0|pendente]" ;;
    sem_releitura_pos_trava) echo "conferencia congelada" ;;
    rls_eventos_aberta) echo "esperado [0], veio [1]" ;;
    pre_sem_backfill) echo "aplicou com contagem sem evento" ;;
    anular_sem_trava_evento) echo "esperado [e de outro item], veio []" ;;
    *) echo "passou sem erro" ;;
  esac
}
msg_a00() {
  case "$1" in
    fk_cascata|fk_update_sem_restrict) echo "POS FALHOU: FKs de nfe_conferencia_eventos" ;;
    grant_service_insert) echo "POS FALHOU: service_role com INSERT" ;;
    view_sem_security_invoker) echo "POS FALHOU: view nfe_conferencia_lotes sem security_invoker" ;;
    pos_policy_pega) echo "POS FALHOU: policies de nfe_conferencia_eventos" ;;
    md5_pos_pega) echo "POS FALHOU: public.registrar_contagem" ;;
    *) echo "" ;;
  esac
}
N=$'\n'
ancora_de() {
  ANC=""; SUB=""; ANC2=""; SUB2=""; ANC3=""; SUB3=""; NEUTRO_MD5=0
  case "$1" in
    pk_removida) ANC="  event_id uuid PRIMARY KEY,"; SUB="  event_id uuid NOT NULL,"
      ANC2="    ON CONFLICT (event_id) DO NOTHING;"; SUB2="    ;"; NEUTRO_MD5=1 ;;
    pk_e_releituras_removidas) ANC="  event_id uuid PRIMARY KEY,"; SUB="  event_id uuid NOT NULL,"
      ANC2="    ON CONFLICT (event_id) DO NOTHING;"; SUB2="    ;"
      ANC3="    SELECT * INTO v_ev FROM public.nfe_conferencia_eventos WHERE event_id = p_event_id;${N}    EXIT registro WHEN FOUND;${N}    IF v_status_nf"; SUB3="    IF v_status_nf"; NEUTRO_MD5=1 ;;
    sem_materializacao) ANC="  UPDATE public.nfe_recebimento_itens${N}     SET quantidade_conferida = v_total::integer, status_item = v_status_item${N}   WHERE id = NEW.nfe_recebimento_item_id;"; SUB="  PERFORM 1;"
      ANC2="  IF v_status_nf = 'pendente' THEN${N}    UPDATE public.nfe_recebimentos SET status = 'em_conferencia' WHERE id = NEW.nfe_recebimento_id;"; SUB2="  IF false THEN${N}    PERFORM 1;"; NEUTRO_MD5=1 ;;
    cliente_escreve_coluna) ANC="    IF v_cliente THEN${N}      RAISE EXCEPTION 'a contagem so muda por evento"; SUB="    IF false THEN${N}      RAISE EXCEPTION 'a contagem so muda por evento"; NEUTRO_MD5=1 ;;
    revisao_sem_conferir) ANC="      IF p_revisao_vista IS NULL OR p_revisao_vista IS DISTINCT FROM v_revisao_agora THEN"; SUB="      IF false THEN"; NEUTRO_MD5=1 ;;
    saldo_sem_conferir) ANC="      IF p_saldo_visto IS NULL OR p_saldo_visto IS DISTINCT FROM v_saldo_agora THEN"; SUB="      IF false THEN"; NEUTRO_MD5=1 ;;
    estorno_sem_total) ANC="    IF p_quantidade < 0 AND (p_total_visto IS NULL OR p_total_visto IS DISTINCT FROM v_total_agora) THEN"; SUB="    IF false THEN"; NEUTRO_MD5=1 ;;
    anular_sem_trava_evento) ANC="  PERFORM pg_advisory_xact_lock(hashtextextended('nfe_conferencia_evento:' || p_event_id::text, 0));${N}"; SUB=""; NEUTRO_MD5=1 ;;
    anulado_entra) ANC="  IF EXISTS (SELECT 1 FROM public.nfe_conferencia_eventos_anulados a WHERE a.event_id = NEW.event_id) THEN"; SUB="  IF false THEN"; NEUTRO_MD5=1 ;;
    lapide_legivel) ANC="REVOKE ALL ON public.nfe_conferencia_eventos_anulados FROM PUBLIC, anon, authenticated, service_role;"; SUB="REVOKE ALL ON public.nfe_conferencia_eventos_anulados FROM PUBLIC, anon, authenticated, service_role;${N}GRANT SELECT ON public.nfe_conferencia_eventos_anulados TO authenticated;${N}DROP POLICY IF EXISTS lapide_aberta ON public.nfe_conferencia_eventos_anulados;${N}CREATE POLICY lapide_aberta ON public.nfe_conferencia_eventos_anulados FOR SELECT TO authenticated USING (true);"; ANC2="    IF has_table_privilege(r.papel, 'public.nfe_conferencia_eventos_anulados', r.priv) THEN"; SUB2="    IF false THEN" ;;
    id_mutavel) ANC="  IF NEW.id IS DISTINCT FROM OLD.id THEN"; SUB="  IF false THEN"; NEUTRO_MD5=1 ;;
    fk_update_sem_restrict) ANC="REFERENCES public.nfe_recebimento_itens(id) ON DELETE RESTRICT ON UPDATE RESTRICT,"; SUB="REFERENCES public.nfe_recebimento_itens(id) ON DELETE RESTRICT," ;;
    cliente_status_livre) ANC="  IF v_cliente AND NEW.status_item IS DISTINCT FROM OLD.status_item AND NEW.status_item IS DISTINCT FROM 'divergencia' THEN"; SUB="  IF false THEN"; NEUTRO_MD5=1 ;;
    dono_sem_soma) ANC="    IF NEW.quantidade_conferida IS DISTINCT FROM v_soma THEN"; SUB="    IF false THEN"; NEUTRO_MD5=1 ;;
    estorno_sem_saldo_lote) ANC="  IF v_lote_saldo < 0 THEN"; SUB="  IF false THEN"; NEUTRO_MD5=1 ;;
    contagem_apaga_divergencia) ANC="    WHEN v_status_item = 'divergencia' THEN 'divergencia'${N}"; SUB=""; NEUTRO_MD5=1 ;;
    estorno_total_pendente) ANC="    WHEN v_total = v_esperada THEN 'conferido'${N}"; SUB="    WHEN v_total = v_esperada THEN 'conferido'${N}    WHEN v_total = 0 THEN 'pendente'${N}"; NEUTRO_MD5=1 ;;
    sem_releitura_pos_trava) ANC="    SELECT * INTO v_ev FROM public.nfe_conferencia_eventos WHERE event_id = p_event_id;${N}    EXIT registro WHEN FOUND;${N}    IF v_status_nf"; SUB="    IF v_status_nf"; NEUTRO_MD5=1 ;;
    replay_ignora_conferente) ANC="     OR v_ev.metodo_leitura IS DISTINCT FROM v_metodo${N}     OR v_ev.conferente_id IS DISTINCT FROM v_uid THEN"; SUB="     OR v_ev.metodo_leitura IS DISTINCT FROM v_metodo THEN"; NEUTRO_MD5=1 ;;
    guarda_evento_sem_congelamento) ANC="  IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN"; SUB="  IF false THEN"; NEUTRO_MD5=1 ;;
    rpc_sem_congelamento) ANC="    IF v_status_nf IS NULL OR v_status_nf NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN"; SUB="    IF false THEN"
      ANC2="  IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN"; SUB2="  IF false THEN"; NEUTRO_MD5=1 ;;
    evento_mutavel) ANC="  IF TG_OP IN ('UPDATE', 'DELETE') THEN"; SUB="  IF TG_OP = 'DELETE' THEN"
      ANC2="  SELECT i.nfe_recebimento_id, n.status, n.efetivacao_lock_at INTO v_nfe_item, v_status, v_lock"; SUB2="  IF TG_OP = 'UPDATE' THEN RETURN NEW; END IF;${N}  SELECT i.nfe_recebimento_id, n.status, n.efetivacao_lock_at INTO v_nfe_item, v_status, v_lock"; NEUTRO_MD5=1 ;;
    fk_cascata) ANC="REFERENCES public.nfe_recebimento_itens(id) ON DELETE RESTRICT ON UPDATE RESTRICT,"; SUB="REFERENCES public.nfe_recebimento_itens(id) ON DELETE CASCADE ON UPDATE RESTRICT," ;;
    grant_service_insert) ANC="GRANT SELECT ON public.nfe_conferencia_eventos TO authenticated, service_role;"; SUB="GRANT SELECT ON public.nfe_conferencia_eventos TO authenticated, service_role;${N}GRANT INSERT ON public.nfe_conferencia_eventos TO service_role;" ;;
    rls_eventos_aberta) ANC="  USING (public.recebimento_pode_nfe(nfe_recebimento_id));${N}DROP POLICY IF EXISTS receb_eventos_service_select"; SUB="  USING (public.recebimento_pode_nfe(nfe_recebimento_id) OR true);${N}DROP POLICY IF EXISTS receb_eventos_service_select"
      ANC2="AND p.roles = '{authenticated}' AND p.qual = 'recebimento_pode_nfe(nfe_recebimento_id)')"; SUB2="AND p.roles = '{authenticated}')" ;;
    pos_policy_pega) ANC="  USING (public.recebimento_pode_nfe(nfe_recebimento_id));${N}DROP POLICY IF EXISTS receb_eventos_service_select"; SUB="  USING (public.recebimento_pode_nfe(nfe_recebimento_id) OR true);${N}DROP POLICY IF EXISTS receb_eventos_service_select" ;;
    view_sem_security_invoker) ANC="CREATE OR REPLACE VIEW public.nfe_conferencia_lotes WITH (security_invoker = on) AS"; SUB="CREATE OR REPLACE VIEW public.nfe_conferencia_lotes AS" ;;
    md5_pos_pega) ANC="'registrar contagem exige staff'"; SUB="'registrar contagem exige staff!'"; NEUTRO_MD5=pre ;;
    pre_sem_backfill) ANC="      RAISE EXCEPTION 'PRE FALHOU: há item com contagem ≠ 0 sem evento — precisa de backfill antes';"; SUB="      RAISE NOTICE 'pre desligado';" ;;
    *) echo "INFRA: sabotagem desconhecida $1"; exit 3 ;;
  esac
}
troca() { # <arq> <âncora> <substituto> <rótulo> — exige âncora ÚNICA
  [ "$(ANC="$2" perl -0ne 'my $n = () = /\Q$ENV{ANC}\E/g; print $n' "$1")" = 1 ] || { echo "INFRA: âncora '$4' não existe ou não é única"; exit 3; }
  ANC="$2" SUB="$3" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$1"
}
VERM=0; FALS=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; alvo="${par##*:}"
  esp="$WORK/espelho-$s.sql"; log="$WORK/sabotagem-$s.log"
  ancora_de "$s"
  cp "$SQL_REAL" "$esp"
  troca "$esp" "$ANC" "$SUB" "$s"
  [ -n "$ANC2" ] && troca "$esp" "$ANC2" "$SUB2" "$s/2"
  [ -n "$ANC3" ] && troca "$esp" "$ANC3" "$SUB3" "$s/3"
  cmp -s "$esp" "$SQL_REAL" && { echo "INFRA: sabotagem '$s' não mudou o arquivo"; exit 3; }
  if [ "$NEUTRO_MD5" = 1 ] || [ "$NEUTRO_MD5" = pre ]; then troca "$esp" "$MD5_PRE" "    IF false THEN" "$s/md5-pre"; fi
  if [ "$NEUTRO_MD5" = 1 ]; then troca "$esp" "$MD5_POS" "    IF false THEN" "$s/md5-pos"; fi
  suite "$esp" "SABOTAGEM $s (alvo $alvo)" >"$log" 2>&1 || true
  if [ "$alvo" = A00 ]; then
    m="$(msg_a00 "$s")"
    if grep -q "FAIL A00" "$log" && grep -qF -- "$m" "$log"; then VERM=$((VERM+1)); echo "  vermelha  $s → A00 ($m)"
    else FALS=$((FALS+1)); echo "  FALHOU    $s — A00 não ficou vermelho pela mensagem do PÓS: $(grep 'FAIL A00' "$log" | cut -c1-220)"; fi
  elif grep "FAIL $alvo " "$log" | grep -qF -- "$(frag_de "$s")"; then VERM=$((VERM+1)); echo "  vermelha  $s → $alvo ($(frag_de "$s"))"
  elif grep -q "FAIL $alvo " "$log"; then FALS=$((FALS+1)); echo "  FALHOU    $s — $alvo vermelho por OUTRA causa: $(grep "FAIL $alvo " "$log" | cut -c1-220)"
  elif grep -q "  ok   $alvo " "$log"; then FALS=$((FALS+1)); echo "  FALHOU    $s — $alvo seguiu verde"
  else FALS=$((FALS+1)); echo "  INFRA     $s — $alvo não rodou ($(grep -c 'FAIL A00' "$log") A00): $(grep -m1 FAIL "$log" | cut -c1-200)"; fi
done
echo "SABOTAGENS: $VERM vermelhas / $FALS falhas"
[ "$FALS" -eq 0 ] && [ "$VERM" -gt 0 ] || exit 1
echo "RESULTADO: FALSIFICAÇÃO VERDE"
