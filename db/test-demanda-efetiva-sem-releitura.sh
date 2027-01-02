#!/usr/bin/env bash
# Prova PG17 das migrations 20270101210000 e 20270101220000 (esta, no bloco "receita").
# A primeira: v_sku_demanda_efetiva devolve o MESMO conjunto de linhas e lê a tabela de vendas
# uma vez por ramo, não uma vez por par da receita. Mede LEITURAS (loops do plano), não segundos: com hash/merge join
# desligados o laço aninhado é certo, e a view antiga serve de controle vermelho na mesma execução.
# Pré-req: brew install postgresql@17. Uso: bash db/test-demanda-efetiva-sem-releitura.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export LC_ALL="${LC_ALL:-C}"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}"; PORT="${PORT:-5497}"
MIG="$ROOT/supabase/migrations/20270101210000_reposicao_demanda_efetiva_sem_releitura.sql"
MIG2="$ROOT/supabase/migrations/20270101220000_reposicao_malha_oben_resolve_par_antes.sql"
TMPD="$(mktemp -d /tmp/demef.XXXXXX)"; DATA="$TMPD/d"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LC_ALL" >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $TMPD -c listen_addresses='' -c autovacuum=off" -l "$TMPD/log" -w start >/dev/null
P() { "$PGBIN/psql" -X -q -tA -v ON_ERROR_STOP=1 -h "$TMPD" -p "$PORT" -U postgres -d postgres "$@"; }
P -f "$ROOT/db/stubs-supabase.sql" >/dev/null 2>&1
P -f "$ROOT/supabase/schema-extensions-prelude.sql" >/dev/null 2>&1
sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$ROOT/supabase/schema-snapshot.sql" | grep -vE '^\\(un)?restrict ' > "$TMPD/snap.sql"
P --single-transaction -f "$TMPD/snap.sql" >/dev/null

UIDM=00000000-0000-0000-0000-0000000000aa; UIDE=00000000-0000-0000-0000-0000000000ee
P >/dev/null <<SQL
-- o snapshot não traz as permissões de prod
GRANT USAGE ON SCHEMA public, private TO authenticated;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO authenticated;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public, private TO authenticated;
SET session_replication_role = replica;
INSERT INTO auth.users(id) VALUES ('$UIDM');
INSERT INTO auth.users(id) VALUES ('$UIDE');
INSERT INTO user_roles(user_id, role) VALUES ('$UIDM', 'master'), ('$UIDE', 'employee');
-- 40 pais, 1 insumo cada; 1 pai com receita repetida em venda de CFOP fora da lista e de outra empresa
INSERT INTO omie_products(omie_codigo_produto, codigo, descricao, account, ativo, unidade)
SELECT b + i, 'PAI' || i, 'PAI', a, true, 'UN' FROM generate_series(1, 40) i, (VALUES ('colacor', 1000), ('oben', 2000)) t(a, b)
UNION ALL SELECT b + i, 'INS' || i, 'INS', a, true, 'L' FROM generate_series(1, 40) i, (VALUES ('colacor', 3000), ('oben', 4000)) t(a, b);
INSERT INTO pcp_malha_staging(omie_codigo_produto, empresa, payload, sync_run_id, synced_at)
SELECT 1000 + i, 'colacor', jsonb_build_object('ident', jsonb_build_object('idProduto', 1000 + i), 'itens',
  jsonb_build_array(jsonb_build_object('idProdMalha', 3000 + i, 'quantProdMalha', 0.5, 'unidProdMalha', 'L', 'percPerdaProdMalha', 0))), 1, now()
FROM generate_series(1, 40) i;
INSERT INTO venda_items_history(empresa, nfe_chave_acesso, nfe_numero, data_emissao, sku_codigo_omie, sku_codigo, quantidade, cfop)
SELECT CASE WHEN n % 11 = 0 THEN 'COLACOR' ELSE 'OBEN' END, 'K' || n, n::text, current_date - n % 90, 2001 + n % 40, 'PAI',
       CASE WHEN n % 13 = 0 THEN 0 ELSE 1 + n % 5 END, CASE WHEN n % 7 = 0 THEN '5949' ELSE '5102' END
FROM generate_series(1, 800) n;
-- substituicao aplicada no insumo e no pai, codigo ambiguo, insumo so na Colacor, perda e unidade divergente
INSERT INTO sku_substituicao(empresa, sku_codigo_antigo, sku_codigo_novo, status, acao_parametros, data_substituicao)
VALUES ('OBEN', '4001', '4002', 'aplicada', 'consolidar_demanda', current_date), ('OBEN', '2003', '2004', 'aplicada', 'consolidar_demanda', current_date),
       ('OBEN', '4005', '999999', 'aplicada', 'consolidar_demanda', current_date);
INSERT INTO omie_products(omie_codigo_produto, codigo, descricao, account, ativo, unidade) VALUES (4906, 'INS6', 'CLONE', 'oben', true, 'L');
-- o mesmo codigo Omie nas duas contas: sem o filtro de conta a busca do produto duplicaria a linha
INSERT INTO omie_products(omie_codigo_produto, codigo, descricao, account, ativo, unidade) VALUES (4009, 'OUTRO', 'COLISAO', 'colacor', true, 'UN');
DELETE FROM omie_products WHERE omie_codigo_produto = 4007;
UPDATE omie_products SET unidade = 'KG' WHERE omie_codigo_produto = 4008;
RESET session_replication_role;
ANALYZE;
CREATE TABLE malha_antes AS SELECT * FROM v_pcp_malha_oben_cand;
CREATE TABLE antes AS SELECT * FROM v_sku_demanda_efetiva;
SQL

dif() { P -c "SELECT count(*) FROM ((TABLE v_sku_demanda_efetiva EXCEPT ALL TABLE antes) UNION ALL (TABLE antes EXCEPT ALL TABLE v_sku_demanda_efetiva)) d"; }
# o mesmo como usuário logado: a RLS filtra por baixo, e o superusuário não a veria
dif_logado() { P -c "GRANT SELECT ON antes TO authenticated; SET request.jwt.claim.sub='$1'; SET request.jwt.claims='{\"sub\":\"$1\",\"role\":\"authenticated\"}'; SET ROLE authenticated; SELECT count(*) FROM ((TABLE v_sku_demanda_efetiva EXCEPT ALL TABLE antes) UNION ALL (TABLE antes EXCEPT ALL TABLE v_sku_demanda_efetiva)) d"; }
# maior nº de leituras de venda_items_history em um nó do plano, como usuário logado
leituras() { P -c "SET enable_hashjoin=off; SET enable_mergejoin=off; SET request.jwt.claim.sub='$UIDM'; SET request.jwt.claims='{\"sub\":\"$UIDM\",\"role\":\"authenticated\"}'; SET ROLE authenticated; EXPLAIN (ANALYZE, FORMAT JSON) SELECT * FROM v_sku_demanda_efetiva" \
  | python3 -c '
import json,sys
m=[]
def a(n):
    if n.get("Relation Name")=="venda_items_history": m.append(int(n["Actual Loops"]))
    for c in n.get("Plans",[]): a(c)
a(json.load(sys.stdin)[0]["Plan"]); print(max(m) if m else "SEM_NO")'; }
OK=0
ig() { if [ "$2" = "$3" ]; then OK=$((OK + 1)); echo "  ok $1"; else echo "  FALHOU $1: esperado=$2 obtido=$3"; exit 1; fi; }
vermelho() { case "$3" in ''|*[!0-9]*) echo "  FALHOU $1: sem medida ('$3')"; exit 1;; esac
  if [ "$2" = "$3" ]; then echo "  FALHOU $1: a sabotagem passou ($3)"; exit 1; else OK=$((OK + 1)); echo "  ok $1 (vermelho: $3)"; fi; }
aplica() { P -v VERBOSITY=verbose --single-transaction -f "$1" >/dev/null 2>"$TMPD/err"; }

echo "controle: a view antiga"
ig "fixture explode a receita" t "$(P -c "SELECT count(*) > 100 FROM antes WHERE valor_total IS NULL AND sku_codigo_omie > 4000")"
vermelho "view antiga rele as vendas por par" 1 "$(leituras)"
P -c "SELECT relacl::text FROM pg_class WHERE oid='v_sku_demanda_efetiva'::regclass" > "$TMPD/acl"

echo "migration"
aplica "$MIG"; aplica "$MIG"
ig "mesmas linhas" 0 "$(dif)"
ig "mesmas linhas, master logado" 0 "$(dif_logado "$UIDM")"
ig "mesmas linhas, employee logado" 0 "$(dif_logado "$UIDE")"
ig "vendas lidas uma vez por ramo" 1 "$(leituras)"
ig "ACL intacto" "$(cat "$TMPD/acl")" "$(P -c "SELECT relacl::text FROM pg_class WHERE oid='v_sku_demanda_efetiva'::regclass")"
ig "sem papel de staff, zero linhas" 0 "$(P -c "SET request.jwt.claim.sub='00000000-0000-0000-0000-0000000000bb'; SET request.jwt.claims='{\"sub\":\"00000000-0000-0000-0000-0000000000bb\"}'; SET ROLE authenticated; SELECT count(*) FROM v_sku_demanda_efetiva")"

( P -c "BEGIN; SELECT count(*) FROM v_sku_demanda_efetiva; SELECT pg_sleep(6); COMMIT" >/dev/null ) & LEITOR=$!
for _ in $(seq 50); do [ "$(P -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event='PgSleep'")" = 1 ] && break; sleep 0.1; done
if aplica "$MIG"; then echo "  FALHOU: aplicou com a view em uso"; exit 1; fi
grep -q "55P03" "$TMPD/err" || { echo "  FALHOU: abortou por outro motivo"; cat "$TMPD/err"; exit 1; }
OK=$((OK + 1)); echo "  ok com a view em uso, desiste em 2 s"; wait "$LEITOR"

echo "sabotagens (so a view, sem PRE/POS)"
sed -n '/^CREATE OR REPLACE VIEW/,/;$/p' "$MIG" > "$TMPD/v.sql"
sabota() { sed "$1" "$TMPD/v.sql" > "$TMPD/s.sql"; cmp -s "$TMPD/v.sql" "$TMPD/s.sql" && { echo "  FALHOU sabotagem inerte: $1"; exit 1; }; P -f "$TMPD/s.sql" >/dev/null; }
P -f "$TMPD/v.sql"; ig "linha de base verde" "0/1" "$(dif)/$(leituras)"
sabota 's/AS MATERIALIZED/AS NOT MATERIALIZED/'; vermelho "sem MATERIALIZED" 1 "$(leituras)"
sabota "s/'5108'::text, /'5108'::text, '5949'::text, /"; vermelho "CFOP a mais" 0 "$(dif)"
sabota 's/ AND v.quantidade > 0::numeric//'; vermelho "sem corte de quantidade" 0 "$(dif)"
sabota 's/v.quantidade \* mo.quantidade/v.quantidade/'; vermelho "sem fator da receita" 0 "$(dif)"
P -c "CREATE OR REPLACE VIEW v_sku_demanda_efetiva WITH (security_invoker=true) AS $(P -c "SELECT rtrim(pg_get_viewdef('v_sku_demanda_efetiva'::regclass),';')") LIMIT 5"
if aplica "$MIG"; then echo "  FALHOU: a PRE aceitou view desconhecida"; exit 1; fi
grep -q 'PRE FALHOU' "$TMPD/err" || { echo "  FALHOU: recusou por outro motivo"; cat "$TMPD/err"; exit 1; }
OK=$((OK + 1)); echo "  ok PRE recusa view desconhecida"

echo "receita (20270101220000)"
P -f "$TMPD/v.sql"
dif_m() { P -c "SELECT count(*) FROM ((TABLE v_pcp_malha_oben_cand EXCEPT ALL TABLE malha_antes) UNION ALL (TABLE malha_antes EXCEPT ALL TABLE v_pcp_malha_oben_cand)) d"; }
# a busca do produto final depende do par ja resolvido? 1 = o indice recebe p.comp_oben; 0 = cruza antes de resolver
por_par() { P -c "SET enable_hashjoin=off; SET enable_mergejoin=off; SET enable_seqscan=off; SET request.jwt.claim.sub='$UIDM'; SET request.jwt.claims='{\"sub\":\"$UIDM\",\"role\":\"authenticated\"}'; SET ROLE authenticated; EXPLAIN SELECT * FROM v_pcp_malha_oben_cand" | grep -c 'Index Cond: ((omie_codigo_produto = p.comp_oben)' || true; }
ig "fixture cobre substituicao, ambiguo, ausente" t "$(P -c "SELECT bool_or(comp_oben=4002 AND comp_codigo_prd='INS1') AND bool_or(n_comp_oben=2) AND bool_or(comp_oben IS NULL) AND bool_or(comp_oben=999999 AND un_estoque IS NULL) FROM malha_antes")"
ig "controle: a antiga nao busca pelo par" 0 "$(por_par)"
aplica "$MIG2"; aplica "$MIG2"
ig "mesmas linhas da receita" 0 "$(dif_m)"
ig "mesmas linhas da demanda" 0 "$(dif)"
ig "demanda igual para employee logado" 0 "$(dif_logado "$UIDE")"
ig "busca o produto pelo par resolvido" 1 "$(por_par)"
sed -n '/^CREATE OR REPLACE VIEW/,/;$/p' "$MIG2" > "$TMPD/v.sql"
sabota 's/COALESCE(ec.novo, cob.omie) AS comp_oben/cob.omie AS comp_oben/'; vermelho "ignora substituicao do insumo" 0 "$(dif_m)"
sabota 's/COALESCE(ep.novo, pob.omie) AS pai_oben/pob.omie AS pai_oben/'; vermelho "ignora substituicao do pai" 0 "$(dif_m)"
sabota "s/ AND cfin.account = 'oben'::text//"; vermelho "produto de outra conta" 0 "$(dif_m)"
sabota 's/LEFT JOIN omie_products cfin/JOIN omie_products cfin/'; vermelho "perde par sem produto" 0 "$(dif_m)"
echo "PROVA_COMPLETA $OK asserts"
