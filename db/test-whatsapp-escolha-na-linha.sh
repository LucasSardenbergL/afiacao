#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — a escolha do cliente e o aceite OFERTAS valem para o mesmo celular com ou sem o 9.
# Migration sob prova: 20261224140000_whatsapp_escolha_e_aceite_na_linha.sql, sobre as REAIS do canal (o setup e os
# utilitários são lidos de db/test-whatsapp-vinculo-escolhido.sh, para não divergir).
# Rode: bash db/test-whatsapp-escolha-na-linha.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-escolha-na-linha.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGPORT_TEST="${PGPORT_TEST:-5495}"
BASE="$REPO_ROOT/db/test-whatsapp-vinculo-escolhido.sh"
trecho() { # trecho <marcador inicial> <marcador final>: linhas do 1º ao anterior ao 2º, exigindo os dois
  local a b; a=$(grep -nF -- "$1" "$BASE" | head -1 | cut -d: -f1); b=$(grep -nF -- "$2" "$BASE" | head -1 | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || { echo "❌ setup: marcador ausente em $BASE" >&2; exit 1; }
  sed -n "${a},$((b - 1))p" "$BASE" | grep -v '^REPO_ROOT='; }
T1="$(mktemp /tmp/setup-linha1.XXXXXX)"; T2="$(mktemp /tmp/setup-linha2.XXXXXX)"
trecho 'MOTOR=' 'echo "── ZONA A' > "$T1"
trecho '# a base do motor não conhece a trilha' 'cenarios() {' > "$T2"
# shellcheck disable=SC1090
. "$T1"
P -q -1 -f "$NOVA" > "$SAB/pre.log" 2>&1 || { bad "A0 a migration da escolha não aplicou"; exit 1; }
# shellcheck disable=SC1090
. "$T2"
rm -f "$T1" "$T2"

LINHA="$REPO_ROOT/supabase/migrations/20261224140000_whatsapp_escolha_e_aceite_na_linha.sql"
VIG="public.whatsapp_consentimento_vigente(text,text,uuid)"
CLI="public.whatsapp_cliente_do_telefone(text)"
INB="public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)"
LIN="private.whatsapp_linha_provada(text)"
corpos() { q "SELECT string_agg(md5(p.prosrc), '|' ORDER BY p.oid::regprocedure::text) FROM pg_proc p WHERE p.oid = ANY (ARRAY['$VIN','$CON','$VIG','$CLI','$INB','$LIN']::regprocedure[])"; }
# em prod só o service_role executa estas três; o PG de teste nasce com o ACL das migrations (conferido pela PÓS)

echo "── ZONA A — aplicação"
alheio "$VIG" "SELECT EXISTS (" "SELECT /* alheio */ EXISTS ("
if P -q -1 -f "$LINHA" > "$SAB/g.log" 2>&1; then bad "A1 PRE não pegou corpo alheio"
else tem "A1 PRE aborta com corpo alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU"; fi
eq "A1b e nada ficou para trás" "$(q "SELECT to_regprocedure('$LIN') IS NULL")" "t"
alheio "$VIG" "SELECT /* alheio */ EXISTS (" "SELECT EXISTS ("
if P -q -1 -f "$LINHA" > "$SAB/n.log" 2>&1; then ok "A2 migration aplica (PRE + objetos + PÓS)"
else bad "A2 migration falhou: $(grep -m5 -E 'ERROR|FALHOU' "$SAB/n.log")"; exit 1; fi
CERTO="$(corpos)"
if P -q -1 -f "$LINHA" > "$SAB/n2.log" 2>&1; then ok "A3 re-aplicação idempotente"
else bad "A3 re-aplicação falhou: $(head -c 600 "$SAB/n2.log")"; fi

K9=37999990001   # K1 (3799990001) com o 9: a MESMA linha
KS="ARRAY['$K9','$K1']"
# linha: C1 e C2 têm no cadastro o celular COM o 9; nenhuma conversa ainda
linha() {
  par
  q "UPDATE public.profiles SET phone = '(37) 99999-0001' WHERE user_id IN ('$C1','$C2');
     DELETE FROM public.whatsapp_conversations" >/dev/null
}
# chega <msg> <chave> <texto> [idade] — mensagem real do inbound, no número que a Meta entregou
NMSG=0
chega() { NMSG=$((NMSG + 1)); q "SELECT resultado FROM public.whatsapp_inbound_registrar('w$NMSG-$RANDOM', '55$1', 'text', '$2', NULL, now() - interval '${3:-60 seconds}', 'x', true)"; }
CONVK() { q "SELECT id FROM public.whatsapp_conversations WHERE phone_key = '$1'"; }
donok() { q "SELECT COALESCE((SELECT COALESCE(customer_user_id::text, 'NULO') FROM public.whatsapp_conversations WHERE phone_key = '$1'), 'sem conversa')"; }
# esc <uid> <chave da conversa> <cliente> <esperado|NULL>
esc() { comoval "$1" "SELECT public.whatsapp_conversa_vincular('$(CONVK "$2")', '$3', $(nul "$4"), $(vistos))"; }
# envelhece: tira a conversa da janela humana de 24 h (o motor não disputa com atendimento)
envelhece() { q "UPDATE public.whatsapp_conversations SET last_inbound_at = now() - interval '3 days'" >/dev/null; }
rotulo() { case "$1" in "$C1") echo C1;; "$C2") echo C2;; *) echo "$1";; esac; }
# conversa nova pelo caminho da send-template (a RPC decide o cliente)
nasce() { q "INSERT INTO public.whatsapp_conversations (phone_key, phone_e164, customer_user_id, status) VALUES ('$1', '+55$1', public.whatsapp_cliente_do_telefone('$1'), 'aberta')" >/dev/null; }

cenarios() {
  echo "  ── a linha provada"
  eq "B1 com e sem o 9 são a mesma linha na série 9; na 6 só a chave exata; fixo só ele" \
     "$(q "SELECT concat_ws(' ', array_length(private.whatsapp_linha_provada('$K9'),1), array_length(private.whatsapp_linha_provada('$K1'),1), array_length(private.whatsapp_linha_provada('37961234567'),1), array_length(private.whatsapp_linha_provada('3761234567'),1), array_length(private.whatsapp_linha_provada('3732220001'),1), cardinality(private.whatsapp_linha_provada(NULL)))")" "2 2 1 1 1 0"

  echo "  ── cliente de cadastro único, WhatsApp sem o 9"
  linha; q "UPDATE public.profiles SET phone = NULL WHERE user_id = '$C1'" >/dev/null; chega "$K1" 'OFERTAS' >/dev/null
  eq "C1 o aceite é do titular mesmo chegando sem o 9" "$(q "SELECT phone_key || '|' || (customer_user_id = '$C2') FROM public.whatsapp_consentimentos WHERE revogado_em IS NULL")" "$K1|true"
  envelhece
  eq "C2 e o motor o reconhece no número do cadastro" "$(resv "$C2" "$KS")" "reservado"
  nasce "$K9"
  eq "C3 até a reserva final" "$(tpl "$(dk "$C2")" "$K9" "+55$K9" proposta NULL)" "reservado"
  eq "C4 status_pedido segue exato" "$(q "SELECT public.whatsapp_consentimento_vigente('+55$K9','status_pedido','$C2')::text")" "false"
  chega "$K9" 'PARAR' '1 second' >/dev/null
  eq "C5 PARAR pela outra variante derruba o aceite" "$(vig "$K1" "'$C2'")|$(vig "$K9" "'$C2'")" "false|false"
  linha; q "UPDATE public.profiles SET phone = NULL WHERE user_id = '$C1';
            UPDATE public.profiles SET phone = '(37) 96123-4567' WHERE user_id = '$C2'" >/dev/null
  aceite "$C2" 3761234567
  eq "C6 série 6: aceite do número curto não autoriza o celular" "$(vig 37961234567 "'$C2'")|$(vig 3761234567 "'$C2'")" "false|true"
  q "TRUNCATE public.whatsapp_consentimentos" >/dev/null; chega 3761234567 'OFERTAS' >/dev/null
  eq "C7 e o OFERTAS do curto é gravado sem virar aceite do dono do celular" "$(q "SELECT count(*) || '|' || count(customer_user_id) FROM public.whatsapp_consentimentos WHERE origem = 'inbound_palavra'")" "1|0"

  echo "  ── número repetido: a escolha vale na linha"
  linha; chega "$K1" 'bom dia' >/dev/null
  eq "D1 número repetido nasce sem cliente" "$(donok "$K1")" "NULO"
  esc "$S" "$K1" "$C2" NULL >/dev/null; chega "$K1" 'OFERTAS' '10 seconds' >/dev/null; envelhece
  eq "D2 OFERTAS depois da escolha é do escolhido" "$(vig "$K9" "'$C2'")|$(vig "$K9" "'$C1'")" "true|false"
  eq "D3 a escolha na conversa sem o 9 libera o motor no número do cadastro" "$(resv "$C2" "$KS")" "reservado"
  nasce "$K9"
  eq "D4 a conversa nova da linha nasce com o escolhido" "$(rotulo "$(donok "$K9")")" "C2"
  eq "D5 e a reserva final autoriza" "$(tpl "$(dk "$C2")" "$K9" "+55$K9" proposta NULL)" "reservado"
  eq "D6 o outro cadastro segue barrado" "$(resv "$C1" "$KS")" "telefone_sem_dono_inequivoco"
  eq "D7 corrigir numa conversa corrige a irmã, cada uma com a própria trilha" \
     "$(esc "$S" "$K1" "$C1" "$C2")|$(rotulo "$(donok "$K1")")|$(rotulo "$(donok "$K9")")|$(q "SELECT count(DISTINCT conversation_id) FROM public.whatsapp_conversa_vinculos WHERE para = '$C1' AND de = '$C2'")" "vinculado|C1|C1|2"
  q "TRUNCATE public.whatsapp_disparo_rota_log" >/dev/null
  eq "D8 e o aceite não vai junto para o corrigido" "$(vig "$K9" "'$C1'")|$(resv "$C1" "$KS")" "false|sem_consentimento_ofertas"

  linha; chega "$K1" 'bom dia' >/dev/null; esc "$S" "$K1" "$C2" NULL >/dev/null
  q "UPDATE public.profiles SET phone = '(37) 99999-0001' WHERE user_id = '$C3'" >/dev/null
  chega "$K1" 'OFERTAS' '10 seconds' >/dev/null
  eq "E1 cadastro novo no número: o OFERTAS volta a ficar sem dono" "$(vig "$K1" "'$C2'")|$(vig "$K1")" "false|true"
  nasce "$K9"
  eq "E2 e a conversa nova nasce sem cliente" "$(donok "$K9")" "NULO"

  linha; chega "$K1" 'bom dia' >/dev/null; chega "$K9" 'bom dia' >/dev/null
  esc "$S" "$K1" "$C2" NULL >/dev/null
  eq "F1 a irmã sem cliente acompanha a escolha" "$(rotulo "$(donok "$K9")")|$(q "SELECT assigned_operator_id FROM public.whatsapp_conversations WHERE phone_key = '$K9'")" "C2|$S"
  linha; chega "$K1" 'bom dia' >/dev/null; chega "$K9" 'bom dia' >/dev/null
  q "UPDATE public.whatsapp_conversations SET customer_user_id = '$C1', opt_in_status = 'opt_out' WHERE phone_key = '$K9'" >/dev/null
  esc "$S" "$K1" "$C2" NULL >/dev/null
  eq "F2 a irmã em opt_out não muda de cliente" "$(rotulo "$(donok "$K9")")" "C1"
  linha; chega "$K1" 'bom dia' >/dev/null; chega "$K9" 'bom dia' >/dev/null
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K9'" >/dev/null
  esc "$S" "$K1" "$C2" NULL >/dev/null
  eq "F3 nem sem cliente: em opt_out ela fica como está" "$(donok "$K9")" "NULO"
  linha; chega "$K1" 'bom dia' >/dev/null; chega "$K9" 'bom dia' >/dev/null
  q "UPDATE public.whatsapp_conversations SET customer_user_id = '$C1' WHERE phone_key = '$K9'" >/dev/null
  esc "$S" "$K1" "$C2" NULL >/dev/null
  eq "F4 a irmã de OUTRO cliente não é tomada, e o motor barra" "$(rotulo "$(donok "$K9")")|$(resv "$C2" "$KS")" "C1|telefone_sem_dono_inequivoco"
  eq "F6 linha dividida entre dois clientes não tem dono para herdar" "$(q "SELECT COALESCE(public.whatsapp_cliente_do_telefone('$K1')::text, 'NULO')")" "NULO"
  nasce 37988880009 2>/dev/null
  eq "F5 número de ninguém nasce sem cliente" "$(donok 37988880009)" "NULO"

  linha; chega "$K1" 'OFERTAS' >/dev/null; chega "$K9" 'bom dia' >/dev/null
  eq "G1 o OFERTAS sem dono guardado na outra chave acompanha a escolha" "$(esc "$S" "$K9" "$C2" NULL)|$(vig "$K9" "'$C2'")|$(vig "$K1")" "vinculado_com_aceite|true|true"

  echo "  ── série 6: a escolha também não atravessa"
  linha; q "UPDATE public.profiles SET phone = '(37) 96123-4567' WHERE user_id IN ('$C1','$C2')" >/dev/null
  chega 3761234567 'bom dia' >/dev/null; chega 37961234567 'bom dia' >/dev/null
  q "SELECT quote_literal(public.whatsapp_vinculos_largos('3761234567')::text) || '::uuid[]'" > "$SAB/v6"
  comoval "$S" "SELECT public.whatsapp_conversa_vincular('$(CONVK 3761234567)', '$C2', NULL, $(cat "$SAB/v6"))" >/dev/null
  eq "S1 a conversa do outro formato não acompanha" "$(rotulo "$(donok 3761234567)")|$(donok 37961234567)" "C2|NULO"
  eq "S2 nem a escolha vale nele" "$(q "SELECT concat_ws('|', public.whatsapp_vinculo_confirmado('3761234567','$C2',$(cat "$SAB/v6")), public.whatsapp_vinculo_confirmado('37961234567','$C2',$(cat "$SAB/v6")))")" "t|f"
  comoval "$S" "SELECT public.whatsapp_conversa_vincular('$(CONVK 37961234567)', '$C1', NULL, $(cat "$SAB/v6"))" >/dev/null 2>&1 || true  # sob sabotagem o banco recusa (WV001); quem julga é o S3
  eq "S3 cada formato tem o seu escolhido" "$(rotulo "$(q "SELECT public.whatsapp_cliente_do_telefone('3761234567')")")|$(rotulo "$(q "SELECT public.whatsapp_cliente_do_telefone('37961234567')")")" "C2|C1"
}
echo "── ZONA B/F — cenários"
cenarios

echo "── ZONA H — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
for f in "$LIN" "$CON" "$VIG" "$CLI" "$VIN" "$INB"; do q "SELECT pg_get_functiondef('$f'::regprocedure) || ';'"; done > "$SAB/certos.sql"
restaura() { P -q -f "$SAB/certos.sql" >/dev/null; eq "  restaurado ($1)" "$(corpos)" "$CERTO"; }
roda_quieto() {
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), do setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; VERMELHOS=""; cenarios >/dev/null; ROSTO="${VERMELHOS#|}"; PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0
}
# Em cadeia, de propósito: conversa sem herança (H4/H5) muda o 'de' da trilha do D7; aceite sem dono (H7) vai para o
# corrigido no D7/D8; irmã parada (H10) barra o corrigido no D8.
# exige EXATAMENTE os vermelhos declarados: a menos = não discrimina; a mais = caiu por outro motivo
sabota() { roda_quieto
  if [ "$ROSTO" = "$2" ]; then ok "$1 fica VERMELHO exatamente em $2"
  else bad "$1 — vermelhos esperados [$2], vieram [${ROSTO:-nenhum}]"; fi; restaura "${1%% *}"; }
restaura "controle"; roda_quieto
[ -z "$ROSTO" ] || { echo "❌ controle vermelho em $ROSTO: a falsificação não roda"; exit 1; }
ok "H0 controle: sem sabotagem, nenhum cenário vermelho"
alheio "$LIN" "IN ('7', '8', '9')" "IN ('6', '7', '8', '9')"
sabota "H1 série 6 tratada como a mesma linha" "B1|C6|C7|S1|S2|S3"
alheio "$VIG" "CASE WHEN p_finalidade = 'ofertas'" "CASE WHEN false"
sabota "H2 aceite só na chave exata" "C2|C3|D2|D3|D5|G1"
alheio "$VIG" "c.customer_user_id = p_customer_user_id)" "true)"
sabota "H3 aceite de outro cliente valeria" "D2|D8|E1"
alheio "$CON" "c.phone_key = ANY (private.whatsapp_linha_provada(p_chave))" "c.phone_key = p_chave"
sabota "H4 escolha só na chave exata" "D3|D4|D5|D7"
alheio "$CLI" "WHEN count(DISTINCT c.customer_user_id) = 1" "WHEN false"
sabota "H5 conversa nova não herda a escolha" "D4|D5|D7|S3"
alheio "$CLI" "AND bool_or(public.whatsapp_vinculo_confirmado(p_chave, c.customer_user_id," "AND bool_or(true OR public.whatsapp_vinculo_confirmado(p_chave, c.customer_user_id,"
sabota "H6 herda escolha vencida" "E2"
alheio "$INB" "AND public.whatsapp_vinculo_confirmado(v_chave, v_conv.customer_user_id, public.whatsapp_vinculos_largos(v_chave))" "AND false"
sabota "H7 OFERTAS depois da escolha sem dono" "D2|D3|D5|D7|D8"
alheio "$INB" "AND public.whatsapp_vinculo_confirmado(v_chave, v_conv.customer_user_id, public.whatsapp_vinculos_largos(v_chave))" ""
sabota "H8 OFERTAS dado ao cliente com escolha vencida" "E1"
alheio "$INB" "WHERE pr.user_id = v_donos[1] AND private.whatsapp_consentimento_chave(pr.phone) = ANY (private.whatsapp_linha_provada(v_chave))" "WHERE pr.user_id = v_donos[1] AND private.whatsapp_consentimento_chave(pr.phone) = v_chave"
sabota "H9 titular único só na chave exata" "C1|C2|C3"
alheio "$VIN" "c.id <> p_conversa AND" "false AND"
sabota "H10 a irmã não acompanha" "D7|D8|F1"
alheio "$VIN" "AND c.opt_in_status IS DISTINCT FROM 'opt_out'" ""
sabota "H11 a irmã em opt_out muda de cliente" "F3"
alheio "$VIN" "AND (c.customer_user_id IS NULL OR c.customer_user_id = v_conv.customer_user_id)" ""
sabota "H12 toma a conversa de outro cliente" "F4|F6"
alheio "$CLI" "count(DISTINCT c.customer_user_id) = 1" "count(DISTINCT c.customer_user_id) >= 1"
sabota "H13 linha dividida teria dono" "F6"
alheio "$VIN" "k.phone_key = ANY (private.whatsapp_linha_provada(v_chave))" "k.phone_key = v_chave"
sabota "H14 aceite sem dono só na chave da conversa" "G1"
alheio "$VIN" "c.phone_key = ANY (private.whatsapp_linha_provada(v_chave))" "c.phone_key = ANY (private.whatsapp_consentimento_variantes(v_chave))"
sabota "H15 série 6: a conversa do outro formato acompanharia" "S1|S2|S3"
alheio "$CON" "private.whatsapp_linha_provada(p_chave)" "private.whatsapp_consentimento_variantes(p_chave)"
sabota "H16 série 6: a escolha valeria no outro formato" "S2"
alheio "$CLI" "c.phone_key = ANY (private.whatsapp_linha_provada(p_chave))" "c.phone_key = ANY (private.whatsapp_consentimento_variantes(p_chave))"
sabota "H17 série 6: o outro formato contaria na herança" "S3"
cenarios   # controle verde na mesma invocação

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_ESCOLHA_NA_LINHA_OK"
[ "$FAIL" -eq 0 ]
