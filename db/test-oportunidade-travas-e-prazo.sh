#!/usr/bin/env bash
# PROVA — o ciclo de oportunidade respeita as travas do ciclo normal, sai na embalagem do portal, não perde o último dia e
# não duplica pedido em execuções simultâneas (20261223210000_oportunidade_travas_embalagem_e_prazo.sql).
#
# Cobre também os ramos da função que nenhuma prova executava na versão VIGENTE (as irmãs rodam corpos já substituídos):
# junção cabecalho × item, faixas alternativas, campanha proibida, compra recebida, erro com protocolo, janelas, piloto.
# Schema: snapshot + fixture + migrations que recriaram os objetos. Relógio em `test.agora` (`public.now()` é TRIPWIRE sem
# ele). ANTES mostra o defeito; depois, sabotagens INLINE, uma por vez, cada uma com o resultado errado que declara.
#
# Rodar: bash db/test-oportunidade-travas-e-prazo.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5643}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/supabase/migrations/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
MIG_PRED="$REPO_ROOT/supabase/migrations/20261223200000_oportunidade_preco_real_e_compra_da_diferenca.sql"
MIG_SUSP="$REPO_ROOT/supabase/migrations/20261101090000_reposicao_compra_suspensa.sql"
MIG_CAL="$REPO_ROOT/supabase/migrations/20261119100000_calendario_operacao.sql"
MIG_VIEW1="$REPO_ROOT/supabase/migrations/20261222190000_promocao_corte_vencido_e_custo_negativo.sql"
MIG_VIEW2="$REPO_ROOT/supabase/migrations/20261223120000_oportunidade_volume_minimo_com_aumento.sql"
MIG_BASE="$REPO_ROOT/supabase/migrations/20261001023000_hoje_sp_familia_data_ciclo.sql"
FIX="$REPO_ROOT/db/fixtures/hoje-sp-data-ciclo-prod-20261001.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=84

# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-oport-trava.XXXXXX")"
DATA="$TMPD/data"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMPD"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off -c TimeZone=UTC" -l "$TMPD/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
"$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d postgres -q -c "ALTER DATABASE prove SET lc_messages='$HARNESS_LC';"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
CAMINHO="-c search_path=public,pg_catalog"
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
# As views e a função como estão na prod, e a política WP (piloto) desligada = vazia.
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG_VIEW1" >/dev/null
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG_VIEW2" >/dev/null
python3 - "$MIG_PRED" "$MIG_SUSP" "$MIG_CAL" "$TMPD/pred.sql" "$TMPD/apoio.sql" <<'PY'
import sys
def corta(s, ini, fim):
    i = s.index(ini); return s[i:s.index(fim, i) + len(fim)] + "\n"
p, s, c = (open(a, encoding="utf-8").read() for a in sys.argv[1:4])
open(sys.argv[4], "w", encoding="utf-8").write(corta(p, "CREATE OR REPLACE FUNCTION public.gerar_pedidos_oportunidade_ciclo(", "$function$;"))
fn = c.index("CREATE OR REPLACE FUNCTION public.calendario_somar_dias_uteis_fornecedor("); tag = c[c.index("$", fn):]; tag = tag[:tag.index("$", 1) + 1]
corpo = c[fn:c.index(tag, c.index(tag, fn) + len(tag)) + len(tag)] + ";\n"
open(sys.argv[5], "w", encoding="utf-8").write("ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS disparo_claim_em timestamptz;\n" + corta(s, "CREATE TABLE IF NOT EXISTS public.reposicao_compra_suspensa (", "\n);") + corta(c, "CREATE TABLE IF NOT EXISTS public.calendario_operacao_fornecedor (", "\n);") + corpo)
PY
P -q <<'SQL'
DROP FUNCTION IF EXISTS public.tint_politica_wp_skus_piloto(text);
CREATE FUNCTION public.tint_politica_wp_skus_piloto(p_empresa text) RETURNS TABLE (sku text, sku_par text)
  LANGUAGE sql STABLE AS $f$ SELECT NULL::text, NULL::text WHERE false $f$;
SQL
PGOPTIONS="$CAMINHO -c test.agora=2025-03-01T15:00:00Z" P -q -f "$TMPD/apoio.sql" >/dev/null
PGOPTIONS="$CAMINHO" P -q -f "$TMPD/pred.sql" >/dev/null
caminho_teste() { P -q -c "ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_catalog, pg_temp; ALTER FUNCTION public.ciclo_oportunidade_do_dia(text, date) SET search_path = public, pg_catalog, pg_temp;"; }
caminho_prod()  { P -q -c "ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_temp; ALTER FUNCTION public.ciclo_oportunidade_do_dia(text, date) SET search_path = public, pg_temp;"; }

# ── semente: demanda 2/dia; aumento de 8% em 25/03 (ter). Véspera 24/03 (seg): necessidade 74 ──
#   Travas:   7601 livre · 7602 segurada · 7603 segurada e já reativada · 7604 não habilitado · 7605 reposição manual
#             7606 sem fornecedor · 7607 família não comprada · 7608 inativo no Omie · 7609 450ML
#   Portal (FORN P): 7610 código com fator 1 · 7611 sem código · 7612 fator 0,2 (74 -> 75) · 7613 fator 0,2 e 60 un de
#             12/03: sobra 36, faltam 38 -> 35 (a diferença arredonda para baixo)
#   Já comprado: 7614 falha_envio há 12 dias = 74 · 7615 falha_envio há 5 dias = nada · 7616 falha_envio há 12 dias COM
#             protocolo = nada · 7617 recebido, 7618 erro terminal com protocolo, 7619 erro terminal com nº no Omie:
#             60 un de 12/03 = 38 · 7620 oport. de ontem, 60 un: sobra 58 = 16 · 7621 normal há 8 dias = 74
#             falha_envio há 12 dias COM nº no Omie (7622), com disparo sem desfecho (7623) ou aceito no portal sem
#             protocolo (7624) = nada
#   Só na função das travas: 7650 405ML · 7651 tipo 04 · 7652 inativo no catálogo · 7653 código do portal em branco
#             7654 código só de outro fornecedor · 7655 segurada em OUTRA empresa = livre · 7657 fator absurdo
#   7601 tem fator 0,2 de OUTRO fornecedor e 7603 um fator inativo: nenhum dos dois arredonda
#   Promoção + aumento, vistos em 12/03 (necessidade 98): 7637 atinge a faixa · 7638 campanha que NÃO permite
#             7639 100 un de 05/03: sobra 86, faltam 12 < 30 = só pelo aumento
#   Piloto WP (só em `piloto`): 7640 e 7641 são par; 7641 tem 60 un de 12/03. 7642 e 7643 são par; 7643 tem NORMAL de 19/03
#   Promoção no corte (12/03), sem aumento: 7630 campanha 8301 · 7631 campanha 8302 · 7632 campanha que NÃO permite
#             7633 faixas de 30 (10%) e 600 (11%) · 7634 demanda zero · 7636 (FORN P) mínimo 32 com fator 0,2 = 35
P -q <<'SQL'
SET session_replication_role = replica;
SET test.agora = '2025-03-01T15:00:00Z';
INSERT INTO public.empresa_configuracao_custos (empresa, selic_anual, spread_oportunidade, armazenagem_fisica, custo_pedido_manual, custo_pedido_api)
VALUES ('OBEN', 10, 3, 2, 50, 5) ON CONFLICT DO NOTHING;
CREATE TEMP TABLE sk AS SELECT s, CASE WHEN s IN (7610, 7611, 7612, 7613, 7636, 7653, 7654, 7657) THEN 'FORN P' WHEN s <> 7606 THEN 'FORN F' END AS f
  FROM (SELECT generate_series(7601, 7624) s UNION ALL SELECT unnest(ARRAY[7630, 7631, 7632, 7633, 7634, 7636, 7637, 7638, 7639, 7640, 7641, 7642, 7643, 7650, 7651, 7652, 7653, 7654, 7655, 7657])) x;
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
SELECT s, 'SKU-' || s, 'oben', 'Produto ' || s || CASE s WHEN 7609 THEN ' 450ML' WHEN 7650 THEN ' 405ML' ELSE '' END, 'FAM-' || s, s <> 7652, CASE WHEN s = 7651 THEN '04' ELSE '00' END FROM sk;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo,
                                   habilitado_reposicao_automatica, tipo_reposicao, demanda_media_diaria, classe_abc, ativo)
SELECT 'OBEN', s, 'Produto ' || s, f, 3, 5, s <> 7604, CASE WHEN s = 7605 THEN 'manual' ELSE 'automatica' END, CASE WHEN s = 7634 THEN 0 ELSE 2 END, 'A', true FROM sk;
INSERT INTO public.venda_items_history (empresa, data_emissao, sku_codigo_omie, sku_codigo, quantidade, valor_unitario, valor_total, cfop, nfe_chave_acesso)
SELECT 'OBEN', d, s, 'SKU-' || s, 10, 20, 200, '5102', 'NFE-' || s || '-' || d FROM sk, unnest(ARRAY[DATE '2025-03-03', DATE '2025-02-14', DATE '2025-01-20']) d;
INSERT INTO public.reposicao_compra_suspensa (empresa, sku_codigo_omie, motivo, origem, revisar_em, reativado_em)
VALUES ('OBEN', 7602, 'teste', 'ciclo_ui', '2025-03-10', NULL), ('OBEN', 7603, 'teste', 'ciclo_ui', '2025-03-10', '2025-03-05'),
  ('COLACOR', 7655, 'teste', 'ciclo_ui', '2025-03-10', NULL);
INSERT INTO public.familia_nao_comprada (id, empresa, familia, motivo) VALUES (1, 'OBEN', 'FAM-7607', 'teste');
INSERT INTO public.sku_status_omie (empresa, sku_codigo_omie, ativo_no_omie) VALUES ('OBEN', '7608', false);
INSERT INTO public.fornecedor_habilitado_reposicao (empresa, fornecedor_nome, habilitado, horario_corte_pedido, lt_logistica_dias, canal_pedido)
VALUES ('OBEN', 'FORN P', true, '10:00', 7, 'portal_b2b');
INSERT INTO public.sku_fornecedor_externo (id, empresa, fornecedor_nome, sku_omie, sku_portal, fator_conversao, ativo) VALUES
  (1, 'OBEN', 'FORN P', '7610', 'P1', 1, true), (2, 'OBEN', 'FORN P', '7611', 'P2', 1, false), (3, 'OBEN', 'FORN P', '7612', 'P3', 0.2, true),
  (4, 'OBEN', 'FORN P', '7613', 'P4', 0.2, true), (5, 'OBEN', 'FORN P', '7636', 'P5', 0.2, true),
  (6, 'OBEN', 'FORN P', '7653', ' ', 1, true), (7, 'OBEN', 'FORN F', '7654', 'P7', 1, true), (8, 'OBEN', 'FORN P', '7657', 'P8', 2000000000, true),
  (9, 'OBEN', 'FORN P', '7601', 'P9', 0.2, true), (10, 'OBEN', 'FORN F', '7603', 'P10', 0.2, false);
INSERT INTO public.promocao_campanha (id, empresa, fornecedor_nome, nome, tipo_origem, estado, data_inicio, data_fim, data_corte_pedido, permite_pedido_oportunidade) VALUES
  (8301, 'OBEN', 'FORN F', 'A', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true),
  (8302, 'OBEN', 'FORN F', 'B', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true),
  (8303, 'OBEN', 'FORN F', 'C', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', false),
  (8304, 'OBEN', 'FORN P', 'D', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true);
INSERT INTO public.promocao_item (id, campanha_id, sku_codigo_fornecedor, sku_codigo_omie, desconto_perc, volume_minimo, ativo, confirmado) VALUES
  (1, 8301, 'F1', '7630', 10, 30, true, true), (2, 8302, 'F2', '7631', 12, 30, true, true), (3, 8303, 'F3', '7632', 30, 30, true, true),
  (4, 8301, 'F4', '7633', 10, 30, true, true), (5, 8301, 'F5', '7633', 11, 600, true, true), (6, 8301, 'F6', '7634', 10, 30, true, true),
  (7, 8304, 'F7', '7636', 10, 32, true, true),
  (8, 8301, 'F8', '7637', 10, 30, true, true), (9, 8303, 'F9', '7638', 30, NULL, true, true), (10, 8301, 'F10', '7639', 10, 30, true, true);
INSERT INTO public.fornecedor_aumento_anunciado (id, empresa, fornecedor_nome, nome, data_vigencia, estado)
VALUES (7301, 'OBEN', 'FORN F', 'Aumento', '2025-03-25', 'ativo');
INSERT INTO public.fornecedor_aumento_item (id, aumento_id, categoria_fornecedor, aumento_perc, confirmado, ativo) VALUES (7311, 7301, 'CAT', 8, true, true);
INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie) SELECT 7311, 'FAM-' || s FROM sk WHERE s NOT BETWEEN 7630 AND 7636 AND s < 7650;
CREATE TEMP TABLE ped (id int, dia date, st text, tipo text, sku text, q numeric, portal text, prot text, omie text);
INSERT INTO ped VALUES
  (9113, '2025-03-12', 'disparado', 'oportunidade_promo', '7613', 60, NULL, NULL, NULL), (9114, '2025-03-12', 'falha_envio', 'oportunidade_promo', '7614', 98, NULL, NULL, NULL),
  (9115, '2025-03-19', 'falha_envio', 'oportunidade_promo', '7615', 98, NULL, NULL, NULL), (9116, '2025-03-12', 'falha_envio', 'oportunidade_promo', '7616', 98, NULL, 'PR1', NULL),
  (9117, '2025-03-12', 'concluido_recebido', 'oportunidade_promo', '7617', 60, NULL, NULL, NULL),
  (9118, '2025-03-12', 'aprovado_aguardando_disparo', 'oportunidade_promo', '7618', 60, 'erro_nao_retentavel', 'PR2', NULL),
  (9119, '2025-03-12', 'aprovado_aguardando_disparo', 'oportunidade_promo', '7619', 60, 'erro_nao_retentavel', NULL, '77'),
  (9120, '2025-03-23', 'disparado', 'oportunidade_aumento', '7620', 60, NULL, NULL, NULL), (9121, '2025-03-16', 'disparado', 'normal', '7621', 60, NULL, NULL, NULL),
  (9122, '2025-03-12', 'falha_envio', 'oportunidade_promo', '7622', 98, NULL, NULL, '78'),
  (9141, '2025-03-12', 'disparado', 'oportunidade_promo', '7641', 60, NULL, NULL, NULL), (9143, '2025-03-19', 'disparado', 'normal', '7643', 60, NULL, NULL, NULL),
  (9123, '2025-03-12', 'falha_envio', 'oportunidade_promo', '7623', 98, NULL, NULL, NULL), (9124, '2025-03-12', 'falha_envio', 'oportunidade_promo', '7624', 98, 'aceito_portal_sem_protocolo', NULL, NULL),
  (9139, '2025-03-05', 'disparado', 'oportunidade_promo', '7639', 100, NULL, NULL, NULL),
  (9190, '2025-03-24', 'pendente_aprovacao', 'normal', '1', 5, NULL, NULL, NULL);
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, status_envio_portal, portal_protocolo, omie_pedido_compra_numero)
SELECT id, 'OBEN', 'FORN F', dia, st, tipo, portal, prot, omie FROM ped;
UPDATE public.pedido_compra_sugerido SET disparo_claim_em = '2025-03-12T15:00:00Z' WHERE id = 9123;
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha) SELECT id, sku, q, q, 50, 50 * q FROM ped;
SQL

CORTE=2025-03-12; VESPERA=2025-03-24
NOVOS="p.tipo_ciclo LIKE 'oportunidade_%' AND p.id NOT BETWEEN 9100 AND 9199"
REPLICA="SET LOCAL session_replication_role = replica"; ORIGEM="SET LOCAL session_replication_role = origin"
gera() { printf "DO \$\$ BEGIN PERFORM public.gerar_pedidos_oportunidade_ciclo('OBEN', DATE '%s'); END \$\$" "$1"; }
# itens novos: sku x quantidade [~fator da embalagem]
lista() { printf "%s" "SELECT coalesce(string_agg(i.sku_codigo_omie || 'x' || trim_scale(i.qtde_final) || coalesce('~' || i.fator_embalagem_portal, ''), ' ' ORDER BY i.sku_codigo_omie, i.id), 'nenhum')
  FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id WHERE $NOVOS AND i.sku_codigo_omie::int BETWEEN $1 AND $2"; }
aumento() { Ler "${VESPERA}T15:00:00Z" "$(gera $VESPERA)" "$(lista 7601 7624)"; }
# campanha:sku#item x quantidade @ desconto | modo. Um item em dois pedidos apareceria duas vezes.
promo() { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "SELECT string_agg(p.origem_evento_id || ':' || i.sku_codigo_omie || '#' || i.promocao_item_id || 'x' || trim_scale(i.qtde_final) || '@' || trim_scale(i.desconto_perc_aplicado) || coalesce('~' || i.fator_embalagem_portal, ''), ' ' ORDER BY i.sku_codigo_omie, p.origem_evento_id)
  FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id WHERE $NOVOS AND i.sku_codigo_omie::int BETWEEN 7630 AND 7636"; }
# sku x quantidade = preço ÷ preço cheio | desconto | economia ÷ valor cheio | linha = qtde × preço; no fim, os totais dos cabeçalhos
valores() { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "SELECT string_agg(i.sku_codigo_omie || 'x' || trim_scale(i.qtde_final) || '=' || trim_scale(round(i.preco_unitario / i.preco_sem_desconto, 4)) || '|' || coalesce(trim_scale(i.desconto_perc_aplicado)::text, '-') || '|' || trim_scale(round(i.economia_estimada_valor / (i.qtde_final * i.preco_sem_desconto), 4)) || '|' || (i.valor_linha = i.qtde_final * i.preco_unitario), ' ' ORDER BY i.sku_codigo_omie)
  || ' difere=' || (SELECT count(*) FROM public.pedido_compra_sugerido p WHERE $NOVOS AND p.valor_total IS DISTINCT FROM (SELECT sum(x.valor_linha) FROM public.pedido_compra_item x WHERE x.pedido_id = p.id))
  FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id WHERE $NOVOS AND i.sku_codigo_omie IN ('7630', '7636', '7637', '7638', '7639')"; }
trava() { Ler "${CORTE}T15:00:00Z" "SELECT string_agg(s || '=' || coalesce(public.oportunidade_sku_bloqueio('OBEN', s, CASE WHEN s IN (7653, 7654, 7657) THEN 'FORN P' ELSE 'FORN F' END), 'livre'), ', ' ORDER BY s) FROM unnest(ARRAY[7650, 7651, 7652, 7653, 7654, 7655, 7657]) s"; }
# quem está logado e não é master não lê a suspensão: a resposta não pode ser 'livre'
sem_papel() { Ler "${CORTE}T15:00:00Z" "CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT '00000000-0000-0000-0000-000000000009'::uuid \$f\$" "SELECT coalesce(public.oportunidade_sku_bloqueio('OBEN', 7602, 'FORN F'), 'livre')"; }
# aumento na segunda 17/03: a sexta compra, quem aprova corta 7601 para 20, e o ciclo roda de novo no sábado
sabado() { Ler "2025-03-14T11:05:00Z" "$REPLICA" "UPDATE public.fornecedor_aumento_anunciado SET data_vigencia = '2025-03-17'" "DELETE FROM public.promocao_campanha" "$ORIGEM" "$(gera 2025-03-14)" "$REPLICA" \
  "UPDATE public.pedido_compra_item i SET qtde_final = 20 FROM public.pedido_compra_sugerido p WHERE p.id = i.pedido_id AND $NOVOS AND i.sku_codigo_omie = '7601'" "UPDATE public.pedido_compra_sugerido p SET status = 'disparado' WHERE $NOVOS" "$ORIGEM" \
  "SET LOCAL test.agora = '2025-03-15T11:05:00Z'" "$(gera 2025-03-15)" "SELECT coalesce(string_agg(i.sku_codigo_omie || 'x' || trim_scale(i.qtde_final), ' ' ORDER BY i.sku_codigo_omie), 'nenhum') FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id WHERE $NOVOS AND p.data_ciclo = '2025-03-15' AND i.sku_codigo_omie IN ('7601', '7603')"; }
piloto() { Ler "${VESPERA}T15:00:00Z" "CREATE OR REPLACE FUNCTION public.tint_politica_wp_skus_piloto(p_empresa text) RETURNS TABLE (sku text, sku_par text) LANGUAGE sql STABLE AS \$f\$ SELECT * FROM (VALUES ('7640', '7640'), ('7640', '7641'), ('7641', '7640'), ('7641', '7641'), ('7642', '7643'), ('7643', '7642')) t(a, b) \$f\$" \
  "$(gera $VESPERA)" "$(lista 7640 7643)"; }
# o retorno da função = as somas das tabelas, e o pedido NORMAL pendente do dia (9190) sobrevive
retorno() { Ler "${VESPERA}T15:00:00Z" "CREATE TEMP TABLE r ON COMMIT DROP AS SELECT * FROM public.gerar_pedidos_oportunidade_ciclo('OBEN', DATE '$VESPERA')" \
  "SELECT (r.pedidos_gerados = x.p AND r.skus_incluidos = x.i AND r.valor_total = x.v AND r.economia_bruta = x.e) || ' normal=' || (SELECT count(*) FROM public.pedido_compra_sugerido WHERE id = 9190) FROM r, (SELECT count(DISTINCT p.id) p, count(*) i, sum(i.valor_linha) v, sum(i.economia_estimada_valor) e FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id WHERE $NOVOS) x"; }
ZERA=("$REPLICA" "DELETE FROM public.promocao_campanha" "DELETE FROM public.fornecedor_aumento_item" "DELETE FROM public.fornecedor_aumento_anunciado")
# <corte|NULL> <data fim> <hoje> [permite] [estado] [início] -> campanhas/aumentos que pedem o ciclo
camp() { Ler "$3T15:00:00Z" "${ZERA[@]}" "INSERT INTO public.promocao_campanha (id, empresa, fornecedor_nome, nome, tipo_origem, estado, data_inicio, data_fim, data_corte_pedido, permite_pedido_oportunidade) VALUES (8400, 'OBEN', 'FORN F', 'X', 'oficial_mensal', '${5:-ativa}', '${6:-2025-03-02}', '$2', $1, ${4:-true})" \
  "SELECT campanhas || '/' || aumentos FROM public.ciclo_oportunidade_eventos('OBEN', DATE '$3')"; }
# <vigência> <hoje> [estado] [vigência do item|NULL] [item ativo]
aum()  { Ler "$2T15:00:00Z" "${ZERA[@]}" "INSERT INTO public.fornecedor_aumento_anunciado (id, empresa, fornecedor_nome, nome, data_vigencia, estado) VALUES (7400, 'OBEN', 'FORN F', 'X', '$1', '${3:-ativo}')" \
  "INSERT INTO public.fornecedor_aumento_item (id, aumento_id, categoria_fornecedor, aumento_perc, confirmado, ativo, data_vigencia_especifica) VALUES (7411, 7400, 'CAT', 8, true, ${5:-true}, ${4:-NULL}), (7412, 7400, 'CAT2', 8, true, ${5:-true}, ${4:-NULL})" \
  "SELECT campanhas || '/' || aumentos FROM public.ciclo_oportunidade_eventos('OBEN', DATE '$2')"; }
FECHA="INSERT INTO public.calendario_operacao_fornecedor (data, empresa, fornecedor_nome, motivo, origem) VALUES ('2025-03-14', 'OBEN', 'FORN F', 'teste', 'manual')"
fechado() { Ler "2025-03-13T15:00:00Z" "$REPLICA" "$FECHA" "DELETE FROM public.fornecedor_aumento_anunciado" "UPDATE public.promocao_campanha SET data_corte_pedido = '2025-03-14' WHERE id = 8301" \
  "SELECT campanhas || '/' || aumentos FROM public.ciclo_oportunidade_eventos('OBEN', DATE '2025-03-13')"; }
prazos() { printf '%s ' "$(camp NULL 2025-03-13 2025-03-13)" "$(camp NULL 2025-03-13 2025-03-12)" "$(camp "'2025-03-20'" 2025-03-13 2025-03-13)" "$(camp "'2025-03-20'" 2025-03-13 2025-03-20)" \
  "$(camp "'2025-03-16'" 2025-03-31 2025-03-13)" "$(camp "'2025-03-16'" 2025-03-31 2025-03-14)" "$(camp "'2025-03-16'" 2025-03-31 2025-03-15)" "$(camp "'2025-03-16'" 2025-03-31 2025-03-17)" \
  "$(camp "'2025-03-13'" 2025-03-31 2025-03-13 false)" "$(aum 2025-03-17 2025-03-13)" "$(aum 2025-03-17 2025-03-14)" "$(aum 2025-03-17 2025-03-17)" "$(aum 2025-03-25 2025-03-21)" "$(aum 2025-03-25 2025-03-24)" "$(fechado)"; }
# feriado nacional na sexta 14/03: o corte de domingo já roda na quinta · fornecedor fechado por mais de um ano: só no próprio prazo
# · sem passar a data, às 22h de 13/03 em Brasília (01:00Z do dia 14) vale o dia 13
CORTE_EM() { printf '%s' "UPDATE public.promocao_campanha SET data_corte_pedido = '$1' WHERE id = 8301"; }
feriado() { Ler "2025-03-13T15:00:00Z" "$REPLICA" "DELETE FROM public.fornecedor_aumento_anunciado" "$(CORTE_EM 2025-03-16)" "INSERT INTO public.calendario_feriados (data, nome, tipo) VALUES ('2025-03-14', 'teste', 'nacional')" "SELECT campanhas FROM public.ciclo_oportunidade_eventos('OBEN', DATE '2025-03-13')"; }
fechado_ano() { Ler "2025-03-13T15:00:00Z" "$REPLICA" "DELETE FROM public.fornecedor_aumento_anunciado" "$(CORTE_EM 2025-03-16)" "INSERT INTO public.calendario_operacao_fornecedor (data, empresa, fornecedor_nome, motivo, origem) SELECT d, 'OBEN', 'FORN F', 'teste', 'manual' FROM generate_series(DATE '2025-03-13', DATE '2026-06-30', '1 day') d" "SELECT campanhas FROM public.ciclo_oportunidade_eventos('OBEN', DATE '2025-03-13')"; }
relogio() { Ler "2025-03-14T01:00:00Z" "$REPLICA" "DELETE FROM public.fornecedor_aumento_anunciado" "$(CORTE_EM 2025-03-13)" "SELECT campanhas FROM public.ciclo_oportunidade_eventos('OBEN')"; }
filtros() { printf '%s ' "$(camp NULL 2025-03-13 2025-03-13 true encerrada)" "$(camp "'2025-03-16'" 2025-03-31 2025-03-14 true ativa 2025-03-15)" "$(aum 2025-03-25 2025-03-24 rascunho)" \
  "$(aum 2025-04-01 2025-03-13 ativo "'2025-03-14'")" "$(aum 2025-03-25 2025-03-24 ativo "'2025-04-10'")" "$(aum 2025-03-25 2025-03-24 ativo NULL false)" "$(feriado)" "$(fechado_ano)" "$(relogio)"; }
# o gatilho inteiro: aumento na segunda 17/03, visto na sexta 14/03
sexta() { Ler "2025-03-14T11:05:00Z" "$REPLICA" "UPDATE public.fornecedor_aumento_anunciado SET data_vigencia = '2025-03-17'" "DELETE FROM public.promocao_campanha" "$ORIGEM" \
  "CREATE TEMP TABLE r ON COMMIT DROP AS SELECT * FROM public.ciclo_oportunidade_do_dia('OBEN', DATE '2025-03-14')" "SELECT executou || ' ' || motivo || ' ' || (pedidos_gerados > 0) FROM r"; }
alerta() { Ler "${VESPERA}T15:00:00Z" "DO \$\$ BEGIN PERFORM public.ciclo_oportunidade_do_dia('OBEN', DATE '$VESPERA'); END \$\$" \
  "SELECT (mensagem LIKE (SELECT 'Foram gerados ' || count(DISTINCT p.id) || ' pedidos cobrindo ' || count(*) || ' SKUs com%' FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id WHERE $NOVOS)) || ' ' || substring(mensagem FROM 'SKUs fora.*') FROM public.fornecedor_alerta WHERE tipo = 'oportunidade_calculada'"; }
# prazo que a tela mostra: sem corte = a data fim; corte depois da data fim = a data fim; corte antes = o corte
limite() { Ler "2025-03-10T15:00:00Z" "$REPLICA" "UPDATE public.promocao_campanha SET data_corte_pedido = NULL WHERE id = 8301" "UPDATE public.promocao_campanha SET data_corte_pedido = '2025-04-09' WHERE id = 8302" \
  "SELECT string_agg(sku_codigo_omie || '=' || coalesce(data_limite_acao::text, '-'), ' ' ORDER BY sku_codigo_omie) FROM public.v_oportunidade_economica_hoje WHERE sku_codigo_omie IN (7630, 7631, 7636)"; }
# duas execuções REAIS ao mesmo tempo (commitam); conta os pedidos pendentes e limpa
simultaneo() {
  local k n
  for k in 1 2; do PGOPTIONS="-c test.agora=${VESPERA}T15:00:00Z" P -tAq -c BEGIN -c "$(gera $VESPERA)" -c "SELECT pg_sleep(1.5)" -c COMMIT >/dev/null 2>"$TMPD/sim$k.err" & done; wait
  n="$(P -tAq -c "SELECT count(*) FROM public.pedido_compra_sugerido p WHERE $NOVOS AND p.status = 'pendente_aprovacao'")"
  P -q -c "DELETE FROM public.pedido_compra_sugerido p WHERE $NOVOS"
  echo "$n$(head -c 200 "$TMPD/sim1.err")$(head -c 200 "$TMPD/sim2.err")"
}

tenta() {
  local s; s="$(PGOPTIONS="$CAMINHO -c test.agora=${CORTE}T15:00:00Z -c client_min_messages=warning" P -q -c BEGIN -f "$1" -c "SELECT 'PASSOU' AS r" -c ROLLBACK 2>&1 || true)"
  case "$s" in *"PRE FALHOU"*) echo PRE ;; *"POS1 FALHOU"*) echo POS1 ;; *"POS2 FALHOU"*) echo POS2 ;; *"POS3 FALHOU"*) echo POS3 ;; *"POS4 FALHOU"*) echo POS4 ;;
    *PASSOU*) echo PASSOU ;; *) printf 'OUTRO: %s' "$s" | head -c 300 ;; esac
}
troca() {   # <de> <para> <saida> [objetos] — trecho que ocorre 1x, trocado; `objetos` = só os CREATE, sem PRÉ/PÓS
  python3 - "$MIG" "$@" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read(); de, para, out = sys.argv[2:5]
if len(sys.argv) > 5: s = s[s.index("CREATE OR REPLACE VIEW "):s.index("DO $post$")]
if s.count(de) != 1: sys.exit("troca não aplicável: %d ocorrência(s) de %r" % (s.count(de), de))
open(out, "w", encoding="utf-8").write(s.replace(de, para))
PY
}

echo "── a PRÉ e a PÓS"
eq G0 "controle: a migration íntegra passa sobre as predecessoras da prod" "$(tenta "$MIG")" PASSOU
troca "('dff509aeaabb9146050370664cd1c655'" "('00000000000000000000000000000000'" "$TMPD/g1.sql"
eq G1 "função viva que não é a revisada: aborta na PRÉ" "$(tenta "$TMPD/g1.sql")" PRE
troca "('7cdcfdb9161482ff739cfcd4468e8a3c'" "('00000000000000000000000000000000'" "$TMPD/g2.sql"
eq G2 "gatilho vivo que não é o revisado: aborta na PRÉ" "$(tenta "$TMPD/g2.sql")" PRE
troca "pcsn.data_ciclo > 7" "pcsn.data_ciclo > 8" "$TMPD/g3.sql"
eq G3 "corpo adulterado: a PÓS recusa" "$(tenta "$TMPD/g3.sql")" POS1
troca "REVOKE ALL ON FUNCTION public.ciclo_oportunidade_eventos(text, date) FROM PUBLIC, anon;" "" "$TMPD/g4.sql"
eq G4 "função nova aberta a anon: a PÓS recusa" "$(tenta "$TMPD/g4.sql")" POS4

caminho_teste
echo "── ANTES (as predecessoras, iguais à prod): o defeito aparece"
eq A1 "compra o segurado, o não habilitado, o manual, o sem fornecedor, o vetado e o sem código; fator nulo; falha_envio desconta" "$(aumento)" \
  "7601x74 7602x74 7603x74 7604x74 7605x74 7606x74 7607x74 7608x74 7609x74 7610x74 7611x74 7612x74 7613x38 7617x38 7618x38 7619x38 7620x16 7621x74"
eq A2 "aumento na segunda: a sexta não dispara" "$(Ler "2025-03-14T11:05:00Z" "$REPLICA" "UPDATE public.fornecedor_aumento_anunciado SET data_vigencia = '2025-03-17'" "DELETE FROM public.promocao_campanha" "$ORIGEM" "SELECT executou || ' ' || motivo FROM public.ciclo_oportunidade_do_dia('OBEN', DATE '2025-03-14')")" "false sem_eventos_hoje"
eq A3 "campanha sem corte: prazo em branco na tela, e o corte depois da data fim aparece como prazo" "$(limite)" "7630=- 7631=2025-04-09 7636=2025-03-12"
eq A4 "cron e botão juntos: pedidos em dobro" "$(simultaneo)" 6

caminho_prod
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG" >/dev/null
echo "migration aplicada: $(basename "$MIG")"
eq G5 "re-aplicar passa" "$(tenta "$MIG")" PASSOU
caminho_teste

echo "── DEPOIS"
C_AUM="7601x74 7603x74 7610x74 7612x75~0.2 7613x35~0.2 7614x74 7617x38 7618x38 7619x38 7620x16 7621x74"
C_PROMO="8301:7630#1x30@10 8302:7631#2x30@12 8301:7633#4x30@10 8304:7636#7x35@10~0.2"
C_PIL="7640x38 7641x38"
C_PRAZO="1/0 0/0 1/0 0/0 0/0 1/0 1/0 0/0 0/0 0/0 0/1 0/0 0/0 0/1 1/0 "
C_ALERTA="true SKUs fora por trava de compra (compra segurada: 1, família não comprada: 1, fora da reposição automática: 2, produto inativo ou não comprado: 2, sem código no portal: 1, sem fornecedor: 1)."
eq D1 "travas, embalagem e falha_envio" "$(aumento)" "$C_AUM"
eq D2 "promoção: cada item no pedido da SUA campanha, a menor faixa, sem a proibida nem a de demanda zero" "$(promo)" "$C_PROMO"
eq D3 "piloto WP: a compra do par desconta (7640), a própria uma vez só (7641), o normal do par bloqueia (7642, 7643)" "$(piloto)" "$C_PIL"
eq D4 "retorno = tabelas; o pedido normal pendente do dia sobrevive" "$(retorno)" "true normal=1"
eq D5 "prazo: sem corte = data fim; corte além da data fim = data fim; domingo = da sexta ao domingo; fornecedor fechado = o dia anterior" "$(prazos)" "$C_PRAZO"
eq D6 "aumento na segunda: o ciclo gera na sexta" "$(sexta)" "true vespera_aumento true"
eq D7 "o alerta traz os números certos e diz quem ficou fora e por quê" "$(alerta)" "$C_ALERTA"
eq D8 "o prazo na tela é o que vale" "$(limite)" "7630=2025-03-31 7631=2025-03-31 7636=2025-03-12"
C_VAL="7630x30=0.9|10|0.1|true 7636x35=0.9|10|0.1|true 7637x98=0.9|10|0.18|true 7638x98=1|-|0.08|true 7639x12=1|-|0.08|true difere=0"
C_TRAVA="7650=produto inativo ou não comprado, 7651=produto inativo ou não comprado, 7652=produto inativo ou não comprado, 7653=sem código no portal, 7654=sem código no portal, 7655=livre, 7657=sem código no portal"
C_FILTROS="0/0 0/0 0/0 0/1 0/0 0/0 1 0 1 "
eq D10 "promoção, com e sem aumento: preço, desconto, economia, linha e total do cabeçalho" "$(valores)" "$C_VAL"
eq D11 "as travas que a view já esconde, uma a uma" "$(trava)" "$C_TRAVA"
eq D12 "quem não lê as travas não recebe 'livre'" "$(sem_papel)" "sem permissão para ler as travas"
eq D13 "o que a sexta cortou não volta no sábado" "$(sabado)" nenhum
eq D14 "eventos: estado, início, vigência do item, item inativo, feriado, fornecedor fechado, dia de Brasília" "$(filtros)" "$C_FILTROS"
eq D9 "cron e botão juntos: um conjunto só" "$(simultaneo)" 2

echo "── sabotagens (uma por vez, nos objetos instalados)"
sabota() { troca "$1" "$2" "$TMPD/sab.sql" objetos; PGOPTIONS="$CAMINHO" P -q -f "$TMPD/sab.sql" >/dev/null; caminho_teste; }
sabota "AND cs.reativado_em IS NULL" "AND false"
eq S1 "sem a trava de compra segurada: 7602 volta" "$(aumento)" "${C_AUM/7603/7602x74 7603}"
sabota "AND cs.reativado_em IS NULL" ""
eq S2 "ignorando a reativação: 7603 some" "$(aumento)" "${C_AUM/7603x74 /}"
sabota "AND sp.habilitado_reposicao_automatica = true" ""
eq S3 "sem a trava de habilitado: 7604 volta" "$(aumento)" "${C_AUM/7610/7604x74 7610}"
sabota "AND COALESCE(sp.tipo_reposicao, 'automatica') = 'automatica'" ""
eq S4 "sem a trava de reposição manual: 7605 volta" "$(aumento)" "${C_AUM/7610/7605x74 7610}"
sabota "WHEN btrim(COALESCE(p_fornecedor, '')) = '' THEN 'sem fornecedor'" ""
eq S5 "sem a trava de fornecedor: 7606 volta" "$(aumento)" "${C_AUM/7610/7606x74 7610}"
sabota "AND fnc.familia = op.familia" "AND false"
eq S6 "sem a trava de família: 7607 volta" "$(aumento)" "${C_AUM/7610/7607x74 7610}"
sabota "AND sso.ativo_no_omie = false" "AND false"
eq S7 "sem o inativo no Omie: 7608 volta" "$(aumento)" "${C_AUM/7610/7608x74 7610}"
sabota "OR op.descricao ILIKE '%450ML'" ""
eq S8 "sem o veto de 450ML: 7609 volta" "$(aumento)" "${C_AUM/7610/7609x74 7610}"
sabota "AND fh.canal_pedido = 'portal_b2b'" "AND false"
eq S9 "sem exigir código no portal: 7611 volta" "$(aumento)" "${C_AUM/7612/7611x74 7612}"
sabota "THEN trim_scale(round(GREATEST(1, ceil(" "THEN trim_scale(round(GREATEST(1, floor("
eq S10 "necessidade cheia para baixo: 7612 compra 70" "$(aumento)" "${C_AUM/7612x75/7612x70}"
sabota "ELSE trim_scale(round(floor(" "ELSE trim_scale(round(ceil("
eq S11 "diferença para cima: 7613 compra 40" "$(aumento)" "${C_AUM/7613x35/7613x40}"
sabota "WHEN r.sobra = 0 OR v.cenario = 'promo_volume'" "WHEN r.sobra < 0"
eq S12 "mínimo de 32 para baixo: 30, sem alcançar a faixa" "$(promo)" "${C_PROMO/7636#7x35/7636#7x30}"
sabota "    o.fator_embalagem_portal
" "    NULL
"
eq S13 "sem gravar o fator: o portal recusaria o pedido" "$(aumento)" "${C_AUM//~0.2/}"
sabota "AND p_data_ciclo - pcsn.data_ciclo > 7" "AND false"
eq S14 "falha_envio conta para sempre: 7614 some" "$(aumento)" "${C_AUM/7614x74 /}"
sabota "AND p_data_ciclo - pcsn.data_ciclo > 7" ""
eq S15 "falha_envio nunca conta: 7615 volta" "$(aumento)" "${C_AUM/7617/7615x74 7617}"
sabota "        AND p_data_ciclo - pcsn.data_ciclo > 7
        AND pcsn.portal_protocolo IS NULL" "        AND p_data_ciclo - pcsn.data_ciclo > 7"
eq S16 "falha_envio com protocolo ignorada: 7616 compra em dobro" "$(aumento)" "${C_AUM/7617/7616x74 7617}"
sabota "        AND p_data_ciclo - pcsn.data_ciclo > 7
        AND pcsn.portal_protocolo IS NULL
        AND pcsn.omie_pedido_compra_numero IS NULL" "        AND p_data_ciclo - pcsn.data_ciclo > 7
        AND pcsn.portal_protocolo IS NULL"
eq S17 "falha_envio com nº no Omie ignorada: 7622 compra em dobro" "$(aumento)" "$C_AUM 7622x74"
sabota "        AND pcsn.disparo_claim_em IS NULL
" ""
eq S23 "disparo sem desfecho ignorado: 7623 compra em dobro" "$(aumento)" "$C_AUM 7623x74"
sabota "        AND COALESCE(pcsn.status_envio_portal, 'nao_aplicavel') IN ('nao_aplicavel', 'pendente_envio_portal', 'erro_nao_retentavel')
" ""
eq S24 "aceito no portal sem protocolo ignorado: 7624 compra em dobro" "$(aumento)" "$C_AUM 7624x74"
sabota "p_data_ciclo - ca.dias, 1) > p_data_ciclo, false)" "p_data_ciclo - ca.dias, 1) > p_data_ciclo, false) AND false"
eq S25 "sem segurar até o dia útil: o corte da sexta volta no sábado" "$(sabado)" "7601x74"
sabota "    o.qtde_oportunidade,
    o.preco_compra," "    o.qtde_oportunidade,
    o.preco_item_eoq,"
eq S26 "item da promoção a preço cheio" "$(valores)" "7630x30=1|10|0.1|false 7636x35=1|10|0.1|false 7637x98=1|10|0.18|false 7638x98=1|-|0.08|true 7639x12=1|-|0.08|true difere=0"
sabota "SUM(o.qtde_oportunidade * o.preco_compra)" "SUM(o.qtde_oportunidade * o.preco_item_eoq)"
eq S27 "cabeçalho das 3 campanhas com desconto (8301, 8302 e 8304) sem o desconto" "$(valores)" "${C_VAL/difere=0/difere=3}"
sabota "COALESCE(q.qtde < piv.volume_minimo, false)" "false"
eq S28 "faixa não atingida: 7639 leva um desconto que não existe" "$(valores)" "${C_VAL/7639x12=1|-|0.08/7639x12=0.9|10|0.18}"
sabota " OR op.descricao ILIKE '%405ML'" ""
eq S29 "sem o veto de 405ML" "$(trava)" "${C_TRAVA/7650=produto inativo ou não comprado/7650=livre}"
sabota "COALESCE(op.tipo_produto, op.metadata ->> 'tipo_produto') = '04'" "false"
eq S30 "sem o veto do tipo 04" "$(trava)" "${C_TRAVA/7651=produto inativo ou não comprado/7651=livre}"
sabota "op.ativo = false" "false"
eq S31 "sem o inativo do catálogo" "$(trava)" "${C_TRAVA/7652=produto inativo ou não comprado/7652=livre}"
sabota "AND btrim(COALESCE(sfe.sku_portal, '')) <> ''" ""
eq S32 "código em branco vale" "$(trava)" "${C_TRAVA/7653=sem código no portal/7653=livre}"
sabota "AND sfe.fornecedor_nome = p_fornecedor" ""
eq S33 "código de outro fornecedor vale" "$(trava)" "${C_TRAVA/7654=sem código no portal/7654=livre}"
sabota "WHERE cs.empresa = p_empresa AND" "WHERE"
eq S34 "suspensão de outra empresa segura" "$(trava)" "${C_TRAVA/7655=livre/7655=compra segurada}"
sabota "AND COALESCE(sfe.fator_conversao, 1) < 1e9" ""
eq S35 "fator absurdo vale" "$(trava)" "${C_TRAVA/7657=sem código no portal/7657=livre}"
sabota " AND sfe.fornecedor_nome = v.fornecedor_nome" ""
eq S36 "fator de outro fornecedor arredonda 7601" "$(aumento)" "${C_AUM/7601x74/7601x75~0.2}"
sabota "AND sfe.ativo = true AND sfe.fator_conversao > 0 AND" "AND sfe.fator_conversao > 0 AND"
eq S37 "fator inativo arredonda 7603" "$(aumento)" "${C_AUM/7603x74/7603x75~0.2}"
sabota "WHEN auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN 'sem permissão para ler as travas'" ""
eq S38 "sem o gate, o segurado pode sair como livre: a resposta deixa de ser a recusa" "$(sem_papel)" "compra segurada"
sabota "pc.estado = 'ativa' AND" ""
eq S39 "campanha encerrada dispara" "$(filtros)" "1/0 ${C_FILTROS#* }"
sabota " AND pc.data_inicio <= p_data_ciclo" ""
eq S40 "campanha que ainda não começou dispara" "$(filtros)" "0/0 1/0 0/0 0/1 0/0 0/0 1 0 1 "
sabota " AND fa.estado IN ('ativo', 'vigente')" ""
eq S41 "aumento em rascunho dispara" "$(filtros)" "0/0 0/0 0/1 0/1 0/0 0/0 1 0 1 "
sabota "COALESCE(fai.data_vigencia_especifica, fa.data_vigencia) - 1" "fa.data_vigencia - 1"
eq S42 "vigência só do cabeçalho: o item com data própria perde a véspera e dispara em outra" "$(filtros)" "0/0 0/0 0/0 0/0 0/1 0/0 1 0 1 "
sabota "AND fai.ativo = true AND" "AND"
eq S43 "item inativo dispara" "$(filtros)" "0/0 0/0 0/0 0/1 0/0 0/1 1 0 1 "
sabota "p_data_ciclo, 1) > e.prazo, false)" "p_data_ciclo, 1) > e.prazo, true)"
eq S44 "calendário sem resposta dispara todo dia" "$(filtros)" "0/0 0/0 0/0 0/1 0/0 0/0 1 1 1 "
sabota "SELECT DISTINCT e.tipo, e.id FROM" "SELECT e.tipo, e.id FROM"
eq S45 "o aumento conta uma vez por item" "$(filtros)" "0/0 0/0 0/0 0/2 0/0 0/0 1 0 1 "
sabota "LEAST(pc.data_corte_pedido, pc.data_fim) AS prazo" "pc.data_corte_pedido AS prazo"
eq S18 "prazo só pelo corte: sem corte não dispara, e o corte além da data fim dispara tarde" "$(prazos)" "0/0 0/0 0/0 1/0 ${C_PRAZO#* * * * }"
sabota "COALESCE(public.calendario_somar_dias_uteis_fornecedor(p_empresa, e.fornecedor_nome, p_data_ciclo, 1) > e.prazo, false)" "false"
eq S19 "sem o dia útil: a sexta, o sábado e o fornecedor fechado perdem o ciclo" "$(prazos)" "1/0 0/0 1/0 0/0 0/0 0/0 0/0 0/0 0/0 0/0 0/0 0/0 0/0 0/1 0/0 "
sabota "AND pc.permite_pedido_oportunidade = true AND pc.data_inicio" "AND pc.data_inicio"
eq S20 "campanha que não permite dispara o ciclo" "$(prazos)" "1/0 0/0 1/0 0/0 0/0 1/0 1/0 0/0 1/0 0/0 0/1 0/0 0/0 0/1 1/0 "
sabota "  PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_oportunidade_ciclo:' || lower(p_empresa)));" ""
eq S21 "sem a trava de concorrência: em dobro" "$(simultaneo)" 4
sabota "LEAST(pc.data_corte_pedido, pc.data_fim) AS data_corte_pedido," "pc.data_corte_pedido,"
eq S22 "prazo da tela volta ao corte cru" "$(limite)" "7630=- 7631=2025-04-09 7636=2025-03-12"

echo "── ramos da função que nenhuma prova da versão vigente cobria"
sabota "
   AND pc.origem_evento_id IS NOT DISTINCT FROM COALESCE(o.evento_promo_id, o.evento_aumento_id);" ";"
eq R1 "item em todos os pedidos do fornecedor" "$(promo)" "8301:7630#1x30@10 8302:7630#1x30@10 8301:7631#2x30@12 8302:7631#2x30@12 8301:7633#4x30@10 8302:7633#4x30@10 8304:7636#7x35@10~0.2"
sabota "CASE WHEN r.sobra = 0 THEN v.qtde_oportunidade
                       WHEN" "CASE WHEN"
eq R2 "sem o caso 'nada comprado antes': a promoção sem quantidade-base some" "$(promo)" ""
sabota "WHERE pcp.id = voeh.campanha_id AND pcp.permite_pedido_oportunidade = true" "WHERE pcp.id = voeh.campanha_id"
eq R3 "campanha proibida compra" "$(promo)" "${C_PROMO/8301:7633/8303:7632#3x30@30 8301:7633}"
sabota "* GREATEST(voeh.qtde_oportunidade - COALESCE(voeh.qtde_base, 0), 0)" "* 0"
eq R4 "sem o custo do capital parado: a faixa de 600" "$(promo)" "${C_PROMO/7633#4x30@10/7633#5x600@11}"
sabota "CASE WHEN v.demanda_diaria > 0
                THEN round" "CASE WHEN true
                THEN round"
eq R5 "demanda zero compra o mínimo" "$(promo)" "${C_PROMO/8304/8301:7634#6x30@10 8304}"
sabota ",'concluido_recebido')" ")"
eq R6 "compra recebida deixa de contar: 7617 em dobro" "$(aumento)" "${C_AUM/7617x38/7617x74}"
sabota "'erro_nao_retentavel'
        AND pcsn.portal_protocolo IS NULL" "'erro_nao_retentavel'"
eq R7 "erro terminal com protocolo ignorado: 7618 em dobro" "$(aumento)" "${C_AUM/7618x38/7618x74}"
sabota "'erro_nao_retentavel'
        AND pcsn.portal_protocolo IS NULL
        AND pcsn.omie_pedido_compra_numero IS NULL" "'erro_nao_retentavel'
        AND pcsn.portal_protocolo IS NULL"
eq R8 "erro terminal com nº no Omie ignorado: 7619 em dobro" "$(aumento)" "${C_AUM/7619x38/7619x74}"
sabota "NOT ca.do_par THEN 0 ELSE 7" "NOT ca.do_par THEN 1 ELSE 7"
eq R9 "oportunidade de ontem bloqueando: 7620 some" "$(aumento)" "${C_AUM/7620x16 /}"
sabota "NOT ca.do_par THEN 0 ELSE 7" "NOT ca.do_par THEN 0 ELSE 8"
eq R10 "pedido normal bloqueando 8 dias: 7621 some" "$(aumento)" "${C_AUM/ 7621x74/}"
sabota "WHERE ca.oportunidade
" "WHERE ca.oportunidade AND NOT ca.do_par
"
eq R11 "a compra do par não desconta: 7640 compra tudo" "$(piloto)" "7640x74 7641x38"
sabota "AND wpp.sku_par <> wpp.sku" "AND wpp.sku_par <> wpp.sku AND ia.oportunidade"
eq R12 "o normal do par não bloqueia: 7642 libera" "$(piloto)" "7640x38 7641x38 7642x74"
sabota " AND wpp.sku_par <> wpp.sku" ""
eq R13 "o par (sku, sku) conta a própria compra em dobro: 7641 some" "$(piloto)" "7640x38"
sabota "    AND tipo_ciclo LIKE 'oportunidade_%'
    AND status = 'pendente_aprovacao';

  -- Identifica" "    AND status = 'pendente_aprovacao';

  -- Identifica"
eq R14 "o ciclo apaga o pedido normal pendente do dia" "$(retorno)" "true normal=0"

sabota "CREATE OR REPLACE VIEW " "CREATE OR REPLACE VIEW "
eq Z1 "estado real de volta" "$(aumento) $(promo) $(piloto) $(prazos)$(filtros)$(valores) $(trava) $(sabado) $(limite)" "$C_AUM $C_PROMO $C_PIL ${C_PRAZO}${C_FILTROS}$C_VAL $C_TRAVA nenhum 7630=2025-03-31 7631=2025-03-31 7636=2025-03-12"

echo "──────── PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ]
