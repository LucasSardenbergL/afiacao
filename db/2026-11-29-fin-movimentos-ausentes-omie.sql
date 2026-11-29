-- Movimentos que o Omie deixou de devolver (baixa estornada/refeita, previsão apagada) — achado da
-- conferência de saldo (item 7, docs/historico/dre-mapa-proprio-nao-resultado.md): o sync de
-- `fin_movimentacoes` só faz upsert, nunca remove. Uma baixa estornada no Omie fica no espelho para
-- sempre e conta como saída/entrada que não existe. Itaú/oben set/26: 2 BAXP órfãs = R$ 31.677,31,
-- exatamente a divergência N1; 8 das 11 divergências de ago–out fecham no centavo sem as órfãs.
--
-- Mecanismo (escritor único: a edge omie-financeiro, via service_role):
--   - Cada ciclo de varredura do ListarMovimentos (do topo PROVADO até a página 1, retomável entre
--     invocações) grava `fin_sync_cursor.ciclo_iniciado_em` no arranque. Toda linha vista no ciclo
--     recebe `updated_at` do ciclo e tem a ausência LIMPA pelo próprio upsert.
--   - Ao COMPLETAR o ciclo, a edge chama `fin_movimentacoes_marcar_ausencia`: linha da janela do ciclo
--     não vista ⇒ 1ª falta (`ausente_omie_desde`, a linha segue contando); linha que já faltava num ciclo
--     ANTERIOR e faltou de novo ⇒ é ARQUIVADA em `fin_movimentacoes_ausentes` (linha inteira em jsonb) e
--     REMOVIDA de `fin_movimentacoes`. Dois ciclos completos seguidos: uma página que deslize durante a
--     leitura não remove um movimento real. Reaparecer no Omie antes da 2ª falta desfaz a marca.
--   - Remover (e não marcar) corrige de uma vez os ~16 leitores da tabela (DRE caixa, DFC realizado,
--     extrato, NCG, crédito, 4 cópias da lógica de baixas) — decisão do founder, 2026-11-29. O arquivo
--     permite restaurar (INSERT … SELECT (jsonb_populate_record(NULL::fin_movimentacoes, linha)).*).
--   - Linha referenciada por `fin_conciliacao` não é removida (fica marcada e é contada como retida).
--   - Ciclo suspeito (viu < 50% do universo da janela) ⇒ não marca nem remove nada (fail-closed).

ALTER TABLE public.fin_movimentacoes
  ADD COLUMN IF NOT EXISTS ausente_omie_desde timestamptz;

COMMENT ON COLUMN public.fin_movimentacoes.ausente_omie_desde IS
  '1ª varredura completa do ListarMovimentos que NÃO devolveu esta linha (edge omie-financeiro). NULL = vista no último ciclo. Faltar de novo no ciclo seguinte arquiva e remove a linha (fin_movimentacoes_ausentes).';

CREATE TABLE IF NOT EXISTS public.fin_movimentacoes_ausentes (
  id uuid PRIMARY KEY,                       -- o id que a linha tinha em fin_movimentacoes
  company text NOT NULL,
  omie_ncodmov text,
  data_movimento date,
  categoria_descricao text,
  natureza text,
  valor numeric,
  ausente_omie_desde timestamptz NOT NULL,   -- 1ª falta
  arquivado_em timestamptz NOT NULL DEFAULT now(),  -- 2ª falta (remoção)
  ciclo_iniciado_em timestamptz NOT NULL,    -- arranque do ciclo que confirmou
  linha jsonb NOT NULL                       -- a linha inteira, para restaurar
);

CREATE INDEX IF NOT EXISTS idx_fin_mov_ausentes_company_data
  ON public.fin_movimentacoes_ausentes (company, data_movimento);

ALTER TABLE public.fin_movimentacoes_ausentes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS fin_movimentacoes_ausentes_select ON public.fin_movimentacoes_ausentes;
CREATE POLICY fin_movimentacoes_ausentes_select ON public.fin_movimentacoes_ausentes
  FOR SELECT TO authenticated USING (public.fin_user_can_access(company));

-- Escritor único: a RPC abaixo, chamada pela edge com service_role.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.fin_movimentacoes_ausentes FROM authenticated, anon;
REVOKE ALL ON public.fin_movimentacoes_ausentes FROM anon;

ALTER TABLE public.fin_sync_cursor
  ADD COLUMN IF NOT EXISTS ciclo_iniciado_em timestamptz;

COMMENT ON COLUMN public.fin_sync_cursor.ciclo_iniciado_em IS
  'Arranque (relógio da edge) do ciclo de varredura em curso. NULL = ciclo de antes do mecanismo: ao completar, não marca ausência.';

CREATE OR REPLACE FUNCTION public.fin_movimentacoes_marcar_ausencia(
  p_company text,
  p_ciclo_iniciado_em timestamptz,
  p_desde date,
  p_ate date
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'public'
AS $fn$
DECLARE
  v_universo bigint;
  v_vistas bigint;
  v_removidas bigint := 0;
  v_retidas bigint := 0;
  v_teto bigint;
  v_pendentes bigint := 0;
  v_fechado_ate date;
  v_removidas_fechado bigint := 0;
  v_novas bigint := 0;
  v_revividas bigint := 0;
BEGIN
  IF p_company IS NULL OR p_ciclo_iniciado_em IS NULL OR p_desde IS NULL OR p_ate IS NULL THEN
    RAISE EXCEPTION 'AUSENCIA_ARGUMENTO_NULO' USING ERRCODE = '22004';
  END IF;
  IF p_desde > p_ate THEN
    RAISE EXCEPTION 'AUSENCIA_JANELA_INVERTIDA % > %', p_desde, p_ate USING ERRCODE = '22023';
  END IF;
  IF p_ciclo_iniciado_em > now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'AUSENCIA_CICLO_NO_FUTURO %', p_ciclo_iniciado_em USING ERRCODE = '22023';
  END IF;

  SELECT count(*), count(*) FILTER (WHERE updated_at >= p_ciclo_iniciado_em)
    INTO v_universo, v_vistas
    FROM fin_movimentacoes
   WHERE company = p_company AND data_movimento BETWEEN p_desde AND p_ate;

  -- Ciclo que viu menos da metade do que o espelho já tem na janela não prova nada.
  IF v_universo = 0 OR v_vistas * 2 < v_universo THEN
    RETURN jsonb_build_object('contrato', 'ausencia-v1', 'marcou', false, 'motivo', 'ciclo_suspeito',
                              'universo', v_universo, 'vistas', v_vistas);
  END IF;

  -- Vista no ciclo ⇒ não está ausente (o upsert já limpa; aqui é a rede).
  UPDATE fin_movimentacoes
     SET ausente_omie_desde = NULL
   WHERE company = p_company AND data_movimento BETWEEN p_desde AND p_ate
     AND updated_at >= p_ciclo_iniciado_em
     AND ausente_omie_desde IS NOT NULL;
  GET DIAGNOSTICS v_revividas = ROW_COUNT;

  -- Já faltava num ciclo ANTERIOR e faltou de novo ⇒ arquiva e remove (menos a referenciada pela conciliação).
  SELECT count(*) INTO v_retidas
    FROM fin_movimentacoes m
   WHERE m.company = p_company AND m.data_movimento BETWEEN p_desde AND p_ate
     AND m.updated_at < p_ciclo_iniciado_em
     AND m.ausente_omie_desde IS NOT NULL AND m.ausente_omie_desde < p_ciclo_iniciado_em
     AND EXISTS (SELECT 1 FROM fin_conciliacao c WHERE c.mov_id = m.id);

  -- Teto por ciclo (revisão adversarial): um sumiço em massa no Omie não esvazia o espelho de uma vez — sai
  -- no máximo max(20, 2% da janela), as marcadas há mais tempo primeiro; o resto fica marcado e é contado
  -- em `pendentes_remocao` (o acúmulo legítimo escoa em alguns ciclos, e o anômalo aparece no resultado).
  v_teto := greatest(20, floor(v_universo * 0.02))::bigint;

  -- Último mês FECHADO e aprovado (mesma regra do fin_period_lock_trigger): remoção nele é contada à parte.
  SELECT (make_date(f.ano, f.mes, 1) + interval '1 month - 1 day')::date INTO v_fechado_ate
    FROM fin_fechamentos f
   WHERE f.company = p_company AND f.status = 'fechado' AND f.aprovado_em IS NOT NULL
   ORDER BY f.ano DESC, f.mes DESC LIMIT 1;

  WITH cand AS (
    SELECT m.id
      FROM fin_movimentacoes m
     WHERE m.company = p_company AND m.data_movimento BETWEEN p_desde AND p_ate
       AND m.updated_at < p_ciclo_iniciado_em
       AND m.ausente_omie_desde IS NOT NULL AND m.ausente_omie_desde < p_ciclo_iniciado_em
       AND NOT EXISTS (SELECT 1 FROM fin_conciliacao c WHERE c.mov_id = m.id)
     ORDER BY m.ausente_omie_desde, m.id
     LIMIT v_teto
  ), alvo AS (
    DELETE FROM fin_movimentacoes m
     USING cand
     WHERE m.id = cand.id
    RETURNING m.*
  ), arq AS (
    INSERT INTO fin_movimentacoes_ausentes
      (id, company, omie_ncodmov, data_movimento, categoria_descricao, natureza, valor,
       ausente_omie_desde, ciclo_iniciado_em, linha)
    SELECT a.id, a.company, a.omie_ncodmov, a.data_movimento, a.categoria_descricao, a.natureza, a.valor,
           a.ausente_omie_desde, p_ciclo_iniciado_em, to_jsonb(a)
      FROM alvo a
    ON CONFLICT (id) DO NOTHING
    RETURNING id
  )
  SELECT count(*), count(*) FILTER (WHERE v_fechado_ate IS NOT NULL AND a.data_movimento <= v_fechado_ate)
    INTO v_removidas, v_removidas_fechado
    FROM arq JOIN alvo a ON a.id = arq.id;

  SELECT count(*) INTO v_pendentes
    FROM fin_movimentacoes m
   WHERE m.company = p_company AND m.data_movimento BETWEEN p_desde AND p_ate
     AND m.updated_at < p_ciclo_iniciado_em
     AND m.ausente_omie_desde IS NOT NULL AND m.ausente_omie_desde < p_ciclo_iniciado_em
     AND NOT EXISTS (SELECT 1 FROM fin_conciliacao c WHERE c.mov_id = m.id);

  -- 1ª falta.
  UPDATE fin_movimentacoes
     SET ausente_omie_desde = now()
   WHERE company = p_company AND data_movimento BETWEEN p_desde AND p_ate
     AND updated_at < p_ciclo_iniciado_em
     AND ausente_omie_desde IS NULL;
  GET DIAGNOSTICS v_novas = ROW_COUNT;

  RETURN jsonb_build_object('contrato', 'ausencia-v1', 'marcou', true,
                            'universo', v_universo, 'vistas', v_vistas, 'revividas', v_revividas,
                            'primeira_falta', v_novas, 'removidas', v_removidas, 'retidas_conciliacao', v_retidas,
                            'teto_remocao', v_teto, 'pendentes_remocao', v_pendentes,
                            'removidas_periodo_fechado', v_removidas_fechado, 'fechado_ate', v_fechado_ate);
END
$fn$;

REVOKE ALL ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date) FROM anon;
REVOKE ALL ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date) TO service_role;

DO $post$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                  AND table_name = 'fin_movimentacoes' AND column_name = 'ausente_omie_desde') THEN
    RAISE EXCEPTION 'POS_FALHOU: coluna ausente_omie_desde ausente';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.fin_movimentacoes_ausentes'::regclass) THEN
    RAISE EXCEPTION 'POS_FALHOU: fin_movimentacoes_ausentes sem RLS';
  END IF;
  IF has_table_privilege('authenticated', 'public.fin_movimentacoes_ausentes', 'INSERT')
     OR has_table_privilege('authenticated', 'public.fin_movimentacoes_ausentes', 'DELETE') THEN
    RAISE EXCEPTION 'POS_FALHOU: authenticated escreve em fin_movimentacoes_ausentes';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                  AND table_name = 'fin_sync_cursor' AND column_name = 'ciclo_iniciado_em') THEN
    RAISE EXCEPTION 'POS_FALHOU: coluna fin_sync_cursor.ciclo_iniciado_em ausente';
  END IF;
  IF has_function_privilege('anon', 'public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_FALHOU: marcar_ausencia executável fora do service_role';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_FALHOU: service_role sem EXECUTE em marcar_ausencia';
  END IF;
  RAISE NOTICE 'ausencia-v1: colunas, cursor e RPC no ar';
END
$post$;
