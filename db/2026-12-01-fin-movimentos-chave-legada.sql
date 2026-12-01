-- ============================================================
-- fin_movimentacoes — duplicatas de CHAVE LEGADA: arquiva, remove e VALIDA a constraint
--
-- Achado da medição da v1.22 (db/2026-11-29-fin-movimentos-ausentes-omie.sql): na oben, TODO ciclo
-- completo abortava a RPC `fin_movimentacoes_marcar_ausencia` com
--   new row for relation "fin_movimentacoes" violates check constraint "fin_movimentacoes_chave_baixa"
-- A constraint nasceu NOT VALID; o Postgres revalida o CHECK em todo UPDATE, e o UPDATE que marca a
-- 1ª falta tocava 4 linhas de chave ANTIGA (omie_ncodmov = hash, não `-omie_ncodbaixa`). A transação
-- inteira da oben voltava — nada marcado, nada removido (falha fechada, mas a oben ficou de fora).
--
-- As 4 linhas (oben, BAXR, set–out/26, R$ 3.830,60) têm, cada uma, uma GÊMEA de chave certa
-- (mesma empresa, mesma baixa, mesmo valor, mesma data) que o sync mantém viva: contavam em DOBRO.
--
-- Este script, numa transação só (o executor `db:aplicar` dá o envelope):
--   1. arquiva em fin_movimentacoes_ausentes (linha inteira em jsonb, restaurável) e REMOVE só a linha
--      que viola a constraint E tem gêmea válida idêntica E não está conciliada;
--   2. se sobrar QUALQUER violadora, aborta (precisão > recall: o que não é duplicata provada não sai);
--   3. VALIDATE CONSTRAINT — dali em diante nenhuma linha fora da regra pode existir, e um UPDATE da
--      RPC não esbarra mais em legado.
-- Idempotente: re-rodar não acha alvo, e validar uma constraint já validada é no-op.
-- ============================================================

DO $fix$
DECLARE
  v_alvos int;
  v_arquivadas int;
  v_removidas int;
  v_sobra int;
BEGIN
  CREATE TEMP TABLE _chave_legada ON COMMIT DROP AS
  SELECT m.id
    FROM public.fin_movimentacoes m
   WHERE m.omie_ncodbaixa IS NOT NULL
     AND m.omie_ncodmov IS DISTINCT FROM -m.omie_ncodbaixa
     AND EXISTS (
       SELECT 1 FROM public.fin_movimentacoes g
        WHERE g.company = m.company
          AND g.omie_ncodbaixa = m.omie_ncodbaixa
          AND g.omie_ncodmov = -g.omie_ncodbaixa
          AND g.valor = m.valor
          AND g.data_movimento = m.data_movimento
          AND g.id <> m.id)
     AND NOT EXISTS (SELECT 1 FROM public.fin_conciliacao c WHERE c.mov_id = m.id);

  SELECT count(*) INTO v_alvos FROM _chave_legada;
  -- teto de sanidade: o medido em 2026-12-01 eram 4; muito mais que isso é outro fenômeno, pare e leia
  IF v_alvos > 20 THEN
    RAISE EXCEPTION 'CHAVE_LEGADA_ALVOS_DEMAIS: % linhas (medido: 4) — leia antes de remover', v_alvos;
  END IF;

  WITH arq AS (
    INSERT INTO public.fin_movimentacoes_ausentes
      (id, company, omie_ncodmov, data_movimento, categoria_descricao, natureza, valor,
       ausente_omie_desde, ciclo_iniciado_em, linha)
    SELECT m.id, m.company, m.omie_ncodmov, m.data_movimento, m.categoria_descricao, m.natureza, m.valor,
           now(), now(), to_jsonb(m)
      FROM public.fin_movimentacoes m JOIN _chave_legada l ON l.id = m.id
    ON CONFLICT (id) DO NOTHING
    RETURNING id
  )
  SELECT count(*) INTO v_arquivadas FROM arq;

  -- só remove o que está no arquivo (recém-arquivado ou de uma rodada anterior que caiu antes do DELETE)
  DELETE FROM public.fin_movimentacoes m
   USING _chave_legada l
   WHERE m.id = l.id
     AND EXISTS (SELECT 1 FROM public.fin_movimentacoes_ausentes a WHERE a.id = m.id);
  GET DIAGNOSTICS v_removidas = ROW_COUNT;

  IF v_removidas IS DISTINCT FROM v_alvos THEN
    RAISE EXCEPTION 'CHAVE_LEGADA_REMOCAO_PARCIAL: alvos=% removidas=%', v_alvos, v_removidas;
  END IF;

  SELECT count(*) INTO v_sobra
    FROM public.fin_movimentacoes m
   WHERE NOT (((m.omie_ncodbaixa IS NULL) AND (m.omie_ncodmov >= 0))
           OR ((m.omie_ncodbaixa IS NOT NULL) AND (m.omie_ncodbaixa > 0) AND (m.omie_ncodmov = (- m.omie_ncodbaixa))));
  IF v_sobra > 0 THEN
    RAISE EXCEPTION 'CHAVE_LEGADA_SOBRA: % linha(s) violam fin_movimentacoes_chave_baixa sem gêmea provada — não removo, leia', v_sobra;
  END IF;

  RAISE NOTICE 'chave legada: alvos=% arquivadas=% removidas=%', v_alvos, v_arquivadas, v_removidas;
END
$fix$;

ALTER TABLE public.fin_movimentacoes VALIDATE CONSTRAINT fin_movimentacoes_chave_baixa;

DO $post$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
                  WHERE conname = 'fin_movimentacoes_chave_baixa'
                    AND conrelid = 'public.fin_movimentacoes'::regclass
                    AND convalidated) THEN
    RAISE EXCEPTION 'POST FALHOU: fin_movimentacoes_chave_baixa segue NOT VALID — o UPDATE da RPC de ausência ainda pode abortar';
  END IF;
  IF EXISTS (SELECT 1 FROM public.fin_movimentacoes m
              JOIN public.fin_movimentacoes_ausentes a ON a.id = m.id) THEN
    RAISE EXCEPTION 'POST FALHOU: linha arquivada continua em fin_movimentacoes (contaria em dobro)';
  END IF;
END
$post$;
