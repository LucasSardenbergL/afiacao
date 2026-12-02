-- ============================================================================
-- fin_movimentacoes_marcar_ausencia — SUSPENDE a remoção (teto 0): só marca a falta
--
-- Revisão Codex retroativa (2026-12-02) achou P0 em caminhos que removem baixa VIVA do espelho:
--   * a mesma nCodBaixa muda de data no Omie para fora da janela: a edge descarta antes do upsert e a
--     RPC julga a data local, removendo-a em 2 ciclos;
--   * a sonda de fim de varredura pode saltar uma página quando o total declarado muda entre páginas;
--   * deslocamento entre páginas; `filtro_data_ate` manual numa retomada; `desde` que recua no fim do mês.
-- Até corrigir a edge, nenhum ciclo remove: `v_teto := 0` (LIMIT 0). A marca, a contagem de
-- `pendentes_remocao` e o resto do contrato ficam iguais. Tudo o que já saiu está em
-- fin_movimentacoes_ausentes (linha inteira em jsonb) e é restaurável.
-- Reverter: recriar com o corpo de db/2026-11-29-fin-movimentos-ausentes-omie.sql.
-- ============================================================================

-- TRAVA, antes de ler: ALTER sem efeito no objeto que a PRE guarda e este arquivo recria.
DO $trava$
BEGIN
  IF to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)') IS NOT NULL THEN
    ALTER FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date) VOLATILE;
  END IF;
END
$trava$;

-- PRE anti-deriva: md5 EXATO do corpo vivo ∈ {prod 2026-12-02 (recibo #1620), este}. Ausente ABORTA.
DO $pre$
DECLARE
  v_vivo text;
BEGIN
  SELECT md5(p.prosrc) INTO v_vivo
    FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('cb9c821c93a0cd7a038b064519504b39',   -- predecessor (prod 2026-12-02)
                                      'cfb4bf11d32c5685bb8e3f899f39e6ca') THEN                  -- este arquivo (medido em PG17)
    RAISE EXCEPTION 'PRE FALHOU: fin_movimentacoes_marcar_ausencia vivo (md5 %) nao e o predecessor nem este arquivo — releia a prod', v_vivo;
  END IF;
END
$pre$;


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
  v_teto := 0;  -- SUSPENSO 2026-12-02 (revisão Codex: P0 de remoção de baixa viva). Original: greatest(20, floor(v_universo * 0.02))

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
DECLARE
  v_src text;
BEGIN
  SELECT p.prosrc INTO v_src FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)');
  IF v_src IS NULL OR position('v_teto := 0;' in v_src) = 0 OR position('LIMIT v_teto' in v_src) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU [TETO]: a RPC nao esta com a remocao suspensa (v_teto := 0 / LIMIT v_teto)';
  END IF;
  IF has_function_privilege('anon', 'public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU [ACL]: EXECUTE fora de service_role-only';
  END IF;
END
$post$;
