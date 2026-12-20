#!/usr/bin/env bash
# test-recebimento-1-5-intencao-atomica.sh — prova EXECUTADA do PR 1.5 do Recebimento
# (db/2026-12-16-recebimento-1-5-intencao-atomica.sql). Money-path: estoque/fiscal.
#
# PG17 descartável com nfe_recebimentos/nfe_efetivacao_tentativas e o claim_nfe_efetivacao_lock
# como na PROD (psql-ro 2026-12-15: corpo md5 1b66e565…, EXECUTE só service_role), com os default
# privileges do Supabase (função nova em public nasce executável por anon/authenticated). Aplica o
# arquivo REAL 2× e prova:
#   · L — o lock tem TTL ÚNICO no banco (cutoff de 5 min do cron não rouba lock de 6 min) e o token
#     tem de estar a ±60 s do relógio do banco;
#   · I — a intenção só grava com a posse, e com folga até o TTL; argumento inválido = 22023;
#   · U — no máximo UMA intenção de Concluir por NF (23505), as outras escritas repetem;
#   · G — anon/authenticated não executam a RPC nova (42501), service_role executa;
#   · P — PRE aborta com corpo vivo desconhecido e com duplicata de Concluir.
# --falsificar: controle verde + sabotagens num ESPELHO em tmp, cada uma exigindo VERMELHO no
# assert específico. Recibo `SABOTAGENS: <v> vermelhas / <f> falhas`. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-16-recebimento-1-5-intencao-atomica.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5495}"
SLUG="recebimento-1-5-intencao"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
[ -f "$SQL_REAL" ] || { echo "INFRA: ausente $SQL_REAL"; exit 3; }
# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null

DBN="prove"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DBN" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

# ── a prod (psql-ro 2026-12-15) ──
cat > "$WORK/prereq.sql" <<'SQL'
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
CREATE TABLE public.nfe_recebimentos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  status varchar DEFAULT 'pendente',
  efetivacao_lock_at timestamptz
);
CREATE TABLE public.nfe_efetivacao_tentativas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  tentativa integer NOT NULL,
  operacao text NOT NULL,
  item_id uuid,
  sucesso boolean,
  erro text,
  omie_status text,
  created_at timestamptz NOT NULL DEFAULT now(),
  fase text NOT NULL DEFAULT 'resultado',
  detalhe jsonb,
  execucao_id uuid,
  executado_por uuid,
  versao text,
  CONSTRAINT nfe_efetivacao_tentativas_fase_sucesso_check
    CHECK (fase IN ('intencao', 'resultado') AND ((fase = 'intencao') = (sucesso IS NULL)))
);
ALTER TABLE public.nfe_efetivacao_tentativas ENABLE ROW LEVEL SECURITY;
CREATE OR REPLACE FUNCTION public.claim_nfe_efetivacao_lock(p_nfe_id uuid, p_lock_ts timestamp with time zone, p_cutoff timestamp with time zone)
 RETURNS TABLE(id uuid)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.nfe_recebimentos AS n
     SET efetivacao_lock_at = p_lock_ts
   WHERE n.id = p_nfe_id
     AND (n.efetivacao_lock_at IS NULL OR n.efetivacao_lock_at < p_cutoff)
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.id;
$function$;
REVOKE ALL ON FUNCTION public.claim_nfe_efetivacao_lock(uuid, timestamptz, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_nfe_efetivacao_lock(uuid, timestamptz, timestamptz) TO service_role;
INSERT INTO public.nfe_recebimentos (id, status) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'conferido'),
  ('00000000-0000-0000-0000-0000000000a2', 'conferido'),
  ('00000000-0000-0000-0000-0000000000a3', 'descartado'),
  ('00000000-0000-0000-0000-0000000000a4', 'conferido');
-- service_role na prod: BYPASSRLS + DML nas tabelas (o stub não dá nenhum dos dois).
ALTER ROLE service_role BYPASSRLS;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.nfe_efetivacao_tentativas, public.nfe_recebimentos TO service_role;
SQL

PASS=0; FAIL=0; FALHAS=""
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); FALHAS="$FALHAS $1"; echo "  FAIL $1 — $2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1" "esperado [$3], veio [$2]"; fi; }
# Negativo: passa só com a SQLSTATE ESPERADA (outra qualquer, ou nenhuma, = vermelho).
espera_sqlstate() { # <id> <sqlstate> <sql>
  local out
  out="$(P -tA -c "DO \$t\$ BEGIN $3; RAISE EXCEPTION USING ERRCODE = 'ZZ999', MESSAGE = 'passou sem erro'; EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'pegou-o-esperado'; END \$t\$" 2>&1 || true)"
  case "$out" in *pegou-o-esperado*) ok "$1 (SQLSTATE $2)";; *) bad "$1" "esperava SQLSTATE $2: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)";; esac
}
A1="'00000000-0000-0000-0000-0000000000a1'"; A2="'00000000-0000-0000-0000-0000000000a2'"; A3="'00000000-0000-0000-0000-0000000000a3'"
# claim como a edge chama: token = agora (± desvio), cutoff = agora - <min>
claim() { Pq -c "SELECT count(*) FROM claim_nfe_efetivacao_lock($1, now() + interval '$2', now() - interval '$3')"; }
setlock() { P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = now() - interval '$2' WHERE id = $1" >/dev/null; }
DET_PADRAO='{"x":1}'
intencao() { # <nfe> <lock expr> <operacao> [detalhe]
  local det="${4:-$DET_PADRAO}"
  Pq -c "SELECT registrar_intencao_efetivacao_nfe($1, $2, 1, '$3', '$det'::jsonb, gen_random_uuid(), gen_random_uuid(), 'v2.1')"
}
# Sincronia pela AQUISIÇÃO (re-verificação Codex P2): a sessão que segura a linha toma o advisory
# DEPOIS do FOR UPDATE; ver o advisory concedido prova que a linha já está trancada. Sem isso, um
# `sleep` fixo deixava T1/T2 intermitentes em CI carregada.
espera_trava() { # <chave advisory>
  local _
  for _ in $(seq 1 100); do
    [ "$(Pq -c "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = $1 AND granted")" = 1 ] && return 0
    sleep 0.1
  done
  echo "INFRA: a sessão que segura a trava não a tomou em 10 s"; exit 3
}
LOCK_A1="(SELECT efetivacao_lock_at FROM nfe_recebimentos WHERE id = $A1)"

suite() { # <arquivo sql> <rótulo>
  local SQL="$1" ROT="$2"
  PASS=0; FAIL=0; FALHAS=""
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q -f "$WORK/prereq.sql" >/dev/null
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") ═══"

  if P -q -1 -f "$SQL" >"$WORK/a00.log" 2>&1; then ok "A00 aplica"; else bad "A00" "$(tr '\n' ' ' < "$WORK/a00.log" | cut -c1-300)"; fi
  if P -q -1 -f "$SQL" >"$WORK/a01.log" 2>&1; then ok "A01 reaplica (idempotente)"; else bad "A01" "$(tr '\n' ' ' < "$WORK/a01.log" | cut -c1-300)"; fi

  # ── L: lock ──
  eq "L1 lock livre → toma" "$(claim "$A1" '0 seconds' '10 minutes')" "1"
  setlock "$A1" '6 minutes'
  eq "L2 lock de 6 min com cutoff de 5 min (o cron) → NÃO toma (TTL único 10 min)" "$(claim "$A1" '0 seconds' '5 minutes')" "0"
  setlock "$A1" '11 minutes'
  eq "L3 lock de 11 min → toma" "$(claim "$A1" '0 seconds' '10 minutes')" "1"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = NULL WHERE id = $A2" >/dev/null
  eq "L4 token 5 min no futuro (relógio da edge adiantado) → não toma" "$(claim "$A2" '5 minutes' '10 minutes')" "0"
  eq "L5 token 5 min no passado (relógio atrasado) → não toma" "$(claim "$A2" '-5 minutes' '10 minutes')" "0"
  eq "L6 NF descartada → não toma" "$(claim "$A3" '0 seconds' '10 minutes')" "0"

  # ── I: intenção com posse ──
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = now() - interval '1 minute' WHERE id = $A1" >/dev/null
  eq "I1 dono do lock → grava" "$(intencao "$A1" "$LOCK_A1" alterar_recebimento '{"itens":[1]}')" "t"
  eq "I1b a linha é intenção sem desfecho, com o detalhe" \
     "$(Pq -c "SELECT fase || ':' || coalesce(sucesso::text, 'null') || ':' || (detalhe->>'itens') FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A1")" "intencao:null:[1]"
  eq "I2 lock de OUTRO → false, nada gravado" "$(intencao "$A1" "now() - interval '2 minutes'" alterar_etapa)" "f"
  eq "I2b nenhuma linha nova" "$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A1")" "1"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = now() - interval '8 minutes' WHERE id = $A1" >/dev/null
  eq "I3 dono mas sem folga (lock de 8 min) → false" "$(intencao "$A1" "$LOCK_A1" alterar_etapa)" "f"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = now() WHERE id = $A1" >/dev/null
  espera_sqlstate "I4 operação desconhecida" 22023 \
    "PERFORM registrar_intencao_efetivacao_nfe($A1, $LOCK_A1, 1, 'consultar', '{}'::jsonb, NULL, NULL, 'v')"
  espera_sqlstate "I5 detalhe ausente" 22023 \
    "PERFORM registrar_intencao_efetivacao_nfe($A1, $LOCK_A1, 1, 'alterar_etapa', NULL, NULL, NULL, 'v')"

  # ── U: Concluir único ──
  eq "U1 1ª intenção de Concluir → grava" "$(intencao "$A1" "$LOCK_A1" concluir_recebimento)" "t"
  espera_sqlstate "U2 2ª intenção de Concluir na MESMA NF (outra tentativa) → recusada" 23505 \
    "PERFORM registrar_intencao_efetivacao_nfe($A1, $LOCK_A1, 2, 'concluir_recebimento', '{}'::jsonb, NULL, NULL, 'v')"
  espera_sqlstate "U2b nem por INSERT direto (SET ROLE service_role)" 23505 \
    "SET LOCAL ROLE service_role; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, fase) VALUES ($A1, 9, 'concluir_recebimento', 'intencao')"
  eq "U3 SET repete: 2ª intenção de Alterar → grava" "$(intencao "$A1" "$LOCK_A1" alterar_recebimento)" "t"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = now() WHERE id = $A2" >/dev/null
  eq "U4 Concluir de OUTRA NF → grava" "$(intencao "$A2" "(SELECT efetivacao_lock_at FROM nfe_recebimentos WHERE id = $A2)" concluir_recebimento)" "t"

  # ── T: relógio lido DEPOIS da trava + lock_timeout (duas sessões, espera real) ──
  A4="'00000000-0000-0000-0000-0000000000a4'"
  LOCK_A4="(SELECT efetivacao_lock_at FROM nfe_recebimentos WHERE id = $A4)"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp() - interval '6 minutes 57 seconds' WHERE id = $A4" >/dev/null
  P -q -c "BEGIN; SELECT 1 FROM nfe_recebimentos WHERE id = $A4 FOR UPDATE; SELECT pg_advisory_lock(4241); SELECT pg_sleep(4); COMMIT;" >/dev/null 2>&1 &
  segura=$!
  espera_trava 4241
  eq "T1 dono que esperou a trava ~4 s passa dos 7 min → false (relógio depois do FOR UPDATE)" \
     "$(Pq -c "BEGIN; SELECT registrar_intencao_efetivacao_nfe($A4, $LOCK_A4, 1, 'alterar_etapa', '{}'::jsonb, NULL, NULL, 'v'); COMMIT;" | grep -E '^[tf]$')" "f"
  wait "$segura" || true
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp() WHERE id = $A4" >/dev/null
  P -q -c "BEGIN; SELECT 1 FROM nfe_recebimentos WHERE id = $A4 FOR UPDATE; SELECT pg_advisory_lock(4242); SELECT pg_sleep(8); COMMIT;" >/dev/null 2>&1 &
  segura=$!
  espera_trava 4242
  espera_sqlstate "T2 trava presa por 8 s → desiste em 5 s (lock_timeout da função)" 55P03 \
    "PERFORM registrar_intencao_efetivacao_nfe($A4, $LOCK_A4, 1, 'alterar_etapa', '{}'::jsonb, NULL, NULL, 'v')"
  wait "$segura" || true

  # ── G: grants ──
  espera_sqlstate "G1 authenticated não executa" 42501 \
    "SET LOCAL ROLE authenticated; PERFORM registrar_intencao_efetivacao_nfe($A2, now(), 1, 'alterar_etapa', '{}'::jsonb, NULL, NULL, 'v')"
  espera_sqlstate "G2 anon não executa" 42501 \
    "SET LOCAL ROLE anon; PERFORM registrar_intencao_efetivacao_nfe($A2, now(), 1, 'alterar_etapa', '{}'::jsonb, NULL, NULL, 'v')"
  eq "G3 service_role executa" "$(Pq -c "SELECT has_function_privilege('service_role', 'public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)', 'EXECUTE')")" "t"
  eq "G4 claim segue fechado para authenticated" "$(Pq -c "SELECT has_function_privilege('authenticated', 'public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)', 'EXECUTE')")" "f"

  # ── P: PRE ── (ordem do PRE: claim → RPC → tabelas → duplicatas; aqui de trás pra frente)
  P -q -c "DROP INDEX uq_nfe_concluir_intencao; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, fase) VALUES ($A1, 9, 'concluir_recebimento', 'intencao')" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p2.log" 2>&1; then bad "P2" "aplicou sobre Concluir duplicado"
  elif grep -q "PRE FALHOU: 1 NF(s) já com 2+ intenções de Concluir" "$WORK/p2.log"; then ok "P2 PRE aborta com Concluir duplicado preexistente"
  else bad "P2" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p2.log" | cut -c1-200)"; fi
  P -q -c "DROP FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text); CREATE FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$ SELECT true \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p3.log" 2>&1; then bad "P3" "aplicou sobre RPC com corpo desconhecido"
  elif grep -q "PRE FALHOU: registrar_intencao_efetivacao_nfe já existe com outro corpo" "$WORK/p3.log"; then ok "P3 PRE aborta com RPC de outro corpo"
  else bad "P3" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p3.log" | cut -c1-200)"; fi
  P -q -c "CREATE OR REPLACE FUNCTION public.claim_nfe_efetivacao_lock(p_nfe_id uuid, p_lock_ts timestamptz, p_cutoff timestamptz) RETURNS TABLE(id uuid) LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$ SELECT NULL::uuid WHERE false \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p1.log" 2>&1; then bad "P1" "aplicou sobre corpo vivo desconhecido"
  elif grep -q "PRE FALHOU: claim_nfe_efetivacao_lock" "$WORK/p1.log"; then ok "P1 PRE aborta com corpo vivo desconhecido"
  else bad "P1" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p1.log" | cut -c1-200)"; fi

  echo "  ── $ROT: $PASS ok / $FAIL falhas${FALHAS:+ ·$FALHAS}"
}

if [ "$MODO" = normal ]; then
  suite "$SQL_REAL" "REAL"
  echo "PASS=$PASS FAIL=$FAIL"
  if [ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]; then echo "RESULTADO: VERDE ($PASS asserts)"; exit 0; fi
  echo "RESULTADO: VERMELHO"; exit 1
fi

suite "$SQL_REAL" "CONTROLE"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ] || { echo "CONTROLE VERMELHO — falsificação sem linha de base"; exit 1; }
# `nome:ASSERT` — o assert que TEM de ficar vermelho. As que mexem no claim desligam o PÓS de md5
# (senão o PÓS aborta o apply antes do assert rodar); `md5_pos_pega` prova que o PÓS pega sozinho.
SABOTAGENS="
ttl_do_chamador:L2
relogio_livre:L4
md5_pos_pega:A00
posse_ignorada:I2
sem_folga:I3
relogio_da_transacao:T1
sem_lock_timeout:T2
operacao_livre:I4
concluir_repetivel:U2
indice_fraco_pos_pega:A00
grants_abertos:A00
md5_rpc_pos_pega:A00
pre_sem_md5:P1
pre_aceita_dup:P2
pre_aceita_rpc:P3
"
# A00 é o PÓS: o vermelho tem de ser pela mensagem DELE, não por qualquer erro de apply.
msg_a00() {
  case "$1" in
    md5_pos_pega) echo "POS FALHOU: claim_nfe_efetivacao_lock com corpo inesperado" ;;
    indice_fraco_pos_pega) echo "POS FALHOU: índice único de Concluir ausente" ;;
    grants_abertos) echo "POS FALHOU: EXECUTE de anon" ;;
    md5_rpc_pos_pega) echo "POS FALHOU: registrar_intencao_efetivacao_nfe com corpo inesperado" ;;
    *) echo "" ;;
  esac
}
POS_ANC="  IF v_md5 IS DISTINCT FROM '61e8f0f84683720be85eee6d379a55d4' THEN"
POS_SUB="  IF false THEN"
RPC_POS_ANC="  IF v_md5 IS DISTINCT FROM '38a82f07a1692a379009cf037367e08b' THEN"
IDX_POS_ANC="  IF v_def IS DISTINCT FROM"; IDX_POS_SUB="  IF false AND v_def IS DISTINCT FROM"
RELOGIO="     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
"
FOLGA="  IF p_lock_ts < clock_timestamp() - interval '7 minutes' THEN"
ancora_de() {
  ANC2=""; SUB2=""
  case "$1" in
    ttl_do_chamador) ANC="< LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))"; SUB="< p_cutoff)"; ANC2="$POS_ANC"; SUB2="$POS_SUB" ;;
    relogio_livre) ANC="$RELOGIO"; SUB=""; ANC2="$POS_ANC"; SUB2="$POS_SUB" ;;
    md5_pos_pega) ANC="$RELOGIO"; SUB="" ;;
    posse_ignorada) ANC="   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts"; SUB="   WHERE n.id = p_nfe_id"; ANC2="$RPC_POS_ANC"; SUB2="$POS_SUB" ;;
    sem_folga) ANC="$FOLGA"; SUB="  IF false THEN"; ANC2="$RPC_POS_ANC"; SUB2="$POS_SUB" ;;
    relogio_da_transacao) ANC="$FOLGA"; SUB="  IF p_lock_ts < now() - interval '7 minutes' THEN"; ANC2="$RPC_POS_ANC"; SUB2="$POS_SUB" ;;
    sem_lock_timeout) ANC=" SET lock_timeout TO '5s'
"; SUB=""; ANC2="ARRAY['search_path=public', 'lock_timeout=5s']"; SUB2="ARRAY['search_path=public']" ;;
    operacao_livre) ANC="  IF p_operacao IS NULL OR p_operacao NOT IN"; SUB="  IF false AND p_operacao NOT IN"; ANC2="$RPC_POS_ANC"; SUB2="$POS_SUB" ;;
    concluir_repetivel) ANC="CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_concluir_intencao"; SUB="CREATE INDEX IF NOT EXISTS uq_nfe_concluir_intencao"; ANC2="$IDX_POS_ANC"; SUB2="$IDX_POS_SUB" ;;
    indice_fraco_pos_pega) ANC="CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_concluir_intencao"; SUB="CREATE INDEX IF NOT EXISTS uq_nfe_concluir_intencao" ;;
    grants_abertos) ANC="REVOKE ALL ON FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) FROM anon, authenticated;"; SUB="" ;;
    md5_rpc_pos_pega) ANC="$FOLGA"; SUB="  IF p_lock_ts < clock_timestamp() - interval '8 minutes' THEN" ;;
    pre_sem_md5) ANC="RAISE EXCEPTION 'PRE FALHOU: claim_nfe_efetivacao_lock vivo"; SUB="RAISE NOTICE 'x" ;;
    pre_aceita_dup) ANC="RAISE EXCEPTION 'PRE FALHOU: % NF(s) já com 2+"; SUB="RAISE NOTICE 'x %" ;;
    pre_aceita_rpc) ANC="RAISE EXCEPTION 'PRE FALHOU: registrar_intencao_efetivacao_nfe já existe"; SUB="RAISE NOTICE 'x" ;;
    *) echo "INFRA: sabotagem sem âncora: $1"; exit 3 ;;
  esac
}
VERM=0; FALS=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; alvo="${par##*:}"
  esp="$WORK/espelho-$s.sql"; log="$WORK/sabotagem-$s.log"
  ancora_de "$s"
  cp "$SQL_REAL" "$esp"
  grep -qF -- "$(printf '%s' "$ANC" | head -1)" "$esp" || { echo "INFRA: âncora da sabotagem '$s' não existe no arquivo"; exit 3; }
  ANC="$ANC" SUB="$SUB" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  if [ -n "$ANC2" ]; then
    grep -qF -- "$ANC2" "$esp" || { echo "INFRA: âncora 2 da sabotagem '$s' não existe"; exit 3; }
    ANC="$ANC2" SUB="$SUB2" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  ! cmp -s "$esp" "$SQL_REAL" || { echo "INFRA: sabotagem '$s' não mudou nada"; exit 3; }
  suite "$esp" "SABOTAGEM $s" >"$log" 2>&1 || true
  grep -E "^  ── " "$log" | cut -c1-200
  msg="$(msg_a00 "$s")"
  if [ "$alvo" = A00 ] && [ -z "$msg" ]; then echo "INFRA: sabotagem '$s' mira A00 sem mensagem esperada"; exit 3; fi
  if grep -q "^  FAIL ${alvo} " "$log" && { [ -z "$msg" ] || grep "^  FAIL A00 " "$log" | grep -qF -- "$msg"; }; then
    VERM=$((VERM+1)); echo "  → vermelho em $alvo, como exigido"
  else
    FALS=$((FALS+1)); echo "  → FALSIFICAÇÃO FALHOU: $alvo seguiu verde em $s"
  fi
done
echo "SABOTAGENS: $VERM vermelhas / $FALS falhas"
[ "$FALS" -eq 0 ] && [ "$VERM" -gt 0 ] && { echo "RESULTADO: FALSIFICAÇÃO OK"; exit 0; }
echo "RESULTADO: FALSIFICAÇÃO VERMELHA"; exit 1
