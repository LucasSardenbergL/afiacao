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
export PORT="${PGPORT_TEST:-5643}"
HARNESS_LC="${HARNESS_LC:-C}"
export LC_ALL=C LANG=C
MIG="$REPO_ROOT/supabase/migrations/20261223210000_oportunidade_travas_embalagem_e_prazo.sql"
TOTAL_ESPERADO=84

# shellcheck disable=SC1091  # schema, semente e leituras comuns
. "$REPO_ROOT/db/lib/oportunidade-base.sh"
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
  for k in 1 2; do PGOPTIONS="-c test.agora=${VESPERA}T15:00:00Z" P -tAq -c BEGIN -c "$(gera "$VESPERA")" -c "SELECT pg_sleep(1.5)" -c COMMIT >/dev/null 2>"$TMPD/sim$k.err" & done; wait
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
