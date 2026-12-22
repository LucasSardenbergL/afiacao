#!/usr/bin/env bash
# Prova PG17 de db/2026-12-24-recebimento-saida-nf-travada.sql (encerrar NF cancelada; aceite com leitura incompleta).
#   bash db/test-recebimento-saida-nf-travada.sh [--falsificar]
# Rode nos DOIS locales: LC_ALL=C e LC_ALL=pt_BR.UTF-8. Exit: 0 verde · 1 vermelho · 3 infra.
# A fixture é a do C2b-ii (que reusa a do C2b-i), até o marcador `prova() {`. O corante é um dublê: a prova dele é a de
# db/test-tint-estoque-wp-estimador.sh.
set -euo pipefail
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SAIDA="$RAIZ/db/2026-12-24-recebimento-saida-nf-travada.sql"
BASE2="$RAIZ/db/test-recebimento-1-5-c2b-ii-confirmacao.sh"
FALSIFICAR=0; [ "${1:-}" = "--falsificar" ] && FALSIFICAR=1
for f in "$SAIDA" "$BASE2"; do [ -f "$f" ] || { echo "INFRA: ausente $f"; exit 3; }; done
grep -q '^prova() {' "$BASE2" || { echo "INFRA: marcador da fixture sumiu de $BASE2"; exit 3; }
export PGPORT_TEST="${PGPORT_TEST:-5518}"
PRE2="$(mktemp /tmp/saida-preludio.XXXXXX)"
sed -e '/^prova() {/,$d' -e "s|^RAIZ=.*|RAIZ=\"$RAIZ\"|" "$BASE2" > "$PRE2"
set --
# shellcheck disable=SC1090  # prelúdio extraído do teste do C2b-ii, acima
. "$PRE2"
rm -f "$PRE2"
# shellcheck disable=SC2153  # A1, I1, MIG… vêm do prelúdio
: "${A1:?INFRA: prelúdio sem A1}" "${A2:?}" "${A3:?}" "${A6:?}" "${A7:?}" "${I1:?}" "${E1:?}" "${E5:?}" "${E6:?}" "${MIG:?}" "${SR:?}" "${PGR:?}" "${SEM_TRG:?}" "${COM_TRG:?}" "${DP:?}"
MASTER="00000000-0000-0000-0000-0000000000f0"; STAFF="00000000-0000-0000-0000-0000000000f1"
IMP="$(printf 'a%.0s' $(seq 64))"; IMP2="$(printf 'b%.0s' $(seq 64))"
JUST="Fornecedor cancelou e mandou outra nota"

# ── banco-modelo: A1 armada · A3 com Concluir sem decisão · A2 e A6 conferidas sem pedido · A7 pendente ──
aplica "$MIG" >/dev/null
P -q -c "INSERT INTO user_roles VALUES ('$MASTER','master'), ('$STAFF','employee')"
P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at=date_trunc('milliseconds',clock_timestamp()) WHERE id=$A1"
[ "$(S "SELECT $(AUT 1 "$E1" "$I1")")" = t ] || { echo "INFRA: envio de A1 não autorizado"; exit 3; }
P -q -c "$SEM_TRG" -c "UPDATE nfe_efetivacao_tentativas SET created_at = created_at - interval '5 hours'" -c "$COM_TRG"
[ "$(Pq -c "SELECT string_agg(status||':'||(confirmacao_intencao_id IS NOT NULL), ',' ORDER BY chave_acesso) FROM nfe_recebimentos WHERE id IN ($A1,$A2,$A3,$A6,$A7)")" = "efetivacao_parcial:true,conferido:false,efetivacao_parcial:false,conferido:false,pendente:false" ] || { echo "INFRA: status da fixture"; exit 3; }
tint() { P -q -c "CREATE OR REPLACE FUNCTION public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz) RETURNS text LANGUAGE sql STABLE AS \$f\$ SELECT \$q\$ $1 \$q\$::text \$f\$"; }
tint velho
SEM_CORANTE=modelo_sem_corante; MODELO=modelo2
pg createdb -T prove $SEM_CORANTE
tint "nr.cancelada_encerrada_em IS NOT NULL THEN 'nf_cancelada_apos_conferida'"
pg createdb -T prove $MODELO

# Cenário numa transação desfeita: a ÚLTIMA linha, ou "ERROR:  <sqlstate>".
C() { local a=(); for s in "$@"; do a+=(-c "$s"); done; PGOPTIONS="-c client_min_messages=error -c lc_messages=C" Pq -v VERBOSITY=sqlstate -c BEGIN "${a[@]}" -c ROLLBACK 2>&1 | grep -vxE 'BEGIN|ROLLBACK|SET|RESET|DO|(INSERT|UPDATE|DELETE|ALTER|CREATE|DROP).*' | tail -1; }
# Linha do ledger há <min> minutos: n operação exec min [detalhe a mais]
L() { local d="${5:-}"; [ -n "$d" ] || d='{}'; echo "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id,operacao,sucesso,fase,detalhe,execucao_id,epoca,created_at) SELECT id,'$2',true,'resultado',jsonb_build_object('execucao','$3','epoca',greatest(efetivacao_epoca,1))||'$d'::jsonb,'$3',greatest(efetivacao_epoca,1),clock_timestamp()-interval '$4 minutes' FROM nfe_recebimentos WHERE id=$(nf "$1")"; }
VC() { L "$1" omie_cancelada_vista "$2" "$3" "{\"chave\":\"${5:-${CHP}0$1}\",\"nIdReceb\":${6:-900$1},\"recebido\":\"${4:-N}\"}"; }
RV() { L "$1" omie_recebida_vista "$2" "$3" "{\"impressao\":\"${5:-$IMP}\",\"leitura_incompleta\":${4:-true}}"; }
CQ() { L "$1" consultar "$2" "$3"; }
EN() { # n [autor] [exec] [justificativa] [lock] [época]
  local n; n="$(nf "$1")"
  echo "encerrar_nfe_cancelada_omie($n, ${5:-$(LK "$n")}, ${6:-$(EP "$n")}, '${3:-$E5}'::uuid, 1, '${4:-$JUST}', '${2:-$MASTER}'::uuid, 'teste')"
}
AC() { # n mod [ciente] [impressão] [lido] [autor]
  local n l; n="$(nf "$1")"; l="${5:-$(LEIT "$1" "$2")->'itensOmie'}"
  echo "aceitar_divergencia_recebimento_nfe(p_nfe_id => $n, p_lock_ts => $(LK "$n"), p_epoca => $(EP "$n"), p_execucao_id => '$E5'::uuid, p_tentativa => 1, p_justificativa => '$JUST', p_impressao => '${4:-$IMP}', p_impressao_versao => 2, p_lido => $l, p_executado_por => '${6:-$MASTER}'::uuid, p_versao => 'teste'${3:+, p_ciente_incompleta => $3})"
}
FALTA='{"1":{"codigoLocalEstoque":null}}'; MISTA='{"1":{"nQtdeRecebida":99,"codigoLocalEstoque":null}}'; DIF='{"1":{"nQtdeRecebida":99}}'
ESTADO() { echo "SELECT ler_estado_efetivacao_nfe($1, $(LK "$1"), '$E5')->>'total'"; }

prova() { # <migration> <rótulo> <banco>
  local o l a
  PASS=0; FAIL=0; DBN="$3"
  WORK="$(dirname "$DATA")/work-$3"; mkdir -p "$WORK"
  echo "═══ $2 ═══"
  pg dropdb --if-exists "$DBN"; pg createdb -T $MODELO "$DBN"
  for o in "B0 aplica" "B1 reaplica (idempotente)"; do
    if aplica "$1" > "$WORK/mig.log" 2>&1; then ok "$o"; else bad "$o" "$(tr '\n' ' ' < "$WORK/mig.log" | cut -c1-260)"; fi
  done
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at=date_trunc('milliseconds',clock_timestamp()), efetivacao_epoca=efetivacao_epoca+1 WHERE id IN ($A1,$A2,$A3,$A6,$A7)"

  # ── persistência ──
  local D="SELECT coalesce(round(extract(epoch FROM clock_timestamp() - nfe_leitura_omie_desde"
  local DC="$D($A2,'cancelada'))/60)::text,'nulo')" DI="$D($A3,'incompleta'))/60)::text,'nulo')"
  eq "S1 nunca vista" "$(C "$DC")" "nulo"
  eq "S2 conta da primeira" "$(C "$(VC 2 "$E1" 90)" "$(CQ 2 "$E1" 90)" "$(VC 2 "$E5" 0)" "$DC")" "90"
  eq "S3 leitura sem cancelamento recomeça" "$(C "$(VC 2 "$E1" 90)" "$(CQ 2 "$E6" 40)" "$(VC 2 "$E5" 5)" "$DC")" "5"
  eq "S4 cron que viu recebida recomeça" "$(C "$(VC 2 "$E1" 90)" "$(RV 2 "$E6" 40 false)" "$(VC 2 "$E5" 5)" "$DC")" "5"
  eq "S5 cancelada e recebida juntas não recomeça" "$(C "$(RV 2 "$E1" 91)" "$(VC 2 "$E1" 90 S)" "$(CQ 2 "$E1" 90)" "$(RV 2 "$E5" 6)" "$(VC 2 "$E5" 5 S)" "$(CQ 2 "$E5" 5)" "$DC")" "90"
  eq "S18 recebida que a cancelada da execução não viu recomeça" "$(C "$(VC 2 "$E1" 90)" "$(RV 2 "$E6" 40)" "$(VC 2 "$E6" 39)" "$(VC 2 "$E5" 5)" "$DC")" "39"
  eq "S6 evidência de outra chave não conta" "$(C "$(VC 2 "$E1" 90 N 9)" "$(VC 2 "$E5" 5)" "$DC")" "5"
  eq "S7 evidência de outro recebimento não conta" "$(C "$(VC 2 "$E1" 90 N '' 1)" "$(VC 2 "$E5" 5)" "$DC")" "5"
  eq "S8 desmentida e não vista de novo" "$(C "$(VC 2 "$E1" 90)" "$(CQ 2 "$E6" 40)" "$DC")" "nulo"
  eq "S9 consulta que falhou não recomeça" "$(C "$(VC 2 "$E1" 90)" "$(CQ 2 "$E6" 40)" "$SEM_TRG" "UPDATE nfe_efetivacao_tentativas SET sucesso=false WHERE operacao='consultar'" "$COM_TRG" "$(VC 2 "$E5" 5)" "$DC")" "90"
  eq "S10 incompleta conta da primeira" "$(C "$(RV 3 "$E1" 90)" "$(CQ 3 "$E1" 90)" "$(RV 3 "$E5" 0)" "$DI")" "90"
  eq "S11 completa no meio recomeça" "$(C "$(RV 3 "$E1" 90)" "$(RV 3 "$E6" 40 false)" "$(RV 3 "$E5" 5)" "$DI")" "5"
  eq "S12 completa na mesma execução recomeça" "$(C "$(RV 3 "$E1" 90)" "$(RV 3 "$E1" 89 false)" "$(RV 3 "$E5" 5)" "$DI")" "5"
  eq "S13 aberta no meio recomeça" "$(C "$(RV 3 "$E1" 90)" "$(CQ 3 "$E6" 40)" "$(RV 3 "$E5" 5)" "$DI")" "5"
  eq "S14 cancelada no meio recomeça" "$(C "$(RV 3 "$E1" 90)" "$(VC 3 "$E6" 40)" "$(RV 3 "$E5" 5)" "$DI")" "5"
  eq "S16 a execução que leu diferente e só depois viu cancelada recomeça" "$(C "$(VC 2 "$E1" 90)" "$(CQ 2 "$E6" 40)" "$(VC 2 "$E6" 39)" "$(VC 2 "$E5" 5)" "$DC")" "39"
  eq "S17 diagnóstico no meio recomeça" "$(C "$(VC 2 "$E1" 90)" "$(L 2 diagnostico "$E6" 40)" "$(VC 2 "$E5" 5)" "$DC")" "5"
  eq "S15 situação desconhecida é erro" "$(C "SELECT nfe_leitura_omie_desde($A2,'x')")" "ERROR:  22023"

  # ── saída A: recusas ──
  local V1 V5; V1="$(VC 2 "$E1" 61)"; V5="$(VC 2 "$E5" 0)"
  eq "A1 sem evidência" "$(C "$SR" "SELECT $(EN 2)")" "ERROR:  RCB28"
  eq "A2 evidência só de outra execução" "$(C "$V1" "$SR" "SELECT $(EN 2)")" "ERROR:  RCB28"
  eq "A3 evidência desta execução de outra época" "$(C "$V1" "$V5" "UPDATE nfe_recebimentos SET efetivacao_epoca=efetivacao_epoca+1 WHERE id=$A2" "$SR" "SELECT $(EN 2)")" "ERROR:  RCB28"
  eq "A4 evidência desta execução de outra chave" "$(C "$V1" "$(VC 2 "$E5" 0 N 9)" "$SR" "SELECT $(EN 2)")" "ERROR:  RCB28"
  eq "A5 evidência desta execução de outro recebimento" "$(C "$V1" "$(VC 2 "$E5" 0 N '' 1)" "$SR" "SELECT $(EN 2)")" "ERROR:  RCB28"
  eq "A6 uma leitura só" "$(C "$V5" "$SR" "SELECT $(EN 2)")" "ERROR:  RCB34"
  eq "A7 59 minutos" "$(C "$(VC 2 "$E1" 59)" "$V5" "$SR" "SELECT $(EN 2)")" "ERROR:  RCB34"
  eq "A8 desmentida no meio" "$(C "$V1" "$(CQ 2 "$E6" 30)" "$V5" "$SR" "SELECT $(EN 2)")" "ERROR:  RCB34"
  eq "A9 autor employee" "$(C "$V1" "$V5" "$SR" "SELECT $(EN 2 "$STAFF")")" "ERROR:  RCB25"
  eq "A10 justificativa curta" "$(C "$V1" "$V5" "$SR" "SELECT $(EN 2 '' '' 'ok')")" "ERROR:  22023"
  eq "A11 status pendente" "$(C "$(VC 7 "$E1" 61)" "$(VC 7 "$E5" 0)" "$SR" "SELECT $(EN 7)")" "ERROR:  RCB26"
  eq "A12 status efetivado" "$(C "$V1" "$V5" "UPDATE nfe_recebimentos SET status='efetivado' WHERE id=$A2" "$SR" "SELECT $(EN 2)")" "ERROR:  RCB26"
  eq "A13 pedido há 29 min" "$(C "$(VC 3 "$E1" 61)" "$(VC 3 "$E5" 0)" "$SEM_TRG" "UPDATE nfe_efetivacao_tentativas SET created_at=clock_timestamp()-interval '29 minutes' WHERE nfe_recebimento_id=$A3 AND operacao='alterar_recebimento'" "$COM_TRG" "$SR" "SELECT $(EN 3)")" "ERROR:  RCB27"
  eq "A14 lock alheio" "$(C "$V1" "$V5" "$SR" "SELECT coalesce($(EN 2 '' '' '' "now()")::text,'nulo')")" "nulo"
  eq "A15 época alheia" "$(C "$V1" "$V5" "$SR" "SELECT coalesce($(EN 2 '' '' '' '' "$(EP "$A2")+1")::text,'nulo')")" "nulo"
  eq "A16 lock há 8 min" "$(C "$V1" "$V5" "UPDATE nfe_recebimentos SET efetivacao_lock_at=clock_timestamp()-interval '8 minutes' WHERE id=$A2" "$SR" "SELECT coalesce($(EN 2)::text,'nulo')")" "nulo"

  # ── saída A: efeito ──
  local W1 W5; W1="$(VC 1 "$E1" 61 S)"; W5="$(VC 1 "$E5" 0 S)"
  local FIM="SELECT status||':'||(cancelada_encerrada_em IS NOT NULL)||':'||(efetivado_at IS NULL)||':'||(confirmacao_intencao_id IS NULL)||':'||(efetivacao_erro IS NULL) FROM nfe_recebimentos WHERE id="
  eq "E1 conferida sem pedido encerra" "$(C "$V1" "$V5" "$SR" "SELECT $(EN 2)" "$PGR" "$FIM$A2")" "descartado:true:true:true:true"
  eq "E2 armada encerra e desarma" "$(C "$W1" "$W5" "$SR" "SELECT $(EN 1)" "$PGR" "$FIM$A1")" "descartado:true:true:true:true"
  eq "E11 recebida e cancelada, na ordem em que a edge grava, encerra" "$(C "$(RV 1 "$E1" 62)" "$W1" "$(RV 1 "$E5" 1)" "$W5" "$SR" "SELECT $(EN 1)" "$PGR" "$FIM$A1")" "descartado:true:true:true:true"
  eq "E3 confirmação encerrada, despacho solto" "$(C "$W1" "$W5" "$(VOO 1 '1 minute' 'clock_timestamp()')" "$SR" "SELECT $(EN 1)" "$PGR" "SELECT estado||':'||(resolvida_em IS NOT NULL)||':'||(despacho IS NULL AND request_id IS NULL AND despachado_em IS NULL AND consumido_em IS NULL) FROM nfe_confirmacao WHERE nfe_recebimento_id=$A1")" "encerrada:true:true"
  eq "E4 rastro: recebida e Concluir enviado" "$(C "$W1" "$W5" "$SR" "SELECT (r->>'recebida_no_omie')||':'||(r->>'concluir_enviado') FROM (SELECT $(EN 1) r) x")" "true:true"
  eq "E5 sem rastro na que o app não pediu" "$(C "$V1" "$V5" "$SR" "SELECT (r->>'recebida_no_omie')||':'||(r->>'concluir_enviado') FROM (SELECT $(EN 2) r) x")" "false:false"
  eq "E6 recebida vista antes entra no rastro" "$(C "$(RV 2 "$E6" 200)" "$V1" "$V5" "$SR" "SELECT r->>'recebida_no_omie' FROM (SELECT $(EN 2) r) x")" "true"
  eq "E7 ledger: quem, por quê e de onde" "$(C "$V1" "$V5" "$SR" "SELECT $(EN 2)" "$PGR" "SELECT executado_por||':'||(detalhe->>'justificativa'='$JUST')||':'||(detalhe->>'status_anterior')||':'||(detalhe->>'evidencia_id' = (SELECT id::text FROM nfe_efetivacao_tentativas WHERE operacao='omie_cancelada_vista' AND execucao_id='$E5')) FROM nfe_efetivacao_tentativas WHERE operacao='encerrada_cancelada'")" "$MASTER:true:conferido:true"
  eq "E8 observação preservada e acrescida" "$(C "UPDATE nfe_recebimentos SET observacoes='nota antiga' WHERE id=$A2" "$V1" "$V5" "$SR" "SELECT $(EN 2)" "$PGR" "SELECT observacoes ~ E'^nota antiga\nCancelada no Omie, encerrada em [0-9/]{10} [0-9:]{5}: $JUST\$' FROM nfe_recebimentos WHERE id=$A2")" "t"
  eq "E9 reserva não pega mais" "$(C "$V1" "$V5" "$SR" "SELECT $(EN 2)" "$(SOLTA 2)" "SELECT coalesce(reservar_efetivacao_nfe($A2, clock_timestamp(), clock_timestamp())::text,'nulo')")" "nulo"
  eq "E10 segundo encerramento" "$(C "$V1" "$V5" "$SR" "SELECT $(EN 2)" "SELECT $(EN 2)")" "ERROR:  RCB26"

  # ── saída B ──
  local R1 R5; R1="$(RV 3 "$E1" 61)"; R5="$(RV 3 "$E5" 0)"
  eq "I1 sem ciência" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 "$FALTA" false)")" "ERROR:  RCB29"
  eq "I2 pela versão de 11, igual a hoje" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 "$FALTA")")" "ERROR:  RCB29"
  eq "I3 primeira leitura incompleta" "$(C "$R5" "$SR" "SELECT $(AC 3 "$FALTA" true)")" "ERROR:  RCB34"
  eq "I4 segunda da mesma execução" "$(C "$(RV 3 "$E5" 5)" "$R5" "$SR" "SELECT $(AC 3 "$FALTA" true)")" "ERROR:  RCB34"
  eq "I5 59 minutos" "$(C "$(RV 3 "$E1" 59)" "$R5" "$SR" "SELECT $(AC 3 "$FALTA" true)")" "ERROR:  RCB34"
  eq "I6 completa no meio" "$(C "$R1" "$(RV 3 "$E6" 30 false)" "$R5" "$SR" "SELECT $(AC 3 "$FALTA" true)")" "ERROR:  RCB34"
  eq "I7 a edge disse completa, a régua diz incompleta" "$(C "$R1" "$(RV 3 "$E5" 0 false)" "$SR" "SELECT $(AC 3 "$FALTA" true)")" "ERROR:  RCB28"
  eq "I8 a edge disse incompleta, a régua diz completa" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 "$DIF" true)")" "ERROR:  RCB28"
  eq "I9 autor employee" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 "$FALTA" true '' '' "$STAFF")")" "ERROR:  RCB25"
  eq "I10 ciência nula" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 "$FALTA" NULL::boolean)")" "ERROR:  22023"
  local G="SELECT leitura_incompleta||':'||(itens->0->'lido'->>'codigoLocalEstoque' IS NULL)||':'||(itens->0->'pedido'->>'codigo_local_estoque')||':'||jsonb_array_length(itens->0->'inconclusivos')||':'||jsonb_array_length(itens->0->'diferencas') FROM nfe_divergencia_aceita WHERE nfe_recebimento_id=$A3"
  eq "J1 aceita com o ausente nulo" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 "$FALTA" true)" "$PGR" "$G")" "true:true:777:1:0"
  eq "J2 diferença provada e campo ausente" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 "$MISTA" true)" "$PGR" "$G")" "true:true:777:1:1"
  eq "J3 lista vazia grava o pedido com lido nulo" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 '' true '' "'[]'::jsonb")" "$PGR" "SELECT jsonb_array_length(itens)||':'||(itens->0->'lido')::text||':'||(itens->0->'pedido'->>'nQtdeRecebida')||':'||(itens->0->>'nSequencia') FROM nfe_divergencia_aceita WHERE nfe_recebimento_id=$A3")" "1:null:5:1"
  eq "J4 estado final e ledger" "$(C "$R1" "$R5" "$SR" "SELECT $(AC 3 "$FALTA" true)" "$PGR" "SELECT n.status||':'||(n.efetivado_at=n.divergencia_aceita_em)||':'||(t.detalhe->>'leitura_incompleta')||':'||jsonb_array_length(t.detalhe->'inconclusivos') FROM nfe_recebimentos n JOIN nfe_efetivacao_tentativas t ON t.nfe_recebimento_id=n.id AND t.operacao='divergencia_aceita' WHERE n.id=$A3")" "efetivado:true:true:1"
  eq "J5 armada também aceita" "$(C "$(RV 1 "$E1" 61)" "$(RV 1 "$E5" 0)" "$SR" "SELECT $(AC 1 "$FALTA" true)->>'status'")" "efetivado"
  eq "I11 cancelada na mesma chamada não aceita" "$(C "$(VC 3 "$E5" 0 S)" "$(RV 3 "$E5" 0 false)" "$SR" "SELECT $(AC 3 "$DIF")")" "ERROR:  RCB28"
  # Leitura completa: o caminho de antes, pelas duas versões.
  local K5; K5="$(RV 3 "$E5" 0 false)"
  for o in "11|" "12 sem ciência|false" "12 com ciência|true"; do
    l="${o%%|*}"; a="${o#*|}"
    eq "K1 completa e diferente ($l)" "$(C "$K5" "$SR" "SELECT (r->>'status')||':'||(r->>'leitura_incompleta')||':'||(r->>'concluir_sem_desfecho') FROM (SELECT $(AC 3 "$DIF" "$a") r) x")" "efetivado:false:true"
    eq "K2 completa e igual ($l)" "$(C "$K5" "$SR" "SELECT $(AC 3 '{}' "$a")")" "ERROR:  RCB33"
    eq "K3 impressão de outros números ($l)" "$(C "$K5" "$SR" "SELECT $(AC 3 "$DIF" "$a" "$IMP2")")" "ERROR:  RCB28"
  done
  eq "K4 evidência da v2.7, sem a marca" "$(C "$(L 3 omie_recebida_vista "$E5" 0 "{\"impressao\":\"$IMP\"}")" "$SR" "SELECT $(AC 3 "$DIF")->>'status'")" "efetivado"
  eq "K5 aceite completo registra a marca falsa" "$(C "$K5" "$SR" "SELECT $(AC 3 "$DIF")" "$PGR" "SELECT leitura_incompleta FROM nfe_divergencia_aceita")" "f"

  # ── guardas ──
  local ENC2=("$V1" "$V5" "$SR" "SELECT $(EN 2)")
  eq "G1 marca não se forja" "$(C "$SR" "UPDATE nfe_recebimentos SET cancelada_encerrada_em=now() WHERE id=$A6")" "ERROR:  REC25"
  eq "G2 marca não se apaga" "$(C "${ENC2[@]}" "UPDATE nfe_recebimentos SET cancelada_encerrada_em=NULL WHERE id=$A2")" "ERROR:  REC25"
  eq "G3 encerrada não sai do estado final" "$(C "${ENC2[@]}" "UPDATE nfe_recebimentos SET status='efetivado' WHERE id=$A2")" "ERROR:  REC25"
  eq "G4 encerrada não ganha efetivado_at" "$(C "${ENC2[@]}" "UPDATE nfe_recebimentos SET efetivado_at=now() WHERE id=$A2")" "ERROR:  REC25"
  eq "G5 NF não nasce encerrada" "$(C "$SR" "INSERT INTO nfe_recebimentos (warehouse_id,numero_nfe,chave_acesso,cnpj_emitente,cancelada_encerrada_em) SELECT warehouse_id,'1','x','y',now() FROM nfe_recebimentos WHERE id=$A2")" "ERROR:  REC25"
  eq "G6 a edge ainda solta o lock" "$(C "${ENC2[@]}" "$(SOLTA 2)" "SELECT efetivacao_lock_at IS NULL FROM nfe_recebimentos WHERE id=$A2")" "t"
  eq "G7 encerramento direto no ledger" "$(C "$SR" "$(L 2 encerrada_cancelada "$E5" 0)")" "ERROR:  RCB05"
  eq "G8 a edge grava a evidência" "$(C "$SR" "$V5" "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE operacao='omie_cancelada_vista'")" "1"
  eq "G9 evidência imutável" "$(C "$V5" "$SR" "UPDATE nfe_efetivacao_tentativas SET sucesso=false WHERE operacao='omie_cancelada_vista'")" "ERROR:  REC27"
  eq "G10 encerramento imutável" "$(C "${ENC2[@]}" "UPDATE nfe_efetivacao_tentativas SET sucesso=false WHERE operacao='encerrada_cancelada'")" "ERROR:  REC27"
  local PEN; PEN="$(L 2 consulta_pendente "$E5" 0)"
  eq "G11 a edge v2.7 não vê as linhas novas" "$(C "$PEN" "$SR" "$(ESTADO "$A2")"):$(C "$PEN" "$V1" "$V5" "$(L 2 encerrada_cancelada "$E6" 9)" "$SR" "$(ESTADO "$A2")")" "1:1"

  # ── acesso ──
  for o in authenticated anon; do
    eq "X1 $o não encerra" "$(C "SET LOCAL ROLE $o" "SELECT encerrar_nfe_cancelada_omie(NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL)")" "ERROR:  42501"
    eq "X2 $o não aceita" "$(C "SET LOCAL ROLE $o" "SELECT aceitar_divergencia_recebimento_nfe(NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL)")" "ERROR:  42501"
    eq "X3 $o não consulta a persistência" "$(C "SET LOCAL ROLE $o" "SELECT nfe_leitura_omie_desde(NULL,NULL)")" "ERROR:  42501"
  done

  # ── PRÉ ──
  P -q -c "DO \$d\$ BEGIN EXECUTE replace(pg_get_functiondef('nfe_efetivacao_guarda_insert'::regproc), 'encerrada_cancelada', 'encerrada_x'); END \$d\$"
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M1 reaplicar sobre corpo posterior aborta" "$l:$(grep -c 'PRE FALHOU: corpo vivo de public.nfe_efetivacao_guarda_insert' "$WORK/pre.log" || true)" "abortou:1"
  pg dropdb "$DBN"; pg createdb -T $SEM_CORANTE "$DBN"
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M2 antes da migration do corante aborta" "$l:$(grep -c 'PRE FALHOU: aplique antes db/2026-12-24-tint' "$WORK/pre.log" || true)" "abortou:1"
  pg dropdb "$DBN"; pg createdb -T $MODELO "$DBN"
  P -q -c "ALTER TABLE nfe_recebimentos ADD COLUMN cancelada_encerrada_em timestamptz" -c "UPDATE nfe_recebimentos SET cancelada_encerrada_em=now() WHERE id=$A2"
  aplica "$1" > "$WORK/pre.log" 2>&1 && l=aplicou || l=abortou
  eq "M3 marca sem registro no ledger aborta" "$l:$(grep -c 'PRE FALHOU: há NF marcada' "$WORK/pre.log" || true)" "abortou:1"
  pg dropdb "$DBN"
  echo "FIM $PASS OK / $FAIL FAIL"
}

if [ "$FALSIFICAR" = 0 ]; then
  prova "$SAIDA" "saída para NF travada" p0
  echo "RESULTADO ($LC_ALL): $PASS OK / $FAIL FAIL"
  [ "$FAIL" -eq 0 ]; exit
fi

# ── falsificação: controle verde na MESMA invocação; cada sabotagem derruba os asserts nomeados ──
RAIZW="$WORK"; V=0; F=0; N=0
SEM_MD5='s/IF v_md5 IS NULL OR v_md5 NOT IN \(r\.predecessor, r\.propria\) THEN/IF v_md5 IS NULL THEN/; s/IF v_md5 IS DISTINCT FROM r\.md5 THEN/IF false THEN/;'
# <nome>:<asserts que TÊM de cair, todos>. B0 = a própria migration aborta, pela PÓS.
SABOTAGENS="
desde_chave:S6
desde_receb:S7
desde_interr:S3,S4,S8,A8,S11,S13
desde_mesma:S2,S5,S10
desde_ordem:S16
desde_juntas:S5,E11
desde_recebido:S18
desde_diag:S17
desde_falha:S9
desde_completa:S12
a_posse:A14
a_epoca:A15
a_idade_lock:A16
a_autor:A9
a_status:A11,A12,E10
a_espera:A13
a_execucao:A2
a_ev_epoca:A3
a_ev_chave:A4
a_ev_receb:A5
a_60:A6,A7,A8
a_60_menos:A7
a_desarma:E2
a_confirmacao:E3
a_rastro:E4,E5
a_obs:E8
b_ciencia:I1,I2
b_concorda:I7,I8
b_cancelada:I11
b_60:I3,I4,I5,I6
b_lista:J3
b_marca:J1
b_igual:K2
b_involucro:I2
b_default:B0
g_marca:G1,G2,G5
g_final:G3,G4
g_ledger:G7
g_imut_ev:G9
g_imut_enc:G10
x_acl:B0
pre_md5:M1
pre_corante:M2
pre_marca:M3
"
sabota() { # <nome da lista> <perl -0> [mantém md5]
  local arq="$RAIZW/sab-$1.sql"
  N=$((N+1)); perl -0pe "$2" "$SAIDA" > "$arq"
  cmp -s "$arq" "$SAIDA" && { echo "SABOTAGEM $1 não mudou o arquivo"; F=$((F+1)); return 0; }
  [ -n "${3:-}" ] || perl -0pi -e "$SEM_MD5" "$arq"
}
EN_='(FUNCTION public\.encerrar_nfe_cancelada_omie\(.*?'; AC_='(FUNCTION public\.aceitar_divergencia_recebimento_nfe\(.*?'
sabota desde_chave    "s/t\.detalhe ->> 'chave' = n\.chave_acesso AND //"
sabota desde_receb    "s/ AND t\.detalhe ->> 'nIdReceb' = n\.omie_id_receb::text, false/, false/"
sabota desde_interr   "s/l\.created_at > coalesce\(i\.em, '-infinity'::timestamptz\)/true/"
sabota desde_mesma    "s/(WHERE NOT l\.evidencia\n       AND \()NOT EXISTS/\$1true OR NOT EXISTS/"
sabota desde_ordem    "s/AND \(e\.created_at <= l\.created_at\n/AND (true\n/"
sabota desde_juntas   "s/OR \(p_situacao = 'cancelada' AND l\.operacao = 'omie_recebida_vista' AND e\.recebido\)//"
sabota desde_recebido "s/ AND e\.recebido\)/)/"
sabota desde_diag     "s/'consultar', 'diagnostico', /'consultar', /"
sabota desde_falha    "s/ AND t\.sucesso IS TRUE\n       AND t\.operacao IN \('consultar'/\n       AND t.operacao IN ('consultar'/"
sabota desde_completa "s/ OR \(p_situacao = 'incompleta' AND l\.operacao <> 'consultar'\)//"
sabota a_posse        "s/${EN_}) AND n\.efetivacao_lock_at = p_lock_ts/\$1/s"
sabota a_epoca        "s/${EN_}) AND n\.efetivacao_epoca = p_epoca/\$1/s"
sabota a_idade_lock   "s/${EN_}) OR p_lock_ts < clock_timestamp\(\) - interval '7 minutes'/\$1/s"
sabota a_autor        "s/${EN_}) AND u\.role = 'master'::public\.app_role/\$1/s"
sabota a_status       "s/v_nfe\.status NOT IN \('conferido', 'falha_efetivacao', 'efetivacao_parcial'\)/false/"
sabota a_espera       "s/${EN_})interval '30 minutes'/\$1interval '5 minutes'/s"
sabota a_execucao     "s/${EN_})t\.execucao_id = p_execucao_id AND /\$1/s"
sabota a_ev_epoca     "s/${EN_}) AND t\.epoca = p_epoca/\$1/s"
sabota a_ev_chave     "s/${EN_})t\.detalhe ->> 'chave' = v_nfe\.chave_acesso AND /\$1/s"
sabota a_ev_receb     "s/ AND t\.detalhe ->> 'nIdReceb' = v_nfe\.omie_id_receb::text\n   ORDER/\n   ORDER/"
sabota a_60           "s/${EN_})v_desde > clock_timestamp\(\) - interval '60 minutes'/\$1false/s"
sabota a_60_menos     "s/${EN_})interval '60 minutes'/\$1interval '50 minutes'/s"
sabota a_desarma      "s/, confirmacao_intencao_id = NULL//"
sabota a_confirmacao  "s/WHERE nfe_recebimento_id = p_nfe_id AND estado IN/WHERE false AND estado IN/"
sabota a_rastro       "s/'recebida_no_omie', v_recebida, 'concluir_enviado', v_concluir\);/'recebida_no_omie', NOT v_recebida, 'concluir_enviado', NOT v_concluir);/"
sabota a_obs          "s/concat_ws\(E'\\\\n', nullif\(btrim\(observacoes\), ''\),/concat_ws(E'\\\\n', NULL,/"
sabota b_ciencia      "s/IF v_incompleta AND NOT p_ciente_incompleta THEN/IF false THEN/"
sabota b_concorda     "s/ AND coalesce\(t\.detalhe -> 'leitura_incompleta' = 'true'::jsonb, false\) = v_incompleta//"
sabota b_cancelada    "s/t\.operacao = 'omie_cancelada_vista' AND t\.sucesso IS TRUE\n                AND t\.execucao_id = p_execucao_id\) THEN/false) THEN/"
sabota b_60           "s/${AC_})v_desde > clock_timestamp\(\) - interval '60 minutes'/\$1false/s"
sabota b_lista        "s/IF NOT \(v_conf ->> 'integro'\)::boolean THEN\n      SELECT/IF false THEN\n      SELECT/"
sabota b_marca        "s/v_sem_desfecho, p_versao, v_incompleta\);/v_sem_desfecho, p_versao, false);/"
sabota b_igual        "s/ELSIF jsonb_array_length\(v_conf -> 'diferencas'\) = 0 THEN/ELSIF false THEN/"
sabota b_involucro    "s/p_executado_por, p_versao, false\)/p_executado_por, p_versao, true)/"
sabota b_default      "s/p_ciente_incompleta boolean\)\n/p_ciente_incompleta boolean DEFAULT false)\n/"
sabota g_marca        "s/IF \(TG_OP = 'INSERT' AND NEW\.cancelada_encerrada_em IS NOT NULL\)\n     OR \(TG_OP = 'UPDATE' AND NEW\.cancelada_encerrada_em IS DISTINCT FROM OLD\.cancelada_encerrada_em\)/IF false/"
sabota g_final        "s/AND OLD\.cancelada_encerrada_em IS NOT NULL\n/AND false\n/"
sabota g_ledger       "s/IF NEW\.operacao = 'encerrada_cancelada' THEN/IF false THEN/"
sabota g_imut_ev      "s/, 'omie_cancelada_vista', 'encerrada_cancelada'\]/, 'encerrada_cancelada']/"
sabota g_imut_enc     "s/, 'omie_cancelada_vista', 'encerrada_cancelada'\]/, 'omie_cancelada_vista']/"
sabota x_acl          "s/EXECUTE format\('REVOKE ALL ON FUNCTION %s FROM PUBLIC', v_assinatura\);//"
sabota pre_md5        "s/v_md5 NOT IN \(r\.predecessor, r\.propria\)/false/" mantem
sabota pre_corante    "s/RAISE EXCEPTION 'PRE FALHOU: aplique antes db\/2026-12-24-tint/RAISE NOTICE 'PRE FALHOU: aplique antes db\/2026-12-24-tint/"
sabota pre_marca      "s/RAISE EXCEPTION 'PRE FALHOU: há NF marcada/RAISE NOTICE 'PRE FALHOU: há NF marcada/"

( prova "$SAIDA" "CONTROLE" ctl ) > "$RAIZW/ctl.log" 2>&1 &
i=1
for arq in "$RAIZW"/sab-*.sql; do
  nome="$(basename "$arq" .sql)"; nome="${nome#sab-}"
  ( prova "$RAIZW/sab-$nome.sql" "SABOTAGEM $nome" "s$i" ) > "$RAIZW/sab-$nome.log" 2>&1 &
  i=$((i+1)); [ $((i % 6)) -eq 0 ] && wait
done
wait
if grep -q '^FIM [0-9]* OK / 0 FAIL' "$RAIZW/ctl.log"; then echo "CONTROLE verde: $(tail -1 "$RAIZW/ctl.log")"
else echo "CONTROLE vermelho"; grep FAIL "$RAIZW/ctl.log" || tail -5 "$RAIZW/ctl.log"; F=$((F+1)); fi
for par in $SABOTAGENS; do
  nome="${par%%:*}"; alvos="${par#*:}"
  [ -f "$RAIZW/sab-$nome.log" ] || { echo "INFRA: '$nome' está na lista e não rodou"; exit 3; }
  log="$RAIZW/sab-$nome.log"; falta=""
  grep -q '^FIM ' "$log" || falta="não terminou"
  # A guarda da própria migration (POS) é o alvo quando o assert é o B0; nas demais ela TEM de aplicar.
  [ "$alvos" = B0 ] || grep -q '^  OK   B0' "$log" || falta="$falta não aplicou"
  for a in ${alvos//,/ }; do grep -qE "^  FAIL $a( |$)" "$log" || falta="$falta $a verde"; done
  if [ "$alvos" = B0 ] && ! grep -q '^  FAIL B0.*POS FALHOU' "$log"; then falta="$falta B0 caiu por outro motivo"; fi
  if [ -z "$falta" ]; then V=$((V+1)); echo "  vermelha $nome ($alvos)"; else F=$((F+1)); echo "  SEM DENTE $nome:$falta"; grep FAIL "$log" | head -4 || true; fi
done
echo "locale: $LC_ALL · $N sabotagens"; echo "SABOTAGENS: $V vermelhas / $F falhas"
[ "$F" -eq 0 ] && [ "$V" -eq "$N" ]
