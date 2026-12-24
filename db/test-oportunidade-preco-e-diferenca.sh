#!/usr/bin/env bash
# PROVA — o aumento evitado não baixa o preço do pedido de oportunidade, e a compra anterior DESCONTA da nova em vez
# de bloquear o SKU inteiro (20261223200000_oportunidade_preco_real_e_compra_da_diferenca.sql).
#
# Schema: snapshot + definições vivas da prod (fixture de 2026-10-01) + as migrations que recriaram as views e a função
# PREDECESSORA (20261223150000; a PRÉ confere o md5 da prod). Relógio controlado por `test.agora` (`public.now()` é
# TRIPWIRE sem ele). ANTES da migration os mesmos cenários mostram o defeito; depois, sabotagens INLINE na função
# instalada, uma por vez, cada uma tem de reproduzir o resultado errado que declara; ao fim o estado real é conferido.
#
# Rodar: bash db/test-oportunidade-preco-e-diferenca.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5596}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/supabase/migrations/20261223200000_oportunidade_preco_real_e_compra_da_diferenca.sql"
MIG_PRED="$REPO_ROOT/supabase/migrations/20261223150000_oportunidade_sem_compra_dupla_entre_ciclos.sql"
MIG_VIEW1="$REPO_ROOT/supabase/migrations/20261222190000_promocao_corte_vencido_e_custo_negativo.sql"
MIG_VIEW2="$REPO_ROOT/supabase/migrations/20261223120000_oportunidade_volume_minimo_com_aumento.sql"
MIG_BASE="$REPO_ROOT/supabase/migrations/20261001023000_hoje_sp_familia_data_ciclo.sql"
FIX="$REPO_ROOT/db/fixtures/hoje-sp-data-ciclo-prod-20261001.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=34

# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-oport-dif.XXXXXX")"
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
python3 - "$MIG_PRED" "$TMPD/pred.sql" <<'PY'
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
PGOPTIONS="$CAMINHO" P -q -f "$TMPD/pred.sql" >/dev/null
caminho_teste() { P -q -c "ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_catalog, pg_temp;"; }

# ── semente: demanda 2/dia; aumento de 8% em 25/03. A quantidade do aumento é demanda × dias até 30/04 ──
#   Corte da promoção em 12/03 (necessidade 98), véspera do aumento em 24/03 (necessidade 74).
#   Preço: 7401 promoção 10% (faixa 30) + aumento · 7402 só aumento · 7430 campanha que NÃO permite (30%) + aumento
#   Matriz, vista em 24/03, todos com aumento. sobra = o que resta das compras de oportunidade anteriores:
#     7411 nenhum pedido = 74                       7412 12/03, 98 un: sobra 74 = nada
#     7413 12/03, 20 un: acabou = 74                7414 12/03, 24 un: acaba hoje = 74
#     7415 19/03, 2 un (há 5 dias): acabou = 74     7416 NORMAL 12/03 = 74 (não desconta, como antes)
#     7417 NORMAL 17/03: bloqueia                   7418 filho 'normal' de pedido de oport. dividido, 98 un = nada
#     7419 cancelado depois do disparo = 74         7420 cancelado = 74          7421 recusado de vez pelo portal = 74
#     7422 hoje, já aprovado, 10 un: bloqueia       7423 12/03 ainda pendente, 98 un = nada
#     7424 demanda quase zero, 98 un = nada         7425 12/03, 25 un: sobra 1 = 73
#     7426 12/03, 60 un: sobra 36 = 38              7427 12/03, 40 un + 20/03, 30 un: sobra 46 = 28
#     7428 01/02, 10 un (acabou) + 20/03, 30 un: sobra 22 = 52
#     7429 12/03, 98 un só em qtde_sugerida (qtde_final NULL) = nada
#     7431 0,5/dia, 13/03, 24 un: sobra 18,5 de 19 (18,5 arredondado) = nada, não 1
#   Faixa com volume mínimo 30, vista em 12/03, pedido de 05/03:
#     7440 + aumento, 100 un: sobra 86, falta 12 < 30 = só pelo aumento       7441 + aumento, 50 un: sobra 36 = 62
#     7442 sem aumento, 400 un: nada      7443 sem aumento, 15 un: sobra 1. Quantidade-base do ciclo 20 = o mínimo (30);
#     base desconhecida (metade dos SKUs da prod) = nada, porque não dá para saber se falta
#   Segundo aumento (6% em 01/05), visto em 30/04, 1,7/dia: 7437 comprou 84 em 12/03 (sobra 0,7 de 104) = 103
#   Piloto WP: 7438 e 7439 são embalagens do mesmo grupo; 7439 tem oport. de 19/03
P -q <<'SQL'
SET session_replication_role = replica;
INSERT INTO public.empresa_configuracao_custos (empresa, selic_anual, spread_oportunidade, armazenagem_fisica, custo_pedido_manual, custo_pedido_api)
VALUES ('OBEN', 10, 3, 2, 50, 5) ON CONFLICT DO NOTHING;
CREATE TEMP TABLE sk AS SELECT unnest(ARRAY[7401, 7402, 7430, 7431, 7437, 7438, 7439, 7440, 7441, 7442, 7443]) s UNION ALL SELECT generate_series(7411, 7429);
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
SELECT s, 'SKU-' || s, 'oben', 'Produto ' || s, 'FAM-' || s, true, '00' FROM sk;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo,
                                   habilitado_reposicao_automatica, tipo_reposicao, demanda_media_diaria, classe_abc, ativo)
SELECT 'OBEN', s, 'Produto ' || s, 'FORN F', 3, 5, false, 'manual', CASE s WHEN 7424 THEN 0.00001 WHEN 7431 THEN 0.5 WHEN 7437 THEN 1.7 ELSE 2 END, 'A', true FROM sk;
INSERT INTO public.venda_items_history (empresa, data_emissao, sku_codigo_omie, sku_codigo, quantidade, valor_unitario, valor_total, cfop, nfe_chave_acesso)
SELECT 'OBEN', d, s, 'SKU-' || s, 10, 20, 200, '5102', 'NFE-' || s || '-' || d FROM sk, unnest(ARRAY[DATE '2025-03-03', DATE '2025-02-14', DATE '2025-01-20']) d;
INSERT INTO public.promocao_campanha (id, empresa, fornecedor_nome, nome, tipo_origem, estado, data_inicio, data_fim, data_corte_pedido, permite_pedido_oportunidade) VALUES
  (8201, 'OBEN', 'FORN F', 'A', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true),
  (8204, 'OBEN', 'FORN F', 'D', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', false);
INSERT INTO public.promocao_item (id, campanha_id, sku_codigo_fornecedor, sku_codigo_omie, desconto_perc, volume_minimo, ativo, confirmado) VALUES
  (1, 8201, 'F1', '7401', 10, 30, true, true), (2, 8204, 'F2', '7430', 30, NULL, true, true),
  (3, 8201, 'F3', '7440', 10, 30, true, true), (4, 8201, 'F4', '7441', 10, 30, true, true),
  (5, 8201, 'F5', '7442', 10, 30, true, true), (6, 8201, 'F6', '7443', 10, 30, true, true);
INSERT INTO public.fornecedor_aumento_anunciado (id, empresa, fornecedor_nome, nome, data_vigencia, estado)
VALUES (7301, 'OBEN', 'FORN F', 'Aumento', '2025-03-25', 'ativo');
INSERT INTO public.fornecedor_aumento_item (id, aumento_id, categoria_fornecedor, aumento_perc, confirmado, ativo) VALUES (7311, 7301, 'CAT', 8, true, true);
INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie) SELECT 7311, 'FAM-' || s FROM sk WHERE s NOT IN (7442, 7443);

CREATE TEMP TABLE ped (id int, dia date, st text, tipo text, sku text, q numeric, pai int, portal text);
INSERT INTO ped VALUES
  (9012, '2025-03-12', 'disparado', 'oportunidade_promo', '7412', 98), (9013, '2025-03-12', 'concluido_recebido', 'oportunidade_promo', '7413', 20),
  (9014, '2025-03-12', 'disparado', 'oportunidade_aumento', '7414', 24), (9015, '2025-03-19', 'disparado', 'oportunidade_aumento', '7415', 2),
  (9016, '2025-03-12', 'disparado', 'normal', '7416', 98), (9017, '2025-03-17', 'disparado', 'normal', '7417', 98),
  (9019, '2025-03-12', 'cancelado_humano', 'oportunidade_promo', '7419', 98), (9020, '2025-03-12', 'cancelado', 'oportunidade_promo', '7420', 98),
  (9022, '2025-03-24', 'aprovado_aguardando_disparo', 'oportunidade_aumento', '7422', 10), (9023, '2025-03-12', 'pendente_aprovacao', 'oportunidade_promo', '7423', 98),
  (9024, '2025-03-12', 'disparado', 'oportunidade_promo', '7424', 98), (9025, '2025-03-12', 'disparado', 'oportunidade_aumento', '7425', 25),
  (9026, '2025-03-12', 'disparado', 'oportunidade_promo', '7426', 60), (9027, '2025-03-12', 'disparado', 'oportunidade_promo', '7427', 40),
  (9028, '2025-03-20', 'disparado', 'oportunidade_promo', '7427', 30), (9029, '2025-02-01', 'concluido_recebido', 'oportunidade_promo', '7428', 10),
  (9030, '2025-03-20', 'disparado', 'oportunidade_promo', '7428', 30), (9031, '2025-03-13', 'disparado', 'oportunidade_aumento', '7431', 24),
  (9037, '2025-03-12', 'disparado', 'oportunidade_aumento', '7437', 84), (9039, '2025-03-19', 'disparado', 'oportunidade_aumento', '7439', 10),
  (9040, '2025-03-05', 'disparado', 'oportunidade_promo', '7440', 100), (9041, '2025-03-05', 'disparado', 'oportunidade_promo', '7441', 50),
  (9042, '2025-03-05', 'disparado', 'oportunidade_promo', '7442', 400), (9043, '2025-03-05', 'disparado', 'oportunidade_promo', '7443', 15);
INSERT INTO ped VALUES (9018, '2025-03-12', 'disparado', 'normal', '7418', 98, 9100, NULL), (9021, '2025-03-19', 'aprovado_aguardando_disparo', 'oportunidade_promo', '7421', 98, NULL, 'erro_nao_retentavel'),
  (9032, '2025-03-12', 'disparado', 'oportunidade_promo', '7429', 98, NULL, NULL);
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, split_parent_id, status_envio_portal)
SELECT id, 'OBEN', 'FORN F', dia, st, tipo, pai, portal FROM ped UNION ALL SELECT 9100, 'OBEN', 'FORN F', '2025-03-12', 'split_em_filhos', 'oportunidade_promo', NULL, 'nao_aplicavel';
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha)
SELECT id, sku, q, CASE WHEN sku <> '7429' THEN q END, 50, 50 * q FROM ped;
SQL

CORTE=2025-03-12; VESPERA=2025-03-24; VESPERA2=2025-04-30
gera() { printf "DO \$\$ BEGIN PERFORM public.gerar_pedidos_oportunidade_ciclo('OBEN', DATE '%s'); END \$\$" "$1"; }
# os itens gerados no dia: tipo(p|a):sku[#item da promoção]x quantidade. Só pedidos NOVOS (id fora da semente).
lista() { printf "%s" "SELECT coalesce(string_agg(substr(p.tipo_ciclo, 14, 1) || ':' || i.sku_codigo_omie || coalesce('#' || i.promocao_item_id, '') || 'x' || trim_scale(i.qtde_final), ' ' ORDER BY i.sku_codigo_omie, i.id), 'nenhum')
  FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id
 WHERE p.tipo_ciclo LIKE 'oportunidade_%' AND p.id NOT BETWEEN 9012 AND 9100 AND p.data_ciclo = '$1' AND i.sku_codigo_omie::int = ANY (ARRAY[$2])"; }
M_SKUS="7411,7412,7413,7414,7415,7416,7417,7418,7419,7420,7421,7422,7423,7424,7425,7426,7427,7428,7429,7431"
APROVA="UPDATE public.pedido_compra_sugerido SET status = 'disparado' WHERE status = 'pendente_aprovacao' AND id NOT BETWEEN 9012 AND 9100"
REPLICA="SET LOCAL session_replication_role = replica"; ORIGEM="SET LOCAL session_replication_role = origin"
fluxo()  { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "$REPLICA" "$APROVA" "$ORIGEM" "SET LOCAL test.agora = '${VESPERA}T15:00:00Z'" "$(gera $VESPERA)" "$(lista $VESPERA '7401,7402')"; }
# quem aprovou reduz para 60 e gera de novo no MESMO dia: os 38 não voltam
mesmo()  { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "$REPLICA" "UPDATE public.pedido_compra_item SET qtde_final = 60 WHERE sku_codigo_omie = '7402'" "$APROVA" "$ORIGEM" "$(gera $CORTE)" "$(lista $CORTE '7402')"; }
matriz() { Ler "${VESPERA}T15:00:00Z" "$(gera $VESPERA)" "$(lista $VESPERA "$M_SKUS")"; }
faixa()  { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "$(lista $CORTE '7440,7441,7442,7443')"; }
faixa_base() { Ler "${CORTE}T15:00:00Z" "ALTER VIEW public.v_oportunidade_economica_hoje RENAME TO v_oport_real" \
  "CREATE VIEW public.v_oportunidade_economica_hoje AS SELECT (jsonb_populate_record(v, '{\"qtde_base\": 20}')).* FROM public.v_oport_real v" "$(gera $CORTE)" "$(lista $CORTE '7440,7441,7442,7443')"; }
# economia ÷ valor cheio da quantidade COMPRADA, em SKUs com sobra
economia() { Ler "${VESPERA}T15:00:00Z" "$(gera $VESPERA)" "SELECT string_agg(i.sku_codigo_omie || '=' || trim_scale(round(i.economia_estimada_valor / (i.qtde_final * i.preco_sem_desconto), 4)), ' ' ORDER BY i.sku_codigo_omie)
  FROM public.pedido_compra_item i JOIN public.pedido_compra_sugerido p ON p.id = i.pedido_id WHERE p.data_ciclo = '$VESPERA' AND p.id NOT BETWEEN 9012 AND 9100 AND i.sku_codigo_omie IN ('7425', '7426', '7427')"; }
# sku: preço ÷ preço cheio | desconto gravado | economia ÷ valor cheio | linha = qtde × preço
preco()  { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "SELECT string_agg(i.sku_codigo_omie || '=' || trim_scale(round(i.preco_unitario / i.preco_sem_desconto, 4)) || '|' || coalesce(trim_scale(i.desconto_perc_aplicado)::text, '-') || '|' || trim_scale(round(i.economia_estimada_valor / (i.qtde_final * i.preco_sem_desconto), 4)) || '|' || (i.valor_linha = i.qtde_final * i.preco_unitario), ' ' ORDER BY i.sku_codigo_omie)
  FROM public.pedido_compra_item i JOIN public.pedido_compra_sugerido p ON p.id = i.pedido_id WHERE p.data_ciclo = '$CORTE' AND p.id NOT BETWEEN 9012 AND 9100 AND i.sku_codigo_omie IN ('7401', '7402', '7430')"; }
total()  { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "SELECT count(*) || ' pedidos, diferem ' || count(*) FILTER (WHERE x.valor_total IS DISTINCT FROM x.soma) FROM (SELECT p.valor_total, (SELECT sum(i.valor_linha) FROM public.pedido_compra_item i WHERE i.pedido_id = p.id) AS soma
  FROM public.pedido_compra_sugerido p WHERE p.data_ciclo = '$CORTE' AND p.tipo_ciclo LIKE 'oportunidade_%' AND p.id NOT BETWEEN 9012 AND 9100) x"; }
segundo() { Ler "${VESPERA2}T15:00:00Z" "$REPLICA" "INSERT INTO public.fornecedor_aumento_anunciado (id, empresa, fornecedor_nome, nome, data_vigencia, estado) VALUES (7302, 'OBEN', 'FORN F', 'B', '2025-05-01', 'ativo')" \
  "INSERT INTO public.fornecedor_aumento_item (id, aumento_id, categoria_fornecedor, aumento_perc, confirmado, ativo) VALUES (7312, 7302, 'CAT', 6, true, true)" \
  "INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie) VALUES (7312, 'FAM-7437')" "$ORIGEM" "$(gera $VESPERA2)" "$(lista $VESPERA2 '7437')"; }
piloto() { Ler "${VESPERA}T15:00:00Z" "CREATE OR REPLACE FUNCTION public.tint_politica_wp_skus_piloto(p_empresa text) RETURNS TABLE (sku text, sku_par text) LANGUAGE sql STABLE AS \$f\$ SELECT * FROM (VALUES ('7438', '7438'), ('7438', '7439'), ('7439', '7438'), ('7439', '7439')) t(a, b) \$f\$" \
  "$(gera $VESPERA)" "$(lista $VESPERA '7438,7439')"; }

tenta() {
  local s; s="$(PGOPTIONS="$CAMINHO -c test.agora=${CORTE}T15:00:00Z -c client_min_messages=warning" P -q -c BEGIN -f "$1" -c "SELECT 'PASSOU' AS r" -c ROLLBACK 2>&1 || true)"
  case "$s" in *"PRE FALHOU"*) echo PRE ;; *"POS1 FALHOU"*) echo POS1 ;; *"POS2 FALHOU"*) echo POS2 ;; *"POS3 FALHOU"*) echo POS3 ;;
    *PASSOU*) echo PASSOU ;; *) printf 'OUTRO: %s' "$s" | head -c 300 ;; esac
}
troca() {   # <de> <para> <saida> [funcao] — trecho que ocorre 1x, trocado; `funcao` = só o CREATE
  python3 - "$MIG" "$@" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read(); de, para, out = sys.argv[2:5]
if len(sys.argv) > 5:
    ini = s.index("CREATE OR REPLACE FUNCTION public.gerar_pedidos_oportunidade_ciclo("); s = s[ini:s.index("$function$;", ini) + len("$function$;")] + "\n"
if s.count(de) != 1: sys.exit("troca não aplicável: %d ocorrência(s) de %r" % (s.count(de), de))
open(out, "w", encoding="utf-8").write(s.replace(de, para))
PY
}

echo "── a PRÉ e a PÓS"
eq G0 "controle: a migration íntegra passa sobre a predecessora da prod" "$(tenta "$MIG")" PASSOU
troca "('16787913939710dadcdf8e3d62b6b852'" "('00000000000000000000000000000000'" "$TMPD/g1.sql"
eq G1 "função viva que não é a revisada: aborta na PRÉ" "$(tenta "$TMPD/g1.sql")" PRE
troca "THEN 0 ELSE 7 END" "THEN 0 ELSE 8 END" "$TMPD/g2.sql"
eq G2 "corpo adulterado: a PÓS recusa" "$(tenta "$TMPD/g2.sql")" POS1
troca " SET search_path TO 'public', 'pg_temp'
AS " "AS " "$TMPD/g3.sql"
eq G3 "sem search_path: a PÓS recusa" "$(tenta "$TMPD/g3.sql")" POS2
troca "DO \$post\$" "REVOKE EXECUTE ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) FROM PUBLIC;
DO \$post\$" "$TMPD/g4.sql"
eq G4 "ACL mexido: a PÓS recusa" "$(tenta "$TMPD/g4.sql")" POS3

caminho_teste
echo "── ANTES (a predecessora, igual à prod): o defeito aparece"
eq A1 "o aumento evitado baixa o preço do pedido" "$(preco)" "7401=0.82|18|0.18|true 7402=0.92|8|0.08|true 7430=0.92|8|0.08|true"
eq A2 "o total do cabeçalho não é a soma dos itens" "$(total)" "2 pedidos, diferem 2"
eq A3 "sobra de 1 un (7425), de 36 un (7426), pedido de 4 ou 5 dias atrás (7428, 7415): SKU inteiro de fora" "$(matriz)" \
  "a:7411x74 a:7413x74 a:7414x74 a:7416x74 a:7419x74 a:7420x74 a:7421x74 a:7429x74"
eq A4 "sobra de 0,7 un tira o SKU da véspera do segundo aumento" "$(segundo)" nenhum

P -q -c "ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_temp;"
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG" >/dev/null
echo "migration aplicada: $(basename "$MIG")"
eq G5 "re-aplicar passa" "$(tenta "$MIG")" PASSOU
caminho_teste

echo "── DEPOIS"
C_PRECO="7401=0.9|10|0.18|true 7402=1|-|0.08|true 7430=1|-|0.08|true"; C_TOTAL="2 pedidos, diferem 0"
C_MATRIZ="a:7411x74 a:7413x74 a:7414x74 a:7415x74 a:7416x74 a:7419x74 a:7420x74 a:7421x74 a:7425x73 a:7426x38 a:7427x28 a:7428x52"
C_FAIXA="a:7440x12 p:7441#4x62"
eq D1 "preço = o de hoje, menos só o desconto da promoção; a economia segue com o aumento" "$(preco)" "$C_PRECO"
eq D2 "total do cabeçalho = soma dos itens" "$(total)" "$C_TOTAL"
eq D3 "matriz: compra só o que falta" "$(matriz)" "$C_MATRIZ"
eq D4 "o que o corte comprou cobre a véspera: nada de novo" "$(fluxo)" nenhum
eq D5 "reduzido na aprovação, gerar de novo no mesmo dia não reoferece" "$(mesmo)" "a:7402x60"
eq D6 "véspera do segundo aumento compra a diferença" "$(segundo)" "a:7437x103"
eq D7 "faixa: abaixo do mínimo vira compra só pelo aumento; sem quantidade-base, a sobra bloqueia" "$(faixa)" "$C_FAIXA"
eq D9 "faixa sem aumento, com quantidade-base: falta alguma coisa (7443) = o mínimo" "$(faixa_base)" "$C_FAIXA p:7443#6x30"
eq D10 "a economia é a da quantidade comprada, não a da necessidade cheia" "$(economia)" "7425=0.08 7426=0.08 7427=0.08"
eq D8 "piloto WP: oport. recente da outra embalagem segue bloqueando (7438); a do próprio SKU só desconta (7439)" "$(piloto)" "a:7439x74"

echo "── sabotagens (uma por vez, na função instalada)"
sabota() { troca "$1" "$2" "$TMPD/sab.sql" funcao; PGOPTIONS="$CAMINHO" P -q -f "$TMPD/sab.sql" >/dev/null; caminho_teste; }
sabota "ELSE v.desconto_promo_perc END, 0) / 100) AS preco_compra" "ELSE v.desconto_total_perc END, 0) / 100) AS preco_compra"
eq S1 "desconto total no preço: volta o preço que não existe" "$(preco)" "7401=0.82|10|0.18|true 7402=0.92|-|0.08|true 7430=1|-|0.08|true"
sabota "SUM(o.qtde_oportunidade * o.preco_compra)" "SUM(o.qtde_oportunidade * o.preco_item_eoq)"
eq S2 "cabeçalho sem desconto: o pedido da promoção difere" "$(total)" "2 pedidos, diferem 1"
sabota "sum(ca.qtde) OVER (PARTITION BY ca.sku ORDER BY ca.dias) AS comprado" "ca.qtde AS comprado"
eq S3 "cada compra sozinha: 7427 compra a mais" "$(matriz)" "${C_MATRIZ/7427x28/7427x52}"
sabota "COALESCE(max(ac.comprado" "COALESCE(min(ac.comprado"
eq S4 "o menor em vez do maior: compra antiga zera a sobra (7428)" "$(matriz)" "$(printf '%s' "$C_MATRIZ" | sed 's/7427x28/7427x52/; s/7428x52/7428x74/')"
sabota "ELSE floor(v.qtde_oportunidade - r.sobra) END" "ELSE ceil(v.qtde_oportunidade - r.sobra) END"
eq S5 "arredondar para cima: a fração vira 1 un (7431)" "$(matriz)" "$C_MATRIZ a:7431x1"
sabota "NOT ca.do_par THEN 0 ELSE 7" "NOT ca.do_par THEN -1 ELSE 7"
eq S6 "sem o bloqueio do mesmo dia: os 38 cortados voltam" "$(mesmo)" "a:7402x60 a:7402x38"
sabota "NOT ca.do_par THEN 0 ELSE 7" "NOT ca.do_par THEN 0 ELSE 0"
eq S7 "sem os 7 dias do pedido normal: 7417 libera" "$(matriz)" "${C_MATRIZ/a:7419/a:7417x74 a:7419}"
sabota "COALESCE(q.qtde < piv.volume_minimo, false)" "false"
eq S8 "sem conferir o mínimo: 7440 leva um desconto que não existe" "$(faixa)" "${C_FAIXA/a:7440x12/p:7440#3x12}"
sabota "THEN GREATEST(floor(v.qtde_base - r.sobra), piv.volume_minimo)" "THEN floor(v.qtde_base - r.sobra)"
eq S11 "sem subir ao mínimo: 19 un com o desconto de 30" "$(faixa_base)" "$C_FAIXA p:7443#6x19"
sabota "COALESCE(pcin.qtde_final, pcin.qtde_sugerida)" "pcin.qtde_final"
eq S9 "quantidade ausente vira zero: 7429 comprado de novo" "$(matriz)" "$C_MATRIZ a:7429x74"
sabota "ca.oportunidade AND NOT ca.do_par" "ca.oportunidade"
eq S10 "sem separar a outra embalagem: 7438 libera" "$(piloto)" "a:7438x74 a:7439x74"
sabota " AND wpp.sku_par <> wpp.sku" ""
eq S12 "com o par (sku, sku) do piloto: a compra do próprio SKU volta a bloquear" "$(piloto)" nenhum
sabota "round(q.qtde * v.preco_item_eoq" "round(v.qtde_oportunidade * v.preco_item_eoq"
eq S13 "economia da necessidade cheia: inflada nos SKUs com sobra" "$(economia)" "7425=0.0811 7426=0.1558 7427=0.2114"
sabota "CREATE OR REPLACE FUNCTION " "CREATE OR REPLACE FUNCTION "
eq Z1 "estado real de volta" "$(preco) $(total) $(matriz) $(faixa) $(segundo)" "$C_PRECO $C_TOTAL $C_MATRIZ $C_FAIXA a:7437x103"

echo "──────── PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ]
