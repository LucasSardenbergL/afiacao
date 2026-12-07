#!/usr/bin/env bash
# test-tint-politica-wp-motor.sh — prova PG17 da migration 20261205160000_tint_politica_wp_motor.sql
# (giro de corante, Fase 2, PR 5: política WP, recálculo, decisão WP dentro do motor e veto no tick) e da corretiva
# pré-piloto 20261206180000_tint_politica_wp_pre_piloto.sql (alerta da política congelada, aceite/ligar só da versão
# mais nova, ligar recusa âncora no legado, gate do skus_piloto, service_role só lê, guarda de TRUNCATE), aplicada POR
# CIMA na mesma transação.
#
# Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §7, §8, §11 (PR 5).
#
# Template: snapshot VIVO + consumo (20261028100000) + estimador (20261205110000) + o motor de PROD (20261118120000,
# md5 48ae5fd…; o tick e a oportunidade do snapshot já são os de prod). A migration sob prova é a REAL, aplicada por
# suíte. O motor lê o relógio real (now()): todo seed é relativo a _t_hoje() = 00:00 de hoje em SP.
#
# Paridade (§11.5): o MESMO seed em dois bancos — um com o motor de prod (template), outro com a migration — e as linhas
# de negócio exportadas comparadas por EXCEPT ALL nos dois sentidos. Desligado: todos os SKUs idênticos. Piloto
# ligado: os SKUs fora do piloto idênticos; cabeçalho e mínimo de faturamento conferidos à parte.
#
#   db/test-tint-politica-wp-motor.sh               → controle; imprime `PASS=<n>  FAIL=<m>`
#   db/test-tint-politica-wp-motor.sh --falsificar  → controle + sabotagens NA MESMA invocação
#   HARNESS_LOCALE=pt_BR.UTF-8 db/test-tint-politica-wp-motor.sh   → o mesmo no outro locale
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091  # o gate roda sem -x; o helper e versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"   # exporta PGBIN — fail-CLOSED, confere a major POSITIVAMENTE
PORT="${PGPORT_TEST:-${PORT:-5488}}"
MODO=normal
case "${1:-}" in
  --falsificar) MODO=falsificar ;;
  "") ;;
  *) echo "uso: $0 [--falsificar]"; exit 2 ;;
esac
LOC="${HARNESS_LOCALE:-C}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-polwp.XXXXXX")"
SOCK="$(mktemp -d /tmp/pgs.XXXXXX)"   # socket curto: o limite do Unix-domain socket é 103 bytes
DATA="$TMP/data"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
BASE="$REPO_ROOT/supabase/migrations/20261028100000_tint_consumo_corante.sql"
EST="$REPO_ROOT/supabase/migrations/20261205110000_tint_estoque_wp_estimador.sql"
EST_COR="$REPO_ROOT/supabase/migrations/20261205180000_tint_estoque_wp_estimador_corretiva.sql"   # a corretiva roda POR CIMA
# e, por cima dela, o resto da pilha do estimador em prod: a A2 (#1802) e os P2 do Fable (20261207090000).
EST_A2="$REPO_ROOT/supabase/migrations/20261206200000_tint_estimador_m02_taxa_emprestada.sql"
EST_P2="$REPO_ROOT/supabase/migrations/20261207090000_tint_estimador_wp_p2s_fable.sql"
MOTOR_PROD="$REPO_ROOT/supabase/migrations/20261118120000_reposicao_acaminho_relogio_do_sync.sql"
MIG="$REPO_ROOT/supabase/migrations/20261205160000_tint_politica_wp_motor.sql"
COR="$REPO_ROOT/supabase/migrations/20261206180000_tint_politica_wp_pre_piloto.sql"   # a corretiva pré-piloto, por cima
export LC_ALL=C LANG=C

for f in "$SNAP" "$BASE" "$EST" "$EST_COR" "$EST_A2" "$EST_P2" "$MOTOR_PROD" "$MIG" "$COR"; do [ -f "$f" ] || { echo "INFRA: ausente: $f"; exit 1; }; done

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP" "$SOCK"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c lc_messages=$LOC -c fsync=off -c full_page_writes=off -c synchronous_commit=off -c jit=off" \
  -l "$TMP/pg.log" -w start >/dev/null
PA() { PGOPTIONS="-c client_min_messages=warning" "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -v ON_ERROR_STOP=1 "$@"; }
echo "PG: $("$PGBIN/postgres" --version) · locale=$LOC"

# ── template: stubs + prelude + snapshot + grants do Supabase + consumo + estimador + motor de prod ────────────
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
-- auth.role() como no Supabase (o stub devolve NULL): o papel vem do claim do JWT.
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT COALESCE(nullif(current_setting('request.jwt.claim.role', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role') $$;
-- pg_cron não roda no PG local: stubs com a mesma assinatura, gravando em cron.job.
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
T0 -q --single-transaction -f "$EST" >/dev/null
T0 -q --single-transaction -f "$EST_COR" >/dev/null
# O snapshot traz um motor ANTERIOR ao de prod: instala o corpo da 20261118 (o vivo em prod, md5 48ae5fd…) sem a TRAVA
# e a PRE dela (que recusam o motor do snapshot, com razão).
awk '/^CREATE OR REPLACE FUNCTION public\.gerar_pedidos_sugeridos_ciclo/{on=1} on{print} on && /^\$function\$;$/{exit}' \
  "$MOTOR_PROD" > "$TMP/motor-prod.sql"
# + a CAUDA dela (compra suspensa, logs do teto e do gate, colunas do item): o snapshot é anterior a esses objetos, e a
# paridade precisa do motor de prod com o que ele lê.
awk 'f{print} /^\$function\$;$/{f=1}' "$MOTOR_PROD" > "$TMP/motor-prod-cauda.sql"
T0 -q --single-transaction -f "$TMP/motor-prod.sql" -f "$TMP/motor-prod-cauda.sql" >/dev/null
# o predecessor da PRE é o de prod: o template tem de estar EXATAMENTE nele (senão a paridade compararia outro motor)
MD5S="$(T0 -tA -c "SELECT string_agg(proname || '=' || md5(prosrc), ' ' ORDER BY proname) FROM pg_proc
  WHERE proname IN ('gerar_pedidos_sugeridos_ciclo','gerar_pedidos_oportunidade_ciclo','reposicao_alerta_pedido_minimo_tick')")"
case "$MD5S" in
  "gerar_pedidos_oportunidade_ciclo=79f6881ba3144236444c2404a33ae132 gerar_pedidos_sugeridos_ciclo=48ae5fd"*"reposicao_alerta_pedido_minimo_tick=55cc2e3fc4f92ab775dbf29f6d310046") ;;
  *) echo "INFRA: o template não está no motor/tick/oportunidade de prod: $MD5S"; exit 1 ;;
esac

T0 -q <<'SQL' >/dev/null
-- Os helpers citam objetos da migration sob prova (só existem depois): sem validar o corpo agora.
SET check_function_bodies = off;
CREATE TABLE _t_res (ord serial, nome text NOT NULL, ok boolean NOT NULL, detalhe text);
GRANT ALL ON _t_res TO PUBLIC;
GRANT ALL ON SEQUENCE _t_res_ord_seq TO PUBLIC;
CREATE FUNCTION _t_assert(p_nome text, p_ok boolean, p_detalhe text DEFAULT '')
RETURNS void LANGUAGE sql AS $$ INSERT INTO _t_res (nome, ok, detalhe) VALUES (p_nome, COALESCE(p_ok, false), p_detalhe) $$;
CREATE FUNCTION _t_eq(p_nome text, p_got numeric, p_esp numeric) RETURNS void LANGUAGE sql AS $$
  SELECT _t_assert(p_nome, p_got IS NOT NULL AND p_esp IS NOT NULL AND abs(p_got - p_esp) < 0.0001,
                   'veio ' || COALESCE(p_got::text, 'NULL') || ', esperado ' || COALESCE(p_esp::text, 'NULL')) $$;
CREATE FUNCTION _t_eqt(p_nome text, p_got text, p_esp text) RETURNS void LANGUAGE sql AS $$
  SELECT _t_assert(p_nome, p_got IS NOT DISTINCT FROM p_esp, 'veio ' || COALESCE(p_got, 'NULL') || ', esperado ' || COALESCE(p_esp, 'NULL')) $$;
-- Executa e devolve 'OK' ou a SQLSTATE ESPERÁVEL; qualquer outra exceção SOBE (o cenário vira EXEC vermelho).
CREATE FUNCTION _t_sqlstate(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION
  WHEN SQLSTATE 'TP001' THEN RETURN 'TP001';
  WHEN SQLSTATE 'TP002' THEN RETURN 'TP002';
  WHEN SQLSTATE 'TP003' THEN RETURN 'TP003';
  WHEN SQLSTATE 'TP004' THEN RETURN 'TP004';
  WHEN SQLSTATE 'TP005' THEN RETURN 'TP005';
  WHEN SQLSTATE 'TP006' THEN RETURN 'TP006';
  WHEN SQLSTATE 'TP007' THEN RETURN 'TP007';
  WHEN insufficient_privilege THEN RETURN '42501';
END $$;
GRANT EXECUTE ON FUNCTION _t_sqlstate(text), _t_assert(text, boolean, text), _t_eq(text, numeric, numeric),
  _t_eqt(text, text, text) TO PUBLIC;

-- Relógio: 00:00 de hoje em SP (o motor e o estimador leem now()).
CREATE FUNCTION _t_hoje() RETURNS timestamptz LANGUAGE sql STABLE AS $$
  SELECT date_trunc('day', now() AT TIME ZONE 'America/Sao_Paulo') AT TIME ZONE 'America/Sao_Paulo' $$;
CREATE FUNCTION _t_dia() RETURNS date LANGUAGE sql STABLE AS $$ SELECT (now() AT TIME ZONE 'America/Sao_Paulo')::date $$;

-- Usuários: staff SEM capacidade de compras (employee), master (cap_compras_ler) e cliente.
INSERT INTO auth.users (id) VALUES ('00000000-0000-0000-0000-0000000000e1'), ('00000000-0000-0000-0000-0000000000a1');
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-0000-0000-0000000000e1', 'employee'), ('00000000-0000-0000-0000-0000000000a1', 'master');

-- Catálogo. Grupos QT (fator 1, 0,81 L) + GL (fator 4, 3,24 L): WP01 (o principal), WP08 e WP09 (só retrato-semente
-- no Omie, sem inventory_position), WP69 (legado sem ponto/máximo), WP71 (legado sem ponto/máximo, FORA do piloto).
-- WP02: só QT, sem equivalência (o motor não aplica a decisão sem grupo). 9001/9002: não-WP.
INSERT INTO public.warehouses (id, code, name) VALUES ('0b000000-0000-0000-0000-000000000001', 'OB', 'Oben');
INSERT INTO public.omie_products (id, omie_codigo_produto, codigo, descricao, account, familia, ativo, tipo_produto) VALUES
  ('10000000-0000-0000-0000-000000001001', 1001, 'P1001', 'WP01.3900QT CONCENTRADO PRETO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000001002', 1002, 'P1002', 'WP01.3900GL CONCENTRADO PRETO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000008001', 8001, 'P8001', 'WP08.3900QT CONCENTRADO ALARANJADO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000008002', 8002, 'P8002', 'WP08.3900GL CONCENTRADO ALARANJADO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000000901', 901, 'P0901', 'WP09.3900QT CONCENTRADO VERDE', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000000902', 902, 'P0902', 'WP09.3900GL CONCENTRADO VERDE', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000006901', 6901, 'P6901', 'WP69.3900QT CONCENTRADO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000006902', 6902, 'P6902', 'WP69.3900GL CONCENTRADO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000007101', 7101, 'P7101', 'WP71.3900QT CONCENTRADO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000007102', 7102, 'P7102', 'WP71.3900GL CONCENTRADO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000000201', 201, 'P0201', 'WP02.3900QT CONCENTRADO BRANCO', 'oben', 'Concentrados', true, '00'),
  ('10000000-0000-0000-0000-000000009001', 9001, 'P9001', 'LIXA A', 'oben', 'Abrasivos', true, '00'),
  ('10000000-0000-0000-0000-000000009002', 9002, 'P9002', 'LIXA B', 'oben', 'Abrasivos', true, '00');
INSERT INTO public.tint_corantes (id, account, id_corante_sayersystem, descricao, volume_total_ml, omie_product_id) VALUES
  ('a0000000-0000-0000-0000-000000000001', 'oben', '1', 'WP01', 810, '10000000-0000-0000-0000-000000001001'),
  ('a0000000-0000-0000-0000-000000000008', 'oben', '8', 'WP08', 810, '10000000-0000-0000-0000-000000008001'),
  ('a0000000-0000-0000-0000-000000000009', 'oben', '9', 'WP09', 810, '10000000-0000-0000-0000-000000000901'),
  ('a0000000-0000-0000-0000-000000000069', 'oben', '69', 'WP69', 810, '10000000-0000-0000-0000-000000006901'),
  ('a0000000-0000-0000-0000-000000000071', 'oben', '71', 'WP71', 810, '10000000-0000-0000-0000-000000007101'),
  ('a0000000-0000-0000-0000-000000000002', 'oben', '2', 'WP02', 810, '10000000-0000-0000-0000-000000000201');
INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, unidade_base, fator_para_base,
                                               unidades_omie_por_embalagem, ativo)
SELECT 'oben', ('b0000000-0000-0000-0000-0000000000' || lpad(g::text, 2, '0'))::uuid, s::text, 'QT', f, u, true
  FROM (VALUES (1, 1001, 1, 0.81), (1, 1002, 4, 3.24), (8, 8001, 1, 0.81), (8, 8002, 4, 3.24),
               (9, 901, 1, 0.81), (9, 902, 4, 3.24), (69, 6901, 1, 0.81), (69, 6902, 4, 3.24),
               (71, 7101, 1, 0.81), (71, 7102, 4, 3.24)) v(g, s, f, u);
INSERT INTO public.fornecedor_habilitado_reposicao (empresa, fornecedor_nome, horario_corte_pedido, lt_logistica_dias)
VALUES ('OBEN', 'Sayerlack', interval '18:00:00', 7);
-- Parâmetros: o LEGADO do WP01 (pp 1, máx 2) difere da política de propósito; LT 5 d.u. em toda âncora QT.
INSERT INTO public.sku_parametros (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, ponto_pedido, estoque_maximo,
                                   habilitado_reposicao_automatica, tipo_reposicao, demanda_media_diaria, classe_abc,
                                   lt_medio_dias_uteis, lt_p95_dias) VALUES
  ('OBEN', 1001, 'WP01.3900QT CONCENTRADO PRETO', 'Sayerlack', 1, 2, true, 'automatica', 0.3, 'C', 5, 5),
  ('OBEN', 8001, 'WP08.3900QT CONCENTRADO ALARANJADO', 'Sayerlack', 1, 3, true, 'automatica', 0.2, 'C', 5, 5),
  ('OBEN', 901, 'WP09.3900QT CONCENTRADO VERDE', 'Sayerlack', 1, 3, true, 'automatica', 0.2, 'C', 5, 5),
  ('OBEN', 6901, 'WP69.3900QT CONCENTRADO', 'Sayerlack', NULL, NULL, true, 'automatica', 0.1, 'C', 5, 5),
  ('OBEN', 7101, 'WP71.3900QT CONCENTRADO', 'Sayerlack', NULL, NULL, true, 'automatica', 0.05, 'C', 5, 5),
  ('OBEN', 201, 'WP02.3900QT CONCENTRADO BRANCO', 'Sayerlack', 1, 2, true, 'automatica', 0.1, 'C', 5, 5),
  ('OBEN', 9001, 'LIXA A', 'Sayerlack', 5, 10, true, 'automatica', 0.1, 'B', 5, 5),
  ('OBEN', 9002, 'LIXA B', 'Sayerlack', 2, 4, true, 'automatica', 0.1, 'B', 5, 5);
-- Retrato do Omie (litros). O GL do WP01 tem 3,24 L pendentes no Omie (o MESMO GL do pedido do app em trânsito, nos
-- cenários que o criam): o legado o contaria duas vezes; a decisão WP, uma (o livro).
INSERT INTO public.sku_estoque_atual (empresa, sku_codigo_omie, estoque_fisico, estoque_pendente_entrada, fonte_sync, ultima_sincronizacao)
SELECT 'OBEN', s::text, f, p, fs, now() - interval '30 minutes'
  FROM (VALUES (1001, 0.5, 0, 'omie'), (1002, 0, 3.24, 'omie'), (8001, 0, 0, 'cold_start_seed'), (8002, 0, 0, 'cold_start_seed'),
               (901, 0, 0, 'cold_start_seed'), (902, 0, 0, 'cold_start_seed'), (6901, 0.4, 0, 'omie'), (6902, 0, 0, 'omie'),
               (7101, 0.1, 0, 'omie'), (7102, 0, 0, 'omie'), (201, 0.3, 0, 'omie'), (9001, 1, 0, 'omie'), (9002, 3, 0, 'omie')) v(s, f, p, fs);
INSERT INTO public.inventory_position (omie_codigo_produto, saldo, cmc, account, synced_at)
SELECT s, f, c, 'vendas', now() - interval '30 minutes'
  FROM (VALUES (1001, 0.5, 90), (1002, 0, 300), (6901, 0.4, 90), (6902, 0, 300), (7101, 0.1, 90), (7102, 0, 300),
               (201, 0.3, 90), (9001, 1, 20), (9002, 3, 30)) v(s, f, c);
-- Preço-app (fresco) e de-para do portal em TODO membro: QT 100, GL 350 (o GL é mais barato por litro).
INSERT INTO public.sku_preco_fornecedor_capturado (empresa, sku_codigo_omie, fornecedor_nome, preco, capturado_em, fonte, status)
SELECT 'oben', s::text, 'Sayerlack', p, now() - interval '1 hour', 'manual_usuario', 'ok'
  FROM (VALUES (1001, 100), (1002, 350), (8001, 100), (8002, 350), (901, 100), (902, 350), (6901, 100), (6902, 350),
               (7101, 100), (7102, 350), (201, 100), (9001, 20), (9002, 30)) v(s, p);
INSERT INTO public.sku_fornecedor_externo (empresa, fornecedor_nome, sku_omie, sku_portal, ativo)
SELECT 'OBEN', 'Sayerlack', s, 'PT' || s, true
  FROM unnest(ARRAY[1001, 1002, 8001, 8002, 901, 902, 6901, 6902, 7101, 7102, 201, 9001, 9002]) s;

CREATE FUNCTION _t_wp(p text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p WHEN 'WP01' THEN 'a0000000-0000-0000-0000-000000000001'::uuid
                WHEN 'WP08' THEN 'a0000000-0000-0000-0000-000000000008'::uuid
                WHEN 'WP09' THEN 'a0000000-0000-0000-0000-000000000009'::uuid
                WHEN 'WP69' THEN 'a0000000-0000-0000-0000-000000000069'::uuid
                WHEN 'WP71' THEN 'a0000000-0000-0000-0000-000000000071'::uuid
                WHEN 'WP02' THEN 'a0000000-0000-0000-0000-000000000002'::uuid END $$;

-- Canister da M01 (modelo único): 0 mm → 0 ml, 100 → 1000, 200 → 2000; volume morto 150; resolução 25.
INSERT INTO tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde, volume_morto_ml, resolucao_ml)
VALUES ('oben', 'M01', NULL, 1, '2026-01-01', 150, 25);
INSERT INTO tint_canister_conversao_ponto (conversao_id, altura_mm, ml)
SELECT c.id, v.a, v.m FROM tint_canister_conversao c, (VALUES (0, 0), (100, 1000), (200, 2000)) v(a, m);

-- Feed da M01: UMA extração completa desde a ativação da origem (26/01) até p_ate, e uma dose por dia, ao meio-dia, de
-- cada WP (ml constantes: a política sai à mão). Dose só em dia ENCERRADO antes de p_ate.
CREATE FUNCTION _t_feed(p_ate timestamptz) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
  VALUES (v, 'oben', 'M01', 'incremental', timestamptz '2026-01-26 00:00:00-03', p_ate, p_ate, p_ate + interval '30 minutes');
  INSERT INTO tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate, consultado_em,
                                      total_lotes, criada_em, completa_em)
  VALUES (v, 'oben', 'M01', 'incremental', timestamptz '2026-01-26 00:00:00-03', p_ate, p_ate, 1, p_ate, p_ate);
  INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
  SELECT 'oben', 'M01', 'P' || w.c || '-' || d::date, (d::date + time '12:00') AT TIME ZONE 'America/Sao_Paulo', 'valida',
         (d::date + time '12:00') AT TIME ZONE 'America/Sao_Paulo', (d::date + time '12:00') AT TIME ZONE 'America/Sao_Paulo',
         gen_random_uuid()
    FROM (VALUES ('WP01'), ('WP08'), ('WP09'), ('WP69'), ('WP71'), ('WP02')) w(c),
         generate_series(date '2026-01-26', (p_ate AT TIME ZONE 'America/Sao_Paulo')::date - 1, interval '1 day') d
   WHERE (d::date + time '12:00') AT TIME ZONE 'America/Sao_Paulo' < p_ate
  ON CONFLICT DO NOTHING;  -- um 2º feed no mesmo banco (avançar o relógio) só acrescenta os dias novos
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml,
                                    data_dosagem, sync_run_id, run_criado_em)
  SELECT p.account, p.store_code, p.preparacao_id, 1, 'x', _t_wp(substr(p.preparacao_id, 2, 4)),
         CASE substr(p.preparacao_id, 2, 4) WHEN 'WP01' THEN 300 WHEN 'WP08' THEN 200 WHEN 'WP09' THEN 200
                                             WHEN 'WP69' THEN 100 WHEN 'WP71' THEN 50 ELSE 100 END,
         p.data_dosagem, p.sync_run_id, p.run_criado_em
    FROM tint_consumo_preparacao p
   WHERE p.preparacao_id LIKE 'PWP%' AND NOT EXISTS (SELECT 1 FROM tint_consumo_corante c WHERE c.preparacao_id = p.preparacao_id);
END $$;
-- Cobertura de HOJE até agora (completa agora): a M01 em dia. O estimador ainda projeta uns minutos (~0,8 ml a 300
-- ml/dia); a leitura do canister (100,3 mm = 1003 ml) dá 3 ml de folga, que o litro para BAIXO absorve. Separada da de _t_feed para
-- que o recálculo com p_agora = hoje 00:00 enxergue a dele (completa_em <= p_agora).
CREATE FUNCTION _t_feed_hoje() RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
  VALUES (v, 'oben', 'M01', 'incremental', _t_hoje(), now(), now(), now() + interval '30 minutes');
  INSERT INTO tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate, consultado_em,
                                      total_lotes, criada_em, completa_em)
  VALUES (v, 'oben', 'M01', 'incremental', _t_hoje(), now(), now(), 1, now(), now());
END $$;

-- Contagem pela RPC, como o staff (employee: a RPC é do balcão).
CREATE FUNCTION _t_contar(p_client text, p_em timestamptz, p_wp text, p_qt int, p_gl int, p_altura numeric,
                          p_sobra int DEFAULT 0) RETURNS jsonb
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', true);
  RETURN tint_contagem_registrar(jsonb_build_object(
    'client_uuid', p_client, 'empresa', 'OBEN', 'contado_em', p_em,
    'itens', jsonb_build_array(jsonb_build_object(
      'tint_corante_id', _t_wp(p_wp), 'latas_qt', p_qt, 'latas_gl', p_gl, 'sobra_quartos', p_sobra,
      'canisters', jsonb_build_array(jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', p_altura))))));
END $$;

-- Pedido do app com um item (qtde em embalagens).
CREATE FUNCTION _t_pedido(p_sku text, p_qtde numeric, p_status text, p_enviado timestamptz, p_tipo text DEFAULT 'normal',
                          p_preco numeric DEFAULT NULL) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO pedido_compra_sugerido (empresa, fornecedor_nome, status, data_ciclo, horario_disparo_real, tipo_ciclo, valor_total, num_skus)
  VALUES ('OBEN', 'Sayerlack', p_status, (p_enviado AT TIME ZONE 'America/Sao_Paulo')::date, p_enviado, p_tipo,
          COALESCE(p_preco * p_qtde, 0), 1) RETURNING id INTO v;
  INSERT INTO pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha)
  VALUES (v, p_sku, p_qtde, p_qtde, p_preco, p_preco * p_qtde);
  RETURN v;
END $$;

-- Papéis do motor (§8.8): a edge (service_role, sem sub) e o botão (authenticated com sub).
CREATE FUNCTION _t_como(p_role text, p_sub text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', jsonb_strip_nulls(jsonb_build_object('role', p_role, 'sub', p_sub))::text, false),
         set_config('request.jwt.claim.sub', COALESCE(p_sub, ''), false) $$;
CREATE FUNCTION _t_sem_jwt() RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', '', false), set_config('request.jwt.claim.sub', '', false),
         set_config('request.jwt.claim.role', '', false) $$;

-- Estimador no instante (a função interna: o gate da fronteira é do estimador).
CREATE FUNCTION _t_e(p_wp text, p_col text) RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(e) ->> p_col FROM tint_estoque_wp_estimado_em_interno('OBEN', now()) e WHERE e.wp_codigo = p_wp $$;

-- Linhas do ciclo de hoje (normal, pendente) de um grupo ou SKU.
CREATE FUNCTION _t_item(p_skus text[], p_col text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(to_jsonb(pci) ->> p_col, ',' ORDER BY pci.sku_codigo_omie)
    FROM pedido_compra_item pci JOIN pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
   WHERE pcs.data_ciclo = _t_dia() AND COALESCE(pcs.tipo_ciclo, 'normal') = 'normal'
     AND pcs.status IN ('pendente_aprovacao', 'bloqueado_guardrail') AND pci.sku_codigo_omie = ANY (p_skus) $$;
CREATE FUNCTION _t_n(p_skus text[]) RETURNS numeric LANGUAGE sql AS $$
  SELECT count(*) FROM pedido_compra_item pci JOIN pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
   WHERE pcs.data_ciclo = _t_dia() AND COALESCE(pcs.tipo_ciclo, 'normal') = 'normal'
     AND pcs.status IN ('pendente_aprovacao', 'bloqueado_guardrail') AND pci.sku_codigo_omie = ANY (p_skus) $$;

-- O motor como a edge diária.
CREATE FUNCTION _t_motor() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM _t_como('service_role');
  PERFORM gerar_pedidos_sugeridos_ciclo('OBEN', _t_dia());
  PERFORM _t_sem_jwt();
END $$;

-- NF de WP recebida no depósito (o livro do estimador lê): p_unidade <> 'L' = litros desconhecidos.
CREATE FUNCTION _t_nf(p_sku bigint, p_litros numeric, p_status text, p_criada timestamptz, p_efetivada timestamptz,
                      p_unidade text DEFAULT 'L') RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v uuid; vi uuid := gen_random_uuid();
BEGIN
  INSERT INTO nfe_recebimentos (warehouse_id, numero_nfe, chave_acesso, cnpj_emitente, data_emissao, status, efetivado_at, created_at)
  VALUES ((SELECT id FROM warehouses WHERE code = 'OB'), left(md5(random()::text), 9), md5(random()::text), '1',
          (p_criada AT TIME ZONE 'America/Sao_Paulo')::date, p_status, p_efetivada, p_criada) RETURNING id INTO v;
  INSERT INTO nfe_recebimento_itens (id, nfe_recebimento_id, sequencia, descricao, unidade_nfe, quantidade_nfe, quantidade_esperada,
                                     produto_omie_id, status_item, quantidade_conferida)
  VALUES (vi, v, 1, 'WP', p_unidade, p_litros, 0, p_sku, 'pendente', 0);
  RETURN vi;
END $$;

-- Uma dose avulsa (preparação válida própria) de um WP, coberta pela extração que já cobrir o instante.
CREATE FUNCTION _t_dose(p_id text, p_wp text, p_em timestamptz, p_ml numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
  VALUES ('oben', 'M01', p_id, p_em, 'valida', p_em, p_em, v);
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml,
                                    data_dosagem, sync_run_id, run_criado_em)
  VALUES ('oben', 'M01', p_id, 1, 'x', _t_wp(p_wp), p_ml, p_em, v, p_em);
END $$;

-- Alertas da política gravados no canal de reposição (fornecedor_alerta), por tipo_alerta e WP.
CREATE FUNCTION _t_alertas(p_tipo text, p_wp text DEFAULT NULL) RETURNS numeric LANGUAGE sql AS $$
  SELECT count(*)::numeric FROM fornecedor_alerta
   WHERE tipo = 'outro' AND tipo_alerta = p_tipo AND status = 'pendente_notificacao'
     AND (p_wp IS NULL OR metadata ->> 'wp_codigo' = p_wp) $$;

-- Linhas de negócio do ciclo (paridade): cabeçalho + item, sem ids, carimbos e as 4 colunas novas.
CREATE FUNCTION _t_linhas() RETURNS TABLE (sku text, j jsonb) LANGUAGE sql AS $$
  SELECT pci.sku_codigo_omie,
         (to_jsonb(pci) - 'id' - 'pedido_id' - 'criado_em' - 'politica_wp_id' - 'estoque_fonte' - 'estimativa_estado'
            - 'estoque_wp_total_l')
         || jsonb_build_object('h', to_jsonb(pcs) - 'id' - 'criado_em' - 'atualizado_em' - 'horario_geracao')
    FROM pedido_compra_item pci JOIN pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
   WHERE pcs.data_ciclo = _t_dia() AND pcs.empresa = 'OBEN' $$;
SQL
# O resto da pilha do estimador DEPOIS do catálogo: a PÓS dos P2s executa o estimador com uma contagem do 1º WP
# (catálogo vazio a recusa, como na prod).
T0 -q --single-transaction -f "$EST_A2" >/dev/null
T0 -q --single-transaction -f "$EST_P2" >/dev/null
echo "template pronto"

# ═════════════════════════════ CENÁRIOS ═════════════════════════════
# Cada cenário roda num banco próprio, clonado do template COM a migration (tplm); a paridade clona também o template
# SEM ela (tpl: o motor de prod).

# liga o piloto de um WP pela RPC do master, com a versão aplicável mais nova (o sensor do §9 em stub: a tabela).
LIGAR_SQL="CREATE TABLE IF NOT EXISTS public.tint_contagem_conciliacao (id int);
INSERT INTO company_config (key, value) VALUES ('reposicao_politica_wp_oben_ativo', 'true')
  ON CONFLICT (key) DO UPDATE SET value = 'true';"
# _t_ligar(wp): a versão VÁLIDA mais nova do WP, ligada pelo master (o aceite vem junto).
PRELUDIO_LIGAR="CREATE OR REPLACE FUNCTION _t_ligar(p_wp text) RETURNS bigint LANGUAGE plpgsql AS \$f\$
DECLARE v bigint;
BEGIN
  SELECT id INTO v FROM tint_politica_wp WHERE wp_codigo = p_wp AND valida ORDER BY id DESC LIMIT 1;
  PERFORM _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
  PERFORM tint_politica_wp_ligar(v, 'prova');
  PERFORM _t_sem_jwt();
  RETURN v;
END \$f\$;"

# R — recálculo VÁLIDO (feed até hoje 00:00): a política sai à mão (d 300 ml/dia, LT 5 → LTc 7, W 15, R 7):
#     pp = p99(15·300) + maior dia 300 = 4800 ml → 4,80 L; lote = max(810, 7·300) = 2100; máx 6900 → 6,90 L.
#     Contagem ontem 18h: 2 QT + canister 100,3 mm (1003) = 2623 ml; morto 150 → útil 2473 − ~1 ml projetado → 2,472 L
#     (para BAIXO) ≤ 4,80 dispara; q = 6,90 − 2,472 = 4,428 L → QT ⌈4,428/0,81⌉ = 6 × 100 = 600 < GL
#     ⌈4,428/3,24⌉ = 2 × 350 = 700 → 6 QT.
#     O mesmo id pelos dois papéis (service_role e o authenticated com capacidade); o employee é recusado (42501);
#     o cron recalcula sem JWT.
cen_R() { PA -d "$1" -q <<SQL
$PRELUDIO_LIGAR
$LIGAR_SQL
SELECT _t_feed(_t_hoje());
SELECT _t_feed_hoje();
SELECT _t_contar('44444444-0000-0000-0000-000000000001', _t_hoje() - interval '6 hours', 'WP01', 2, 0, 100.3);
SELECT _t_sem_jwt();
SELECT tint_politica_wp_recalcular(_t_hoje());
SELECT _t_assert('R.v1_valida', (SELECT valida FROM tint_politica_wp WHERE wp_codigo = 'WP01'), '');
SELECT _t_eq('R.v1_d', (SELECT d_ml_dia FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 300);
SELECT _t_eq('R.v1_w', (SELECT w_dias FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 15);
SELECT _t_eq('R.v1_pp_ml', (SELECT pp_ml FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 4800);
SELECT _t_eq('R.v1_max_ml', (SELECT max_ml FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 6900);
SELECT _t_eq('R.v1_pp_l', (SELECT pp_l FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 4.80);
SELECT _t_eq('R.v1_max_l', (SELECT max_l FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 6.90);
SELECT _t_eqt('R.v1_primeira_versao_exige_aceite', (SELECT motivo_aceite FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 'primeira_versao');
SELECT _t_assert('R.v1_nao_aplicada_antes_do_aceite', (SELECT aplicada_em IS NULL FROM tint_politica_wp WHERE wp_codigo = 'WP01'), '');
SELECT _t_ligar('WP01');
SELECT _t_assert('R.ligado', (SELECT ativo AND versao_aceita = (SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP01')
                                FROM tint_politica_wp_config WHERE wp_codigo = 'WP01'), '');
SELECT _t_eqt('R.estimado_ok', _t_e('WP01', 'estado'), 'ok');
SELECT _t_eq('R.estimado_util_floor', floor(_t_e('WP01', 'total_util_ml')::numeric), 2472);
-- edge (service_role)
SELECT _t_motor();
SELECT _t_eqt('R.sr_sku', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie'), '1001');
SELECT _t_eq('R.sr_qtde', _t_item(ARRAY['1001','1002'], 'qtde_final')::numeric, 6);
SELECT _t_eq('R.sr_pp', _t_item(ARRAY['1001','1002'], 'ponto_pedido')::numeric, 4.80);
SELECT _t_eq('R.sr_max', _t_item(ARRAY['1001','1002'], 'estoque_maximo')::numeric, 6.90);
SELECT _t_eq('R.sr_fisico', _t_item(ARRAY['1001','1002'], 'estoque_fisico')::numeric, 2.472);
SELECT _t_eq('R.sr_acaminho', _t_item(ARRAY['1001','1002'], 'estoque_a_caminho')::numeric, 0);
SELECT _t_eqt('R.sr_fonte', _t_item(ARRAY['1001','1002'], 'estoque_fonte'), 'estimado');
SELECT _t_eqt('R.sr_estado', _t_item(ARRAY['1001','1002'], 'estimativa_estado'), 'ok');
SELECT _t_eqt('R.sr_politica_id', _t_item(ARRAY['1001','1002'], 'politica_wp_id'),
              (SELECT id::text FROM tint_politica_wp WHERE wp_codigo = 'WP01'));
CREATE TABLE _r_sr AS SELECT * FROM _t_linhas();
-- botão (authenticated master, com capacidade)
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SET ROLE authenticated;
SELECT gerar_pedidos_sugeridos_ciclo('OBEN', _t_dia());
RESET ROLE;
SELECT _t_sem_jwt();
SELECT _t_eqt('R.auth_politica_id_igual', _t_item(ARRAY['1001','1002'], 'politica_wp_id'),
              (SELECT id::text FROM tint_politica_wp WHERE wp_codigo = 'WP01'));
SELECT _t_eq('R.auth_linhas_iguais_ao_sr',
  (SELECT count(*) FROM ((SELECT * FROM _t_linhas() EXCEPT ALL SELECT * FROM _r_sr)
                         UNION ALL (SELECT * FROM _r_sr EXCEPT ALL SELECT * FROM _t_linhas())) x), 0);
-- perfil sem capacidade (employee): o motor chama a decisão e ela recusa
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000e1');
SET ROLE authenticated;
SELECT _t_eqt('R.employee_recusado', _t_sqlstate(\$q\$SELECT public.tint_politica_wp_decisao_em('OBEN', now())\$q\$), '42501');
RESET ROLE;
SELECT _t_sem_jwt();
-- cron sem JWT: o comando agendado roda e grava uma versão nova
DO \$d\$ BEGIN EXECUTE (SELECT command FROM cron.job WHERE jobname = 'tint-politica-wp-recalcular'); END \$d\$;
SELECT _t_eq('R.cron_sem_jwt_gravou', (SELECT count(*) FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 2);
SQL
}

# V — VÁLIDO → INVÁLIDO com fallback, 5 dias sem feed, GL em trânsito, teto B/C ligado.
#     v1 calculada há 5 dias (feed até ali), aceita e ligada; hoje o recálculo sai INVÁLIDO (feed_parado) e o item usa
#     o id de v1 (pp 4,80, máx 6,90). O estimador projeta os 5 dias (estado projetada). O GL pedido no app há 3 dias
#     (3,24 L) está no a caminho UMA vez — o Omie também o tem pendente e o em_transito legado o contaria de novo.
#     O grupo WP segue sem teto de cobertura (o 9001, classe B, prova que o teto está ligado). Tudo numa transação: o
#     estimador das asserções lê o MESMO now() do motor.
cen_V() { PA -d "$1" -q <<SQL
$PRELUDIO_LIGAR
$LIGAR_SQL
SELECT _t_feed(_t_hoje() - interval '5 days');
SELECT _t_contar('44444444-0000-0000-0000-000000000002', _t_hoje() - interval '5 days' - interval '6 hours', 'WP01', 2, 0, 100.3);
SELECT _t_sem_jwt();
SELECT tint_politica_wp_recalcular(_t_hoje() - interval '5 days');
SELECT _t_pedido('1002', 1, 'disparado', _t_hoje() - interval '3 days', 'normal', 350);
-- a v1 tem 5 dias: o ligar recusa (TP007, provado no AL); aceite pela RPC (é a mais nova) e config forçada.
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SELECT tint_politica_wp_aceitar((SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP01'));
SELECT _t_sem_jwt();
UPDATE tint_politica_wp_config SET ativo = true, versao_aceita = (SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP01')
 WHERE wp_codigo = 'WP01';
SELECT tint_politica_wp_recalcular(now());
CREATE TABLE _v AS SELECT id, valida, motivo, aplicada_em, pp_l FROM tint_politica_wp WHERE wp_codigo = 'WP01' ORDER BY id;
SELECT _t_eq('V.duas_versoes', (SELECT count(*) FROM _v), 2);
SELECT _t_assert('V.v2_invalida_feed_parado', (SELECT NOT valida AND motivo = 'feed_parado' AND aplicada_em IS NULL AND pp_l IS NULL
                                                 FROM _v ORDER BY id DESC LIMIT 1), '');
INSERT INTO company_config (key, value) VALUES ('reposicao_teto_cobertura_oben_ativa', 'true'),
  ('reposicao_teto_cobertura_oben_dias_b', '1'), ('reposicao_teto_cobertura_oben_dias_c', '1')
  ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
BEGIN;
SELECT _t_motor();
CREATE TEMP TABLE _x AS
  SELECT floor(_t_e('WP01', 'total_util_ml')::numeric) / 1000 AS util,
         floor(_t_e('WP01', 'a_caminho_ml')::numeric) / 1000 AS acam;
CREATE TEMP TABLE _q AS
  SELECT util, acam, util + acam AS pos, 6.90 - (util + acam) AS q FROM _x;
SELECT _t_eqt('V.estado_projetada', _t_e('WP01', 'estado'), 'projetada');
SELECT _t_eq('V.a_caminho_livro_3240', _t_e('WP01', 'a_caminho_ml')::numeric, 3240);
SELECT _t_assert('V.pre_dispara', (SELECT pos <= 4.80 FROM _q), (SELECT pos::text FROM _q));
SELECT _t_eq('V.uma_linha_no_grupo', _t_n(ARRAY['1001','1002']), 1);
SELECT _t_eqt('V.politica_id_v1', _t_item(ARRAY['1001','1002'], 'politica_wp_id'), (SELECT id::text FROM _v ORDER BY id LIMIT 1));
SELECT _t_eq('V.pp_v1', _t_item(ARRAY['1001','1002'], 'ponto_pedido')::numeric, 4.80);
SELECT _t_eq('V.max_v1', _t_item(ARRAY['1001','1002'], 'estoque_maximo')::numeric, 6.90);
SELECT _t_eq('V.fisico', _t_item(ARRAY['1001','1002'], 'estoque_fisico')::numeric, (SELECT util FROM _q));
SELECT _t_eq('V.acaminho_324_uma_vez', _t_item(ARRAY['1001','1002'], 'estoque_a_caminho')::numeric, 3.24);
SELECT _t_eqt('V.sku_menor_desembolso', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie'),
  (SELECT CASE WHEN ceil(q / 3.24) * 350 < ceil(q / 0.81) * 100 THEN '1002' ELSE '1001' END FROM _q));
SELECT _t_eq('V.qtde', _t_item(ARRAY['1001','1002'], 'qtde_final')::numeric,
  (SELECT CASE WHEN ceil(q / 3.24) * 350 < ceil(q / 0.81) * 100 THEN ceil(q / 3.24) ELSE ceil(q / 0.81) END FROM _q));
SELECT _t_eq('V.preco_app', _t_item(ARRAY['1001','1002'], 'preco_unitario')::numeric,
  (SELECT CASE WHEN ceil(q / 3.24) * 350 < ceil(q / 0.81) * 100 THEN 350 ELSE 100 END FROM _q));
SELECT _t_eqt('V.estado_no_item', _t_item(ARRAY['1001','1002'], 'estimativa_estado'), 'projetada');
SELECT _t_assert('V.wp_sem_teto', _t_item(ARRAY['1001','1002'], 'qtde_final') = _t_item(ARRAY['1001','1002'], 'qtde_sem_teto')
                 AND COALESCE(_t_item(ARRAY['1001','1002'], 'teto_cobertura_aplicado'), 'false') = 'false',
                 _t_item(ARRAY['1001','1002'], 'qtde_sem_teto'));
SELECT _t_assert('V.teto_ligado_no_9001', _t_item(ARRAY['9001'], 'qtde_final')::numeric < _t_item(ARRAY['9001'], 'qtde_sem_teto')::numeric,
                 _t_item(ARRAY['9001'], 'qtde_final') || '/' || _t_item(ARRAY['9001'], 'qtde_sem_teto'));
COMMIT;
SQL
}

# M — vários WP no piloto. WP08 (só retrato-semente no Omie) COM contagem: o físico vem da contagem e o gate de
#     estoque não confirmado não o segura. WP09 (semente) SEM contagem (config forçada: a RPC recusaria): sem decisão,
#     motor de hoje, o gate segura e loga. WP69 (legado sem ponto/máximo) passa a disparar, com a equivalência
#     INCOMPLETA (o GL 6902 inativo no grupo: a decisão vale com o QT que restou; se o motor tratasse o grupo
#     incompleto como "sem grupo", o legado nulo não dispararia). WP71 DESABILITADO no sku_parametros e LIGADO no
#     piloto: segue fora; o controle no fim (habilitado de novo) dispara, então o zero não é vazio. WP02 sem
#     equivalência: a decisão existe mas o motor não a aplica (linha legado, sem rastro).
#     Desligador global (company_config) desliga tudo de uma vez.
#     WP08: pp 200·16 = 3200 → 3,20 L; máx 3200 + max(810, 1400) = 4600 → 4,60 L; útil 810 + 503 − 150 → 1,162 L;
#       q = 3,438 → QT 5 × 100 = 500 < GL 2 × 350 = 700 → 5 QT.
#     WP69: pp 100·16 = 1600 → 1,60 L; máx 1600 + 810 = 2410 → 2,41 L; útil 303 − 150 → 0,152 L; q = 2,258 → QT 3
#       × 100 = 300 < GL 1 × 350 → 3 QT.
cen_M() { PA -d "$1" -q <<SQL
$PRELUDIO_LIGAR
$LIGAR_SQL
SELECT _t_feed(_t_hoje());
SELECT _t_feed_hoje();
SELECT _t_contar('44444444-0000-0000-0000-000000000008', _t_hoje() - interval '6 hours', 'WP08', 1, 0, 50.3);
SELECT _t_contar('44444444-0000-0000-0000-000000000069', _t_hoje() - interval '6 hours', 'WP69', 0, 0, 30.3);
SELECT _t_contar('44444444-0000-0000-0000-000000000002', _t_hoje() - interval '6 hours', 'WP02', 1, 0, 50.3);
SELECT _t_contar('44444444-0000-0000-0000-000000000071', _t_hoje() - interval '6 hours', 'WP71', 0, 0, 10.3);
SELECT _t_sem_jwt();
SELECT tint_politica_wp_recalcular(_t_hoje());
SELECT _t_ligar('WP08'); SELECT _t_ligar('WP69'); SELECT _t_ligar('WP71');
-- WP09 sem contagem e WP02 sem equivalência: aceite pela RPC e config forçada (a RPC de ligar recusaria os dois:
-- TP003 e TP005, provas à parte, no L)
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SELECT tint_politica_wp_aceitar((SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP09'));
SELECT tint_politica_wp_aceitar((SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP02'));
SELECT _t_sem_jwt();
UPDATE tint_politica_wp_config SET ativo = true, versao_aceita = (SELECT max(pw.id) FROM tint_politica_wp pw
                                                                   WHERE pw.wp_codigo = tint_politica_wp_config.wp_codigo)
 WHERE wp_codigo IN ('WP09', 'WP02');
UPDATE sku_parametros SET habilitado_reposicao_automatica = false WHERE empresa = 'OBEN' AND sku_codigo_omie = 7101;
UPDATE sku_embalagem_equivalencia SET ativo = false WHERE sku_codigo_omie = '6902';
SELECT _t_eq('M.pp_wp08', (SELECT pp_l FROM tint_politica_wp WHERE wp_codigo = 'WP08'), 3.20);
SELECT _t_eq('M.max_wp69', (SELECT max_l FROM tint_politica_wp WHERE wp_codigo = 'WP69'), 2.41);
SELECT _t_motor();
SELECT _t_eqt('M.wp08_semente_com_contagem_sku', _t_item(ARRAY['8001','8002'], 'sku_codigo_omie'), '8001');
SELECT _t_eq('M.wp08_qtde', _t_item(ARRAY['8001','8002'], 'qtde_final')::numeric, 5);
SELECT _t_eq('M.wp08_fisico_da_contagem', _t_item(ARRAY['8001','8002'], 'estoque_fisico')::numeric, 1.162);
SELECT _t_eqt('M.wp08_fonte', _t_item(ARRAY['8001','8002'], 'estoque_fonte'), 'estimado');
SELECT _t_eq('M.wp09_semente_sem_contagem_fora', _t_n(ARRAY['901','902']), 0);
SELECT _t_assert('M.wp09_gate_logou', EXISTS (SELECT 1 FROM reposicao_estoque_nao_confirmado_log l
                                               WHERE l.sku_codigo_omie::text IN ('901', '902')), '');
SELECT _t_eqt('M.wp69_dispara_sku', _t_item(ARRAY['6901','6902'], 'sku_codigo_omie'), '6901');
SELECT _t_eq('M.wp69_qtde', _t_item(ARRAY['6901','6902'], 'qtde_final')::numeric, 3);
SELECT _t_eq('M.wp69_pp', _t_item(ARRAY['6901','6902'], 'ponto_pedido')::numeric, 1.60);
SELECT _t_eqt('M.wp69_equiv_incompleta_com_rastro', (_t_item(ARRAY['6901','6902'], 'politica_wp_id') IS NOT NULL)::text, 'true');
SELECT _t_eq('M.wp71_desabilitado_ligado_fora', _t_n(ARRAY['7101','7102']), 0);
SELECT _t_eq('M.wp02_sem_equiv_legado_qtde', _t_item(ARRAY['201'], 'qtde_final')::numeric, 2);
SELECT _t_eq('M.wp02_sem_equiv_legado_pp', _t_item(ARRAY['201'], 'ponto_pedido')::numeric, 1);
SELECT _t_eqt('M.wp02_sem_rastro', _t_item(ARRAY['201'], 'politica_wp_id'), NULL);
-- desligador global
UPDATE company_config SET value = 'false' WHERE key = 'reposicao_politica_wp_oben_ativo';
SELECT _t_motor();
SELECT _t_eq('M.desligado_wp69_fora', _t_n(ARRAY['6901','6902']), 0);
SELECT _t_eq('M.desligado_wp08_gate_segura', _t_n(ARRAY['8001','8002']), 0);
SELECT _t_eq('M.desligado_sem_rastro', (SELECT count(*) FROM pedido_compra_item WHERE politica_wp_id IS NOT NULL), 0);
-- controle do WP71: religado o global e o SKU habilitado, o mesmo WP dispara (o zero acima veio do habilitado).
UPDATE company_config SET value = 'true' WHERE key = 'reposicao_politica_wp_oben_ativo';
UPDATE sku_parametros SET habilitado_reposicao_automatica = true WHERE empresa = 'OBEN' AND sku_codigo_omie = 7101;
SELECT _t_motor();
SELECT _t_eq('M.wp71_controle_habilitado_dispara', _t_n(ARRAY['7101','7102']), 1);
SQL
}

# L — guardas: ligar/aceitar/desligar só master; sem o sensor (§9) em prod não liga; sem contagem não liga; versão
#     inválida não liga; tint_politica_wp é append-only (UPDATE, DELETE e TRUNCATE); a decisão recusa quem não tem
#     capacidade. Corretiva pré-piloto: a âncora no motor legado não liga (WP02 sem equivalência, WP71 com a reposição
#     automática desligada; religado, o WP71 liga: o TP005 veio do habilitado); com a política congelada (a mais nova
#     inválida) não liga nem aceita; versão velha não liga nem aceita; o skus_piloto tem o gate da decisão; a
#     service_role só lê as tabelas da política.
cen_L() { PA -d "$1" -q <<SQL
SELECT _t_feed(_t_hoje() - interval '5 days');
SELECT _t_contar('44444444-0000-0000-0000-000000000003', _t_hoje() - interval '6 days', 'WP01', 1, 0, 50);
SELECT _t_contar('44444444-0000-0000-0000-000000000004', _t_hoje() - interval '6 days', 'WP02', 1, 0, 50);
SELECT _t_contar('44444444-0000-0000-0000-000000000005', _t_hoje() - interval '6 days', 'WP71', 1, 0, 50);
SELECT _t_sem_jwt();
SELECT tint_politica_wp_recalcular(_t_hoje() - interval '5 days');
SELECT tint_politica_wp_recalcular(now());   -- inválida (feed_parado)
CREATE TABLE _l AS SELECT wp_codigo, valida, id FROM tint_politica_wp;
GRANT SELECT ON _l TO PUBLIC;
UPDATE sku_parametros SET habilitado_reposicao_automatica = false WHERE empresa = 'OBEN' AND sku_codigo_omie = 7101;
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000e1');
SELECT _t_eqt('L.employee_nao_liga', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM _l WHERE wp_codigo = 'WP01' AND valida), 'x')\$q\$), '42501');
SELECT _t_eqt('L.employee_nao_aceita', _t_sqlstate(\$q\$SELECT tint_politica_wp_aceitar((SELECT id FROM _l WHERE wp_codigo = 'WP01' AND valida))\$q\$), '42501');
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SELECT _t_eqt('L.sem_sensor_nao_liga', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM _l WHERE wp_codigo = 'WP01' AND valida), 'x')\$q\$), 'TP002');
CREATE TABLE public.tint_contagem_conciliacao (id int);
SELECT _t_eqt('L.sem_contagem_nao_liga', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM _l WHERE wp_codigo = 'WP08' AND valida), 'x')\$q\$), 'TP003');
SELECT _t_eqt('L.invalida_nao_liga', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM _l WHERE wp_codigo = 'WP01' AND NOT valida), 'x')\$q\$), 'TP004');
SELECT _t_eqt('L.legado_sem_equivalencia_TP005', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM _l WHERE wp_codigo = 'WP02' AND valida), 'x')\$q\$), 'TP005');
SELECT _t_eqt('L.legado_desabilitado_TP005', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM _l WHERE wp_codigo = 'WP71' AND valida), 'x')\$q\$), 'TP005');
-- a mais nova do WP01 é a inválida (feed parado): a válida de antes não liga nem é aceita
SELECT _t_eqt('L.congelada_nao_liga', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM _l WHERE wp_codigo = 'WP01' AND valida), 'x')\$q\$), 'TP007');
SELECT _t_eqt('L.congelada_nao_aceita', _t_sqlstate(\$q\$SELECT tint_politica_wp_aceitar((SELECT id FROM _l WHERE wp_codigo = 'WP01' AND valida))\$q\$), 'TP007');
-- o feed volta: a mais nova é válida e fresca; a velha não liga nem é aceita, a nova liga
SELECT _t_sem_jwt();
SELECT _t_feed(_t_hoje());
SELECT tint_politica_wp_recalcular(_t_hoje());
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SELECT _t_eqt('L.velha_nao_liga', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM _l WHERE wp_codigo = 'WP01' AND valida), 'x')\$q\$), 'TP006');
SELECT _t_eqt('L.velha_nao_aceita', _t_sqlstate(\$q\$SELECT tint_politica_wp_aceitar((SELECT id FROM _l WHERE wp_codigo = 'WP01' AND valida))\$q\$), 'TP006');
SELECT _t_eqt('L.master_liga', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT max(id) FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 'x')\$q\$), 'OK');
SELECT _t_eqt('L.master_desliga', _t_sqlstate(\$q\$SELECT tint_politica_wp_desligar('OBEN', _t_wp('WP01'), 'x')\$q\$), 'OK');
UPDATE sku_parametros SET habilitado_reposicao_automatica = true, tipo_reposicao = 'manual'
 WHERE empresa = 'OBEN' AND sku_codigo_omie = 7101;
SELECT _t_eqt('L.legado_manual_TP005', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT max(id) FROM tint_politica_wp WHERE wp_codigo = 'WP71'), 'x')\$q\$), 'TP005');
UPDATE sku_parametros SET tipo_reposicao = NULL WHERE empresa = 'OBEN' AND sku_codigo_omie = 7101;
SELECT _t_eqt('L.wp71_habilitado_liga', _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT max(id) FROM tint_politica_wp WHERE wp_codigo = 'WP71'), 'x')\$q\$), 'OK');
SELECT _t_sem_jwt();
SELECT _t_assert('L.desligado', (SELECT NOT ativo FROM tint_politica_wp_config WHERE wp_codigo = 'WP01'), '');
SELECT _t_eqt('L.append_only_update', _t_sqlstate(\$q\$UPDATE tint_politica_wp SET pp_ml = 1 WHERE wp_codigo = 'WP01'\$q\$), 'TP001');
SELECT _t_eqt('L.append_only_delete', _t_sqlstate(\$q\$DELETE FROM tint_politica_wp WHERE wp_codigo = 'WP01'\$q\$), 'TP001');
INSERT INTO company_config (key, value) VALUES ('reposicao_politica_wp_oben_ativo', 'true');
-- o WP71 ligado perde a reposição automática depois do ligar: o alerta diário o denuncia
UPDATE sku_parametros SET habilitado_reposicao_automatica = false WHERE empresa = 'OBEN' AND sku_codigo_omie = 7101;
SELECT tint_politica_wp_alertar(now());
SELECT _t_eq('L.alerta_fora_da_decisao', _t_alertas('politica_wp_fora_da_decisao', 'WP71'), 1);
SELECT _t_eq('L.fora_da_decisao_so_o_ligado', _t_alertas('politica_wp_fora_da_decisao'), 1);
UPDATE sku_parametros SET habilitado_reposicao_automatica = true WHERE empresa = 'OBEN' AND sku_codigo_omie = 7101;
SELECT _t_como('anon');
SET ROLE anon;
SELECT _t_eqt('L.anon_sem_decisao', _t_sqlstate(\$q\$SELECT * FROM tint_politica_wp_decisao_em('OBEN', now())\$q\$), '42501');
RESET ROLE;
-- skus_piloto: ligado, o employee (sem capacidade) é recusado; o master e a edge leem; desligado, vazio para todos
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000e1');
SET ROLE authenticated;
SELECT _t_eqt('L.skus_employee_42501', _t_sqlstate(\$q\$SELECT * FROM tint_politica_wp_skus_piloto('OBEN')\$q\$), '42501');
RESET ROLE;
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SET ROLE authenticated;
SELECT _t_eq('L.skus_master_le_wp71', (SELECT count(*) FROM tint_politica_wp_skus_piloto('OBEN')), 4);
RESET ROLE;
SELECT _t_como('service_role');
SET ROLE service_role;
SELECT _t_eq('L.skus_edge_le_wp71', (SELECT count(*) FROM tint_politica_wp_skus_piloto('OBEN')), 4);
-- a edge só lê as tabelas da política: não liga um WP por UPDATE nem grava versão
SELECT _t_eqt('L.service_role_nao_liga_por_update',
  _t_sqlstate(\$q\$UPDATE tint_politica_wp_config SET ativo = true WHERE wp_codigo = 'WP01'\$q\$), '42501');
SELECT _t_eqt('L.service_role_nao_grava_versao',
  _t_sqlstate(\$q\$INSERT INTO tint_politica_wp (empresa, tint_corante_id, wp_codigo, calculada_em, valida, versao_regra)
                  VALUES ('OBEN', _t_wp('WP01'), 'WP01', now(), false, 'x')\$q\$), '42501');
SELECT _t_eq('L.service_role_le', (SELECT count(*) FROM tint_politica_wp_config WHERE wp_codigo = 'WP71' AND ativo), 1);
RESET ROLE;
-- o pg_cron da oportunidade diária chama sem JWT: ligado, ele lê (não pode virar 42501 no dia do piloto)
SELECT _t_sem_jwt();
SELECT _t_eq('L.skus_cron_sem_jwt_le', (SELECT count(*) FROM tint_politica_wp_skus_piloto('OBEN')), 4);
UPDATE company_config SET value = 'false' WHERE key = 'reposicao_politica_wp_oben_ativo';
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000e1');
SET ROLE authenticated;
SELECT _t_eq('L.skus_desligado_vazio', (SELECT count(*) FROM tint_politica_wp_skus_piloto('OBEN')), 0);
RESET ROLE;
SELECT _t_sem_jwt();
-- por último (apaga a tabela se a guarda falhar): TRUNCATE recusado, inclusive em cascata
SELECT _t_eqt('L.append_only_truncate', _t_sqlstate(\$q\$TRUNCATE tint_politica_wp CASCADE\$q\$), 'TP001');
SQL
}

# Base do piloto do WP01 com feed em dia (R): contagem ontem 18h com p_qt QT + canister p_alt mm; versão aceita e
# ligada. Com (2, 100.3) o motor escolhe 6 QT (R); com (1, 30.3): útil 963 − ~1 → 0,962 L, q = 5,938 → QT 8 × 100 =
# 800 > GL 2 × 350 = 700 → 2 GL.
base_wp01() { cat <<SQL
$PRELUDIO_LIGAR
$LIGAR_SQL
SELECT _t_feed(_t_hoje());
SELECT _t_feed_hoje();
SELECT _t_contar('44444444-0000-0000-0000-0000000000b1', _t_hoje() - interval '6 hours', 'WP01', $1, 0, $2);
SELECT _t_sem_jwt();
SELECT tint_politica_wp_recalcular(_t_hoje());
SELECT _t_ligar('WP01');
SQL
}

# ═══════════ Corretiva pré-piloto: os ramos de dinheiro e a política congelada ═══════════
# FU — fusível (§7.4): o dosado do WP01 dobra depois da v1 aplicada (uma 2ª dose de 300 ml em cada preparação):
#      d 600 → pp 15·600 + 600 = 9600 ml = 2× os 4800 da v1. A v2 sai válida e NÃO aplicada (fusivel_pp), e o motor
#      segue na v1 (pp 4,80, máx 6,90, 6 QT, como no R). O alerta de aceite pendente só sai com 3 dias; com o p_agora
#      3 dias à frente sai também o de recálculo parado (a v2 tem mais de 48 h); repetir não duplica; 7 dias depois,
#      relembra. Só o WP ligado alerta (os outros têm a 1ª versão pendente por desenho). O aceite da v1 (velha) é
#      recusado; o da v2 aplica, e o motor passa a comprar com 9,60.
cen_FU() { { base_wp01 2 100.3; cat <<'SQL'
CREATE TABLE _fu1 AS SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP01';
INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml,
                                  data_dosagem, sync_run_id, run_criado_em)
SELECT account, store_code, preparacao_id, 2, 'x', tint_corante_id, 300, data_dosagem, sync_run_id, run_criado_em
  FROM tint_consumo_corante WHERE tint_corante_id = _t_wp('WP01') AND ordem = 1;
SELECT tint_politica_wp_recalcular(now());
CREATE TABLE _fu2 AS SELECT * FROM tint_politica_wp WHERE wp_codigo = 'WP01' ORDER BY id DESC LIMIT 1;
SELECT _t_assert('FU.v2_valida_nao_aplicada', (SELECT valida AND exige_aceite AND aplicada_em IS NULL FROM _fu2),
                 (SELECT row(valida, exige_aceite, aplicada_em)::text FROM _fu2));
SELECT _t_eqt('FU.v2_motivo_fusivel_pp', (SELECT motivo_aceite FROM _fu2), 'fusivel_pp');
SELECT _t_eq('FU.v2_pp_dobrou', (SELECT pp_l FROM _fu2), 9.60);
SELECT _t_motor();
SELECT _t_eqt('FU.motor_segue_v1', _t_item(ARRAY['1001','1002'], 'politica_wp_id'), (SELECT id::text FROM _fu1));
SELECT _t_eq('FU.motor_pp_v1', _t_item(ARRAY['1001','1002'], 'ponto_pedido')::numeric, 4.80);
SELECT _t_eq('FU.motor_max_v1', _t_item(ARRAY['1001','1002'], 'estoque_maximo')::numeric, 6.90);
SELECT _t_eqt('FU.motor_compra_v1', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie') || 'x' || _t_item(ARRAY['1001','1002'], 'qtde_final'), '1001x6');
SELECT _t_eq('FU.sem_alerta_antes_de_3_dias', (tint_politica_wp_alertar(now()) ->> 'alertas')::numeric, 0);
SELECT tint_politica_wp_alertar(now() + interval '3 days' + interval '1 hour');
SELECT _t_eq('FU.alerta_aceite_pendente', _t_alertas('politica_wp_aceite_pendente', 'WP01'), 1);
SELECT _t_eqt('FU.alerta_cita_v2', (SELECT metadata ->> 'politica_wp_id' FROM fornecedor_alerta WHERE tipo_alerta = 'politica_wp_aceite_pendente'),
              (SELECT id::text FROM _fu2));
SELECT _t_eq('FU.alerta_recalculo_parado', _t_alertas('politica_wp_recalculo_parado', 'WP01'), 1);
SELECT _t_eq('FU.so_o_wp_ligado', (SELECT count(*) FROM fornecedor_alerta WHERE metadata ->> 'wp_codigo' IS DISTINCT FROM 'WP01'), 0);
SELECT _t_eq('FU.repetir_nao_duplica', (tint_politica_wp_alertar(now() + interval '3 days' + interval '2 hours') ->> 'alertas')::numeric, 0);
SELECT _t_eq('FU.relembra_em_7_dias', (tint_politica_wp_alertar(now() + interval '11 days') ->> 'alertas')::numeric, 2);
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SELECT _t_eqt('FU.aceitar_v1_velha_TP006', _t_sqlstate($q$SELECT tint_politica_wp_aceitar((SELECT id FROM _fu1))$q$), 'TP006');
SELECT _t_eqt('FU.aceitar_v2_ok', _t_sqlstate($q$SELECT tint_politica_wp_aceitar((SELECT id FROM _fu2))$q$), 'OK');
SELECT _t_sem_jwt();
SELECT _t_motor();
SELECT _t_eq('FU.aceita_motor_pp_v2', _t_item(ARRAY['1001','1002'], 'ponto_pedido')::numeric, 9.60);
SQL
} | PA -d "$1" -q; }

# DS — estado desconhecido (§4.5 linha 3): NF de WP01 em 'UN' depois da contagem (litros desconhecidos). A decisão
#      vira provisório: físico do OMIE do grupo (0,5 L do QT) + a caminho do LIVRO (o GL do app em trânsito, 3,24 L)
#      UMA vez — o Omie também o tem pendente e o legado contaria 6,48. Posição 3,74 ≤ 4,80; q = 3,16 → QT 4 × 100 =
#      400 > GL 1 × 350 → 1 GL. Contado duas vezes, 6,98 > 4,80 e nada sairia.
cen_DS() { { base_wp01 2 100.3; cat <<'SQL'
SELECT _t_pedido('1002', 1, 'disparado', _t_hoje() - interval '3 days', 'normal', 350);
SELECT _t_nf(1001, 1, 'efetivado', _t_hoje() - interval '3 hours', _t_hoje() - interval '2 hours', 'UN');
BEGIN;
SELECT _t_motor();
SELECT _t_eqt('DS.estado_desconhecido', _t_e('WP01', 'estado'), 'desconhecido');
SELECT _t_eq('DS.livro_a_caminho_3240', _t_e('WP01', 'a_caminho_ml')::numeric, 3240);
SELECT _t_eqt('DS.fonte_provisorio', _t_item(ARRAY['1001','1002'], 'estoque_fonte'), 'provisorio');
SELECT _t_eqt('DS.estado_no_item', _t_item(ARRAY['1001','1002'], 'estimativa_estado'), 'desconhecido');
SELECT _t_eq('DS.fisico_do_omie', _t_item(ARRAY['1001','1002'], 'estoque_fisico')::numeric, 0.5);
SELECT _t_eq('DS.acaminho_uma_vez', _t_item(ARRAY['1001','1002'], 'estoque_a_caminho')::numeric, 3.24);
SELECT _t_eq('DS.pp_da_politica', _t_item(ARRAY['1001','1002'], 'ponto_pedido')::numeric, 4.80);
SELECT _t_eqt('DS.compra_1_gl', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie') || 'x' || _t_item(ARRAY['1001','1002'], 'qtde_final'), '1002x1');
COMMIT;
SQL
} | PA -d "$1" -q; }

# NG — estado negativo (§4.5 linha 4): contagem só com o canister (303 ml, útil 153) e, depois do recálculo e do
#      ligar, 2.000 ml dosados ontem às 20h (depois da contagem das 18h): total útil ≈ −1.850 < −tolerância. A decisão
#      põe físico 0 (nunca o negativo): q = 6,90 → QT 9 × 100 = 900 < GL 3 × 350 = 1.050 → 9 QT. Com o negativo
#      cru, q passaria de 8,7 L.
cen_NG() { { base_wp01 0 30.3; cat <<'SQL'
SELECT _t_dose('PNEG-1', 'WP01', _t_hoje() - interval '4 hours', 2000);
BEGIN;
SELECT _t_motor();
SELECT _t_eqt('NG.estado_negativo', _t_e('WP01', 'estado'), 'negativo');
SELECT _t_assert('NG.util_negativo', _t_e('WP01', 'total_util_ml')::numeric < -1000, _t_e('WP01', 'total_util_ml'));
SELECT _t_eqt('NG.fonte_estimado', _t_item(ARRAY['1001','1002'], 'estoque_fonte'), 'estimado');
SELECT _t_eqt('NG.estado_no_item', _t_item(ARRAY['1001','1002'], 'estimativa_estado'), 'negativo');
SELECT _t_eq('NG.fisico_zero', _t_item(ARRAY['1001','1002'], 'estoque_fisico')::numeric, 0);
SELECT _t_eqt('NG.compra_9_qt', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie') || 'x' || _t_item(ARRAY['1001','1002'], 'qtde_final'), '1001x9');
COMMIT;
SQL
} | PA -d "$1" -q; }

# AL — política congelada por feed parado (§7.4): v1 de 5 dias atrás (o ligar recusa: tem mais de 48 h — TP007),
#      aceita pela RPC e ligada por config; o recálculo de hoje sai inválido (feed_parado). Com o desligador global
#      desligado não há alerta; ligado, UM alerta de política congelada (motivo feed_parado, citando a aplicada) e
#      nenhum outro.
cen_AL() { PA -d "$1" -q <<SQL
$LIGAR_SQL
SELECT _t_feed(_t_hoje() - interval '5 days');
SELECT _t_contar('44444444-0000-0000-0000-0000000000d1', _t_hoje() - interval '5 days' - interval '6 hours', 'WP01', 2, 0, 100.3);
SELECT _t_sem_jwt();
SELECT tint_politica_wp_recalcular(_t_hoje() - interval '5 days');
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SELECT _t_eqt('AL.ligar_com_mais_de_48h_TP007',
  _t_sqlstate(\$q\$SELECT tint_politica_wp_ligar((SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP01'), 'x')\$q\$), 'TP007');
SELECT tint_politica_wp_aceitar((SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP01'));
SELECT _t_sem_jwt();
UPDATE tint_politica_wp_config SET ativo = true, versao_aceita = (SELECT id FROM tint_politica_wp WHERE wp_codigo = 'WP01')
 WHERE wp_codigo = 'WP01';
SELECT tint_politica_wp_recalcular(now());
UPDATE company_config SET value = 'false' WHERE key = 'reposicao_politica_wp_oben_ativo';
SELECT _t_eq('AL.desligado_sem_alerta', (tint_politica_wp_alertar(now()) ->> 'alertas')::numeric, 0);
UPDATE company_config SET value = 'true' WHERE key = 'reposicao_politica_wp_oben_ativo';
SELECT tint_politica_wp_alertar(now());
SELECT _t_eq('AL.congelada_feed_parado', (SELECT count(*) FROM fornecedor_alerta
                                           WHERE tipo = 'outro' AND tipo_alerta = 'politica_wp_congelada' AND status = 'pendente_notificacao'
                                             AND metadata ->> 'wp_codigo' = 'WP01' AND metadata ->> 'motivo' = 'feed_parado'), 1);
SELECT _t_eqt('AL.cita_a_aplicada', (SELECT metadata ->> 'aplicada_id' FROM fornecedor_alerta WHERE tipo_alerta = 'politica_wp_congelada'),
              (SELECT min(id)::text FROM tint_politica_wp WHERE wp_codigo = 'WP01'));
SELECT _t_eq('AL.so_um_alerta', (SELECT count(*) FROM fornecedor_alerta), 1);
-- um 2º WP ligado não é calado pelo alerta aberto do 1º (dedup por WP)
UPDATE tint_politica_wp_config SET ativo = true, versao_aceita = (SELECT min(id) FROM tint_politica_wp WHERE wp_codigo = 'WP08')
 WHERE wp_codigo = 'WP08';
SELECT tint_politica_wp_alertar(now());
SELECT _t_eq('AL.segundo_wp_nao_calado', _t_alertas('politica_wp_congelada', 'WP08'), 1);
-- a congelada aberta não cala o recálculo parado do mesmo WP (dedup por tipo_alerta)
SELECT tint_politica_wp_alertar(now() + interval '3 days');
SELECT _t_eq('AL.congelada_nao_cala_recalculo', _t_alertas('politica_wp_recalculo_parado', 'WP01'), 1);
SELECT _t_eq('AL.congelada_segue_uma', _t_alertas('politica_wp_congelada', 'WP01'), 1);
SQL
}

# PERF — custo da decisão WP e do motor sob o statement_timeout de 120 s (fora do CENARIOS padrão; só com MEDIR=1).
#        Volume PESSIMISTA por WP: 4 doses por dia em cada um dos 6 WP desde 26/01 (~1.260/WP/ano; a prod tem ~660:
#        9,3 mil doses em 14 WP, psql-ro 2026-12-06) e UMA extração por dia (a prod tem 52 no total). Os 6 WP com
#        contagem e ligados. Mede a decisão (como a edge) e o motor inteiro, ligado e desligado. O custo é do
#        estimador do catálogo inteiro (`tint_estoque_wp_estimado_em_interno`, ~5,7 s/WP aqui). O assert é o limite
#        DURO: decisão e motor ligado × 14/6 (os 14 WP de prod) abaixo dos 120 s. Medido em 2026-12-06 (M2, PG17):
#        decisão 34,5–38,6 s (2 rodadas) → ~81–90 s projetado, ACIMA da margem de 60 s que esta prova pedia de
#        início (achado no PR; follow-up: otimizar o estimador). Com volume de prod (2 doses/dia/WP, extração
#        semanal): 8,9 s → ~21 s.
cen_PERF() { PA -d "$1" -q <<SQL
$PRELUDIO_LIGAR
$LIGAR_SQL
DO \$p\$
DECLARE d date; v uuid;
BEGIN
  FOR d IN SELECT g::date FROM generate_series(date '2026-01-26', _t_dia() - 1, interval '1 day') g LOOP  -- a extração do dia completa à meia-noite seguinte: a série só conta completa_em <= p_agora
    v := gen_random_uuid();
    INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
    VALUES (v, 'oben', 'M01', 'incremental', d::timestamp AT TIME ZONE 'America/Sao_Paulo',
            (d + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo', (d + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo',
            (d + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo' + interval '30 minutes');
    INSERT INTO tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate, consultado_em,
                                        total_lotes, criada_em, completa_em)
    VALUES (v, 'oben', 'M01', 'incremental', d::timestamp AT TIME ZONE 'America/Sao_Paulo',
            (d + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo', (d + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo', 1,
            (d + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo', (d + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo');
  END LOOP;
END \$p\$;
INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
SELECT 'oben', 'M01', 'P' || w.c || '-' || d::date || '-' || h, (d::date + make_time(h, 0, 0)) AT TIME ZONE 'America/Sao_Paulo', 'valida',
       (d::date + make_time(h, 0, 0)) AT TIME ZONE 'America/Sao_Paulo', (d::date + make_time(h, 0, 0)) AT TIME ZONE 'America/Sao_Paulo',
       gen_random_uuid()
  FROM (VALUES ('WP01'), ('WP08'), ('WP09'), ('WP69'), ('WP71'), ('WP02')) w(c),
       generate_series(date '2026-01-26', _t_dia() - 1, interval '1 day') d, unnest(ARRAY[9, 11, 14, 16]) h;
INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml,
                                  data_dosagem, sync_run_id, run_criado_em)
SELECT p.account, p.store_code, p.preparacao_id, 1, 'x', _t_wp(substr(p.preparacao_id, 2, 4)), 75, p.data_dosagem, p.sync_run_id, p.run_criado_em
  FROM tint_consumo_preparacao p;
SELECT _t_feed_hoje();
SELECT _t_contar('44444444-0000-0000-0000-0000000000f' || n, _t_hoje() - interval '6 hours', w, 2, 0, 100.3)
  FROM (VALUES (1, 'WP01'), (2, 'WP08'), (3, 'WP09'), (4, 'WP69'), (5, 'WP71'), (6, 'WP02')) x(n, w);
SELECT _t_sem_jwt();
CREATE TABLE _perf (etapa text, ms numeric);
INSERT INTO _perf SELECT 'recalcular', extract(epoch FROM clock_timestamp() - t) * 1000
  FROM (SELECT clock_timestamp() AS t) t0, LATERAL (SELECT tint_politica_wp_recalcular(_t_hoje())) r;
SELECT _t_ligar(w) FROM unnest(ARRAY['WP01', 'WP08', 'WP09', 'WP69', 'WP71']) w;
SELECT _t_como('authenticated', '00000000-0000-0000-0000-0000000000a1');
SELECT tint_politica_wp_aceitar((SELECT max(id) FROM tint_politica_wp WHERE wp_codigo = 'WP02'));
SELECT _t_sem_jwt();
UPDATE tint_politica_wp_config SET ativo = true, versao_aceita = (SELECT max(id) FROM tint_politica_wp WHERE wp_codigo = 'WP02')
 WHERE wp_codigo = 'WP02';
SELECT _t_como('service_role');
DO \$m\$
DECLARE t timestamptz; n int;
BEGIN
  t := clock_timestamp();
  SELECT count(*) INTO n FROM tint_politica_wp_decisao_em('OBEN', now());
  INSERT INTO _perf VALUES ('decisao_' || n || '_wp', extract(epoch FROM clock_timestamp() - t) * 1000);
  t := clock_timestamp();
  PERFORM gerar_pedidos_sugeridos_ciclo('OBEN', _t_dia());
  INSERT INTO _perf VALUES ('motor_ligado', extract(epoch FROM clock_timestamp() - t) * 1000);
  UPDATE company_config SET value = 'false' WHERE key = 'reposicao_politica_wp_oben_ativo';
  t := clock_timestamp();
  PERFORM gerar_pedidos_sugeridos_ciclo('OBEN', _t_dia());
  INSERT INTO _perf VALUES ('motor_desligado', extract(epoch FROM clock_timestamp() - t) * 1000);
END \$m\$;
SELECT _t_sem_jwt();
SELECT _t_assert('PERF.' || etapa, CASE WHEN etapa LIKE 'decisao%' OR etapa = 'motor_ligado' THEN ms * 14 / 6 < 120000 ELSE ms < 120000 END,
                 round(ms) || ' ms') FROM _perf ORDER BY etapa;
SELECT _t_assert('PERF.volume', (SELECT count(*) >= 7000 FROM tint_consumo_corante) AND (SELECT count(*) >= 300 FROM tint_consumo_extracoes),
                 (SELECT count(*) FROM tint_consumo_corante) || ' doses, ' || (SELECT count(*) FROM tint_consumo_extracoes) || ' extrações');
SQL
}

# SU — compra suspensa na ÂNCORA e no SKU FINAL (o GL escolhido) seguram a linha WP; reativada, ela volta.
cen_SU() { { base_wp01 1 30.3; cat <<'SQL'
SELECT _t_motor();
SELECT _t_eqt('SU.pre_gl_escolhido', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie') || 'x' || _t_item(ARRAY['1001','1002'], 'qtde_final'), '1002x2');
INSERT INTO reposicao_compra_suspensa (empresa, sku_codigo_omie, motivo, origem, revisar_em)
VALUES ('OBEN', '1001', 'prova', 'ciclo_ui', _t_dia() + 30);
SELECT _t_motor();
SELECT _t_eq('SU.ancora_suspensa_segura', _t_n(ARRAY['1001','1002']), 0);
SELECT _t_assert('SU.ancora_logou', EXISTS (SELECT 1 FROM reposicao_compra_suspensa_log), '');
UPDATE reposicao_compra_suspensa SET reativado_em = now() WHERE sku_codigo_omie::text = '1001';
SELECT _t_motor();
SELECT _t_eq('SU.reativada_volta', _t_n(ARRAY['1001','1002']), 1);
INSERT INTO reposicao_compra_suspensa (empresa, sku_codigo_omie, motivo, origem, revisar_em)
VALUES ('OBEN', '1002', 'prova', 'ciclo_ui', _t_dia() + 30);
SELECT _t_motor();
SELECT _t_eq('SU.sku_final_suspenso_segura', _t_n(ARRAY['1001','1002']), 0);
SQL
} | PA -d "$1" -q; }

# AD1 — anti-dup, ordem oportunidade → normal: uma oportunidade PENDENTE de GL reserva o GRUPO; a sugestão normal de
#       QT do WP01 não sai. Expirada, libera no ciclo seguinte.
cen_AD1() { { base_wp01 2 100.3; cat <<'SQL'
SELECT _t_pedido('1002', 1, 'pendente_aprovacao', now(), 'oportunidade_aumento', 300);
SELECT _t_motor();
SELECT _t_eq('AD1.oport_gl_segura_qt', _t_n(ARRAY['1001','1002']), 0);
SELECT _t_eq('AD1.nao_wp_segue', _t_n(ARRAY['9001']), 1);
UPDATE pedido_compra_sugerido SET status = 'expirado_sem_aprovacao' WHERE tipo_ciclo = 'oportunidade_aumento';
SELECT _t_motor();
SELECT _t_eqt('AD1.expirada_libera', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie') || 'x' || _t_item(ARRAY['1001','1002'], 'qtde_final'), '1001x6');
SQL
} | PA -d "$1" -q; }

# AD3 — o outro sentido do par: a oportunidade é de QT e a normal escolheria o GL.
cen_AD3() { { base_wp01 1 30.3; cat <<'SQL'
SELECT _t_pedido('1001', 1, 'pendente_aprovacao', now(), 'oportunidade_aumento', 100);
SELECT _t_motor();
SELECT _t_eq('AD3.oport_qt_segura_gl', _t_n(ARRAY['1001','1002']), 0);
UPDATE pedido_compra_sugerido SET status = 'expirado_sem_aprovacao' WHERE tipo_ciclo = 'oportunidade_aumento';
SELECT _t_motor();
SELECT _t_eqt('AD3.expirada_libera_gl', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie'), '1002');
SQL
} | PA -d "$1" -q; }

# AD2 — ordem normal → oportunidade: a sugestão normal de QT do WP01 reserva o grupo; a oportunidade do GL não é
#       ofertada (a do não-WP 9002 é: controle de que a oferta funciona). A visão de oportunidades vira tabela.
#       AD2b: o GL na normal (2 GL) segura a oportunidade do QT.
cen_AD2() { { base_wp01 2 100.3; cat <<'SQL'
CREATE TABLE _voeh AS SELECT * FROM v_oportunidade_economica_hoje WITH NO DATA;
DROP VIEW v_oportunidade_economica_hoje CASCADE;
ALTER TABLE _voeh RENAME TO v_oportunidade_economica_hoje;
INSERT INTO v_oportunidade_economica_hoje (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, cenario,
                                           qtde_oportunidade, preco_item_eoq, economia_bruta_estimada)
VALUES ('OBEN', 1002, 'WP01.3900GL CONCENTRADO PRETO', 'Sayerlack', 'aumento_apenas', 1, 350, 10),
       ('OBEN', 9002, 'LIXA B', 'Sayerlack', 'aumento_apenas', 2, 30, 5);
SELECT _t_motor();
SELECT _t_eqt('AD2.pre_normal_qt', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie'), '1001');
SELECT gerar_pedidos_oportunidade_ciclo('OBEN', _t_dia(), ARRAY['aumento_apenas']);
SELECT _t_eq('AD2.normal_qt_segura_oport_gl', (SELECT count(*) FROM pedido_compra_item pci JOIN pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
                                                WHERE pcs.tipo_ciclo = 'oportunidade_aumento' AND pci.sku_codigo_omie = '1002'), 0);
SELECT _t_eq('AD2.controle_oport_nao_wp', (SELECT count(*) FROM pedido_compra_item pci JOIN pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
                                            WHERE pcs.tipo_ciclo = 'oportunidade_aumento' AND pci.sku_codigo_omie = '9002'), 1);
SQL
} | PA -d "$1" -q; }
cen_AD2B() { { base_wp01 1 30.3; cat <<'SQL'
CREATE TABLE _voeh AS SELECT * FROM v_oportunidade_economica_hoje WITH NO DATA;
DROP VIEW v_oportunidade_economica_hoje CASCADE;
ALTER TABLE _voeh RENAME TO v_oportunidade_economica_hoje;
INSERT INTO v_oportunidade_economica_hoje (empresa, sku_codigo_omie, sku_descricao, fornecedor_nome, cenario,
                                           qtde_oportunidade, preco_item_eoq, economia_bruta_estimada)
VALUES ('OBEN', 1001, 'WP01.3900QT CONCENTRADO PRETO', 'Sayerlack', 'aumento_apenas', 3, 100, 10);
SELECT _t_motor();
SELECT _t_eqt('AD2B.pre_normal_gl', _t_item(ARRAY['1001','1002'], 'sku_codigo_omie'), '1002');
SELECT gerar_pedidos_oportunidade_ciclo('OBEN', _t_dia(), ARRAY['aumento_apenas']);
SELECT _t_eq('AD2B.normal_gl_segura_oport_qt', (SELECT count(*) FROM pedido_compra_sugerido WHERE tipo_ciclo = 'oportunidade_aumento'), 0);
SQL
} | PA -d "$1" -q; }

# T — tick com auto-aprovação LIGADA sobre um pedido elegível em tudo (régua, 3 compras de referência, delta, preço,
#     qtde): T0 sem item de política → APROVA (o controle de que a elegibilidade é real); T1 com UM item de política
#     (o GL) → NÃO aprova; segue pendente para o humano.
tick_sql() { cat <<SQL
INSERT INTO company_config (key, value) VALUES ('reposicao_alerta_pedido_valor_minimo', '500'),
  ('reposicao_alerta_pedido_fornecedor_ilike', 'Sayer%'), ('reposicao_auto_aprovacao_ativa', 'true'),
  ('reposicao_auto_aprovacao_delta_max', '0.2'), ('reposicao_auto_aprovacao_cooldown_falha_horas', '24');
INSERT INTO pedido_compra_sugerido (empresa, fornecedor_nome, status, data_ciclo, valor_total, num_skus, tipo_ciclo)
SELECT 'OBEN', 'Sayerlack', 'disparado', _t_dia() - d, 1000, 2, 'normal' FROM unnest(ARRAY[10, 20, 30]) d;
WITH p AS (INSERT INTO pedido_compra_sugerido (empresa, fornecedor_nome, status, data_ciclo, valor_total, num_skus, tipo_ciclo)
           VALUES ('OBEN', 'Sayerlack', 'pendente_aprovacao', _t_dia(), 1000, 2, 'normal') RETURNING id)
INSERT INTO pedido_compra_item (pedido_id, sku_codigo_omie, qtde_sugerida, qtde_final, preco_unitario, valor_linha, politica_wp_id)
SELECT p.id, v.s, v.q, v.q, v.pr, v.q * v.pr, v.pol FROM p,
  (VALUES ('9001', 10, 50, NULL::bigint), ('1002', 1, 500, $1)) v(s, q, pr, pol);
SELECT reposicao_alerta_pedido_minimo_tick();
SQL
}
cen_T0() { { tick_sql NULL; cat <<'SQL'
SELECT _t_eqt('T0.elegivel_aprova', (SELECT status || '|' || aprovado_por FROM pedido_compra_sugerido WHERE data_ciclo = _t_dia()),
              'aprovado_aguardando_disparo|auto:sayerlack-v2');
SQL
} | PA -d "$1" -q; }
cen_T1() { { tick_sql 777; cat <<'SQL'
SELECT _t_eqt('T1.misto_nao_aprova', (SELECT status || '|' || COALESCE(aprovado_por, '-') FROM pedido_compra_sugerido WHERE data_ciclo = _t_dia()),
              'pendente_aprovacao|-');
SELECT _t_eq('T1.sem_log_de_auto', (SELECT count(*) FROM reposicao_auto_aprovacao_log), 0);
SQL
} | PA -d "$1" -q; }

# P — PARIDADE por duas execuções independentes: o MESMO seed num banco com o motor de prod (clone do template, sem a
#     migration) e noutro com a migration; as linhas de negócio do ciclo (cabeçalho + item, sem ids/carimbos e sem
#     as 4 colunas novas) exportadas e comparadas por EXCEPT ALL nos dois sentidos. O seed exercita o legado inteiro:
#     não-WP disparando e não, WP com e sem grupo, semente, pedido do app em trânsito (em_transito × pendente Omie).
seed_par() { cat <<'SQL'
SELECT _t_feed(_t_hoje());
SELECT _t_feed_hoje();
SELECT _t_contar('44444444-0000-0000-0000-0000000000c1', _t_hoje() - interval '6 hours', 'WP01', 1, 0, 30.3);
SELECT _t_contar('44444444-0000-0000-0000-0000000000c2', _t_hoje() - interval '6 hours', 'WP69', 0, 0, 30.3);
SELECT _t_contar('44444444-0000-0000-0000-0000000000c3', _t_hoje() - interval '6 hours', 'WP08', 1, 0, 50.3);
SELECT _t_sem_jwt();
SELECT _t_pedido('8002', 1, 'disparado', _t_hoje() - interval '2 days', 'normal', 350);
UPDATE sku_parametros SET ponto_pedido = 0.5, estoque_maximo = 4 WHERE sku_codigo_omie = 1001;   -- o legado dispara
UPDATE sku_estoque_atual SET estoque_fisico = 0.2 WHERE sku_codigo_omie = '1001';
UPDATE inventory_position SET saldo = 0.2 WHERE omie_codigo_produto = 1001;
UPDATE sku_estoque_atual SET estoque_pendente_entrada = 0 WHERE sku_codigo_omie = '1002';
SQL
}
# par_exporta <db_pre> → arquivo com as linhas do motor de prod
par_pre() {
  local pre=$1
  PA -q -d postgres -c "DROP DATABASE IF EXISTS $pre" -c "CREATE DATABASE $pre TEMPLATE tpl STRATEGY FILE_COPY" >/dev/null
  # (chamada sob `||`, o set -e não vale aqui: cada passo devolve o próprio erro)
  { seed_par; echo "SELECT _t_motor();"; } | PA -d "$pre" -q || return 1
  PA -d "$pre" -tA -c "COPY (SELECT sku, j::text FROM _t_linhas()) TO STDOUT" > "$TMP/$pre.copy" || return 1
}
cen_P1() {
  par_pre "$1_pre" || return 1
  { seed_par; cat <<SQL
SELECT _t_motor();
CREATE TABLE _par_pre (sku text, j jsonb);
\\copy _par_pre FROM '$TMP/$1_pre.copy'
CREATE TABLE _par_pos AS SELECT * FROM _t_linhas();
SELECT _t_assert('P1.nao_trivial', (SELECT count(*) >= 3 FROM _par_pre), (SELECT count(*)::text FROM _par_pre));
SELECT _t_eq('P1.pre_menos_pos', (SELECT count(*) FROM (SELECT * FROM _par_pre EXCEPT ALL SELECT * FROM _par_pos) x), 0);
SELECT _t_eq('P1.pos_menos_pre', (SELECT count(*) FROM (SELECT * FROM _par_pos EXCEPT ALL SELECT * FROM _par_pre) x), 0);
SELECT _t_eq('P1.colunas_novas_nulas', (SELECT count(*) FROM pedido_compra_item WHERE politica_wp_id IS NOT NULL OR estoque_fonte IS NOT NULL
                                          OR estimativa_estado IS NOT NULL OR estoque_wp_total_l IS NOT NULL), 0);
SQL
  } | PA -d "$1" -q
}
# P2 — piloto LIGADO (WP01 e WP69) só no banco da migration: os SKUs FORA do piloto saem idênticos (item inteiro); o
#      cabeçalho de cada pedido difere só pelo que as linhas do piloto somam (valor e nº de SKUs), e o resto dele é
#      igual; o valor do cabeçalho é a soma dos itens nos dois (o mínimo de faturamento do tick lê o cabeçalho).
cen_P2() {
  par_pre "$1_pre" || return 1
  { seed_par; cat <<SQL
$PRELUDIO_LIGAR
$LIGAR_SQL
SELECT tint_politica_wp_recalcular(_t_hoje());
SELECT _t_ligar('WP01'); SELECT _t_ligar('WP69');
SELECT _t_motor();
CREATE TABLE _par_pre (sku text, j jsonb);
\\copy _par_pre FROM '$TMP/$1_pre.copy'
CREATE TABLE _par_pos AS SELECT * FROM _t_linhas();
CREATE TABLE _piloto AS SELECT unnest(ARRAY['1001','1002','6901','6902']) AS sku;
SELECT _t_assert('P2.piloto_mudou_algo', (SELECT count(*) FROM pedido_compra_item WHERE politica_wp_id IS NOT NULL) >= 2, '');
SELECT _t_assert('P2.nao_trivial_fora', (SELECT count(*) >= 2 FROM _par_pre WHERE sku NOT IN (SELECT sku FROM _piloto)), '');
SELECT _t_eq('P2.fora_pre_menos_pos', (SELECT count(*) FROM (SELECT sku, j - 'h' FROM _par_pre WHERE sku NOT IN (SELECT sku FROM _piloto)
                                                            EXCEPT ALL SELECT sku, j - 'h' FROM _par_pos WHERE sku NOT IN (SELECT sku FROM _piloto)) x), 0);
SELECT _t_eq('P2.fora_pos_menos_pre', (SELECT count(*) FROM (SELECT sku, j - 'h' FROM _par_pos WHERE sku NOT IN (SELECT sku FROM _piloto)
                                                            EXCEPT ALL SELECT sku, j - 'h' FROM _par_pre WHERE sku NOT IN (SELECT sku FROM _piloto)) x), 0);
-- cabeçalho, por pedido (fornecedor + grupo): o resto igual; valor e nº de SKUs fora do piloto iguais
CREATE TABLE _cab AS
  SELECT lado, j -> 'h' ->> 'fornecedor_nome' AS f, COALESCE(j -> 'h' ->> 'grupo_codigo', '') AS g,
         (j -> 'h') - 'valor_total' - 'num_skus' - 'delta_vs_anterior_perc' AS resto,
         (j -> 'h' ->> 'valor_total')::numeric AS valor_total, (j -> 'h' ->> 'num_skus')::int AS num_skus,
         sum((j ->> 'valor_linha')::numeric) FILTER (WHERE sku NOT IN (SELECT sku FROM _piloto)) AS valor_fora,
         count(*) FILTER (WHERE sku NOT IN (SELECT sku FROM _piloto)) AS n_fora,
         sum((j ->> 'valor_linha')::numeric) AS valor_itens, count(*) AS n_itens
    FROM (SELECT 'pre' AS lado, * FROM _par_pre UNION ALL SELECT 'pos', * FROM _par_pos) x
   GROUP BY 1, 2, 3, 4, 5, 6;
SELECT _t_eq('P2.cab_resto_igual', (SELECT count(*) FROM (SELECT f, g, resto FROM _cab WHERE lado = 'pre'
                                                          EXCEPT ALL SELECT f, g, resto FROM _cab WHERE lado = 'pos') x)
                                  + (SELECT count(*) FROM (SELECT f, g, resto FROM _cab WHERE lado = 'pos'
                                                          EXCEPT ALL SELECT f, g, resto FROM _cab WHERE lado = 'pre') x), 0);
SELECT _t_eq('P2.cab_fora_igual', (SELECT count(*) FROM _cab a JOIN _cab b ON b.f = a.f AND b.g = a.g AND b.lado = 'pos'
                                    WHERE a.lado = 'pre' AND (a.valor_fora IS DISTINCT FROM b.valor_fora OR a.n_fora <> b.n_fora)), 0);
SELECT _t_eq('P2.cab_valor_e_soma_dos_itens', (SELECT count(*) FROM _cab WHERE valor_total <> valor_itens OR num_skus <> n_itens), 0);
SQL
  } | PA -d "$1" -q
}

CENARIOS="${CENARIOS_SO:-R V M L SU AD1 AD3 AD2 AD2B T0 T1 P1 P2 FU DS NG AL}"
# MEDIR=1: só a medição de custo (PERF), com os tempos no detalhe de cada assert — evidência, não gate do CI.
if [ "${MEDIR:-}" = 1 ]; then CENARIOS=PERF; NESP_SO=5; fi
NESP="${NESP_SO:-160}"   # nº EXATO de asserts: assert que some (cenário que parou no meio) é falha, não verde

# suite <migration> [<corretiva>] → imprime RES|nome|ok|detalhe de todos os asserts. As duas numa transação, em ordem
# (em prod: a 20261205160000 já aplicada e a corretiva por cima).
suite() {
  local mig=$1 cor=${2:-$COR} c db
  PA -q -d postgres -c "DROP DATABASE IF EXISTS tplm" -c "CREATE DATABASE tplm TEMPLATE tpl STRATEGY FILE_COPY" >/dev/null
  if ! PA -d tplm -q --single-transaction -f "$mig" -f "$cor" >/dev/null 2>"$TMP/apply.err"; then
    echo "RES|APPLY|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
    return 0
  fi
  for c in $CENARIOS; do
    # shellcheck disable=SC2018,SC2019  # nome de cenário é ASCII fixo — sem acento a preservar
    db="$(echo "s_$c" | tr 'A-Z' 'a-z')"
    PA -q -d postgres -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db TEMPLATE tplm STRATEGY FILE_COPY" >/dev/null
    "cen_$c" "$db" >/dev/null 2>"$TMP/$db.err" || echo "RES|$c.EXEC|f|$(head -c 400 "$TMP/$db.err" | tr '\n' ' ')"
    PA -d "$db" -tA -c "SELECT 'RES|' || nome || '|' || CASE WHEN ok THEN 't' ELSE 'f' END || '|' || COALESCE(detalhe, '') FROM _t_res ORDER BY ord" 2>/dev/null || true
  done
}

falhas_de() { grep '^RES|' | awk -F'|' '$3 != "t" {print $2}' | sort | tr '\n' ' ' | sed 's/ $//'; }

# ═════════════════════════════ CONTROLE (migration real) ═════════════════════════════
echo "════ CONTROLE — migration real ════"
CTRL="$(suite "$MIG")"
NTOT="$(printf '%s\n' "$CTRL" | grep -c '^RES|' || true)"
FCTRL="$(printf '%s\n' "$CTRL" | falhas_de)"
NFCTRL="$(printf '%s\n' "$CTRL" | grep '^RES|' | awk -F'|' '$3 != "t"' | wc -l | tr -d ' ')"
printf '%s\n' "$CTRL" | grep '^RES|' | awk -F'|' '$3 != "t" {print "  ✗ " $2 " — " $4}'
echo "PASS=$((NTOT - NFCTRL))  FAIL=$NFCTRL"
if [ "${MEDIR:-}" = 1 ]; then
  printf '%s\n' "$CTRL" | grep '^RES|PERF' | awk -F'|' '{print "  medido: " $2 " = " $4}'
fi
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
  local nome=$1 esperado=$2 mig=$3 cor=${4:-$COR} got
  # FALS_SO (regex sobre o nome) roda só parte das sabotagens — para depurar; a evidência é a rodada completa.
  if [ -n "${FALS_SO:-}" ] && ! [[ $nome =~ $FALS_SO ]]; then return 0; fi
  got="$(suite "$mig" "$cor" | falhas_de)"
  if [ "$got" = "$esperado" ]; then
    echo "  ✓ $nome: vermelho EXATO [$got]"
    VERM=$((VERM + 1))
  else
    echo "  ✗ $nome: esperado [$esperado], veio [$got]"
    FALSOS=$((FALSOS + 1))
  fi
}
# Trocas exatas: cada âncora tem de existir exatamente 1 vez; senão a sabotagem aborta (no-op).
TROCA='import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src).read()
args = sys.argv[3:]
for i in range(0, len(args), 2):
    a, b = args[i], args[i + 1]
    assert s.count(a) == 1, ("ancora", s.count(a), a[:80])
    s = s.replace(a, b)
open(dst, "w").write(s)'
# troca <saida> <âncora> <novo> [<âncora> <novo> ...]
troca() {
  local out=$1; shift
  python3 -c "$TROCA" "$MIG" "$out" "$@"
  if cmp -s "$MIG" "$out"; then echo "✗ sabotagem no-op"; exit 1; fi
  return 0
}
# trocac <saida> <âncora> <novo> [...] — o mesmo, na corretiva pré-piloto ($COR)
trocac() {
  local out=$1; shift
  python3 -c "$TROCA" "$COR" "$out" "$@"
  if cmp -s "$COR" "$out"; then echo "✗ sabotagem no-op"; exit 1; fi
  return 0
}
# A PÓS confere o md5 do tick e da oportunidade: a sabotagem do CÓDIGO deles neutraliza essa camada no mesmo arquivo
# (a camada da PÓS é provada à parte, na F4b).
POS_TICK="IS DISTINCT FROM 'fbf2f58a2df761a5ddd90c011d940786' THEN"
POS_OPORT="IS DISTINCT FROM '8da9fd081a092868676bec761be45fb2' THEN"

echo "════ FALSIFICAÇÕES ════"
# F1 — política: ml → L sem a conversão (pp e máx em ml no lugar de L; só um dos dois a CHECK máx ≥ pp já barra).
troca "$TMP/f1.sql" "CASE WHEN v_valida THEN ceil(v_pp / 10) / 100 END," "CASE WHEN v_valida THEN v_pp END," \
  "CASE WHEN v_valida THEN ceil(v_max / 10) / 100 END," "CASE WHEN v_valida THEN v_max END,"
fals F1-ml-litro-politica "AD1.expirada_libera AD2.pre_normal_qt DS.compra_1_gl DS.pp_da_politica FU.aceita_motor_pp_v2 FU.motor_compra_v1 FU.motor_max_v1 FU.motor_pp_v1 FU.v2_pp_dobrou M.max_wp69 M.pp_wp08 M.wp08_qtde M.wp08_semente_com_contagem_sku M.wp69_pp M.wp69_qtde NG.compra_9_qt R.sr_max R.sr_pp R.sr_qtde R.sr_sku R.v1_max_l R.v1_pp_l SU.pre_gl_escolhido V.max_v1 V.pp_v1 V.qtde" "$TMP/f1.sql"
# F2 — decisão: estoque em ml no lugar de L (÷1000 → ÷1).
troca "$TMP/f2.sql" "ELSE floor(e.total_util_ml) / 1000 END AS fisico," "ELSE floor(e.total_util_ml) / 1 END AS fisico,"
fals F2-ml-litro-estoque "AD1.expirada_libera AD2.normal_qt_segura_oport_gl AD2.pre_normal_qt AD2B.normal_gl_segura_oport_qt AD2B.pre_normal_gl AD3.expirada_libera_gl FU.aceita_motor_pp_v2 FU.motor_compra_v1 FU.motor_max_v1 FU.motor_pp_v1 FU.motor_segue_v1 M.wp08_fisico_da_contagem M.wp08_fonte M.wp08_qtde M.wp08_semente_com_contagem_sku M.wp69_dispara_sku M.wp69_equiv_incompleta_com_rastro M.wp69_pp M.wp69_qtde P2.piloto_mudou_algo R.auth_politica_id_igual R.sr_acaminho R.sr_estado R.sr_fisico R.sr_fonte R.sr_max R.sr_politica_id R.sr_pp R.sr_qtde R.sr_sku SU.ancora_logou SU.pre_gl_escolhido SU.reativada_volta V.acaminho_324_uma_vez V.estado_no_item V.fisico V.max_v1 V.politica_id_v1 V.pp_v1 V.preco_app V.qtde V.sku_menor_desembolso V.uma_linha_no_grupo V.wp_sem_teto" "$TMP/f2.sql"
# F3 — fallback: a decisão lê a versão MAIS NOVA, válida ou não, aplicada ou não.
troca "$TMP/f3.sql" "WHERE pw.empresa = p_empresa AND pw.valida AND pw.aplicada_em IS NOT NULL AND pw.aplicada_em <= p_agora" \
  "WHERE pw.empresa = p_empresa"
fals F3-sem-fallback "FU.motor_compra_v1 FU.motor_max_v1 FU.motor_pp_v1 FU.motor_segue_v1 V.acaminho_324_uma_vez V.estado_no_item V.fisico V.max_v1 V.politica_id_v1 V.pp_v1 V.preco_app V.qtde V.sku_menor_desembolso V.uma_linha_no_grupo V.wp_sem_teto" "$TMP/f3.sql"
# F4a — tick sem o veto (PÓS do md5 neutralizada): o pedido misto é auto-aprovado.
troca "$TMP/f4a.sql" "       AND NOT EXISTS (SELECT 1 FROM public.pedido_compra_item pci_wp
                        WHERE pci_wp.pedido_id = r.pedido_id AND pci_wp.politica_wp_id IS NOT NULL) THEN" " THEN" \
  "$POS_TICK" "IS NULL THEN"
fals F4a-tick-sem-veto "T1.misto_nao_aprova T1.sem_log_de_auto" "$TMP/f4a.sql"
# F4b — a mesma sabotagem com a PÓS intacta: a migration ABORTA (POS-T1).
troca "$TMP/f4b.sql" "       AND NOT EXISTS (SELECT 1 FROM public.pedido_compra_item pci_wp
                        WHERE pci_wp.pedido_id = r.pedido_id AND pci_wp.politica_wp_id IS NOT NULL) THEN" " THEN"
fals F4b-pos-barra-tick "APPLY" "$TMP/f4b.sql"
# F5 — oportunidade sem a reserva por grupo (normal → oportunidade) nas DUAS camadas (o CTE da oferta e o re-check do
#      INSERT dos itens): só o SKU exato bloqueia.
troca "$TMP/f5.sql" "AND (pcin.sku_codigo_omie = voeh.sku_codigo_omie::text
                   OR pcin.sku_codigo_omie IN (SELECT wpp.sku_par FROM wp_piloto wpp WHERE wpp.sku = voeh.sku_codigo_omie::text))" \
  "AND (pcin.sku_codigo_omie = voeh.sku_codigo_omie::text)" \
  "AND (pcin.sku_codigo_omie = o.sku_codigo_omie::text
                 OR pcin.sku_codigo_omie IN (SELECT wpp.sku_par FROM wp_piloto wpp WHERE wpp.sku = o.sku_codigo_omie::text))" \
  "AND (pcin.sku_codigo_omie = o.sku_codigo_omie::text)" "$POS_OPORT" "IS NULL THEN"
fals F5-oport-sem-grupo "AD2.normal_qt_segura_oport_gl AD2B.normal_gl_segura_oport_qt" "$TMP/f5.sql"
# F5a — só a camada do CTE: o cabeçalho da oferta nasce (AD2B conta cabeçalhos); o item segue barrado pelo re-check do
#       INSERT (AD2 conta itens). O re-check sozinho é inalcançável com o CTE intacto (o cabeçalho nem nasce).
troca "$TMP/f5a.sql" "AND (pcin.sku_codigo_omie = voeh.sku_codigo_omie::text
                   OR pcin.sku_codigo_omie IN (SELECT wpp.sku_par FROM wp_piloto wpp WHERE wpp.sku = voeh.sku_codigo_omie::text))" \
  "AND (pcin.sku_codigo_omie = voeh.sku_codigo_omie::text)" "$POS_OPORT" "IS NULL THEN"
fals F5a-oport-cte-sem-grupo "AD2B.normal_gl_segura_oport_qt" "$TMP/f5a.sql"
# F6 — motor sem a reserva por grupo (oportunidade → normal).
troca "$TMP/f6.sql" "             OR (b.politica_wp_id IS NOT NULL
                 AND pci9.sku_codigo_omie IN (SELECT eq9.sku FROM equiv eq9 WHERE eq9.grupo_id = b.equiv_grupo)))" ")"
fals F6-motor-sem-grupo "AD1.oport_gl_segura_qt AD3.oport_qt_segura_gl" "$TMP/f6.sql"
# F7 — dente do COMPARADOR: um não-WP muda (máximo legado + 1) e a paridade tem de acusar.
troca "$TMP/f7.sql" "COALESCE(dw.max_ef, sp.estoque_maximo) AS estoque_maximo," "COALESCE(dw.max_ef, sp.estoque_maximo + 1) AS estoque_maximo,"
fals F7-paridade-acusa-nao-wp "M.wp02_sem_equiv_legado_qtde P1.pos_menos_pre P1.pre_menos_pos P2.cab_fora_igual P2.fora_pos_menos_pre P2.fora_pre_menos_pos" "$TMP/f7.sql"
# F8 — gate da decisão aberto: o employee (authenticated sem capacidade) lê. O anon segue barrado pelo ACL (não
#      executa a função): L.anon_sem_decisao fica verde aqui por desenho, a outra camada.
troca "$TMP/f8.sql" "OR COALESCE(private.cap_compras_ler(auth.uid()), false)) THEN" "OR true) THEN"
fals F8-gate-aberto "R.employee_recusado" "$TMP/f8.sql"
# F9 — o gate de estoque não confirmado segue valendo na estimativa (o semente com contagem fica preso).
troca "$TMP/f9.sql" "CASE WHEN dw.estoque_fonte = 'estimado' THEN false ELSE ge.grupo_nao_confirmado END AS grupo_nao_confirmado," \
  "ge.grupo_nao_confirmado AS grupo_nao_confirmado,"
fals F9-gate-na-estimativa "M.wp08_fisico_da_contagem M.wp08_fonte M.wp08_qtde M.wp08_semente_com_contagem_sku" "$TMP/f9.sql"
# F10 — embalagem pelo custo por litro (a regra de antes) no lugar do menor desembolso.
troca "$TMP/f10.sql" "THEN ceil(b0.wp_q / b0.wp_gl_conv) * b0.wp_gl_preco < ceil(b0.wp_q / b0.conv_ancora) * b0.wp_qt_preco" \
  "THEN b0.wp_gl_preco / b0.wp_gl_conv < b0.wp_qt_preco / b0.conv_ancora"
fals F10-custo-por-litro "AD1.expirada_libera AD2.pre_normal_qt FU.motor_compra_v1 M.wp08_qtde M.wp08_semente_com_contagem_sku NG.compra_9_qt R.sr_qtde R.sr_sku" "$TMP/f10.sql"
# F11 — o a caminho do Omie somado ao do livro (o GL em trânsito contado duas vezes).
troca "$TMP/f11.sql" "COALESCE(wpx.acaminho, ge.acaminho_grupo) AS acaminho_grupo," \
  "COALESCE(wpx.acaminho + ge.acaminho_grupo, ge.acaminho_grupo) AS acaminho_grupo,"
fals F11-acaminho-duas-vezes "DS.acaminho_uma_vez R.sr_acaminho V.acaminho_324_uma_vez" "$TMP/f11.sql"
# F12 — o motor deixa de filtrar o SKU desabilitado: o WP71 ligado no piloto passa a ser comprado.
troca "$TMP/f12.sql" "      AND sp.habilitado_reposicao_automatica = TRUE
" ""
fals F12-desabilitado-comprado "M.wp71_desabilitado_ligado_fora" "$TMP/f12.sql"

# ── Corretiva pré-piloto: os ramos de dinheiro do PR 5 (na 20261205160000) ──
# F13 — sem o fusível (pp E máx): a v2 que dobrou é aplicada sozinha e o motor compra com ela.
troca "$TMP/f13.sql" "        ELSIF v_pp > 0 AND (v_pp > v_apl.pp_ml * k.fusivel OR v_pp * k.fusivel < v_apl.pp_ml) THEN
          v_motivo_aceite := 'fusivel_pp';
        ELSIF v_max > 0 AND (v_max > v_apl.max_ml * k.fusivel OR v_max * k.fusivel < v_apl.max_ml) THEN
          v_motivo_aceite := 'fusivel_max';
" ""
fals F13-sem-fusivel "FU.alerta_aceite_pendente FU.alerta_cita_v2 FU.motor_compra_v1 FU.motor_max_v1 FU.motor_pp_v1 FU.motor_segue_v1 FU.relembra_em_7_dias FU.v2_motivo_fusivel_pp FU.v2_valida_nao_aplicada" "$TMP/f13.sql"
# F14 — só o fusível do pp: o do máx (que também dobrou) segura a v2 — a camada redundante fica VERDE no dinheiro.
troca "$TMP/f14.sql" "        ELSIF v_pp > 0 AND (v_pp > v_apl.pp_ml * k.fusivel OR v_pp * k.fusivel < v_apl.pp_ml) THEN
          v_motivo_aceite := 'fusivel_pp';
" ""
fals F14-sem-fusivel-pp "FU.v2_motivo_fusivel_pp" "$TMP/f14.sql"
# F15 — o provisório (desconhecido) sem o físico do Omie: cai no estoque legado do grupo, com o a caminho DUAS vezes.
troca "$TMP/f15.sql" "SELECT CASE WHEN dw.estoque_fonte = 'provisorio' THEN ge.fisico_grupo ELSE dw.fisico_ef END AS fisico," \
  "SELECT dw.fisico_ef AS fisico,"
fals F15-provisorio-sem-fisico-omie "DS.acaminho_uma_vez DS.compra_1_gl DS.estado_no_item DS.fisico_do_omie DS.fonte_provisorio DS.pp_da_politica" "$TMP/f15.sql"
# F16 — o negativo sem o piso: o físico negativo vai ao motor e a compra infla.
troca "$TMP/f16.sql" "                  WHEN e.estado = 'negativo' THEN 0::numeric
" ""
fals F16-negativo-sem-piso "NG.compra_9_qt NG.fisico_zero" "$TMP/f16.sql"

# ── Corretiva pré-piloto: a 20261206180000, uma guarda por vez ──
# A PÓS-1 confere o md5 de cada corpo: sabotar o CÓDIGO neutraliza essa camada no mesmo arquivo (provada à parte, C14).
POS1_COR="    IF md5(r.prosrc) IS DISTINCT FROM r.este THEN"
# C1 — sem o alerta de política congelada.
trocac "$TMP/c1.sql" "       WHERE NOT u.valida" "       WHERE false" "$POS1_COR" "    IF false THEN"
fals C1-sem-alerta-congelada "AL.cita_a_aplicada AL.congelada_feed_parado AL.congelada_segue_uma AL.segundo_wp_nao_calado AL.so_um_alerta" "$MIG" "$TMP/c1.sql"
# C2 — aceite pendente alerta no mesmo dia (sem os 3 dias).
trocac "$TMP/c2.sql" "
         AND p.desde <= p_agora - make_interval(days => c_aceite_dias)" "" "$POS1_COR" "    IF false THEN"
fals C2-aceite-sem-3-dias "FU.sem_alerta_antes_de_3_dias" "$MIG" "$TMP/c2.sql"
# C3 — o alerta ignora o desligador global.
trocac "$TMP/c3.sql" "
         AND COALESCE((SELECT lower(btrim(cc.value)) = 'true' FROM public.company_config cc
                        WHERE cc.key = 'reposicao_politica_wp_' || lower(cfg.empresa) || '_ativo' LIMIT 1), false)" "" \
  "$POS1_COR" "    IF false THEN"
fals C3-alerta-com-global-desligado "AL.desligado_sem_alerta" "$MIG" "$TMP/c3.sql"
# C4 — sem o dedup: o alerta repete a cada rodada.
trocac "$TMP/c4.sql" "    SELECT cand.* FROM cand
     WHERE NOT EXISTS (" "    SELECT cand.* FROM cand
     WHERE true OR NOT EXISTS (" "$POS1_COR" "    IF false THEN"
fals C4-alerta-sem-dedup "AL.congelada_segue_uma FU.repetir_nao_duplica" "$MIG" "$TMP/c4.sql"
# C5 — dedup eterno: nunca relembra.
trocac "$TMP/c5.sql" "
                          AND fa.criado_em > p_agora - make_interval(days => c_relembrar_dias)" "" "$POS1_COR" "    IF false THEN"
fals C5-alerta-nunca-relembra "FU.relembra_em_7_dias" "$MIG" "$TMP/c5.sql"
# C6 — sem o alerta de recálculo parado.
trocac "$TMP/c6.sql" " OR u.calculada_em < p_agora - make_interval(hours => c_recalculo_horas)" "" "$POS1_COR" "    IF false THEN"
fals C6-sem-alerta-recalculo-parado "AL.congelada_nao_cala_recalculo FU.alerta_recalculo_parado FU.relembra_em_7_dias" "$MIG" "$TMP/c6.sql"
# C7 — o ligar sem a régua do legado.
trocac "$TMP/c7.sql" "  IF v_legado IS NOT NULL THEN" "  IF false THEN" "$POS1_COR" "    IF false THEN"
fals C7-ligar-sem-regua-do-legado "L.legado_desabilitado_TP005 L.legado_manual_TP005 L.legado_sem_equivalencia_TP005" "$MIG" "$TMP/c7.sql"
# C8 — o ligar aceita versão velha.
trocac "$TMP/c8.sql" "    RAISE EXCEPTION 'tint_politica_wp_ligar: % tem versão mais nova" \
  "    RAISE NOTICE 'tint_politica_wp_ligar: % tem versão mais nova" "$POS1_COR" "    IF false THEN"
fals C8-ligar-versao-velha "L.velha_nao_liga" "$MIG" "$TMP/c8.sql"
# C9 — o aceite aceita versão velha.
trocac "$TMP/c9.sql" "    RAISE EXCEPTION 'tint_politica_wp_aceitar: % tem versão mais nova" \
  "    RAISE NOTICE 'tint_politica_wp_aceitar: % tem versão mais nova" "$POS1_COR" "    IF false THEN"
fals C9-aceitar-versao-velha "FU.aceitar_v1_velha_TP006 L.velha_nao_aceita" "$MIG" "$TMP/c9.sql"
# C10 — o ligar com a mais nova inválida (política congelada).
trocac "$TMP/c10.sql" "  IF NOT v_ult.valida THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar:" "  IF false THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar:" "$POS1_COR" "    IF false THEN"
fals C10-ligar-congelada "L.congelada_nao_liga" "$MIG" "$TMP/c10.sql"
# C11 — o ligar sem o teto de 48 h.
trocac "$TMP/c11.sql" "  IF v.calculada_em < now() - interval '48 hours' THEN" "  IF false THEN" "$POS1_COR" "    IF false THEN"
fals C11-ligar-sem-48h "AL.ligar_com_mais_de_48h_TP007" "$MIG" "$TMP/c11.sql"
# C12 — skus_piloto sem o gate.
trocac "$TMP/c12.sql" "    RAISE EXCEPTION 'tint_politica_wp_skus_piloto: sem capacidade de compras' USING ERRCODE = '42501';" "    NULL;" \
  "$POS1_COR" "    IF false THEN"
fals C12-skus-sem-gate "L.skus_employee_42501" "$MIG" "$TMP/c12.sql"
# C13a — a service_role segue com escrita (o REVOKE some e a PÓS-4 é neutralizada): a prova pega sozinha.
trocac "$TMP/c13a.sql" "REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.tint_politica_wp, public.tint_politica_wp_config
  FROM service_role;" "" "    RAISE EXCEPTION 'POS-4 FALHOU" "    RAISE NOTICE 'POS-4 FALHOU"
fals C13a-service-role-escreve "L.service_role_nao_grava_versao L.service_role_nao_liga_por_update L.skus_cron_sem_jwt_le" "$MIG" "$TMP/c13a.sql"
# C13b — o mesmo com a PÓS-4 intacta: a migration ABORTA.
trocac "$TMP/c13b.sql" "REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.tint_politica_wp, public.tint_politica_wp_config
  FROM service_role;" ""
fals C13b-pos-barra-service-role "APPLY" "$MIG" "$TMP/c13b.sql"
# C14 — corpo sabotado (o C7) com a PÓS-1 intacta: a migration ABORTA.
trocac "$TMP/c14.sql" "  IF v_legado IS NOT NULL THEN" "  IF false THEN"
fals C14-pos-barra-corpo "APPLY" "$MIG" "$TMP/c14.sql"
# C15 — sem a guarda de TRUNCATE (trigger e PÓS-5 fora): a tabela de versões some num TRUNCATE.
trocac "$TMP/c15.sql" "CREATE TRIGGER tint_politica_wp_sem_truncate BEFORE TRUNCATE ON public.tint_politica_wp
  FOR EACH STATEMENT EXECUTE FUNCTION public.tint_politica_wp_sem_truncate();" "" \
  "  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t" "  IF false AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t"
fals C15-sem-guarda-truncate "L.append_only_truncate" "$MIG" "$TMP/c15.sql"
# C16 — a PRE barra corpo vivo que não é o predecessor revisado (deriva na prod).
trocac "$TMP/c16.sql" "'ddd5ca75db26d9eff6292343e18b4b61', '" "'00000000000000000000000000000000', '"
fals C16-pre-barra-deriva "APPLY" "$MIG" "$TMP/c16.sql"
# C17 — o gate do skus_piloto recusa quem chega sem JWT (o pg_cron da oportunidade diária quebraria no piloto).
trocac "$TMP/c17.sql" "  IF auth.role() IS NOT NULL AND auth.role() <> 'service_role'" "  IF COALESCE(auth.role(), '') <> 'service_role'" \
  "$POS1_COR" "    IF false THEN"
fals C17-skus-recusa-cron "AD2.EXEC AD2B.EXEC L.EXEC" "$MIG" "$TMP/c17.sql"
# C18 — dedup sem o WP: o alerta aberto do 1º WP cala os outros.
trocac "$TMP/c18.sql" "
                          AND fa.metadata ->> 'tint_corante_id' = cand.tint_corante_id::text" "" "$POS1_COR" "    IF false THEN"
fals C18-dedup-sem-wp "AL.segundo_wp_nao_calado" "$MIG" "$TMP/c18.sql"
# C19 — dedup sem o tipo: a congelada aberta cala o recálculo parado.
trocac "$TMP/c19.sql" " AND fa.tipo_alerta = cand.tipo_alerta" "" "$POS1_COR" "    IF false THEN"
fals C19-dedup-sem-tipo "AL.congelada_nao_cala_recalculo" "$MIG" "$TMP/c19.sql"
# C20 — o alerta não reaplica a régua ao WP já ligado.
trocac "$TMP/c20.sql" "       WHERE f.motivo IS NOT NULL" "       WHERE false" "$POS1_COR" "    IF false THEN"
fals C20-sem-alerta-fora-da-decisao "L.alerta_fora_da_decisao L.fora_da_decisao_so_o_ligado" "$MIG" "$TMP/c20.sql"
# C22 — a régua sem o ramo do tipo de reposição.
trocac "$TMP/c22.sql" "           WHEN COALESCE(sp.tipo_reposicao, 'automatica') <> 'automatica'" "           WHEN false" "$POS1_COR" "    IF false THEN"
fals C22-regua-sem-manual "L.legado_manual_TP005" "$MIG" "$TMP/c22.sql"

echo "VERMELHOS EXATOS=$VERM  FALSOS=$FALSOS"
if [ "$FALSOS" -ne 0 ]; then echo "✗ FALSIFICAÇÃO FALHOU"; exit 1; fi
echo "✅ CONTROLE + FALSIFICAÇÃO OK — $NTOT asserts, $VERM sabotagens · locale=$LOC"
