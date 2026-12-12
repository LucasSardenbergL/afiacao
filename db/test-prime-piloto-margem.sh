#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  HARNESS PG17 — PROVA da 20261211120000_prime_piloto_painel (money-path)      ║
# ║  bash db/test-prime-piloto-painel.sh > /tmp/prime-painel.log 2>&1; echo $?    ║
# ║  Controle (RLS staff, sem UPDATE) + prime_painel_piloto(): universo canônico  ║
# ║  de pedidos, títulos Colacor SC pelo mapa da conta certa, alias canônico,     ║
# ║  controle contaminado, gate de staff na fronteira, idempotência.              ║
# ╚══════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION="$REPO_ROOT/supabase/migrations/20261211120000_prime_piloto_painel.sql"
MARGEM="${PRIME_MARGEM_MIGRATION:-$REPO_ROOT/supabase/migrations/20261212120000_prime_piloto_margem_cmc.sql}"
PGVER=17
PGBIN="/opt/homebrew/opt/postgresql@${PGVER}/bin"
PORT="${PGPORT_TEST:-5472}"
SLUG="prime-piloto-painel"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL=C LANG=C

[ -x "$PGBIN/initdb" ] || { echo "postgresql@${PGVER} ausente: brew install postgresql@${PGVER}"; exit 1; }
[ -f "$MIGRATION" ] || { echo "migration ausente: $MIGRATION"; exit 1; }

CELLAR="$(brew --prefix "postgresql@${PGVER}")"
cp -Rn "$CELLAR"/share/postgresql/. "/opt/homebrew/share/postgresql@${PGVER}/" 2>/dev/null || true
mkdir -p "/opt/homebrew/lib/postgresql@${PGVER}"
cp -Rn "$CELLAR"/lib/postgresql/. "/opt/homebrew/lib/postgresql@${PGVER}/" 2>/dev/null || true

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid',  true), '')::uuid $f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.role', true), '') $f$;
ALTER ROLE service_role BYPASSRLS;
GRANT ALL ON SCHEMA public TO authenticated, anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO authenticated, anon, service_role;
SQL

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

# Sentinela com ERRCODE PRÓPRIO ('99999') — o mesmo idioma do test-prime-fundacao.sh: guarda quebrada
# (SQL passa) não pode casar com a SQLSTATE esperada.
sqlstate_of() { # $1=papel(authenticated|anon) $2=uid $3=sql $4=sqlstate esperada → 1 se aceita
  P -qtA -c "SET ROLE $1; SET test.uid='$2'; DO \$\$ BEGIN $3; RAISE EXCEPTION 'NAO_FALHOU' USING ERRCODE = '99999'; EXCEPTION WHEN OTHERS THEN IF SQLSTATE = '$4' THEN RAISE NOTICE 'OK'; ELSE RAISE; END IF; END \$\$;" >/dev/null 2>&1 && echo 1 || echo 0
}
expect_sqlstate() { # $1=nome $2=papel $3=uid $4=sqlstate $5=sql
  eq "$1 (SQLSTATE $4)" "$(sqlstate_of "$2" "$3" "$5" "$4")" "1"
}
como() { # $1=uid $2=sql → resultado como authenticated (RLS de verdade)
  P -qtA -c "SET ROLE authenticated; SET test.uid='$1'; $2" 2>&1
}

echo "═══ setup pronto (PG17 :$PORT) ═══"

# ════════ ZONA 1 — pré-requisitos (prod já tem) ════════
P -q <<'SQL'
CREATE TYPE public.app_role AS ENUM ('master','employee','customer');
CREATE TABLE public.user_roles (user_id uuid, role public.app_role);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE AS $f$ SELECT EXISTS(SELECT 1 FROM public.user_roles WHERE user_id=_user_id AND role=_role) $f$;
GRANT SELECT ON public.user_roles TO authenticated, anon;
-- cap_custo_ler: corpo COPIADO de prod (psql-ro 2026-12-12).
CREATE SCHEMA IF NOT EXISTS private;
CREATE TABLE public.commercial_roles (user_id uuid, commercial_role text);
CREATE FUNCTION private.cap_custo_ler(_uid uuid) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $f$
  SELECT COALESCE(
    _uid IS NOT NULL
    AND (
      public.has_role(_uid, 'master'::public.app_role)
      OR (
        public.has_role(_uid, 'employee'::public.app_role)
        AND EXISTS (SELECT 1 FROM public.commercial_roles cr
                     WHERE cr.user_id = _uid AND cr.commercial_role IN ('estrategico','super_admin'))
      )
    ), false) $f$;
REVOKE ALL ON FUNCTION private.cap_custo_ler(uuid) FROM PUBLIC;
CREATE OR REPLACE FUNCTION public.update_updated_at_column() RETURNS trigger
  LANGUAGE plpgsql AS $f$ BEGIN NEW.updated_at = now(); RETURN NEW; END $f$;

-- Só as colunas que a função lê (tipos de prod, psql-ro 2026-12-10).
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid, status text,
  total numeric, order_date_kpi date, deleted_at timestamptz, account text);
CREATE TABLE public.fin_contas_receber (
  id bigserial PRIMARY KEY, company text, omie_codigo_cliente bigint, status_titulo text,
  data_emissao date, valor_documento numeric, ausente_omie_desde timestamptz);
CREATE TABLE public.omie_customer_account_map (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid, account text, omie_codigo_cliente bigint);
CREATE TABLE public.customer_canonical_alias (
  alias_user_id uuid, canonical_user_id uuid, status text);
-- RLS ligada sem policy nas fontes: só o SECURITY DEFINER as lê (prova que o gate é a função).
CREATE TABLE public.order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), sales_order_id uuid, product_id uuid,
  quantity numeric, unit_price numeric, desconto_valor numeric);
CREATE TABLE public.product_costs (
  product_id uuid PRIMARY KEY, cmc numeric, cost_final numeric, cost_source text);
ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_costs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sales_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.fin_contas_receber ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.omie_customer_account_map ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_canonical_alias ENABLE ROW LEVEL SECURITY;
SQL
P -q -f "$REPO_ROOT/supabase/migrations/20260711090000_prime_fundacao.sql"
ok "zona 1: pré-requisitos + fundação do Prime aplicada"

# ════════ ZONA 2 — aplica a migration (2x: idempotência) ════════
P -q -f "$MIGRATION"
P -q -f "$MIGRATION"
ok "migration aplicada 2x sem erro (idempotente, pós-condição passou)"
P -q -v ON_ERROR_STOP=1 -f "$MARGEM"
P -q -v ON_ERROR_STOP=1 -f "$MARGEM"
ok "migration de MARGEM (PR-6) aplicada 2x por cima (DROP+CREATE idempotente, pós-condição passou)"
eq "3 policies na coorte" "$(Pq -c "SELECT count(*) FROM pg_policies WHERE tablename='prime_piloto_coorte'")" "3"
eq "função é SECURITY DEFINER" "$(Pq -c "SELECT prosecdef FROM pg_proc WHERE oid='public.prime_painel_piloto()'::regprocedure")" "t"
eq "anon NÃO executa" "$(Pq -c "SELECT has_function_privilege('anon','public.prime_painel_piloto()','EXECUTE')")" "f"
eq "authenticated executa" "$(Pq -c "SELECT has_function_privilege('authenticated','public.prime_painel_piloto()','EXECUTE')")" "t"
eq "authenticated NÃO tem TRUNCATE nem UPDATE na coorte" \
   "$(Pq -c "SELECT has_table_privilege('authenticated','public.prime_piloto_coorte','TRUNCATE') OR has_table_privilege('authenticated','public.prime_piloto_coorte','UPDATE')")" "f"

E='00000000-0000-0000-0000-0000000000e1'   # staff
E2='00000000-0000-0000-0000-0000000000e2'  # staff SEM cap_custo_ler (employee vendedor)
O1='00000000-0000-0000-0000-0000000000a1'  # oferta, assinou
O1A='00000000-0000-0000-0000-0000000000a2' # alias fiscal ATIVO de O1
O1X='00000000-0000-0000-0000-0000000000a3' # alias INATIVO de O1 (não resolve)
O2='00000000-0000-0000-0000-0000000000b1'  # oferta, assinou e CANCELOU (segue no braço); registrado tarde
O2A='00000000-0000-0000-0000-0000000000b2' # alias de O2 (registrado por ele)
O3='00000000-0000-0000-0000-0000000000b3'  # oferta, convite no FUTURO
O4='00000000-0000-0000-0000-0000000000b4'  # oferta, convidado há 4 meses (horizonte maior que o comum)
K1='00000000-0000-0000-0000-0000000000c1'  # controle que assinou por fora; registrado tarde
K2='00000000-0000-0000-0000-0000000000c2'  # controle registrado NO DIA do convite (não é tardio)
X='00000000-0000-0000-0000-0000000000a3' # alias INATIVO de O1 (não resolve)
O2='00000000-0000-0000-0000-0000000000b1'  # oferta, RECUSOU (segue no braço)
O2A='00000000-0000-0000-0000-0000000000b2' # alias de O2 (registrado por ele)
O3='00000000-0000-0000-0000-0000000000b3'  # oferta, convite no FUTURO
K1='00000000-0000-0000-0000-0000000000c1'  # controle que assinou por fora
K2='00000000-0000-0000-0000-0000000000c2'  # controle registrado NO DIA do convite (não é tardio)
X='00000000-0000-0000-0000-0000000000f1'   # fora da coorte

M="$(Pq -c "SELECT date_trunc('month', (now() AT TIME ZONE 'America/Sao_Paulo'))::date")"
mes() { Pq -c "SELECT (date'$M' + interval '$1 months')::date"; }
M1="$(mes -1)"; M2="$(mes -2)"; M3="$(mes -3)"; M4="$(mes -4)"; M9="$(mes -9)"
CONV1="$(Pq -c "SELECT (date'$M2' + 9)::date")"
HOJE="$(Pq -c "SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date")"
FUTURO="$(Pq -c "SELECT (date'$M' + interval '1 month' + interval '3 days')::date")"

P -q -c "INSERT INTO public.user_roles VALUES ('$E','employee'), ('$E2','employee'), ('$O1','customer'), ('$O2','customer'), ('$K1','customer');"
P -q -c "INSERT INTO public.commercial_roles VALUES ('$E','estrategico'), ('$E2','vendedor');"

# ════════ ZONA 3 — sem coorte = zero linhas (nunca painel de zeros) ════════
eq "coorte vazia → 0 linhas" "$(como "$E" "SELECT count(*) FROM public.prime_painel_piloto()")" "0"

# ════════ ZONA 4 — seed ════════
# Convites passados entram como SUPERUSUÁRIO (a RLS recusa convite retroativo) e o created_at é recuado
# para ANTES do convite = cliente pré-registrado. O1/O4 pré-registrados; O2/K1 registrados depois do convite.
P -q <<SQL
SET test.uid = '$E';
INSERT INTO public.customer_canonical_alias VALUES ('$O1A','$O1','active'), ('$O1X','$O1','inactive'), ('$O2A','$O2','active');
INSERT INTO public.prime_planos (id, nome, preco_mensal, franquia_dentes)
  VALUES ('11111111-1111-1111-1111-111111111111','Prime Piloto', 119, 200);
INSERT INTO public.prime_assinaturas (customer_user_id, plano_id, preco_contratado, franquia_dentes_contratada, data_inicio, created_by)
  VALUES ('$O1A','11111111-1111-1111-1111-111111111111', 119, 200, '$CONV1', '$E'),  -- pelo ALIAS
         ('$K1', '11111111-1111-1111-1111-111111111111', 119, 200, '$M1',   '$E');
INSERT INTO public.prime_assinaturas (customer_user_id, plano_id, preco_contratado, franquia_dentes_contratada, data_inicio, status, data_fim, created_by)
  VALUES ('$O2', '11111111-1111-1111-1111-111111111111', 119, 200, '$M1', 'cancelada', '$M1', '$E');  -- churn
INSERT INTO public.sales_orders (customer_user_id, status, total, order_date_kpi, deleted_at, account) VALUES
  ('$O1',  'faturado',   100, '$M3', NULL,  'oben'),        -- rel −1
  ('$O1A', 'faturado',    50, '$M3', NULL,  'colacor'),     -- alias ATIVO → O1
  ('$O1X', 'faturado',  7000, '$M3', NULL,  'oben'),        -- alias INATIVO → não resolve
  ('$O1',  'cancelado',  999, '$M3', NULL,  'oben'),
  ('$O1',  'rascunho',   999, '$M3', NULL,  'oben'),
  ('$O1',  'pendente',   999, '$M3', NULL,  'oben'),
  ('$O1',  'orcamento',  999, '$M3', NULL,  'oben'),
  ('$O1',  'faturado',   999, '$M3', now(), 'oben'),        -- apagado
  ('$O1',  'faturado',   999, NULL,  NULL,  'oben'),        -- sem kpi (gêmeo)
  ('$O1',  'faturado',   999, '$M3', NULL,  'colacor_sc'),  -- conta SC em pedido: não soma 2x com o título
  ('$O1',  'faturado',   300, '$M1', NULL,  'oben'),        -- rel +1
  ('$O1',  'faturado',  9999, '$M',  NULL,  'oben'),        -- mês corrente (aberto): FORA
  ('$O1',  'faturado',   999, '$M9', NULL,  'oben'),        -- antes da janela do O1 (rel −7)
  ('$O4',  'faturado',    10, '$M3', NULL,  'oben'),        -- rel +1 do O4
  ('$O4',  'faturado',   777, '$M1', NULL,  'oben'),        -- rel +3 do O4: além do horizonte comum H=1
  ('$O2',  'faturado',   555, '$M1', NULL,  'oben'),        -- O2 sem mês +1 fechado: fora do comparativo
  ('$K1',  'faturado',    80, '$M1', NULL,  'oben'),
  ('$X',   'faturado',  5000, '$M1', NULL,  'oben');        -- fora da coorte
INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES
  ('$O1A','colacor_sc', 701),   -- título SC do alias → O1
  ('$K1', 'colacor_sc', 702),
  ('$K1', 'oben',       701);   -- MESMO código em OUTRA conta: não captura título SC
INSERT INTO public.fin_contas_receber (company, omie_codigo_cliente, status_titulo, data_emissao, valor_documento, ausente_omie_desde) VALUES
  ('colacor_sc', 701, 'RECEBIDO',  '$M1',  30, NULL),
  ('colacor_sc', 701, 'CANCELADO', '$M1', 999, NULL),
  ('colacor_sc', 701, 'A VENCER',  '$M1', 999, now()),  -- sumiu do Omie
  ('oben',       701, 'RECEBIDO',  '$M1', 999, NULL),   -- outra empresa
  ('colacor_sc', 702, 'ATRASADO',  '$M1',  20, NULL),
  ('colacor_sc', 703, 'RECEBIDO',  '$M1',  40, NULL),   -- sem mapa → cobertura
  ('colacor_sc', 703, 'RECEBIDO',  '$M',  999, NULL);   -- sem mapa, mês aberto: fora da cobertura
INSERT INTO public.prime_piloto_coorte (customer_user_id, braco, par, data_convite, created_at) VALUES
  ('$O1', 'oferta',   'p1', '$CONV1', '2001-01-01'),   -- created_at forjado: o trigger impõe now()
  ('$O2A','oferta',   'p2', '$M1',    NULL),
  ('$O4', 'oferta',   'p4', '$M4',    NULL),
  ('$K1', 'controle', 'p1', '$CONV1', NULL);
SQL
eq "created_at é do servidor (o forjado 2001 foi trocado por now())" \
   "$(Pq -c "SELECT count(*) FROM public.prime_piloto_coorte WHERE created_at > now() - interval '1 minute'")" "4"
P -q -c "UPDATE public.prime_piloto_coorte SET created_at = (data_convite - 1)::timestamp AT TIME ZONE 'America/Sao_Paulo' WHERE customer_user_id IN ('$O1','$O4')"
como "$E" "INSERT INTO public.prime_piloto_coorte (customer_user_id, braco, par, data_convite) VALUES
  ('$O3','oferta','p3','$FUTURO'), ('$K2','controle','p2','$HOJE')" >/dev/null
eq "seed: 6 membros na coorte" "$(Pq -c "SELECT count(*) FROM public.prime_piloto_coorte")" "6"

# ════════ ZONA 5 — canônico na coorte ════════
eq "alias registrado vira o CANÔNICO" "$(Pq -c "SELECT count(*) FROM public.prime_piloto_coorte WHERE customer_user_id='$O2'")" "1"
expect_sqlstate "o mesmo cliente (pelo alias) não entra no outro braço" authenticated "$E" "23505" \
  "INSERT INTO public.prime_piloto_coorte (customer_user_id, braco, data_convite) VALUES ('$O1A','controle','$FUTURO')"

R() { como "$E" "SELECT $1 FROM public.prime_painel_piloto() WHERE braco='$2' AND mes_relativo=$3"; }

# ════════ ZONA 6 — painel balanceado: só quem tem +1 fechado, horizonte comum ════════
eq "linhas: oferta −6..+1 e controle −6..+1 (H=1)" "$(como "$E" "SELECT count(*) FROM public.prime_painel_piloto()")" "16"
eq "horizonte comum = 1 (O4 tem até +3, mas O1/K1 só até +1)" "$(como "$E" "SELECT DISTINCT horizonte FROM public.prime_painel_piloto()")" "1"
eq "nenhum mês além do horizonte" "$(como "$E" "SELECT max(mes_relativo) FROM public.prime_painel_piloto()")" "1"
eq "comparativo da oferta = O1 + O4 (O2 sem +1 fechado, O3 futuro)" "$(R membros_no_comparativo oferta 1)" "2"
eq "comparativo do controle = K1 (K2 convidado hoje)" "$(R membros_no_comparativo controle 1)" "1"
eq "mesmos clientes na base e no piloto (composição fixa)" "$(R clientes oferta -6)/$(R clientes oferta 1)" "2/2"

# ════════ ZONA 7 — receita: universo canônico, alias, conta certa, séries separadas ════════
eq "oferta −1 pedidos = 100 + 50 do alias (status fora, apagado, sem kpi, alias inativo, conta SC FORA)" \
   "$(R receita_pedidos oferta -1)" "150"
eq "oferta −1 média divide pelos 2 do comparativo" "$(R media_pedidos_por_cliente oferta -1)" "75.00"
eq "oferta +1 pedidos = 300 (O1) + 10 (O4); mês corrente e O2 fora" "$(R receita_pedidos oferta 1)" "310"
eq "oferta +1 SC = 30 pelo alias (cancelado, sumido, outra empresa FORA)" "$(R receita_servicos_sc oferta 1)" "30"
eq "oferta +1 SC média" "$(R media_servicos_sc_por_cliente oferta 1)" "15.00"
eq "nada antes do −6" "$(como "$E" "SELECT count(*) FROM public.prime_painel_piloto() WHERE mes_relativo < -6")" "0"
eq "controle +1 pedidos" "$(R receita_pedidos controle 1)" "80"
eq "controle +1 SC = 20 (código de outra conta não captura)" "$(R receita_servicos_sc controle 1)" "20"
eq "mês sem compra = 0 medido" "$(R receita_pedidos oferta 0)" "0"

# ════════ ZONA MARGEM — só CMC real; o resto entra na cobertura, nunca na margem ════════
P1='00000000-0000-0000-0000-00000000f001'; P2='00000000-0000-0000-0000-00000000f002'
P3='00000000-0000-0000-0000-00000000f003'; P4='00000000-0000-0000-0000-00000000f004'
P5='00000000-0000-0000-0000-00000000f005'
P -q -v ON_ERROR_STOP=1 <<SQL
INSERT INTO public.product_costs (product_id, cmc, cost_final, cost_source) VALUES
  ('$P1', 25, 0,  'CMC'),                  -- real (cost_final zerado como em prod: a função lê cmc)
  ('$P2', 10, 10, 'FAMILY_MARGIN_PROXY'),  -- proxy: fora
  ('$P3', 5,  5,  'CMC_MARGEM_ATIPICA'),   -- real atípico: dentro
  ('$P4', 3,  3,  'CMC_UNIDADE_SUSPEITA'), -- suspeito: fora
  ('$P5', 0,  0,  'CMC');                  -- CMC zerado: ausente, fora
CREATE TEMP TABLE ped AS SELECT id, customer_user_id c, status, total, order_date_kpi d, account FROM public.sales_orders;
INSERT INTO public.order_items (sales_order_id, product_id, quantity, unit_price, desconto_valor)
SELECT p.id, x.prod, x.q, x.pu, x.dv FROM ped p JOIN (VALUES
  ('$O1'::uuid,  'faturado', 100::numeric, '$M3'::date, 'oben',    '$P1'::uuid, 2::numeric, 40::numeric, NULL::numeric),
  ('$O1',  'faturado', 100, '$M3', 'oben',    '$P2', 1, 20, NULL),
  ('$O1',  'faturado', 100, '$M3', 'oben',    '$P3', 1, 10, 2),
  ('$O1',  'faturado', 100, '$M3', 'oben',    '$P4', 1, 7,  NULL),
  ('$O1',  'faturado', 100, '$M3', 'oben',    NULL,  1, 3,  NULL),
  ('$O1',  'faturado', 100, '$M3', 'oben',    '$P5', 1, 5,  NULL),
  ('$O1A', 'faturado', 50,  '$M3', 'colacor', '$P1', 1, 50, NULL),
  ('$O1X', 'faturado', 7000,'$M3', 'oben',    '$P1', 100, 70, NULL),
  ('$O1',  'cancelado',999, '$M3', 'oben',    '$P1', 10, 99, NULL),
  ('$O1',  'faturado', 9999,'$M',  'oben',    '$P1', 1, 9999, NULL),
  ('$O1',  'faturado', 300, '$M1', 'oben',    '$P1', 3, 100, NULL),
  ('$O2',  'faturado', 555, '$M1', 'oben',    '$P1', 1, 555, NULL),
  ('$O4',  'faturado', 10,  '$M3', 'oben',    '$P1', 2, NULL, NULL)  -- preço NULL = desconhecido: nem receita nem margem
) AS x(c, st, tot, d, acc, prod, q, pu, dv)
  ON p.c = x.c AND p.status = x.st AND p.total = x.tot AND p.d IS NOT DISTINCT FROM x.d AND p.account = x.acc;
SQL
eq "itens ligados aos pedidos (13 esperados)" "$(Pq -c "SELECT count(*) FROM public.order_items")" "13"
# oferta −1: O1 (80+20+8+7+3+5=123) + alias O1A (50) = 173; CMC real: 80+8+50 = 138; margem: 30+3+25 = 58
eq "oferta −1 receita de itens (proxy/suspeito/sem produto/CMC 0 no denominador)" "$(R receita_itens oferta -1)" "173"
eq "oferta −1 receita de itens com CMC real (CMC + atípico, alias resolvido)" "$(R receita_itens_cmc oferta -1)" "138"
eq "oferta −1 margem só sobre CMC real (desconto_valor abatido)" "$(R margem_cmc oferta -1)" "58"
eq "oferta −1 margem média divide pelos 2 do comparativo" "$(R media_margem_cmc_por_cliente oferta -1)" "29.00"
eq "oferta +1: O1 300 com CMC; item sem preço do O4 NÃO vira −50 de margem (mês aberto, cancelado e O2 fora)" "$(R receita_itens oferta 1)|$(R receita_itens_cmc oferta 1)|$(R margem_cmc oferta 1)" "300|300|225"
eq "controle −1 sem itens = 0 medido (cobertura vira null no front)" "$(R receita_itens controle -1)|$(R margem_cmc controle -1)" "0|0"
eq "nenhum valor do alias inativo/cancelado/mês aberto vazou" \
   "$(como "$E" "SELECT count(*) FROM public.prime_painel_piloto() WHERE receita_itens >= 900")" "0"
eq "staff SEM cap_custo_ler: receita de itens visível, custo/margem NULL (mascarados)" \
   "$(como "$E2" "SELECT receita_itens || '|' || coalesce(receita_itens_cmc::text,'N') || '|' || coalesce(margem_cmc::text,'N') || '|' || coalesce(media_margem_cmc_por_cliente::text,'N') FROM public.prime_painel_piloto() WHERE braco='oferta' AND mes_relativo=-1")" "173|N|N|N"
eq "staff SEM cap_custo_ler: NENHUMA linha com custo/margem não nula" \
   "$(como "$E2" "SELECT count(*) FROM public.prime_painel_piloto() WHERE receita_itens_cmc IS NOT NULL OR margem_cmc IS NOT NULL OR media_margem_cmc_por_cliente IS NOT NULL")" "0"
eq "oferta +1 pedidos (310) ≠ itens (300): a lacuna do O4 fica VISÍVEL para a conciliação do front" \
   "$(R receita_pedidos oferta 1)|$(R receita_itens oferta 1)" "310|300"
eq "cliente fora da coorte não vaza" \
   "$(como "$E" "SELECT count(*) FROM public.prime_painel_piloto() WHERE receita_pedidos >= 5000")" "0"
eq "título SC sem cliente na janela fechada = 40 (cobertura)" \
   "$(como "$E" "SELECT DISTINCT sc_sem_cliente_valor FROM public.prime_painel_piloto()")" "40"

# ════════ ZONA 8 — intenção de tratar ════════
eq "oferta: 4 membros (quem cancelou e quem não chegou ao +1 ficam)" "$(R membros oferta 1)" "4"
eq "oferta: 2 aderiram (pelo alias; e o que cancelou CONTA)" "$(R aderiram oferta 1)" "2"
eq "controle: 2 membros, 1 assinou por fora e SEGUE no controle" "$(R membros controle 1)/$(R aderiram controle 1)" "2/1"
eq "oferta: registrado depois do convite = só O2 (O1/O4 pré-registrados, O3 futuro)" "$(R registrados_apos_convite oferta 1)" "1"
eq "controle: registro no MESMO dia do convite não é tardio (só K1)" "$(R registrados_apos_convite controle 1)" "1"
eq "sem colisão de identidade" "$(como "$E" "SELECT DISTINCT colisoes_identidade FROM public.prime_painel_piloto()")" "0"

# ════════ ZONA 9 — gate de staff na FRONTEIRA ════════
expect_sqlstate "cliente chamando o painel é barrado" authenticated "$O1" "42501" "PERFORM * FROM public.prime_painel_piloto()"
expect_sqlstate "authenticated sem uid é barrado" authenticated "" "42501" "PERFORM * FROM public.prime_painel_piloto()"
expect_sqlstate "anon sem EXECUTE" anon "" "42501" "PERFORM * FROM public.prime_painel_piloto()"

# ════════ ZONA 10 — RLS/ACL da coorte (SET ROLE authenticated) ════════
eq "staff lê a coorte" "$(como "$E" "SELECT count(*) FROM public.prime_piloto_coorte")" "6"
eq "cliente NÃO lê a coorte" "$(como "$O1" "SELECT count(*) FROM public.prime_piloto_coorte")" "0"
expect_sqlstate "cliente NÃO inclui" authenticated "$O1" "42501" \
  "INSERT INTO public.prime_piloto_coorte (customer_user_id, braco, data_convite) VALUES ('$X','oferta','$FUTURO')"
expect_sqlstate "staff NÃO forja o autor" authenticated "$E" "42501" \
  "INSERT INTO public.prime_piloto_coorte (customer_user_id, braco, data_convite, incluido_por) VALUES ('$X','oferta','$FUTURO','$O1')"
expect_sqlstate "staff NÃO registra convite RETROATIVO (seleção pelo resultado)" authenticated "$E" "42501" \
  "INSERT INTO public.prime_piloto_coorte (customer_user_id, braco, data_convite) VALUES ('$X','oferta','$M1')"
expect_sqlstate "braço fora do vocabulário" authenticated "$E" "23514" \
  "INSERT INTO public.prime_piloto_coorte (customer_user_id, braco, data_convite) VALUES ('$X','assinante','$FUTURO')"
expect_sqlstate "ninguém troca de braço (UPDATE sem grant)" authenticated "$E" "42501" \
  "UPDATE public.prime_piloto_coorte SET braco='controle' WHERE true"
expect_sqlstate "TRUNCATE barrado (passaria por fora da RLS)" authenticated "$E" "42501" \
  "TRUNCATE public.prime_piloto_coorte"
eq "autor gravado = quem incluiu" "$(Pq -c "SELECT incluido_por FROM public.prime_piloto_coorte WHERE customer_user_id='$O3'")" "$E"
# Janela de correção: envelhece os registros e tenta apagar.
P -q -c "UPDATE public.prime_piloto_coorte SET created_at = now() - interval '2 days'"
como "$E" "DELETE FROM public.prime_piloto_coorte WHERE customer_user_id='$K1'" >/dev/null
eq "fora da janela (convite passado, registro >24h) NÃO apaga" "$(Pq -c "SELECT count(*) FROM public.prime_piloto_coorte WHERE customer_user_id='$K1'")" "1"
como "$E" "DELETE FROM public.prime_piloto_coorte WHERE customer_user_id='$O3'" >/dev/null
eq "convite ainda no futuro: apaga" "$(Pq -c "SELECT count(*) FROM public.prime_piloto_coorte WHERE customer_user_id='$O3'")" "0"
P -q -c "UPDATE public.prime_piloto_coorte SET created_at = now() WHERE customer_user_id='$O2'"
como "$O1" "DELETE FROM public.prime_piloto_coorte WHERE customer_user_id='$O2'" >/dev/null
eq "cliente NÃO apaga" "$(Pq -c "SELECT count(*) FROM public.prime_piloto_coorte WHERE customer_user_id='$O2'")" "1"
como "$E" "DELETE FROM public.prime_piloto_coorte WHERE customer_user_id='$O2'" >/dev/null
eq "registro de <24h: staff corrige" "$(Pq -c "SELECT count(*) FROM public.prime_piloto_coorte WHERE customer_user_id='$O2'")" "0"

# ════════ ZONA 11 — alias ativado DEPOIS do registro (K2 vira cadastro fiscal de O4) ════════
P -q -c "INSERT INTO public.customer_canonical_alias VALUES ('$K2','$O4','active')"
eq "colisão de identidade acusada" "$(como "$E" "SELECT DISTINCT colisoes_identidade FROM public.prime_painel_piloto()")" "1"
eq "os dois lados da colisão saem do comparativo (oferta fica só com O1)" "$(R membros_no_comparativo oferta 1)" "1"
P -q -c "DELETE FROM public.customer_canonical_alias WHERE alias_user_id='$K2'"

# (postcondição de policy permissiva: coberta por db/test-prime-piloto-painel.sh)

# F4 — meta-falsificação do helper: SQL que NÃO falha + expectativa 42501 tem de dar 0.
eq "F4: helper não aceita 42501 quando o SQL passa" "$(sqlstate_of authenticated "$E" "PERFORM 1" "42501")" "0"

echo
echo "═══════════════════════════════════"
echo " PASS=$PASS FAIL=$FAIL"
echo "═══════════════════════════════════"
[ "$FAIL" -eq 0 ]
