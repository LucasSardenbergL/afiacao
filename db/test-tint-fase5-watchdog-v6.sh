#!/usr/bin/env bash
# ═════════════════════════════════════════════════════════════════════════════════════════════
#  PROVA PG17 — tint_watchdog_fase5_check() v6 (20261104020000) + v6.1 (20261104040000)
#               + v6.2 (20261211130000, o S2 ignora cor CK) [money-path]
#  bash db/test-tint-fase5-watchdog-v6.sh > log 2>&1; echo "exit=$?"     (modo normal)
#  bash db/test-tint-fase5-watchdog-v6.sh --falsificar > log 2>&1; echo "exit=$?"
#  (NÃO pipe pra tail — engole o exit≠0.)
#
#  Derivada de db/test-tint-fase5-watchdog-v5.sh (que segue provando a v5). A v6 só muda CUSTO: o
#  ciclo lê 4 índices parciais em vez de varrer tint_formulas, tint_formula_itens e o staging, e o
#  S1 sai pelo COMPLEMENTO (as ativas inválidas). A v6.1 só troca o JOIN dos ramos de corante ruim/NULL
#  por busca pela PK (prod fazia hash das 490 mil ativas: 16 MB de temp). A suíte roda contra a v6.1,
#  aplicada por cima da v6 como em prod. Desde a v6.2 a suíte roda contra ELA, aplicada por cima
#  da v6.1 (o que muda: a `retirada` do S2 sem cor CK — casos R9/R10/R11). Então:
#  (1) a suíte INTEIRA da v5 roda contra a v6 — mesmo comportamento em S1..S5, série e marcador;
#  (2) PARIDADE: em 11 estados da suíte (saudável, S1, item com corante NULL, S2, S4 nos dois
#      limiares, S5, cor nova, 1.000 fantasmas, a fixture de equivalência e o limiar do S1), o
#      statement do ciclo EXTRAÍDO da migration testada devolve as MESMAS 11 colunas que o da v5;
#  (3) EQUIVALÊNCIA: na fixture de 600 chaves com os 9 estados de corante, o universo `k` e o
#      `sem_preco` EXTRAÍDOS da migration batem com a referência da v4 (o IN e a VIEW REAL);
#  (4) PLANO: com a config da PRÓPRIA função (proconfig), nenhum acesso às três tabelas grandes pode
#      varrê-las inteiras (Seq Scan, ou índice SEM condição fora dos dois parciais e da descida sob
#      Limit). É a forma do plano; o CUSTO em escala de prod está medido na bancada do histórico;
#  (4b) PRE: aplicar a v6 sobre um corpo vivo que não é a v5 nem a v6 ABORTA antes dos builds;
#  (5) --falsificar: controle verde na MESMA invocação, depois cada sabotagem com conjunto EXATO de
#      vermelhos. Ficam de fora as sabotagens em objetos que a v6 não recria (helper v2, UPDATE
#      retroativo, tabela da série): as provas v4/v5 continuam cobrindo-os.
#  Restaurar entre sabotagens aplica a v6 SEM o bloco PRE (a PRE de prod recusa, de propósito,
#  corpo vivo que não seja a v5 ou a v6 — e o vivo ali é o sabotado).
# ═════════════════════════════════════════════════════════════════════════════════════════════
set -euo pipefail

MODO=normal
case "${1:-}" in
  '') ;;
  --falsificar) MODO=falsificar ;;
  *) echo "uso: $0 [--falsificar]"; exit 2 ;;
esac

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17   # consumido pelo db/lib/pg-harness.sh via source
# shellcheck disable=SC1091  # o gate roda sem -x; o helper é versionado ao lado, em db/lib/
. "$REPO_ROOT/db/lib/pg-harness.sh"   # exporta PGBIN — fail-CLOSED
PORT="${PGPORT_TEST:-5486}"
SLUG="tintf5v6"
DATA="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")/data"
RODADA="$(dirname "$DATA")"
# O locale do CLIENTE é parametrizável para rodar a prova nos DOIS (C e pt_BR.UTF-8). As asserções
# casam valores ASCII de caixa fixa, nunca mensagem traduzível.
export LC_ALL="${PROVA_LC_ALL:-C}" LANG="${PROVA_LC_ALL:-C}"
export PGOPTIONS='-c client_min_messages=warning'

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$RODADA"; }
trap cleanup EXIT

"$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
"$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp -c autovacuum=off" -l "$RODADA/pg.log" -w start >/dev/null
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres prove
# Dentro da suíte (EM_SUITE=1), um erro SQL é REGISTRADO como o vermelho ERRO_SQL: no --falsificar a suíte
# roda sem errexit, e um passo que falhasse deixaria os asserts seguintes lendo o estado ANTERIOR e
# passando (challenge Codex v4, P2-7). ERRO_SQL nunca é declarado, então derruba o "conjunto exato".
P()  {
  if ! "$PGBIN/psql" -X -q -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 "$@"; then
    if [ -n "${EM_SUITE:-}" ]; then echo ERRO_SQL >> "$VERM"; fi
    return 1
  fi
}
Pq() { P -tA "$@"; }

MIG1="$REPO_ROOT/supabase/migrations/20260730120000_tint_watchdog_fase5_chave.sql"
MIG2="$REPO_ROOT/supabase/migrations/20261010230000_tint_watchdog_fase5_s2_aviso.sql"
MIG3="$REPO_ROOT/supabase/migrations/20261013120000_tint_watchdog_fase5_s2_persistente.sql"
MIG4="$REPO_ROOT/supabase/migrations/20261013210000_tint_watchdog_fase5_v4_fonte_viva.sql"
MIG5="$REPO_ROOT/supabase/migrations/20261101050000_tint_watchdog_fase5_v5_passada_unica.sql"
MIG6="$REPO_ROOT/supabase/migrations/20261104020000_tint_watchdog_fase5_v6_indices.sql"
MIG61="$REPO_ROOT/supabase/migrations/20261104040000_tint_watchdog_fase5_v6_1_sem_temp.sql"
MIG62="$REPO_ROOT/supabase/migrations/20261211130000_tint_watchdog_fase5_v6_2_sem_ck.sql"
for m in "$MIG1" "$MIG2" "$MIG3" "$MIG4" "$MIG5" "$MIG6" "$MIG61" "$MIG62"; do
  [ -f "$m" ] || { echo "migration não encontrada: $m"; exit 1; }
done

echo "=== setup PG17 :$PORT (LC_ALL=$LC_ALL, modo=$MODO) ==="

# ══ ZONA 1 — pré-requisitos (o que as migrations LEEM mas não criam) ══
P <<'SQL'
CREATE SCHEMA IF NOT EXISTS cron;
CREATE TABLE IF NOT EXISTS cron.job (jobid bigserial, jobname text, schedule text, command text, active boolean DEFAULT true);
CREATE OR REPLACE FUNCTION cron.schedule(p_name text, p_sched text, p_cmd text)
RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v bigint; BEGIN
  DELETE FROM cron.job WHERE jobname = p_name;
  INSERT INTO cron.job (jobname, schedule, command) VALUES (p_name, p_sched, p_cmd) RETURNING jobid INTO v;
  RETURN v;
END $f$;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated; END IF;
END $$;

CREATE TABLE public.omie_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  valor_unitario numeric, ativo boolean, descricao text, codigo text);
CREATE TABLE public.tint_corantes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  omie_product_id uuid, volume_total_ml numeric, ativo boolean DEFAULT true);
CREATE TABLE public.tint_subcolecoes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account text NOT NULL DEFAULT 'oben', id_subcolecao_sayersystem text);
CREATE TABLE public.tint_produtos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text DEFAULT 'oben', cod_produto text);
CREATE TABLE public.tint_bases    (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text DEFAULT 'oben', id_base_sayersystem text);
CREATE TABLE public.tint_formulas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account text NOT NULL DEFAULT 'oben', sku_id uuid, cor_id text, nome_cor text,
  produto_id uuid, base_id uuid,
  preco_final_sayersystem numeric, subcolecao_id uuid, personalizada boolean DEFAULT false,
  updated_at timestamptz DEFAULT now(),
  desativada_em timestamptz, desativada_motivo text);
-- índices de prod com os nomes de lá: sem eles a view correlacionada vira seq scan por chave
CREATE INDEX idx_tint_formulas_busca_cor ON public.tint_formulas USING btree (account, sku_id, cor_id);
CREATE INDEX idx_tint_formulas_ativas ON public.tint_formulas USING btree (account) WHERE desativada_em IS NULL;
CREATE TABLE public.tint_formula_itens (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  formula_id uuid, corante_id uuid, qtd_ml numeric,
  CONSTRAINT tint_formula_itens_formula_id_corante_id_key UNIQUE (formula_id, corante_id));
CREATE INDEX idx_tint_formula_itens_corante ON public.tint_formula_itens USING btree (corante_id);   -- o de prod
CREATE TABLE public.tint_keys_snapshots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), setting_id uuid, account text, store_code text,
  snapshot_id uuid, entity text, generated_at timestamptz, total_chunks int, chunk_index int,
  keys jsonb, created_at timestamptz DEFAULT now(), aplicacao_status text, aplicacao_tentativas int DEFAULT 0,
  aplicacao_erro text, aplicacao_proxima_em timestamptz, aplicado_em timestamptz,
  UNIQUE (snapshot_id, entity, chunk_index));
CREATE TABLE public.tint_staging_formulas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), sync_run_id uuid, account text, store_code text,
  cor_id text, cod_produto text, id_base text, personalizada boolean, created_at timestamptz DEFAULT now());
-- os CHECKs REAIS de prod (os dois vocabulários de severidade são diferentes)
CREATE TABLE public.fin_alertas (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company text NOT NULL, tipo text NOT NULL, severidade text NOT NULL, mensagem text NOT NULL,
  contexto jsonb, criado_em timestamptz NOT NULL DEFAULT now(),
  dismissed_at timestamptz, email_enfileirado_em timestamptz,
  CONSTRAINT fin_alertas_company_check CHECK (company = ANY (ARRAY['oben','colacor','colacor_sc'])),
  CONSTRAINT fin_alertas_severidade_check CHECK (severidade = ANY (ARRAY['info','aviso','critico'])));
CREATE UNIQUE INDEX fin_alertas_unique_ativo ON public.fin_alertas (company, tipo) WHERE dismissed_at IS NULL;
CREATE TABLE public.fornecedor_alerta (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  empresa text, tipo text, severidade text, titulo text, mensagem text, status text,
  criado_em timestamptz DEFAULT now(),
  CONSTRAINT fornecedor_alerta_severidade_check CHECK (severidade = ANY (ARRAY['info','atencao','urgente'])),
  CONSTRAINT fornecedor_alerta_status_check CHECK (status = ANY (ARRAY['pendente_notificacao','notificado','falha_notificacao','ignorado'])));
CREATE TABLE public.sync_state (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entity_type text NOT NULL, account text NOT NULL DEFAULT 'vendas',
  last_sync_at timestamptz, status text DEFAULT 'idle', error_message text,
  metadata jsonb DEFAULT '{}'::jsonb, created_at timestamptz DEFAULT now(), updated_at timestamptz DEFAULT now());
CREATE UNIQUE INDEX sync_state_entity_account_uq ON public.sync_state (entity_type, account);
CREATE OR REPLACE FUNCTION public.tint_watchdog_corante_check() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp'
AS $f$ BEGIN RETURN; END $f$;
SQL

# ── a VIEW REAL, extraída da última migration que a define ──
python3 - "$REPO_ROOT" "$RODADA/view.sql" <<'PY'
import sys, os, re, glob
repo, dst = sys.argv[1], sys.argv[2]
ANCORA = "CREATE OR REPLACE VIEW public.v_tint_formula_canonica"
cands = sorted(f for f in glob.glob(os.path.join(repo, "supabase/migrations/*.sql")) if ANCORA in open(f).read())
if not cands:
    sys.stderr.write("nenhuma migration define a view\n"); sys.exit(3)
s = open(cands[-1]).read(); seg = s[s.index(ANCORA):]; j = seg.index("SELECT")
m = re.search(r";\s*\n", seg[j:])
if not m:
    sys.stderr.write("fim do CREATE VIEW não achado\n"); sys.exit(3)
open(dst, "w").write(seg[: j + m.end()])
sys.stderr.write("view extraída de %s\n" % os.path.basename(cands[-1]))
PY
P -f "$RODADA/view.sql"

# O default privilege do Supabase: toda tabela/função nova nasce com GRANT a anon/authenticated.
P -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated;
      ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated;"

# ══ ZONA 2 — as migrations REAIS, na ordem de prod ══
P -f "$MIG1"; P -f "$MIG2"; P -f "$MIG3"; P -f "$MIG4"; P -f "$MIG5"
# o EFEITO do 20261103222735 (#3576, já em prod: o job fora do horário de loja). A migration inteira
# não roda aqui: a P6 dela lê o corpo real de tint_watchdog_corante_check, que neste harness é stub.
P -c "SELECT cron.schedule('tint-watchdog-fase5-6h', '30 9,21 * * *',
        \$c\$SET statement_timeout = '10min'; SELECT public.tint_watchdog_fase5_check();\$c\$);" >/dev/null
P -f "$MIG6"; P -f "$MIG61"; P -f "$MIG62"
echo "=== migrations aplicadas (v1 + v2 + v3 + v4 + v5 + horário + v6 + v6.1 + v6.2) ==="
# a v6.2 sem a PRE: é como se restaura a real por cima de uma sabotada (ver cabeçalho)
python3 - "$MIG62" "$RODADA/mig6_sem_pre.sql" <<'PY'
import sys
s = open(sys.argv[1]).read(); a = s.index("DO $pre$"); b = s.index("$pre$;", a + 8) + len("$pre$;")
open(sys.argv[2], "w").write(s[:a] + s[b:])
PY

# O statement do ciclo, EXTRAÍDO de uma migration: do WITH ao ") f5;", sem o INTO e com a conta
# literal. É o MESMO texto que a função executa — a paridade e o plano medem o que vai a prod.
extrai_ciclo() {
  python3 - "$1" "$2" <<'PY'
import sys, re
s = open(sys.argv[1]).read()
m = re.search(r"\n  WITH (RECURSIVE )?ref AS MATERIALIZED \(", s)
if not m:
    sys.stderr.write("WITH do ciclo não achado\n"); sys.exit(3)
a = m.start() + 1; b = s.index(") f5;", a) + len(") f5;")
st, n = re.subn(r"\n    INTO v_snap_id, v_snap_rec, v_ret_fonte,\n         v_s1, v_s2, v_s2_bruto, v_universo,\n"
                r"         v_fant, v_fant_vend, v_fant_fonte, v_cor_nova", "", s[a:b])
if n != 1 or "v_s1" in st:
    sys.stderr.write("INTO do ciclo não achado\n"); sys.exit(3)
open(sys.argv[2], "w").write(st.replace("v_conta", "'oben'") + "\n")
PY
}
extrai_ciclo "$MIG5" "$RODADA/ciclo_v5.sql"

# ══ ZONA 2b — o banco de ESCALA do PL1 ══
# O plano de uma fixture de ~2.500 fórmulas não é o de prod: com tabela minúscula o planner acha o
# heap barato e troca o index-only por heap fetch. O PL1 mede num banco à parte, ~5% da escala de
# prod (03/11: 1 M fórmulas, 3,5 M itens, staging inchado, VM 100%), com os índices de prod e os da
# v6 EXTRAÍDOS da migration (o bloco entre "-- ÍNDICES do ciclo" e o CREATE FUNCTION).
"$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres escala
PE() { "$PGBIN/psql" -X -q -p "$PORT" -h /tmp -U postgres -d escala -v ON_ERROR_STOP=1 "$@"; }
# os parâmetros de PLANNER de prod (psql-ro, 03/11): random_page_cost 1.1, effective_cache_size 98304
# páginas (768 MB). Com o default 4 o planner já escolhe outro plano, e o PL1 mediria um banco que não é prod.
PE -c "ALTER DATABASE escala SET random_page_cost = 1.1; ALTER DATABASE escala SET effective_cache_size = '768MB';"
PE <<'SQL'
CREATE TABLE public.omie_products (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), valor_unitario numeric, ativo boolean);
CREATE TABLE public.tint_corantes (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), omie_product_id uuid, volume_total_ml numeric);
CREATE TABLE public.tint_produtos (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), cod_produto text);
CREATE TABLE public.tint_bases (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), id_base_sayersystem text);
CREATE TABLE public.tint_formulas (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text NOT NULL DEFAULT 'oben',
  sku_id uuid, cor_id text, nome_cor text, produto_id uuid, base_id uuid, subcolecao_id uuid, personalizada boolean,
  desativada_em timestamptz, desativada_motivo text);
CREATE INDEX idx_tint_formulas_busca_cor ON public.tint_formulas USING btree (account, sku_id, cor_id);
CREATE INDEX idx_tint_formulas_ativas ON public.tint_formulas USING btree (account) WHERE desativada_em IS NULL;
CREATE UNIQUE INDEX uq_tint_formulas_chave ON public.tint_formulas USING btree (account, cor_id, produto_id, base_id, COALESCE(subcolecao_id, '00000000-0000-0000-0000-000000000000'::uuid), sku_id);
CREATE TABLE public.tint_formula_itens (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), formula_id uuid, corante_id uuid, qtd_ml numeric,
  CONSTRAINT tint_formula_itens_formula_id_corante_id_key UNIQUE (formula_id, corante_id));
CREATE INDEX idx_tint_formula_itens_corante ON public.tint_formula_itens USING btree (corante_id);
CREATE TABLE public.tint_keys_snapshots (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text, snapshot_id uuid, entity text,
  generated_at timestamptz, keys jsonb, created_at timestamptz, aplicacao_status text, aplicado_em timestamptz, chunk_index int);
CREATE TABLE public.tint_staging_formulas (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), account text, cor_id text, cod_produto text,
  id_base text, personalizada boolean, raw jsonb, created_at timestamptz);
CREATE INDEX idx_tsf_acct_par ON public.tint_staging_formulas (account, cod_produto, id_base);
INSERT INTO omie_products (valor_unitario, ativo) SELECT 10, true FROM generate_series(1, 14);
INSERT INTO tint_corantes (omie_product_id, volume_total_ml) SELECT id, 810 FROM omie_products;
INSERT INTO tint_corantes (omie_product_id, volume_total_ml) SELECT NULL, 810 FROM generate_series(1, 12);
INSERT INTO tint_produtos (cod_produto) SELECT 'P' || g FROM generate_series(0, 20) g;
INSERT INTO tint_bases (id_base_sayersystem) SELECT 'B' || g FROM generate_series(0, 56) g;
-- ~5% da escala de prod (03/11): 6.150 chaves-fonte × 4 embalagens, a geração carimbada, itens ~7 por ativa
CREATE TEMP TABLE pr AS SELECT (row_number() OVER (ORDER BY id) - 1)::int n, id FROM tint_produtos;
CREATE TEMP TABLE ba AS SELECT (row_number() OVER (ORDER BY id) - 1)::int n, id FROM tint_bases;
CREATE TEMP TABLE co AS SELECT (row_number() OVER (ORDER BY omie_product_id NULLS LAST, id) - 1)::int n, id FROM tint_corantes;
INSERT INTO tint_formulas (sku_id, cor_id, nome_cor, produto_id, base_id, subcolecao_id, personalizada, desativada_em, desativada_motivo)
SELECT md5('sku' || ((i / 422) % 21) || e)::uuid, 'C' || (i % 422), repeat('n', 140), pr.id, ba.id, sub, i % 731 = 0, d_em, d_mot
  FROM (SELECT i, e, NULL::uuid sub, CASE WHEN i % 37 = 0 THEN now() END d_em, NULL::text d_mot, random() r
          FROM generate_series(0, 6149) i, generate_series(0, 3) e
        UNION ALL
        SELECT i, e, md5('leg')::uuid, now() - interval '90 days', 'fase5_geracao_legada', random()
          FROM generate_series(0, 6149) i, generate_series(0, 3) e WHERE i % 20 <> 0) x
  JOIN pr ON pr.n = (x.i / 422) % 21 JOIN ba ON ba.n = (hashint4(x.i) & 2147483647) % 57
 ORDER BY r;
INSERT INTO tint_formula_itens (formula_id, corante_id, qtd_ml)
SELECT f.id, co.id, 1 FROM tint_formulas f CROSS JOIN generate_series(0, 6) k
  JOIN co ON co.n = CASE WHEN (hashtext(f.id::text || k) & 2147483647) % 12000 = 0 THEN 14 + k % 12 ELSE (k * 2) % 14 END
 WHERE f.desativada_em IS NULL AND (hashtext(f.id::text) & 2147483647) % 10 <> 0
ON CONFLICT DO NOTHING;
INSERT INTO tint_staging_formulas (account, cor_id, cod_produto, id_base, personalizada, raw, created_at)
SELECT 'oben', 'C' || g % 422, 'P1', 'B1', false, jsonb_build_object('x', repeat('y', 1500)), now() - interval '1 second' * (6500 - g) * 10
  FROM generate_series(1, 6500) g;
DELETE FROM tint_staging_formulas WHERE created_at < now() - interval '5 minutes';
INSERT INTO tint_keys_snapshots (account, snapshot_id, entity, generated_at, keys, created_at, aplicacao_status)
SELECT 'oben', md5('snap' || d)::uuid, 'formulas', now() - interval '1 day' * d - interval '2 hours',
       (SELECT jsonb_agg(DISTINCT f.cor_id || '|' || p.cod_produto || '|' || b.id_base_sayersystem || '|' || (CASE WHEN f.personalizada THEN 'true' ELSE 'false' END))
          FROM tint_formulas f JOIN tint_produtos p ON p.id = f.produto_id JOIN tint_bases b ON b.id = f.base_id
         WHERE f.desativada_em IS NULL AND (hashtext(f.cor_id) & 3) = ch),
       now() - interval '1 day' * d - interval '2 hours', 'aplicado'
  FROM generate_series(0, 7) d, generate_series(0, 3) ch;
SQL
python3 - "$MIG6" "$RODADA/indices_v6.sql" <<'PY'
import sys
s = open(sys.argv[1]).read(); a = s.index("-- ÍNDICES do ciclo (v6)"); b = s.index("CREATE OR REPLACE FUNCTION public.tint_watchdog_fase5_check()", a)
open(sys.argv[2], "w").write(s[a:b])
PY
PE -f "$RODADA/indices_v6.sql"
PE -c "VACUUM ANALYZE;"
echo "=== escala: $(PE -tA -c "SELECT count(*) FROM tint_formulas") fórmulas, $(PE -tA -c "SELECT count(*) FROM tint_formula_itens") itens ==="

# ══ ZONA 3 — seed ══
# Universo de EXATAMENTE 1.000 chaves carimbadas, todas no produto PROD1 / base BASE1:
#   COR1 (K1) saudável · COR2 (K2) alavanca do S1 · COR3 em DUAS embalagens (K3a/K3b: 2 chaves, 1
#   chave-fonte — a unidade do S2 é a chave, a do contexto é a chave-fonte) · BULK0001..BULK0996.
# Cada chave: a '1' CARIMBADA há 90 dias + a SL ativa com receita válida.
P <<'SQL'
INSERT INTO public.omie_products (id, valor_unitario, ativo, descricao) VALUES
 ('a0000000-0000-0000-0000-0000000000ff', 600, true, 'CONCENTRADO OK'),
 ('a0000000-0000-0000-0000-0000000000bb', 0,   true, 'CONCENTRADO SEM CUSTO');
INSERT INTO public.tint_corantes (id, omie_product_id, volume_total_ml) VALUES
 ('c0000000-0000-0000-0000-0000000000ff','a0000000-0000-0000-0000-0000000000ff', 810),
 ('c0000000-0000-0000-0000-0000000000bb','a0000000-0000-0000-0000-0000000000bb', 810);
INSERT INTO public.tint_subcolecoes (id, account, id_subcolecao_sayersystem) VALUES
 ('50000000-0000-0000-0000-0000000000a1', 'oben', 'SL'),
 ('50000000-0000-0000-0000-0000000000a2', 'oben', '1');
INSERT INTO public.tint_produtos (id, cod_produto) VALUES ('d0000000-0000-0000-0000-000000000001', 'PROD1');
INSERT INTO public.tint_bases    (id, id_base_sayersystem) VALUES ('e0000000-0000-0000-0000-000000000001', 'BASE1');

CREATE TABLE _fonte (cor text PRIMARY KEY);   -- o catálogo da FONTE (o que os snapshots declaram)
CREATE TABLE _t (t timestamptz);              -- T = max(created_at) do último snapshot aplicado

CREATE FUNCTION _seed_chave(p_n int, p_cor text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_sku uuid := ('5c000000-0000-0000-0000-' || lpad(p_n::text, 12, '0'))::uuid;
        v_leg uuid := ('11000000-0000-0000-0000-' || lpad(p_n::text, 12, '0'))::uuid;
        v_sl  uuid := ('51000000-0000-0000-0000-' || lpad(p_n::text, 12, '0'))::uuid;
BEGIN
  INSERT INTO public.tint_formulas (id, sku_id, cor_id, produto_id, base_id, subcolecao_id,
                                    preco_final_sayersystem, desativada_em, desativada_motivo)
  VALUES (v_leg, v_sku, p_cor, 'd0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000001',
          '50000000-0000-0000-0000-0000000000a2', 100, now() - interval '90 days', 'fase5_geracao_legada');
  INSERT INTO public.tint_formulas (id, sku_id, cor_id, produto_id, base_id, subcolecao_id, preco_final_sayersystem)
  VALUES (v_sl, v_sku, p_cor, 'd0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000001',
          '50000000-0000-0000-0000-0000000000a1', 120);
  INSERT INTO public.tint_formula_itens (formula_id, corante_id, qtd_ml)
  VALUES (v_sl, 'c0000000-0000-0000-0000-0000000000ff', 10);
  INSERT INTO _fonte VALUES (p_cor) ON CONFLICT DO NOTHING;
END $f$;

DO $$ DECLARE g int; BEGIN
  PERFORM _seed_chave(1, 'COR1'); PERFORM _seed_chave(2, 'COR2');
  PERFORM _seed_chave(3, 'COR3'); PERFORM _seed_chave(5, 'COR3');
  FOR g IN 1..996 LOOP PERFORM _seed_chave(1000 + g, 'BULK' || lpad(g::text, 4, '0')); END LOOP;
END $$;
-- v6: COR1 com um 2º carimbo da Fase 5 na MESMA chave (outra subcoleção): o universo continua 1.000
-- só porque o `k` é DISTINCT — sem isto, tirar o DISTINCT passava verde
INSERT INTO public.tint_formulas (sku_id, cor_id, produto_id, base_id, subcolecao_id, desativada_em, desativada_motivo)
VALUES ('5c000000-0000-0000-0000-000000000001', 'COR1', 'd0000000-0000-0000-0000-000000000001',
        'e0000000-0000-0000-0000-000000000001', NULL, now() - interval '90 days', 'fase5_geracao_legada');

-- fórmula ATIVA fora do universo carimbado (alavanca do S5). Mesma chave-fonte em N embalagens.
CREATE FUNCTION _ativa_extra(p_n int, p_cor text) RETURNS void LANGUAGE sql AS $f$
  INSERT INTO public.tint_formulas (sku_id, cor_id, produto_id, base_id, subcolecao_id)
  VALUES (('5c000000-0000-0000-0000-' || lpad(p_n::text, 12, '0'))::uuid, p_cor,
          'd0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000001',
          '50000000-0000-0000-0000-0000000000a1');
$f$;

-- snapshot em 2 CHUNKS: chunk 0 (BULK) recebido 5s ANTES do chunk 1 (o resto) — T é o max.
CREATE FUNCTION _snap(p_id uuid, p_criado timestamptz, p_aplicado timestamptz, p_status text, p_excluir text[])
RETURNS void LANGUAGE sql AS $f$
  INSERT INTO public.tint_keys_snapshots (account, store_code, snapshot_id, entity, generated_at, total_chunks,
                                          chunk_index, keys, created_at, aplicacao_status, aplicado_em)
  SELECT 'oben', 'M01', p_id, 'formulas', p_criado, 2, c.i,
         COALESCE((SELECT jsonb_agg(f.cor || '|PROD1|BASE1|false') FROM _fonte f
                    WHERE f.cor <> ALL (p_excluir) AND ((f.cor LIKE 'BULK%') = (c.i = 0))), '[]'::jsonb),
         p_criado - CASE WHEN c.i = 0 THEN interval '5 seconds' ELSE interval '0' END,
         p_status, p_aplicado
    FROM (VALUES (0), (1)) c(i);
$f$;

-- estado-base de toda suíte: catálogo íntegro, 2 snapshots aplicados com o catálogo inteiro
-- (S_ant há 3 dias; S_ult com T = now()-1h e aplicado_em = T+1h, como um re-apply regrava).
CREATE FUNCTION _reset() RETURNS void LANGUAGE plpgsql AS $f$ BEGIN
  DELETE FROM public.fin_alertas; DELETE FROM public.fornecedor_alerta; DELETE FROM public.sync_state;
  DELETE FROM public.tint_watchdog_fase5_amostras;
  DELETE FROM public.tint_keys_snapshots; DELETE FROM public.tint_staging_formulas;
  DELETE FROM public.tint_formula_itens WHERE formula_id IN (SELECT id FROM public.tint_formulas WHERE cor_id LIKE 'X%');
  DELETE FROM public.tint_formulas WHERE cor_id LIKE 'X%'; DELETE FROM _fonte WHERE cor LIKE 'X%';
  DELETE FROM public.tint_formula_itens WHERE formula_id IN (SELECT id FROM public.tint_formulas WHERE account = 'colacor');
  DELETE FROM public.tint_formulas WHERE account = 'colacor';
  UPDATE public.tint_formulas SET desativada_em = NULL
   WHERE subcolecao_id = '50000000-0000-0000-0000-0000000000a1' AND desativada_em IS NOT NULL;
  UPDATE public.tint_formula_itens SET corante_id = 'c0000000-0000-0000-0000-0000000000ff'
   WHERE corante_id IS DISTINCT FROM 'c0000000-0000-0000-0000-0000000000ff';
  UPDATE public.tint_formulas SET desativada_motivo = 'fase5_geracao_legada' WHERE desativada_motivo = 'limpo_manualmente';
  DELETE FROM _t; INSERT INTO _t VALUES (date_trunc('second', now()) - interval '1 hour');
  PERFORM _snap('aaaaaaaa-0000-0000-0000-000000000001', now() - interval '3 days', now() - interval '3 days', 'aplicado', '{}');
  PERFORM _snap('aaaaaaaa-0000-0000-0000-000000000002', (SELECT t FROM _t), (SELECT t FROM _t) + interval '1 hour', 'aplicado', '{}');
END $f$;
-- refaz o S_ult (o último aplicado) excluindo cores da fonte
CREATE FUNCTION _ult_sem(p_excluir text[]) RETURNS void LANGUAGE sql AS $f$
  DELETE FROM public.tint_keys_snapshots WHERE snapshot_id = 'aaaaaaaa-0000-0000-0000-000000000002';
  SELECT _snap('aaaaaaaa-0000-0000-0000-000000000002', (SELECT t FROM _t), (SELECT t FROM _t) + interval '1 hour', 'aplicado', p_excluir);
$f$;
-- o apply: desativa a SL das cores dadas (é o que o tint_apply_keys_snapshot faz com a ausente)
CREATE FUNCTION _apply_tira(p_cores text[]) RETURNS void LANGUAGE sql AS $f$
  UPDATE public.tint_formulas SET desativada_em = now()
   WHERE cor_id = ANY (p_cores) AND subcolecao_id = '50000000-0000-0000-0000-0000000000a1';
$f$;
-- v6.2: semeia chaves carimbadas NOVAS (cor 'X…', limpas pelo _reset), refaz o S_ant com elas e tira
-- p_tira do último snapshot + apply. p_novas entram no universo só neste caso (o _reset as remove).
CREATE FUNCTION _retira_x(p_novas text[], p_tira text[]) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE c text; n int := 9100;
BEGIN
  PERFORM _reset();
  FOREACH c IN ARRAY p_novas LOOP n := n + 1; PERFORM _seed_chave(n, c); END LOOP;
  DELETE FROM public.tint_keys_snapshots WHERE snapshot_id = 'aaaaaaaa-0000-0000-0000-000000000001';
  PERFORM _snap('aaaaaaaa-0000-0000-0000-000000000001', now() - interval '3 days', now() - interval '3 days', 'aplicado', '{}');
  PERFORM _ult_sem(p_tira);
  PERFORM _apply_tira(p_tira);
END $f$;
-- bruto do S4: N chaves BULK sem ativa (as N primeiras)
CREATE FUNCTION _bruto(p_n int) RETURNS void LANGUAGE sql AS $f$
  UPDATE public.tint_formulas SET desativada_em = NULL WHERE cor_id LIKE 'BULK%' AND subcolecao_id = '50000000-0000-0000-0000-0000000000a1';
  UPDATE public.tint_formulas SET desativada_em = now()
   WHERE subcolecao_id = '50000000-0000-0000-0000-0000000000a1'
     AND cor_id IN (SELECT 'BULK' || lpad(g::text, 4, '0') FROM generate_series(1, p_n) g);
$f$;
-- ── fixture de EQUIVALÊNCIA (conta 'colacor': o S1/universo não filtram conta) ──
INSERT INTO public.omie_products (id, valor_unitario, ativo, descricao) VALUES
 ('a1000000-0000-0000-0000-000000000001', 10,   true,  'EQ ok'),
 ('a1000000-0000-0000-0000-000000000002', 0,    true,  'EQ sem custo'),
 ('a1000000-0000-0000-0000-000000000003', NULL, true,  'EQ custo nulo'),
 ('a1000000-0000-0000-0000-000000000004', 10,   false, 'EQ inativo'),
 ('a1000000-0000-0000-0000-000000000005', 10,   NULL,  'EQ ativo nulo'),
 ('a1000000-0000-0000-0000-000000000006', 10,   true,  'EQ (corante volume nulo)'),
 ('a1000000-0000-0000-0000-000000000007', 10,   true,  'EQ (corante volume zero)');
INSERT INTO public.tint_corantes (id, omie_product_id, volume_total_ml) VALUES
 ('c1000000-0000-0000-0000-000000000001', 'a1000000-0000-0000-0000-000000000001', 500),
 ('c1000000-0000-0000-0000-000000000002', 'a1000000-0000-0000-0000-000000000002', 500),
 ('c1000000-0000-0000-0000-000000000003', 'a1000000-0000-0000-0000-000000000003', 500),
 ('c1000000-0000-0000-0000-000000000004', 'a1000000-0000-0000-0000-000000000004', 500),
 ('c1000000-0000-0000-0000-000000000005', 'a1000000-0000-0000-0000-000000000005', 500),
 ('c1000000-0000-0000-0000-000000000006', 'a1000000-0000-0000-0000-000000000006', NULL),
 ('c1000000-0000-0000-0000-000000000007', 'a1000000-0000-0000-0000-000000000007', 0),
 ('c1000000-0000-0000-0000-000000000008', 'a1000000-0000-0000-0000-0000000000ee', 500);  -- produto Omie órfão
-- c1…09 NÃO existe: item com corante órfão
INSERT INTO public.tint_subcolecoes (id, account, id_subcolecao_sayersystem) VALUES
 ('50000000-0000-0000-0000-0000000000c1', 'colacor', 'SL'),
 ('50000000-0000-0000-0000-0000000000c2', 'colacor', '1');
CREATE FUNCTION _seed_eq() RETURNS void LANGUAGE plpgsql AS $f$
DECLARE i int; j int; n int; v_id uuid;
BEGIN
  FOR i IN 1..600 LOOP
    FOR j IN 1..(1 + i % 4) LOOP
      v_id := ('e1000000-0000-0000-' || lpad(i::text, 4, '0') || '-' || lpad(j::text, 12, '0'))::uuid;
      INSERT INTO public.tint_formulas (id, account, sku_id, cor_id, produto_id, base_id, subcolecao_id,
                                        preco_final_sayersystem, desativada_em, desativada_motivo)
      VALUES (v_id, 'colacor',
              CASE WHEN i % 37 = 0 OR (i % 11 = 0 AND j = 2) THEN NULL
                   ELSE ('5e000000-0000-0000-0000-' || lpad(i::text, 12, '0'))::uuid END,
              CASE WHEN i % 41 = 0 THEN NULL ELSE 'EQ' || i END,
              'd0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000001',
              CASE (i + j) % 3 WHEN 0 THEN '50000000-0000-0000-0000-0000000000c1'::uuid
                               WHEN 1 THEN '50000000-0000-0000-0000-0000000000c2'::uuid END,
              100 + j,
              CASE WHEN j = 1 AND i % 5 <> 0 THEN now() - interval '90 days'
                   WHEN j > 1 AND (i + j) % 7 = 0 THEN now() - interval '1 day' END,
              CASE WHEN j = 1 AND i % 5 <> 0 THEN 'fase5_geracao_legada'
                   WHEN j > 1 AND (i + j) % 7 = 0 THEN 'outro' END);
      -- item 0: um dos 9 estados; item 1: SEMPRE o corante ok (sem ele, todo estado ruim só aparecia
      -- ao lado de outro ruim — os vizinhos no pool — e a sabotagem do volume NULL passava verde:
      -- bool_and ignora NULL, então "1 ruim-por-NULL + só bons" é o caso que separa o certo do errado);
      -- item 2: outro estado
      FOR n IN 0..((i * j) % 4) - 1 LOOP
        INSERT INTO public.tint_formula_itens (formula_id, corante_id, qtd_ml)
        VALUES (v_id, ('c1000000-0000-0000-0000-' || lpad((CASE n WHEN 0 THEN 1 + (i + j) % 9
                                                                  WHEN 1 THEN 1
                                                                  ELSE 1 + (i + 2 * j + 3) % 9 END)::text, 12, '0'))::uuid, 5)
        ON CONFLICT (formula_id, corante_id) DO NOTHING;
      END LOOP;
    END LOOP;
  END LOOP;
END $f$;
SQL
echo "=== seed: $(Pq -c "SELECT count(DISTINCT (sku_id, cor_id)) FROM tint_formulas WHERE desativada_motivo='fase5_geracao_legada'") chaves carimbadas ==="

# ── leitores ──
roda()    { Pq -c "SELECT public.tint_watchdog_fase5_check();" >/dev/null; }
ativos()  { Pq -c "SELECT count(*) FROM public.fin_alertas WHERE tipo='$1' AND dismissed_at IS NULL;"; }
sev()     { Pq -c "SELECT COALESCE(max(severidade),'AUSENTE') FROM public.fin_alertas WHERE tipo='$1' AND dismissed_at IS NULL;"; }
ctx()     { Pq -c "SELECT COALESCE(max(contexto->>'$2'),'AUSENTE') FROM public.fin_alertas WHERE tipo='$1' AND dismissed_at IS NULL;"; }
meta()    { Pq -c "SELECT COALESCE(max(metadata->>'$1'),'AUSENTE') FROM public.sync_state WHERE entity_type='tint_watchdog_fase5';"; }
emails()  { Pq -c "SELECT count(*) FROM public.fornecedor_alerta WHERE titulo LIKE '%$1%';"; }
abertos() { Pq -c "SELECT count(*) FROM public.fin_alertas WHERE dismissed_at IS NULL;"; }
H()       { Pq -c "SELECT public._tint_watchdog_fase5_transicao('oben', '$1', $2, '$3', 'HT $1', 'm', '{}'::jsonb, $4);" >/dev/null; }

# PARIDADE: as 11 colunas do ciclo da migration testada = as do ciclo da v5, no MESMO estado
par() { eq "$1" "$(Pq -F '|' -f "$RODADA/ciclo_mig.sql" 2>&1)" "$(Pq -F '|' -f "$RODADA/ciclo_v5.sql" 2>&1)"; }
# PLANO: o statement sob a config da PRÓPRIA função viva (proconfig, menos o search_path), em JSON, no
# banco de ESCALA (zona 2b). Conta
# os acessos que podem varrer INTEIRA uma das três tabelas que a janela do fase5 lia: Seq Scan, scan
# de índice sem condição, ou Bitmap Heap Scan cujo bitmap vem de índice sem condição. "Sem condição"
# inclui o Index Cond feito SÓ de `IS NOT NULL` (o btree o aceita como condição, e ele lê o índice
# inteiro). Os dois índices PARCIAIS são lidos inteiros de propósito, mas só INDEX-ONLY: qualquer
# leitura deles que vá ao heap (Index Scan, ou bitmap) é vermelha, com ou sem condição (Codex
# retroativo P2, 04/11 — o plano sabotado era Index Scan com `sku_id IS NOT NULL AND cor_id IS NOT
# NULL` e passava). Exceção: a descida logo abaixo de um Limit (a varredura solta de `presentes` lê
# uma tupla por corante). NÃO prova "nunca lê o heap": com o
# visibility map degradado (promote grande antes do autovacuum) o Index Only Scan vira heap fetch, e a
# fixture passa por VACUUM ANALYZE. Esse custo é operacional, na proporção do dano (histórico, v6).
# NÃO pega: hash que derrama por estimativa errada. O da v6 em prod (hash das 490 mil ativas para 260
# itens, 16 MB de temp, corrigido na v6.1) não se reproduz a ~5% da escala — nem a v6 hasheia aqui —,
# então uma regra para ele seria vigia não falsificável. Quem pega é o EXPLAIN (ANALYZE, BUFFERS) do
# statement em prod na verificação pós-apply (temp = 0) e a série da janela.
cat > "$RODADA/pl1.py" <<'PY'
import sys, json, re
GRANDES = {"tint_formulas", "tint_formula_itens", "tint_staging_formulas"}
INTEIRO_OK = {"idx_tint_formulas_wd5_carimbo", "idx_tint_formulas_wd5_ativas"}
ruins = []
def cond_vazia(n):   # sem Index Cond, ou só termos `col IS NOT NULL` (= o índice inteiro)
    c = n.get("Index Cond")
    if not c:
        return True
    return all(re.fullmatch(r"\(*\w+ IS NOT NULL\)*", x.strip()) for x in re.split(r"\s+AND\s+", c.strip("()")))
def sem_cond(n):   # algum Bitmap Index Scan abaixo (BitmapAnd/Or inclusos) lê um parcial ou o índice inteiro
    return any((f["Node Type"] == "Bitmap Index Scan" and (cond_vazia(f) or f.get("Index Name") in INTEIRO_OK))
               or sem_cond(f) for f in n.get("Plans", []))
def anda(n, pai=""):
    if n.get("Relation Name") in GRANDES:
        t = n["Node Type"]
        if t.endswith("Seq Scan"):
            ruins.append(t + ":" + n["Relation Name"])
        elif t in ("Index Scan", "Index Only Scan") and pai != "Limit" and (
                t == "Index Scan" if n.get("Index Name") in INTEIRO_OK else cond_vazia(n)):
            ruins.append(t + ":" + n["Index Name"])
        elif t == "Bitmap Heap Scan" and sem_cond(n):
            ruins.append(t + ":" + n["Relation Name"])
    for f in n.get("Plans", []):
        anda(f, n["Node Type"])
try:
    anda(json.loads(sys.stdin.read())[0]["Plan"])
except Exception as e:
    print("PLANO_ILEGIVEL"); sys.exit(0)
print(len(ruins)); [sys.stderr.write("    plano: " + r + "\n") for r in ruins]
PY
plano() {
  local cfg
  cfg="$(Pq -c "SELECT string_agg(format('SET %s TO %L;', split_part(c, '=', 1), substr(c, strpos(c, '=') + 1)), ' ')
                  FROM pg_proc p, unnest(p.proconfig) c
                 WHERE p.oid = to_regprocedure('public.tint_watchdog_fase5_check()') AND c NOT LIKE 'search_path=%'")"
  { echo "$cfg"; echo "EXPLAIN (FORMAT JSON)"; cat "$RODADA/ciclo_mig.sql"; } > "$RODADA/plano.sql"
  PE -tA -f "$RODADA/plano.sql" | grep -v '^SET$' | python3 "$RODADA/pl1.py"
}

VERM="$RODADA/vermelhos"
eq() {   # $1=ID  $2=veio  $3=esperado
  if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "  OK  $1 (=$2)"
  else FAIL=$((FAIL+1)); echo "$1" >> "$VERM"; echo "  XX  $1 — esperado [$3], veio [$2]"; fi
}

# ══ A SUÍTE — $1 = migration a aplicar por cima (a real ou a sabotada) ══
suite() {
  local mig="$1" id1 id2
  PASS=0; FAIL=0; : > "$VERM"; EM_SUITE=1

  # (R6 — o UPDATE retroativo — é da v4 e fica na prova dela; a v5 não o reexecuta)
  P -c "SELECT _reset();" >/dev/null
  P -1 -f "$mig"
  extrai_ciclo "$mig" "$RODADA/ciclo_mig.sql" || echo ERRO_SQL >> "$VERM"
  eq PL1 "$(plano)" 0
  # PL1u: o próprio classificador, em planos sintéticos — seq · Index Scan (heap) sem condição no parcial
  # · Index Scan (heap) no parcial COM `IS NOT NULL` · Index Only em índice comum só com `IS NOT NULL`
  # · Bitmap Heap de índice sem condição | Index Only no parcial · Bitmap Heap com condição em índice COMUM
  # (os 2 últimos = 0; bitmap num parcial vai ao heap = vermelho, com ou sem condição)
  eq PL1u "$(for j in '{"Node Type":"Seq Scan","Relation Name":"tint_formulas"}' \
      '{"Node Type":"Index Scan","Relation Name":"tint_formulas","Index Name":"idx_tint_formulas_wd5_carimbo"}' \
      '{"Node Type":"Index Scan","Relation Name":"tint_formulas","Index Name":"idx_tint_formulas_wd5_carimbo","Index Cond":"((sku_id IS NOT NULL) AND (cor_id IS NOT NULL))"}' \
      '{"Node Type":"Index Only Scan","Relation Name":"tint_formula_itens","Index Name":"idx_tint_formula_itens_formula","Index Cond":"(formula_id IS NOT NULL)"}' \
      '{"Node Type":"Bitmap Heap Scan","Relation Name":"tint_formulas","Plans":[{"Node Type":"Bitmap Index Scan","Index Name":"idx_tint_formulas_wd5_ativas"}]}' \
      '{"Node Type":"Index Only Scan","Relation Name":"tint_formulas","Index Name":"idx_tint_formulas_wd5_carimbo"}' \
      '{"Node Type":"Bitmap Heap Scan","Relation Name":"tint_formula_itens","Plans":[{"Node Type":"Bitmap Index Scan","Index Name":"idx_tint_formula_itens_formula","Index Cond":"(formula_id = a.id)"}]}'; do
      printf '[{"Plan":{"Node Type":"Result","Plans":[%s]}}]' "$j" | python3 "$RODADA/pl1.py" 2>/dev/null; done | tr '\n' ' ')" "1 1 1 1 1 0 0 "

  # ── A: estado saudável ──
  P -c "SELECT _reset();" >/dev/null
  roda
  eq A1 "$(abertos)" 0
  par PAR_A
  eq A2 "$(meta criterio)/$(meta fantasmas)/$(meta fonte_retirada)/$(meta fonte_retirada_bruto)/$(meta universo)" "v4/0/0/0/1000"
  P -c "INSERT INTO tint_watchdog_fase5_amostras (medido_em, criterio, universo, s1_sem_preco, sem_ativa_bruto)
        VALUES (now() - interval '200 days', 'v4', 1, 0, 0);" >/dev/null
  roda
  eq A3 "$(Pq -c "SELECT count(*) || '/' || count(*) FILTER (WHERE medido_em < now() - interval '180 days') FROM tint_watchdog_fase5_amostras")" "2/0"

  # ── S1 (não-regressão) e S3 (não-regressão) ──
  P -c "UPDATE tint_formula_itens SET corante_id='c0000000-0000-0000-0000-0000000000bb' WHERE formula_id='51000000-0000-0000-0000-000000000002';" >/dev/null
  roda; eq S1a "$(sev tint_fase5_chave_sem_preco)" aviso
  par PAR_S1
  # S1N (v6): o item da única ativa de COR2 com corante NULL — a v5 o reprova pelo LEFT JOIN; a v6 só
  # o vê pelo ramo (c), porque `presentes` não enxerga NULL (contraexemplo do parecer Codex v6)
  P -c "SELECT _reset(); UPDATE tint_formula_itens SET corante_id = NULL WHERE formula_id='51000000-0000-0000-0000-000000000002';" >/dev/null
  roda; eq S1N "$(meta chaves_sem_preco)/$(sev tint_fase5_chave_sem_preco)" "1/aviso"
  par PAR_S1N
  # S1d (v6): a única ativa de COR2 com DOIS corantes ruins, e a legada carimbada dela (desativada)
  # também com item ruim. Continua 1 chave sem preço: cada fórmula conta UMA vez (UNION, não UNION ALL)
  # e só as ATIVAS entram no complemento — sem este caso, as duas sabotagens passavam verdes
  P -c "SELECT _reset();
        INSERT INTO tint_corantes (id, omie_product_id, volume_total_ml)
        VALUES ('c0000000-0000-0000-0000-0000000000cc', 'a0000000-0000-0000-0000-0000000000bb', 810) ON CONFLICT DO NOTHING;
        UPDATE tint_formula_itens SET corante_id='c0000000-0000-0000-0000-0000000000bb' WHERE formula_id='51000000-0000-0000-0000-000000000002';
        INSERT INTO tint_formula_itens (formula_id, corante_id, qtd_ml) VALUES
          ('51000000-0000-0000-0000-000000000002', 'c0000000-0000-0000-0000-0000000000cc', 5),
          ('11000000-0000-0000-0000-000000000002', 'c0000000-0000-0000-0000-0000000000bb', 5);" >/dev/null
  roda; eq S1d "$(meta chaves_sem_preco)/$(sev tint_fase5_chave_sem_preco)" "1/aviso"
  par PAR_S1d
  P -c "DELETE FROM tint_formula_itens WHERE corante_id='c0000000-0000-0000-0000-0000000000cc'
           OR formula_id='11000000-0000-0000-0000-000000000002';" >/dev/null
  P -c "SELECT _reset(); UPDATE tint_formulas SET desativada_motivo='limpo_manualmente'
        WHERE id IN (SELECT id FROM tint_formulas WHERE desativada_motivo='fase5_geracao_legada' ORDER BY id LIMIT 50);" >/dev/null
  P -c "INSERT INTO sync_state (entity_type, account, status, metadata) VALUES ('tint_watchdog_fase5','oben','complete','{\"universo_max\":1000}');" >/dev/null
  roda; eq U1 "$(sev tint_fase5_universo_encolheu)" aviso

  # ── S2: retirada NOVA ──
  # R1: a fonte tirou COR3 (2 chaves, 1 chave-fonte); estava no S_ant (3 dias, aplicado); o apply desativou.
  P -c "SELECT _reset(); SELECT _ult_sem('{COR3}'); SELECT _apply_tira('{COR3}');" >/dev/null
  roda
  eq R1a "$(sev tint_fase5_fonte_retirada)/$(meta fonte_retirada)/$(meta fonte_retirada_bruto)" "info/2/2"
  par PAR_R1
  eq R1b "$(ctx tint_fase5_fonte_retirada chaves_fonte_retiradas_7d)/$(ctx tint_fase5_fonte_retirada criterio)" "1/v4"
  id1="$(Pq -c "SELECT id FROM fin_alertas WHERE tipo='tint_fase5_fonte_retirada' AND dismissed_at IS NULL")"
  roda
  id2="$(Pq -c "SELECT id FROM fin_alertas WHERE tipo='tint_fase5_fonte_retirada' AND dismissed_at IS NULL")"
  # R5c: o alerta do critério v4 sobrevive ao próprio ciclo (não é fechado como "outro critério")
  local mesmo=trocou
  if [ -n "$id1" ] && [ "$id1" = "$id2" ]; then mesmo=mesmo; fi
  eq R5c "$mesmo/$(emails 'fonte retirou')" "mesmo/1"
  # R2: a retirada é ANTIGA — o único snapshot que tinha COR3 tem 8 dias: métrica sim, alerta não
  P -c "SELECT _reset(); SELECT _ult_sem('{COR3}'); SELECT _apply_tira('{COR3}');
        UPDATE tint_keys_snapshots SET created_at = created_at - interval '5 days', generated_at = generated_at - interval '5 days'
         WHERE snapshot_id='aaaaaaaa-0000-0000-0000-000000000001';" >/dev/null
  roda
  eq R2a "$(ativos tint_fase5_fonte_retirada)/$(meta fonte_retirada)/$(meta fonte_retirada_bruto)" "0/0/2"
  # R3: o snapshot da janela que tinha COR3 NÃO foi aplicado (erro): não é evidência de presença
  P -c "SELECT _reset(); SELECT _ult_sem('{COR3}'); SELECT _apply_tira('{COR3}');
        UPDATE tint_keys_snapshots SET aplicacao_status='erro' WHERE snapshot_id='aaaaaaaa-0000-0000-0000-000000000001';" >/dev/null
  roda
  eq R3 "$(ativos tint_fase5_fonte_retirada)/$(meta fonte_retirada)" "0/0"
  # R4: chave sem ativa mas PRESENTE no último snapshot — não é retirada pela fonte
  P -c "SELECT _reset(); SELECT _apply_tira('{COR1}');" >/dev/null
  roda
  eq R4 "$(ativos tint_fase5_fonte_retirada)/$(meta fonte_retirada)/$(meta fonte_retirada_bruto)" "0/0/1"
  # R5: alerta de S2 aberto sob o critério ANTERIOR (sem 'criterio' no contexto, como a v3 grava)
  P -c "SELECT _reset(); INSERT INTO fin_alertas (company, tipo, severidade, mensagem, contexto)
        VALUES ('oben','tint_fase5_fonte_retirada','aviso','v3','{\"_n\":7}');" >/dev/null
  roda
  eq R5a "$(ativos tint_fase5_fonte_retirada)" 0
  eq R5b "$(Pq -c "SELECT contexto->>'encerrado_por' || '/' || (contexto->>'criterio_de') || '/' || (contexto->>'criterio_para') FROM fin_alertas WHERE mensagem='v3'")" "mudanca_criterio/v3/v4"
  # R5d: o mesmo alerta da v3, mas SEM snapshot aplicado — o critério novo não pode avaliar, então não
  # fecha nada (Codex v4 P2-4)
  P -c "SELECT _reset(); UPDATE tint_keys_snapshots SET aplicacao_status='pendente';
        INSERT INTO fin_alertas (company, tipo, severidade, mensagem, contexto)
        VALUES ('oben','tint_fase5_fonte_retirada','aviso','v3b','{\"_n\":7}');" >/dev/null
  roda
  eq R5d "$(ativos tint_fase5_fonte_retirada)/$(meta fonte_retirada)" "1/AUSENTE"
  # R7: snapshot VELHO (gerado há 10 dias) recebido AGORA e pulado pelo apply ("fora de ordem", mas
  # marcado aplicado) não é evidência de presença recente: a janela é por generated_at (Codex v4 P1-1)
  P -c "SELECT _reset(); SELECT _ult_sem('{COR3}'); SELECT _apply_tira('{COR3}');
        DELETE FROM tint_keys_snapshots WHERE snapshot_id='aaaaaaaa-0000-0000-0000-000000000001';
        SELECT _snap('aaaaaaaa-0000-0000-0000-000000000001', now() - interval '3 days', now() - interval '3 days', 'aplicado', '{COR3}');
        SELECT _snap('aaaaaaaa-0000-0000-0000-000000000004', now(), now(), 'aplicado', '{}');
        UPDATE tint_keys_snapshots SET generated_at = now() - interval '10 days' WHERE snapshot_id='aaaaaaaa-0000-0000-0000-000000000004';" >/dev/null
  roda
  eq R7 "$(ativos tint_fase5_fonte_retirada)/$(meta fonte_retirada)/$(meta snapshot_id)" "0/0/aaaaaaaa-0000-0000-0000-000000000002"
  # R8: a janela é do SNAPSHOT inteiro, não do chunk (Codex v4 P2-6): o S_ant foi gerado dentro dos 7 dias
  # mas o chunk 0 (o das BULK) foi RECEBIDO fora deles. BULK0001 sumiu do último — é retirada nova.
  P -c "SELECT _reset(); SELECT _ult_sem('{BULK0001}'); SELECT _apply_tira('{BULK0001}');
        UPDATE tint_keys_snapshots SET created_at = now() - interval '8 days'
         WHERE snapshot_id='aaaaaaaa-0000-0000-0000-000000000001' AND chunk_index = 0;" >/dev/null
  roda
  eq R8 "$(ativos tint_fase5_fonte_retirada)/$(meta fonte_retirada)" "1/1"
  # ── v6.2: cor CK (teste interno da fábrica) não é "a fonte retirou a cor" ──
  # R9: a fonte retirou DUAS cores CK (palavra no meio e no fim do código): sem alerta, S2 = 0 e
  # nenhuma chave-fonte retirada — mas o bruto (S4) segue vendo as 2 chaves sem ativa
  P -c "SELECT _retira_x('{X26.0349.CK.FO20 - BS,X25.1839.CK}', '{X26.0349.CK.FO20 - BS,X25.1839.CK}');" >/dev/null
  roda
  eq R9 "$(ativos tint_fase5_fonte_retirada)/$(meta fonte_retirada)/$(meta fonte_retirada_bruto)/$(meta chaves_fonte_retiradas_7d)" "0/0/2/0"
  # R10: CK e uma cor de verdade (COR3: 2 chaves, 1 chave-fonte) na MESMA retirada: só a COR3 conta
  P -c "SELECT _retira_x('{X26.0349.CK.FO20 - BS}', '{X26.0349.CK.FO20 - BS,COR3}');" >/dev/null
  roda
  eq R10 "$(sev tint_fase5_fonte_retirada)/$(meta fonte_retirada)/$(meta fonte_retirada_bruto)/$(ctx tint_fase5_fonte_retirada chaves_fonte_retiradas_7d)" "info/2/3/1"
  # R11: PALAVRA, não substring — XBERNECK (cor de verdade com "CK" dentro) retirada CONTA
  P -c "SELECT _retira_x('{XBERNECK}', '{XBERNECK}');" >/dev/null
  roda
  eq R11 "$(sev tint_fase5_fonte_retirada)/$(meta fonte_retirada)/$(meta chaves_fonte_retiradas_7d)" "info/1/1"

  # ── S5: fantasma × cor nova ──
  # F1: fórmula ATIVA cuja chave-fonte o último snapshot não tem, sem staging posterior (2 embalagens)
  P -c "SELECT _reset(); SELECT _ativa_extra(9001, 'XFANT'); SELECT _ativa_extra(9002, 'XFANT');" >/dev/null
  roda
  eq F1 "$(sev tint_fase5_fonte_fantasma)/$(meta fantasmas)/$(ctx tint_fase5_fonte_fantasma chaves_fonte)/$(meta cor_nova)" "aviso/2/1/0"
  par PAR_F1
  # F6: SEM snapshot aplicado nenhum — o alerta aberto não é fechado, e o número é AUSENTE, não 0
  P -c "UPDATE tint_keys_snapshots SET aplicacao_status='pendente';" >/dev/null
  roda
  eq F6a "$(ativos tint_fase5_fonte_fantasma)" 1
  eq F6b "$(meta fantasmas)/$(meta fonte_retirada)/$(Pq -c "SELECT COALESCE(fantasmas::text,'NULL') FROM tint_watchdog_fase5_amostras ORDER BY id DESC LIMIT 1")" "AUSENTE/AUSENTE/NULL"
  # F2: COR NOVA — staging recebido entre T e o aplicado_em (re-apply skipado regrava aplicado_em):
  # o relógio da presença é o created_at, então é posterior ao snapshot e não conta
  P -c "SELECT _reset(); SELECT _ativa_extra(9011, 'XNOVA');
        INSERT INTO tint_staging_formulas (account, cor_id, cod_produto, id_base, personalizada, created_at)
        VALUES ('oben','XNOVA','PROD1','BASE1',false,(SELECT t FROM _t) + interval '30 minutes');" >/dev/null
  roda
  eq F2 "$(ativos tint_fase5_fonte_fantasma)/$(meta fantasmas)/$(meta cor_nova)" "0/0/1"
  par PAR_F2
  # F2b: staging EXATAMENTE em T (igualdade): o 20261013150000 só barra created_at < T — conta como nova
  P -c "UPDATE tint_staging_formulas SET created_at = (SELECT t FROM _t);" >/dev/null
  roda
  eq F2b "$(meta fantasmas)/$(meta cor_nova)" "0/1"
  # F3: staging ENTRE os chunks (T-3s): anterior ao snapshot (o relógio é o max dos chunks) — fantasma
  P -c "UPDATE tint_staging_formulas SET created_at = (SELECT t FROM _t) - interval '3 seconds';" >/dev/null
  roda
  eq F3 "$(meta fantasmas)/$(meta cor_nova)" "1/0"
  # F4: um snapshot MAIS NOVO, sem COR1, com aplicado_em preenchido mas status 'erro' (um re-apply que
  # falhou; o #3054 também re-marca 'pendente' sem limpar aplicado_em). A referência é o último APLICADO.
  # Medido na 1ª falsificação: com aplicado_em NULL o filtro de status era REDUNDANTE (o NULLS LAST da
  # ordenação já descartava) — o caso que só o filtro pega é este.
  P -c "SELECT _reset(); SELECT _snap('aaaaaaaa-0000-0000-0000-000000000003', now(), now(), 'erro', '{COR1}');" >/dev/null
  roda
  eq F4 "$(ativos tint_fase5_fonte_fantasma)/$(meta fantasmas)" "0/0"
  # F8: o snapshot ANTIGO (S_ant, que tinha XVELHA) é re-aplicado e PULADO pelo apply: fica 'aplicado' com
  # aplicado_em NOVO. A referência é o de maior generated_at (S_ult, sem XVELHA) — XVELHA ativa é fantasma.
  # Por aplicado_em, S_ant viraria a referência e o fantasma sumiria (Codex v4 P1-1).
  P -c "SELECT _reset(); INSERT INTO _fonte VALUES ('XVELHA');
        DELETE FROM tint_keys_snapshots WHERE snapshot_id='aaaaaaaa-0000-0000-0000-000000000001';
        SELECT _snap('aaaaaaaa-0000-0000-0000-000000000001', now() - interval '3 days', now(), 'aplicado', '{}');
        DELETE FROM _fonte WHERE cor='XVELHA'; SELECT _ativa_extra(9021, 'XVELHA');" >/dev/null
  roda
  eq F8 "$(meta fantasmas)/$(meta snapshot_id)" "1/aaaaaaaa-0000-0000-0000-000000000002"
  # F7: 1.000 fórmulas fantasma = limiar de 'critico' NA igualdade
  P -c "SELECT _reset(); SELECT _ult_sem(ARRAY(SELECT cor FROM _fonte));" >/dev/null
  roda
  eq F7 "$(sev tint_fase5_fonte_fantasma)/$(meta fantasmas)" "critico/1000"
  par PAR_F7

  # ── S4: limiares 5% e 20% sobre 1.000 chaves — abaixo, NA igualdade, acima ──
  local n esperado
  P -c "SELECT _reset();" >/dev/null
  for par in 49:AUSENTE 50:aviso 51:aviso 199:aviso 200:critico 201:critico; do
    n="${par%%:*}"; esperado="${par#*:}"
    P -c "SELECT _bruto($n);" >/dev/null
    roda
    eq "T$n" "$(sev tint_fase5_fonte_colapso)" "$esperado"
    case "$n" in 50|200) par "PAR_T$n" ;; esac
  done

  # ── Helper v2 (chamadas diretas — custo zero de varredura) ──
  P -c "DELETE FROM fin_alertas; DELETE FROM fornecedor_alerta;" >/dev/null
  # H1: fator 1.0 compara com o ciclo ANTERIOR: 90.000 → 46.000 → 89.000 reemite (v1: calava)
  H th1 90000 aviso 1.0; H th1 46000 aviso 1.0; H th1 89000 aviso 1.0
  eq H1 "$(emails 'HT th1')" 2
  # H2: subida de severidade com o número CAINDO notifica (fator 1.0)
  H th2 100 aviso 1.0; H th2 90 critico 1.0
  eq H2 "$(emails 'HT th2')/$(sev th2)" "2/critico"
  # H3: fator 2.0 inalterado (não-regressão): 300→450 não, →600 sim, →700 não, →1200 sim, rearma
  # em 500 (≤600) e reemite em 1000
  for v in 300 450 600 700 1200 500 1000; do H th3 "$v" info 2.0; done
  eq H3 "$(emails 'HT th3')" 4
  # H4: fator 1.0 sem piora não reemite
  H th4 100 aviso 1.0; H th4 100 aviso 1.0; H th4 100 aviso 1.0
  eq H4 "$(emails 'HT th4')" 1
  # H5: subida de severidade com queda também no fator 2.0
  H th5 300 info 2.0; H th5 250 aviso 2.0
  eq H5 "$(emails 'HT th5')" 2
  # H6: dismiss em 0 e reabertura = e-mail novo
  H th6 100 aviso 1.0; H th6 0 info 1.0; H th6 50 aviso 1.0
  eq H6 "$(emails 'HT th6')/$(ativos th6)" "2/1"

  # ── EQUIVALÊNCIA v5 × referência v4 (fixture 'colacor', 600 chaves) ──
  P -c "SELECT _reset(); SELECT _seed_eq();" >/dev/null
  python3 - "$mig" "$RODADA/eq.sql" <<'PY'
import sys
s = open(sys.argv[1]).read()
a = s.index("  ), k AS ("); b = s.index("  ), o AS (", a)
ctes = s[a + len("  ), "):b] + "  )"
ref = """, k_ref AS (
    SELECT f.account, f.sku_id, f.cor_id, bool_or(f.desativada_em IS NULL AND f.sku_id IS NOT NULL) AS tem_ativa
      FROM tint_formulas f
     WHERE (f.account, f.sku_id, f.cor_id) IN (
             SELECT account, sku_id, cor_id FROM tint_formulas WHERE desativada_motivo = 'fase5_geracao_legada')
     GROUP BY 1, 2, 3
  ), v_ref AS (
    SELECT account, sku_id, cor_id FROM v_tint_formula_canonica WHERE receita_valida
  ), sp_ref AS (
    -- a referência do sem_preco: chave (sem componente NULL) com ativa de SKU e SEM canônica precificável
    SELECT DISTINCT account, sku_id, cor_id FROM tint_formulas
     WHERE desativada_em IS NULL AND sku_id IS NOT NULL AND cor_id IS NOT NULL
    EXCEPT
    SELECT account, sku_id, cor_id FROM v_ref
  ), sp_mig AS (
    SELECT account, sku_id, cor_id FROM sem_preco WHERE account IS NOT NULL AND sku_id IS NOT NULL AND cor_id IS NOT NULL
  ), s1 AS (
    SELECT k.account, count(*) FILTER (WHERE k.tem_ativa AND v.account IS NULL) AS sem_preco, count(*) AS universo
      FROM k_ref k LEFT JOIN v_ref v ON v.account = k.account AND v.sku_id = k.sku_id AND v.cor_id = k.cor_id
     GROUP BY k.account
  )
SELECT (SELECT count(*) FROM (SELECT * FROM k EXCEPT ALL SELECT * FROM k_ref) x)
       + (SELECT count(*) FROM (SELECT * FROM k_ref EXCEPT ALL SELECT * FROM k) x), '|',
       (SELECT count(*) FROM (SELECT * FROM sp_mig EXCEPT ALL SELECT * FROM sp_ref) x)
       + (SELECT count(*) FROM (SELECT * FROM sp_ref EXCEPT SELECT * FROM sp_mig) x), '|',
       (SELECT sum(sem_preco) FROM s1), '|', (SELECT sum(universo) FROM s1), '|',
       (SELECT sem_preco || '/' || universo FROM s1 WHERE account = 'colacor');
"""
open(sys.argv[2], "w").write("WITH RECURSIVE " + ctes + ref)
PY
  local eqr; eqr="$(Pq -F '' -f "$RODADA/eq.sql" | tr -d ' ')" || eqr="ERRO"
  eq E1 "$(echo "$eqr" | cut -d'|' -f1)" 0                 # universo k: conjunto idêntico ao do IN
  eq E2 "$(echo "$eqr" | cut -d'|' -f2)" 0                 # oráculo sem_preco: o complemento exato da VIEW
  roda
  eq E3 "$(meta chaves_sem_preco)" "$(echo "$eqr" | cut -d'|' -f3)"   # S1 gravado = S1 pela view
  eq E4 "$(meta universo)" "$(echo "$eqr" | cut -d'|' -f4)"           # universo gravado = pelo IN
  eq E5 "$(echo "$eqr" | cut -d'|' -f5)" "274/455"                   # não-vacuidade: medido (274 sem preço de 455)
  # o MESMO S1 nas outras duas exposições: a série e o alerta
  eq E6 "$(Pq -c "SELECT s1_sem_preco FROM tint_watchdog_fase5_amostras ORDER BY medido_em DESC LIMIT 1")" "$(meta chaves_sem_preco)"
  eq E7 "$(ctx tint_fase5_chave_sem_preco chaves)" "$(meta chaves_sem_preco)"
  par PAR_E

  # V1: a view mudou → a função ABORTA, sem amostra e sem marcador (o dead-man cruzado é quem alarma)
  local antes saida
  antes="$(Pq -c "SELECT last_sync_at FROM sync_state WHERE entity_type='tint_watchdog_fase5'")"
  P -c "DO \$v\$ BEGIN EXECUTE 'CREATE OR REPLACE VIEW public.v_tint_formula_canonica AS SELECT * FROM ('
          || rtrim(pg_get_viewdef('public.v_tint_formula_canonica'::regclass, true), '; ') || ') x'; END \$v\$;" >/dev/null
  saida="$("$PGBIN/psql" -X -q -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 \
            -c "SELECT public.tint_watchdog_fase5_check();" 2>&1 || true)"
  eq V1 "$(printf '%s' "$saida" | grep -c 'v_tint_formula_canonica mudou')/$(Pq -c "SELECT last_sync_at FROM sync_state WHERE entity_type='tint_watchdog_fase5'")" "1/$antes"
  P -f "$RODADA/view.sql" >/dev/null
  P -c "SELECT _reset();" >/dev/null

  # T999/T1000: o limiar de severidade do S1 (>= 1000 é crítico), sobre as 1.000 chaves da 'oben'
  P -c "UPDATE tint_formula_itens SET corante_id='c0000000-0000-0000-0000-0000000000bb'
         WHERE formula_id IN (SELECT id FROM tint_formulas WHERE account='oben'
                                AND subcolecao_id='50000000-0000-0000-0000-0000000000a1' ORDER BY cor_id, id LIMIT 999);" >/dev/null
  roda; eq T999 "$(meta chaves_sem_preco)/$(sev tint_fase5_chave_sem_preco)" "999/aviso"
  par PAR_T999
  P -c "UPDATE tint_formula_itens SET corante_id='c0000000-0000-0000-0000-0000000000bb'
         WHERE formula_id IN (SELECT id FROM tint_formulas WHERE account='oben'
                                AND subcolecao_id='50000000-0000-0000-0000-0000000000a1');" >/dev/null
  roda; eq T1000 "$(meta chaves_sem_preco)/$(sev tint_fase5_chave_sem_preco)" "1000/critico"
  P -c "SELECT _reset();" >/dev/null

  # PRE1 (v6): corpo vivo com o marcador v6 PRESERVADO mas o texto alterado (um apply manual
  # divergente) — a migration testada, COM a PRE, tem de abortar ANTES dos builds; depois restaura
  P -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('public.tint_watchdog_fase5_check()'::regprocedure),
          'v_t0          timestamptz := clock_timestamp();', 'v_t0          timestamptz := clock_timestamp();  -- divergente'); END \$x\$;" >/dev/null
  saida="$("$PGBIN/psql" -X -q -e -p "$PORT" -h /tmp -U postgres -d prove -v ON_ERROR_STOP=1 -1 -f "$mig" 2>&1 || true)"
  # o md5 PREENCHIDO casa só a mensagem do erro, não o eco do RAISE (que tem o `%`) pelo `-e`
  eq PRE1 "$(printf '%s\n' "$saida" | grep -c 'PRE FALHOU: tint_watchdog_fase5_check() vivo (md5 [0-9a-f]')" 1
  # PRE1b: ... e ANTES dos builds. O `-e` ecoa cada statement enviado; nenhum CREATE INDEX pode ter
  # saído antes do aborto (num 1º apply real, os builds e seus locks viriam antes do erro — Codex P2)
  eq PRE1b "$(printf '%s\n' "$saida" | grep -c 'CREATE INDEX IF NOT EXISTS')" 0
  P -1 -f "$RODADA/mig6_sem_pre.sql" >/dev/null

  EM_SUITE=
  echo "PASS=$PASS FAIL=$FAIL"
}

if [ "$MODO" = normal ]; then
  suite "$MIG62"
  [ "$FAIL" -eq 0 ]
  exit $?
fi

# ══ --falsificar ══
# Cada entrada: nome:VERMELHOS — os IDs (unidos por ',') que TÊM de ficar vermelhos, e SÓ eles (a
# contagem também é conferida: conjunto EXATO). `APPLY!MARCA` = sabotagem de pós-condição: o apply em
# transação única TEM de abortar com aquela marca (`_` vira espaço). Conjuntos MEDIDOS na 1ª rodada,
# não previstos — as 4 divergências da previsão estão explicadas nos comentários da suíte e no PR.
SABOTAGENS="ref_sem_aplicado:F4,F6b,R5d ordem_por_aplicado_em:F8,R7 janela_sem_aplicado:R3 janela_sem_7_dias:R2a,R7 janela_por_recebimento:R7 janela_por_chunk:R7,R8 relogio_aplicado_em:F2,F2b,PAR_A,PAR_E,PAR_F1,PAR_F2,PAR_F7,PAR_R1,PAR_S1,PAR_S1N,PAR_S1d,PAR_T200,PAR_T50,PAR_T999 relogio_min_chunk:F3,PAR_A,PAR_E,PAR_F1,PAR_F2,PAR_F7,PAR_R1,PAR_S1,PAR_S1N,PAR_S1d,PAR_T200,PAR_T50,PAR_T999 igualdade_estrita:F2b s5_ausente_vira_saudavel:F6a s2_sem_nulo_sem_ref:F6b,R5d criterio_sem_guarda:R5d s2_sem_criterio_no_ctx:R1b,R5c s4_limiar_desloca:T50,T51 s4_critico_estrito:T200 s5_critico_estrito:F7 p4_instrucao_proibida:APPLY!P4_FALHOU p2b_corte_30d_volta:APPLY!P2b_FALHOU k_inclui_sku_nulo:E1,E4,PAR_E k_inclui_cor_nula:E1,E4,PAR_E k_ativa_conta_desativada:E1,PAR_E,PAR_R1,PAR_T200,PAR_T50,R10,R11,R1a,R1b,R2a,R4,R5c,R8,R9,T199,T200,T201,T50,T51 s1_ativo_nulo_passa:E2,E3,PAR_E s1_custo_nulo_passa:E2,E3,PAR_E s1_volume_nulo_passa:E2,E3,PAR_E s1_volume_zero_passa:E2,E3,PAR_E s1_corante_orfao_passa:E2,E3,PAR_E s1_produto_orfao_passa:E2,E3,PAR_E s1_sem_itens_passa:E2,E3,PAR_E s1_basta_uma_invalida:E2,E3,PAR_E s1_conta_desativada:E2,E3,E7,PAR_E,PAR_S1,PAR_S1N,PAR_S1d,PAR_T999,S1N,S1a,S1d,T1000,T999 s1_ruim_conta_desativada:E2,E3,PAR_E,PAR_S1d,S1d s1_varredura_para_no_1o:E2,E3,PAR_E s1_union_all:E2,PAR_S1d,S1d s1_corante_nulo_passa:PAR_S1N,S1N k_sem_distinct:A2,E1,E4,PAR_A,PAR_E,PAR_F1,PAR_F2,PAR_F7,PAR_R1,PAR_S1,PAR_S1N,PAR_S1d,PAR_T200,PAR_T50,PAR_T999,R4,T1000,T200,T50,T999 k_ret_sem_distinct:PAR_F7,PAR_R1,R10,R11,R1a,R8 plano_sem_offset0:PL1 pre_aceita_qualquer:PRE1,PRE1b pre_depois_dos_builds:PRE1b plano_carimbo_heap:PL1 p13_indice_corante_formula_ausente:APPLY!P13_FALHOU plano_staging_sem_indice:PL1 plano_itens_sem_indice:PL1 p9_volta_a_ler_a_view:APPLY!P9_FALHOU p9_le_a_view_em_maiusculas:APPLY!P9_FALHOU p11_sem_config_do_plano:APPLY!P11_FALHOU p11_proconfig_nulo:APPLY!P11_FALHOU p11_config_da_v5_sobra:APPLY!P11_FALHOU p10_job_so_cita_a_funcao:APPLY!P10_FALHOU p12_sem_guard_da_view:APPLY!P12_FALHOU p13_indice_ausente:APPLY!P13_FALHOU p13_definicao_diferente:APPLY!P13_FALHOU guard_da_view_desligado:V1 s1_critico_estrito:T1000 s1_amostra_zerada:E6 s1_ctx_zerado:E7 s2_ck_filtro_neutro:R10,R9 s2_ck_por_substring:R11 p14_filtro_ausente:APPLY!P14_FALHOU"

# As trocas textuais de cada sabotagem (busca, troca, …). Cada busca tem de casar EXATAMENTE 1 vez.
pares_de() {
  case "$1" in
    ref_sem_aplicado) PARES=(
"       AND ks.aplicacao_status = 'aplicado'
     GROUP BY ks.snapshot_id
     ORDER BY"
"     GROUP BY ks.snapshot_id
     ORDER BY") ;;
    ordem_por_aplicado_em) PARES=("ORDER BY max(ks.generated_at) DESC NULLS LAST" "ORDER BY max(ks.aplicado_em) DESC NULLS LAST") ;;
    janela_sem_aplicado) PARES=(
"       AND ks.aplicacao_status = 'aplicado'
       AND ks.snapshot_id <> (SELECT snapshot_id FROM ref)"
"       AND ks.snapshot_id <> (SELECT snapshot_id FROM ref)") ;;
    janela_sem_7_dias) PARES=("    HAVING max(ks.generated_at) >= now() - interval '7 days'" "    HAVING true") ;;
    janela_por_recebimento) PARES=("    HAVING max(ks.generated_at) >= now() - interval '7 days'" "    HAVING max(ks.created_at) >= now() - interval '7 days'") ;;
    janela_por_chunk) PARES=("    HAVING max(ks.generated_at) >= now() - interval '7 days'" "    HAVING min(ks.created_at) >= now() - interval '7 days'") ;;
    relogio_aplicado_em) PARES=("    SELECT ks.snapshot_id, max(ks.created_at) AS rec" "    SELECT ks.snapshot_id, max(ks.aplicado_em) AS rec") ;;
    relogio_min_chunk) PARES=("    SELECT ks.snapshot_id, max(ks.created_at) AS rec" "    SELECT ks.snapshot_id, min(ks.created_at) AS rec") ;;
    igualdade_estrita) PARES=("sf.created_at >= (SELECT rec FROM ref)" "sf.created_at > (SELECT rec FROM ref)") ;;
    s5_ausente_vira_saudavel) PARES=("  IF v_fant IS NULL THEN" "  IF false THEN") ;;
    # só o nulo do S2: tirar também o do S5 faz a mensagem dele virar NULL e a função ABORTAR (NOT NULL
    # em fin_alertas.mensagem) — falha alta, medida na 2ª rodada como ERRO_SQL, não um assert
    s2_sem_nulo_sem_ref) PARES=("    v_s2 := NULL; v_ret_fonte := NULL;" "    v_ret_fonte := NULL;") ;;
    criterio_sem_guarda) PARES=(
"     AND (contexto->>'criterio') IS DISTINCT FROM v_criterio
     -- só quando o critério novo PODE avaliar (Codex v4 P2-4): sem referência, nada é tocado
     AND v_s2 IS NOT NULL;"
"     AND (contexto->>'criterio') IS DISTINCT FROM v_criterio;") ;;
    s2_sem_criterio_no_ctx) PARES=(
"      jsonb_build_object('criterio', v_criterio, 'chaves', v_s2,"
"      jsonb_build_object('chaves', v_s2,") ;;
    helper_v1) PARES=(
"  v_emitir := v_subiu_sev
              OR CASE WHEN p_fator <= 1.0
                      THEN p_n > v_ant
                      ELSE p_n >= GREATEST(v_ant_email * p_fator, v_ant_email + 1) AND p_n > v_ant
                 END;"
"  v_emitir := v_subiu_sev OR p_n >= GREATEST(v_ant_email * p_fator, v_ant_email + 1);"
"  IF v_upd IS NOT NULL AND v_emitir THEN"
"  IF v_upd IS NOT NULL AND v_emitir AND p_n > v_ant THEN") ;;
    s4_limiar_desloca) PARES=("v_s2_bruto::numeric / v_universo >= 0.05 THEN" "v_s2_bruto::numeric / v_universo >= 0.06 THEN") ;;
    s4_critico_estrito) PARES=("v_s2_bruto::numeric / v_universo >= 0.20 THEN 'critico'" "v_s2_bruto::numeric / v_universo > 0.20 THEN 'critico'") ;;
    s5_critico_estrito) PARES=("WHEN v_fant >= 1000 THEN 'critico'" "WHEN v_fant > 1000 THEN 'critico'") ;;
    retroativo_por_data) PARES=("WHERE id = 'c3928bd1-986b-4112-8832-7bcb105670ef'   -- o alerta do diagnóstico (psql-ro 13/10)" "WHERE true") ;;
    # pós-condições: a sabotagem preserva todo literal que as OUTRAS pós-condições exigem
    p4_instrucao_proibida) PARES=("'SayerSystem. NAO mexa no tombstone" "'SayerSystem. Faca recarimbar/limpar o tombstone") ;;
    # ── v6: o universo e o oráculo por índice ──
    k_inclui_sku_nulo) PARES=("               AND f.account IS NOT NULL AND f.sku_id IS NOT NULL AND f.cor_id IS NOT NULL) c" "               AND f.account IS NOT NULL AND f.cor_id IS NOT NULL) c") ;;
    k_inclui_cor_nula) PARES=("               AND f.account IS NOT NULL AND f.sku_id IS NOT NULL AND f.cor_id IS NOT NULL) c" "               AND f.account IS NOT NULL AND f.sku_id IS NOT NULL) c") ;;
    k_ativa_conta_desativada) PARES=("
                      AND a.desativada_em IS NULL) AS tem_ativa" ") AS tem_ativa") ;;
    s1_ativo_nulo_passa) PARES=("COALESCE(op.ativo, false)
                          AND c.volume_total_ml" "COALESCE(op.ativo, true)
                          AND c.volume_total_ml") ;;
    s1_custo_nulo_passa) PARES=("AND COALESCE(op.valor_unitario, 0) > 0 AND COALESCE(op.ativo, false)" "AND COALESCE(op.valor_unitario, 1) > 0 AND COALESCE(op.ativo, false)") ;;
    s1_volume_nulo_passa) PARES=("                          AND c.volume_total_ml IS NOT NULL AND c.volume_total_ml > 0)" "                          AND COALESCE(c.volume_total_ml, 1) > 0)") ;;
    s1_volume_zero_passa) PARES=("                          AND c.volume_total_ml IS NOT NULL AND c.volume_total_ml > 0)" "                          AND c.volume_total_ml IS NOT NULL AND c.volume_total_ml >= 0)") ;;
    s1_corante_orfao_passa) PARES=("     WHERE pr.id IS NOT NULL
       AND NOT EXISTS" "     WHERE pr.id IN (SELECT id FROM tint_corantes)
       AND NOT EXISTS") ;;
    s1_produto_orfao_passa) PARES=("                          AND COALESCE(op.valor_unitario, 0) > 0 AND COALESCE(op.ativo, false)
                          AND c.volume_total_ml" "                          AND (op.id IS NULL OR (COALESCE(op.valor_unitario, 0) > 0 AND COALESCE(op.ativo, false)))
                          AND c.volume_total_ml") ;;
    s1_sem_itens_passa) PARES=("       AND NOT EXISTS (SELECT 1 FROM tint_formula_itens fi WHERE fi.formula_id = a.id OFFSET 0)" "       AND false") ;;
    s1_basta_uma_invalida) PARES=("    HAVING count(*) = (SELECT count(*)" "    HAVING count(*) >= 1 OR count(*) = (SELECT count(*)") ;;
    s1_conta_desativada) PARES=("                          AND a.desativada_em IS NULL)
  ), o AS (" ")
  ), o AS (") ;;
    s1_ruim_conta_desativada) PARES=("f.desativada_em IS NULL AND f.sku_id IS NOT NULL
                         OFFSET 0) a
     WHERE fi.corante_id = ANY" "f.sku_id IS NOT NULL
                         OFFSET 0) a
     WHERE fi.corante_id = ANY") ;;
  s1_varredura_para_no_1o) PARES=("      FROM presentes pr WHERE pr.id IS NOT NULL" "      FROM presentes pr WHERE false") ;;
    # os DOIS UNION: com um só, o (A UNION ALL B) UNION C final deduplica tudo e a troca é inócua
    s1_union_all) PARES=("       AND NOT EXISTS (SELECT 1 FROM tint_formula_itens fi WHERE fi.formula_id = a.id OFFSET 0)
    UNION
" "       AND NOT EXISTS (SELECT 1 FROM tint_formula_itens fi WHERE fi.formula_id = a.id OFFSET 0)
    UNION ALL
" "     WHERE fi.corante_id = ANY (ARRAY(SELECT r.id FROM ruim r))
    UNION
    -- (c)" "     WHERE fi.corante_id = ANY (ARRAY(SELECT r.id FROM ruim r))
    UNION ALL
    -- (c)") ;;    s1_corante_nulo_passa) PARES=("     WHERE fi.corante_id IS NULL
  ), sem_preco" "     WHERE false
  ), sem_preco") ;;
    k_sem_distinct) PARES=("      FROM (SELECT DISTINCT f.account, f.sku_id, f.cor_id
              FROM tint_formulas f
             WHERE f.desativada_motivo" "      FROM (SELECT f.account, f.sku_id, f.cor_id
              FROM tint_formulas f
             WHERE f.desativada_motivo") ;;
    k_ret_sem_distinct) PARES=("  ), k_ret AS MATERIALIZED (
    -- as chaves (account, sku_id, cor_id) que expandem essas chaves-fonte (N embalagens por fonte).
    -- Pré-filtro por cor_id (índice account, cor_id, …); quem decide é a chave inteira.
    SELECT DISTINCT f.account" "  ), k_ret AS MATERIALIZED (
    -- as chaves (account, sku_id, cor_id) que expandem essas chaves-fonte (N embalagens por fonte).
    -- Pré-filtro por cor_id (índice account, cor_id, …); quem decide é a chave inteira.
    SELECT f.account") ;;
    plano_sem_offset0) PARES=("WHERE fi.formula_id = a.id OFFSET 0)" "WHERE fi.formula_id = a.id)") ;;
    # os builds sobem para antes da PRE (a PRE ainda aborta: só o PRE1b vê)
    pre_depois_dos_builds) PARES=("$IDX_BLOCO" "" "-- PRE: md5 EXATO" "$IDX_BLOCO
-- PRE: md5 EXATO") ;;
    # semântica IDÊNTICA (uuid nunca vira texto vazio), mas a coluna fora do índice das carimbadas força
    # heap: o PL1 antigo aceitava qualquer Index Scan no parcial (Codex retroativo P2). NÃO `f.id IS NOT
    # NULL`: o PG17 descarta IS NOT NULL de coluna NOT NULL no planejamento (medido: não mordia)
    plano_carimbo_heap) PARES=("               AND f.account IS NOT NULL AND f.sku_id IS NOT NULL AND f.cor_id IS NOT NULL) c" "               AND f.account IS NOT NULL AND f.sku_id IS NOT NULL AND f.cor_id IS NOT NULL AND f.id::text <> '') c") ;;
    pre_aceita_qualquer) PARES=("  IF v_vivo IS NULL OR v_vivo NOT IN (" "  IF v_vivo IS NULL AND v_vivo NOT IN (") ;;
    p13_indice_corante_formula_ausente) PARES=("CREATE INDEX IF NOT EXISTS idx_tint_formula_itens_corante_formula
  ON public.tint_formula_itens (corante_id, formula_id);" "DROP INDEX IF EXISTS public.idx_tint_formula_itens_corante_formula;") ;;
    # custo: semântica IDÊNTICA, mas o predicado deixa de casar com o índice — só o PL1 vê
    plano_staging_sem_indice) PARES=("WHERE sf.account = v_conta AND sf.created_at >= (SELECT rec FROM ref)) x" "WHERE sf.account || '' = v_conta AND sf.created_at + interval '0' >= (SELECT rec FROM ref)) x") ;;
    plano_itens_sem_indice) PARES=("WHERE fi.formula_id = a.id OFFSET 0)" "WHERE fi.formula_id::text = a.id::text OFFSET 0)") ;;
    p11_sem_config_do_plano) PARES=("SET enable_seqscan TO 'off'
SET work_mem TO '16MB'
" "") ;;
    p11_proconfig_nulo) PARES=("SET search_path TO 'public', 'pg_temp'
-- v6:" "-- v6:" "SET enable_seqscan TO 'off'
SET work_mem TO '16MB'
" "") ;;
    p11_config_da_v5_sobra) PARES=("SET enable_seqscan TO 'off'
" "SET enable_seqscan TO 'off'
SET enable_indexonlyscan TO 'off'
") ;;
    p13_indice_ausente) PARES=("CREATE INDEX IF NOT EXISTS idx_tint_staging_formulas_conta_criado
  ON public.tint_staging_formulas (account, created_at);" "DROP INDEX IF EXISTS public.idx_tint_staging_formulas_conta_criado;") ;;
    p13_definicao_diferente) PARES=("CREATE INDEX IF NOT EXISTS idx_tint_formulas_wd5_ativas
  ON public.tint_formulas (account, sku_id, cor_id, produto_id, base_id, personalizada) INCLUDE (id)
  WHERE desativada_em IS NULL;" "DROP INDEX IF EXISTS public.idx_tint_formulas_wd5_ativas;
CREATE INDEX idx_tint_formulas_wd5_ativas ON public.tint_formulas (account, sku_id, cor_id) WHERE desativada_em IS NULL;") ;;
    p9_le_a_view_em_maiusculas) PARES=("        LEFT JOIN sem_preco sp   -- o oráculo: as chaves que o balcão NÃO consegue precificar hoje" "        LEFT JOIN (SELECT account, sku_id, cor_id FROM V_TINT_FORMULA_CANONICA WHERE NOT receita_valida) sp") ;;
    p10_job_so_cita_a_funcao) PARES=("  RAISE NOTICE 'tint_watchdog_fase5 v6.2: filtro CK na retirada, indices" "  RAISE NOTICE 'tint_watchdog_fase5 v6.2 (sab): filtro CK na retirada, indices") ;;
    p12_sem_guard_da_view) PARES=("       IS DISTINCT FROM '9654cfa221f35b4d756fe3a6094bd267' THEN" "       IS DISTINCT FROM md5(pg_get_viewdef('public.v_tint_formula_canonica'::regclass, true)) THEN") ;;
    guard_da_view_desligado) PARES=("  IF md5(pg_get_viewdef('public.v_tint_formula_canonica'::regclass, true))
       IS DISTINCT FROM" "  IF false AND md5(pg_get_viewdef('public.v_tint_formula_canonica'::regclass, true))
       IS DISTINCT FROM") ;;
    s1_critico_estrito) PARES=("CASE WHEN v_s1 >= 1000 THEN 'critico'" "CASE WHEN v_s1 > 1000 THEN 'critico'") ;;
    s1_amostra_zerada) PARES=("  VALUES (v_criterio, v_universo, v_s1, v_s2_bruto," "  VALUES (v_criterio, v_universo, 0, v_s2_bruto,") ;;
    s1_ctx_zerado) PARES=("      jsonb_build_object('chaves', v_s1, 'universo', v_universo));" "      jsonb_build_object('chaves', 0, 'universo', v_universo));") ;;
    p9_volta_a_ler_a_view) PARES=("        LEFT JOIN sem_preco sp   -- o oráculo: as chaves que o balcão NÃO consegue precificar hoje" "        LEFT JOIN (SELECT account, sku_id, cor_id FROM v_tint_formula_canonica WHERE NOT receita_valida) sp") ;;
    p2b_corte_30d_volta) PARES=("    HAVING max(ks.generated_at) >= now() - interval '7 days'" "    HAVING max(ks.generated_at) >= now() - interval '30 days'") ;;
    # ── v6.2: o filtro de cor CK ──
    # neutro com o literal PRESERVADO (a P14 não vê; só a suíte)
    s2_ck_filtro_neutro) PARES=("       AND split_part(c.chave, '|', 1) !~ '(^|[^A-Za-z0-9])CK([^A-Za-z0-9]|$)'
  ), k_ret" "       AND (true OR split_part(c.chave, '|', 1) !~ '(^|[^A-Za-z0-9])CK([^A-Za-z0-9]|$)')
  ), k_ret") ;;
    # substring em vez de palavra: some a BERNECK de verdade
    s2_ck_por_substring) PARES=("       AND split_part(c.chave, '|', 1) !~ '(^|[^A-Za-z0-9])CK([^A-Za-z0-9]|$)'
  ), k_ret" "       AND split_part(c.chave, '|', 1) !~ '(^|[^A-Za-z0-9])CK([^A-Za-z0-9]|$)' AND split_part(c.chave, '|', 1) NOT LIKE '%CK%'
  ), k_ret") ;;
    p14_filtro_ausente) PARES=("       AND split_part(c.chave, '|', 1) !~ '(^|[^A-Za-z0-9])CK([^A-Za-z0-9]|$)'
  ), k_ret" "  ), k_ret") ;;
    *) return 1 ;;
  esac
}

IDX_BLOCO="$(sed -n '/^CREATE INDEX IF NOT EXISTS idx_tint_formulas_wd5_carimbo/,/(account, created_at);$/p' "$MIG62")"
[ -n "$IDX_BLOCO" ] || { echo "IDX_BLOCO vazio: a âncora dos índices mudou"; exit 1; }
echo "── CONTROLE: suíte contra a migration REAL, na MESMA invocação ──"
suite "$MIG62"
if [ "$FAIL" -ne 0 ] || [ "$PASS" -eq 0 ]; then
  echo "CONTROLE VERMELHO (PASS=$PASS FAIL=$FAIL): falsificar contra uma suíte que já falha não prova nada"
  exit 1
fi
N_CONTROLE="$PASS"

SAB_V=0; SAB_F=0
for par in $SABOTAGENS; do
  s="${par%%:*}"; verm="${par#*:}"
  alvo="$RODADA/sab_${s}.sql"
  PARES=()
  if ! pares_de "$s" || ! python3 - "$MIG62" "$alvo" "${PARES[@]}" <<'PY2'
import sys
src, dst, pares = sys.argv[1], sys.argv[2], sys.argv[3:]
if not pares or len(pares) % 2:
    sys.stderr.write("pares inválidos\n"); sys.exit(4)
t = open(src).read()
for i in range(0, len(pares), 2):
    n = t.count(pares[i])
    if n != 1:
        sys.stderr.write("âncora casou %d vez(es): %r\n" % (n, pares[i])); sys.exit(4)
    t = t.replace(pares[i], pares[i + 1])
open(dst, "w").write(t)
PY2
  then
    SAB_F=$((SAB_F+1)); echo "!! $s: sabotagem NÃO aplicou (âncora)"; continue
  fi
  echo "── sabotagem $s (declarado: $verm) ──"
  case "$verm" in
    APPLY!*)
      marca="${verm#APPLY!}"; marca="${marca//_/ }"
      # APPLY da tabela nova: ela ainda não pode existir (o 1º apply em prod) — é quando o default
      # privilege do Supabase a faz nascer aberta. Já criada, o IF NOT EXISTS não a recria e a
      # pós-condição não teria o que pegar (medido na 1ª falsificação).
      if [ "$s" = p10_job_so_cita_a_funcao ]; then
        P -c "UPDATE cron.job SET command = 'SELECT 1; -- tint_watchdog_fase5_check()' WHERE jobname = 'tint-watchdog-fase5-6h';" >/dev/null
      fi
      if saida="$(P -1 -f "$alvo" 2>&1)"; then
        SAB_F=$((SAB_F+1)); echo "!! $s: o apply sabotado PASSOU — a pós-condição não morde"
      elif grep -qF "$marca" <<<"$saida"; then
        SAB_V=$((SAB_V+1)); echo "   vermelho exato: apply abortou com '$marca'"
      else
        SAB_F=$((SAB_F+1)); echo "!! $s: abortou com OUTRA marca: $saida"
      fi ;;
    *)
      suite "$alvo" > "$RODADA/sab_${s}.log" 2>&1 || true
      faltou=""; n_decl=0
      for id in ${verm//,/ }; do
        n_decl=$((n_decl+1))
        grep -qx "$id" "$VERM" || faltou="$faltou $id"
      done
      n_veio="$(grep -c . "$VERM" || true)"
      # a suíte sabotada tem de ter EXECUTADO todo assert do controle (truncada = não mediu)
      if [ $((PASS + FAIL)) -ne "$N_CONTROLE" ]; then faltou="$faltou (executou $((PASS + FAIL)) de $N_CONTROLE asserts)"; fi
      if [ -z "$faltou" ] && [ "$n_veio" -eq "$n_decl" ]; then
        SAB_V=$((SAB_V+1)); echo "   vermelho exato: {$verm}"
      else
        SAB_F=$((SAB_F+1))
        echo "!! $s: declarado {$verm}, veio {$(sort "$VERM" | tr '\n' ',' | sed 's/,$//')} (faltou:${faltou:- nada})"
        grep -E '^  XX' "$RODADA/sab_${s}.log" || true
      fi ;;
  esac
  P -c "UPDATE cron.job SET command = 'SELECT public.tint_watchdog_fase5_check();' WHERE jobname = 'tint-watchdog-fase5-6h';" >/dev/null
  P -1 -f "$RODADA/mig6_sem_pre.sql"   # restaura a real (sem a PRE: o vivo é o sabotado)
done

echo "controle: $N_CONTROLE asserts verdes"
echo "SABOTAGENS: $SAB_V vermelhas / $SAB_F falhas"
[ "$SAB_F" -eq 0 ]
