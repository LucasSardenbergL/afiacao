#!/usr/bin/env bash
# ╔═════════════════════════════════════════════════════════════════
# PROVA PG17 — Canal WhatsApp PR-6, follow-up Codex D4-r9 #3 (P2): cadência da proposta em HORAS.
# Migration sob prova: 20261221140000_whatsapp_cadencia_em_horas.sql, sobre a REAL do PR-6 (20261213120000) e o
# mesmo ambiente do db/test-whatsapp-disparo-rota.sh (o setup é lido de lá até a ZONA 2, para não divergir).
# Rode: bash db/test-whatsapp-cadencia-em-horas.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-cadencia-em-horas.sh
# ╚═════════════════════════════════════════════════════════════════
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE="$REPO_ROOT/db/test-whatsapp-disparo-rota.sh"
export PGPORT_TEST="${PGPORT_TEST:-5487}"
SETUP="$(mktemp "/tmp/setup-cadencia.XXXXXX")"
LIM=$(grep -n "ZONA 2 — MIGRATION REAL" "$BASE" | head -1 | cut -d: -f1)
[ -n "$LIM" ] || { echo "❌ setup: marcador da ZONA 2 não encontrado em $BASE"; exit 1; }
sed -n "1,$((LIM - 2))p" "$BASE" | grep -v '^REPO_ROOT=' > "$SETUP"
# shellcheck disable=SC1090
. "$SETUP"
rm -f "$SETUP"

NOVA="$REPO_ROOT/supabase/migrations/20261221140000_whatsapp_cadencia_em_horas.sql"
ELEG="public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer,text)"

echo "── ZONA A — aplicação"
P -q -1 -f "$MIG" > "$SAB/a.log" 2>&1 || { bad "A0 migration do PR-6 falhou: $(head -c 600 "$SAB/a.log")"; exit 1; }
if P -q -1 -f "$NOVA" > "$SAB/n.log" 2>&1; then ok "A1 migration nova aplica (PRE + corpo + PÓS)"
else bad "A1 migration nova falhou: $(grep -m5 -E 'ERROR|FALHOU' "$SAB/n.log" || head -c 600 "$SAB/n.log")"; exit 1; fi
if P -q -1 -f "$NOVA" > "$SAB/n2.log" 2>&1; then ok "A2 re-aplicação idempotente"
else bad "A2 re-aplicação falhou: $(head -c 600 "$SAB/n2.log")"; fi
eq "A3 corpo vivo = o desta migration" "$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$ELEG'::regprocedure")" "22531eea10091319189c3f10114e1288"
eq "A4 anon/authenticated sem EXECUTE, service_role com" \
   "$(q "SELECT has_function_privilege('anon', '$ELEG'::regprocedure, 'EXECUTE')::text || has_function_privilege('authenticated', '$ELEG'::regprocedure, 'EXECUTE')::text || has_function_privilege('service_role', '$ELEG'::regprocedure, 'EXECUTE')::text")" \
   "falsefalsetrue"

# corpo alheio vivo ⇒ PRE aborta sem sobrescrever
alheio() { q "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('$ELEG'::regprocedure), '$1', '$2'); END \$x\$;" >/dev/null; }
alheio '#variable_conflict use_column' '#variable_conflict use_column
-- alheio'
if P -q -1 -f "$NOVA" > "$SAB/g.log" 2>&1; then bad "A5 PRE não pegou corpo alheio"
else tem "A5 PRE aborta com corpo alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU: corpo alheio vivo"; fi
alheio '#variable_conflict use_column
-- alheio' '#variable_conflict use_column'
eq "A6 corpo restaurado" "$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$ELEG'::regprocedure")" "22531eea10091319189c3f10114e1288"

echo "── ZONA B — cadência independente do TimeZone da sessão (cenário do Codex D4-r9 #3)"
# Sydney sai do horário de verão em 2027-04-04 03:00 AEDT = 2027-04-03 16:00 UTC = 13:00 SP.
# Proposta anterior em 2027-03-20 12:30 SP; cadência 14 dias. Às 13:00 SP de 03/04 o limite em HORAS é 20/03 13:00 SP
# (proposta NÃO recente); com dia civil em Sydney o limite recuaria para 12:00 SP e a proposta voltaria a ser recente.
X=e0000000-0000-0000-0000-000000000001
q "TRUNCATE public.whatsapp_disparo_rota_log;
   INSERT INTO public.whatsapp_disparo_rota_log (execucao_id, data_rota, customer_user_id, decisao, motivo, dedupe_key, phone_key, phone_keys, decidido_ate)
   VALUES ('$X', '2027-03-21', '$C1', 'enviado', 'x', 'proposta:$C1:2027-03-21', '$K1', ARRAY['$K1'], timestamptz '2027-03-20 12:30:00-03');" >/dev/null
rec() { Pq -c "SET TimeZone = '$1';" -c "SELECT proposta_recente FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1']::uuid[], timestamptz '$2', 7, 14)" | tail -1; }
cenarios() {
  eq "$1 UTC 13:00:00 SP ⇒ não recente"       "$(rec UTC '2027-04-03 13:00:00-03')" "f"
  eq "$1 Sydney 13:00:00 SP ⇒ não recente"    "$(rec Australia/Sydney '2027-04-03 13:00:00-03')" "f"
  eq "$1 Sydney 12:29:59 SP ⇒ recente"        "$(rec Australia/Sydney '2027-04-03 12:29:59-03')" "t"
  eq "$1 Sydney 12:30:00 SP (=336 h) ⇒ recente" "$(rec Australia/Sydney '2027-04-03 12:30:00-03')" "t"
  eq "$1 Sydney 12:30:01 SP ⇒ não recente"    "$(rec Australia/Sydney '2027-04-03 12:30:01-03')" "f"
  eq "$1 São Paulo 13:00:00 SP ⇒ não recente" "$(rec America/Sao_Paulo '2027-04-03 13:00:00-03')" "f"
}
cenarios "B"

echo "── ZONA C — FALSIFICAÇÃO (controle verde na MESMA invocação)"
# C1: o corpo ANTIGO (dia civil) reprova o cenário em Sydney — prova que a ZONA B discrimina o bug
alheio 'make_interval(hours => 24 * p_cadencia_dias)' 'make_interval(days => p_cadencia_dias)'
eq "C0 sabotado: corpo antigo vivo" "$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$ELEG'::regprocedure")" "8ee01e167d36b84bdd61a9a299d32124"
# shellcheck disable=SC2034  # QUIETO é lido por ok()/bad(), definidos no setup carregado por "."
QUIETO=1; PASS0=$PASS; FAIL0=$FAIL
cenarios "SAB"
FALHAS_SAB=$((FAIL - FAIL0)); PASS=$PASS0; FAIL=$FAIL0
# shellcheck disable=SC2034  # idem: lido por ok()/bad()
QUIETO=0
if [ "$FALHAS_SAB" -gt 0 ]; then ok "C1 corpo antigo fica VERMELHO na ZONA B ($FALHAS_SAB falha(s))"
else bad "C1 corpo antigo passou na ZONA B — o teste não discrimina o bug"; fi
# o corpo antigo é aceito pelo PRE (é o do PR-6) e a migration o substitui de volta
if P -q -1 -f "$NOVA" > "$SAB/r.log" 2>&1; then ok "C2 migration substitui o corpo antigo"
else bad "C2 falhou: $(head -c 600 "$SAB/r.log")"; fi
cenarios "CTL"   # controle verde na mesma invocação
# C3: a PÓS pega um corpo errado (espelho da migration, nunca supabase/migrations/)
python3 - "$NOVA" "$SAB/sab.sql" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
velho = "COALESCE(p.em >= p_agora - make_interval(hours => 24 * p_cadencia_dias), false)"
assert t.count(velho) == 1, "espelho: âncora do corpo não encontrada 1x"
open(sys.argv[2], "w", encoding="utf-8").write(t.replace(velho, "COALESCE(p.em >= p_agora - make_interval(days => p_cadencia_dias), false)"))
PY
if P -q -1 -f "$SAB/sab.sql" > "$SAB/s.log" 2>&1; then bad "C3 PÓS não pegou corpo errado"
else tem "C3 PÓS aborta com corpo errado" "$(cat "$SAB/s.log")" "PÓS FALHOU: corpo"; fi
eq "C4 rollback do espelho manteve o corpo certo" "$(q "SELECT md5(prosrc) FROM pg_proc WHERE oid = '$ELEG'::regprocedure")" "22531eea10091319189c3f10114e1288"

echo
echo "PASS=$PASS FAIL=$FAIL (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_CADENCIA_OK"
[ "$FAIL" -eq 0 ]
