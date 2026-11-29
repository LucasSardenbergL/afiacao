-- ============================================================================================
-- Item 8 das pendências da DRE (docs/historico/dre-mapa-proprio-nao-resultado.md):
-- RATEIO GERENCIAL DA FOLHA por % da receita bruta do mês, sem a receita intercompany.
--
-- Sem BEGIN/COMMIT: a transação é do executor (`bun run db:aplicar`). Sem edge e sem recálculo de DRE:
-- a apuração LÊ os snapshots de competência que já existem. Ordem: este script ANTES do Publish do front
-- (o front novo chama a RPC; o velho segue lendo a linha de R$ 21,7k, que fica intacta para ele).
--
-- Decisões (founder, 2026-11-29): denominador = receita bruta das 3 empresas (colacor · oben · colacor_sc);
-- a receita INTERCOMPANY sai dele. A DRE por CNPJ não muda: o rateio é uma linha gerencial à parte.
--
-- 1. `fin_custo_rateio` deixa de ser "valor fixo por (empresa, rótulo)" e passa a CRITÉRIO POR VIGÊNCIA
--    (mês de competência, [inicio, fim)). A linha de R$ 21,7k (oben ← colacor_sc, valor_fixo) é
--    VERSIONADA: ganha vigência [-infinity, 2023-01-01) — fechada antes do 1º snapshot, preservada para
--    auditoria, nunca apagada. A nova linha `_grupo/folha` = pct_receita_bruta_sem_ic desde 2023-01-01.
--    Sobreposição de vigência no mesmo rótulo é recusada por trigger. 1 escritor: este tipo de script
--    (a policy de escrita do master sai — o diálogo que gravava valor fixo deixa de existir no front).
-- 2. `fin_rateio_folha_mes(ano, mes)` / `fin_rateio_folha_ano(ano)` — a apuração (contrato rateio-folha-v1).
--    Leitores: a DRE gerencial e o ponto de equilíbrio (a MESMA fonte). SECURITY DEFINER com trava na
--    fronteira (master ou service_role): o mapa intercompany não tem policy de leitura, e uma leitura
--    parcial por RLS viraria "intercompany = 0".
--
-- Regras da apuração (money-path, precisão > recall; ausente ≠ zero):
--  · folha da empresa = Σ detalhamento.despesas das chaves 2.03.* MENOS o que a composição do PRÓPRIO
--    snapshot pôs em fora_dre/nao_resultado (o mesmo `despesasNoDRE` do PE: 2.03.76 distribuição e
--    2.03.06 INSS retido não são folha). folha_grupo = Σ das 3 empresas.
--  · receita intercompany = títulos CR da competência (data_emissao no mês, status ≠ CANCELADO — o mesmo
--    filtro da edge) cujo cliente é OUTRA empresa do grupo pelo mapa `fin_ic_contrapartes` (código Omie,
--    completo a cada rodada do fin-ic-reconcile), e cuja chave a DRE pôs em receita_bruta. Por título,
--    não pelo casamento `fin_ic_matches` (que só cobre parte das vendas).
--  · base = receita_bruta − receita intercompany; pct = base ÷ Σ base; folha_rateada = pct × folha_grupo;
--    ajuste = folha_rateada − folha própria. Σ ajuste = 0 EXATO: o resíduo de centavo vai para a empresa
--    de maior base.
--  · NULL com motivo (nunca R$ 0): sem critério vigente · critério valor_fixo · falta snapshot de alguma
--    empresa · snapshot sem composição · mapa intercompany ausente ou com mais de 7 dias · snapshot
--    DEFASADO (título IC do mês criado/alterado depois do cálculo da DRE, ou chave IC fora da composição) ·
--    chave de receita ambígua (mais de uma linha) · intercompany maior que a receita da chave · receita ou
--    base negativa · base do grupo ≤ 0 · folha do grupo ≤ 0.
--  · Confiança BAIXA (número sai, com o valor exposto): receita bruta vinda de extrato SEM contraparte
--    (EXTR não traz cliente) acima de 2% da base de alguma empresa (o que cobre o grupo) — não dá para provar
--    que não é intragrupo. (Revisão adversarial 2026-11-29: em set/26 a SC tinha 35% da própria base em
--    extrato com só 1,6% do grupo.)
--  · Não tratados (registrados no diário): mês aberto/resultado provisório sai apurado; 2.03.* da colacor
--    inclui comissão/prêmio (hoje sem uso); chave de despesa por descrição (100% vazia hoje).
--    Medido 2026-11-29: colacor_sc out/26 R$ 72k e nov/26 R$ 91k em 1.01.* por extrato, nenhuma com
--    saída de mesmo valor (±3 d) nas outras empresas.
-- ============================================================================================

-- ── 1. fin_custo_rateio: critério por vigência ─────────────────────────────────────────────────
ALTER TABLE public.fin_custo_rateio ADD COLUMN IF NOT EXISTS id bigint GENERATED ALWAYS AS IDENTITY;
ALTER TABLE public.fin_custo_rateio ADD COLUMN IF NOT EXISTS criterio text NOT NULL DEFAULT 'valor_fixo';
ALTER TABLE public.fin_custo_rateio ADD COLUMN IF NOT EXISTS empresas text[];
ALTER TABLE public.fin_custo_rateio ADD COLUMN IF NOT EXISTS vigencia_inicio date;
ALTER TABLE public.fin_custo_rateio ADD COLUMN IF NOT EXISTS vigencia_fim date;
ALTER TABLE public.fin_custo_rateio ALTER COLUMN valor_mensal_brl DROP NOT NULL;

-- Versiona a linha de R$ 21,7k: vigência fechada antes do 1º snapshot de competência (2023-01).
UPDATE public.fin_custo_rateio
   SET vigencia_inicio = '-infinity'::date,
       vigencia_fim = DATE '2023-01-01',
       observacao = observacao || ' | Vigência fechada em 2026-11-29 (item 8 da DRE): substituída pelo critério pct_receita_bruta_sem_ic da linha _grupo/folha. Preservada para auditoria.'
 WHERE company = 'oben' AND rotulo = 'folha' AND criterio = 'valor_fixo' AND vigencia_inicio IS NULL;

ALTER TABLE public.fin_custo_rateio ALTER COLUMN vigencia_inicio SET NOT NULL;

DO $pk$
BEGIN
  -- PK (company, rotulo) não comporta versões: troca para o id (idempotente).
  IF EXISTS (
    SELECT 1 FROM pg_constraint c
    WHERE c.conrelid = 'public.fin_custo_rateio'::regclass AND c.contype = 'p'
      AND c.conname = 'fin_custo_rateio_pkey'
      AND (SELECT array_agg(a.attname::text ORDER BY a.attname)
             FROM unnest(c.conkey) k JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k)
          = ARRAY['company', 'rotulo']
  ) THEN
    ALTER TABLE public.fin_custo_rateio DROP CONSTRAINT fin_custo_rateio_pkey;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.fin_custo_rateio'::regclass AND contype = 'p') THEN
    ALTER TABLE public.fin_custo_rateio ADD CONSTRAINT fin_custo_rateio_pkey PRIMARY KEY (id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.fin_custo_rateio'::regclass AND conname = 'fin_custo_rateio_versao_key') THEN
    ALTER TABLE public.fin_custo_rateio ADD CONSTRAINT fin_custo_rateio_versao_key UNIQUE (company, rotulo, vigencia_inicio);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.fin_custo_rateio'::regclass AND conname = 'fin_custo_rateio_criterio_check') THEN
    ALTER TABLE public.fin_custo_rateio ADD CONSTRAINT fin_custo_rateio_criterio_check
      CHECK (criterio IN ('valor_fixo', 'pct_receita_bruta_sem_ic'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.fin_custo_rateio'::regclass AND conname = 'fin_custo_rateio_forma_check') THEN
    -- valor fixo ⇔ tem valor; critério por receita ⇔ tem a lista de empresas (≥ 2) e nenhum valor.
    ALTER TABLE public.fin_custo_rateio ADD CONSTRAINT fin_custo_rateio_forma_check CHECK (
      (criterio = 'valor_fixo' AND valor_mensal_brl IS NOT NULL AND empresas IS NULL)
      OR (criterio = 'pct_receita_bruta_sem_ic' AND valor_mensal_brl IS NULL
          AND empresas IS NOT NULL AND cardinality(empresas) >= 2));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.fin_custo_rateio'::regclass AND conname = 'fin_custo_rateio_vigencia_check') THEN
    -- Vigência em mês de competência: começa no dia 1 (ou -infinity) e termina depois de começar.
    ALTER TABLE public.fin_custo_rateio ADD CONSTRAINT fin_custo_rateio_vigencia_check CHECK (
      (vigencia_inicio = '-infinity'::date OR extract(day FROM vigencia_inicio) = 1)
      AND (vigencia_fim IS NULL OR (extract(day FROM vigencia_fim) = 1 AND vigencia_fim > vigencia_inicio)));
  END IF;
END
$pk$;

COMMENT ON COLUMN public.fin_custo_rateio.criterio IS
  'valor_fixo (legado: valor_mensal_brl) | pct_receita_bruta_sem_ic (folha do grupo × % da receita bruta sem intercompany, por mês; apurado por fin_rateio_folha_mes).';
COMMENT ON COLUMN public.fin_custo_rateio.vigencia_inicio IS 'Mês de competência inicial (dia 1), inclusive. -infinity = antes do versionamento.';
COMMENT ON COLUMN public.fin_custo_rateio.vigencia_fim IS 'Mês de competência final (dia 1), EXCLUSIVO. NULL = vigente.';

-- Sobreposição de vigência no mesmo rótulo = dois critérios para o mesmo mês ⇒ recusa.
CREATE OR REPLACE FUNCTION public.fin_custo_rateio_sem_sobreposicao()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $fn$
BEGIN
  IF NEW.ativo AND EXISTS (
    SELECT 1 FROM public.fin_custo_rateio o
    WHERE o.rotulo = NEW.rotulo AND o.ativo AND o.id IS DISTINCT FROM NEW.id
      AND daterange(o.vigencia_inicio, o.vigencia_fim) && daterange(NEW.vigencia_inicio, NEW.vigencia_fim)
  ) THEN
    RAISE EXCEPTION 'fin_custo_rateio: vigência de "%" sobrepõe outra linha ativa do mesmo rótulo', NEW.rotulo
      USING ERRCODE = '23P01';
  END IF;
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS trg_fin_custo_rateio_sem_sobreposicao ON public.fin_custo_rateio;
CREATE TRIGGER trg_fin_custo_rateio_sem_sobreposicao
  BEFORE INSERT OR UPDATE ON public.fin_custo_rateio
  FOR EACH ROW EXECUTE FUNCTION public.fin_custo_rateio_sem_sobreposicao();

-- NOT EXISTS, não ON CONFLICT: o trigger BEFORE INSERT roda antes do conflito e recusaria a re-aplicação.
INSERT INTO public.fin_custo_rateio
  (company, rotulo, criterio, empresas, valor_mensal_brl, origem_company, observacao, ativo, vigencia_inicio, vigencia_fim)
SELECT '_grupo', 'folha', 'pct_receita_bruta_sem_ic', ARRAY['colacor', 'oben', 'colacor_sc'], NULL, 'colacor_sc',
   'Item 8 da DRE (decisão do founder 2026-11-29): folha 2.03.* do grupo × % da receita bruta do mês de cada empresa, sem a receita intercompany; soma zero entre as empresas; ausente = NULL.',
   true, DATE '2023-01-01', NULL
WHERE NOT EXISTS (
  SELECT 1 FROM public.fin_custo_rateio WHERE company = '_grupo' AND rotulo = 'folha' AND vigencia_inicio = DATE '2023-01-01');

-- 1 escritor: este tipo de script (executor com BYPASSRLS). O master só LÊ.
DROP POLICY IF EXISTS fin_custo_rateio_write_master ON public.fin_custo_rateio;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.fin_custo_rateio FROM PUBLIC, anon, authenticated;

-- ── 2. Apuração ────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.fin_rateio_folha_mes(p_ano integer, p_mes integer)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_ini date;
  v_fim date;
  v_n_pol integer;
  v_criterio text;
  v_vig_ini date;
  v_origem text;
  v_empresas text[];
  v_mapa timestamptz;
  v_motivo text;
  v_emp text;
  v_snap record;
  v_folha numeric;
  v_ic numeric;
  v_ext numeric;
  v_ambigua boolean;
  v_excede boolean;
  v_defasado boolean;
  v_base numeric;
  v_linhas jsonb := '[]'::jsonb;
  v_folha_grupo numeric := 0;
  v_base_grupo numeric := 0;
  v_ext_grupo numeric := 0;
  v_maior text;
  v_maior_base numeric;
  v_soma_outros numeric := 0;
  v_out jsonb := '[]'::jsonb;
  v_l jsonb;
  v_pct numeric;
  v_rateada numeric;
  v_ajuste numeric;
  v_confianca text;
  v_motivos_conf jsonb := '[]'::jsonb;
BEGIN
  -- Trava na fronteira: master (sessão) ou service_role (edge). Sem JWT nenhum = conexão direta de papel
  -- privilegiado (executor de script/prova): o EXECUTE nem existe para PUBLIC/anon.
  IF NOT (
    coalesce(auth.role(), '') = 'service_role'
    OR public.has_role(auth.uid(), 'master'::public.app_role)
    OR (nullif(current_setting('request.jwt.claims', true), '') IS NULL
        AND nullif(current_setting('request.jwt.claim.role', true), '') IS NULL)
  ) THEN
    RAISE EXCEPTION 'fin_rateio_folha_mes: só master' USING ERRCODE = '42501';
  END IF;
  IF p_ano IS NULL OR p_mes IS NULL OR p_mes NOT BETWEEN 1 AND 12 OR p_ano NOT BETWEEN 2000 AND 2100 THEN
    RAISE EXCEPTION 'fin_rateio_folha_mes: ano/mes invalidos (% / %)', p_ano, p_mes USING ERRCODE = '22023';
  END IF;
  v_ini := make_date(p_ano, p_mes, 1);
  v_fim := (v_ini + interval '1 month')::date;

  SELECT count(*) INTO v_n_pol
  FROM fin_custo_rateio r
  WHERE r.rotulo = 'folha' AND r.ativo
    AND daterange(r.vigencia_inicio, r.vigencia_fim) @> v_ini;
  SELECT r.criterio, r.vigencia_inicio, r.origem_company, r.empresas
    INTO v_criterio, v_vig_ini, v_origem, v_empresas
  FROM fin_custo_rateio r
  WHERE r.rotulo = 'folha' AND r.ativo
    AND daterange(r.vigencia_inicio, r.vigencia_fim) @> v_ini
  LIMIT 1;

  IF v_n_pol = 0 THEN v_motivo := 'sem_criterio';
  ELSIF v_n_pol > 1 THEN v_motivo := 'criterio_ambiguo';
  ELSIF v_criterio <> 'pct_receita_bruta_sem_ic' THEN v_motivo := 'criterio_valor_fixo';
  END IF;

  IF v_motivo IS NULL THEN
    SELECT max(mapa_lido_em) INTO v_mapa FROM fin_ic_reconcile_rodadas;
    IF v_mapa IS NULL OR NOT EXISTS (SELECT 1 FROM fin_ic_contrapartes) THEN
      v_motivo := 'mapa_intercompany_ausente';
    ELSIF v_mapa < now() - interval '7 days' THEN
      v_motivo := 'mapa_intercompany_desatualizado';
    END IF;
  END IF;

  IF v_motivo IS NULL THEN
    FOREACH v_emp IN ARRAY v_empresas LOOP
      SELECT s.receita_bruta, s.detalhamento, s.calculated_at INTO v_snap
      FROM fin_dre_snapshots s
      WHERE s.company = v_emp AND s.ano = p_ano AND s.mes = p_mes AND s.regime = 'competencia';
      IF NOT FOUND THEN v_motivo := 'sem_snapshot'; EXIT; END IF;
      IF v_snap.receita_bruta IS NULL OR jsonb_typeof(v_snap.detalhamento -> 'despesas') IS DISTINCT FROM 'object'
         OR jsonb_typeof(v_snap.detalhamento -> 'composicao_receitas') IS DISTINCT FROM 'object'
         OR jsonb_typeof(v_snap.detalhamento -> 'composicao_despesas') IS DISTINCT FROM 'object' THEN
        v_motivo := 'snapshot_sem_composicao'; EXIT;
      END IF;
      IF v_snap.receita_bruta < 0 THEN v_motivo := 'receita_negativa'; EXIT; END IF;

      -- Folha: chaves 2.03.* menos o que o próprio snapshot pôs fora do resultado.
      SELECT coalesce(sum(d.value::numeric
               - coalesce((v_snap.detalhamento -> 'composicao_despesas' -> d.key ->> 'fora_dre')::numeric, 0)
               - coalesce((v_snap.detalhamento -> 'composicao_despesas' -> d.key ->> 'nao_resultado')::numeric, 0)), 0)
        INTO v_folha
      FROM jsonb_each_text(v_snap.detalhamento -> 'despesas') d
      WHERE d.key LIKE '2.03%';

      -- Snapshot DEFASADO: título intercompany do mês (qualquer status) criado/alterado depois do cálculo
      -- da DRE — o IC sairia de uma receita que não o contém (ou um cancelado seguiria na receita).
      SELECT EXISTS (
        SELECT 1 FROM fin_contas_receber cr
        WHERE cr.company = v_emp AND cr.data_emissao >= v_ini AND cr.data_emissao < v_fim
          AND greatest(cr.created_at, cr.updated_at) > v_snap.calculated_at
          AND EXISTS (SELECT 1 FROM fin_ic_contrapartes c
                      WHERE c.empresa = cr.company AND c.omie_codigo_cliente = cr.omie_codigo_cliente
                        AND c.empresa_alvo = ANY (v_empresas) AND c.empresa_alvo <> v_emp)
      ) INTO v_defasado;
      IF v_defasado THEN v_motivo := 'snapshot_defasado'; EXIT; END IF;

      -- Intercompany: títulos CR da competência com cliente do grupo, agrupados pela chave da DRE. EXISTS (não
      -- JOIN): cliente mapeado para 2 empresas-alvo não conta o título 2 vezes.
      WITH ic AS (
        SELECT coalesce(nullif(cr.categoria_descricao, ''), nullif(cr.categoria_codigo, ''), 'Sem categoria') AS chave,
               sum(cr.valor_documento) AS valor
        FROM fin_contas_receber cr
        WHERE cr.company = v_emp AND cr.status_titulo <> 'CANCELADO'
          AND cr.data_emissao >= v_ini AND cr.data_emissao < v_fim
          AND EXISTS (SELECT 1 FROM fin_ic_contrapartes c
                      WHERE c.empresa = cr.company AND c.omie_codigo_cliente = cr.omie_codigo_cliente
                        AND c.empresa_alvo = ANY (v_empresas) AND c.empresa_alvo <> v_emp)
        GROUP BY 1
      ), comp AS (
        SELECT ic.chave, ic.valor, v_snap.detalhamento -> 'composicao_receitas' -> ic.chave AS linhas
        FROM ic
      )
      SELECT
        coalesce(sum(valor) FILTER (WHERE linhas ? 'receita_bruta'), 0),
        coalesce(bool_or(jsonb_typeof(linhas) = 'object' AND linhas ? 'receita_bruta'
                         AND (SELECT count(*) FROM jsonb_object_keys(linhas)) > 1), false),
        coalesce(bool_or(linhas ? 'receita_bruta' AND valor > (linhas ->> 'receita_bruta')::numeric + 0.01), false),
        -- chave do título IC ausente da composição = título que a DRE não viu (snapshot defasado)
        coalesce(bool_or(linhas IS NULL), false)
        INTO v_ic, v_ambigua, v_excede, v_defasado
      FROM comp;
      IF v_defasado THEN v_motivo := 'snapshot_defasado'; EXIT; END IF;
      IF v_ambigua THEN v_motivo := 'intercompany_chave_ambigua'; EXIT; END IF;
      IF v_excede THEN v_motivo := 'intercompany_excede_receita'; EXIT; END IF;

      v_ext := coalesce((v_snap.detalhamento -> 'extrato' -> 'incluido' -> 'por_linha' ->> 'receita_bruta')::numeric, 0);
      v_base := v_snap.receita_bruta - v_ic;
      IF v_base < 0 THEN v_motivo := 'base_negativa'; EXIT; END IF;
      -- Confiança também POR EMPRESA: extrato sem contraparte pequeno no grupo pode ser a fatia inteira de uma.
      IF v_ext > 0.02 * v_base THEN
        v_motivos_conf := v_motivos_conf || to_jsonb(format(
          '%s: receita bruta de extrato sem contraparte R$ %s (%s%% da base da empresa) — o extrato não traz o cliente, não dá para provar que não é intragrupo.',
          v_emp, to_char(round(v_ext, 2), 'FM999999999990D00'),
          CASE WHEN v_base > 0 THEN to_char(round(100 * v_ext / v_base, 1), 'FM99990D0') ELSE '—' END));
      END IF;

      v_folha_grupo := v_folha_grupo + v_folha;
      v_base_grupo := v_base_grupo + v_base;
      v_ext_grupo := v_ext_grupo + v_ext;
      v_linhas := v_linhas || jsonb_build_object(
        'company', v_emp,
        'receita_bruta', round(v_snap.receita_bruta, 2),
        'receita_intercompany', round(v_ic, 2),
        'base', round(v_base, 2),
        'receita_extrato_sem_contraparte', round(v_ext, 2),
        'folha_propria', round(v_folha, 2));
    END LOOP;
  END IF;

  IF v_motivo IS NULL AND NOT (v_base_grupo > 0) THEN v_motivo := 'sem_receita'; END IF;
  IF v_motivo IS NULL AND NOT (v_folha_grupo > 0) THEN v_motivo := 'sem_folha'; END IF;

  IF v_motivo IS NULL THEN
    -- Resíduo de centavo para a empresa de MAIOR base: Σ ajuste = 0 exato.
    SELECT l ->> 'company', (l ->> 'base')::numeric INTO v_maior, v_maior_base
    FROM jsonb_array_elements(v_linhas) l
    ORDER BY (l ->> 'base')::numeric DESC, l ->> 'company' LIMIT 1;
    FOR v_l IN SELECT * FROM jsonb_array_elements(v_linhas) LOOP
      v_pct := round((v_l ->> 'base')::numeric / round(v_base_grupo, 2), 6);
      IF v_l ->> 'company' <> v_maior THEN
        v_rateada := round(v_pct * round(v_folha_grupo, 2), 2);
        v_ajuste := v_rateada - (v_l ->> 'folha_propria')::numeric;
        v_soma_outros := v_soma_outros + v_ajuste;
        v_out := v_out || (v_l || jsonb_build_object('pct', v_pct, 'folha_rateada', v_rateada, 'ajuste', v_ajuste));
      END IF;
    END LOOP;
    FOR v_l IN SELECT * FROM jsonb_array_elements(v_linhas) LOOP
      IF v_l ->> 'company' = v_maior THEN
        v_ajuste := -v_soma_outros;
        v_out := v_out || (v_l || jsonb_build_object(
          'pct', round((v_l ->> 'base')::numeric / round(v_base_grupo, 2), 6),
          'folha_rateada', (v_l ->> 'folha_propria')::numeric + v_ajuste,
          'ajuste', v_ajuste));
      END IF;
    END LOOP;
    -- O critério é POR EMPRESA (se nenhuma passa de 2% da própria base, o grupo também não passa); o total
    -- do grupo entra só como contexto do aviso.
    IF jsonb_array_length(v_motivos_conf) > 0 THEN
      v_motivos_conf := to_jsonb(format(
        'Grupo: receita bruta de extrato sem contraparte R$ %s (%s%% da base do grupo).',
        to_char(round(v_ext_grupo, 2), 'FM999999999990D00'), to_char(round(100 * v_ext_grupo / v_base_grupo, 1), 'FM990D0')))
        || v_motivos_conf;
    END IF;
    v_confianca := CASE WHEN jsonb_array_length(v_motivos_conf) > 0 THEN 'baixa' ELSE 'alta' END;
  ELSE
    -- Degradado: o contexto conhecido fica, o número não.
    v_out := coalesce((SELECT jsonb_agg(l || jsonb_build_object('pct', NULL, 'folha_rateada', NULL, 'ajuste', NULL))
                       FROM jsonb_array_elements(v_linhas) l), '[]'::jsonb);
  END IF;

  RETURN jsonb_build_object(
    'versao', 'rateio-folha-v1',
    'ano', p_ano,
    'mes', p_mes,
    'rotulo', 'folha',
    'criterio', v_criterio,
    'vigencia_inicio', v_vig_ini,
    'origem', v_origem,
    'mapa_intercompany_lido_em', v_mapa,
    'motivo', v_motivo,
    'confianca', v_confianca,
    'motivos_confianca', v_motivos_conf,
    'folha_grupo', CASE WHEN v_motivo IS NULL THEN round(v_folha_grupo, 2) END,
    'base_grupo', CASE WHEN v_motivo IS NULL THEN round(v_base_grupo, 2) END,
    'receita_extrato_sem_contraparte', CASE WHEN v_motivo IS NULL THEN round(v_ext_grupo, 2) END,
    'empresas', v_out);
END
$fn$;

CREATE OR REPLACE FUNCTION public.fin_rateio_folha_ano(p_ano integer)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
  SELECT jsonb_agg(public.fin_rateio_folha_mes(p_ano, m) ORDER BY m) FROM generate_series(1, 12) m;
$fn$;

COMMENT ON FUNCTION public.fin_rateio_folha_mes(integer, integer) IS
  'Rateio gerencial da folha 2.03.* do grupo por % da receita bruta sem intercompany (contrato rateio-folha-v1). Σ ajuste = 0; motivo ≠ NULL ⇒ números NULL. Só master/service_role.';
COMMENT ON FUNCTION public.fin_rateio_folha_ano(integer) IS
  'fin_rateio_folha_mes dos 12 meses do ano (array em ordem de mês). Leitores: DRE gerencial e ponto de equilíbrio.';

REVOKE ALL ON FUNCTION public.fin_rateio_folha_mes(integer, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.fin_rateio_folha_ano(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fin_rateio_folha_mes(integer, integer) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fin_rateio_folha_ano(integer) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.fin_custo_rateio_sem_sobreposicao() FROM PUBLIC, anon, authenticated;

DO $post$
DECLARE
  r jsonb;
  r_vazio jsonb;
  v_soma numeric;
  v_legado record;
BEGIN
  SELECT * INTO v_legado FROM public.fin_custo_rateio WHERE company = 'oben' AND rotulo = 'folha' AND criterio = 'valor_fixo';
  IF NOT FOUND OR v_legado.valor_mensal_brl IS DISTINCT FROM 21700 OR v_legado.vigencia_fim IS DISTINCT FROM DATE '2023-01-01' THEN
    RAISE EXCEPTION 'POS_FALHOU: a linha de R$ 21,7k deveria estar preservada e com vigência fechada em 2023-01-01';
  END IF;
  IF (SELECT count(*) FROM public.fin_custo_rateio WHERE company = '_grupo' AND rotulo = 'folha'
        AND criterio = 'pct_receita_bruta_sem_ic' AND vigencia_fim IS NULL AND ativo) IS DISTINCT FROM 1::bigint THEN
    RAISE EXCEPTION 'POS_FALHOU: critério vigente _grupo/folha ausente ou duplicado';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.fin_custo_rateio'::regclass) THEN
    RAISE EXCEPTION 'POS_FALHOU: fin_custo_rateio sem RLS';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = 'public.fin_custo_rateio'::regclass AND polname = 'fin_custo_rateio_write_master')
     OR has_table_privilege('authenticated', 'public.fin_custo_rateio', 'INSERT')
     OR has_table_privilege('authenticated', 'public.fin_custo_rateio', 'UPDATE') THEN
    RAISE EXCEPTION 'POS_FALHOU: authenticated ainda escreve em fin_custo_rateio — o escritor é o script';
  END IF;
  IF has_function_privilege('anon', 'public.fin_rateio_folha_mes(integer,integer)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.fin_rateio_folha_ano(integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_FALHOU: anon executa a apuração do rateio';
  END IF;
  -- Por EXECUÇÃO: mês sem snapshot NÃO vira zero; out/26 (medido no pré-voo) sai com soma zero.
  r_vazio := public.fin_rateio_folha_mes(2019, 1);
  IF r_vazio ->> 'motivo' IS NULL OR r_vazio -> 'folha_grupo' IS DISTINCT FROM 'null'::jsonb THEN
    RAISE EXCEPTION 'POS_FALHOU: 2019-01 deveria degradar com motivo e sem número — veio %', r_vazio;
  END IF;
  r := public.fin_rateio_folha_mes(2026, 10);
  IF r ->> 'versao' IS DISTINCT FROM 'rateio-folha-v1' OR r ->> 'motivo' IS NOT NULL
     OR jsonb_array_length(r -> 'empresas') IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'POS_FALHOU: 2026-10 deveria sair apurado nas 3 empresas — veio %', left(r::text, 400);
  END IF;
  SELECT sum((e ->> 'ajuste')::numeric) INTO v_soma FROM jsonb_array_elements(r -> 'empresas') e;
  IF v_soma IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'POS_FALHOU: Σ ajuste de 2026-10 = % (deveria ser 0)', v_soma;
  END IF;
  RAISE NOTICE 'RATEIO_FOLHA_OK 2026-10 folha_grupo=% base_grupo=% confianca=%', r ->> 'folha_grupo', r ->> 'base_grupo', r ->> 'confianca';
END
$post$;

NOTIFY pgrst, 'reload schema';
