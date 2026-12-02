-- ============================================================
-- fin_movimentacoes — ESCOAMENTO único das ausências confirmadas (sem o teto por ciclo)
--
-- A RPC `fin_movimentacoes_marcar_ausencia` (db/2026-11-29-fin-movimentos-ausentes-omie.sql) remove
-- no máximo max(20, 2% da janela) por ciclo. Medido em 2026-12-02: oben com 1.892 pendentes, colacor
-- 632 e colacor_sc 310; a ~110 por ciclo, as baixas órfãs do Itaú/oben de set/26 (R$ 31.677,31)
-- levariam ~10 dias para sair. Precisão conferida antes: ~90% das marcadas têm linha VIVA com o mesmo
-- `omie_codigo_lancamento` (o Omie refez o movimento). Decisão do founder em 2026-12-01: escoar de uma vez.
--
-- A regra é a MESMA da RPC — só sai o que faltou em DOIS ciclos completos seguidos — lida de forma
-- conservadora no `fin_sync_log`, por empresa:
--   * `T_prev` = início da invocação que completou o PENÚLTIMO ciclo com `ausencia.marcou = true`. O ÚLTIMO
--     ciclo completo começou depois disso.
--   * sai a linha marcada ANTES de T_prev (1ª falta num ciclo anterior), que nada tocou desde T_prev (o
--     último ciclo não a viu — o upsert grava `updated_at` e limpa a marca), dentro da janela do ÚLTIMO
--     ciclo, sem conciliação. Arquivada inteira em `fin_movimentacoes_ausentes` antes de sair.
--   * empresa cujo último ciclo foi suspeito (viu menos da metade do universo) ou que não tem 2 ciclos
--     completos no log: nada sai.
-- Idempotente: re-rodar acha só o que um ciclo novo confirmar, pela mesma regra.
-- ============================================================

DO $escoar$
DECLARE
  r record;
  v_alvos int;
  v_arquivadas int;
  v_removidas int;
  v_total int := 0;
BEGIN
  FOR r IN
    WITH res AS (
      SELECT l.companies[1] AS company, l.started_at,
             jsonb_path_query_first(l.results, 'strict $.**.ausencia') AS a
        FROM public.fin_sync_log l
       WHERE l.action = 'sync_movimentacoes'
         AND array_length(l.companies, 1) = 1
    ), ok AS (
      SELECT company, started_at, a,
             row_number() OVER (PARTITION BY company ORDER BY started_at DESC) AS n
        FROM res
       WHERE a IS NOT NULL AND jsonb_typeof(a) = 'object' AND (a->>'marcou')::boolean
    )
    SELECT u.company,
           p.started_at                         AS t_prev,
           (u.a->'janela'->>'desde')::date       AS desde,
           (u.a->'janela'->>'ate')::date         AS ate,
           (u.a->>'vistas')::int                 AS vistas,
           (u.a->>'universo')::int               AS universo
      FROM ok u JOIN ok p ON p.company = u.company AND p.n = 2
     WHERE u.n = 1
  LOOP
    IF r.t_prev IS NULL OR r.desde IS NULL OR r.ate IS NULL OR r.desde > r.ate
       OR r.vistas IS NULL OR r.universo IS NULL OR r.vistas * 2 < r.universo THEN
      RAISE NOTICE 'escoar %: último ciclo sem janela legível ou suspeito — nada sai', r.company;
      CONTINUE;
    END IF;

    CREATE TEMP TABLE IF NOT EXISTS _escoar (id uuid PRIMARY KEY, t_prev timestamptz) ON COMMIT DROP;
    DELETE FROM _escoar;
    INSERT INTO _escoar (id, t_prev)
    SELECT m.id, r.t_prev
      FROM public.fin_movimentacoes m
     WHERE m.company = r.company
       AND m.ausente_omie_desde IS NOT NULL
       AND m.ausente_omie_desde < r.t_prev
       AND m.updated_at < r.t_prev
       AND m.data_movimento BETWEEN r.desde AND r.ate
       AND NOT EXISTS (SELECT 1 FROM public.fin_conciliacao c WHERE c.mov_id = m.id);
    GET DIAGNOSTICS v_alvos = ROW_COUNT;

    WITH arq AS (
      INSERT INTO public.fin_movimentacoes_ausentes
        (id, company, omie_ncodmov, data_movimento, categoria_descricao, natureza, valor,
         ausente_omie_desde, ciclo_iniciado_em, linha)
      SELECT m.id, m.company, m.omie_ncodmov, m.data_movimento, m.categoria_descricao, m.natureza, m.valor,
             m.ausente_omie_desde, e.t_prev, to_jsonb(m)
        FROM public.fin_movimentacoes m JOIN _escoar e ON e.id = m.id
      ON CONFLICT (id) DO NOTHING
      RETURNING id
    )
    SELECT count(*) INTO v_arquivadas FROM arq;

    DELETE FROM public.fin_movimentacoes m
     USING _escoar e
     WHERE m.id = e.id
       AND EXISTS (SELECT 1 FROM public.fin_movimentacoes_ausentes a WHERE a.id = m.id);
    GET DIAGNOSTICS v_removidas = ROW_COUNT;

    IF v_removidas IS DISTINCT FROM v_alvos THEN
      RAISE EXCEPTION 'ESCOAR_REMOCAO_PARCIAL: % alvos=% removidas=%', r.company, v_alvos, v_removidas;
    END IF;
    v_total := v_total + v_removidas;
    RAISE NOTICE 'escoar %: t_prev=% janela=%..% alvos=% arquivadas=% removidas=%',
      r.company, r.t_prev, r.desde, r.ate, v_alvos, v_arquivadas, v_removidas;
  END LOOP;

  -- teto de sanidade: o medido em 2026-12-02 eram ~2.830 pendentes nas 3 empresas
  IF v_total > 4000 THEN
    RAISE EXCEPTION 'ESCOAR_ALVOS_DEMAIS: % linhas (medido: ~2.830) — leia antes de remover', v_total;
  END IF;
  RAISE NOTICE 'escoar total removidas=%', v_total;
END
$escoar$;

DO $post$
BEGIN
  IF EXISTS (SELECT 1 FROM public.fin_movimentacoes m
              JOIN public.fin_movimentacoes_ausentes a ON a.id = m.id) THEN
    RAISE EXCEPTION 'POST FALHOU: linha arquivada continua em fin_movimentacoes (contaria em dobro)';
  END IF;
END
$post$;
