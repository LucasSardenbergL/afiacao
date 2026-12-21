#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — Canal WhatsApp PR-6, follow-up do Codex (commit 97a5216c1): vínculo conversa→cliente ESTRITO e ÚNICO.
# Migration sob prova: 20261221170000_whatsapp_vinculo_telefone_cliente.sql, sobre a REAL do PR-6 (20261213120000) e o
# mesmo ambiente do db/test-whatsapp-disparo-rota.sh (o setup é lido de lá até a ZONA 2, para não divergir).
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

# ── cenários ───────────────────────────────────────────────────────────────────────────────
limpa() { q "TRUNCATE public.profiles, public.customer_contacts, public.carteira_assignments, public.whatsapp_consentimentos, public.whatsapp_consentimento_revogacoes, public.whatsapp_messages, public.whatsapp_conversations CASCADE;" >/dev/null; }
perfil() { q "INSERT INTO public.profiles (user_id, name, phone) VALUES ('$1', 'x', \$p\$$2\$p\$)" >/dev/null; }
cli() { q "SELECT COALESCE(public.whatsapp_cliente_do_telefone(${1})::text, 'NULO')"; }

cenarios() {
  limpa; perfil "$C1" '(37) 99999-0001'
  eq "$1 B1 celular único no cadastro ⇒ o titular" "$(cli "'37999990001'")" "$C1"
  eq "$1 B2 chave sem o 9 (variante simétrica) ⇒ o mesmo titular" "$(cli "'3799990001'")" "$C1"
  limpa; perfil "$C1" '(37) 9999-0001'
  eq "$1 B3 cadastro antigo sem o 9, chave com o 9 ⇒ o titular" "$(cli "'37999990001'")" "$C1"
  # Codex P1 (falso positivo 1): estrangeiro nunca vira o BR de DDD igual ao DDI
  limpa; perfil "$C2" '+33 9 87 65 43 21'
  eq "$1 B4 cadastro +33 9 87 65 43 21 NÃO casa (33) 98765-4321" "$(cli "'33987654321'")" "NULO"
  # Codex P1 (falso positivo 2): fixo nunca casa celular
  limpa; perfil "$C2" '(37) 3222-0001'
  eq "$1 B5 cadastro fixo (37) 3222-0001 NÃO casa o celular (37) 93222-0001" "$(cli "'37932220001'")" "NULO"
  eq "$1 B6 fixo casa o PRÓPRIO fixo" "$(cli "'3732220001'")" "$C2"
  # cadastro duplicado (aliases fiscais do grupo): ambíguo ⇒ sem vínculo
  limpa; perfil "$C1" '(37) 99999-0001'; perfil "$C2" '37 99999-0001'
  eq "$1 B7 dois cadastros com o mesmo celular ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  limpa; perfil "$C1" '(37) 99999-0001'; perfil "$C2" '(37) 9999-0001'
  eq "$1 B8 dois cadastros nas variantes do 9 ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  # vínculos LARGOS só vetam
  limpa; perfil "$C1" '(37) 99999-0001'; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C2', '37999990001')" >/dev/null
  eq "$1 B9 comprador de OUTRO cliente na linha ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  limpa; perfil "$C1" '(37) 99999-0001'; perfil "$C2" '55 37 99999 0001'
  eq "$1 B10 outro cadastro em formato largo (DDI sem +) ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  limpa; perfil "$C1" '(37) 99999-0001'; q "INSERT INTO public.customer_contacts (customer_user_id, phone) VALUES ('$C1', '(37) 99999-0001')" >/dev/null
  eq "$1 B11 comprador do PRÓPRIO cliente não veta" "$(cli "'37999990001'")" "$C1"
  limpa; perfil "$C1" '(37) 99999-0001'
  q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id) VALUES ('3799990001', '$C2')" >/dev/null
  eq "$1 B12 conversa da variante ligada a OUTRO cliente ⇒ sem vínculo" "$(cli "'37999990001'")" "NULO"
  # chave fora do contrato
  limpa; perfil "$C1" '(37) 99999-0001'
  eq "$1 B13 chave estrangeira ⇒ NULL" "$(cli "'+33987654321'")" "NULO"
  eq "$1 B14 chave NULL ⇒ NULL" "$(cli "NULL")" "NULO"
  eq "$1 B15 chave não canônica (com máscara) ⇒ NULL" "$(cli "'(37) 99999-0001'")" "NULO"
  limpa; perfil "$C1" '(20) 99999-0001'
  eq "$1 B16 DDD inexistente ⇒ NULL" "$(cli "'20999990001'")" "NULO"

  echo "  ── inbound (whatsapp_inbound_registrar cria a conversa com o vínculo da RPC)"
  limpa; perfil "$C1" '(37) 99999-0001'
  q "INSERT INTO public.carteira_assignments (customer_user_id, owner_user_id) VALUES ('$C1', '$S')" >/dev/null
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w1', '5537999990001', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "$1 C1 inbound: titular único ⇒ cliente + operador da carteira" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') || '|' || COALESCE(assigned_operator_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")" "$C1|$S"
  limpa; perfil "$C1" '(37) 99999-0001'; perfil "$C2" '(37) 99999-0001'
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w2', '5537999990001', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "$1 C2 inbound: cadastro duplicado ⇒ conversa sem cliente" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '37999990001'")" "NULO"
  limpa; perfil "$C2" '(37) 3222-0001'
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w3', '5537932220001', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "$1 C3 inbound: fixo cadastrado não vira dono do celular" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '37932220001'")" "NULO"
  limpa; perfil "$C2" '+33 9 87 65 43 21'
  q "SELECT 1 FROM public.whatsapp_inbound_registrar('w4', '5533987654321', 'text', 'oi', NULL, NULL, 'Fulano', true)" >/dev/null
  eq "$1 C4 inbound: cadastro francês não vira dono do (33) 98765-4321" \
     "$(q "SELECT COALESCE(customer_user_id::text,'NULO') FROM public.whatsapp_conversations WHERE phone_key = '33987654321'")" "NULO"
}
echo "── ZONA B/C — vínculo estrito e único"
cenarios "OK"

echo "── ZONA D — FALSIFICAÇÃO (uma camada por vez; controle verde na MESMA invocação)"
q "SELECT pg_get_functiondef('$CLI'::regprocedure)" > "$SAB/cli.sql"
q "SELECT pg_get_functiondef('$REG'::regprocedure)" > "$SAB/reg.sql"
restaura() { P -q -f "$SAB/cli.sql" >/dev/null; P -q -f "$SAB/reg.sql" >/dev/null
  eq "  restaurado ($1)" "$(md5de "$REG")|$(md5de "$CLI")" "$MD5_REG|$MD5_CLI"; }
sabota() { # <rótulo> → roda os cenários em silêncio e exige ≥1 vermelho
  # shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), definidos no setup carregado por "."
  QUIETO=1; local p0=$PASS f0=$FAIL; cenarios "SAB"; local falhas=$((FAIL - f0)); PASS=$p0; FAIL=$f0
  # shellcheck disable=SC2034
  QUIETO=0
  if [ "$falhas" -gt 0 ]; then ok "$1 fica VERMELHO ($falhas falha(s))"; else bad "$1 passou — a prova não discrimina"; fi
}
# D1: a regra antiga (variantes LARGAS, primeiro casamento)
q "CREATE OR REPLACE FUNCTION public.whatsapp_cliente_do_telefone(p_chave text) RETURNS uuid
   LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS \$f\$
   SELECT pr.user_id FROM public.profiles pr WHERE pr.phone IS NOT NULL
      AND public.whatsapp_phone_candidates(pr.phone) && public.whatsapp_phone_candidates(p_chave)
    ORDER BY pr.user_id LIMIT 1 \$f\$" >/dev/null
sabota "D1 primeiro casamento largo (regra antiga)"; restaura D1
# D2: titular pela variante LARGA (whatsapp_phone_candidates) em vez da chave estrita
alheio "$CLI" 'private.whatsapp_consentimento_chave(pr.phone) = ANY (v.var)' 'public.whatsapp_phone_candidates(pr.phone) && public.whatsapp_phone_candidates(p_chave)'
sabota "D2 titular por variante larga"; restaura D2
# D3: sem o veto dos vínculos largos
alheio "$CLI" 'AND NOT EXISTS (SELECT 1 FROM largo l WHERE l.u <> (SELECT t.u FROM titular t))' ''
sabota "D3 sem veto dos vínculos largos"; restaura D3
# D4: sem exigir titular único (pega o menor)
alheio "$CLI" 'WHEN (SELECT count(*) FROM titular) = 1' 'WHEN (SELECT count(*) FROM titular) >= 1'
alheio "$CLI" 'THEN (SELECT t.u FROM titular t)' 'THEN (SELECT min(t.u::text)::uuid FROM titular t)'
alheio "$CLI" 'WHERE l.u <> (SELECT t.u FROM titular t)' 'WHERE l.u NOT IN (SELECT t.u FROM titular t)'
sabota "D4 sem unicidade do titular"; restaura D4
# D5: só a chave exata (sem a variante simétrica do 9) — recall legítimo
alheio "$CLI" '= ANY (v.var)' '= p_chave'
sabota "D5 sem a variante simétrica do 9"; restaura D5
# D6: o registrar com o SELECT antigo (a RPC certa, mas o inbound não a usa)
alheio "$REG" 'v_cliente := public.whatsapp_cliente_do_telefone(v_chave);' 'SELECT pr.user_id INTO v_cliente FROM public.profiles pr WHERE pr.phone IS NOT NULL AND public.whatsapp_phone_candidates(pr.phone) && public.whatsapp_phone_candidates(v_chave) ORDER BY pr.user_id LIMIT 1;'
sabota "D6 inbound com o primeiro casamento"; restaura D6
cenarios "CTL"   # controle verde na mesma invocação
# D7: a PÓS pega um corpo errado (espelho da migration, nunca supabase/migrations/)
python3 - "$NOVA" "$SAB/sab.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
velho = "WHEN (SELECT count(*) FROM titular) = 1"
assert t.count(velho) == 1, "espelho: âncora não encontrada 1x"
open(sys.argv[2], "w", encoding="utf-8").write(t.replace(velho, "WHEN (SELECT count(*) FROM titular) >= 1"))
PY
if P -q -1 -f "$SAB/sab.sql" > "$SAB/s.log" 2>&1; then bad "D7 PÓS não pegou corpo errado"
else tem "D7 PÓS aborta com corpo errado" "$(cat "$SAB/s.log")" "FALHOU"; fi
eq "D8 rollback do espelho manteve os corpos certos" "$(md5de "$REG")|$(md5de "$CLI")" "$MD5_REG|$MD5_CLI"

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_VINCULO_OK"
[ "$FAIL" -eq 0 ]
