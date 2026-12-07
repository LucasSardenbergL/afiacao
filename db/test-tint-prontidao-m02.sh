#!/usr/bin/env bash
# test-tint-prontidao-m02.sh — prova PG17 das migrations 20261205200000_tint_prontidao_m02.sql (A1),
# 20261206200000_tint_estimador_m02_taxa_emprestada.sql (A2) e 20261206233000_tint_m02_cobertura_e_taxa_desde_ativacao.sql (A3)
# (giro de corante, Fase 2, PR 6: prontidão para a 2ª máquina — banco).
#
# Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §10 e §11 item 6.
#
# Template = snapshot VIVO + as migrations vivas do giro (consumo 20261028100000, giro 20261028100100, estimador
# 20261205110000 + corretiva 20261205180000, motor de prod 20261118120000 e política 20261205160000). As migrations
# sob prova são as REAIS (A1, A2 e A3, nessa ordem), aplicadas por suíte; cada cenário roda num banco próprio, clonado. Relógio fixo T0 = 2026-11-20 00:00 SP (passado: a RPC de
# contagem recusa contado_em no futuro do relógio real).
#
# O ESTIMADOR é recriado só pela A2, por cima da corretiva 20261205180000: M6/M6T conferem o destino do canister
# (que veio da corretiva) no estado combinado; M9, a taxa emprestada marcando 'projetada' (o delta da A2); o M8, que
# com uma origem só o estimador novo é idêntico ao vivo. A A3 recria a cobertura do depósito (da A1) e o estimador (da
# A2): M11–M13 são o go-live realista (ativação no meio do dia, 1ª dose dias depois, carga desde o piso, desativação no
# meio do dia, M02 sem extração); M14–M16, as travas da revisão do Fable. F1–F6 e F9–F12 sabotam a A1; F7, F8 e
# F13–F24, a A3 (o corpo vivo).
#
# Paridade: antes da migration, o template guarda CÓPIAS das funções vivas (_old_estimado, _old_diario, _old_giro);
# com uma origem só (M01), as novas têm de devolver exatamente as mesmas linhas (EXCEPT ALL nos dois sentidos).
#
#   db/test-tint-prontidao-m02.sh               → controle; imprime `PASS=<n>  FAIL=<m>`
#   db/test-tint-prontidao-m02.sh --falsificar  → controle + sabotagens NA MESMA invocação
#   HARNESS_LOCALE=pt_BR.UTF-8 db/test-tint-prontidao-m02.sh   → o mesmo no outro locale
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper e versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"   # exporta PGBIN — fail-CLOSED, confere a major POSITIVAMENTE
PORT="${PGPORT_TEST:-${PORT:-5486}}"
MODO=normal
case "${1:-}" in
  --falsificar) MODO=falsificar ;;
  "") ;;
  *) echo "uso: $0 [--falsificar]"; exit 2 ;;
esac
LOC="${HARNESS_LOCALE:-C}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-m02.XXXXXX")"
SOCK="$(mktemp -d /tmp/pgs.XXXXXX)"   # socket curto: o limite do Unix-domain socket é 103 bytes
DATA="$TMP/data"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
BASE="$REPO_ROOT/supabase/migrations/20261028100000_tint_consumo_corante.sql"
GIRO="$REPO_ROOT/supabase/migrations/20261028100100_tint_corante_giro.sql"
EST="$REPO_ROOT/supabase/migrations/20261205110000_tint_estoque_wp_estimador.sql"
MOTOR_PROD="$REPO_ROOT/supabase/migrations/20261118120000_reposicao_acaminho_relogio_do_sync.sql"
POL="$REPO_ROOT/supabase/migrations/20261205160000_tint_politica_wp_motor.sql"
MIG="$REPO_ROOT/supabase/migrations/20261205200000_tint_prontidao_m02.sql"
MIG2="$REPO_ROOT/supabase/migrations/20261206200000_tint_estimador_m02_taxa_emprestada.sql"
MIG3="$REPO_ROOT/supabase/migrations/20261206233000_tint_m02_cobertura_e_taxa_desde_ativacao.sql"
CORR="$REPO_ROOT/supabase/migrations/20261205180000_tint_estoque_wp_estimador_corretiva.sql"
export LC_ALL=C LANG=C

for f in "$SNAP" "$BASE" "$GIRO" "$EST" "$CORR" "$MOTOR_PROD" "$POL" "$MIG" "$MIG2" "$MIG3"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP" "$SOCK"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c lc_messages=$LOC -c fsync=off -c full_page_writes=off -c synchronous_commit=off -c jit=off" \
  -l "$TMP/pg.log" -w start >/dev/null
PA() { PGOPTIONS="-c client_min_messages=warning" "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -v ON_ERROR_STOP=1 "$@"; }
echo "PG: $("$PGBIN/postgres" --version) · locale=$LOC"

# esperar_sql <db> <sql> — até 10 s pela 1ª linha ≥ 1; imprime 1 (viu) ou 0 (não viu). É OBSERVAÇÃO, não sono.
esperar_sql() {
  local db=$1 q=$2 n
  for _ in $(seq 1 100); do
    n="$(PA -d "$db" -tA -c "$q" 2>/dev/null || echo 0)"
    if [ "${n:-0}" -ge 1 ] 2>/dev/null; then echo 1; return 0; fi
    sleep 0.1
  done
  echo 0
}

# ── template: stubs + prelude + snapshot + grants do Supabase + migrations vivas do giro ────────────────────
PA -q -d postgres -c "CREATE DATABASE tpl" >/dev/null
T0() { PA -d tpl "$@"; }
T0 -q -f "$REPO_ROOT/db/stubs-supabase.sql" >/dev/null
T0 -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql" >/dev/null
sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$SNAP" \
  | grep -vE '^\\(un)?restrict |^SET transaction_timeout' > "$TMP/snap.sql"
T0 -q --single-transaction -f "$TMP/snap.sql" >/dev/null
T0 -q <<'SQL' >/dev/null
ALTER ROLE service_role BYPASSRLS;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
GRANT ALL ON ALL TABLES IN SCHEMA public TO anon, authenticated, service_role;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT COALESCE(nullif(current_setting('request.jwt.claim.role', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role') $$;
CREATE OR REPLACE FUNCTION cron.schedule(p_jobname text, p_schedule text, p_command text)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v_id bigint;
BEGIN
  SELECT jobid INTO v_id FROM cron.job WHERE jobname = p_jobname;
  IF v_id IS NULL THEN
    SELECT COALESCE(MAX(jobid), 0) + 1 INTO v_id FROM cron.job;
    INSERT INTO cron.job (jobid, jobname, schedule, command, active) VALUES (v_id, p_jobname, p_schedule, p_command, true);
  ELSE
    UPDATE cron.job SET schedule = p_schedule, command = p_command, active = true WHERE jobid = v_id;
  END IF;
  RETURN v_id;
END $$;
CREATE OR REPLACE FUNCTION cron.unschedule(p_jobname text)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM cron.job WHERE jobname = p_jobname;
  RETURN FOUND;
END $$;
SQL
T0 -q --single-transaction -f "$BASE" >/dev/null
T0 -q --single-transaction -f "$GIRO" >/dev/null
T0 -q --single-transaction -f "$EST" >/dev/null
T0 -q --single-transaction -f "$CORR" >/dev/null
# Motor de prod (o snapshot traz um anterior): o corpo da 20261118 sem TRAVA/PRE + a cauda dela; depois a política.
awk '/^CREATE OR REPLACE FUNCTION public\.gerar_pedidos_sugeridos_ciclo/{on=1} on{print} on && /^\$function\$;$/{exit}' \
  "$MOTOR_PROD" > "$TMP/motor-prod.sql"
awk 'f{print} /^\$function\$;$/{f=1}' "$MOTOR_PROD" > "$TMP/motor-prod-cauda.sql"
T0 -q --single-transaction -f "$TMP/motor-prod.sql" -f "$TMP/motor-prod-cauda.sql" >/dev/null
T0 -q --single-transaction -f "$POL" >/dev/null

# Os predecessores que a PRE aceita têm de ser os de PROD: o template precisa estar EXATAMENTE neles.
MD5S="$(T0 -tA -c "SELECT string_agg(p.oid::regprocedure::text || '=' || md5(p.prosrc), ' ' ORDER BY p.proname) FROM pg_proc p
  WHERE p.proname IN ('tint_promote_preparacoes','tint_corante_consumo_diario_em','tint_corante_giro_em','tint_estoque_wp_estimado_em_interno')")"
case "$MD5S" in
  "tint_corante_consumo_diario_em(timestamp with time zone)=21db89fd14532d57082c406f333d82eb tint_corante_giro_em(timestamp with time zone)=d674c7c24eb7d7be8f19c60944881bdf tint_estoque_wp_estimado_em_interno(text,timestamp with time zone)=ed7c989c3f5898bf320f5874f9e59305 tint_promote_preparacoes(uuid)=36eca0852f570cc1f464b4b1553b6333") ;;
  *) echo "INFRA: o template não está nas funções de prod: $MD5S"; exit 1 ;;
esac

T0 -q <<'SQL' >/dev/null
-- Cópias das funções VIVAS (paridade com uma origem só): mesmo corpo, outro nome.
DO $$
DECLARE d text;
BEGIN
  d := pg_get_functiondef('public.tint_estoque_wp_estimado_em_interno(text, timestamptz)'::regprocedure);
  EXECUTE replace(d, 'public.tint_estoque_wp_estimado_em_interno(', 'public._old_estimado(');
  d := pg_get_functiondef('public.tint_corante_consumo_diario_em(timestamptz)'::regprocedure);
  EXECUTE replace(d, 'public.tint_corante_consumo_diario_em(', 'public._old_diario(');
  d := pg_get_functiondef('public.tint_corante_giro_em(timestamptz)'::regprocedure);
  d := replace(d, 'public.tint_corante_giro_em(', 'public._old_giro(');
  EXECUTE replace(d, 'public.tint_corante_consumo_diario_em(p_agora)', 'public._old_diario(p_agora)');
END $$;

SET check_function_bodies = off;
CREATE TABLE _t_res (ord serial, nome text NOT NULL, ok boolean NOT NULL, detalhe text);
GRANT ALL ON _t_res TO PUBLIC;
GRANT ALL ON SEQUENCE _t_res_ord_seq TO PUBLIC;
CREATE FUNCTION _t_assert(p_nome text, p_ok boolean, p_detalhe text DEFAULT '')
RETURNS void LANGUAGE sql AS $$ INSERT INTO _t_res (nome, ok, detalhe) VALUES (p_nome, COALESCE(p_ok, false), p_detalhe) $$;
CREATE FUNCTION _t_eq(p_nome text, p_got numeric, p_esp numeric) RETURNS void LANGUAGE sql AS $$
  SELECT _t_assert(p_nome, p_got IS NOT NULL AND abs(p_got - p_esp) < 0.001, 'veio ' || COALESCE(p_got::text, 'NULL') || ', esperado ' || p_esp::text) $$;
CREATE FUNCTION _t_eqt(p_nome text, p_got text, p_esp text) RETURNS void LANGUAGE sql AS $$
  SELECT _t_assert(p_nome, p_got IS NOT DISTINCT FROM p_esp, 'veio ' || COALESCE(p_got, 'NULL') || ', esperado ' || COALESCE(p_esp, 'NULL')) $$;
-- Executa e devolve 'OK' ou a SQLSTATE ESPERÁVEL; qualquer outra exceção SOBE (o cenário vira EXEC vermelho).
CREATE FUNCTION _t_sqlstate(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION
  WHEN SQLSTATE 'TM001' THEN RETURN 'TM001';
  WHEN SQLSTATE 'TM002' THEN RETURN 'TM002';
  WHEN SQLSTATE 'TM003' THEN RETURN 'TM003';
  WHEN SQLSTATE 'TC003' THEN RETURN 'TC003';
  WHEN insufficient_privilege THEN RETURN '42501';
END $$;
GRANT EXECUTE ON FUNCTION _t_sqlstate(text), _t_assert(text, boolean, text) TO PUBLIC;

CREATE FUNCTION _t0() RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$ SELECT timestamptz '2026-11-20 00:00:00-03' $$;
-- Meio-dia SP de T0 − n dias.
CREATE FUNCTION _t_dia(n int) RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$ SELECT _t0() - make_interval(days => n) + interval '12 hours' $$;

-- Usuários: master, staff (employee) e cliente.
INSERT INTO auth.users (id) VALUES ('00000000-0000-0000-0000-0000000000a1'), ('00000000-0000-0000-0000-0000000000e1'),
                                   ('00000000-0000-0000-0000-0000000000c1');
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-0000-0000-0000000000a1', 'master'), ('00000000-0000-0000-0000-0000000000e1', 'employee'),
  ('00000000-0000-0000-0000-0000000000c1', 'customer');

-- Catálogo: WP01 e WP08 (QT+GL) na oben; PU20 (corante conhecido, fora do escopo WP: sem produto Omie); WP01 da colacor.
INSERT INTO public.warehouses (id, code, name) VALUES
  ('0b000000-0000-0000-0000-000000000001', 'OB', 'Oben'), ('0c000000-0000-0000-0000-000000000001', 'CC', 'Colacor');
INSERT INTO public.omie_products (id, omie_codigo_produto, codigo, descricao, account) VALUES
  ('10000000-0000-0000-0000-000000000001', 1001, 'P1001', 'WP01.3900QT CONCENTRADO PRETO', 'oben'),
  ('10000000-0000-0000-0000-000000000002', 1002, 'P1002', 'WP01.3900GL CONCENTRADO PRETO', 'oben'),
  ('10000000-0000-0000-0000-000000000003', 8001, 'P8001', 'WP08.3900QT CONCENTRADO ALARANJADO', 'oben'),
  ('10000000-0000-0000-0000-000000000004', 8002, 'P8002', 'WP08.3900GL CONCENTRADO ALARANJADO', 'oben'),
  ('10000000-0000-0000-0000-000000000009', 5001, 'P5001', 'WP01.3900QT CONCENTRADO PRETO', 'colacor');
INSERT INTO public.tint_corantes (id, account, id_corante_sayersystem, descricao, volume_total_ml, omie_product_id,
                                  capacidade_canister_ml, capacidade_confirmada) VALUES
  ('a0000000-0000-0000-0000-000000000001', 'oben', '1', 'WP01', 810, '10000000-0000-0000-0000-000000000001', 2000, true),
  ('a0000000-0000-0000-0000-000000000008', 'oben', '8', 'WP08', 810, '10000000-0000-0000-0000-000000000003', 2000, true),
  ('a0000000-0000-0000-0000-000000000020', 'oben', '20', 'PU20', 900, NULL, NULL, false),
  ('c0000000-0000-0000-0000-000000000001', 'colacor', '1', 'WP01c', 810, '10000000-0000-0000-0000-000000000009', 2000, true);
INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, unidade_base, fator_para_base,
                                               unidades_omie_por_embalagem, ativo) VALUES
  ('oben', 'b0000000-0000-0000-0000-000000000001', '1001', 'QT', 1, 0.81, true),
  ('oben', 'b0000000-0000-0000-0000-000000000001', '1002', 'QT', 4, 3.24, true),
  ('oben', 'b0000000-0000-0000-0000-000000000008', '8001', 'QT', 1, 0.81, true),
  ('oben', 'b0000000-0000-0000-0000-000000000008', '8002', 'QT', 4, 3.24, true);
-- A M01 instalada: dona do catálogo (automatic_primary).
INSERT INTO public.tint_integration_settings (id, account, store_code, store_name, integration_mode, sync_token, sync_enabled)
VALUES ('aaaaaaaa-0000-0000-0000-000000000001', 'oben', 'M01', 'Oben M01', 'automatic_primary', 'tok-m01', true);

CREATE FUNCTION _t_wp(p text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p WHEN 'WP01' THEN 'a0000000-0000-0000-0000-000000000001'::uuid
                WHEN 'WP08' THEN 'a0000000-0000-0000-0000-000000000008'::uuid
                WHEN 'PU20' THEN 'a0000000-0000-0000-0000-000000000020'::uuid
                WHEN 'WP01c' THEN 'c0000000-0000-0000-0000-000000000001'::uuid END $$;
CREATE FUNCTION _t_jwt(p_uid text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claim.sub', COALESCE(p_uid, ''), false) $$;
CREATE FUNCTION _t_master() RETURNS void LANGUAGE sql AS $$ SELECT _t_jwt('00000000-0000-0000-0000-0000000000a1') $$;
CREATE FUNCTION _t_staff() RETURNS void LANGUAGE sql AS $$ SELECT _t_jwt('00000000-0000-0000-0000-0000000000e1') $$;
-- Tabela do canister de uma máquina: 0 mm → 0 ml, 100 → 1000, 200 → 2000; volume morto 150; resolução 25.
CREATE FUNCTION _t_canister(p_store text, p_account text DEFAULT 'oben') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde, volume_morto_ml, resolucao_ml)
  VALUES (p_account, p_store, NULL, 1, '2026-01-01', 150, 25) RETURNING id INTO v;
  INSERT INTO tint_canister_conversao_ponto (conversao_id, altura_mm, ml) VALUES (v, 0, 0), (v, 100, 1000), (v, 200, 2000);
END $$;
-- Extração completa (cobertura) de uma máquina; completa no fim da janela.
CREATE FUNCTION _t_ext(p_store text, p_desde timestamptz, p_ate timestamptz, p_account text DEFAULT 'oben')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
  VALUES (v, p_account, p_store, 'incremental', p_desde, p_ate, p_ate, p_ate + interval '30 minutes');
  INSERT INTO tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate, consultado_em,
                                      total_lotes, criada_em, completa_em)
  VALUES (v, p_account, p_store, 'incremental', p_desde, p_ate, p_ate, 1, p_ate, p_ate);
END $$;
-- Uma preparação válida com uma dose, gravada direto no fato (cenários que não são sobre a promoção).
CREATE FUNCTION _t_dose(p_store text, p_wp text, p_em timestamptz, p_ml numeric, p_account text DEFAULT 'oben',
                        p_prep text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text := COALESCE(p_prep, 'P' || md5(random()::text));
BEGIN
  INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
  VALUES (p_account, p_store, v, p_em, 'valida', p_em, p_em, gen_random_uuid());
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml, data_dosagem, sync_run_id, run_criado_em)
  VALUES (p_account, p_store, v, 1, 'x', _t_wp(p_wp), p_ml, p_em, gen_random_uuid(), p_em);
END $$;
-- Uma dose por dia (meio-dia SP) de T0−p_de a T0−p_ate dias (inclusive).
CREATE FUNCTION _t_doses(p_store text, p_wp text, p_de int, p_ate int, p_ml numeric) RETURNS void LANGUAGE sql AS $$
  SELECT count(_t_dose(p_store, p_wp, _t_dia(n), p_ml)) FROM generate_series(p_ate, p_de) n $$;
-- A M02 como CAPACIDADE (só nos testes): agente próprio em preparations_only, origem no depósito, tabela do canister.
CREATE FUNCTION _t_m02(p_ativa timestamptz) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO tint_integration_settings (id, account, store_code, store_name, integration_mode, sync_token, sync_enabled)
  VALUES ('aaaaaaaa-0000-0000-0000-000000000002', 'oben', 'M02', 'Oben M02', 'preparations_only', 'tok-m02', true);
  INSERT INTO tint_estoque_origem (empresa, account, store_code, ativa_desde) VALUES ('OBEN', 'oben', 'M02', p_ativa);
  PERFORM _t_canister('M02');
END $$;
-- Contagem de UM WP pela RPC, como o staff. p_can: [{"s": "M01", "h": 100}, ...] (altura em mm por máquina).
CREATE FUNCTION _t_contar(p_client text, p_em timestamptz, p_wp text, p_qt int, p_gl int, p_sobra int, p_can jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM _t_staff();
  RETURN tint_contagem_registrar(jsonb_build_object(
    'client_uuid', p_client, 'empresa', 'OBEN', 'contado_em', p_em,
    'itens', jsonb_build_array(jsonb_build_object(
      'tint_corante_id', _t_wp(p_wp), 'latas_qt', p_qt, 'latas_gl', p_gl, 'sobra_quartos', p_sobra,
      'canisters', (SELECT COALESCE(jsonb_agg(jsonb_build_object('account', 'oben', 'store_code', c ->> 's',
                                                                 'altura_mm', (c ->> 'h')::numeric)), '[]'::jsonb)
                      FROM jsonb_array_elements(p_can) c)))));
END $$;
-- Uma coluna do estimador (texto) para o WP no instante.
CREATE FUNCTION _t_e(p_wp text, p_em timestamptz, p_col text, p_empresa text DEFAULT 'OBEN') RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(e) ->> p_col FROM tint_estoque_wp_estimado_em_interno(p_empresa, p_em) e WHERE e.wp_codigo = p_wp $$;
CREATE FUNCTION _t_en(p_wp text, p_em timestamptz, p_col text) RETURNS numeric LANGUAGE sql AS $$ SELECT _t_e(p_wp, p_em, p_col)::numeric $$;
-- Um campo do canister de uma máquina no jsonb do estimador.
CREATE FUNCTION _t_can(p_wp text, p_em timestamptz, p_store text, p_campo text) RETURNS text LANGUAGE sql AS $$
  SELECT x ->> p_campo FROM jsonb_array_elements(_t_e(p_wp, p_em, 'canisters')::jsonb) x WHERE x ->> 'store_code' = p_store $$;
-- Diário do giro por depósito.
CREATE FUNCTION _t_diario(p_empresa text, p_wp text, p_dia date) RETURNS numeric LANGUAGE sql AS $$
  SELECT d.qtd_ml FROM tint_corante_consumo_diario_em(p_empresa, _t0()) d WHERE d.tint_corante_id = _t_wp(p_wp) AND d.dia = p_dia $$;

-- ── promoção real: plano, lote como a edge monta (run complete + pendente, staging, manifesto) e o consumidor ──
CREATE TABLE _t_ticks (n serial, r jsonb);
CREATE FUNCTION _t_drenar() RETURNS int LANGUAGE plpgsql AS $$
DECLARE v jsonb; i int := 0;
BEGIN
  LOOP
    v := public.tint_preparacoes_tick();
    INSERT INTO _t_ticks (r) VALUES (v);
    i := i + 1;
    EXIT WHEN v ->> 'acao' IN ('fila_vazia', 'pulado_tick_concorrente') OR i >= 50;
  END LOOP;
  RETURN i;
END $$;
CREATE FUNCTION _t_plano(p_store text, p_desde timestamptz, p_ate timestamptz, p_modo text DEFAULT 'incremental')
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
  VALUES (v, 'oben', p_store, p_modo, p_desde, p_ate, p_desde, p_desde + interval '30 minutes');
  RETURN v;
END $$;
-- p_specs: 'ID|data_dosagem|corante:qtd,corante:qtd'.
CREATE FUNCTION _t_lote(p_run uuid, p_ext uuid, p_store text, p_started timestamptz, p_specs text[]) RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  pl record; s text; a text[]; it text; b text[]; v_pid uuid; v_ord int; v_np int := 0; v_ni int := 0; v_min text; v_max text;
BEGIN
  SELECT * INTO pl FROM tint_consumo_planos WHERE extracao_id = p_ext;
  INSERT INTO tint_sync_runs (id, setting_id, account, store_code, sync_type, status, started_at, completed_at, promocao_status)
  VALUES (p_run, (SELECT st.id FROM tint_integration_settings st WHERE st.account = 'oben' AND st.store_code = p_store),
          'oben', p_store, 'preparations', 'complete', p_started, p_started + interval '1 second', 'pendente');
  FOREACH s IN ARRAY p_specs LOOP
    a := string_to_array(s, '|');
    v_pid := gen_random_uuid();
    INSERT INTO tint_staging_preparacoes (id, sync_run_id, account, store_code, preparacao_id, data_preparacao)
    VALUES (v_pid, p_run, 'oben', p_store, a[1], a[2]::timestamptz);
    v_np := v_np + 1;
    v_ord := 0;
    FOREACH it IN ARRAY string_to_array(a[3], ',') LOOP
      b := string_to_array(it, ':');
      v_ord := v_ord + 1;
      INSERT INTO tint_staging_preparacao_itens (sync_run_id, staging_preparacao_id, id_corante, ordem, qtd_ml)
      VALUES (p_run, v_pid, b[1], v_ord, b[2]::numeric);
      v_ni := v_ni + 1;
    END LOOP;
  END LOOP;
  SELECT min(sp.preparacao_id COLLATE "C"), max(sp.preparacao_id COLLATE "C") INTO v_min, v_max
    FROM tint_staging_preparacoes sp WHERE sp.sync_run_id = p_run;
  INSERT INTO tint_staging_preparacao_manifestos (sync_run_id, account, store_code, extracao_id, lote, total_lotes,
    modo, janela_desde, janela_ate, consultado_em, n_preparacoes, n_rejeitadas, n_itens, primeira_preparacao_id, ultima_preparacao_id)
  VALUES (p_run, 'oben', p_store, p_ext, 1, 1, pl.modo, pl.janela_desde, pl.janela_ate, pl.janela_ate, v_np, 0, v_ni, v_min, v_max);
END $$;
-- WP resolvido no fato (texto do código do teste, NULL ou o uuid cru).
CREATE FUNCTION _t_fato(p_store text, p_prep text, p_id text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE((SELECT CASE c.tint_corante_id WHEN _t_wp('WP01') THEN 'WP01' WHEN _t_wp('WP08') THEN 'WP08'
                                                 WHEN _t_wp('PU20') THEN 'PU20' ELSE c.tint_corante_id::text END
                     FROM tint_consumo_corante c
                    WHERE c.account = 'oben' AND c.store_code = p_store AND c.preparacao_id = p_prep AND c.id_corante_origem = p_id),
                  CASE WHEN EXISTS (SELECT 1 FROM tint_consumo_corante c WHERE c.account = 'oben' AND c.store_code = p_store
                                       AND c.preparacao_id = p_prep AND c.id_corante_origem = p_id) THEN 'NULL' END) $$;
CREATE FUNCTION _t_validar(p_store text, p_itens jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT tint_corante_origem_validar('oben', p_store, p_itens) $$;
CREATE FUNCTION _t_map(p_id text, p_wp text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  SELECT jsonb_build_object('id_corante_origem', p_id, 'tint_corante_id', _t_wp(p_wp)) $$;

-- Cenário padrão: canister da M01 e M01 coberta de 01/08 até T0.
CREATE FUNCTION _t_base() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM _t_canister('M01');
  PERFORM _t_ext('M01', '2026-08-01 00:00-03', _t0());
END $$;
SQL

# ═════════════════════════════ CENÁRIOS ═════════════════════════════
# M1 — o MESMO id local ('1') aponta para WP DIFERENTES nas duas origens, com o MESMO preparacao_id ('PX'), pela promoção
#      real; o reenvio da M02 (PX editada) converge só na M02; os saldos por WP batem.
cen_M1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
SELECT _t_ext('M02', '2026-09-01 00:00-03', _t0());
SELECT _t_master();
SELECT _t_validar('M02', jsonb_build_array(_t_map('1', 'WP08')));
SELECT _t_contar('11111111-0000-0000-0000-000000000101', _t0() - interval '3 days', 'WP01', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":100}]');
SELECT _t_contar('11111111-0000-0000-0000-000000000102', _t0() - interval '3 days', 'WP08', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":100}]');
CREATE TEMP TABLE ex AS SELECT _t_plano('M01', _t0() - interval '2 days', _t0() - interval '1 day') AS e1,
                               _t_plano('M02', _t0() - interval '2 days', _t0() - interval '1 day') AS e2;
SELECT _t_lote('b0000000-0000-0000-0000-000000000101', (SELECT e1 FROM ex), 'M01', _t0() - interval '1 day' + interval '1 minute',
               ARRAY['PX|' || (_t0() - interval '36 hours')::text || '|1:400']);
SELECT _t_lote('b0000000-0000-0000-0000-000000000102', (SELECT e2 FROM ex), 'M02', _t0() - interval '1 day' + interval '1 minute',
               ARRAY['PX|' || (_t0() - interval '36 hours')::text || '|1:600']);
SELECT _t_drenar();
SELECT _t_eqt('M1.m01_px_wp01', _t_fato('M01', 'PX', '1'), 'WP01');
SELECT _t_eqt('M1.m02_px_wp08', _t_fato('M02', 'PX', '1'), 'WP08');
SELECT _t_eq('M1.runs_promovidos', (SELECT count(*) FROM tint_sync_runs WHERE promocao_status = 'promovido'), 2);
-- reenvio da M02: rescan da mesma janela, PX editada para 700
UPDATE ex SET e2 = _t_plano('M02', _t0() - interval '2 days', _t0() - interval '1 day', 'rescan');
SELECT _t_lote('b0000000-0000-0000-0000-000000000103', (SELECT e2 FROM ex), 'M02', _t0() - interval '1 day' + interval '5 minutes',
               ARRAY['PX|' || (_t0() - interval '36 hours')::text || '|1:700']);
SELECT _t_drenar();
SELECT _t_eq('M1.reenvio_m02_700', (SELECT qtd_ml FROM tint_consumo_corante WHERE store_code = 'M02' AND preparacao_id = 'PX'), 700);
SELECT _t_eq('M1.reenvio_m01_intacta_400', (SELECT qtd_ml FROM tint_consumo_corante WHERE store_code = 'M01' AND preparacao_id = 'PX'), 400);
SELECT _t_eq('M1.duas_linhas_px', (SELECT count(*) FROM tint_consumo_corante WHERE preparacao_id = 'PX'), 2);
-- saldos por WP: lacrado 1620 + canisters 1000 + 1000 − dose da origem certa
SELECT _t_eq('M1.wp01_dosado_400', _t_en('WP01', _t0(), 'dosado_ml'), 400);
SELECT _t_eq('M1.wp08_dosado_700', _t_en('WP08', _t0(), 'dosado_ml'), 700);
SELECT _t_eq('M1.wp01_total_3220', _t_en('WP01', _t0(), 'total_ml'), 3220);
SELECT _t_eq('M1.wp08_total_2920', _t_en('WP08', _t0(), 'total_ml'), 2920);
SELECT _t_eq('M1.wp08_canister_m02_300', _t_can('WP08', _t0(), 'M02', 'canister_ml')::numeric, 300);
SELECT _t_eq('M1.wp01_canister_m02_1000', _t_can('WP01', _t0(), 'M02', 'canister_ml')::numeric, 1000);
SQL
}

# M2 — as duas máquinas dosam o MESMO WP no mesmo dia: 400 (M01, id '1') + 600 (M02, id '5') = 1 L no dia.
cen_M2() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
SELECT _t_ext('M02', '2026-09-01 00:00-03', _t0());
SELECT _t_master();
SELECT _t_validar('M02', jsonb_build_array(_t_map('5', 'WP01')));
SELECT _t_contar('11111111-0000-0000-0000-000000000201', _t0() - interval '3 days', 'WP01', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":100}]');
CREATE TEMP TABLE ex AS SELECT _t_plano('M01', _t0() - interval '2 days', _t0() - interval '1 day') AS e1,
                               _t_plano('M02', _t0() - interval '2 days', _t0() - interval '1 day') AS e2;
SELECT _t_lote('b0000000-0000-0000-0000-000000000201', (SELECT e1 FROM ex), 'M01', _t0() - interval '1 day' + interval '1 minute',
               ARRAY['PA|' || (_t0() - interval '36 hours')::text || '|1:400']);
SELECT _t_lote('b0000000-0000-0000-0000-000000000202', (SELECT e2 FROM ex), 'M02', _t0() - interval '1 day' + interval '1 minute',
               ARRAY['PB|' || (_t0() - interval '36 hours')::text || '|5:600']);
SELECT _t_drenar();
SELECT _t_eqt('M2.m02_id5_wp01', _t_fato('M02', 'PB', '5'), 'WP01');
SELECT _t_eq('M2.diario_1000', _t_diario('OBEN', 'WP01', date '2026-11-18'), 1000);
SELECT _t_eq('M2.serie_politica_1000',
  (SELECT s.ml FROM tint_politica_wp_serie_em('OBEN', _t0(), _t_wp('WP01')) s WHERE s.dia = date '2026-11-18'), 1000);
SELECT _t_eqt('M2.serie_por_origem',
  (SELECT s.por_origem::text FROM tint_politica_wp_serie_em('OBEN', _t0(), _t_wp('WP01')) s WHERE s.dia = date '2026-11-18'),
  '{"oben|M01": 400, "oben|M02": 600}');
SELECT _t_eq('M2.estimador_dosado_1000', _t_en('WP01', _t0(), 'dosado_ml'), 1000);
-- o giro (aba) soma as duas máquinas e não cai mais em 'mais_de_uma_loja'
SELECT _t_staff();
SELECT _t_assert('M2.giro_sem_mais_de_uma_loja',
  (SELECT bool_and(g.motivo IS DISTINCT FROM 'mais_de_uma_loja') AND count(*) = 2 FROM tint_corante_giro_em(_t0()) g),
  (SELECT string_agg(g.wp_codigo || ':' || COALESCE(g.motivo, '-'), ' ') FROM tint_corante_giro_em(_t0()) g));
SQL
}

# M3 — lacrado e sobra contados UMA vez por depósito; canister por máquina; a contagem exige a leitura das duas.
cen_M3() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
SELECT _t_ext('M02', '2026-09-01 00:00-03', _t0());
SELECT _t_eqt('M3.falta_canister_m02_TC003',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-000000000301', _t0() - interval '1 day', 'WP08', 2, 1, 1, '[{"s":"M01","h":50}]')$q$), 'TC003');
SELECT _t_contar('11111111-0000-0000-0000-000000000302', _t0() - interval '1 day', 'WP08', 2, 1, 1, '[{"s":"M01","h":50},{"s":"M02","h":120}]');
SELECT _t_eq('M3.lacrado_4860', _t_en('WP08', _t0(), 'lacrado_ml'), 4860);
SELECT _t_eq('M3.sobra_810', _t_en('WP08', _t0(), 'sobra_ml'), 810);
SELECT _t_eq('M3.canister_1700', _t_en('WP08', _t0(), 'canister_ml'), 1700);
SELECT _t_eq('M3.total_7370', _t_en('WP08', _t0(), 'total_ml'), 7370);
SELECT _t_eq('M3.indisponivel_300', _t_en('WP08', _t0(), 'indisponivel_ml'), 300);
SQL
}

# M4 — mudar a empresa isola: COLACOR (conta colacor, M01 própria, mesmo preparacao_id) não vaza na OBEN e vice-versa.
cen_M4() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
INSERT INTO tint_estoque_deposito (empresa, account, warehouse_code) VALUES ('COLACOR', 'colacor', 'CC');
INSERT INTO tint_estoque_origem (empresa, account, store_code, ativa_desde) VALUES ('COLACOR', 'colacor', 'M01', '2026-08-01 00:00-03');
SELECT _t_ext('M01', '2026-08-01 00:00-03', _t0() - interval '5 days', 'colacor');
SELECT _t_dose('M01', 'WP01', _t_dia(2), 400, 'oben', 'PX');
SELECT _t_dose('M01', 'WP01c', _t_dia(7), 777, 'colacor', 'PX');
SELECT _t_eq('M4.oben_dia_400', _t_diario('OBEN', 'WP01', date '2026-11-18'), 400);
SELECT _t_eq('M4.colacor_dia_777', _t_diario('COLACOR', 'WP01c', date '2026-11-13'), 777);
SELECT _t_assert('M4.oben_sem_wp_colacor',
  NOT EXISTS (SELECT 1 FROM tint_corante_consumo_diario_em('OBEN', _t0()) d WHERE d.tint_corante_id = _t_wp('WP01c')));
SELECT _t_assert('M4.colacor_sem_wp_oben',
  NOT EXISTS (SELECT 1 FROM tint_corante_consumo_diario_em('COLACOR', _t0()) d WHERE d.tint_corante_id <> _t_wp('WP01c'))
  AND EXISTS (SELECT 1 FROM tint_corante_consumo_diario_em('COLACOR', _t0())));
SELECT _t_eqt('M4.cobertura_oben_19', (SELECT ultimo_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-11-19');
SELECT _t_eqt('M4.cobertura_colacor_14', (SELECT ultimo_dia_coberto::text FROM tint_corante_cobertura_deposito_em('COLACOR', _t0())), '2026-11-14');
SELECT _t_eqt('M4.estimador_oben_sem_colacor',
  (SELECT string_agg(e.wp_codigo, ',' ORDER BY e.wp_codigo) FROM tint_estoque_wp_estimado_em_interno('OBEN', _t0()) e), 'WP01,WP08');
SELECT _t_staff();
SELECT _t_eqt('M4.giro_colacor_so_wp01c',
  (SELECT string_agg(g.tint_corante_id::text, ',') FROM tint_corante_giro_em('COLACOR', _t0()) g), 'c0000000-0000-0000-0000-000000000001');
SQL
}

# M5 — M02 com feed interrompido há 6 dias, M01 saudável: cobertura parcial (fora da série da política, não zero) e o
#      trecho da M02 projetado com a taxa DELA (90 ml/d), não com a do depósito.
cen_M5() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
SELECT _t_ext('M02', '2026-09-01 00:00-03', _t0() - interval '6 days');
SELECT _t_doses('M01', 'WP01', 90, 1, 50);
SELECT _t_doses('M02', 'WP01', 80, 7, 90);
SELECT _t_contar('11111111-0000-0000-0000-000000000501', _t0() - interval '10 days', 'WP01', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":100}]');
SELECT _t_eqt('M5.estado_projetada', _t_e('WP01', _t0(), 'estado'), 'projetada');
SELECT _t_eq('M5.projetado_540', _t_en('WP01', _t0(), 'projetado_ml'), 540);
SELECT _t_eq('M5.taxa_m02_90', _t_can('WP01', _t0(), 'M02', 'taxa_ml_dia')::numeric, 90);
SELECT _t_eq('M5.dias_projetados_m01_0', _t_can('WP01', _t0(), 'M01', 'dias_projetados')::numeric, 0);
SELECT _t_eq('M5.dosado_860', _t_en('WP01', _t0(), 'dosado_ml'), 860);
SELECT _t_eq('M5.total_2220', _t_en('WP01', _t0(), 'total_ml'), 2220);
SELECT _t_assert('M5.serie_sem_dia_parcial',
  NOT EXISTS (SELECT 1 FROM tint_politica_wp_serie_em('OBEN', _t0(), _t_wp('WP01')) s WHERE s.dia = date '2026-11-17'));
SELECT _t_eq('M5.serie_dia_completo_140',
  (SELECT s.ml FROM tint_politica_wp_serie_em('OBEN', _t0(), _t_wp('WP01')) s WHERE s.dia = date '2026-11-12'), 140);
SELECT _t_eqt('M5.deposito_ate_m02', (SELECT coberto_ate::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())),
  (_t0() - interval '6 days')::text);
SELECT _t_eqt('M5.deposito_ultimo_dia_13', (SELECT ultimo_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-11-13');
SELECT _t_eqt('M5.m01_saudavel', (SELECT ilha_ate::text FROM tint_consumo_cobertura_em(_t0()) WHERE store_code = 'M01'), _t0()::text);
SQL
}

# M6 — M02 desativada FORMALMENTE (descartado) 3 dias antes de T0: sem exigência futura (sem projeção, contagem sem a
#      leitura dela, dias completos só com a M01), doses anteriores preservadas, o líquido do canister sai do total
#      e o WP fica desconhecido até recontar.
cen_M6() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
SELECT _t_ext('M02', '2026-09-01 00:00-03', _t0() - interval '3 days');
SELECT _t_contar('11111111-0000-0000-0000-000000000601', _t0() - interval '5 days', 'WP01', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":50}]');
SELECT _t_dose('M01', 'WP08', _t_dia(60), 10);   -- 1ª dosagem da M01 (a cobertura da Fase 1 começa nela)
SELECT _t_dose('M02', 'WP01', _t_dia(4), 100);
SELECT _t_dose('M01', 'WP01', _t_dia(1), 50);
UPDATE tint_estoque_origem SET desativada_em = _t0() - interval '3 days', destino_canister = 'descartado'
 WHERE store_code = 'M02';
-- dose espúria da M02 DEPOIS da desativação: fora de tudo
SELECT _t_dose('M02', 'WP01', _t_dia(1), 999);
-- descarte DEPOIS da contagem deixa o WP desconhecido até recontar (corretiva 20261205180000, 3º Codex)
SELECT _t_eqt('M6.estado_desconhecido', _t_e('WP01', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('M6.motivo_canister_descartado', _t_e('WP01', _t0(), 'motivos')::jsonb ? 'canister_descartado',
  _t_e('WP01', _t0(), 'motivos'));
SELECT _t_eq('M6.descartado_400', _t_can('WP01', _t0(), 'M02', 'descartado_ml')::numeric, 400);
SELECT _t_eq('M6.total_2570', _t_en('WP01', _t0(), 'total_ml'), 2570);
SELECT _t_eq('M6.canister_950', _t_en('WP01', _t0(), 'canister_ml'), 950);
SELECT _t_eq('M6.indisponivel_150', _t_en('WP01', _t0(), 'indisponivel_ml'), 150);
SELECT _t_eq('M6.projetado_0', _t_en('WP01', _t0(), 'projetado_ml'), 0);
SELECT _t_eq('M6.dosado_150', _t_en('WP01', _t0(), 'dosado_ml'), 150);
SELECT _t_eq('M6.dose_preservada_diario_100', _t_diario('OBEN', 'WP01', date '2026-11-16'), 100);
SELECT _t_eq('M6.espuria_fora_diario_50', _t_diario('OBEN', 'WP01', date '2026-11-19'), 50);
SELECT _t_eq('M6.serie_dia_so_m01_50',
  (SELECT s.ml FROM tint_politica_wp_serie_em('OBEN', _t0(), _t_wp('WP01')) s WHERE s.dia = date '2026-11-19'), 50);
SELECT _t_eqt('M6.deposito_ultimo_dia_19', (SELECT ultimo_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-11-19');
SELECT _t_eqt('M6.contagem_sem_m02_aceita',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-000000000602', _t0() - interval '1 hour', 'WP08', 1, 0, 0, '[{"s":"M01","h":10}]')$q$), 'OK');
SQL
}

# M6T — o mesmo, com destino 'transferido': o líquido vai para a sobra e o total não muda.
cen_M6T() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
SELECT _t_ext('M02', '2026-09-01 00:00-03', _t0() - interval '3 days');
SELECT _t_contar('11111111-0000-0000-0000-000000000611', _t0() - interval '5 days', 'WP01', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":50}]');
SELECT _t_dose('M02', 'WP01', _t_dia(4), 100);
SELECT _t_dose('M01', 'WP01', _t_dia(1), 50);
UPDATE tint_estoque_origem SET desativada_em = _t0() - interval '3 days', destino_canister = 'transferido'
 WHERE store_code = 'M02';
SELECT _t_eq('M6T.total_2970', _t_en('WP01', _t0(), 'total_ml'), 2970);
SELECT _t_eq('M6T.sobra_400', _t_en('WP01', _t0(), 'sobra_ml'), 400);
SELECT _t_eq('M6T.transferido_400', _t_can('WP01', _t0(), 'M02', 'transferido_ml')::numeric, 400);
SQL
}

# M7 — mapa por origem: PU conhecido ≠ id desconhecido; a M02 não herda a ponte da conta; a M01 herda (corante novo no
#      catálogo); validar recompõe só os NULL, é auditado, idempotente; troca recusada; gate de master.
cen_M7() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
SELECT _t_ext('M02', '2026-09-01 00:00-03', _t0());
CREATE TEMP TABLE ex AS SELECT _t_plano('M02', _t0() - interval '2 days', _t0() - interval '1 day') AS e;
SELECT _t_lote('b0000000-0000-0000-0000-000000000701', (SELECT e FROM ex), 'M02', _t0() - interval '1 day' + interval '1 minute',
               ARRAY['PQ|' || (_t0() - interval '36 hours')::text || '|20:10,99:20,1:30']);
SELECT _t_drenar();
SELECT _t_eqt('M7.m02_nao_herda_ponte', _t_fato('M02', 'PQ', '1'), 'NULL');
SELECT _t_eqt('M7.m02_pu_sem_mapa_null', _t_fato('M02', 'PQ', '20'), 'NULL');
SELECT _t_eq('M7.itens_sem_ponte_3', (SELECT (r -> 'resultado' ->> 'itens_sem_ponte')::numeric FROM _t_ticks WHERE r -> 'resultado' ? 'itens_sem_ponte' ORDER BY n LIMIT 1), 3);
-- gate: staff e sessão sem JWT de outro papel recusados
SELECT _t_staff();
SELECT _t_eqt('M7.staff_42501', _t_sqlstate($q$SELECT _t_validar('M02', jsonb_build_array(_t_map('1', 'WP08')))$q$), '42501');
-- master valida PU e o id 1 → recompõe 2 fatos NULL; o 99 segue desconhecido
SELECT _t_master();
CREATE TEMP TABLE v AS SELECT _t_validar('M02', jsonb_build_array(_t_map('20', 'PU20'), _t_map('1', 'WP08'))) AS r;
SELECT _t_eq('M7.recompostos_2', (SELECT (r ->> 'fatos_recompostos')::numeric FROM v), 2);
SELECT _t_eqt('M7.pu_conhecido_fora_do_escopo', _t_fato('M02', 'PQ', '20'), 'PU20');
SELECT _t_eqt('M7.id1_wp08', _t_fato('M02', 'PQ', '1'), 'WP08');
SELECT _t_eqt('M7.id99_desconhecido', _t_fato('M02', 'PQ', '99'), 'NULL');
SELECT _t_eqt('M7.recibo_auditado',
  (SELECT via || ':' || novos || ':' || fatos_recompostos || ':' || (executado_por IS NOT NULL)::text
     FROM tint_corante_origem_recomposicao WHERE id = (SELECT (r ->> 'recomposicao_id')::bigint FROM v)), 'rpc_master:2:2:true');
-- idempotente
SELECT _t_eqt('M7.revalidar_idempotente',
  (SELECT r ->> 'novos' || ':' || (r ->> 'ja_validados') || ':' || (r ->> 'fatos_recompostos')
     FROM (SELECT _t_validar('M02', jsonb_build_array(_t_map('20', 'PU20'), _t_map('1', 'WP08'))) AS r) x), '0:2:0');
SELECT _t_eqt('M7.troca_TM002', _t_sqlstate($q$SELECT _t_validar('M02', jsonb_build_array(_t_map('1', 'WP01')))$q$), 'TM002');
SELECT _t_eqt('M7.outra_conta_TM003', _t_sqlstate($q$SELECT _t_validar('M02', jsonb_build_array(_t_map('99', 'WP01c')))$q$), 'TM003');
SELECT _t_eqt('M7.repetido_TM001',
  _t_sqlstate($q$SELECT _t_validar('M02', jsonb_build_array(_t_map('99', 'WP08'), _t_map('99', 'WP08')))$q$), 'TM001');
SELECT _t_eqt('M7.troca_nao_gravou', _t_fato('M02', 'PQ', '99'), 'NULL');
-- a M01 (dona do catálogo) herda a ponte para um corante NOVO no catálogo, sem linha no mapa
INSERT INTO tint_corantes (id, account, id_corante_sayersystem, descricao, volume_total_ml)
VALUES ('a0000000-0000-0000-0000-000000000030', 'oben', '30', 'NOVO30', 900);
UPDATE ex SET e = _t_plano('M01', _t0() - interval '2 days', _t0() - interval '1 day');
SELECT _t_lote('b0000000-0000-0000-0000-000000000702', (SELECT e FROM ex), 'M01', _t0() - interval '1 day' + interval '1 minute',
               ARRAY['PS|' || (_t0() - interval '36 hours')::text || '|30:5,1:6']);
SELECT _t_drenar();
SELECT _t_eqt('M7.m01_herda_corante_novo', _t_fato('M01', 'PS', '30'), 'a0000000-0000-0000-0000-000000000030');
SELECT _t_eqt('M7.m01_mapa_wp01', _t_fato('M01', 'PS', '1'), 'WP01');
SQL
  # sessão de outro papel sem JWT (como o PostgREST, cujo session_user não é o postgres): recusada
  PA -d "$1" -q <<'SQL'
SELECT _t_jwt(NULL);
SET SESSION AUTHORIZATION authenticated;
CREATE TEMP TABLE r AS SELECT _t_sqlstate($q$SELECT tint_corante_origem_validar('oben', 'M02', jsonb_build_array(jsonb_build_object('id_corante_origem', '99', 'tint_corante_id', 'a0000000-0000-0000-0000-000000000008')))$q$) AS s;
RESET SESSION AUTHORIZATION;
SELECT _t_eqt('M7.sem_jwt_nao_postgres_42501', (SELECT s FROM r), '42501');
SQL
}

# M7C — corrida: a promoção de um lote da M02 (com o id 99 ainda sem mapa) segura a transação; a validação do 99 fica
#       BLOQUEADA na trava e, depois do commit, recompõe também o fato que aquele lote gravou.
cen_M7C() {
  local db=$1 pa pb obs
  PA -d "$db" -q <<'SQL' >/dev/null
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
SELECT _t_ext('M02', '2026-09-01 00:00-03', _t0());
SELECT _t_lote('b0000000-0000-0000-0000-000000000711', _t_plano('M02', _t0() - interval '2 days', _t0() - interval '1 day'), 'M02',
               _t0() - interval '1 day' + interval '1 minute', ARRAY['PC|' || (_t0() - interval '36 hours')::text || '|99:40']);
SQL
  PA -d "$db" -tA -c "BEGIN" -c "SELECT tint_promote_preparacoes('b0000000-0000-0000-0000-000000000711')" -c "SELECT pg_sleep(3)" -c "COMMIT" > "$TMP/$db.a" 2>&1 &
  pa=$!
  esperar_sql "$db" "SELECT count(*) FROM pg_stat_activity WHERE query = 'SELECT pg_sleep(3)' AND state = 'active'" >/dev/null
  PA -d "$db" -tA -c "SELECT _t_master()" -c "SELECT _t_validar('M02', jsonb_build_array(_t_map('99', 'WP08')))" > "$TMP/$db.b" 2>&1 &
  pb=$!
  obs="$(esperar_sql "$db" "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted")"
  wait "$pa"; wait "$pb"
  PA -d "$db" -q -v obs="$obs" <<'SQL'
SELECT _t_assert('M7C.validacao_bloqueada_na_trava', :'obs' = '1', 'observado=' || :'obs');
SELECT _t_eqt('M7C.fato_do_lote_recomposto', _t_fato('M02', 'PC', '99'), 'WP08');
SQL
}

# M8 — PARIDADE com uma origem só (M01): estimador, diário e giro novos = as cópias das funções vivas, nos dois sentidos.
cen_M8() { PA -d "$1" -q <<'SQL'
SELECT _t_canister('M01');
-- cobertura com lacuna interna (projeção) e doses diárias
SELECT _t_ext('M01', '2026-08-01 00:00-03', _t0() - interval '12 days');
SELECT _t_ext('M01', _t0() - interval '9 days', _t0());
SELECT _t_doses('M01', 'WP01', 100, 1, 40);
SELECT _t_doses('M01', 'WP08', 100, 3, 25);
SELECT _t_contar('11111111-0000-0000-0000-000000000801', _t0() - interval '15 days', 'WP01', 2, 1, 2, '[{"s":"M01","h":100}]');
SELECT _t_contar('11111111-0000-0000-0000-000000000802', _t0() - interval '15 days', 'WP08', 1, 0, 0, '[{"s":"M01","h":30}]');
SELECT _t_staff();
CREATE TEMP TABLE inst AS SELECT x AS t FROM unnest(ARRAY[_t0() - interval '14 days', _t0() - interval '10 days', _t0()]) x;
CREATE TEMP TABLE nv AS SELECT i.t, e.tint_corante_id, e.wp_codigo, e.estado, e.motivos, e.contagem_id, e.contado_em, e.contado_ml,
       e.entradas_ml, e.dosado_ml, e.projetado_ml, e.total_ml, e.lacrado_ml, e.sobra_ml, e.canister_ml, e.indisponivel_ml,
       e.total_util_ml, e.tolerancia_ml, e.a_caminho_ml, e.vencido_ml,
       e.canisters AS can
  FROM inst i CROSS JOIN LATERAL tint_estoque_wp_estimado_em_interno('OBEN', i.t) e;
CREATE TEMP TABLE od AS SELECT i.t, e.tint_corante_id, e.wp_codigo, e.estado, e.motivos, e.contagem_id, e.contado_em, e.contado_ml,
       e.entradas_ml, e.dosado_ml, e.projetado_ml, e.total_ml, e.lacrado_ml, e.sobra_ml, e.canister_ml, e.indisponivel_ml,
       e.total_util_ml, e.tolerancia_ml, e.a_caminho_ml, e.vencido_ml, e.canisters AS can
  FROM inst i CROSS JOIN LATERAL _old_estimado('OBEN', i.t) e;
SELECT _t_assert('M8.estimador_paridade',
  (SELECT count(*) FROM (SELECT * FROM nv EXCEPT ALL SELECT * FROM od) a) = 0
  AND (SELECT count(*) FROM (SELECT * FROM od EXCEPT ALL SELECT * FROM nv) b) = 0 AND (SELECT count(*) FROM nv) = 6,
  'nv=' || (SELECT count(*) FROM nv) || ' od=' || (SELECT count(*) FROM od));
SELECT _t_assert('M8.estimador_projeta', (SELECT bool_or(projetado_ml > 0) FROM nv), 'a fixture tem de exercitar a projeção');
SELECT _t_assert('M8.diario_paridade',
  (SELECT count(*) FROM (SELECT * FROM tint_corante_consumo_diario_em(_t0()) EXCEPT ALL SELECT * FROM _old_diario(_t0())) a) = 0
  AND (SELECT count(*) FROM (SELECT * FROM _old_diario(_t0()) EXCEPT ALL SELECT * FROM tint_corante_consumo_diario_em(_t0())) b) = 0
  AND (SELECT count(*) FROM _old_diario(_t0())) > 0, 'linhas=' || (SELECT count(*) FROM _old_diario(_t0())));
SELECT _t_assert('M8.giro_paridade',
  (SELECT count(*) FROM (SELECT * FROM tint_corante_giro_em(_t0()) EXCEPT ALL SELECT * FROM _old_giro(_t0())) a) = 0
  AND (SELECT count(*) FROM (SELECT * FROM _old_giro(_t0()) EXCEPT ALL SELECT * FROM tint_corante_giro_em(_t0())) b) = 0
  AND (SELECT count(*) FROM _old_giro(_t0())) = 2, 'linhas=' || (SELECT count(*) FROM _old_giro(_t0())));
SELECT _t_assert('M8.giro_view_paridade',
  (SELECT count(*) FROM (SELECT * FROM v_corante_giro EXCEPT ALL SELECT * FROM _old_giro(now())) a) = 0
  AND (SELECT count(*) FROM (SELECT * FROM _old_giro(now()) EXCEPT ALL SELECT * FROM v_corante_giro) b) = 0);
-- o cliente segue sem linhas no giro
SELECT _t_jwt('00000000-0000-0000-0000-0000000000c1');
SELECT _t_eq('M8.cliente_0_linhas', (SELECT count(*) FROM tint_corante_giro_em(_t0())), 0);
SQL
}

# M9 — origem nova SEM histórico (10 dias, < 30 cobertos) projeta com a taxa da outra e marca 'projetada', mesmo com a
#      lacuna menor que 4 dias.
cen_M9() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02(_t0() - interval '10 days');
SELECT _t_ext('M02', _t0() - interval '10 days', _t0() - interval '2 days');
SELECT _t_doses('M01', 'WP01', 90, 1, 50);
SELECT _t_doses('M02', 'WP01', 9, 3, 30);
SELECT _t_contar('11111111-0000-0000-0000-000000000901', _t0() - interval '9 days', 'WP01', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":100}]');
SELECT _t_eq('M9.taxa_emprestada_50', _t_can('WP01', _t0(), 'M02', 'taxa_ml_dia')::numeric, 50);
SELECT _t_eq('M9.projetado_100', _t_en('WP01', _t0(), 'projetado_ml'), 100);
SELECT _t_eqt('M9.estado_projetada', _t_e('WP01', _t0(), 'estado'), 'projetada');
SELECT _t_assert('M9.motivo_taxa_de_outra_origem', _t_e('WP01', _t0(), 'motivos')::jsonb ? 'taxa_de_outra_origem',
  _t_e('WP01', _t0(), 'motivos'));
SELECT _t_eqt('M9.antes_da_contagem_sem_contagem', _t_e('WP01', _t0() - interval '11 days', 'estado'), 'sem_contagem');
SQL
}

# M10 — plano → lote → promovido para a M02 em preparations_only, pelo plano REAL do servidor.
cen_M10() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 00:00-03');
CREATE TEMP TABLE pl AS SELECT tint_consumo_plano_extracao('oben', 'M02', _t0()) AS r;
CREATE TEMP TABLE j AS SELECT (r -> 'janelas' -> 0 ->> 'extracao_id')::uuid AS e, (r -> 'janelas' -> 0 ->> 'desde')::timestamptz AS d FROM pl;
SELECT _t_assert('M10.plano_emitiu_janela', (SELECT e IS NOT NULL FROM j), (SELECT r::text FROM pl));
SELECT _t_master();
SELECT _t_validar('M02', jsonb_build_array(_t_map('1', 'WP08')));
SELECT _t_lote('b0000000-0000-0000-0000-000000001001', (SELECT e FROM j), 'M02',
               (SELECT janela_ate FROM tint_consumo_planos WHERE extracao_id = (SELECT e FROM j)) + interval '1 minute',
               ARRAY['PM|' || ((SELECT d FROM j) + interval '1 hour')::text || '|1:55']);
SELECT _t_drenar();
SELECT _t_eqt('M10.run_promovido', (SELECT promocao_status FROM tint_sync_runs WHERE id = 'b0000000-0000-0000-0000-000000001001'), 'promovido');
SELECT _t_eqt('M10.fato_wp08', _t_fato('M02', 'PM', '1'), 'WP08');
SELECT _t_assert('M10.extracao_completa',
  EXISTS (SELECT 1 FROM tint_consumo_extracoes WHERE extracao_id = (SELECT e FROM j) AND completa_em IS NOT NULL));
SELECT _t_eqt('M10.modo_preparations_only', (SELECT integration_mode::text FROM tint_integration_settings WHERE store_code = 'M02'), 'preparations_only');
SQL
}

# M11 — go-live REALISTA: M02 ativada às 14h de 10/11, 1ª dose só em 14/11, extração da carga desde o piso até ontem.
#      O giro do depósito NÃO recomeça na 1ª dose da M02 (a ilha segue desde a 1ª dose do depósito), o dia da ativação
#      entra no diário só com a M01, e a taxa da M02 conta só o tempo ATIVO (8,4 d < 30): emprestada, 'projetada'.
cen_M11() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-11-10 14:00-03');
SELECT _t_ext('M02', '2026-08-01 00:00-03', _t0() - interval '1 day');
SELECT _t_doses('M01', 'WP01', 90, 1, 50);
SELECT _t_doses('M02', 'WP01', 6, 2, 90);
SELECT _t_contar('11111111-0000-0000-0000-000000001101', _t0() - interval '8 days', 'WP01', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":100}]');
SELECT _t_eqt('M11.deposito_desde_0822', (SELECT primeiro_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-08-22');
SELECT _t_eqt('M11.deposito_ate_1118', (SELECT ultimo_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-11-18');
SELECT _t_eq('M11.diario_ativacao_50', _t_diario('OBEN', 'WP01', date '2026-11-10'), 50);
SELECT _t_eq('M11.taxa_m02_emprestada_50', _t_can('WP01', _t0(), 'M02', 'taxa_ml_dia')::numeric, 50);
SELECT _t_eq('M11.projetado_50', _t_en('WP01', _t0(), 'projetado_ml'), 50);
SELECT _t_eqt('M11.estado_projetada', _t_e('WP01', _t0(), 'estado'), 'projetada');
SELECT _t_assert('M11.motivo_taxa_de_outra_origem', _t_e('WP01', _t0(), 'motivos')::jsonb ? 'taxa_de_outra_origem',
  _t_e('WP01', _t0(), 'motivos'));
SQL
}

# M12 — ativação e desativação no MEIO do dia: M02 ativa às 14h de 01/09 com a extração começando às 14h, desativada às
#      15h de 15/11 com a extração até 15h30. Os dois dias parciais são cobertos (o trecho ATIVO da M02 está coberto):
#      a ilha do depósito segue contínua desde a 1ª dose da M01, e o dia da desativação soma as duas máquinas.
cen_M12() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-09-01 14:00-03');
SELECT _t_ext('M02', '2026-09-01 14:00-03', '2026-11-15 15:30-03');
SELECT _t_doses('M01', 'WP01', 100, 1, 50);
SELECT _t_dose('M02', 'WP01', '2026-09-02 12:00-03', 30);
SELECT _t_dose('M02', 'WP01', '2026-11-15 10:00-03', 70);
UPDATE tint_estoque_origem SET desativada_em = '2026-11-15 15:00-03', destino_canister = 'descartado' WHERE store_code = 'M02';
SELECT _t_eqt('M12.deposito_desde_0812', (SELECT primeiro_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-08-12');
SELECT _t_eqt('M12.deposito_ate_1119', (SELECT ultimo_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-11-19');
SELECT _t_eq('M12.diario_desativacao_120', _t_diario('OBEN', 'WP01', date '2026-11-15'), 120);
SELECT _t_eq('M12.diario_ativacao_50', _t_diario('OBEN', 'WP01', date '2026-09-01'), 50);
SQL
}

# M13 — M02 ativada SEM extração nenhuma (conector ainda não rodou): falha FECHADA — o depósito para no dia anterior à
#      ativação e a fronteira de agora é desconhecida (ausente ≠ zero).
cen_M13() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-11-10 14:00-03');
SELECT _t_doses('M01', 'WP01', 30, 1, 50);
SELECT _t_eqt('M13.deposito_ate_1109', (SELECT ultimo_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-11-09');
SELECT _t_eqt('M13.coberto_ate_null', (SELECT coberto_ate::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), NULL);
SQL
}

# M14 — dose da M02 ANTERIOR à ativação (teste de bancada): a trava do depósito usa o dia da ativação dela, não a dose
#      solta — a ilha do depósito começa na 1ª dose da M01 (21/10), não em 01/10.
cen_M14() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-11-10 14:00-03');
SELECT _t_ext('M02', '2026-08-01 00:00-03', _t0());
SELECT _t_doses('M01', 'WP01', 30, 1, 50);
SELECT _t_dose('M02', 'WP01', '2026-10-01 12:00-03', 5);
SELECT _t_eqt('M14.deposito_desde_1021', (SELECT primeiro_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), '2026-10-21');
SQL
}

# M15 — depósito com extração e SEM dose nenhuma: nada coberto (ausente ≠ zero), como a cobertura de uma origem só.
cen_M15() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_eqt('M15.sem_dose_desde_null', (SELECT primeiro_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), NULL);
SELECT _t_eqt('M15.sem_dose_ate_null', (SELECT ultimo_dia_coberto::text FROM tint_corante_cobertura_deposito_em('OBEN', _t0())), NULL);
SQL
}

# M16 — a taxa da origem para na DESATIVAÇÃO: M02 ativa desde 01/08 e desativada em 10/11, com extração (indevida) até
#      T0. Nos 90 dias, 80 ativos e cobertos com 60 ml/d → 60, não 4800/90 = 53,3.
cen_M16() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_m02('2026-08-01 00:00-03');
SELECT _t_ext('M02', '2026-08-01 00:00-03', _t0());
SELECT _t_doses('M02', 'WP01', 90, 11, 60);
SELECT _t_contar('11111111-0000-0000-0000-000000001601', _t0() - interval '15 days', 'WP01', 2, 0, 0, '[{"s":"M01","h":100},{"s":"M02","h":100}]');
UPDATE tint_estoque_origem SET desativada_em = '2026-11-10 00:00-03', destino_canister = 'transferido' WHERE store_code = 'M02';
SELECT _t_eq('M16.taxa_m02_so_ativa_60', _t_can('WP01', _t0(), 'M02', 'taxa_ml_dia')::numeric, 60);
SQL
}

CENARIOS="M1 M2 M3 M4 M5 M6 M6T M7 M7C M8 M9 M10 M11 M12 M13 M14 M15 M16"
NESP=111   # nº EXATO de asserts: assert que some (cenário que parou no meio) é falha, não verde

# suite <A1> [A2] [A3] → imprime RES|nome|ok|detalhe de todos os asserts (A2 e A3 reais por padrão)
suite() {
  local mig=$1 mig2=${2:-$MIG2} mig3=${3:-$MIG3} c db
  PA -q -d postgres -c "DROP DATABASE IF EXISTS tplm" -c "CREATE DATABASE tplm TEMPLATE tpl STRATEGY FILE_COPY" >/dev/null
  if ! PA -d tplm -q --single-transaction -f "$mig" >/dev/null 2>"$TMP/apply.err"; then
    echo "RES|APPLY|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
    return 0
  fi
  if ! PA -d tplm -q --single-transaction -f "$mig2" >/dev/null 2>"$TMP/apply2.err"; then
    echo "RES|APPLY2|f|$(head -c 300 "$TMP/apply2.err" | tr '\n' ' ')"
    return 0
  fi
  if ! PA -d tplm -q --single-transaction -f "$mig3" >/dev/null 2>"$TMP/apply3.err"; then
    echo "RES|APPLY3|f|$(head -c 300 "$TMP/apply3.err" | tr '\n' ' ')"
    return 0
  fi
  for c in $CENARIOS; do
    # shellcheck disable=SC2018,SC2019  # nome de cenário é ASCII fixo — sem acento a preservar
    db="$(echo "s_$c" | tr 'A-Z' 'a-z')"
    PA -q -d postgres -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db TEMPLATE tplm STRATEGY FILE_COPY" >/dev/null
    "cen_$c" "$db" >/dev/null 2>"$TMP/$db.err" || echo "RES|$c.EXEC|f|$(head -c 300 "$TMP/$db.err" | tr '\n' ' ')"
    PA -d "$db" -tA -c "SELECT 'RES|' || nome || '|' || CASE WHEN ok THEN 't' ELSE 'f' END || '|' || COALESCE(detalhe, '') FROM _t_res ORDER BY ord" 2>/dev/null || true
  done
}

falhas_de() { grep '^RES|' | awk -F'|' '$3 != "t" {print $2}' | sort | tr '\n' ' ' | sed 's/ $//'; }

# ═════════════════════════════ CONTROLE (migration real) ════════════════════════════
echo "════ CONTROLE — migration real ════"
CTRL="$(suite "$MIG")"
NTOT="$(printf '%s\n' "$CTRL" | grep -c '^RES|' || true)"
FCTRL="$(printf '%s\n' "$CTRL" | falhas_de)"
NFCTRL="$(printf '%s\n' "$CTRL" | grep '^RES|' | awk -F'|' '$3 != "t"' | wc -l | tr -d ' ')"
printf '%s\n' "$CTRL" | grep '^RES|' | awk -F'|' '$3 != "t" {print "  ✗ " $2 " — " $4}'
echo "PASS=$((NTOT - NFCTRL))  FAIL=$NFCTRL"
if [ -n "$FCTRL" ] || [ "$NTOT" -ne "$NESP" ]; then
  echo "✗ CONTROLE NÃO-VERDE (falhas: [${FCTRL}] · asserts: $NTOT de $NESP) — abortando ANTES das falsificações"
  exit 1
fi
echo "  → controle verde: $NTOT asserts"
if [ "$MODO" = normal ]; then
  echo "✅ CONTROLE OK — $NTOT asserts · locale=$LOC (falsificação: --falsificar)"
  exit 0
fi

# ═════════════════════════════ FALSIFICAÇÕES (uma camada por vez) ═════════════════════════════
FALSOS=0
VERM=0
fals() {
  local nome=$1 esperado=$2 mig=$3 mig2=${4:-$MIG2} mig3=${5:-$MIG3} got
  if [ -n "${FALS_SO:-}" ] && ! [[ $nome =~ $FALS_SO ]]; then return 0; fi
  got="$(suite "$mig" "$mig2" "$mig3" | falhas_de)"
  if [ "$got" = "$esperado" ]; then
    echo "  ✓ $nome: vermelho EXATO [$got]"
    VERM=$((VERM + 1))
  else
    echo "  ✗ $nome: esperado [$esperado], veio [$got]"
    FALSOS=$((FALSOS + 1))
  fi
}
# Trocas exatas: cada âncora tem de existir o nº de vezes dito; senão a sabotagem aborta (no-op).
TROCA='import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src).read()
args = sys.argv[3:]
for i in range(0, len(args), 3):
    a, b, n = args[i], args[i + 1], int(args[i + 2])
    assert s.count(a) == n, ("ancora", s.count(a), n, a[:80])
    s = s.replace(a, b)
open(dst, "w").write(s)'
# trocan <saida> <âncora> <novo> <n> [<âncora> <novo> <n> ...]
# A régua de md5 da PÓS (corpo vivo = este) recusaria todo corpo sabotado: ela sai de TODA sabotagem (é guarda de
# aplicação, provada pelo próprio controle), para a sabotagem medir a lógica e não a régua.
trocan() {
  local out=$1; shift
  python3 -c "$TROCA" "$MIG" "$out" "$@" "    IF md5(r.prosrc) IS DISTINCT FROM r.este THEN" "    IF false THEN" 1
  if cmp -s "$MIG" "$out"; then echo "✗ sabotagem no-op"; exit 1; fi
  return 0
}
# trocan2: o mesmo sobre a A2 (a PÓS dela confere o md5 numa linha própria)
trocan2() {
  local out=$1; shift
  python3 -c "$TROCA" "$MIG2" "$out" "$@" "  IF md5(r.prosrc) IS DISTINCT FROM 'd16fc9b3a8e2816457b214c730a9a535' THEN" "  IF false THEN" 1
  if cmp -s "$MIG2" "$out"; then echo "✗ sabotagem no-op"; exit 1; fi
  return 0
}
# trocan3: o mesmo sobre a A3 (recria a cobertura do depósito e o estimador: as sabotagens desses corpos miram nela)
trocan3() {
  local out=$1; shift
  python3 -c "$TROCA" "$MIG3" "$out" "$@" "    IF md5(r.prosrc) IS DISTINCT FROM r.este THEN" "    IF false THEN" 1
  if cmp -s "$MIG3" "$out"; then echo "✗ sabotagem no-op"; exit 1; fi
  return 0
}

echo "════ FALSIFICAÇÕES ════"
# F1: a M02 herda a ponte da conta (qualquer agente com linha em settings, não só o dono do catálogo).
trocan "$TMP/f1.sql" "AND st.integration_mode = 'automatic_primary');" ");" 1
fals "F1 m02_herda_ponte" "M7.id1_wp08 M7.itens_sem_ponte_3 M7.m02_nao_herda_ponte M7.m02_pu_sem_mapa_null M7.recibo_auditado M7.recompostos_2" "$TMP/f1.sql"
# F2: nenhuma origem herda a ponte (a M01 perde o corante novo do catálogo dela).
trocan "$TMP/f2.sql" "v_herda := EXISTS (" "v_herda := false AND EXISTS (" 1
fals "F2 m01_sem_ponte" "M7.m01_herda_corante_novo" "$TMP/f2.sql"
# F3: a promoção ignora o mapa por origem e resolve pela ponte da conta, como antes (o id '1' é WP01 em toda máquina).
trocan "$TMP/f3.sql" "         COALESCE((SELECT mo.tint_corante_id FROM public.tint_corante_origem mo
                    WHERE mo.account = r.account AND mo.store_code = r.store_code
                      AND mo.id_corante_origem = i.id_corante),
                  CASE WHEN v_herda THEN (SELECT tc.id FROM public.tint_corantes tc
                                           WHERE tc.account = r.account AND tc.id_corante_sayersystem = i.id_corante) END)," "         (SELECT tc.id FROM public.tint_corantes tc
           WHERE tc.account = r.account AND tc.id_corante_sayersystem = i.id_corante)," 1
fals "F3 mapa_ignorado" "M1.m02_px_wp08 M1.wp01_canister_m02_1000 M1.wp01_dosado_400 M1.wp01_total_3220 M1.wp08_canister_m02_300 M1.wp08_dosado_700 M1.wp08_total_2920 M10.fato_wp08 M2.diario_1000 M2.estimador_dosado_1000 M2.m02_id5_wp01 M2.serie_politica_1000 M2.serie_por_origem M7.id1_wp08 M7.itens_sem_ponte_3 M7.m02_nao_herda_ponte M7.m02_pu_sem_mapa_null M7.recibo_auditado M7.recompostos_2" "$TMP/f3.sql"
# F4: a promoção não toma a trava do mapa — a validação no meio de um lote perde a recomposição dele.
trocan "$TMP/f4.sql" "  PERFORM pg_advisory_xact_lock_shared(hashtext('tint_corante_origem|' || r.account || '|' || r.store_code));" "" 1
fals "F4 promocao_sem_trava" "M7C.fato_do_lote_recomposto M7C.validacao_bloqueada_na_trava" "$TMP/f4.sql"
# F5: validar não recompõe os fatos NULL.
trocan "$TMP/f5.sql" "WHERE c.account = p_account AND c.store_code = p_store_code AND c.tint_corante_id IS NULL" "WHERE false AND c.account = p_account AND c.store_code = p_store_code AND c.tint_corante_id IS NULL" 1
fals "F5 sem_recomposicao" "M7.id1_wp08 M7.pu_conhecido_fora_do_escopo M7.recibo_auditado M7.recompostos_2 M7C.fato_do_lote_recomposto" "$TMP/f5.sql"
# F6: um WP já validado aceita troca calada.
trocan "$TMP/f6.sql" "IF v_atual.tint_corante_id <> v_wp THEN" "IF false THEN" 1
fals "F6 troca_aceita" "M7.troca_TM002" "$TMP/f6.sql"
# F7: dia coberto se QUALQUER origem cobre (a M02 parada some da cobertura do depósito).
trocan3 "$TMP/f7.sql" "HAVING bool_and(o.ilha_desde IS NOT NULL" "HAVING bool_or(o.ilha_desde IS NOT NULL" 1
fals "F7 cobertura_qualquer_origem" "M11.deposito_ate_1118 M13.deposito_ate_1109 M5.deposito_ultimo_dia_13" "$MIG" "$MIG2" "$TMP/f7.sql"
# F8: a fronteira do depósito é a da origem MAIS adiantada.
trocan3 "$TMP/f8.sql" "ELSE min(o.ilha_ate) END" "ELSE max(o.ilha_ate) END" 1
fals "F8 fronteira_maxima" "M5.deposito_ate_m02" "$MIG" "$MIG2" "$TMP/f8.sql"
# F9: o diário soma dose de origem fora da janela ativa dela (depois da desativação).
trocan "$TMP/f9.sql" "               AND c.data_dosagem >= o.ativa_desde AND (o.desativada_em IS NULL OR c.data_dosagem < o.desativada_em)
      CROSS JOIN janela j
     WHERE p.situacao" "
      CROSS JOIN janela j
     WHERE p.situacao" 1
fals "F9 diario_fora_da_janela" "M6.espuria_fora_diario_50" "$TMP/f9.sql"
# F10: o diário volta ao literal da conta oben (a empresa deixa de isolar).
trocan "$TMP/f10.sql" "WHERE tc.account = (SELECT j.account FROM janela j) AND" "WHERE tc.account = 'oben' AND" 1
fals "F10 diario_literal_oben" "M4.colacor_dia_777 M4.colacor_sem_wp_oben" "$TMP/f10.sql"
# F11: o giro volta ao literal da conta oben.
trocan "$TMP/f11.sql" "WHERE tc.account = (SELECT d.account FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa)
       AND tc.omie_product_id IS NOT NULL" "WHERE tc.account = 'oben'
       AND tc.omie_product_id IS NOT NULL" 1
fals "F11 giro_literal_oben" "M4.giro_colacor_so_wp01c" "$TMP/f11.sql"
# F12: o giro volta a recusar mais de uma loja.
trocan "$TMP/f12.sql" "           CASE WHEN b.coberto_ate IS NULL OR COALESCE(b.dias, 0) = 0 THEN 'sem_cobertura'
                WHEN NOT b.fresco" "           CASE WHEN (SELECT count(*) FROM ori) > 1 THEN 'mais_de_uma_loja'
                WHEN b.coberto_ate IS NULL OR COALESCE(b.dias, 0) = 0 THEN 'sem_cobertura'
                WHEN NOT b.fresco" 1
fals "F12 giro_mais_de_uma_loja" "M2.giro_sem_mais_de_uma_loja" "$TMP/f12.sql"
# F13–F16 sabotam o estimador VIVO (o da A3, que carrega o da A2). F13–F15 mordem o destino do canister que veio da
# corretiva 20261205180000; F16, o delta da A2.
# F13: o descarte do canister na desativação não sai do total.
trocan3 "$TMP/f13.sql" "- dosado_ml - projetado_ml - v_desc_total;" "- dosado_ml - projetado_ml;" 1
fals "F13 descarte_no_total" "M6.total_2570" "$MIG" "$MIG2" "$TMP/f13.sql"
# F14: o transferido não entra na sobra.
trocan3 "$TMP/f14.sql" "+ v_rec_sobra_entra - v_rec_sobra_sai + v_transf_total;" "+ v_rec_sobra_entra - v_rec_sobra_sai;" 1
fals "F14 transferido_fora_da_sobra" "M6T.sobra_400" "$MIG" "$MIG2" "$TMP/f14.sql"
# F15: o líquido fica no canister da máquina desativada (e o volume morto dela segue indisponível).
trocan3 "$TMP/f15.sql" "        v_can := v_can - v_fim;
" "" 1
fals "F15 liquido_fica_na_maquina" "M6.canister_950 M6.indisponivel_150" "$MIG" "$MIG2" "$TMP/f15.sql"
# F16: a taxa emprestada não marca 'projetada'.
trocan3 "$TMP/f16.sql" "        v_projetada := true;
        motivos := array_append(motivos, 'taxa_de_outra_origem'::text);" "        motivos := array_append(motivos, 'taxa_de_outra_origem'::text);" 1
fals "F16 taxa_emprestada_ok" "M11.estado_projetada M9.estado_projetada" "$MIG" "$MIG2" "$TMP/f16.sql"
# F17–F21 sabotam o delta da A3.
# F17: cada origem volta a cobrir só a partir da 1ª dose DELA (o giro recomeça na 1ª dose da M02).
trocan3 "$TMP/f17.sql" "AND o.ilha_desde <= greatest(d.ini, o.ativa_desde)" "AND d.dia >= o.primeira AND o.ilha_desde <= greatest(d.ini, o.ativa_desde)" 1
fals "F17 cobertura_desde_1a_dose_da_origem" "M11.deposito_desde_0822 M11.diario_ativacao_50 M12.deposito_desde_0812 M12.diario_ativacao_50" "$MIG" "$MIG2" "$TMP/f17.sql"
# F18: o dia da desativação exige a extração até o fim do dia (a desativação no meio do dia quebra a ilha).
trocan3 "$TMP/f18.sql" "least(d.fim, COALESCE(o.desativada_em, 'infinity'::timestamptz))" "d.fim" 1
fals "F18 desativacao_dia_inteiro" "M12.deposito_desde_0812 M12.diario_ativacao_50 M12.diario_desativacao_120" "$MIG" "$MIG2" "$TMP/f18.sql"
# F19: o dia da ativação exige a extração desde o início do dia (a ativação no meio do dia quebra a ilha).
trocan3 "$TMP/f19.sql" "o.ilha_desde <= greatest(d.ini, o.ativa_desde)" "o.ilha_desde <= d.ini" 1
fals "F19 ativacao_dia_inteiro" "M12.deposito_desde_0812 M12.diario_ativacao_50" "$MIG" "$MIG2" "$TMP/f19.sql"
# F20: sem a trava da 1ª dose do depósito (a pré-história desde o piso entra como zero).
trocan3 "$TMP/f20.sql" "CASE WHEN x.primeira IS NULL THEN NULL ELSE greatest(x.primeira, x.piso_dia) END" "x.piso_dia" 1
fals "F20 sem_trava_1a_dose_deposito" "M11.deposito_desde_0822 M12.deposito_desde_0812 M14.deposito_desde_1021 M15.sem_dose_ate_null M15.sem_dose_desde_null" "$MIG" "$MIG2" "$TMP/f20.sql"
# F21: a taxa volta a contar a carga desde o piso, antes da ativação (a M02 ganha taxa própria diluída).
trocan3 "$TMP/f21.sql" "                       * tstzmultirange(tstzrange(o.ativa_desde, COALESCE(o.desativada_em, 'infinity'::timestamptz), '[)'))
" "" 1
fals "F21 taxa_desde_o_piso" "M11.estado_projetada M11.motivo_taxa_de_outra_origem M11.projetado_50 M11.taxa_m02_emprestada_50 M16.taxa_m02_so_ativa_60" "$MIG" "$MIG2" "$TMP/f21.sql"
# F22: origem sem dose entra na trava do depósito (greatest ignora NULL: devolve o dia da ativação).
trocan3 "$TMP/f22.sql" "
                               FILTER (WHERE o.primeira IS NOT NULL)  -- greatest ignora NULL: origem sem dose não conta" "" 1
fals "F22 trava_conta_origem_sem_dose" "M15.sem_dose_ate_null M15.sem_dose_desde_null" "$MIG" "$MIG2" "$TMP/f22.sql"
# F23: a trava do depósito usa a dose crua, sem o dia da ativação (dose de bancada antes do go-live puxa a ilha).
trocan3 "$TMP/f23.sql" "min(greatest(o.primeira, (o.ativa_desde AT TIME ZONE 'America/Sao_Paulo')::date))" "min(o.primeira)" 1
fals "F23 trava_sem_dia_da_ativacao" "M14.deposito_desde_1021" "$MIG" "$MIG2" "$TMP/f23.sql"
# F24: a taxa não para na desativação.
trocan3 "$TMP/f24.sql" "tstzrange(o.ativa_desde, COALESCE(o.desativada_em, 'infinity'::timestamptz), '[)')" "tstzrange(o.ativa_desde, 'infinity'::timestamptz, '[)')" 1
fals "F24 taxa_apos_desativacao" "M16.taxa_m02_so_ativa_60" "$MIG" "$MIG2" "$TMP/f24.sql"

if [ "$FALSOS" -gt 0 ]; then
  echo "✗ $FALSOS falsificação(ões) NÃO produziram o vermelho exato — algum assert não tem dente (ou morde demais)"
  exit 1
fi
# FALS_SO é só para depurar UMA sabotagem: rodada parcial nunca imprime o veredito da prova (exit 3 ≠ 0).
if [ -n "${FALS_SO:-}" ]; then
  echo "⚠️ FALS_SO='$FALS_SO' — rodada PARCIAL ($VERM de 24 sabotagens): NÃO é a prova · exit 3"
  exit 3
fi
if [ "$VERM" -ne 24 ]; then
  echo "✗ esperava 24 falsificações com vermelho exato, vieram $VERM"
  exit 1
fi
echo "✅ PROVA OK — controle verde ($NTOT asserts) + $VERM falsificações com vermelho exato · locale=$LOC"
