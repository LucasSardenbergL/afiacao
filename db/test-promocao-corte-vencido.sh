#!/usr/bin/env bash
# PROVA — promoção com prazo de pedido vencido deixa de valer, e custo de fornecedor não aceita negativo
# (20261222190000_promocao_corte_vencido_e_custo_negativo.sql, issue 4758).
#
# Schema: snapshot + definições vivas da prod (fixture de 2026-10-01) + a 20261001023000, que é a PREDECESSORA
# das 2 views (a PRÉ da migration confere o md5 da prod). Relógio controlado por `test.agora`: `public.now()` é
# TRIPWIRE sem ele. D = qua 12/03/2025.
# ANTES da migration os mesmos cenários rodam e têm de mostrar o DEFEITO (controle: sem isso, o verde de depois
# poderia vir de uma semente que nunca entrou). Depois, sabotagens INLINE, uma por vez, cada uma tem de mudar o
# resultado que declara e deixar o vizinho igual; ao fim o estado real volta e é conferido de novo.
#
# Rodar: bash db/test-promocao-corte-vencido.sh > log 2>&1; echo $?     (HARNESS_LC=C|pt_BR.UTF-8)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
PORT="${PGPORT_TEST:-5587}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/supabase/migrations/20261222190000_promocao_corte_vencido_e_custo_negativo.sql"
MIG_BASE="$REPO_ROOT/supabase/migrations/20261001023000_hoje_sp_familia_data_ciclo.sql"
FIX="$REPO_ROOT/db/fixtures/hoje-sp-data-ciclo-prod-20261001.sql"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
TOTAL_ESPERADO=32

# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-promo-corte.XXXXXX")"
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
P -q <<'SQL'
ALTER FUNCTION public.aplicar_promocoes_no_ciclo(text, date) SET search_path = public, pg_catalog, pg_temp;
ALTER FUNCTION public.gerar_pedidos_oportunidade_ciclo(text, date, text[]) SET search_path = public, pg_catalog, pg_temp;
SQL

# ── semente: uma campanha por SKU, todas ATIVAS e na validade em D (menos a 6106) ──
#   6101 corte D (vale hoje)   6102 corte D-1 (vencido)   6103 sem corte (vale até o fim)
#   6104 corte D-1 + AUMENTO do mesmo SKU (sobra só o aumento)   6106 corte à frente, mas fim em D-1
#   6107 flat, corte D · 6108 flat, corte D-1 (o desconto no preço do pedido normal)
P -q <<'SQL'
SET session_replication_role = replica;
INSERT INTO public.fornecedor_habilitado_reposicao (empresa, fornecedor_nome, habilitado, horario_corte_pedido, lt_logistica_dias)
VALUES ('OBEN', 'FORNECEDOR CORTE', true, '10:00', 7);
-- sem custo de capital a economia líquida é NULL e nenhum forward buying entra na avaliação
INSERT INTO public.empresa_configuracao_custos (empresa, selic_anual, spread_oportunidade, armazenagem_fisica, custo_pedido_manual, custo_pedido_api)
VALUES ('OBEN', 10, 3, 2, 50, 5) ON CONFLICT DO NOTHING;
INSERT INTO public.omie_products (omie_codigo_produto, codigo, account, descricao, familia, ativo, tipo_produto)
SELECT s, 'SKU-' || s, 'oben', 'Produto ' || s, 'FAM-' || s, true, '00' FROM unnest(ARRAY[6101,6102,6103,6104,6106,6107,6108]) s;
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo,
                                   habilitado_reposicao_automatica, tipo_reposicao, demanda_media_diaria, classe_abc, ativo)
SELECT 'OBEN', s, 'Produto ' || s, 'FORNECEDOR CORTE', 3, 5, false, 'manual', 2, 'A', true
  FROM unnest(ARRAY[6101,6102,6103,6104,6106,6107,6108]) s;
INSERT INTO public.venda_items_history (empresa, data_emissao, sku_codigo_omie, sku_codigo, quantidade, valor_unitario, valor_total, cfop, nfe_chave_acesso)
SELECT 'OBEN', d, s, 'SKU-' || s, 10, 20, 200, '5102', 'NFE-' || s || '-' || d
  FROM unnest(ARRAY[6101,6102,6103,6104,6106,6107,6108]) s, unnest(ARRAY[DATE '2025-03-03', DATE '2025-02-14', DATE '2025-01-20']) d;
INSERT INTO public.promocao_campanha (id, empresa, fornecedor_nome, nome, tipo_origem, estado, data_inicio, data_fim, data_corte_pedido, permite_pedido_oportunidade) VALUES
  (8201, 'OBEN', 'FORNECEDOR CORTE', 'corte hoje',         'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-12', true),
  (8202, 'OBEN', 'FORNECEDOR CORTE', 'corte ontem',        'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', '2025-03-11', true),
  (8203, 'OBEN', 'FORNECEDOR CORTE', 'sem corte',          'oficial_mensal', 'ativa', '2025-03-02', '2025-03-31', NULL,         true),
  (8206, 'OBEN', 'FORNECEDOR CORTE', 'terminou',           'oficial_mensal', 'ativa', '2025-03-02', '2025-03-11', '2025-03-20', true);
INSERT INTO public.promocao_item (id, campanha_id, sku_codigo_fornecedor, sku_codigo_omie, desconto_perc, volume_minimo, ativo, confirmado) VALUES
  (8301, 8201, 'F1', '6101', 10, 30, true, true), (8302, 8202, 'F2', '6102', 10, 30, true, true),
  (8303, 8203, 'F3', '6103', 10, 30, true, true), (8304, 8202, 'F4', '6104', 10, 30, true, true),
  (8306, 8206, 'F6', '6106', 10, 30, true, true),
  (8307, 8201, 'F7', '6107', 10, NULL, true, true), (8308, 8202, 'F8', '6108', 10, NULL, true, true);
INSERT INTO public.fornecedor_aumento_anunciado (id, empresa, fornecedor_nome, nome, data_vigencia, estado)
VALUES (7301, 'OBEN', 'FORNECEDOR CORTE', 'Aumento', '2025-03-20', 'ativo');
INSERT INTO public.fornecedor_aumento_item (id, aumento_id, categoria_fornecedor, aumento_perc, confirmado, ativo) VALUES (7311, 7301, 'CAT', 8, true, true);
INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie) VALUES (7311, 'FAM-6104');
INSERT INTO public.pedido_compra_sugerido (id, empresa, fornecedor_nome, data_ciclo, status, tipo_ciclo)
VALUES (9801, 'OBEN', 'FORNECEDOR CORTE', '2025-03-12', 'pendente_aprovacao', 'normal');
INSERT INTO public.pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha)
SELECT 9801, s, 20, 20, 50, 1000 FROM unnest(ARRAY['6101','6102','6107','6108']) s;
INSERT INTO public.fornecedor_custo_adicional_config (empresa, fornecedor_nome, tipo, valor, ativo)
VALUES ('OBEN', 'FORNECEDOR CORTE', 'frete_perc_valor', 2.5, true);
SQL

OPORT="SELECT coalesce(string_agg(sku_codigo_omie || '=' || cenario || '/' || trunc(desconto_total_perc), ' ' ORDER BY sku_codigo_omie), 'vazia') FROM public.v_oportunidade_economica_hoje"
AVAL="SELECT coalesce(string_agg(sku_codigo_omie || '=' || modo_aplicacao, ' ' ORDER BY sku_codigo_omie), 'vazia') FROM public.v_promocao_avaliacao_hoje"
oport() { Ler "$1" "$OPORT"; }
aval()  { Ler "$1" "$AVAL"; }
# o pedido de oportunidade que o ciclo geraria: sku@desconto aplicado. DISTINCT de propósito: a RPC repete o item
# em cada campanha do mesmo fornecedor (defeito à parte), e esta prova não o fixa como esperado.
ciclo() { Ler "$MEIO_DIA" "DELETE FROM public.pedido_compra_sugerido WHERE id = 9801" \
  "DO \$\$ BEGIN PERFORM public.gerar_pedidos_oportunidade_ciclo('OBEN', DATE '2025-03-12'); END \$\$" \
  "SELECT coalesce(string_agg(DISTINCT i.sku_codigo_omie || '@' || trunc(i.desconto_perc_aplicado), ' '), 'nenhum')
     FROM public.pedido_compra_item i JOIN public.pedido_compra_sugerido p ON p.id = i.pedido_id WHERE p.tipo_ciclo LIKE 'oportunidade_%'"; }
# o pedido NORMAL depois de aplicar as promoções: sku:quantidade@preço
normal() { Ler "$MEIO_DIA" "DO \$\$ BEGIN PERFORM public.aplicar_promocoes_no_ciclo('OBEN', DATE '2025-03-12'); END \$\$" \
  "SELECT string_agg(sku_codigo_omie || ':' || trunc(qtde_final) || '@' || trunc(preco_unitario), ' ' ORDER BY sku_codigo_omie) FROM public.pedido_compra_item WHERE pedido_id = 9801"; }

echo "── ANTES (a predecessora, igual à prod): o defeito aparece"
eq A1 "a oportunidade com corte vencido (6102) é oferecida" "$(oport "$MEIO_DIA")" \
  "6101=promo_volume/10 6102=promo_volume/10 6103=promo_volume/10 6104=promo_e_aumento/18 6107=promo_flat/10 6108=promo_flat/10"
eq A2 "e entra na avaliação do ciclo normal" "$(aval "$MEIO_DIA")" \
  "6101=forward_buying 6102=forward_buying 6103=forward_buying 6104=forward_buying 6107=flat 6108=flat"
eq A3 "o pedido normal sai com preço e quantidade da promoção vencida (6102, 6108)" "$(normal)" "6101:30@45 6102:30@45 6107:20@45 6108:20@45"
A4="$(ciclo)"
eq A4 "o ciclo de oportunidade gera pedido com a promoção vencida" "$A4" "6101@10 6102@10 6103@10 6104@18"

# ── a PRÉ e a PÓS, numa transação que volta atrás ──
tenta() {   # <arquivo> — marca da exceção da migration, ou PASSOU
  local s; s="$(PGOPTIONS="$CAMINHO -c test.agora=$MEIO_DIA -c client_min_messages=warning" P -q -c BEGIN -f "$1" -c "SELECT 'PASSOU' AS r" -c ROLLBACK 2>&1 || true)"
  case "$s" in *"PRE FALHOU: a view"*) echo PRE_VIEW ;; *"PRE FALHOU: há custo"*) echo PRE_CUSTO ;;
    *"POS1 FALHOU"*) echo POS1 ;; *"POS2 FALHOU"*) echo POS2 ;; *"POS3 FALHOU"*) echo POS3 ;; *"POS4 FALHOU"*) echo POS4 ;;
    *PASSOU*) echo PASSOU ;; *) printf 'OUTRO: %s' "$s" | head -c 300 ;; esac
}
troca() {   # <de> <para> <n> <saida> — a migration com um trecho trocado exatamente n vezes
  python3 - "$MIG" "$@" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read(); de, para, n, out = sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5]
if s.count(de) != n: sys.exit("troca não aplicável: %d ocorrência(s) de %r, esperadas %d" % (s.count(de), de, n))
open(out, "w", encoding="utf-8").write(s.replace(de, para))
PY
}
echo "── a PRÉ e a PÓS recusam o que devem"
eq G0 "controle: a migration íntegra passa" "$(tenta "$MIG")" PASSOU
{ printf '%s\n' "UPDATE public.fornecedor_custo_adicional_config SET valor = -1;"; cat "$MIG"; } > "$TMPD/g1.sql"
eq G1 "custo negativo já cadastrado: aborta na PRÉ" "$(tenta "$TMPD/g1.sql")" PRE_CUSTO
{ printf '%s\n' "UPDATE public.fornecedor_custo_adicional_config SET valor = 'NaN';"; cat "$MIG"; } > "$TMPD/g2.sql"
eq G2 "custo NaN já cadastrado: aborta na PRÉ" "$(tenta "$TMPD/g2.sql")" PRE_CUSTO
troca "'613173aab13dfd59cb9dec3b8e901085'" "'00000000000000000000000000000000'" 1 "$TMPD/g3.sql"
eq G3 "view viva que não é a revisada: aborta na PRÉ" "$(tenta "$TMPD/g3.sql")" PRE_VIEW
troca "pc.data_corte_pedido IS NULL OR " "" 2 "$TMPD/g4.sql"
eq G4 "definição adulterada: a PÓS recusa" "$(tenta "$TMPD/g4.sql")" POS1
troca "  WITH (security_invoker = on)
  AS" "  AS" 2 "$TMPD/g5.sql"
eq G5 "replace sem security_invoker: a PÓS recusa" "$(tenta "$TMPD/g5.sql")" POS2
troca "DO \$post\$" "REVOKE SELECT ON public.v_promocao_avaliacao_hoje FROM anon;
DO \$post\$" 1 "$TMPD/g6.sql"
eq G6 "ACL mexido no meio: a PÓS recusa" "$(tenta "$TMPD/g6.sql")" POS3
troca "CHECK (valor >= 0 AND valor < 'Infinity'::numeric)" "CHECK (valor >= -9 AND valor < 'Infinity'::numeric)" 1 "$TMPD/g7.sql"
eq G7 "CHECK mais frouxo: a PÓS recusa" "$(tenta "$TMPD/g7.sql")" POS4

PGOPTIONS="$CAMINHO" P -q --single-transaction -f "$MIG" >/dev/null
echo "migration aplicada: $(basename "$MIG")"
eq G8 "re-aplicar passa" "$(tenta "$MIG")" PASSOU

E_OPORT="6101=promo_volume/10 6103=promo_volume/10 6104=aumento_apenas/8 6107=promo_flat/10"
E_AVAL="6101=forward_buying 6103=forward_buying 6107=flat"
E_NORMAL="6101:30@45 6102:20@50 6107:20@45 6108:20@50"
echo "── DEPOIS"
eq D1 "sai a promoção vencida; ficam corte de hoje, sem corte, e o AUMENTO do 6104 sozinho" "$(oport "$MEIO_DIA")" "$E_OPORT"
eq D2 "avaliação do ciclo normal: só corte de hoje e sem corte" "$(aval "$MEIO_DIA")" "$E_AVAL"
eq D3 "pedido normal: 6102 e 6108 com preço e quantidade cheios" "$(normal)" "$E_NORMAL"
D4="$(ciclo)"
eq D4 "ciclo de oportunidade: sem 6102, e 6104 só com o desconto do aumento (flat não entra: a semente não tem qtde base)" "$D4" "6101@10 6103@10 6104@8"
eq D5 "23:59:59 BRT do dia do corte (já D+1 em UTC): ainda vale" "$(oport 2025-03-13T02:59:59Z)" "$E_OPORT"
eq D6 "00:00 BRT do dia seguinte: sai da oportunidade" "$(oport 2025-03-13T03:00:00Z)" "6103=promo_volume/10 6104=aumento_apenas/8"
eq D7 "... e da avaliação" "$(aval 2025-03-13T03:00:00Z)" "6103=forward_buying"

custo() { P -tAq -c "DO \$\$ BEGIN INSERT INTO public.fornecedor_custo_adicional_config (empresa, fornecedor_nome, tipo, valor) VALUES ('OBEN', 'X', 'frete_fixo', '$1'); RAISE EXCEPTION 'ACEITOU'; EXCEPTION WHEN check_violation THEN RAISE EXCEPTION 'BARROU'; END \$\$" 2>&1 | grep -oE 'ACEITOU|BARROU' | head -1 || true; }
for par in "-0.01:BARROU" "NaN:BARROU" "Infinity:BARROU" "0:ACEITOU" "2.5:ACEITOU"; do
  eq "C[${par%%:*}]" "custo ${par%%:*}" "$(custo "${par%%:*}")" "${par#*:}"
done

echo "── sabotagens (uma por vez, na view instalada)"
HOJE="(now() AT TIME ZONE 'America/Sao_Paulo'::text)::date"
sabota() {   # <view> <de> <para>
  python3 - "$MIG" "$TMPD/sab.sql" "$@" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read(); out, view, de, para = sys.argv[2:6]
ini = s.index("CREATE OR REPLACE VIEW public." + view + "\n"); b = s[ini:s.index(";\n", ini) + 1]
if b.count(de) != 1: sys.exit("sabotagem não aplicável em " + view)
open(out, "w", encoding="utf-8").write(b.replace(de, para) + "\n")
PY
  PGOPTIONS="$CAMINHO" P -q -f "$TMPD/sab.sql" >/dev/null
}
mudou() { case "$1" in *ERRO*|*TRIPWIRE*|"") echo "erro: $1" ;; "$2") echo igual ;; *) echo mudou ;; esac; }
restaura() { sabota "$1" "pc.data_corte_pedido IS NULL" "pc.data_corte_pedido IS NULL"; }
COND=" AND (pc.data_corte_pedido IS NULL OR pc.data_corte_pedido >= $HOJE)"
O=v_oportunidade_economica_hoje; V=v_promocao_avaliacao_hoje
sabota $O "$COND" "";                                                    eq S1 "oportunidade sem a condição" "$(mudou "$(oport "$MEIO_DIA")" "$E_OPORT")" mudou
                                                                         eq S1b "... e a avaliação segue certa" "$(mudou "$(aval "$MEIO_DIA")" "$E_AVAL")" igual
sabota $O "pc.data_corte_pedido >= $HOJE" "pc.data_corte_pedido > $HOJE"; eq S2 "'>' no lugar de '>=': perde o dia do corte" "$(oport "$MEIO_DIA")" "6103=promo_volume/10 6104=aumento_apenas/8"
sabota $O "pc.data_corte_pedido IS NULL OR " "";                         eq S3 "sem o ramo NULL: perde a campanha sem corte" "$(oport "$MEIO_DIA")" "6101=promo_volume/10 6104=aumento_apenas/8 6107=promo_flat/10"
sabota $O "pc.data_corte_pedido >= $HOJE" "pc.data_corte_pedido >= (now())::date"; eq S4 "dia da SESSÃO: às 23:59 BRT o corte de hoje já caiu" "$(mudou "$(oport 2025-03-13T02:59:59Z)" "$E_OPORT")" mudou
restaura $O
sabota $V "$COND" "";                                                    eq S5 "avaliação sem a condição: o pedido normal volta a sair errado" "$(mudou "$(normal)" "$E_NORMAL")" mudou
restaura $V
eq Z1 "estado real restaurado" "$(oport "$MEIO_DIA")|$(aval "$MEIO_DIA")|$(normal)" "$E_OPORT|$E_AVAL|$E_NORMAL"

echo "PASS=$PASS  FAIL=$FAIL"
if [ "$FAIL" -eq 0 ] && [ "$PASS" -ne "$TOTAL_ESPERADO" ]; then
  echo "❌ $PASS asserts, esperados $TOTAL_ESPERADO — a prova foi truncada"; exit 1
fi
[ "$FAIL" -eq 0 ]
