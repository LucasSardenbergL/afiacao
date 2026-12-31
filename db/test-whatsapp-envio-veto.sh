#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — o veto do PARAR colado no POST (texto livre e template já reservado).
# Migration sob prova: 20261231220000_whatsapp_envio_veto.sql, sobre as REAIS do canal (setup e utilitários lidos de
# db/test-whatsapp-vinculo-escolhido.sh, que lê os do motor, para não divergir).
# Rode: bash db/test-whatsapp-envio-veto.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-envio-veto.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGPORT_TEST="${PGPORT_TEST:-5497}"
BASE_VIN="$REPO_ROOT/db/test-whatsapp-vinculo-escolhido.sh"
BASE_MOTOR="$REPO_ROOT/db/test-whatsapp-disparo-rota.sh"
trecho() { # trecho <marcador inicial> <marcador final>: linhas do 1º ao anterior ao 2º, exigindo os dois
  local a b; a=$(grep -nF -- "$1" "$BASE_VIN" | head -1 | cut -d: -f1); b=$(grep -nF -- "$2" "$BASE_VIN" | head -1 | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || { echo "❌ setup: marcador ausente em $BASE_VIN" >&2; exit 1; }
  sed -n "${a},$((b - 1))p" "$BASE_VIN" | grep -v '^REPO_ROOT='; }
T1="$(mktemp /tmp/setup-veto1.XXXXXX)"; T2="$(mktemp /tmp/setup-veto2.XXXXXX)"
trecho 'MOTOR=' 'echo "── ZONA A' > "$T1"
trecho '# a base do motor não conhece a trilha' '# ── cenário comum' > "$T2"
# wbr (webhook bruto, sem registro) e reg (a edge registrando), de um só lugar
for f in wbr reg; do
  [ "$(grep -c "^$f() {" "$BASE_MOTOR")" = 1 ] || { echo "❌ setup: $f() ausente em $BASE_MOTOR" >&2; exit 1; }
  sed -n "/^$f() {/,/}\$/p" "$BASE_MOTOR" >> "$T2"
done
# shellcheck disable=SC1090
. "$T1"
P -q -1 -f "$NOVA" > "$SAB/pre.log" 2>&1 || { bad "A0 a migration da escolha não aplicou"; exit 1; }
P -q -1 -f "$REPO_ROOT/supabase/migrations/20261224140000_whatsapp_escolha_e_aceite_na_linha.sql" > "$SAB/pre2.log" 2>&1 \
  || { bad "A0b a migration da linha não aplicou"; exit 1; }
# shellcheck disable=SC1090
. "$T2"
rm -f "$T1" "$T2"

MIGV="$REPO_ROOT/supabase/migrations/20261231220000_whatsapp_envio_veto.sql"
VET="public.whatsapp_envio_veto(uuid,uuid)"
corpo() { q "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$VET'::regprocedure"; }

# soloptout <chave>: o que a whatsapp-send conferia ANTES — alguma conversa do telefone em opt_out?
soloptout() { q "SELECT EXISTS (SELECT 1 FROM public.whatsapp_conversations WHERE phone_key = ANY (private.whatsapp_consentimento_variantes('$1')) AND opt_in_status = 'opt_out')::text"; }
echo "── ZONA R — reprodução: o que o código atual deixa passar"
base; wbr r1 553799990001 PARAR
eq "R1 PARAR no bruto sem registro: opt_out não sabe, a pendência sabe" "$(soloptout "$K1")|$(q "SELECT public.whatsapp_inbound_pendencia('$K1')")" "false|parada_sem_fato"
tem "R2 a edge (service_role) não executa a pendência: precisa de uma porta" "$(comorole service_role "SELECT public.whatsapp_inbound_pendencia('$K1')")" "42501"

echo "── ZONA A — aplicação"
q "CREATE FUNCTION public.whatsapp_envio_veto(p_conversa uuid, p_envio uuid DEFAULT NULL) RETURNS text LANGUAGE sql AS 'SELECT ''livre''::text'" >/dev/null
if P -q -1 -f "$MIGV" > "$SAB/g.log" 2>&1; then bad "A1 PRE não pegou corpo alheio"
else tem "A1 PRE aborta com corpo alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU: corpo alheio"; fi
q "DROP FUNCTION $VET" >/dev/null
if P -q -1 -f "$MIGV" > "$SAB/n.log" 2>&1; then ok "A2 migration aplica (PRE + função + PÓS)"
else bad "A2 migration falhou: $(grep -m5 -E 'ERROR|FALHOU' "$SAB/n.log")"; exit 1; fi
CERTO="$(corpo)"
if P -q -1 -f "$MIGV" > "$SAB/n2.log" 2>&1; then ok "A3 re-aplicação idempotente"
else bad "A3 re-aplicação falhou: $(head -c 600 "$SAB/n2.log")"; fi

ENV_ID() { q "SELECT id FROM public.whatsapp_template_sends WHERE dedupe_key = '$1'"; }
# veto <chave da conversa> [dedupe do envio] — como a edge: service_role
veto() { local e=NULL; [ -z "${2:-}" ] || e="'$(ENV_ID "$2")'"
  Pq -c "SET ROLE service_role;" -c "SELECT public.whatsapp_envio_veto($(q "SELECT quote_literal(id) FROM public.whatsapp_conversations WHERE phone_key = '$1'"), $e)" | tail -1; }
# prop: C1 com proposta manual RESERVADA (linha 'queued'), pronta para o POST
prop() { base; PROP="$(dk "$C1")"; eq "$1 (reserva)" "$(tpl "$PROP" "$K1" "+55$K1" proposta "$S")" "reservado"; }
K1B=37999990001   # K1 com o 9: outra conversa, o MESMO telefone para o veto (que é largo)

cenarios() {
  echo "  ── texto livre"
  base
  eq "L1 sem parada ⇒ livre" "$(veto "$K1")" "livre"
  wbr v1 553799990001 PARAR
  eq "L2 PARAR no bruto, registro falhou ⇒ vetado" "$(veto "$K1")" "parada_sem_fato"
  reg v1 553799990001 PARAR >/dev/null
  eq "L3 registrado ⇒ opt_out" "$(veto "$K1")" "opt_out"
  base; q "INSERT INTO public.whatsapp_conversations (phone_key, opt_in_status) VALUES ('$K1B', 'opt_out')" >/dev/null
  eq "L4 opt_out na outra variante do número ⇒ vetado" "$(veto "$K1")" "opt_out"
  eq "L5 e o telefone de outro cliente segue livre" "$(veto "$K2")" "livre"
  base; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 98888-7777')" >/dev/null; wbr v2 5537988887777 PARAR
  eq "L6 parada em aberto de OUTRO telefone do cliente ⇒ vetado" "$(veto "$K1")" "parada_sem_fato_cliente"
  base; q "UPDATE public.whatsapp_disparo_rota_config SET inbound_reconciliado_em = NULL" >/dev/null
  eq "L7 inbound não reconciliado ⇒ vetado" "$(veto "$K1")" "inbound_nao_reconciliado"
  base; q "INSERT INTO public.whatsapp_conversations (phone_key, opt_in_status) VALUES ('+351912345678', 'unknown')" >/dev/null
  eq "L8 número estrangeiro sem parada ⇒ livre" "$(veto '+351912345678')" "livre"
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '+351912345678'" >/dev/null
  eq "L9 e em opt_out ⇒ vetado" "$(veto '+351912345678')" "opt_out"

  echo "  ── proposta: o que muda ENTRE a reserva e o POST"
  prop "P1a"
  eq "P1 nada mudou ⇒ livre" "$(veto "$K1" "$PROP")" "livre"
  wbr v3 553799990001 PARAR
  eq "P2 PARAR no bruto ⇒ vetado" "$(veto "$K1" "$PROP")" "parada_sem_fato"
  prop "P3a"; reg v4 553799990001 PARAR >/dev/null
  eq "P3 PARAR registrado ⇒ vetado" "$(veto "$K1" "$PROP")" "opt_out"
  prop "P4a"; q "UPDATE public.whatsapp_conversations SET customer_user_id = '$C1', opt_in_status = 'opt_out' WHERE phone_key = '$K3'" >/dev/null
  eq "P4 opt_out em outro telefone do cliente ⇒ vetado" "$(veto "$K1" "$PROP")" "opt_out_cliente"
  prop "P5a"; q "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, registrado_por, motivo, customer_user_id)
     VALUES ('ofertas', '$K1', now(), 'staff', '$S', 'pediu por telefone', '$C1')" >/dev/null
  eq "P5 parada registrada pelo atendimento ⇒ vetado" "$(veto "$K1" "$PROP")" "sem_consentimento_ofertas"
  prop "P6a"; q "UPDATE public.whatsapp_conversations SET customer_user_id = '$C2' WHERE phone_key = '$K1'" >/dev/null
  eq "P6 a conversa trocou de cliente ⇒ vetado" "$(veto "$K1" "$PROP")" "conversa_divergente"
  base; resv "$C1" >/dev/null; PROP="$(dk "$C1")"; motor_final "$C1" >/dev/null
  eq "P7 proposta do motor, nada mudou ⇒ livre" "$(q "SELECT count(*) FROM public.whatsapp_template_sends")|$(veto "$K1" "$PROP")" "1|livre"

  echo "  ── aviso de pedido e manual"
  base; local st; st="$(stp 901)"
  eq "S1a (reserva)" "$(tpl "$st" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido)" "reservado"
  eq "S1 nada mudou ⇒ livre" "$(veto "$K2" "$st")" "livre"
  q "UPDATE public.sales_orders SET status = 'cancelado' WHERE omie_pedido_id = 901" >/dev/null
  eq "S2 o pedido deixou de estar faturado ⇒ vetado" "$(veto "$K2" "$st")" "pedido_sem_cliente"
  q "UPDATE public.sales_orders SET status = 'faturado' WHERE omie_pedido_id = 901" >/dev/null; reg v5 553799990002 PARAR >/dev/null
  eq "S3 PARAR registrado ⇒ vetado" "$(veto "$K2" "$st")" "opt_out"
  base; st="$(stp 902)"; tpl "$st" "$K2" "+55$K2" status_pedido NULL colacor_status_pedido >/dev/null
  q "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, evento_em, origem, registrado_por, motivo)
     VALUES ('status_pedido', '$K2', now(), 'staff', '$S', 'pediu por telefone')" >/dev/null
  eq "S4 parada registrada pelo atendimento ⇒ vetado" "$(veto "$K2" "$st")" "sem_consentimento_status"
  base; q "INSERT INTO public.whatsapp_template_sends (conversation_id, phone_e164, dedupe_key, status, origem, body_params) VALUES ($(conv "$K1"), '+55$K1', 'm1', 'queued', 'manual', '[]')" >/dev/null
  eq "M1 manual, nada mudou ⇒ livre" "$(veto "$K1" m1)" "livre"
  reg v6 553799990001 PARAR >/dev/null
  eq "M2 manual, PARAR registrado ⇒ vetado" "$(veto "$K1" m1)" "opt_out"

  echo "  ── fail-closed e acesso"
  eq "F1 envio de outra conversa não vale" "$(veto "$K2" m1)" "envio_inexistente"
  eq "F2 conversa inexistente ou nula" "$(q "SELECT public.whatsapp_envio_veto('$X') || '|' || public.whatsapp_envio_veto(NULL)")" "conversa_inexistente|conversa_inexistente"
  tem "F3 o app não executa" "$(como "$S" "SELECT public.whatsapp_envio_veto('$X')")" "42501"
  tem "F4 anon não executa" "$(comorole anon "SELECT public.whatsapp_envio_veto('$X')")" "42501"
}
echo "── ZONA B — cenários"
cenarios

echo "── ZONA H — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
q "SELECT pg_get_functiondef('$VET'::regprocedure) || ';'" > "$SAB/certos.sql"
restaura() { P -q -f "$SAB/certos.sql" >/dev/null; eq "  restaurado ($1)" "$(corpo)" "$CERTO"; }
roda_quieto() {
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), do setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; VERMELHOS=""; cenarios >/dev/null; ROSTO="${VERMELHOS#|}"; PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0
}
# exige EXATAMENTE os vermelhos declarados: a menos = não discrimina; a mais = caiu por outro motivo
sabota() { roda_quieto
  if [ "$ROSTO" = "$2" ]; then ok "$1 fica VERMELHO exatamente em $2"
  else bad "$1 — vermelhos esperados [$2], vieram [${ROSTO:-nenhum}]"; fi; restaura "${1%% *}"; }
restaura "controle"; roda_quieto
[ -z "$ROSTO" ] || { echo "❌ controle vermelho em $ROSTO: a falsificação não roda"; exit 1; }
ok "H0 controle: sem sabotagem, nenhum cenário vermelho"
alheio "$VET" "IF p_envio IS NULL THEN
    RETURN COALESCE(public.whatsapp_reserva_gate_destino(v_chave, p_conversa, NULL, true), 'livre');" "IF p_envio IS NULL THEN
    RETURN 'livre';"
sabota "H1 texto livre sem gate" "L2|L3|L4|L6|L7|L9"
alheio "$VET" "IF p_envio IS NULL THEN
    RETURN COALESCE(public.whatsapp_reserva_gate_destino(v_chave, p_conversa, NULL, true), 'livre');" "IF p_envio IS NULL THEN
    RETURN COALESCE(public.whatsapp_reserva_gate_destino(v_chave, p_conversa, NULL, false), 'livre');"
sabota "H2 texto livre só com a pendência, sem opt_out" "L3|L4|L9"
alheio "$VET" "public.whatsapp_reserva_veto_final('ofertas', p_conversa, v_chave, v_cli, false, pg_catalog.clock_timestamp()), 'livre');" "'livre');"
sabota "H3 proposta só com o gate da linha (sem aceite nem veto do cliente)" "P4|P5|P6"
alheio "$VET" "public.whatsapp_reserva_veto_final('status_pedido', p_conversa, v_chave, v_cli, false, pg_catalog.clock_timestamp()), 'livre');" "'livre');"
sabota "H4 aviso de pedido sem o aceite" "S4"
alheio "$VET" "public.whatsapp_reserva_gate_destino(v_chave, p_conversa, v_cli, true),
                    public.whatsapp_reserva_veto_final('ofertas'" "public.whatsapp_reserva_veto_final('ofertas'"
sabota "H9 proposta: PARAR sairia como falta de aceite" "P3"
alheio "$VET" "public.whatsapp_reserva_gate_destino(v_chave, p_conversa, v_cli, true),
                    public.whatsapp_reserva_veto_final('status_pedido'" "public.whatsapp_reserva_veto_final('status_pedido'"
sabota "H10 aviso: PARAR sairia como falta de aceite" "S3"
alheio "$VET" "IF v_cli IS NULL OR v_chave IS NULL THEN RETURN 'pedido_sem_cliente'; END IF;" "IF v_cli IS NULL THEN RETURN 'livre'; END IF;"
sabota "H5 pedido que mudou passaria" "S2"
alheio "$VET" "AND t.conversation_id = p_conversa" ""
sabota "H6 envio de outra conversa aceito" "F1"
alheio "$VET" "IF NOT FOUND THEN RETURN 'conversa_inexistente'; END IF;" ""
sabota "H7 conversa inexistente sem ramo próprio" "F2"
q "GRANT EXECUTE ON FUNCTION $VET TO authenticated, anon" >/dev/null
roda_quieto
if [ "$ROSTO" = "F3|F4" ]; then ok "H8 EXECUTE aberto fica VERMELHO exatamente em F3|F4"; else bad "H8 — vieram [${ROSTO:-nenhum}]"; fi
q "REVOKE EXECUTE ON FUNCTION $VET FROM authenticated, anon" >/dev/null
cenarios   # controle verde na mesma invocação

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_ENVIO_VETO_OK"
[ "$FAIL" -eq 0 ]
