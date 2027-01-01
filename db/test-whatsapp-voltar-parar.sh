#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — VOLTAR reabre só o próprio telefone; PARAR cobre todos os clientes congelados na chegada.
# Migration sob prova: 20270101190000_whatsapp_voltar_parar_linha.sql, sobre as REAIS do canal (o setup é lido de
# db/test-whatsapp-escolha-na-linha.sh, como na prova da linha dividida).
# Rode: bash db/test-whatsapp-voltar-parar.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 ; em paralelo: PGPORT_TEST=<porta> FATIA=<i> FATIAS=<n>
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGPORT_TEST="${PGPORT_TEST:-5499}"
ESCOLHA="$REPO_ROOT/db/test-whatsapp-escolha-na-linha.sh"
BASE_MOTOR="$REPO_ROOT/db/test-whatsapp-disparo-rota.sh"
FIM=$(grep -n '^cenarios() {' "$ESCOLHA" | head -1 | cut -d: -f1)
[ -n "$FIM" ] || { echo "❌ setup: marcador ausente em $ESCOLHA" >&2; exit 1; }
[ "$(grep -c '^wbr() {' "$BASE_MOTOR")" = 1 ] || { echo "❌ setup: wbr() ausente em $BASE_MOTOR" >&2; exit 1; }
T0="$(mktemp /tmp/setup-voltar.XXXXXX)"
sed -n "1,$((FIM - 1))p" "$ESCOLHA" | grep -v '^REPO_ROOT=' > "$T0"
sed -n '/^wbr() {/,/}$/p' "$BASE_MOTOR" >> "$T0"   # webhook bruto gravado, sem registro (o 503)
# shellcheck disable=SC1090
. "$T0"
rm -f "$T0"
P -q -1 -f "$REPO_ROOT/supabase/migrations/20261224190000_whatsapp_linha_dividida.sql" > "$SAB/pre3.log" 2>&1 \
  || { bad "A0 a migration da linha dividida não aplicou"; exit 1; }

# shellcheck disable=SC2153  # SAB e K1/K9/C1... vêm do setup carregado acima
VOLTAR="$REPO_ROOT/supabase/migrations/20270101190000_whatsapp_voltar_parar_linha.sql"
DES="private.whatsapp_parada_descobertos(text,text[],uuid[])"
COB="private.whatsapp_parada_cobrir(text,text,uuid[])"
corpos() { q "SELECT string_agg(md5(p.prosrc), '|' ORDER BY p.oid::regprocedure::text) FROM pg_proc p WHERE p.oid IN (to_regprocedure('$INB'), to_regprocedure('$DES'), to_regprocedure('$COB'))"; }

S6L=37961234567; S6C=3761234567           # série 6, com e sem o 9: podem ser dois telefones
P1=37999990011; P2=37999990012; P3=37999990013   # o telefone PRÓPRIO de C1/C2/C3, onde cada um aceitou
# msg <id> <chave> <texto> [idade]: a edge registrando
msg() { q "SELECT resultado FROM public.whatsapp_inbound_registrar('$1', '55$2', 'text', '$3', NULL, now() - interval '${4:-1 second}', 'x', true)"; }
# passa: uma hora se passou desde tudo o que já aconteceu (o VOLTAR só vale escrito depois do corte)
passa() { q "SET session_replication_role = replica;
  UPDATE public.whatsapp_consentimento_revogacoes SET evento_em = evento_em - interval '1 hour';
  UPDATE public.whatsapp_messages SET wa_timestamp = wa_timestamp - interval '1 hour', created_at = created_at - interval '1 hour', reabertura_em = reabertura_em - interval '1 hour';
  UPDATE public.whatsapp_inbound_paradas SET recebido_em = recebido_em - interval '1 hour', resolvida_em = resolvida_em - interval '1 hour'" >/dev/null; }
st() { q "SELECT COALESCE((SELECT opt_in_status FROM public.whatsapp_conversations WHERE phone_key = '$1'), 'sem conversa')"; }
gate() { q "SELECT COALESCE(public.whatsapp_reserva_gate_destino('$1', (SELECT id FROM public.whatsapp_conversations WHERE phone_key = '$1'), NULL, true), 'livre')"; }
aceites() { q "SELECT count(*) FROM public.whatsapp_consentimentos WHERE phone_key = '$1' AND finalidade = 'ofertas' AND revogado_em IS NULL"; }
abertas() { q "SELECT count(*) FROM public.whatsapp_inbound_paradas WHERE resolvida_em IS NULL"; }
fatos() { q "SELECT count(*) FROM public.whatsapp_consentimento_revogacoes WHERE finalidade = 'ofertas'"; }
# ninguem: dois telefones da série 6 sem cadastro nenhum, cada um com a própria conversa
ninguem() { linha; q "UPDATE public.profiles SET phone = NULL" >/dev/null; msg "a-$1" "$S6L" 'bom dia' >/dev/null; msg "b-$1" "$S6C" 'bom dia' >/dev/null; }
# congela <msg>: C1, C2 e C3 ligados a K9 quando o PARAR chega; o registro falha (503) e os três vínculos são desfeitos.
# Cada um aceitou OFERTAS no próprio telefone.
ligados() { linha; q "UPDATE public.profiles SET phone = '(37) 99999-0001'" >/dev/null; aceite "$C1" "$P1"; aceite "$C2" "$P2"; aceite "$C3" "$P3"; }
desliga() { q "UPDATE public.profiles SET phone = NULL" >/dev/null; }
congela() { ligados; wbr "$1" "55$K9" PARAR; desliga; }
ficha() { if aceite "$1" "$2" 2> "$SAB/ficha.log"; then echo aceita; elif grep -q 'aceite anterior à última revogação' "$SAB/ficha.log"; then echo recusada; else echo "outro erro"; fi; }
tres() { echo "$(vig "$P1" "'$C1'")|$(vig "$P2" "'$C2'")|$(vig "$P3" "'$C3'")"; }

# espera <chave sql da trava>: laço que só termina quando OUTRA sessão está na fila dessa trava; grava se viu
esperando() { echo "DO \$d\$ BEGIN FOR i IN 1..200 LOOP
  EXIT WHEN EXISTS (SELECT 1 FROM pg_locks l, (SELECT hashtextextended($1, 0) AS k) h WHERE l.locktype = 'advisory' AND NOT l.granted
    AND (h.k >> 32) & 4294967295 = l.classid::bigint AND h.k & 4294967295 = l.objid::bigint);
  IF i = 200 THEN RAISE EXCEPTION 'ninguem esperou'; END IF;
  PERFORM pg_sleep(0.05); END LOOP; END \$d\$;"; }
presa() { for _ in $(seq 1 100); do
    [ "$(q "SELECT count(*) FROM pg_locks l, (SELECT hashtextextended($1, 0) AS k) h WHERE l.locktype = 'advisory' AND l.granted = ${2:-true}
            AND (h.k >> 32) & 4294967295 = l.classid::bigint AND h.k & 4294967295 = l.objid::bigint")" != 0 ] && return 0; sleep 0.05; done; return 1; }
sqlmsg() { echo "SELECT resultado FROM public.whatsapp_inbound_registrar('$1', '55$2', 'text', '$3', NULL, now(), 'x', true);"; }
# cruza <trava da linha> <chave A> <texto A> <chave B> <texto B>: A em voo (não confirmada); B chega por outra sessão e tem
# de esperar; A confirma. Ecoa "<A confirmou tendo visto B esperar>"
cruza() {
  local p1 p2 r=ok
  P -q -c "BEGIN; $(sqlmsg "cr1-$2" "$2" "$3") $(esperando "$1") COMMIT" > "$SAB/cr1.log" 2>&1 & p1=$!
  presa "$1" || r="a 1a sessao nao travou"
  P -q -c "$(sqlmsg "cr2-$4" "$4" "$5")" > "$SAB/cr2.log" 2>&1 & p2=$!
  wait "$p1" || r="a 1a sessao falhou: $(grep -m1 ERROR "$SAB/cr1.log")"; wait "$p2" || r="a 2a sessao falhou"
  echo "$r"
}

cenarios() {
  echo "  ── VOLTAR"
  ninguem v1; msg v1 "$S6L" PARAR >/dev/null; passa
  eq "V1 série 6: PARAR num telefone para os dois (veto largo)" "$(st "$S6L")|$(st "$S6C")" "opt_out|opt_out"
  msg v1b "$S6C" VOLTAR >/dev/null
  eq "V2 VOLTAR do outro telefone não reabre quem pediu PARAR" "$(st "$S6L")|$(st "$S6C")" "opt_out|opt_in"
  eq "V3 e o veto segue largo: nenhum dos dois recebe" "$(gate "$S6L")|$(gate "$S6C")" "opt_out|opt_out"
  passa; msg v1c "$S6L" OFERTAS >/dev/null
  eq "V4 OFERTAS em quem pediu PARAR não vira aceite por causa do VOLTAR alheio" "$(aceites "$S6L")" "0"
  msg v1d "$S6L" VOLTAR >/dev/null
  passa; msg v1e "$S6C" VOLTAR >/dev/null
  eq "V5 cada um com o próprio VOLTAR: os dois reabrem" "$(st "$S6L")|$(st "$S6C")|$(gate "$S6L")|$(gate "$S6C")" "opt_in|opt_in|livre|livre"
  ninguem v6; msg v6 "$S6L" PARAR >/dev/null; passa; msg v6b "$S6C" VOLTAR >/dev/null; passa
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'unknown' WHERE phone_key = '$S6L'" >/dev/null
  msg v6c "$S6L" OFERTAS >/dev/null
  eq "V6 nem com a conversa fora de opt_out: a reabertura do outro telefone não conta" "$(aceites "$S6L")" "0"
  linha; q "UPDATE public.profiles SET phone = NULL" >/dev/null; msg v7 "$S6L" PARAR >/dev/null; passa; msg v7b "$S6L" VOLTAR >/dev/null
  eq "V7 legítimo, série 6: quem pediu PARAR volta pelo próprio telefone" "$(st "$S6L")|$(gate "$S6L")" "opt_in|livre"
  passa; msg v7c "$S6L" OFERTAS >/dev/null
  eq "V7b e aceita OFERTAS de novo" "$(aceites "$S6L")" "1"
  linha; q "UPDATE public.profiles SET phone = NULL" >/dev/null
  msg v8 "$K9" 'bom dia' >/dev/null; msg v8a "$K1" 'bom dia' >/dev/null; msg v8b "$K9" PARAR >/dev/null; passa; msg v8c "$K1" VOLTAR >/dev/null
  eq "V8 legítimo, série 9: é o mesmo celular, VOLTAR sem o 9 reabre os dois" "$(st "$K9")|$(st "$K1")|$(gate "$K9")" "opt_in|opt_in|livre"
  passa; msg v8d "$K9" OFERTAS >/dev/null
  eq "V8b e o OFERTAS com o 9 vale depois do VOLTAR sem o 9" "$(aceites "$K9")" "1"
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('v9', '33987654321', 'text', 'PARAR', NULL, now(), 'x', true)" >/dev/null; passa
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('v9b', '33987654321', 'text', 'VOLTAR', NULL, now(), 'x', true)" >/dev/null
  eq "V9 legítimo, estrangeiro: VOLTAR reabre" "$(st +33987654321)" "opt_in"
  ninguem v10; aceite NULL "$S6L"; msg v10 "$S6C" PARAR >/dev/null
  eq "V10 PARAR sem o 9 continua derrubando o aceite com o 9" "$(aceites "$S6L")|$(st "$S6L")" "0|opt_out"

  echo "  ── PARAR com vários clientes congelados"
  congela p1; msg p1 "$K9" PARAR >/dev/null
  eq "P1 os três param, cada um no próprio telefone" "$(tres)" "false|false|false"
  eq "P2 e a parada se resolve" "$(abertas)" "0"
  eq "P3 ficha antiga lançada depois é recusada para os três" "$(ficha "$C1" "$P1")|$(ficha "$C2" "$P2")|$(ficha "$C3" "$P3")" "recusada|recusada|recusada"
  passa; msg p1v "$K9" VOLTAR >/dev/null
  eq "P4 reentrega depois do VOLTAR não refaz a parada" "$(fatos)|$(msg p1 "$K9" PARAR)|$(st "$K9")|$(fatos)" "3|duplicata|opt_in|3"
  linha; desliga; aceite "$C1" "$P1"; aceite "$C2" "$P2"; aceite "$C3" "$P3"; msg p5 "$K9" PARAR >/dev/null
  q "UPDATE public.profiles SET phone = '(37) 99999-0001'" >/dev/null; wbr p5 "55$K9" PARAR; desliga; msg p5 "$K9" PARAR >/dev/null
  eq "P5 registrada antes de congelar: a reentrega cobre os três e só então resolve" "$(tres)|$(abertas)" "false|false|false|0"
  linha; desliga; aceite "$C1" "$P1"; aceite "$C3" "$P3"; msg p5b "$K9" PARAR >/dev/null; passa; msg p5v "$K9" VOLTAR >/dev/null
  aceite "$C2" "$P2" "now() - interval '1 minute'"
  q "UPDATE public.profiles SET phone = '(37) 99999-0001'" >/dev/null; wbr p5b "55$K9" PARAR; desliga; msg p5b "$K9" PARAR >/dev/null
  eq "P5b e não desfaz o VOLTAR nem o aceite dados depois daquele PARAR" "$(tres)|$(abertas)|$(gate "$K9")" "false|true|false|0|livre"
  passa; msg p5o "$K9" OFERTAS >/dev/null
  eq "P5c e o OFERTAS depois daquele VOLTAR vale" "$(aceites "$K9")" "1"
  congela p6
  q "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, customer_user_id, evento_em, origem, wa_message_id) VALUES ('ofertas', '$K9', '$C1', now() - interval '2 hours', 'inbound_parar', 'p6:cliente:$C3')" >/dev/null
  msg p6 "$K9" PARAR >/dev/null
  eq "P6 se um não pôde ser coberto, a parada NÃO consta como resolvida e ele segue vetado" \
     "$(abertas)|$(q "SELECT public.whatsapp_inbound_pendencia_cliente('$C3')")" "1|parada_sem_fato_cliente"
  msg p6 "$K9" PARAR >/dev/null
  eq "P6b nem a reentrega a dá por resolvida" "$(abertas)" "1"
  congela p6c
  q "INSERT INTO public.whatsapp_consentimento_revogacoes (finalidade, phone_key, customer_user_id, evento_em, origem, wa_message_id) VALUES ('ofertas', '$K9', '$C3', now() - interval '2 hours', 'inbound_parar', 'p6c:cliente:$C3')" >/dev/null
  msg p6c "$K9" PARAR >/dev/null
  eq "P6c fato mais antigo que esta parada não conta como cobertura dela" "$(abertas)|$(vig "$P3" "'$C3'")" "1|true"
  linha; q "UPDATE public.profiles SET phone = CASE WHEN user_id = '$C1' THEN '(37) 99999-0001' END" >/dev/null; aceite "$C1" "$P1"
  wbr p7 "55$K9" PARAR; desliga; msg p7 "$K9" PARAR >/dev/null
  eq "P7 legítimo: um só congelado segue com um fato só" "$(vig "$P1" "'$C1'")|$(fatos)|$(abertas)" "false|1|0"
  ligados; wbr p8 "55$K9" PARAR; msg p8 "$K9" PARAR >/dev/null
  eq "P8 legítimo: vínculos intactos, o fato alcança todos sozinho" "$(tres)|$(fatos)|$(abertas)" "false|false|false|1|0"
  ligados; q "INSERT INTO public.whatsapp_conversations (phone_key, phone_e164, customer_user_id, status) VALUES ('$K1', '+55$K1', '$C3', 'aberta')" >/dev/null
  wbr p9 "55$K9" PARAR; desliga; msg p9 "$K9" PARAR >/dev/null; passa; msg p9b "$K9" VOLTAR >/dev/null
  P9="$(fatos)|$(st "$K9")|$(st "$K1")|$(abertas)"; passa; msg p9c "$K1" VOLTAR >/dev/null
  eq "P9 opção B intacta: o VOLTAR, por qualquer das duas, não reabre a conversa de quem o fato principal não cobriu" "$P9|$(st "$K1")" "3|opt_in|opt_out|0|opt_out"
  q "UPDATE public.whatsapp_conversations SET customer_user_id = NULL WHERE phone_key = '$K1'" >/dev/null
  eq "P10 e corrigir o cliente daquela conversa não devolve o aceite dele" "$(tres)" "false|false|false"

  echo "  ── sessões concorrentes"
  linha; desliga; msg c1 "$K9" 'bom dia' >/dev/null; msg c1b "$K1" 'bom dia' >/dev/null
  eq "C1 PARAR em voo, VOLTAR pela outra variante espera: fica parado" "$(cruza "'whatsapp_inbound:$K1'" "$K9" PARAR "$K1" VOLTAR)|$(st "$K9")|$(st "$K1")" "ok|opt_out|opt_out"
  linha; desliga; msg c2 "$K9" 'bom dia' >/dev/null; msg c2b "$K1" PARAR >/dev/null; passa
  eq "C2 VOLTAR em voo, PARAR espera e vence" "$(cruza "'whatsapp_inbound:$K1'" "$K9" VOLTAR "$K1" PARAR)|$(st "$K9")|$(st "$K1")" "ok|opt_out|opt_out"
  ninguem c3
  eq "C3 série 6: PARAR de um e VOLTAR do outro ao mesmo tempo não liberam ninguém" \
     "$(cruza "'whatsapp_inbound:$S6C'" "$S6L" PARAR "$S6C" VOLTAR)|$(st "$S6L")|$(gate "$S6L")|$(gate "$S6C")" "ok|opt_out|opt_out|opt_out"
  congela c4
  eq "C4 aceite de um congelado gravado enquanto a parada esperava o cliente: a parada ganha" "$(na_espera "$C2" "$P2" c4)|$(tres)" "ok|false|false|false"
  ligados; wbr c5 "55$K9" PARAR; q "UPDATE public.profiles SET phone = NULL WHERE user_id <> '$C3'" >/dev/null
  eq "C5 os clientes são travados em ordem: esperando o 2º, o 3º ainda está livre" "$(ordem c5)|$(tres)" "ok|livre|false|false|false"
  ligados; desliga; msg c7 "$K9" PARAR >/dev/null
  q "UPDATE public.profiles SET phone = '(37) 99999-0001' WHERE user_id = '$C3'" >/dev/null; wbr c7 "55$K9" PARAR
  q "UPDATE public.profiles SET phone = CASE WHEN user_id = '$C2' THEN '(37) 99999-0001' END" >/dev/null
  eq "C7 na reentrega também: esperando o cliente atual do telefone, o congelado ainda está livre" "$(ordem c7)|$(vig "$P3" "'$C3'")|$(abertas)" "ok|livre|false|0"
  ligados; q "UPDATE public.profiles SET phone = NULL WHERE user_id <> '$C1'" >/dev/null
  eq "C6 bruto que confirma no meio do registro: a parada fica aberta e a reentrega cobre" \
     "$(bruto_no_meio)|$(abertas)|$(msg c6 "$K9" PARAR)|$(abertas)|$(tres)" "ok|1|duplicata|0|false|true|false"
}
# a parada (sem bruto ainda) espera o cliente C1; nesse meio-tempo o bruto dela congela C1 e C3, e C3 é desvinculado
# shellcheck disable=SC2329  # q() é chamada por dentro de wbr(): aqui ela só devolve o SQL
sqlwbr() { ( q() { echo "$1;" >&3; }; wbr "$@" ) 3>&1; }
bruto_no_meio() {
  local p1 p2 r=ok
  P -q -c "BEGIN; SELECT private.whatsapp_consentimento_travar('ofertas', NULL, '$C1'); $(esperando "'wa_consentimento:cli:ofertas:$C1'")
    UPDATE public.profiles SET phone = '(37) 99999-0001' WHERE user_id = '$C3'; $(sqlwbr c6 "55$K9" PARAR)
    UPDATE public.profiles SET phone = NULL WHERE user_id = '$C3'; COMMIT" > "$SAB/bm1.log" 2>&1 & p1=$!
  presa "'wa_consentimento:cli:ofertas:$C1'" || r="a 1a sessao nao travou"
  P -q -c "$(sqlmsg c6 "$K9" PARAR)" > "$SAB/bm2.log" 2>&1 & p2=$!
  wait "$p1" || r="a 1a sessao falhou: $(grep -m1 ERROR "$SAB/bm1.log")"; wait "$p2" || r="a parada falhou"; echo "$r"
}
# na_espera <cliente> <telefone> <msg>: outra sessão segura o CLIENTE e, com a parada já na fila, grava um aceite dele e confirma
na_espera() {
  local p1 p2 r=ok
  P -q -c "BEGIN; SELECT private.whatsapp_consentimento_travar('ofertas', NULL, '$1'); $(esperando "'wa_consentimento:cli:ofertas:$1'")
    UPDATE public.whatsapp_consentimentos SET revogado_em = clock_timestamp(), revogado_por = '$S', revogacao_origem = 'substituicao', revogacao_motivo = 'renovado por aceite posterior' WHERE customer_user_id = '$1' AND revogado_em IS NULL;
    INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem)
    VALUES ('$1', 'ofertas', '+55$2', 'ficha assinada pelo cliente', now(), '$S', 'staff'); COMMIT" > "$SAB/ne1.log" 2>&1 & p1=$!
  presa "'wa_consentimento:cli:ofertas:$1'" || r="a 1a sessao nao travou"
  P -q -c "$(sqlmsg "$3" "$K9" PARAR)" > "$SAB/ne2.log" 2>&1 & p2=$!
  wait "$p1" || r="a 1a sessao falhou: $(grep -m1 ERROR "$SAB/ne1.log")"; wait "$p2" || r="a parada falhou"; echo "$r"
}
# ordem <msg>: outra sessão segura C2; a parada tem de esperar por ele sem já ter pego C3
ordem() {
  local p1 p2 r=ok livre
  PGAPPNAME=segura P -q -c "BEGIN; SELECT private.whatsapp_consentimento_travar('ofertas', NULL, '$C2'); SELECT pg_sleep(60)" >/dev/null 2>&1 & p1=$!
  presa "'wa_consentimento:cli:ofertas:$C2'" || r="a 1a sessao nao travou"
  P -q -c "$(sqlmsg "$1" "$K9" PARAR)" > "$SAB/or.log" 2>&1 & p2=$!
  presa "'wa_consentimento:cli:ofertas:$C2'" false || r="a parada nao esperou"
  livre="$(q "SELECT CASE WHEN pg_try_advisory_lock(hashtextextended('wa_consentimento:cli:ofertas:$C3', 0)) THEN 'livre' ELSE 'preso' END")"
  q "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'segura'" >/dev/null
  wait "$p1" 2>/dev/null || true; wait "$p2" || r="a parada falhou"; echo "$r|$livre"
}
roda_quieto() {
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), do setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; VERMELHOS=""; cenarios >/dev/null; ROSTO="${VERMELHOS#|}"; PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0
}

echo "── ZONA R — reprodução: o corpo que está em produção, nos mesmos cenários"
eq "R0 o corpo de partida é o de produção" "$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$INB'::regprocedure")" "dc9420e3a78b72a2281f0b46359c26ec"
roda_quieto
eq "R1 só os defeitos ficam vermelhos (os legítimos e o veto já passavam)" "$ROSTO" "V2|V3|V4|V6|P1|P3|P4|P5|P5b|P5c|P6|P6b|P6c|P9|P10|C4|C5|C7|C6"

echo "── ZONA A — aplicação"
acl() { q "SELECT proacl::text FROM pg_proc WHERE oid = '$INB'::regprocedure"; }
ACL0="$(acl)"
alheio "$INB" "v_agora := clock_timestamp();" "v_agora := clock_timestamp(); -- alheio"
if P -q -1 -f "$VOLTAR" > "$SAB/v.log" 2>&1; then bad "A1 PRE não pegou corpo alheio"
else tem "A1 PRE aborta com corpo alheio vivo" "$(cat "$SAB/v.log")" "PRE FALHOU"; fi
eq "A1b e nada ficou para trás" "$(q "SELECT to_regprocedure('$DES') IS NULL")" "t"
alheio "$INB" "v_agora := clock_timestamp(); -- alheio" "v_agora := clock_timestamp();"
if P -q -1 -f "$VOLTAR" > "$SAB/v1.log" 2>&1; then ok "A2 migration aplica (trava + PRE + objetos + PÓS)"
else bad "A2 migration falhou: $(grep -m5 -E 'ERROR|FALHOU' "$SAB/v1.log")"; exit 1; fi
CERTO="$(corpos)"
if P -q -1 -f "$VOLTAR" > "$SAB/v2.log" 2>&1; then ok "A3 re-aplicação idempotente"
else bad "A3 re-aplicação falhou: $(head -c 600 "$SAB/v2.log")"; fi
eq "A4 o ACL do registrar é o mesmo de antes" "$(acl)" "$ACL0"
eq "A5 as funções novas são internas" "$(q "SELECT concat_ws('|', has_function_privilege('anon','$DES','EXECUTE'), has_function_privilege('authenticated','$DES','EXECUTE'), has_function_privilege('service_role','$DES','EXECUTE'), has_function_privilege('anon','$COB','EXECUTE'), has_function_privilege('authenticated','$COB','EXECUTE'), has_function_privilege('service_role','$COB','EXECUTE'))")" "f|f|f|f|f|f"

echo "── ZONA B — cenários"
cenarios

echo "── ZONA H — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
for f in "$INB" "$DES" "$COB"; do q "SELECT pg_get_functiondef('$f'::regprocedure) || ';'"; done > "$SAB/certos.sql"
restaura() { P -q -f "$SAB/certos.sql" >/dev/null; eq "  restaurado ($1)" "$(corpos)" "$CERTO"; }
FATIA="${FATIA:-0}"; FATIAS="${FATIAS:-1}"
# Em cadeia, de propósito: o P6b relê a parada que o P6 (sob H6) já resolveu. Com a cobertura falsa do H12 a parada se resolve, e por isso o P2 segue verde.
# exige EXATAMENTE os vermelhos declarados: a menos = não discrimina; a mais = caiu por outro motivo
NFALS=0
sabota() { NFALS=$((NFALS + 1))
  if [ $((NFALS % FATIAS)) -ne "$FATIA" ]; then restaura "${1%% *} fora desta fatia"; return 0; fi
  roda_quieto
  if [ "$ROSTO" = "$2" ]; then ok "$1 fica VERMELHO exatamente em $2"
  else bad "$1 — vermelhos esperados [$2], vieram [${ROSTO:-nenhum}]"; fi; restaura "${1%% *}"; }
restaura "controle"; roda_quieto
[ -z "$ROSTO" ] || { echo "❌ controle vermelho em $ROSTO: a falsificação não roda"; exit 1; }
ok "H0 controle: sem sabotagem, nenhum cenário vermelho"
alheio "$INB" "WHERE c.id = ANY (v_convs_provadas) AND c.id <> v_conv.id" "WHERE c.id = ANY (v_convs) AND c.id <> v_conv.id"
sabota "H1 VOLTAR reabre a leitura larga" "V2|V3"
alheio "$INB" "WHERE m.conversation_id = ANY (v_convs_provadas))" "WHERE m.conversation_id = ANY (v_convs))"
sabota "H2 a hora da reabertura vem do outro telefone" "V6"
alheio "$INB" "ANY (private.whatsapp_linha_provada(v_chave)) ORDER BY c.id);" "ANY (ARRAY[v_chave]) ORDER BY c.id);"
sabota "H3 VOLTAR estreito demais (só a chave exata)" "V8|V8b"
alheio "$INB" "WHERE c.id = ANY (v_convs) AND c.id <> v_conv.id;" "WHERE c.id = ANY (v_convs) AND c.phone_key = ANY (private.whatsapp_linha_provada(v_chave)) AND c.id <> v_conv.id;"
sabota "H4 PARAR estreitado junto com o VOLTAR" "V1|V10"
alheio "$INB" "PERFORM private.whatsapp_parada_cobrir(p_wa_message_id, v_chave, public.whatsapp_vinculos_largos(v_chave) || v_congelado);" ""
sabota "H5 sem o fato de cada cliente que sobra" "P1|P2|P3|P4|P9|P10|C4|C5"
alheio "$INB" "(NOT v_br OR cardinality(" "(true OR cardinality("
sabota "H6 resolve a parada sem conferir os congelados" "P6|P6b|P6c|C6"
alheio "$INB" "PERFORM private.whatsapp_parada_cobrir(p_wa_message_id, v_chave, p.alcance)" "PERFORM p.alcance"
sabota "H7 a reentrega não completa os descobertos" "P5|P5b|C7|C6"
alheio "$INB" "AND cardinality(private.whatsapp_parada_descobertos(p_wa_message_id, v_variantes, p.alcance)) = 0;" ";"
sabota "H8 a reentrega resolve sem conferir" "P6b"
q "DO \$x\$ DECLARE d text := pg_get_functiondef('$INB'::regprocedure); BEGIN
  IF (length(d) - length(replace(d, ' AND r.wa_message_id !~ '':cliente:''', ''))) IS DISTINCT FROM 2 * length(' AND r.wa_message_id !~ '':cliente:''') THEN RAISE EXCEPTION 'ancora: precisa 2x'; END IF;
  EXECUTE replace(d, ' AND r.wa_message_id !~ '':cliente:''', ''); END \$x\$" >/dev/null
sabota "H9 o fato extra autorizaria o VOLTAR a reabrir (fura a opção B)" "P9"
alheio "$DES" "AND (r.customer_user_id = u OR u = ANY (r.clientes_alcancados))" ""
sabota "H12 qualquer fato da mensagem contaria como cobertura" "P1|P3|P4|P5|P5b|P6|P6b|P6c|P9|P10|C4|C5|C7|C6"
alheio "$DES" "AND r.evento_em >= (SELECT b.evento_em" "AND r.evento_em IS DISTINCT FROM (SELECT '-infinity'::timestamptz"
sabota "H13 fato antigo contaria como cobertura" "P6c"
alheio "$COB" "u, b.evento_em, 'inbound_parar'" "u, clock_timestamp(), 'inbound_parar'"
sabota "H14 o fato extra vale da reentrega, não do PARAR" "P5b|P5c"
alheio "$COB" "unnest(v_faltam || private.whatsapp_consentimento_clientes_do_telefone(p_chave))" "unnest(v_faltam)"
sabota "H15 o cliente atual do telefone fica para o gatilho, fora de ordem" "C7"
alheio "$INB" "SET resolvida_em = LEAST(clock_timestamp()," "SET resolvida_em = GREATEST(clock_timestamp(),"
sabota "H16 resolvida na hora da reentrega" "P5b|P5c"
alheio "$INB" "PERFORM private.whatsapp_consentimento_travar('ofertas', NULL, s.k)" "PERFORM s.k"
sabota "H10 clientes sem a trava ordenada" "C5"
alheio "$INB" "'whatsapp_inbound:' || (SELECT min(k) FROM unnest(v_variantes) AS k), 0));" "'whatsapp_inbound:' || v_chave, 0));"
sabota "H11 cada variante com a própria trava de linha" "C1|C2|C3"
cenarios   # controle verde na mesma invocação

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL, fatia $FATIA de $FATIAS, $NFALS sabotagens no total)"
[ "$FAIL" -eq 0 ] && echo "PROVA_VOLTAR_PARAR_OK"
[ "$FAIL" -eq 0 ]
