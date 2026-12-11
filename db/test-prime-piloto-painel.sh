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
MIGRATION="${PRIME_PAINEL_MIGRATION:-$REPO_ROOT/supabase/migrations/20261211120000_prime_piloto_painel.sql}"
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
eq "3 policies no controle" "$(Pq -c "SELECT count(*) FROM pg_policies WHERE tablename='prime_piloto_controle'")" "3"
eq "função é SECURITY DEFINER" "$(Pq -c "SELECT prosecdef FROM pg_proc WHERE oid='public.prime_painel_piloto()'::regprocedure")" "t"
eq "anon NÃO executa" "$(Pq -c "SELECT has_function_privilege('anon','public.prime_painel_piloto()','EXECUTE')")" "f"
eq "authenticated executa" "$(Pq -c "SELECT has_function_privilege('authenticated','public.prime_painel_piloto()','EXECUTE')")" "t"

E='00000000-0000-0000-0000-0000000000e1'   # staff
S1='00000000-0000-0000-0000-0000000000a1'  # assinante
S1A='00000000-0000-0000-0000-0000000000a2' # alias fiscal de S1 (ativo)
S1X='00000000-0000-0000-0000-0000000000a3' # alias INATIVO de S1 (não resolve)
C1='00000000-0000-0000-0000-0000000000c1'  # controle
C3='00000000-0000-0000-0000-0000000000c3'  # controle que virou assinante (contaminado)
X='00000000-0000-0000-0000-0000000000f1'   # fora dos dois grupos

M="$(Pq -c "SELECT date_trunc('month', (now() AT TIME ZONE 'America/Sao_Paulo'))::date")"
M1="$(Pq -c "SELECT (date'$M' - interval '1 month')::date")"
M7="$(Pq -c "SELECT (date'$M' - interval '7 months')::date")"
M8="$(Pq -c "SELECT (date'$M' - interval '8 months')::date")"
INICIO="$(Pq -c "SELECT (date'$M1' + 9)::date")"

P -q -c "INSERT INTO public.user_roles VALUES ('$E','employee'), ('$S1','customer'), ('$C1','customer'), ('$C3','customer');"

# ════════ ZONA 3 — piloto sem assinatura = zero linhas (nunca painel de zeros) ════════
eq "sem assinatura nenhuma → 0 linhas" "$(como "$E" "SELECT count(*) FROM public.prime_painel_piloto()")" "0"

# ════════ ZONA 4 — seed ════════
P -q <<SQL
SET test.uid = '$E';
INSERT INTO public.prime_planos (id, nome, preco_mensal, franquia_dentes)
  VALUES ('11111111-1111-1111-1111-111111111111','Prime Piloto', 119, 200);
INSERT INTO public.prime_assinaturas (customer_user_id, plano_id, preco_contratado, franquia_dentes_contratada, data_inicio, created_by)
  VALUES ('$S1','11111111-1111-1111-1111-111111111111', 119, 200, '$INICIO', '$E'),
         ('$C3','11111111-1111-1111-1111-111111111111', 119, 200, '$M', '$E');
INSERT INTO public.customer_canonical_alias VALUES ('$S1A','$S1','active'), ('$S1X','$S1','inactive');
INSERT INTO public.sales_orders (customer_user_id, status, total, order_date_kpi, deleted_at) VALUES
  ('$S1',  'faturado',  100, '$M1', NULL),   -- conta
  ('$S1A', 'faturado',   50, '$M1', NULL),   -- alias ATIVO → conta para S1
  ('$S1X', 'faturado', 7000, '$M1', NULL),   -- alias INATIVO → não resolve (S1X não é membro)
  ('$S1',  'cancelado', 999, '$M1', NULL),
  ('$S1',  'rascunho',  999, '$M1', NULL),
  ('$S1',  'pendente',  999, '$M1', NULL),
  ('$S1',  'orcamento', 999, '$M1', NULL),
  ('$S1',  'faturado',  999, '$M1', now()),  -- apagado
  ('$S1',  'faturado',  999, NULL,  NULL),   -- sem kpi (gêmeo do app)
  ('$S1',  'faturado',  999, '$M8', NULL),   -- antes da janela
  ('$S1',  'faturado',   40, '$M7', NULL),   -- 1º mês da janela (base)
  ('$C1',  'faturado',   80, '$M1', NULL),
  ('$X',   'faturado', 5000, '$M1', NULL);   -- fora dos grupos
INSERT INTO public.omie_customer_account_map (user_id, account, omie_codigo_cliente) VALUES
  ('$S1A','colacor_sc', 701),   -- título SC do alias → S1
  ('$C1', 'colacor_sc', 702),
  ('$C1', 'oben',       701);   -- MESMO código em OUTRA conta, de um MEMBRO do controle: não pode capturar título SC
INSERT INTO public.fin_contas_receber (company, omie_codigo_cliente, status_titulo, data_emissao, valor_documento, ausente_omie_desde) VALUES
  ('colacor_sc', 701, 'RECEBIDO',  '$M1',  30, NULL),
  ('colacor_sc', 701, 'CANCELADO', '$M1', 999, NULL),
  ('colacor_sc', 701, 'A VENCER',  '$M1', 999, now()),  -- sumiu do Omie
  ('oben',       701, 'RECEBIDO',  '$M1', 999, NULL),   -- outra empresa
  ('colacor_sc', 702, 'ATRASADO',  '$M1',  20, NULL),
  ('colacor_sc', 703, 'RECEBIDO',  '$M1', 999, NULL);   -- sem mapa
SQL
como "$E" "INSERT INTO public.prime_piloto_controle (customer_user_id, motivo) VALUES ('$C1','par de S1'), ('$C3','par')" >/dev/null
ok "zona 4: seed (S1 desde $INICIO; C3 assinou em $M; controle = C1 + C3)"

R() { como "$E" "SELECT $1 FROM public.prime_painel_piloto() WHERE grupo='$2' AND competencia='$3'"; }

# ════════ ZONA 5 — janela e grupos ════════
eq "janela = 6 meses antes do mês de início até o mês corrente → 8 meses × 2 grupos" \
   "$(como "$E" "SELECT count(*) FROM public.prime_painel_piloto()")" "16"
eq "primeiro mês da janela" "$(como "$E" "SELECT min(competencia) FROM public.prime_painel_piloto()")" "$M7"
eq "inicio_piloto = menor data_inicio" "$(como "$E" "SELECT DISTINCT inicio_piloto FROM public.prime_painel_piloto()")" "$INICIO"
eq "assinantes = S1 + C3 (intenção de tratar)" "$(R clientes assinante "$M1")" "2"
eq "controle = só C1 (C3 virou assinante e saiu)" "$(R clientes controle "$M1")" "1"
eq "controle_contaminado = 1" "$(como "$E" "SELECT DISTINCT controle_contaminado FROM public.prime_painel_piloto()")" "1"

# ════════ ZONA 6 — receita: universo canônico, alias, conta certa ════════
eq "assinante M-1: pedidos = 100 + 50 do alias ativo (cancelado/rascunho/pendente/orçamento/apagado/sem kpi/alias inativo FORA)" \
   "$(R receita_pedidos assinante "$M1")" "150"
eq "assinante M-1: serviços SC = 30 (cancelado, sumido do Omie, outra empresa e sem mapa FORA)" \
   "$(R receita_servicos_sc assinante "$M1")" "30"
eq "assinante M-1: total" "$(R receita_total assinante "$M1")" "180"
eq "assinante M-1: média por cliente divide pelos 2 membros" "$(R receita_media_por_cliente assinante "$M1")" "90.00"
eq "assinante M-1: 1 cliente com receita" "$(R clientes_com_receita assinante "$M1")" "1"
eq "assinante 1º mês da janela (base) = 40" "$(R receita_total assinante "$M7")" "40"
eq "controle M-1: pedidos 80 + SC 20" "$(R receita_total controle "$M1")" "100"
eq "controle M-1: média" "$(R receita_media_por_cliente controle "$M1")" "100.00"
eq "mês sem compra = 0 medido (membro existe, sync cobre a conta)" "$(R receita_total assinante "$M")" "0"
eq "cliente fora dos grupos não vaza para nenhum" \
   "$(como "$E" "SELECT count(*) FROM public.prime_painel_piloto() WHERE receita_total >= 5000")" "0"

# ════════ ZONA 7 — gate de staff na FRONTEIRA (SECURITY DEFINER) ════════
expect_sqlstate "cliente chamando o painel é barrado" authenticated "$S1" "42501" "PERFORM * FROM public.prime_painel_piloto()"
expect_sqlstate "sem login (authenticated sem uid) é barrado" authenticated "" "42501" "PERFORM * FROM public.prime_painel_piloto()"
expect_sqlstate "anon sem EXECUTE" anon "" "42501" "PERFORM * FROM public.prime_painel_piloto()"

# ════════ ZONA 8 — RLS do controle (SET ROLE authenticated; psql superuser bypassaria) ════════
eq "staff lê o controle" "$(como "$E" "SELECT count(*) FROM public.prime_piloto_controle")" "2"
eq "cliente NÃO lê o controle" "$(como "$S1" "SELECT count(*) FROM public.prime_piloto_controle")" "0"
expect_sqlstate "cliente NÃO inclui no controle" authenticated "$S1" "42501" \
  "INSERT INTO public.prime_piloto_controle (customer_user_id) VALUES ('$X')"
expect_sqlstate "staff NÃO forja o autor (incluido_por de outro)" authenticated "$E" "42501" \
  "INSERT INTO public.prime_piloto_controle (customer_user_id, incluido_por) VALUES ('$X','$S1')"
expect_sqlstate "ninguém faz UPDATE (sem grant)" authenticated "$E" "42501" \
  "UPDATE public.prime_piloto_controle SET motivo='x' WHERE true"
eq "autor gravado = quem incluiu" "$(Pq -c "SELECT incluido_por FROM public.prime_piloto_controle WHERE customer_user_id='$C1'")" "$E"
como "$S1" "DELETE FROM public.prime_piloto_controle WHERE customer_user_id='$C1'" >/dev/null
eq "cliente NÃO apaga do controle (RLS filtra a linha)" "$(Pq -c "SELECT count(*) FROM public.prime_piloto_controle WHERE customer_user_id='$C1'")" "1"
como "$E" "DELETE FROM public.prime_piloto_controle WHERE customer_user_id='$C1'" >/dev/null
eq "staff tira do controle" "$(Pq -c "SELECT count(*) FROM public.prime_piloto_controle WHERE customer_user_id='$C1'")" "0"

# F4 — meta-falsificação do helper: SQL que NÃO falha + expectativa 42501 tem de dar 0.
eq "F4: helper não aceita 42501 quando o SQL passa" "$(sqlstate_of authenticated "$E" "PERFORM 1" "42501")" "0"

echo
echo "═══════════════════════════════════"
echo " PASS=$PASS FAIL=$FAIL"
echo "═══════════════════════════════════"
[ "$FAIL" -eq 0 ]
