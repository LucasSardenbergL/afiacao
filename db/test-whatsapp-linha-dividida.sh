#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — o aviso de conversas do mesmo celular com clientes diferentes, e a ordem das travas da parada da equipe.
# Migration sob prova: 20261224190000_whatsapp_linha_dividida.sql, sobre as REAIS do canal (o setup é lido de
# db/test-whatsapp-escolha-na-linha.sh, que por sua vez lê o do vínculo escolhido).
# Rode: bash db/test-whatsapp-linha-dividida.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-linha-dividida.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGPORT_TEST="${PGPORT_TEST:-5497}"
ESCOLHA="$REPO_ROOT/db/test-whatsapp-escolha-na-linha.sh"
FIM=$(grep -n '^cenarios() {' "$ESCOLHA" | head -1 | cut -d: -f1)
[ -n "$FIM" ] || { echo "❌ setup: marcador ausente em $ESCOLHA" >&2; exit 1; }
T0="$(mktemp /tmp/setup-dividida.XXXXXX)"
sed -n "1,$((FIM - 1))p" "$ESCOLHA" | grep -v '^REPO_ROOT=' > "$T0"
# shellcheck disable=SC1090
. "$T0"
rm -f "$T0"

# shellcheck disable=SC2153  # SAB e K1/K9/C1... vêm do setup carregado acima
DIVIDIDA="$REPO_ROOT/supabase/migrations/20261224190000_whatsapp_linha_dividida.sql"
REV="public.whatsapp_consentimento_revogar(uuid,text)"
PAR="public.whatsapp_consentimento_registrar_parada(uuid,text,text,text)"
REG="public.whatsapp_consentimento_registrar(uuid,text,text,text,timestamptz)"
APL="private.whatsapp_consentimento_revogacao_aplicar()"
AVI="public.get_whatsapp_conversa_linha(uuid)"
corpos() { q "SELECT string_agg(md5(p.prosrc), '|' ORDER BY p.oid::regprocedure::text) FROM pg_proc p WHERE p.oid = ANY (ARRAY['$REV','$PAR','$REG','$APL','$AVI']::regprocedure[])"; }

echo "── ZONA A — aplicação"
alheio "$PAR" "RETURN v_calou;" "RETURN v_calou; -- alheio"
if P -q -1 -f "$DIVIDIDA" > "$SAB/d.log" 2>&1; then bad "A1 PRE não pegou corpo alheio"
else tem "A1 PRE aborta com corpo alheio vivo" "$(cat "$SAB/d.log")" "PRE FALHOU"; fi
eq "A1b e nada ficou para trás" "$(q "SELECT to_regprocedure('$AVI') IS NULL")" "t"
alheio "$PAR" "RETURN v_calou; -- alheio" "RETURN v_calou;"
if P -q -1 -f "$DIVIDIDA" > "$SAB/d1.log" 2>&1; then ok "A2 migration aplica (PRE + objetos + PÓS)"
else bad "A2 migration falhou: $(grep -m5 -E 'ERROR|FALHOU' "$SAB/d1.log")"; exit 1; fi
CERTO="$(corpos)"
if P -q -1 -f "$DIVIDIDA" > "$SAB/d2.log" 2>&1; then ok "A3 re-aplicação idempotente"
else bad "A3 re-aplicação falhou: $(head -c 600 "$SAB/d2.log")"; fi
eq "A4 anon e service_role não executam o aviso; a equipe sim" \
   "$(q "SELECT concat_ws('|', has_function_privilege('anon','$AVI','EXECUTE'), has_function_privilege('service_role','$AVI','EXECUTE'), has_function_privilege('authenticated','$AVI','EXECUTE'))")" "f|f|t"

S6L=37961234567; S6C=3761234567   # celular da série 6, com e sem o 9
# conv <chave> <cliente|NULL>: conversa já ligada (ou não) a um cliente, fora da janela humana de 24 h
conv() { q "INSERT INTO public.whatsapp_conversations (phone_key, phone_e164, customer_user_id, status, last_inbound_at)
            VALUES ('$1', '+55$1', $(nul "$2"), 'aberta', now() - interval '3 days')" >/dev/null; }
aviso() { comoval "$1" "SELECT COALESCE(string_agg(situacao, ',' ORDER BY situacao), 'nada') FROM public.get_whatsapp_conversa_linha('$(CONVK "$2")')"; }
# o motor barra por conversa de outro cliente? (é o que o aviso promete)
barra() { q "SELECT CASE WHEN COALESCE(public.whatsapp_disparo_rota_destino_leitura('$1', ARRAY[$2], now()), '') = 'telefone_sem_dono_inequivoco' THEN 'barra' ELSE 'nao barra' END"; }
chavetel() { echo "(h.k >> 32) & 4294967295 = l.classid::bigint AND h.k & 4294967295 = l.objid::bigint"; }
tranca() { q "SELECT count(*) FROM pg_locks l, (SELECT hashtextextended('wa_consentimento:tel:${3:-ofertas}:$1', 0) AS k) h WHERE l.locktype = 'advisory' AND l.granted = $2 AND $(chavetel)"; }
ate() { for _ in $(seq 1 100); do [ "$(tranca "$1" "$2" "${3:-ofertas}")" != 0 ] && return 0; sleep 0.1; done; return 1; }
# corrida <sql da parada>: outra sessão segura a chave CURTA; a parada (na LONGA) tem de esperar por ela sem ter pego a longa.
# Responde "<longa concedida>|<resultado depois de solta>". corrida <sql> [finalidade] [sql rodado durante a espera]
# [chave no lugar da longa, ex.: a do cliente]
corrida() {
  local pid1 pid2 longa fin="${2:-ofertas}" saida="$SAB/corrida.log"
  PGAPPNAME=segura P -q -c "BEGIN; SELECT private.whatsapp_consentimento_travar('$fin', '$K1', NULL); SELECT pg_sleep(60)" >/dev/null 2>&1 & pid1=$!
  ate "$K1" true "$fin" || { echo "a 1a sessao nao travou"; return 0; }
  comoval "$S" "$1" > "$saida" 2>&1 & pid2=$!
  ate "$K1" false "$fin" || { echo "a parada nao esperou"; kill "$pid2" 2>/dev/null || true; }
  if [ -n "${4:-}" ]; then longa="$(q "SELECT count(*) FROM pg_locks l, (SELECT hashtextextended('wa_consentimento:' || $4, 0) AS k) h WHERE l.locktype = 'advisory' AND l.granted AND $(chavetel)")"
  else longa="$(tranca "$K9" true "$fin")"; fi
  [ -z "${3:-}" ] || q "$3" >/dev/null
  q "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'segura'" >/dev/null
  wait "$pid1" 2>/dev/null || true; wait "$pid2" 2>/dev/null || true
  echo "$longa|$(tail -1 "$saida")"
}

cenarios() {
  echo "  ── o aviso diz a verdade do motor"
  linha; conv "$K9" "$C2"; conv "$K1" "$C2"; conv 3799990002 "$C1"
  eq "W1 as duas com o mesmo cliente: sem aviso (e outro número não conta)" "$(aviso "$S" "$K9")|$(barra "$C2" "'$K9','$K1'")" "nada|nao barra"
  linha; conv "$K9" "$C2"; conv "$K1" "$C1"
  eq "W2 clientes diferentes, os dois da carteira: ela mesma corrige" "$(aviso "$S" "$K9")|$(aviso "$S" "$K1")|$(barra "$C2" "'$K9','$K1'")" "corrigir|corrigir|barra"
  linha; conv "$K9" "$C2"; conv "$K1" NULL
  eq "W3 a outra sem cliente também barra, e avisa" "$(aviso "$S" "$K9")|$(barra "$C2" "'$K9','$K1'")" "corrigir|barra"
  linha; conv "$K9" "$C2"; conv "$K1" "$C3"
  eq "W4 a outra é de cliente alheio: só a gestão, dos dois lados" "$(aviso "$S" "$K9")|$(aviso "$S2" "$K1")|$(barra "$C2" "'$K9','$K1'")" "gestao|gestao|barra"
  linha; conv "$K9" "$C3"; conv "$K1" NULL
  eq "W4b esta conversa é de cliente alheio e a outra está vaga: gestão" "$(aviso "$S" "$K9")" "gestao"
  linha; conv 37932220001 "$C2"; conv 3732220001 "$C1"
  eq "W4d e se no fixo pediram PARAR, não diz que foi neste celular" "$(q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '3732220001'" >/dev/null; aviso "$S" 37932220001)" "outro_numero"
  linha; conv 37932220001 "$C2"; conv 3732220001 "$C1"
  eq "W4c celular 93… e o fixo 3…: são dois telefones, ninguém manda igualar" "$(aviso "$S" 37932220001)" "outro_numero"
  linha; q "UPDATE public.profiles SET phone = '(37) 96123-4567' WHERE user_id = '$C2'" >/dev/null
  conv "$S6L" "$C2"; conv "$S6C" NULL
  eq "W5 série 6: pode ser fixo e celular; o motor barra e o aviso manda conferir" "$(aviso "$S" "$S6L")|$(barra "$C2" "'$S6L','$S6C'")" "outro_numero|barra"
  comoval "$S" "SELECT public.whatsapp_conversa_vincular('$(CONVK "$S6C")', '$C2', NULL, (SELECT array_agg(cliente_id) FROM public.get_whatsapp_conversa_candidatos('$(CONVK "$S6C")')))" >/dev/null
  eq "W6 e escolher o mesmo cliente na outra conversa resolve" "$(aviso "$S" "$S6L")|$(barra "$C2" "'$S6L','$S6C'")" "nada|nao barra"
  linha; conv "$K9" "$C2"; conv "$K1" "$C1"
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K1'" >/dev/null
  eq "W7 na outra a pessoa pediu PARAR: não manda corrigir" "$(aviso "$S" "$K9")" "parou"
  linha; conv "$K9" "$C2"; conv "$K1" "$C1"
  q "UPDATE public.whatsapp_conversations SET opt_in_status = 'opt_out' WHERE phone_key = '$K9'" >/dev/null
  eq "W7b nesta a pessoa pediu PARAR: não promete que alinhar destrava" "$(aviso "$S" "$K9")" "nada"
  linha; conv "$K9" NULL; conv "$K1" "$C1"
  eq "W8 conversa sem cliente fica com o aviso próprio" "$(aviso "$S" "$K9")" "nada"
  tem "W9 cliente final não consulta" "$(como "$C1" "SELECT * FROM public.get_whatsapp_conversa_linha('$(CONVK "$K9")')")" "42501"
  tem "W10 conversa inexistente é erro, não 'nada'" "$(como "$S" "SELECT * FROM public.get_whatsapp_conversa_linha('$S')")" "P0002"

  echo "  ── a parada da equipe pega as chaves em ordem"
  linha; aceite "$C2" "$K9"
  eq "L1 registrar a parada na chave longa espera a curta sem segurar a longa" \
     "$(corrida "SELECT public.whatsapp_consentimento_registrar_parada('$C2', 'ofertas', '+55$K9', 'pediu na ligacao')")|$(vig "$K9" "'$C2'")" "0|t|false"
  linha; aceite "$C2" "$K9"
  eq "L2 revogar pela ficha também" \
     "$(corrida "SELECT public.whatsapp_consentimento_revogar('$(q "SELECT id FROM public.whatsapp_consentimentos WHERE phone_key = '$K9' AND revogado_em IS NULL")', 'pediu na ligacao')")|$(vig "$K9" "'$C2'")" "0|t|false"
  linha
  eq "L3 aceite gravado enquanto a parada esperava: a parada ganha" \
     "$(corrida "SELECT public.whatsapp_consentimento_registrar_parada('$C2', 'ofertas', '+55$K9', 'pediu na ligacao')" ofertas "$(sqlaceite now)")|$(vig "$K9" "'$C2'")" "0|t|false"
  eq "L3b e a trilha não diz que parou antes de aceitar" "$(q "SELECT bool_and(revogado_em >= aceito_em) FROM public.whatsapp_consentimentos")" "t"
  linha; aceite "$C2" "$K9"
  eq "L4 revogar também vale da hora em que ganhou a vez" \
     "$(corrida "SELECT public.whatsapp_consentimento_revogar('$(q "SELECT id FROM public.whatsapp_consentimentos WHERE phone_key = '$K9' AND revogado_em IS NULL")', 'pediu na ligacao')" ofertas "UPDATE public.whatsapp_consentimentos SET revogado_em = now(), revogado_por = '$S', revogacao_origem = 'substituicao', revogacao_motivo = 'renovado por aceite posterior' WHERE phone_key = '$K9' AND revogado_em IS NULL; $(sqlaceite now)")|$(vig "$K9" "'$C2'")" "0|t|false"
  linha; status "$K1"
  eq "L5 trocar o telefone do status espera a curta sem segurar a longa" \
     "$(corrida "SELECT public.whatsapp_consentimento_registrar('$C2', 'status_pedido', '+55$K9', 'ficha assinada pelo cliente', now() - interval '1 minute') IS NOT NULL" status_pedido)|$(q "SELECT string_agg(phone_key, ',') FROM public.whatsapp_consentimentos WHERE finalidade = 'status_pedido' AND customer_user_id = '$C2' AND revogado_em IS NULL")" "0|t|$K9"
  linha; status "$K1"
  eq "L8 trocar para um telefone de OUTRO número também pega o antigo antes do cliente" \
     "$(corrida "SELECT public.whatsapp_consentimento_registrar('$C2', 'status_pedido', '+5537999990002', 'ficha assinada pelo cliente', now() - interval '1 minute') IS NOT NULL" status_pedido '' "'cli:status_pedido:$C2'")" "0|t"
  linha; status 37999990003
  tem "L9 destino trocado durante a espera: recusa e pede para conferir" \
     "$(corrida "SELECT public.t_trym(\$q\$SELECT public.whatsapp_consentimento_registrar('$C2', 'status_pedido', '+55$K9', 'ficha assinada pelo cliente', now())\$q\$)" status_pedido "$TROCA")" "40001"
  linha; aceite "$C2" "$K9"
  eq "L6 revogar pega as DUAS antes de olhar a linha do aceite" "$(presa_na_longa)" "1|livre"
  linha
  eq "L7 a parada só confere o que calou depois de pegar as DUAS" "$(calou_na_espera)" "t"
}
status() { q "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem)
            VALUES ('$C2', 'status_pedido', '+55$1', 'ficha assinada pelo cliente', now() - interval '1 hour', '$S', 'staff')" >/dev/null; }
# durante a espera, o destino do cliente passa para um telefone que quem espera não travou
TROCA="UPDATE public.whatsapp_consentimentos SET revogado_em = now(), revogado_por = '$S', revogacao_origem = 'substituicao', revogacao_motivo = 'renovado por aceite posterior' WHERE finalidade = 'status_pedido' AND revogado_em IS NULL;
  INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem)
  VALUES ('$C2', 'status_pedido', '+5537999990004', 'ficha assinada pelo cliente', now() - interval '30 minutes', '$S', 'staff')"
sqlaceite() { echo "INSERT INTO public.whatsapp_consentimentos (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem) VALUES ('$C2', 'ofertas', '+55$K9', 'ficha assinada pelo cliente', $1(), '$S', 'staff')"; }
solta() { q "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'segura'" >/dev/null; }
# outra sessão segura a LONGA; revogar tem a curta e espera — e a linha do aceite ainda está livre (não houve FOR UPDATE)
presa_na_longa() {
  local id p1 p2 linha_livre
  id="$(q "SELECT id FROM public.whatsapp_consentimentos WHERE phone_key = '$K9' AND revogado_em IS NULL")"
  PGAPPNAME=segura P -q -c "BEGIN; SELECT private.whatsapp_consentimento_travar('ofertas', '$K9', NULL); SELECT pg_sleep(60)" >/dev/null 2>&1 & p1=$!
  ate "$K9" true || { echo "a 1a sessao nao travou"; return 0; }
  comoval "$S" "SELECT public.whatsapp_consentimento_revogar('$id', 'pediu na ligacao')" >/dev/null 2>&1 & p2=$!
  ate "$K9" false || true
  linha_livre="$(q "SELECT CASE WHEN count(*) = 1 THEN 'livre' ELSE 'presa' END FROM (SELECT 1 FROM public.whatsapp_consentimentos WHERE id = '$id' FOR UPDATE SKIP LOCKED) x")"
  echo "$(tranca "$K1" true)|$linha_livre"
  solta; wait "$p1" 2>/dev/null || true; wait "$p2" 2>/dev/null || true
}
# quem segura a LONGA grava o aceite só DEPOIS de a parada entrar na fila, e confirma: a resposta tem de contar esse aceite
calou_na_espera() {
  local p1 p2 saida="$SAB/calou.log"
  P -q -c "BEGIN; SELECT private.whatsapp_consentimento_travar('ofertas', '$K9', NULL);
    DO \$d\$ BEGIN FOR i IN 1..200 LOOP
      EXIT WHEN EXISTS (SELECT 1 FROM pg_locks l, (SELECT hashtextextended('wa_consentimento:tel:ofertas:$K9', 0) AS k) h WHERE l.locktype = 'advisory' AND NOT l.granted AND $(chavetel));
      PERFORM pg_sleep(0.05); END LOOP; END \$d\$;
    $(sqlaceite now); COMMIT" >/dev/null 2>&1 & p1=$!
  ate "$K9" true || { echo "a 1a sessao nao travou"; return 0; }
  comoval "$S" "SELECT public.whatsapp_consentimento_registrar_parada('$C2', 'ofertas', '+55$K9', 'pediu na ligacao')" > "$saida" 2>&1 & p2=$!
  wait "$p1" 2>/dev/null || true; wait "$p2" 2>/dev/null || true; tail -1 "$saida"
}
echo "── ZONA B — cenários"
cenarios

echo "── ZONA H — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
for f in "$REV" "$PAR" "$REG" "$APL" "$AVI"; do q "SELECT pg_get_functiondef('$f'::regprocedure) || ';'"; done > "$SAB/certos.sql"
restaura() { P -q -f "$SAB/certos.sql" >/dev/null; eq "  restaurado ($1)" "$(corpos)" "$CERTO"; }
roda_quieto() {
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), do setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; VERMELHOS=""; cenarios >/dev/null; ROSTO="${VERMELHOS#|}"; PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0
}
# FATIA/FATIAS divide as sabotagens entre execuções paralelas (padrão: todas numa só); cada fatia tem o próprio controle
FATIA="${FATIA:-0}"; FATIAS="${FATIAS:-1}"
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
alheio "$AVI" "public.whatsapp_phone_candidates(v_chave)" "private.whatsapp_linha_provada(v_chave)"
sabota "H1 aviso só na linha provada (esqueceria a série 6)" "W4d|W4c|W5"
alheio "$AVI" "c.customer_user_id IS DISTINCT FROM v_cliente" "c.customer_user_id <> v_cliente"
sabota "H2 aviso cego à conversa sem cliente" "W3|W4b|W5"
alheio "$AVI" "IF v_uid IS NULL" "IF false AND v_uid IS NULL"
alheio "$AVI" "OR NOT (COALESCE" "AND NOT (COALESCE"
sabota "H3 sem o portão de staff" "W9"
alheio "$AVI" "OR private.whatsapp_consentimento_pode_operar(v_uid, c.customer_user_id) IS TRUE" "OR true"
sabota "H4 ignora a carteira do cliente da outra conversa" "W4"
alheio "$AVI" "WHEN private.whatsapp_consentimento_pode_operar(v_uid, v_cliente) IS TRUE" "WHEN true"
sabota "H5 ignora a carteira do cliente desta conversa" "W4b"
alheio "$AVI" "WHEN c.opt_in_status = 'opt_out' THEN 'parou'" "WHEN false THEN 'parou'"
sabota "H6 mandaria corrigir conversa de quem pediu PARAR" "W7"
alheio "$AVI" "OR v_parou" "OR false"
sabota "H10 prometeria destravar conversa de quem pediu PARAR" "W7b"
alheio "$PAR" "FROM unnest(private.whatsapp_consentimento_variantes(v_chave)) AS v ORDER BY v;" "FROM unnest(ARRAY[v_chave]) AS v ORDER BY v;"
sabota "H7 parada volta a travar a chave exata primeiro" "L1|L3|L3b"
alheio "$REV" "FROM unnest(private.whatsapp_consentimento_variantes(v_alvo.phone_key)) AS v ORDER BY v;" "FROM unnest(ARRAY[v_alvo.phone_key]) AS v ORDER BY v;"
sabota "H8 revogar volta a travar a chave exata primeiro" "L2|L4|L6"
alheio "$PAR" "AS v ORDER BY v;" "AS v ORDER BY v DESC;"
sabota "H9 parada trava as duas na ordem inversa" "L1|L3|L3b"
alheio "$PAR" "v_chave, clock_timestamp(), 'staff'" "v_chave, now(), 'staff'"
sabota "H11 parada vale da hora em que entrou na fila" "L3|L3b"
alheio "$REV" "v_alvo.phone_key, clock_timestamp(), 'staff'" "v_alvo.phone_key, now(), 'staff'"
sabota "H12 revogar vale da hora em que entrou na fila" "L4"
alheio "$REG" "FROM unnest(v_travadas) AS v ORDER BY v;" "FROM unnest(v_travadas) AS v WHERE false;"
sabota "H13 troca do status volta a segurar a longa primeiro" "L5|L8|L9"
alheio "$REV" "FROM unnest(private.whatsapp_consentimento_variantes(v_alvo.phone_key)) AS v ORDER BY v;" "FROM (SELECT min(k) AS v FROM unnest(private.whatsapp_consentimento_variantes(v_alvo.phone_key)) k) m;"
sabota "H14 revogar trava só a curta antes de reler" "L6"
alheio "$PAR" "FROM unnest(private.whatsapp_consentimento_variantes(v_chave)) AS v ORDER BY v;" "FROM (SELECT min(k) AS v FROM unnest(private.whatsapp_consentimento_variantes(v_chave)) k) m;"
sabota "H15 parada trava só a curta antes de conferir" "L7"
alheio "$AVI" "IS NOT TRUE THEN 'outro_numero'" "IS NULL THEN 'outro_numero'"
sabota "H16 mandaria igualar celular e fixo" "W4d|W4c|W5"
alheio "$APL" "SET revogado_em = clock_timestamp()," "SET revogado_em = now(),"
sabota "H17 trilha com a hora de entrada na fila" "L3b"
alheio "$REG" "WHERE c.customer_user_id = p_customer_user_id AND c.finalidade = 'status_pedido' AND c.revogado_em IS NULL) AS u;" "WHERE false) AS u;"
sabota "H18 troca não trava o telefone antigo" "L8"
alheio "$REG" "IF (v_atual.phone_key = ANY (v_travadas)) IS NOT TRUE THEN" "IF false THEN"
sabota "H19 segue com o destino trocado por outra pessoa" "L9"
cenarios   # controle verde na mesma invocação

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL, fatia $FATIA de $FATIAS, $NFALS sabotagens no total)"
[ "$FAIL" -eq 0 ] && echo "PROVA_LINHA_DIVIDIDA_OK"
[ "$FAIL" -eq 0 ]
