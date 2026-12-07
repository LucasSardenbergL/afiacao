#!/usr/bin/env bash
# test-tint-contagem-canister-ml.sh — prova PG17 da contagem dos WP com o ml que a MÁQUINA mostra no canister
# (migration 20261207210000_tint_contagem_canister_ml_maquina.sql, giro de corante Fase 2, §5.2).
#
# Template: snapshot VIVO + a base do consumo (20261028100000) + a base do estimador (20261205110000, que semeia o
# depósito OBEN e a M01). Por cima, a pilha da prod, cada uma na sua transação (como o db:aplicar): corretiva
# 20261205180000 → A2 20261206200000 → P2s 20261207090000 → a migration sob prova. A A3 (20261206233000) fica FORA, como
# nas provas vizinhas do estimador: ela exige a cadeia da prontidão M02 (giro + motor) e só muda a TAXA da projeção, que
# estes cenários não usam (a M01 coberta: nenhum trecho projetado). A versão viva, com a A3, é exercitada pela PÓS da
# migration no `db:aplicar --ensaio` contra a prod.
# Relógio fixo T0 = 2026-11-20 00:00 SP (passado: a RPC recusa contado_em no futuro do relógio real).
# Cada cenário roda num banco próprio, clonado do template.
#
# O que se prova (o founder, 07/12: ml da tela = TOTAL no canister; abaixo de 350 ml a bomba puxa ar):
#   - a leitura em ml é gravada como fonte ml_maquina, sem altura, na calibração semeada (morto 350, resolução 1);
#   - o estimador soma o ml lido, desconta o dosado e põe os 350 ml do volume morto no indisponível;
#   - máquina ativa sem leitura, ml negativo, acima da capacidade, texto, ausente, com altura junto: RECUSADOS;
#   - o caminho por altura continua (calibração de altura do WP vence a do modelo) e recusa ml;
#   - a CHECK de coerência fonte × altura; o seed não sobrepõe calibração existente nem semeia origem desativada;
#   - a PRE recusa corpo estranho; o ACL é reemitido (anon e PUBLIC perdem o EXECUTE).
#
#   db/test-tint-contagem-canister-ml.sh               → controle; imprime `PASS=<n>  FAIL=<m>`
#   db/test-tint-contagem-canister-ml.sh --falsificar  → controle + sabotagens NA MESMA invocação
#   HARNESS_LOCALE=pt_BR.UTF-8 db/test-tint-contagem-canister-ml.sh   → o mesmo no outro locale
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper e versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"   # exporta PGBIN — fail-CLOSED, confere a major POSITIVAMENTE
PORT="${PGPORT_TEST:-${PORT:-5484}}"
MODO=normal
case "${1:-}" in
  --falsificar) MODO=falsificar ;;
  "") ;;
  *) echo "uso: $0 [--falsificar]"; exit 2 ;;
esac
LOC="${HARNESS_LOCALE:-C}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-canml.XXXXXX")"
SOCK="$(mktemp -d /tmp/pgs.XXXXXX)"   # socket curto: o limite do Unix-domain socket é 103 bytes
DATA="$TMP/data"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
BASE="$REPO_ROOT/supabase/migrations/20261028100000_tint_consumo_corante.sql"
EST_BASE="$REPO_ROOT/supabase/migrations/20261205110000_tint_estoque_wp_estimador.sql"     # aplicada (#1771)
COR="$REPO_ROOT/supabase/migrations/20261205180000_tint_estoque_wp_estimador_corretiva.sql"  # aplicada (#1796)
A2="$REPO_ROOT/supabase/migrations/20261206200000_tint_estimador_m02_taxa_emprestada.sql"    # aplicada (#1802)
P2S="$REPO_ROOT/supabase/migrations/20261207090000_tint_estimador_wp_p2s_fable.sql"          # aplicada (#1812)
MIG="$REPO_ROOT/supabase/migrations/20261207210000_tint_contagem_canister_ml_maquina.sql"    # sob prova
export LC_ALL=C LANG=C

[ -f "$SNAP" ] || { echo "INFRA: snapshot ausente: $SNAP"; exit 1; }
for f in "$BASE" "$EST_BASE" "$COR" "$A2" "$P2S" "$MIG"; do [ -f "$f" ] || { echo "migration ausente: $f"; exit 1; }; done

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP" "$SOCK"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c lc_messages=$LOC -c fsync=off -c full_page_writes=off -c synchronous_commit=off -c jit=off" \
  -l "$TMP/pg.log" -w start >/dev/null
PA() { PGOPTIONS="-c client_min_messages=warning" "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -v ON_ERROR_STOP=1 "$@"; }
echo "PG: $("$PGBIN/postgres" --version) · locale=$LOC"

# ── template: stubs + prelude + snapshot + grants do Supabase + bases + instrumentação ──────────────────────────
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
T0 -q --single-transaction -f "$EST_BASE" >/dev/null

T0 -q <<'SQL' >/dev/null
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
-- 23502/23514 entram na lista: sem a guarda da RPC, a recusa cai na constraint da tabela, e o assert que espera TC003
-- fica vermelho SOZINHO (em vez de derrubar o cenário inteiro).
CREATE FUNCTION _t_sqlstate(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION
  WHEN SQLSTATE 'TC001' THEN RETURN 'TC001';
  WHEN SQLSTATE 'TC002' THEN RETURN 'TC002';
  WHEN SQLSTATE 'TC003' THEN RETURN 'TC003';
  WHEN SQLSTATE 'TC004' THEN RETURN 'TC004';
  WHEN not_null_violation THEN RETURN '23502';
  WHEN check_violation THEN RETURN '23514';
  WHEN insufficient_privilege THEN RETURN '42501';
END $$;
GRANT EXECUTE ON FUNCTION _t_sqlstate(text), _t_assert(text, boolean, text) TO PUBLIC;

CREATE FUNCTION _t0() RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$ SELECT timestamptz '2026-11-20 00:00:00-03' $$;

-- Usuários: staff (employee) e cliente.
INSERT INTO auth.users (id) VALUES ('00000000-0000-0000-0000-0000000000e1'), ('00000000-0000-0000-0000-0000000000c1');
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-0000-0000-0000000000e1', 'employee'), ('00000000-0000-0000-0000-0000000000c1', 'customer');

-- Catálogo: WP01 (QT+GL, canister de 2300 ml), WP08 (QT+GL, 2300 ml), WP02 (só QT, capacidade NÃO cadastrada).
INSERT INTO public.warehouses (id, code, name) VALUES ('0b000000-0000-0000-0000-000000000001', 'OB', 'Oben');
INSERT INTO public.omie_products (id, omie_codigo_produto, codigo, descricao, account) VALUES
  ('10000000-0000-0000-0000-000000000001', 1001, 'P1001', 'WP01.3900QT CONCENTRADO PRETO', 'oben'),
  ('10000000-0000-0000-0000-000000000002', 1002, 'P1002', 'WP01.3900GL CONCENTRADO PRETO', 'oben'),
  ('10000000-0000-0000-0000-000000000003', 8001, 'P8001', 'WP08.3900QT CONCENTRADO ALARANJADO', 'oben'),
  ('10000000-0000-0000-0000-000000000004', 8002, 'P8002', 'WP08.3900GL CONCENTRADO ALARANJADO', 'oben'),
  ('10000000-0000-0000-0000-000000000007', 201, 'P0201', 'WP02.3900QT CONCENTRADO BRANCO', 'oben');
INSERT INTO public.tint_corantes (id, account, id_corante_sayersystem, descricao, volume_total_ml, omie_product_id,
                                  capacidade_canister_ml, capacidade_confirmada) VALUES
  ('a0000000-0000-0000-0000-000000000001', 'oben', '1', 'WP01', 810, '10000000-0000-0000-0000-000000000001', 2300, true),
  ('a0000000-0000-0000-0000-000000000008', 'oben', '8', 'WP08', 810, '10000000-0000-0000-0000-000000000003', 2300, true),
  ('a0000000-0000-0000-0000-000000000002', 'oben', '2', 'WP02', 810, '10000000-0000-0000-0000-000000000007', NULL, false);
INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, unidade_base, fator_para_base,
                                               unidades_omie_por_embalagem, ativo) VALUES
  ('oben', 'b0000000-0000-0000-0000-000000000001', '1001', 'QT', 1, 0.81, true),
  ('oben', 'b0000000-0000-0000-0000-000000000001', '1002', 'QT', 4, 3.24, true),
  ('oben', 'b0000000-0000-0000-0000-000000000008', '8001', 'QT', 1, 0.81, true),
  ('oben', 'b0000000-0000-0000-0000-000000000008', '8002', 'QT', 4, 3.24, true);

CREATE FUNCTION _t_wp(p text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p WHEN 'WP01' THEN 'a0000000-0000-0000-0000-000000000001'::uuid
                WHEN 'WP08' THEN 'a0000000-0000-0000-0000-000000000008'::uuid
                WHEN 'WP02' THEN 'a0000000-0000-0000-0000-000000000002'::uuid END $$;
-- Extração (cobertura) completa de uma máquina.
CREATE FUNCTION _t_ext(p_desde timestamptz, p_ate timestamptz, p_store text DEFAULT 'M01')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
  VALUES (v, 'oben', p_store, 'incremental', p_desde, p_ate, p_ate, p_ate + interval '30 minutes');
  INSERT INTO tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate, consultado_em,
                                      total_lotes, criada_em, completa_em)
  VALUES (v, 'oben', p_store, 'incremental', p_desde, p_ate, p_ate, 1, p_ate, p_ate);
END $$;
-- Uma preparação válida com uma dose.
CREATE FUNCTION _t_dose(p_wp text, p_em timestamptz, p_ml numeric, p_store text DEFAULT 'M01') RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text := 'P' || md5(random()::text);
BEGIN
  INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
  VALUES ('oben', p_store, v, p_em, 'valida', p_em, p_em, gen_random_uuid());
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml, data_dosagem, sync_run_id, run_criado_em)
  VALUES ('oben', p_store, v, 1, 'x', _t_wp(p_wp), p_ml, p_em, gen_random_uuid(), p_em);
END $$;
-- Contagem pela RPC, como o staff, com as leituras de canister DADAS (lista jsonb crua: o cenário escolhe a forma).
CREATE FUNCTION _t_contar(p_client text, p_em timestamptz, p_wp text, p_qt int, p_gl int, p_canisters jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', true);
  RETURN tint_contagem_registrar(jsonb_build_object(
    'client_uuid', p_client, 'empresa', 'OBEN', 'contado_em', p_em,
    'itens', jsonb_build_array(jsonb_build_object(
      'tint_corante_id', _t_wp(p_wp), 'latas_qt', p_qt, 'latas_gl', p_gl, 'sobra_quartos', 0,
      'chegou_qt', 0, 'chegou_gl', 0, 'canisters', p_canisters))));
END $$;
-- Uma leitura da M01 (ou da máquina dada) em ml.
CREATE FUNCTION _t_ml(p_ml jsonb, p_store text DEFAULT 'M01') RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  SELECT jsonb_build_object('account', 'oben', 'store_code', p_store, 'ml', p_ml) $$;
-- Contagem com UMA leitura em ml da M01 → SQLSTATE (ou 'OK').
CREATE FUNCTION _t_ml_estado(p_client text, p_wp text, p_leitura jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT _t_sqlstate(format('SELECT _t_contar(%L, _t0() - interval ''2 days'', %L, 1, 0, %L::jsonb)',
                            p_client, p_wp, jsonb_build_array(p_leitura)::text)) $$;
-- Coluna do estimador (texto) para o WP no instante.
CREATE FUNCTION _t_e(p_wp text, p_em timestamptz, p_col text) RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(e) ->> p_col FROM tint_estoque_wp_estimado_em_interno('OBEN', p_em) e WHERE e.wp_codigo = p_wp $$;
CREATE FUNCTION _t_en(p_wp text, p_em timestamptz, p_col text) RETURNS numeric LANGUAGE sql AS $$ SELECT _t_e(p_wp, p_em, p_col)::numeric $$;
-- Tabela de ALTURA da M01 só para o WP dado (vence a ml_maquina do modelo): 0 → 0, 100 → 1000, 200 → 2000; morto 150.
CREATE FUNCTION _t_altura_wp(p_wp text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde, volume_morto_ml, resolucao_ml)
  VALUES ('oben', 'M01', _t_wp(p_wp), 1, '2026-01-01', 150, 25) RETURNING id INTO v;
  INSERT INTO tint_canister_conversao_ponto (conversao_id, altura_mm, ml) VALUES (v, 0, 0), (v, 100, 1000), (v, 200, 2000);
END $$;
SQL

# ── cenários ───────────────────────────────────────────────────────────────────────────────────────────────────
# ML: leitura em ml gravada e somada pelo estimador. Contagem em T0-2d: 1 QT (810) + canister 1234,5 ml; dose de 200
# ml em T0-1d, com a M01 coberta; em T0: canister 1034,5, total 1844,5, indisponível 350 (o morto), útil 1494,5.
cen_ML() { PA -d "$1" -q <<'SQL'
SELECT _t_ext(_t0() - interval '3 days', _t0());
SELECT _t_dose('WP01', _t0() - interval '1 day', 200);
CREATE TEMP TABLE r AS SELECT _t_contar('11111111-0000-0000-0000-000000000001', _t0() - interval '2 days', 'WP01', 1, 0,
                                        jsonb_build_array(_t_ml('1234.5'))) AS v1;
SELECT _t_eqt('ML.fonte_ml_maquina', (SELECT string_agg(fonte, ',') FROM tint_contagem_canister), 'ml_maquina');
SELECT _t_assert('ML.sem_altura', (SELECT bool_and(altura_mm IS NULL) AND count(*) = 1 FROM tint_contagem_canister),
                 (SELECT string_agg(COALESCE(altura_mm::text, 'NULL'), ',') FROM tint_contagem_canister));
SELECT _t_eq('ML.ml_bruto_1234_5', (SELECT sum(ml) FROM tint_contagem_canister), 1234.5);
SELECT _t_eqt('ML.calibracao_ml_maquina',
  (SELECT cv.modo FROM tint_contagem_canister cc JOIN tint_canister_conversao cv ON cv.id = cc.conversao_id), 'ml_maquina');
SELECT _t_eq('ML.contado_2044_5', _t_en('WP01', _t0(), 'contado_ml'), 2044.5);
SELECT _t_eq('ML.canister_1034_5', _t_en('WP01', _t0(), 'canister_ml'), 1034.5);
SELECT _t_eq('ML.total_1844_5', _t_en('WP01', _t0(), 'total_ml'), 1844.5);
SELECT _t_eq('ML.indisponivel_350', _t_en('WP01', _t0(), 'indisponivel_ml'), 350);
SELECT _t_eq('ML.util_1494_5', _t_en('WP01', _t0(), 'total_util_ml'), 1494.5);
SELECT _t_eq('ML.tolerancia_51', _t_en('WP01', _t0(), 'tolerancia_ml'), 51);
SELECT _t_eqt('ML.estado_ok', _t_e('WP01', _t0(), 'estado'), 'ok');
-- Reenvio do mesmo payload: o mesmo resultado (idempotência preservada).
SELECT _t_assert('ML.reenvio_mesmo_retorno',
  (SELECT v1 = _t_contar('11111111-0000-0000-0000-000000000001', _t0() - interval '2 days', 'WP01', 1, 0,
                         jsonb_build_array(_t_ml('1234.5'))) FROM r), '');
SQL
}

# SD: a calibração semeada da M01 (a origem ativa sem calibração do template): morto 350, resolução 1, do modelo.
cen_SD() { PA -d "$1" -q <<'SQL'
SELECT _t_eq('SD.uma_calibracao_m01', (SELECT count(*) FROM tint_canister_conversao WHERE store_code = 'M01'), 1);
SELECT _t_eqt('SD.modo', (SELECT modo FROM tint_canister_conversao WHERE store_code = 'M01'), 'ml_maquina');
SELECT _t_eq('SD.morto_350', (SELECT volume_morto_ml FROM tint_canister_conversao WHERE store_code = 'M01'), 350);
SELECT _t_eq('SD.resolucao_1', (SELECT resolucao_ml FROM tint_canister_conversao WHERE store_code = 'M01'), 1);
SELECT _t_assert('SD.do_modelo', (SELECT tint_corante_id IS NULL FROM tint_canister_conversao WHERE store_code = 'M01'), '');
SELECT _t_assert('SD.vigente_desde_ativacao',
  (SELECT c.vigente_desde = o.ativa_desde FROM tint_canister_conversao c
     JOIN tint_estoque_origem o ON o.account = c.account AND o.store_code = c.store_code WHERE c.store_code = 'M01'), '');
SELECT _t_eq('SD.sem_marcacoes', (SELECT count(*) FROM tint_canister_conversao_ponto), 0);
-- ACL reemitido: o template deu EXECUTE a anon e a PUBLIC antes da migration.
SELECT _t_assert('SD.anon_sem_execute', NOT has_function_privilege('anon', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE'), '');
SELECT _t_assert('SD.public_sem_execute',
  NOT EXISTS (SELECT 1 FROM pg_proc p, aclexplode(p.proacl) a
               WHERE p.oid = 'public.tint_contagem_registrar(jsonb)'::regprocedure AND a.grantee = 0), '');
SELECT _t_assert('SD.authenticated_executa', has_function_privilege('authenticated', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE'), '');
SQL
}

# NG: leituras recusadas (cada uma com o seu client_uuid; a recusa desfaz tudo da contagem).
cen_NG() { PA -d "$1" -q <<'SQL'
SELECT _t_eqt('NG.sem_leitura_TC003',
  _t_sqlstate($q$SELECT _t_contar('22222222-0000-0000-0000-000000000001', _t0() - interval '2 days', 'WP01', 1, 0, '[]'::jsonb)$q$), 'TC003');
SELECT _t_eqt('NG.negativo_TC003', _t_ml_estado('22222222-0000-0000-0000-000000000002', 'WP01', _t_ml('-0.5')), 'TC003');
SELECT _t_eqt('NG.acima_capacidade_TC003', _t_ml_estado('22222222-0000-0000-0000-000000000003', 'WP01', _t_ml('2300.1')), 'TC003');
SELECT _t_eqt('NG.texto_TC003', _t_ml_estado('22222222-0000-0000-0000-000000000004', 'WP01', _t_ml('"500"')), 'TC003');
SELECT _t_eqt('NG.ml_ausente_TC003', _t_ml_estado('22222222-0000-0000-0000-000000000005', 'WP01',
  jsonb_build_object('account', 'oben', 'store_code', 'M01')), 'TC003');
SELECT _t_eqt('NG.ml_nulo_TC003', _t_ml_estado('22222222-0000-0000-0000-000000000006', 'WP01', _t_ml('null')), 'TC003');
SELECT _t_eqt('NG.altura_junto_TC003', _t_ml_estado('22222222-0000-0000-0000-000000000007', 'WP01',
  jsonb_build_object('account', 'oben', 'store_code', 'M01', 'ml', 500, 'altura_mm', 60)), 'TC003');
SELECT _t_eqt('NG.nao_objeto_TC003', _t_ml_estado('22222222-0000-0000-0000-000000000008', 'WP01', '500'::jsonb), 'TC003');
SELECT _t_eq('NG.nada_gravado', (SELECT count(*) FROM tint_contagem), 0);
SQL
}

# BD: as bordas aceitas — 0 ml (vazio LIDO, não suposto), exatamente a capacidade, e WP sem capacidade cadastrada.
cen_BD() { PA -d "$1" -q <<'SQL'
SELECT _t_eqt('BD.zero_ok', _t_ml_estado('33333333-0000-0000-0000-000000000001', 'WP01', _t_ml('0')), 'OK');
SELECT _t_eqt('BD.capacidade_exata_ok', _t_ml_estado('33333333-0000-0000-0000-000000000002', 'WP08', _t_ml('2300')), 'OK');
SELECT _t_eqt('BD.sem_capacidade_ok', _t_ml_estado('33333333-0000-0000-0000-000000000003', 'WP02', _t_ml('5000')), 'OK');
SELECT _t_eq('BD.tres_leituras_ml', (SELECT count(*) FROM tint_contagem_canister WHERE fonte = 'ml_maquina'), 3);
SQL
}

# AL: o caminho por ALTURA continua — a tabela de altura do WP08 vence a ml_maquina do modelo; ml nela é recusado.
cen_AL() { PA -d "$1" -q <<'SQL'
SELECT _t_altura_wp('WP08');
SELECT _t_eqt('AL.ml_em_maquina_de_altura_TC003', _t_ml_estado('44444444-0000-0000-0000-000000000001', 'WP08',
  jsonb_build_object('account', 'oben', 'store_code', 'M01', 'ml', 500, 'altura_mm', 60)), 'TC003');
SELECT _t_eqt('AL.altura_ok', _t_ml_estado('44444444-0000-0000-0000-000000000002', 'WP08',
  jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', 60)), 'OK');
SELECT _t_eqt('AL.fonte_altura', (SELECT string_agg(fonte || '/' || trim_scale(altura_mm) || '/' || trim_scale(ml), ',') FROM tint_contagem_canister), 'altura/60/600');
SELECT _t_eqt('AL.so_ml_em_maquina_de_altura_TC003', _t_ml_estado('44444444-0000-0000-0000-000000000003', 'WP08', _t_ml('500')), 'TC003');
-- O WP01, sem tabela própria, segue na ml_maquina do modelo: altura nele é recusada.
SELECT _t_eqt('AL.altura_em_maquina_ml_TC003', _t_ml_estado('44444444-0000-0000-0000-000000000004', 'WP01',
  jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', 60)), 'TC003');
SQL
}

# M2: máquina ativa sem calibração (a M02 cadastrada depois do seed): sem leitura dela, recusa; com leitura, TC002.
cen_M2() { PA -d "$1" -q <<'SQL'
INSERT INTO tint_estoque_origem (empresa, account, store_code, ativa_desde) VALUES ('OBEN', 'oben', 'M02', _t0() - interval '10 days');
SELECT _t_eqt('M2.so_m01_TC003', _t_ml_estado('55555555-0000-0000-0000-000000000001', 'WP01', _t_ml('500')), 'TC003');
SELECT _t_eqt('M2.m02_sem_calibracao_TC002',
  _t_sqlstate($q$SELECT _t_contar('55555555-0000-0000-0000-000000000002', _t0() - interval '2 days', 'WP01', 1, 0,
                                  jsonb_build_array(_t_ml('500'), _t_ml('500', 'M02')))$q$), 'TC002');
SQL
}

# CK: a CHECK de coerência fonte × altura, direto na tabela (o dono escreve; a RPC é só uma via).
cen_CK() { PA -d "$1" -q <<'SQL'
SELECT _t_contar('66666666-0000-0000-0000-000000000001', _t0() - interval '2 days', 'WP01', 1, 0, jsonb_build_array(_t_ml('500')));
SELECT _t_eqt('CK.ml_com_altura_23514', _t_sqlstate($q$UPDATE tint_contagem_canister SET altura_mm = 10$q$), '23514');
SELECT _t_eqt('CK.altura_sem_altura_23514', _t_sqlstate($q$UPDATE tint_contagem_canister SET fonte = 'altura'$q$), '23514');
SELECT _t_eqt('CK.fonte_desconhecida_23514', _t_sqlstate($q$UPDATE tint_contagem_canister SET fonte = 'regua'$q$), '23514');
SELECT _t_eqt('CK.modo_desconhecido_23514', _t_sqlstate($q$UPDATE tint_canister_conversao SET modo = 'regua'$q$), '23514');
SQL
}

CENARIOS="ML SD NG BD AL M2 CK"
NESP=49 # nº EXATO de asserts: assert que some (cenário que parou no meio) é falha, não verde

# Guardas que só se veem ANTES da migration (numa cópia da pilha pronta, sem a migration):
#   NEG.pre — corpo estranho na tint_contagem_registrar (md5 fora de {prod, este}) → "PRE FALHOU";
#   NEG.seed_* — M01 já com tabela de altura e uma origem desativada: o seed não sobrepõe nem semeia.
neg_guardas() {
  local mig=$1 db
  for db in tpln_pre tpln_seed; do
    PA -q -d postgres -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db TEMPLATE tplp STRATEGY FILE_COPY" >/dev/null
  done
  PA -d tpln_pre -q >/dev/null 2>"$TMP/neg.err" <<'SQL' || echo "RES|NEG.pre|f|perturbação falhou: $(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"
DO $$ BEGIN
  EXECUTE replace(pg_get_functiondef('public.tint_contagem_registrar(jsonb)'::regprocedure),
                  'AS $function$', 'AS $function$ -- corpo estranho');
END $$;
SQL
  if PA -d tpln_pre -q --single-transaction -f "$mig" >/dev/null 2>"$TMP/neg.err"; then
    echo "RES|NEG.pre|f|aplicou por cima de corpo estranho"
  elif grep -q 'PRE FALHOU: tint_contagem_registrar vivo' "$TMP/neg.err"; then
    echo "RES|NEG.pre|t|"
  else
    echo "RES|NEG.pre|f|recusou por outro motivo: $(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"
  fi
  PA -d tpln_seed -q >/dev/null 2>"$TMP/neg.err" <<'SQL' || echo "RES|NEG.seed_setup|f|$(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"
DO $$ DECLARE v bigint; BEGIN
  INSERT INTO tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde, volume_morto_ml, resolucao_ml)
  VALUES ('oben', 'M01', NULL, 1, '2026-01-01', 150, 25) RETURNING id INTO v;
  INSERT INTO tint_canister_conversao_ponto (conversao_id, altura_mm, ml) VALUES (v, 0, 0), (v, 200, 2000);
  INSERT INTO tint_estoque_origem (empresa, account, store_code, ativa_desde, desativada_em, destino_canister)
  VALUES ('OBEN', 'oben', 'M05', '2026-02-01', '2026-03-01', 'descartado');
END $$;
SQL
  if ! PA -d tpln_seed -q --single-transaction -f "$mig" >/dev/null 2>"$TMP/neg.err"; then
    echo "RES|NEG.seed_apply|f|$(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"
  else
    PA -d tpln_seed -tA <<'SQL'
SELECT 'RES|NEG.seed_nao_sobrepoe|' || CASE WHEN count(*) = 1 AND bool_and(modo = 'altura') THEN 't' ELSE 'f' END || '|'
       || string_agg(modo || '/' || volume_morto_ml, ',')
  FROM tint_canister_conversao WHERE store_code = 'M01';
SELECT 'RES|NEG.seed_desativada|' || CASE WHEN count(*) = 0 THEN 't' ELSE 'f' END || '|' || count(*)
  FROM tint_canister_conversao WHERE store_code = 'M05';
SQL
  fi
}

# suite <migration> → RES|nome|ok|detalhe de todos os asserts. A pilha da prod vai para o template tplp (uma vez).
PA -q -d postgres -c "CREATE DATABASE tplp TEMPLATE tpl STRATEGY FILE_COPY" >/dev/null
for f in "$COR" "$A2" "$P2S"; do
  PA -d tplp -q --single-transaction -f "$f" >/dev/null 2>"$TMP/pilha.err" \
    || { echo "INFRA: a pilha da prod não aplicou ($f): $(head -c 400 "$TMP/pilha.err")"; exit 1; }
done
# O ACL que a migration REEMITE: o template dá EXECUTE a anon e a PUBLIC antes dela (prod não tem; o assert é da reemissão).
PA -d tplp -q -c "GRANT EXECUTE ON FUNCTION public.tint_contagem_registrar(jsonb) TO anon, PUBLIC" >/dev/null

suite() {
  local mig=$1 c db
  PA -q -d postgres -c "DROP DATABASE IF EXISTS tplm" -c "CREATE DATABASE tplm TEMPLATE tplp STRATEGY FILE_COPY" >/dev/null
  neg_guardas "$mig"
  if ! PA -d tplm -q --single-transaction -f "$mig" >/dev/null 2>"$TMP/apply.err"; then
    echo "RES|APPLY|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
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
  local nome=$1 esperado=$2 mig=$3 got
  if [ -n "${FALS_SO:-}" ] && ! [[ $nome =~ $FALS_SO ]]; then return 0; fi
  got="$(suite "$mig" | falhas_de)"
  if [ "$got" = "$esperado" ]; then
    echo "  ✓ $nome: vermelho EXATO [$got]"
    VERM=$((VERM + 1))
  else
    echo "  ✗ $nome: esperado [$esperado], veio [$got]"
    FALSOS=$((FALSOS + 1))
  fi
}
TROCA='import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src, encoding="utf-8").read()
args = sys.argv[3:]
for i in range(0, len(args), 3):
    a, b, n = args[i], args[i + 1], int(args[i + 2])
    assert a != b, ("troca sem efeito", a[:80])
    assert s.count(a) == n, ("ancora", s.count(a), n, a[:80])
    s = s.replace(a, b)
open(dst, "w", encoding="utf-8").write(s)'
# Sabotagem no CORPO da RPC: a régua de md5 da PÓS (corpo vivo = este) e a execução da PÓS recusariam todo corpo
# sabotado — as duas saem (são guardas de DEPLOY, provadas pelo controle e pelas sabotagens PA/PE/PM, armadas).
DESARMA=("  IF md5(p.prosrc) IS DISTINCT FROM 'fe6a2899e100e0e15bc2ffbc4ab97a8c' THEN" "  IF false THEN" 1
         "  IF v_staff IS NULL OR v_wp IS NULL" "  IF true OR v_staff IS NULL OR v_wp IS NULL" 1)
# trocaF <saida> <âncora> <novo> [...] — corpo sabotado, PÓS desarmada; trocaS — PÓS ARMADA (só a régua de md5 sai).
trocaF() { local out=$1; shift; local a=(); while [ "$#" -ge 2 ]; do a+=("$1" "$2" 1); shift 2; done
           python3 -c "$TROCA" "$MIG" "$out" "${DESARMA[@]}" "${a[@]}" || { echo "✗ sabotagem no-op ($out)"; exit 1; }; }
trocaS() { local out=$1; shift; local a=(); while [ "$#" -ge 2 ]; do a+=("$1" "$2" 1); shift 2; done
           python3 -c "$TROCA" "$MIG" "$out" "${DESARMA[@]:0:3}" "${a[@]}" || { echo "✗ sabotagem no-op ($out)"; exit 1; }; }
# trocaP — fora do corpo da RPC (schema, seed, PRE, ACL): nada a desarmar.
trocaP() { local out=$1; shift; local a=(); while [ "$#" -ge 2 ]; do a+=("$1" "$2" 1); shift 2; done
           python3 -c "$TROCA" "$MIG" "$out" "${a[@]}" || { echo "✗ sabotagem no-op ($out)"; exit 1; }; }

echo "════ FALSIFICAÇÕES ════"
# G1: sem a guarda do negativo (a CHECK ml >= 0 da tabela recusa depois: 23514, nada gravado).
trocaF "$TMP/g1.sql" "        IF v_ml < 0 OR v_ml > v_cap THEN" "        IF v_ml > v_cap THEN"
fals "G1 ml negativo aceito" "NG.negativo_TC003" "$TMP/g1.sql"

# G2: sem o teto da capacidade do canister.
trocaF "$TMP/g2.sql" "        IF v_ml < 0 OR v_ml > v_cap THEN" "        IF v_ml < 0 THEN"
fals "G2 acima da capacidade aceito" "NG.acima_capacidade_TC003 NG.nada_gravado" "$TMP/g2.sql"

# G3: sem a exigência de número JSON (texto vira numeric; ausente/nulo caem no NOT NULL da tabela).
trocaF "$TMP/g3.sql" "        IF jsonb_typeof(v_can -> 'ml') IS DISTINCT FROM 'number' THEN" "        IF false THEN"
fals "G3 ml sem tipo" "NG.ml_ausente_TC003 NG.ml_nulo_TC003 NG.nada_gravado NG.texto_TC003" "$TMP/g3.sql"

# G4: a máquina em ml aceita altura junto (a altura é descartada calada).
trocaF "$TMP/g4.sql" "        IF v_can ? 'altura_mm' THEN" "        IF false THEN"
fals "G4 altura junto do ml aceita" "NG.altura_junto_TC003 NG.nada_gravado" "$TMP/g4.sql"

# G5: a máquina de altura aceita ml junto.
trocaF "$TMP/g5.sql" "        IF v_can ? 'ml' THEN" "        IF false THEN"
fals "G5 ml em maquina de altura aceito" "AL.fonte_altura AL.ml_em_maquina_de_altura_TC003" "$TMP/g5.sql"

# G6: sem a recusa da máquina ativa sem leitura (a pré-existente: segue com dente).
trocaF "$TMP/g6.sql" "      RAISE EXCEPTION 'contagem: falta a leitura do canister de alguma máquina ativa no corante %', v_wp
        USING ERRCODE = 'TC003';" "      NULL;"
fals "G6 maquina ativa sem leitura aceita" "M2.so_m01_TC003 NG.nada_gravado NG.sem_leitura_TC003" "$TMP/g6.sql"

# G7: o modo da calibração ignorado — tudo vai pelo caminho da altura (a leitura em ml vira recusa).
trocaF "$TMP/g7.sql" "      IF v_conv.modo = 'ml_maquina' THEN" "      IF false THEN"
fals "G7 modo ignorado" "AL.altura_em_maquina_ml_TC003 BD.capacidade_exata_ok BD.sem_capacidade_ok BD.tres_leituras_ml BD.zero_ok CK.EXEC M2.m02_sem_calibracao_TC002 ML.EXEC" "$TMP/g7.sql"

# G8: sem a calibração, a leitura em ml passa (a ml_maquina vira o default de quem não tem calibração).
trocaF "$TMP/g8.sql" "      IF NOT FOUND THEN
        RAISE EXCEPTION 'tabela de conversão do canister não cadastrada (%/%, corante %)',
          v_can ->> 'account', v_can ->> 'store_code', v_wp USING ERRCODE = 'TC002';
      END IF;

      IF v_conv.modo = 'ml_maquina' THEN" "      IF v_conv.modo IS DISTINCT FROM 'altura' THEN"
fals "G8 maquina sem calibracao aceita" "M2.m02_sem_calibracao_TC002" "$TMP/g8.sql"

# S1: o seed com morto 0 (a 1ª leitura do founder errada vira o número): o indisponível e o útil mudam.
trocaP "$TMP/s1.sql" "SELECT o.account, o.store_code, NULL, 1, o.ativa_desde, 350, 1, 'ml_maquina'" \
                     "SELECT o.account, o.store_code, NULL, 1, o.ativa_desde, 100, 1, 'ml_maquina'"
fals "S1 morto 100 em vez de 350" "ML.indisponivel_350 ML.util_1494_5 SD.morto_350" "$TMP/s1.sql"

# S2: o seed sobrepõe a calibração existente — a UNIQUE (máquina, WP, versão) aborta o apply (2ª defesa).
trocaP "$TMP/s2.sql" "   AND NOT EXISTS (SELECT 1 FROM public.tint_canister_conversao c
                    WHERE c.account = o.account AND c.store_code = o.store_code);" ";"
fals "S2 seed sobrepoe calibracao" "NEG.seed_apply" "$TMP/s2.sql"

# S3: o seed semeia origem desativada.
trocaP "$TMP/s3.sql" " WHERE o.desativada_em IS NULL
   AND NOT EXISTS (SELECT 1 FROM public.tint_canister_conversao c
                    WHERE c.account = o.account AND c.store_code = o.store_code);" \
  " WHERE NOT EXISTS (SELECT 1 FROM public.tint_canister_conversao c
                    WHERE c.account = o.account AND c.store_code = o.store_code);"
fals "S3 seed semeia origem desativada" "NEG.seed_desativada" "$TMP/s3.sql"

# K1: sem a CHECK de coerência fonte × altura.
trocaP "$TMP/k1.sql" "        (fonte = 'altura' AND altura_mm IS NOT NULL) OR (fonte = 'ml_maquina' AND altura_mm IS NULL));" \
                     "        fonte IN ('altura', 'ml_maquina'));"
fals "K1 CHECK de coerencia ausente" "CK.altura_sem_altura_23514 CK.ml_com_altura_23514" "$TMP/k1.sql"

# K2: sem a CHECK do modo.
trocaP "$TMP/k2.sql" "CHECK (modo IN ('altura', 'ml_maquina'))" "CHECK (modo IS NOT NULL)"
fals "K2 CHECK do modo ausente" "CK.modo_desconhecido_23514" "$TMP/k2.sql"

# NP: a PRE desarmada aplica por cima de corpo estranho.
trocaP "$TMP/np.sql" "  IF v_vivo IS NULL OR v_vivo NOT IN (" "  IF false AND v_vivo NOT IN ("
fals "NP PRE desarmada" "NEG.pre" "$TMP/np.sql"

# AC: sem a reemissão do ACL, o EXECUTE de anon e PUBLIC sobrevive — e a PÓS recusa o apply.
trocaP "$TMP/ac.sql" "REVOKE ALL ON FUNCTION public.tint_contagem_registrar(jsonb) FROM PUBLIC, anon;" ""
fals "AC ACL nao reemitido (a POS recusa)" "APPLY NEG.seed_apply" "$TMP/ac.sql"

# AD: idem, com a checagem de ACL da PÓS desarmada: os asserts de ACL ficam vermelhos.
trocaP "$TMP/ad.sql" "REVOKE ALL ON FUNCTION public.tint_contagem_registrar(jsonb) FROM PUBLIC, anon;" "" \
  "    RAISE EXCEPTION 'POS FALHOU: ACL de tint_contagem_registrar (anon ou PUBLIC executa, ou authenticated não)';" \
  "    NULL;"
fals "AD ACL nao reemitido, POS desarmada" "SD.anon_sem_execute SD.public_sem_execute" "$TMP/ad.sql"

# PA: a RPC quebra em RUNTIME só no ramo ml (CREATE passa: PL/pgSQL é late-bound); a PÓS ARMADA a executa e recusa.
trocaS "$TMP/pa.sql" "          VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', 'ml_maquina', NULL, v_conv.id, v_ml);" \
                     "          VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', 'ml_maquina', NULL, v_conv.id_que_nao_existe, v_ml);"
fals "PA RPC quebrada em runtime (a POS executa)" "APPLY" "$TMP/pa.sql"

# PE: o cenário da PÓS não é desfeito (a contagem sintética ficaria na prod); a PÓS confere e recusa.
trocaP "$TMP/pe.sql" "    RAISE EXCEPTION USING ERRCODE = 'TPOS0', MESSAGE = 'PÓS: desfaz o cenário de contagem';
" ""
fals "PE cenario da POS nao desfeito" "APPLY" "$TMP/pe.sql"

# PM: a RPC grava a leitura em ml com outro número (o estimador some com ela); a PÓS ARMADA confere e recusa.
trocaS "$TMP/pm.sql" "          VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', 'ml_maquina', NULL, v_conv.id, v_ml);" \
                     "          VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', 'ml_maquina', NULL, v_conv.id, 0);"
fals "PM leitura gravada errada (a POS confere)" "APPLY" "$TMP/pm.sql"

NFALS=19
echo ""
echo "SABOTAGENS: $VERM vermelhas / $FALSOS falhas"
if [ "$FALSOS" -ne 0 ]; then
  echo "✗ $FALSOS falsificação(ões) NÃO produziram o vermelho exato — algum assert não tem dente (ou morde demais)"
  exit 1
fi
if [ -n "${FALS_SO:-}" ]; then
  echo "⚠️  rodada PARCIAL (FALS_SO=$FALS_SO): $VERM vermelhas — não vale como evidência"
  exit 3
fi
if [ "$VERM" -ne "$NFALS" ]; then
  echo "✗ esperava $NFALS sabotagens, rodaram $VERM"
  exit 1
fi
echo "✅ PROVA OK — controle verde ($NTOT asserts) + $VERM falsificações com vermelho exato · locale=$LOC"
