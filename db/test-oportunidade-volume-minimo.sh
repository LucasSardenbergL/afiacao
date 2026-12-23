#!/usr/bin/env bash
# PROVA — promoção com volume mínimo + aumento: o desconto da promoção só vale se a compra atinge o mínimo
# (20261223120000_oportunidade_volume_minimo_com_aumento.sql).
#
# Schema: snapshot + definições vivas da prod (fixture de 2026-10-01) + a 20261001023000 + a 20261222190000, que é a
# PREDECESSORA da view (a PRÉ confere o md5 da prod), e a função do ciclo da 20261222193000. Relógio controlado por
# `test.agora` (`public.now()` é TRIPWIRE sem ele). D = qua 12/03/2025.
# ANTES da migration o mesmo cenário mostra o desconto fabricado; depois, sabotagens INLINE na view instalada, uma
# por vez, cada uma tem de reproduzir o resultado errado que declara; ao fim o estado real é conferido de novo.
#
# Rodar: bash db/test-oportunidade-volume-minimo.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5593}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/supabase/migrations/20261223120000_oportunidade_volume_minimo_com_aumento.sql"
MIG_FUNCAO="$REPO_ROOT/supabase/migrations/20261222193000_oportunidade_item_unico.sql"
MIG_PRED="$REPO_ROOT/supabase/migrations/20261222190000_promocao_corte_vencido_e_custo_negativo.sql"
MIG_BASE="$REPO_ROOT/supabase/migrations/20261001023000_hoje_sp_familia_data_ciclo.sql"
FIX="$REPO_ROOT/db/fixtures/hoje-sp-data-ciclo-prod-20261001.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=19

# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-oport-volume.XXXXXX")"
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
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG_PRED" >/dev/null
# A função do ciclo como está na prod, e a política WP (piloto) desligada = vazia.
python3 - "$MIG_FUNCAO" "$TMPD/funcao.sql" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
ini = s.index("CREATE OR REPLACE FUNCTION public.gerar_pedidos_oportunidade_ciclo("); fim = s.index("$function$;", ini) + len("$function$;")
open(sys.argv[2], "w", encoding="utf-8").write(s[ini:fim] + "\n")
PY
P -q <<'SQL'
DROP FUNCTION IF EXISTS public.tint_politica_wp_skus_piloto(text);
CREATE FUNCTION public.tint_politica_wp_skus_piloto(p_empresa text) RETURNS TABLE (sku text, sku_par text)
  LANGUAGE sql STABLE AS $f$ SELECT NULL::text, NULL::text WHERE false $f$;
SQL
PGOPTIONS="$CAMINHO" P -q -f "$TMPD/funcao.sql" >/dev/null
P -q -c "ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_catalog, pg_temp;"

# ── semente: demanda 2/dia; aumento de 8% em 20/03 → a compra do aumento é 2 × 49 dias (até 30/04) = 98 ──
#   COM aumento: 7201 faixa 30 · 7202 faixa 600 · 7203 faixas 30 (10%) e 600 (15%) · 7204 faixas 500 e 600
#                7205 sem volume mínimo · 7207 faixa 98 (exata) · 7208 faixa 99 (uma a mais) · 7209 só o aumento
#                7210 faixa 600 em campanha que NÃO permite oportunidade · 7211 faixa 30, demanda ausente
#   SEM aumento: 7206 faixa 600
#   Aumento de 20% JÁ em vigor (10/03): 7212 faixa 600 · 7213 também com o de 20/03. 7214: entra em vigor HOJE (12/03)
P -q <<'SQL'
SET session_replication_role = replica;
INSERT INTO public.empresa_configuracao_custos (empresa, selic_anual, spread_oportunidade, armazenagem_fisica, custo_pedido_manual, custo_pedido_api)
VALUES ('OBEN', 10, 3, 2, 50, 5) ON CONFLICT DO NOTHING;
CREATE TEMP TABLE sk AS SELECT s FROM generate_series(7201, 7214) s;
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
SELECT s, 'SKU-' || s, 'oben', 'Produto ' || s, 'FAM-' || s, true, '00' FROM sk;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo,
                                   habilitado_reposicao_automatica, tipo_reposicao, demanda_media_diaria, classe_abc, ativo)
SELECT 'OBEN', s, 'Produto ' || s, 'FORN F', 3, 5, false, 'manual', CASE WHEN s <> 7211 THEN 2 END, 'A', true FROM sk;
INSERT INTO public.venda_items_history (empresa, data_emissao, sku_codigo_omie, sku_codigo, quantidade, valor_unitario, valor_total, cfop, nfe_chave_acesso)
SELECT 'OBEN', d, s, 'SKU-' || s, 10, 20, 200, '5102', 'NFE-' || s || '-' || d FROM sk, unnest(ARRAY[DATE '2025-03-03', DATE '2025-02-14', DATE '2025-01-20']) d;
INSERT INTO public.promocao_campanha (id, empresa, fornecedor_nome, nome, tipo_origem, estado, data_inicio, data_fim, data_corte_pedido, permite_pedido_oportunidade) VALUES
  (8201, 'OBEN', 'FORN F', 'A', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-14', true),
  (8204, 'OBEN', 'FORN F', 'D', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-14', false);
INSERT INTO public.promocao_item (id, campanha_id, sku_codigo_fornecedor, sku_codigo_omie, desconto_perc, volume_minimo, ativo, confirmado) VALUES
  (1, 8201, 'F1', '7201', 10, 30, true, true), (2, 8201, 'F2', '7202', 10, 600, true, true),
  (3, 8201, 'F3', '7203', 10, 30, true, true), (4, 8201, 'F3', '7203', 15, 600, true, true),
  (5, 8201, 'F4', '7204', 10, 500, true, true), (6, 8201, 'F4', '7204', 15, 600, true, true),
  (7, 8201, 'F5', '7205', 10, NULL, true, true), (8, 8201, 'F6', '7206', 10, 600, true, true),
  (9, 8201, 'F7', '7207', 10, 98, true, true), (10, 8201, 'F8', '7208', 10, 99, true, true),
  (11, 8204, 'F9', '7210', 10, 600, true, true), (12, 8201, 'FA', '7211', 10, 30, true, true),
  (13, 8201, 'FB', '7212', 10, 600, true, true);
INSERT INTO public.fornecedor_aumento_anunciado (id, empresa, fornecedor_nome, nome, data_vigencia, estado)
VALUES (7301, 'OBEN', 'FORN F', 'Aumento', '2025-03-20', 'ativo'), (7302, 'OBEN', 'FORN F', 'Vencido', '2025-03-10', 'vigente'),
       (7303, 'OBEN', 'FORN F', 'Hoje', '2025-03-12', 'vigente');
INSERT INTO public.fornecedor_aumento_item (id, aumento_id, categoria_fornecedor, aumento_perc, confirmado, ativo) VALUES
  (7311, 7301, 'CAT', 8, true, true), (7312, 7302, 'CAT2', 20, true, true), (7313, 7303, 'CAT3', 20, true, true);
INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie)
SELECT 7311, 'FAM-' || s FROM generate_series(7201, 7213) s WHERE s NOT IN (7206, 7212)
UNION ALL VALUES (7312, 'FAM-7212'), (7312, 'FAM-7213'), (7313, 'FAM-7214');
SQL

# uma linha da view = sku=cenário#item/desconto total x quantidade
VIEW="SELECT coalesce(string_agg(sku_codigo_omie || '=' || cenario || coalesce('#' || promo_item_id, '') || '/' || trunc(desconto_total_perc) || 'x' || coalesce(trunc(qtde_oportunidade)::text, 'nulo'), ' ' ORDER BY sku_codigo_omie, promo_item_id), 'vazia') FROM public.v_oportunidade_economica_hoje"
oport() { Ler "$MEIO_DIA" "$VIEW"; }
# o pedido do ciclo, por evento: sku#item@desconto aplicado
GERA="DO \$\$ BEGIN PERFORM public.gerar_pedidos_oportunidade_ciclo('OBEN', DATE '2025-03-12'); END \$\$"
LISTA="SELECT coalesce(string_agg(ev || '[' || itens || ']', ' ' ORDER BY ev), 'nenhum') FROM (
  SELECT p.origem_evento_id AS ev, string_agg(i.sku_codigo_omie || coalesce('#' || i.promocao_item_id, '') || '@' || trunc(i.desconto_perc_aplicado), ' ' ORDER BY i.sku_codigo_omie) AS itens
    FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id
   WHERE p.tipo_ciclo LIKE 'oportunidade_%' GROUP BY p.id) x"
ciclo() { Ler "$MEIO_DIA" "$GERA" "$LISTA"; }

PA=promo_e_aumento; AA=aumento_apenas
echo "── ANTES (a predecessora, igual à prod): o desconto da faixa não atingida entra"
eq A1 "7202, 7203#4, 7204, 7208 e 7210 com o desconto da promoção, comprando só 98" "$(oport)" \
  "7201=$PA#1/18x98 7202=$PA#2/18x98 7203=$PA#3/18x98 7203=$PA#4/23x98 7204=$PA#5/18x98 7204=$PA#6/23x98 7205=$PA#7/18x98 7206=promo_volume#8/10x600 7207=$PA#9/18x98 7208=$PA#10/18x98 7209=$AA/8x98 7210=$PA#11/18x98 7211=$PA#12/18xnulo 7212=$PA#13/30x98 7213=$AA/20x98 7214=$AA/20x98"
eq A2 "e o pedido do ciclo sai com o preço dele" "$(ciclo)" \
  "7301[7209@8 7213@20] 7303[7214@20] 8201[7201#1@18 7202#2@18 7203#3@18 7204#6@23 7205#7@18 7206#8@10 7207#9@18 7208#10@18 7212#13@30]"

# ── a PRÉ e a PÓS, numa transação que volta atrás ──
tenta() {
  local s; s="$(PGOPTIONS="$CAMINHO -c test.agora=$MEIO_DIA -c client_min_messages=warning" P -q -c BEGIN -f "$1" -c "SELECT 'PASSOU' AS r" -c ROLLBACK 2>&1 || true)"
  case "$s" in *"PRE FALHOU"*) echo PRE ;; *"POS1 FALHOU"*) echo POS1 ;; *"POS2 FALHOU"*) echo POS2 ;; *"POS3 FALHOU"*) echo POS3 ;;
    *PASSOU*) echo PASSOU ;; *) printf 'OUTRO: %s' "$s" | head -c 300 ;; esac
}
troca() {   # <de> <para> <saida> [view] — trecho que ocorre 1x, trocado; `view` = só o CREATE da view
  python3 - "$MIG" "$@" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read(); de, para, out = sys.argv[2:5]
if len(sys.argv) > 5: s = s[s.index("CREATE OR REPLACE VIEW "):s.index("DO $post$")]
if s.count(de) != 1: sys.exit("troca não aplicável: %d ocorrência(s) de %r" % (s.count(de), de))
open(out, "w", encoding="utf-8").write(s.replace(de, para))
PY
}
echo "── a PRÉ e a PÓS"
eq G0 "controle: a migration íntegra passa" "$(tenta "$MIG")" PASSOU
troca "('e09dd154a4c9fa7d57c43f5d590500bf'" "('00000000000000000000000000000000'" "$TMPD/g1.sql"
eq G1 "view viva que não é a revisada: aborta na PRÉ" "$(tenta "$TMPD/g1.sql")" PRE
troca ">= p.volume_minimo" "> p.volume_minimo" "$TMPD/g2.sql"
eq G2 "definição adulterada: a PÓS recusa" "$(tenta "$TMPD/g2.sql")" POS1
troca "  WITH (security_invoker = on)
  AS" "  AS" "$TMPD/g3.sql"
eq G3 "replace sem security_invoker: a PÓS recusa" "$(tenta "$TMPD/g3.sql")" POS2
troca "DO \$post\$" "REVOKE SELECT ON public.v_oportunidade_economica_hoje FROM anon;
DO \$post\$" "$TMPD/g4.sql"
eq G4 "ACL mexido no meio: a PÓS recusa" "$(tenta "$TMPD/g4.sql")" POS3

PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG" >/dev/null
echo "migration aplicada: $(basename "$MIG")"
eq G5 "re-aplicar passa" "$(tenta "$MIG")" PASSOU

CERTO="7201=$PA#1/18x98 7202=$AA/8x98 7203=$PA#3/18x98 7204=$AA/8x98 7205=$PA#7/18x98 7206=promo_volume#8/10x600 7207=$PA#9/18x98 7208=$AA/8x98 7209=$AA/8x98 7210=$AA/8x98 7211=$AA/8xnulo 7212=promo_volume#13/10x600 7213=$AA/8x98"
CERTO_CICLO="7301[7202@8 7204@8 7208@8 7209@8 7210@8 7213@8] 8201[7201#1@18 7203#3@18 7205#7@18 7206#8@10 7207#9@18 7212#13@10]"
echo "── DEPOIS"
eq D1 "faixa não atingida sai; 7204 (nenhuma atingida) fica com UMA linha, só do aumento" "$(oport)" "$CERTO"
eq D2 "o pedido do ciclo: sem o desconto da promoção, no pedido do aumento" "$(ciclo)" "$CERTO_CICLO"
eq D3 "7202: prazo do aumento (19/03), não o corte da promoção (14/03), e nada da campanha na linha" \
  "$(Ler "$MEIO_DIA" "SELECT data_limite_acao || ' ' || num_nulls(campanha_id, campanha_nome, promo_item_id, modo_promo, desconto_promo_perc, tem_negociacao_extra, promo_data_corte_pedido) FROM public.v_oportunidade_economica_hoje WHERE sku_codigo_omie = '7202'")" "2025-03-19 7"
eq D4 "sem o aumento, a faixa de 600 do 7202 volta a sugerir as 600" \
  "$(Ler "$MEIO_DIA" "UPDATE public.fornecedor_aumento_anunciado SET estado = 'cancelado'" "SELECT string_agg(cenario || '#' || promo_item_id || 'x' || trunc(qtde_oportunidade), ' ') FROM public.v_oportunidade_economica_hoje WHERE sku_codigo_omie = '7202'")" "promo_volume#2x600"
# A conta da quantidade aparece na junção E em qtde_oportunidade: têm de andar juntas em todo dia da campanha.
# Conta as linhas em que a promoção entrou sem atingir, ou ficou de fora atingindo (7207, mínimo 98: entra em alguns
# dias e sai em outros, então os dois lados são exercitados).
JUNTAS="SELECT count(*) FILTER (WHERE (v.promo_item_id IS NOT NULL) IS DISTINCT FROM (v.qtde_oportunidade >= i.volume_minimo)) || ' ' || count(v.promo_item_id)
  FROM public.promocao_item i JOIN public.v_oportunidade_economica_hoje v ON v.sku_codigo_omie = i.sku_codigo_omie WHERE i.id = 9"
D5=""
for dia in 03 08 11 12 13 14; do D5="$D5$(Ler "2025-03-${dia}T15:00:00Z" "$JUNTAS")|"; done
eq D5 "a junção e a quantidade concordam dia a dia (divergências, promoção presente)" "$D5" "0 1|0 1|0 1|0 1|0 0|0 0|"

echo "── sabotagens (uma por vez, na view instalada)"
sabota() {   # <de> <para> <asserção> <descrição> <resultado errado esperado>
  troca "$1" "$2" "$TMPD/sab.sql" view
  PGOPTIONS="$CAMINHO" P -q -f "$TMPD/sab.sql" >/dev/null
  eq "$3" "$4" "$(oport)" "$5"
}
sabota ">= p.volume_minimo" "> p.volume_minimo" S1 "mínimo exato (7207) deixa de valer" "${CERTO/7207=$PA#9\/18x98/7207=$AA/8x98}"
sabota "p.volume_minimo IS NULL OR " "" S2 "promoção sem volume mínimo (7205) some" "${CERTO/7205=$PA#7\/18x98/7205=$AA/8x98}"
sabota "a.aumento_evitado_perc IS NULL OR " "" S3 "faixa sem aumento (7206, 7212) some da lista" "$(sed -E 's/72(06|12)=promo_volume#[0-9]+\/10x600 //g' <<<"$CERTO")"
sabota "          WHERE v_sku_aumento_vigente.data_vigencia_efetiva > (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date
" "" S4 "aumento já em vigor volta a contar como evitável e esconde a oferta por volume (7212)" \
  "${CERTO/7212=promo_volume#13\/10x600 7213=$AA\/8x98/7212=$AA/20x98 7213=$AA/20x98 7214=$AA/20x98}"
# volta ao real pelo CREATE da view: a PRÉ da migration recusa, como deve, a view sabotada
troca "CREATE OR REPLACE VIEW " "CREATE OR REPLACE VIEW " "$TMPD/real.sql" view
PGOPTIONS="$CAMINHO" P -q -f "$TMPD/real.sql" >/dev/null
eq Z1 "estado real de volta" "$(oport)" "$CERTO"
eq Z2 "e o ciclo também" "$(ciclo)" "$CERTO_CICLO"

echo "──────── PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ]
