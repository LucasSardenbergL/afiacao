#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════════════════════════════╗
# ║  PROVA PG17 — db/2026-11-29-fin-rateio-folha.sql (item 8 da DRE)              ║
# ║  Rateio gerencial da folha por % da receita bruta sem intercompany:           ║
# ║  soma zero, ausente ≠ zero, vigência versionada, 1 escritor, trava master.    ║
# ║      bash db/test-fin-rateio-folha.sh > /tmp/t.log 2>&1; echo "exit=$?"       ║
# ║  Rode nos DOIS idiomas: LC_ALL=C e LC_ALL=pt_BR.UTF-8.                        ║
# ║  Falsificação na MESMA invocação: CONTROLE (script real) tem de ficar verde   ║
# ║  e cada sabotagem (espelho em tmpdir, sem o bloco $post$) tem de ficar        ║
# ║  vermelha no assert que ela mira.                                             ║
# ╚══════════════════════════════════════════════════════════════════════════════╝
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PGVER=17
PORT="${PGPORT_TEST:-5471}"
SLUG="rateio-folha"
TMP="$(mktemp -d "/tmp/pgtest-${SLUG}.XXXXXX")"
DATA="$TMP/data"
export LC_ALL="${LC_ALL:-C}" LANG="${LANG:-C}"

# shellcheck disable=SC1091  # helper versionado ao lado, em db/lib/ (resolve o PGBIN no Mac e no CI)
. "$REPO_ROOT/db/lib/pg-harness.sh"

cleanup() { "$PGBIN/pg_ctl" -D "$DATA" stop -m immediate >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

LC_ALL=C "$PGBIN/initdb" -D "$DATA" -U postgres -E UTF8 --locale=C >/dev/null
LC_ALL=C "$PGBIN/pg_ctl" -D "$DATA" -o "-p $PORT -k /tmp" -l "$TMP/pg.log" -w start >/dev/null

SCRIPT="$REPO_ROOT/db/2026-11-29-fin-rateio-folha.sql"
[ -f "$SCRIPT" ] || { echo "script ausente: $SCRIPT"; exit 2; }

MASTER='00000000-0000-0000-0000-0000000000aa'
FUNC='00000000-0000-0000-0000-0000000000bb'

DB=""
P()  { "$PGBIN/psql" -X -p "$PORT" -h /tmp -U postgres -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
Pq() { P -tA "$@"; }

preparar() {
  DB="$1"
  "$PGBIN/createdb" -p "$PORT" -h /tmp -U postgres "$DB"
  P -q -f "$REPO_ROOT/db/stubs-supabase.sql"
  P -q <<'SQL'
-- auth.role() como no Supabase: lê o claim (o stub devolve NULL fixo).
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT COALESCE(nullif(current_setting('request.jwt.claim.role', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role') $$;

CREATE TYPE public.app_role AS ENUM ('master', 'employee', 'customer');
CREATE TABLE public.user_roles (user_id uuid NOT NULL, role public.app_role NOT NULL);
GRANT SELECT ON public.user_roles TO authenticated;  -- como em prod (as policies master leem user_roles)
CREATE FUNCTION public.has_role(_user_id uuid, _role public.app_role) RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
  AS $$ SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = _user_id AND role = _role) $$;

-- fin_custo_rateio como está em PROD (schema-snapshot + psql-ro 2026-11-29).
CREATE TABLE public.fin_custo_rateio (
    company text NOT NULL,
    rotulo text NOT NULL,
    valor_mensal_brl numeric NOT NULL,
    origem_company text NOT NULL,
    observacao text NOT NULL,
    ativo boolean DEFAULT true NOT NULL,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT fin_custo_rateio_observacao_check CHECK ((length(TRIM(BOTH FROM observacao)) > 0)),
    CONSTRAINT fin_custo_rateio_valor_mensal_brl_check CHECK ((valor_mensal_brl >= (0)::numeric)),
    CONSTRAINT fin_custo_rateio_pkey PRIMARY KEY (company, rotulo)
);
CREATE FUNCTION public.fin_custo_rateio_set_autor() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
  AS $$ BEGIN NEW.updated_by := auth.uid(); NEW.updated_at := now(); RETURN NEW; END $$;
CREATE TRIGGER trg_fin_custo_rateio_autor BEFORE INSERT OR UPDATE ON public.fin_custo_rateio
  FOR EACH ROW EXECUTE FUNCTION public.fin_custo_rateio_set_autor();
ALTER TABLE public.fin_custo_rateio ENABLE ROW LEVEL SECURITY;
CREATE POLICY fin_custo_rateio_select_master ON public.fin_custo_rateio FOR SELECT USING ((EXISTS ( SELECT 1
   FROM public.user_roles WHERE ((user_roles.user_id = auth.uid()) AND (user_roles.role = 'master'::public.app_role)))));
CREATE POLICY fin_custo_rateio_service_all ON public.fin_custo_rateio USING ((auth.role() = 'service_role'::text));
CREATE POLICY fin_custo_rateio_write_master ON public.fin_custo_rateio USING ((EXISTS ( SELECT 1
   FROM public.user_roles WHERE ((user_roles.user_id = auth.uid()) AND (user_roles.role = 'master'::public.app_role)))))
   WITH CHECK ((EXISTS ( SELECT 1 FROM public.user_roles
   WHERE ((user_roles.user_id = auth.uid()) AND (user_roles.role = 'master'::public.app_role)))));
GRANT ALL ON public.fin_custo_rateio TO authenticated, service_role;
GRANT SELECT ON public.fin_custo_rateio TO anon;
INSERT INTO public.fin_custo_rateio (company, rotulo, valor_mensal_brl, origem_company, observacao)
VALUES ('oben', 'folha', 21700, 'colacor_sc', 'Rateio 75% por receita (OBEN 310,8k de 414k do par OBEN+Colacor)');

CREATE TABLE public.fin_dre_snapshots (
  company text NOT NULL, ano integer NOT NULL, mes integer NOT NULL, regime text NOT NULL,
  receita_bruta numeric, detalhamento jsonb, calculated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.fin_contas_receber (
  id bigserial PRIMARY KEY, company text NOT NULL, omie_codigo_cliente bigint, categoria_codigo text,
  categoria_descricao text, status_titulo text, data_emissao date, valor_documento numeric,
  created_at timestamptz NOT NULL DEFAULT '2026-01-01', updated_at timestamptz NOT NULL DEFAULT '2026-01-01');
CREATE TABLE public.fin_ic_contrapartes (empresa text, omie_codigo_cliente bigint, empresa_alvo text, gravado_em timestamptz);
CREATE TABLE public.fin_ic_reconcile_rodadas (id bigserial, mapa_lido_em timestamptz, gravado_em timestamptz DEFAULT now());
ALTER TABLE public.fin_ic_contrapartes ENABLE ROW LEVEL SECURITY;      -- sem policy, como em prod
ALTER TABLE public.fin_ic_reconcile_rodadas ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.fin_dre_snapshots, public.fin_contas_receber, public.fin_ic_contrapartes, public.fin_ic_reconcile_rodadas TO authenticated;

INSERT INTO public.user_roles VALUES ('00000000-0000-0000-0000-0000000000aa', 'master'), ('00000000-0000-0000-0000-0000000000bb', 'employee');
INSERT INTO public.fin_ic_contrapartes VALUES
  ('colacor', 4826152900, 'oben', now()), ('colacor_sc', 3545090242, 'oben', now()),
  ('colacor_sc', 3545090419, 'colacor', now()), ('oben', 8689691709, 'colacor', now()), ('oben', 8800120703, 'colacor_sc', now()),
  ('colacor', 4826152900, 'colacor_sc', now());  -- mesmo cliente para 2 alvos: o título conta UMA vez
INSERT INTO public.fin_ic_reconcile_rodadas (mapa_lido_em) VALUES (now() - interval '10 days'), (now() - interval '1 hour');

-- Snapshot helper: (empresa, ano, mes, receita, comp_receitas, despesas, comp_despesas, extrato rb)
CREATE FUNCTION pg_temp.s(c text, a int, m int, rb numeric, cr jsonb, d jsonb, cd jsonb, ext numeric DEFAULT 0) RETURNS void
LANGUAGE sql AS $$
  INSERT INTO public.fin_dre_snapshots VALUES (c, a, m, 'competencia', rb, jsonb_build_object(
    'despesas', d, 'composicao_despesas', cd, 'composicao_receitas', cr,
    'extrato', jsonb_build_object('incluido', jsonb_build_object('por_linha', jsonb_build_object('receita_bruta', ext)))));
$$;

-- caixa do mesmo mês NÃO entra (o rateio é de competência); inserido ANTES para a sabotagem de regime morder
INSERT INTO public.fin_dre_snapshots VALUES ('oben', 2026, 10, 'caixa', 999999, '{}');
-- 2026-10 (positivo): colacor 1000 (IC 100) · oben 6000 · colacor_sc 3000 (IC 100), folha SC 5000 + oben 300.
SELECT pg_temp.s('colacor', 2026, 10, 1000, '{"1.01.03":{"receita_bruta":1000}}', '{}', '{}');
SELECT pg_temp.s('oben', 2026, 10, 6000, '{"1.01.03":{"receita_bruta":6000}}',
  '{"2.03.01":300,"2.01.01":999}', '{"2.03.01":{"despesas_administrativas":300},"2.01.01":{"despesas_operacionais":999}}');
SELECT pg_temp.s('colacor_sc', 2026, 10, 3000, '{"1.01.02":{"receita_bruta":3000}}',
  '{"2.03.01":5000,"2.03.06":400,"2.03.76":1000}',
  '{"2.03.01":{"despesas_administrativas":5000},"2.03.06":{"nao_resultado":400},"2.03.76":{"nao_resultado":1000}}', 50);
INSERT INTO public.fin_contas_receber (company, omie_codigo_cliente, categoria_codigo, categoria_descricao, status_titulo, data_emissao, valor_documento) VALUES
  ('colacor', 4826152900, '1.01.03', NULL, 'RECEBIDO', '2026-10-05', 100),     -- IC
  ('colacor', 4826152900, '1.01.03', NULL, 'CANCELADO', '2026-10-06', 50),     -- cancelado: fora
  ('colacor', 4826152900, '1.01.03', NULL, 'A VENCER', '2026-11-02', 70),      -- outro mês: fora
  ('colacor', 1111111111, '1.01.03', NULL, 'RECEBIDO', '2026-10-07', 400),     -- cliente de fora: fora
  ('colacor', 8800120703, '1.01.03', NULL, 'RECEBIDO', '2026-10-08', 30),      -- código do mapa da OBEN (→ colacor_sc), não da colacor: fora
  ('colacor_sc', 3545090242, '1.01.02', '', 'RECEBIDO', '2026-10-10', 100);    -- IC (descrição vazia ⇒ chave = código)

-- 2026-09: falta o snapshot da oben ⇒ sem_snapshot
SELECT pg_temp.s('colacor', 2026, 9, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
SELECT pg_temp.s('colacor_sc', 2026, 9, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
-- 2026-08: ninguém tem folha ⇒ sem_folha
SELECT pg_temp.s('colacor', 2026, 8, 1000, '{}', '{}', '{}');
SELECT pg_temp.s('oben', 2026, 8, 1000, '{}', '{}', '{}');
SELECT pg_temp.s('colacor_sc', 2026, 8, 1000, '{}', '{}', '{}');
-- 2026-07: colacor sem composição de receitas ⇒ snapshot_sem_composicao
INSERT INTO public.fin_dre_snapshots VALUES ('colacor', 2026, 7, 'competencia', 1000, '{"despesas":{},"composicao_despesas":{}}');
SELECT pg_temp.s('oben', 2026, 7, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
SELECT pg_temp.s('colacor_sc', 2026, 7, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
-- 2026-06: IC maior que a receita da chave ⇒ intercompany_excede_receita
SELECT pg_temp.s('colacor', 2026, 6, 1000, '{"1.01.03":{"receita_bruta":1000}}', '{}', '{}');
SELECT pg_temp.s('oben', 2026, 6, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
SELECT pg_temp.s('colacor_sc', 2026, 6, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
INSERT INTO public.fin_contas_receber (company, omie_codigo_cliente, categoria_codigo, status_titulo, data_emissao, valor_documento)
VALUES ('colacor', 4826152900, '1.01.03', 'RECEBIDO', '2026-06-05', 2000);
-- 2026-05: a chave do IC tem duas linhas ⇒ intercompany_chave_ambigua
SELECT pg_temp.s('colacor', 2026, 5, 1000, '{"1.01.03":{"receita_bruta":1000,"outras_receitas":5}}', '{}', '{}');
SELECT pg_temp.s('oben', 2026, 5, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
SELECT pg_temp.s('colacor_sc', 2026, 5, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
INSERT INTO public.fin_contas_receber (company, omie_codigo_cliente, categoria_codigo, status_titulo, data_emissao, valor_documento)
VALUES ('colacor', 4826152900, '1.01.03', 'RECEBIDO', '2026-05-05', 10);
-- 2026-04: receita de extrato sem contraparte 10% da base ⇒ número sai, confiança BAIXA
SELECT pg_temp.s('colacor', 2026, 4, 1000, '{}', '{}', '{}');
SELECT pg_temp.s('oben', 2026, 4, 1000, '{}', '{}', '{}');
SELECT pg_temp.s('colacor_sc', 2026, 4, 1000, '{}', '{"2.03.01":900}', '{"2.03.01":{"despesas_administrativas":900}}', 300);
-- 2026-03: receita negativa ⇒ receita_negativa
SELECT pg_temp.s('colacor', 2026, 3, 1000, '{}', '{}', '{}');
SELECT pg_temp.s('oben', 2026, 3, -10, '{}', '{}', '{}');
SELECT pg_temp.s('colacor_sc', 2026, 3, 1000, '{}', '{"2.03.01":900}', '{"2.03.01":{"despesas_administrativas":900}}');
-- 2026-02: título IC alterado DEPOIS do cálculo da DRE ⇒ snapshot_defasado
SELECT pg_temp.s('colacor', 2026, 2, 1000, '{"1.01.03":{"receita_bruta":1000}}', '{}', '{}');
SELECT pg_temp.s('oben', 2026, 2, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
SELECT pg_temp.s('colacor_sc', 2026, 2, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
INSERT INTO public.fin_contas_receber (company, omie_codigo_cliente, categoria_codigo, status_titulo, data_emissao, valor_documento, updated_at)
VALUES ('colacor', 4826152900, '1.01.03', 'CANCELADO', '2026-02-05', 10, now() + interval '1 day');
-- 2026-01: chave do título IC fora da composição de receitas ⇒ snapshot_defasado
SELECT pg_temp.s('colacor', 2026, 1, 1000, '{"1.01.03":{"receita_bruta":1000}}', '{}', '{}');
SELECT pg_temp.s('oben', 2026, 1, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
SELECT pg_temp.s('colacor_sc', 2026, 1, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
INSERT INTO public.fin_contas_receber (company, omie_codigo_cliente, categoria_codigo, status_titulo, data_emissao, valor_documento)
VALUES ('colacor', 4826152900, '1.01.09', 'RECEBIDO', '2026-01-05', 10);
-- 2025-12: IC cabe na chave mas passa a receita bruta da empresa ⇒ base_negativa
SELECT pg_temp.s('colacor', 2025, 12, 50, '{"1.01.03":{"receita_bruta":200}}', '{}', '{}');
SELECT pg_temp.s('oben', 2025, 12, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
SELECT pg_temp.s('colacor_sc', 2025, 12, 1000, '{}', '{"2.03.01":10}', '{"2.03.01":{"despesas_administrativas":10}}');
INSERT INTO public.fin_contas_receber (company, omie_codigo_cliente, categoria_codigo, status_titulo, data_emissao, valor_documento)
VALUES ('colacor', 4826152900, '1.01.03', 'RECEBIDO', '2025-12-05', 100);
-- 2025-11: extrato 0,3% do grupo, mas 30% da base da SC ⇒ confiança BAIXA (por empresa)
SELECT pg_temp.s('colacor', 2025, 11, 5000, '{}', '{}', '{}');
SELECT pg_temp.s('oben', 2025, 11, 5000, '{}', '{}', '{}');
SELECT pg_temp.s('colacor_sc', 2025, 11, 100, '{}', '{"2.03.01":900}', '{"2.03.01":{"despesas_administrativas":900}}', 30);
-- 2022-11: só a vigência legada (valor_fixo) cobre ⇒ criterio_valor_fixo
SELECT pg_temp.s('colacor', 2022, 11, 1000, '{}', '{}', '{}');
SQL
}

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1 (=$2)"; else bad "$1 — esperado [$3], veio [$2]"; fi; }
J()   { Pq -c "SELECT public.fin_rateio_folha_mes($1, $2) #>> '{$3}'"; }
E()   { Pq -c "SELECT e #>> '{$4}' FROM jsonb_array_elements(public.fin_rateio_folha_mes($1, $2) -> 'empresas') e WHERE e->>'company' = '$3'"; }

# Negativo: a SQLSTATE ESPERADA vira sentinela; qualquer outro erro é RE-LANÇADO (sai como erro, não como OK).
neg() {  # neg <rótulo> <sqlstate> <sql de preâmbulo> <comando>
  local r
  r="$(P -tA 2>&1 <<SQL || true
$3
DO \$\$ BEGIN
  $4;
  RAISE NOTICE 'SENTINELA_PASSOU_SEM_ERRO';
EXCEPTION WHEN SQLSTATE '$2' THEN RAISE NOTICE 'SENTINELA_CAPTUROU_A_ESPERADA';
  WHEN OTHERS THEN RAISE;
END \$\$;
SQL
)"
  case "$r" in *SENTINELA_CAPTUROU_A_ESPERADA*) ok "$1 ($2)";; *) bad "$1 — veio: $(printf '%s' "$r" | tr '\n' ' ' | cut -c1-200)";; esac
}

asserts() {
  echo "── B1–B9: 2026-10 positivo, soma zero ──"
  eq "B1 contrato" "$(J 2026 10 versao)" "rateio-folha-v1"
  eq "B1b sem motivo" "$(J 2026 10 motivo)" ""
  eq "B1c 3 empresas" "$(Pq -c "SELECT jsonb_array_length(public.fin_rateio_folha_mes(2026,10)->'empresas')")" "3"
  eq "B2 Σ ajuste = 0 exato" "$(Pq -c "SELECT sum((e->>'ajuste')::numeric) FROM jsonb_array_elements(public.fin_rateio_folha_mes(2026,10)->'empresas') e")" "0.00"
  eq "B3 IC da colacor = só o título do grupo, não cancelado, do mês, do próprio mapa" "$(E 2026 10 colacor receita_intercompany)" "100.00"
  eq "B3b IC da colacor_sc (descrição vazia ⇒ chave = código)" "$(E 2026 10 colacor_sc receita_intercompany)" "100.00"
  eq "B3c base da colacor = receita − IC" "$(E 2026 10 colacor base)" "900.00"
  eq "B4 folha da SC sem o nao_resultado (2.03.06/2.03.76)" "$(E 2026 10 colacor_sc folha_propria)" "5000.00"
  eq "B4b folha da oben só 2.03.* (2.01.01 fora)" "$(E 2026 10 oben folha_propria)" "300.00"
  eq "B4c folha do grupo" "$(J 2026 10 folha_grupo)" "5300.00"
  eq "B5 base do grupo (só competência)" "$(J 2026 10 base_grupo)" "9800.00"
  eq "B6 pct colacor 900/9800" "$(E 2026 10 colacor pct)" "0.091837"
  eq "B6b ajuste colacor = round(pct×5300) − 0" "$(E 2026 10 colacor ajuste)" "486.74"
  eq "B6c ajuste colacor_sc = 1568,37 − 5000" "$(E 2026 10 colacor_sc ajuste)" "-3431.63"
  eq "B6d resíduo vai para a maior base (oben)" "$(E 2026 10 oben ajuste)" "2944.89"
  eq "B6e folha rateada da oben = própria + ajuste" "$(E 2026 10 oben folha_rateada)" "3244.89"
  eq "B7 confiança alta com extrato 0,5% da base" "$(J 2026 10 confianca)" "alta"
  eq "B8 ano devolve 12 meses" "$(Pq -c "SELECT jsonb_array_length(public.fin_rateio_folha_ano(2026))")" "12"
  eq "B8b posição 10 = outubro" "$(Pq -c "SELECT public.fin_rateio_folha_ano(2026) -> 9 ->> 'mes'")" "10"

  echo "── C1–C9: ausente ≠ zero (NULL com motivo) ──"
  eq "C1 falta snapshot ⇒ motivo" "$(J 2026 9 motivo)" "sem_snapshot"
  eq "C1b … e folha_grupo NULL" "$(J 2026 9 folha_grupo)" ""
  eq "C1c … e nenhum ajuste" "$(Pq -c "SELECT count(*) FROM jsonb_array_elements(public.fin_rateio_folha_mes(2026,9)->'empresas') e WHERE e->>'ajuste' IS NOT NULL")" "0"
  eq "C2 ninguém com folha ⇒ sem_folha" "$(J 2026 8 motivo)" "sem_folha"
  eq "C3 snapshot sem composição ⇒ motivo" "$(J 2026 7 motivo)" "snapshot_sem_composicao"
  eq "C4 IC maior que a receita da chave ⇒ motivo" "$(J 2026 6 motivo)" "intercompany_excede_receita"
  eq "C5 chave de receita ambígua ⇒ motivo" "$(J 2026 5 motivo)" "intercompany_chave_ambigua"
  eq "C6 extrato sem contraparte 10% ⇒ número sai…" "$(J 2026 4 folha_grupo)" "900.00"
  eq "C6b … com confiança baixa" "$(J 2026 4 confianca)" "baixa"
  eq "C7 receita negativa ⇒ motivo" "$(J 2026 3 motivo)" "receita_negativa"
  eq "C8 mês sem nada ⇒ motivo, folha NULL" "$(J 2019 1 folha_grupo)" ""
  eq "C9 vigência legada ⇒ criterio_valor_fixo" "$(J 2022 11 motivo)" "criterio_valor_fixo"
  eq "C9b antes de 2023 não usa o critério novo" "$(J 2022 11 criterio)" "valor_fixo"
  P -q -c "UPDATE public.fin_ic_reconcile_rodadas SET mapa_lido_em = mapa_lido_em - interval '30 days'"
  eq "C10 mapa intercompany com > 7 dias ⇒ motivo" "$(J 2026 10 motivo)" "mapa_intercompany_desatualizado"
  P -q -c "UPDATE public.fin_ic_reconcile_rodadas SET mapa_lido_em = mapa_lido_em + interval '30 days'"
  eq "C10b restaurado ⇒ apura" "$(J 2026 10 motivo)" ""
  eq "C11 título IC alterado depois da DRE ⇒ snapshot_defasado" "$(J 2026 2 motivo)" "snapshot_defasado"
  eq "C11b chave IC fora da composição ⇒ snapshot_defasado" "$(J 2026 1 motivo)" "snapshot_defasado"
  eq "C12 base negativa por empresa ⇒ motivo" "$(J 2025 12 motivo)" "base_negativa"
  eq "C13 extrato concentrado numa empresa ⇒ confiança baixa" "$(J 2025 11 confianca)" "baixa"
  eq "C13b … e o número sai" "$(J 2025 11 folha_grupo)" "900.00"

  echo "── D1–D6: vigência versionada ──"
  eq "D1 linha de R\$ 21,7k preservada" "$(Pq -c "SELECT valor_mensal_brl FROM public.fin_custo_rateio WHERE company='oben' AND rotulo='folha'")" "21700"
  eq "D1b … com vigência fechada em 2023-01-01" "$(Pq -c "SELECT vigencia_inicio || '|' || vigencia_fim FROM public.fin_custo_rateio WHERE company='oben' AND rotulo='folha'")" "-infinity|2023-01-01"
  eq "D2 critério novo vigente" "$(Pq -c "SELECT criterio || '|' || vigencia_inicio || '|' || coalesce(vigencia_fim::text,'aberta') FROM public.fin_custo_rateio WHERE company='_grupo'")" "pct_receita_bruta_sem_ic|2023-01-01|aberta"
  eq "D2b 2 linhas no total" "$(Pq -c "SELECT count(*) FROM public.fin_custo_rateio")" "2"
  neg "D3 vigência sobreposta no mesmo rótulo é recusada" "23P01" "" \
    "INSERT INTO public.fin_custo_rateio (company, rotulo, criterio, empresas, origem_company, observacao, vigencia_inicio) VALUES ('_grupo2','folha','pct_receita_bruta_sem_ic',ARRAY['oben','colacor'],'colacor_sc','x','2026-01-01')"
  neg "D4 critério por receita com valor fixo é recusado" "23514" "" \
    "INSERT INTO public.fin_custo_rateio (company, rotulo, criterio, empresas, valor_mensal_brl, origem_company, observacao, vigencia_inicio) VALUES ('x','outro','pct_receita_bruta_sem_ic',ARRAY['oben','colacor'],10,'colacor_sc','x','2026-01-01')"
  neg "D5 vigência fora do dia 1 é recusada" "23514" "" \
    "INSERT INTO public.fin_custo_rateio (company, rotulo, criterio, valor_mensal_brl, origem_company, observacao, vigencia_inicio) VALUES ('x','outro','valor_fixo',10,'colacor_sc','x','2026-01-15')"
  # Idempotência: re-aplicar não duplica nem quebra.
  # Re-aplica o ARQUIVO SOB TESTE (o real ou o sabotado) — nunca o real no meio de uma suíte sabotada.
  if P -q -f "$CUR_SCRIPT" > "$TMP/reapply.log" 2>&1; then ok "D6 re-aplicar o script passa"; else bad "D6 re-aplicar falhou: $(tail -c 300 "$TMP/reapply.log")"; fi
  eq "D6b … e segue com 2 linhas" "$(Pq -c "SELECT count(*) FROM public.fin_custo_rateio")" "2"

  echo "── E1–E6: fronteira (trava master, 1 escritor) ──"
  local CL_M CL_F CL_S
  CL_M="SELECT set_config('request.jwt.claims', '{\"sub\":\"$MASTER\",\"role\":\"authenticated\"}', false); SET ROLE authenticated;"
  CL_F="SELECT set_config('request.jwt.claims', '{\"sub\":\"$FUNC\",\"role\":\"authenticated\"}', false); SET ROLE authenticated;"
  CL_S="SELECT set_config('request.jwt.claims', '{\"role\":\"service_role\"}', false); SET ROLE service_role;"
  eq "E1 master apura" "$(Pq -q -c "$CL_M SELECT public.fin_rateio_folha_mes(2026,10)->>'base_grupo'" | tail -1)" "9800.00"
  eq "E1b service_role apura" "$(Pq -q -c "$CL_S SELECT public.fin_rateio_folha_mes(2026,10)->>'base_grupo'" | tail -1)" "9800.00"
  neg "E2 funcionário (não master) é barrado pela trava" "42501" "$CL_F" "PERFORM public.fin_rateio_folha_mes(2026,10)"
  neg "E3 anon não executa" "42501" "SET ROLE anon;" "PERFORM public.fin_rateio_folha_mes(2026,10)"
  neg "E4 master NÃO grava em fin_custo_rateio (o escritor é o script)" "42501" "$CL_M" \
    "UPDATE public.fin_custo_rateio SET observacao = 'x' WHERE company = '_grupo'"
  eq "E5 master lê fin_custo_rateio (RLS)" "$(Pq -q -c "$CL_M SELECT count(*) FROM public.fin_custo_rateio" | tail -1)" "2"
  eq "E5b funcionário não lê fin_custo_rateio" "$(Pq -q -c "$CL_F SELECT count(*) FROM public.fin_custo_rateio" | tail -1)" "0"
}

suite() {  # suite <nome-db> <arquivo.sql>
  local antes=$FAIL
  CUR_SCRIPT="$2"
  preparar "$1"
  if ! P -q -f "$2" > "$TMP/$1.apply.log" 2>&1; then
    bad "apply de $(basename "$2") falhou: $(tail -c 400 "$TMP/$1.apply.log")"
  else
    asserts
  fi
  FAIL_SUITE=$((FAIL - antes))
}

echo "═══ CONTROLE: script real (com a postcondição) · LC_ALL=$LC_ALL ═══"
suite controle "$SCRIPT"
[ "$FAIL_SUITE" = "0" ] || { echo "❌ CONTROLE VERMELHO — falsificação não roda sobre base vermelha"; echo "RESULTADO: $PASS ok / $FAIL fail"; exit 1; }
echo "✅ controle verde ($PASS asserts)"

sem_post() { awk '/^DO \$post\$/{exit} {print}' "$SCRIPT"; }
sabotar() {  # sabotar <nome> <sed-expr> <assert esperado vermelho>
  local f="$TMP/sab-$1.sql"
  sem_post | sed -e "$2" > "$f"
  if cmp -s "$f" <(sem_post); then echo "  ❌ sabotagem $1 não alterou o script (sed sem efeito)"; FAIL=$((FAIL+1)); return; fi
  local pass0=$PASS fail0=$FAIL
  suite "sab_$1" "$f" > "$TMP/sab-$1.log" 2>&1 || true
  if grep -q "❌ $3" "$TMP/sab-$1.log"; then
    PASS=$pass0; FAIL=$fail0; ok "falsificação $1 → $3 ficou VERMELHO"
  else
    PASS=$pass0; FAIL=$fail0; bad "falsificação $1 → $3 seguiu VERDE (assert sem dente)"; grep -E '❌|── E' "$TMP/sab-$1.log" | cut -c1-300 | head -8
  fi
}
echo "═══ FALSIFICAÇÃO ═══"
sabotar residuo   's/v_ajuste := -v_soma_outros;/v_ajuste := round(round((v_l ->> '"'"'base'"'"')::numeric \/ round(v_base_grupo, 2), 6) * round(v_folha_grupo, 2), 2) - (v_l ->> '"'"'folha_propria'"'"')::numeric;/' "B2 "
sabotar cancelado "s/AND cr.status_titulo <> 'CANCELADO'/AND true/" "B3 "
sabotar mes_ic    's/AND cr.data_emissao >= v_ini AND cr.data_emissao < v_fim/AND cr.data_emissao >= v_ini/' "B3 "
sabotar mapa_dono 's/WHERE c.empresa = cr.company AND c.omie_codigo_cliente/WHERE c.omie_codigo_cliente/' "B3 "
sabotar nao_res   "s/- coalesce((v_snap.detalhamento -> 'composicao_despesas' -> d.key ->> 'nao_resultado')::numeric, 0)//" "B4 "
sabotar prefixo   "s/WHERE d.key LIKE '2.03%'/WHERE true/" "B4b"
sabotar regime    "s/AND s.regime = 'competencia'/AND true/" "B5 "
sabotar ausente   "s/IF NOT FOUND THEN v_motivo := 'sem_snapshot'; EXIT; END IF;/IF NOT FOUND THEN CONTINUE; END IF;/" "C1 "
sabotar sem_folha 's/IF v_motivo IS NULL AND NOT (v_folha_grupo > 0) THEN/IF false THEN/' "C2 "
sabotar compos    "s/OR jsonb_typeof(v_snap.detalhamento -> 'composicao_receitas') IS DISTINCT FROM 'object'//" "C3 "
sabotar excede    's/IF v_excede THEN/IF false THEN/' "C4 "
sabotar ambigua   's/IF v_ambigua THEN/IF false THEN/' "C5 "
sabotar conf_emp  's/IF v_ext > 0.02 \* v_base THEN/IF false THEN/' "C13 "
sabotar defasado  's/AND greatest(cr.created_at, cr.updated_at) > v_snap.calculated_at/AND false/' "C11 "
sabotar chave_ic  's/coalesce(bool_or(linhas IS NULL), false)/false/' "C11b"
sabotar base_neg  's/IF v_base < 0 THEN/IF false THEN/' "C12 "
sabotar leque     's/sum(cr.valor_documento) AS valor/sum(cr.valor_documento * (SELECT count(*) FROM fin_ic_contrapartes c2 WHERE c2.empresa = cr.company AND c2.omie_codigo_cliente = cr.omie_codigo_cliente)) AS valor/' "B3 "
sabotar negativa  's/IF v_snap.receita_bruta < 0 THEN/IF false THEN/' "C7 "
sabotar vig_legad "s/SET vigencia_inicio = '-infinity'::date,/SET vigencia_inicio = DATE '2022-12-01',/" "C9 "
sabotar mapa_7d   "s/v_mapa < now() - interval '7 days'/v_mapa < now() - interval '700 days'/" "C10 "
sabotar sobrepos  's/IF NEW.ativo AND EXISTS (/IF false AND EXISTS (/' "D3 "
sabotar forma     "s/(criterio = 'pct_receita_bruta_sem_ic' AND valor_mensal_brl IS NULL/(criterio = 'pct_receita_bruta_sem_ic'/" "D4 "
sabotar trava     "s/OR public.has_role(auth.uid(), 'master'::public.app_role)/OR true/" "E2 "
sabotar escritor  's/^DROP POLICY IF EXISTS fin_custo_rateio_write_master.*$//;s/^REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.fin_custo_rateio.*$//' "E4 "
sabotar revoke    's/^REVOKE ALL ON FUNCTION public.fin_rateio_folha_mes(integer, integer) FROM PUBLIC, anon;$//' "E3 "

echo "──────────────────────────────"
echo "RESULTADO: $PASS ok / $FAIL fail"
[ "$FAIL" = "0" ] || { echo "❌ HARNESS VERMELHO"; exit 1; }
echo "✅ HARNESS VERDE"
