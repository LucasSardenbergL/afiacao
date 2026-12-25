#!/usr/bin/env bash
# Base comum das provas do ciclo de oportunidade: PG17 descartável com o schema de prod ANTES de 20261223210000, a semente
# e as leituras. Carregada com `.` por db/test-oportunidade-travas-e-prazo.sh e db/test-oportunidade-gatilho-recesso.sh, que definem
# REPO_ROOT, PORT e HARNESS_LC. Relógio em `test.agora` (`public.now()` é TRIPWIRE sem ele).
# shellcheck disable=SC2034  # parte das variáveis só é lida por quem carrega
MIG_PRED="$REPO_ROOT/supabase/migrations/20261223200000_oportunidade_preco_real_e_compra_da_diferenca.sql"
MIG_SUSP="$REPO_ROOT/supabase/migrations/20261101090000_reposicao_compra_suspensa.sql"
MIG_CAL="$REPO_ROOT/supabase/migrations/20261119100000_calendario_operacao.sql"
MIG_VIEW1="$REPO_ROOT/supabase/migrations/20261222190000_promocao_corte_vencido_e_custo_negativo.sql"
MIG_VIEW2="$REPO_ROOT/supabase/migrations/20261223120000_oportunidade_volume_minimo_com_aumento.sql"
MIG_BASE="$REPO_ROOT/supabase/migrations/20261001023000_hoje_sp_familia_data_ciclo.sql"
FIX="$REPO_ROOT/db/fixtures/hoje-sp-data-ciclo-prod-20261001.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"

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
