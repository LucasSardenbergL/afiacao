#!/usr/bin/env bash
# Prova PG17 da migration 20261226030200_seg_historico_so_insercao_e_datas_do_servidor.sql (P2-C da revisão retroativa de 25/12).
#   bash db/test-seg-historico-so-insercao.sh > log 2>&1; rc=$?         (LC_ALL=C)
#   LOCALE_TESTE=pt_BR.UTF-8 PORT_TESTE=5483 bash db/test-seg-historico-so-insercao.sh
#
# Roteiro: estado de PRODUÇÃO (fixture + as migrations 20261225131000 e 20261225230000, já aplicadas lá; policies, gatilhos
# e ACL como medidos) → a bateria mostra o furo → migration 2x → bateria verde → estados que a migration recusa →
# sabotagens, uma camada por vez. Cada rodada compara o CONJUNTO de casos que divergem do esperado com o conjunto que
# DEVIA divergir: o mesmo confere prova o dente (os vermelhos) e o controle (o resto verde).
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
LOCALE_TESTE="${LOCALE_TESTE:-C}"; export LC_ALL="$LOCALE_TESTE" LANG="$LOCALE_TESTE"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"
RODADA="$(mktemp -d /tmp/hist-so-insercao.XXXXXX)"; DATA="$RODADA/data"; PORT="${PORT_TESTE:-5482}"
cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOCALE_TESTE" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; }
MIG="${MIG_TESTE:-$REPO_ROOT/supabase/migrations/20261226030200_seg_historico_so_insercao_e_datas_do_servidor.sql}"
ANT1="$REPO_ROOT/supabase/migrations/20261225131000_historico_forjavel_cancelamento_e_created_at.sql"
ANT2="$REPO_ROOT/supabase/migrations/20261225230000_seg_updated_at_forjavel_na_criacao.sql"
ANTES="$REPO_ROOT/db/fixtures/historico-forjavel-prod-antes.sql"
MD5_PROD=caf9ff019bdd0466111e2c6900237e61   # md5(prosrc) de private.carimba_autoria em prod (psql-ro, 2026-12-26)

U=00000000-0000-0000-0000-0000000000a1   # funcionária logada (employee)
W=00000000-0000-0000-0000-0000000000a2   # quem consta nas linhas semeadas
M=00000000-0000-0000-0000-0000000000a3   # master
C=00000000-0000-0000-0000-0000000000a4   # cliente (customer)

P -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
P -q <<SQL
ALTER DATABASE prove SET timezone = 'UTC';
SET timezone = 'UTC';
CREATE OR REPLACE FUNCTION auth.uid()  RETURNS uuid LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('test.uid',  true), '')::uuid \$f\$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS \$f\$ SELECT nullif(current_setting('test.role', true), '') \$f\$;
CREATE SCHEMA IF NOT EXISTS private;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;   -- como em prod: as policies chamam auth.uid()
ALTER ROLE service_role BYPASSRLS;                                -- como em prod (pg_roles.rolbypassrls)
CREATE TYPE public.app_role AS ENUM ('employee', 'customer', 'master');
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
  AS \$f\$ SELECT (_user_id = '$M' AND _role = 'master') OR (_user_id IN ('$U', '$W') AND _role = 'employee') OR (_user_id = '$C' AND _role = 'customer') \$f\$;

-- As 5 tabelas que carimba_autoria já cobre (as migrations anteriores conferem cada uma na PÓS).
CREATE TABLE public.profiles (user_id uuid PRIMARY KEY, name text);
CREATE TABLE public.cliente_grupos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), nome text NOT NULL, notas text, ativo boolean NOT NULL DEFAULT true,
  created_by uuid, created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.cliente_grupo_membros (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), grupo_id uuid NOT NULL, documento text NOT NULL,
  relation_type text NOT NULL DEFAULT 'incerto', valid_from date, valid_to date, confirmed_by uuid, confirmed_at timestamptz DEFAULT now(),
  note text, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.pedidos_programados (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), arquivo_path text NOT NULL, status text NOT NULL DEFAULT 'extraindo',
  created_by uuid NOT NULL, created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.carteira_coverage (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), covering_user_id uuid NOT NULL, covered_user_id uuid NOT NULL,
  active boolean NOT NULL DEFAULT true, created_by uuid NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.acoes_execucoes (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), acao text NOT NULL, origem text NOT NULL DEFAULT 'manual',
  executado_por uuid, executado_por_nome text, iniciado_em timestamptz NOT NULL DEFAULT now(), status text NOT NULL DEFAULT 'executando');

-- As 7 tabelas desta migration: colunas, defaults e NOT NULL como em prod (information_schema, psql-ro, 2026-12-26).
CREATE TABLE public.ai_decision_audit_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), decision_id uuid, action text NOT NULL, performed_by uuid,
  data_snapshot jsonb DEFAULT '{}', notes text, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.farmer_audit_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), action text NOT NULL, entity_type text NOT NULL, entity_id uuid,
  performed_by uuid NOT NULL, notes text, created_at timestamptz DEFAULT now());
CREATE TABLE public.order_price_history (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL, user_tool_id uuid, service_type text NOT NULL,
  unit_price numeric NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.cockpit_audit_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamptz NOT NULL DEFAULT now(), user_id uuid,
  action text NOT NULL, result text NOT NULL, metadata jsonb DEFAULT '{}');
CREATE TABLE public.margin_audit_log (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), customer_user_id uuid NOT NULL, farmer_id uuid NOT NULL,
  period_start date NOT NULL, period_end date NOT NULL, margin_real numeric DEFAULT 0, calculated_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz DEFAULT now());
CREATE TABLE public.pedidos_programados_envios (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), pedido_programado_id uuid NOT NULL, data_envio date NOT NULL,
  status text NOT NULL DEFAULT 'agendado', created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.pedidos_programados_itens (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), pedido_programado_id uuid NOT NULL, envio_id uuid,
  codigo_item_cliente text NOT NULL, descricao_cliente text NOT NULL, quantidade numeric NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now());
-- ACL medido em prod (has_table_privilege): anon, authenticated e service_role têm INSERT/UPDATE/DELETE nas 7. Quem barra é a RLS.
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;

DO \$rls\$ DECLARE t text; BEGIN
  FOREACH t IN ARRAY ARRAY['ai_decision_audit_log','farmer_audit_log','order_price_history','cockpit_audit_log','margin_audit_log',
                           'pedidos_programados_envios','pedidos_programados_itens'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
  END LOOP;
END \$rls\$;
-- Policies de prod (pg_policies, 2026-12-26). A de leitura de margin_audit_log está reduzida ao master (o resto do predicado não importa aqui).
CREATE POLICY "Staff can manage ai decision audit" ON public.ai_decision_audit_log FOR ALL TO authenticated
  USING ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee'))) WITH CHECK ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')));
CREATE POLICY "Staff can manage audit log" ON public.farmer_audit_log FOR ALL TO public
  USING ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee'))) WITH CHECK ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')));
CREATE POLICY "Staff can manage price history" ON public.order_price_history FOR ALL TO public
  USING ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee'))) WITH CHECK ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')));
CREATE POLICY "Staff can view all price history" ON public.order_price_history FOR SELECT TO public
  USING ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')));
CREATE POLICY "Users can view their own price history" ON public.order_price_history FOR SELECT TO public USING (auth.uid() = user_id);
CREATE POLICY "Staff can insert audit log" ON public.cockpit_audit_log FOR INSERT TO authenticated
  WITH CHECK ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')));
CREATE POLICY "Staff can view audit log" ON public.cockpit_audit_log FOR SELECT TO authenticated
  USING ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')));
CREATE POLICY "Strategic+ can view margin audit" ON public.margin_audit_log FOR SELECT TO authenticated USING ((SELECT has_role(auth.uid(), 'master')));
CREATE POLICY "System can insert margin audit" ON public.margin_audit_log FOR INSERT TO authenticated
  WITH CHECK ((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')));
CREATE POLICY pp_envios_staff_all ON public.pedidos_programados_envios FOR ALL TO public
  USING ((SELECT has_role(auth.uid(), 'employee')) OR (SELECT has_role(auth.uid(), 'master'))) WITH CHECK ((SELECT has_role(auth.uid(), 'employee')) OR (SELECT has_role(auth.uid(), 'master')));
CREATE POLICY pp_itens_staff_all ON public.pedidos_programados_itens FOR ALL TO public
  USING ((SELECT has_role(auth.uid(), 'employee')) OR (SELECT has_role(auth.uid(), 'master'))) WITH CHECK ((SELECT has_role(auth.uid(), 'employee')) OR (SELECT has_role(auth.uid(), 'master')));
SQL
P -q -f "$ANTES" >/dev/null
P -q <<SQL
SET timezone = 'UTC';
-- ACL de prod: cancelar = {authenticated, service_role}; carimba_autoria = só o dono.
REVOKE ALL ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION private.carimba_autoria() FROM PUBLIC;
-- Gatilhos como em prod (pg_get_triggerdef, 2026-12-26).
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cliente_grupos FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.cliente_grupo_membros FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.acoes_execucoes FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE TRIGGER carimba_autoria BEFORE UPDATE ON public.carteira_coverage FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria();
CREATE FUNCTION public.update_updated_at_column() RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS \$f\$ BEGIN NEW.updated_at = now(); RETURN NEW; END; \$f\$;
CREATE TRIGGER upd_pp BEFORE UPDATE ON public.pedidos_programados FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();
CREATE TRIGGER upd_pp_envios BEFORE UPDATE ON public.pedidos_programados_envios FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();
CREATE TRIGGER upd_pp_itens BEFORE UPDATE ON public.pedidos_programados_itens FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();

-- Semeadura sem usuário (escrita do servidor): o gatilho não carimba nada.
INSERT INTO public.profiles VALUES ('$U', 'Bia'), ('$W', 'Ana');
INSERT INTO public.pedidos_programados (id, arquivo_path, created_by, created_at, updated_at) VALUES ('00000000-0000-0000-0000-00000000c003', 'a.pdf', '$W', '2026-06-01 00:00+00', '2026-06-01 00:00+00');
INSERT INTO public.ai_decision_audit_log (id, action, performed_by, notes, created_at) VALUES ('00000000-0000-0000-0000-0000000000d1', 'aprovou', '$W', 'orig', '2026-06-01 00:00+00');
INSERT INTO public.farmer_audit_log (id, action, entity_type, performed_by, notes, created_at) VALUES ('00000000-0000-0000-0000-0000000000d2', 'ajuste', 'param', '$W', 'orig', '2026-06-01 00:00+00');
INSERT INTO public.order_price_history (id, user_id, service_type, unit_price, created_at) VALUES ('00000000-0000-0000-0000-0000000000d3', '$C', 'afiacao', 10, '2026-06-01 00:00+00');
INSERT INTO public.cockpit_audit_log (id, user_id, action, result, created_at) VALUES ('00000000-0000-0000-0000-0000000000d4', '$W', 'sync', 'ok', '2026-06-01 00:00+00');
INSERT INTO public.margin_audit_log (id, customer_user_id, farmer_id, period_start, period_end, margin_real, calculated_at, created_at)
  VALUES ('00000000-0000-0000-0000-0000000000d5', '$C', '$W', '2026-05-01', '2026-05-31', 10, '2026-06-01 00:00+00', '2026-06-01 00:00+00');
INSERT INTO public.pedidos_programados_envios (id, pedido_programado_id, data_envio, created_at, updated_at) VALUES ('00000000-0000-0000-0000-0000000000d6', '00000000-0000-0000-0000-00000000c003', '2026-07-01', '2026-06-01 00:00+00', '2026-06-01 00:00+00');
INSERT INTO public.pedidos_programados_itens (id, pedido_programado_id, envio_id, codigo_item_cliente, descricao_cliente, quantidade, created_at, updated_at)
  VALUES ('00000000-0000-0000-0000-0000000000d7', '00000000-0000-0000-0000-00000000c003', '00000000-0000-0000-0000-0000000000d6', 'X1', 'item', 1, '2026-06-01 00:00+00', '2026-06-01 00:00+00');

-- A data é o relógio da transação, o valor semeado, ou o que o cliente mandou?
CREATE FUNCTION public.t_data(d timestamptz) RETURNS text LANGUAGE sql AS \$f\$
  SELECT CASE WHEN d IS NULL THEN 'nula' WHEN d = now() THEN 'agora' WHEN d = '2026-06-01 00:00+00' THEN 'semeada' WHEN d = '2020-01-01 00:00+00' THEN 'FORJADA' ELSE d::text END \$f\$;
CREATE FUNCTION public.t_quem(u uuid) RETURNS text LANGUAGE sql AS \$f\$
  SELECT CASE u WHEN '$U' THEN 'logada' WHEN '$W' THEN 'outra' WHEN '$C' THEN 'cliente' ELSE COALESCE(u::text, 'nulo') END \$f\$;
-- Roda a escrita como quem chamou. Só reconhece a recusa por privilégio (42501); o resto relança.
-- As 7 tabelas dão INSERT/UPDATE/DELETE a authenticated (conferido logo abaixo), então 42501 aqui só pode vir da RLS.
CREATE FUNCTION public.t_tenta(p_sql text) RETURNS text LANGUAGE plpgsql AS \$f\$
DECLARE n int;
BEGIN
  EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT;
  RETURN 'gravou:' || n;
EXCEPTION WHEN SQLSTATE '42501' THEN RETURN 'negado';
END \$f\$;
-- Lê o retrato da linha por cima da RLS (o que ficou gravado, não o que quem escreveu enxerga).
CREATE FUNCTION public.t_ve(p_sql text) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS \$f\$
DECLARE r text; BEGIN EXECUTE p_sql INTO r; RETURN COALESCE(r, 'sem-linha'); END \$f\$;
SQL
[ "$(P -qtA -c "SELECT bool_and(has_table_privilege('authenticated', c.oid, 'INSERT') AND has_table_privilege('authenticated', c.oid, 'UPDATE') AND has_table_privilege('authenticated', c.oid, 'DELETE')) FROM pg_class c WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN ('ai_decision_audit_log','farmer_audit_log','order_price_history','cockpit_audit_log','margin_audit_log','pedidos_programados_envios','pedidos_programados_itens')")" = "t" ] \
  || { echo "HARNESS VERMELHO: authenticated sem o GRANT de tabela — um 42501 deixaria de provar a RLS"; exit 1; }

# As duas migrations anteriores, REAIS, levam a função ao corpo que está em produção.
P -q --single-transaction -f "$ANT1" >/dev/null
P -q --single-transaction -f "$ANT2" >/dev/null
MD5_LOCAL="$(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.carimba_autoria()'::regprocedure")"
[ "$MD5_LOCAL" = "$MD5_PROD" ] || { echo "HARNESS VERMELHO: o ponto de partida (md5 $MD5_LOCAL) nao e o corpo de producao ($MD5_PROD)"; exit 1; }

# caso <nome> <uid|svc> <sql da escrita, ou -> <sql do retrato, ou ->  → acrescenta "nome|escrita retrato" em $SAIDA. Transação desfeita.
caso() {
  local nome="$1" uid="$2" escrita="$3" retrato="$4" out papel=authenticated q1="" q2=""
  [ "$uid" = "svc" ] && { uid=""; papel=service_role; }
  [ "$escrita" = "-" ] || q1="SELECT public.t_tenta(\$caso\$$escrita\$caso\$);"
  [ "$retrato" = "-" ] || q2="SELECT public.t_ve(\$caso\$$retrato\$caso\$);"
  if out="$(P -qtA 2>/dev/null <<SQL
BEGIN;
SET LOCAL timezone = 'UTC';
SET LOCAL test.uid = '$uid';
SET LOCAL test.role = '$papel';
SET LOCAL ROLE $papel;
$q1
$q2
ROLLBACK;
SQL
)"; then :; else out="QUEBROU"; fi
  echo "$nome|$(printf '%s' "$out" | tr '\n' ' ' | sed 's/ *$//')" >> "$SAIDA"
}

D1=00000000-0000-0000-0000-0000000000d1; D2=00000000-0000-0000-0000-0000000000d2; D3=00000000-0000-0000-0000-0000000000d3
D4=00000000-0000-0000-0000-0000000000d4; D6=00000000-0000-0000-0000-0000000000d6; D7=00000000-0000-0000-0000-0000000000d7
PP=00000000-0000-0000-0000-00000000c003; N=00000000-0000-0000-0000-0000000000e9
F="'2020-01-01 00:00+00'"

bateria() {
  SAIDA="$1"; : > "$SAIDA"
  # ── logs: a equipe não altera nem apaga ──
  caso ai_altera        "$U" "UPDATE public.ai_decision_audit_log SET notes = 'reescrito' WHERE id = '$D1'" "SELECT 'notes=' || notes FROM ai_decision_audit_log WHERE id = '$D1'"
  caso ai_apaga         "$U" "DELETE FROM public.ai_decision_audit_log WHERE id = '$D1'"                    "SELECT 'existe' FROM ai_decision_audit_log WHERE id = '$D1'"
  caso farmer_altera    "$U" "UPDATE public.farmer_audit_log SET notes = 'reescrito' WHERE id = '$D2'"      "SELECT 'notes=' || notes FROM farmer_audit_log WHERE id = '$D2'"
  caso farmer_apaga     "$U" "DELETE FROM public.farmer_audit_log WHERE id = '$D2'"                         "SELECT 'existe' FROM farmer_audit_log WHERE id = '$D2'"
  caso preco_altera     "$U" "UPDATE public.order_price_history SET unit_price = 1 WHERE id = '$D3'"        "SELECT 'preco=' || unit_price FROM order_price_history WHERE id = '$D3'"
  caso preco_apaga      "$U" "DELETE FROM public.order_price_history WHERE id = '$D3'"                      "SELECT 'existe' FROM order_price_history WHERE id = '$D3'"
  caso master_apaga_log "$M" "DELETE FROM public.farmer_audit_log WHERE id = '$D2'"                         "SELECT 'existe' FROM farmer_audit_log WHERE id = '$D2'"
  # ── logs: quem registra logado não escolhe a data nem o autor ──
  caso ai_cria_forjada      "$U" "INSERT INTO public.ai_decision_audit_log (id, action, performed_by, created_at) VALUES ('$N', 'aprovou', '$W', $F)" "SELECT 'criada=' || t_data(created_at) || ' por=' || t_quem(performed_by) FROM ai_decision_audit_log WHERE id = '$N'"
  caso farmer_cria_forjada  "$U" "INSERT INTO public.farmer_audit_log (id, action, entity_type, performed_by, created_at) VALUES ('$N', 'ajuste', 'param', '$W', $F)" "SELECT 'criada=' || t_data(created_at) || ' por=' || t_quem(performed_by) FROM farmer_audit_log WHERE id = '$N'"
  caso preco_cria_forjada   "$U" "INSERT INTO public.order_price_history (id, user_id, service_type, unit_price, created_at) VALUES ('$N', '$C', 'afiacao', 12, $F)" "SELECT 'criada=' || t_data(created_at) || ' de=' || t_quem(user_id) FROM order_price_history WHERE id = '$N'"
  caso cockpit_cria_forjada "$U" "INSERT INTO public.cockpit_audit_log (id, user_id, action, result, created_at) VALUES ('$N', '$W', 'sync', 'ok', $F)" "SELECT 'criada=' || t_data(created_at) || ' por=' || t_quem(user_id) FROM cockpit_audit_log WHERE id = '$N'"
  # ── auditoria de margem: logado não insere execução ──
  caso margem_logada_insere "$U" "INSERT INTO public.margin_audit_log (id, customer_user_id, farmer_id, period_start, period_end, margin_real) VALUES ('$N', '$C', '$W', '2026-06-01', '2026-06-30', 999)" "SELECT 'linhas=' || count(*) FROM margin_audit_log"
  caso margem_master_insere "$M" "INSERT INTO public.margin_audit_log (id, customer_user_id, farmer_id, period_start, period_end, margin_real) VALUES ('$N', '$C', '$W', '2026-06-01', '2026-06-30', 999)" "SELECT 'linhas=' || count(*) FROM margin_audit_log"
  # ── pedido programado (operação): datas do servidor, o resto segue editável ──
  caso envio_cria_forjado   "$U" "INSERT INTO public.pedidos_programados_envios (id, pedido_programado_id, data_envio, created_at, updated_at) VALUES ('$N', '$PP', '2026-08-01', $F, $F)" "SELECT 'criada=' || t_data(created_at) || ' upd=' || t_data(updated_at) FROM pedidos_programados_envios WHERE id = '$N'"
  caso item_cria_forjado    "$U" "INSERT INTO public.pedidos_programados_itens (id, pedido_programado_id, codigo_item_cliente, descricao_cliente, quantidade, created_at, updated_at) VALUES ('$N', '$PP', 'X2', 'item', 3, $F, $F)" "SELECT 'criada=' || t_data(created_at) || ' upd=' || t_data(updated_at) FROM pedidos_programados_itens WHERE id = '$N'"
  caso envio_altera_forjando "$U" "UPDATE public.pedidos_programados_envios SET status = 'cancelado', created_at = $F, updated_at = $F WHERE id = '$D6'" "SELECT 'status=' || status || ' criada=' || t_data(created_at) || ' upd=' || t_data(updated_at) FROM pedidos_programados_envios WHERE id = '$D6'"
  caso item_altera_forjando "$U" "UPDATE public.pedidos_programados_itens SET envio_id = NULL, created_at = $F, updated_at = $F WHERE id = '$D7'" "SELECT 'envio=' || COALESCE(envio_id::text, 'nulo') || ' criada=' || t_data(created_at) || ' upd=' || t_data(updated_at) FROM pedidos_programados_itens WHERE id = '$D7'"
  # ── controles: a leitura sobreviveu à troca das policies ──
  caso ai_equipe_le         "$U" - "SELECT 'x'"
  caso ai_le_contagem       "$U" "SELECT 1 FROM public.ai_decision_audit_log" -
  caso farmer_le_contagem   "$U" "SELECT 1 FROM public.farmer_audit_log" -
  caso preco_cliente_le     "$C" "SELECT 1 FROM public.order_price_history" -
  caso margem_master_le     "$M" "SELECT 1 FROM public.margin_audit_log" -
  caso cockpit_le_contagem  "$U" "SELECT 1 FROM public.cockpit_audit_log" -
  # ── controles: escrita legítima segue passando, e quem não é da equipe segue barrado ──
  caso farmer_cria_comum    "$U" "INSERT INTO public.farmer_audit_log (id, action, entity_type, performed_by) VALUES ('$N', 'ajuste', 'param', '$U')" "SELECT 'criada=' || t_data(created_at) || ' por=' || t_quem(performed_by) FROM farmer_audit_log WHERE id = '$N'"
  caso cliente_nao_registra "$C" "INSERT INTO public.farmer_audit_log (id, action, entity_type, performed_by) VALUES ('$N', 'ajuste', 'param', '$C')" "SELECT 'linhas=' || count(*) FROM farmer_audit_log"
  caso cockpit_altera       "$U" "UPDATE public.cockpit_audit_log SET result = 'reescrito' WHERE id = '$D4'" "SELECT 'result=' || result FROM cockpit_audit_log WHERE id = '$D4'"
  caso item_altera_comum    "$U" "UPDATE public.pedidos_programados_itens SET quantidade = 2 WHERE id = '$D7'" "SELECT 'qtd=' || quantidade || ' criada=' || t_data(created_at) || ' upd=' || t_data(updated_at) FROM pedidos_programados_itens WHERE id = '$D7'"
  caso envio_apaga          "$U" "DELETE FROM public.pedidos_programados_itens WHERE id = '$D7'" "SELECT 'existe' FROM pedidos_programados_itens WHERE id = '$D7'"
  caso pedprog_cria_forjado "$U" "INSERT INTO public.pedidos_programados (id, arquivo_path, created_by, created_at, updated_at) VALUES ('$N', 'b.pdf', '$W', $F, $F)" "SELECT 'criada=' || t_data(created_at) || ' upd=' || t_data(updated_at) || ' por=' || t_quem(created_by) FROM pedidos_programados WHERE id = '$N'"
  # ── controles: escrita do servidor (sem usuário) não é carimbada nem barrada ──
  caso servidor_ai_cria       svc "INSERT INTO public.ai_decision_audit_log (id, action, performed_by, created_at) VALUES ('$N', 'aprovou', '$W', $F)" "SELECT 'criada=' || t_data(created_at) || ' por=' || t_quem(performed_by) FROM ai_decision_audit_log WHERE id = '$N'"
  caso servidor_margem_insere svc "INSERT INTO public.margin_audit_log (id, customer_user_id, farmer_id, period_start, period_end, margin_real, calculated_at) VALUES ('$N', '$C', '$W', '2026-06-01', '2026-06-30', 5, $F)" "SELECT 'linhas=' || count(*) || ' calc=' || t_data(max(calculated_at) FILTER (WHERE id = '$N')) FROM margin_audit_log"
  caso servidor_envio_altera  svc "UPDATE public.pedidos_programados_envios SET created_at = $F WHERE id = '$D6'" "SELECT 'criada=' || t_data(created_at) || ' upd=' || t_data(updated_at) FROM pedidos_programados_envios WHERE id = '$D6'"
  caso servidor_apaga_log     svc "DELETE FROM public.farmer_audit_log WHERE id = '$D2'" "SELECT 'existe' FROM farmer_audit_log WHERE id = '$D2'"
}

cat > "$RODADA/esperado.txt" <<'EOF'
ai_altera|gravou:0 notes=orig
ai_apaga|gravou:0 existe
farmer_altera|gravou:0 notes=orig
farmer_apaga|gravou:0 existe
preco_altera|gravou:0 preco=10
preco_apaga|gravou:0 existe
master_apaga_log|gravou:0 existe
ai_cria_forjada|gravou:1 criada=agora por=logada
farmer_cria_forjada|gravou:1 criada=agora por=logada
preco_cria_forjada|gravou:1 criada=agora de=cliente
cockpit_cria_forjada|gravou:1 criada=agora por=logada
margem_logada_insere|negado linhas=1
margem_master_insere|negado linhas=1
envio_cria_forjado|gravou:1 criada=agora upd=agora
item_cria_forjado|gravou:1 criada=agora upd=agora
envio_altera_forjando|gravou:1 status=cancelado criada=semeada upd=agora
item_altera_forjando|gravou:1 envio=nulo criada=semeada upd=agora
ai_equipe_le|x
ai_le_contagem|gravou:1
farmer_le_contagem|gravou:1
preco_cliente_le|gravou:1
margem_master_le|gravou:1
cockpit_le_contagem|gravou:1
farmer_cria_comum|gravou:1 criada=agora por=logada
cliente_nao_registra|negado linhas=1
cockpit_altera|gravou:0 result=ok
item_altera_comum|gravou:1 qtd=2 criada=semeada upd=agora
envio_apaga|gravou:1 sem-linha
pedprog_cria_forjado|gravou:1 criada=agora upd=agora por=logada
servidor_ai_cria|gravou:1 criada=FORJADA por=outra
servidor_margem_insere|gravou:1 linhas=2 calc=FORJADA
servidor_envio_altera|gravou:1 criada=FORJADA upd=agora
servidor_apaga_log|gravou:1 sem-linha
EOF

PASS=0; FAIL=0
# confere <rótulo> <arquivo> <casos que DEVEM divergir do esperado, separados por espaço (vazio = nenhum)>
confere() {
  local rotulo="$1" arq="$2" devem divergiram
  # shellcheck disable=SC2086  # a divisão em palavras é o que se quer: $3 é a lista de casos separada por espaço
  devem="$(printf '%s\n' $3 | sed '/^$/d' | sort | tr '\n' ' ')"
  [ "$(wc -l < "$arq" | tr -d ' ')" = "$(wc -l < "$RODADA/esperado.txt" | tr -d ' ')" ] || { echo "  ❌ $rotulo — a bateria não rodou inteira"; FAIL=$((FAIL+1)); return; }
  divergiram="$({ diff "$RODADA/esperado.txt" "$arq" || true; } | sed -n 's/^> \([^|]*\)|.*/\1/p' | sort | tr '\n' ' ')"
  if [ "$divergiram" = "$devem" ]; then
    echo "  ✅ $rotulo — divergiram exatamente: [${devem:-nenhum}]"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — deviam divergir [${devem:-nenhum}], divergiram [${divergiram:-nenhum}]"
    { diff "$RODADA/esperado.txt" "$arq" || true; } | sed 's/^/      /'
    FAIL=$((FAIL+1))
  fi
}

REESCREVE_AI="ai_altera ai_apaga"
REESCREVE_FARMER="farmer_altera farmer_apaga master_apaga_log"
REESCREVE_PRECO="preco_altera preco_apaga"
LOG_CRIA="ai_cria_forjada farmer_cria_forjada preco_cria_forjada cockpit_cria_forjada"
MARGEM="margem_logada_insere margem_master_insere"
PP_CRIA="envio_cria_forjado item_cria_forjado"
PP_ALTERA="envio_altera_forjando item_altera_forjando"
FURO="$REESCREVE_AI $REESCREVE_FARMER $REESCREVE_PRECO $LOG_CRIA $MARGEM $PP_CRIA $PP_ALTERA"

echo "── ANTES: produção (a equipe reescreve log, insere auditoria de margem e escolhe datas) ──"
bateria "$RODADA/antes.txt"; confere "estado de producao" "$RODADA/antes.txt" "$FURO"

echo "── migration real, duas vezes (idempotente) ──"
P -q --single-transaction -f "$MIG" >/dev/null
P -q --single-transaction -f "$MIG" >/dev/null
echo "  md5 novo: $(P -qtA -c "SELECT md5(prosrc) FROM pg_proc WHERE oid = 'private.carimba_autoria()'::regprocedure")"

echo "── DEPOIS: tudo como esperado ──"
bateria "$RODADA/depois.txt"; confere "migration aplicada" "$RODADA/depois.txt" ""

# recusa <rótulo> <arquivo de migration> <SQL que estraga o estado> <trecho ASCII esperado na recusa> <SQL que desfaz>
recusa() {
  local rotulo="$1" arq="$2" estraga="$3" trecho="$4" desfaz="$5"
  P -q -c "$estraga" >/dev/null
  if P -q --single-transaction -f "$arq" > "$RODADA/rec.log" 2>&1; then
    echo "  ❌ $rotulo — a migration aplicou"; FAIL=$((FAIL+1))
  elif grep -q "$trecho" "$RODADA/rec.log"; then
    echo "  ✅ $rotulo — recusou"; PASS=$((PASS+1))
  else
    echo "  ❌ $rotulo — falhou por outro motivo:"; sed 's/^/      /' "$RODADA/rec.log"; FAIL=$((FAIL+1))
  fi
  P -q -c "$desfaz" >/dev/null
}
# A migration sem um trecho, para os estados que ela mesma consertaria (o sed tem de alterar o arquivo).
sem() { sed "$1" "$MIG" > "$RODADA/mig-sem.sql"; ! cmp -s "$MIG" "$RODADA/mig-sem.sql" || { echo "HARNESS VERMELHO: sed sem efeito ($1)"; exit 1; }; }
restaura() { P -q -f "$ANTES" >/dev/null; P -q --single-transaction -f "$ANT1" >/dev/null; P -q --single-transaction -f "$ANT2" >/dev/null; P -q --single-transaction -f "$MIG" >/dev/null; }
EQUIPE="((SELECT has_role(auth.uid(), 'master')) OR (SELECT has_role(auth.uid(), 'employee')))"

echo "── PRE anti-deriva e PÓS (a migration recusa estado errado) ──"
recusa "PRE: carimba com corpo desconhecido" "$MIG" \
  "CREATE OR REPLACE FUNCTION private.carimba_autoria() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS 'BEGIN RETURN NEW; END'" \
  "PRE: carimba_autoria viva nao e a revisada" "SELECT 1"
restaura
recusa "POS: tabela sem a coluna que a funcao grava" "$MIG" \
  "ALTER TABLE public.cockpit_audit_log RENAME COLUMN user_id TO usuario" \
  "POS: public.cockpit_audit_log sem a coluna user_id" \
  "ALTER TABLE public.cockpit_audit_log RENAME COLUMN usuario TO user_id"
recusa "POS: authenticated executa a funcao" "$MIG" \
  "GRANT EXECUTE ON FUNCTION private.carimba_autoria() TO authenticated" \
  "POS: anon/authenticated executam carimba_autoria" \
  "REVOKE EXECUTE ON FUNCTION private.carimba_autoria() FROM authenticated"
recusa "POS: outra policy de UPDATE num log" "$MIG" \
  "CREATE POLICY outra ON public.cockpit_audit_log FOR UPDATE TO authenticated USING (true)" \
  "POS: public.cockpit_audit_log ainda tem policy que deixa alterar ou apagar" \
  "DROP POLICY outra ON public.cockpit_audit_log"
recusa "POS: RLS desligada num log" "$MIG" \
  "ALTER TABLE public.farmer_audit_log DISABLE ROW LEVEL SECURITY" \
  "POS: public.farmer_audit_log sem RLS ligada" \
  "ALTER TABLE public.farmer_audit_log ENABLE ROW LEVEL SECURITY"
sem "/^DROP POLICY IF EXISTS \"System can insert margin audit\"/d"
recusa "POS: INSERT da equipe na auditoria de margem continua" "$RODADA/mig-sem.sql" \
  "CREATE POLICY \"System can insert margin audit\" ON public.margin_audit_log FOR INSERT TO authenticated WITH CHECK ($EQUIPE)" \
  "POS: public.margin_audit_log com policy de INSERT diferente do esperado" \
  "DROP POLICY \"System can insert margin audit\" ON public.margin_audit_log"
sem "/^DROP POLICY IF EXISTS \"Staff can manage audit log\"/d"
recusa "POS: policy ALL antiga continua" "$RODADA/mig-sem.sql" \
  "CREATE POLICY \"Staff can manage audit log\" ON public.farmer_audit_log FOR ALL TO public USING ($EQUIPE) WITH CHECK ($EQUIPE)" \
  "POS: public.farmer_audit_log ainda tem policy que deixa alterar ou apagar" \
  "DROP POLICY \"Staff can manage audit log\" ON public.farmer_audit_log"
sem "/^CREATE POLICY equipe_le ON public.ai_decision_audit_log/,/employee/d"
recusa "POS: log ficaria sem leitura" "$RODADA/mig-sem.sql" "SELECT 1" \
  "POS: public.ai_decision_audit_log ficou sem policy de leitura" "SELECT 1"
sem "/^CREATE OR REPLACE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados_itens/,/EXECUTE FUNCTION/d"
recusa "POS: tabela nova sem o gatilho" "$RODADA/mig-sem.sql" \
  "DROP TRIGGER IF EXISTS carimba_autoria ON public.pedidos_programados_itens" \
  "POS: public.pedidos_programados_itens sem o trigger carimba_autoria" "SELECT 1"
sem "s/NEW.updated_at := now();/NEW.updated_at := clock_timestamp();/"
recusa "POS: corpo diferente do provado" "$RODADA/mig-sem.sql" "SELECT 1" \
  "POS: carimba_autoria com corpo diferente do provado" "SELECT 1"
restaura

# ── Sabotagens: uma camada por vez, cada uma partindo da migration verdadeira ──
# shellcheck disable=SC2016  # o \$function\$ é texto literal do SQL, não variável do shell
sed -n '/^CREATE OR REPLACE FUNCTION private.carimba_autoria/,/^\$function\$;/p' "$MIG" > "$RODADA/orig.sql"
[ -s "$RODADA/orig.sql" ] || { echo "HARNESS VERMELHO: não achei o corpo da função na migration"; exit 1; }
# sabota <rótulo> <expressão sed sobre o corpo> <casos que devem ficar vermelhos>
sabota() {
  local rotulo="$1" expr="$2" devem="$3" arq="$RODADA/sab.sql"
  sed "$expr" "$RODADA/orig.sql" > "$arq"
  if cmp -s "$RODADA/orig.sql" "$arq"; then echo "  ❌ $rotulo — a sabotagem não alterou o corpo (sed sem efeito)"; FAIL=$((FAIL+1)); return; fi
  P -q -f "$arq" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$rotulo" "$RODADA/sab.txt" "$devem"
  P -q -f "$RODADA/orig.sql" >/dev/null
}
# sabota_ddl <rótulo> <SQL que estraga> <SQL que desfaz> <casos que devem ficar vermelhos>
sabota_ddl() {
  P -q -c "$2" >/dev/null
  bateria "$RODADA/sab.txt"; confere "$1" "$RODADA/sab.txt" "$4"
  P -q -c "$3" >/dev/null
}
echo "── SABOTAGENS (cada uma deve deixar vermelhos só os casos dela) ──"
sabota_ddl "S1 policy ALL de volta no log de decisoes" \
  "CREATE POLICY volta ON public.ai_decision_audit_log FOR ALL TO authenticated USING ($EQUIPE) WITH CHECK ($EQUIPE)" \
  "DROP POLICY volta ON public.ai_decision_audit_log" "$REESCREVE_AI"
sabota_ddl "S2 policy ALL de volta no log do farmer" \
  "CREATE POLICY volta ON public.farmer_audit_log FOR ALL TO public USING ($EQUIPE) WITH CHECK ($EQUIPE)" \
  "DROP POLICY volta ON public.farmer_audit_log" "$REESCREVE_FARMER"
sabota_ddl "S3 policy ALL de volta no historico de preco" \
  "CREATE POLICY volta ON public.order_price_history FOR ALL TO public USING ($EQUIPE) WITH CHECK ($EQUIPE)" \
  "DROP POLICY volta ON public.order_price_history" "$REESCREVE_PRECO"
sabota_ddl "S4 so o DELETE de volta no log do farmer" \
  "CREATE POLICY volta ON public.farmer_audit_log FOR DELETE TO authenticated USING ($EQUIPE)" \
  "DROP POLICY volta ON public.farmer_audit_log" "farmer_apaga master_apaga_log"
sabota_ddl "S5 INSERT da equipe de volta na auditoria de margem" \
  "CREATE POLICY volta ON public.margin_audit_log FOR INSERT TO authenticated WITH CHECK ($EQUIPE)" \
  "DROP POLICY volta ON public.margin_audit_log" "$MARGEM"
sabota_ddl "S6 log de decisoes sem a policy de leitura" \
  "DROP POLICY equipe_le ON public.ai_decision_audit_log" \
  "CREATE POLICY equipe_le ON public.ai_decision_audit_log FOR SELECT TO authenticated USING ($EQUIPE)" "ai_le_contagem"
sabota_ddl "S7 log do farmer sem a policy de insercao" \
  "DROP POLICY equipe_registra ON public.farmer_audit_log" \
  "CREATE POLICY equipe_registra ON public.farmer_audit_log FOR INSERT TO authenticated WITH CHECK ($EQUIPE)" "farmer_cria_forjada farmer_cria_comum"
sabota_ddl "S8 gatilho desligado no log do cockpit" \
  "ALTER TABLE public.cockpit_audit_log DISABLE TRIGGER carimba_autoria" \
  "ALTER TABLE public.cockpit_audit_log ENABLE TRIGGER carimba_autoria" "cockpit_cria_forjada"
sabota_ddl "S9 gatilho dos envios so no UPDATE" \
  "CREATE OR REPLACE TRIGGER carimba_autoria BEFORE UPDATE ON public.pedidos_programados_envios FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria()" \
  "CREATE OR REPLACE TRIGGER carimba_autoria BEFORE INSERT OR UPDATE ON public.pedidos_programados_envios FOR EACH ROW EXECUTE FUNCTION private.carimba_autoria()" "envio_cria_forjado"
sabota "S10 created_at sem as tabelas de pedido programado" \
  "/^                       'pedidos_programados_envios', 'pedidos_programados_itens',\$/d" "$PP_CRIA $PP_ALTERA"
sabota "S11 created_at so do primeiro log" \
  "s/'ai_decision_audit_log', 'farmer_audit_log', 'order_price_history', 'cockpit_audit_log') THEN/'ai_decision_audit_log') THEN/" "farmer_cria_forjada preco_cria_forjada cockpit_cria_forjada"
sabota "S12 updated_at sem as tabelas de pedido programado" \
  "s/IN ('cliente_grupos', 'pedidos_programados', 'pedidos_programados_envios', 'pedidos_programados_itens') THEN/IN ('cliente_grupos', 'pedidos_programados') THEN/" "$PP_CRIA"
sabota "S13 autor do log vem de quem escreve" \
  "s/ELSIF TG_TABLE_NAME IN ('ai_decision_audit_log', 'farmer_audit_log') THEN/ELSIF false THEN/" "ai_cria_forjada farmer_cria_forjada"
sabota "S14 autor do cockpit vem de quem escreve" \
  "s/ELSIF TG_TABLE_NAME = 'cockpit_audit_log' THEN/ELSIF false THEN/" "cockpit_cria_forjada"
sabota "S15 created_at deixa de ser congelado na alteracao" \
  "s/NEW.created_at := CASE TG_OP WHEN 'INSERT' THEN now() ELSE OLD.created_at END;/IF TG_OP = 'INSERT' THEN NEW.created_at := now(); END IF;/" "$PP_ALTERA"
sabota "S16 prende tambem a escrita do servidor" \
  "s/IF v_uid IS NULL THEN RETURN NEW; END IF;/NULL;/" "servidor_ai_cria servidor_envio_altera"
# O gatilho BEFORE roda antes do WITH CHECK da policy: a escrita do cliente também quebra antes de ser negada.
sabota "S17 lista inclui tabela sem updated_at (escrita logada quebra)" \
  "s/IN ('cliente_grupos', 'pedidos_programados', 'pedidos_programados_envios', 'pedidos_programados_itens') THEN/IN ('cliente_grupos', 'pedidos_programados', 'pedidos_programados_envios', 'pedidos_programados_itens', 'farmer_audit_log') THEN/" "farmer_cria_forjada farmer_cria_comum cliente_nao_registra"

echo "── restaura a migration verdadeira e reconfere ──"
restaura
bateria "$RODADA/final.txt"; confere "restaurada" "$RODADA/final.txt" ""

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "HARNESS VERMELHO"; exit 1; }
echo "HARNESS VERDE"
