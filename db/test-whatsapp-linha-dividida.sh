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

DIVIDIDA="$REPO_ROOT/supabase/migrations/20261224190000_whatsapp_linha_dividida.sql"
REV="public.whatsapp_consentimento_revogar(uuid,text)"
PAR="public.whatsapp_consentimento_registrar_parada(uuid,text,text,text)"
AVI="public.get_whatsapp_conversa_linha(uuid)"
corpos() { q "SELECT string_agg(md5(p.prosrc), '|' ORDER BY p.oid::regprocedure::text) FROM pg_proc p WHERE p.oid = ANY (ARRAY['$REV','$PAR','$AVI']::regprocedure[])"; }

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
tranca() { q "SELECT count(*) FROM pg_locks l, (SELECT hashtextextended('wa_consentimento:tel:ofertas:$1', 0) AS k) h WHERE l.locktype = 'advisory' AND l.granted = $2 AND $(chavetel)"; }
ate() { for _ in $(seq 1 100); do [ "$(tranca "$1" "$2")" != 0 ] && return 0; sleep 0.1; done; return 1; }
# corrida <sql da parada>: outra sessão segura a chave CURTA; a parada (na LONGA) tem de esperar por ela sem ter pego a longa.
# Responde "<longa concedida>|<resultado depois de solta>"
corrida() {
  local pid1 pid2 longa saida="$SAB/corrida.log"
  PGAPPNAME=segura P -q -c "BEGIN; SELECT private.whatsapp_consentimento_travar('ofertas', '$K1', NULL); SELECT pg_sleep(60)" >/dev/null 2>&1 & pid1=$!
  ate "$K1" true || { echo "a 1a sessao nao travou"; return 0; }
  comoval "$S" "$1" > "$saida" 2>&1 & pid2=$!
  ate "$K1" false || { echo "a parada nao esperou"; kill "$pid2" 2>/dev/null || true; }
  longa="$(tranca "$K9" true)"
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
  linha; q "UPDATE public.profiles SET phone = '(37) 96123-4567' WHERE user_id = '$C2'" >/dev/null
  conv "$S6L" "$C2"; conv "$S6C" NULL
  eq "W5 série 6: a escolha não alinha sozinha, mas o motor barra e o aviso aparece" "$(aviso "$S" "$S6L")|$(barra "$C2" "'$S6L','$S6C'")" "corrigir|barra"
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
}
echo "── ZONA B — cenários"
cenarios

echo "── ZONA H — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
for f in "$REV" "$PAR" "$AVI"; do q "SELECT pg_get_functiondef('$f'::regprocedure) || ';'"; done > "$SAB/certos.sql"
restaura() { P -q -f "$SAB/certos.sql" >/dev/null; eq "  restaurado ($1)" "$(corpos)" "$CERTO"; }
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
alheio "$AVI" "public.whatsapp_phone_candidates(v_chave)" "private.whatsapp_linha_provada(v_chave)"
sabota "H1 aviso só na linha provada (esqueceria a série 6)" "W5"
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
sabota "H7 parada volta a travar a chave exata primeiro" "L1"
alheio "$REV" "FROM unnest(private.whatsapp_consentimento_variantes(v_alvo.phone_key)) AS v ORDER BY v;" "FROM unnest(ARRAY[v_alvo.phone_key]) AS v ORDER BY v;"
sabota "H8 revogar volta a travar a chave exata primeiro" "L2"
alheio "$PAR" "AS v ORDER BY v;" "AS v ORDER BY v DESC;"
sabota "H9 parada trava as duas na ordem inversa" "L1"
cenarios   # controle verde na mesma invocação

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_LINHA_DIVIDIDA_OK"
[ "$FAIL" -eq 0 ]
