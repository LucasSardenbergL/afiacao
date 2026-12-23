#!/usr/bin/env bash
# PROVA — ciclo de oportunidade não compra de novo o que outra compra de oportunidade ainda cobre, e campanha sem
# permissão não bloqueia a compra pelo aumento (20261223150000_oportunidade_sem_compra_dupla_entre_ciclos.sql).
#
# Schema: snapshot + definições vivas da prod (fixture de 2026-10-01) + as migrations que recriaram as views e a
# função PREDECESSORA (20261222193000; a PRÉ confere o md5 da prod). Relógio controlado por `test.agora`
# (`public.now()` é TRIPWIRE sem ele). Corte da promoção em 12/03/2025, véspera do aumento em 24/03/2025.
# ANTES da migration os mesmos cenários mostram a compra repetida; depois, sabotagens INLINE na função instalada, uma
# por vez, cada uma tem de reproduzir o resultado errado que declara; ao fim o estado real é conferido de novo.
#
# Rodar: bash db/test-oportunidade-sem-compra-dupla.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5595}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/supabase/migrations/20261223150000_oportunidade_sem_compra_dupla_entre_ciclos.sql"
MIG_PRED="$REPO_ROOT/supabase/migrations/20261222193000_oportunidade_item_unico.sql"
MIG_VIEW1="$REPO_ROOT/supabase/migrations/20261222190000_promocao_corte_vencido_e_custo_negativo.sql"
MIG_VIEW2="$REPO_ROOT/supabase/migrations/20261223120000_oportunidade_volume_minimo_com_aumento.sql"
MIG_BASE="$REPO_ROOT/supabase/migrations/20261001023000_hoje_sp_familia_data_ciclo.sql"
FIX="$REPO_ROOT/db/fixtures/hoje-sp-data-ciclo-prod-20261001.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=22

# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-oport-dupla.XXXXXX")"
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

# ── semente: demanda 2/dia; aumento de 8% em 25/03 (véspera = 24/03, 12 dias depois do corte da promoção, 12/03) ──
#   Fluxo: 7401 promoção (faixa 30) + aumento · 7402 só aumento
#   Permissão: 7430 campanha que NÃO permite + aumento · 7431 a mesma campanha, sem aumento · 7432 nas duas campanhas + aumento
#   Matriz, vista em 24/03, todos com aumento e um pedido anterior:
#     7411 nenhum pedido             7412 oport. 12/03, 98 un (49 dias)   7413 oport. 12/03, 20 un (10 dias: acabou)
#     7414 oport. 12/03, 24 un (12 dias: acaba hoje)   7415 oport. 19/03, 2 un (piso de 7 dias)
#     7416 NORMAL 12/03, 98 un (regra de antes: 7 dias)   7417 NORMAL 17/03
#     7418 filho 'normal' de um pedido de oport. dividido   7419 oport. cancelado DEPOIS do disparo (cancelado_humano + carimbo)   7420 oport. cancelado
#     7421 oport. que o portal recusou de vez (nada chegou)   7422 oport. de 24/03 já aprovado
#     7423 oport. 12/03 ainda pendente (a expiração da manhã falhou)   7424 demanda quase zero (98 ÷ 0,00001 = 9,8 milhões de dias)
#     7425 oport. 12/03, 25 un (12,5 dias: ainda cobre)
P -q <<'SQL'
SET session_replication_role = replica;
INSERT INTO public.empresa_configuracao_custos (empresa, selic_anual, spread_oportunidade, armazenagem_fisica, custo_pedido_manual, custo_pedido_api)
VALUES ('OBEN', 10, 3, 2, 50, 5) ON CONFLICT DO NOTHING;
CREATE TEMP TABLE sk AS SELECT s FROM unnest(ARRAY[7401, 7402, 7430, 7431, 7432]) s UNION ALL SELECT generate_series(7411, 7425);
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
SELECT s, 'SKU-' || s, 'oben', 'Produto ' || s, 'FAM-' || s, true, '00' FROM sk;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo,
                                   habilitado_reposicao_automatica, tipo_reposicao, demanda_media_diaria, classe_abc, ativo)
SELECT 'OBEN', s, 'Produto ' || s, 'FORN F', 3, 5, false, 'manual', CASE WHEN s = 7424 THEN 0.00001 ELSE 2 END, 'A', true FROM sk;
INSERT INTO public.venda_items_history (empresa, data_emissao, sku_codigo_omie, sku_codigo, quantidade, valor_unitario, valor_total, cfop, nfe_chave_acesso)
SELECT 'OBEN', d, s, 'SKU-' || s, 10, 20, 200, '5102', 'NFE-' || s || '-' || d FROM sk, unnest(ARRAY[DATE '2025-03-03', DATE '2025-02-14', DATE '2025-01-20']) d;
INSERT INTO public.promocao_campanha (id, empresa, fornecedor_nome, nome, tipo_origem, estado, data_inicio, data_fim, data_corte_pedido, permite_pedido_oportunidade) VALUES
  (8201, 'OBEN', 'FORN F', 'A', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true),
  (8204, 'OBEN', 'FORN F', 'D', 'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', false);
INSERT INTO public.promocao_item (id, campanha_id, sku_codigo_fornecedor, sku_codigo_omie, desconto_perc, volume_minimo, ativo, confirmado) VALUES
  (1, 8201, 'F1', '7401', 10, 30, true, true), (2, 8204, 'F2', '7430', 30, NULL, true, true),
  (3, 8204, 'F3', '7431', 30, 30, true, true), (4, 8201, 'F4', '7432', 10, 30, true, true), (5, 8204, 'F4', '7432', 30, 30, true, true);
INSERT INTO public.fornecedor_aumento_anunciado (id, empresa, fornecedor_nome, nome, data_vigencia, estado)
VALUES (7301, 'OBEN', 'FORN F', 'Aumento', '2025-03-25', 'ativo');
INSERT INTO public.fornecedor_aumento_item (id, aumento_id, categoria_fornecedor, aumento_perc, confirmado, ativo) VALUES (7311, 7301, 'CAT', 8, true, true);
INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie) SELECT 7311, 'FAM-' || s FROM sk WHERE s <> 7431;

INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo, split_parent_id, cancelamento_pos_disparo_em, status_envio_portal) VALUES
  (9012, 'OBEN', 'FORN F', '2025-03-12', 'disparado', 'oportunidade_promo', NULL, NULL, NULL),
  (9013, 'OBEN', 'FORN F', '2025-03-12', 'concluido_recebido', 'oportunidade_promo', NULL, NULL, NULL),
  (9014, 'OBEN', 'FORN F', '2025-03-12', 'disparado', 'oportunidade_aumento', NULL, NULL, NULL),
  (9015, 'OBEN', 'FORN F', '2025-03-19', 'disparado', 'oportunidade_aumento', NULL, NULL, NULL),
  (9016, 'OBEN', 'FORN F', '2025-03-12', 'disparado', 'normal', NULL, NULL, NULL),
  (9017, 'OBEN', 'FORN F', '2025-03-17', 'disparado', 'normal', NULL, NULL, NULL),
  (9100, 'OBEN', 'FORN F', '2025-03-12', 'split_em_filhos', 'oportunidade_promo', NULL, NULL, 'nao_aplicavel'),
  (9018, 'OBEN', 'FORN F', '2025-03-12', 'disparado', 'normal', 9100, NULL, NULL),
  (9019, 'OBEN', 'FORN F', '2025-03-12', 'cancelado_humano', 'oportunidade_promo', NULL, '2025-03-14T12:00:00Z', NULL),
  (9020, 'OBEN', 'FORN F', '2025-03-12', 'cancelado', 'oportunidade_promo', NULL, NULL, NULL),
  (9021, 'OBEN', 'FORN F', '2025-03-19', 'aprovado_aguardando_disparo', 'oportunidade_promo', NULL, NULL, 'erro_nao_retentavel'),
  (9022, 'OBEN', 'FORN F', '2025-03-24', 'aprovado_aguardando_disparo', 'oportunidade_aumento', NULL, NULL, NULL),
  (9023, 'OBEN', 'FORN F', '2025-03-12', 'pendente_aprovacao', 'oportunidade_promo', NULL, NULL, NULL),
  (9024, 'OBEN', 'FORN F', '2025-03-12', 'disparado', 'oportunidade_promo', NULL, NULL, NULL),
  (9025, 'OBEN', 'FORN F', '2025-03-12', 'disparado', 'oportunidade_aumento', NULL, NULL, NULL);
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha)
SELECT p, (p - 1600)::text, q, q, 50, 50 * q
  FROM (VALUES (9012, 98), (9013, 20), (9014, 24), (9015, 2), (9016, 98), (9017, 98), (9018, 98), (9019, 98), (9020, 98), (9021, 98), (9022, 98), (9023, 98), (9024, 98), (9025, 25)) t(p, q);
SQL

CORTE=2025-03-12; VESPERA=2025-03-24
gera() { printf "DO \$\$ BEGIN PERFORM public.gerar_pedidos_oportunidade_ciclo('OBEN', DATE '%s'); END \$\$" "$1"; }
# os pedidos gerados no dia: evento[sku#item da promoção@desconto x quantidade], para uma faixa de SKUs. Só os NOVOS (id fora da semente).
lista() { printf "%s" "SELECT coalesce(string_agg(ev || '[' || itens || ']', ' ' ORDER BY ev), 'nenhum') FROM (
  SELECT p.origem_evento_id AS ev, string_agg(i.sku_codigo_omie || coalesce('#' || i.promocao_item_id, '') || '@' || trunc(i.desconto_perc_aplicado) || 'x' || trunc(i.qtde_final), ' ' ORDER BY i.sku_codigo_omie) AS itens
    FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id
   WHERE p.tipo_ciclo LIKE 'oportunidade_%' AND p.id NOT BETWEEN 9012 AND 9100 AND p.data_ciclo = '$1' AND i.sku_codigo_omie::int BETWEEN $2 GROUP BY p.id) x"; }
APROVA="UPDATE public.pedido_compra_sugerido SET status = 'disparado' WHERE status = 'pendente_aprovacao' AND id NOT BETWEEN 9012 AND 9100"
REPLICA="SET LOCAL session_replication_role = replica"; ORIGEM="SET LOCAL session_replication_role = origin"
# corte → aprova → véspera: o que a véspera compra
fluxo()  { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "$REPLICA" "$APROVA" "$ORIGEM" "SET LOCAL test.agora = '${VESPERA}T15:00:00Z'" "$(gera $VESPERA)" "$(lista $VESPERA '7401 AND 7402')"; }
# gera, aprova e gera de novo NO MESMO DIA: só existe um pedido por SKU
mesmo()  { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "$REPLICA" "$APROVA" "$ORIGEM" "$(gera $CORTE)" "$(lista $CORTE '7401 AND 7402')"; }
matriz() { Ler "${VESPERA}T15:00:00Z" "$(gera $VESPERA)" "$(lista $VESPERA '7411 AND 7425')" | sed 's/@8x74//g'; }
permis() { Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "$(lista $CORTE '7430 AND 7432')"; }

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
troca "('a8c86c0dd9734e85991b3077f712ea15'" "('00000000000000000000000000000000'" "$TMPD/g1.sql"
eq G1 "função viva que não é a revisada: aborta na PRÉ" "$(tenta "$TMPD/g1.sql")" PRE
troca "pcsn.data_ciclo) <= 7" "pcsn.data_ciclo) <= 8" "$TMPD/g2.sql"
eq G2 "corpo adulterado: a PÓS recusa" "$(tenta "$TMPD/g2.sql")" POS1
troca " SET search_path TO 'public', 'pg_temp'
AS " "AS " "$TMPD/g3.sql"
eq G3 "sem search_path: a PÓS recusa" "$(tenta "$TMPD/g3.sql")" POS2
troca "DO \$post\$" "REVOKE EXECUTE ON FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) FROM PUBLIC;
DO \$post\$" "$TMPD/g4.sql"
eq G4 "ACL mexido: a PÓS recusa" "$(tenta "$TMPD/g4.sql")" POS3

caminho_teste
echo "── ANTES (a predecessora, igual à prod): o defeito aparece"
eq A1 "aprovado o pedido do corte, a véspera compra os 2 SKUs de novo" "$(fluxo)" "7301[7401@8x74 7402@8x74]"
eq A2 "gerar de novo no mesmo dia, com o 1º aprovado, dobra" "$(mesmo)" "7301[7402@8x98] 7301[7402@8x98] 8201[7401#1@18x98] 8201[7401#1@18x98]"
eq A3 "só pedido NORMAL recente bloqueia" "$(matriz)" "7301[7411 7412 7413 7414 7415 7416 7418 7419 7420 7421 7422 7423 7424@8x1 7425]"
eq A4 "campanha sem permissão derruba a compra pelo aumento (7430)" "$(permis)" "8201[7432#4@18x98]"

P -q -c "ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_temp;"
PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG" >/dev/null
echo "migration aplicada: $(basename "$MIG")"
eq G5 "re-aplicar passa" "$(tenta "$MIG")" PASSOU
caminho_teste

echo "── DEPOIS"
C_FLUXO="nenhum"; C_MESMO="7301[7402@8x98] 8201[7401#1@18x98]"
C_MATRIZ="7301[7411 7413 7414 7416 7419 7420 7421]"; C_PERMIS="7301[7430@8x98] 8201[7432#4@18x98]"
eq D1 "a véspera não compra de novo o que o corte comprou" "$(fluxo)" "$C_FLUXO"
eq D2 "gerar de novo no mesmo dia não dobra" "$(mesmo)" "$C_MESMO"
eq D3 "matriz: bloqueia enquanto cobre; livre se acabou, cancelado, recusado ou normal de 12 dias atrás" "$(matriz)" "$C_MATRIZ"
eq D4 "7430 comprado só pelo aumento; 7431 (sem aumento) segue de fora; 7432 fica com a campanha permitida" "$(permis)" "$C_PERMIS"
# o preço gravado por ESTA migration estava errado (descontava o aumento evitado): 20261223200000 e a prova dela corrigem
eq D5 "7430: economia só do aumento (30% da campanha fora da conta)" \
  "$(Ler "${CORTE}T15:00:00Z" "$(gera $CORTE)" "SELECT i.economia_estimada_valor = round(i.qtde_final * i.preco_sem_desconto * 0.08, 2) AND i.modo_promocao IS NULL AND p.tipo_ciclo = 'oportunidade_aumento' FROM public.pedido_compra_item i JOIN public.pedido_compra_sugerido p ON p.id = i.pedido_id WHERE i.sku_codigo_omie = '7430'")" t

echo "── sabotagens (uma por vez, na função instalada)"
sabota() { troca "$1" "$2" "$TMPD/sab.sql" funcao; PGOPTIONS="$CAMINHO" P -q -f "$TMPD/sab.sql" >/dev/null; caminho_teste; }
sabota "            WHERE pcsn.empresa = p_empresa
" "            WHERE pcsn.empresa = p_empresa AND pcsn.tipo_ciclo = 'normal'
"
eq S1 "só pedido normal, como antes: a véspera compra de novo" "$(fluxo)" "7301[7401@8x74 7402@8x74]"
sabota "< pcin.qtde_final / NULLIF(voeh.demanda_diaria, 0)" "< 7"
eq S2 "janela fixa de 7 dias: não alcança o corte 12 dias antes" "$(matriz)" "7301[7411 7412 7413 7414 7416 7418 7419 7420 7421 7423 7424@8x1 7425]"
sabota " OR pcsp.tipo_ciclo LIKE 'oportunidade_%'" ""
eq S3 "sem olhar o pai: o pedido dividido (7418) é comprado de novo" "$(matriz)" "${C_MATRIZ/7416 /7416 7418 }"
sabota "< pcin.qtde_final" "<= pcin.qtde_final"
eq S4 "sem o limite estrito: bloqueia no dia em que a cobertura acaba (7414)" "$(matriz)" "${C_MATRIZ/7414 /}"
sabota "pcsn.data_ciclo) <= 7" "pcsn.data_ciclo) <= 0"
eq S5 "sem o piso: compra pequena de 5 dias atrás (7415) e normal recente (7417) liberam" "$(matriz)" "7301[7411 7413 7414 7415 7416 7417 7419 7420 7421]"
sabota "pcx.permite_pedido_oportunidade = true) AS so_aumento" "pcx.permite_pedido_oportunidade = true) AND false AS so_aumento"
eq S6 "sem a separação: 7430 some" "$(permis)" "8201[7432#4@18x98]"
sabota "CREATE OR REPLACE FUNCTION " "CREATE OR REPLACE FUNCTION "
eq Z1 "estado real de volta" "$(fluxo) $(mesmo) $(matriz) $(permis)" "$C_FLUXO $C_MESMO $C_MATRIZ $C_PERMIS"

echo "──────── PASS=$PASS FAIL=$FAIL (esperado $TOTAL_ESPERADO)"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq "$TOTAL_ESPERADO" ]
