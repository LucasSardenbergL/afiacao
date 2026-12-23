#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — Canal WhatsApp PR-6, follow-up do Codex (commit 97a5216c1): vínculo conversa→cliente ESTRITO e ÚNICO.
# Migration sob prova: 20261221170000_whatsapp_vinculo_telefone_cliente.sql, sobre a REAL do PR-6 (20261213120000) e o
# mesmo ambiente do db/test-whatsapp-disparo-rota.sh (o setup é lido de lá até a ZONA 2, para não divergir).
# + 20261222130000_whatsapp_vinculo_serie6.sql (a variante do 9 não prova titular na série 6): os cenários e a
# falsificação rodam sobre o corpo VIGENTE, com as duas migrations aplicadas.
# Rode: bash db/test-whatsapp-vinculo-telefone-cliente.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-vinculo-telefone-cliente.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE="$REPO_ROOT/db/test-whatsapp-disparo-rota.sh"
export PGPORT_TEST="${PGPORT_TEST:-5488}"
SETUP="$(mktemp "/tmp/setup-vinculo.XXXXXX")"
LIM=$(grep -n "ZONA 2 — MIGRATION REAL" "$BASE" | head -1 | cut -d: -f1)
[ -n "$LIM" ] || { echo "❌ setup: marcador da ZONA 2 não encontrado em $BASE"; exit 1; }
sed -n "1,$((LIM - 2))p" "$BASE" | grep -v '^REPO_ROOT=' > "$SETUP"
# shellcheck disable=SC1090
. "$SETUP"
rm -f "$SETUP"

NOVA="$REPO_ROOT/supabase/migrations/20261221170000_whatsapp_vinculo_telefone_cliente.sql"
SERIE6="$REPO_ROOT/supabase/migrations/20261222130000_whatsapp_vinculo_serie6.sql"
REG="public.whatsapp_inbound_registrar(text,text,text,text,text,timestamptz,text,boolean)"
CLI="public.whatsapp_cliente_do_telefone(text)"
MD5_REG=8eb69a01b17fabf4550aaaea25ab18c6
MD5_CLI=20ba9e25bef57efcf248424347e5cef5
md5de() { q "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$1'::regprocedure"; }

echo "── ZONA A — aplicação"
P -q -1 -f "$MIG" > "$SAB/a.log" 2>&1 || { bad "A0 migration do PR-6 falhou: $(head -c 600 "$SAB/a.log")"; exit 1; }
if P -q -1 -f "$NOVA" > "$SAB/n.log" 2>&1; then ok "A1 migration nova aplica (PRE + corpo + PÓS)"
else bad "A1 migration nova falhou: $(grep -m5 -E 'ERROR|FALHOU' "$SAB/n.log" || head -c 600 "$SAB/n.log")"; exit 1; fi
if P -q -1 -f "$NOVA" > "$SAB/n2.log" 2>&1; then ok "A2 re-aplicação idempotente"
else bad "A2 re-aplicação falhou: $(head -c 600 "$SAB/n2.log")"; fi
eq "A3 corpo vivo do registrar = o desta migration" "$(md5de "$REG")" "$MD5_REG"
eq "A3b corpo vivo da RPC = o desta migration" "$(md5de "$CLI")" "$MD5_CLI"
acl() { q "SELECT has_function_privilege('anon', '$1'::regprocedure, 'EXECUTE')::text || has_function_privilege('authenticated', '$1'::regprocedure, 'EXECUTE')::text || has_function_privilege('service_role', '$1'::regprocedure, 'EXECUTE')::text"; }
eq "A4 RPC: anon/authenticated sem EXECUTE, service_role com" "$(acl "$CLI")" "falsefalsetrue"
eq "A4b registrar: ACL preservado" "$(acl "$REG")" "falsefalsetrue"
eq "A5 RPC é SQL STABLE SECURITY DEFINER (uma consulta, um snapshot)" \
   "$(q "SELECT l.lanname || '|' || p.provolatile::text || '|' || p.prosecdef::text FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang WHERE p.oid = '$CLI'::regprocedure")" "sql|s|true"
tem "A6 authenticated não executa a RPC" "$(comorole authenticated "SELECT public.whatsapp_cliente_do_telefone('37999990001')")" "42501"

# corpo alheio vivo ⇒ PRE aborta sem sobrescrever
alheio() { q "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('$1'::regprocedure), \$a\$$2\$a\$, \$b\$$3\$b\$); END \$x\$;" >/dev/null; }
alheio "$REG" 'v_operador uuid;' 'v_operador uuid; -- alheio'
if P -q -1 -f "$NOVA" > "$SAB/g.log" 2>&1; then bad "A7 PRE não pegou registrar alheio"
else tem "A7 PRE aborta com registrar alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU: corpo alheio vivo"; fi
alheio "$REG" 'v_operador uuid; -- alheio' 'v_operador uuid;'
alheio "$CLI" 'WITH v AS' 'WITH /* alheio */ v AS'
if P -q -1 -f "$NOVA" > "$SAB/g2.log" 2>&1; then bad "A8 PRE não pegou RPC alheia"
else tem "A8 PRE aborta com RPC alheia viva" "$(cat "$SAB/g2.log")" "PRE FALHOU: whatsapp_cliente_do_telefone"; fi
alheio "$CLI" 'WITH /* alheio */ v AS' 'WITH v AS'
eq "A9 corpos restaurados" "$(md5de "$REG")|$(md5de "$CLI")" "$MD5_REG|$MD5_CLI"

# a migration da série 6 por cima. ANTES dela o defeito existe (linha de base: sem isto o B17 não provaria a correção)
fixo6() { q "INSERT INTO public.profiles (user_id, name, phone) VALUES ('$C2', 'x', '(37) 6123-4567')" >/dev/null
  q "SELECT COALESCE(public.whatsapp_cliente_do_telefone('37961234567')::text, 'NULO')"; q "DELETE FROM public.profiles WHERE user_id = '$C2'" >/dev/null; }
eq "A10 linha de base: o corpo antigo liga o fixo (37) 6123-4567 ao celular (37) 96123-4567" "$(fixo6)" "$C2"
if P -q -1 -f "$SERIE6" > "$SAB/n6.log" 2>&1; then ok "A11 migration da série 6 aplica"
else bad "A11 migration da série 6 falhou: $(head -c 600 "$SAB/n6.log")"; exit 1; fi
if P -q -1 -f "$SERIE6" > "$SAB/n6b.log" 2>&1; then ok "A12 série 6: re-aplicação idempotente"
else bad "A12 série 6: re-aplicação falhou: $(head -c 600 "$SAB/n6b.log")"; fi
MD5_CLI=12970a46a4c33b29d4f18bf48107c8a0
eq "A13 corpo vigente = o da série 6; registrar intacto" "$(md5de "$REG")|$(md5de "$CLI")" "$MD5_REG|$MD5_CLI"
eq "A14 série 6: ACL fechado" "$(acl "$CLI")" "falsefalsetrue"
alheio "$CLI" 'WITH v AS' 'WITH /* alheio */ v AS'
if P -q -1 -f "$SERIE6" > "$SAB/g3.log" 2>&1; then bad "A15 PRE da série 6 não pegou RPC alheia"
else tem "A15 PRE da série 6 aborta com RPC alheia viva" "$(cat "$SAB/g3.log")" "PRE FALHOU: corpo alheio vivo"; fi
alheio "$CLI" 'WITH /* alheio */ v AS' 'WITH v AS'

# ── cenários ───────────────────────────────────────────────────────────────────────────────
limpa() { q "TRUNCATE public.profiles, public.customer_contacts, public.carteira_assignments, public.whatsapp_consentimentos, public.whatsapp_consentimento_revogacoes, public.whatsapp_messages, public.whatsapp_conversations CASCADE;" >/dev/null; }
perfil() { q "INSERT INTO public.profiles (user_id, name, phone) VALUES ('$1', 'x', \$p\$$2\$p\$)" >/dev/null; }
cli() { q "SELECT COALESCE(public.whatsapp_cliente_do_telefone(${1})::text, 'NULO')"; }

cenarios() {
  limpa; perfil "$C1" '(37) 99999-0001'
  eq "B1 $1 celular único no cadastro ⇒ o titular" "$(cli "'37999990001'")" "$C1"
  eq "B2 $1 chave sem o 9 (variante simétrica) ⇒ o mesmo titular" "$(cli "'3799990001'")" "$C1"
  limpa; perfil "$C1" '(37) 9999-0001'
  eq "B3 $1 cadastro antigo sem o 9, chave com o 9 ⇒ o titular" "$(cli "'37999990001'")" "$C1"
  # Codex P1 (falso positivo 1): estrangeiro nunca vira o BR de DDD igual ao DDI
  limpa; perfil "$C2" '+33 9 87 65 43 21'
  eq "B4 $1 cadastro +33 9 87 65 43 21 NÃO casa (33) 98765-4321" "$(cli "'33987654321'")" "NULO"
  # Codex P1 (falso positivo 2): fixo nunca casa celular
  limpa; perfil "$C2" '(37) 3222-0001'
  eq "B5 $1 cadastro fixo (37) 3222-0001 NÃO casa o celular (37) 93222-0001" "$(cli "'37932220001'")" "NULO"
  eq "B6 $1 fixo casa o PRÓPRIO fixo" "$(cli "'3732220001'")" "$C2"
  # cadastro duplicado (aliases fiscais do grupo): ambíguo ⇒ sem vínculo
  limpa; perfil "$C1" '(37) 99999-0001'; perfil "$C2" '37 99999-0001'
  eq "B7 $1 dois cadastros com o mesmo celular ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  limpa; perfil "$C1" '(37) 99999-0001'; perfil "$C2" '(37) 9999-0001'
  eq "B8 $1 dois cadastros nas variantes do 9 ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  # vínculos LARGOS só vetam
  limpa; perfil "$C1" '(37) 99999-0001'; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', '37999990001')" >/dev/null
  eq "B9 $1 comprador de OUTRO cliente na linha ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  limpa; perfil "$C1" '(37) 99999-0001'; perfil "$C2" '55 37 99999 0001'
  eq "B10 $1 outro cadastro em formato largo (DDI sem +) ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  limpa; perfil "$C1" '(37) 99999-0001'; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 99999-0001')" >/dev/null
  eq "B11 $1 comprador do PRÓPRIO cliente não veta" "$(cli "'37999990001'")" "$C1"
  limpa; perfil "$C1" '(37) 99999-0001'
  q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id) VALUES ('3799990001', '$C2')" >/dev/null
  eq "B12 $1 conversa da variante ligada a OUTRO cliente ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  # chave fora do contrato
  limpa; perfil "$C1" '(37) 99999-0001'
  eq "B13 $1 chave estrangeira ⇒ NULL" "$(cli "'+33987654321'")" "NULO"
  eq "B14 $1 chave NULL ⇒ NULL" "$(cli "NULL")" "NULO"
  eq "B15 $1 chave não canônica (com máscara) ⇒ NULL" "$(cli "'(37) 99999-0001'")" "NULO"
  limpa; perfil "$C1" '(20) 99999-0001'
  eq "B16 $1 DDD inexistente ⇒ NULL" "$(cli "'20999990001'")" "NULO"
  # série 6: o número curto pode ser fixo de outra pessoa ⇒ só a chave exata prova
  limpa; perfil "$C2" '(37) 6123-4567'
  eq "B17 $1 cadastro (37) 6123-4567 NÃO casa o celular (37) 96123-4567" "$(cli "'37961234567'")" "NULO"
  eq "B18 $1 série 6 casa o PRÓPRIO número" "$(cli "'3761234567'")" "$C2"
  limpa; perfil "$C1" '(37) 96123-4567'
  eq "B19 $1 celular 96… casa a própria chave" "$(cli "'37961234567'")" "$C1"
  eq "B20 $1 celular 96… NÃO casa a chave curta (37) 6123-4567" "$(cli "'3761234567'")" "NULO"
  limpa; perfil "$C1" '(37) 96123-4567'; perfil "$C2" '(37) 6123-4567'
  eq "B21 $1 os dois cadastrados: a série 6 ainda VETA ⇒ sem vínculo" "$(cli "'37961234567'")" "NULO"
  limpa; perfil "$C1" '(37) 7123-4567'
  eq "B22 $1 série 7 sem o 9 segue provando o celular (vizinho da fronteira)" "$(cli "'37971234567'")" "$C1"

  echo "  ── inbound (whatsapp_inbound_registrar cria a conversa com o vínculo da RPC)"
  limpa; perfil "$C1" '(37) 99999-0001'
  q "INSERT INTO public.carteira_assignments (customer_user_id, owner_user_id) VALUES ('$C1', '$S')" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w1', '5537999990001', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "C1 $1 inbound: titular único ⇒ cliente + operador da carteira" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') || '|' || COALESCE(assigned_operator_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")" "$C1|$S"
  limpa; perfil "$C1" '(37) 99999-0001'; perfil "$C2" '(37) 99999-0001'
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w2', '5537999990001', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "C2 $1 inbound: cadastro duplicado ⇒ conversa sem cliente" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")" "NULO"
  limpa; perfil "$C2" '(37) 3222-0001'
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w3', '5537932220001', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "C3 $1 inbound: fixo cadastrado não vira dono do celular" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '37932220001'")" "NULO"
  limpa; perfil "$C2" '+33 9 87 65 43 21'
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w4', '5533987654321', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "C4 $1 inbound: cadastro francês não vira dono do (33) 98765-4321" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '33987654321'")" "NULO"
  limpa; perfil "$C2" '(37) 6123-4567'
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w5', '5537961234567', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "C5 $1 inbound: fixo da série 6 não vira dono do celular 96…" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '37961234567'")" "NULO"
}
echo "── ZONA B/C — vínculo estrito e único"
cenarios "OK"

echo "── ZONA D — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
q "SELECT pg_get_functiondef('$CLI'::regprocedure)" > "$SAB/cli.sql"
q "SELECT pg_get_functiondef('$REG'::regprocedure)" > "$SAB/reg.sql"
restaura() { P -q -f "$SAB/cli.sql" >/dev/null; P -q -f "$SAB/reg.sql" >/dev/null
  eq "  restaurado ($1)" "$(md5de "$REG")|$(md5de "$CLI")" "$MD5_REG|$MD5_CLI"; }
# Roda os cenários em silêncio e devolve em ROSTO os rótulos vermelhos (1ª palavra de cada assert, juntada por bad())
roda_quieto() {
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), definidos no setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; VERMELHOS=""; cenarios "$1"; ROSTO="${VERMELHOS#|}"; PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0
}
# Exige EXATAMENTE os vermelhos declarados: a menos = camada que não discrimina; a mais = caiu por outro motivo
# (função quebrada, por exemplo). "Algum vermelho" aprovava os dois.
sabota() { # <rótulo> <cenários esperados, separados por |>
  roda_quieto "SAB"
  if [ "$ROSTO" = "$2" ]; then ok "$1 fica VERMELHO exatamente em $2"
  else bad "$1 — vermelhos esperados [$2], vieram [${ROSTO:-nenhum}]"; fi
}
# controle ANTES da 1ª sabotagem, pelo MESMO caminho (corpos regravados por restaura): sem ele, um cenário já vermelho
# contaria como mérito da sabotagem
restaura "controle"
roda_quieto "CTL0"
[ -z "$ROSTO" ] || { echo "❌ controle vermelho em $ROSTO: a falsificação não roda"; exit 1; }
ok "D0 controle: sem sabotagem, nenhum cenário vermelho"
# D1: a regra antiga (variantes LARGAS, primeiro casamento)
q "CREATE OR REPLACE FUNCTION public.whatsapp_cliente_do_telefone(p_chave text) RETURNS uuid
   LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS \$f\$
   SELECT pr.user_id FROM public.profiles pr WHERE pr.phone IS NOT NULL
      AND public.whatsapp_phone_candidates(pr.phone) && public.whatsapp_phone_candidates(p_chave)
    ORDER BY pr.user_id LIMIT 1 \$f\$" >/dev/null
sabota "D1 primeiro casamento largo (regra antiga)" "B4|B5|B7|B8|B9|B10|B12|B15|B16|B17|B20|B21|C2|C3|C4|C5"; restaura D1
# D2: titular pela variante LARGA (whatsapp_phone_candidates) em vez da chave estrita
alheio "$CLI" 'private.whatsapp_consentimento_chave(pr.phone) = ANY (v.var)' 'public.whatsapp_phone_candidates(pr.phone) && public.whatsapp_phone_candidates(p_chave)'
sabota "D2 titular por variante larga" "B4|B5|C3|C4"; restaura D2
# D3: sem o veto dos vínculos largos
alheio "$CLI" 'AND NOT EXISTS (SELECT 1 FROM largo l WHERE l.u <> (SELECT t.u FROM titular t))' ''
sabota "D3 sem veto dos vínculos largos" "B9|B10|B12|B21"; restaura D3
# D4: sem exigir titular único (pega o menor)
alheio "$CLI" 'WHEN (SELECT count(*) FROM titular) = 1' 'WHEN (SELECT count(*) FROM titular) >= 1'
alheio "$CLI" 'THEN (SELECT t.u FROM titular t)' 'THEN (SELECT min(t.u::text)::uuid FROM titular t)'
alheio "$CLI" 'WHERE l.u <> (SELECT t.u FROM titular t)' 'WHERE l.u NOT IN (SELECT t.u FROM titular t)'
sabota "D4 sem unicidade do titular" "B7|B8|C2"; restaura D4
# D5: só a chave exata (sem a variante simétrica do 9) — recall legítimo
alheio "$CLI" '= ANY (v.var)' '= p_chave'
sabota "D5 sem a variante simétrica do 9" "B2|B3|B22"; restaura D5
# D6: o registrar com o SELECT antigo (a RPC certa, mas o inbound não a usa)
alheio "$REG" 'v_cliente := public.whatsapp_cliente_do_telefone(v_chave);' 'SELECT pr.user_id INTO v_cliente FROM public.profiles pr WHERE pr.phone IS NOT NULL AND public.whatsapp_phone_candidates(pr.phone) && public.whatsapp_phone_candidates(v_chave) ORDER BY pr.user_id LIMIT 1;'
sabota "D6 inbound com o primeiro casamento" "C2|C3|C4|C5"; restaura D6
# D9: sem a guarda da série 6. Exige o valor ERRADO exato, não "algum vermelho" (função quebrada também daria vermelho)
alheio "$CLI" "OR left(right(p_chave, 8), 1) <> '6')" 'OR true)'
limpa; perfil "$C2" '(37) 6123-4567'
eq "D9 sem a guarda, o fixo da série 6 volta a casar o celular" "$(cli "'37961234567'")" "$C2"
sabota "D9b sem a guarda da série 6" "B17|B20|C5"; restaura D9
# D10: a guarda larga demais (nenhuma variante prova) mata o recall legítimo da série 7-9
alheio "$CLI" "<> '6')" "NOT IN ('6','7','8','9'))"
limpa; perfil "$C1" '(37) 7123-4567'
eq "D10 guarda larga demais perde a série 7" "$(cli "'37971234567'")" "NULO"
sabota "D10b guarda larga demais" "B2|B3|B22"; restaura D10
cenarios "CTL"   # controle verde na mesma invocação
# D7: a PÓS pega um corpo errado (espelho da migration, nunca supabase/migrations/)
python3 - "$SERIE6" "$SAB/sab.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
velho = "WHEN (SELECT count(*) FROM titular) = 1"
assert t.count(velho) == 1, "espelho: âncora não encontrada 1x"
open(sys.argv[2], "w", encoding="utf-8").write(t.replace(velho, "WHEN (SELECT count(*) FROM titular) >= 1"))
PY
if P -q -1 -f "$SAB/sab.sql" > "$SAB/s.log" 2>&1; then bad "D7 PÓS não pegou corpo errado"
else tem "D7 PÓS aborta com corpo errado" "$(cat "$SAB/s.log")" "PÓS FALHOU: corpo"; fi
eq "D8 rollback do espelho manteve os corpos certos" "$(md5de "$REG")|$(md5de "$CLI")" "$MD5_REG|$MD5_CLI"

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_VINCULO_OK"
[ "$FAIL" -eq 0 ]
