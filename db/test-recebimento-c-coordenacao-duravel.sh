#!/usr/bin/env bash
# test-recebimento-c-coordenacao-duravel.sh — prova EXECUTADA do PR C do Recebimento
# (db/2026-12-20-recebimento-c-coordenacao-duravel.sql). Money-path: estoque/fiscal.
#
# PG17 descartável com as tabelas do recebimento, o decisor de conversão REAL (corpo da prod, md5
# c36570d6…, copiado em db/fixtures/recebimento-resolver-conversao-prod.sql) e a RPC 1.5 da prod. Aplica o
# arquivo REAL 2× e prova:
#   · I — intenção: posse do lock, época, armazém do USUÁRIO, identidade, cron sem usuário nunca escreve;
#   · C — conversão revalidada na MESMA transação (versão nova, suspensa, pretendido ≠ gravado) e a tabela
#     de regras trancada até o commit (2ª sessão que publica espera — lock_timeout);
#   · T — trégua por (conta, método) entre execuções; a intenção não grava com o método ocupado;
#   · R — reserva: lock + época numa instrução (mesmas condições do claim 1.5); época só pela porta (trigger);
#   · E — itens integrais e conferidos, Concluir vinculado ao último Alterar, Concluir único (vida inteira),
#     estado durável "aguardando confirmação" e a RPC antiga aposentada;
#   · J — cron de confirmação: 1 NF por conta, backoff, corte em 800 linhas, lock vivo e efetivada fora;
#   · G — grants (anon/authenticated fechados) · P — PRE aborta com corpo vivo desconhecido.
# --falsificar: controle verde + sabotagens num ESPELHO em tmp, cada uma exigindo VERMELHO no assert
# declarado. Recibo `SABOTAGENS: <v> vermelhas / <f> falhas`. Exit: 0 verde · 1 vermelho · 3 infra.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SQL_REAL="$REPO_ROOT/db/2026-12-20-recebimento-c-coordenacao-duravel.sql"
RESOLVER="$REPO_ROOT/db/fixtures/recebimento-resolver-conversao-prod.sql"
MODO=normal
[ "${1:-}" = "--falsificar" ] && MODO=falsificar
export PGVER=17
PORT="${PGPORT_TEST:-5497}"
SLUG="recebimento-c"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
WORK="$(dirname "$DATA")/work"; mkdir -p "$WORK"
EVID="$REPO_ROOT/logs/${SLUG}/falsif-${LC_ALL:-C}"; mkdir -p "$EVID"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
[ -f "$SQL_REAL" ] || { echo "INFRA: ausente $SQL_REAL"; exit 3; }
[ -f "$RESOLVER" ] || { echo "INFRA: ausente $RESOLVER"; exit 3; }
# shellcheck disable=SC2329  # invocada pelo trap EXIT abaixo
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "$WORK/pg.log" -w start >/dev/null

DBN="prove"
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DBN" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -qtA "$@"; }

# ── a prod (psql-ro 2026-12-20) ──
cat > "$WORK/prereq.sql" <<'SQL'
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
CREATE SCHEMA IF NOT EXISTS private;
CREATE SCHEMA net;
CREATE SCHEMA vault;
CREATE TABLE vault.decrypted_secrets (name text, decrypted_secret text);
INSERT INTO vault.decrypted_secrets VALUES ('CRON_SECRET', 'fixture-nao-e-segredo');
CREATE TABLE public.fixture_http (url text, body jsonb, headers jsonb, timeout_ms int);
CREATE FUNCTION net.http_post(url text, body jsonb DEFAULT '{}'::jsonb, params jsonb DEFAULT '{}'::jsonb,
                              headers jsonb DEFAULT '{}'::jsonb, timeout_milliseconds int DEFAULT 5000)
 RETURNS bigint LANGUAGE sql AS $f$
  INSERT INTO public.fixture_http VALUES (url, body, headers, timeout_milliseconds) RETURNING 1::bigint;
$f$;
CREATE FUNCTION cron.schedule(p_jobname text, p_schedule text, p_command text) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v bigint;
BEGIN
  SELECT jobid INTO v FROM cron.job WHERE jobname = p_jobname;
  IF v IS NULL THEN
    SELECT COALESCE(max(jobid), 0) + 1 INTO v FROM cron.job;
    INSERT INTO cron.job (jobid, jobname, schedule, command, active, username) VALUES (v, p_jobname, p_schedule, p_command, true, current_user);
  ELSE
    UPDATE cron.job SET schedule = p_schedule, command = p_command, active = true WHERE jobid = v;
  END IF;
  RETURN v;
END $f$;
CREATE FUNCTION cron.unschedule(p_jobname text) RETURNS boolean LANGUAGE sql AS $f$
  DELETE FROM cron.job WHERE jobname = p_jobname RETURNING true;
$f$;
CREATE TYPE public.app_role AS ENUM ('admin', 'employee', 'customer', 'master');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $f$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role)
$f$;
CREATE TABLE public.warehouses (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), code varchar NOT NULL, name text NOT NULL DEFAULT 'x');
CREATE TABLE public.recebimento_staff_armazens (user_id uuid NOT NULL, warehouse_id uuid NOT NULL);
CREATE TABLE public.nfe_recebimentos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  warehouse_id uuid REFERENCES public.warehouses(id),
  chave_acesso varchar, cnpj_emitente varchar, data_emissao date,
  status varchar DEFAULT 'pendente', omie_id_receb bigint,
  efetivacao_erro text, efetivacao_lock_at timestamptz
);
CREATE TABLE public.nfe_recebimento_itens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  sequencia integer NOT NULL, unidade_nfe varchar NOT NULL, quantidade_nfe numeric NOT NULL,
  unidade_estoque varchar, quantidade_esperada integer, produto_omie_id bigint,
  quantidade_conferida integer NOT NULL DEFAULT 0, status_item varchar NOT NULL DEFAULT 'pendente',
  conversao_status text, conversao_id uuid, conversao_evidencia jsonb
);
CREATE TABLE public.produto_conversao_fornecedor (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), conta text NOT NULL, produto_omie_id bigint NOT NULL,
  fornecedor_cnpj text NOT NULL, unidade_nfe text NOT NULL, unidade_estoque text, fator numeric,
  suspensa boolean NOT NULL DEFAULT false, vigente_desde date NOT NULL,
  publicado_em timestamptz NOT NULL DEFAULT clock_timestamp(), origem text NOT NULL,
  evidencia jsonb NOT NULL DEFAULT '{}'::jsonb, criado_por uuid
);
CREATE TABLE public.nfe_efetivacao_tentativas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE CASCADE,
  tentativa integer NOT NULL, operacao text NOT NULL, item_id uuid, sucesso boolean, erro text,
  omie_status text, created_at timestamptz NOT NULL DEFAULT now(), fase text NOT NULL DEFAULT 'resultado',
  detalhe jsonb, execucao_id uuid, executado_por uuid, versao text,
  CONSTRAINT nfe_efetivacao_tentativas_fase_sucesso_check
    CHECK (fase IN ('intencao', 'resultado') AND ((fase = 'intencao') = (sucesso IS NULL)))
);
ALTER TABLE public.nfe_efetivacao_tentativas ENABLE ROW LEVEL SECURITY;
CREATE UNIQUE INDEX uq_nfe_concluir_intencao ON public.nfe_efetivacao_tentativas (nfe_recebimento_id)
  WHERE operacao = 'concluir_recebimento' AND fase = 'intencao';
-- claim_nfe_efetivacao_lock da prod (1.5, md5 61e8f0f8…)
CREATE OR REPLACE FUNCTION public.claim_nfe_efetivacao_lock(p_nfe_id uuid, p_lock_ts timestamptz, p_cutoff timestamptz)
 RETURNS TABLE(id uuid)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.nfe_recebimentos AS n
     SET efetivacao_lock_at = p_lock_ts
   WHERE n.id = p_nfe_id
     -- clock_timestamp(), não now(): now() é o início da TRANSAÇÃO (Codex código 1.5 P1.3).
     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.id;
$function$;
-- recebimento_pode_armazem da prod (md5 08492a8f…)
CREATE OR REPLACE FUNCTION public.recebimento_pode_armazem(p_warehouse uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT auth.uid() IS NOT NULL AND (
    public.has_role(auth.uid(), 'master'::public.app_role)
    OR (p_warehouse IS NOT NULL
        AND public.has_role(auth.uid(), 'employee'::public.app_role)
        AND EXISTS (SELECT 1 FROM public.recebimento_staff_armazens v
                     WHERE v.user_id = auth.uid() AND v.warehouse_id = p_warehouse)))
$function$;
-- registrar_intencao_efetivacao_nfe da prod (1.5, md5 38a82f07…)
CREATE OR REPLACE FUNCTION public.registrar_intencao_efetivacao_nfe(
  p_nfe_id uuid,
  p_lock_ts timestamptz,
  p_tentativa integer,
  p_operacao text,
  p_detalhe jsonb,
  p_execucao_id uuid,
  p_executado_por uuid,
  p_versao text
)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
BEGIN
  IF p_operacao IS NULL OR p_operacao NOT IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento') THEN
    RAISE EXCEPTION 'operação de escrita desconhecida: %', coalesce(p_operacao, '<null>') USING ERRCODE = '22023';
  END IF;
  IF p_detalhe IS NULL OR jsonb_typeof(p_detalhe) <> 'object' THEN
    RAISE EXCEPTION 'intenção sem detalhe (objeto) — o ledger é a prova do que foi pedido' USING ERRCODE = '22023';
  END IF;
  IF p_lock_ts IS NULL OR p_tentativa IS NULL THEN
    RAISE EXCEPTION 'lock e tentativa são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- Posse: a linha da NF trancada até o fim da transação — o claim concorrente espera, e ao
  -- seguir já encontra a intenção gravada.
  PERFORM 1 FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  -- Folga: com menos de 3 min até o TTL, a chamada ao Omie (teto 140 s) poderia terminar com o lock
  -- já tomado por outro. Não é dono "o bastante" → não grava, nada vai ao Omie. O relógio é lido
  -- DEPOIS do FOR UPDATE (clock_timestamp): a espera pela trava conta (Codex código 1.5 P1.3); o
  -- lock_timeout da função limita essa espera a 5 s.
  IF p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN false;
  END IF;
  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao)
  VALUES
    (p_nfe_id, p_tentativa, p_operacao, NULL, 'intencao', p_detalhe, p_execucao_id, p_executado_por, p_versao);
  RETURN true;
END;
$function$;
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA private TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO service_role;
SQL

# ── semente ──
# Armazéns OB e CC; usuários: master (M), employee com vínculo ao OB (E), employee sem vínculo (E2).
# NFs: N1/N2/N3 no OB, N4 no CC. N1 tem um item "mesma unidade" e um "conhecida" (CX→UN, fator 12).
cat > "$WORK/semente.sql" <<'SQL'
INSERT INTO public.warehouses (id, code) VALUES
  ('00000000-0000-0000-0000-00000000000b', 'OB'), ('00000000-0000-0000-0000-00000000000c', 'CC');
INSERT INTO public.user_roles VALUES
  ('00000000-0000-0000-0000-0000000000f1', 'master'),
  ('00000000-0000-0000-0000-0000000000e1', 'employee'),
  ('00000000-0000-0000-0000-0000000000e2', 'employee');
INSERT INTO public.recebimento_staff_armazens VALUES ('00000000-0000-0000-0000-0000000000e1', '00000000-0000-0000-0000-00000000000b');
INSERT INTO public.nfe_recebimentos (id, warehouse_id, chave_acesso, cnpj_emitente, data_emissao, status, omie_id_receb) VALUES
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-00000000000b', 'K1', '12.345.678/0001-90', '2026-12-10', 'conferido', 111),
  ('00000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-00000000000b', 'K2', '98.765.432/0001-10', '2026-12-10', 'conferido', 222),
  ('00000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-00000000000b', 'K3', '12.345.678/0001-90', '2026-12-10', 'conferido', 333),
  ('00000000-0000-0000-0000-0000000000a4', '00000000-0000-0000-0000-00000000000c', 'K4', '12.345.678/0001-90', '2026-12-10', 'conferido', 444);
INSERT INTO public.produto_conversao_fornecedor (id, conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem)
  VALUES ('00000000-0000-0000-0000-0000000000c1', 'OB', 502, '12345678000190', 'CX', 'UN', 0.5, '2026-01-01', 'fixture'),
         ('00000000-0000-0000-0000-0000000000c2', 'OB', 502, '98765432000110', 'CX', 'UN', 0.5, '2026-01-01', 'fixture');
INSERT INTO public.nfe_recebimento_itens (nfe_recebimento_id, sequencia, unidade_nfe, quantidade_nfe, produto_omie_id, conversao_evidencia)
SELECT n.id, s.seq, s.un, s.q, s.prod,
       jsonb_build_object('omie', jsonb_build_object('unidade_nfe', s.un, 'unidade_estoque', 'UN', 'quantidade_recebida', s.qr,
                                                     'fator', s.f, 'ignorar_item', 'N', 'nao_movimenta', 'N'))
  FROM public.nfe_recebimentos n
  CROSS JOIN (VALUES (1, 'UN', 5::numeric, 501::bigint, 5::numeric, 1::numeric), (2, 'CX', 2::numeric, 502::bigint, 4::numeric, 2::numeric)) s(seq, un, q, prod, qr, f);
-- A decisão gravada é a do decisor REAL (como o importador faz).
UPDATE public.nfe_recebimento_itens i
   SET conversao_status = d.r_status, conversao_id = d.r_conversao_id, quantidade_esperada = d.r_quantidade_esperada, unidade_estoque = d.r_unidade_estoque,
       quantidade_conferida = coalesce(d.r_quantidade_esperada, 0), status_item = 'conferido'
  FROM (SELECT i2.id, r.*
          FROM public.nfe_recebimento_itens i2
          JOIN public.nfe_recebimentos n ON n.id = i2.nfe_recebimento_id
          JOIN public.warehouses w ON w.id = n.warehouse_id,
          LATERAL public.recebimento_resolver_conversao(w.code, i2.produto_omie_id, regexp_replace(n.cnpj_emitente, '[^0-9]', '', 'g'),
                                                        i2.quantidade_nfe, n.data_emissao, i2.conversao_evidencia -> 'omie') r) d
 WHERE d.id = i.id;
SQL

PASS=0; FAIL=0; FALHAS=""
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); FALHAS="$FALHAS $1"; echo "  FAIL $1 — $2"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1" "esperado [$3], veio [$2]"; fi; }
espera_sqlstate() { # <id> <sqlstate> <sql>
  local out
  out="$(P -tA -c "DO \$t\$ BEGIN $3; RAISE EXCEPTION USING ERRCODE = 'ZZ999', MESSAGE = 'passou sem erro'; EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'pegou-o-esperado'; END \$t\$" 2>&1 || true)"
  case "$out" in *pegou-o-esperado*) ok "$1 (SQLSTATE $2)";; *) bad "$1" "esperava SQLSTATE $2: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)";; esac
}
espera_trava() { # <chave advisory>
  local _
  for _ in $(seq 1 100); do
    [ "$(Pq -c "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = $1 AND granted")" = 1 ] && return 0
    sleep 0.1
  done
  echo "INFRA: a sessão que segura a trava não a tomou em 10 s"; exit 3
}
N1="'00000000-0000-0000-0000-0000000000a1'"; N2="'00000000-0000-0000-0000-0000000000a2'"
N3="'00000000-0000-0000-0000-0000000000a3'"; N4="'00000000-0000-0000-0000-0000000000a4'"
UM="'00000000-0000-0000-0000-0000000000f1'"; UE="'00000000-0000-0000-0000-0000000000e1'"; UE2="'00000000-0000-0000-0000-0000000000e2'"
X1="'00000000-0000-0000-0000-0000000000d1'"; X2="'00000000-0000-0000-0000-0000000000d2'"
lock_de() { echo "(SELECT efetivacao_lock_at FROM nfe_recebimentos WHERE id = $1)"; }
# Toma o lock como a edge (reserva com época) e, opcionalmente, envelhece o lock.
pega_lock() {
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = NULL WHERE id = $1" >/dev/null
  [ "$(Pq -c "SELECT reservar_efetivacao_nfe($1, clock_timestamp(), clock_timestamp() - interval '10 minutes') IS NOT NULL")" = t ] || { echo "INFRA: reserva não tomou $1"; exit 3; }
  [ -z "${2:-}" ] || P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp() - interval '$2' WHERE id = $1" >/dev/null
}
epoca_de() { echo "(SELECT efetivacao_epoca FROM nfe_recebimentos WHERE id = $1)"; }
# Itens pretendidos como a edge os manda (seq, produto, unidade de estoque, status de conversão gravados).
itens_de() { echo "(SELECT jsonb_agg(jsonb_build_object('nSequencia', sequencia, 'nIdProduto', produto_omie_id, 'nQtdeRecebida', quantidade_esperada, 'unidade_estoque', unidade_estoque, 'conversao_status', conversao_status) ORDER BY sequencia) FROM nfe_recebimento_itens WHERE nfe_recebimento_id = $1)"; }
det_de() { # <nf> <conta> <nIdReceb> <chave>
  echo "jsonb_build_object('metodo', 'x', 'conta', '$2', 'nIdReceb', $3, 'chave', '$4', 'itens', $(itens_de "$1"))"
}
# intencao <nf> <época> <operação> <usuário> <execução> [detalhe] → motivo (ou "ok")
intencao() {
  local det="${6:-}"
  [ -n "$det" ] || det="$(det_de "$1" "${CONTA:-OB}" "${NID:-111}" "${CHAVE:-K1}")"
  Pq -c "SELECT CASE WHEN (r->>'ok')::boolean THEN 'ok' ELSE r->>'motivo' END FROM registrar_intencao_escrita_nfe($1, $(lock_de "$1"), $(epoca_de "$1") + ${2}, 1, '$3', $det, $5, $4, 'vC') r"
}

suite() { # <arquivo sql> <rótulo>
  local SQL="$1" ROT="$2"
  PASS=0; FAIL=0; FALHAS=""
  "$PGBIN/dropdb" -p "$PORT" -h /tmp -U postgres --if-exists "$DBN" >/dev/null
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DBN"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
  P -q -f "$WORK/prereq.sql" >/dev/null
  P -q -f "$RESOLVER" >/dev/null
  P -q -f "$WORK/semente.sql" >/dev/null
  echo "═══ $ROT — PG17 :$PORT · $(basename "$SQL") ═══"

  eq "S0 a semente tem os dois casos reais do decisor" \
     "$(Pq -c "SELECT string_agg(sequencia || ':' || coalesce(conversao_status, '?') || ':' || coalesce(quantidade_esperada::text, '?'), ',' ORDER BY sequencia) FROM nfe_recebimento_itens WHERE nfe_recebimento_id = $N1")" \
     "1:mesma_unidade:5,2:conhecida:4"

  if P -q -1 -f "$SQL" >"$WORK/a00.log" 2>&1; then ok "A00 aplica"; else bad "A00" "$(grep -m1 -E "ERROR|FATAL" "$WORK/a00.log" | cut -c1-400)"; fi
  if P -q -1 -f "$SQL" >"$WORK/a01.log" 2>&1; then ok "A01 reaplica (idempotente)"; else bad "A01" "$(grep -m1 -E "ERROR|FATAL" "$WORK/a01.log" | cut -c1-400)"; fi
  eq "A02 época nasce 0 em toda NF" "$(Pq -c "SELECT string_agg(DISTINCT efetivacao_epoca::text, ',') FROM nfe_recebimentos")" "0"

  # ── R: reserva com época ──
  eq "R1 reserva livre → época 1" "$(Pq -c "SELECT reservar_efetivacao_nfe($N1, clock_timestamp(), clock_timestamp() - interval '10 minutes')")" "1"
  eq "R2 lock vivo → não toma (NULL), época intacta" \
     "$(Pq -c "SELECT coalesce(reservar_efetivacao_nfe($N1, clock_timestamp(), clock_timestamp() - interval '10 minutes')::text, 'nulo') || ':' || $(epoca_de "$N1")")" "nulo:1"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp() - interval '6 minutes' WHERE id = $N1" >/dev/null
  eq "R3 cutoff de 5 min (o do cron antigo) não rouba lock de 6 min (TTL único 10)" \
     "$(Pq -c "SELECT coalesce(reservar_efetivacao_nfe($N1, clock_timestamp(), clock_timestamp() - interval '5 minutes')::text, 'nulo')")" "nulo"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp() - interval '11 minutes' WHERE id = $N1" >/dev/null
  eq "R4 lock vencido → toma, época 2" "$(Pq -c "SELECT reservar_efetivacao_nfe($N1, clock_timestamp(), clock_timestamp() - interval '10 minutes')")" "2"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = NULL WHERE id = $N2" >/dev/null
  eq "R5 token 5 min no futuro → não toma" "$(Pq -c "SELECT coalesce(reservar_efetivacao_nfe($N2, clock_timestamp() + interval '5 minutes', clock_timestamp())::text, 'nulo')")" "nulo"
  P -q -c "UPDATE nfe_recebimentos SET status = 'descartado' WHERE id = $N4" >/dev/null
  eq "R6 NF descartada → não toma" "$(Pq -c "SELECT coalesce(reservar_efetivacao_nfe($N4, clock_timestamp(), clock_timestamp())::text, 'nulo')")" "nulo"
  P -q -c "UPDATE nfe_recebimentos SET status = 'conferido' WHERE id = $N4" >/dev/null
  # Fencing com lockTs IGUAL (o empate de milissegundo do 1.5-B): a 1ª execução tinha a época 2; o lock venceu e
  # outra reserva com o MESMO lockTs → época 3. A 1ª, com o lockTs ainda batendo, não grava.
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp() - interval '11 minutes' WHERE id = $N1" >/dev/null
  P -q -c "SELECT reservar_efetivacao_nfe($N1, clock_timestamp(), clock_timestamp() - interval '10 minutes')" >/dev/null
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = clock_timestamp() - interval '11 minutes' WHERE id = $N1" >/dev/null
  local ts; ts="$(Pq -c "SELECT clock_timestamp()")"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = '$ts' WHERE id = $N1" >/dev/null
  eq "R7 execução de época velha com o MESMO lockTs → epoca" "$(intencao "$N1" -1 alterar_etapa "$UE" "$X1")" "epoca"
  eq "R7b controle: a época corrente grava" "$(intencao "$N1" 0 alterar_etapa "$UE" "$X1")" "ok"
  espera_sqlstate "R8 época mexida por UPDATE direto (service_role) → recusa" REC20 \
    "SET LOCAL ROLE service_role; UPDATE nfe_recebimentos SET efetivacao_epoca = efetivacao_epoca + 1 WHERE id = $N4"
  espera_sqlstate "R8b época +2 mesmo pela porta → recusa" REC20 \
    "PERFORM set_config('recebimento.epoca_porta', ($N4)::text, true); UPDATE nfe_recebimentos SET efetivacao_epoca = efetivacao_epoca + 2 WHERE id = $N4"
  espera_sqlstate "R9 intenção sem época direto na tabela → CHECK" 23514 \
    "SET LOCAL ROLE service_role; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, fase, execucao_id) VALUES ($N4, 1, 'alterar_etapa', 'intencao', $X1)"

  # ── I: intenção ──
  pega_lock "$N1"
  eq "I1 dono, época corrente, employee com vínculo ao OB → grava" "$(intencao "$N1" 0 alterar_recebimento "$UE" "$X1")" "ok"
  eq "I1b a intenção carrega a época da reserva" \
     "$(Pq -c "SELECT (epoca = $(epoca_de "$N1"))::text FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $N1 AND fase = 'intencao' ORDER BY created_at DESC, id DESC LIMIT 1")" "true"
  eq "I2 lock de OUTRO → lock" "$(Pq -c "SELECT r->>'motivo' FROM registrar_intencao_escrita_nfe($N1, clock_timestamp() - interval '3 minutes', $(epoca_de "$N1"), 1, 'alterar_etapa', $(det_de "$N1" OB 111 K1), $X1, $UE, 'v') r")" "lock"
  eq "I3 época vencida → epoca" "$(intencao "$N1" -1 alterar_etapa "$UE" "$X1")" "epoca"
  eq "I4 employee SEM vínculo ao OB → armazem" "$(intencao "$N1" 0 alterar_etapa "$UE2" "$X1")" "armazem"
  eq "I4b master → grava" "$(intencao "$N1" 0 alterar_etapa "$UM" "$X1")" "ok"
  eq "I4c NF do CC com employee só do OB → armazem" \
     "$(pega_lock "$N4"; CONTA=CC NID=444 CHAVE=K4 intencao "$N4" 0 alterar_etapa "$UE" "$X1")" "armazem"
  espera_sqlstate "I5 sem usuário (o cron) → recusa" 22023 \
    "PERFORM registrar_intencao_escrita_nfe($N1, $(lock_de "$N1"), $(epoca_de "$N1"), 1, 'alterar_etapa', $(det_de "$N1" OB 111 K1), $X1, NULL, 'v')"
  eq "I6 conta do detalhe ≠ conta da NF → identidade" "$(CONTA=CC intencao "$N1" 0 alterar_etapa "$UE" "$X1")" "identidade"
  eq "I6b chave do detalhe ≠ da NF → identidade" "$(CHAVE=K9 intencao "$N1" 0 alterar_etapa "$UE" "$X1")" "identidade"
  P -q -c "UPDATE nfe_recebimentos SET omie_id_receb = 111 WHERE id = $N3" >/dev/null
  eq "I6c outra NF viva com o MESMO recebimento Omie → identidade" "$(intencao "$N1" 0 alterar_etapa "$UE" "$X1")" "identidade"
  P -q -c "UPDATE nfe_recebimentos SET omie_id_receb = 333 WHERE id = $N3" >/dev/null
  espera_sqlstate "I7 Alterar sem itens → recusa" 22023 \
    "PERFORM registrar_intencao_escrita_nfe($N1, $(lock_de "$N1"), $(epoca_de "$N1"), 1, 'alterar_recebimento', '{\"conta\":\"OB\",\"nIdReceb\":111,\"chave\":\"K1\"}'::jsonb, $X1, $UE, 'v')"
  P -q -c "UPDATE nfe_recebimentos SET status = 'divergencia' WHERE id = $N1" >/dev/null
  eq "I8 NF em divergência → status" "$(intencao "$N1" 0 alterar_etapa "$UE" "$X1")" "status"
  P -q -c "UPDATE nfe_recebimentos SET status = 'conferido' WHERE id = $N1" >/dev/null
  pega_lock "$N1" '8 minutes'
  eq "I9 dono sem folga (lock de 8 min) → lock" "$(intencao "$N1" 0 alterar_etapa "$UE" "$X1")" "lock"

  # ── C: itens e conversão na mesma transação ──
  pega_lock "$N2"
  eq "C1 regra vigente = a conferida → grava" "$(NID=222 CHAVE=K2 intencao "$N2" 0 alterar_recebimento "$UE" "$X1")" "ok"
  P -q -c "UPDATE nfe_recebimento_itens SET quantidade_conferida = quantidade_conferida + 1 WHERE nfe_recebimento_id = $N2 AND sequencia = 1" >/dev/null
  eq "C2 contagem mudou depois da decisão (conferida ≠ enviada) → itens" "$(NID=222 CHAVE=K2 intencao "$N2" 0 alterar_recebimento "$UE" "$X1")" "itens"
  P -q -c "UPDATE nfe_recebimento_itens SET quantidade_conferida = quantidade_conferida - 1 WHERE nfe_recebimento_id = $N2 AND sequencia = 1" >/dev/null
  eq "C3 conjunto INCOMPLETO (só a seq 1) → itens" \
     "$(NID=222 CHAVE=K2 intencao "$N2" 0 alterar_recebimento "$UE" "$X1" "jsonb_build_object('conta','OB','nIdReceb',222,'chave','K2','itens',(SELECT jsonb_agg(e) FROM jsonb_array_elements($(itens_de "$N2")) e WHERE (e->>'nSequencia')::int = 1))")" "itens"
  P -q -c "INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem) VALUES ('OB', 502, '98765432000110', 'CX', 'UN', 10, '2026-02-01', 'fixture')" >/dev/null
  eq "C4 versão NOVA publicada (fator 10, outra versão) → conversao" "$(NID=222 CHAVE=K2 intencao "$N2" 0 alterar_recebimento "$UE" "$X1")" "conversao"
  P -q -c "INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, suspensa, vigente_desde, origem) VALUES ('OB', 502, '98765432000110', 'CX', 'UN', 0.5, true, '2026-03-01', 'fixture')" >/dev/null
  eq "C5 regra SUSPENSA → conversao" "$(NID=222 CHAVE=K2 intencao "$N2" 0 alterar_recebimento "$UE" "$X1")" "conversao"
  eq "C5b Concluir também revalida → conversao" "$(NID=222 CHAVE=K2 intencao "$N2" 0 concluir_recebimento "$UE" "$X1")" "conversao"
  eq "C6 etapa não revalida conversão → grava" "$(NID=222 CHAVE=K2 intencao "$N2" 0 alterar_etapa "$UE" "$X1")" "ok"
  pega_lock "$N3"
  eq "C7 pretendido com unidade ≠ do item gravado → itens" \
     "$(NID=333 CHAVE=K3 intencao "$N3" 0 alterar_recebimento "$UE" "$X1" "jsonb_build_object('conta','OB','nIdReceb',333,'chave','K3','itens',(SELECT jsonb_agg(CASE WHEN (e->>'nSequencia')::int = 1 THEN jsonb_set(e, '{unidade_estoque}', '\"KG\"') ELSE e END) FROM jsonb_array_elements($(itens_de "$N3")) e))")" "itens"
  eq "C8 seq repetida → itens" \
     "$(NID=333 CHAVE=K3 intencao "$N3" 0 alterar_recebimento "$UE" "$X1" "jsonb_build_object('conta','OB','nIdReceb',333,'chave','K3','itens',$(itens_de "$N3") || jsonb_build_array($(itens_de "$N3") -> 0))")" "itens"
  # A tabela de regras fica trancada até o commit da intenção: quem publica ESPERA (lock_timeout 1 s → 55P03).
  P -q -c "DELETE FROM omie_chamada_tregua" >/dev/null
  P -q -c "BEGIN; SELECT registrar_intencao_escrita_nfe($N3, $(lock_de "$N3"), $(epoca_de "$N3"), 1, 'alterar_recebimento', $(det_de "$N3" OB 333 K3), $X1, $UE, 'v'); SELECT pg_advisory_lock(5501); SELECT pg_sleep(4); COMMIT;" >/dev/null 2>&1 &
  segura=$!
  espera_trava 5501
  espera_sqlstate "C9 publicação durante a intenção aberta espera o commit" 55P03 \
    "SET LOCAL lock_timeout = '1s'; INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, vigente_desde, origem) VALUES ('OB', 501, '1', 'UN', '2026-04-01', 'x')"
  wait "$segura" || true
  eq "C9b controle: a intenção que segurava a tabela gravou" "$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $N3 AND fase = 'intencao'")" "1"
  # Ordem inversa: o publicador segura a versão nova sem commit; a intenção espera a trava e, ao seguir, ENXERGA a
  # versão nova (snapshot depois da trava) e recusa.
  P -q -c "DELETE FROM omie_chamada_tregua" >/dev/null
  P -q -c "BEGIN; INSERT INTO produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem) VALUES ('OB', 502, '12345678000190', 'CX', 'UN', 0.5, '2026-05-01', 'fixture'); SELECT pg_advisory_lock(5502); SELECT pg_sleep(2); COMMIT;" >/dev/null 2>&1 &
  segura=$!
  espera_trava 5502
  eq "C10 publicação em voo: a intenção espera e vê a versão nova → conversao" "$(NID=333 CHAVE=K3 intencao "$N3" 0 alterar_recebimento "$UE" "$X1")" "conversao"
  wait "$segura" || true

  # ── T: trégua por (conta, método) ──
  P -q -c "DELETE FROM omie_chamada_tregua" >/dev/null
  eq "T1 1ª reserva → 0" "$(Pq -c "SELECT omie_tregua_reservar('ob', 'ConsultarRecebimento', $X1)")" "0"
  eq "T2 outra execução com o método ocupado → espera > 0" "$(Pq -c "SELECT omie_tregua_reservar('OB', 'ConsultarRecebimento', $X2) > 0")" "t"
  eq "T3 a mesma execução re-reserva → 0" "$(Pq -c "SELECT omie_tregua_reservar('OB', 'ConsultarRecebimento', $X1)")" "0"
  eq "T4 outra conta, mesmo método → 0" "$(Pq -c "SELECT omie_tregua_reservar('CC', 'ConsultarRecebimento', $X2)")" "0"
  eq "T5 liberar só a dona (outra → nada)" "$(Pq -c "SELECT coalesce(omie_tregua_liberar('OB', 'ConsultarRecebimento', $X2), false)")" "f"
  eq "T6 dona libera → trégua de 61 s (outra ainda espera)" \
     "$(Pq -c "SELECT omie_tregua_liberar('OB', 'ConsultarRecebimento', $X1) AND omie_tregua_reservar('OB', 'ConsultarRecebimento', $X2) BETWEEN 55000 AND 61000")" "t"
  P -q -c "UPDATE omie_chamada_tregua SET livre_em = clock_timestamp() - interval '1 second' WHERE conta = 'OB'" >/dev/null
  eq "T7 trégua vencida → a outra reserva" "$(Pq -c "SELECT omie_tregua_reservar('OB', 'ConsultarRecebimento', $X2)")" "0"
  espera_sqlstate "T8 método fora do recebimento → recusa" 22023 "PERFORM omie_tregua_reservar('OB', 'ListarRecebimentos', $X1)"
  P -q -c "INSERT INTO omie_chamada_tregua VALUES ('OB', 'AlterarEtapaRecebimento', $X2, clock_timestamp() + interval '60 seconds') ON CONFLICT (conta, metodo) DO UPDATE SET execucao_id = $X2, livre_em = clock_timestamp() + interval '60 seconds'" >/dev/null
  pega_lock "$N1"
  local antes; antes="$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $N1")"
  eq "T9 intenção com o método ocupado por outra execução → tregua" "$(intencao "$N1" 0 alterar_etapa "$UE" "$X1")" "tregua"
  eq "T9b nada gravado" "$(Pq -c "SELECT count(*) FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $N1")" "$antes"

  # ── E: Concluir, estado durável, RPC antiga ──
  # Depois do C10 a regra do produto 502 mudou: o importador re-decide os itens (e a conferência acompanha).
  P -q -c "UPDATE nfe_recebimento_itens i SET conversao_status = d.r_status, conversao_id = d.r_conversao_id, quantidade_esperada = d.r_quantidade_esperada, quantidade_conferida = d.r_quantidade_esperada FROM (SELECT i2.id, r.* FROM nfe_recebimento_itens i2 JOIN nfe_recebimentos n ON n.id = i2.nfe_recebimento_id, LATERAL recebimento_resolver_conversao('OB', i2.produto_omie_id, regexp_replace(n.cnpj_emitente, '[^0-9]', '', 'g'), i2.quantidade_nfe, n.data_emissao, i2.conversao_evidencia -> 'omie') r WHERE n.id = $N1) d WHERE d.id = i.id" >/dev/null
  P -q -c "DELETE FROM omie_chamada_tregua" >/dev/null
  pega_lock "$N1"
  P -q -c "DELETE FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $N1 AND operacao = 'alterar_recebimento'" >/dev/null
  eq "E1 Concluir sem Alterar no ledger → concluir_sem_alterar" "$(intencao "$N1" 0 concluir_recebimento "$UE" "$X1")" "concluir_sem_alterar"
  eq "E2a Alterar com os itens de hoje → grava" "$(intencao "$N1" 0 alterar_recebimento "$UE" "$X1")" "ok"
  P -q -c "DELETE FROM omie_chamada_tregua" >/dev/null
  P -q -c "UPDATE nfe_efetivacao_tentativas SET detalhe = jsonb_set(detalhe, '{itens,0,nQtdeRecebida}', '99') WHERE id = (SELECT id FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $N1 AND operacao = 'alterar_recebimento' ORDER BY created_at DESC, id DESC LIMIT 1)" >/dev/null
  eq "E2 Concluir ≠ do último Alterar (quantidade) → concluir_sem_alterar" "$(intencao "$N1" 0 concluir_recebimento "$UE" "$X1")" "concluir_sem_alterar"
  eq "E3a Alterar de novo → grava" "$(intencao "$N1" 0 alterar_recebimento "$UE" "$X1")" "ok"
  P -q -c "DELETE FROM omie_chamada_tregua" >/dev/null
  eq "E3 Concluir = último Alterar → grava" "$(intencao "$N1" 0 concluir_recebimento "$UE" "$X1")" "ok"
  eq "E3b estado durável: aguardando confirmação, 1ª verificação em ~2 min" \
     "$(Pq -c "SELECT aguardando_confirmacao_desde IS NOT NULL AND confirmacao_proxima_em BETWEEN clock_timestamp() + interval '1 minute' AND clock_timestamp() + interval '3 minutes' FROM nfe_recebimentos WHERE id = $N1")" "t"
  P -q -c "DELETE FROM omie_chamada_tregua" >/dev/null
  espera_sqlstate "E4 2º Concluir na NF (vida inteira) → recusado" 23505 \
    "PERFORM registrar_intencao_escrita_nfe($N1, $(lock_de "$N1"), $(epoca_de "$N1"), 2, 'concluir_recebimento', $(det_de "$N1" OB 111 K1), $X2, $UE, 'v')"
  P -q -c "UPDATE nfe_recebimentos SET status = 'efetivado' WHERE id = $N1" >/dev/null
  eq "E5 NF efetivada → aguardando confirmação some" "$(Pq -c "SELECT aguardando_confirmacao_desde IS NULL AND confirmacao_proxima_em IS NULL FROM nfe_recebimentos WHERE id = $N1")" "t"
  espera_sqlstate "E6 a RPC antiga recusa" 0A000 \
    "PERFORM registrar_intencao_efetivacao_nfe($N2, $(lock_de "$N2"), 1, 'alterar_etapa', '{}'::jsonb, NULL, NULL, 'v')"

  # ── J: cron de confirmação ──
  P -q -c "DELETE FROM fixture_http; UPDATE nfe_recebimentos SET aguardando_confirmacao_desde = NULL, confirmacao_proxima_em = NULL, confirmacao_verificacoes = 0, efetivacao_lock_at = NULL" >/dev/null
  P -q -c "UPDATE nfe_recebimentos SET status = 'efetivacao_parcial', aguardando_confirmacao_desde = clock_timestamp() - interval '1 hour', confirmacao_proxima_em = clock_timestamp() - interval '1 minute' WHERE id IN ($N2, $N3, $N4)" >/dev/null
  eq "J1 duas do OB + uma do CC vencidas → uma por conta" "$(Pq -c "SELECT private.recebimento_confirmacao_job()")" "2"
  eq "J1b pedido = reconciliar, com x-cron-secret e timeout 150 s" \
     "$(Pq -c "SELECT count(*) FILTER (WHERE body->>'acao' = 'reconciliar' AND headers ? 'x-cron-secret' AND timeout_ms = 150000 AND url LIKE '%/functions/v1/omie-nfe-recebimento') || '/' || count(*) FROM fixture_http")" "2/2"
  eq "J1c backoff: a despachada só volta em ~10 min" \
     "$(Pq -c "SELECT count(*) FROM nfe_recebimentos WHERE confirmacao_verificacoes = 1 AND confirmacao_proxima_em BETWEEN clock_timestamp() + interval '9 minutes' AND clock_timestamp() + interval '11 minutes'")" "2"
  eq "J2 rodada seguinte: só a que ficou na fila do OB" "$(Pq -c "SELECT private.recebimento_confirmacao_job()")" "1"
  eq "J3 terceira rodada: nada vencido" "$(Pq -c "SELECT private.recebimento_confirmacao_job()")" "0"
  P -q -c "UPDATE nfe_recebimentos SET confirmacao_proxima_em = clock_timestamp() - interval '1 minute', confirmacao_verificacoes = 3 WHERE id = $N4" >/dev/null
  Pq -c "SELECT private.recebimento_confirmacao_job()" >/dev/null
  eq "J4 backoff dobra: 4ª verificação → ~80 min" \
     "$(Pq -c "SELECT confirmacao_proxima_em BETWEEN clock_timestamp() + interval '79 minutes' AND clock_timestamp() + interval '81 minutes' FROM nfe_recebimentos WHERE id = $N4")" "t"
  P -q -c "UPDATE nfe_recebimentos SET confirmacao_proxima_em = clock_timestamp() - interval '1 minute', efetivacao_lock_at = clock_timestamp() WHERE id = $N4" >/dev/null
  eq "J5 lock vivo → não despacha" "$(Pq -c "SELECT private.recebimento_confirmacao_job()")" "0"
  P -q -c "UPDATE nfe_recebimentos SET efetivacao_lock_at = NULL WHERE id = $N4; INSERT INTO nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, sucesso, fase) SELECT $N4, 1, 'consultar', true, 'resultado' FROM generate_series(1, 800)" >/dev/null
  eq "J6 NF com 800 linhas de ledger → não despacha" "$(Pq -c "SELECT private.recebimento_confirmacao_job()")" "0"
  P -q -c "DELETE FROM nfe_efetivacao_tentativas WHERE nfe_recebimento_id = $N4 AND operacao = 'consultar'" >/dev/null
  eq "J6b controle: abaixo do corte, despacha" "$(Pq -c "SELECT private.recebimento_confirmacao_job()")" "1"
  P -q -c "UPDATE nfe_recebimentos SET confirmacao_proxima_em = clock_timestamp() - interval '1 minute', status = 'conferido' WHERE id = $N4" >/dev/null
  eq "J8 NF que não está parcial → não despacha" "$(Pq -c "SELECT private.recebimento_confirmacao_job()")" "0"
  eq "J7 cron agendado com o job" "$(Pq -c "SELECT count(*) FROM cron.job WHERE jobname = 'recebimento-confirmacao' AND command LIKE '%private.recebimento_confirmacao_job()%'")" "1"

  # ── G: grants ──
  espera_sqlstate "G1 authenticated não executa a intenção" 42501 \
    "SET LOCAL ROLE authenticated; PERFORM registrar_intencao_escrita_nfe($N2, now(), 1, 1, 'alterar_etapa', '{}'::jsonb, $X1, $UE, 'v')"
  espera_sqlstate "G2 anon não reserva trégua" 42501 "SET LOCAL ROLE anon; PERFORM omie_tregua_reservar('OB', 'ConsultarRecebimento', $X1)"
  espera_sqlstate "G3 authenticated não reserva a efetivação" 42501 "SET LOCAL ROLE authenticated; PERFORM reservar_efetivacao_nfe($N2, now(), now())"
  espera_sqlstate "G4 authenticated não lê a trégua" 42501 "SET LOCAL ROLE authenticated; PERFORM 1 FROM omie_chamada_tregua"
  eq "G5 service_role executa a intenção" "$(Pq -c "SELECT has_function_privilege('service_role', 'public.registrar_intencao_escrita_nfe(uuid,timestamptz,integer,integer,text,jsonb,uuid,uuid,text)', 'EXECUTE')")" "t"

  # ── P: PRE ──
  P -q -c "CREATE OR REPLACE FUNCTION public.recebimento_pode_armazem(p_warehouse uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS \$f\$ SELECT true \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p2.log" 2>&1; then bad "P2" "aplicou sobre portão de armazém desconhecido"
  elif grep -q "PRE FALHOU: public.recebimento_pode_armazem(uuid) vivo" "$WORK/p2.log"; then ok "P2 PRE aborta com portão de armazém desconhecido"
  else bad "P2" "falhou por outro motivo: $(tr '\n' ' ' < "$WORK/p2.log" | cut -c1-200)"; fi
  P -q -c "CREATE OR REPLACE FUNCTION public.registrar_intencao_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamptz, p_tentativa integer, p_operacao text, p_detalhe jsonb, p_execucao_id uuid, p_executado_por uuid, p_versao text) RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS \$f\$ SELECT true \$f\$" >/dev/null
  if P -q -1 -f "$SQL" >"$WORK/p1.log" 2>&1; then bad "P1" "aplicou sobre RPC antiga desconhecida"
  elif grep -q "PRE FALHOU: registrar_intencao_efetivacao_nfe vivo" "$WORK/p1.log"; then ok "P1 PRE aborta com RPC antiga de outro corpo"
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
# `nome:ASSERT` — o assert que TEM de ficar vermelho. As sabotagens de corpo desligam o PÓS de md5 (senão o PÓS
# aborta o apply antes do assert rodar); `md5_pos_pega` prova que o PÓS pega sozinho.
# Fora da lista por redundância provada (2026-12-20): a checagem de seq repetida é coberta pela do conjunto
# integral — seq repetida infla a contagem e cai em `itens` (C8 seguiu vermelho com ela sabotada).
SABOTAGENS="
reserva_sem_epoca:R1
reserva_ttl_do_chamador:R3
reserva_relogio_livre:R5
posse_ignorada:I2
epoca_ignorada:I3
armazem_ignorado:I4
cron_escreve:I5
identidade_ignorada:I6
gemeo_ignorado:I6c
status_ignorado:I8
sem_folga:I9
conferida_ignorada:C2
conjunto_parcial_passa:C3
versao_nova_passa:C10
sem_lock_regras:C9
unidade_do_pretendido_livre:C7
tregua_de_outra_passa:T2
tregua_na_intencao_ignorada:T9
liberar_de_qualquer:T5
concluir_sem_alterar_passa:E1
concluir_quantidade_livre:E2
aguardando_nao_nasce:E3b
aguardando_nao_limpa:E5
antiga_ainda_grava:E6
epoca_livre:R8
check_epoca_ausente:R9
job_sem_por_conta:J1
job_sem_backoff:J2
job_sem_corte:J6
job_ignora_lock:J5
job_sem_status:J8
md5_pos_pega:A00
grants_abertos:A00
pre_aceita_portao:P2
"
msg_a00() {
  case "$1" in
    md5_pos_pega) echo "POS FALHOU: public.registrar_intencao_escrita_nfe" ;;
    grants_abertos) echo "POS FALHOU: EXECUTE de anon" ;;
    *) echo "" ;;
  esac
}
POS_ANC="    IF v_md5 IS DISTINCT FROM r.md5 THEN"
POS_SUB="    IF false THEN"
ancora_de() {
  ANC2="$POS_ANC"; SUB2="$POS_SUB"
  case "$1" in
    reserva_sem_epoca) ANC="     SET efetivacao_lock_at = p_lock_ts, efetivacao_epoca = n.efetivacao_epoca + 1"; SUB="     SET efetivacao_lock_at = p_lock_ts" ;;
    reserva_ttl_do_chamador) ANC="          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.efetivacao_epoca"; SUB="          OR n.efetivacao_lock_at < p_cutoff)
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.efetivacao_epoca" ;;
    reserva_relogio_livre) ANC="     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.efetivacao_epoca"; SUB="     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.efetivacao_epoca" ;;
    posse_ignorada) ANC="   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'lock');
  END IF;
  -- Fencing"; SUB="   WHERE n.id = p_nfe_id
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'lock');
  END IF;
  -- Fencing" ;;
    epoca_ignorada) ANC="  IF v_nfe.efetivacao_epoca IS DISTINCT FROM p_epoca THEN"; SUB="  IF false THEN" ;;
    armazem_ignorado) ANC="  IF public.recebimento_pode_nfe_usuario(p_executado_por, p_nfe_id) IS NOT TRUE THEN"; SUB="  IF false THEN" ;;
    cron_escreve) ANC="  IF p_executado_por IS NULL THEN
    RAISE EXCEPTION 'escrita no Omie exige"; SUB="  IF false THEN
    RAISE EXCEPTION 'escrita no Omie exige" ;;
    identidade_ignorada) ANC="     OR (p_detalhe ->> 'conta') IS DISTINCT FROM v_conta"; SUB="" ;;
    gemeo_ignorado) ANC="     OR EXISTS (SELECT 1 FROM public.nfe_recebimentos o"; SUB="     OR false AND EXISTS (SELECT 1 FROM public.nfe_recebimentos o" ;;
    status_ignorado) ANC="  IF v_nfe.status IS NULL OR v_nfe.status NOT IN ('conferido', 'falha_efetivacao', 'efetivacao_parcial') THEN"; SUB="  IF false THEN" ;;
    sem_folga) ANC="  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'lock');
  END IF;
  -- Fencing"; SUB="  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'lock');
  END IF;
  -- Fencing" ;;
    conferida_ignorada) ANC="         OR v_item.quantidade_conferida IS DISTINCT FROM v_item.quantidade_esperada"; SUB="" ;;
    conjunto_parcial_passa) ANC="    IF v_qtd_itens IS DISTINCT FROM cardinality(v_seqs) THEN"; SUB="    IF false THEN" ;;
    versao_nova_passa) ANC="         OR v_dec.r_conversao_id IS DISTINCT FROM v_item.conversao_id
         OR v_dec.r_quantidade_esperada IS DISTINCT FROM v_item.quantidade_esperada"; SUB="" ;;
    sem_lock_regras) ANC="    LOCK TABLE public.produto_conversao_fornecedor IN SHARE MODE;"; SUB="" ;;
    unidade_do_pretendido_livre) ANC="         OR upper(btrim(coalesce(v_e ->> 'unidade_estoque', ''))) IS DISTINCT FROM upper(btrim(coalesce(v_item.unidade_estoque, '')))"; SUB="" ;;
    seq_repetida_passa) ANC="      IF v_seq = ANY (v_seqs) THEN"; SUB="      IF false THEN" ;;
    tregua_de_outra_passa) ANC="   WHERE t.execucao_id = EXCLUDED.execucao_id OR t.livre_em <= clock_timestamp();"; SUB="   WHERE true;" ;;
    tregua_na_intencao_ignorada) ANC="  IF v_espera > 0 THEN"; SUB="  IF false THEN" ;;
    liberar_de_qualquer) ANC="   WHERE t.conta = upper(btrim(p_conta)) AND t.metodo = p_metodo AND t.execucao_id = p_execucao_id"; SUB="   WHERE t.conta = upper(btrim(p_conta)) AND t.metodo = p_metodo" ;;
    concluir_sem_alterar_passa) ANC="    IF v_alterar IS NULL OR jsonb_typeof(v_alterar) IS DISTINCT FROM 'array'
       OR"; SUB="    IF v_alterar IS NOT NULL AND jsonb_typeof(v_alterar) IS DISTINCT FROM 'array'
       AND" ;;
    concluir_quantidade_livre) ANC="jsonb_build_array(x -> 'nSequencia', x -> 'nIdProduto', (x ->> 'nQtdeRecebida')::numeric) ORDER BY (x ->> 'nSequencia')::numeric), '[]'::jsonb)
             FROM jsonb_array_elements(v_alterar) x)"; SUB="jsonb_build_array(x -> 'nSequencia', x -> 'nIdProduto') ORDER BY (x ->> 'nSequencia')::numeric), '[]'::jsonb)
             FROM jsonb_array_elements(v_alterar) x)"
      ANC2="jsonb_build_array(x -> 'nSequencia', x -> 'nIdProduto', (x ->> 'nQtdeRecebida')::numeric) ORDER BY (x ->> 'nSequencia')::numeric), '[]'::jsonb)
             FROM jsonb_array_elements(p_detalhe -> 'itens') x)"; SUB2="jsonb_build_array(x -> 'nSequencia', x -> 'nIdProduto') ORDER BY (x ->> 'nSequencia')::numeric), '[]'::jsonb)
             FROM jsonb_array_elements(p_detalhe -> 'itens') x)"; TERCEIRA=1 ;;
    aguardando_nao_nasce) ANC="       SET aguardando_confirmacao_desde = clock_timestamp(),"; SUB="       SET aguardando_confirmacao_desde = NULL," ;;
    aguardando_nao_limpa) ANC="    NEW.aguardando_confirmacao_desde := NULL;
    NEW.confirmacao_proxima_em := NULL;"; SUB="" ;;
    antiga_ainda_grava) ANC="  RAISE EXCEPTION 'registrar_intencao_efetivacao_nfe aposentada pelo PR C"; SUB="  RAISE NOTICE 'registrar_intencao_efetivacao_nfe aposentada pelo PR C" ;;
    epoca_livre) ANC="    IF NEW.efetivacao_epoca IS DISTINCT FROM OLD.efetivacao_epoca + 1
       OR coalesce(current_setting('recebimento.epoca_porta', true), '') IS DISTINCT FROM OLD.id::text THEN"; SUB="    IF NEW.efetivacao_epoca IS DISTINCT FROM OLD.efetivacao_epoca + 1 THEN" ;;
    check_epoca_ausente) ANC="      CHECK (fase <> 'intencao' OR (epoca IS NOT NULL AND epoca >= 1 AND execucao_id IS NOT NULL));"; SUB="      CHECK (true);"
      ANC2="  IF v_def IS DISTINCT FROM 'CHECK (((fase"; SUB2="  IF false AND v_def IS DISTINCT FROM 'CHECK (((fase" ;;
    job_sem_por_conta) ANC="    SELECT DISTINCT ON (upper(btrim(w.code))) n.id"; SUB="    SELECT n.id" ;;
    job_sem_backoff) ANC="       AND coalesce(n.confirmacao_proxima_em, '-infinity'::timestamptz) <= clock_timestamp()"; SUB="" ;;
    job_sem_corte) ANC="       AND (SELECT count(*) FROM public.nfe_efetivacao_tentativas t WHERE t.nfe_recebimento_id = n.id) < 800"; SUB="" ;;
    job_sem_status) ANC="       AND n.status = 'efetivacao_parcial'"; SUB="" ;;
    job_ignora_lock) ANC="       AND (n.efetivacao_lock_at IS NULL OR n.efetivacao_lock_at < clock_timestamp() - interval '10 minutes')"; SUB="" ;;
    md5_pos_pega) ANC="  IF v_espera > 0 THEN"; SUB="  IF v_espera > 1 THEN"; ANC2=""; SUB2="" ;;
    grants_abertos) ANC="REVOKE ALL ON FUNCTION public.omie_tregua_reservar(text, text, uuid) FROM PUBLIC, anon, authenticated;"; SUB=""; ANC2=""; SUB2="" ;;
    pre_aceita_portao) ANC="      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o revisado'"; SUB="      RAISE NOTICE 'x % %'"; ANC2=""; SUB2="" ;;
    *) echo "INFRA: sabotagem sem âncora: $1"; exit 3 ;;
  esac
}
VERM=0; FALS=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; alvo="${par##*:}"
  esp="$WORK/espelho-$s.sql"; log="$WORK/sabotagem-$s.log"
  TERCEIRA=0
  ancora_de "$s"
  cp "$SQL_REAL" "$esp"
  grep -qF -- "$(printf '%s' "$ANC" | head -1)" "$esp" || { echo "INFRA: âncora da sabotagem '$s' não existe no arquivo"; exit 3; }
  ANC="$ANC" SUB="$SUB" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  ! cmp -s "$esp" "$SQL_REAL" || { echo "INFRA: sabotagem '$s' não mudou nada"; exit 3; }
  if [ -n "$ANC2" ]; then
    grep -qF -- "$(printf '%s' "$ANC2" | head -1)" "$esp" || { echo "INFRA: âncora 2 da sabotagem '$s' não existe"; exit 3; }
    ANC="$ANC2" SUB="$SUB2" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  # Sabotagem de corpo com 2ª âncora própria: o PÓS de md5 também precisa sair do caminho.
  if [ "$TERCEIRA" = 1 ]; then
    ANC="$POS_ANC" SUB="$POS_SUB" perl -0pi -e 's/\Q$ENV{ANC}\E/$ENV{SUB}/' "$esp"
  fi
  # Subshell: um `exit 3` de INFRA dentro da suíte sabotada não derruba as outras sabotagens.
  ( suite "$esp" "SABOTAGEM $s" ) >"$log" 2>&1 || true
  cp "$log" "$EVID/sabotagem-$s.log" 2>/dev/null || true
  { grep -E "^  ── |^INFRA" "$log" || echo "  ── (suíte sabotada parou antes do fim)"; } | cut -c1-200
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
