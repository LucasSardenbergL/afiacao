#!/usr/bin/env bash
# PROVA — ciclo de oportunidade: cada SKU comprado UMA vez, no pedido da campanha (ou aumento) dele
# (20261222193000_oportunidade_item_unico.sql).
#
# Schema: snapshot + definições vivas da prod (fixture de 2026-10-01) + a 20261001023000, e a função PREDECESSORA
# tirada da 20261205160000 (a PRÉ confere o md5 da prod). As views são as reais, não fixture. Relógio controlado
# por `test.agora` (`public.now()` é TRIPWIRE sem ele). D = qua 12/03/2025.
# ANTES da migration o mesmo cenário mostra a repetição; depois, sabotagens INLINE no corpo instalado, uma por
# vez, cada uma tem de reproduzir o resultado errado que declara; ao fim o estado real é conferido de novo.
#
# Rodar: bash db/test-oportunidade-item-unico.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5591}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/supabase/migrations/20261222193000_oportunidade_item_unico.sql"
MIG_FUNCAO="$REPO_ROOT/supabase/migrations/20261205160000_tint_politica_wp_motor.sql"
MIG_BASE="$REPO_ROOT/supabase/migrations/20261001023000_hoje_sp_familia_data_ciclo.sql"
FIX="$REPO_ROOT/db/fixtures/hoje-sp-data-ciclo-prod-20261001.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=24

# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-oport-unico.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
"$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d postgres -q -c "ALTER DATABASE prove SET lc_messages='$HARNESS_LC';"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
CAMINHO="-c search_path=public,pg_catalog"
MEIO_DIA='2025-03-12T15:00:00Z'      # 12:00 BRT de D
Ler() {   # <instante> <sql...> — numa transação que volta atrás; o erro vira o VALOR lido
  local agora="$1" args=(); shift
  for s in "$@"; do args+=(-c "$s"); done
  PGOPTIONS="-c test.agora=$agora -c client_min_messages=warning" P -tAq -c BEGIN "${args[@]}" -c ROLLBACK 2>&1 || true
}
PASS=0; FAIL=0
eq() {
  if [ "$3" = "$4" ]; then PASS=$((PASS+1)); echo "  ✅ $1 OK — $2"
  else FAIL=$((FAIL+1)); echo "  ❌ $1 FALHOU — $2: esperado [$4], veio [$(printf '%s' "$3" | tr '\n' ' ' | head -c 300)]"; fi
}

# ── schema de prod ────────────────────────────────────────────────────────────
sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$SNAP" | grep -vE '^\\(un)?restrict ' > "$TMPD/snap.sql"
P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q -c "CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT NULL::uuid \$f\$;"
P -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null
P --single-transaction -q -f "$TMPD/snap.sql" >/dev/null 2>"$TMPD/snap.err" || { echo "INFRA: snapshot não carregou"; tail -5 "$TMPD/snap.err"; exit 1; }
P -q <<'SQL'
CREATE OR REPLACE FUNCTION public.now() RETURNS timestamptz LANGUAGE plpgsql STABLE AS $f$
DECLARE v text := nullif(pg_catalog.current_setting('test.agora', true), '');
BEGIN
  IF v IS NULL THEN RAISE EXCEPTION 'TRIPWIRE: now() lido sem test.agora' USING ERRCODE = 'Z9T01'; END IF;
  RETURN v::timestamptz;
END $f$;
DROP FUNCTION IF EXISTS public.set_config(text, text, boolean);
SQL
PGOPTIONS="$CAMINHO" P -q -f "$FIX" >/dev/null
P -q -c "GRANT ALL ON public.v_promocao_avaliacao_hoje, public.v_oportunidade_economica_hoje TO anon, authenticated, service_role;"
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG_BASE" >/dev/null
# A predecessora viva, e a política WP (piloto) como tabela: vazia = desligada, que é o estado da prod.
python3 - "$MIG_FUNCAO" "$TMPD/pred.sql" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
ini = s.index("CREATE OR REPLACE FUNCTION public.gerar_pedidos_oportunidade_ciclo("); fim = s.index("$function$;", ini) + len("$function$;")
open(sys.argv[2], "w", encoding="utf-8").write(s[ini:fim] + "\n")
PY
P -q <<'SQL'
CREATE TABLE public._piloto (sku text, sku_par text);
DROP FUNCTION IF EXISTS public.tint_politica_wp_skus_piloto(text);
CREATE FUNCTION public.tint_politica_wp_skus_piloto(p_empresa text) RETURNS TABLE (sku text, sku_par text)
  LANGUAGE sql STABLE AS $f$ SELECT sku, sku_par FROM public._piloto $f$;
SQL
PGOPTIONS="$CAMINHO" P -q -f "$TMPD/pred.sql" >/dev/null

# ── semente: fornecedor F com 2 campanhas (8201, 8202) e 2 aumentos (7301, 7302); fornecedor G com a 8203 ──
#   7101 só na 8201 · 7102 só na 8202 · 7103 nas duas (10% e 20%) · 7104 em 2 faixas da 8201 (10% a partir de 30;
#   11% a partir de 600, que rende mais em R$ bruto e PERDE no líquido: 300 dias de estoque) · 7105 na 8201 e no
#   aumento 7301 · 7106 só no aumento 7301 · 7107 só no 7302 · 7108 na 8203 · 7109 na 8201, mas já em pedido
#   normal ativo · 7110 nas duas com a MESMA oferta (empate) · 7111 na 8202 e no aumento 7302
#   8204 (F) NÃO permite pedido de oportunidade: 7101 a 30% (mais que na 8201) e 7112 só nela · 7113 em 2 faixas da
#   8201 (10% a partir de 30; 15% a partir de 600) e no aumento 7301: a quantidade vem do aumento e não chega a 600
P -q <<'SQL'
SET session_replication_role = replica;
INSERT INTO public.empresa_configuracao_custos (empresa, selic_anual, spread_oportunidade, armazenagem_fisica, custo_pedido_manual, custo_pedido_api)
VALUES ('OBEN', 10, 3, 2, 50, 5) ON CONFLICT DO NOTHING;
CREATE TEMP TABLE sk AS SELECT s, CASE WHEN s = 7108 THEN 'FORN G' ELSE 'FORN F' END AS f FROM generate_series(7101, 7113) s;
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
SELECT s, 'SKU-' || s, 'oben', 'Produto ' || s, 'FAM-' || s, true, '00' FROM sk;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo,
                                   habilitado_reposicao_automatica, tipo_reposicao, demanda_media_diaria, classe_abc, ativo)
SELECT 'OBEN', s, 'Produto ' || s, f, 3, 5, false, 'manual', 2, 'A', true FROM sk;
INSERT INTO public.venda_items_history (empresa, data_emissao, sku_codigo_omie, sku_codigo, quantidade, valor_unitario, valor_total, cfop, nfe_chave_acesso)
SELECT 'OBEN', d, s, 'SKU-' || s, 10, 20, 200, '5102', 'NFE-' || s || '-' || d FROM sk, unnest(ARRAY[DATE '2025-03-03', DATE '2025-02-14', DATE '2025-01-20']) d;
INSERT INTO public.promocao_campanha (id, empresa, fornecedor_nome, nome, tipo_origem, estado, data_inicio, data_fim, data_corte_pedido, permite_pedido_oportunidade) VALUES
  (8201, 'OBEN', 'FORN F', 'A', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true),
  (8202, 'OBEN', 'FORN F', 'B', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true),
  (8203, 'OBEN', 'FORN G', 'C', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true),
  (8204, 'OBEN', 'FORN F', 'D', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', false);
INSERT INTO public.promocao_item (id, campanha_id, sku_codigo_fornecedor, sku_codigo_omie, desconto_perc, volume_minimo, ativo, confirmado) VALUES
  (1, 8201, 'F1', '7101', 10, 30, true, true), (2, 8202, 'F2', '7102', 10, 30, true, true),
  (3, 8201, 'F3', '7103', 10, 30, true, true), (4, 8202, 'F3', '7103', 20, 30, true, true),
  (5, 8201, 'F4', '7104', 10, 30, true, true), (6, 8201, 'F4', '7104', 11, 600, true, true),
  (7, 8201, 'F5', '7105', 10, 30, true, true), (8, 8203, 'F8', '7108', 10, 30, true, true),
  (9, 8201, 'F9', '7109', 10, 30, true, true),
  (10, 8201, 'F0', '7110', 10, 30, true, true), (11, 8202, 'F0', '7110', 10, 30, true, true),
  (12, 8202, 'FA', '7111', 10, 30, true, true),
  (13, 8204, 'F1', '7101', 30, 30, true, true), (14, 8204, 'FB', '7112', 10, 30, true, true),
  (15, 8201, 'FC', '7113', 10, 30, true, true), (16, 8201, 'FC', '7113', 15, 600, true, true);
INSERT INTO public.fornecedor_aumento_anunciado (id, empresa, fornecedor_nome, nome, data_vigencia, estado) VALUES
  (7301, 'OBEN', 'FORN F', 'Aumento 1', '2025-03-20', 'ativo'), (7302, 'OBEN', 'FORN F', 'Aumento 2', '2025-03-25', 'ativo');
INSERT INTO public.fornecedor_aumento_item (id, aumento_id, categoria_fornecedor, aumento_perc, confirmado, ativo) VALUES
  (7311, 7301, 'CAT1', 8, true, true), (7312, 7302, 'CAT2', 8, true, true);
INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie) VALUES
  (7311, 'FAM-7105'), (7311, 'FAM-7106'), (7311, 'FAM-7113'), (7312, 'FAM-7107'), (7312, 'FAM-7111');
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo)
VALUES (9801, 'OBEN', 'FORN F', '2025-03-12', 'aprovado_aguardando_disparo', 'normal');
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha)
VALUES (9801, '7109', 20, 20, 50, 1000);
SQL
P -q -c "ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_catalog, pg_temp;"

# Um pedido por linha lógica: evento[sku#item da promoção ...]
gera() { printf "DO \$\$ BEGIN PERFORM public.gerar_pedidos_oportunidade_ciclo('OBEN', DATE '2025-03-12'%s); END \$\$" "${1:-}"; }
LISTA="SELECT coalesce(string_agg(ev || '[' || itens || ']', ' ' ORDER BY ev), 'nenhum') FROM (
  SELECT p.origem_evento_id AS ev, coalesce(string_agg(i.sku_codigo_omie || coalesce('#' || i.promocao_item_id, ''), ' ' ORDER BY i.sku_codigo_omie, i.promocao_item_id), 'VAZIO') AS itens
    FROM public.pedido_compra_sugerido p LEFT JOIN public.pedido_compra_item i ON i.pedido_id = p.id
   WHERE p.tipo_ciclo LIKE 'oportunidade_%' GROUP BY p.id) x"
ciclo() { Ler "$MEIO_DIA" "$(gera)" "$LISTA"; }
CERTO="7301[7106] 7302[7107] 8201[7101#1 7104#5 7105#7 7110#10 7113#15] 8202[7102#2 7103#4 7111#12] 8203[7108#8]"

echo "── ANTES (a predecessora, igual à prod)"
eq A0 "controle: a view traz 7101, 7103, 7104, 7110 e 7113 duas vezes (as ofertas alternativas)" \
  "$(Ler "$MEIO_DIA" "SELECT string_agg(sku_codigo_omie || 'x' || n, ' ' ORDER BY sku_codigo_omie) FROM (SELECT sku_codigo_omie, count(*) n FROM public.v_oportunidade_economica_hoje GROUP BY 1 HAVING count(*) > 1) t")" "7101x2 7103x2 7104x2 7110x2 7113x2"
TODOS_PROMO="7101#1 7101#13 7102#2 7103#3 7103#4 7104#5 7104#6 7105#7 7110#10 7110#11 7111#12 7112#14 7113#15 7113#16"
eq A1 "o defeito: todo item do fornecedor em TODOS os pedidos dele" "$(ciclo)" \
  "7301[7106 7107] 7302[7106 7107] 8201[$TODOS_PROMO] 8202[$TODOS_PROMO] 8203[7108#8] 8204[$TODOS_PROMO]"

tenta() {
  local s; s="$(PGOPTIONS="$CAMINHO -c test.agora=$MEIO_DIA -c client_min_messages=warning" P -q -c BEGIN -f "$1" -c "SELECT 'PASSOU' AS r" -c ROLLBACK 2>&1 || true)"
  case "$s" in *"PRE FALHOU"*) echo PRE ;; *"POS1 FALHOU"*) echo POS1 ;; *"POS2 FALHOU"*) echo POS2 ;; *"POS3 FALHOU"*) echo POS3 ;;
    *PASSOU*) echo PASSOU ;; *) printf 'OUTRO: %s' "$s" | head -c 300 ;; esac
}
troca() {   # <de> <para> <saida> — a migration com um trecho trocado, que tem de ocorrer 1x
  python3 - "$MIG" "$@" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read(); de, para, out = sys.argv[2:5]
if s.count(de) != 1: sys.exit("troca não aplicável: %d ocorrência(s) de %r" % (s.count(de), de))
open(out, "w", encoding="utf-8").write(s.replace(de, para))
PY
}
echo "── a PRÉ e a PÓS"
eq G0 "controle: a migration íntegra passa" "$(tenta "$MIG")" PASSOU
troca "'8da9fd081a092868676bec761be45fb2'" "'00000000000000000000000000000000'" "$TMPD/g1.sql"
eq G1 "função viva que não é a revisada: aborta na PRÉ" "$(tenta "$TMPD/g1.sql")" PRE
troca "SELECT DISTINCT ON (voeh.sku_codigo_omie) *," "SELECT *," "$TMPD/g2.sql"
eq G2 "corpo adulterado: a PÓS recusa" "$(tenta "$TMPD/g2.sql")" POS1
troca " SET search_path TO 'public', 'pg_temp'
AS " "AS " "$TMPD/g3.sql"
eq G3 "sem search_path: a PÓS recusa" "$(tenta "$TMPD/g3.sql")" POS2
troca "DO \$post\$" "REVOKE EXECUTE ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) FROM PUBLIC;
DO \$post\$" "$TMPD/g4.sql"
eq G4 "ACL mexido: a PÓS recusa" "$(tenta "$TMPD/g4.sql")" POS3

aplica() { PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$1" >/dev/null
           P -q -c "ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_catalog, pg_temp;"; }
aplica "$MIG"; echo "migration aplicada: $(basename "$MIG")"
eq G5 "re-aplicar passa" "$(tenta "$MIG")" PASSOU

echo "── DEPOIS"
eq D1 "cada SKU uma vez, no pedido do evento dele; 7109 (já em pedido normal) de fora" "$(ciclo)" "$CERTO"
eq D2 "rodar de novo no mesmo dia não acumula" "$(Ler "$MEIO_DIA" "$(gera)" "$(gera)" "$LISTA")" "$CERTO"
eq D3 "num_skus e valor_total de cada cabeçalho batem com os itens dele" \
  "$(Ler "$MEIO_DIA" "$(gera)" "SELECT count(*) || ' divergentes=' || count(*) FILTER (WHERE num_skus <> n OR valor_total IS DISTINCT FROM v)
     FROM (SELECT p.num_skus, p.valor_total, count(i.*) n, sum(i.qtde_final * i.preco_sem_desconto) v FROM public.pedido_compra_sugerido p
             LEFT JOIN public.pedido_compra_item i ON i.pedido_id = p.id WHERE p.tipo_ciclo LIKE 'oportunidade_%' GROUP BY p.id) t")" "5 divergentes=0"
eq D4 "só o cenário pedido: aumento_apenas" "$(Ler "$MEIO_DIA" "$(gera ", ARRAY['aumento_apenas']")" "$LISTA")" "7301[7106] 7302[7107]"
eq D5 "SKU sem fornecedor: o pedido nasce COM o item, não vazio" \
  "$(Ler "$MEIO_DIA" "UPDATE public.sku_parametros SET fornecedor_nome = NULL WHERE sku_codigo_omie = 7108" "$(gera)" "$LISTA")" "$CERTO"
eq D6 "reserva do grupo WP com piloto ligado continua valendo (par do 7109 bloqueia o 7101)" \
  "$(Ler "$MEIO_DIA" "INSERT INTO public._piloto VALUES ('7101', '7109')" "$(gera)" "$LISTA")" "${CERTO/7101#1 /}"
SEM_CUSTO="UPDATE public.empresa_configuracao_custos SET selic_anual = NULL"
eq D7 "custo de capital ausente: fica a faixa de menor quantidade, não a de maior desconto" \
  "$(Ler "$MEIO_DIA" "ALTER TABLE public.empresa_configuracao_custos ALTER selic_anual DROP NOT NULL" "$SEM_CUSTO" "$(gera)" "$LISTA")" "$CERTO"

echo "── sabotagens (uma por vez, no corpo instalado)"
sabota() {   # <de> <para>
  python3 - "$MIG" "$TMPD/sab.sql" "$@" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read(); out, de, para = sys.argv[2:5]
ini = s.index("CREATE OR REPLACE FUNCTION public.gerar_pedidos_oportunidade_ciclo("); b = s[ini:s.index("$function$;", ini) + len("$function$;")]
if b.count(de) != 1: sys.exit("sabotagem não aplicável: %r" % de)
open(out, "w", encoding="utf-8").write(b.replace(de, para) + "\n")
PY
  aplica "$TMPD/sab.sql"
}
PROMO1="7101#1 7102#2 7103#4 7104#5 7105#7 7110#10 7111#12 7113#15"
sabota "   AND pc.origem_evento_id IS NOT DISTINCT FROM COALESCE(o.evento_promo_id, o.evento_aumento_id);" ";"
eq S1 "sem o evento na ligação: volta a repetir entre campanhas e aumentos" "$(ciclo)" "7301[7106 7107] 7302[7106 7107] 8201[$PROMO1] 8202[$PROMO1] 8203[7108#8]"
sabota "SELECT DISTINCT ON (voeh.sku_codigo_omie) *," "SELECT *,"
eq S2 "sem a oferta única: o SKU volta 2 vezes, mesmo com a ligação certa" "$(ciclo)" \
  "7301[7106] 7302[7107] 8201[7101#1 7103#3 7104#5 7104#6 7105#7 7110#10 7113#15 7113#16] 8202[7102#2 7103#4 7110#11 7111#12] 8203[7108#8]"
sabota "- voeh.custo_capital_efetivo_perc" "- 0 * voeh.custo_capital_efetivo_perc"
eq S3 "pela economia BRUTA: escolhe a faixa de 600 do 7104" "$(ciclo)" "${CERTO/7104#5/7104#6}"
sabota "ON pc.fornecedor_nome IS NOT DISTINCT FROM o.fornecedor_nome" "ON pc.fornecedor_nome = o.fornecedor_nome"
eq S4 "com '=' no fornecedor: o pedido sem fornecedor nasce vazio" \
  "$(Ler "$MEIO_DIA" "UPDATE public.sku_parametros SET fornecedor_nome = NULL WHERE sku_codigo_omie = 7108" "$(gera)" "$LISTA")" "${CERTO/7108#8/VAZIO}"
sabota "AND pcp.permite_pedido_oportunidade = true" ""
eq S6 "sem a permissão: a campanha proibida ganha o 7101 e compra o 7112" "$(ciclo)" "${CERTO/7101#1 /} 8204[7101#13 7112#14]"
sabota "COALESCE(voeh.qtde_oportunidade >= (SELECT pim.volume_minimo FROM promocao_item pim WHERE pim.id = voeh.promo_item_id), true) DESC," ""
eq S7 "sem o volume mínimo: 7113 leva o desconto da faixa de 600" "$(ciclo)" "${CERTO/7113#15/7113#16}"
sabota "             voeh.qtde_oportunidade,
" ""
eq S8 "sem a menor quantidade: custo ausente compra a faixa de 600 do 7104" \
  "$(Ler "$MEIO_DIA" "ALTER TABLE public.empresa_configuracao_custos ALTER selic_anual DROP NOT NULL" "$SEM_CUSTO" "$(gera)" "$LISTA")" "${CERTO/7104#5/7104#6}"
aplica "$TMPD/pred.sql"
eq S5 "a predecessora de volta: o defeito volta" "$(ciclo)" "7301[7106 7107] 7302[7106 7107] 8201[$TODOS_PROMO] 8202[$TODOS_PROMO] 8203[7108#8] 8204[$TODOS_PROMO]"
aplica "$MIG"
eq Z1 "estado real restaurado" "$(ciclo)" "$CERTO"

echo "PASS=$PASS  FAIL=$FAIL"
if [ "$FAIL" -eq 0 ] && [ "$PASS" -ne "$TOTAL_ESPERADO" ]; then
  echo "❌ $PASS asserts, esperados $TOTAL_ESPERADO — a prova foi truncada"; exit 1
fi
[ "$FAIL" -eq 0 ]
