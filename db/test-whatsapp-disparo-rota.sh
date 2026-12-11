#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════╗
# PROVA PG17 — Canal WhatsApp PR-6: motor de disparo por rota (portão de reserva + elegibilidade).
# Migration sob prova: 20261211140000_whatsapp_disparo_rota.sql.
# Rode: bash db/test-whatsapp-disparo-rota.sh > /tmp/t.log 2>&1; echo $?
# Locale: LC_ALL_TESTE=pt_BR.UTF-8 bash db/test-whatsapp-disparo-rota.sh
# ╚══════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"
PORT="${PGPORT_TEST:-5486}"
SLUG="whatsapp-disparo-rota"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
export LC_ALL="${LC_ALL_TESTE:-C}" LANG="${LC_ALL_TESTE:-C}"

SAB="$(mktemp -d "/tmp/sab-${SLUG}.XXXXXX")"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$(dirname "$DATA")" "$SAB"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "/tmp/pg-${SLUG}.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
PSQL=("$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1)
P()  { "${PSQL[@]}" "$@"; }
Pq() { P -tA -q "$@"; }

P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
P -q <<'SQL'
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA auth, public TO authenticated, anon, service_role;
-- DEFAULT PRIVILEGE do Supabase: objeto novo em public NASCE ABERTO — sem isto os REVOKE não são testados.
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
SQL

# ══════════════════════════════════════════════════════════════════
# ZONA 1 — PRÉ-REQUISITOS (colunas de prod que a migration lê; conferidas por psql-ro em 11/12)
# ══════════════════════════════════════════════════════════════════
P -q <<'SQL'
CREATE TYPE public.app_role AS ENUM ('employee','customer','master');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE TABLE public.whatsapp_templates (nome text PRIMARY KEY, ativo boolean NOT NULL DEFAULT false);
INSERT INTO public.whatsapp_templates VALUES ('colacor_proposta_recompra', false), ('colacor_status_pedido', false);
CREATE TABLE public.whatsapp_template_sends (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), template_nome text, phone_e164 text,
  dedupe_key text NOT NULL UNIQUE, status text NOT NULL DEFAULT 'queued', retry_seguro boolean DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.whatsapp_conversations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), phone_key text UNIQUE, customer_user_id uuid,
  opt_in_status text NOT NULL DEFAULT 'unknown', last_inbound_at timestamptz);
CREATE TABLE public.route_disparo_config (id boolean PRIMARY KEY DEFAULT true, meta_tier_cap integer NOT NULL DEFAULT 1000);
INSERT INTO public.route_disparo_config VALUES (true, 1000);
CREATE TABLE public.sales_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid, status text DEFAULT 'rascunho',
  deleted_at timestamptz, order_date_kpi date, created_at timestamptz NOT NULL DEFAULT now());

-- pg_cron (só o catálogo e as 2 funções que a migration usa; o comando não executa aqui)
-- schema cron + cron.job vêm do stubs-supabase.sql
CREATE FUNCTION cron.schedule(p_nome text, p_sched text, p_cmd text) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v bigint;
BEGIN
  v := COALESCE((SELECT max(jobid) FROM cron.job), 0) + 1;
  INSERT INTO cron.job(jobid, jobname, schedule, command, active) VALUES (v, p_nome, p_sched, p_cmd, true);
  RETURN v;
END $f$;
CREATE FUNCTION cron.unschedule(p_id bigint) RETURNS boolean LANGUAGE sql AS $f$
  DELETE FROM cron.job WHERE jobid = p_id RETURNING true $f$;

CREATE FUNCTION public.t_trym(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN EXECUTE p_sql; RETURN 'OK'; EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE || ':' || SQLERRM; END $f$;
GRANT EXECUTE ON FUNCTION public.t_trym(text) TO PUBLIC;
SQL

S=11111111-1111-1111-1111-111111111111     # staff (employee)
U=22222222-2222-2222-2222-222222222222     # customer (não-staff)
C1=c1000000-0000-0000-0000-000000000001
C2=c2000000-0000-0000-0000-000000000002
C3=c3000000-0000-0000-0000-000000000003
X=e0000000-0000-0000-0000-00000000000e     # execução
D=2026-12-15
P -q <<SQL
INSERT INTO auth.users(id) VALUES ('$S'),('$U') ON CONFLICT DO NOTHING;
INSERT INTO public.user_roles VALUES ('$S','employee'),('$U','customer');
SQL

MIG="$REPO_ROOT/supabase/migrations/20261211140000_whatsapp_disparo_rota.sql"
QUIETO=0; PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); [ "$QUIETO" = 1 ] || echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); [ "$QUIETO" = 1 ] || echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
tem() { case "$2" in *"$3"*) ok "$1 ($3)";; *) bad "$1 — esperado conter [$3], veio [$2]";; esac; }
q()  { Pq -c "$1"; }
como() { Pq -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);" \
            -c "SET ROLE authenticated;" -c "SELECT public.t_trym(\$q\$$2\$q\$);" | tail -1; }
comoval() { Pq -c "SELECT pg_catalog.set_config('request.jwt.claims', '{\"sub\":\"$1\",\"role\":\"authenticated\"}', false);" \
               -c "SET ROLE authenticated;" -c "$2" | tail -1; }
comorole() { Pq -c "SET ROLE $1;" -c "SELECT public.t_trym(\$q\$$2\$q\$);" | tail -1; }

espelho() { python3 - "$MIG" "$SAB/m.sql" "$1" "$2" <<'PY'
import sys
src, dst, velho, novo = sys.argv[1:5]
t = open(src, encoding="utf-8").read()
n = t.count(velho)
if n != 1:
    sys.exit(f"espelho: '{velho[:60]}' aparece {n}x (precisa 1)")
open(dst, "w", encoding="utf-8").write(t.replace(velho, novo))
PY
}

# ══════════════════════════════════════════════════════════════════
# ZONA 2 — MIGRATION REAL (+ guarda PRE contra corpo alheio e idempotência)
# ══════════════════════════════════════════════════════════════════
if P -q -1 -f "$MIG" > "$SAB/a.log" 2>&1; then ok "A0 migration aplica (PRE + objetos + PÓS)"
else bad "A0 migration falhou: $(head -c 800 "$SAB/a.log")"; exit 1; fi
if P -q -1 -f "$MIG" > "$SAB/a2.log" 2>&1; then ok "A0b re-aplicação idempotente (cron não duplica)"
else bad "A0b re-aplicação falhou: $(head -c 600 "$SAB/a2.log")"; fi
# corpo alheio já vivo ⇒ PRE aborta antes de sobrescrever
q "CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_reservar(p_execucao_id uuid, p_data_rota date, p_customer_user_id uuid, p_dedupe_key text) RETURNS TABLE (resultado text, log_id uuid) LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS \$x\$ BEGIN RETURN QUERY SELECT 'reservado'::text, NULL::uuid; END \$x\$;" >/dev/null
if P -q -1 -f "$MIG" > "$SAB/g.log" 2>&1; then bad "G PRE não pegou corpo alheio"
else tem "G PRE aborta com corpo alheio vivo" "$(cat "$SAB/g.log")" "PRE FALHOU: public.whatsapp_disparo_rota_reservar"; fi
q "DROP FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text);" >/dev/null
P -q -1 -f "$MIG" >/dev/null

# ══════════════════════════════════════════════════════════════════
# ZONA 3 — SEEDS (base limpa por check)
# ══════════════════════════════════════════════════════════════════
base() {
  q "TRUNCATE public.whatsapp_disparo_rota_log, public.whatsapp_template_sends, public.whatsapp_conversations, public.sales_orders;
     UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = true, modo_geral = false, piloto_clientes = ARRAY['$C1','$C2']::uuid[],
            max_envios_dia = 5, supressao_compra_dias = 7, cadencia_proposta_dias = 14;
     UPDATE public.whatsapp_templates SET ativo = true WHERE nome = 'colacor_proposta_recompra';
     UPDATE public.route_disparo_config SET meta_tier_cap = 1000;" >/dev/null
}
dk() { echo "proposta:$1:$D"; }
resv() { q "SELECT resultado FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$1', '$(dk "$1")')"; }
eleg() { q "SELECT $2 FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$1']::uuid[], now(), 7, 14)"; }

# ══════════════════════════════════════════════════════════════════
# ZONA 4 — ASSERTS
# ══════════════════════════════════════════════════════════════════
check_feliz() {
  base
  eq "R1 chave ligada + piloto + folga ⇒ reservado" "$(resv "$C1")" "reservado"
  eq "R1b a vaga nasce no ledger como 'reservado'" "$(q "SELECT decisao || '|' || dedupe_key FROM public.whatsapp_disparo_rota_log")" "reservado|$(dk "$C1")"
}
check_chave() {
  base; q "UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = false" >/dev/null
  eq "R2 chave desligada ⇒ nada reserva" "$(resv "$C1")" "chave_desligada"
  eq "R2b e nada nasce no ledger" "$(q "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "0"
}
check_default_desligado() {
  eq "R2c a linha de config nasce DESLIGADA (default)" \
     "$(q "SELECT (column_default = 'false') FROM information_schema.columns WHERE table_name = 'whatsapp_disparo_rota_config' AND column_name = 'envio_ativo'")" "t"
}
check_template() {
  base; q "UPDATE public.whatsapp_templates SET ativo = false WHERE nome = 'colacor_proposta_recompra'" >/dev/null
  eq "R3 template inativo ⇒ não reserva" "$(resv "$C1")" "template_inativo"
}
check_piloto() {
  base
  eq "R4 cliente fora da lista do piloto ⇒ recusado" "$(resv "$C3")" "fora_do_piloto"
  q "UPDATE public.whatsapp_disparo_rota_config SET modo_geral = true" >/dev/null
  eq "R4b modo_geral ⇒ qualquer cliente da fila" "$(resv "$C3")" "reservado"
}
check_cap_dia() {
  base; q "UPDATE public.whatsapp_disparo_rota_config SET max_envios_dia = 1" >/dev/null
  resv "$C1" >/dev/null
  eq "R5 teto do dia atingido ⇒ cap_dia" "$(resv "$C2")" "cap_dia"
  q "UPDATE public.whatsapp_disparo_rota_log SET decisao = 'pulado', motivo = 'ja_enviada'" >/dev/null
  eq "R5b vaga liberada (pulado) não conta no teto" "$(resv "$C2")" "reservado"
}
check_cap_meta() {
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 1;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('+55 37 9999-0001', 'status:x', 'sent');" >/dev/null
  eq "R6 1 destinatário nas 24h com tier 1 ⇒ cap_meta (status do pedido conta)" "$(resv "$C1")" "cap_meta"
  q "UPDATE public.whatsapp_template_sends SET status = 'failed', retry_seguro = true" >/dev/null
  eq "R6b recusa PROVADA não conta no tier" "$(resv "$C1")" "reservado"
  q "TRUNCATE public.whatsapp_disparo_rota_log;
     UPDATE public.whatsapp_template_sends SET status = 'failed', retry_seguro = false" >/dev/null
  eq "R6c envio INCERTO conta no tier" "$(resv "$C1")" "cap_meta"
  q "UPDATE public.whatsapp_template_sends SET created_at = now() - interval '25 hours'" >/dev/null
  eq "R6d envio de 25h atrás já saiu da janela" "$(resv "$C1")" "reservado"
  # agora: a vaga de C1 está viva no ledger e ainda não virou envio; tier 1 ⇒ ela ocupa a única vaga
  eq "R6e vaga em voo (sem send ainda) conta no tier" "$(resv "$C2")" "cap_meta"
}
check_cap_meta_distinto() {
  base; q "UPDATE public.route_disparo_config SET meta_tier_cap = 2;
           INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES
             ('+55 (37) 99999-0001', 'a', 'sent'), ('5537999990001', 'b', 'sent');" >/dev/null
  eq "R6f mesmo telefone em 2 envios = 1 destinatário único" "$(resv "$C1")" "reservado"
}
check_dup() {
  base; resv "$C1" >/dev/null
  eq "R7 mesma dedupe_key de novo ⇒ ja_reservado" "$(resv "$C1")" "ja_reservado"
  q "TRUNCATE public.whatsapp_disparo_rota_log;
     INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('5537999990002', '$(dk "$C1")', 'queued');" >/dev/null
  eq "R7b a vendedora já mandou (1-toque, mesma chave) ⇒ ja_enviada" "$(resv "$C1")" "ja_enviada"
  tem "R7c dedupe_key fora do formato ⇒ 22023" \
      "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$C1', 'proposta:$C2:$D')\$q\$)")" "22023"
  tem "R7d índice único: 2ª vaga viva da mesma chave ⇒ 23505" \
      "$(q "SELECT public.t_trym(\$q\$INSERT INTO public.whatsapp_disparo_rota_log (execucao_id, data_rota, customer_user_id, decisao, motivo, dedupe_key) VALUES ('$X','$D','$C2','enviado','x','k'), ('$X','$D','$C2','incerto','x','k')\$q\$)")" "23505"
}
check_concorrencia() {
  base; q "UPDATE public.whatsapp_disparo_rota_config SET max_envios_dia = 1" >/dev/null
  ( P -q -c "BEGIN" -c "SELECT * FROM public.whatsapp_disparo_rota_reservar('$X', '$D', '$C1', '$(dk "$C1")')" -c "SELECT pg_sleep(1.5)" -c "COMMIT" >/dev/null 2>&1 ) &
  local pa=$!
  sleep 0.4
  local rb; rb=$(resv "$C2")
  wait "$pa"
  eq "R8 2 workers concorrentes com teto 1 ⇒ 1 vaga só (o 2º espera e vê cap_dia)" \
     "$rb/$(q "SELECT count(*) FROM public.whatsapp_disparo_rota_log WHERE decisao = 'reservado'")" "cap_dia/1"
}
check_acl() {
  tem "R9 anon não executa o portão" "$(comorole anon "SELECT * FROM public.whatsapp_disparo_rota_reservar('$X','$D','$C1','$(dk "$C1")')")" "42501"
  tem "R9b authenticated (staff) não executa o portão" "$(como "$S" "SELECT * FROM public.whatsapp_disparo_rota_reservar('$X','$D','$C1','$(dk "$C1")')")" "42501"
  tem "R9c authenticated não executa a elegibilidade" "$(como "$S" "SELECT * FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1']::uuid[], now(), 7, 14)")" "42501"
  eq  "R9d service_role executa" "$(comorole service_role "SELECT * FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1']::uuid[], now(), 7, 14)")" "OK"
  tem "R9e staff não liga a chave (sem escrita na config)" "$(como "$S" "UPDATE public.whatsapp_disparo_rota_config SET envio_ativo = true")" "42501"
  tem "R9f staff não escreve no ledger" "$(como "$S" "INSERT INTO public.whatsapp_disparo_rota_log (execucao_id, data_rota, customer_user_id, decisao, motivo) VALUES ('$X','$D','$C1','pulado','x')")" "42501"
}
check_rls() {
  base; resv "$C1" >/dev/null
  eq "L1 staff lê o ledger" "$(comoval "$S" "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "1"
  eq "L2 customer não lê o ledger (RLS)" "$(comoval "$U" "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "0"
  eq "L3 customer não lê a config (RLS)" "$(comoval "$U" "SELECT count(*) FROM public.whatsapp_disparo_rota_config")" "0"
  tem "L4 anon não lê o ledger" "$(comorole anon "SELECT count(*) FROM public.whatsapp_disparo_rota_log")" "42501"
}
check_supressao() {
  base
  q "INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi) VALUES
       ('$C1', 'faturado', (now() AT TIME ZONE 'America/Sao_Paulo')::date - 3),
       ('$C2', 'orcamento', (now() AT TIME ZONE 'America/Sao_Paulo')::date - 1),
       ('$C2', 'cancelado', (now() AT TIME ZONE 'America/Sao_Paulo')::date - 1),
       ('$C2', 'faturado',  (now() AT TIME ZONE 'America/Sao_Paulo')::date - 30);
     INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi, deleted_at) VALUES
       ('$C3', 'faturado', (now() AT TIME ZONE 'America/Sao_Paulo')::date, now());" >/dev/null
  eq "E1 venda canônica há 3 dias ⇒ comprou_recente" "$(eleg "$C1" comprou_recente)" "t"
  eq "E1b orçamento/cancelado recentes NÃO são compra (universo canônico)" "$(eleg "$C2" comprou_recente)" "f"
  eq "E1c a venda antiga é a última venda real" "$(eleg "$C2" "ultima_venda = (now() AT TIME ZONE 'America/Sao_Paulo')::date - 30")" "t"
  eq "E1d pedido deletado não suprime" "$(eleg "$C3" comprou_recente)" "f"
  q "INSERT INTO public.sales_orders (customer_user_id, status, order_date_kpi, created_at) VALUES ('$C3', 'importado', NULL, now())" >/dev/null
  eq "E1e venda SEM order_date_kpi criada hoje suprime (ausente ≠ não comprou)" "$(eleg "$C3" comprou_recente)" "t"
}
check_cadencia() {
  base
  q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status, created_at) VALUES
       ('1', 'proposta:$C1:2026-12-01', 'queued', now() - interval '2 days'),
       ('2', 'proposta:$C2:2026-11-01', 'sent', now() - interval '20 days'),
       ('3', 'proposta:$C3:2026-12-02', 'failed', now() - interval '1 day');
     UPDATE public.whatsapp_template_sends SET retry_seguro = true WHERE dedupe_key LIKE 'proposta:$C3:%';" >/dev/null
  eq "E2 proposta 'queued' há 2 dias conta na cadência" "$(eleg "$C1" proposta_recente)" "t"
  eq "E2b proposta de 20 dias atrás já saiu da cadência de 14" "$(eleg "$C2" proposta_recente)" "f"
  eq "E2c recusa PROVADA não conta" "$(eleg "$C3" proposta_recente)" "f"
  q "UPDATE public.whatsapp_template_sends SET retry_seguro = false WHERE dedupe_key LIKE 'proposta:$C3:%'" >/dev/null
  eq "E2d 'failed' INCERTO conta" "$(eleg "$C3" proposta_recente)" "t"
  q "TRUNCATE public.whatsapp_template_sends" >/dev/null; resv "$C2" >/dev/null
  eq "E2e vaga reservada pelo motor conta (antes do envio existir)" "$(eleg "$C2" proposta_recente)" "t"
  eq "E2f status de pedido (outra chave) não conta como proposta" \
     "$(q "INSERT INTO public.whatsapp_template_sends (phone_e164, dedupe_key, status) VALUES ('9', 'status_pedido:$C1:x', 'sent'); SELECT 1" >/dev/null; eleg "$C1" proposta_recente)" "f"
}
check_conversa() {
  base
  q "INSERT INTO public.whatsapp_conversations (phone_key, customer_user_id, opt_in_status, last_inbound_at) VALUES
       ('k1', '$C1', 'opt_out', NULL), ('k2', '$C2', 'opt_in', now() - interval '2 hours'),
       ('k3', '$C3', 'opt_in', now() - interval '30 hours');" >/dev/null
  eq "E3 conversa com opt_out ⇒ opt_out" "$(eleg "$C1" opt_out)" "t"
  eq "E4 inbound há 2h ⇒ janela aberta (fica com o humano)" "$(eleg "$C2" janela_aberta)" "t"
  eq "E4b inbound há 30h ⇒ janela fechada" "$(eleg "$C3" janela_aberta)" "f"
}
check_linhas() {
  base
  eq "E5 1 linha por cliente pedido, sem histórico = tudo false (ninguém some)" \
     "$(q "SELECT count(*) || '|' || bool_or(comprou_recente OR proposta_recente OR opt_out OR janela_aberta) FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1','$C1','$C2']::uuid[], now(), 7, 14)")" "2|false"
  tem "E5b parâmetro nulo ⇒ 22023" "$(q "SELECT public.t_trym(\$q\$SELECT * FROM public.whatsapp_disparo_rota_elegibilidade(ARRAY['$C1']::uuid[], now(), NULL, 14)\$q\$)")" "22023"
}
check_cron() {
  eq "C1 cron único, 09h/12h BRT, timeout explícito" \
     "$(q "SELECT count(*) FROM cron.job WHERE jobname = 'whatsapp-disparo-rota' AND schedule = '0 12,15 * * *' AND command LIKE '%timeout_milliseconds:=150000%'")" "1"
}

TODOS=(check_feliz check_chave check_default_desligado check_template check_piloto check_cap_dia check_cap_meta
       check_cap_meta_distinto check_dup check_concorrencia check_acl check_rls check_supressao check_cadencia
       check_conversa check_linhas check_cron)
echo "· asserts"
for c in "${TODOS[@]}"; do "$c"; done
echo "controle: PASS=$PASS FAIL=$FAIL"

# ══════════════════════════════════════════════════════════════════
# ZONA 5 — FALSIFICAÇÃO (espelho em $SAB; nunca supabase/migrations/). Controle verde na MESMA invocação.
# Cada sabotagem: UMA camada; o check-alvo TEM de ficar vermelho; restaura reaplicando a migration.
# O PRE recusaria o espelho (corpo ≠ md5 do arquivo): derrubo as 2 funções antes de aplicá-lo.
# ══════════════════════════════════════════════════════════════════
[ "$FAIL" = 0 ] || { echo "controle vermelho: falsificação não roda"; exit 1; }
echo "· falsificação"
SABS=0
derruba() { q "DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text);
               DROP FUNCTION IF EXISTS public.whatsapp_disparo_rota_elegibilidade(uuid[],timestamptz,integer,integer);" >/dev/null; }
sabota() { # rótulo check velho novo
  local rot="$1" chk="$2"
  espelho "$3" "$4"
  # sem o PÓS (o md5 do corpo sabotado não bate, por desenho) — o corpo sabotado é o que importa aqui
  python3 - "$SAB/m.sql" <<'PY'
import sys
p = sys.argv[1]; t = open(p, encoding="utf-8").read()
i = t.index("DO $pos$")
open(p, "w", encoding="utf-8").write(t[:i])
PY
  derruba
  if ! P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then
    echo "  ⚠️  $rot: espelho não aplicou — $(head -c 300 "$SAB/s.log")"; FAIL=$((FAIL+1)); return
  fi
  local f0=$FAIL p0=$PASS; QUIETO=1; "$chk"; QUIETO=0
  if [ "$FAIL" -gt "$f0" ]; then echo "  ✅ $rot: $chk ficou VERMELHO"; FAIL=$f0; PASS=$p0; SABS=$((SABS+1))
  else echo "  ❌ $rot: $chk continuou VERDE (camada redundante ou inalcançada)"; FAIL=$((f0+1)); PASS=$p0; fi
  derruba; P -q -1 -f "$MIG" >/dev/null
}
sabota_aplica() { # rótulo velho novo — a pós-condição TEM de abortar
  espelho "$2" "$3"
  if P -q -1 -f "$SAB/m.sql" > "$SAB/s.log" 2>&1; then echo "  ❌ $1: pós-condição não pegou"; FAIL=$((FAIL+1))
  else case "$(cat "$SAB/s.log")" in *"POS FALHOU"*) echo "  ✅ $1: pós-condição abortou"; SABS=$((SABS+1));;
       *) echo "  ❌ $1: falhou por outro motivo — $(head -c 300 "$SAB/s.log")"; FAIL=$((FAIL+1));; esac; fi
}

sabota "S1 portão ignora a chave" check_chave "  IF NOT v_cfg.envio_ativo THEN" "  IF false AND NOT v_cfg.envio_ativo THEN"
sabota "S2 portão ignora o piloto" check_piloto "  IF NOT (v_cfg.modo_geral OR p_customer_user_id = ANY (v_cfg.piloto_clientes)) THEN" "  IF false THEN"
sabota "S3 portão sem trava advisory" check_concorrencia "  PERFORM pg_advisory_xact_lock(hashtextextended('whatsapp_disparo_rota_reservar', 0));" "  PERFORM 1;"
sabota "S4 tier ignora o envio incerto" check_cap_meta "       AND NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
    UNION ALL" "       AND t.status <> 'failed'
    UNION ALL"
sabota "S5 tier ignora a vaga em voo" check_cap_meta "     WHERE l.decisao = 'reservado' AND l.criado_em >= now() - interval '24 hours'" "     WHERE false AND l.decisao = 'reservado'"
sabota "S6 supressão fora do universo canônico (orçamento vira compra)" check_supressao \
  "       AND so.status NOT IN ('cancelado','rascunho','pendente','orcamento')" "       AND so.status NOT IN ('cancelado','rascunho','pendente')"
sabota "S7 supressão ignora venda sem data" check_supressao \
  "max(COALESCE(so.order_date_kpi, (so.created_at AT TIME ZONE 'America/Sao_Paulo')::date)) AS ultima" "max(so.order_date_kpi) AS ultima"
sabota "S8 cadência ignora o envio em voo (queued)" check_cadencia \
  "     WHERE NOT (t.status = 'failed' AND t.retry_seguro IS TRUE)
     GROUP BY a.cid" "     WHERE t.status IN ('sent','delivered','read')
     GROUP BY a.cid"
sabota "S9 cadência ignora a vaga do motor" check_cadencia "       AND l.decisao IN ('reservado','enviado','incerto')
     GROUP BY l.customer_user_id" "       AND false
     GROUP BY l.customer_user_id"
sabota "S10 portão não confere envio manual" check_dup "  IF EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
              WHERE t.dedupe_key = p_dedupe_key" "  IF false AND EXISTS (SELECT 1 FROM public.whatsapp_template_sends t
              WHERE t.dedupe_key = p_dedupe_key"
derruba
sabota_aplica "P1 portão aberto a authenticated" \
  "REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text) FROM PUBLIC, anon, authenticated;" \
  "REVOKE ALL ON FUNCTION public.whatsapp_disparo_rota_reservar(uuid,date,uuid,text) FROM PUBLIC, anon;"
derruba; P -q -1 -f "$MIG" >/dev/null
sabota_aplica "P2 cron sem timeout" "body:=jsonb_build_object('origem','cron'), timeout_milliseconds:=150000);" "body:=jsonb_build_object('origem','cron'));"
P -q -1 -f "$MIG" >/dev/null
sabota_aplica "P3 ledger com escrita aberta a authenticated" \
  "GRANT SELECT ON public.whatsapp_disparo_rota_log TO authenticated;" "GRANT SELECT, INSERT ON public.whatsapp_disparo_rota_log TO authenticated;"
P -q -1 -f "$MIG" >/dev/null

# volta ao estado verdadeiro e reconfirma o controle
check_feliz >/dev/null
echo "sabotagens vermelhas: $SABS"
echo "RESULTADO: PASS=$PASS FAIL=$FAIL locale=$LC_ALL"
[ "$FAIL" = 0 ] && echo "PROVA-WHATSAPP-DISPARO-ROTA-OK"
[ "$FAIL" = 0 ]
