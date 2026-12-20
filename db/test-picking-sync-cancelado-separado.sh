#!/usr/bin/env bash
# Prova PG17 — supabase/migrations/20261214180000_picking_sync_cancelado_ja_separado.sql
# (fecha a corrida do C4/K6: tarefa concluída no meio da rodada da edge picking-fila-omie v0.9
#  virava `saiu_da_etapa` quando o pedido estava cancelado no Omie).
#   bash db/test-picking-sync-cancelado-separado.sh > /tmp/t.log 2>&1; echo "exit=$?"
#   LC_ALL=pt_BR.UTF-8 bash db/test-picking-sync-cancelado-separado.sh > /tmp/t.log 2>&1; echo "exit=$?"
#
# Cada banco nasce do zero (stubs + pré-requisitos de prod + as 2 migrations do picking v2 + a
# migration sob teste, o arquivo REAL). Cada banco roda o MESMO cenário e devolve um veredito em
# texto; o assert compara o veredito inteiro com o esperado daquele banco:
#   - controle (migration verdadeira, pelo MESMO caminho das sabotagens) → VERDE;
#   - sem a migration (corpo de PROD de antes) → a corrida REPRODUZIDA (saiu_da_etapa);
#   - cada sabotagem → o vermelho ESPERADO dela (não "qualquer coisa diferente": cópia que nem
#     montou ou helper quebrado não contam como dente).
# Corrida: uma 2ª sessão segura o lock da tarefa (o protocolo do picking_concluir: advisory +
# FOR UPDATE), conclui e só então comita; a RPC entra no meio, espera o lock e decide.
# Sentinelas ASCII, caixa fixa.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${PGPORT_TEST:-5961}"
SLUG="picking-sync-canc-sep"
TMP="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMP/data"
: "${LC_ALL:=C}"; export LC_ALL LANG="$LC_ALL"
# shellcheck disable=SC1091
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

echo "=== setup PG17 :$PORT (LC_ALL=$LC_ALL) ==="
LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

MIG="$REPO_ROOT/supabase/migrations/20261011020000_picking_v2_schema.sql"
MIG2="$REPO_ROOT/supabase/migrations/20261011140000_picking_v2_coleta_reserva.sql"
MIG3="$REPO_ROOT/supabase/migrations/20261214180000_picking_sync_cancelado_ja_separado.sql"

export PGOPTIONS="-c client_min_messages=warning"   # cala os NOTICEs das migrations base
Pd() { local db="$1"; shift; "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$db" -v ON_ERROR_STOP=1 "$@"; }
Pq() { Pd "$1" -tA -q -c "$2"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  OK   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FALHA $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }

U1='11111111-1111-1111-1111-111111111111'   # employee
U2='22222222-2222-2222-2222-222222222222'   # employee
UM='33333333-3333-3333-3333-333333333333'   # master
UC='44444444-4444-4444-4444-444444444444'   # customer


# Pré-requisitos que a migration LÊ e não cria, como em prod (has_role, app_role, v1, privilégios).
prereq() {
  local db="$1"
  Pd "$db" -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null || return 1
  Pd "$db" -q >/dev/null <<SQL
-- Como no Supabase: as roles alcançam public/auth (senão o 42501 viria do SCHEMA, não do REVOKE),
-- service_role tem BYPASSRLS, e objeto novo em public nasce com ALL/EXECUTE para as 3 roles —
-- sem isto os REVOKEs da migration não teriam o que morder (assert tautológico).
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
ALTER ROLE service_role BYPASSRLS;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
CREATE TYPE public.app_role AS ENUM ('master','employee','customer');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS \$f\$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) \$f\$;
INSERT INTO public.user_roles VALUES ('$U1','employee'), ('$U2','employee'), ('$UM','master'), ('$UC','customer');
-- v1 (assinaturas de prod, corpo irrelevante): a migration revoga a escrita.
CREATE FUNCTION public.ensure_picking_task_for_sales_order(p_sales_order_id uuid) RETURNS jsonb
  LANGUAGE sql SECURITY DEFINER AS \$f\$ SELECT '{}'::jsonb \$f\$;
CREATE FUNCTION public.recalcular_picking_task(p_task_id uuid) RETURNS jsonb
  LANGUAGE sql SECURITY DEFINER AS \$f\$ SELECT '{}'::jsonb \$f\$;
CREATE FUNCTION public.confirmar_item_picking(p_event_id uuid, p_task_id uuid, p_item_id uuid,
  p_quantidade_separada integer, p_lote_informado text, p_justificativa text, p_confirmed_at timestamptz)
  RETURNS jsonb LANGUAGE sql SECURITY DEFINER AS \$f\$ SELECT '{}'::jsonb \$f\$;
REVOKE ALL ON FUNCTION public.ensure_picking_task_for_sales_order(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.recalcular_picking_task(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.confirmar_item_picking(uuid,uuid,uuid,integer,text,text,timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_picking_task_for_sales_order(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.recalcular_picking_task(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.confirmar_item_picking(uuid,uuid,uuid,integer,text,text,timestamptz) TO authenticated;
SQL
}

helpers() {
  Pd "$1" -q >/dev/null <<'SQL'
CREATE SCHEMA t;
CREATE FUNCTION t.tid(a text, c bigint) RETURNS uuid LANGUAGE sql AS $f$ SELECT id FROM public.picking_tarefas WHERE account = a AND omie_codigo_pedido = c $f$;
CREATE FUNCTION t.it(ci int, cp int, q text, un text, ean text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS
  $f$ SELECT jsonb_build_object('codigo_item', ci, 'codigo_produto', cp, 'codigo', 'SKU' || cp, 'descricao', 'Produto ' || cp,
                                'quantidade', q, 'unidade', un, 'ean', ean) $f$;
CREATE FUNCTION t.ped(c bigint) RETURNS jsonb LANGUAGE sql AS
  $f$ SELECT jsonb_build_object('codigo_pedido', c, 'numero_pedido', 'N' || c, 'cliente_nome', 'Cliente ' || c,
                                'd_alt', '01/10/2026', 'h_alt', '10:00:00', 'incluido_em', '2026-09-20',
                                'itens', jsonb_build_array(t.it(1, c::int, '1', 'UN', 'E' || c))) $f$;
-- Viagem no tempo SÓ do teste (intervalo mínimo entre coletas e lease).
CREATE FUNCTION t.viajar(a text) RETURNS void LANGUAGE sql AS
  $f$ UPDATE public.picking_coleta_estado SET ultima_coleta_iniciada_em = ultima_coleta_iniciada_em - interval '1 hour',
                                              lease_ate = NULL WHERE account = a $f$;
CREATE FUNCTION t.sync(a text, presentes bigint[], pedidos jsonb, fora bigint[] DEFAULT '{}') RETURNS jsonb LANGUAGE plpgsql AS
  $f$ DECLARE r jsonb;
      BEGIN
        PERFORM t.viajar(a);
        r := public.picking_coleta_reservar(a);
        IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 't.sync: reserva negada %', r; END IF;
        RETURN public.picking_sincronizar_fila(a, (r->>'token')::uuid, presentes, cardinality(presentes), pedidos, fora, false);
      END $f$;
-- Estado de uma tarefa num texto só: status|fora_da_etapa?|nº de eventos saiu_da_etapa|nº interrompida_externa
CREATE FUNCTION t.estado(a text, c bigint) RETURNS text LANGUAGE sql AS
  $f$ SELECT tk.status || '|fora=' || (tk.fora_da_etapa_em IS NOT NULL)::text
             || '|ev_saiu=' || (SELECT count(*) FROM public.picking_eventos e WHERE e.tarefa_id = tk.id AND e.tipo = 'saiu_da_etapa')
             || '|ev_int=' || (SELECT count(*) FROM public.picking_eventos e WHERE e.tarefa_id = tk.id AND e.tipo = 'interrompida_externa')
        FROM public.picking_tarefas tk WHERE tk.id = t.tid(a, c) $f$;
CREATE FUNCTION t.md5_sync() RETURNS text LANGUAGE sql AS
  $f$ SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)'::regprocedure $f$;
SQL
}

# $1 banco, $2 arquivo da migration sob teste ('' = sem ela: o corpo de PROD de antes).
montar() {
  local db="$1" m3="$2"
  Pd postgres -q -c "CREATE DATABASE $db" >/dev/null
  prereq "$db"
  Pd "$db" -q -f "$MIG" >/dev/null
  Pd "$db" -q -f "$MIG2" >/dev/null
  if [ -n "$m3" ]; then PGOPTIONS="" Pd "$db" -q -f "$m3" >"$TMP/$db.m3.log" 2>&1 || return 1; fi
  helpers "$db"
  # Semeia 3 tarefas acompanhadas (aguardando): 101 e 103 vão ser concluídas, 102 é o controle
  # do ramo de interrupção (não-separada + cancelada).
  Pq "$db" "SELECT t.sync('oben', '{101,102,103}', jsonb_build_array(t.ped(101), t.ped(102), t.ped(103)))" >/dev/null
}

# Roda o cenário e imprime o veredito numa linha. Cancelados no Omie = {101,102,103}: a edge
# os tirou de p_presentes (total desce junto → listagem completa) e os mandou em p_confirmados_fora.
cenario() {
  local db="$1" r1 r2 t0 t1
  # (1) Sequencial: 101 concluída ANTES da RPC tomar o lock (a edge já tinha lido "aguardando").
  Pq "$db" "UPDATE public.picking_tarefas SET status = 'separado', separado_em = clock_timestamp(),
             estado_seq = estado_seq + 1 WHERE id = t.tid('oben', 101)" >/dev/null
  # (2) Corrida: a 2ª sessão segura o lock de 103 (protocolo do picking_concluir), conclui e
  #     dorme 2 s antes de comitar; a RPC entra no meio e tem de esperar o lock.
  ( Pd "$db" -tA -q >"$TMP/$db.conc.out" 2>&1 <<'SQL'
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('picking_v2_tarefa:' || t.tid('oben', 103)::text, 0));
SELECT 1 FROM public.picking_tarefas WHERE id = t.tid('oben', 103) FOR UPDATE;
UPDATE public.picking_tarefas SET status = 'separado', separado_em = clock_timestamp(), estado_seq = estado_seq + 1
 WHERE id = t.tid('oben', 103);
SELECT pg_sleep(2);
COMMIT;
SQL
  ) &
  local pid_conc=$!
  # Espera a 2ª sessão estar DENTRO da transação, dormindo com o lock (senão não há corrida).
  # pg_stat_activity é snapshot POR TRANSAÇÃO: sem o clear, a 1ª leitura do DO valeria para todas.
  Pq "$db" "DO \$w\$ BEGIN FOR i IN 1..400 LOOP
              PERFORM pg_stat_clear_snapshot();
              EXIT WHEN EXISTS (SELECT 1 FROM pg_stat_activity WHERE wait_event = 'PgSleep' AND datname = current_database());
              PERFORM pg_sleep(0.05); END LOOP; END \$w\$" >/dev/null
  local dormindo; dormindo="$(Pq "$db" "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep' AND datname = current_database()")"
  t0="$(Pq "$db" "SELECT extract(epoch FROM clock_timestamp())")"
  r1="$(Pq "$db" "SELECT t.sync('oben', '{}', '[]'::jsonb, '{101,102,103}')")"
  t1="$(Pq "$db" "SELECT extract(epoch FROM clock_timestamp())")"
  wait "$pid_conc" || { echo "CONCORRENTE_FALHOU $(head -c 300 "$TMP/$db.conc.out")"; return 0; }
  local esperou; esperou="$(awk -v a="$t0" -v b="$t1" 'BEGIN{print (b-a >= 1.0) ? "sim" : "nao"}')"
  local e1; e1="A=$(Pq "$db" "SELECT t.estado('oben',101)") B=$(Pq "$db" "SELECT t.estado('oben',102)") C=$(Pq "$db" "SELECT t.estado('oben',103)")"
  # (3) Rodada seguinte, como a edge manda: separados presentes (fora dos cancelados).
  r2="$(Pq "$db" "SELECT t.sync('oben', '{101,103}', jsonb_build_array(t.ped(101), t.ped(103)), '{102}')")"
  echo "corrida=${dormindo}/${esperou}" "$e1" \
       "r1=$(Pq "$db" "SELECT concat_ws(',', '$r1'::jsonb->>'interrompidas', '$r1'::jsonb->>'saidas_da_etapa', coalesce('$r1'::jsonb->>'cancelados_ja_separados','-'))")" \
       "| depois: A=$(Pq "$db" "SELECT t.estado('oben',101)") C=$(Pq "$db" "SELECT t.estado('oben',103)")" \
       "r2=$(Pq "$db" "SELECT concat_ws(',', '$r2'::jsonb->>'interrompidas', '$r2'::jsonb->>'saidas_da_etapa', coalesce('$r2'::jsonb->>'cancelados_ja_separados','-'))")"
}

VERDE="corrida=1/sim A=separado|fora=false|ev_saiu=0|ev_int=0 B=interrompida_externa|fora=false|ev_saiu=0|ev_int=1 C=separado|fora=false|ev_saiu=0|ev_int=0 r1=1,0,2 | depois: A=separado|fora=false|ev_saiu=0|ev_int=0 C=separado|fora=false|ev_saiu=0|ev_int=0 r2=0,0,0"
# Sem o fix (corpo de PROD de antes): as duas concluídas viram saiu_da_etapa — a corrida do C4/K6.
# (A rodada 2 só limpa `fora_da_etapa_em` porque o teste manda os dois no presente; o evento fica.)
SEM_FIX="corrida=1/sim A=separado|fora=true|ev_saiu=1|ev_int=0 B=interrompida_externa|fora=false|ev_saiu=0|ev_int=1 C=separado|fora=true|ev_saiu=1|ev_int=0 r1=1,2,- | depois: A=separado|fora=false|ev_saiu=1|ev_int=0 C=separado|fora=false|ev_saiu=1|ev_int=0 r2=0,0,-"
# Sabotagem s1 (sem o ramo separado: decide como se não tivesse relido) → concluídas REBAIXADAS.
S1="corrida=1/sim A=interrompida_externa|fora=false|ev_saiu=0|ev_int=1 B=interrompida_externa|fora=false|ev_saiu=0|ev_int=1 C=interrompida_externa|fora=false|ev_saiu=0|ev_int=1 r1=3,0,0 | depois: A=aguardando|fora=false|ev_saiu=0|ev_int=1 C=aguardando|fora=false|ev_saiu=0|ev_int=1 r2=0,0,0"

# Sabotagem s4: C (concluída NA corrida) rebaixada; A (concluída antes) intacta, porque o cursor já a via separada.
S4="corrida=1/sim A=separado|fora=false|ev_saiu=0|ev_int=0 B=interrompida_externa|fora=false|ev_saiu=0|ev_int=1 C=interrompida_externa|fora=false|ev_saiu=0|ev_int=1 r1=2,0,1 | depois: A=separado|fora=false|ev_saiu=0|ev_int=0 C=aguardando|fora=false|ev_saiu=0|ev_int=1 r2=0,0,0"

echo "=== 1. controle: a migration verdadeira ==="
if montar ctl "$MIG3"; then
  eq "controle VERDE (corrida reproduzida e fechada)" "$(cenario ctl)" "$VERDE"
  eq "postcondição emitiu o marcador" "$(grep -c 'POSTCONDICAO_OK' "$TMP/ctl.m3.log")" "1"
  eq "ACL: anon sem EXECUTE" "$(Pq ctl "SELECT has_function_privilege('anon', 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)', 'EXECUTE')")" "f"
  eq "ACL: authenticated sem EXECUTE" "$(Pq ctl "SELECT has_function_privilege('authenticated', 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)', 'EXECUTE')")" "f"
  eq "ACL: service_role com EXECUTE" "$(Pq ctl "SELECT has_function_privilege('service_role', 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)', 'EXECUTE')")" "t"
  m1="$(Pq ctl "SELECT t.md5_sync()")"
  if PGOPTIONS="" Pd ctl -q -f "$MIG3" >"$TMP/ctl.m3b.log" 2>&1; then
    eq "idempotente: 2ª aplicação mantém o corpo" "$(Pq ctl "SELECT t.md5_sync()")" "$m1"
  else bad "idempotente: 2ª aplicação falhou ($(grep -m1 ERROR "$TMP/ctl.m3b.log" | head -c 200))"; fi
else bad "controle: a migration não aplicou ($(grep -m1 ERROR "$TMP/ctl.m3.log" | head -c 300))"; fi

echo "=== 2. sem a migration: a corrida REPRODUZIDA (vermelho do bug) ==="
montar semfix ""
eq "sem fix: concluídas viram saiu_da_etapa" "$(cenario semfix)" "$SEM_FIX"

echo "=== 3. falsificação (a migration sabotada, pelo MESMO caminho do controle) ==="
# Sabotagem de COMPORTAMENTO: a pós fixa o md5 do corpo, então a cópia sabotada também rebaixa a
# pós a NOTICE (senão nem aplicaria e o "vermelho" seria só a pós). A s2 prova a pós à parte.
SEM_POS="s/RAISE EXCEPTION 'postcondição: corpo/RAISE NOTICE 'postcondição: corpo/"
sabotar() {  # $1 nome, $2 expressão sed sobre a migration sob teste
  local nome="$1" expr="$2"
  sed -e "$expr" "$MIG3" >"$TMP/$nome.sql"
  if cmp -s "$MIG3" "$TMP/$nome.sql"; then bad "F $nome: o sed não mudou nada (sabotagem inerte)"; return 1; fi
}
if sabotar s1_sem_ramo_separado "s/^        IF v_t.status = 'separado' THEN\$/        IF false THEN/;$SEM_POS"; then
  if montar s1 "$TMP/s1_sem_ramo_separado.sql"; then
    eq "F s1: sem o ramo separado, concluídas são rebaixadas (VERMELHO esperado)" "$(cenario s1)" "$S1"
    # s3 (sobre o banco s1): a função foi mudada "por fora" → a migration verdadeira tem de
    # recusar pela PRÉ e não sobrescrever (corpo vivo continua o da s1).
    m_s1="$(Pq s1 "SELECT t.md5_sync()")"
    if PGOPTIONS="" Pd s1 -q -f "$MIG3" >"$TMP/s3.log" 2>&1; then
      bad "F s3: a pré deixou sobrescrever uma versão desconhecida"
    else
      eq "F s3: pré recusou versão desconhecida (corpo intacto)" "$(Pq s1 "SELECT t.md5_sync()")" "$m_s1"
      eq "F s3: o erro veio da PRÉ" "$(grep -c 'PRE_PICKING_SYNC_FALHOU' "$TMP/s3.log")" "1"
    fi
  else bad "F s1: a cópia sabotada não aplicou ($(grep -m1 ERROR "$TMP/s1.m3.log" | head -c 300))"; fi
fi
# s4 (mutação do Codex): sem a releitura SOB o lock no laço de ausência, a RPC decide pelo
# estado do cursor (aguardando) e a concluída na corrida (C) é REBAIXADA a interrompida.
if sabotar s4_sem_releitura "/^      PERFORM pg_advisory_xact_lock(hashtextextended('picking_v2_tarefa:' || v_t.id::text, 0));\$/d;/^      SELECT \* INTO v_t FROM public.picking_tarefas t WHERE t.id = v_t.id FOR UPDATE;\$/d;$SEM_POS"; then
  if montar s4 "$TMP/s4_sem_releitura.sql"; then
    eq "F s4: sem a releitura sob o lock, a corrida rebaixa C (VERMELHO esperado)" "$(cenario s4)" "$S4"
  else bad "F s4: a cópia sabotada não aplicou ($(grep -m1 ERROR "$TMP/s4.m3.log" | head -c 300))"; fi
fi
# s2: a postcondição tem dente — corpo sem o marcador → a migration aborta e faz ROLLBACK
# (o corpo vivo continua o de antes, md5 igual ao do banco sem a migration).
if sabotar s2_postcondicao "s/^          v_canc_sep := v_canc_sep + 1;\$/          NULL;/"; then
  if montar s2 "$TMP/s2_postcondicao.sql"; then
    bad "F s2: a postcondição deixou passar um corpo sem o marcador"
  else
    eq "F s2: postcondição abortou e o corpo vivo é o de antes (ROLLBACK)" "$(Pq s2 "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)'::regprocedure")" "$(Pq semfix "SELECT t.md5_sync()")"
  fi
fi

echo
echo "RESULTADO: $PASS ok / $FAIL fail (LC_ALL=$LC_ALL)"
[ "$FAIL" -eq 0 ] && echo "PROVA_VERDE_FIM"
[ "$FAIL" -eq 0 ]
