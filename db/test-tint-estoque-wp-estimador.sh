#!/usr/bin/env bash
# test-tint-estoque-wp-estimador.sh — prova PG17 do estimador WP: a migration-base 20261205110000 (aplicada no template)
# e, por cima, a pilha da prod: a CORRETIVA 20261205180000 (#1796), a A2 20261206200000 (#1802) e os P2 do Fable
# 20261207090000, que é a migration sob prova. Cada sabotagem recai no arquivo que guarda o corpo VIVO da função.
# (giro de corante, Fase 2: contagem, recarga, livro de entradas cronológico por WP e o total estimado de cada WP).
#
# Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §4, §5, §6, §11 (PR 2).
#
# Snapshot VIVO + a migration-base do consumo (20261028100000) no template; a migration sob prova é a REAL, aplicada
# por suíte. Relógio fixo T0 = 2026-11-20 00:00 SP (passado: a RPC recusa contado_em no futuro do relógio real).
# Cada cenário roda num banco próprio, clonado do template.
#
# Os contraexemplos das revisões adversariais (Codex, 05/12, e o retroativo) conferem a POSIÇÃO FÍSICA ÚTIL (total útil +
# a caminho) contra um valor contado à mão, independente do livro — o invariante algébrico sozinho fecharia com a lata
# contada 2×. A identidade do livro é recalculada POR FORA, com os termos públicos (nunca pelo `inconsistente` dele).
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
EST_BASE="$REPO_ROOT/supabase/migrations/20261205110000_tint_estoque_wp_estimador.sql"   # já aplicada em prod (#1771)
# A pilha que a prod tem, na ordem, cada uma na sua transação (como o db:aplicar): corretiva (#1796) → A2 (#1802) →
# os P2 do Fable (sob prova). Cada sabotagem mira o arquivo que guarda o corpo VIVO da função: sabotar a corretiva numa
# função que a A2 ou os P2 recriam seria no-op (e a PRE de quem recria abortaria).
COR="$REPO_ROOT/supabase/migrations/20261205180000_tint_estoque_wp_estimador_corretiva.sql"   # aplicada (#1796)
A2="$REPO_ROOT/supabase/migrations/20261206200000_tint_estimador_m02_taxa_emprestada.sql"     # aplicada (#1802)
MIG="$REPO_ROOT/supabase/migrations/20261207090000_tint_estimador_wp_p2s_fable.sql"           # sob prova
# Por cima da pilha, à parte (suite_aceite): NF aceita com divergência = quantidade desconhecida. SO_ACEITE=1 roda só ela.
ACE="$REPO_ROOT/db/2026-12-22-tint-corante-nf-aceita-divergencia.sql"
# E por cima dela (suite_cancelada): NF cancelada no Omie depois de conferida = quantidade desconhecida.
CAN="$REPO_ROOT/db/2026-12-24-tint-corante-nf-cancelada-encerrada.sql"
export LC_ALL=C LANG=C

[ -f "$SNAP" ] || { echo "INFRA: snapshot ausente: $SNAP"; exit 1; }
[ -f "$BASE" ] || { echo "migration-base ausente: $BASE"; exit 1; }
[ -f "$EST_BASE" ] || { echo "migration-base do estimador ausente: $EST_BASE"; exit 1; }
for f in "$COR" "$A2" "$MIG" "$ACE" "$CAN"; do [ -f "$f" ] || { echo "migration ausente: $f"; exit 1; }; done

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
T0 -q --single-transaction -f "$EST_BASE" >/dev/null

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

-- Usuários: staff (employee, SEM a capacidade de compras: a RLS de pedido_compra_item é master-only) e cliente.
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
-- Extração (cobertura) de uma máquina. completa_em: por padrão o fim da janela; p_completa = false = incompleta.
CREATE FUNCTION _t_ext(p_desde timestamptz, p_ate timestamptz, p_completa boolean DEFAULT true, p_store text DEFAULT 'M01',
                       p_completa_em timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v uuid := gen_random_uuid();
BEGIN
  INSERT INTO tint_consumo_planos (extracao_id, account, store_code, modo, janela_desde, janela_ate, criado_em, expira_em)
  VALUES (v, 'oben', p_store, 'incremental', p_desde, p_ate, p_ate, p_ate + interval '30 minutes');
  INSERT INTO tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate, consultado_em,
                                      total_lotes, criada_em, completa_em)
  VALUES (v, 'oben', p_store, 'incremental', p_desde, p_ate, p_ate, 1, p_ate,
          CASE WHEN p_completa THEN COALESCE(p_completa_em, p_ate) END);
END $$;
-- Uma preparação válida com uma dose. p_run_criado_em: a (re)promoção da preparação (padrão: o instante da dose).
CREATE FUNCTION _t_dose(p_wp text, p_em timestamptz, p_ml numeric, p_store text DEFAULT 'M01',
                        p_run_criado_em timestamptz DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text := 'P' || md5(random()::text);
BEGIN
  INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
  VALUES ('oben', p_store, v, p_em, 'valida', p_em, COALESCE(p_run_criado_em, p_em), gen_random_uuid());
  INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml, data_dosagem, sync_run_id, run_criado_em)
  VALUES ('oben', p_store, v, 1, 'x', _t_wp(p_wp), p_ml, p_em, gen_random_uuid(), COALESCE(p_run_criado_em, p_em));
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
-- NF recebida no app com um item de WP (litros), no depósito OB. Emissão: por padrão o dia da criação. O item nasce
-- com o cabeçalho (p_item_criado: o reparo que insere o item depois); o default now() do item seria o relógio REAL.
CREATE FUNCTION _t_nf(p_sku bigint, p_litros numeric, p_status text, p_criada timestamptz, p_efetivada timestamptz,
                      p_unidade text DEFAULT 'L', p_wh text DEFAULT 'OB', p_emitida timestamptz DEFAULT NULL,
                      p_status_item text DEFAULT 'pendente', p_conferida integer DEFAULT 0, p_obs text DEFAULT NULL,
                      p_item_criado timestamptz DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v uuid; vi uuid := gen_random_uuid();
BEGIN
  INSERT INTO nfe_recebimentos (warehouse_id, numero_nfe, chave_acesso, cnpj_emitente, data_emissao, status, efetivado_at, created_at)
  VALUES ((SELECT id FROM warehouses WHERE code = p_wh), left(md5(random()::text), 9), md5(random()::text), '1',
          (COALESCE(p_emitida, p_criada) AT TIME ZONE 'America/Sao_Paulo')::date, p_status, p_efetivada, p_criada) RETURNING id INTO v;
  INSERT INTO nfe_recebimento_itens (id, nfe_recebimento_id, sequencia, descricao, unidade_nfe, quantidade_nfe, quantidade_esperada,
                                     produto_omie_id, status_item, quantidade_conferida, observacao_divergencia, created_at)
  VALUES (vi, v, 1, 'WP', p_unidade, p_litros, 0, p_sku, p_status_item, p_conferida, p_obs, COALESCE(p_item_criado, p_criada));
  RETURN vi;
END $$;
-- Retrato do PO observado do Omie (run) e um item dele.
CREATE FUNCTION _t_run(p_id uuid, p_em timestamptz, p_completa boolean) RETURNS void LANGUAGE sql AS $$
  INSERT INTO reposicao_po_observado_run (run_id, empresa, iniciado_em, concluido_em, janela_de, janela_ate, filtros,
                                          varredura_completa, pendente_aplicado, skus_divergentes, pedidos_lidos, versao_edge)
  VALUES (p_id, 'OBEN', p_em - interval '1 minute', p_em, '2026-09-01', '2026-12-31', '{}'::jsonb, p_completa, true, 0, 1, 't') $$;
CREATE FUNCTION _t_po(p_run uuid, p_po bigint, p_seq integer, p_id_item bigint, p_sku bigint, p_qtde numeric, p_contrib numeric)
RETURNS void LANGUAGE sql AS $$
  INSERT INTO reposicao_po_observado_item (run_id, omie_codigo_pedido, seq_item, id_item, sku_codigo_omie, quantidade,
                                           quantidade_recebida, contribuicao)
  VALUES (p_run, p_po, p_seq, p_id_item, p_sku, p_qtde, 0, p_contrib) $$;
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
-- Recarga numa máquina qualquer (a de cima é só a M01).
CREATE FUNCTION _t_recarga_em(p_client text, p_em timestamptz, p_wp text, p_store text, p_origem text, p_latas int,
                              p_ml numeric) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', true);
  RETURN tint_recarga_registrar(jsonb_build_object(
    'client_uuid', p_client, 'empresa', 'OBEN', 'tint_corante_id', _t_wp(p_wp), 'account', 'oben', 'store_code', p_store,
    'origem', p_origem, 'latas', p_latas, 'ml_despejado', p_ml, 'registrada_em', p_em));
END $$;
-- Tabela de conversão de outra máquina (mesmo desenho da M01), com o volume morto dado.
CREATE FUNCTION _t_canister_em(p_store text, p_morto numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde, volume_morto_ml, resolucao_ml)
  VALUES ('oben', p_store, NULL, 1, '2026-01-01', p_morto, 25) RETURNING id INTO v;
  INSERT INTO tint_canister_conversao_ponto (conversao_id, altura_mm, ml) VALUES (v, 0, 0), (v, 100, 1000), (v, 200, 2000);
END $$;
-- Uma coluna do estimador (texto) para o WP no instante (a função interna: o gate da fronteira é provado no A1).
CREATE FUNCTION _t_e(p_wp text, p_em timestamptz, p_col text) RETURNS text LANGUAGE sql AS $$
  SELECT to_jsonb(e) ->> p_col FROM tint_estoque_wp_estimado_em_interno('OBEN', p_em) e WHERE e.wp_codigo = p_wp $$;
CREATE FUNCTION _t_en(p_wp text, p_em timestamptz, p_col text) RETURNS numeric LANGUAGE sql AS $$ SELECT _t_e(p_wp, p_em, p_col)::numeric $$;
CREATE FUNCTION _t_l(p_wp text, p_em timestamptz, p_col text) RETURNS numeric LANGUAGE sql AS $$
  SELECT (to_jsonb(l) ->> p_col)::numeric FROM tint_entrada_wp_em_interno('OBEN', p_em) l WHERE l.wp_codigo = p_wp $$;
-- POSIÇÃO FÍSICA ÚTIL como o motor a lê (20261205160000, tint_politica_wp_estado): desconhecido → NULL (o motor põe o
-- físico do Omie: nunca é "igual"); negativo → físico 0; senão o útil; mais o a caminho (NULL = 0).
CREATE FUNCTION _t_posicao(p_nome text, p_wp text, p_em timestamptz, p_esp numeric) RETURNS void LANGUAGE sql AS $$
  SELECT _t_eq(p_nome,
               CASE _t_e(p_wp, p_em, 'estado') WHEN 'desconhecido' THEN NULL WHEN 'negativo' THEN 0
                    ELSE _t_en(p_wp, p_em, 'total_util_ml') END
               + COALESCE(_t_en(p_wp, p_em, 'a_caminho_ml'), 0), p_esp) $$;
-- Parcelas de cada NF no livro (confirmado, absorvido, ambíguo, efetivado, pendente): todas ≥ 0.
CREATE FUNCTION _t_parcelas(p_nome text, p_wp text, p_ate timestamptz) RETURNS void LANGUAGE sql AS $$
  SELECT _t_assert(p_nome,
                   COALESCE(bool_and(l.confirmado_ml >= 0 AND l.absorvido_ml >= 0 AND l.ambiguo_ml >= 0
                                     AND l.efetivado_ml >= 0 AND l.pendente_ml >= 0), false),
                   string_agg(l.confirmado_ml || '/' || l.absorvido_ml || '/' || l.ambiguo_ml || '/' || l.efetivado_ml
                              || '/' || l.pendente_ml, ' '))
    FROM tint_entrada_wp_livro('OBEN', _t_wp(p_wp), timestamptz '2026-10-01 00:00-03', p_ate, 'infinity'::timestamptz) l
   WHERE l.tipo = 'nf' $$;
-- Identidade do livro (cada litro num lugar só), para todo WP, RECALCULADA por fora com os termos públicos:
-- pedido + avulsa + órfão = incorporado + a caminho + vencido + ambíguo; e o `inconsistente` dele tem de concordar.
CREATE FUNCTION _t_livro_fecha(p_nome text, p_em timestamptz) RETURNS void LANGUAGE sql AS $$
  SELECT _t_assert(p_nome,
                   bool_and(abs((l.pedido_ml + l.avulsa_ml + l.orfao_ml)
                                - (l.incorporado_ml + l.a_caminho_ml + l.vencido_ml + l.ambiguo_ml)) <= 0.5
                            AND NOT l.inconsistente),
                   string_agg(l.wp_codigo || ':' || (l.pedido_ml + l.avulsa_ml + l.orfao_ml) || '=' ||
                              (l.incorporado_ml + l.a_caminho_ml + l.vencido_ml + l.ambiguo_ml)
                              || CASE WHEN l.inconsistente THEN ':inconsistente' ELSE '' END, ' '))
    FROM tint_entrada_wp_em_interno('OBEN', p_em) l $$;
-- O wrapper PÚBLICO, como service_role (P2-3 do Fable): o interno com a avulsa grampeada em 0, WP a WP; as outras
-- colunas iguais.
CREATE FUNCTION _t_publica(p_nome text, p_em timestamptz) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_n integer; v_det text;
BEGIN
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  SELECT count(*), string_agg(COALESCE(w.wp_codigo, i.wp_codigo) || ':' || COALESCE(w.avulsa_ml::text, 'NULL') || '/'
                              || COALESCE(i.avulsa_ml::text, 'NULL'), ' ')
    INTO v_n, v_det
    FROM tint_entrada_wp_em('OBEN', p_em) w
    FULL JOIN tint_entrada_wp_em_interno('OBEN', p_em) i ON i.tint_corante_id = w.tint_corante_id
   WHERE w.tint_corante_id IS NULL OR i.tint_corante_id IS NULL
      OR w.avulsa_ml IS DISTINCT FROM greatest(i.avulsa_ml, 0) OR NOT (w.avulsa_ml >= 0)
      OR (to_jsonb(w) - 'avulsa_ml') IS DISTINCT FROM (to_jsonb(i) - 'avulsa_ml');
  PERFORM set_config('request.jwt.claim.role', '', true);
  PERFORM _t_assert(p_nome, v_n = 0, COALESCE(v_det, ''));
END $$;
-- Cenário padrão: canister cadastrado e M01 coberta de 01/08 até T0.
CREATE FUNCTION _t_base() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM _t_canister();
  PERFORM _t_ext('2026-08-01 00:00-03', _t0());
END $$;

-- Doses que existem ANTES da corretiva (provam a semente da dose máxima, cenário DT): numa máquina M09 que só o DT
-- cadastra como origem (nos outros cenários não entram em nada). PSEMA 200 ml às 10h05 e PSEMB 100 ml às 10h10 de T0−2d.
INSERT INTO tint_consumo_preparacao (account, store_code, preparacao_id, data_dosagem, situacao, versao_fonte_em, run_criado_em, sync_run_id)
VALUES ('oben', 'M09', 'PSEMA', _t0() - interval '2 days' + interval '10 hours 5 minutes', 'valida',
        _t0() - interval '2 days' + interval '10 hours 5 minutes', _t0() - interval '2 days' + interval '10 hours 5 minutes', gen_random_uuid()),
       ('oben', 'M09', 'PSEMB', _t0() - interval '2 days' + interval '10 hours 10 minutes', 'valida',
        _t0() - interval '2 days' + interval '10 hours 10 minutes', _t0() - interval '2 days' + interval '10 hours 10 minutes', gen_random_uuid());
INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml, data_dosagem, sync_run_id, run_criado_em)
VALUES ('oben', 'M09', 'PSEMA', 1, 'x', _t_wp('WP01'), 200, _t0() - interval '2 days' + interval '10 hours 5 minutes', gen_random_uuid(),
        _t0() - interval '2 days' + interval '10 hours 5 minutes'),
       ('oben', 'M09', 'PSEMB', 1, 'x', _t_wp('WP01'), 100, _t0() - interval '2 days' + interval '10 hours 10 minutes', gen_random_uuid(),
        _t0() - interval '2 days' + interval '10 hours 10 minutes');
SQL

# ═════════════════════════════ CENÁRIOS ═════════════════════════════
# R1 — recarga do §11: 2 QT lacradas, canister vazio; recarga de 1 QT; dose de 200 ml; reenvio da recarga.
cen_R1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000001', _t0() - interval '2 days', 'WP01', 2, 0, 0, 0);
CREATE TEMP TABLE r AS SELECT _t_recarga('22222222-0000-0000-0000-000000000001', _t0() - interval '1 day', 'WP01', 'lata_qt', 1, 810) AS v1;
SELECT _t_dose('WP01', _t0() - interval '12 hours', 200);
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

# R2 — reenvio CONCORRENTE da recarga: a 1ª sessão segura a transação; a 2ª fica BLOQUEADA (observado em pg_locks)
#      e devolve o mesmo retorno depois do commit.
cen_R2() {
  local db=$1 pid obs a b
  PA -d "$db" -q -c "SELECT _t_base(); SELECT _t_contar('11111111-0000-0000-0000-000000000002', _t0() - interval '2 days', 'WP01', 2, 0, 0, 0);" >/dev/null
  local Q="SELECT _t_recarga('22222222-0000-0000-0000-000000000002', _t0() - interval '1 day', 'WP01', 'lata_qt', 1, 810)"
  PA -d "$db" -tA -c "BEGIN" -c "$Q" -c "SELECT pg_sleep(3)" -c "COMMIT" > "$TMP/$db.a" 2>&1 &
  pid=$!
  esperar_sql "$db" "SELECT count(*) FROM pg_stat_activity WHERE query = 'SELECT pg_sleep(3)' AND state = 'active'" >/dev/null
  PA -d "$db" -tA -c "$Q" > "$TMP/$db.b" 2>&1 &
  local pidb=$!
  obs="$(esperar_sql "$db" "SELECT count(*) FROM pg_locks WHERE NOT granted")"
  wait "$pid"; wait "$pidb"
  a="$(grep -m1 recarga_id "$TMP/$db.a" || true)"
  b="$(grep -m1 recarga_id "$TMP/$db.b" || true)"
  PA -d "$db" -q -v a="$a" -v b="$b" -v obs="$obs" <<'SQL'
SELECT _t_assert('R2.segunda_bloqueada', :'obs' = '1', 'observado=' || :'obs');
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

# G3 — origens (P1 do Codex): a M02 vale em [ativa_desde, desativada_em) — a dose no instante da ativação conta, a do
#      instante da desativação não; uma origem FUTURA não derruba a leitura do depósito (tstzrange invertido).
cen_G3() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
INSERT INTO tint_estoque_origem (empresa, account, store_code, ativa_desde, desativada_em, destino_canister)
VALUES ('OBEN', 'oben', 'M02', _t0() - interval '2 days', _t0() - interval '1 day', 'transferido');
SELECT _t_ext(_t0() - interval '3 days', _t0(), true, 'M02');
SELECT _t_contar('11111111-0000-0000-0000-000000000030', _t0() - interval '5 days', 'WP01', 0, 0, 0, 100);
SELECT _t_dose('WP01', _t0() - interval '2 days', 100, 'M02');
SELECT _t_dose('WP01', _t0() - interval '1 day', 50, 'M02');
SELECT _t_eq('G3.dose_na_ativacao_conta', _t_en('WP01', _t0(), 'dosado_ml'), 100);
SELECT _t_eq('G3.total_900', _t_en('WP01', _t0(), 'total_ml'), 900);
INSERT INTO tint_estoque_origem (empresa, account, store_code, ativa_desde)
VALUES ('OBEN', 'oben', 'M03', _t0() + interval '3 days');
SELECT _t_eq('G3.origem_futura_nao_quebra', _t_en('WP01', _t0(), 'total_ml'), 900);
SELECT _t_eqt('G3.estado_ok', _t_e('WP01', _t0(), 'estado'), 'ok');
SQL
}

# L1 — contraexemplo 1: NF avulsa (sem pedido) efetivada depois da contagem entra uma vez.
cen_L1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000006', _t0() - interval '10 days', 'WP08', 0, 0, 0, 0);
SELECT _t_nf(8001, 2.43, 'efetivado', _t0() - interval '3 days', _t0() - interval '2 days');
SELECT _t_eq('L1.entradas_2430', _t_en('WP08', _t0(), 'entradas_ml'), 2430);
SELECT _t_eq('L1.a_caminho_0', _t_en('WP08', _t0(), 'a_caminho_ml'), 0);
SELECT _t_posicao('L1.posicao_2430', 'WP08', _t0(), 2430);
SELECT _t_livro_fecha('L1.livro_fecha', _t0());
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
SELECT _t_posicao('L2.posicao_3240', 'WP08', _t0(), 3240);
SELECT _t_livro_fecha('L2.livro_fecha', _t0());
SQL
}

# L3 — contraexemplo 3: NF pendente vista na contagem, com pedido do mesmo WP enviado antes (sem vínculo, ela abate
#      esse pedido). A NF seguinte chega depois da contagem e é emitida depois dela: lata NOVA → entra uma vez.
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
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '2 days', _t0() - interval '1 day');
SELECT _t_eq('L3.nf_seguinte_entra', _t_en('WP08', _t0(), 'entradas_ml'), 810);
SELECT _t_eq('L3.nf_seguinte_a_caminho_0', _t_en('WP08', _t0(), 'a_caminho_ml'), 0);
SELECT _t_posicao('L3.posicao_1620', 'WP08', _t0(), 1620);
SELECT _t_livro_fecha('L3.livro_fecha', _t0());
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
SELECT _t_posicao('L4.posicao_wp01_3240', 'WP01', _t0(), 3240);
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
SELECT _t_livro_fecha('L4.livro_fecha', _t0());
SQL
}

# L5 — P0-1 do Codex: NF avulsa ANTERIOR ao pedido não o consome. A lata do pedido chega sem NF e é confirmada; a NF
#      dele chega depois e é a nota dessa lata. Físico à mão: 2 QT = 1.620 ml, nada a caminho.
cen_L5() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000050', _t0() - interval '12 days', 'WP08', 0, 0, 0, 0);
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '10 days', _t0() - interval '10 days');
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '9 days');
SELECT _t_eq('L5.pedido_segue_a_caminho', _t_en('WP08', _t0() - interval '8 days 1 hour', 'a_caminho_ml'), 810);
SELECT _t_eqt('L5.chegou_aceito',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-000000000051', _t0() - interval '8 days', 'WP08', 2, 0, 0, 0, 1, 0)$q$), 'OK');
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '7 days', _t0() - interval '7 days');
SELECT _t_eq('L5.contado_1620', _t_en('WP08', _t0(), 'contado_ml'), 1620);
SELECT _t_eq('L5.total_1620', _t_en('WP08', _t0(), 'total_ml'), 1620);
SELECT _t_eq('L5.a_caminho_0', _t_en('WP08', _t0(), 'a_caminho_ml'), 0);
SELECT _t_posicao('L5.posicao_1620', 'WP08', _t0(), 1620);
SELECT _t_eqt('L5.estado_ok', _t_e('WP08', _t0(), 'estado'), 'ok');
SELECT _t_livro_fecha('L5.livro_fecha', _t0());
SQL
}

# L6 — P0-2 do Codex: pedido VENCIDO (32 d sem NF) cuja lata chegou é confirmável; a resposta é obrigatória mesmo sem
#      a caminho. A NF chega depois e é absorvida. Físico à mão: 1 GL = 3.240 ml, nada a caminho nem vencido.
cen_L6() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000060', _t0() - interval '36 days', 'WP01', 0, 0, 0, 0);
SELECT _t_pedido('1002', 1, 'disparado', _t0() - interval '35 days');
SELECT _t_eq('L6.antes_a_caminho_0', _t_en('WP01', _t0() - interval '4 days', 'a_caminho_ml'), 0);
SELECT _t_eq('L6.antes_vencido_3240', _t_en('WP01', _t0() - interval '4 days', 'vencido_ml'), 3240);
SELECT _t_eqt('L6.sem_resposta_TC003',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-000000000061', _t0() - interval '3 days', 'WP01', 0, 1, 0, 0)$q$), 'TC003');
SELECT _t_eqt('L6.vencido_confirmavel',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-000000000062', _t0() - interval '3 days', 'WP01', 0, 1, 0, 0, 0, 1)$q$), 'OK');
SELECT _t_nf(1002, 3.24, 'efetivado', _t0() - interval '2 days', _t0() - interval '2 days');
SELECT _t_eq('L6.total_3240', _t_en('WP01', _t0(), 'total_ml'), 3240);
SELECT _t_eq('L6.vencido_0', _t_en('WP01', _t0(), 'vencido_ml'), 0);
SELECT _t_posicao('L6.posicao_3240', 'WP01', _t0(), 3240);
SELECT _t_livro_fecha('L6.livro_fecha', _t0());
SQL
}

# L7 — a ambiguidade que sobra sem vínculo: a NF A (alheia) chega com o pedido P aberto e o abate; a lata de P chega
#      sem NF e entra na contagem sem que a tela possa perguntar (nada a caminho). A NF de P, EMITIDA antes da contagem
#      e registrada depois, é absorvida (a NF-e sai antes do transporte). A NF C, emitida depois, é lata nova.
#      Físico à mão: 2 QT na contagem + 1 QT de C = 2.430 ml.
cen_L7() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000070', _t0() - interval '14 days', 'WP69', 0, 0, 0, 0);
SELECT _t_pedido('6901', 1, 'disparado', _t0() - interval '12 days');
SELECT _t_nf(6901, 0.81, 'efetivado', _t0() - interval '11 days', _t0() - interval '11 days');
SELECT _t_contar('11111111-0000-0000-0000-000000000071', _t0() - interval '8 days', 'WP69', 2, 0, 0, 0);
SELECT _t_nf(6901, 0.81, 'efetivado', _t0() - interval '5 days', _t0() - interval '5 days', 'L', 'OB', _t0() - interval '9 days');
SELECT _t_nf(6901, 0.81, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', _t0() - interval '4 days');
SELECT _t_eq('L7.total_2430', _t_en('WP69', _t0(), 'total_ml'), 2430);
SELECT _t_posicao('L7.posicao_2430', 'WP69', _t0(), 2430);
SELECT _t_assert('L7.alerta_absorvida', _t_e('WP69', _t0(), 'motivos') LIKE '%nf_absorvida_pela_contagem%', _t_e('WP69', _t0(), 'motivos'));
SELECT _t_eqt('L7.estado_ok', _t_e('WP69', _t0(), 'estado'), 'ok');
SELECT _t_livro_fecha('L7.livro_fecha', _t0());
SQL
}

# H1 — o horizonte ATRAVESSA o pedido (P1 do Codex): pedido de 04/10 confirmado em 30/10, recontado em T0−1h; lido em
#      T0+14d o horizonte (05/10) já excluiu o pedido e manteve a confirmação. A NF do pedido entra em T0+12d e o
#      órfão a absorve: a identidade PÚBLICA (órfão criado) fecha por fora. Físico à mão: 1 QT = 810 ml.
cen_H1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_ext(_t0(), _t0() + interval '14 days');
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '47 days');
SELECT _t_contar('11111111-0000-0000-0000-000000000080', _t0() - interval '21 days', 'WP08', 1, 0, 0, 0, 1, 0);
SELECT _t_contar('11111111-0000-0000-0000-000000000081', _t0() - interval '1 hour', 'WP08', 1, 0, 0, 0);
-- A NF do pedido (emitida antes da confirmação) entra em T0+12d e o órfão a absorve (P1 do Codex retroativo).
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() + interval '12 days', _t0() + interval '12 days', 'L', 'OB', _t0() - interval '22 days');
SELECT _t_eq('H1.em_t0_pedido_no_horizonte', _t_l('WP08', _t0(), 'pedido_ml'), 810);
SELECT _t_eq('H1.atravessou_pedido_fora', _t_l('WP08', _t0() + interval '14 days', 'pedido_ml'), 0);
SELECT _t_eq('H1.atravessou_orfao_810', _t_l('WP08', _t0() + interval '14 days', 'orfao_ml'), 810);
-- A NF foi absorvida pelo ÓRFÃO, não virou avulsa nem ambígua (3º Codex: a posição e a identidade fechavam igual).
SELECT _t_eq('H1.avulsa_0', _t_l('WP08', _t0() + interval '14 days', 'avulsa_ml'), 0);
SELECT _t_eq('H1.ambiguo_0', _t_l('WP08', _t0() + interval '14 days', 'ambiguo_ml'), 0);
SELECT _t_posicao('H1.posicao_810', 'WP08', _t0() + interval '14 days', 810);
SELECT _t_eqt('H1.estado_ok', _t_e('WP08', _t0() + interval '14 days', 'estado'), 'ok');
SELECT _t_livro_fecha('H1.livro_fecha', _t0() + interval '14 days');
SQL
}

# O1 — PO do Omie fora do app (P0-3 e P1 do Codex): GL manual digitado em LITROS (contribuição 3,24 = 3.240 ml, não
#      3,24 × 3.240); a CONTRIBUIÇÃO do ÚLTIMO retrato completo (não a quantidade, nem o máximo histórico); retrato
#      incompleto ignorado (leitura entre ele e o sucessor); empate no concluido_em desfeito pelo run_id; id_item NULL; PO
#      de pedido do app fora. O retrato completo de T0−8d (sem o PO) data o envio.
cen_O1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000090', _t0() - interval '10 days', 'WP08', 0, 0, 0, 0);
INSERT INTO pedido_compra_sugerido (empresa, status, data_ciclo, omie_pedido_compra_id)
VALUES ('OBEN', 'cancelado', '2026-11-10', '901');
SELECT _t_run('00000000-0000-0000-0000-00000000aa00', _t0() - interval '8 days', true);   -- completo, sem o PO
SELECT _t_run('00000000-0000-0000-0000-00000000aa01', _t0() - interval '6 days', true);
SELECT _t_po('00000000-0000-0000-0000-00000000aa01', 900, 1, NULL, 8002, 6.48, 6.48);
SELECT _t_run('00000000-0000-0000-0000-00000000aa02', _t0() - interval '3 days', true);
SELECT _t_po('00000000-0000-0000-0000-00000000aa02', 900, 1, NULL, 8002, 3.24, 3.24);
SELECT _t_po('00000000-0000-0000-0000-00000000aa02', 901, 1, 55, 8002, 1, 3.24);
SELECT _t_run('00000000-0000-0000-0000-00000000aa03', _t0() - interval '2 days', false);
SELECT _t_po('00000000-0000-0000-0000-00000000aa03', 900, 1, NULL, 8002, 9.72, 9.72);
SELECT _t_run('aaaaaaaa-0000-0000-0000-000000000004', _t0() - interval '1 day', true);
SELECT _t_po('aaaaaaaa-0000-0000-0000-000000000004', 900, 1, NULL, 8002, 1.62, 1.62);
SELECT _t_run('bbbbbbbb-0000-0000-0000-000000000004', _t0() - interval '1 day', true);
SELECT _t_po('bbbbbbbb-0000-0000-0000-000000000004', 900, 1, NULL, 8002, 4.86, 2.43);   -- quantidade ≠ contribuição
SELECT _t_eq('O1.retrato_1_6480', _t_en('WP08', _t0() - interval '4 days', 'a_caminho_ml'), 6480);
SELECT _t_eq('O1.ultimo_completo_em_litros_3240', _t_en('WP08', _t0() - interval '60 hours', 'a_caminho_ml'), 3240);
SELECT _t_eq('O1.entre_incompleto_e_sucessor_3240', _t_en('WP08', _t0() - interval '36 hours', 'a_caminho_ml'), 3240);
SELECT _t_eq('O1.desempate_run_id_2430', _t_en('WP08', _t0(), 'a_caminho_ml'), 2430);
SELECT _t_posicao('O1.posicao_2430', 'WP08', _t0(), 2430);
SQL
}

# D1 — recebimento divergente (P0-4 do Codex): a quantidade faturada não vira físico quando o app sabe que chegou outra.
cen_D1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-0000000000d1', _t0() - interval '5 days', 'WP01', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-0000000000d2', _t0() - interval '5 days', 'WP08', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-0000000000d3', _t0() - interval '5 days', 'WP69', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-0000000000d4', _t0() - interval '5 days', 'WP02', 0, 0, 0, 0);
-- WP01: 1 GL faturado, conferido 3 (nem 3,24 L nem 1 lata) → litros desconhecidos.
SELECT _t_nf(1002, 3.24, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'conferido', 3);
-- WP08: 3 QT faturados, conferido 3 latas (= 2,43 L) → entra.
SELECT _t_nf(8001, 2.43, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'conferido', 3);
-- WP69: divergência registrada → litros desconhecidos.
SELECT _t_nf(6901, 0.81, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'pendente', 0, 'faltou 1 lata');
-- WP02: sem conferência local (o caso medido em prod) → vale a faturada.
SELECT _t_nf(201, 1.62, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days');
SELECT _t_eqt('D1.conferido_diverge_desconhecido', _t_e('WP01', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('D1.motivo_diverge', _t_e('WP01', _t0(), 'motivos') LIKE '%nf_recebida_diverge%', _t_e('WP01', _t0(), 'motivos'));
SELECT _t_eqt('D1.conferido_em_latas_ok', _t_e('WP08', _t0(), 'estado'), 'ok');
SELECT _t_eq('D1.conferido_em_latas_entra', _t_en('WP08', _t0(), 'entradas_ml'), 2430);
SELECT _t_eqt('D1.observacao_desconhecido', _t_e('WP69', _t0(), 'estado'), 'desconhecido');
SELECT _t_eq('D1.sem_conferencia_faturada', _t_en('WP02', _t0(), 'entradas_ml'), 1620);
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
-- (c, T0]: cobertos 5 + 8 dias = 13 doses de 100; projetado 2 dias × 100; canister 2.000 − 1.300 − 200.
SELECT _t_eq('P1.dosado_1300', _t_en('WP01', _t0(), 'dosado_ml'), 1300);
SELECT _t_eq('P1.projetado_200', _t_en('WP01', _t0(), 'projetado_ml'), 200);
SELECT _t_eq('P1.canister_500', _t_en('WP01', _t0(), 'canister_ml'), 500);
SELECT _t_eq('P1.total_500', _t_en('WP01', _t0(), 'total_ml'), 500);
SELECT _t_eq('P1.util_350', _t_en('WP01', _t0(), 'total_util_ml'), 350);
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

# P3 — visibilidade temporal (P1 e furo P2 do Codex): o lote atrasado com completa_em DEPOIS da 1ª leitura não aparece
#      nela (projeção) e aparece na seguinte; uma preparação REPROMOVIDA depois (run_criado_em = T0) não some da
#      leitura histórica. Leitura A em T0−2d: dosado 10 × 100, projetado 3 d × 100. Leitura B em T0: 12 × 100 e 3 d.
cen_P3() { PA -d "$1" -q <<'SQL'
SELECT _t_canister();
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '10 days');
SELECT _t_ext(_t0() - interval '8 days', _t0() - interval '3 days');
SELECT _t_ext(_t0() - interval '10 days', _t0() - interval '8 days', true, 'M01', _t0() - interval '1 day');
SELECT _t_dose('WP01', d + interval '12 hours', 100)
  FROM generate_series(timestamptz '2026-08-01 00:00-03', _t0() - interval '1 day', interval '1 day') d
 WHERE d <> _t0() - interval '12 days';
SELECT _t_dose('WP01', _t0() - interval '12 days' + interval '12 hours', 100, 'M01', _t0());
SELECT _t_contar('11111111-0000-0000-0000-000000000014', _t0() - interval '15 days', 'WP01', 0, 0, 0, 200);
SELECT _t_eq('P3.A_dosado_1000', _t_en('WP01', _t0() - interval '2 days', 'dosado_ml'), 1000);
SELECT _t_eq('P3.A_projetado_300', _t_en('WP01', _t0() - interval '2 days', 'projetado_ml'), 300);
SELECT _t_eq('P3.B_dosado_1200', _t_en('WP01', _t0(), 'dosado_ml'), 1200);
SELECT _t_eq('P3.B_projetado_300', _t_en('WP01', _t0(), 'projetado_ml'), 300);
SQL
}

# C1 — leitura fora da tabela, tabela ausente, canister faltando, NF em outra unidade, negativo, sem contagem e as
#      validações do payload (P2 do Codex): sobra fora de 0..3, timestamp sem fuso, NaN/Infinity, altura não finita.
cen_C1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_eqt('C1.fora_da_tabela_TC001', _t_sqlstate($q$SELECT * FROM tint_canister_ml('oben', 'M01', _t_wp('WP01'), 250, _t0())$q$), 'TC001');
SELECT _t_eqt('C1.contagem_fora_TC001',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-0000000000b1', _t0() - interval '1 day', 'WP01', 1, 0, 0, 201)$q$), 'TC001');
SELECT _t_eqt('C1.tabela_ausente_TC002', _t_sqlstate($q$SELECT * FROM tint_canister_ml('oben', 'M99', _t_wp('WP01'), 50, _t0())$q$), 'TC002');
SELECT _t_eqt('C1.sem_canister_TC003',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-0000000000b2', _t0() - interval '1 day', 'WP01', 1, 0, 0, NULL)$q$), 'TC003');
SELECT _t_eqt('C1.sobra_4_TC003',
  _t_sqlstate($q$SELECT _t_contar('11111111-0000-0000-0000-0000000000b3', _t0() - interval '1 day', 'WP01', 1, 0, 4, 0)$q$), 'TC003');
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
SELECT _t_eqt('C1.contagem_sem_fuso_TC003', _t_sqlstate($q$SELECT tint_contagem_registrar(jsonb_build_object(
  'client_uuid', '11111111-0000-0000-0000-0000000000b4', 'empresa', 'OBEN', 'contado_em', '2026-11-18T09:00:00',
  'itens', jsonb_build_array(jsonb_build_object('tint_corante_id', _t_wp('WP01'), 'latas_qt', 1, 'latas_gl', 0,
    'sobra_quartos', 0, 'canisters', jsonb_build_array(jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', 0))))))$q$), 'TC003');
SELECT _t_eqt('C1.altura_infinita_TC003', _t_sqlstate($q$SELECT tint_contagem_registrar(jsonb_build_object(
  'client_uuid', '11111111-0000-0000-0000-0000000000b5', 'empresa', 'OBEN', 'contado_em', '2026-11-18T09:00:00-03:00',
  'itens', jsonb_build_array(jsonb_build_object('tint_corante_id', _t_wp('WP01'), 'latas_qt', 1, 'latas_gl', 0,
    'sobra_quartos', 0, 'canisters', jsonb_build_array(jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', 'Infinity'))))))$q$), 'TC003');
SELECT _t_eqt('C1.recarga_nan_TC003', _t_sqlstate($q$SELECT tint_recarga_registrar(jsonb_build_object(
  'client_uuid', '22222222-0000-0000-0000-0000000000b6', 'empresa', 'OBEN', 'tint_corante_id', _t_wp('WP01'),
  'account', 'oben', 'store_code', 'M01', 'origem', 'sobra', 'latas', 0, 'ml_despejado', 'NaN',
  'registrada_em', '2026-11-18T09:00:00-03:00'))$q$), 'TC003');
SELECT _t_eqt('C1.recarga_infinity_TC003', _t_sqlstate($q$SELECT tint_recarga_registrar(jsonb_build_object(
  'client_uuid', '22222222-0000-0000-0000-0000000000b7', 'empresa', 'OBEN', 'tint_corante_id', _t_wp('WP01'),
  'account', 'oben', 'store_code', 'M01', 'origem', 'sobra', 'latas', 0, 'ml_despejado', 'Infinity',
  'registrada_em', '2026-11-18T09:00:00-03:00'))$q$), 'TC003');
SELECT _t_eqt('C1.recarga_sem_fuso_TC003', _t_sqlstate($q$SELECT tint_recarga_registrar(jsonb_build_object(
  'client_uuid', '22222222-0000-0000-0000-0000000000b8', 'empresa', 'OBEN', 'tint_corante_id', _t_wp('WP01'),
  'account', 'oben', 'store_code', 'M01', 'origem', 'sobra', 'latas', 0, 'ml_despejado', 10,
  'registrada_em', '2026-11-18T09:00:00'))$q$), 'TC003');
-- Só a data (P2 do Codex retroativo: '-18' parecia offset e o cast usava a meia-noite da sessão).
SELECT _t_eqt('C1.contagem_so_data_TC003', _t_sqlstate($q$SELECT tint_contagem_registrar(jsonb_build_object(
  'client_uuid', '11111111-0000-0000-0000-0000000000b9', 'empresa', 'OBEN', 'contado_em', '2026-11-18',
  'itens', jsonb_build_array(jsonb_build_object('tint_corante_id', _t_wp('WP01'), 'latas_qt', 1, 'latas_gl', 0,
    'sobra_quartos', 0, 'canisters', jsonb_build_array(jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', 0))))))$q$), 'TC003');
SELECT _t_eqt('C1.recarga_so_data_TC003', _t_sqlstate($q$SELECT tint_recarga_registrar(jsonb_build_object(
  'client_uuid', '22222222-0000-0000-0000-0000000000b9', 'empresa', 'OBEN', 'tint_corante_id', _t_wp('WP01'),
  'account', 'oben', 'store_code', 'M01', 'origem', 'sobra', 'latas', 0, 'ml_despejado', 10,
  'registrada_em', '2026-11-18'))$q$), 'TC003');
SELECT _t_eq('C1.recusa_nao_grava', (SELECT count(*) FROM tint_contagem) + (SELECT count(*) FROM tint_recarga), 0);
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

# A1 — gates e ACL, com pedido, NF e dose no livro (P1 e furo P1 do Codex): o funcionário do balcão NÃO lê
#      pedido_compra_item (RLS master-only), mas a leitura DEFINER dá a ele o MESMO número que ao service_role,
#      inclusive o a caminho. Cliente e anon recusados; ninguém escreve direto; funções internas só do dono.
cen_A1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000016', _t0() - interval '2 days', 'WP01', 2, 0, 0, 50);
SELECT _t_dose('WP01', _t0() - interval '1 day', 120);
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '3 days');
SELECT _t_nf(6901, 0.81, 'pendente', _t0() - interval '1 day', NULL);
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', false);
SELECT _t_eqt('A1.cliente_contagem_42501',
  _t_sqlstate($q$SELECT tint_contagem_registrar(jsonb_build_object('client_uuid', gen_random_uuid(), 'empresa', 'OBEN', 'contado_em', _t0(), 'itens', '[]'::jsonb))$q$), '42501');
SELECT _t_eqt('A1.cliente_recarga_42501',
  _t_sqlstate($q$SELECT tint_recarga_registrar(jsonb_build_object('client_uuid', gen_random_uuid()))$q$), '42501');
SELECT _t_eqt('A1.cliente_estimado_42501', _t_sqlstate($q$SELECT * FROM tint_estoque_wp_estimado_em('OBEN', _t0())$q$), '42501');
SELECT _t_eqt('A1.cliente_livro_42501', _t_sqlstate($q$SELECT * FROM tint_entrada_wp_em('OBEN', _t0())$q$), '42501');
SELECT _t_assert('A1.acl_funcoes',
  NOT has_function_privilege('anon', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.tint_recarga_registrar(jsonb)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.tint_estoque_wp_estimado_em(text,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.tint_entrada_wp_em(text,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('public', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'public.tint_recarga_registrar(jsonb)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.tint_estoque_wp_estimado_em_interno(text,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('authenticated', 'public.tint_entrada_wp_livro(text,uuid,timestamptz,timestamptz,timestamptz)', 'EXECUTE')
  AND NOT has_function_privilege('service_role', 'public.tint_entrada_wp_em_interno(text,timestamptz)', 'EXECUTE')
  AND has_function_privilege('service_role', 'public.tint_estoque_wp_estimado_em(text,timestamptz)', 'EXECUTE'), '');
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
SET ROLE authenticated;
SELECT _t_eqt('A1.insert_direto_42501',
  _t_sqlstate($q$INSERT INTO tint_recarga (client_uuid, empresa, tint_corante_id, account, store_code, origem, latas, ml_despejado, registrada_em, registrada_por, payload_md5, resultado) VALUES (gen_random_uuid(), 'OBEN', _t_wp('WP01'), 'oben', 'M01', 'sobra', 0, 1, now(), gen_random_uuid(), 'x', '{}')$q$), '42501');
SELECT _t_eqt('A1.interno_42501', _t_sqlstate($q$SELECT * FROM tint_estoque_wp_estimado_em_interno('OBEN', _t0())$q$), '42501');
SELECT _t_eq('A1.staff_ve_contagem', (SELECT count(*) FROM tint_contagem), 1);
SELECT _t_eq('A1.rls_esconde_compra_do_funcionario', (SELECT count(*) FROM pedido_compra_item), 0);
CREATE TEMP TABLE e_auth AS SELECT * FROM tint_estoque_wp_estimado_em('OBEN', _t0());
CREATE TEMP TABLE l_auth AS SELECT * FROM tint_entrada_wp_em('OBEN', _t0());
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', false);
SET ROLE authenticated;
SELECT _t_eq('A1.cliente_nao_ve_contagem', (SELECT count(*) FROM tint_contagem), 0);
RESET ROLE;
SELECT set_config('request.jwt.claim.sub', '', false);
SELECT set_config('request.jwt.claim.role', 'service_role', false);
SET ROLE service_role;
CREATE TEMP TABLE e_srv AS SELECT * FROM tint_estoque_wp_estimado_em('OBEN', _t0());
CREATE TEMP TABLE l_srv AS SELECT * FROM tint_entrada_wp_em('OBEN', _t0());
RESET ROLE;
SELECT set_config('request.jwt.claim.role', '', false);
SELECT _t_assert('A1.paridade_funcionario_service_role',
  (SELECT count(*) FROM (SELECT wp_codigo, estado, total_ml, total_util_ml, a_caminho_ml, vencido_ml FROM e_auth
                         EXCEPT ALL SELECT wp_codigo, estado, total_ml, total_util_ml, a_caminho_ml, vencido_ml FROM e_srv) x) = 0
  AND (SELECT count(*) FROM (SELECT wp_codigo, estado, total_ml, total_util_ml, a_caminho_ml, vencido_ml FROM e_srv
                             EXCEPT ALL SELECT wp_codigo, estado, total_ml, total_util_ml, a_caminho_ml, vencido_ml FROM e_auth) x) = 0,
  (SELECT string_agg(wp_codigo || '=' || COALESCE(total_ml::text, 'NULL') || '/' || a_caminho_ml, ' ') FROM e_auth));
SELECT _t_eq('A1.funcionario_ve_pedido_a_caminho', (SELECT a_caminho_ml FROM e_auth WHERE wp_codigo = 'WP08'), 810);
SELECT _t_eq('A1.funcionario_ve_nf_a_caminho', (SELECT a_caminho_ml FROM e_auth WHERE wp_codigo = 'WP69'), 810);
SELECT _t_eq('A1.funcionario_ve_dose', (SELECT total_ml FROM e_auth WHERE wp_codigo = 'WP01'), 2000);
SELECT _t_eq('A1.funcionario_ve_util_1850', (SELECT total_util_ml FROM e_auth WHERE wp_codigo = 'WP01'), 1850);
SELECT _t_assert('A1.paridade_livro_funcionario_service_role',
  (SELECT count(*) FROM (SELECT wp_codigo, pedido_ml, aberto_ml, pendente_nf_ml, a_caminho_ml, incorporado_ml FROM l_auth
                         EXCEPT ALL SELECT wp_codigo, pedido_ml, aberto_ml, pendente_nf_ml, a_caminho_ml, incorporado_ml FROM l_srv) x) = 0
  AND (SELECT count(*) FROM (SELECT wp_codigo, pedido_ml, aberto_ml, pendente_nf_ml, a_caminho_ml, incorporado_ml FROM l_srv
                             EXCEPT ALL SELECT wp_codigo, pedido_ml, aberto_ml, pendente_nf_ml, a_caminho_ml, incorporado_ml FROM l_auth) x) = 0,
  (SELECT string_agg(wp_codigo || '=' || pedido_ml || '/' || a_caminho_ml, ' ') FROM l_auth));
SELECT _t_eq('A1.funcionario_ve_pedido_no_livro', (SELECT pedido_ml FROM l_auth WHERE wp_codigo = 'WP08'), 810);
SQL
}

# K1 — contagens concorrentes e offline (P1 do Codex). (a) A segura a transação com 1 QT chegado; B, outra contagem da
#      mesma lata, fica BLOQUEADA na trava (observado em pg_locks) e, depois do commit de A, é recusada (TC003).
#      (b) Offline em ordem INVERSA: a contagem das 11h sincroniza antes da das 10h; a das 10h é aceita, mas não
#      confirma a mesma lata de novo. A NF da lata é absorvida; a lata nova seguinte entra. Físico à mão: 2 QT.
cen_K1() {
  local db=$1 pa pb obs b
  PA -d "$db" -q -c "SELECT _t_base(); SELECT _t_pedido('1001', 1, 'disparado', _t0() - interval '6 days');" >/dev/null
  local QA="SELECT _t_contar('33333333-0000-0000-0000-00000000000a', _t0() - interval '4 days', 'WP01', 1, 0, 0, 0, 1, 0)"
  local QB="SELECT _t_sqlstate(\$q\$SELECT _t_contar('33333333-0000-0000-0000-00000000000b', _t0() - interval '3 days', 'WP01', 1, 0, 0, 0, 1, 0)\$q\$)"
  PA -d "$db" -tA -c "BEGIN" -c "$QA" -c "SELECT pg_sleep(3)" -c "COMMIT" > "$TMP/$db.a" 2>&1 &
  pa=$!
  esperar_sql "$db" "SELECT count(*) FROM pg_stat_activity WHERE query = 'SELECT pg_sleep(3)' AND state = 'active'" >/dev/null
  PA -d "$db" -tA -c "$QB" > "$TMP/$db.b" 2>&1 &
  pb=$!
  obs="$(esperar_sql "$db" "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted")"
  wait "$pa"; wait "$pb"
  b="$(grep -m1 -E '^(OK|TC00[0-9]|42501)$' "$TMP/$db.b" || true)"
  PA -d "$db" -q -v obs="$obs" -v b="$b" <<'SQL'
SELECT _t_assert('K1.segunda_bloqueada_na_trava', :'obs' = '1', 'observado=' || :'obs');
SELECT _t_eqt('K1.segunda_recusada_TC003', :'b', 'TC003');
SELECT _t_eq('K1.uma_confirmacao', (SELECT sum(ti.chegou_pedido_ml) FROM tint_contagem_item ti WHERE ti.tint_corante_id = _t_wp('WP01')), 810);
-- (b) offline fora de ordem, WP08.
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '6 days');
SELECT _t_contar('33333333-0000-0000-0000-0000000000c2', _t0() - interval '3 days' + interval '11 hours', 'WP08', 1, 0, 0, 0, 1, 0);
SELECT _t_eqt('K1.offline_anterior_aceita',
  _t_sqlstate($q$SELECT _t_contar('33333333-0000-0000-0000-0000000000c1', _t0() - interval '3 days' + interval '10 hours', 'WP08', 1, 0, 0, 0, 1, 0)$q$), 'OK');
SELECT _t_eq('K1.offline_uma_confirmacao', (SELECT sum(ti.chegou_pedido_ml) FROM tint_contagem_item ti WHERE ti.tint_corante_id = _t_wp('WP08')), 810);
-- Leitura às 10h30, entre as duas (P1 do Codex retroativo): a contagem das 10h tem a lata; a das 11h já a confirmou.
-- (Extração completa até as 10h, para a leitura histórica ter cobertura e taxa.)
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '3 days' + interval '10 hours');
SELECT _t_posicao('K1.offline_leitura_entre_810', 'WP08', _t0() - interval '3 days' + interval '10 hours 30 minutes', 810);
-- A lata está na prateleira, não a caminho (3º Codex: 0 útil + 810 a caminho somava os mesmos 810).
SELECT _t_eq('K1.offline_leitura_entre_util_810', _t_en('WP08', _t0() - interval '3 days' + interval '10 hours 30 minutes', 'total_util_ml'), 810);
SELECT _t_eq('K1.offline_leitura_entre_a_caminho_0', _t_en('WP08', _t0() - interval '3 days' + interval '10 hours 30 minutes', 'a_caminho_ml'), 0);
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '2 days', _t0() - interval '2 days');
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '1 day', _t0() - interval '1 day');
SELECT _t_posicao('K1.offline_posicao_1620', 'WP08', _t0(), 1620);
SELECT _t_eqt('K1.offline_estado_ok', _t_e('WP08', _t0(), 'estado'), 'ok');
SQL
}

# ═════════ Contraexemplos do Codex retroativo (05/12) — posição contada à mão ═════════

# M1 — P0-1 parcial: a NF A, emitida em T0−11d, tem a lata na contagem de T0−10d, mas só entra no app em T0−8d e casa
#      com o pedido B (T0−9d). B chega com a NF própria, emitida em T0−7d. Físico à mão: 2 QT = 1.620 ml, nada a caminho.
cen_M1() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-0000000000e1', _t0() - interval '10 days', 'WP08', 1, 0, 0, 0);
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '9 days');
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '8 days', _t0() - interval '8 days', 'L', 'OB', _t0() - interval '11 days');
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '6 days', _t0() - interval '6 days', 'L', 'OB', _t0() - interval '7 days');
SELECT _t_posicao('M1.posicao_1620', 'WP08', _t0(), 1620);
SELECT _t_eq('M1.total_1620', _t_en('WP08', _t0(), 'total_ml'), 1620);
SELECT _t_eq('M1.a_caminho_0', _t_en('WP08', _t0(), 'a_caminho_ml'), 0);
SELECT _t_assert('M1.alerta_absorvida', _t_e('WP08', _t0(), 'motivos') LIKE '%nf_absorvida_pela_contagem%', _t_e('WP08', _t0(), 'motivos'));
SELECT _t_livro_fecha('M1.livro_fecha', _t0());
SQL
}

# O2 — P0 novo: o 1º retrato completo que vê o PO manual vem DEPOIS da NF do próprio PO. WP08: retrato completo sem o PO
#      em T0−5d; NF de 3,24 L pendente em T0−3d; o PO aparece (aberto) em T0−2d. Físico à mão: uma remessa de 3.240 ml a
#      caminho. WP01: o PO já está no 1º retrato completo (nenhum anterior) → fora do horizonte; a NF dele segue a caminho.
cen_O2() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-0000000000e2', _t0() - interval '10 days', 'WP08', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-0000000000f2', _t0() - interval '10 days', 'WP01', 0, 0, 0, 0);
SELECT _t_nf(1001, 0.81, 'pendente', _t0() - interval '6 days', NULL);
SELECT _t_run('00000000-0000-0000-0000-00000000ab01', _t0() - interval '5 days', true);
SELECT _t_po('00000000-0000-0000-0000-00000000ab01', 951, 1, 78, 1001, 1, 0.81);
SELECT _t_nf(8002, 3.24, 'pendente', _t0() - interval '3 days', NULL);
SELECT _t_run('00000000-0000-0000-0000-00000000ab02', _t0() - interval '2 days', true);
SELECT _t_po('00000000-0000-0000-0000-00000000ab02', 950, 1, 77, 8002, 1, 3.24);
SELECT _t_po('00000000-0000-0000-0000-00000000ab02', 951, 1, 78, 1001, 1, 0.81);
SELECT _t_eq('O2.a_caminho_3240', _t_en('WP08', _t0(), 'a_caminho_ml'), 3240);
SELECT _t_posicao('O2.posicao_3240', 'WP08', _t0(), 3240);
SELECT _t_eq('O2.sem_retrato_anterior_810', _t_en('WP01', _t0(), 'a_caminho_ml'), 810);
SELECT _t_livro_fecha('O2.livro_fecha', _t0());
SQL
}

# RC — P0 novo: cabeçalho legado de T0−35d (emitido nesse dia); o reparo insere o item em T0−1d, depois da contagem
#      que já tinha a lata. Físico à mão: 1 QT = 810 ml.
cen_RC() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-0000000000e3', _t0() - interval '2 days', 'WP69', 1, 0, 0, 0);
SELECT _t_nf(6901, 0.81, 'efetivado', _t0() - interval '35 days', _t0() - interval '1 day', 'L', 'OB', NULL, 'pendente', 0, NULL,
             _t0() - interval '1 day');
SELECT _t_posicao('RC.posicao_810', 'WP69', _t0(), 810);
SELECT _t_eq('RC.total_810', _t_en('WP69', _t0(), 'total_ml'), 810);
-- WP08: a contagem é ANTERIOR à emissão do cabeçalho legado (nada a absorver). Antes do reparo o item não existia:
-- nada a caminho (3º Codex: o filtro pelo cabeçalho expunha o item cedo, com a data dele na ordenação).
SELECT _t_contar('11111111-0000-0000-0000-0000000000f3', _t0() - interval '36 days', 'WP08', 1, 0, 0, 0);
SELECT _t_nf(8001, 0.81, 'efetivado', _t0() - interval '35 days', _t0() - interval '1 day', 'L', 'OB', NULL, 'pendente', 0, NULL,
             _t0() - interval '1 day');
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '2 days' + interval '1 hour');
SELECT _t_posicao('RC.antes_do_reparo_810', 'WP08', _t0() - interval '2 days' + interval '1 hour', 810);
SELECT _t_livro_fecha('RC.livro_fecha', _t0());
SQL
}

# D2 — P0-4: conferência começada e não concluída. WP08: 4 QT faturados, 3 escaneados ('em_conferencia'), efetivada pela
#      reconciliação. WP69: 'pendente' com 2 escaneados. Os dois: litros desconhecidos, nunca a faturada.
cen_D2() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-0000000000e4', _t0() - interval '5 days', 'WP08', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-0000000000e5', _t0() - interval '5 days', 'WP69', 0, 0, 0, 0);
SELECT _t_nf(8001, 3.24, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'em_conferencia', 3);
SELECT _t_nf(6901, 3.24, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'pendente', 2);
-- WP01: 'em_conferencia' com 0 escaneado. WP02: 'pendente'/0, mas com lote escaneado ligado ao item (confirmUnit gravou
-- o lote e o UPDATE do item falhou: 3º Codex).
SELECT _t_contar('11111111-0000-0000-0000-0000000000f4', _t0() - interval '5 days', 'WP01', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-0000000000f5', _t0() - interval '5 days', 'WP02', 0, 0, 0, 0);
SELECT _t_nf(1001, 3.24, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'em_conferencia', 0);
INSERT INTO nfe_lotes_escaneados (nfe_recebimento_item_id, numero_lote)
SELECT _t_nf(201, 3.24, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days'), 'L1';
SELECT _t_eqt('D2.em_conferencia_zero_desconhecido', _t_e('WP01', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('D2.lote_escaneado_desconhecido', _t_e('WP02', _t0(), 'estado'), 'desconhecido');
SELECT _t_eqt('D2.em_conferencia_desconhecido', _t_e('WP08', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('D2.motivo_diverge', _t_e('WP08', _t0(), 'motivos') LIKE '%nf_recebida_diverge%', _t_e('WP08', _t0(), 'motivos'));
SELECT _t_eqt('D2.escaneado_desconhecido', _t_e('WP69', _t0(), 'estado'), 'desconhecido');
SQL
}

# MV — P0 novo: máquinas ativadas DEPOIS da contagem. WP01: M02 calibrada (morto 150) recebe 1 QT → físico útil à mão
#      810 − 150 = 660. WP08: M03 sem tabela de conversão recebe 1 QT → volume morto desconhecido → `desconhecido`.
cen_MV() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-0000000000e6', _t0() - interval '5 days', 'WP01', 1, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-0000000000e7', _t0() - interval '5 days', 'WP08', 1, 0, 0, 0);
INSERT INTO tint_estoque_origem (empresa, account, store_code, ativa_desde) VALUES
  ('OBEN', 'oben', 'M02', _t0() - interval '4 days'), ('OBEN', 'oben', 'M03', _t0() - interval '4 days');
SELECT _t_canister_em('M02', 150);
SELECT _t_ext(_t0() - interval '4 days', _t0(), true, 'M02');
SELECT _t_ext(_t0() - interval '4 days', _t0(), true, 'M03');
SELECT _t_recarga_em('22222222-0000-0000-0000-0000000000e6', _t0() - interval '3 days', 'WP01', 'M02', 'lata_qt', 1, 810);
SELECT _t_recarga_em('22222222-0000-0000-0000-0000000000e7', _t0() - interval '3 days', 'WP08', 'M03', 'lata_qt', 1, 810);
SELECT _t_eq('MV.total_810', _t_en('WP01', _t0(), 'total_ml'), 810);
SELECT _t_eq('MV.indisponivel_150', _t_en('WP01', _t0(), 'indisponivel_ml'), 150);
SELECT _t_posicao('MV.posicao_660', 'WP01', _t0(), 660);
SELECT _t_eqt('MV.estado_ok', _t_e('WP01', _t0(), 'estado'), 'ok');
SELECT _t_eqt('MV.sem_calibracao_desconhecido', _t_e('WP08', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('MV.motivo_sem_calibracao', _t_e('WP08', _t0(), 'motivos') LIKE '%canister_sem_calibracao%', _t_e('WP08', _t0(), 'motivos'));
SELECT _t_assert('MV.sem_calibracao_util_null', _t_e('WP08', _t0(), 'total_util_ml') IS NULL, COALESCE(_t_e('WP08', _t0(), 'total_util_ml'), 'NULL'));
SQL
}

# DS — P0 novo: o canister contado com 1.000 ml (150 mortos) é descartado formalmente em T0−3d. Físico à mão: só a lata,
#      810 ml úteis.
cen_DS() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-0000000000e8', _t0() - interval '5 days', 'WP69', 1, 0, 0, 100);
-- WP01 (3º Codex, recarga omitida): 1 QT lacrada e canister vazio; a lata é despejada sem registrar a recarga e o
-- canister descartado em seguida. Físico real: 0. O cálculo não sabe: desconhecido até recontar.
SELECT _t_contar('11111111-0000-0000-0000-0000000000f8', _t0() - interval '5 days', 'WP01', 1, 0, 0, 0);
UPDATE tint_estoque_origem SET desativada_em = _t0() - interval '3 days', destino_canister = 'descartado'
 WHERE empresa = 'OBEN' AND store_code = 'M01';
SELECT _t_eq('DS.total_810', _t_en('WP69', _t0(), 'total_ml'), 810);
SELECT _t_eqt('DS.estado_desconhecido', _t_e('WP69', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('DS.motivo_descartado', _t_e('WP69', _t0(), 'motivos') LIKE '%canister_descartado%', _t_e('WP69', _t0(), 'motivos'));
SELECT _t_eqt('DS.recarga_omitida_desconhecido', _t_e('WP01', _t0(), 'estado'), 'desconhecido');
SQL
}

# DE — P1: a origem edita a dose de 200 para 50 ml (a promoção apaga e reinsere os itens) e rejeita outra de 100 ml já
#      dosada. Físico à mão: 1.000 − 200 − 100 = 700 ml no canister (550 úteis).
cen_DE() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-0000000000e9', _t0() - interval '5 days', 'WP01', 0, 0, 0, 100);
SELECT _t_dose('WP01', _t0() - interval '2 days', 200);
SELECT _t_dose('WP01', _t0() - interval '1 day', 100);
CREATE TEMP TABLE pp AS SELECT preparacao_id FROM tint_consumo_corante WHERE qtd_ml = 200 AND store_code = 'M01';
DELETE FROM tint_consumo_corante c USING pp WHERE c.preparacao_id = pp.preparacao_id;
INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml,
                                  data_dosagem, sync_run_id, run_criado_em)
SELECT 'oben', 'M01', pp.preparacao_id, 1, 'x', _t_wp('WP01'), 50, _t0() - interval '2 days', gen_random_uuid(), _t0() FROM pp;
CREATE TEMP TABLE pq AS SELECT preparacao_id FROM tint_consumo_corante WHERE qtd_ml = 100 AND store_code = 'M01';
DELETE FROM tint_consumo_corante c USING pq WHERE c.preparacao_id = pq.preparacao_id;
UPDATE tint_consumo_preparacao p SET situacao = 'rejeitada', motivo_rejeicao = 'editada na origem'
  FROM pq WHERE p.preparacao_id = pq.preparacao_id;
SELECT _t_eq('DE.dosado_300', _t_en('WP01', _t0(), 'dosado_ml'), 300);
SELECT _t_eq('DE.total_700', _t_en('WP01', _t0(), 'total_ml'), 700);
SELECT _t_posicao('DE.posicao_550', 'WP01', _t0(), 550);
SQL
}

# K2 — P1: a contagem das 11h sincroniza primeiro e vê a NF N pendente (cadastrada às 10h30); a das 10h sincroniza depois
#      e confirma o pedido P de N. Ficam 810 ml gravados em cada modalidade para a MESMA lata, que entra uma vez.
#      Físico à mão: 1 QT = 810 ml.
cen_K2() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_pedido('201', 1, 'disparado', _t0() - interval '3 days');
SELECT _t_nf(201, 0.81, 'pendente', _t0() - interval '2 days' + interval '10 hours 30 minutes', NULL);
SELECT _t_contar('11111111-0000-0000-0000-0000000000ea', _t0() - interval '2 days' + interval '11 hours', 'WP02', 1, 0, 0, 0, 1, 0);
SELECT _t_contar('11111111-0000-0000-0000-0000000000eb', _t0() - interval '2 days' + interval '10 hours', 'WP02', 1, 0, 0, 0, 1, 0);
SELECT _t_eq('K2.vista_na_nf_810', (SELECT sum(ml) FROM tint_contagem_entrada_vista), 810);
SELECT _t_eq('K2.pedido_confirmado_810', (SELECT sum(chegou_pedido_ml) FROM tint_contagem_item), 810);
SELECT _t_eq('K2.incorporado_uma_vez',
  (SELECT incorporado_ml FROM tint_entrada_wp_livro('OBEN', _t_wp('WP02'), timestamptz '2026-10-01 00:00-03', _t0()) WHERE tipo = 'saldo'), 810);
SELECT _t_posicao('K2.posicao_810', 'WP02', _t0(), 810);
SELECT _t_parcelas('K2.parcelas_nao_negativas', 'WP02', _t0());
SELECT _t_livro_fecha('K2.livro_fecha', _t0());
SQL
}

# ═════════ Contraexemplos do 3º Codex (06/12) — posição contada à mão ═════════

# OV — P0: absorção pelo ÓRFÃO antes da vista. Dia D = T0−2d. O PO manual A (WP08) aparece no retrato das 9h e some no
#      das 10h05. A contagem das 11h sincroniza primeiro: 2 latas, confirma a NF pendente de B (pedido do app das 10h15,
#      NF das 10h30). A das 10h sincroniza depois e confirma A pelo retrato daquela hora; em T0, A é órfão e absorve a NF
#      de B. Físico à mão: 2 QT na loja = 1.620 ml, nada a caminho (antes: B ficava aberto → 2.430).
cen_OV() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('44444444-0000-0000-0000-000000000001', _t0() - interval '5 days', 'WP08', 0, 0, 0, 0);
SELECT _t_run('00000000-0000-0000-0000-00000000ac00', _t0() - interval '2 days' + interval '8 hours', true);
SELECT _t_run('00000000-0000-0000-0000-00000000ac01', _t0() - interval '2 days' + interval '9 hours', true);
SELECT _t_po('00000000-0000-0000-0000-00000000ac01', 960, 1, 96, 8001, 1, 0.81);
SELECT _t_run('00000000-0000-0000-0000-00000000ac02', _t0() - interval '2 days' + interval '10 hours 5 minutes', true);
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '2 days' + interval '10 hours 15 minutes');
SELECT _t_nf(8001, 0.81, 'pendente', _t0() - interval '2 days' + interval '10 hours 30 minutes', NULL);
SELECT _t_contar('44444444-0000-0000-0000-000000000011', _t0() - interval '2 days' + interval '11 hours', 'WP08', 2, 0, 0, 0, 1, 0);
SELECT _t_contar('44444444-0000-0000-0000-000000000010', _t0() - interval '2 days' + interval '10 hours', 'WP08', 1, 0, 0, 0, 1, 0);
SELECT _t_eq('OV.vista_na_nf_de_b_810', (SELECT sum(ml) FROM tint_contagem_entrada_vista), 810);
SELECT _t_eq('OV.a_confirmado_810', (SELECT sum(chegou_pedido_ml) FROM tint_contagem_item), 810);
SELECT _t_eq('OV.a_caminho_0', _t_en('WP08', _t0(), 'a_caminho_ml'), 0);
SELECT _t_eq('OV.total_1620', _t_en('WP08', _t0(), 'total_ml'), 1620);
SELECT _t_posicao('OV.posicao_1620', 'WP08', _t0(), 1620);
SELECT _t_parcelas('OV.parcelas_nao_negativas', 'WP08', _t0());
SELECT _t_livro_fecha('OV.livro_fecha', _t0());
-- P2-3: a avulsa interna é LÍQUIDA (a nota absorvida pelo órfão também fechou B: −810); o wrapper público a grampeia.
SELECT _t_eq('OV.avulsa_interna_menos_810', _t_l('WP08', _t0(), 'avulsa_ml'), -810);
SELECT _t_publica('OV.publica_grampeada', _t0());
SQL
}

# VF — P0: vista FUTURA. Sem pedido. A NF da lata (emitida na véspera) entra pendente às 10h30; a contagem das 11h
#      sincroniza primeiro e a confirma; a das 10h (que já tinha a lata) sincroniza depois. Lida às 10h45, a vista das
#      11h não credita a NF (antes: 810 + 810). Físico à mão: 1 QT = 810 ml nos dois instantes.
cen_VF() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('44444444-0000-0000-0000-000000000021', _t0() - interval '5 days', 'WP69', 0, 0, 0, 0);
SELECT _t_nf(6901, 0.81, 'pendente', _t0() - interval '2 days' + interval '10 hours 30 minutes', NULL, 'L', 'OB',
             _t0() - interval '3 days');
SELECT _t_contar('44444444-0000-0000-0000-000000000023', _t0() - interval '2 days' + interval '11 hours', 'WP69', 1, 0, 0, 0, 1, 0);
SELECT _t_contar('44444444-0000-0000-0000-000000000022', _t0() - interval '2 days' + interval '10 hours', 'WP69', 1, 0, 0, 0);
SELECT _t_eq('VF.vista_810', (SELECT sum(ml) FROM tint_contagem_entrada_vista), 810);
SELECT _t_ext('2026-08-01 00:00-03', _t0() - interval '2 days' + interval '10 hours 45 minutes');
SELECT _t_eq('VF.leitura_entre_total_810', _t_en('WP69', _t0() - interval '2 days' + interval '10 hours 45 minutes', 'total_ml'), 810);
SELECT _t_posicao('VF.leitura_entre_810', 'WP69', _t0() - interval '2 days' + interval '10 hours 45 minutes', 810);
SELECT _t_posicao('VF.posicao_810', 'WP69', _t0(), 810);
SELECT _t_livro_fecha('VF.livro_fecha', _t0());
SQL
}

# CV — P0: corrida de VISIBILIDADE. WP02: o item da NF tem created_at às 9h59min59s, mas o importador só comita depois
#      da contagem das 10h (que tem a lata e não pôde perguntar); a NF é efetivada às 10h05. Físico à mão: 810.
#      WP01: a NF conhecida às 9h55 é vista na contagem das 10h — a própria contagem, já gravada, não a tira da alocação.
cen_CV() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('44444444-0000-0000-0000-000000000031', _t0() - interval '5 days', 'WP02', 0, 0, 0, 0);
SELECT _t_contar('44444444-0000-0000-0000-000000000032', _t0() - interval '5 days', 'WP01', 0, 0, 0, 0);
SELECT _t_contar('44444444-0000-0000-0000-000000000033', _t0() - interval '2 days' + interval '10 hours', 'WP02', 1, 0, 0, 0);
SELECT _t_nf(201, 0.81, 'efetivado', _t0() - interval '2 days' + interval '9 hours 59 minutes 59 seconds',
             _t0() - interval '2 days' + interval '10 hours 5 minutes');
SELECT _t_eq('CV.total_810', _t_en('WP02', _t0(), 'total_ml'), 810);
SELECT _t_posicao('CV.posicao_810', 'WP02', _t0(), 810);
SELECT _t_nf(1001, 0.81, 'pendente', _t0() - interval '2 days' + interval '9 hours 55 minutes', NULL);
SELECT _t_contar('44444444-0000-0000-0000-000000000034', _t0() - interval '2 days' + interval '10 hours', 'WP01', 1, 0, 0, 0, 1, 0);
SELECT _t_eq('CV.vista_na_nf_810', (SELECT sum(v.ml) FROM tint_contagem_entrada_vista v WHERE v.tint_corante_id = _t_wp('WP01')), 810);
SELECT _t_eq('CV.chegou_pedido_0', (SELECT chegou_pedido_ml FROM tint_contagem_item ti JOIN tint_contagem tc ON tc.id = ti.contagem_id
                                     WHERE tc.client_uuid = '44444444-0000-0000-0000-000000000034'), 0);
SELECT _t_posicao('CV.vista_posicao_810', 'WP01', _t0(), 810);
SELECT _t_livro_fecha('CV.livro_fecha', _t0());
SQL
}

# D3 — P0 herdado: conferência concluída em unidade AMBÍGUA. NF de 81 L de QT (= 100 latas), 81 latas conferidas
#      (a tela conta 1 por lata). 81 = 81 em litros passava (81.000 ml para 65.610 chegados): desconhecido.
cen_D3() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('44444444-0000-0000-0000-000000000041', _t0() - interval '5 days', 'WP69', 0, 0, 0, 0);
SELECT _t_nf(6901, 81, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'conferido', 81);
SELECT _t_eqt('D3.unidade_ambigua_desconhecido', _t_e('WP69', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('D3.motivo_diverge', _t_e('WP69', _t0(), 'motivos') LIKE '%nf_recebida_diverge%', _t_e('WP69', _t0(), 'motivos'));
SQL
}

# DN — P0: desativação com destino NULL (a CHECK da base aceita). Canister de 1.000 ml (150 mortos): é descartado, nunca
#      transferido para a sobra (antes: 1.810 de total para 810 reais).
cen_DN() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('44444444-0000-0000-0000-000000000051', _t0() - interval '5 days', 'WP69', 1, 0, 0, 100);
UPDATE tint_estoque_origem SET desativada_em = _t0() - interval '3 days', destino_canister = NULL
 WHERE empresa = 'OBEN' AND store_code = 'M01';
SELECT _t_eq('DN.total_810', _t_en('WP69', _t0(), 'total_ml'), 810);
SELECT _t_eq('DN.sobra_0', _t_en('WP69', _t0(), 'sobra_ml'), 0);
SELECT _t_eqt('DN.estado_desconhecido', _t_e('WP69', _t0(), 'estado'), 'desconhecido');
SQL
}

# TR — transferido com canister POSITIVO conhecido: 1.000 ml vão para a sobra (sem volume morto) e o WP segue calculando.
#      Físico à mão: 1 QT + 1.000 ml na sobra = 1.810 úteis.
cen_TR() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('44444444-0000-0000-0000-000000000061', _t0() - interval '5 days', 'WP69', 1, 0, 0, 100);
UPDATE tint_estoque_origem SET desativada_em = _t0() - interval '3 days', destino_canister = 'transferido'
 WHERE empresa = 'OBEN' AND store_code = 'M01';
SELECT _t_eq('TR.sobra_1000', _t_en('WP69', _t0(), 'sobra_ml'), 1000);
SELECT _t_eq('TR.canister_0', _t_en('WP69', _t0(), 'canister_ml'), 0);
SELECT _t_eqt('TR.estado_ok', _t_e('WP69', _t0(), 'estado'), 'ok');
SELECT _t_posicao('TR.posicao_1810', 'WP69', _t0(), 1810);
SQL
}

# DT — P0: dose com DATA mudada e SEMENTE. As preparações PSEMA (200 ml, 10h05) e PSEMB (100 ml, 10h10) de T0−2d nasceram
#      no template, ANTES da corretiva, na máquina M09. Contagem às 10h com 1.000 ml no canister da M09. A repromoção
#      edita PSEMA para 50 ml (mesma data) e redata PSEMB para 9h55. Físico à mão: 1.000 − 200 − 100 = 700 (550 úteis).
cen_DT() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
INSERT INTO tint_estoque_origem (empresa, account, store_code, ativa_desde) VALUES ('OBEN', 'oben', 'M09', _t0() - interval '30 days');
SELECT _t_canister_em('M09', 150);
SELECT _t_ext('2026-08-01 00:00-03', _t0(), true, 'M09');
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e1', false);
SELECT tint_contagem_registrar(jsonb_build_object(
  'client_uuid', '44444444-0000-0000-0000-000000000071', 'empresa', 'OBEN',
  'contado_em', _t0() - interval '2 days' + interval '10 hours',
  'itens', jsonb_build_array(jsonb_build_object('tint_corante_id', _t_wp('WP01'), 'latas_qt', 0, 'latas_gl', 0, 'sobra_quartos', 0,
    'canisters', jsonb_build_array(jsonb_build_object('account', 'oben', 'store_code', 'M01', 'altura_mm', 0),
                                   jsonb_build_object('account', 'oben', 'store_code', 'M09', 'altura_mm', 100))))));
-- A repromoção como a promoção a faz: cabeçalho primeiro, depois apaga e reinsere os itens.
UPDATE tint_consumo_preparacao SET data_dosagem = _t0() - interval '2 days' + interval '9 hours 55 minutes', run_criado_em = _t0()
 WHERE account = 'oben' AND store_code = 'M09' AND preparacao_id = 'PSEMB';
DELETE FROM tint_consumo_corante WHERE account = 'oben' AND store_code = 'M09' AND preparacao_id IN ('PSEMA', 'PSEMB');
INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml,
                                  data_dosagem, sync_run_id, run_criado_em)
VALUES ('oben', 'M09', 'PSEMA', 1, 'x', _t_wp('WP01'), 50, _t0() - interval '2 days' + interval '10 hours 5 minutes', gen_random_uuid(), _t0()),
       ('oben', 'M09', 'PSEMB', 1, 'x', _t_wp('WP01'), 100, _t0() - interval '2 days' + interval '9 hours 55 minutes', gen_random_uuid(), _t0());
SELECT _t_assert('DT.dose_editada_200', EXISTS (SELECT 1 FROM tint_estoque_wp_doses('oben', 'M09', _t_wp('WP01'),
  _t0() - interval '2 days' + interval '10 hours', _t0()) d WHERE d.ml = 200), '');
SELECT _t_assert('DT.dose_redatada_conta', EXISTS (SELECT 1 FROM tint_estoque_wp_doses('oben', 'M09', _t_wp('WP01'),
  _t0() - interval '2 days' + interval '10 hours', _t0()) d WHERE d.ml = 100
  AND d.data_dosagem > _t0() - interval '2 days' + interval '10 hours'), '');
SELECT _t_eq('DT.dosado_300', _t_en('WP01', _t0(), 'dosado_ml'), 300);
SELECT _t_eq('DT.total_700', _t_en('WP01', _t0(), 'total_ml'), 700);
SELECT _t_posicao('DT.posicao_550', 'WP01', _t0(), 550);
SQL
}

# K3 — duas latas DISTINTAS em contagens offline fora de ordem (o par do K2). Pedidos P e Q de T0−3d; a NF N (pendente
#      às 10h30 de T0−2d) é a nota de uma delas. A das 11h (2 latas) sincroniza primeiro; a das 10h (1 lata) depois.
#      Físico à mão: 2 QT = 1.620 ml, nada a caminho.
cen_K3() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_pedido('201', 1, 'disparado', _t0() - interval '3 days');
SELECT _t_pedido('201', 1, 'disparado', _t0() - interval '3 days');
SELECT _t_nf(201, 0.81, 'pendente', _t0() - interval '2 days' + interval '10 hours 30 minutes', NULL);
SELECT _t_contar('44444444-0000-0000-0000-000000000082', _t0() - interval '2 days' + interval '11 hours', 'WP02', 2, 0, 0, 0, 2, 0);
SELECT _t_contar('44444444-0000-0000-0000-000000000081', _t0() - interval '2 days' + interval '10 hours', 'WP02', 1, 0, 0, 0, 1, 0);
SELECT _t_posicao('K3.posicao_1620', 'WP02', _t0(), 1620);
SELECT _t_eq('K3.a_caminho_0', _t_en('WP02', _t0(), 'a_caminho_ml'), 0);
SELECT _t_parcelas('K3.parcelas_nao_negativas', 'WP02', _t0());
SELECT _t_livro_fecha('K3.livro_fecha', _t0());
SQL
}

# O3 — P0 (parcial no 2º parecer): o retrato completo sem o PO é lido de T0−3d−1min a T0−3d; o PO e a NF pendente dele
#      (T0−3d−30s) nascem DURANTE a varredura; o PO aparece no retrato de T0−2d. Datado pelo INÍCIO do retrato anterior,
#      a NF casa com ele. Físico à mão: uma remessa de 810 a caminho (pela conclusão: 1.620).
cen_O3() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('44444444-0000-0000-0000-000000000091', _t0() - interval '10 days', 'WP08', 0, 0, 0, 0);
SELECT _t_run('00000000-0000-0000-0000-00000000ad00', _t0() - interval '3 days', true);
SELECT _t_nf(8001, 0.81, 'pendente', _t0() - interval '3 days' - interval '30 seconds', NULL);
SELECT _t_run('00000000-0000-0000-0000-00000000ad01', _t0() - interval '2 days', true);
SELECT _t_po('00000000-0000-0000-0000-00000000ad01', 970, 1, 97, 8001, 1, 0.81);
SELECT _t_eq('O3.a_caminho_810', _t_en('WP08', _t0(), 'a_caminho_ml'), 810);
SELECT _t_posicao('O3.posicao_810', 'WP08', _t0(), 810);
SELECT _t_livro_fecha('O3.livro_fecha', _t0());
SQL
}

# ═════════ P2 do Fable sobre a corretiva (20261207090000) — posição contada à mão ═════════

# BP — P2-2: a NF absorvida pelo bolsão fechava OUTRO pedido aberto. Pedido A em T0−10d; a contagem de T0−5d tem a lata
#      de A (chegou 1 QT: A confirmado, sem nota). A NF de A, emitida em T0−6d, só é cadastrada em T0−3d.
#      WP08: B enviado em T0−4d, DEPOIS do dia da emissão, então a nota não é de B. Físico à mão: a lata de A na loja + B
#            a caminho = 1.620 (antes: B fechado, 810).
#      WP69: B em T0−8d, antes da emissão: ambíguo (a nota pode ser de B). Fecha B, lado seguro: a caminho 0.
#      WP02: B no PRÓPRIO dia da emissão, às 10h (elegível até o fim do dia). Fecha B: a caminho 0.
#      WP01: como o WP08, mas a NF sem data de emissão (desconhecida casa com todos, como antes). Fecha B: a caminho 0.
cen_BP() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '10 days');
SELECT _t_contar('55555555-0000-0000-0000-000000000001', _t0() - interval '5 days', 'WP08', 1, 0, 0, 0, 1, 0);
SELECT _t_pedido('8001', 1, 'disparado', _t0() - interval '4 days');
SELECT _t_nf(8001, 0.81, 'pendente', _t0() - interval '3 days', NULL, 'L', 'OB', _t0() - interval '6 days');
SELECT _t_pedido('6901', 1, 'disparado', _t0() - interval '10 days');
SELECT _t_pedido('6901', 1, 'disparado', _t0() - interval '8 days');
SELECT _t_contar('55555555-0000-0000-0000-000000000002', _t0() - interval '5 days', 'WP69', 1, 0, 0, 0, 1, 0);
SELECT _t_nf(6901, 0.81, 'pendente', _t0() - interval '3 days', NULL, 'L', 'OB', _t0() - interval '6 days');
SELECT _t_pedido('201', 1, 'disparado', _t0() - interval '10 days');
SELECT _t_pedido('201', 1, 'disparado', _t0() - interval '6 days' + interval '10 hours');
SELECT _t_contar('55555555-0000-0000-0000-000000000003', _t0() - interval '5 days', 'WP02', 1, 0, 0, 0, 1, 0);
SELECT _t_nf(201, 0.81, 'pendente', _t0() - interval '3 days', NULL, 'L', 'OB', _t0() - interval '6 days');
SELECT _t_pedido('1001', 1, 'disparado', _t0() - interval '10 days');
SELECT _t_contar('55555555-0000-0000-0000-000000000004', _t0() - interval '5 days', 'WP01', 1, 0, 0, 0, 1, 0);
SELECT _t_pedido('1001', 1, 'disparado', _t0() - interval '4 days');
CREATE TEMP TABLE nf1 AS SELECT _t_nf(1001, 0.81, 'pendente', _t0() - interval '3 days', NULL) AS item;
UPDATE nfe_recebimentos SET data_emissao = NULL
 WHERE id = (SELECT i.nfe_recebimento_id FROM nfe_recebimento_itens i JOIN nf1 ON nf1.item = i.id);
SELECT _t_eq('BP.wp01_uma_nf_sem_emissao', (SELECT count(*) FROM nfe_recebimentos WHERE data_emissao IS NULL), 1);
SELECT _t_eq('BP.wp08_a_caminho_810', _t_en('WP08', _t0(), 'a_caminho_ml'), 810);
SELECT _t_posicao('BP.wp08_posicao_1620', 'WP08', _t0(), 1620);
SELECT _t_eq('BP.wp69_ambigua_a_caminho_0', _t_en('WP69', _t0(), 'a_caminho_ml'), 0);
SELECT _t_eq('BP.wp02_mesmo_dia_a_caminho_0', _t_en('WP02', _t0(), 'a_caminho_ml'), 0);
SELECT _t_eq('BP.wp01_sem_emissao_a_caminho_0', _t_en('WP01', _t0(), 'a_caminho_ml'), 0);
SELECT _t_eq('BP.wp69_avulsa_interna_menos_810', _t_l('WP69', _t0(), 'avulsa_ml'), -810);
SELECT _t_parcelas('BP.wp08_parcelas_nao_negativas', 'WP08', _t0());
SELECT _t_livro_fecha('BP.livro_fecha', _t0());
SELECT _t_publica('BP.publica_grampeada', _t0());
SQL
}

# DD — P2-1: dose redatada para depois da desativação. Contagem de T0−5d com 1.000 ml no canister da M01; dose de 200 ml
#      em T0−4d; a M01 é desativada (canister transferido) em T0−3d; a repromoção redata a dose para T0−2d. Físico à mão:
#      1.000 − 200 = 800 ml, que vão para a sobra (antes: a dose caía na borda aberta da janela e sumia: 1.000).
cen_DD() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('55555555-0000-0000-0000-000000000011', _t0() - interval '5 days', 'WP01', 0, 0, 0, 100);
SELECT _t_dose('WP01', _t0() - interval '4 days', 200);
UPDATE tint_estoque_origem SET desativada_em = _t0() - interval '3 days', destino_canister = 'transferido'
 WHERE empresa = 'OBEN' AND store_code = 'M01';
-- A repromoção como a promoção a faz: cabeçalho primeiro, depois apaga e reinsere os itens.
CREATE TEMP TABLE pd AS SELECT preparacao_id FROM tint_consumo_corante WHERE store_code = 'M01' AND qtd_ml = 200;
UPDATE tint_consumo_preparacao p SET data_dosagem = _t0() - interval '2 days', run_criado_em = _t0() - interval '2 days'
  FROM pd WHERE p.store_code = 'M01' AND p.preparacao_id = pd.preparacao_id;
DELETE FROM tint_consumo_corante c USING pd WHERE c.store_code = 'M01' AND c.preparacao_id = pd.preparacao_id;
INSERT INTO tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem, tint_corante_id, qtd_ml,
                                  data_dosagem, sync_run_id, run_criado_em)
SELECT 'oben', 'M01', pd.preparacao_id, 1, 'x', _t_wp('WP01'), 200, _t0() - interval '2 days', gen_random_uuid(),
       _t0() - interval '2 days' FROM pd;
SELECT _t_assert('DD.dose_datada_na_janela',
  (SELECT bool_and(d.data_dosagem = _t0() - interval '4 days') AND count(*) = 1
     FROM tint_estoque_wp_doses('oben', 'M01', _t_wp('WP01'), _t0() - interval '5 days', _t0() - interval '3 days') d),
  COALESCE((SELECT string_agg(d.data_dosagem::text, ',')
              FROM tint_estoque_wp_doses('oben', 'M01', _t_wp('WP01'), _t0() - interval '5 days', _t0() - interval '3 days') d),
           'nenhuma'));
SELECT _t_eq('DD.dosado_200', _t_en('WP01', _t0(), 'dosado_ml'), 200);
SELECT _t_eq('DD.sobra_800', _t_en('WP01', _t0(), 'sobra_ml'), 800);
SELECT _t_eq('DD.total_800', _t_en('WP01', _t0(), 'total_ml'), 800);
SELECT _t_posicao('DD.posicao_800', 'WP01', _t0(), 800);
SQL
}

# O4 — P2-5 (o O1 com id_item NULL→ID): o Omie entrega a linha do PO manual com id_item NULL em dois retratos e com ID no
#      terceiro. Retratos completos: T0−8d sem o PO; T0−6d e T0−4d com a linha; T0−2d com a identidade trocada. A NF do
#      PO (pendente) chega em T0−5d. WP08: NULL→ID; WP69: ID→NULL. Físico à mão: uma remessa de 810 a caminho em cada
#      (antes: o PO era datado pelo retrato de T0−4d, a NF ficava avulsa e o PO aberto: 1.620).
cen_O4() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('55555555-0000-0000-0000-000000000021', _t0() - interval '10 days', 'WP08', 0, 0, 0, 0);
SELECT _t_contar('55555555-0000-0000-0000-000000000022', _t0() - interval '10 days', 'WP69', 0, 0, 0, 0);
SELECT _t_run('00000000-0000-0000-0000-00000000ae00', _t0() - interval '8 days', true);
SELECT _t_run('00000000-0000-0000-0000-00000000ae01', _t0() - interval '6 days', true);
SELECT _t_po('00000000-0000-0000-0000-00000000ae01', 980, 1, NULL, 8001, 1, 0.81);
SELECT _t_po('00000000-0000-0000-0000-00000000ae01', 981, 1, 99, 6901, 1, 0.81);
SELECT _t_nf(8001, 0.81, 'pendente', _t0() - interval '5 days', NULL);
SELECT _t_nf(6901, 0.81, 'pendente', _t0() - interval '5 days', NULL);
SELECT _t_run('00000000-0000-0000-0000-00000000ae02', _t0() - interval '4 days', true);
SELECT _t_po('00000000-0000-0000-0000-00000000ae02', 980, 1, NULL, 8001, 1, 0.81);
SELECT _t_po('00000000-0000-0000-0000-00000000ae02', 981, 1, 99, 6901, 1, 0.81);
SELECT _t_run('00000000-0000-0000-0000-00000000ae03', _t0() - interval '2 days', true);
SELECT _t_po('00000000-0000-0000-0000-00000000ae03', 980, 1, 98, 8001, 1, 0.81);
SELECT _t_po('00000000-0000-0000-0000-00000000ae03', 981, 1, NULL, 6901, 1, 0.81);
SELECT _t_eq('O4.null_para_id_a_caminho_810', _t_en('WP08', _t0(), 'a_caminho_ml'), 810);
SELECT _t_posicao('O4.null_para_id_posicao_810', 'WP08', _t0(), 810);
SELECT _t_eq('O4.id_para_null_a_caminho_810', _t_en('WP69', _t0(), 'a_caminho_ml'), 810);
SELECT _t_livro_fecha('O4.livro_fecha', _t0());
SQL
}

CENARIOS="R1 R2 G1 G2 G3 L1 L2 L3 L4 L5 L6 L7 H1 O1 D1 P1 P2 P3 C1 A1 K1 M1 O2 RC D2 MV DS DE K2 OV VF CV D3 DN TR DT K3 O3 BP DD O4"
NESP=262 # nº EXATO de asserts: assert que some (cenário que parou no meio) é falha, não verde

# Guardas da migration sob prova, NEGATIVAS (P2-2 do parecer APLICAR do Fable): numa cópia da base pronta (corretiva +
# A2), perturba o estado e exige que a migration RECUSE, com a mensagem da guarda certa (ASCII, caixa fixa):
#   NEG.pre — corpo estranho no tint_estoque_wp_doses (md5 fora de {prod, este}) → "PRE FALHOU";
#   NEG.acl — EXECUTE dado ao anon no wrapper público (a migration não o revoga) → "POS FALHOU: EXECUTE de anon".
neg_guardas() {
  local mig=$1 db
  for db in tpln_pre tpln_acl; do
    PA -q -d postgres -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db TEMPLATE tplm STRATEGY FILE_COPY" >/dev/null
  done
  PA -d tpln_pre -q -v ON_ERROR_STOP=1 >/dev/null 2>"$TMP/neg.err" <<'SQL' || echo "RES|NEG.pre|f|perturbação falhou: $(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"
DO $$ BEGIN
  EXECUTE replace(pg_get_functiondef('public.tint_estoque_wp_doses(text, text, uuid, timestamptz, timestamptz)'::regprocedure),
                  'AS $function$', 'AS $function$ -- corpo estranho');
END $$;
SQL
  PA -d tpln_acl -q -v ON_ERROR_STOP=1 -c "GRANT EXECUTE ON FUNCTION public.tint_entrada_wp_em(text, timestamptz) TO anon" \
    >/dev/null 2>"$TMP/neg.err" || echo "RES|NEG.acl|f|perturbação falhou: $(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"
  if PA -d tpln_pre -q --single-transaction -f "$mig" >/dev/null 2>"$TMP/neg.err"; then
    echo "RES|NEG.pre|f|aplicou por cima de corpo estranho"
  elif grep -q 'PRE FALHOU: public.tint_estoque_wp_doses' "$TMP/neg.err"; then
    echo "RES|NEG.pre|t|"
  else
    echo "RES|NEG.pre|f|recusou por outro motivo: $(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"
  fi
  if PA -d tpln_acl -q --single-transaction -f "$mig" >/dev/null 2>"$TMP/neg.err"; then
    echo "RES|NEG.acl|f|aplicou com EXECUTE do anon no wrapper"
  elif grep -q 'POS FALHOU: EXECUTE de anon em public.tint_entrada_wp_em' "$TMP/neg.err"; then
    echo "RES|NEG.acl|t|"
  else
    echo "RES|NEG.acl|f|recusou por outro motivo: $(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"
  fi
}

# suite <corretiva> <A2> <P2s> → imprime RES|nome|ok|detalhe de todos os asserts. Falha ao aplicar: APPLY (corretiva),
# APPLY2 (A2), APPLY3 (P2s).
suite() {
  local cor=$1 a2=$2 mig=$3 c db
  PA -q -d postgres -c "DROP DATABASE IF EXISTS tplm" -c "CREATE DATABASE tplm TEMPLATE tpl STRATEGY FILE_COPY" >/dev/null
  if ! PA -d tplm -q --single-transaction -f "$cor" >/dev/null 2>"$TMP/apply.err"; then
    echo "RES|APPLY|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
    return 0
  fi
  if ! PA -d tplm -q --single-transaction -f "$a2" >/dev/null 2>"$TMP/apply.err"; then
    echo "RES|APPLY2|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
    return 0
  fi
  neg_guardas "$mig"
  if ! PA -d tplm -q --single-transaction -f "$mig" >/dev/null 2>"$TMP/apply.err"; then
    echo "RES|APPLY3|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"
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

# ── NF aceita com divergência (db/2026-12-22-tint-corante-nf-aceita-divergencia.sql) ──
# WP01 aceita (a conferência BATE com a nota: só o aceite a denuncia) · WP08 gêmea sem aceite, que segue creditando ·
# WP69 aceita E com unidade ilegível (o aceite vem antes) · WP02 pendente que vira aceita no meio do cenário.
cen_NA() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000a01', _t0() - interval '5 days', 'WP01', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-000000000a02', _t0() - interval '5 days', 'WP08', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-000000000a03', _t0() - interval '5 days', 'WP69', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-000000000a04', _t0() - interval '5 days', 'WP02', 0, 0, 0, 0);
CREATE TEMP TABLE n AS
  SELECT 'WP01' AS wp, _t_nf(1001, 2.43, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'conferido', 3) AS item
  UNION ALL SELECT 'WP08', _t_nf(8001, 2.43, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'conferido', 3)
  UNION ALL SELECT 'WP69', _t_nf(6901, 0.81, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'CX', 'OB', NULL, 'conferido', 1)
  UNION ALL SELECT 'WP02', _t_nf(201, 0.81, 'efetivacao_parcial', _t0() - interval '3 days', NULL, 'L', 'OB', NULL, 'conferido', 1);
CREATE FUNCTION pg_temp.linhas(p_fn text, p_wp text) RETURNS SETOF text LANGUAGE plpgsql AS $$
BEGIN RETURN QUERY EXECUTE format('SELECT f::text FROM %I($1, $2, $3, $4) f', p_fn) USING 'OBEN', _t_wp(p_wp), '-infinity'::timestamptz, _t0(); END $$;
CREATE FUNCTION pg_temp.dif(p_wp text) RETURNS bigint LANGUAGE sql AS $$
  SELECT (SELECT count(*) FROM (SELECT pg_temp.linhas('tint_entrada_wp_nfs', p_wp) EXCEPT ALL SELECT pg_temp.linhas('_t_nfs_antiga', p_wp)) a)
       + (SELECT count(*) FROM (SELECT pg_temp.linhas('_t_nfs_antiga', p_wp) EXCEPT ALL SELECT pg_temp.linhas('tint_entrada_wp_nfs', p_wp)) b) $$;
CREATE FUNCTION pg_temp.nf(p_wp text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(COALESCE(f.ml::int::text, 'NULL') || '/' || COALESCE(f.desconhecido, '-'), ',')
    FROM tint_entrada_wp_nfs('OBEN', _t_wp(p_wp), '-infinity', _t0()) f $$;
-- Sem nenhum aceite, a função é a mesma linha a linha, e há linhas para comparar.
SELECT _t_eq('NA.sem_aceite_linhas', (SELECT count(*) FROM unnest(ARRAY['WP01','WP08','WP69','WP02']) w, pg_temp.linhas('tint_entrada_wp_nfs', w)), 4);
SELECT _t_eq('NA.sem_aceite_identica', (SELECT sum(pg_temp.dif(w)) FROM unnest(ARRAY['WP01','WP08','WP69','WP02']) w), 0);
SELECT _t_eq('NA.antes_creditava_a_faturada', _t_en('WP01', _t0(), 'entradas_ml'), 2430);
SELECT _t_eq('NA.wp02_antes_a_caminho', _t_en('WP02', _t0(), 'a_caminho_ml'), 810);
UPDATE nfe_recebimentos nr SET status = 'efetivado', efetivado_at = _t0() - interval '2 days', divergencia_aceita_em = _t0() - interval '2 days'
  FROM nfe_recebimento_itens i JOIN n ON n.item = i.id WHERE nr.id = i.nfe_recebimento_id AND n.wp <> 'WP08';
SELECT _t_eqt('NA.item_desconhecido', pg_temp.nf('WP01'), 'NULL/nf_aceita_com_divergencia');
SELECT _t_eqt('NA.aceite_antes_da_unidade', pg_temp.nf('WP69'), 'NULL/nf_aceita_com_divergencia');
SELECT _t_eqt('NA.pendente_que_virou_aceita', pg_temp.nf('WP02'), 'NULL/nf_aceita_com_divergencia');
SELECT _t_eqt('NA.gemea_sem_aceite_credita', pg_temp.nf('WP08'), '2430/-');
SELECT _t_eq('NA.gemea_identica', pg_temp.dif('WP08'), 0);
SELECT _t_eqt('NA.wp01_desconhecido', _t_e('WP01', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('NA.wp01_motivo_publico', _t_e('WP01', _t0(), 'motivos') LIKE '%nf_recebida_diverge%', _t_e('WP01', _t0(), 'motivos'));
SELECT _t_eqt('NA.wp02_desconhecido', _t_e('WP02', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('NA.wp08_segue_conhecido', _t_e('WP08', _t0(), 'estado') IS DISTINCT FROM 'desconhecido', _t_e('WP08', _t0(), 'estado'));
SELECT _t_eq('NA.wp08_entradas_2430', _t_en('WP08', _t0(), 'entradas_ml'), 2430);
-- Recontar NÃO libera enquanto a nota estiver no horizonte do livro: a mesma regra das outras NFs divergentes.
SELECT _t_contar('11111111-0000-0000-0000-000000000a05', _t0() - interval '1 day', 'WP01', 2, 0, 0, 0);
SELECT _t_eqt('NA.recontar_nao_libera', _t_e('WP01', _t0(), 'estado'), 'desconhecido');
SQL
}
# NB — o que o "desconhecido" faz com o PEDIDO: a nota sem litros não fecha o pedido casado, que volta ao a caminho.
# É o comportamento de HOJE das NFs divergentes (WP08, sem aceite), herdado pela aceita (WP01): registrado, não corrigido
# aqui. Pesa quando a política WP ligar (o físico do Omie já inclui a lata). Leitura anterior ao aceite também muda.
cen_NB() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_pedido('1001', 3, 'disparado', _t0() - interval '8 days'), _t_pedido('8001', 3, 'disparado', _t0() - interval '8 days');
SELECT _t_contar('11111111-0000-0000-0000-000000000b01', _t0() - interval '5 days', 'WP01', 0, 0, 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-000000000b02', _t0() - interval '5 days', 'WP08', 0, 0, 0, 0, 0, 0);
CREATE TEMP TABLE n AS
  SELECT _t_nf(1001, 2.43, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'conferido', 3) AS item;
SELECT _t_nf(8001, 2.43, 'efetivado', _t0() - interval '3 days', _t0() - interval '3 days', 'L', 'OB', NULL, 'conferido', 3, 'faltou 1 lata');
SELECT _t_eq('NB.antes_a_caminho_0', _t_en('WP01', _t0(), 'a_caminho_ml'), 0);
SELECT _t_assert('NB.antes_conhecido', _t_e('WP01', _t0(), 'estado') IS DISTINCT FROM 'desconhecido', _t_e('WP01', _t0(), 'estado'));
UPDATE nfe_recebimentos nr SET efetivado_at = _t0() - interval '2 days', divergencia_aceita_em = _t0() - interval '2 days'
  FROM nfe_recebimento_itens i JOIN n ON n.item = i.id WHERE nr.id = i.nfe_recebimento_id;
SELECT _t_eq('NB.aceita_pedido_volta_2430', _t_en('WP01', _t0(), 'a_caminho_ml'), 2430);
SELECT _t_eqt('NB.aceita_desconhecido', _t_e('WP01', _t0(), 'estado'), 'desconhecido');
SELECT _t_eq('NB.divergente_de_hoje_igual_2430', _t_en('WP08', _t0(), 'a_caminho_ml'), 2430);
SELECT _t_assert('NB.leitura_anterior_ao_aceite', _t_e('WP01', _t0() - interval '60 hours', 'motivos') LIKE '%nf_recebida_diverge%', _t_e('WP01', _t0() - interval '60 hours', 'motivos'));
SQL
}
# ── NF cancelada depois de conferida (db/2026-12-24-tint-corante-nf-cancelada-encerrada.sql) ──
# WP01 encerrada (sem a marca creditaria) · WP08 descartada SEM a marca (as de hoje: seguem fora) · WP69 encerrada E com
# unidade ilegível (a marca vem antes) · WP02 encerrada E com aceite (a marca vem antes; o banco não deixa acontecer).
cen_NC() { PA -d "$1" -q <<'SQL'
SELECT _t_base();
SELECT _t_contar('11111111-0000-0000-0000-000000000b01', _t0() - interval '5 days', 'WP01', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-000000000b02', _t0() - interval '5 days', 'WP08', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-000000000b03', _t0() - interval '5 days', 'WP69', 0, 0, 0, 0);
SELECT _t_contar('11111111-0000-0000-0000-000000000b04', _t0() - interval '5 days', 'WP02', 0, 0, 0, 0);
CREATE TEMP TABLE n AS
  SELECT 'WP01' AS wp, _t_nf(1001, 2.43, 'efetivacao_parcial', _t0() - interval '3 days', NULL, 'L', 'OB', NULL, 'conferido', 3) AS item
  UNION ALL SELECT 'WP08', _t_nf(8001, 2.43, 'efetivacao_parcial', _t0() - interval '3 days', NULL, 'L', 'OB', NULL, 'conferido', 3)
  UNION ALL SELECT 'WP69', _t_nf(6901, 0.81, 'efetivacao_parcial', _t0() - interval '3 days', NULL, 'CX', 'OB', NULL, 'conferido', 1)
  UNION ALL SELECT 'WP02', _t_nf(201, 0.81, 'efetivacao_parcial', _t0() - interval '3 days', NULL, 'L', 'OB', NULL, 'conferido', 1);
CREATE FUNCTION pg_temp.nf(p_wp text) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(COALESCE(f.ml::int::text, 'NULL') || '/' || COALESCE(f.desconhecido, '-'), ','), 'fora')
    FROM tint_entrada_wp_nfs('OBEN', _t_wp(p_wp), '-infinity', _t0()) f $$;
SELECT _t_eqt('NC.antes_creditava', pg_temp.nf('WP01'), '2430/-');
UPDATE nfe_recebimentos nr SET status = 'descartado', cancelada_encerrada_em = CASE WHEN n.wp <> 'WP08' THEN _t0() - interval '2 days' END,
       divergencia_aceita_em = CASE WHEN n.wp = 'WP02' THEN _t0() - interval '2 days' END
  FROM nfe_recebimento_itens i JOIN n ON n.item = i.id WHERE nr.id = i.nfe_recebimento_id;
SELECT _t_eqt('NC.item_desconhecido', pg_temp.nf('WP01'), 'NULL/nf_cancelada_apos_conferida');
SELECT _t_eqt('NC.marca_antes_da_unidade', pg_temp.nf('WP69'), 'NULL/nf_cancelada_apos_conferida');
SELECT _t_eqt('NC.marca_antes_do_aceite', pg_temp.nf('WP02'), 'NULL/nf_cancelada_apos_conferida');
SELECT _t_eqt('NC.descartada_sem_marca_fora', pg_temp.nf('WP08'), 'fora');
SELECT _t_eqt('NC.wp01_desconhecido', _t_e('WP01', _t0(), 'estado'), 'desconhecido');
SELECT _t_assert('NC.wp01_motivo_publico', _t_e('WP01', _t0(), 'motivos') LIKE '%nf_recebida_diverge%', _t_e('WP01', _t0(), 'motivos'));
SELECT _t_assert('NC.wp08_segue_conhecido', _t_e('WP08', _t0(), 'estado') IS DISTINCT FROM 'desconhecido', _t_e('WP08', _t0(), 'estado'));
SQL
}
NESP_NC=8
NESP_NA=21   # NA + NB
CEN_ACEITE="D1 D2 D3 L3 L4 L5 L6 L7 H1 CV VF RC BP K2 OV"   # os cenários com NF, repetidos no controle sobre o corpo novo

# neg_aceite <mig> — as guardas de deploy, cada uma pela própria mensagem.
neg_aceite() {
  local mig=$1 n prep marca so="${2:-na_}"
  while IFS='|' read -r n prep marca; do
    case "$n" in $so*) ;; *) continue ;; esac
    PA -q -d postgres -c "DROP DATABASE IF EXISTS tplx" -c "CREATE DATABASE tplx TEMPLATE tplp STRATEGY FILE_COPY" >/dev/null
    if ! PA -d tplx -q -c "$prep" >/dev/null 2>"$TMP/neg.err"; then echo "RES|NEG.$n|f|perturbação falhou"; continue; fi
    if PA -d tplx -q --single-transaction -f "$mig" >/dev/null 2>"$TMP/neg.err"; then echo "RES|NEG.$n|f|aplicou"
    elif grep -qF "$marca" "$TMP/neg.err"; then echo "RES|NEG.$n|t|"
    else echo "RES|NEG.$n|f|recusou por outro motivo: $(head -c 200 "$TMP/neg.err" | tr '\n' ' ')"; fi
  done <<'NEG'
na_corpo|DO $x$ BEGIN EXECUTE replace(pg_get_functiondef('tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)'::regprocedure), 'AS $function$', 'AS $function$ -- estranho'); END $x$|PRE FALHOU: corpo vivo
na_coluna|ALTER TABLE nfe_recebimentos DROP COLUMN divergencia_aceita_em|PRE FALHOU: nfe_recebimentos.divergencia_aceita_em
na_acl|GRANT EXECUTE ON FUNCTION tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz) TO authenticated|POS FALHOU: EXECUTE de authenticated
nc_corpo|DO $x$ BEGIN EXECUTE replace(pg_get_functiondef('tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)'::regprocedure), 'AS $function$', 'AS $function$ -- estranho'); END $x$|PRE FALHOU: corpo vivo
nc_coluna|ALTER TABLE nfe_recebimentos ADD COLUMN cancelada_encerrada_em date|POS FALHOU: nfe_recebimentos.cancelada_encerrada_em
nc_acl|GRANT EXECUTE ON FUNCTION tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz) TO authenticated|POS FALHOU: EXECUTE de authenticated
NEG
}
# suite_aceite <mig> <cenários> — sobre a pilha da prod (tplp, montada uma vez). Aplica DUAS vezes: idempotência.
suite_aceite() {
  local mig=$1 cens=$2 c db
  neg_aceite "$mig" "${3:-na_}"
  PA -q -d postgres -c "DROP DATABASE IF EXISTS tpla" -c "CREATE DATABASE tpla TEMPLATE tplp STRATEGY FILE_COPY" >/dev/null
  if ! { PA -d tpla -q --single-transaction -f "$mig" && PA -d tpla -q --single-transaction -f "$mig"; } >/dev/null 2>"$TMP/apply.err"; then
    echo "RES|APPLY_NA|f|$(head -c 300 "$TMP/apply.err" | tr '\n' ' ')"; return 0
  fi
  for c in $cens; do
    # shellcheck disable=SC2018,SC2019  # nome de cenário é ASCII fixo
    db="$(echo "a_$c" | tr 'A-Z' 'a-z')"
    PA -q -d postgres -c "DROP DATABASE IF EXISTS $db" -c "CREATE DATABASE $db TEMPLATE tpla STRATEGY FILE_COPY" >/dev/null
    "cen_$c" "$db" >/dev/null 2>"$TMP/$db.err" || echo "RES|$c.EXEC|f|$(head -c 300 "$TMP/$db.err" | tr '\n' ' ')"
    PA -d "$db" -tA -c "SELECT 'RES|' || nome || '|' || CASE WHEN ok THEN 't' ELSE 'f' END || '|' || COALESCE(detalhe, '') FROM _t_res ORDER BY ord" 2>/dev/null || true
  done
}
# A pilha da prod até os P2s, mais a coluna do aceite e uma cópia do corpo anterior (para comparar linha a linha).
monta_tplp() {
  local f
  PA -q -d postgres -c "DROP DATABASE IF EXISTS tplp" -c "CREATE DATABASE tplp TEMPLATE tpl STRATEGY FILE_COPY" >/dev/null
  for f in "$COR" "$A2" "$MIG"; do PA -d tplp -q --single-transaction -f "$f" >/dev/null 2>"$TMP/apply.err" || return 1; done
  PA -d tplp -q >/dev/null <<'SQL'
ALTER TABLE nfe_recebimentos ADD COLUMN IF NOT EXISTS divergencia_aceita_em timestamptz;
DO $$ BEGIN EXECUTE replace(pg_get_functiondef('tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)'::regprocedure), 'public.tint_entrada_wp_nfs(', 'public._t_nfs_antiga('); END $$;
SQL
}

falhas_de() { grep '^RES|' | awk -F'|' '$3 != "t" {print $2}' | sort | tr '\n' ' ' | sed 's/ $//'; }

# ═════════════════════════════ NF ACEITA COM DIVERGÊNCIA (controle e sabotagens) ════════════════════════════
echo "════ NF ACEITA — migration real ════"
monta_tplp || { echo "INFRA: pilha da prod não montou: $(head -c 300 "$TMP/apply.err")"; exit 1; }
CNA="$(suite_aceite "$ACE" "NA NB $CEN_ACEITE")"
FNA="$(printf '%s\n' "$CNA" | falhas_de)"
QNA="$(printf '%s\n' "$CNA" | grep -c '^RES|N[AB]\.' || true)"
QNEG="$(printf '%s\n' "$CNA" | grep -c '^RES|NEG\.na_' || true)"
QTOT="$(printf '%s\n' "$CNA" | grep -c '^RES|' || true)"
printf '%s\n' "$CNA" | grep '^RES|' | awk -F'|' '$3 != "t" {print "  ✗ " $2 " — " $4}'
if [ -n "$FNA" ] || [ "$QNA" -ne "$NESP_NA" ] || [ "$QNEG" -ne 3 ]; then
  echo "✗ NF ACEITA NÃO-VERDE (falhas: [$FNA] · NA: $QNA de $NESP_NA · guardas: $QNEG de 3)"
  exit 1
fi
echo "  → NF aceita: controle verde, $QTOT asserts ($QNA do cenário, $QNEG guardas, o resto dos cenários com NF)"
if [ "$MODO" = falsificar ]; then
  NAF=0; NAV=0
  # fals_na <nome> <esperado> <âncora> <novo> [<âncora> <novo>] — a régua de md5 da PÓS sai (é guarda de deploy).
  fals_na() {
    local nome=$1 esp=$2 got; shift 2
    python3 - "${BASE_NA:-$ACE}" "$TMP/na.sql" "$@" <<'PY' || { echo "✗ sabotagem no-op ($nome)"; exit 1; }
import sys
s = open(sys.argv[1]).read()
def troca(a, b):
    global s
    assert a != b and s.count(a) == 1, (s.count(a), a[:80])
    s = s.replace(a, b)
a = sys.argv[3:]
for i in range(0, len(a), 2):
    troca(a[i], a[i + 1])
if not any('IF r.corpo' in x for x in a):
    i = s.index("  IF r.corpo IS DISTINCT FROM '"); j = s.index(' THEN', i)
    s = s[:i] + '  IF false' + s[j:]
s = s.replace("IF v_md5 IS NULL OR v_md5 NOT IN (", "IF v_md5 IS NULL OR current_setting('server_version_num')::int > 0 AND obj_description(to_regprocedure('public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)')) IS DISTINCT FROM 'sab' AND v_md5 NOT IN (")
s += "\nCOMMENT ON FUNCTION public.tint_entrada_wp_nfs(text, uuid, timestamptz, timestamptz) IS 'sab';\n"
open(sys.argv[2], 'w').write(s)
PY
    got="$(suite_aceite "$TMP/na.sql" "${CENS_NA:-NA NB}" "${NEG_NA:-na_}" | falhas_de)"
    if [ "$got" = "$esp" ]; then echo "  ✓ $nome: vermelho EXATO [$got]"; NAV=$((NAV + 1))
    else echo "  ✗ $nome: esperado [$esp], veio [$got]"; NAF=$((NAF + 1)); fi
  }
  Q="        WHEN nr.divergencia_aceita_em IS NOT NULL THEN 'nf_aceita_com_divergencia'
"
  U="THEN 'nf_unidade_desconhecida'
"
  fals_na "NA1 aceite ignorado" "NA.aceite_antes_da_unidade NA.item_desconhecido NA.pendente_que_virou_aceita NA.recontar_nao_libera NA.wp01_desconhecido NA.wp01_motivo_publico NA.wp02_desconhecido NB.aceita_desconhecido NB.aceita_pedido_volta_2430 NB.leitura_anterior_ao_aceite" "$Q" ""
  fals_na "NA2 aceite depois da unidade" "NA.aceite_antes_da_unidade" "$Q" "" "$U" "$U$Q"
  fals_na "NA3 aceite que ainda credita os litros" "NA.aceite_antes_da_unidade NA.item_desconhecido NA.pendente_que_virou_aceita NB.aceita_pedido_volta_2430" \
    "CASE WHEN d.motivo IS NULL THEN" "CASE WHEN d.motivo IS NULL OR d.motivo = 'nf_aceita_com_divergencia' THEN"
  fals_na "NA4 toda NF efetivada vira desconhecida" "NA.antes_creditava_a_faturada NA.gemea_identica NA.gemea_sem_aceite_credita NA.sem_aceite_identica NA.wp08_entradas_2430 NA.wp08_segue_conhecido NB.antes_a_caminho_0 NB.antes_conhecido" \
    "WHEN nr.divergencia_aceita_em IS NOT NULL THEN" "WHEN nr.efetivado_at IS NOT NULL THEN"
  fals_na "NA5 PRE sem a régua do corpo" "NEG.na_corpo" "    RAISE EXCEPTION 'PRE FALHOU: corpo vivo" "    RAISE NOTICE 'PRE FALHOU: corpo vivo"
  fals_na "NA6 PRE sem a coluna" "NEG.na_coluna" "    RAISE EXCEPTION 'PRE FALHOU: nfe_recebimentos" "    RAISE NOTICE 'PRE FALHOU: nfe_recebimentos"
  fals_na "NA7 POS sem a ACL" "NEG.na_acl" "      RAISE EXCEPTION 'POS FALHOU: EXECUTE" "      RAISE NOTICE 'POS FALHOU: EXECUTE"
  echo "  → NF aceita: $NAV sabotagens vermelhas, $NAF falhas (de 7)"
  if [ "$NAF" -ne 0 ] || [ "$NAV" -ne 7 ]; then exit 1; fi
fi
# ═══════════════ NF CANCELADA DEPOIS DE CONFERIDA: por cima da do aceite, que passa a ser a base ═══════════════
echo "════ NF CANCELADA — migration real ════"
PA -d tplp -q --single-transaction -f "$ACE" >/dev/null 2>"$TMP/apply.err" || { echo "INFRA: base do aceite não aplicou: $(head -c 300 "$TMP/apply.err")"; exit 1; }
CNC="$(suite_aceite "$CAN" "NC NB $CEN_ACEITE" nc_)"
FNC="$(printf '%s\n' "$CNC" | falhas_de)"
QNC="$(printf '%s\n' "$CNC" | grep -c '^RES|NC\.' || true)"
QCNEG="$(printf '%s\n' "$CNC" | grep -c '^RES|NEG\.nc_' || true)"
printf '%s\n' "$CNC" | grep '^RES|' | awk -F'|' '$3 != "t" {print "  ✗ " $2 " — " $4}'
if [ -n "$FNC" ] || [ "$QNC" -ne "$NESP_NC" ] || [ "$QCNEG" -ne 3 ]; then
  echo "✗ NF CANCELADA NÃO-VERDE (falhas: [$FNC] · NC: $QNC de $NESP_NC · guardas: $QCNEG de 3)"
  exit 1
fi
echo "  → NF cancelada: controle verde, $(printf '%s\n' "$CNC" | grep -c '^RES|' || true) asserts ($QNC do cenário, $QCNEG guardas, o resto dos cenários com NF)"
if [ "$MODO" = falsificar ]; then
  NAF=0; NAV=0; BASE_NA="$CAN"; CENS_NA="NC NB"; NEG_NA=nc_
  K="        WHEN nr.cancelada_encerrada_em IS NOT NULL THEN 'nf_cancelada_apos_conferida'
"
  U="THEN 'nf_unidade_desconhecida'
"
  fals_na "NC1 encerrada some da conta" "NC.item_desconhecido NC.marca_antes_da_unidade NC.marca_antes_do_aceite NC.wp01_desconhecido NC.wp01_motivo_publico" " OR nr.cancelada_encerrada_em IS NOT NULL)" ")"
  fals_na "NC2 marca depois do aceite e da unidade" "NC.marca_antes_da_unidade NC.marca_antes_do_aceite" "$K" "" "$U" "$U$K"
  fals_na "NC3 encerrada que credita os litros" "NC.item_desconhecido NC.marca_antes_da_unidade NC.marca_antes_do_aceite" "CASE WHEN d.motivo IS NULL THEN" "CASE WHEN d.motivo IS NULL OR d.motivo = 'nf_cancelada_apos_conferida' THEN"
  fals_na "NC4 toda descartada entra" "NC.descartada_sem_marca_fora" "(nr.status IS DISTINCT FROM 'descartado' OR nr.cancelada_encerrada_em IS NOT NULL)" "(true)"
  fals_na "NC5 PRE sem a régua do corpo" "NEG.nc_corpo" "    RAISE EXCEPTION 'PRE FALHOU: corpo vivo" "    RAISE NOTICE 'PRE FALHOU: corpo vivo"
  fals_na "NC6 POS sem a coluna" "NEG.nc_coluna" "    RAISE EXCEPTION 'POS FALHOU: nfe_recebimentos" "    RAISE NOTICE 'POS FALHOU: nfe_recebimentos"
  fals_na "NC7 POS sem a ACL" "NEG.nc_acl" "      RAISE EXCEPTION 'POS FALHOU: EXECUTE" "      RAISE NOTICE 'POS FALHOU: EXECUTE"
  echo "  → NF cancelada: $NAV sabotagens vermelhas, $NAF falhas (de 7)"
  if [ "$NAF" -ne 0 ] || [ "$NAV" -ne 7 ]; then exit 1; fi
fi
if [ "${SO_ACEITE:-}" = 1 ]; then echo "✅ NF ACEITA OK — só esta camada (SO_ACEITE=1) · locale=$LOC"; exit 0; fi

# ═════════════════════════════ CONTROLE (migration real) ════════════════════════════
echo "════ CONTROLE — migration real ════"
CTRL="$(suite "$COR" "$A2" "$MIG")"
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
  local nome=$1 esperado=$2 cor=$3 a2=$4 mig=$5 got
  # FALS_SO (regex sobre o nome) roda só parte das sabotagens — para depurar; a evidência é a rodada completa.
  if [ -n "${FALS_SO:-}" ] && ! [[ $nome =~ $FALS_SO ]]; then return 0; fi
  got="$(suite "$cor" "$a2" "$mig" | falhas_de)"
  if [ "$got" = "$esperado" ]; then
    echo "  ✓ $nome: vermelho EXATO [$got]"
    VERM=$((VERM + 1))
  else
    echo "  ✗ $nome: esperado [$esperado], veio [$got]"
    FALSOS=$((FALSOS + 1))
  fi
}
falsC() { fals "$1" "$2" "$3" "$A2" "$MIG"; }    # sabotagem na corretiva
falsA() { fals "$1" "$2" "$COR" "$3" "$MIG"; }    # sabotagem na A2
falsM() { fals "$1" "$2" "$COR" "$A2" "$3"; }     # sabotagem nos P2s (a migration sob prova)
# Trocas exatas: cada âncora tem de existir o nº de vezes dito (padrão 1) e o novo tem de diferir; senão a sabotagem
# aborta (no-op).
TROCA='import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src).read()
args = sys.argv[3:]
for i in range(0, len(args), 3):
    a, b, n = args[i], args[i + 1], int(args[i + 2])
    assert a != b, ("troca sem efeito", a[:80])
    assert s.count(a) == n, ("ancora", s.count(a), n, a[:80])
    s = s.replace(a, b)
open(dst, "w").write(s)'
# A régua de md5 da PÓS (corpo vivo = este) recusaria todo corpo sabotado da A2 e dos P2s: ela sai dessas sabotagens
# (é guarda de DEPLOY, provada pelo controle; a sabotagem prova o comportamento). A da corretiva não confere corpo.
DESARMA_A2=("  IF md5(r.prosrc) IS DISTINCT FROM 'd16fc9b3a8e2816457b214c730a9a535' THEN" "  IF false THEN" 1)
DESARMA_M=("    IF md5(v.prosrc) IS DISTINCT FROM r.md5 THEN" "    IF false THEN" 1)
# _troca <fonte> <saida> <extra...> -- <âncora> <novo> [...] — cada âncora uma vez.
_troca() {
  local src=$1 out=$2; shift 2
  local args=()
  while [ "$1" != "--" ]; do args+=("$1"); shift; done; shift
  while [ "$#" -ge 2 ]; do args+=("$1" "$2" 1); shift 2; done
  python3 -c "$TROCA" "$src" "$out" "${args[@]}" || { echo "✗ sabotagem no-op ($out)"; exit 1; }
}
trocaC() { local out=$1; shift; _troca "$COR" "$out" -- "$@"; }
trocaA() { local out=$1; shift; _troca "$A2" "$out" "${DESARMA_A2[@]}" -- "$@"; }
trocaM() { local out=$1; shift; _troca "$MIG" "$out" "${DESARMA_M[@]}" -- "$@"; }
# trocan<alvo> <saida> <âncora> <novo> <n> — a âncora aparece exatamente n vezes.
trocanC() { python3 -c "$TROCA" "$COR" "$1" "$2" "$3" "$4" || { echo "✗ sabotagem no-op ($1)"; exit 1; }; }

echo "════ FALSIFICAÇÕES ════"
# Base (20261205110000) + corretiva: as sabotagens trocam texto da CORRETIVA. As duas que miram objeto só da base
# (UNIQUE da recarga e tint_canister_ml) ANEXAM a sabotagem à corretiva (o objeto vivo é o da base).
# base_fn <nome> — o CREATE OR REPLACE de uma função da base, para anexar sabotado.
base_fn() {
  python3 - "$EST_BASE" "$1" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
m = re.search(r'CREATE OR REPLACE FUNCTION public\.' + sys.argv[2] + r'\(.*?AS \$\$.*?\$\$;\n', s, re.S)
assert m, sys.argv[2]
sys.stdout.write(m.group(0))
PY
}

# F1: dedup da recarga desligada de forma que DUPLIQUE de fato (sem UNIQUE, sem a busca prévia, sem ON CONFLICT).
trocaC "$TMP/f1.sql" \
  "CREATE OR REPLACE FUNCTION public.tint_recarga_registrar(p_payload jsonb)" \
  "ALTER TABLE public.tint_recarga DROP CONSTRAINT tint_recarga_client_uuid_key;
CREATE OR REPLACE FUNCTION public.tint_recarga_registrar(p_payload jsonb)" \
  "  SELECT * INTO v_exist FROM public.tint_recarga r WHERE r.client_uuid = v_client;
  IF FOUND THEN" \
  "  SELECT * INTO v_exist FROM public.tint_recarga r WHERE r.client_uuid = v_client;
  IF false THEN" \
  "            v_ml, v_em, v_uid, v_md5, '{}'::jsonb)
    ON CONFLICT (client_uuid) DO NOTHING
    RETURNING id INTO v_id;" \
  "            v_ml, v_em, v_uid, v_md5, '{}'::jsonb)
    RETURNING id INTO v_id;"
falsC "F1 recarga sem deduplicação (reenvio grava de novo)" "R1.canister_610 R1.lacrado_810 R1.outro_conteudo_TC004 R1.reenvio_mesmo_retorno R1.uma_linha_recarga R2.concorrente_lacrado_810 R2.concorrente_mesmo_retorno R2.concorrente_uma_linha R2.segunda_bloqueada" "$TMP/f1.sql"

# F2: sem a projeção do complemento (lacuna interna e ponta viram "zero dosado").
trocaA "$TMP/f2.sql" "        v_desc := tstzmultirange(v_jan) - v_cob;" "        v_desc := '{}'::tstzmultirange;"
falsA "F2 sem projeção do trecho não coberto" "P1.canister_500 P1.projetado_200 P1.total_500 P1.util_350 P2.estado_projetada P2.projetado_500 P3.A_projetado_300 P3.B_projetado_300" "$TMP/f2.sql"

# F3: dose contada mesmo fora da cobertura (soma com a projeção do mesmo trecho).
trocaA "$TMP/f3.sql" "         WHERE v_jan @> ds.data_dosagem AND v_cob @> ds.data_dosagem;" "         WHERE v_jan @> ds.data_dosagem;"
falsA "F3 dose fora da cobertura conta" "P1.canister_500 P1.dosado_1300 P1.lacuna_2d_ok P1.total_500 P1.util_350 P3.A_dosado_1000 P3.B_dosado_1200" "$TMP/f3.sql"

# F4: livro sem TEMPO — todo pedido entra antes de qualquer NF (a NF anterior consome o pedido futuro: o P0-1).
trocaM "$TMP/f4.sql" "    ORDER BY e.em, e.ord, e.chave" "    ORDER BY (e.ord <> 1), e.em, e.ord, e.chave"
falsM "F4 NF casa com pedido enviado DEPOIS dela" "L5.chegou_aceito L5.contado_1620 L5.pedido_segue_a_caminho OV.avulsa_interna_menos_810" "$TMP/f4.sql"

# F5: NF que chega depois de uma confirmação sem NF não é absorvida (a lata confirmada entra de novo).
trocaM "$TMP/f5.sql" \
  "        EXIT WHEN v_n - v_abs <= 0;" "        EXIT WHEN true;" \
  "      v_take := least(v_orfao, v_n - v_abs);" "      v_take := 0;"
falsM "F5 sem absorção da NF de lata já confirmada" "BP.wp08_a_caminho_810 BP.wp08_posicao_1620 BP.wp69_avulsa_interna_menos_810 H1.ambiguo_0 H1.avulsa_0 K1.offline_posicao_1620 K2.incorporado_uma_vez L4.nf_absorvida_entradas_0 L4.posicao_wp01_3240 L5.posicao_1620 L5.total_1620 L6.posicao_3240 L6.total_3240 OV.avulsa_interna_menos_810" "$TMP/f5.sql"

# F6: confirmação alocada sem prioridade das NFs pendentes (tudo vira pedido sem NF).
trocanC "$TMP/f6.sql" "FILTER (WHERE l.tipo = 'nf' AND l.pendente_ml > 0)" "FILTER (WHERE false)" 2
falsC "F6 chegou sem alocar às NFs pendentes" "CV.chegou_pedido_0 CV.vista_na_nf_810 K2.vista_na_nf_810 L3.depois_a_caminho_0 L3.nf_seguinte_a_caminho_0 L3.nf_seguinte_entra L3.vista_aloca_na_nf OV.avulsa_interna_menos_810 OV.vista_na_nf_de_b_810 VF.vista_810" "$TMP/f6.sql"

# F7: volume morto subtraído inteiro (mesmo com o canister abaixo dele). O1/O2 não mordem: com a posição lida como
# o motor lê o estado ('negativo' = 0), a posição sabotada coincide com a esperada.
trocaA "$TMP/f7.sql" "      indisponivel_ml := indisponivel_ml + least(COALESCE(v_morto, 0), greatest(v_can, 0));" \
                    "      indisponivel_ml := indisponivel_ml + COALESCE(v_morto, 0);"
falsA "F7 volume morto sem o min com o líquido presente" "BP.wp08_posicao_1620 CV.posicao_810 CV.vista_posicao_810 DD.posicao_800 DT.posicao_550 G2.indisponivel_liquido_presente G2.util_810 G2.vazio_indisponivel_0 G2.vazio_util_810 H1.posicao_810 K1.offline_leitura_entre_810 K1.offline_leitura_entre_util_810 K1.offline_posicao_1620 K2.posicao_810 K3.posicao_1620 L1.posicao_2430 L2.posicao_3240 L3.posicao_1620 L4.contagem_40d_vencida L4.posicao_wp01_3240 L5.posicao_1620 L6.posicao_3240 L7.posicao_2430 M1.posicao_1620 MV.indisponivel_150 MV.posicao_660 OV.posicao_1620 RC.antes_do_reparo_810 RC.posicao_810 TR.posicao_1810 VF.leitura_entre_810 VF.posicao_810" "$TMP/f7.sql"

# F8: leitura acima da faixa EXTRAPOLADA pelo último trecho (número, não NULL): 201 mm → 2.010 ml aceito.
#     tint_canister_ml é da base: a versão sabotada vai ANEXADA à corretiva.
base_fn tint_canister_ml > "$TMP/f8.base.sql"
python3 -c "$TROCA" "$TMP/f8.base.sql" "$TMP/f8.fn.sql" \
  "   WHERE p.conversao_id = v_conv.id AND p.altura_mm <= p_altura_mm
   ORDER BY p.altura_mm DESC LIMIT 1;" \
  "   WHERE p.conversao_id = v_conv.id AND p.altura_mm <= p_altura_mm
     AND p.altura_mm < (SELECT max(p2.altura_mm) FROM public.tint_canister_conversao_ponto p2 WHERE p2.conversao_id = v_conv.id)
   ORDER BY p.altura_mm DESC LIMIT 1;" 1 \
  "   WHERE p.conversao_id = v_conv.id AND p.altura_mm >= p_altura_mm
   ORDER BY p.altura_mm ASC LIMIT 1;" \
  "   WHERE p.conversao_id = v_conv.id
     AND p.altura_mm >= least(p_altura_mm, (SELECT max(p2.altura_mm) FROM public.tint_canister_conversao_ponto p2 WHERE p2.conversao_id = v_conv.id))
   ORDER BY p.altura_mm ASC LIMIT 1;" 1
if cmp -s "$TMP/f8.base.sql" "$TMP/f8.fn.sql"; then echo "✗ sabotagem no-op"; exit 1; fi
cat "$MIG" "$TMP/f8.fn.sql" > "$TMP/f8.sql"
falsM "F8 leitura fora da tabela extrapolada" "C1.contagem_fora_TC001 C1.fora_da_tabela_TC001 C1.recusa_nao_grava" "$TMP/f8.sql"

# F9: pedido vencido fora do limite do "chegou" (o P0-2: a lata presente não é confirmável).
trocaC "$TMP/f9.sql" "    v_limite := v_caminho + v_vencido;" "    v_limite := v_caminho;"
falsC "F9 pedido vencido não confirmável" "L6.posicao_3240 L6.sem_resposta_TC003 L6.total_3240 L6.vencido_confirmavel" "$TMP/f9.sql"

# F10: PO do Omie convertido pela embalagem (o P0-3: litros × 3.240).
trocaM "$TMP/f10.sql" "           i.contribuicao * 1000" "           i.contribuicao * cat.ml_por_embalagem"
falsM "F10 PO manual convertido 2×" "O1.desempate_run_id_2430 O1.entre_incompleto_e_sucessor_3240 O1.posicao_2430 O1.retrato_1_6480 O1.ultimo_completo_em_litros_3240 O2.a_caminho_3240 O2.posicao_3240 OV.EXEC" "$TMP/f10.sql"

# F11: empate de retrato desfeito ao contrário (escolha não determinística vira a errada).
trocaM "$TMP/f11.sql" "     ORDER BY r.concluido_em DESC, r.run_id DESC" "     ORDER BY r.concluido_em DESC, r.run_id ASC"
falsM "F11 desempate do retrato invertido" "O1.desempate_run_id_2430 O1.posicao_2430" "$TMP/f11.sql"

# F12: divergência de recebimento ignorada (o P0-4: a faturada vira físico).
trocaC "$TMP/f12.sql" \
  "        WHEN i.status_item = 'divergencia' OR i.observacao_divergencia IS NOT NULL THEN 'nf_recebida_diverge'" \
  "        WHEN false THEN 'nf_recebida_diverge'" \
  "        WHEN i.status_item = 'conferido'
             AND" \
  "        WHEN false
             AND"
falsC "F12 divergência de recebimento ignorada" "D1.conferido_diverge_desconhecido D1.motivo_diverge D1.observacao_desconhecido D3.motivo_diverge D3.unidade_ambigua_desconhecido" "$TMP/f12.sql"

# F13: sem a trava por empresa (duas contagens leem o mesmo a caminho antes do commit).
trocaC "$TMP/f13.sql" "  PERFORM pg_advisory_xact_lock(hashtextextended('tint_contagem|' || v_empresa, 0));" "  NULL;"
falsC "F13 contagens sem serialização" "K1.segunda_bloqueada_na_trava K1.segunda_recusada_TC003 K1.uma_confirmacao" "$TMP/f13.sql"

# F14: limite só com as contagens até o próprio instante (offline fora de ordem confirma 2×).
trocaC "$TMP/f14.sql" "(v_empresa, v_wp, v_h, v_em, 'infinity'::timestamptz)" "(v_empresa, v_wp, v_h, v_em, NULL)"
falsC "F14 limite sem as contagens posteriores já gravadas" "K1.offline_posicao_1620 K1.offline_uma_confirmacao" "$TMP/f14.sql"

# F15: a repromoção da preparação filtra a dose (o passado some quando o run_criado_em muda).
trocaM "$TMP/f15.sql" "     AND least(p.data_dosagem, mx.data_min) <= p_ate" \
                     "     AND least(p.data_dosagem, mx.data_min) <= p_ate AND p.run_criado_em <= p_ate"
falsM "F15 dose filtrada pela repromoção" "DD.dosado_200 DD.dose_datada_na_janela DD.posicao_800 DD.sobra_800 DD.total_800 P3.A_dosado_1000 P3.A_projetado_300" "$TMP/f15.sql"

# F16: sem a absorção ambígua (a lata da contagem entra de novo pela NF).
trocaM "$TMP/f16.sql" "        v_amb := v_livre;" "        v_amb := 0;"
falsM "F16 NF já contada entra de novo" "CV.posicao_810 CV.total_810 L7.alerta_absorvida L7.posicao_2430 L7.total_2430 M1.alerta_absorvida M1.posicao_1620 M1.total_1620 RC.posicao_810 RC.total_810 VF.leitura_entre_810" "$TMP/f16.sql"

# F17: janela de origem construída direto (fronteira invertida e origem futura derrubando a leitura).
trocaA "$TMP/f17.sql" \
  "      IF v_hi < v_lo THEN
        v_jan := 'empty'::tstzrange;
      ELSE
        v_jan := tstzrange(v_lo, v_hi,
                           CASE WHEN v_or.ativa_desde > v_liv.ultima_contagem_em THEN '[' ELSE '(' END
                           || CASE WHEN v_or.desativada_em IS NOT NULL AND v_or.desativada_em <= p_agora THEN ')' ELSE ']' END);
      END IF;" \
  "      v_jan := tstzrange(v_lo, v_hi, '(]');"
falsA "F17 janela de origem sem guarda" "G3.EXEC G3.dose_na_ativacao_conta G3.total_900" "$TMP/f17.sql"

# ── Uma por achado do Codex retroativo ──
# C1: P0-1 — a absorção ambígua de volta só para a avulsa (a NF casada cadastrada depois entra de novo).
trocaM "$TMP/c1.sql" "        v_amb := v_livre;" "        v_amb := greatest(least(v_av, v_livre), 0);"
falsM "C1 absorção ambígua só da avulsa" "M1.alerta_absorvida M1.posicao_1620 M1.total_1620" "$TMP/c1.sql"

# C2: PO manual datado pelo 1º retrato que o viu (a NF dele fica avulsa e o PO aberto: 2× a caminho).
trocaM "$TMP/c2.sql" "           COALESCE(ant.em, '-infinity'::timestamptz)," "           prim.em,"
falsM "C2 PO manual datado pelo 1º retrato" "O2.a_caminho_3240 O2.posicao_3240 O2.sem_retrato_anterior_810 O3.a_caminho_810 O3.posicao_810" "$TMP/c2.sql"

# C3a: a NF conhecida (e ordenada) pelo cabeçalho (o reparo retrodata o item).
trocaC "$TMP/c3a.sql" "         greatest(nr.created_at, i.created_at)," "         nr.created_at,"
falsC "C3a NF conhecida pelo cabeçalho" "RC.posicao_810 RC.total_810" "$TMP/c3a.sql"

# C3b: o FILTRO pelo cabeçalho, com a data do item na ordenação (o item aparece antes de existir). A 3ª ocorrência é o
#      fallback do horizonte para NF sem data de emissão (o cenário não a tem).
trocaC "$TMP/c3b.sql" "     AND greatest(nr.created_at, i.created_at) <= p_agora" "     AND nr.created_at <= p_agora"
falsC "C3b NF filtrada pelo cabeçalho" "RC.antes_do_reparo_810" "$TMP/c3b.sql"

# C4a: 'em_conferencia' com 0 escaneado aceita a faturada.
trocaC "$TMP/c4a.sql" "(i.status_item IS DISTINCT FROM 'pendente' OR i.quantidade_conferida" "(i.quantidade_conferida"
falsC "C4a em_conferencia sem escaneado vira faturada" "D2.em_conferencia_zero_desconhecido" "$TMP/c4a.sql"

# C4b: 'pendente' com unidades escaneadas aceita a faturada.
trocaC "$TMP/c4b.sql" "'pendente' OR i.quantidade_conferida IS DISTINCT FROM 0
" "'pendente'
"
falsC "C4b pendente com escaneado vira faturada" "D2.escaneado_desconhecido" "$TMP/c4b.sql"

# C4c: o lote escaneado sem o UPDATE do item não conta (3º Codex).
trocaC "$TMP/c4c.sql" "
                  OR EXISTS (SELECT 1 FROM public.nfe_lotes_escaneados le WHERE le.nfe_recebimento_item_id = i.id))" ")"
falsC "C4c lote escaneado ignorado" "D2.lote_escaneado_desconhecido" "$TMP/c4c.sql"

# C5a: o volume morto da origem ativada depois não é buscado na tabela de conversão (camada 1).
trocaA "$TMP/c5a.sql" "           AND cv.vigente_desde <= p_agora
         ORDER BY (cv.tint_corante_id IS NULL), cv.vigente_desde DESC, cv.versao DESC" \
  "           AND cv.vigente_desde <= p_agora AND false
         ORDER BY (cv.tint_corante_id IS NULL), cv.vigente_desde DESC, cv.versao DESC"
falsA "C5a morto da origem nova não buscado" "MV.estado_ok MV.indisponivel_150 MV.posicao_660" "$TMP/c5a.sql"

# C5b: volume morto ausente vira zero, sem `desconhecido` (camada 2).
trocaA "$TMP/c5b.sql" "      IF v_morto IS NULL AND v_can > 0 THEN" "      IF false THEN"
falsA "C5b morto ausente vira zero" "MV.motivo_sem_calibracao MV.sem_calibracao_desconhecido MV.sem_calibracao_util_null" "$TMP/c5b.sql"

# C5c: o canister descartado depois da contagem segue no total.
trocaA "$TMP/c5c.sql" "        v_desc_total := v_desc_total + v_descartado;" "        NULL;"
falsA "C5c descartado segue no total" "DN.total_810 DS.total_810" "$TMP/c5c.sql"

# C6: a linha 'saldo' publica o órfão RESTANTE (a identidade pública não fecha por fora).
trocaM "$TMP/c6.sql" "  orfao_ml := s_orfao;" "  orfao_ml := v_orfao;"
falsM "C6 órfão restante na identidade pública" "H1.atravessou_orfao_810 H1.livro_fecha OV.livro_fecha" "$TMP/c6.sql"

# C7: a parte vista não é limitada pela absorção (a lata confirmada pela NF e pelo pedido entra 2×).
trocaM "$TMP/c7.sql" "      v_conf := least(v_conf, v_n - v_abs);" "      v_conf := least(v_conf, v_n);"
falsM "C7 vista e pedido confirmam a mesma lata" "K2.incorporado_uma_vez K2.parcelas_nao_negativas K2.posicao_810 K3.a_caminho_0 K3.parcelas_nao_negativas K3.posicao_1620 OV.a_caminho_0 OV.parcelas_nao_negativas OV.posicao_1620" "$TMP/c7.sql"

# C8: a leitura no instante só com as contagens até ele (a offline posterior não baixa o a caminho histórico).
trocaC "$TMP/c8.sql" "horizonte, p_agora, 'infinity'::timestamptz) l" "horizonte, p_agora) l" \
  "ultima_contagem_em,
                                          'infinity'::timestamptz) l" "ultima_contagem_em) l"
falsC "C8 leitura histórica sem as contagens posteriores" "K1.offline_leitura_entre_810 K1.offline_leitura_entre_a_caminho_0" "$TMP/c8.sql"

# C9: a RPC pergunta pelo a caminho com TODAS as contagens (recusaria a offline anterior).
trocaC "$TMP/c9.sql" "      FROM public.tint_entrada_wp_livro(v_empresa, v_wp, v_h, v_em) l WHERE l.tipo = 'saldo';" \
                    "      FROM public.tint_entrada_wp_livro(v_empresa, v_wp, v_h, v_em, 'infinity'::timestamptz) l WHERE l.tipo = 'saldo';"
falsC "C9 limite do chegou com contagens futuras" "K1.offline_anterior_aceita K1.offline_leitura_entre_810 K1.offline_leitura_entre_util_810" "$TMP/c9.sql"

# C10a: a dose atual vence o máximo já visto (a edição reescreve o passado) (camada 1).
trocaM "$TMP/c10a.sql" "         greatest(COALESCE(cur.ml, 0), COALESCE(mx.qtd_ml_max, 0))" "         COALESCE(cur.ml, 0)"
falsM "C10a dose atual vence o máximo" "DE.dosado_300 DE.posicao_550 DE.total_700 DT.dosado_300 DT.dose_editada_200 DT.posicao_550 DT.total_700" "$TMP/c10a.sql"

# C10b: o gatilho não grava o máximo (camada 2).
trocaC "$TMP/c10b.sql" "  FOR EACH ROW WHEN (NEW.tint_corante_id IS NOT NULL)" "  FOR EACH ROW WHEN (false)"
falsC "C10b gatilho da dose máxima desligado" "DD.dosado_200 DD.dose_datada_na_janela DD.posicao_800 DD.sobra_800 DD.total_800 DE.dosado_300 DE.posicao_550 DE.total_700" "$TMP/c10b.sql"

# C11: o regex de fuso antigo (a data sem hora passa, '-18' parece offset).
trocanC "$TMP/c11.sql" "        !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)\$' THEN" \
                      "        !~ '(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)\$' THEN" 2
falsC "C11 regex de fuso aceita só a data" "C1.contagem_so_data_TC003 C1.recarga_so_data_TC003 C1.recusa_nao_grava" "$TMP/c11.sql"

# C8a: só a ponta p_agora da leitura sem as contagens posteriores (a lata vira "a caminho" com a mesma posição).
trocaC "$TMP/c8a.sql" "horizonte, p_agora, 'infinity'::timestamptz) l" "horizonte, p_agora) l"
falsC "C8a leitura histórica sem as posteriores só na ponta p_agora" "K1.offline_leitura_entre_a_caminho_0 K1.offline_leitura_entre_util_810" "$TMP/c8a.sql"

# ── Uma por achado do 3º Codex ──
# H1: só a absorção pelo ÓRFÃO desligada (a NF vira avulsa + ambígua; a posição e a identidade fechavam igual).
trocaM "$TMP/h1.sql" "      v_take := least(v_orfao, v_n - v_abs);" "      v_take := 0;"
falsM "H1 sem absorção pelo órfão" "H1.ambiguo_0 H1.avulsa_0 OV.avulsa_interna_menos_810" "$TMP/h1.sql"

# C12: a nota casa com pedido só pela parte NÃO absorvida (o pedido B fica aberto com as duas latas na loja). Nos P2s o
#      casamento é em duas passadas; a 1ª (a parte absorvida) passa a não casar nada.
trocaM "$TMP/c12.sql" "      v_q := v_abs;" "      v_q := 0;"
falsM "C12 absorção devolve o pedido" "BP.wp01_sem_emissao_a_caminho_0 BP.wp02_mesmo_dia_a_caminho_0 BP.wp69_ambigua_a_caminho_0 BP.wp69_avulsa_interna_menos_810 OV.a_caminho_0 OV.avulsa_interna_menos_810 OV.posicao_1620" "$TMP/c12.sql"

# C13: a vista de contagem posterior a p_ate credita a NF (entra em dobro na leitura histórica).
trocaM "$TMP/c13.sql" "         AND tc.empresa = p_empresa AND tc.contado_em <= p_ate;" "         AND tc.empresa = p_empresa AND tc.contado_em <= v_cont_ate;"
falsM "C13 vista futura credita" "VF.leitura_entre_810 VF.leitura_entre_total_810" "$TMP/c13.sql"

# C14: destino NULL vira transferido (o líquido descartado vai para a sobra).
trocaA "$TMP/c14.sql" "        IF v_or.destino_canister = 'transferido' THEN" "        IF v_or.destino_canister IS DISTINCT FROM 'descartado' THEN"
falsA "C14 destino NULL transferido" "DN.estado_desconhecido DN.sobra_0 DN.total_810" "$TMP/c14.sql"

# C15: PO manual datado pela CONCLUSÃO do retrato anterior (a NF nascida durante a varredura fica avulsa).
trocaM "$TMP/c15.sql" "        SELECT rp.iniciado_em AS em" "        SELECT rp.concluido_em AS em"
falsM "C15 PO manual pela conclusão do retrato anterior" "O3.a_caminho_810 O3.posicao_810" "$TMP/c15.sql"

# C16: sem a folga de visibilidade (a contagem que não pôde ver a NF ainda não comitada a soma de novo).
trocaM "$TMP/c16.sql" "  c_folga constant interval := interval '15 minutes';" "  c_folga constant interval := interval '0 minutes';"
falsM "C16 sem folga de visibilidade" "CV.posicao_810 CV.total_810" "$TMP/c16.sql"

# C18: conferido aceito pela igualdade em LITROS (81 = 81 L com 100 QT faturadas).
trocaC "$TMP/c18.sql" "        WHEN i.status_item = 'conferido'
             AND (i.quantidade_conferida * cat.ml_por_embalagem)" "        WHEN i.status_item = 'conferido'
             AND i.quantidade_conferida::numeric IS DISTINCT FROM i.quantidade_nfe
             AND (i.quantidade_conferida * cat.ml_por_embalagem)"
falsC "C18 conferido aceito em litros" "D3.motivo_diverge D3.unidade_ambigua_desconhecido" "$TMP/c18.sql"

# C19: descarte depois da contagem segue calculando (a recarga omitida some: 810 úteis para 0).
trocaA "$TMP/c19.sql" "          v_desconhecido := true;
        END IF;
        v_can := v_can - v_fim;" "        END IF;
        v_can := v_can - v_fim;"
falsA "C19 descarte sem desconhecido" "DN.estado_desconhecido DS.estado_desconhecido DS.recarga_omitida_desconhecido" "$TMP/c19.sql"

# C20: a dose datada só pela data ATUAL do cabeçalho (a redatada para antes da contagem some).
trocaM "$TMP/c20.sql" "  SELECT COALESCE((SELECT max(v.d) FROM unnest(ARRAY[p.data_dosagem, mx.data_max, mx.data_min]) v(d)
                    WHERE v.d >= p_desde AND v.d <= p_ate),
                  least(greatest(p.data_dosagem, mx.data_max), p_ate))," "  SELECT p.data_dosagem," \
  "     AND greatest(p.data_dosagem, mx.data_max) >= p_desde      -- greatest/least ignoram o NULL de quem não tem máximo
     AND least(p.data_dosagem, mx.data_min) <= p_ate" "     AND p.data_dosagem >= p_desde AND p.data_dosagem <= p_ate"
falsM "C20 dose pela data atual do cabeçalho" "DD.dosado_200 DD.dose_datada_na_janela DD.posicao_800 DD.sobra_800 DD.total_800 DT.dosado_300 DT.dose_redatada_conta DT.posicao_550 DT.total_700" "$TMP/c20.sql"

# C21a: sem a semente (camada 1: a PÓS recusa — o template tem doses anteriores à corretiva).
SEMENTE_A=" WHERE c.tint_corante_id IS NOT NULL
 GROUP BY c.account, c.store_code, c.preparacao_id, c.tint_corante_id
HAVING"
SEMENTE_B=" WHERE false
 GROUP BY c.account, c.store_code, c.preparacao_id, c.tint_corante_id
HAVING"
trocaC "$TMP/c21a.sql" "$SEMENTE_A" "$SEMENTE_B"
falsC "C21a sem semente (a PÓS pega)" "APPLY" "$TMP/c21a.sql"

# C21b: sem a semente E sem a conferência da PÓS (camada 2: o cenário pega).
trocaC "$TMP/c21b.sql" "$SEMENTE_A" "$SEMENTE_B" \
  "  IF v_n > 0 THEN
    RAISE EXCEPTION 'PÓS: % (preparação, WP) sem dose máxima" "  IF false THEN
    RAISE EXCEPTION 'PÓS: % (preparação, WP) sem dose máxima"
falsC "C21b sem semente nem PÓS" "DT.dosado_300 DT.dose_editada_200 DT.dose_redatada_conta DT.posicao_550 DT.total_700" "$TMP/c21b.sql"

# C22: as NFs que recebem o "chegou" escolhidas DEPOIS de gravar o próprio item (a contagem torna ambígua a NF que
#      acabou de ver e a vista vira zero).
python3 - "$COR" "$TMP/c22.sql" <<'PY'
import sys
s = open(sys.argv[1]).read()
ini = "    SELECT max(l.pendente_ml + l.aberto_ml) FILTER (WHERE l.tipo = 'saldo'),"
fim = "    v_aloca := least(v_chegou, COALESCE(v_limite_todas, 0));\n"
assert s.count(ini) == 1 and s.count(fim) == 1
i = s.index(ini); j = s.index(fim) + len(fim)
blk = s[i:j]; s = s[:i] + s[j:]
alvo = "    -- Aloca o \"chegou\":"
assert s.count(alvo) == 1
s = s.replace(alvo, blk + alvo)
open(sys.argv[2], "w").write(s)
PY
if cmp -s "$COR" "$TMP/c22.sql"; then echo "✗ sabotagem no-op"; exit 1; fi
falsC "C22 alocação depois de gravar o item" "CV.vista_na_nf_810" "$TMP/c22.sql"

# C5d: o canister transferido não chega à sobra (G3 tem saldo negativo e não vê).
trocaA "$TMP/c5d.sql" "        v_transf_total := v_transf_total + v_transferido;" "        NULL;"
falsA "C5d transferido não vai para a sobra" "DD.sobra_800 TR.sobra_1000" "$TMP/c5d.sql"

# ── Uma por P2 do Fable sobre a corretiva (20261207090000), cada uma na camada dela ──
# BP1: P2-2 desligado — a parte absorvida fecha pedido enviado depois do dia da emissão (B some do a caminho).
trocaM "$TMP/bp1.sql" "        CONTINUE WHEN v_ped_em[v_i] >= v_emissao_fim;
" ""
falsM "BP1 nota absorvida fecha pedido posterior à emissão" "BP.wp08_a_caminho_810 BP.wp08_posicao_1620" "$TMP/bp1.sql"

# BP2: emissão desconhecida passa a não casar com pedido nenhum (antes casava com todos).
trocaM "$TMP/bp2.sql" "THEN v_ev.emitida_em + interval '24 hours' ELSE 'infinity'::timestamptz END;" \
                      "THEN v_ev.emitida_em + interval '24 hours' ELSE '-infinity'::timestamptz END;"
falsM "BP2 emissão desconhecida não casa" "BP.wp01_sem_emissao_a_caminho_0" "$TMP/bp2.sql"

# BP3: o limite vira o INÍCIO do dia da emissão (o pedido do próprio dia deixa de ser da nota).
trocaM "$TMP/bp3.sql" "THEN v_ev.emitida_em + interval '24 hours' ELSE" "THEN v_ev.emitida_em ELSE"
falsM "BP3 pedido do dia da emissão inelegível" "BP.wp02_mesmo_dia_a_caminho_0 OV.a_caminho_0 OV.avulsa_interna_menos_810 OV.posicao_1620" "$TMP/bp3.sql"

# DD1: P2-1 desligado — a dose volta a ser datada pelo clamp em p_ate (cai na borda aberta da desativação).
trocaM "$TMP/dd1.sql" "  SELECT COALESCE((SELECT max(v.d) FROM unnest(ARRAY[p.data_dosagem, mx.data_max, mx.data_min]) v(d)
                    WHERE v.d >= p_desde AND v.d <= p_ate),
                  least(greatest(p.data_dosagem, mx.data_max), p_ate))," \
  "  SELECT least(greatest(p.data_dosagem, mx.data_max), p_ate),"
falsM "DD1 dose datada pelo clamp na borda" "DD.dosado_200 DD.dose_datada_na_janela DD.posicao_800 DD.sobra_800 DD.total_800" "$TMP/dd1.sql"

# DD2: a menor data vista fora dos candidatos (a dose dosada antes e redatada para depois some de novo).
trocaM "$TMP/dd2.sql" "unnest(ARRAY[p.data_dosagem, mx.data_max, mx.data_min])" "unnest(ARRAY[p.data_dosagem, mx.data_max])"
falsM "DD2 sem a menor data vista" "DD.dosado_200 DD.dose_datada_na_janela DD.posicao_800 DD.sobra_800 DD.total_800" "$TMP/dd2.sql"

# O4: P2-5 desligado — o 1º retrato volta a casar pela identidade da linha (id_item, ou a sequência se NULL).
trocaM "$TMP/o4.sql" "           AND i0.sku_codigo_omie = i.sku_codigo_omie) prim" \
  "           AND i0.id_item IS NOT DISTINCT FROM i.id_item
           AND (i.id_item IS NOT NULL OR i0.seq_item = i.seq_item)) prim"
falsM "O4 PO datado pela identidade da linha" "O4.id_para_null_a_caminho_810 O4.null_para_id_a_caminho_810 O4.null_para_id_posicao_810" "$TMP/o4.sql"

# W1: P2-3 desligado — o wrapper público expõe a avulsa líquida crua (a PÓS não vê: o template não tem NF).
trocaM "$TMP/w1.sql" ", i.nf_ml, greatest(i.avulsa_ml, 0::numeric)," ", i.nf_ml, i.avulsa_ml,"
falsM "W1 wrapper expõe a avulsa crua" "BP.publica_grampeada OV.publica_grampeada" "$TMP/w1.sql"

# PA: P2-4 — o wrapper quebra em RUNTIME (CREATE passa: PL/pgSQL é late-bound); a PÓS o executa e recusa o apply.
trocaM "$TMP/pa.sql" "         i.inconsistente
    FROM public.tint_entrada_wp_em_interno" "         i.coluna_que_nao_existe
    FROM public.tint_entrada_wp_em_interno"
falsM "PA wrapper quebrado em runtime (a PÓS executa)" "APPLY3" "$TMP/pa.sql"

# PC: P2-4 — o livro quebra só no ramo da CONTAGEM; com 0 contagens (prod) ele nunca roda. A PÓS semeia uma e pega.
trocaM "$TMP/pc.sql" "      s_x := s_x + v_x;" "      s_x := s_x + v_x + v_nao_existe;"
falsM "PC livro quebrado só com contagem (a PÓS semeia uma)" "APPLY3" "$TMP/pc.sql"

# PE: P2-4 — o cenário da PÓS não é desfeito (a contagem sintética ficaria na prod); a PÓS confere e recusa.
trocaM "$TMP/pe.sql" "    RAISE EXCEPTION USING ERRCODE = 'TPOS0', MESSAGE = 'PÓS: desfaz o cenário de contagem';
" ""
falsM "PE cenário da PÓS não desfeito" "APPLY3" "$TMP/pe.sql"

# NP / NA: P2-2 do parecer APLICAR — a PRE desarmada aplica por cima de corpo estranho; a checagem de ACL da PÓS
# desarmada aceita o EXECUTE do anon no wrapper. Só as negativas ficam vermelhas.
trocaM "$TMP/np.sql" "    IF v_vivo IS NULL OR v_vivo NOT IN (r.prod, r.este) THEN" "    IF false THEN"
falsM "NP PRE desarmada" "NEG.pre" "$TMP/np.sql"
trocaM "$TMP/na.sql" "      IF has_function_privilege(v_r, r.f, 'EXECUTE') IS DISTINCT FROM (r.definer AND v_r <> 'anon') THEN" "      IF false THEN"
falsM "NA ACL da PÓS desarmada" "NEG.acl" "$TMP/na.sql"

NFALS=60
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
