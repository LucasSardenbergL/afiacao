#!/usr/bin/env bash
# test-tint-contagem-conciliacao.sh — prova PG17 da migration 20261205140000_tint_contagem_conciliacao.sql
# (giro de corante, Fase 2, PR 4: sensor contado × estimado, por WP e agregado).
#
# Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §9 e §11 item 4.
#
# Snapshot VIVO + a migration-base do consumo (20261028100000) + o ESTIMADOR do PR 2 (20261205110000, real, já em
# prod) no template; a migration sob prova é a REAL, aplicada por suíte. Relógio fixo T0 = 2026-11-20 00:00 SP
# (passado: a RPC de contagem recusa contado_em no futuro do relógio real). Cada cenário num banco próprio.
#
# As três falsificações do §9 são CENÁRIOS cujo vermelho esperado é o VEREDITO (não um erro de CHECK):
#   S2 feed zerado (extração vazia promovida, retirada física positiva) → reprova
#   S3 unidade errada (dosado × 1,95, dentro do CHECK de 18 L)          → reprova
#   S4 cinco WP coerentes + um com retirada −3 L                         → reprova
#   S5 o mesmo, com lacuna de cobertura no sexto                          → nao_medido (nunca passa)
# A reavaliação do par (S6): cobertura que chega depois e contagem offline intermediária.
# S12–S19 (corretiva 20261205203000, revisão do Codex): instante t2 descoberto, dose sem corante, contagens no mesmo
# instante, contagem antes do livro, entrada negativa (INJETADA no livro), empresa sem origem, declarado fora do
# catálogo e a razão 0,89996 que arredondava para dentro da faixa. A prova aplica as DUAS migrations, em ordem.
# S21–S23 (20261206220000, o dosado do estimador): dose editada para baixo e dose rejeitada contam pelo máximo já
# visto (o MESMO dosado do tint_estoque_wp_estimado_em_interno); dose redatada dentro do trecho conta uma vez; dose
# redatada que cruza a borda (t1 ou t2) deixa o par desconhecido; S23 prova as bordas exatas e o cabeçalho redatado
# sem item reinserido. A prova aplica as TRÊS migrations, em ordem.
# As sabotagens do CÓDIGO (uma camada por vez) estão em FALSIFICAÇÕES, depois do controle verde na mesma invocação.
#
#   db/test-tint-contagem-conciliacao.sh               → controle; imprime `PASS=<n>  FAIL=<m>`
#   db/test-tint-contagem-conciliacao.sh --falsificar  → controle + sabotagens NA MESMA invocação
#   HARNESS_LOCALE=pt_BR.UTF-8 db/test-tint-contagem-conciliacao.sh   → o mesmo no outro locale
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
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pgtest-concwp.XXXXXX")"
SOCK="$(mktemp -d /tmp/pgs.XXXXXX)"   # socket curto: o limite do Unix-domain socket é 103 bytes
DATA="$TMP/data"
SNAP="$REPO_ROOT/supabase/schema-snapshot.sql"
BASE="$REPO_ROOT/supabase/migrations/20261028100000_tint_consumo_corante.sql"
ESTIM="$REPO_ROOT/supabase/migrations/20261205110000_tint_estoque_wp_estimador.sql"
ESTIM_COR="$REPO_ROOT/supabase/migrations/20261205180000_tint_estoque_wp_estimador_corretiva.sql"   # a corretiva roda POR CIMA
# e, por cima dela, o resto da pilha do estimador em prod: a A2 (#1802) e os P2 do Fable (20261207090000).
ESTIM_A2="$REPO_ROOT/supabase/migrations/20261206200000_tint_estimador_m02_taxa_emprestada.sql"
ESTIM_P2="$REPO_ROOT/supabase/migrations/20261207090000_tint_estimador_wp_p2s_fable.sql"
MIG="$REPO_ROOT/supabase/migrations/20261205140000_tint_contagem_conciliacao.sql"
# A corretiva do Codex (2026-12-05) recria as duas internas: a prova aplica as DUAS, em ordem, como em prod.
MIG2="$REPO_ROOT/supabase/migrations/20261205203000_tint_contagem_conciliacao_codex.sql"
# O dosado do estimador (2026-12-06) recria a interna dos pares por cima da corretiva: a prova aplica as TRÊS, em ordem.
MIG3="$REPO_ROOT/supabase/migrations/20261206220000_tint_contagem_conciliacao_dosado_maximo.sql"
export LC_ALL=C LANG=C

[ -f "$SNAP" ] || { echo "INFRA: snapshot ausente: $SNAP"; exit 1; }
[ -f "$BASE" ] || { echo "migration-base ausente: $BASE"; exit 1; }
[ -f "$ESTIM" ] || { echo "migration do estimador ausente: $ESTIM"; exit 1; }
[ -f "$ESTIM_COR" ] || { echo "corretiva do estimador ausente: $ESTIM_COR"; exit 1; }
for f in "$ESTIM_A2" "$ESTIM_P2"; do [ -f "$f" ] || { echo "migration do estimador ausente: $f"; exit 1; }; done
[ -f "$MIG" ] || { echo "migration ausente: $MIG"; exit 1; }
[ -f "$MIG2" ] || { echo "migration corretiva ausente: $MIG2"; exit 1; }
[ -f "$MIG3" ] || { echo "migration do dosado do estimador ausente: $MIG3"; exit 1; }

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP" "$SOCK"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale="$LOC" >/dev/null 2>&1
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k $SOCK -c lc_messages=$LOC -c fsync=off -c full_page_writes=off -c synchronous_commit=off -c jit=off" \
  -l "$TMP/pg.log" -w start >/dev/null
PA() { PGOPTIONS="-c client_min_messages=warning" "$PGBIN/psql" -X -p "$PORT" -h "$SOCK" -U postgres -v ON_ERROR_STOP=1 "$@"; }
echo "PG: $("$PGBIN/postgres" --version) · locale=$LOC"

# ── template: stubs + prelude + snapshot + grants do Supabase + base do consumo + estimador + instrumentação ──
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
T0 -q --single-transaction -f "$ESTIM" >/dev/null
T0 -q --single-transaction -f "$ESTIM_COR" >/dev/null

T0 -q <<'SQL' >/dev/null
-- Os helpers SQL citam objetos da migration sob prova (só existe depois): sem validar o corpo agora.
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
CREATE FUNCTION _t_nulo(p_nome text, p_got text) RETURNS void LANGUAGE sql AS $$
  SELECT _t_assert(p_nome, p_got IS NULL, 'veio ' || COALESCE(p_got, 'NULL') || ', esperado NULL') $$;
-- Executa e devolve 'OK' ou a SQLSTATE ESPERÁVEL; qualquer outra exceção SOBE (o cenário vira EXEC vermelho).
CREATE FUNCTION _t_sqlstate(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION
  WHEN insufficient_privilege THEN RETURN '42501';
END $$;
GRANT EXECUTE ON FUNCTION _t_sqlstate(text), _t_assert(text, boolean, text), _t_eqt(text, text, text),
  _t_eq(text, numeric, numeric) TO PUBLIC;

CREATE FUNCTION _t0() RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$ SELECT timestamptz '2026-11-20 00:00:00-03' $$;
GRANT EXECUTE ON FUNCTION _t0() TO PUBLIC;

-- Usuários: staff (employee, SEM a capacidade de compras: a RLS de pedido_compra_item é master-only) e cliente.
INSERT INTO auth.users (id) VALUES ('00000000-0000-0000-0000-0000000000e1'), ('00000000-0000-0000-0000-0000000000c1');
INSERT INTO public.user_roles (user_id, role) VALUES
  ('00000000-0000-0000-0000-0000000000e1', 'employee'), ('00000000-0000-0000-0000-0000000000c1', 'customer');

-- Catálogo de 6 WP: WP01 com QT + GL (equivalência); os outros só QT (810 ml pela definição do produto).
INSERT INTO public.warehouses (id, code, name) VALUES ('0b000000-0000-0000-0000-000000000001', 'OB', 'Oben');
INSERT INTO public.omie_products (id, omie_codigo_produto, codigo, descricao, account) VALUES
  ('10000000-0000-0000-0000-000000000001', 1001, 'P1001', 'WP01.3900QT CONCENTRADO PRETO', 'oben'),
  ('10000000-0000-0000-0000-000000000002', 1002, 'P1002', 'WP01.3900GL CONCENTRADO PRETO', 'oben'),
  ('10000000-0000-0000-0000-000000000003', 201, 'P0201', 'WP02.3900QT CONCENTRADO BRANCO', 'oben'),
  ('10000000-0000-0000-0000-000000000004', 301, 'P0301', 'WP03.3900QT CONCENTRADO', 'oben'),
  ('10000000-0000-0000-0000-000000000005', 401, 'P0401', 'WP04.3900QT CONCENTRADO', 'oben'),
  ('10000000-0000-0000-0000-000000000006', 601, 'P0601', 'WP06.3900QT CONCENTRADO', 'oben'),
  ('10000000-0000-0000-0000-000000000007', 701, 'P0701', 'WP07.3900QT CONCENTRADO', 'oben');
INSERT INTO public.tint_corantes (id, account, id_corante_sayersystem, descricao, volume_total_ml, omie_product_id) VALUES
  ('a0000000-0000-0000-0000-000000000001', 'oben', '1', 'WP01', 810, '10000000-0000-0000-0000-000000000001'),
  ('a0000000-0000-0000-0000-000000000002', 'oben', '2', 'WP02', 810, '10000000-0000-0000-0000-000000000003'),
  ('a0000000-0000-0000-0000-000000000003', 'oben', '3', 'WP03', 810, '10000000-0000-0000-0000-000000000004'),
  ('a0000000-0000-0000-0000-000000000004', 'oben', '4', 'WP04', 810, '10000000-0000-0000-0000-000000000005'),
  ('a0000000-0000-0000-0000-000000000006', 'oben', '6', 'WP06', 810, '10000000-0000-0000-0000-000000000006'),
  ('a0000000-0000-0000-0000-000000000007', 'oben', '7', 'WP07', 810, '10000000-0000-0000-0000-000000000007');
INSERT INTO public.sku_embalagem_equivalencia (empresa, grupo_id, sku_codigo_omie, unidade_base, fator_para_base,
                                               unidades_omie_por_embalagem, ativo) VALUES
  ('oben', 'b0000000-0000-0000-0000-000000000001', '1001', 'QT', 1, 0.81, true),
  ('oben', 'b0000000-0000-0000-0000-000000000001', '1002', 'QT', 4, 3.24, true);

CREATE FUNCTION _t_wp(p text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$
  SELECT ('a0000000-0000-0000-0000-0000000000' || substr(p, 3, 2))::uuid $$;
-- Tabela do canister da M01 (modelo único): 0 mm → 0 ml, 100 → 1000, 200 → 2000; volume morto 150; resolução 25.
CREATE FUNCTION _t_canister() RETURNS void LANGUAGE plpgsql AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde, volume_morto_ml, resolucao_ml)
  VALUES ('oben', 'M01', NULL, 1, '2026-01-01', 150, 25) RETURNING id INTO v;
  INSERT INTO tint_canister_conversao_ponto (conversao_id, altura_mm, ml) VALUES (v, 0, 0), (v, 100, 1000), (v, 200, 2000);
END $$;
-- Extração (cobertura) da M01. completa_em: por padrão o fim da janela.
CREATE FUNCTION _t_ext(p_desde timestamptz, p_ate timestamptz, p_completa_em timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
  VALUES (v, 'oben', 'M01', 'incremental', p_desde, p_ate, p_ate, p_ate + interval '30 minutes');
  INSERT INTO tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate, consultado_em,
                                      total_lotes, criada_em, completa_em)
  VALUES (v, 'oben', 'M01', 'incremental', p_desde, p_ate, p_ate, 1, p_ate, COALESCE(p_completa_em, p_ate));
END $$;
-- Uma preparação válida com uma dose.
CREATE FUNCTION _t_dose(p_wp text, p_em timestamptz, p_ml numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text := 'P' || md5(random()::text);
BEGIN
  INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
  VALUES ('oben', 'M01', v, p_em, 'valida', p_em, p_em, gen_random_uuid());
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml, data_dosagem, sync_run_id, run_criado_em)
  VALUES ('oben', 'M01', v, 1, 'x', _t_wp(p_wp), p_ml, p_em, gen_random_uuid(), p_em);
END $$;
-- Uma preparação válida com uma dose de corante NÃO identificado (tint_corante_id NULL).
CREATE FUNCTION _t_dose_sem(p_em timestamptz, p_ml numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text := 'P' || md5(random()::text);
BEGIN
  INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
  VALUES ('oben', 'M01', v, p_em, 'valida', p_em, p_em, gen_random_uuid());
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml, data_dosagem, sync_run_id, run_criado_em)
  VALUES ('oben', 'M01', v, 1, 'y', NULL, p_ml, p_em, gen_random_uuid(), p_em);
END $$;
-- Preparação válida com uma dose e id CONHECIDO (para a origem editar, redatar ou rejeitar depois).
CREATE FUNCTION _t_dose_p(p_id text, p_wp text, p_em timestamptz, p_ml numeric) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
  VALUES ('oben', 'M01', p_id, p_em, 'valida', p_em, p_em, gen_random_uuid());
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml, data_dosagem, sync_run_id, run_criado_em)
  VALUES ('oben', 'M01', p_id, 1, 'x', _t_wp(p_wp), p_ml, p_em, gen_random_uuid(), p_em);
END $$;
-- Repromoção como a do consumo (20261028100000): o cabeçalho com a data nova, e os itens APAGADOS e REINSERIDOS.
CREATE FUNCTION _t_repromover(p_id text, p_wp text, p_em timestamptz, p_ml numeric) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE tint_consumo_preparacao SET data_dosagem = p_em, versao_fonte_em = p_em
   WHERE account = 'oben' AND store_code = 'M01' AND preparacao_id = p_id;
  DELETE FROM tint_consumo_corante WHERE account = 'oben' AND store_code = 'M01' AND preparacao_id = p_id;
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml, data_dosagem, sync_run_id, run_criado_em)
  VALUES ('oben', 'M01', p_id, 1, 'x', _t_wp(p_wp), p_ml, p_em, gen_random_uuid(), p_em);
END $$;
-- A origem rejeita a preparação na repromoção: cabeçalho 'rejeitada' e os itens apagados (sem reinserir).
CREATE FUNCTION _t_rejeitar(p_id text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE tint_consumo_preparacao SET situacao = 'rejeitada', motivo_rejeicao = 'slot_livre'
   WHERE account = 'oben' AND store_code = 'M01' AND preparacao_id = p_id;
  DELETE FROM tint_consumo_corante WHERE account = 'oben' AND store_code = 'M01' AND preparacao_id = p_id;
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
                      p_unidade text DEFAULT 'L') RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v uuid; vi uuid := gen_random_uuid();
BEGIN
  INSERT INTO nfe_recebimentos (warehouse_id, numero_nfe, chave_acesso, cnpj_emitente, data_emissao, status, efetivado_at, created_at)
  VALUES ((SELECT id FROM warehouses WHERE code = 'OB'), left(md5(random()::text), 9), md5(random()::text), '1',
          (p_criada AT TIME ZONE 'America/Sao_Paulo')::date, p_status, p_efetivada, p_criada) RETURNING id INTO v;
  INSERT INTO nfe_recebimento_itens (id, nfe_recebimento_id, sequencia, descricao, unidade_nfe, quantidade_nfe, quantidade_esperada,
                                     produto_omie_id, status_item, quantidade_conferida, created_at)
  -- O item nasce com o cabeçalho: a corretiva do estimador conhece a NF por greatest(cabeçalho, item), e o default
  -- now() do item seria o relógio REAL (depois do relógio fixo dos cenários).
  VALUES (vi, v, 1, 'WP', p_unidade, p_litros, 0, p_sku, 'pendente', 0, p_criada);
  RETURN vi;
END $$;
-- Item de contagem (com a leitura do canister da M01: altura em mm → ml × 10).
CREATE FUNCTION _t_it(p_wp text, p_qt int, p_gl int, p_sobra int, p_altura numeric, p_cqt int DEFAULT NULL, p_cgl int DEFAULT NULL)
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'tint_corante_id', _t_wp(p_wp), 'latas_qt', p_qt, 'latas_gl', p_gl, 'sobra_quartos', p_sobra,
    'chegou_qt', p_cqt, 'chegou_gl', p_cgl,
    'canisters', jsonb_build_array(jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', p_altura)))) $$;
-- Contagem pela RPC real, como o staff; devolve o id.
CREATE FUNCTION _t_contar_arr(p_client text, p_em timestamptz, p_itens jsonb[]) RETURNS uuid LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', true);
  RETURN (tint_contagem_registrar(jsonb_build_object('client_uuid', p_client, 'empresa', 'OBEN', 'contado_em', p_em,
                                                      'itens', to_jsonb(p_itens))) ->> 'contagem_id')::uuid;
END $$;
CREATE FUNCTION _t_contar(p_client text, p_em timestamptz, VARIADIC p_itens jsonb[]) RETURNS uuid LANGUAGE sql AS $$
  SELECT _t_contar_arr(p_client, p_em, p_itens) $$;
-- C1 padrão: cada WP com 4 QT lacradas + 1.000 ml no canister = 4.240 ml.
CREATE FUNCTION _t_c1(p_client text, p_em timestamptz, VARIADIC p_wps text[]) RETURNS uuid LANGUAGE sql AS $$
  SELECT _t_contar_arr(p_client, p_em, (SELECT array_agg(_t_it(w, 4, 0, 0, 100)) FROM unnest(p_wps) w)) $$;
-- Doses padrão em T0 − 5 d (× p_mult): WP01 1.000, WP02 800, WP03 700, WP04 600, WP06 900, WP07 550 ml.
CREATE FUNCTION _t_doses(p_mult numeric) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM _t_dose('WP01', _t0() - interval '5 days', 1000 * p_mult);
  PERFORM _t_dose('WP02', _t0() - interval '5 days', 800 * p_mult);
  PERFORM _t_dose('WP03', _t0() - interval '5 days', 700 * p_mult);
  PERFORM _t_dose('WP04', _t0() - interval '5 days', 600 * p_mult);
  PERFORM _t_dose('WP06', _t0() - interval '5 days', 900 * p_mult);
  PERFORM _t_dose('WP07', _t0() - interval '5 days', 550 * p_mult);
END $$;
-- C2 padrão = C1 padrão − doses padrão (o físico contado à mão); p_wp07 troca a leitura do WP07.
CREATE FUNCTION _t_c2(p_client text, p_em timestamptz, p_wp07 jsonb DEFAULT NULL) RETURNS uuid LANGUAGE sql AS $$
  SELECT _t_contar(p_client, p_em, _t_it('WP01', 4, 0, 0, 0), _t_it('WP02', 4, 0, 0, 20), _t_it('WP03', 4, 0, 0, 30),
                   _t_it('WP04', 4, 0, 0, 40), _t_it('WP06', 4, 0, 0, 10), COALESCE(p_wp07, _t_it('WP07', 4, 0, 0, 45))) $$;
-- Leituras (as internas: o gate da fronteira é provado no S10).
CREATE FUNCTION _t_p(p_wp text, p_c uuid, p_agora timestamptz, p_col text) RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(x) ->> p_col FROM tint_contagem_conciliacao_em_interno('OBEN', p_agora) x
   WHERE x.wp_codigo = p_wp AND x.contagem_id = p_c $$;
CREATE FUNCTION _t_pn(p_wp text, p_c uuid, p_agora timestamptz, p_col text) RETURNS numeric LANGUAGE sql AS $$
  SELECT _t_p(p_wp, p_c, p_agora, p_col)::numeric $$;
CREATE FUNCTION _t_a(p_c uuid, p_agora timestamptz, p_col text) RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(x) ->> p_col FROM tint_contagem_conciliacao_agregado_em_interno('OBEN', p_agora) x WHERE x.contagem_id = p_c $$;
-- O agregado com um conjunto declarado explícito.
CREATE FUNCTION _t_ad(p_c uuid, p_agora timestamptz, p_decl uuid[], p_col text) RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(x) ->> p_col FROM tint_contagem_conciliacao_agregado_em_interno('OBEN', p_agora, p_decl) x WHERE x.contagem_id = p_c $$;
-- Os motivos de um par, como texto (para casar um motivo com position()).
CREATE FUNCTION _t_mot(p_wp text, p_c uuid, p_agora timestamptz) RETURNS text LANGUAGE sql AS $$
  SELECT array_to_string(x.motivos, ',') FROM tint_contagem_conciliacao_em_interno('OBEN', p_agora) x
   WHERE x.wp_codigo = p_wp AND x.contagem_id = p_c $$;
-- Cenário padrão: canister cadastrado e M01 coberta de 01/08 até T0.
CREATE FUNCTION _t_base() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM _t_canister();
  PERFORM _t_ext('2026-08-01 00:00-03', _t0());
END $$;
SQL
# A A2 do estimador (#1802) entra no template, DEPOIS do catálogo. Os P2 do Fable (20261207090000) entram na suite,
# DEPOIS das três do sensor: a ordem da prod (o PRE do 20261206220000 exige o tint_estoque_wp_doses ANTERIOR aos P2).
T0 -q --single-transaction -f "$ESTIM_A2" >/dev/null

# ═════════════════════════════ CENÁRIOS ═════════════════════════════
# S1 — CONTROLE VERDE: 6 WP, contado = estimado em todos, razão 1,00 → passa. A dose no instante exato de C1 já está
#      em C1 (o trecho é (t1, t2]) e não conta.
cen_S1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000001', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07') AS c1 \gset
SELECT _t_dose('WP02', _t0() - interval '10 days', 300);
SELECT _t_doses(1);
SELECT _t_c2('11111111-0000-0000-0000-000000000002', _t0() - interval '1 day') AS c2 \gset
SELECT _t_eqt('S1.wp01_coerente', _t_p('WP01', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eq('S1.wp01_anterior_4240', _t_pn('WP01', :'c2', _t0(), 'anterior_ml'), 4240);
SELECT _t_eq('S1.wp01_contado_3240', _t_pn('WP01', :'c2', _t0(), 'contado_ml'), 3240);
SELECT _t_eq('S1.wp01_entradas_0', _t_pn('WP01', :'c2', _t0(), 'entradas_ml'), 0);
SELECT _t_eq('S1.wp01_estimado_3240', _t_pn('WP01', :'c2', _t0(), 'estimado_ml'), 3240);
SELECT _t_eq('S1.wp01_desvio_0', _t_pn('WP01', :'c2', _t0(), 'desvio_ml'), 0);
SELECT _t_eq('S1.wp01_retirada_1000', _t_pn('WP01', :'c2', _t0(), 'retirada_implicita_ml'), 1000);
SELECT _t_eq('S1.wp01_tolerancia_100', _t_pn('WP01', :'c2', _t0(), 'tolerancia_ml'), 100);
SELECT _t_eq('S1.wp02_dose_em_t1_fora', _t_pn('WP02', :'c2', _t0(), 'dosado_ml'), 800);
SELECT _t_eqt('S1.wp01_anterior_e_c1', _t_p('WP01', :'c2', _t0(), 'contagem_anterior_id'), :'c1');
SELECT _t_eqt('S1.primeira_contagem', _t_p('WP01', :'c1', _t0(), 'estado'), 'primeira_contagem');
SELECT _t_nulo('S1.primeira_sem_desvio', _t_p('WP01', :'c1', _t0(), 'desvio_ml'));
SELECT _t_eqt('S1.agregado_passa', _t_a(:'c2', _t0(), 'veredito'), 'passa');
SELECT _t_eqt('S1.agregado_motivo', _t_a(:'c2', _t0(), 'motivo'), 'razao_na_faixa');
SELECT _t_eq('S1.agregado_6_com_retirada', _t_a(:'c2', _t0(), 'wp_com_retirada')::numeric, 6);
SELECT _t_eq('S1.agregado_razao_1', _t_a(:'c2', _t0(), 'razao')::numeric, 1);
SELECT _t_eqt('S1.c1_agregado_nao_medido', _t_a(:'c1', _t0(), 'veredito'), 'nao_medido');
SELECT _t_eqt('S1.c1_agregado_motivo', _t_a(:'c1', _t0(), 'motivo'), 'wp_declarado_nao_medido');
SQL
}

# S2 — §9 feed zerado: a extração cobre o trecho e veio VAZIA (promovida sem dose), mas a retirada física é a mesma.
cen_S2() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000003', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_c2('11111111-0000-0000-0000-000000000004', _t0() - interval '1 day') AS c2 \gset
SELECT _t_eqt('S2.agregado_reprova', _t_a(:'c2', _t0(), 'veredito'), 'reprova');
SELECT _t_eqt('S2.agregado_motivo', _t_a(:'c2', _t0(), 'motivo'), 'wp_exige_conciliacao');
SELECT _t_eq('S2.seis_exigem', _t_a(:'c2', _t0(), 'wp_exige_conciliacao')::numeric, 6);
SELECT _t_eqt('S2.wp01_exige', _t_p('WP01', :'c2', _t0(), 'estado'), 'exige_conciliacao');
SELECT _t_eqt('S2.wp01_deriva_negativa', _t_p('WP01', :'c2', _t0(), 'lado'), 'deriva_negativa');
SELECT _t_eq('S2.wp01_desvio_menos_1000', _t_pn('WP01', :'c2', _t0(), 'desvio_ml'), -1000);
SELECT _t_eq('S2.wp01_dosado_0_coberto', _t_pn('WP01', :'c2', _t0(), 'dosado_ml'), 0);
SQL
}

# S3 — §9 unidade errada: o dosado vem × 1,95 (dentro do CHECK de 18 L), o físico segue o real.
cen_S3() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000005', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_doses(1.95);
SELECT _t_c2('11111111-0000-0000-0000-000000000006', _t0() - interval '1 day') AS c2 \gset
SELECT _t_eqt('S3.agregado_reprova', _t_a(:'c2', _t0(), 'veredito'), 'reprova');
SELECT _t_eqt('S3.wp01_deriva_positiva', _t_p('WP01', :'c2', _t0(), 'lado'), 'deriva_positiva');
SELECT _t_eq('S3.wp01_desvio_950', _t_pn('WP01', :'c2', _t0(), 'desvio_ml'), 950);
SQL
}

# S4 — §9 cinco WP coerentes + o WP07 com retirada implícita de −3 L (contado 3 L acima do que entrou).
cen_S4() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000007', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_doses(1);
SELECT _t_c2('11111111-0000-0000-0000-000000000008', _t0() - interval '1 day', _t_it('WP07', 8, 0, 0, 76)) AS c2 \gset
SELECT _t_eqt('S4.agregado_reprova', _t_a(:'c2', _t0(), 'veredito'), 'reprova');
SELECT _t_eqt('S4.agregado_motivo', _t_a(:'c2', _t0(), 'motivo'), 'wp_exige_conciliacao');
SELECT _t_eq('S4.cinco_coerentes', _t_a(:'c2', _t0(), 'wp_coerentes')::numeric, 5);
SELECT _t_eq('S4.wp07_retirada_menos_3000', _t_pn('WP07', :'c2', _t0(), 'retirada_implicita_ml'), -3000);
SELECT _t_eqt('S4.wp07_deriva_positiva', _t_p('WP07', :'c2', _t0(), 'lado'), 'deriva_positiva');
SQL
}

# S5 — o S4 com uma LACUNA de cobertura (2 dias) só no trecho do WP07, cuja contagem anterior é mais antiga: o WP07
#      fica nao_medido e o agregado é nao_medido pela precedência (2). Os outros cinco passariam sozinhos.
cen_S5() { PA -d "$1" -q <<'SQL'
SELECT _t_canister();
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '20 days');
SELECT _t_ext(_t0() - interval '18 days', _t0());
SELECT _t_c1('11111111-0000-0000-0000-000000000009', _t0() - interval '25 days', 'WP07');
SELECT _t_c1('11111111-0000-0000-0000-000000000010', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06');
SELECT _t_doses(1);
SELECT _t_c2('11111111-0000-0000-0000-000000000011', _t0() - interval '1 day', _t_it('WP07', 8, 0, 0, 76)) AS c2 \gset
SELECT _t_eqt('S5.wp07_nao_medido', _t_p('WP07', :'c2', _t0(), 'estado'), 'nao_medido');
SELECT _t_eq('S5.wp07_lacuna_48h', _t_pn('WP07', :'c2', _t0(), 'lacuna_horas'), 48);
SELECT _t_nulo('S5.wp07_sem_desvio', _t_p('WP07', :'c2', _t0(), 'desvio_ml'));
SELECT _t_eqt('S5.wp01_coerente', _t_p('WP01', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eqt('S5.agregado_nao_medido', _t_a(:'c2', _t0(), 'veredito'), 'nao_medido');
SELECT _t_eqt('S5.agregado_motivo', _t_a(:'c2', _t0(), 'motivo'), 'wp_declarado_nao_medido');
SELECT _t_eqt('S5.declarado_faltando_wp07', _t_a(:'c2', _t0(), 'declarados_nao_medidos'), '["WP07"]');
SQL
}

# S6 — reavaliação do par. (a) A cobertura do fim do trecho só COMPLETA depois (T0 + 2 d): o mesmo par é nao_medido
#      em T0 e coerente em T0 + 3 d. (b) Lacuna em [T0−9 d, T0−8 d): o par C1→C3 é nao_medido; a contagem OFFLINE de
#      T0−5 d, sincronizada depois de C3, vira a anterior de C3, e o par C2→C3 é medido.
cen_S6() { PA -d "$1" -q <<'SQL'
SELECT _t_canister();
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '12 days');
SELECT _t_ext(_t0() - interval '12 days', _t0() - interval '9 days');
SELECT _t_ext(_t0() - interval '8 days', _t0(), _t0() + interval '2 days');
-- (a) WP01: C1 T0−7d (depois da lacuna), dose 1.000 em T0−3d, C2 T0−1d.
SELECT _t_c1('11111111-0000-0000-0000-000000000012', _t0() - interval '7 days', 'WP01');
SELECT _t_dose('WP01', _t0() - interval '3 days', 1000);
SELECT _t_contar('11111111-0000-0000-0000-000000000013', _t0() - interval '1 day', _t_it('WP01', 4, 0, 0, 0)) AS a2 \gset
SELECT _t_eqt('S6.a_antes_nao_medido', _t_p('WP01', :'a2', _t0(), 'estado'), 'nao_medido');
SELECT _t_eqt('S6.a_depois_coerente', _t_p('WP01', :'a2', _t0() + interval '3 days', 'estado'), 'coerente');
SELECT _t_eq('S6.a_depois_desvio_0', _t_pn('WP01', :'a2', _t0() + interval '3 days', 'desvio_ml'), 0);
-- (b) WP02: C1 T0−10d, C3 T0−1d (dose 800 em T0−3d); a lacuna de [T0−9d, T0−8d) está entre C1 e C3.
SELECT _t_c1('11111111-0000-0000-0000-000000000014', _t0() - interval '10 days', 'WP02') AS b1 \gset
SELECT _t_dose('WP02', _t0() - interval '3 days', 800);
SELECT _t_contar('11111111-0000-0000-0000-000000000015', _t0() - interval '1 day', _t_it('WP02', 4, 0, 0, 20)) AS b3 \gset
SELECT _t_eqt('S6.b_sem_intermediaria_nao_medido', _t_p('WP02', :'b3', _t0() + interval '3 days', 'estado'), 'nao_medido');
SELECT _t_c1('11111111-0000-0000-0000-000000000016', _t0() - interval '5 days', 'WP02') AS b2 \gset
SELECT _t_eqt('S6.b_anterior_vira_offline', _t_p('WP02', :'b3', _t0() + interval '3 days', 'contagem_anterior_id'), :'b2');
SELECT _t_eqt('S6.b_par_novo_coerente', _t_p('WP02', :'b3', _t0() + interval '3 days', 'estado'), 'coerente');
SELECT _t_eqt('S6.b_par_antigo_nao_medido', _t_p('WP02', :'b2', _t0() + interval '3 days', 'estado'), 'nao_medido');
SQL
}

# S7 — entradas pelo livro do PR 2. (a) Falso vermelho do Codex: C1 = 0, chega 1 GL com NF PENDENTE, C2 conta 3,24 L
#      e diz que ele chegou → entra nas duas pontas, desvio 0. (b) NF avulsa EFETIVADA entre as contagens.
cen_S7() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000017', _t0() - interval '10 days',
                 _t_it('WP01', 0, 0, 0, 0), _t_it('WP02', 4, 0, 0, 100));
SELECT _t_nf(1002, 3.24, 'pendente', _t0() - interval '5 days', NULL);
SELECT _t_nf(201, 0.81, 'efetivado', _t0() - interval '6 days', _t0() - interval '5 days');
SELECT _t_dose('WP02', _t0() - interval '3 days', 300);
SELECT _t_contar('11111111-0000-0000-0000-000000000018', _t0() - interval '1 day',
                 _t_it('WP01', 0, 1, 0, 0, 0, 1), _t_it('WP02', 5, 0, 0, 70)) AS c2 \gset
SELECT _t_eq('S7.a_entradas_3240', _t_pn('WP01', :'c2', _t0(), 'entradas_ml'), 3240);
SELECT _t_eq('S7.a_desvio_0', _t_pn('WP01', :'c2', _t0(), 'desvio_ml'), 0);
SELECT _t_eqt('S7.a_coerente', _t_p('WP01', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eq('S7.b_entradas_810', _t_pn('WP02', :'c2', _t0(), 'entradas_ml'), 810);
SELECT _t_eq('S7.b_desvio_0', _t_pn('WP02', :'c2', _t0(), 'desvio_ml'), 0);
SQL
}

# S8 — ausente ≠ zero. WP03 com NF em unidade ≠ L no horizonte → desconhecido, sem entradas nem desvio; WP04 com a
#      leitura do canister faltando (gravada por fora da RPC, que recusaria) → desconhecido; WP06 só com uma contagem →
#      primeira_contagem; WP01 nunca contado → aparece entre os declarados não medidos.
cen_S8() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000019', _t0() - interval '10 days', 'WP03', 'WP04');
SELECT _t_nf(301, 1, 'pendente', _t0() - interval '6 days', NULL, 'UN');
SELECT _t_contar('11111111-0000-0000-0000-000000000020', _t0() - interval '1 day',
                 _t_it('WP03', 4, 0, 0, 100), _t_it('WP06', 4, 0, 0, 100)) AS c2 \gset
INSERT INTO tint_contagem (id, client_uuid, empresa, contado_em, contado_por, payload_md5, resultado)
VALUES ('cccccccc-0000-0000-0000-000000000004', gen_random_uuid(), 'OBEN', _t0() - interval '1 day', '00000000-0000-0000-0000-0000000000e1', 'x', '{}');
INSERT INTO tint_contagem_item (contagem_id, tint_corante_id, latas_qt, latas_gl, sobra_quartos, chegou_qt, chegou_gl,
                                ml_lacrado, ml_sobra, chegou_ml, chegou_pedido_ml, a_caminho_ml, vencido_ml)
VALUES ('cccccccc-0000-0000-0000-000000000004', _t_wp('WP04'), 4, 0, 0, 0, 0, 3240, 0, 0, 0, 0, 0);
SELECT _t_eqt('S8.nf_un_desconhecido', _t_p('WP03', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('S8.nf_un_motivo', _t_p('WP03', :'c2', _t0(), 'motivos')::jsonb ? 'nf_unidade_desconhecida', _t_p('WP03', :'c2', _t0(), 'motivos'));
SELECT _t_nulo('S8.nf_un_sem_desvio', _t_p('WP03', :'c2', _t0(), 'desvio_ml'));
SELECT _t_nulo('S8.nf_un_sem_entradas', _t_p('WP03', :'c2', _t0(), 'entradas_ml'));
SELECT _t_eqt('S8.canister_faltando_desconhecido', _t_p('WP04', 'cccccccc-0000-0000-0000-000000000004', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('S8.canister_faltando_motivo',
  _t_p('WP04', 'cccccccc-0000-0000-0000-000000000004', _t0(), 'motivos')::jsonb ? 'canister_sem_leitura',
  _t_p('WP04', 'cccccccc-0000-0000-0000-000000000004', _t0(), 'motivos'));
SELECT _t_nulo('S8.canister_faltando_sem_desvio', _t_p('WP04', 'cccccccc-0000-0000-0000-000000000004', _t0(), 'desvio_ml'));
SELECT _t_eqt('S8.wp06_primeira', _t_p('WP06', :'c2', _t0(), 'estado'), 'primeira_contagem');
SELECT _t_eqt('S8.agregado_nao_medido', _t_a(:'c2', _t0(), 'veredito'), 'nao_medido');
SELECT _t_assert('S8.wp01_nunca_contado_declarado', _t_a(:'c2', _t0(), 'declarados_nao_medidos')::jsonb ? 'WP01',
                 _t_a(:'c2', _t0(), 'declarados_nao_medidos'));
SQL
}

# S9 — tolerância das DUAS leituras: com sobra não vazia em C1 e em C2, T_abs = 50 + 405 + 405 + 25 + 25 = 910 ml.
#      WP01 desvio +900 → coerente; WP02 desvio +920 → exige. WP03: retirada 18,5 L → 10 % = 1.850 ml domina.
cen_S9() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000021', _t0() - interval '10 days',
                 _t_it('WP01', 4, 0, 1, 100), _t_it('WP02', 4, 0, 1, 100), _t_it('WP03', 30, 0, 0, 100));
SELECT _t_dose('WP01', _t0() - interval '5 days', 1000);
SELECT _t_dose('WP02', _t0() - interval '5 days', 1000);
SELECT _t_dose('WP03', _t0() - interval '5 days', 10000);
SELECT _t_dose('WP03', _t0() - interval '4 days', 10000);
SELECT _t_contar('11111111-0000-0000-0000-000000000022', _t0() - interval '1 day',
                 _t_it('WP01', 4, 0, 1, 90), _t_it('WP02', 4, 0, 1, 92), _t_it('WP03', 8, 0, 0, 32)) AS c2 \gset
SELECT _t_eq('S9.tol_duas_leituras_910', _t_pn('WP01', :'c2', _t0(), 'tolerancia_ml'), 910);
SELECT _t_eqt('S9.desvio_900_coerente', _t_p('WP01', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eqt('S9.desvio_920_exige', _t_p('WP02', :'c2', _t0(), 'estado'), 'exige_conciliacao');
SELECT _t_eq('S9.tol_10pct_1850', _t_pn('WP03', :'c2', _t0(), 'tolerancia_ml'), 1850);
SELECT _t_eqt('S9.desvio_1500_coerente_pelos_10pct', _t_p('WP03', :'c2', _t0(), 'estado'), 'coerente');
SQL
}

# S10 — fronteira: cliente recusado (42501) nas duas leituras e zero linhas nas views; interno só do dono; views com
#       security_invoker; funcionário (sem capacidade de compras: não lê pedido_compra_item) e service_role veem o
#       MESMO par que o dono, com pedido, NF e dose no trecho (paridade de papéis com dado, não com zeros).
cen_S10() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000023', _t0() - interval '10 days',
                 _t_it('WP01', 0, 0, 0, 100), _t_it('WP02', 4, 0, 0, 100));
SELECT _t_pedido('1002', 1, 'disparado', _t0() - interval '7 days');
SELECT _t_nf(1002, 3.24, 'pendente', _t0() - interval '5 days', NULL);
SELECT _t_dose('WP01', _t0() - interval '3 days', 400);
SELECT _t_dose('WP02', _t0() - interval '3 days', 800);
SELECT _t_contar('11111111-0000-0000-0000-000000000024', _t0() - interval '1 day',
                 _t_it('WP01', 0, 1, 0, 60, 0, 1), _t_it('WP02', 4, 0, 0, 20));
CREATE TEMP TABLE e_dono AS SELECT * FROM tint_contagem_conciliacao_em_interno('OBEN', _t0());
GRANT SELECT ON e_dono TO PUBLIC;
CREATE TEMP TABLE a_dono AS SELECT * FROM tint_contagem_conciliacao_agregado_em_interno('OBEN', _t0());
GRANT SELECT ON a_dono TO PUBLIC;
SELECT _t_assert('S10.acl',
  NOT has_function_privilege('anon', 'public.tint_contagem_conciliacao_em(text,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('public', 'public.tint_contagem_conciliacao_em(text,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.tint_contagem_conciliacao_agregado_em(text,timestamptz,uuid[])', 'EXECUTE')
  AND NOT has_function_privilege('public', 'public.tint_contagem_conciliacao_agregado_em(text,timestamptz,uuid[])', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.tint_contagem_conciliacao_em(text,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.tint_contagem_conciliacao_em_interno(text,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'public.tint_contagem_conciliacao_agregado_em_interno(text,timestamptz,uuid[])', 'EXECUTE')
  AND NOT has_table_privilege('anon', 'public.tint_contagem_conciliacao', 'SELECT')
  AND NOT has_table_privilege('anon', 'public.tint_contagem_conciliacao_agregado', 'SELECT'), '');
SELECT _t_assert('S10.views_security_invoker',
  (SELECT count(*) FROM pg_class c WHERE c.relname IN ('tint_contagem_conciliacao', 'tint_contagem_conciliacao_agregado')
      AND 'security_invoker=on' = ANY (COALESCE(c.reloptions, '{}'::text[]))) = 2, '');
-- cliente
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', false);
SET ROLE authenticated;
SELECT _t_eqt('S10.cliente_pares_42501', _t_sqlstate($q$SELECT * FROM tint_contagem_conciliacao_em('OBEN', _t0())$q$), '42501');
SELECT _t_eqt('S10.cliente_agregado_42501', _t_sqlstate($q$SELECT * FROM tint_contagem_conciliacao_agregado_em('OBEN', _t0())$q$), '42501');
SELECT _t_eq('S10.cliente_view_vazia', (SELECT count(*) FROM tint_contagem_conciliacao), 0);
SELECT _t_eq('S10.cliente_view_agregado_vazia', (SELECT count(*) FROM tint_contagem_conciliacao_agregado), 0);
RESET ROLE;
-- funcionário
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
SET ROLE authenticated;
SELECT _t_eqt('S10.funcionario_interno_42501', _t_sqlstate($q$SELECT * FROM tint_contagem_conciliacao_em_interno('OBEN', _t0())$q$), '42501');
SELECT _t_eq('S10.funcionario_nao_le_compra', (SELECT count(*) FROM pedido_compra_item), 0);
CREATE TEMP TABLE e_func AS SELECT * FROM tint_contagem_conciliacao_em('OBEN', _t0());
CREATE TEMP TABLE a_func AS SELECT * FROM tint_contagem_conciliacao_agregado_em('OBEN', _t0());
SELECT _t_eq('S10.funcionario_view_ve_pares', (SELECT count(*) FROM tint_contagem_conciliacao WHERE empresa = 'OBEN'), 4);
RESET ROLE;
-- service_role
SELECT set_config('request.jwt.claim.sub', '', false);
SELECT set_config('request.jwt.claim.role', 'service_role', false);
SET ROLE service_role;
CREATE TEMP TABLE e_srv AS SELECT * FROM tint_contagem_conciliacao_em('OBEN', _t0());
CREATE TEMP TABLE a_srv AS SELECT * FROM tint_contagem_conciliacao_agregado_em('OBEN', _t0());
RESET ROLE;
SELECT set_config('request.jwt.claim.role', '', false);
SELECT _t_assert('S10.paridade_dono_funcionario_service',
  (SELECT count(*) FROM (SELECT wp_codigo, contagem_id, estado, entradas_ml, dosado_ml, desvio_ml FROM e_dono
                         EXCEPT ALL SELECT wp_codigo, contagem_id, estado, entradas_ml, dosado_ml, desvio_ml FROM e_func) x) = 0
  AND (SELECT count(*) FROM (SELECT wp_codigo, contagem_id, estado, entradas_ml, dosado_ml, desvio_ml FROM e_func
                             EXCEPT ALL SELECT wp_codigo, contagem_id, estado, entradas_ml, dosado_ml, desvio_ml FROM e_dono) x) = 0
  AND (SELECT count(*) FROM (SELECT wp_codigo, contagem_id, estado, entradas_ml, dosado_ml, desvio_ml FROM e_srv
                             EXCEPT ALL SELECT wp_codigo, contagem_id, estado, entradas_ml, dosado_ml, desvio_ml FROM e_dono) x) = 0
  AND (SELECT count(*) FROM (SELECT wp_codigo, contagem_id, estado, entradas_ml, dosado_ml, desvio_ml FROM e_dono
                             EXCEPT ALL SELECT wp_codigo, contagem_id, estado, entradas_ml, dosado_ml, desvio_ml FROM e_srv) x) = 0
  AND (SELECT count(*) FROM e_func) = 4,
  (SELECT string_agg(wp_codigo || '=' || estado || '/' || COALESCE(entradas_ml::text, 'NULL'), ' ') FROM e_func));
SELECT _t_assert('S10.paridade_agregado_funcionario_service',
  (SELECT count(*) FROM (SELECT contagem_id, veredito, motivo, wp_coerentes, razao FROM a_dono
                         EXCEPT ALL SELECT contagem_id, veredito, motivo, wp_coerentes, razao FROM a_func) x) = 0
  AND (SELECT count(*) FROM (SELECT contagem_id, veredito, motivo, wp_coerentes, razao FROM a_func
                             EXCEPT ALL SELECT contagem_id, veredito, motivo, wp_coerentes, razao FROM a_dono) x) = 0
  AND (SELECT count(*) FROM (SELECT contagem_id, veredito, motivo, wp_coerentes, razao FROM a_srv
                             EXCEPT ALL SELECT contagem_id, veredito, motivo, wp_coerentes, razao FROM a_dono) x) = 0
  AND (SELECT count(*) FROM (SELECT contagem_id, veredito, motivo, wp_coerentes, razao FROM a_dono
                             EXCEPT ALL SELECT contagem_id, veredito, motivo, wp_coerentes, razao FROM a_srv) x) = 0
  AND (SELECT count(*) FROM a_dono) > 0,
  (SELECT string_agg(veredito || '/' || motivo, ' ') FROM a_func));
SELECT _t_eq('S10.funcionario_ve_entrada_3240', (SELECT entradas_ml FROM e_func WHERE wp_codigo = 'WP01' AND estado <> 'primeira_contagem'), 3240);
SELECT _t_eq('S10.funcionario_ve_desvio_0', (SELECT desvio_ml FROM e_func WHERE wp_codigo = 'WP01' AND estado <> 'primeira_contagem'), 0);
SQL
}

# S11 — precedências (3) e (4). (a) Seis coerentes, só 4 com retirada ≥ 0,5 L → nao_medido. (b) Seis coerentes pela
#       tolerância das duas sobras (desvio −500 ≤ 910), mas Σ dosado ÷ Σ retirada = 0,75 → reprova.
cen_S11() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000025', _t0() - interval '30 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_dose('WP01', _t0() - interval '25 days', 1000);
SELECT _t_dose('WP02', _t0() - interval '25 days', 800);
SELECT _t_dose('WP03', _t0() - interval '25 days', 700);
SELECT _t_dose('WP04', _t0() - interval '25 days', 600);
SELECT _t_dose('WP06', _t0() - interval '25 days', 300);
SELECT _t_dose('WP07', _t0() - interval '25 days', 200);
SELECT _t_contar('11111111-0000-0000-0000-000000000026', _t0() - interval '20 days',
                 _t_it('WP01', 4, 0, 0, 0), _t_it('WP02', 4, 0, 0, 20), _t_it('WP03', 4, 0, 0, 30),
                 _t_it('WP04', 4, 0, 0, 40), _t_it('WP06', 4, 0, 0, 70), _t_it('WP07', 4, 0, 0, 80)) AS ca \gset
SELECT _t_eqt('S11.a_poucos_nao_medido', _t_a(:'ca', _t0(), 'veredito'), 'nao_medido');
SELECT _t_eqt('S11.a_motivo', _t_a(:'ca', _t0(), 'motivo'), 'poucos_wp_com_retirada');
SELECT _t_eq('S11.a_quatro_com_retirada', _t_a(:'ca', _t0(), 'wp_com_retirada')::numeric, 4);
SELECT _t_contar('11111111-0000-0000-0000-000000000027', _t0() - interval '10 days',
                 _t_it('WP01', 4, 0, 1, 100), _t_it('WP02', 4, 0, 1, 100), _t_it('WP03', 4, 0, 1, 100),
                 _t_it('WP04', 4, 0, 1, 100), _t_it('WP06', 4, 0, 1, 100), _t_it('WP07', 4, 0, 1, 100));
SELECT _t_dose(w, _t0() - interval '5 days', 1500) FROM unnest(ARRAY['WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07']) w;
SELECT _t_contar('11111111-0000-0000-0000-000000000028', _t0() - interval '1 day',
                 _t_it('WP01', 2, 0, 1, 62), _t_it('WP02', 2, 0, 1, 62), _t_it('WP03', 2, 0, 1, 62),
                 _t_it('WP04', 2, 0, 1, 62), _t_it('WP06', 2, 0, 1, 62), _t_it('WP07', 2, 0, 1, 62)) AS cb \gset
SELECT _t_eq('S11.b_seis_coerentes', _t_a(:'cb', _t0(), 'wp_coerentes')::numeric, 6);
SELECT _t_eq('S11.b_razao_075', _t_a(:'cb', _t0(), 'razao')::numeric, 0.75);
SELECT _t_eqt('S11.b_reprova', _t_a(:'cb', _t0(), 'veredito'), 'reprova');
SELECT _t_eqt('S11.b_motivo', _t_a(:'cb', _t0(), 'motivo'), 'razao_fora_da_faixa');
SQL
}

# ═══════════ Achados do Codex (2026-12-05), corrigidos na 20261205203000: um cenário cada ═══════════
# S12 — cobertura que termina EXATAMENTE em t2 ([…, t2)): falta só o instante t2, de duração zero, e há uma dose nele.
#       A decisão é por contenção: nao_medido com lacuna_horas = 0 (antes: coerente e passa, com a dose fora da soma).
cen_S12() { PA -d "$1" -q <<'SQL'
SELECT _t_canister();
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '1 day');
SELECT _t_c1('11111111-0000-0000-0000-000000000029', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_doses(1);
SELECT _t_dose('WP01', _t0() - interval '1 day', 200);
SELECT _t_c2('11111111-0000-0000-0000-000000000030', _t0() - interval '1 day') AS c2 \gset
SELECT _t_eqt('S12.wp01_nao_medido', _t_p('WP01', :'c2', _t0(), 'estado'), 'nao_medido');
SELECT _t_eqt('S12.wp01_motivo', _t_mot('WP01', :'c2', _t0()), 'cobertura_incompleta');
SELECT _t_eq('S12.wp01_lacuna_zero', _t_pn('WP01', :'c2', _t0(), 'lacuna_horas'), 0);
SELECT _t_eqt('S12.agregado_nao_medido', _t_a(:'c2', _t0(), 'veredito'), 'nao_medido');
SQL
}

# S13 — dose válida de corante não identificado no trecho coberto: pode ser de qualquer WP → desconhecido, sem dosado
#       (antes: excluída de todas as somas, seis coerentes e passa).
cen_S13() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000031', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_doses(1);
SELECT _t_dose_sem(_t0() - interval '5 days', 300);
SELECT _t_c2('11111111-0000-0000-0000-000000000032', _t0() - interval '1 day') AS c2 \gset
SELECT _t_eqt('S13.wp01_desconhecido', _t_p('WP01', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S13.wp01_motivo', _t_mot('WP01', :'c2', _t0()), 'dose_sem_corante');
SELECT _t_nulo('S13.wp01_sem_dosado', _t_p('WP01', :'c2', _t0(), 'dosado_ml'));
SELECT _t_eqt('S13.agregado_nao_medido', _t_a(:'c2', _t0(), 'veredito'), 'nao_medido');
SQL
}

# S14 — duas contagens do WP07 no MESMO instante (a completa e uma parcial com outro client_uuid): o par da 2ª tem
#       janela (t, t] vazia → desconhecido (antes: coerente com retirada 0, contando como WP medido).
cen_S14() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000033', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_doses(1);
SELECT _t_c2('11111111-0000-0000-0000-000000000034', _t0() - interval '1 day') AS c2 \gset
SELECT _t_contar('11111111-0000-0000-0000-000000000035', _t0() - interval '1 day', _t_it('WP07', 4, 0, 0, 45)) AS cx \gset
SELECT _t_eqt('S14.c2_wp07_coerente', _t_p('WP07', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eqt('S14.cx_wp07_desconhecido', _t_p('WP07', :'cx', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S14.cx_wp07_motivo', _t_mot('WP07', :'cx', _t0()), 'contagens_mesmo_instante');
SQL
}

# S15 — contagem anterior ao início do livro (01/10): a entrada de antes dele não é vista → desconhecido.
cen_S15() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000036', timestamptz '2026-09-28 12:00-03', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_doses(1);
SELECT _t_c2('11111111-0000-0000-0000-000000000037', _t0() - interval '1 day') AS c2 \gset
SELECT _t_eqt('S15.wp01_desconhecido', _t_p('WP01', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S15.wp01_motivo', _t_mot('WP01', :'c2', _t0()), 'antes_do_livro');
SELECT _t_nulo('S15.wp01_sem_desvio', _t_p('WP01', :'c2', _t0(), 'desvio_ml'));
SQL
}

# S16 — entrada NEGATIVA (o livro tira de t2 o que pôs em t1). A reclassificação real é do PR 2 (retrato do Omie
#       que muda entre t1 e t2, achado #2 do Codex, repassado à corretiva do estimador); aqui ela é INJETADA no livro
#       para provar a guarda do sensor: WP01 com +1.000 ml incorporados em t1, nenhuma dose e C2 = C1 − 1.000 (a perda
#       física). Sem a guarda: entradas −1.000, estimado = contado, desvio 0 → coerente (a perda some).
cen_S16() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000038', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_dose('WP02', _t0() - interval '5 days', 800);
SELECT _t_dose('WP03', _t0() - interval '5 days', 700);
SELECT _t_dose('WP04', _t0() - interval '5 days', 600);
SELECT _t_dose('WP06', _t0() - interval '5 days', 900);
SELECT _t_dose('WP07', _t0() - interval '5 days', 550);
SELECT _t_c2('11111111-0000-0000-0000-000000000039', _t0() - interval '1 day') AS c2 \gset
DO $inj$
DECLARE r text; a text;
BEGIN
  SELECT pg_get_function_result(p.oid), pg_get_function_arguments(p.oid) INTO r, a
    FROM pg_proc p WHERE p.oid = 'public.tint_entrada_wp_livro(text,uuid,timestamptz,timestamptz,timestamptz)'::regprocedure;
  EXECUTE 'CREATE TYPE _t_livro_linha AS (' || substr(r, 7, length(r) - 7) || ')';
  ALTER FUNCTION public.tint_entrada_wp_livro(text, uuid, timestamptz, timestamptz, timestamptz) RENAME TO _t_livro_real;
  EXECUTE format($f$CREATE FUNCTION public.tint_entrada_wp_livro(%s) RETURNS %s LANGUAGE sql STABLE AS $b$
    SELECT (jsonb_populate_record(NULL::_t_livro_linha, to_jsonb(o)
             || CASE WHEN o.tipo = 'saldo' AND p_tint_corante_id = _t_wp('WP01') AND p_ate < _t0() - interval '5 days'
                     THEN jsonb_build_object('incorporado_ml', o.incorporado_ml + 1000) ELSE '{}'::jsonb END)).*
      FROM _t_livro_real(p_empresa, p_tint_corante_id, p_desde, p_ate, p_contagens_ate) o $b$$f$, a, r);
END $inj$;
SELECT _t_eqt('S16.wp01_desconhecido', _t_p('WP01', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S16.wp01_motivo', _t_mot('WP01', :'c2', _t0()), 'entrada_negativa');
SELECT _t_eqt('S16.wp02_intocado_coerente', _t_p('WP02', :'c2', _t0(), 'estado'), 'coerente');
SQL
}

# S17 — empresa sem NENHUMA origem cadastrada, duas contagens iguais: sem origem não há dosado a medir → desconhecido
#       (antes: o laço não rodava, dosado 0, lacuna 0 e coerente).
cen_S17() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000040', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_c1('11111111-0000-0000-0000-000000000041', _t0() - interval '1 day', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07') AS c2 \gset
DELETE FROM tint_estoque_origem WHERE empresa = 'OBEN';
SELECT _t_eqt('S17.wp01_desconhecido', _t_p('WP01', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S17.wp01_motivo', _t_mot('WP01', :'c2', _t0()), 'sem_origem');
SQL
}

# S18 — conjunto declarado com um WP que saiu do catálogo: ele segue declarado (pelo uuid) e segura o veredito em
#       nao_medido (antes: sumia antes da precedência e o agregado passava).
cen_S18() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000042', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_doses(1);
SELECT _t_c2('11111111-0000-0000-0000-000000000043', _t0() - interval '1 day') AS c2 \gset
SELECT _t_eqt('S18.seis_declarados_passa',
  _t_ad(:'c2', _t0(), ARRAY[_t_wp('WP01'), _t_wp('WP02'), _t_wp('WP03'), _t_wp('WP04'), _t_wp('WP06'), _t_wp('WP07')], 'veredito'), 'passa');
SELECT _t_eqt('S18.fora_do_catalogo_nao_medido',
  _t_ad(:'c2', _t0(), ARRAY[_t_wp('WP01'), _t_wp('WP02'), _t_wp('WP03'), _t_wp('WP04'), _t_wp('WP06'), _t_wp('WP07'),
                            'a0000000-0000-0000-0000-000000000099'::uuid], 'veredito'), 'nao_medido');
SELECT _t_eqt('S18.fora_do_catalogo_motivo',
  _t_ad(:'c2', _t0(), ARRAY[_t_wp('WP01'), 'a0000000-0000-0000-0000-000000000099'::uuid], 'motivo'), 'wp_declarado_nao_medido');
SELECT _t_eqt('S18.fora_do_catalogo_pelo_uuid',
  _t_ad(:'c2', _t0(), ARRAY[_t_wp('WP01'), 'a0000000-0000-0000-0000-000000000099'::uuid], 'declarados_nao_medidos'),
  '["a0000000-0000-0000-0000-000000000099"]');
SQL
}

# S19 — a faixa da razão pelas somas inteiras: seis coerentes (tolerância de duas sobras), Σ dosado 10.799,52 ÷
#       Σ retirada 12.000 = 0,89996. A razão EXIBIDA arredonda para 0,9 mas o veredito é reprova (antes: passa).
cen_S19() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000044', _t0() - interval '10 days',
                 _t_it('WP01', 4, 0, 1, 100), _t_it('WP02', 4, 0, 1, 100), _t_it('WP03', 4, 0, 1, 100),
                 _t_it('WP04', 4, 0, 1, 100), _t_it('WP06', 4, 0, 1, 100), _t_it('WP07', 4, 0, 1, 100));
SELECT _t_dose(w, _t0() - interval '5 days', 1800) FROM unnest(ARRAY['WP01', 'WP02', 'WP03', 'WP04', 'WP06']) w;
SELECT _t_dose('WP07', _t0() - interval '5 days', 1799.52);
SELECT _t_contar('11111111-0000-0000-0000-000000000045', _t0() - interval '1 day',
                 _t_it('WP01', 2, 0, 1, 62), _t_it('WP02', 2, 0, 1, 62), _t_it('WP03', 2, 0, 1, 62),
                 _t_it('WP04', 2, 0, 1, 62), _t_it('WP06', 2, 0, 1, 62), _t_it('WP07', 2, 0, 1, 62)) AS c2 \gset
SELECT _t_eq('S19.seis_coerentes', _t_a(:'c2', _t0(), 'wp_coerentes')::numeric, 6);
SELECT _t_eq('S19.razao_exibida_09', _t_a(:'c2', _t0(), 'razao')::numeric, 0.9);
SELECT _t_eqt('S19.reprova', _t_a(:'c2', _t0(), 'veredito'), 'reprova');
SELECT _t_eqt('S19.motivo', _t_a(:'c2', _t0(), 'motivo'), 'razao_fora_da_faixa');
SQL
}

# S20 — o TETO da faixa (corretiva pré-piloto): seis coerentes (tolerância 910 de duas sobras), retirada 2.000 e
#       dosado 2.300 por WP: desvio +300 ≤ 910 em cada um, e Σ dosado 13.800 ÷ Σ retirada 12.000 = 1,15 > 1,10 →
#       reprova. Sem o `s_dos <= razao_max * s_ret` (só o piso), passaria: a F24 prova que o teto tem dente.
cen_S20() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000046', _t0() - interval '10 days',
                 _t_it('WP01', 4, 0, 1, 100), _t_it('WP02', 4, 0, 1, 100), _t_it('WP03', 4, 0, 1, 100),
                 _t_it('WP04', 4, 0, 1, 100), _t_it('WP06', 4, 0, 1, 100), _t_it('WP07', 4, 0, 1, 100));
SELECT _t_dose(w, _t0() - interval '5 days', 2300) FROM unnest(ARRAY['WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07']) w;
SELECT _t_contar('11111111-0000-0000-0000-000000000047', _t0() - interval '1 day',
                 _t_it('WP01', 2, 0, 1, 62), _t_it('WP02', 2, 0, 1, 62), _t_it('WP03', 2, 0, 1, 62),
                 _t_it('WP04', 2, 0, 1, 62), _t_it('WP06', 2, 0, 1, 62), _t_it('WP07', 2, 0, 1, 62)) AS c2 \gset
SELECT _t_eq('S20.seis_coerentes', _t_a(:'c2', _t0(), 'wp_coerentes')::numeric, 6);
SELECT _t_eq('S20.desvio_300', _t_pn('WP01', :'c2', _t0(), 'desvio_ml'), 300);
SELECT _t_eq('S20.razao_115', _t_a(:'c2', _t0(), 'razao')::numeric, 1.15);
SELECT _t_eqt('S20.reprova', _t_a(:'c2', _t0(), 'veredito'), 'reprova');
SELECT _t_eqt('S20.motivo', _t_a(:'c2', _t0(), 'motivo'), 'razao_fora_da_faixa');
SQL
}

# ═══════════ Dosado do estimador (2026-12-06, 20261206220000): greatest(atual, máximo já visto) ═══════════
# S21 — a origem EDITA e APAGA doses dentro do trecho. Contado à mão (C1 = 4.240 em cada WP, C2 a T0 − 1 d):
#   WP01: dose de 1.000 em T0 − 5 d repromovida para 400 (o máximo segue 1.000). O físico gastou 1.000: C2 = 4 QT +
#         0 mm = 3.240. Dosado 1.000, estimado 4.240 − 1.000 = 3.240, desvio 0 → coerente. (Bruto: dosado 400,
#         estimado 3.840, desvio −600 → pede conciliação: falso vermelho contra o que o motor lê.)
#   WP02: dose de 800 em T0 − 5 d REJEITADA depois (cabeçalho rejeitada, itens apagados); o físico NÃO gastou: C2 =
#         4 QT + 100 mm = 4.240. O motor segue descontando 800 (estimado 3.440): desvio +800 > tolerância 100 (retirada
#         0) → pede conciliação, deriva positiva. (Bruto: dosado 0, desvio 0 → coerente: a coerência que o motor NÃO tem.)
cen_S21() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_c1('11111111-0000-0000-0000-000000000046', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_dose_p('PE01', 'WP01', _t0() - interval '5 days', 1000);
SELECT _t_dose_p('PE02', 'WP02', _t0() - interval '5 days', 800);
SELECT _t_dose(w, _t0() - interval '5 days', ml) FROM (VALUES ('WP03', 700), ('WP04', 600), ('WP06', 900), ('WP07', 550)) v(w, ml);
SELECT _t_repromover('PE01', 'WP01', _t0() - interval '5 days', 400);
SELECT _t_rejeitar('PE02');
SELECT _t_contar('11111111-0000-0000-0000-000000000047', _t0() - interval '1 day',
                 _t_it('WP01', 4, 0, 0, 0), _t_it('WP02', 4, 0, 0, 100), _t_it('WP03', 4, 0, 0, 30),
                 _t_it('WP04', 4, 0, 0, 40), _t_it('WP06', 4, 0, 0, 10), _t_it('WP07', 4, 0, 0, 45)) AS c2 \gset
SELECT _t_eqt('S21.wp01_coerente', _t_p('WP01', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eq('S21.wp01_dosado_1000', _t_pn('WP01', :'c2', _t0(), 'dosado_ml'), 1000);
SELECT _t_eq('S21.wp01_desvio_0', _t_pn('WP01', :'c2', _t0(), 'desvio_ml'), 0);
SELECT _t_eqt('S21.wp02_exige', _t_p('WP02', :'c2', _t0(), 'estado'), 'exige_conciliacao');
SELECT _t_eqt('S21.wp02_deriva_positiva', _t_p('WP02', :'c2', _t0(), 'lado'), 'deriva_positiva');
SELECT _t_eq('S21.wp02_dosado_800', _t_pn('WP02', :'c2', _t0(), 'dosado_ml'), 800);
SELECT _t_eq('S21.wp02_desvio_800', _t_pn('WP02', :'c2', _t0(), 'desvio_ml'), 800);
SELECT _t_eqt('S21.wp03_intocado_coerente', _t_p('WP03', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eqt('S21.agregado_reprova', _t_a(:'c2', _t0(), 'veredito'), 'reprova');
SQL
}

# S22 — a origem REDATA doses (a repromoção muda a data; o máximo guarda [menor, maior] já vistas). C1 a T0 − 10 d,
#       C2 a T0 − 1 d (padrão: o físico gastou cada dose antes de C2), C3 a T0 − 6 h só com o WP04 (igual à C2).
#   WP03: 700 em T0 − 5 d → T0 − 3 d: as duas datas DENTRO de (t1, t2] → conta uma vez: dosado 700, coerente.
#   WP04: 600 em T0 − 2 d → T0 − 12 h: cruza t2. O estimador a conta em (t1, t2] (datada em t2) E em (t2, t3] →
#         os dois pares são desconhecidos (dose_redatada_na_borda), sem dosado nem desvio.
#   WP06: 900 em T0 − 11 d → T0 − 5 d: cruza t1 (a dose pode já estar em C1) → desconhecido.
#   WP02: 800 em T0 − 2 d → T0 − 12 h e depois REJEITADA (sem item atual, só o máximo) → desconhecido também.
#   WP01 e WP07 sem edição → coerentes. Agregado de C2 → nao_medido (nunca passa com WP desconhecido).
cen_S22() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_dose_p('PR06', 'WP06', _t0() - interval '11 days', 900);
SELECT _t_c1('11111111-0000-0000-0000-000000000048', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_dose('WP01', _t0() - interval '5 days', 1000);
SELECT _t_dose('WP07', _t0() - interval '5 days', 550);
SELECT _t_dose_p('PR03', 'WP03', _t0() - interval '5 days', 700);
SELECT _t_dose_p('PR04', 'WP04', _t0() - interval '2 days', 600);
SELECT _t_dose_p('PR02', 'WP02', _t0() - interval '2 days', 800);
SELECT _t_repromover('PR03', 'WP03', _t0() - interval '3 days', 700);
SELECT _t_repromover('PR04', 'WP04', _t0() - interval '12 hours', 600);
SELECT _t_repromover('PR06', 'WP06', _t0() - interval '5 days', 900);
SELECT _t_repromover('PR02', 'WP02', _t0() - interval '12 hours', 800);
SELECT _t_rejeitar('PR02');
SELECT _t_c2('11111111-0000-0000-0000-000000000049', _t0() - interval '1 day') AS c2 \gset
SELECT _t_contar('11111111-0000-0000-0000-000000000050', _t0() - interval '6 hours', _t_it('WP04', 4, 0, 0, 40)) AS c3 \gset
SELECT _t_eqt('S22.wp01_coerente', _t_p('WP01', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eqt('S22.wp03_redatada_dentro_coerente', _t_p('WP03', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eq('S22.wp03_dosado_700', _t_pn('WP03', :'c2', _t0(), 'dosado_ml'), 700);
SELECT _t_eqt('S22.wp04_desconhecido', _t_p('WP04', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S22.wp04_motivo', _t_mot('WP04', :'c2', _t0()), 'dose_redatada_na_borda');
SELECT _t_nulo('S22.wp04_sem_dosado', _t_p('WP04', :'c2', _t0(), 'dosado_ml'));
SELECT _t_nulo('S22.wp04_sem_desvio', _t_p('WP04', :'c2', _t0(), 'desvio_ml'));
SELECT _t_eqt('S22.wp04_c3_desconhecido', _t_p('WP04', :'c3', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S22.wp06_desconhecido', _t_p('WP06', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S22.wp06_motivo', _t_mot('WP06', :'c2', _t0()), 'dose_redatada_na_borda');
SELECT _t_eqt('S22.wp02_desconhecido', _t_p('WP02', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S22.wp02_motivo', _t_mot('WP02', :'c2', _t0()), 'dose_redatada_na_borda');
SELECT _t_eqt('S22.agregado_nao_medido', _t_a(:'c2', _t0(), 'veredito'), 'nao_medido');
SQL
}

# S23 — as BORDAS exatas da guarda (P2 do Fable). C1 a T0 − 10 d, C2 a T0 − 1 d (padrão), C3 a T0 − 6 h só com o WP02.
#   WP01: 1.000 dosada EXATAMENTE no instante de C1 e repromovida para T0 − 5 d: [t1, T0 − 5 d] toca (t1, t2] sem caber
#         (t1 é do par anterior; o estimador a conta nos dois) → desconhecido.
#   WP02: 800 em T0 − 3 d repromovida para EXATAMENTE t2: [T0 − 3 d, t2] cabe em (t1, t2] → conta uma vez (800,
#         coerente), e o par (t2, t3] não a conta de novo (dosado 0, coerente).
#   WP03: 700 em T0 − 2 d com SÓ o cabeçalho redatado para T0 − 12 h (sem reinserir item: o gatilho do máximo não roda).
#         O helper do estimador lê a data do cabeçalho, então cruza t2 → desconhecido.
#   WP04, WP06, WP07 sem edição → coerentes.
cen_S23() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_dose_p('PB01', 'WP01', _t0() - interval '10 days', 1000);
SELECT _t_c1('11111111-0000-0000-0000-000000000051', _t0() - interval '10 days', 'WP01', 'WP02', 'WP03', 'WP04', 'WP06', 'WP07');
SELECT _t_dose_p('PB02', 'WP02', _t0() - interval '3 days', 800);
SELECT _t_dose_p('PB03', 'WP03', _t0() - interval '2 days', 700);
SELECT _t_dose(w, _t0() - interval '5 days', ml) FROM (VALUES ('WP04', 600), ('WP06', 900), ('WP07', 550)) v(w, ml);
SELECT _t_repromover('PB01', 'WP01', _t0() - interval '5 days', 1000);
SELECT _t_repromover('PB02', 'WP02', _t0() - interval '1 day', 800);
UPDATE tint_consumo_preparacao SET data_dosagem = _t0() - interval '12 hours'
 WHERE account = 'oben' AND store_code = 'M01' AND preparacao_id = 'PB03';
SELECT _t_c2('11111111-0000-0000-0000-000000000052', _t0() - interval '1 day') AS c2 \gset
SELECT _t_contar('11111111-0000-0000-0000-000000000053', _t0() - interval '6 hours', _t_it('WP02', 4, 0, 0, 20)) AS c3 \gset
SELECT _t_eqt('S23.wp01_borda_t1_desconhecido', _t_p('WP01', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S23.wp01_motivo', _t_mot('WP01', :'c2', _t0()), 'dose_redatada_na_borda');
SELECT _t_eqt('S23.wp02_ate_t2_coerente', _t_p('WP02', :'c2', _t0(), 'estado'), 'coerente');
SELECT _t_eq('S23.wp02_dosado_800', _t_pn('WP02', :'c2', _t0(), 'dosado_ml'), 800);
SELECT _t_eqt('S23.wp02_c3_coerente', _t_p('WP02', :'c3', _t0(), 'estado'), 'coerente');
SELECT _t_eq('S23.wp02_c3_dosado_0', _t_pn('WP02', :'c3', _t0(), 'dosado_ml'), 0);
SELECT _t_eqt('S23.wp03_so_cabecalho_desconhecido', _t_p('WP03', :'c2', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('S23.wp03_motivo', _t_mot('WP03', :'c2', _t0()), 'dose_redatada_na_borda');
SELECT _t_eqt('S23.wp04_coerente', _t_p('WP04', :'c2', _t0(), 'estado'), 'coerente');
SQL
}

CENARIOS="S1 S2 S3 S4 S5 S6 S7 S8 S9 S10 S11 S12 S13 S14 S15 S16 S17 S18 S19 S20 S21 S22 S23"
NESP=150   # nº EXATO de asserts: assert que some (cenário que parou no meio) é falha, não verde

# suite <migration> <corretiva> <dosado>: as três, em ordem, numa transação só (como em prod, uma depois da outra);
# depois, os P2 do estimador (20261207090000), que a prod aplica por último.
# A recusa da aplicação leva o NOME da guarda que recusou: "APPLY" sozinho não distingue um erro de sintaxe dela.
suite() {
  local mig=$1 mig2=$2 mig3=$3 p2=${4:-$ESTIM_P2} c db
  PA -q -d postgres -c "DROP DATABASE IF EXISTS tplm" -c "CREATE DATABASE tplm TEMPLATE tpl STRATEGY FILE_COPY" >/dev/null
  if ! PA -d tplm -q --single-transaction -f "$mig" -f "$mig2" -f "$mig3" >/dev/null 2>"$TMP/apply.err"; then
    if grep -q 'sem security_invoker=on' "$TMP/apply.err"; then
      echo "RES|APPLY.POS_VIEW|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
    else
      echo "RES|APPLY|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
    fi
    return 0
  fi
  # Os P2 do estimador por cima (recria o tint_estoque_wp_doses que o sensor chama): o sensor é provado com o dosado
  # que vai rodar em prod. A PÓS deles executa o estimador numa contagem do 1º WP do catálogo, desfeita no fim.
  if ! PA -d tplm -q --single-transaction -f "$p2" >/dev/null 2>"$TMP/apply.err"; then
    echo "RES|APPLY.P2|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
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
CTRL="$(suite "$MIG" "$MIG2" "$MIG3")"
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
  local nome=$1 esperado=$2 mig=$3 mig2=$4 mig3=$5 p2=${6:-$ESTIM_P2} got
  # Sabotagem escrita no formato antigo, de 2 migrations, aplicaria um $mig3 vazio: aborta alto, nunca "vermelho".
  # O 6º argumento (opcional) troca os P2 do estimador aplicados por cima (sabotagem no corpo que eles recriam).
  if [ "$#" -lt 5 ] || [ "$#" -gt 6 ] || [ ! -f "$mig3" ] || [ ! -f "$p2" ]; then echo "✗ fals '$nome' sem as 3 migrations"; exit 1; fi
  # FALS_SO (regex sobre o nome) roda só parte das sabotagens — para depurar; a evidência é a rodada completa.
  if [ -n "${FALS_SO:-}" ] && ! [[ $nome =~ $FALS_SO ]]; then return 0; fi
  got="$(suite "$mig" "$mig2" "$mig3" "$p2" | falhas_de)"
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
# troca <origem> <saida> <âncora> <novo> [<âncora> <novo> ...] — cada âncora uma vez. A origem é a migration onde o
# código sabotado VIVE: a interna dos pares na do dosado ($MIG3), a do agregado na corretiva ($MIG2), os wrappers, as
# views e o PÓS delas na original ($MIG).
troca() {
  local src=$1 out=$2; shift 2
  local args=()
  while [ "$#" -ge 2 ]; do args+=("$1" "$2" 1); shift 2; done
  python3 -c "$TROCA" "$src" "$out" "${args[@]}"
  if cmp -s "$src" "$out"; then echo "✗ sabotagem no-op"; exit 1; fi
  return 0
}

echo "════ FALSIFICAÇÕES ════"
# F1: entradas sem o que a C2 viu: o falso vermelho do Codex volta. Desde o 3º Codex da corretiva do estimador o livro
# credita a vista pelo p_ate (não pelo corte de contagens), então cortar as contagens do livro de t2 em t1 virou no-op;
# a sabotagem agora vive onde a proteção vive: o livro VIVO — desde os P2 do Fable (20261207090000) o corpo deles —,
# re-criado por cima dos P2 (depois da PÓS, que confere o md5), com a vista da contagem EXATAMENTE em p_ate (a C2) fora.
python3 - "$ESTIM_P2" "$TMP/f1_livro.sql" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
ini = s.index("CREATE OR REPLACE FUNCTION public.tint_entrada_wp_livro(")
fim = s.index("\n$$;", ini) + len("\n$$;")
open(sys.argv[2], "w", encoding="utf-8").write(s[ini:fim] + "\n")
PY
troca "$TMP/f1_livro.sql" "$TMP/f1_livro_sab.sql" \
  "AND tc.empresa = p_empresa AND tc.contado_em <= p_ate;" \
  "AND tc.empresa = p_empresa AND tc.contado_em < p_ate;"
cat "$ESTIM_P2" "$TMP/f1_livro_sab.sql" > "$TMP/f1.sql"
fals "F1 entradas sem a chegada vista na C2" "S10.funcionario_ve_desvio_0 S10.funcionario_ve_entrada_3240 S7.a_coerente S7.a_desvio_0 S7.a_entradas_3240" "$MIG" "$MIG2" "$MIG3" "$TMP/f1.sql"

# F2: lacuna de cobertura ignorada (o trecho sem extração vira "zero dosado"; a duração segue só exibida).
troca "$MIG3" "$TMP/f2.sql" "      IF NOT (v_cob @> v_jan) THEN
        v_incompleto := true;
      END IF;
" ""
fals "F2 lacuna de cobertura ignorada" "S12.agregado_nao_medido S12.wp01_motivo S12.wp01_nao_medido S5.agregado_motivo S5.agregado_nao_medido S5.declarado_faltando_wp07 S5.wp07_nao_medido S5.wp07_sem_desvio S6.a_antes_nao_medido S6.b_par_antigo_nao_medido S6.b_sem_intermediaria_nao_medido" "$MIG" "$MIG2" "$TMP/f2.sql"

# F3: tolerância de UMA leitura só (sem a sobra e a resolução de C1).
troca "$MIG3" "$TMP/f3.sql" \
  "        + CASE WHEN v_p.a_sobra > 0 THEN k.tol_sobra_ml ELSE 0 END
" "" \
  "        + v_p.a_resol + v_p.resol_ml," "        + v_p.resol_ml,"
fals "F3 tolerância de uma leitura só" "S11.b_motivo S11.b_razao_075 S11.b_seis_coerentes S9.desvio_900_coerente S9.tol_duas_leituras_910" "$MIG" "$MIG2" "$TMP/f3.sql"

# F4: sem a precedência (2): WP declarado não medido deixa de segurar o agregado (o falso verde do S5).
troca "$MIG2" "$TMP/f4.sql" \
  "WHEN cardinality(v.decl_nao) > 0 THEN 'nao_medido'" "WHEN false THEN 'nao_medido'" \
  "WHEN cardinality(v.decl_nao) > 0 THEN 'wp_declarado_nao_medido'" "WHEN false THEN 'wp_declarado_nao_medido'"
fals "F4 sem a precedência do conjunto declarado" "S1.c1_agregado_motivo S18.fora_do_catalogo_motivo S18.fora_do_catalogo_nao_medido S5.agregado_motivo S5.agregado_nao_medido" "$MIG" "$TMP/f4.sql" "$MIG3"

# F5: lado da deriva invertido.
troca "$MIG3" "$TMP/f5.sql" "lado := CASE WHEN desvio_ml < 0 THEN" "lado := CASE WHEN desvio_ml > 0 THEN"
fals "F5 lado da deriva invertido" "S2.wp01_deriva_negativa S21.wp02_deriva_positiva S3.wp01_deriva_positiva S4.wp07_deriva_positiva" "$MIG" "$MIG2" "$TMP/f5.sql"

# F6: ausente vira número (o desconhecido segue para o veredito com o que tiver).
troca "$MIG3" "$TMP/f6.sql" "    IF v_desconhecido THEN
      estado := 'desconhecido';" "    IF false THEN
      estado := 'desconhecido';"
fals "F6 desconhecido vira número" "S13.agregado_nao_medido S13.wp01_desconhecido S13.wp01_sem_dosado S14.cx_wp07_desconhecido S15.wp01_desconhecido S15.wp01_sem_desvio S16.wp01_desconhecido S17.wp01_desconhecido S22.agregado_nao_medido S22.wp02_desconhecido S22.wp04_c3_desconhecido S22.wp04_desconhecido S22.wp04_sem_desvio S22.wp04_sem_dosado S22.wp06_desconhecido S23.wp01_borda_t1_desconhecido S23.wp03_so_cabecalho_desconhecido S8.canister_faltando_desconhecido S8.canister_faltando_sem_desvio S8.nf_un_desconhecido S8.nf_un_sem_desvio S8.nf_un_sem_entradas" "$MIG" "$MIG2" "$TMP/f6.sql"

# F7: gate da leitura dos pares desligado.
troca "$MIG" "$TMP/f7.sql" "    RAISE EXCEPTION 'tint_contagem_conciliacao_em: sem permissão' USING ERRCODE = '42501';" "    NULL;"
fals "F7 gate da leitura dos pares" "S10.cliente_pares_42501" "$TMP/f7.sql" "$MIG2" "$MIG3"

# F8: view sem security_invoker — o PÓS da migration recusa a aplicação.
troca "$MIG" "$TMP/f8.sql" "CREATE OR REPLACE VIEW public.tint_contagem_conciliacao WITH (security_invoker = on) AS" \
  "CREATE OR REPLACE VIEW public.tint_contagem_conciliacao AS"
fals "F8 view sem security_invoker (PÓS)" "APPLY.POS_VIEW" "$TMP/f8.sql" "$MIG2" "$MIG3"

# F9: view sem security_invoker E sem a guarda do PÓS — a prova pega sozinha.
troca "$MIG" "$TMP/f9.sql" "CREATE OR REPLACE VIEW public.tint_contagem_conciliacao WITH (security_invoker = on) AS" \
  "CREATE OR REPLACE VIEW public.tint_contagem_conciliacao AS" \
  "                      AND 'security_invoker=on' = ANY (COALESCE(c.reloptions, '{}'::text[]))) THEN" ") THEN"
fals "F9 view sem security_invoker (prova)" "S10.EXEC S10.views_security_invoker" "$TMP/f9.sql" "$MIG2" "$MIG3"

# F10: razão sem a faixa (todo agregado que chega ao passo 4 passa).
troca "$MIG2" "$TMP/f10.sql" "WHEN v.na_faixa THEN 'passa'" "WHEN true THEN 'passa'" \
  "WHEN v.na_faixa THEN 'razao_na_faixa'" "WHEN true THEN 'razao_na_faixa'"
fals "F10 razão sem a faixa" "S11.b_motivo S11.b_reprova S19.motivo S19.reprova S20.motivo S20.reprova" "$MIG" "$TMP/f10.sql" "$MIG3"

# F11: sem o mínimo de 5 WP com retirada (precedência 3).
troca "$MIG2" "$TMP/f11.sql" "WHEN v.n_ret < k.wp_min THEN 'nao_medido'" "WHEN false THEN 'nao_medido'" \
  "WHEN v.n_ret < k.wp_min THEN 'poucos_wp_com_retirada'" "WHEN false THEN 'poucos_wp_com_retirada'"
fals "F11 sem o mínimo de WP com retirada" "S11.a_motivo S11.a_poucos_nao_medido" "$MIG" "$TMP/f11.sql" "$MIG3"

# F12: o trecho inclui o instante de C1 (a dose já contada em C1 entra de novo).
troca "$MIG3" "$TMP/f12.sql" "CASE WHEN v_or.ativa_desde > v_p.a_em THEN '[' ELSE '(' END" "'['"
fals "F12 trecho fechado em t1" "S1.agregado_6_com_retirada S1.agregado_motivo S1.agregado_passa S1.wp02_dose_em_t1_fora S23.wp01_borda_t1_desconhecido S23.wp01_motivo S23.wp02_c3_coerente S23.wp02_c3_dosado_0" "$MIG" "$MIG2" "$TMP/f12.sql"

# F13: gate do agregado desligado.
troca "$MIG" "$TMP/f13.sql" "    RAISE EXCEPTION 'tint_contagem_conciliacao_agregado_em: sem permissão' USING ERRCODE = '42501';" "    NULL;"
fals "F13 gate do agregado" "S10.cliente_agregado_42501" "$TMP/f13.sql" "$MIG2" "$MIG3"

# ── Achados do Codex: cada guarda da corretiva, desligada sozinha, deixa vermelho SÓ o seu cenário ──
# F14: a cobertura volta a ser decidida pela DURAÇÃO do buraco (o instante t2 descoberto passa).
troca "$MIG3" "$TMP/f14.sql" "      IF NOT (v_cob @> v_jan) THEN
        v_incompleto := true;" "      IF false THEN
        v_incompleto := true;" \
  "      v_gap := v_gap + v_x;" "      v_gap := v_gap + v_x;
      IF v_x > 0 THEN v_incompleto := true; END IF;"
fals "F14 cobertura pela duração" "S12.agregado_nao_medido S12.wp01_motivo S12.wp01_nao_medido" "$MIG" "$MIG2" "$TMP/f14.sql"

# F15: dose sem corante ignorada.
troca "$MIG3" "$TMP/f15.sql" "    IF v_sem_corante THEN" "    IF false THEN"
fals "F15 dose sem corante ignorada" "S13.agregado_nao_medido S13.wp01_desconhecido S13.wp01_motivo S13.wp01_sem_dosado" "$MIG" "$MIG2" "$TMP/f15.sql"

# F16: contagens no mesmo instante viram par medido.
troca "$MIG3" "$TMP/f16.sql" "IF v_p.a_em = v_p.c_em THEN" "IF false THEN"
fals "F16 contagens no mesmo instante" "S14.cx_wp07_desconhecido S14.cx_wp07_motivo" "$MIG" "$MIG2" "$TMP/f16.sql"

# F17: contagem antes do início do livro medida mesmo assim.
troca "$MIG3" "$TMP/f17.sql" "IF v_p.a_em < k.livro_inicio THEN" "IF false THEN"
fals "F17 contagem antes do livro" "S15.wp01_desconhecido S15.wp01_motivo S15.wp01_sem_desvio" "$MIG" "$MIG2" "$TMP/f17.sql"

# F18: entrada negativa medida mesmo assim (a perda física some no desvio 0).
troca "$MIG3" "$TMP/f18.sql" "IF entradas_ml < 0 THEN" "IF false THEN"
fals "F18 entrada negativa" "S16.wp01_desconhecido S16.wp01_motivo" "$MIG" "$MIG2" "$TMP/f18.sql"

# F19: empresa sem origem medida mesmo assim.
troca "$MIG3" "$TMP/f19.sql" "IF NOT v_tem_origem THEN" "IF false THEN"
fals "F19 empresa sem origem" "S17.wp01_desconhecido S17.wp01_motivo" "$MIG" "$MIG2" "$TMP/f19.sql"

# F20: o conjunto declarado volta a partir do catálogo (o WP que saiu dele some).
troca "$MIG2" "$TMP/f20.sql" "      LEFT JOIN cat ON cat.wp = d.wp" "      JOIN cat ON cat.wp = d.wp"
fals "F20 declarado filtrado pelo catálogo" "S18.fora_do_catalogo_motivo S18.fora_do_catalogo_nao_medido S18.fora_do_catalogo_pelo_uuid" "$MIG" "$TMP/f20.sql" "$MIG3"

# F21: a faixa volta a olhar a razão ARREDONDADA (0,89996 → 0,9000 passa).
troca "$MIG2" "$TMP/f21.sql" "WHEN v.na_faixa THEN 'passa'" "WHEN v.raz BETWEEN k.razao_min AND k.razao_max THEN 'passa'" \
  "WHEN v.na_faixa THEN 'razao_na_faixa'" "WHEN v.raz BETWEEN k.razao_min AND k.razao_max THEN 'razao_na_faixa'"
fals "F21 faixa pela razão arredondada" "S19.motivo S19.reprova" "$MIG" "$TMP/f21.sql" "$MIG3"

# F22/F23: o wrapper devolve NADA ao service_role. A paridade antiga (só e_srv − e_dono) aprovava isto.
troca "$MIG" "$TMP/f22.sql" "  RETURN QUERY SELECT * FROM public.tint_contagem_conciliacao_em_interno(p_empresa, p_agora);" \
  "  RETURN QUERY SELECT * FROM public.tint_contagem_conciliacao_em_interno(p_empresa, p_agora) WHERE auth.role() IS DISTINCT FROM 'service_role';"
fals "F22 pares vazios para o service_role" "S10.paridade_dono_funcionario_service" "$TMP/f22.sql" "$MIG2" "$MIG3"
troca "$MIG" "$TMP/f23.sql" "  RETURN QUERY SELECT * FROM public.tint_contagem_conciliacao_agregado_em_interno(p_empresa, p_agora, p_declarados);" \
  "  RETURN QUERY SELECT * FROM public.tint_contagem_conciliacao_agregado_em_interno(p_empresa, p_agora, p_declarados) WHERE auth.role() IS DISTINCT FROM 'service_role';"
fals "F23 agregado vazio para o service_role" "S10.paridade_agregado_funcionario_service" "$TMP/f23.sql" "$MIG2" "$MIG3"

# ── Dosado do estimador (20261206220000): cada camada nova, desligada sozinha, deixa vermelho SÓ o seu cenário ──
# F25: o dosado volta a ser o consumo BRUTO (o sensor de antes): a dose editada conta pela atual e a rejeitada some.
troca "$MIG3" "$TMP/f25.sql" "      SELECT v_dos + COALESCE(sum(ds.ml), 0) INTO v_dos
        FROM public.tint_estoque_wp_doses(v_or.account, v_or.store_code, v_p.wp, v_lo, v_hi) ds
       WHERE v_jan @> ds.data_dosagem AND v_cob @> ds.data_dosagem;" "      SELECT v_dos + COALESCE(sum(c.qtd_ml), 0) INTO v_dos
        FROM public.tint_consumo_corante c
        JOIN public.tint_consumo_preparacao p
          ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
       WHERE c.account = v_or.account AND c.store_code = v_or.store_code
         AND c.tint_corante_id = v_p.wp AND p.situacao = 'valida'
         AND v_jan @> c.data_dosagem AND v_cob @> c.data_dosagem;"
fals "F25 dosado bruto" "S21.wp01_coerente S21.wp01_desvio_0 S21.wp01_dosado_1000 S21.wp02_deriva_positiva S21.wp02_desvio_800 S21.wp02_dosado_800 S21.wp02_exige" "$MIG" "$MIG2" "$TMP/f25.sql"

# F26: a dose redatada na borda é medida mesmo assim (o estimador a conta nos dois pares vizinhos).
troca "$MIG3" "$TMP/f26.sql" "    IF v_redatada THEN" "    IF false THEN"
fals "F26 dose redatada na borda medida" "S22.agregado_nao_medido S22.wp02_desconhecido S22.wp02_motivo S22.wp04_c3_desconhecido S22.wp04_desconhecido S22.wp04_motivo S22.wp04_sem_desvio S22.wp04_sem_dosado S22.wp06_desconhecido S22.wp06_motivo S23.wp01_borda_t1_desconhecido S23.wp01_motivo S23.wp03_motivo S23.wp03_so_cabecalho_desconhecido" "$MIG" "$MIG2" "$TMP/f26.sql"

# F27: a guarda da borda só olha a preparação válida com dose atual (a rejeitada, que o estimador mantém, escapa).
troca "$MIG3" "$TMP/f27.sql" "
                         OR mx.qtd_ml_max IS NOT NULL)" ")"
fals "F27 guarda da borda sem a dose rejeitada" "S22.wp02_desconhecido S22.wp02_motivo" "$MIG" "$MIG2" "$TMP/f27.sql"

# F28: o desconhecido da borda exibe o dosado (que conta a dose nos dois pares).
troca "$MIG3" "$TMP/f28.sql" "      IF v_incompleto OR v_sem_corante OR v_redatada THEN" "      IF v_incompleto OR v_sem_corante THEN"
fals "F28 dosado exibido no desconhecido da borda" "S22.wp04_sem_dosado" "$MIG" "$MIG2" "$TMP/f28.sql"

# F29: o intervalo das datas vistas ABERTO nas pontas: a dose vista exatamente em t1 passa a "caber" no trecho.
troca "$MIG3" "$TMP/f29.sql" "greatest(p.data_dosagem, mx.data_max), '[]') AS vistas) d" "greatest(p.data_dosagem, mx.data_max), '()') AS vistas) d"
fals "F29 intervalo das datas vistas aberto" "S23.wp01_borda_t1_desconhecido S23.wp01_motivo" "$MIG" "$MIG2" "$TMP/f29.sql"

# F30: a guarda olha só as datas do máximo, sem a do cabeçalho (o helper do estimador lê as duas).
troca "$MIG3" "$TMP/f30.sql" "tstzrange(least(p.data_dosagem, mx.data_min),
                                                        greatest(p.data_dosagem, mx.data_max), '[]') AS vistas" "tstzrange(COALESCE(mx.data_min, p.data_dosagem),
                                                        COALESCE(mx.data_max, p.data_dosagem), '[]') AS vistas"
fals "F30 guarda sem a data do cabeçalho" "S23.wp03_motivo S23.wp03_so_cabecalho_desconhecido" "$MIG" "$MIG2" "$TMP/f30.sql"

# F24: a faixa sem o TETO (só o piso de 0,90): a razão 1,15 do S20 passa.
troca "$MIG2" "$TMP/f24.sql" " AND agg.s_dos <= k.razao_max * agg.s_ret)" ")"
fals "F24 razão sem o teto de 1,10" "S20.motivo S20.reprova" "$MIG" "$TMP/f24.sql" "$MIG3"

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
if [ "$VERM" -ne 30 ]; then
  echo "✗ esperava 30 sabotagens, rodaram $VERM"
  exit 1
fi
echo "✅ PROVA OK — controle verde ($NTOT asserts) + $VERM falsificações com vermelho exato · locale=$LOC"
