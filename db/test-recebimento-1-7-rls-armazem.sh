#!/usr/bin/env bash
# test-recebimento-1-7-rls-armazem.sh — prova EXECUTADA do PR 1.7 do Recebimento
# (db/2026-12-19-recebimento-1-7-rls-armazem.sql). Money-path (estoque/fiscal) + autorização.
#
# PG17 descartável com o schema da PROD (psql-ro 2026-12-19: policies de staff com os NOMES da prod,
# default privileges do Supabase que dão EXECUTE/ALL a anon), aplica o 1.3 REAL (pré-requisito: o
# finalizar_conferencia e os triggers de congelamento) e o 1.7 REAL 2×. Prova, sob SET ROLE
# authenticated + GUC request.jwt.claim.sub:
#   · A — aplica 2× (idempotente), PRE e PÓS; a semente dá ao employee existente todo armazém ATIVO;
#   · R — leitura: master vê tudo; employee vê só NF/itens/lotes do armazém vinculado; employee sem
#     vínculo, customer e anon veem 0; service_role (edges) vê tudo;
#   · W — escrita: INSERT/UPDATE/DELETE fora do armazém recusados (42501) ou sem efeito (0 linhas);
#     dentro do armazém, funciona;
#   · F — finalizar_conferencia (SECURITY DEFINER) recusa NF de armazém sem vínculo (42501);
#   · V — o vínculo: cada um vê o seu, só master concede, anon sem acesso, helper fechado a anon;
#   · P — PRE aborta com policy desconhecida e com finalizar de outro corpo.
# --falsificar: controle verde + sabotagens num ESPELHO em tmp, cada uma exigindo VERMELHO no assert
# específico pelo resultado errado esperado. Exit: 0 verde · 1 vermelho · 3 infra.
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8 (CLAUDE.md, #1483).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-19-recebimento-1-7-rls-armazem.sql"
SQL_13="$REPO_ROOT/db/2026-12-19-recebimento-1-3-conferencia-congelada.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5497}"
SLUG="recebimento-1-7-rls"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
[ -f "$SQL_REAL" ] || { echo "INFRA: ausente $SQL_REAL"; exit 3; }
[ -f "$SQL_13" ] || { echo "INFRA: ausente $SQL_13"; exit 3; }
# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null

DBN="prove"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DBN" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

# ── a prod (psql-ro 2026-12-19) ──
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
  omie_nfe_id bigint,
  omie_id_receb bigint,
  chave_acesso varchar,
  conferente_id uuid,
  conferido_at timestamptz,
  efetivado_at timestamptz,
  observacoes text,
  alterar_recebimento_ok boolean DEFAULT false,
  alterar_etapa_ok boolean DEFAULT false,
  concluir_recebimento_ok boolean DEFAULT false,
  efetivacao_erro text,
  efetivacao_tentativas integer DEFAULT 0,
  efetivacao_lock_at timestamptz
);
CREATE TABLE public.nfe_recebimento_itens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  sequencia integer NOT NULL,
  quantidade_conferida integer NOT NULL DEFAULT 0,
  quantidade_esperada integer,
  status_item varchar NOT NULL DEFAULT 'pendente',
  observacao_divergencia text
);
CREATE TABLE public.nfe_lotes_escaneados (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_item_id uuid NOT NULL REFERENCES public.nfe_recebimento_itens(id) ON DELETE CASCADE,
  numero_lote varchar
);
CREATE TABLE public.nfe_efetivacao_tentativas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  tentativa integer NOT NULL,
  operacao text NOT NULL,
  sucesso boolean,
  erro text,
  created_at timestamptz NOT NULL DEFAULT now(),
  fase text NOT NULL DEFAULT 'resultado',
  detalhe jsonb,
  executado_por uuid,
  versao text,
  CONSTRAINT nfe_efetivacao_tentativas_fase_sucesso_check
    CHECK (fase IN ('intencao', 'resultado') AND ((fase = 'intencao') = (sucesso IS NULL)))
);
DO $rls$
DECLARE r record;
BEGIN
  -- As policies da PROD, com os NOMES da prod (o PRE do 1.7 os confere).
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
  ('00000000-0000-0000-0000-0000000000b0', 'OB', 'Oben', true),
  ('00000000-0000-0000-0000-0000000000ff', 'XX', 'Inativo', false);
INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-00000000000a'), ('00000000-0000-0000-0000-0000000000e1'),
  ('00000000-0000-0000-0000-0000000000e2'), ('00000000-0000-0000-0000-0000000000e3'),
  ('00000000-0000-0000-0000-0000000000c1');
-- Antes do 1.7: o master e o employee de hoje (E1). E2/E3 nascem DEPOIS (employee novo).
INSERT INTO public.user_roles VALUES ('00000000-0000-0000-0000-00000000000a', 'master'),
  ('00000000-0000-0000-0000-0000000000e1', 'employee'), ('00000000-0000-0000-0000-0000000000c1', 'customer');
SQL

PASS=0; FAIL=0; FALHAS=""
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); FALHAS="$FALHAS $1"; echo "  FAIL $1 — $2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1" "esperado [$3], veio [$2]"; fi; }
MS="00000000-0000-0000-0000-00000000000a"; E1="00000000-0000-0000-0000-0000000000e1"
E2="00000000-0000-0000-0000-0000000000e2"; E3="00000000-0000-0000-0000-0000000000e3"; CU="00000000-0000-0000-0000-0000000000c1"
WCC="00000000-0000-0000-0000-0000000000cc"; WOB="00000000-0000-0000-0000-0000000000b0"
NCC="00000000-0000-0000-0000-000000000c01"; NOB="00000000-0000-0000-0000-000000000b01"
ICC="00000000-0000-0000-0000-000000000c11"; IOB="00000000-0000-0000-0000-000000000b11"
LCC="00000000-0000-0000-0000-000000000c21"; LOB="00000000-0000-0000-0000-000000000b21"
como() { # <papel> <uid|-> <sql> — roda como o papel (o JWT do PostgREST vira o GUC do sub)
  local pre="SET ROLE $1;"
  [ "$2" != "-" ] && pre="$pre SET request.jwt.claim.sub = '$2';"
  Pq -c "$pre $3" 2>&1 || true
}
# Negativo: passa só com a SQLSTATE ESPERADA (outra qualquer, ou nenhuma, = vermelho).
espera() { # <id> <papel> <uid|-> <sqlstate> <sql>
  local out pre="SET ROLE $2;"
  [ "$3" != "-" ] && pre="$pre SET request.jwt.claim.sub = '$3';"
  out="$(P -tA -c "$pre DO \$t\$ BEGIN $5; RAISE EXCEPTION USING ERRCODE = 'ZZ999', MESSAGE = 'passou sem erro'; EXCEPTION WHEN SQLSTATE '$4' THEN RAISE NOTICE 'pegou-o-esperado'; END \$t\$" 2>&1 || true)"
  case "$out" in *pegou-o-esperado*) ok "$1 (SQLSTATE $4)";; *) bad "$1" "esperava SQLSTATE $4: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)";; esac
}
# Linhas afetadas por um UPDATE/DELETE sob RLS (recusa por RLS = 0 linhas, sem erro).
afeta() { # <papel> <uid> <dml sem RETURNING>
  como "$1" "$2" "WITH x AS ($3 RETURNING 1) SELECT count(*) FROM x"
}

suite() { # <arquivo sql> <rótulo>
  local SQL="$1" ROT="$2" out
  PASS=0; FAIL=0; FALHAS=""
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q -f "$WORK/prereq.sql" >/dev/null
  P -q -1 -f "$SQL_13" >/dev/null 2>&1 || { echo "INFRA: o 1.3 (pré-requisito) não aplicou"; exit 3; }
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") · LC_ALL=$LC_ALL ═══"

  if P -q -1 -f "$SQL" >"$WORK/a1.log" 2>&1 && P -q -1 -f "$SQL" >"$WORK/a2.log" 2>&1; then
    ok "A00 aplica 2× (idempotente) com PRE e PÓS"
  else
    bad "A00" "apply falhou: $(cat "$WORK/a1.log" "$WORK/a2.log" | grep -v -e NOTICE -e "^CONTEXT" | tr '\n' ' ' | cut -c1-300)"
    echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"; return
  fi
  eq "A01 semente: employee de hoje com os 2 armazéns ATIVOS (o inativo fica de fora)" \
    "$(Pq -c "SELECT count(*) FROM recebimento_staff_armazens WHERE user_id = '$E1'")" "2"

  # ── dados: employee NOVO (E2, E3) depois do 1.7; master concede só OB ao E2 ──
  P -q -c "INSERT INTO user_roles VALUES ('$E2', 'employee'), ('$E3', 'employee')" >/dev/null
  eq "V1 master concede vínculo (OB ao E2)" \
    "$(como authenticated "$MS" "WITH x AS (INSERT INTO recebimento_staff_armazens (user_id, warehouse_id, concedido_por) VALUES ('$E2', '$WOB', '$MS') RETURNING 1) SELECT count(*) FROM x")" "1"
  P -q -c "INSERT INTO nfe_recebimentos (id, warehouse_id, status) VALUES ('$NCC', '$WCC', 'em_conferencia'), ('$NOB', '$WOB', 'em_conferencia')" >/dev/null
  P -q -c "INSERT INTO nfe_recebimento_itens (id, nfe_recebimento_id, sequencia, quantidade_esperada, quantidade_conferida, status_item) VALUES ('$ICC', '$NCC', 1, 2, 2, 'conferido'), ('$IOB', '$NOB', 1, 2, 2, 'conferido')" >/dev/null
  P -q -c "INSERT INTO nfe_lotes_escaneados (id, nfe_recebimento_item_id, numero_lote) VALUES ('$LCC', '$ICC', 'L1'), ('$LOB', '$IOB', 'L2')" >/dev/null

  # ── R: leitura ──
  eq "R1a master vê as 2 NFs" "$(como authenticated "$MS" "SELECT count(*) FROM nfe_recebimentos")" "2"
  eq "R1b master vê os 2 itens" "$(como authenticated "$MS" "SELECT count(*) FROM nfe_recebimento_itens")" "2"
  eq "R1c master vê os 2 lotes" "$(como authenticated "$MS" "SELECT count(*) FROM nfe_lotes_escaneados")" "2"
  eq "R2 employee de hoje (semente) vê as 2 NFs" "$(como authenticated "$E1" "SELECT count(*) FROM nfe_recebimentos")" "2"
  eq "R3a employee com OB vê só a NF de OB" "$(como authenticated "$E2" "SELECT count(*) FROM nfe_recebimentos")" "1"
  eq "R3b employee com OB vê só o item de OB" "$(como authenticated "$E2" "SELECT string_agg(id::text, ',') FROM nfe_recebimento_itens")" "$IOB"
  eq "R3c employee com OB vê só o lote de OB" "$(como authenticated "$E2" "SELECT string_agg(id::text, ',') FROM nfe_lotes_escaneados")" "$LOB"
  eq "R3d embed NF→itens: a NF visível traz o item (a tela não lê 'itens não carregados')" \
    "$(como authenticated "$E2" "SELECT count(*) FROM nfe_recebimentos n JOIN nfe_recebimento_itens i ON i.nfe_recebimento_id = n.id")" "1"
  eq "R4a employee sem vínculo: 0 NFs" "$(como authenticated "$E3" "SELECT count(*) FROM nfe_recebimentos")" "0"
  eq "R4b employee sem vínculo: 0 itens" "$(como authenticated "$E3" "SELECT count(*) FROM nfe_recebimento_itens")" "0"
  eq "R4c employee sem vínculo: 0 lotes" "$(como authenticated "$E3" "SELECT count(*) FROM nfe_lotes_escaneados")" "0"
  eq "R5 customer: 0 itens" "$(como authenticated "$CU" "SELECT count(*) FROM nfe_recebimento_itens")" "0"
  eq "R6 anon: 0 itens" "$(como anon - "SELECT count(*) FROM nfe_recebimento_itens")" "0"
  eq "R7 service_role (edges) vê os 2 itens" "$(como service_role - "SELECT count(*) FROM nfe_recebimento_itens")" "2"

  # ── W: escrita ──
  eq "W1 UPDATE de item de CC pelo employee de OB: 0 linhas" \
    "$(afeta authenticated "$E2" "UPDATE nfe_recebimento_itens SET observacao_divergencia = 'x' WHERE id = '$ICC'")" "0"
  espera "W2 INSERT de item na NF de CC pelo employee de OB" authenticated "$E2" 42501 \
    "INSERT INTO nfe_recebimento_itens (nfe_recebimento_id, sequencia) VALUES ('$NCC', 9)"
  espera "W3 INSERT de lote no item de CC pelo employee de OB" authenticated "$E2" 42501 \
    "INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote) VALUES ('$ICC', 'L9')"
  espera "W5 INSERT de NF em CC pelo employee de OB" authenticated "$E2" 42501 \
    "INSERT INTO nfe_recebimentos (warehouse_id, status) VALUES ('$WCC', 'pendente')"
  eq "W6 INSERT de NF em OB pelo employee de OB funciona" \
    "$(como authenticated "$E2" "WITH x AS (INSERT INTO nfe_recebimentos (warehouse_id, status) VALUES ('$WOB', 'pendente') RETURNING 1) SELECT count(*) FROM x")" "1"
  eq "W7 UPDATE do item de OB pelo employee de OB: 1 linha" \
    "$(afeta authenticated "$E2" "UPDATE nfe_recebimento_itens SET observacao_divergencia = 'ok' WHERE id = '$IOB'")" "1"
  eq "W9 UPDATE de lote de CC pelo employee de OB: 0 linhas" \
    "$(afeta authenticated "$E2" "UPDATE nfe_lotes_escaneados SET numero_lote = 'x' WHERE id = '$LCC'")" "0"
  eq "W10 UPDATE da NF de CC pelo employee de OB: 0 linhas" \
    "$(afeta authenticated "$E2" "UPDATE nfe_recebimentos SET observacoes = 'x' WHERE id = '$NCC'")" "0"

  # ── V: o vínculo ──
  eq "V2 employee vê só o próprio vínculo" "$(como authenticated "$E2" "SELECT count(*) FROM recebimento_staff_armazens")" "1"
  espera "V3 employee não se concede armazém" authenticated "$E2" 42501 \
    "INSERT INTO recebimento_staff_armazens (user_id, warehouse_id) VALUES ('$E2', '$WCC')"
  eq "V4 employee não apaga o próprio vínculo: 0 linhas" \
    "$(afeta authenticated "$E2" "DELETE FROM recebimento_staff_armazens WHERE user_id = '$E2'")" "0"
  espera "V5 employee não altera vínculo (sem GRANT de UPDATE)" authenticated "$E2" 42501 \
    "UPDATE recebimento_staff_armazens SET warehouse_id = '$WCC' WHERE user_id = '$E2'"
  espera "V6 anon não lê o vínculo" anon - 42501 "PERFORM count(*) FROM recebimento_staff_armazens"
  espera "V7 anon não executa o helper" anon - 42501 "PERFORM recebimento_pode_armazem('$WOB')"
  eq "V8 helper: employee com OB, em CC → false" "$(como authenticated "$E2" "SELECT recebimento_pode_armazem('$WCC')")" "f"
  eq "V9 helper: sem identidade → false" "$(como authenticated - "SELECT recebimento_pode_armazem('$WOB')")" "f"

  # ── F: finalizar_conferencia (SECURITY DEFINER) ──
  espera "F1 employee de OB não finaliza NF de CC" authenticated "$E2" 42501 "PERFORM finalizar_conferencia('$NCC', 'conferido')"
  espera "F2 employee sem vínculo não finaliza NF de OB" authenticated "$E3" 42501 "PERFORM finalizar_conferencia('$NOB', 'conferido')"
  eq "F3 employee de OB finaliza a NF de OB" "$(como authenticated "$E2" "SELECT finalizar_conferencia('$NOB', 'conferido')")" "conferido"
  eq "F4 o employee de hoje (semente) finaliza a NF de CC" "$(como authenticated "$E1" "SELECT finalizar_conferencia('$NCC', 'conferido')")" "conferido"

  # ── W8 por último (apaga): DELETE de item de CC pelo employee de OB → 0 linhas ──
  P -q -c "INSERT INTO nfe_recebimentos (id, warehouse_id, status) VALUES ('00000000-0000-0000-0000-000000000c02', '$WCC', 'em_conferencia')" >/dev/null
  P -q -c "INSERT INTO nfe_recebimento_itens (id, nfe_recebimento_id, sequencia) VALUES ('00000000-0000-0000-0000-000000000c12', '00000000-0000-0000-0000-000000000c02', 1)" >/dev/null
  eq "W8 DELETE de item de CC pelo employee de OB: 0 linhas" \
    "$(afeta authenticated "$E2" "DELETE FROM nfe_recebimento_itens WHERE id = '00000000-0000-0000-0000-000000000c12'")" "0"

  # ── P: o PRE ──
  P -q -c "CREATE POLICY rogue ON nfe_recebimento_itens FOR SELECT TO authenticated USING (true)" >/dev/null
  out="$(P -q -1 -f "$SQL" 2>&1 || true)"
  case "$out" in *"PRE FALHOU: policy desconhecida"*) ok "P1 PRE aborta com policy desconhecida";; *) bad "P1" "aplicou com policy desconhecida ou falhou por outra causa: $(printf '%s' "$out" | grep -v NOTICE | tr '\n' ' ' | cut -c1-160)";; esac
  P -q -c "DROP POLICY rogue ON nfe_recebimento_itens" >/dev/null
  P -q -c "CREATE OR REPLACE FUNCTION finalizar_conferencia(p_nfe_id uuid, p_desfecho_esperado text DEFAULT NULL) RETURNS text LANGUAGE sql AS 'SELECT ''outro''::text'" >/dev/null
  out="$(P -q -1 -f "$SQL" 2>&1 || true)"
  case "$out" in *"PRE FALHOU: finalizar_conferencia"*) ok "P2 PRE aborta com finalizar de outro corpo";; *) bad "P2" "aplicou sobre função de outro corpo ou falhou por outra causa: $(printf '%s' "$out" | grep -v NOTICE | tr '\n' ' ' | cut -c1-160)";; esac

  echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"
}

if [ "$MODO" = normal ]; then
  suite "$SQL_REAL" "REAL"
  echo "PASS=$PASS FAIL=$FAIL"
  if [ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]; then echo "RESULTADO: VERDE"; exit 0; fi
  echo "RESULTADO: VERMELHO"; exit 1
fi

suite "$SQL_REAL" "CONTROLE"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ] || { echo "CONTROLE VERMELHO — falsificação sem linha de base"; exit 1; }

# `nome:ASSERT` — o assert que TEM de ficar vermelho, pelo resultado errado ESPERADO (frag_de). Toda
# policy sabotada mantém o texto do helper (`… OR true`): o PÓS (que só confere a presença do helper)
# não a pega, e quem tem de pegar é o assert de RLS. `pos_*` provam que o PÓS pega sozinho.
# UPDATE/DELETE com WHERE também passam pela policy de SELECT (PG): abrir só a de UPDATE/DELETE segue
# verde porque a SELECT segura (medido 2026-12-19). As sabotagens `*_update_aberto`/`*_delete_aberto`
# abrem a SELECT JUNTO (ANC2/SUB2): assim só a policy de escrita segura — e ela tem de morder.
SABOTAGENS="
vinculo_ignora_armazem:R3a
nf_select_aberta:R4a
itens_select_aberta:R4b
lotes_select_aberta:R4c
itens_insert_aberto:W2
lotes_insert_aberto:W3
nf_insert_aberto:W5
itens_update_aberto:W1
lotes_update_aberto:W9
nf_update_aberto:W10
itens_delete_aberto:W8
rpc_sem_armazem:F1
vinculo_insert_livre:V3
vinculo_select_livre:V2
semente_inclui_inativo:A01
md5_pos_pega:A00
pos_policy_sem_recorte:A00
helper_anon:A00
vinculo_grants_abertos:A00
semente_ausente:A00
pre_sem_policy:P1
pre_sem_md5:P2
"
frag_de() {
  case "$1" in
    vinculo_ignora_armazem) echo "esperado [1], veio [2]" ;;
    nf_select_aberta|itens_select_aberta|lotes_select_aberta) echo "esperado [0], veio [2]" ;;
    itens_update_aberto|lotes_update_aberto|nf_update_aberto|itens_delete_aberto) echo "esperado [0], veio [1]" ;;
    vinculo_select_livre) echo "esperado [1], veio [3]" ;;
    semente_inclui_inativo) echo "esperado [2], veio [3]" ;;
    pre_sem_policy) echo "aplicou com policy desconhecida" ;;
    pre_sem_md5) echo "aplicou sobre" ;;
    *) echo "passou sem erro" ;;
  esac
}
msg_a00() {
  case "$1" in
    md5_pos_pega) echo "POS FALHOU: finalizar_conferencia sem o corpo deste arquivo" ;;
    pos_policy_sem_recorte) echo "POS FALHOU: policy receb_armazem_itens_select de nfe_recebimento_itens sem o recorte" ;;
    helper_anon) echo "POS FALHOU: EXECUTE de public.recebimento_pode_armazem(uuid)" ;;
    vinculo_grants_abertos) echo "POS FALHOU: recebimento_staff_armazens sem RLS ou com grant indevido" ;;
    semente_ausente) echo "POS FALHOU: employee sem vínculo com armazém ativo" ;;
    *) echo "" ;;
  esac
}
MD5_PRE="  IF v_md5 IS NULL OR v_md5 NOT IN ("
MD5_POS="     IS DISTINCT FROM 'e5a9c0fa9041cdcb1e530777c4d59188' THEN"
N=$'\n'
ancora_de() {
  ANC=""; SUB=""; ANC2=""; SUB2=""; NEUTRO_MD5=0
  local SI="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id));" SIo="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id) OR true);"
  local SL="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_item(nfe_recebimento_item_id));" SLo="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_item(nfe_recebimento_item_id) OR true);"
  local SN="  USING (public.recebimento_pode_armazem(warehouse_id));${N}CREATE POLICY receb_armazem_nf_insert" SNo="  USING (public.recebimento_pode_armazem(warehouse_id) OR true);${N}CREATE POLICY receb_armazem_nf_insert"
  case "$1" in
    vinculo_ignora_armazem) ANC="WHERE v.user_id = auth.uid() AND v.warehouse_id = p_warehouse)))"; SUB="WHERE v.user_id = auth.uid())))" ;;
    nf_select_aberta) ANC="  USING (public.recebimento_pode_armazem(warehouse_id));${N}CREATE POLICY receb_armazem_nf_insert"; SUB="  USING (public.recebimento_pode_armazem(warehouse_id) OR true);${N}CREATE POLICY receb_armazem_nf_insert" ;;
    itens_select_aberta) ANC="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id));"; SUB="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id) OR true);" ;;
    lotes_select_aberta) ANC="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_item(nfe_recebimento_item_id));"; SUB="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_item(nfe_recebimento_item_id) OR true);" ;;
    itens_insert_aberto) ANC="FOR INSERT TO authenticated${N}  WITH CHECK (public.recebimento_pode_nfe(nfe_recebimento_id));"; SUB="FOR INSERT TO authenticated${N}  WITH CHECK (public.recebimento_pode_nfe(nfe_recebimento_id) OR true);" ;;
    lotes_insert_aberto) ANC="FOR INSERT TO authenticated${N}  WITH CHECK (public.recebimento_pode_item(nfe_recebimento_item_id));"; SUB="FOR INSERT TO authenticated${N}  WITH CHECK (public.recebimento_pode_item(nfe_recebimento_item_id) OR true);" ;;
    nf_insert_aberto) ANC="FOR INSERT TO authenticated${N}  WITH CHECK (public.recebimento_pode_armazem(warehouse_id));"; SUB="FOR INSERT TO authenticated${N}  WITH CHECK (public.recebimento_pode_armazem(warehouse_id) OR true);" ;;
    itens_update_aberto) ANC="FOR UPDATE TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id))${N}  WITH CHECK (public.recebimento_pode_nfe(nfe_recebimento_id));"; SUB="FOR UPDATE TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id) OR true)${N}  WITH CHECK (public.recebimento_pode_nfe(nfe_recebimento_id) OR true);"; ANC2="$SI"; SUB2="$SIo" ;;
    lotes_update_aberto) ANC="FOR UPDATE TO authenticated${N}  USING (public.recebimento_pode_item(nfe_recebimento_item_id))${N}  WITH CHECK (public.recebimento_pode_item(nfe_recebimento_item_id));"; SUB="FOR UPDATE TO authenticated${N}  USING (public.recebimento_pode_item(nfe_recebimento_item_id) OR true)${N}  WITH CHECK (public.recebimento_pode_item(nfe_recebimento_item_id) OR true);"; ANC2="$SL"; SUB2="$SLo" ;;
    nf_update_aberto) ANC="FOR UPDATE TO authenticated${N}  USING (public.recebimento_pode_armazem(warehouse_id))${N}  WITH CHECK (public.recebimento_pode_armazem(warehouse_id));"; SUB="FOR UPDATE TO authenticated${N}  USING (public.recebimento_pode_armazem(warehouse_id) OR true)${N}  WITH CHECK (public.recebimento_pode_armazem(warehouse_id) OR true);"; ANC2="$SN"; SUB2="$SNo" ;;
    itens_delete_aberto) ANC="FOR DELETE TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id));"; SUB="FOR DELETE TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id) OR true);"; ANC2="$SI"; SUB2="$SIo" ;;
    rpc_sem_armazem) ANC="  IF NOT public.recebimento_pode_nfe(p_nfe_id) THEN"; SUB="  IF false THEN"; NEUTRO_MD5=1 ;;
    vinculo_insert_livre) ANC="  WITH CHECK ((SELECT public.has_role(auth.uid(), 'master'::public.app_role)));"; SUB="  WITH CHECK (true);" ;;
    vinculo_select_livre) ANC="  USING (user_id = (SELECT auth.uid()) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));"; SUB="  USING (true);" ;;
    semente_inclui_inativo) ANC=" WHERE ur.role = 'employee'::public.app_role AND w.is_active${N}ON CONFLICT DO NOTHING;"; SUB=" WHERE ur.role = 'employee'::public.app_role${N}ON CONFLICT DO NOTHING;" ;;
    md5_pos_pega) ANC="'finalizar conferencia exige vinculo com o armazem desta NF'"; SUB="'finalizar conferencia exige vinculo com o armazem desta NF!'"; NEUTRO_MD5=pre ;;
    pos_policy_sem_recorte) ANC="FOR SELECT TO authenticated${N}  USING (public.recebimento_pode_nfe(nfe_recebimento_id));"; SUB="FOR SELECT TO authenticated${N}  USING (true);" ;;
    helper_anon) ANC="REVOKE ALL ON FUNCTION public.recebimento_pode_armazem(uuid) FROM PUBLIC, anon;"; SUB="-- (revoke removido)" ;;
    vinculo_grants_abertos) ANC="REVOKE ALL ON public.recebimento_staff_armazens FROM PUBLIC, anon, authenticated;"; SUB="REVOKE ALL ON public.recebimento_staff_armazens FROM PUBLIC;" ;;
    semente_ausente) ANC=" WHERE ur.role = 'employee'::public.app_role AND w.is_active${N}ON CONFLICT DO NOTHING;"; SUB=" WHERE false${N}ON CONFLICT DO NOTHING;" ;;
    pre_sem_policy) ANC="    RAISE EXCEPTION 'PRE FALHOU: policy desconhecida em NF/itens/lotes — investigar antes';"; SUB="    RAISE NOTICE 'pre desligado';" ;;
    pre_sem_md5) ANC="$MD5_PRE"; SUB="  IF false AND v_md5 NOT IN (" ;;
    *) echo "INFRA: sabotagem desconhecida $1"; exit 3 ;;
  esac
}
VERM=0; FALS=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; alvo="${par##*:}"
  esp="$WORK/espelho-$s.sql"; log="$WORK/sabotagem-$s.log"
  ancora_de "$s"
  cp "$SQL_REAL" "$esp"
  [ "$(ANC="$ANC" perl -0ne 'my $n = () = /\Q$ENV{ANC}\E/g; print $n' "$esp")" = 1 ] || { echo "INFRA: âncora da sabotagem '$s' não existe ou não é única"; exit 3; }
  ANC="$ANC" SUB="$SUB" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  if [ -n "$ANC2" ]; then
    [ "$(ANC="$ANC2" perl -0ne 'my $n = () = /\Q$ENV{ANC}\E/g; print $n' "$esp")" = 1 ] || { echo "INFRA: âncora 2 da sabotagem '$s' não é única"; exit 3; }
    ANC="$ANC2" SUB="$SUB2" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  cmp -s "$esp" "$SQL_REAL" && { echo "INFRA: sabotagem '$s' não mudou o arquivo"; exit 3; }
  if [ "$NEUTRO_MD5" = 1 ] || [ "$NEUTRO_MD5" = pre ]; then
    ANC="$MD5_PRE" SUB="  IF false AND v_md5 NOT IN (" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  if [ "$NEUTRO_MD5" = 1 ]; then
    ANC="$MD5_POS" SUB="     IS NULL AND false THEN" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  suite "$esp" "SABOTAGEM $s (alvo $alvo)" >"$log" 2>&1 || true
  if [ "$alvo" = A00 ]; then
    m="$(msg_a00 "$s")"
    if grep -q "FAIL A00" "$log" && grep -qF -- "$m" "$log"; then VERM=$((VERM+1)); echo "  vermelha  $s → A00 ($m)"
    else FALS=$((FALS+1)); echo "  FALHOU    $s — A00 não ficou vermelho pela mensagem do PÓS"; fi
  elif grep "FAIL $alvo " "$log" | grep -qF -- "$(frag_de "$s")"; then VERM=$((VERM+1)); echo "  vermelha  $s → $alvo ($(frag_de "$s"))"
  elif grep -q "FAIL $alvo " "$log"; then FALS=$((FALS+1)); echo "  FALHOU    $s — $alvo vermelho por OUTRA causa: $(grep "FAIL $alvo " "$log" | cut -c1-200)"
  elif grep -q "  ok   $alvo " "$log"; then FALS=$((FALS+1)); echo "  FALHOU    $s — $alvo seguiu verde"
  else FALS=$((FALS+1)); echo "  INFRA     $s — $alvo não rodou ($(grep -c 'FAIL A00' "$log") A00)"; fi
done
echo "SABOTAGENS: $VERM vermelhas / $FALS falhas"
[ "$FALS" -eq 0 ] && [ "$VERM" -gt 0 ] || exit 1
echo "RESULTADO: FALSIFICAÇÃO VERDE"
