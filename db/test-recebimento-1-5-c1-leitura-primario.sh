#!/usr/bin/env bash
# test-recebimento-1-5-c1-leitura-primario.sh — prova EXECUTADA do PR 1.5-C1 do Recebimento
# (db/2026-12-20-recebimento-1-5-c1-leitura-primario.sql). Money-path: estoque/fiscal.
#
# PG17 descartável com nfe_recebimentos/warehouses/nfe_efetivacao_tentativas como na PROD (psql-ro
# 2026-12-20) e o DEFAULT ACL da prod (função nova em public nasce executável por anon,
# authenticated, service_role e sandbox_exec_*). Aplica o arquivo REAL 2× e prova:
#   · R — a RPC só responde ao DONO do lock e com a testemunha `consulta_pendente` DESTA execução,
#     desta NF e desta operação (RCB01/RCB02);
#   · H — o conjunto: escrita/evidência/pendência; sem os pares pendente+resolvida da mesma execução;
#     pendência alheia, sem execução legível e resolução órfã FICAM; a evidência da execução pareada
#     FICA; total = linhas; ordem created_at desc, id desc;
#   · T — teto de 1.000 (RCB03) contando só o conjunto, e pares resolvidos não contam;
#   · G — allowlist: anon/authenticated/sandbox_exec não executam (42501); service_role EXECUTA;
#   · P — PRE aborta com corpo vivo desconhecido.
# --falsificar: controle verde + sabotagens num ESPELHO em tmp, cada uma exigindo VERMELHO no
# assert específico, com a suíte tendo TERMINADO (vermelho por infra não conta).
# Recibo `SABOTAGENS: <v> vermelhas / <f> falhas`. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-20-recebimento-1-5-c1-leitura-primario.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5496}"
SLUG="recebimento-1-5-c1"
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

# ── a prod (psql-ro 2026-12-20) ──
cat > "$WORK/prereq.sql" <<'SQL'
DO $$ BEGIN CREATE ROLE sandbox_exec_fzvklzpomgnyikkfkzai; EXCEPTION WHEN duplicate_object THEN NULL; END $$;
-- DEFAULT ACL da prod para funções do postgres em public (pg_default_acl, psql-ro 2026-12-20).
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role, sandbox_exec_fzvklzpomgnyikkfkzai;
CREATE TABLE public.warehouses (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), code text NOT NULL);
CREATE TABLE public.nfe_recebimentos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  numero_nfe text,
  status varchar DEFAULT 'pendente',
  omie_id_receb bigint,
  chave_acesso text UNIQUE,
  warehouse_id uuid REFERENCES public.warehouses(id),
  efetivacao_tentativas integer DEFAULT 0,
  alterar_recebimento_ok boolean DEFAULT false,
  alterar_etapa_ok boolean DEFAULT false,
  concluir_recebimento_ok boolean DEFAULT false,
  efetivacao_erro text,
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
ALTER TABLE public.nfe_recebimentos ENABLE ROW LEVEL SECURITY;
INSERT INTO public.warehouses (id, code) VALUES ('00000000-0000-0000-0000-0000000000b1', 'oben');
INSERT INTO public.nfe_recebimentos (id, numero_nfe, status, omie_id_receb, chave_acesso, warehouse_id, efetivacao_erro, efetivacao_lock_at) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '101', 'conferido', 9001, 'CH1', '00000000-0000-0000-0000-0000000000b1', 'motivo velho', '2026-12-20 10:00:00+00'),
  ('00000000-0000-0000-0000-0000000000a2', '102', 'conferido', 9002, 'CH2', NULL, NULL, '2026-12-20 10:00:00+00');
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
A1="'00000000-0000-0000-0000-0000000000a1'::uuid"; A2="'00000000-0000-0000-0000-0000000000a2'::uuid"
LK="'2026-12-20 10:00:00+00'::timestamptz"
EU="'11111111-1111-1111-1111-111111111111'"      # esta execução
OUTRA="'22222222-2222-2222-2222-222222222222'"   # execução anterior, resolvida
ALHEIA="'33333333-3333-3333-3333-333333333333'"  # execução anterior, SEM resolução
lin() { # <nfe> <operacao> <detalhe jsonb> [created_at] [fase]
  local fase="${5:-resultado}" suc="true"
  [ "$fase" = intencao ] && suc="NULL"
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, created_at) VALUES ($1, 1, '$2', $suc, '$fase', $3, ${4:-now()})" >/dev/null
}
ops() { Pq -c "SELECT string_agg(e->>'operacao' || ':' || coalesce(e->'detalhe'->>'execucao', '-'), ',' ORDER BY ord) FROM jsonb_array_elements((SELECT ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)->'historico')) WITH ORDINALITY AS x(e, ord)"; }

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

  # ── R: posse e testemunha ──
  espera_sqlstate "R4 sem testemunha nenhuma → RCB02" RCB02 "PERFORM ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)"
  lin "$A1" consulta_pendente "jsonb_build_object('execucao', $OUTRA)" "now() - interval '3 hours'"
  espera_sqlstate "R5 só a pendência de OUTRA execução → RCB02" RCB02 "PERFORM ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)"
  lin "$A1" consulta_resolvida "jsonb_build_object('execucao', $EU)" "now() - interval '1 day'"
  espera_sqlstate "R6 linha desta execução mas de outra operação → RCB02" RCB02 "PERFORM ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)"
  P -q -c "DELETE FROM nfe_efetivacao_tentativas WHERE operacao = 'consulta_resolvida' AND detalhe->>'execucao' = $EU" >/dev/null
  lin "$A2" consulta_pendente "jsonb_build_object('execucao', $EU)"
  espera_sqlstate "R7 testemunha desta execução em OUTRA NF → RCB02" RCB02 "PERFORM ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)"
  lin "$A1" consulta_pendente "jsonb_build_object('execucao', $EU)" "now()"
  eq "R1 dono do lock + testemunha → responde a NF" \
     "$(Pq -c "SELECT (j->>'numero_nfe') || ':' || (j->>'armazem') || ':' || (j->>'omie_id_receb') || ':' || (j->>'efetivacao_erro') FROM (SELECT ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)->'nfe' AS j) s")" "101:oben:9001:motivo velho"
  espera_sqlstate "R2 lock de OUTRO → RCB01" RCB01 "PERFORM ler_estado_efetivacao_nfe($A1, $LK + interval '1 second', $EU::uuid)"
  espera_sqlstate "R3 NF inexistente → RCB01" RCB01 "PERFORM ler_estado_efetivacao_nfe(gen_random_uuid(), $LK, $EU::uuid)"
  espera_sqlstate "R8 argumento nulo → 22023" 22023 "PERFORM ler_estado_efetivacao_nfe($A1, $LK, NULL)"

  # ── H: conjunto ──
  lin "$A1" consulta_resolvida "jsonb_build_object('execucao', $OUTRA)" "now() - interval '2 hours 59 minutes'"
  lin "$A1" omie_recebida_vista "jsonb_build_object('execucao', $OUTRA, 'origem', 'consultar')" "now() - interval '2 hours 58 minutes'"
  lin "$A1" consulta_pendente "jsonb_build_object('execucao', $ALHEIA)" "now() - interval '2 hours'"
  lin "$A1" consulta_pendente "'{\"sem\":\"execucao\"}'::jsonb" "now() - interval '90 minutes'"
  lin "$A1" consulta_resolvida "jsonb_build_object('execucao', '44444444-4444-4444-4444-444444444444')" "now() - interval '80 minutes'"
  lin "$A1" consulta_pendente "'{\"execucao\":\"nao-uuid\"}'::jsonb" "now() - interval '76 minutes'"
  lin "$A1" consulta_resolvida "'{\"execucao\":\"nao-uuid\"}'::jsonb" "now() - interval '75 minutes'"
  lin "$A1" alterar_recebimento "'{\"itens\":[1]}'::jsonb" "now() - interval '70 minutes'" intencao
  lin "$A1" reconciliado "'{}'::jsonb" "now() - interval '60 minutes'"
  lin "$A1" consultar "'{}'::jsonb" "now() - interval '50 minutes'"
  lin "$A1" diagnostico "'{}'::jsonb" "now() - interval '40 minutes'"
  lin "$A2" alterar_etapa "'{}'::jsonb" "now() - interval '30 minutes'" intencao
  eq "H1-H9 conjunto exato e ordenado (sem o par resolvido; alheia, sem execução, par NÃO-UUID, órfã, evidência pareada e escrita ficam; consultar/diagnóstico/outra NF fora)" \
     "$(ops)" \
     "consulta_pendente:11111111-1111-1111-1111-111111111111,reconciliado:-,alterar_recebimento:-,consulta_resolvida:nao-uuid,consulta_pendente:nao-uuid,consulta_resolvida:44444444-4444-4444-4444-444444444444,consulta_pendente:-,consulta_pendente:33333333-3333-3333-3333-333333333333,omie_recebida_vista:22222222-2222-2222-2222-222222222222"
  eq "H7 total = número de linhas" \
     "$(Pq -c "SELECT ((j->>'total')::int = jsonb_array_length(j->'historico'))::text || ':' || (j->>'total') FROM (SELECT ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid) AS j) s")" "true:9"
  lin "$A1" alterar_etapa "'{}'::jsonb" "'2026-01-01 00:00:00+00'" intencao
  lin "$A1" alterar_etapa "'{}'::jsonb" "'2026-01-01 00:00:00+00'" intencao
  eq "H8 empate de created_at desempata por id desc" \
     "$(Pq -c "SELECT ((h->-1->>'id') < (h->-2->>'id'))::text FROM (SELECT ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)->'historico' AS h) s")" "true"

  # ── T: teto ──
  P -q -c "DELETE FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $A1 AND NOT (operacao = 'consulta_pendente' AND coalesce(detalhe->>'execucao', '') = $EU)" >/dev/null
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe)
           SELECT $A1, 1, o, true, 'resultado', jsonb_build_object('execucao', md5(g::text)::uuid::text)
             FROM generate_series(1, 1500) g, unnest(ARRAY['consulta_pendente','consulta_resolvida']) o" >/dev/null
  eq "T2 3.000 linhas de pares resolvidos não contam para o teto" \
     "$(Pq -c "SELECT ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)->>'total'")" "1"
  P -q -c "INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe)
           SELECT $A1, 1, 'reconciliado', true, 'resultado', '{}'::jsonb FROM generate_series(1, 998)" >/dev/null
  eq "T1a 999 linhas no conjunto → responde" "$(Pq -c "SELECT ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)->>'total'")" "999"
  lin "$A1" reconciliado "'{}'::jsonb"
  espera_sqlstate "T1 1.000 linhas no conjunto → RCB03" RCB03 "PERFORM ler_estado_efetivacao_nfe($A1, $LK, $EU::uuid)"

  # ── G: allowlist ──
  espera_sqlstate "G1 anon não executa" 42501 "SET LOCAL ROLE anon; PERFORM ler_estado_efetivacao_nfe($A2, $LK, $EU::uuid)"
  espera_sqlstate "G2 authenticated não executa" 42501 "SET LOCAL ROLE authenticated; PERFORM ler_estado_efetivacao_nfe($A2, $LK, $EU::uuid)"
  espera_sqlstate "G3 sandbox_exec (default ACL) não executa" 42501 "SET LOCAL ROLE sandbox_exec_fzvklzpomgnyikkfkzai; PERFORM ler_estado_efetivacao_nfe($A2, $LK, $EU::uuid)"
  eq "G4 service_role EXECUTA de fato (NF sem armazém → armazem null)" \
     "$(Pq -c "BEGIN; SET LOCAL ROLE service_role; SELECT coalesce(ler_estado_efetivacao_nfe($A2, $LK, $EU::uuid)->'nfe'->>'armazem', 'null'); COMMIT;" | grep -E '^(null|oben)$')" "null"

  # ── P: PRE ──
  P -q -c "CREATE OR REPLACE FUNCTION public.ler_estado_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamptz, p_execucao_id uuid) RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$ SELECT '{}'::jsonb \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p1.log" 2>&1; then bad "P1" "aplicou sobre RPC com corpo desconhecido"
  elif grep -q "PRE FALHOU: ler_estado_efetivacao_nfe já existe com outro corpo" "$WORK/p1.log"; then ok "P1 PRE aborta com RPC de outro corpo"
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
# `nome:ASSERT` — o assert que TEM de ficar vermelho. Sabotagem no corpo da RPC desliga o PÓS de md5
# (senão o PÓS aborta o apply antes do assert rodar); `md5_pos_pega` prova que o PÓS pega sozinho.
SABOTAGENS="
posse_ignorada:R2
sem_testemunha:R4
testemunha_qualquer_execucao:R5
testemunha_qualquer_operacao:R6
testemunha_qualquer_nf:R7
exclui_execucao_inteira:H1-H9
not_in_engole_nulo:H1-H9
resolvida_sem_par:H1-H9
pares_qualquer_texto:H1-H9
sem_desempate:H8
teto_desligado:T1
teto_conta_pares:T2
md5_pos_pega:A00
allowlist_pos_pega:A00
allowlist_e_pos_desligados:G3
pre_aceita_rpc:P1
"
msg_a00() {
  case "$1" in
    md5_pos_pega) echo "POS FALHOU: ler_estado_efetivacao_nfe com corpo inesperado" ;;
    allowlist_pos_pega) echo "POS FALHOU: EXECUTE de ler_estado_efetivacao_nfe fora da allowlist" ;;
    *) echo "" ;;
  esac
}
MD5_ANC="$(grep -m1 -F "  IF v_md5 IS DISTINCT FROM '" "$SQL_REAL" | sed 's/^ *//')"
ACL_LOOP="    EXECUTE format('REVOKE ALL ON FUNCTION public.ler_estado_efetivacao_nfe(uuid, timestamptz, uuid) FROM %I', r.grantee::regrole::text);"
ACL_POS="  IF v_fora IS NOT NULL THEN"
TESTEMUNHA_EXEC="       AND t.detalhe->>'execucao' = p_execucao_id::text
  ) THEN"
# shellcheck disable=SC2034  # ANC2/SUB2/ANC3/SUB3 são lidas por indireção (${!a}) no laço das sabotagens
ancora_de() {
  ANC2=""; SUB2=""; ANC3=""; SUB3=""
  case "$1" in
    posse_ignorada) ANC="   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts;"; SUB="   WHERE n.id = p_nfe_id;" ;;
    sem_testemunha) ANC="    RAISE EXCEPTION 'a pendência desta execução não está no ledger' USING ERRCODE = 'RCB02';"; SUB="    NULL;" ;;
    testemunha_qualquer_execucao) ANC="$TESTEMUNHA_EXEC"; SUB="  ) THEN" ;;
    testemunha_qualquer_operacao) ANC="       AND t.operacao = 'consulta_pendente'
       AND t.detalhe->>'execucao' = p_execucao_id::text"; SUB="       AND t.detalhe->>'execucao' = p_execucao_id::text" ;;
    testemunha_qualquer_nf) ANC="     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao = 'consulta_pendente'
       AND t.detalhe->>'execucao' = p_execucao_id::text"; SUB="     WHERE t.operacao = 'consulta_pendente'
       AND t.detalhe->>'execucao' = p_execucao_id::text" ;;
    exclui_execucao_inteira) ANC="       AND NOT (t.operacao IN ('consulta_pendente', 'consulta_resolvida')
                AND EXISTS"; SUB="       AND NOT (EXISTS" ;;
    not_in_engole_nulo) ANC="AND EXISTS (SELECT 1 FROM pares pr WHERE pr.execucao = t.detalhe->>'execucao'))"; SUB="AND (t.detalhe->>'execucao') IN (SELECT execucao FROM pares))" ;;
    resolvida_sem_par) ANC="    SELECT r.execucao FROM resolvidas r JOIN pendentes p USING (execucao)"; SUB="    SELECT r.execucao FROM resolvidas r" ;;
    pares_qualquer_texto) ANC="       AND t.detalhe->>'execucao' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\$'"; SUB="       AND t.detalhe->>'execucao' IS NOT NULL"
                          ANC3="$ANC"; SUB3="$SUB" ;;  # a âncora aparece 2× (resolvidas e pendentes): a 3ª passada é /g
    sem_desempate) ANC="ORDER BY c.created_at DESC, c.id DESC"; SUB="ORDER BY c.created_at DESC, c.id ASC" ;;
    teto_desligado) ANC="  IF v_total >= 1000 THEN"; SUB="  IF false THEN" ;;
    teto_conta_pares) ANC="  IF v_total >= 1000 THEN"; SUB="  IF (SELECT count(*) FROM public.nfe_efetivacao_tentativas WHERE nfe_recebimento_id = p_nfe_id) >= 1000 THEN" ;;
    md5_pos_pega) ANC="  IF v_total >= 1000 THEN"; SUB="  IF v_total >= 1001 THEN" ;;
    allowlist_pos_pega) ANC="$ACL_LOOP"; SUB="    NULL;" ;;
    allowlist_e_pos_desligados) ANC="$ACL_LOOP"; SUB="    NULL;"; ANC2="$ACL_POS"; SUB2="  IF false THEN"
                                ANC3="    IF has_function_privilege(v_md5, "; SUB3="    IF false AND has_function_privilege(v_md5, " ;;
    pre_aceita_rpc) ANC="RAISE EXCEPTION 'PRE FALHOU: ler_estado_efetivacao_nfe já existe"; SUB="RAISE NOTICE 'x" ;;
    *) echo "INFRA: sabotagem sem âncora: $1"; exit 3 ;;
  esac
  # Sabotagem no CORPO da RPC: o PÓS de md5 pegaria primeiro — desliga-o (md5_pos_pega prova que pega).
  case "$1" in
    posse_ignorada|sem_testemunha|testemunha_*|exclui_execucao_inteira|not_in_engole_nulo|resolvida_sem_par|pares_qualquer_texto|sem_desempate|teto_*)
      ANC2="$MD5_ANC"; SUB2="IF false THEN" ;;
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
  ! cmp -s "$esp" "$SQL_REAL" || { echo "INFRA: sabotagem '$s' não mudou nada"; exit 3; }
  for k in 2 3; do
    a="ANC$k"; b="SUB$k"
    [ -n "${!a}" ] || continue
    grep -qF -- "${!a}" "$esp" || { echo "INFRA: âncora $k da sabotagem '$s' não existe"; exit 3; }
    ANC="${!a}" SUB="${!b}" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/g' "$esp"
  done
  suite "$esp" "SABOTAGEM $s" >"$log" 2>&1 || true
  # Vermelho só conta se a suíte TERMINOU (linha de resumo): morte por infra ≠ mutação pega.
  grep -E "^  ── " "$log" | cut -c1-200 || { echo "  → INFRA: a suíte de '$s' não terminou"; tail -c 400 "$log"; exit 3; }
  msg="$(msg_a00 "$s")"
  if [ "$alvo" = A00 ] && [ -z "$msg" ]; then echo "INFRA: sabotagem '$s' mira A00 sem mensagem esperada"; exit 3; fi
  # Mutante de COMPORTAMENTO só conta se aplicou (A00 OK): o vermelho tem de ser do assert, não de infra
  # (Codex código C1 P2: A00 falhando + "função inexistente" no alvo passava como mutação pega).
  if [ "$alvo" != A00 ] && ! grep -q "^  OK   A00 aplica" "$log"; then
    echo "  → INFRA: o mutante '$s' não aplicou — vermelho não conta"; tail -c 400 "$WORK/a00.log" 2>/dev/null; exit 3
  fi
  if grep -q "^  FAIL ${alvo} " "$log" && { [ -z "$msg" ] || grep "^  FAIL A00 " "$log" | grep -qF -- "$msg"; }; then
    VERM=$((VERM+1)); echo "  → vermelho em $alvo, como exigido"
  else
    FALS=$((FALS+1)); echo "  → FALSIFICAÇÃO FALHOU: $alvo seguiu verde em $s"
  fi
done
echo "SABOTAGENS: $VERM vermelhas / $FALS falhas"
[ "$FALS" -eq 0 ] && [ "$VERM" -gt 0 ] && { echo "RESULTADO: FALSIFICAÇÃO OK"; exit 0; }
echo "RESULTADO: FALSIFICAÇÃO VERMELHA"; exit 1
