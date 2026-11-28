#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA PG17 — db/2026-11-28-fin-cmv-gerencial.sql (item 6 da DRE)             ║
# ║  CMV gerencial = Σ qtd faturada × CMC do dia 15; cobertura; ausente ≠ zero.   ║
# ║      bash db/test-fin-cmv-gerencial.sh > /tmp/t.log 2>&1; echo "exit=$?"      ║
# ║  Falsificação na MESMA invocação: CONTROLE (script real) tem de ficar verde   ║
# ║  e cada sabotagem (espelho em tmpdir, sem o bloco $post$) tem de ficar        ║
# ║  vermelha no assert que ela mira.                                             ║
# ╚══════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5467}"
SLUG="cmv-gerencial"
TMP="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/ (resolve o PGBIN no Mac e no CI)
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

SCRIPT="$REPO_ROOT/db/2026-11-28-fin-cmv-gerencial.sql"
[ -f "$SCRIPT" ] || { echo "script ausente: $SCRIPT"; exit 2; }

# ── um banco novo por suíte: pré-requisitos + seeds + script + asserts ──
DB=""
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

preparar() {
  DB="$1"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DB"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
  P -q <<'SQL'
CREATE TABLE public.cmc_snapshot (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text NOT NULL, omie_codigo_produto bigint NOT NULL,
  data_posicao date NOT NULL, cmc numeric NOT NULL, synced_at timestamptz DEFAULT now(),
  UNIQUE (account, omie_codigo_produto, data_posicao));
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text, status text, deleted_at timestamptz,
  order_date_kpi date, total numeric);
CREATE TABLE public.order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), sales_order_id uuid REFERENCES public.sales_orders(id),
  omie_codigo_produto bigint, quantity numeric, unit_price numeric);
CREATE TABLE public.omie_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text, omie_codigo_produto bigint,
  tipo_produto text, familia text, UNIQUE (omie_codigo_produto, account));
-- Corpos de PROD (pg_get_functiondef, psql-ro 2026-11-28).
CREATE FUNCTION public._fin_estoque_tipo_fora(p_tipo text) RETURNS boolean LANGUAGE sql IMMUTABLE PARALLEL SAFE
  SET search_path TO 'public' AS $f$ SELECT trim(p_tipo) IN ('07', '08', '09', '99') $f$;
CREATE FUNCTION public._fin_estoque_familia_fora(p_familia text) RETURNS boolean LANGUAGE sql IMMUTABLE PARALLEL SAFE
  SET search_path TO 'public' AS $f$ SELECT lower(trim(p_familia)) IN ('uso e consumo', 'imobilizado') $f$;
CREATE FUNCTION public._fin_estoque_classe(p_tipo text, p_familia text) RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE
  SET search_path TO 'public' AS $f$
  SELECT CASE
    WHEN coalesce(public._fin_estoque_familia_fora(p_familia), false) THEN 'fora_giro'
    WHEN nullif(trim(p_tipo), '') IS NULL THEN 'sem_classificacao'
    WHEN public._fin_estoque_tipo_fora(p_tipo) THEN 'fora_giro'
    ELSE 'giro' END $f$;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
-- Espelha o Supabase: função nova em public nasce com EXECUTE para anon/authenticated.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;

-- Produtos oben: 1..5 giro, 8 imobilizado (tipo 08), 9 uso e consumo (família); colacor: 1 giro.
INSERT INTO public.omie_products (account, omie_codigo_produto, tipo_produto, familia) VALUES
  ('oben',1,'00',null),('oben',2,'00',null),('oben',3,'04',null),('oben',4,'00',null),('oben',5,'00',null),
  ('oben',8,'08',null),('oben',9,'00','Uso e Consumo'),('colacor',1,'00',null);
-- CMC: oben 2026-09-15 (produtos 1,2,3,8,9 e o lixo 4); 2026-09-16 com CMC diferente (NÃO pode ser lido);
-- oben 2026-08-15 só do produto 1; colacor 2026-09-15 do produto 1.
INSERT INTO public.cmc_snapshot (account, omie_codigo_produto, data_posicao, cmc) VALUES
  ('vendas',1,'2026-09-15',10),('vendas',2,'2026-09-15',5),('vendas',3,'2026-09-15',7),
  ('vendas',8,'2026-09-15',1000),('vendas',9,'2026-09-15',3),('vendas',4,'2026-09-15',2),
  ('vendas',1,'2026-09-16',999),
  ('vendas',1,'2026-08-15',10),
  ('colacor_vendas',1,'2026-09-15',50),
  ('colacor_vendas',1,'2026-07-15',50),
  ('colacor_vendas',1,'2026-06-15',50),
  ('vendas',1,'2026-05-15',10),('vendas',5,'2026-05-15',1);

-- Pedidos oben 2026-09: faturado (itens válidos + lixo + fora_giro + sem qtd), cancelado, excluído.
WITH p AS (INSERT INTO public.sales_orders (id, account, status, order_date_kpi) VALUES
  ('00000000-0000-0000-0000-000000000901','oben','faturado','2026-09-03'),
  ('00000000-0000-0000-0000-000000000902','oben','cancelado','2026-09-04'),
  ('00000000-0000-0000-0000-000000000903','oben','faturado','2026-09-05'),
  ('00000000-0000-0000-0000-000000000904','oben','faturado','2026-10-01'),
  ('00000000-0000-0000-0000-000000000905','colacor','faturado','2026-09-10'),
  ('00000000-0000-0000-0000-000000000801','oben','faturado','2026-08-10'),
  ('00000000-0000-0000-0000-000000000601','colacor','faturado','2026-06-10'),
  ('00000000-0000-0000-0000-000000000501','oben','faturado','2026-05-10')
  RETURNING id) SELECT 1;
UPDATE public.sales_orders SET deleted_at = now() WHERE id = '00000000-0000-0000-0000-000000000903';
INSERT INTO public.order_items (sales_order_id, omie_codigo_produto, quantity, unit_price) VALUES
  -- 901: incluídos 2×10 + 1×5 + 3×7 = 46 de CMV; venda 2×30 + 1×10 + 3×20 = 130
  ('00000000-0000-0000-0000-000000000901',1,2,30),
  ('00000000-0000-0000-0000-000000000901',2,1,10),
  ('00000000-0000-0000-0000-000000000901',3,3,20),
  -- lixo: 1 × R$ 615.100.000,58 (fora_teto)
  ('00000000-0000-0000-0000-000000000901',4,1,615100000.58),
  -- imobilizado (tipo 08) e uso e consumo (família)
  ('00000000-0000-0000-0000-000000000901',8,1,1500),
  ('00000000-0000-0000-0000-000000000901',9,1,5),
  -- sem quantidade (NULL e 0)
  ('00000000-0000-0000-0000-000000000901',1,null,30),
  ('00000000-0000-0000-0000-000000000901',1,0,30),
  -- cancelado / excluído / outro mês / outra empresa: nada disso conta em oben 2026-09
  ('00000000-0000-0000-0000-000000000902',1,100,30),
  ('00000000-0000-0000-0000-000000000903',1,100,30),
  ('00000000-0000-0000-0000-000000000904',1,100,30),
  ('00000000-0000-0000-0000-000000000905',1,100,30),
  -- oben 2026-08: produto 1 com CMC (venda 90) + produto 5 SEM CMC (venda 10) ⇒ cobertura 0,9
  ('00000000-0000-0000-0000-000000000801',1,3,30),
  ('00000000-0000-0000-0000-000000000801',5,1,10),
  -- colacor 2026-06: só bonificação (preço 0) ⇒ sem venda valorada
  ('00000000-0000-0000-0000-000000000601',1,2,0),
  -- oben 2026-05: cobertura crua 0,949995 (arredonda 0,9500): o gate decide pelo número mostrado
  ('00000000-0000-0000-0000-000000000501',1,1,94999.5),
  ('00000000-0000-0000-0000-000000000501',2,1,5000.5);
SQL
}

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
J()   { Pq -c "SELECT public.fin_cmv_gerencial_mes('$1', $2, $3) #>> '{$4}'"; }

asserts() {
  echo "── A1–A4: oben 2026-09 (positivo + baldes) ──"
  eq "A1 valor = Σ qtd×CMC dos incluídos (2×10+1×5+3×7)" "$(J oben 2026 9 valor)" "46.00"
  eq "A1b cobertura 100%" "$(J oben 2026 9 cobertura)" "1.0000"
  eq "A2 lixo de R\$ 615 mi vai para fora_teto" "$(J oben 2026 9 fora_teto,itens)" "1"
  eq "A2b venda do incluído não carrega o lixo" "$(J oben 2026 9 incluido,venda)" "130.00"
  eq "A3 imobilizado (tipo 08) + uso e consumo = fora_giro" "$(J oben 2026 9 fora_giro,itens)" "2"
  eq "A4 qtd NULL/0 = sem_quantidade" "$(J oben 2026 9 sem_quantidade,itens)" "2"
  eq "A4b itens do mês = só o pedido faturado não excluído (8 linhas)" "$(J oben 2026 9 itens)" "8"
  eq "A4c CMC do dia 15, nunca o do dia 16" "$(J oben 2026 9 data_cmc)" "2026-09-15"

  echo "── A5–A7: ausente ≠ zero ──"
  eq "A5 cobertura 90% ⇒ valor NULL" "$(J oben 2026 8 valor)" ""
  eq "A5b motivo cobertura_insuficiente" "$(J oben 2026 8 motivo)" "cobertura_insuficiente"
  eq "A5c parcial visível em incluido.cmv" "$(J oben 2026 8 incluido,cmv)" "30.00"
  eq "A6 mês com pedido mas sem snapshot ⇒ valor NULL" "$(J oben 2026 10 valor)" ""
  eq "A6b motivo sem_snapshot_cmc" "$(J oben 2026 10 motivo)" "sem_snapshot_cmc"
  eq "A6c mês sem nada ⇒ NULL, não 0" "$(J oben 2019 1 valor)" ""
  eq "A7 snapshot sem itens faturados ⇒ motivo sem_itens_faturados" "$(J colacor 2026 7 motivo)" "sem_itens_faturados"
  eq "A7a … e valor NULL" "$(J colacor 2026 7 valor)" ""
  eq "A7b colacor 2026-09 usa colacor_vendas" "$(J colacor 2026 9 valor)" "5000.00"
  eq "A7c colacor_sc não se aplica" "$(J colacor_sc 2026 9 motivo)" "nao_se_aplica"
  eq "A7d colacor_sc valor NULL" "$(J colacor_sc 2026 9 valor)" ""
  eq "A7e itens só a preço 0 ⇒ sem_venda_valorada (não incoerência)" "$(J colacor 2026 6 motivo)" "sem_venda_valorada"
  eq "A7f … valor NULL" "$(J colacor 2026 6 valor)" ""
  eq "A10 margem dos itens = 1 − 46/130" "$(J oben 2026 9 margem_itens)" "0.6462"
  eq "A10b margem NULL sem valor" "$(J oben 2026 8 margem_itens)" ""
  eq "A11 gate pela cobertura arredondada (0,9500 passa)" "$(J oben 2026 5 cobertura)" "0.9500"
  eq "A11b … e o valor sai" "$(J oben 2026 5 valor)" "10.00"

  echo "── A8–A9: fronteira e coluna ──"
  local r
  r="$(P -tA 2>&1 <<'SQL' || true
SET ROLE authenticated;
DO $$ BEGIN
  PERFORM public.fin_cmv_gerencial_mes('oben', 2026, 9);
  RAISE NOTICE 'SENTINELA_A8_EXECUTOU';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'SENTINELA_A8_NEGADO';
END $$;
SQL
)"
  case "$r" in *SENTINELA_A8_NEGADO*) ok "A8 authenticated NÃO executa a função (42501)";; *) bad "A8 authenticated executou ou erro inesperado: $r";; esac
  r="$(P -tA 2>&1 <<'SQL' || true
SET ROLE anon;
DO $$ BEGIN
  PERFORM public.fin_cmv_gerencial_mes('oben', 2026, 9);
  RAISE NOTICE 'SENTINELA_A8B_EXECUTOU';
EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'SENTINELA_A8B_NEGADO';
END $$;
SQL
)"
  case "$r" in *SENTINELA_A8B_NEGADO*) ok "A8b anon NÃO executa a função (42501)";; *) bad "A8b anon executou ou erro inesperado: $r";; esac
  eq "A8c service_role executa" "$(Pq -q -c "SET ROLE service_role; SELECT public.fin_cmv_gerencial_mes('oben',2026,9)->>'versao'")" "cmv-gerencial-v1"
  eq "A9 cmc_snapshot.saldo existe sem DEFAULT" "$(Pq -c "SELECT count(*) FROM information_schema.columns WHERE table_name='cmc_snapshot' AND column_name='saldo' AND column_default IS NULL")" "1"
  eq "A9b linha antiga fica com saldo NULL (não 0)" "$(Pq -c "SELECT count(*) FROM public.cmc_snapshot WHERE saldo IS NULL")" "13"
}

suite() {  # suite <nome-db> <arquivo.sql> → FAIL desta suíte em $FAIL_SUITE
  local antes=$FAIL
  preparar "$1"
  if ! P -q -f "$2" > "$TMP/$1.apply.log" 2>&1; then
    bad "apply de $(basename "$2") falhou: $(tail -c 300 "$TMP/$1.apply.log")"
  else
    asserts
  fi
  FAIL_SUITE=$((FAIL - antes))
}

echo "═══ CONTROLE: script real (com a postcondição) ═══"
suite controle "$SCRIPT"
[ "$FAIL_SUITE" = "0" ] || { echo "❌ CONTROLE VERMELHO — falsificação não roda sobre base vermelha"; echo "RESULTADO: $PASS ok / $FAIL fail"; exit 1; }
echo "✅ controle verde ($PASS asserts)"

# ── FALSIFICAÇÃO: espelho sem o bloco $post$ (cada sabotagem prova o ASSERT, não a postcondição) ──
sem_post() { awk '/^DO \$post\$/{exit} {print}' "$SCRIPT"; }
sabotar() {  # sabotar <nome> <sed-expr> <assert esperado vermelho>
  local f="$TMP/sab-$1.sql"
  sem_post | sed -e "$2" > "$f"
  if cmp -s "$f" <(sem_post); then echo "  ❌ sabotagem $1 não alterou o script (sed sem efeito)"; FAIL=$((FAIL+1)); return; fi
  local pass0=$PASS fail0=$FAIL
  echo "═══ SABOTAGEM $1 (espera vermelho em $3) ═══"
  suite "sab_$1" "$f" > "$TMP/sab-$1.log" 2>&1 || true
  # a suíte sabotada TEM de ter vermelho no assert mirado; restauramos os contadores globais.
  if grep -q "❌ $3" "$TMP/sab-$1.log"; then
    PASS=$pass0; FAIL=$fail0; ok "falsificação $1 → $3 ficou VERMELHO"
  else
    PASS=$pass0; FAIL=$fail0; bad "falsificação $1 → $3 seguiu VERDE (assert sem dente)"; sed -n '1,40p' "$TMP/sab-$1.log"
  fi
}
sabotar cobertura 's/WHEN calc.cobertura >= calc.cobertura_minima THEN round(calc.cmv_inc, 2)/ELSE round(calc.cmv_inc, 2)/' "A5 "
sabotar snapshot  's/WHEN calc.snapshot_linhas = 0 OR calc.n_inc = 0 OR calc.cobertura IS NULL THEN NULL/WHEN calc.n_inc = 0 THEN 0/' "A6c"
sabotar teto      's/WHEN venda > teto_linha OR coalesce(q \* cmc, 0) > teto_linha THEN .fora_teto./WHEN false THEN '"'"'fora_teto'"'"'/' "A2 "
sabotar giro      's/WHEN classe = .fora_giro. THEN .fora_giro./WHEN false THEN '"'"'fora_giro'"'"'/' "A3 "
sabotar status    "s/AND so.status = 'faturado'/AND true/" "A4b"
sabotar dia15     's/make_date(p_ano, p_mes, 15) AS data_cmc/make_date(p_ano, p_mes, 16) AS data_cmc/' "A1 "
sabotar revoke    's/FROM PUBLIC, anon, authenticated;/FROM PUBLIC;/' "A8 "
sabotar excluido  's/AND so.deleted_at IS NULL/AND true/' "A4b"
sabotar contas    "s/WHEN 'oben' THEN 'vendas' WHEN 'colacor' THEN 'colacor_vendas'/WHEN 'oben' THEN 'colacor_vendas' WHEN 'colacor' THEN 'vendas'/" "A1 "
sabotar valorada  "s/WHEN calc.cobertura IS NULL THEN 'sem_venda_valorada'/WHEN false THEN 'sem_venda_valorada'/" "A7e"
sabotar arredonda 's/THEN round(agg.v_inc \/ (agg.v_inc + agg.v_sem_cmc), 4) END AS cobertura/THEN agg.v_inc \/ (agg.v_inc + agg.v_sem_cmc) END AS cobertura/' "A11b"

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
