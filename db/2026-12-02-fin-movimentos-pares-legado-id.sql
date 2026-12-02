-- ============================================================
-- fin_movimentacoes — 9 pares LEGADO (hash, sem nCodBaixa) + `-id` da MESMA baixa: arquiva e remove o legado
--
-- Achado da revisão Codex da v1.31 (#4412): até a v1.30, `rechavearLegadoSemId` lia o hash legado (63 bits)
-- como NÚMERO JSON, que arredonda acima de 2^53. O lookup falhava, o legado não era re-chaveado e o upsert
-- inseria a linha `-nCodBaixa` AO LADO dele: a baixa contava em DOBRO. A v1.31 lê o hash como texto (não
-- nascem pares novos) e, diante de um par que já existe, registra e mantém o legado (23505). Este script
-- limpa os que já existiam.
--
-- PROVA (2026-12-02, Omie read-only, `ListarMovimentos {nCodTitulo}` de cada título):
--   · para os 9 títulos, o Omie tem EXATAMENTE UMA baixa com a data, o valor e a natureza do par — a do
--     nCodBaixa da linha `-id`; o espelho tinha DUAS;
--   · o hash legado não é reproduzido por NENHUM movimento atual do título (o algoritmo foi conferido com 2
--     linhas de controle recém-gravadas, que bateram) ⇒ o legado é foto VELHA da mesma baixa, não outra.
-- Total do legado: R$ 5.034,46 (um par é MANP de R$ 0,00), mar–jun/26:
--   colacor 2 · colacor_sc 2 · oben 5.
--
-- Lista FECHADA (precisão > recall): só estes 9, cada um com guarda —
--   o legado existe com omie_ncodbaixa NULL e a chave hash listada; a gêmea tem a chave `-id`, a mesma
--   empresa, título, natureza, data, valor e conta; nenhum dos dois está conciliado.
-- Alvo presente que falha a guarda ⇒ ABORTA (nada sai). Alvo ausente: só segue se já estiver no arquivo
-- (re-rodada) — ausente sem arquivo ⇒ ABORTA (outro fenômeno, leia).
-- Arquiva a linha inteira em fin_movimentacoes_ausentes (jsonb, restaurável) antes de remover — o mesmo
-- molde de db/2026-12-01-fin-movimentos-chave-legada.sql. Idempotente.
-- Sem BEGIN/COMMIT: a transação é do executor (`bun run db:aplicar`).
-- ============================================================

DO $fix$
DECLARE
  v_alvos int;
  v_presentes int;
  v_validos int;
  v_ja_arquivados int;
  v_arquivadas int;
  v_removidas int;
  v_valor numeric;
BEGIN
  CREATE TEMP TABLE _pares (company text, legado text, baixa bigint) ON COMMIT DROP;
  INSERT INTO _pares VALUES
    ('colacor',    '7454513419140241416',  5156027691),
    ('colacor',    '4080250039216062438',  5171185006),
    ('colacor_sc', '6499338934549467987',  4062733386),
    ('colacor_sc', '4894323215764072407',  4075327911),
    ('oben',       '6932200058063934839', 12060658355),
    ('oben',       '7672895180629362719', 12101791399),
    ('oben',       '7716470428577343696', 12098847490),
    ('oben',       '3447439734644762493', 12101579827),
    ('oben',       '3028033418171079833', 12106043316);
  SELECT count(*) INTO v_alvos FROM _pares;

  -- Legado presente (pela chave hash, sem nCodBaixa).
  CREATE TEMP TABLE _presentes ON COMMIT DROP AS
  SELECT p.*, l.id AS legado_id
    FROM _pares p
    JOIN public.fin_movimentacoes l
      ON l.company = p.company AND l.omie_ncodmov = p.legado::bigint AND l.omie_ncodbaixa IS NULL;
  SELECT count(*) INTO v_presentes FROM _presentes;

  -- Guarda: gêmea `-id` idêntica e nenhum dos dois conciliado.
  CREATE TEMP TABLE _validos ON COMMIT DROP AS
  SELECT pr.legado_id
    FROM _presentes pr
    JOIN public.fin_movimentacoes l ON l.id = pr.legado_id
    JOIN public.fin_movimentacoes g
      ON g.company = pr.company AND g.omie_ncodbaixa = pr.baixa AND g.omie_ncodmov = -pr.baixa
     AND g.omie_codigo_lancamento IS NOT DISTINCT FROM l.omie_codigo_lancamento
     AND g.natureza IS NOT DISTINCT FROM l.natureza
     AND g.data_movimento = l.data_movimento
     AND g.valor = l.valor
     AND g.omie_ncodcc IS NOT DISTINCT FROM l.omie_ncodcc
     AND g.id <> l.id
   WHERE NOT EXISTS (SELECT 1 FROM public.fin_conciliacao c WHERE c.mov_id IN (l.id, g.id));
  SELECT count(*) INTO v_validos FROM _validos;
  IF v_validos IS DISTINCT FROM v_presentes THEN
    RAISE EXCEPTION 'PARES_LEGADO_GUARDA: % legado(s) presente(s), só % com gêmea -id idêntica e sem conciliação — nada removido, leia',
      v_presentes, v_validos;
  END IF;

  -- Ausente só vale se já estiver no arquivo (re-rodada).
  SELECT count(*) INTO v_ja_arquivados
    FROM _pares p
   WHERE NOT EXISTS (SELECT 1 FROM _presentes pr WHERE pr.legado = p.legado AND pr.company = p.company)
     AND EXISTS (SELECT 1 FROM public.fin_movimentacoes_ausentes a
                  WHERE a.company = p.company AND a.omie_ncodmov = p.legado AND a.linha ->> 'omie_ncodbaixa' IS NULL);
  IF v_presentes + v_ja_arquivados IS DISTINCT FROM v_alvos THEN
    RAISE EXCEPTION 'PARES_LEGADO_SUMIU: % alvo(s), % presente(s), % já arquivado(s) — legado ausente sem arquivo, leia',
      v_alvos, v_presentes, v_ja_arquivados;
  END IF;

  SELECT coalesce(sum(m.valor), 0) INTO v_valor
    FROM public.fin_movimentacoes m JOIN _validos v ON v.legado_id = m.id;

  WITH arq AS (
    INSERT INTO public.fin_movimentacoes_ausentes
      (id, company, omie_ncodmov, data_movimento, categoria_descricao, natureza, valor,
       ausente_omie_desde, ciclo_iniciado_em, linha)
    SELECT m.id, m.company, m.omie_ncodmov, m.data_movimento, m.categoria_descricao, m.natureza, m.valor,
           now(), now(), to_jsonb(m) || jsonb_build_object('_motivo_arquivo', 'par_legado_id_2026-12-02')
      FROM public.fin_movimentacoes m JOIN _validos v ON v.legado_id = m.id
    ON CONFLICT (id) DO NOTHING
    RETURNING id
  )
  SELECT count(*) INTO v_arquivadas FROM arq;

  DELETE FROM public.fin_movimentacoes m
   USING _validos v
   WHERE m.id = v.legado_id
     AND EXISTS (SELECT 1 FROM public.fin_movimentacoes_ausentes a WHERE a.id = m.id);
  GET DIAGNOSTICS v_removidas = ROW_COUNT;

  IF v_removidas IS DISTINCT FROM v_validos THEN
    RAISE EXCEPTION 'PARES_LEGADO_REMOCAO_PARCIAL: validos=% removidas=%', v_validos, v_removidas;
  END IF;

  RAISE NOTICE 'pares legado+id: alvos=% presentes=% ja_arquivados=% arquivadas=% removidas=% valor_removido=%',
    v_alvos, v_presentes, v_ja_arquivados, v_arquivadas, v_removidas, v_valor;
END
$fix$;

DO $post$
DECLARE
  v_sobra int;
  v_gemeas int;
BEGIN
  SELECT count(*) INTO v_sobra
    FROM public.fin_movimentacoes m
   WHERE (m.company, m.omie_ncodmov) IN (
     ('colacor', 7454513419140241416), ('colacor', 4080250039216062438),
     ('colacor_sc', 6499338934549467987), ('colacor_sc', 4894323215764072407),
     ('oben', 6932200058063934839), ('oben', 7672895180629362719), ('oben', 7716470428577343696),
     ('oben', 3447439734644762493), ('oben', 3028033418171079833));
  IF v_sobra > 0 THEN
    RAISE EXCEPTION 'POST FALHOU: % legado(s) da lista seguem em fin_movimentacoes', v_sobra;
  END IF;
  SELECT count(*) INTO v_gemeas
    FROM public.fin_movimentacoes m
   WHERE m.omie_ncodbaixa IN (5156027691, 5171185006, 4062733386, 4075327911, 12060658355, 12101791399,
                              12098847490, 12101579827, 12106043316)
     AND m.omie_ncodmov = -m.omie_ncodbaixa;
  IF v_gemeas IS DISTINCT FROM 9 THEN
    RAISE EXCEPTION 'POST FALHOU: % gêmea(s) -id presentes (esperado 9) — a baixa viva sumiu', v_gemeas;
  END IF;
  IF EXISTS (SELECT 1 FROM public.fin_movimentacoes m JOIN public.fin_movimentacoes_ausentes a ON a.id = m.id) THEN
    RAISE EXCEPTION 'POST FALHOU: linha arquivada continua em fin_movimentacoes (contaria em dobro)';
  END IF;
  RAISE NOTICE 'PARES_LEGADO_OK';
END
$post$;
