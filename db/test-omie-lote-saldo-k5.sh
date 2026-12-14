#!/usr/bin/env bash
# Prova PG17 da migration 20261214152016_omie_lote_saldo_k5_integridade (K5 opção A).
#
#   bash db/test-omie-lote-saldo-k5.sh > /tmp/k5.log 2>&1; echo "exit=$?"
#
# O que prova (migration REAL aplicada duas vezes, idempotência):
#   - a fixture reproduz o retrato do F1 (Oben: 60 listados, 43 lotes, 17 sem lote com estoque 0, cNumLote "1"
#     em todos, 6 vencidos com saldo, 1 de prazo 0, saldo fracionário) e a view devolve os números do F1;
#     a Colacor capturada com zero lotes (1010) sai "vazio", não "nao_capturado";
#   - empresa sem captura sai "nao_capturado" com numerador NULL (ausente ≠ zero);
#   - tolerância de 0,0005 (0,0004 passa, 0,001 viola); frescor (estoque de outro dia ⇒ L1 incomparável,
#     numerador NULL, nunca ok); campo ausente vira NULL e torna o item incomparável;
#   - L10 pega os dois lados (flag sem listagem, listagem com flag N) e trata flag nulo como incomparável;
#   - a função de troca: só service_role executa (42501 para authenticated/anon), empresa inválida 22023,
#     captura mais velha 55000, produto duplicado 23505, lote de produto não listado 23503, número ilegível
#     22P02 — e em toda recusa o snapshot ANTERIOR fica intacto;
#   - RLS: staff lê, customer não vê nada, anon é negado no grant, authenticated não escreve;
#     a view é security_invoker (customer não vê linha nenhuma).
#   - frescor: fronteira do dia em São Paulo com a sessão em UTC; a Oben não herda o carimbo da Colacor; run
#     'complete' com chunk falho (error_message) não vale; L4/L8/L10 usam flag e estoque do instante da captura,
#     inclusive do flag 'S' não listado; numerador NULL quando nada foi decidido (L5/L6 sem saldo conhecido).
#   - 10 sabotagens inline (S1..S10), cada uma exigindo o valor EXATO sob sabotagem, com controle verde ANTES e
#     restauração verde DEPOIS na mesma invocação.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5491}"
SLUG="omie-lote-k5"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
# Locale da prova (CI e falsificação rodam nos dois): PROVA_LOCALE=C (padrão) ou PROVA_LOCALE=pt_BR.UTF-8.
# Vale para o shell E para o cluster (initdb --locale) — antes o script forçava C e "rodar em pt_BR" não mudava nada.
PROVA_LOCALE="${PROVA_LOCALE:-C}"
export LC_ALL="$PROVA_LOCALE" LANG="$PROVA_LOCALE"
MIG="$REPO_ROOT/supabase/migrations/20261214152016_omie_lote_saldo_k5_integridade.sql"
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$PROVA_LOCALE" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c timezone=UTC" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
SQL

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

# ══ ZONA 1 — pré-requisitos (o que a migration lê e não cria) ══════════════════════════════════════
P -q <<'SQL'
DO $$ BEGIN CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master'); EXCEPTION WHEN duplicate_object THEN NULL; END $$;
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS
  $f$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $f$;
GRANT EXECUTE ON FUNCTION public.has_role(uuid, public.app_role) TO authenticated, anon;

CREATE TABLE public.omie_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  omie_codigo_produto bigint, omie_codigo_produto_integracao text, codigo text,
  account text DEFAULT 'oben', estoque numeric, metadata jsonb DEFAULT '{}'::jsonb,
  UNIQUE (omie_codigo_produto, account));
ALTER TABLE public.omie_products ENABLE ROW LEVEL SECURITY;
CREATE POLICY omie_products_select_staff ON public.omie_products FOR SELECT
  USING ((SELECT has_role((SELECT auth.uid()), 'master'::app_role) OR has_role((SELECT auth.uid()), 'employee'::app_role)));
GRANT SELECT ON public.omie_products TO authenticated, anon;
GRANT ALL ON public.omie_products TO service_role;

CREATE TABLE public.sync_reprocess_log (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), entity_type text, account text, status text,
  created_at timestamptz DEFAULT now(), duration_ms integer, error_message text, metadata jsonb);
GRANT ALL ON public.sync_reprocess_log TO service_role;

CREATE SCHEMA IF NOT EXISTS vault;
CREATE OR REPLACE FUNCTION cron.schedule(p_jobname text, p_schedule text, p_command text)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v_id bigint;
BEGIN
  SELECT jobid INTO v_id FROM cron.job WHERE jobname = p_jobname;
  IF v_id IS NULL THEN
    SELECT COALESCE(MAX(jobid),0)+1 INTO v_id FROM cron.job;
    INSERT INTO cron.job (jobid, jobname, schedule, command, active) VALUES (v_id, p_jobname, p_schedule, p_command, true);
  ELSE
    UPDATE cron.job SET schedule = p_schedule, command = p_command WHERE jobid = v_id;
  END IF;
  RETURN v_id;
END $$;
SQL

# ══ ZONA 2 — migration REAL, duas vezes (idempotência) ═════════════════════════════════════════════
if P -q -f "$MIG" >/dev/null 2>&1; then ok "migration aplica (1ª vez, com postcondição)"; else bad "migration NÃO aplicou"; P -f "$MIG"; exit 1; fi
if P -q -f "$MIG" >/dev/null 2>&1; then ok "migration re-aplica (idempotente)"; else bad "migration NÃO re-aplica"; fi
eq "cron agendado 1×, 09:15 UTC, timeout explícito" \
  "$(Pq -c "SELECT count(*) || '|' || max(schedule) || '|' || (bool_and(command LIKE '%timeout_milliseconds:=120000%'))::int FROM cron.job WHERE jobname='omie-sync-lotes-diario'")" "1|15 9 * * *|1"

# ══ ZONA 3 — seeds: fixture com o formato do F1 ════════════════════════════════════════════════════
# Produtos Oben 1001..1060 com flag S; 1001..1043 têm 1 lote; 1044..1060 sem lote e estoque 0.
# 2001..2010 com flag N. Colacor: 3001..3005 com flag N. fx_* é a "resposta do Omie" que a edge normalizaria.
STAFF=00000000-0000-0000-0000-00000000000a
CUST=00000000-0000-0000-0000-00000000000c
P -q <<SQL
INSERT INTO public.user_roles VALUES ('$STAFF', 'employee'), ('$CUST', 'customer');
CREATE TABLE public.fx_produtos (account text, n_cod_prod bigint, c_cod_produto text);
CREATE TABLE public.fx_lotes (account text, n_id_lote bigint, n_id_local bigint, n_cod_prod bigint, c_num_lote text,
  d_fabricacao text, d_validade text, n_quant_entrada text, n_quant_saida text, n_saldo_lote text,
  n_quant_reservada text, n_quant_disponivel text, c_cod_agregacao text, c_obs text);
GRANT ALL ON public.fx_produtos, public.fx_lotes TO service_role;

INSERT INTO public.fx_produtos SELECT 'oben', g, 'SKU' || g FROM generate_series(1001, 1060) g;
-- saldo: 1001 fracionário 1.62 (entrada 2.43 saída 0.81); 1002 com reservado 1; demais entrada 5 saída g%3.
INSERT INTO public.fx_lotes
SELECT 'oben', 9000000000 + g, 8686372976, g, '1',
       to_char(CASE WHEN g = 1043 THEN (now() AT TIME ZONE 'America/Sao_Paulo')::date + 50 ELSE DATE '2026-04-18' END, 'YYYY-MM-DD'),
       to_char(CASE WHEN g BETWEEN 1003 AND 1008 THEN (now() AT TIME ZONE 'America/Sao_Paulo')::date - (g - 1002) WHEN g = 1043 THEN (now() AT TIME ZONE 'America/Sao_Paulo')::date + 50 ELSE (now() AT TIME ZONE 'America/Sao_Paulo')::date + 200 END, 'YYYY-MM-DD'),
       CASE WHEN g = 1001 THEN '2.43' ELSE '5' END,
       CASE WHEN g = 1001 THEN '0.81' ELSE (g % 3)::text END,
       CASE WHEN g = 1001 THEN '1.62' ELSE (5 - g % 3)::text END,
       CASE WHEN g = 1002 THEN '1' ELSE '0' END,
       CASE WHEN g = 1001 THEN '1.62' WHEN g = 1002 THEN (5 - g % 3 - 1)::text ELSE (5 - g % 3)::text END,
       '', ''
  FROM generate_series(1001, 1043) g;

INSERT INTO public.omie_products (omie_codigo_produto, account, estoque, metadata)
SELECT g, 'oben', CASE WHEN g = 1001 THEN 1.62 WHEN g <= 1043 THEN 5 - g % 3 ELSE 0 END,
       jsonb_build_object('produto_lote', 'S', 'dias_validade_lote', 365)
  FROM generate_series(1001, 1060) g;
INSERT INTO public.omie_products (omie_codigo_produto, account, estoque, metadata)
SELECT g, 'oben', 3, jsonb_build_object('produto_lote', 'N', 'dias_validade_lote', 0) FROM generate_series(2001, 2010) g;
INSERT INTO public.omie_products (omie_codigo_produto, account, estoque, metadata)
SELECT g, 'colacor', 7, jsonb_build_object('produto_lote', 'N', 'dias_validade_lote', 0) FROM generate_series(3001, 3005) g;


-- "A edge": monta os arrays a partir de fx_* e chama a função como service_role.
-- Relógio VIRTUAL da prova: 12:00:01 de 15/06/2026 em SP (+1 s por captura). Nada depende do relógio real, então
-- a prova não muda de resultado se atravessar a meia-noite de SP (rodada 3 do Codex).
CREATE SEQUENCE public.fx_relogio;
GRANT USAGE ON SEQUENCE public.fx_relogio TO service_role;
CREATE FUNCTION public.fx_agora() RETURNS timestamptz LANGUAGE sql AS
  \$f\$ SELECT TIMESTAMPTZ '2026-06-15 15:00:00+00' + nextval('public.fx_relogio') * interval '1 second' \$f\$;
GRANT EXECUTE ON FUNCTION public.fx_agora() TO service_role;
CREATE FUNCTION public.fx_capturar(p_account text, p_capturado_em timestamptz DEFAULT public.fx_agora()) RETURNS jsonb
LANGUAGE sql AS \$f\$
  SELECT public.omie_lote_snapshot_substituir(
    p_account, gen_random_uuid(), p_capturado_em, 1,
    coalesce((SELECT jsonb_agg(jsonb_build_object('n_cod_prod', n_cod_prod, 'c_cod_produto', c_cod_produto, 'c_cod_int_prod', NULL))
                FROM public.fx_produtos WHERE account = p_account), '[]'::jsonb),
    coalesce((SELECT jsonb_agg(to_jsonb(l) - 'account') FROM public.fx_lotes l WHERE account = p_account), '[]'::jsonb),
    'prova');
\$f\$;
GRANT EXECUTE ON FUNCTION public.fx_capturar(text, timestamptz) TO service_role;
SQL

AS_SVC="SET ROLE service_role; SET test.role = 'service_role';"
AS_STAFF="SET test.uid = '$STAFF'; SET ROLE authenticated;"
AS_CUST="SET test.uid = '$CUST'; SET ROLE authenticated;"
view_de() { echo "SELECT string_agg(invariante || ':' || coalesce(numerador::text, 'NULL') || '/' || coalesce(denominador::text, 'NULL') || '/' || coalesce(incomparaveis::text, 'NULL') || '/' || situacao, ' ' ORDER BY ordem) FROM public.estoque_lote_integridade WHERE account = '$1'"; }
VIEW_OBEN="$(view_de oben)"
VIEW_COLACOR="$(view_de colacor)"

eq "cluster no locale da prova ($PROVA_LOCALE)" "$(Pq -c "SELECT datcollate FROM pg_database WHERE datname = current_database()")" "$PROVA_LOCALE"

echo "═══ A. empresa sem captura: nao_capturado, nunca zero ═══"
eq "Oben sem captura: L1 nao_capturado com numerador NULL" \
  "$(Pq -c "$AS_STAFF SELECT coalesce(numerador::text,'NULL') || '/' || coalesce(denominador::text,'NULL') || '/' || situacao FROM public.estoque_lote_integridade WHERE account='oben' AND invariante='L1'")" "NULL/NULL/nao_capturado"
eq "L9 (cobertura) mede mesmo sem captura" \
  "$(Pq -c "$AS_STAFF SELECT numerador || '/' || denominador || '/' || situacao FROM public.estoque_lote_integridade WHERE account='oben' AND invariante='L9'")" "70/70/ok"

echo "═══ A2. fronteira do dia em São Paulo (sessão em UTC; carimbos fixos) ═══"
# Estoque começou 03:00:01Z = 00:00:01 de 01/01 em SP. Captura 02:59:59Z = 23:59:59 de 31/12 em SP: mesmo dia
# em UTC, dias diferentes em SP ⇒ incomparável. Captura 03:00:30Z: mesmo dia em SP ⇒ comparável.
L1_OBEN="SELECT coalesce(numerador::text,'NULL') || '/' || incomparaveis || '/' || situacao FROM estoque_lote_integridade WHERE account='oben' AND invariante='L1'"
chk_fronteira_sp() {   # isola: guarda os logs, zera as capturas (a guarda monotônica recusaria 2026-01-01), restaura no fim
  P -q -c "CREATE TABLE srl_bkp AS SELECT * FROM sync_reprocess_log; TRUNCATE omie_lote_captura CASCADE; DELETE FROM sync_reprocess_log; INSERT INTO sync_reprocess_log (entity_type, account, status, created_at, duration_ms) VALUES ('inventory','oben','complete', TIMESTAMPTZ '2026-01-01 03:00:01+00', 1000)" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben', TIMESTAMPTZ '2026-01-01 02:59:59+00')" >/dev/null
  local antes depois
  antes="$(Pq -c "$AS_STAFF $L1_OBEN")"
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben', TIMESTAMPTZ '2026-01-01 03:00:30+00')" >/dev/null
  depois="$(Pq -c "$AS_STAFF $L1_OBEN")"
  P -q -c "TRUNCATE omie_lote_captura CASCADE; DELETE FROM sync_reprocess_log; INSERT INTO sync_reprocess_log SELECT * FROM srl_bkp; DROP TABLE srl_bkp" >/dev/null
  echo "$antes|$depois"
}
eq "23:59:59 × 00:00:01 em SP ⇒ incomparável; 00:00:30 × 00:00:01 ⇒ ok" "$(chk_fronteira_sp)" "NULL/43/incomparavel|0/0/ok"

# Daqui em diante: sync de estoque limpo HOJE (há 1 min) na Oben, e na Colacor há 2 min.
# Carimbos FIXOS no início do dia virtual em SP (00:00 de 15/06/2026 = 03:00Z, +n s); as capturas usam o relógio
# virtual (12:00:01 SP em diante), sempre posteriores e do mesmo dia — independente do relógio real.
DIA_SP="TIMESTAMPTZ '2026-06-15 03:00:00+00'"
P -q -c "TRUNCATE omie_lote_captura CASCADE; DELETE FROM sync_reprocess_log; INSERT INTO sync_reprocess_log (entity_type, account, status, created_at, duration_ms) VALUES ('inventory','oben','complete', $DIA_SP + interval '2 seconds', 5000), ('inventory','oben','error', $DIA_SP + interval '13 hours', 5000), ('inventory','colacor','complete', $DIA_SP + interval '1 second', 5000)" >/dev/null

echo "═══ B. captura com o retrato do F1 ═══"
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('colacor')" >/dev/null
eq "snapshot Oben gravado (cabeçalho)" "$(Pq -c "SELECT n_paginas || '|' || n_produtos || '|' || n_lotes || '|' || (estoque_sincronizado_em IS NOT NULL) FROM omie_lote_captura WHERE account='oben'")" "1|60|43|true"
eq "carimbo do estoque = INÍCIO do último sync limpo da MESMA empresa (ignora o 'error' mais novo)" \
  "$(Pq -c "SELECT estoque_sincronizado_em = (SELECT created_at FROM sync_reprocess_log WHERE account='oben' AND status='complete') FROM omie_lote_captura WHERE account='oben'")" "t"
eq "Colacor capturada com zero lotes (1010) tem cabeçalho" "$(Pq -c "SELECT n_produtos || '|' || n_lotes FROM omie_lote_captura WHERE account='colacor'")" "0|0"
eq "texto vazio vira NULL (cNumLote preservado '1', agregação '' ⇒ NULL)" \
  "$(Pq -c "SELECT count(*) FILTER (WHERE c_num_lote = '1') || '|' || count(*) FILTER (WHERE c_cod_agregacao IS NULL AND c_obs IS NULL) FROM omie_lote_saldo")" "43|43"
eq "saldo fracionário exato e estoque capturado no instante" \
  "$(Pq -c "SELECT n_saldo_lote || '|' || estoque_produto_na_captura FROM omie_lote_saldo WHERE n_cod_prod = 1001")" "1.62|1.62"
F1_OBEN="L1:0/43/0/ok L2:0/43/0/ok L3:0/43/0/ok L4:0/17/0/ok L5:43/43/0/violacao L6:6/43/0/violacao L7:1/43/0/violacao L8:0/43/0/ok L9:70/70/0/ok L10:0/60/0/ok"
eq "view Oben reproduz o F1 (integridade 0/43 e 0/17, placeholder 43/43, vencidos 6/43, prazo 0 1/43)" "$(Pq -c "$AS_STAFF $VIEW_OBEN")" "$F1_OBEN"
eq "view Colacor: capturada vazia (não nao_capturado)" "$(Pq -c "$AS_STAFF $VIEW_COLACOR")" \
  "L1:0/0/0/vazio L2:0/0/0/vazio L3:0/0/0/vazio L4:0/0/0/vazio L5:0/0/0/vazio L6:0/0/0/vazio L7:0/0/0/vazio L8:0/0/0/vazio L9:5/5/0/ok L10:0/0/0/vazio"

# Checks reutilizados pelas sabotagens: cada um imprime o valor observado.
chk_tolerancia_viola() {   # estoque 0,001 acima da soma ⇒ L1 tem de violar
  P -q -c "UPDATE omie_products SET estoque = 1.621 WHERE account='oben' AND omie_codigo_produto=1001" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
  Pq -c "$AS_STAFF SELECT numerador || '/' || situacao FROM estoque_lote_integridade WHERE account='oben' AND invariante='L1'"
  P -q -c "UPDATE omie_products SET estoque = 1.62 WHERE account='oben' AND omie_codigo_produto=1001" >/dev/null
}
chk_frescor() {            # estoque de ontem ⇒ L1 incomparável, numerador NULL
  P -q -c "UPDATE sync_reprocess_log SET created_at = created_at - interval '1 day' WHERE account='oben' AND status='complete'" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
  Pq -c "$AS_STAFF $L1_OBEN"
  P -q -c "UPDATE sync_reprocess_log SET created_at = created_at + interval '1 day' WHERE account='oben' AND status='complete'" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
}
chk_conta_misturada() {    # Oben com estoque de ontem, Colacor de hoje: a Oben NÃO pode herdar o carimbo da Colacor
  P -q -c "UPDATE sync_reprocess_log SET created_at = created_at - interval '1 day' WHERE account='oben' AND status='complete'" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
  Pq -c "$AS_STAFF $L1_OBEN"
  P -q -c "UPDATE sync_reprocess_log SET created_at = created_at + interval '1 day' WHERE account='oben' AND status='complete'" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
}
chk_run_com_erro() {       # o único run de HOJE é 'complete' com chunk falho (error_message): não vale como frescor
  P -q -c "UPDATE sync_reprocess_log SET created_at = created_at - interval '1 day' WHERE account='oben' AND status='complete'; INSERT INTO sync_reprocess_log (entity_type, account, status, created_at, duration_ms, error_message) VALUES ('inventory','oben','complete', $DIA_SP + interval '3 seconds', 5000, '1 chunk(s) com erro de escrita')" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
  Pq -c "$AS_STAFF $L1_OBEN"
  P -q -c "DELETE FROM sync_reprocess_log WHERE error_message IS NOT NULL; UPDATE sync_reprocess_log SET created_at = created_at + interval '1 day' WHERE account='oben' AND status='complete'" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
}
chk_run_degradado() {     # $1 = metadata do único run de HOJE ('complete', sem error_message): degradado ⇒ não vale como frescor
  P -q -c "UPDATE sync_reprocess_log SET created_at = created_at - interval '1 day' WHERE account='oben' AND status='complete'; INSERT INTO sync_reprocess_log (entity_type, account, status, created_at, duration_ms, metadata) VALUES ('inventory','oben','complete', $DIA_SP + interval '3 seconds', 5000, '$1'::jsonb)" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
  Pq -c "$AS_STAFF $L1_OBEN"
  P -q -c "DELETE FROM sync_reprocess_log WHERE metadata IS NOT NULL; UPDATE sync_reprocess_log SET created_at = created_at + interval '1 day' WHERE account='oben' AND status='complete'" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
}
chk_falhas_chunk() { chk_run_degradado '{"falhas_chunk": 1}'; }
chk_ilegiveis()    { chk_run_degradado '{"itens_ilegiveis": 2}'; }
chk_cas()          { chk_run_degradado '{"zeramento_recusados_cas": 1, "zeramento_catalogo_adiado": 0}'; }
chk_adiado()       { chk_run_degradado '{"zeramento_recusados_cas": 0, "zeramento_catalogo_adiado": 1}'; }
chk_rls_customer() { Pq -c "$AS_CUST SELECT (SELECT count(*) FROM omie_lote_saldo) + (SELECT count(*) FROM omie_lote_produto) + (SELECT count(*) FROM omie_lote_captura)"; }
chk_view_customer() { Pq -c "$AS_CUST SELECT count(*) FROM estoque_lote_integridade"; }
chk_exec_authenticated() {  # privilégio direto: o comportamento sozinho não falsifica (a função é INVOKER e
  # authenticated também não tem INSERT nas tabelas — a 2ª camada mascararia o EXECUTE vazado).
  Pq -c "SELECT CASE WHEN has_function_privilege('authenticated', 'public.omie_lote_snapshot_substituir(text,uuid,timestamptz,integer,jsonb,jsonb,text)', 'EXECUTE') THEN 'executa' ELSE 'negado' END"
}
chk_monotonico() {
  Pq -c "$AS_SVC DO \$\$ BEGIN PERFORM public.fx_capturar('oben', TIMESTAMPTZ '2020-01-01 00:00:00+00'); RAISE NOTICE 'aceitou'; EXCEPTION WHEN SQLSTATE '55000' THEN RAISE NOTICE 'recusou'; END \$\$" 2>&1 | grep -oE 'recusou|aceitou' || echo "erro-inesperado"
}

echo "═══ C. tolerância, frescor, ausente ≠ zero ═══"
eq "estoque 0,001 acima ⇒ L1 viola" "$(chk_tolerancia_viola)" "1/violacao"
P -q -c "UPDATE omie_products SET estoque = 1.6204 WHERE account='oben' AND omie_codigo_produto=1001" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
eq "estoque 0,0004 acima ⇒ dentro da tolerância" "$(Pq -c "$AS_STAFF SELECT numerador || '/' || situacao FROM estoque_lote_integridade WHERE account='oben' AND invariante='L1'")" "0/ok"
P -q -c "UPDATE omie_products SET estoque = 1.62 WHERE account='oben' AND omie_codigo_produto=1001" >/dev/null
eq "estoque de outro dia ⇒ L1 incomparável (NULL), nunca ok" "$(chk_frescor)" "NULL/43/incomparavel"
eq "estoque de ontem na Oben não herda o de hoje da Colacor" "$(chk_conta_misturada)" "NULL/43/incomparavel"
eq "run 'complete' com chunk falho não conta como frescor" "$(chk_run_com_erro)" "NULL/43/incomparavel"
for m in '{"zeramento_recusados_cas": 1, "zeramento_catalogo_adiado": 0}' '{"zeramento_recusados_cas": 0, "zeramento_catalogo_adiado": 1}' '{"zeramento_pulado": true}' '{"zeramento_nulos_pulado": true}' '{"zeramento_erro": "x"}' '{"falhas_chunk": 1}' '{"itens_ilegiveis": 2}'; do
  eq "run 'complete' com metadata degradada $m não conta como frescor" "$(chk_run_degradado "$m")" "NULL/43/incomparavel"
done
eq "run 'complete' com metadata limpa (itens_ilegiveis 0) conta" "$(chk_run_degradado '{"itens_ilegiveis": 0, "processados": 10}')" "0/0/ok"
eq "run 'complete' com CAS/adiado em 0 (o caso limpo do escritor) conta" "$(chk_run_degradado '{"zeramento_recusados_cas": 0, "zeramento_catalogo_adiado": 0, "zeramento_confirmados_zero": 3}')" "0/0/ok"
eq "voltou ao F1 depois do frescor" "$(Pq -c "$AS_STAFF $VIEW_OBEN")" "$F1_OBEN"

P -q -c "UPDATE fx_lotes SET n_saldo_lote = NULL, n_quant_disponivel = NULL WHERE n_cod_prod = 1010" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
eq "saldo ausente fica NULL no banco (não 0)" "$(Pq -c "SELECT coalesce(n_saldo_lote::text, 'NULL') FROM omie_lote_saldo WHERE n_cod_prod = 1010")" "NULL"
eq "saldo ausente ⇒ L1/L2/L3/L5/L6 incomparáveis, não ok" \
  "$(Pq -c "$AS_STAFF SELECT string_agg(invariante || ':' || numerador || '/' || incomparaveis || '/' || situacao, ' ' ORDER BY ordem) FROM estoque_lote_integridade WHERE account='oben' AND invariante IN ('L1','L2','L3','L5','L6')")" \
  "L1:0/1/incomparavel L2:0/1/incomparavel L3:0/1/incomparavel L5:42/1/violacao L6:6/1/violacao"
P -q -c "UPDATE fx_lotes SET n_saldo_lote = (5 - 1010 % 3)::text, n_quant_disponivel = (5 - 1010 % 3)::text WHERE n_cod_prod = 1010" >/dev/null

P -q -c "CREATE TABLE fx_bkp AS SELECT * FROM fx_lotes; UPDATE fx_lotes SET n_saldo_lote = NULL" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
eq "nenhum saldo conhecido ⇒ L5/L6 com numerador NULL (nada medido), nunca 0" \
  "$(Pq -c "$AS_STAFF SELECT string_agg(invariante || ':' || coalesce(numerador::text,'NULL') || '/' || denominador || '/' || incomparaveis || '/' || situacao, ' ' ORDER BY ordem) FROM estoque_lote_integridade WHERE account='oben' AND invariante IN ('L5','L6')")" \
  "L5:NULL/0/43/incomparavel L6:NULL/0/43/incomparavel"
P -q -c "TRUNCATE fx_lotes; INSERT INTO fx_lotes SELECT * FROM fx_bkp; DROP TABLE fx_bkp" >/dev/null

P -q -c "UPDATE fx_lotes SET n_quant_saida = '0' WHERE n_cod_prod = 1011" >/dev/null   # 1011 % 3 = 0 ⇒ sem efeito; usa 1012
P -q -c "UPDATE fx_lotes SET n_quant_saida = '0' WHERE n_cod_prod = 1012" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
eq "saldo ≠ entrada − saída ⇒ L2 viola 1" "$(Pq -c "$AS_STAFF SELECT numerador || '/' || situacao FROM estoque_lote_integridade WHERE account='oben' AND invariante='L2'")" "1/violacao"
P -q -c "UPDATE fx_lotes SET n_quant_saida = (1012 % 3)::text WHERE n_cod_prod = 1012" >/dev/null

echo "═══ D. L10 e L4/L8 ═══"
P -q -c "UPDATE omie_products SET metadata = jsonb_set(metadata, '{produto_lote}', '\"N\"') WHERE account='oben' AND omie_codigo_produto = 1050" >/dev/null
P -q -c "UPDATE omie_products SET metadata = jsonb_set(metadata, '{produto_lote}', 'null') WHERE account='oben' AND omie_codigo_produto = 1051" >/dev/null
P -q -c "UPDATE omie_products SET metadata = jsonb_set(metadata, '{produto_lote}', '\"S\"') WHERE account='oben' AND omie_codigo_produto = 2001" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
eq "L10: listado com N + flag S não listado = 2 violações; flag nulo listado = incomparável" \
  "$(Pq -c "$AS_STAFF SELECT numerador || '/' || denominador || '/' || incomparaveis || '/' || situacao FROM estoque_lote_integridade WHERE account='oben' AND invariante='L10'")" "2/61/1/violacao"
eq "L8: flag S NÃO listado com estoque 3 entra no universo e viola; flag nulo listado é incomparável" \
  "$(Pq -c "$AS_STAFF SELECT numerador || '/' || denominador || '/' || incomparaveis FROM estoque_lote_integridade WHERE account='oben' AND invariante='L8'")" "1/44/1"
eq "L4: o mesmo produto (sem lote, estoque 3) viola; flag nulo sem lote é incomparável" \
  "$(Pq -c "$AS_STAFF SELECT numerador || '/' || denominador || '/' || incomparaveis FROM estoque_lote_integridade WHERE account='oben' AND invariante='L4'")" "1/17/1"
eq "flag e estoque do não listado ficam no snapshot (listado=false)" \
  "$(Pq -c "SELECT listado || '|' || flag_na_captura || '|' || estoque_produto_na_captura FROM omie_lote_produto WHERE account='oben' AND n_cod_prod = 2001")" "false|S|3"
eq "L9 (cobertura) desconta o flag nulo" "$(Pq -c "$AS_STAFF SELECT numerador || '/' || denominador || '/' || situacao FROM estoque_lote_integridade WHERE account='oben' AND invariante='L9'")" "69/70/cobertura_parcial"
P -q -c "UPDATE omie_products SET metadata = jsonb_set(metadata, '{produto_lote}', '\"S\"') WHERE account='oben' AND omie_codigo_produto IN (1050, 1051)" >/dev/null
P -q -c "UPDATE omie_products SET metadata = jsonb_set(metadata, '{produto_lote}', '\"N\"') WHERE account='oben' AND omie_codigo_produto = 2001" >/dev/null
P -q -c "UPDATE omie_products SET estoque = 2 WHERE account='oben' AND omie_codigo_produto = 1055" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
eq "L4: flag S sem lote com estoque 2 ⇒ viola" "$(Pq -c "$AS_STAFF SELECT numerador || '/' || denominador FROM estoque_lote_integridade WHERE account='oben' AND invariante='L4'")" "1/17"
eq "L8: o mesmo produto entra no universo e viola" "$(Pq -c "$AS_STAFF SELECT numerador || '/' || denominador FROM estoque_lote_integridade WHERE account='oben' AND invariante='L8'")" "1/44"
P -q -c "UPDATE omie_products SET estoque = 0 WHERE account='oben' AND omie_codigo_produto = 1055" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
eq "de volta ao F1" "$(Pq -c "$AS_STAFF $VIEW_OBEN")" "$F1_OBEN"

echo "═══ E. a função de troca recusa e preserva o snapshot anterior ═══"
ANTES="$(Pq -c "SELECT capturado_em || '|' || n_lotes || '|' || (SELECT count(*) FROM omie_lote_saldo WHERE account='oben') FROM omie_lote_captura WHERE account='oben'")"
recusa() {  # $1 nome, $2 SQLSTATE esperada, $3 preparo fx (SQL), $4 desfaz
  P -q -c "$3" >/dev/null
  local r
  r="$(Pq -c "$AS_SVC DO \$\$ BEGIN PERFORM public.fx_capturar('oben'); RAISE NOTICE 'ACEITOU'; EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'RECUSA-CERTA'; END \$\$" 2>&1 | grep -oE 'RECUSA-CERTA|ACEITOU' || echo "OUTRO-ERRO")"
  P -q -c "$4" >/dev/null
  eq "$1 ⇒ SQLSTATE $2" "$r" "RECUSA-CERTA"
  eq "$1 ⇒ snapshot anterior intacto" "$(Pq -c "SELECT capturado_em || '|' || n_lotes || '|' || (SELECT count(*) FROM omie_lote_saldo WHERE account='oben') FROM omie_lote_captura WHERE account='oben'")" "$ANTES"
}
recusa "produto duplicado na listagem" 23505 "INSERT INTO fx_produtos VALUES ('oben', 1001, 'DUP')" "DELETE FROM fx_produtos WHERE c_cod_produto = 'DUP'"
recusa "lote de produto não listado" 23503 "INSERT INTO fx_lotes (account, n_id_lote, n_id_local, n_cod_prod) VALUES ('oben', 1, 1, 777)" "DELETE FROM fx_lotes WHERE n_id_lote = 1"
recusa "número ilegível" 22P02 "UPDATE fx_lotes SET n_saldo_lote = 'abc' WHERE n_cod_prod = 1020" "UPDATE fx_lotes SET n_saldo_lote = (5 - 1020 % 3)::text WHERE n_cod_prod = 1020"
recusa "lote sem nIdLocal" 23502 "UPDATE fx_lotes SET n_id_local = NULL WHERE n_cod_prod = 1021" "UPDATE fx_lotes SET n_id_local = 8686372976 WHERE n_cod_prod = 1021"
eq "id_captura ausente ⇒ 22023" "$(Pq -c "$AS_SVC DO \$\$ BEGIN PERFORM public.omie_lote_snapshot_substituir('oben', NULL, clock_timestamp(), 1, '[]', '[]'); RAISE NOTICE 'ACEITOU'; EXCEPTION WHEN SQLSTATE '22023' THEN RAISE NOTICE 'RECUSA-CERTA'; END \$\$" 2>&1 | grep -oE 'RECUSA-CERTA|ACEITOU' || echo OUTRO-ERRO)" "RECUSA-CERTA"
eq "empresa inválida ⇒ 22023" "$(Pq -c "$AS_SVC DO \$\$ BEGIN PERFORM public.omie_lote_snapshot_substituir('colacor_sc', gen_random_uuid(), clock_timestamp(), 1, '[]', '[]'); RAISE NOTICE 'ACEITOU'; EXCEPTION WHEN SQLSTATE '22023' THEN RAISE NOTICE 'RECUSA-CERTA'; END \$\$" 2>&1 | grep -oE 'RECUSA-CERTA|ACEITOU' || echo OUTRO-ERRO)" "RECUSA-CERTA"
eq "captura mais velha que a gravada ⇒ 55000" "$(chk_monotonico)" "recusou"
eq "anon não executa (grant)" "$(Pq -c "SELECT has_function_privilege('anon', 'public.omie_lote_snapshot_substituir(text,uuid,timestamptz,integer,jsonb,jsonb,text)', 'EXECUTE')")" "f"
eq "authenticated não tem EXECUTE" "$(chk_exec_authenticated)" "negado"
eq "staff chamando a função é negado (42501)" "$(Pq -c "$AS_STAFF DO \$\$ BEGIN PERFORM public.omie_lote_snapshot_substituir('oben', gen_random_uuid(), clock_timestamp(), 1, '[]', '[]'); RAISE NOTICE 'EXECUTOU'; EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'NEGADO-CERTO'; END \$\$" 2>&1 | grep -oE 'NEGADO-CERTO|EXECUTOU' || echo OUTRO-ERRO)" "NEGADO-CERTO"

echo "═══ F. RLS e security_invoker ═══"
eq "staff lê o snapshot" "$(Pq -c "$AS_STAFF SELECT count(*) FROM omie_lote_saldo")" "43"
eq "customer não vê nada nas 3 tabelas" "$(chk_rls_customer)" "0"
eq "customer não vê linha da view (security_invoker)" "$(chk_view_customer)" "0"
eq "anon é negado no grant" "$(Pq -c "SET ROLE anon; DO \$\$ BEGIN PERFORM 1 FROM public.omie_lote_saldo; RAISE NOTICE 'LEU'; EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'NEGADO-CERTO'; END \$\$" 2>&1 | grep -oE 'NEGADO-CERTO|LEU' || echo OUTRO-ERRO)" "NEGADO-CERTO"
eq "staff não escreve" "$(Pq -c "$AS_STAFF DO \$\$ BEGIN DELETE FROM public.omie_lote_saldo; RAISE NOTICE 'ESCREVEU'; EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'NEGADO-CERTO'; END \$\$" 2>&1 | grep -oE 'NEGADO-CERTO|ESCREVEU' || echo OUTRO-ERRO)" "NEGADO-CERTO"

echo "═══ G. falsificação: controle verde → sabotagem vermelha → restauração verde (mesma invocação) ═══"
# Cada sabotagem é uma versão furada de UMA camada; a restauração re-aplica a migration real.
sabota() {  # $1 nome, $2 função de check, $3 valor verdadeiro, $4 SQL da sabotagem, $5 valor EXATO sob sabotagem
  local controle sab rest
  controle="$($2)"
  P -q -c "$4" >/dev/null 2>&1 || { bad "$1 — sabotagem não aplicou"; return; }
  sab="$($2)"
  P -q -f "$MIG" >/dev/null 2>&1
  P -q -c "DROP POLICY IF EXISTS sab ON omie_lote_saldo" >/dev/null
  rest="$($2)"
  if [ "$controle" = "$3" ] && [ "$sab" = "$5" ] && [ "$rest" = "$3" ]; then
    ok "$1: controle [$controle] · sabotado [$sab] · restaurado [$rest]"
  else
    bad "$1: controle [$controle] · sabotado [$sab] · restaurado [$rest] (esperado [$3] · [$5] · [$3])"
  fi
}
SABDIR="$(dirname "$DATA")"
sab_mig() {  # $1 nome do arquivo, $2 expressão sed — gera a migration sabotada e exige que o sed casou
  sed "$2" "$MIG" > "$SABDIR/$1.sql"
  if cmp -s "$MIG" "$SABDIR/$1.sql"; then bad "sabotagem $1 NÃO casou o texto da migration"; else ok "sabotagem $1 casou o texto da migration"; fi
}
sab_mig tol   's/0\.0005::numeric AS tol/0.01::numeric AS tol/'
sab_mig fresc 's/false) AS mesmo_dia/false) OR true AS mesmo_dia/'
sab_mig mono  's/v_anterior IS NOT NULL AND v_anterior >= p_capturado_em/false/'
sab_mig conta 's/WHERE l.entity_type = '"'"'inventory'"'"' AND l.account = p_account AND/WHERE l.entity_type = '"'"'inventory'"'"' AND/'
sab_mig limpo 's/       AND l.error_message IS NULL$/       AND true/'
sab_mig meta  "s/       AND NOT (coalesce(l.metadata, '{}'::jsonb) ?| ARRAY\['zeramento_pulado', 'zeramento_nulos_pulado', 'zeramento_erro', 'falhas_chunk'\])$/       AND true/"
sab_mig ileg  "s/       AND coalesce(l.metadata->>'itens_ilegiveis', '0') = '0'$/       AND true/"
sab_mig cas   "s/       AND coalesce(l.metadata->>'zeramento_recusados_cas', '0') = '0'$/       AND true/"
sab_mig adia  "s/       AND coalesce(l.metadata->>'zeramento_catalogo_adiado', '0') = '0'$/       AND true/"
sab_mig l4nul 's/NOT coalesce(p.flag = '"'"'S'"'"' AND p.mesmo_dia AND p.estoque IS NOT NULL, false)/NOT (p.flag = '"'"'S'"'"' AND p.mesmo_dia AND p.estoque IS NOT NULL)/'
chk_l4_flag_nulo() {   # produto listado, sem lote, com flag não informado: L4 tem de contá-lo como incomparável
  P -q -c "UPDATE omie_products SET metadata = jsonb_set(metadata, '{produto_lote}', 'null') WHERE account='oben' AND omie_codigo_produto = 1051" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
  Pq -c "$AS_STAFF SELECT incomparaveis || '/' || situacao FROM estoque_lote_integridade WHERE account='oben' AND invariante='L4'"
  P -q -c "UPDATE omie_products SET metadata = jsonb_set(metadata, '{produto_lote}', '\"S\"') WHERE account='oben' AND omie_codigo_produto = 1051" >/dev/null
  Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
}
sab_mig tzsp  's/coalesce((c.capturado_em AT TIME ZONE '"'"'America\/Sao_Paulo'"'"')::date/coalesce((c.capturado_em)::date/'

sabota "S1 tolerância frouxa (0,01)" chk_tolerancia_viola "1/violacao" \
  "\\i $SABDIR/tol.sql" "0/ok"
sabota "S2 frescor ignorado" chk_frescor "NULL/43/incomparavel" \
  "\\i $SABDIR/fresc.sql" "0/0/ok"
sabota "S3 policy permissiva na tabela de saldo" chk_rls_customer "0" \
  "CREATE POLICY sab ON public.omie_lote_saldo FOR SELECT TO authenticated USING (true)" "43"
sabota "S4 view sem security_invoker" chk_view_customer "0" \
  "ALTER VIEW public.estoque_lote_integridade SET (security_invoker = off)" "20"
sabota "S5 EXECUTE vazado para authenticated" chk_exec_authenticated "negado" \
  "GRANT EXECUTE ON FUNCTION public.omie_lote_snapshot_substituir(text,uuid,timestamptz,integer,jsonb,jsonb,text) TO authenticated" "executa"
sabota "S6 guarda monotônica removida" chk_monotonico "recusou" "\\i $SABDIR/mono.sql" "aceitou"
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null   # S6 gravou uma captura de 2020; volta ao presente
sabota "S7 carimbo de estoque sem filtro de empresa" chk_conta_misturada "NULL/43/incomparavel" "\\i $SABDIR/conta.sql" "0/0/ok"
sabota "S8 run com chunk falho aceito como frescor" chk_run_com_erro "NULL/43/incomparavel" "\\i $SABDIR/limpo.sql" "0/0/ok"
sabota "S8b run com falhas_chunk no metadata aceito" chk_falhas_chunk "NULL/43/incomparavel" "\\i $SABDIR/meta.sql" "0/0/ok"
sabota "S8c run com itens_ilegiveis aceito" chk_ilegiveis "NULL/43/incomparavel" "\\i $SABDIR/ileg.sql" "0/0/ok"
sabota "S8d CAS recusado aceito como frescor" chk_cas "NULL/43/incomparavel" "\\i $SABDIR/cas.sql" "0/0/ok"
sabota "S8e catálogo adiado aceito como frescor" chk_adiado "NULL/43/incomparavel" "\\i $SABDIR/adia.sql" "0/0/ok"
sabota "S9 dia em UTC em vez de São Paulo" chk_fronteira_sp "NULL/43/incomparavel|0/0/ok" "\\i $SABDIR/tzsp.sql" "0/0/ok|0/0/ok"
# S9 (fronteira) deixa as capturas zeradas: recaptura as duas empresas no presente.
Pq -c "$AS_SVC SELECT public.fx_capturar('oben')" >/dev/null
Pq -c "$AS_SVC SELECT public.fx_capturar('colacor')" >/dev/null
sabota "S10 L4 sem coalesce (flag NULL some do incomparável)" chk_l4_flag_nulo "1/incomparavel" "\\i $SABDIR/l4nul.sql" "0/ok"
eq "estado final de volta ao F1" "$(Pq -c "$AS_STAFF $VIEW_OBEN")" "$F1_OBEN"
eq "postcondição re-passa no estado final" "$(P -q -f "$MIG" >/dev/null 2>&1 && echo ok || echo falhou)" "ok"

echo
echo "═══ RESULTADO: $PASS passaram, $FAIL falharam ═══"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]
