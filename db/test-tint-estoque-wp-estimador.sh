#!/usr/bin/env bash
# test-tint-estoque-wp-estimador.sh — prova PG17 da migration 20261205110000_tint_estoque_wp_estimador.sql
# (giro de corante, Fase 2, PR 2: contagem, recarga, livro de entradas FIFO por WP e o total estimado de cada WP).
#
# Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §4, §5, §6, §11 (PR 2).
#
# Snapshot VIVO + a migration-base do consumo (20261028100000) no template; a migration sob prova é a REAL, aplicada
# por suíte. Relógio fixo T0 = 2026-11-20 00:00 SP (passado: a RPC recusa contado_em no futuro do relógio real).
# Cada cenário roda num banco próprio, clonado do template.
#
#   db/test-tint-estoque-wp-estimador.sh               → controle; imprime `PASS=<n>  FAIL=<m>`
#   db/test-tint-estoque-wp-estimador.sh --falsificar  → controle + sabotagens NA MESMA invocação
#   HARNESS_LOCALE=pt_BR.UTF-8 db/test-tint-estoque-wp-estimador.sh   → o mesmo no outro locale
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper e versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"   # exporta PGBIN — fail-CLOSED, confere a major POSITIVAMENTE
PORT="${PGPORT_TEST:-${PORT:-5483}}"
MODO=normal
case "${1:-}" in
  --falsificar) MODO=falsificar ;;
  "") ;;
  *) echo "uso: $0 [--falsificar]"; exit 2 ;;
esac
LOC="${HARNESS_LOCALE:-C}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-estwp.XXXXXX")"
SOCK="$(mktemp -d /tmp/pgs.XXXXXX)"   # socket curto: o limite do Unix-domain socket é 103 bytes
DATA="$TMP/data"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
BASE="$REPO_ROOT/supabase/migrations/20261028100000_tint_consumo_corante.sql"
MIG="$REPO_ROOT/supabase/migrations/20261205110000_tint_estoque_wp_estimador.sql"
export LC_ALL=C LANG=C

[ -f "$SNAP" ] || { echo "INFRA: snapshot ausente: $SNAP"; exit 1; }
[ -f "$BASE" ] || { echo "migration-base ausente: $BASE"; exit 1; }
[ -f "$MIG" ] || { echo "migration ausente: $MIG"; exit 1; }

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP" "$SOCK"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c lc_messages=$LOC -c fsync=off -c full_page_writes=off -c synchronous_commit=off -c jit=off" \
  -l "$TMP/pg.log" -w start >/dev/null
PA() { PGOPTIONS="-c client_min_messages=warning" "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -v ON_ERROR_STOP=1 "$@"; }
echo "PG: $("$PGBIN/postgres" --version) · locale=$LOC"

# ── template: stubs + prelude + snapshot + grants do Supabase + base do consumo + instrumentação ─────────────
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
-- pg_cron não roda no PG local: stubs com a mesma assinatura, gravando em cron.job (a migration-base agenda o tick).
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

T0 -q <<'SQL' >/dev/null
-- Os helpers SQL citam objetos da migration sob prova (só existe depois): sem validar o corpo agora.
SET check_function_bodies = off;
CREATE TABLE _t_res (ord serial, nome text NOT NULL, ok boolean NOT NULL, detalhe text);
GRANT ALL ON _t_res TO PUBLIC;
GRANT ALL ON SEQUENCE _t_res_ord_seq TO PUBLIC;
CREATE FUNCTION _t_assert(p_nome text, p_ok boolean, p_detalhe text DEFAULT '')
RETURNS void LANGUAGE sql AS $$ INSERT INTO _t_res (nome, ok, detalhe) VALUES (p_nome, COALESCE(p_ok, false), p_detalhe) $$;
-- Igualdade numérica com detalhe legível (NULL nunca é igual).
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
  WHEN SQLSTATE 'TC001' THEN RETURN 'TC001';
  WHEN SQLSTATE 'TC002' THEN RETURN 'TC002';
  WHEN SQLSTATE 'TC003' THEN RETURN 'TC003';
  WHEN SQLSTATE 'TC004' THEN RETURN 'TC004';
  WHEN insufficient_privilege THEN RETURN '42501';
END $$;
GRANT EXECUTE ON FUNCTION _t_sqlstate(text), _t_assert(text, boolean, text) TO PUBLIC;

-- Relógio dos cenários.
CREATE FUNCTION _t0() RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$ SELECT timestamptz '2026-11-20 00:00:00-03' $$;

-- Usuários: staff (employee) e cliente.
INSERT INTO auth.users (id) VALUES ('00000000-0000-0000-0000-0000000000e1'), ('00000000-0000-0000-0000-0000000000c1');
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-0000-0000-0000000000e1', 'employee'), ('00000000-0000-0000-0000-0000000000c1', 'customer');

-- Catálogo: WP01 (QT+GL), WP08 (QT+GL), WP69 (QT+GL), WP02 (só QT, sem equivalência: cai na definição 810 ml).
INSERT INTO public.warehouses (id, code, name) VALUES
  ('0b000000-0000-0000-0000-000000000001', 'OB', 'Oben'), ('0c000000-0000-0000-0000-000000000001', 'CC', 'Colacor');
INSERT INTO public.omie_products (id, omie_codigo_produto, codigo, descricao, account) VALUES
  ('10000000-0000-0000-0000-000000000001', 1001, 'P1001', 'WP01.3900QT CONCENTRADO PRETO', 'oben'),
  ('10000000-0000-0000-0000-000000000002', 1002, 'P1002', 'WP01.3900GL CONCENTRADO PRETO', 'oben'),
  ('10000000-0000-0000-0000-000000000003', 8001, 'P8001', 'WP08.3900QT CONCENTRADO ALARANJADO', 'oben'),
  ('10000000-0000-0000-0000-000000000004', 8002, 'P8002', 'WP08.3900GL CONCENTRADO ALARANJADO', 'oben'),
  ('10000000-0000-0000-0000-000000000005', 6901, 'P6901', 'WP69.3900QT CONCENTRADO', 'oben'),
  ('10000000-0000-0000-0000-000000000006', 6902, 'P6902', 'WP69.3900GL CONCENTRADO', 'oben'),
  ('10000000-0000-0000-0000-000000000007', 201, 'P0201', 'WP02.3900QT CONCENTRADO BRANCO', 'oben');
INSERT INTO public.tint_corantes (id, account, id_corante_sayersystem, descricao, volume_total_ml, omie_product_id) VALUES
  ('a0000000-0000-0000-0000-000000000001', 'oben', '1', 'WP01', 810, '10000000-0000-0000-0000-000000000001'),
  ('a0000000-0000-0000-0000-000000000008', 'oben', '8', 'WP08', 810, '10000000-0000-0000-0000-000000000003'),
  ('a0000000-0000-0000-0000-000000000069', 'oben', '69', 'WP69', 810, '10000000-0000-0000-0000-000000000005'),
  ('a0000000-0000-0000-0000-000000000002', 'oben', '2', 'WP02', 810, '10000000-0000-0000-0000-000000000007');
INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, unidade_base, fator_para_base,
                                               unidades_omie_por_embalagem, ativo) VALUES
  ('oben', 'b0000000-0000-0000-0000-000000000001', '1001', 'QT', 1, 0.81, true),
  ('oben', 'b0000000-0000-0000-0000-000000000001', '1002', 'QT', 4, 3.24, true),
  ('oben', 'b0000000-0000-0000-0000-000000000008', '8001', 'QT', 1, 0.81, true),
  ('oben', 'b0000000-0000-0000-0000-000000000008', '8002', 'QT', 4, 3.24, true),
  ('oben', 'b0000000-0000-0000-0000-000000000069', '6901', 'QT', 1, 0.81, true),
  ('oben', 'b0000000-0000-0000-0000-000000000069', '6902', 'QT', 4, 3.24, true);

-- Helpers (plpgsql é late-bound: as tabelas da migration só existem depois dela).
CREATE FUNCTION _t_wp(p text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p WHEN 'WP01' THEN 'a0000000-0000-0000-0000-000000000001'::uuid
                WHEN 'WP08' THEN 'a0000000-0000-0000-0000-000000000008'::uuid
                WHEN 'WP69' THEN 'a0000000-0000-0000-0000-000000000069'::uuid
                WHEN 'WP02' THEN 'a0000000-0000-0000-0000-000000000002'::uuid END $$;
-- Tabela do canister da M01 (modelo único): 0 mm → 0 ml, 100 → 1000, 200 → 2000; volume morto 150; resolução 25.
CREATE FUNCTION _t_canister() RETURNS void LANGUAGE plpgsql AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde, volume_morto_ml, resolucao_ml)
  VALUES ('oben', 'M01', NULL, 1, '2026-01-01', 150, 25) RETURNING id INTO v;
  INSERT INTO tint_canister_conversao_ponto (conversao_id, altura_mm, ml) VALUES (v, 0, 0), (v, 100, 1000), (v, 200, 2000);
END $$;
-- Extração completa (cobertura) da M01.
CREATE FUNCTION _t_ext(p_desde timestamptz, p_ate timestamptz, p_completa boolean DEFAULT true, p_store text DEFAULT 'M01')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
  VALUES (v, 'oben', p_store, 'incremental', p_desde, p_ate, p_ate, p_ate + interval '30 minutes');
  INSERT INTO tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate, consultado_em,
                                      total_lotes, criada_em, completa_em)
  VALUES (v, 'oben', p_store, 'incremental', p_desde, p_ate, p_ate, 1, p_ate, CASE WHEN p_completa THEN p_ate END);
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
-- Pedido do app com um item (qtde em embalagens).
CREATE FUNCTION _t_pedido(p_sku text, p_qtde numeric, p_status text, p_enviado timestamptz) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO pedido_compra_sugerido (empresa, status, data_ciclo, horario_disparo_real)
  VALUES ('OBEN', p_status, (p_enviado AT TIME ZONE 'America/Sao_Paulo')::date, p_enviado) RETURNING id INTO v;
  INSERT INTO pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final) VALUES (v, p_sku, p_qtde, p_qtde);
  RETURN v;
END $$;
-- NF recebida no app com um item de WP (litros), no depósito OB.
CREATE FUNCTION _t_nf(p_sku bigint, p_litros numeric, p_status text, p_criada timestamptz, p_efetivada timestamptz,
                      p_unidade text DEFAULT 'L', p_wh text DEFAULT 'OB') RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v uuid; vi uuid := gen_random_uuid();
BEGIN
  INSERT INTO nfe_recebimentos (warehouse_id, numero_nfe, chave_acesso, cnpj_emitente, data_emissao, status, efetivado_at, created_at)
  VALUES ((SELECT id FROM warehouses WHERE code = p_wh), left(md5(random()::text), 9), md5(random()::text), '1',
          (p_criada AT TIME ZONE 'America/Sao_Paulo')::date, p_status, p_efetivada, p_criada) RETURNING id INTO v;
  INSERT INTO nfe_recebimento_itens (id, nfe_recebimento_id, sequencia, descricao, unidade_nfe, quantidade_nfe, quantidade_esperada, produto_omie_id)
  VALUES (vi, v, 1, 'WP', p_unidade, p_litros, 0, p_sku);
  RETURN vi;
END $$;
-- Contagem pela RPC, como o staff. p_canister NULL = sem leitura (para provar a recusa).
CREATE FUNCTION _t_contar(p_client text, p_em timestamptz, p_wp text, p_qt int, p_gl int, p_sobra int, p_altura numeric,
                          p_cqt int DEFAULT NULL, p_cgl int DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', true);
  RETURN tint_contagem_registrar(jsonb_build_object(
    'client_uuid', p_client, 'empresa', 'OBEN', 'contado_em', p_em,
    'itens', jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
      'tint_corante_id', _t_wp(p_wp), 'latas_qt', p_qt, 'latas_gl', p_gl, 'sobra_quartos', p_sobra,
      'chegou_qt', p_cqt, 'chegou_gl', p_cgl,
      'canisters', CASE WHEN p_altura IS NULL THEN '[]'::jsonb
                        ELSE jsonb_build_array(jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', p_altura)) END)))));
END $$;
CREATE FUNCTION _t_recarga(p_client text, p_em timestamptz, p_wp text, p_origem text, p_latas int, p_ml numeric)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', true);
  RETURN tint_recarga_registrar(jsonb_build_object(
    'client_uuid', p_client, 'empresa', 'OBEN', 'tint_corante_id', _t_wp(p_wp), 'account', 'oben', 'store_code', 'M01',
    'origem', p_origem, 'latas', p_latas, 'ml_despejado', p_ml, 'registrada_em', p_em));
END $$;
-- Uma coluna do estimador (texto) para o WP no instante.
CREATE FUNCTION _t_e(p_wp text, p_em timestamptz, p_col text) RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(e) ->> p_col FROM tint_estoque_wp_estimado_em('OBEN', p_em) e WHERE e.wp_codigo = p_wp $$;
CREATE FUNCTION _t_en(p_wp text, p_em timestamptz, p_col text) RETURNS numeric LANGUAGE sql AS $$ SELECT _t_e(p_wp, p_em, p_col)::numeric $$;
CREATE FUNCTION _t_l(p_wp text, p_em timestamptz, p_col text) RETURNS numeric LANGUAGE sql AS $$
  SELECT (to_jsonb(l) ->> p_col)::numeric FROM tint_entrada_wp_em('OBEN', p_em) l WHERE l.wp_codigo = p_wp $$;
-- Invariante do livro: max(pedido, nf) = incorporado + a_caminho + vencido, para todo WP.
CREATE FUNCTION _t_invariante(p_nome text, p_em timestamptz) RETURNS void LANGUAGE sql AS $$
  SELECT _t_assert(p_nome, bool_and(abs(greatest(l.pedido_ml, l.nf_ml) - l.incorporado_ml - l.a_caminho_ml - l.vencido_ml) < 0.001),
                   string_agg(l.wp_codigo || ':' || greatest(l.pedido_ml, l.nf_ml) || '≠' || (l.incorporado_ml + l.a_caminho_ml + l.vencido_ml), ' '))
    FROM tint_entrada_wp_em('OBEN', p_em) l $$;
-- Cenário padrão: canister cadastrado e M01 coberta de 01/08 até T0.
CREATE FUNCTION _t_base() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM _t_canister();
  PERFORM _t_ext('2026-08-01 00:00-03', _t0());
END $$;
SQL

# ═════════════════════════════ CENÁRIOS ═════════════════════════════
# R1 — recarga do §11: 2 QT lacradas, canister vazio; recarga de 1 QT; dose de 200 ml; reenvio da recarga.
cen_R1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000001', _t0() - interval '2 days', 'WP01', 2, 0, 0, 0);
CREATE TEMP TABLE r AS SELECT _t_recarga('22222222-0000-0000-0000-000000000001', _t0() - interval '1 day', 'WP01', 'lata_qt', 1, 810) AS v1;
SELECT _t_dose('WP01', _t0() - interval '12 hours', 200);
UPDATE r SET v1 = v1;
ALTER TABLE r ADD COLUMN v2 jsonb;
UPDATE r SET v2 = _t_recarga('22222222-0000-0000-0000-000000000001', _t0() - interval '1 day', 'WP01', 'lata_qt', 1, 810);
SELECT _t_assert('R1.reenvio_mesmo_retorno', (SELECT v1 = v2 AND v1 ? 'recarga_id' FROM r), (SELECT v1::text || ' / ' || v2::text FROM r));
SELECT _t_eq('R1.uma_linha_recarga', (SELECT count(*) FROM tint_recarga), 1);
SELECT _t_eq('R1.lacrado_810', _t_en('WP01', _t0(), 'lacrado_ml'), 810);
SELECT _t_eq('R1.canister_610', _t_en('WP01', _t0(), 'canister_ml'), 610);
SELECT _t_eq('R1.sobra_0', _t_en('WP01', _t0(), 'sobra_ml'), 0);
SELECT _t_eq('R1.total_1420', _t_en('WP01', _t0(), 'total_ml'), 1420);
SELECT _t_eq('R1.indisponivel_150', _t_en('WP01', _t0(), 'indisponivel_ml'), 150);
SELECT _t_eqt('R1.estado_ok', _t_e('WP01', _t0(), 'estado'), 'ok');
SELECT _t_eqt('R1.outro_conteudo_TC004',
  _t_sqlstate($q$SELECT _t_recarga('22222222-0000-0000-0000-000000000001', _t0() - interval '1 day', 'WP01', 'lata_qt', 1, 800)$q$), 'TC004');
SELECT _t_eqt('R1.sobra_com_latas_TC003',
  _t_sqlstate($q$SELECT _t_recarga('22222222-0000-0000-0000-000000000009', _t0() - interval '1 day', 'WP01', 'sobra', 1, 100)$q$), 'TC003');
SQL
}

# R2 — reenvio CONCORRENTE da recarga: a 1ª sessão segura a transação; a 2ª espera e devolve o mesmo retorno.
cen_R2() {
  local db=$1
  PA -d "$db" -q -c "SELECT _t_base(); SELECT _t_contar('11111111-0000-0000-0000-000000000002', _t0() - interval '2 days', 'WP01', 2, 0, 0, 0);" >/dev/null
  local Q="SELECT _t_recarga('22222222-0000-0000-0000-000000000002', _t0() - interval '1 day', 'WP01', 'lata_qt', 1, 810)"
  PA -d "$db" -tA -c "BEGIN" -c "$Q" -c "SELECT pg_sleep(1.5)" -c "COMMIT" > "$TMP/$db.a" 2>&1 &
  local pid=$!
  sleep 0.5
  PA -d "$db" -tA -c "$Q" > "$TMP/$db.b" 2>&1
  wait "$pid"
  local a b
  a="$(grep -m1 recarga_id "$TMP/$db.a" || true)"
  b="$(grep -m1 recarga_id "$TMP/$db.b" || true)"
  PA -d "$db" -q -v a="$a" -v b="$b" <<'SQL'
SELECT _t_assert('R2.concorrente_mesmo_retorno', :'a' <> '' AND :'a' = :'b', :'a' || ' / ' || :'b');
SELECT _t_eq('R2.concorrente_uma_linha', (SELECT count(*) FROM tint_recarga), 1);
SELECT _t_eq('R2.concorrente_lacrado_810', _t_en('WP01', _t0(), 'lacrado_ml'), 810);
SQL
}

# G1 — GL aberto parcial: despeja 1.000 ml (2.240 na sobra) e depois 500 ml da sobra. O total não muda.
cen_G1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
-- A leitura em T0−36h só vê extração COMPLETA até ali: uma que fecha em T0−2d (o resto do trecho é projetado a 0 ml/dia).
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '2 days');
SELECT _t_contar('11111111-0000-0000-0000-000000000003', _t0() - interval '3 days', 'WP08', 0, 1, 0, 0);
SELECT _t_recarga('22222222-0000-0000-0000-000000000003', _t0() - interval '2 days', 'WP08', 'lata_gl', 1, 1000);
SELECT _t_eq('G1.lacrado_0', _t_en('WP08', _t0() - interval '36 hours', 'lacrado_ml'), 0);
SELECT _t_eq('G1.sobra_2240', _t_en('WP08', _t0() - interval '36 hours', 'sobra_ml'), 2240);
SELECT _t_eq('G1.canister_1000', _t_en('WP08', _t0() - interval '36 hours', 'canister_ml'), 1000);
SELECT _t_recarga('22222222-0000-0000-0000-000000000004', _t0() - interval '1 day', 'WP08', 'sobra', 0, 500);
SELECT _t_eq('G1.sobra_1740', _t_en('WP08', _t0(), 'sobra_ml'), 1740);
SELECT _t_eq('G1.canister_1500', _t_en('WP08', _t0(), 'canister_ml'), 1500);
SELECT _t_eq('G1.total_3240', _t_en('WP08', _t0(), 'total_ml'), 3240);
SELECT _t_eq('G1.util_3090', _t_en('WP08', _t0(), 'total_util_ml'), 3090);
SQL
}

# G2 — volume morto contado uma vez: canister abaixo do volume morto (indisponível = líquido presente) e vazio.
cen_G2() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000004', _t0() - interval '1 day', 'WP69', 1, 0, 0, 10);
SELECT _t_contar('11111111-0000-0000-0000-000000000005', _t0() - interval '1 day', 'WP02', 1, 0, 0, 0);
SELECT _t_eq('G2.leitura_10mm_100ml', _t_en('WP69', _t0(), 'canister_ml'), 100);
SELECT _t_eq('G2.indisponivel_liquido_presente', _t_en('WP69', _t0(), 'indisponivel_ml'), 100);
SELECT _t_eq('G2.util_810', _t_en('WP69', _t0(), 'total_util_ml'), 810);
SELECT _t_eq('G2.vazio_indisponivel_0', _t_en('WP02', _t0(), 'indisponivel_ml'), 0);
SELECT _t_eq('G2.vazio_util_810', _t_en('WP02', _t0(), 'total_util_ml'), 810);
SELECT _t_eqt('G2.estado_ok', _t_e('WP69', _t0(), 'estado'), 'ok');
SQL
}

# L1 — contraexemplo 1: NF avulsa (sem pedido) efetivada depois da contagem entra uma vez.
cen_L1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000006', _t0() - interval '10 days', 'WP08', 0, 0, 0, 0);
SELECT _t_nf(8001, 2.43, 'efetivado', _t0() - interval '3 days', _t0() - interval '2 days');
SELECT _t_eq('L1.entradas_2430', _t_en('WP08', _t0(), 'entradas_ml'), 2430);
SELECT _t_eq('L1.a_caminho_0', _t_en('WP08', _t0(), 'a_caminho_ml'), 0);
SELECT _t_eq('L1.total_2430', _t_en('WP08', _t0(), 'total_ml'), 2430);
SELECT _t_invariante('L1.invariante', _t0());
SQL
}

# L2 — contraexemplo 2: pedido do app concluido_recebido + NF efetivada = 3,24 L uma vez (não 6,48).
cen_L2() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000007', _t0() - interval '10 days', 'WP08', 0, 0, 0, 0);
SELECT _t_pedido('8002', 1, 'concluido_recebido', _t0() - interval '5 days');
SELECT _t_eq('L2.antes_a_caminho_3240', _t_en('WP08', _t0() - interval '4 days', 'a_caminho_ml'), 3240);
SELECT _t_eq('L2.antes_entradas_0', _t_en('WP08', _t0() - interval '4 days', 'entradas_ml'), 0);
SELECT _t_nf(8002, 3.24, 'efetivado', _t0() - interval '3 days', _t0() - interval '2 days');
SELECT _t_eq('L2.depois_a_caminho_0', _t_en('WP08', _t0(), 'a_caminho_ml'), 0);
SELECT _t_eq('L2.depois_entradas_3240', _t_en('WP08', _t0(), 'entradas_ml'), 3240);
SELECT _t_invariante('L2.invariante', _t0());
SQL
}

# L3 — contraexemplo 3: NF sem pedido, pendente, vista na contagem, com outro pedido do mesmo WP a caminho.
cen_L3() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '8 days');
SELECT _t_nf(8001, 0.81, 'pendente', _t0() - interval '6 days', NULL);
-- Sem a resposta do "chegou" a RPC recusa (há a caminho); com mais do que o a caminho, também.
SELECT _t_eqt('L3.sem_resposta_TC003',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-0000000000a1', _t0() - interval '5 days', 'WP08', 1, 0, 0, 0)$q$), 'TC003');
SELECT _t_eqt('L3.acima_do_a_caminho_TC003',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-0000000000a2', _t0() - interval '5 days', 'WP08', 1, 0, 0, 0, 2, 0)$q$), 'TC003');
SELECT _t_contar('11111111-0000-0000-0000-000000000008', _t0() - interval '5 days', 'WP08', 1, 0, 0, 0, 1, 0);
SELECT _t_eq('L3.vista_aloca_na_nf', (SELECT sum(ml) FROM tint_contagem_entrada_vista), 810);
SELECT _t_eq('L3.depois_a_caminho_0', _t_en('WP08', _t0() - interval '4 days', 'a_caminho_ml'), 0);
SELECT _t_eq('L3.depois_entradas_0', _t_en('WP08', _t0() - interval '4 days', 'entradas_ml'), 0);
-- A NF do pedido chega depois e é efetivada: é lata NOVA (a da contagem era a avulsa) → entra uma vez.
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '2 days', _t0() - interval '1 day');
SELECT _t_eq('L3.nf_do_pedido_entra', _t_en('WP08', _t0(), 'entradas_ml'), 810);
SELECT _t_eq('L3.nf_do_pedido_a_caminho_0', _t_en('WP08', _t0(), 'a_caminho_ml'), 0);
SELECT _t_eq('L3.total_1620', _t_en('WP08', _t0(), 'total_ml'), 1620);
SELECT _t_invariante('L3.invariante', _t0());
SQL
}

# L4 — pedido confirmado sem NF na contagem; a NF dele chega depois e é absorvida (não conta 2×).
#      Entrega parcial e pedido vencido (30 d sem NF) no mesmo livro.
cen_L4() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_pedido('1001', 4, 'disparado', _t0() - interval '9 days');
SELECT _t_contar('11111111-0000-0000-0000-000000000009', _t0() - interval '5 days', 'WP01', 4, 0, 0, 0, 4, 0);
SELECT _t_eq('L4.chegou_pedido_3240', (SELECT chegou_pedido_ml FROM tint_contagem_item), 3240);
SELECT _t_nf(1001, 3.24, 'efetivado', _t0() - interval '3 days', _t0() - interval '2 days');
SELECT _t_eq('L4.nf_absorvida_entradas_0', _t_en('WP01', _t0(), 'entradas_ml'), 0);
SELECT _t_eq('L4.nf_absorvida_a_caminho_0', _t_en('WP01', _t0(), 'a_caminho_ml'), 0);
SELECT _t_invariante('L4.invariante', _t0());
-- WP08: pedido de 4 QT com NF de 3 QT efetivada → 1 QT segue a caminho.
SELECT _t_contar('11111111-0000-0000-0000-000000000010', _t0() - interval '20 days', 'WP08', 0, 0, 0, 0);
SELECT _t_pedido('8001', 4, 'disparado', _t0() - interval '10 days');
SELECT _t_nf(8001, 2.43, 'efetivado', _t0() - interval '6 days', _t0() - interval '5 days');
SELECT _t_eq('L4.parcial_a_caminho_810', _t_en('WP08', _t0(), 'a_caminho_ml'), 810);
SELECT _t_eq('L4.parcial_entradas_2430', _t_en('WP08', _t0(), 'entradas_ml'), 2430);
-- WP69: pedido de 1 QT há 31 dias sem NF → sai do a caminho (vencido), com alerta.
SELECT _t_contar('11111111-0000-0000-0000-000000000011', _t0() - interval '40 days', 'WP69', 0, 0, 0, 0);
SELECT _t_pedido('6901', 1, 'disparado', _t0() - interval '31 days');
SELECT _t_eq('L4.vencido_a_caminho_0', _t_en('WP69', _t0(), 'a_caminho_ml'), 0);
SELECT _t_eq('L4.vencido_810', _t_en('WP69', _t0(), 'vencido_ml'), 810);
SELECT _t_assert('L4.vencido_alerta', _t_e('WP69', _t0(), 'motivos') LIKE '%pedido_sem_nf%', _t_e('WP69', _t0(), 'motivos'));
SELECT _t_eqt('L4.contagem_40d_vencida', _t_e('WP69', _t0(), 'estado'), 'vencida');
SELECT _t_invariante('L4.invariante_todos', _t0());
SQL
}

# P1 — lacuna interna de cobertura projetada; lote atrasado substitui a projeção; lacuna ≥ 4 d vira `projetada`.
#      Taxa: 100 ml/dia (uma dose ao meio-dia de cada dia coberto). Dose de um trecho NÃO coberto não conta.
cen_P1() { PA -d "$1" -q <<'SQL'
SELECT _t_canister();
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '10 days');
SELECT _t_ext(_t0() - interval '8 days', _t0());
SELECT _t_dose('WP01', d + interval '12 hours', 100)
  FROM generate_series(timestamptz '2026-08-01 00:00-03', _t0() - interval '1 day', interval '1 day') d
 WHERE d + interval '12 hours' < _t0() - interval '10 days' OR d + interval '12 hours' >= _t0() - interval '8 days';
SELECT _t_dose('WP01', _t0() - interval '9 days', 999);   -- extração incompleta: fora da cobertura
SELECT _t_contar('11111111-0000-0000-0000-000000000012', _t0() - interval '15 days', 'WP01', 0, 0, 0, 200);
-- (c, T0]: cobertos 5 + 8 dias = 13 doses de 100; projetado 2 dias × 100.
SELECT _t_eq('P1.dosado_1300', _t_en('WP01', _t0(), 'dosado_ml'), 1300);
SELECT _t_eq('P1.projetado_200', _t_en('WP01', _t0(), 'projetado_ml'), 200);
SELECT _t_eq('P1.canister_500', _t_en('WP01', _t0(), 'canister_ml'), 500);
SELECT _t_eqt('P1.lacuna_2d_ok', _t_e('WP01', _t0(), 'estado'), 'ok');
-- O lote atrasado chega: a dose real substitui a projeção do trecho.
SELECT _t_ext(_t0() - interval '10 days', _t0() - interval '8 days');
SELECT _t_dose('WP01', _t0() - interval '10 days' + interval '12 hours', 100);
SELECT _t_dose('WP01', _t0() - interval '9 days' + interval '12 hours', 100);
SELECT _t_eq('P1.lote_atrasado_projetado_0', _t_en('WP01', _t0(), 'projetado_ml'), 0);
SELECT _t_eq('P1.lote_atrasado_dosado', _t_en('WP01', _t0(), 'dosado_ml'), 1300 + 999 + 200);
SQL
}

# P2 — lacuna de 5 dias na ponta (feed parado): projetada com a taxa da origem; estado `projetada`; demanda ≠ 0.
cen_P2() { PA -d "$1" -q <<'SQL'
SELECT _t_canister();
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '5 days');
SELECT _t_dose('WP01', d + interval '12 hours', 100)
  FROM generate_series(timestamptz '2026-08-01 00:00-03', _t0() - interval '6 days', interval '1 day') d;
SELECT _t_contar('11111111-0000-0000-0000-000000000013', _t0() - interval '7 days', 'WP01', 0, 0, 0, 200);
SELECT _t_eq('P2.projetado_500', _t_en('WP01', _t0(), 'projetado_ml'), 500);
SELECT _t_eqt('P2.estado_projetada', _t_e('WP01', _t0(), 'estado'), 'projetada');
SQL
}

# C1 — leitura fora da tabela, tabela ausente, canister faltando, NF em outra unidade, negativo e sem contagem.
cen_C1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_eqt('C1.fora_da_tabela_TC001', _t_sqlstate($q$SELECT * FROM tint_canister_ml('oben', 'M01', _t_wp('WP01'), 250, _t0())$q$), 'TC001');
SELECT _t_eqt('C1.contagem_fora_TC001',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-0000000000b1', _t0() - interval '1 day', 'WP01', 1, 0, 0, 201)$q$), 'TC001');
SELECT _t_eqt('C1.tabela_ausente_TC002', _t_sqlstate($q$SELECT * FROM tint_canister_ml('oben', 'M99', _t_wp('WP01'), 50, _t0())$q$), 'TC002');
SELECT _t_eqt('C1.sem_canister_TC003',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-0000000000b2', _t0() - interval '1 day', 'WP01', 1, 0, 0, NULL)$q$), 'TC003');
SELECT _t_eq('C1.recusa_nao_grava', (SELECT count(*) FROM tint_contagem), 0);
SELECT _t_eq('C1.interpola_150mm', (SELECT ml FROM tint_canister_ml('oben', 'M01', _t_wp('WP01'), 150, _t0())), 1500);
-- NF de WP em outra unidade: litros desconhecidos → desconhecido.
SELECT _t_contar('11111111-0000-0000-0000-000000000014', _t0() - interval '3 days', 'WP08', 1, 0, 0, 0);
SELECT _t_nf(8001, 1, 'efetivado', _t0() - interval '2 days', _t0() - interval '1 day', 'UN');
SELECT _t_eqt('C1.unidade_desconhecido', _t_e('WP08', _t0(), 'estado'), 'desconhecido');
-- Negativo: 1 QT contado, 2.000 ml dosados depois.
SELECT _t_contar('11111111-0000-0000-0000-000000000015', _t0() - interval '3 days', 'WP69', 1, 0, 0, 0);
SELECT _t_dose('WP69', _t0() - interval '1 day', 2000);
SELECT _t_eqt('C1.negativo', _t_e('WP69', _t0(), 'estado'), 'negativo');
SELECT _t_eqt('C1.sem_contagem', _t_e('WP02', _t0(), 'estado'), 'sem_contagem');
SELECT _t_assert('C1.sem_contagem_total_null', _t_e('WP02', _t0(), 'total_ml') IS NULL, COALESCE(_t_e('WP02', _t0(), 'total_ml'), 'NULL'));
-- Reenvio da contagem: mesmo retorno; outro conteúdo com o mesmo client_uuid: TC004.
SELECT _t_assert('C1.contagem_reenvio',
  _t_contar('11111111-0000-0000-0000-000000000015', _t0() - interval '3 days', 'WP69', 1, 0, 0, 0)
  = (SELECT resultado FROM tint_contagem WHERE client_uuid = '11111111-0000-0000-0000-000000000015'), '');
SELECT _t_eqt('C1.contagem_outro_conteudo_TC004',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-000000000015', _t0() - interval '3 days', 'WP69', 2, 0, 0, 0)$q$), 'TC004');
SQL
}

# A1 — gates e ACL: cliente recusado; anon sem EXECUTE; authenticated não escreve direto; RLS; INVOKER = mesmo número.
cen_A1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000016', _t0() - interval '2 days', 'WP01', 2, 0, 0, 50);
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', false);
SELECT _t_eqt('A1.cliente_contagem_42501',
  _t_sqlstate($q$SELECT tint_contagem_registrar(jsonb_build_object('client_uuid', gen_random_uuid(), 'empresa', 'OBEN', 'contado_em', _t0(), 'itens', '[]'::jsonb))$q$), '42501');
SELECT _t_eqt('A1.cliente_recarga_42501',
  _t_sqlstate($q$SELECT tint_recarga_registrar(jsonb_build_object('client_uuid', gen_random_uuid()))$q$), '42501');
SELECT _t_assert('A1.anon_sem_execute',
  NOT has_function_privilege('anon', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.tint_recarga_registrar(jsonb)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.tint_estoque_wp_estimado_em(text,timestamptz)', 'EXECUTE'), '');
SELECT _t_assert('A1.public_sem_execute',
  NOT has_function_privilege('public', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE'), '');
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
SET ROLE authenticated;
SELECT _t_eqt('A1.insert_direto_42501',
  _t_sqlstate($q$INSERT INTO tint_recarga (client_uuid, empresa, tint_corante_id, account, store_code, origem, latas, ml_despejado, registrada_em, registrada_por, payload_md5, resultado) VALUES (gen_random_uuid(), 'OBEN', _t_wp('WP01'), 'oben', 'M01', 'sobra', 0, 1, now(), gen_random_uuid(), 'x', '{}')$q$), '42501');
SELECT _t_eq('A1.staff_ve_contagem', (SELECT count(*) FROM tint_contagem), 1);
CREATE TEMP TABLE e_auth AS SELECT * FROM tint_estoque_wp_estimado_em('OBEN', _t0());
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', false);
SET ROLE authenticated;
SELECT _t_eq('A1.cliente_nao_ve_contagem', (SELECT count(*) FROM tint_contagem), 0);
RESET ROLE;
SET ROLE service_role;
CREATE TEMP TABLE e_srv AS SELECT * FROM tint_estoque_wp_estimado_em('OBEN', _t0());
RESET ROLE;
SELECT _t_assert('A1.invoker_mesmo_numero',
  (SELECT count(*) FROM (SELECT wp_codigo, estado, total_ml, total_util_ml FROM e_auth
                         EXCEPT ALL SELECT wp_codigo, estado, total_ml, total_util_ml FROM e_srv) x) = 0
  AND (SELECT count(*) FROM (SELECT wp_codigo, estado, total_ml, total_util_ml FROM e_srv
                             EXCEPT ALL SELECT wp_codigo, estado, total_ml, total_util_ml FROM e_auth) x) = 0
  AND (SELECT total_ml FROM e_srv WHERE wp_codigo = 'WP01') = 2120, (SELECT string_agg(wp_codigo || '=' || COALESCE(total_ml::text, 'NULL'), ' ') FROM e_srv));
SQL
}

CENARIOS="R1 R2 G1 G2 L1 L2 L3 L4 P1 P2 C1 A1"
NESP=83   # nº EXATO de asserts: assert que some (cenário que parou no meio) é falha, não verde

# suite <migration> → imprime RES|nome|ok|detalhe de todos os asserts
suite() {
  local mig=$1 c db
  PA -q -d postgres -c "DROP DATABASE IF EXISTS tplm" -c "CREATE DATABASE tplm TEMPLATE tpl STRATEGY FILE_COPY" >/dev/null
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
  got="$(suite "$mig" | falhas_de)"
  if [ "$got" = "$esperado" ]; then
    echo "  ✓ $nome: vermelho EXATO [$got]"
    VERM=$((VERM + 1))
  else
    echo "  ✗ $nome: esperado [$esperado], veio [$got]"
    FALSOS=$((FALSOS + 1))
  fi
}
sabmig() {  # sabmig <arquivo-saida> <script-python> — falha se não mudou nada
  python3 -c "$2" "$MIG" "$1"
  if cmp -s "$MIG" "$1"; then echo "✗ sabotagem no-op — âncora sumiu da migration"; exit 1; fi
}
# Troca exata (falha se a âncora não existir uma vez só).
TROCA='import sys
src, dst, a, b = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
s = open(src).read()
assert s.count(a) == 1, ("ancora", s.count(a), a[:80])
open(dst, "w").write(s.replace(a, b))'
troca() { python3 -c "$TROCA" "$MIG" "$1" "$2" "$3"; cmp -s "$MIG" "$1" && { echo "✗ sabotagem no-op"; exit 1; }; return 0; }

echo "════ FALSIFICAÇÕES ════"
# F1: dedup da recarga desligada de forma que DUPLIQUE de fato (sem UNIQUE, sem a busca prévia, sem ON CONFLICT).
python3 - "$MIG" "$TMP/f1.sql" <<'PY'
import sys
s = open(sys.argv[1]).read()
for a, b in [
    ("  client_uuid     uuid NOT NULL UNIQUE,\n  empresa         text NOT NULL REFERENCES public.tint_estoque_deposito(empresa),\n  tint_corante_id uuid NOT NULL REFERENCES public.tint_corantes(id),\n  account",
     "  client_uuid     uuid NOT NULL,\n  empresa         text NOT NULL REFERENCES public.tint_estoque_deposito(empresa),\n  tint_corante_id uuid NOT NULL REFERENCES public.tint_corantes(id),\n  account"),
    ("  SELECT * INTO v_exist FROM public.tint_recarga r WHERE r.client_uuid = v_client;\n  IF FOUND THEN",
     "  SELECT * INTO v_exist FROM public.tint_recarga r WHERE r.client_uuid = v_client;\n  IF false THEN"),
    ("            v_ml, v_em, v_uid, v_md5, '{}'::jsonb)\n    ON CONFLICT (client_uuid) DO NOTHING\n    RETURNING id INTO v_id;",
     "            v_ml, v_em, v_uid, v_md5, '{}'::jsonb)\n    RETURNING id INTO v_id;"),
]:
    assert s.count(a) == 1, a[:60]
    s = s.replace(a, b)
open(sys.argv[2], "w").write(s)
PY
# (O total e o indisponível NÃO mudam: recarga duplicada continua sendo transferência interna — só a divisão erra.)
fals "F1 recarga sem deduplicação (reenvio grava de novo)" \
  "R1.canister_610 R1.lacrado_810 R1.outro_conteudo_TC004 R1.reenvio_mesmo_retorno R1.uma_linha_recarga R2.concorrente_lacrado_810 R2.concorrente_mesmo_retorno R2.concorrente_uma_linha" "$TMP/f1.sql"

# F2: sem a projeção do complemento (lacuna interna e ponta viram "zero dosado").
troca "$TMP/f2.sql" "        v_desc := tstzmultirange(v_jan) - v_cob;" "        v_desc := '{}'::tstzmultirange;"
fals "F2 sem projeção do trecho não coberto" \
  "P1.canister_500 P1.projetado_200 P2.estado_projetada P2.projetado_500" "$TMP/f2.sql"

# F3: dose contada mesmo fora da cobertura (soma com a projeção do mesmo trecho).
troca "$TMP/f3.sql" "           AND v_jan @> c.data_dosagem AND v_cob @> c.data_dosagem;" "           AND v_jan @> c.data_dosagem;"
# (A dose de 999 ml somada à projeção do mesmo trecho deixa o canister em −499 ml: o WP vira `negativo`.)
fals "F3 dose fora da cobertura conta" "P1.canister_500 P1.dosado_1300 P1.lacuna_2d_ok" "$TMP/f3.sql"

# F4: livro somando pedido e NF (sem o max): o pedido recebido conta 2×.
troca "$TMP/f4.sql" "  v_r := greatest(pedido_ml - nf_ml, 0);" "  v_r := pedido_ml;"
# (L3: com o a caminho dobrado, a resposta de 2 QT passa a ser aceita e grava; a contagem seguinte é recusada → EXEC.)
fals "F4 pedido + NF somados (6,48 L por 3,24 L)" \
  "L2.depois_a_caminho_0 L2.invariante L3.EXEC L3.acima_do_a_caminho_TC003 L4.invariante L4.invariante_todos L4.nf_absorvida_a_caminho_0 L4.parcial_a_caminho_810" "$TMP/f4.sql"

# F5: NF que chega depois de uma confirmação sem NF não é absorvida (a lata confirmada entra de novo).
troca "$TMP/f5.sql" "    absorvido_ml := least(greatest(v_pool - v_absorvido, 0), v_livre);" "    absorvido_ml := 0;"
fals "F5 sem absorção da NF de lata já confirmada" "L4.invariante L4.invariante_todos L4.nf_absorvida_entradas_0" "$TMP/f5.sql"

# F6: confirmação alocada sem prioridade das NFs pendentes (tudo vira pedido sem NF).
troca "$TMP/f6.sql" "       WHERE e.pendente_ml > 0" "       WHERE false"
# (Sem a alocação, a NF avulsa vista segue pendente e a confirmação vira pedido sem NF: a caminho e entradas erram.)
fals "F6 chegou sem alocar às NFs pendentes" \
  "L3.depois_a_caminho_0 L3.nf_do_pedido_a_caminho_0 L3.nf_do_pedido_entra L3.total_1620 L3.vista_aloca_na_nf" "$TMP/f6.sql"

# F7: volume morto subtraído inteiro (mesmo com o canister abaixo dele).
troca "$TMP/f7.sql" "      indisponivel_ml := indisponivel_ml + least(COALESCE(v_morto, 0), greatest(v_can, 0));" \
                    "      indisponivel_ml := indisponivel_ml + COALESCE(v_morto, 0);"
fals "F7 volume morto sem o min com o líquido presente" \
  "G2.indisponivel_liquido_presente G2.util_810 G2.vazio_indisponivel_0 G2.vazio_util_810 L4.contagem_40d_vencida" "$TMP/f7.sql"
# (L4: o WP69 contado zerado fica com útil −150 ml < −75 de tolerância → `negativo` em vez de `vencida`.)

# F8: leitura fora da faixa extrapolada em vez de recusada.
troca "$TMP/f8.sql" "  IF p_altura_mm IS NULL OR v_lo.altura_mm IS NULL OR v_hi.altura_mm IS NULL THEN" \
                    "  IF p_altura_mm IS NULL OR (v_lo.altura_mm IS NULL AND v_hi.altura_mm IS NULL) THEN"
# (201 mm passa a ser aceito: ml NULL na leitura → a contagem quebra no NOT NULL → EXEC.)
fals "F8 leitura fora da tabela aceita" "C1.EXEC C1.fora_da_tabela_TC001" "$TMP/f8.sql"

echo ""
echo "SABOTAGENS: $VERM vermelhas / $FALSOS falhas"
if [ "$FALSOS" -ne 0 ]; then
  echo "✗ $FALSOS falsificação(ões) NÃO produziram o vermelho exato — algum assert não tem dente (ou morde demais)"
  exit 1
fi
echo "✅ PROVA OK — controle verde ($NTOT asserts) + $VERM falsificações com vermelho exato · locale=$LOC"
