#!/usr/bin/env bash
# Prova PG17 da META MANUAL (20261226030000): ponto de pedido + máximo fixados por humano, que NENHUM
# escritor automático altera. Aplica a migration REAL; os corpos ANTERIORES (os de produção) são obtidos
# removendo da própria migration as linhas [META MANUAL] — e o PRE da migration confere o md5 deles
# contra o medido em produção, então um corpo errado aqui aborta no setup.
#   bash db/test-meta-manual.sh > /tmp/t.log 2>&1; echo "exit=$?"
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5497}"
SLUG="meta-manual"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL="${LC_ALL:-C}"
export LANG="$LC_ALL"
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMP="$(dirname "$DATA")"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1: esperado [$3], veio [$2]"; fi; }

MIG="$REPO_ROOT/supabase/migrations/20261226030000_reposicao_meta_manual.sql"
corpo() { awk -v n="FUNCTION public.$1(" 'index($0,"CREATE OR REPLACE") && index($0,n){p=1} p{print} p&&/^\$function\$;/{exit}' "$MIG"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $f$ SELECT nullif(current_setting('test.uid', true), '')::uuid $f$;
CREATE SCHEMA IF NOT EXISTS private;
CREATE FUNCTION private.cap_compras_escrever(uuid) RETURNS boolean LANGUAGE sql STABLE AS $f$ SELECT $1 = '11111111-1111-1111-1111-111111111111' $f$;
CREATE TABLE public.company_config(key text PRIMARY KEY, value text);
CREATE TABLE public.sku_parametros(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), empresa text NOT NULL, sku_codigo_omie bigint NOT NULL,
  sku_descricao text, fornecedor_nome text, demanda_media_diaria numeric, demanda_desvio_padrao numeric,
  demanda_coef_variacao numeric, demanda_dias_com_movimento int, valor_vendido_90d numeric,
  lt_medio_dias_uteis numeric, lt_desvio_padrao_dias numeric, lt_p95_dias numeric, fonte_leadtime text,
  z_score numeric, estoque_seguranca numeric, ponto_pedido numeric, estoque_minimo numeric,
  cobertura_alvo_dias int, estoque_maximo numeric, ultima_atualizacao_calculo timestamptz,
  habilitado_reposicao_automatica boolean DEFAULT true, tipo_reposicao text DEFAULT 'automatica',
  UNIQUE (empresa, sku_codigo_omie));
CREATE TABLE public.reposicao_param_pin(empresa text, sku_codigo_omie text, ponto_pedido_rejeitado numeric NOT NULL,
  estoque_maximo_rejeitado numeric NOT NULL, pinado_em timestamptz NOT NULL DEFAULT now(), pinado_por uuid,
  PRIMARY KEY (empresa, sku_codigo_omie));
CREATE TABLE public.reposicao_param_auto_log(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), run_id uuid, empresa text, sku_codigo_omie text, sku_descricao text,
  status text CHECK (status IN ('aplicado','segurado','pinado','bloqueado_validacao')),
  ponto_pedido_antes numeric, ponto_pedido_depois numeric, estoque_minimo_antes numeric, estoque_minimo_depois numeric,
  estoque_maximo_antes numeric, estoque_maximo_depois numeric, estoque_seguranca_antes numeric, estoque_seguranca_depois numeric,
  cobertura_antes numeric, cobertura_depois numeric, impacto_rs numeric, qtde_compra_antes numeric, qtde_compra_depois numeric,
  custo_unitario numeric, custo_fonte text, demanda_media_diaria numeric, lt_medio_dias_uteis numeric,
  classe_consolidada text, z_score numeric, revertido_em timestamptz, revertido_por uuid, criado_em timestamptz DEFAULT now(),
  ponto_pedido_sugerido numeric, estoque_maximo_sugerido numeric);
CREATE TABLE public.pedido_compra_sugerido(id bigint PRIMARY KEY, empresa text, status text, data_ciclo date);
CREATE TABLE public.pedido_compra_item(pedido_id bigint, sku_codigo_omie bigint, qtde_final numeric);
CREATE TABLE public.sku_estoque_atual(empresa text, sku_codigo_omie text, estoque_fisico numeric, estoque_pendente_entrada numeric);
CREATE TABLE public.inventory_position(omie_codigo_produto bigint, account text, cmc numeric, preco_medio numeric);
CREATE TABLE public.v_sku_parametros_sugeridos(  -- cenario controlado no lugar da view
  empresa text, sku_codigo_omie bigint, sku_descricao text, fornecedor_nome text, estoque_minimo_sugerido numeric,
  ponto_pedido_sugerido numeric, estoque_maximo_sugerido numeric, estoque_seguranca_sugerido numeric,
  cobertura_alvo_dias int, demanda_media_diaria numeric, demanda_sigma_diario numeric, coef_variacao_ordem numeric,
  num_ordens int, valor_total_90d numeric, lead_time_medio numeric, lead_time_desvio numeric, lt_p95_dias numeric,
  fonte_leadtime text, z_aplicado numeric, classe_consolidada text);
SQL
corpo atualizar_parametros_numericos_skus | sed '/\[META MANUAL\]/d' | P -q
corpo reverter_parametro_auto | awk '/\[META MANUAL\]/{skip=4} skip>0{skip--; next} {print}' | P -q

echo "== migration real (2x: idempotente)"
P -q --single-transaction -f "$MIG"
P -q --single-transaction -f "$MIG"
ok "migration aplica duas vezes"

semear() {
  P -q <<'SQL'
TRUNCATE public.sku_parametros, public.v_sku_parametros_sugeridos, public.reposicao_param_pin, public.reposicao_param_auto_log;
INSERT INTO public.sku_parametros(empresa,sku_codigo_omie,ponto_pedido,estoque_minimo,estoque_maximo,estoque_seguranca,cobertura_alvo_dias)
VALUES ('OBEN',1,4,3,6,3,17),('OBEN',2,4,3,6,3,17);
INSERT INTO public.v_sku_parametros_sugeridos
SELECT 'OBEN',s,'d','f',4,5,9,4,20,0.1,0.1,1,3,100,7,1,9,'x',1.6,'AY' FROM (VALUES (1),(2)) t(s);
SQL
}
par() { Pq -c "SELECT ponto_pedido||'/'||estoque_maximo||' '||coalesce(estoque_minimo::text,'nulo')||' '||coalesce(estoque_seguranca::text,'nulo') FROM public.sku_parametros WHERE sku_codigo_omie=$1"; }
recalc() { Pq -c "SELECT public.atualizar_parametros_numericos_skus('OBEN','00000000-0000-0000-0000-0000000000aa')" >/dev/null; }
fixar() { P -q -c "SET test.uid='11111111-1111-1111-1111-111111111111'; UPDATE public.sku_parametros SET meta_manual_ponto_pedido=$2, meta_manual_estoque_maximo=$3 WHERE sku_codigo_omie=$1"; }

echo "== meta fixada"
semear; fixar 1 2 3
eq "fixar impoe a meta e baixa minimo/seguranca junto" "$(par 1)" "2/3 2 2"
eq "autoria carimbada" "$(Pq -c "SELECT meta_manual_por||' '||(meta_manual_em IS NOT NULL) FROM sku_parametros WHERE sku_codigo_omie=1")" "11111111-1111-1111-1111-111111111111 true"
recalc
eq "recalculo NAO altera o fixado" "$(par 1)" "2/3 2 2"
eq "CONTROLE: recalculo altera o vizinho nao fixado" "$(par 2)" "5/9 4 4"
eq "fixado fica fora do log" "$(Pq -c "SELECT count(*) FROM reposicao_param_auto_log WHERE sku_codigo_omie='1'")" "0"
eq "log diz aplicado no vizinho" "$(Pq -c "SELECT status FROM reposicao_param_auto_log WHERE sku_codigo_omie='2'")" "aplicado"
eq "demanda do fixado continua atualizando" "$(Pq -c "SELECT demanda_media_diaria FROM sku_parametros WHERE sku_codigo_omie=1")" "0.1"
P -q -c "UPDATE sku_parametros SET ponto_pedido=50, estoque_maximo=90, estoque_minimo=40, meta_manual_por=NULL WHERE sku_codigo_omie=1"
eq "qualquer outro escritor tambem e barrado" "$(par 1)" "2/3 2 2"
eq "autoria nao se apaga por fora" "$(Pq -c "SELECT meta_manual_por FROM sku_parametros WHERE sku_codigo_omie=1")" "11111111-1111-1111-1111-111111111111"
P -q -c "INSERT INTO sku_parametros(empresa,sku_codigo_omie,ponto_pedido,estoque_maximo,meta_manual_ponto_pedido,meta_manual_estoque_maximo) VALUES ('OBEN',3,9,9,0,1)"
eq "INSERT fixado; minimo ausente continua ausente" "$(par 3)" "0/1 nulo nulo"

echo "== usuario logado (SET ROLE authenticated)"
P -q -c "GRANT USAGE ON SCHEMA public, auth TO authenticated; GRANT SELECT, UPDATE ON sku_parametros TO authenticated"
comprador() {  # $1 = SET do UPDATE; devolve 'ok' ou a marca do ramo
  Pq -c "SET test.uid='11111111-1111-1111-1111-111111111111'; SET ROLE authenticated; DO \$\$ BEGIN UPDATE public.sku_parametros SET $1 WHERE sku_codigo_omie=1; PERFORM set_config('t.r','ok',false); EXCEPTION WHEN raise_exception THEN IF position('desmarque' IN SQLERRM)=0 THEN RAISE; END IF; PERFORM set_config('t.r','meta_fixada',false); END \$\$; SELECT current_setting('t.r')"
}
eq "usuario mudando so o ponto recebe erro" "$(comprador "ponto_pedido=10, estoque_maximo=20")" "meta_fixada"
eq "CONTROLE: usuario muda outro campo do fixado" "$(comprador "fornecedor_nome='z'")" "ok"
eq "usuario troca a meta junto" "$(comprador "ponto_pedido=1, estoque_maximo=5, meta_manual_ponto_pedido=1, meta_manual_estoque_maximo=5") $(par 1)" "ok 1/5 1 1"
eq "recalculo disparado por usuario nao da erro" "$(Pq -c "SET test.uid='11111111-1111-1111-1111-111111111111'; SELECT atualizar_parametros_numericos_skus('OBEN') >= 0") $(par 1)" "t 1/5 1 1"
P -q -c "UPDATE sku_parametros SET estoque_minimo=2, estoque_seguranca=2 WHERE sku_codigo_omie=1"
fixar 1 2 3
P -q -c "UPDATE sku_parametros SET estoque_minimo=2, estoque_seguranca=2 WHERE sku_codigo_omie=1"

echo "== reverter"
LOG=$(Pq -c "INSERT INTO reposicao_param_auto_log(empresa,sku_codigo_omie,status,ponto_pedido_antes,ponto_pedido_depois,estoque_minimo_antes,estoque_minimo_depois,estoque_maximo_antes,estoque_maximo_depois,estoque_seguranca_antes,estoque_seguranca_depois,cobertura_antes,cobertura_depois) VALUES ('OBEN','1','aplicado',7,2,2,2,9,3,2,2,17,17) RETURNING id")
rev() { Pq -c "SET test.uid='11111111-1111-1111-1111-111111111111'; SELECT public.reverter_parametro_auto('$1')"; }
eq "reverter item fixado responde conflito" "$(rev "$LOG")" "conflito"
LOG2=$(Pq -c "SELECT id FROM reposicao_param_auto_log WHERE sku_codigo_omie='2'")
eq "CONTROLE: reverter item livre funciona" "$(rev "$LOG2") $(par 2)" "revertido 4/6 3 3"

echo "== desfixar"
P -q -c "UPDATE sku_parametros SET meta_manual_ponto_pedido=NULL, meta_manual_estoque_maximo=NULL WHERE sku_codigo_omie=1"
eq "autoria some ao desfixar" "$(Pq -c "SELECT count(*) FROM sku_parametros WHERE sku_codigo_omie=1 AND meta_manual_em IS NULL AND meta_manual_por IS NULL")" "1"
recalc
eq "recalculo volta a mandar" "$(par 1)" "5/9 4 4"

echo "== CHECK"
rejeita() {
  local r
  r=$(Pq -c "DO \$\$ BEGIN UPDATE public.sku_parametros SET meta_manual_ponto_pedido=$2, meta_manual_estoque_maximo=$3 WHERE sku_codigo_omie=2; RAISE EXCEPTION 'passou' USING ERRCODE='ZZ001'; EXCEPTION WHEN check_violation THEN PERFORM set_config('t.r','barrou',false); WHEN SQLSTATE 'ZZ001' THEN PERFORM set_config('t.r','aceitou',false); END \$\$; SELECT current_setting('t.r')")
  eq "CHECK: $1" "$r" "${4:-barrou}"
}
rejeita "so o ponto" 2 NULL
rejeita "so o maximo" NULL 3
rejeita "ponto negativo" -1 3
rejeita "maximo zero" 0 0
rejeita "maximo abaixo do ponto" 5 4
rejeita "NaN" "'NaN'" "'NaN'"
rejeita "infinito" 1 "'Infinity'"
rejeita "CONTROLE: par valido" 2 3 aceitou

echo "== PRE: corpo desconhecido em producao aborta"
P -q -c "CREATE TABLE salvo AS SELECT pg_get_functiondef('public.reverter_parametro_auto(uuid)'::regprocedure) d"
P -q -c "CREATE OR REPLACE FUNCTION public.reverter_parametro_auto(p_log_id uuid) RETURNS text LANGUAGE sql AS 'SELECT ''x''::text'"
if P -q --single-transaction -f "$MIG" > "$TMP/pre.log" 2>&1; then bad "PRE deixou passar corpo alterado"
elif grep -q "PRE FALHOU: reverter_parametro_auto" "$TMP/pre.log"; then ok "PRE barra corpo alterado"
else bad "abortou por outro motivo"; fi
P -q -c "DO \$\$ BEGIN EXECUTE (SELECT d FROM salvo); END \$\$"

echo "== falsificacao (uma camada por vez, com controle verde)"
semear; fixar 1 2 3; recalc
eq "CONTROLE antes de sabotar" "$(par 1)" "2/3 2 2"
# F1: sem o gatilho, um escritor direto fura a meta
P -q -c "ALTER TABLE sku_parametros DISABLE TRIGGER sku_parametros_impor_meta_manual"
P -q -c "UPDATE sku_parametros SET ponto_pedido=50, estoque_maximo=90 WHERE sku_codigo_omie=1"
if [ "$(par 1)" != "2/3 2 2" ]; then ok "F1: sem gatilho a meta e furada (assert tem dente)"; else bad "F1: sabotagem nao pegou"; fi
P -q -c "ALTER TABLE sku_parametros ENABLE TRIGGER sku_parametros_impor_meta_manual"
# F2: recalculo antigo -> o log mente 'aplicado'
corpo atualizar_parametros_numericos_skus | sed '/\[META MANUAL\]/d' | P -q
semear; fixar 1 2 3; recalc
eq "F2: recalculo antigo loga aplicado sem aplicar" "$(Pq -c "SELECT status FROM reposicao_param_auto_log WHERE sku_codigo_omie='1'")" "aplicado"
eq "F2: e o gatilho sozinho ainda segura a meta" "$(par 1)" "2/3 2 2"
# F3: reverter antigo -> erro do gatilho em vez de 'conflito' (derrubaria reverter_run_auto inteiro)
corpo reverter_parametro_auto | awk '/\[META MANUAL\]/{skip=4} skip>0{skip--; next} {print}' | P -q
LOG=$(Pq -c "INSERT INTO reposicao_param_auto_log(empresa,sku_codigo_omie,status,ponto_pedido_antes,ponto_pedido_depois,estoque_minimo_antes,estoque_minimo_depois,estoque_maximo_antes,estoque_maximo_depois,estoque_seguranca_antes,estoque_seguranca_depois,cobertura_antes,cobertura_depois) SELECT 'OBEN','1','aplicado',7,2,2,2,9,3,2,2,cobertura_alvo_dias,cobertura_alvo_dias FROM sku_parametros WHERE sku_codigo_omie=1 RETURNING id")
if rev "$LOG" > "$TMP/f3.log" 2>&1; then bad "F3: reverter antigo devia estourar no gatilho"
elif grep -q "Meta fixada no item 1" "$TMP/f3.log"; then ok "F3: reverter antigo estoura (o lote inteiro cairia); o novo responde conflito"
else bad "F3: falhou por outro motivo"; fi
P -q --single-transaction -f "$MIG"
semear; fixar 1 2 3; recalc
eq "restaurado: fixado resiste e fica fora do log" "$(par 1) $(Pq -c "SELECT count(*) FROM reposicao_param_auto_log WHERE sku_codigo_omie='1'")" "2/3 2 2 0"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
