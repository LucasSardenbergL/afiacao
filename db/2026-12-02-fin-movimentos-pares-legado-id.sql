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
-- Revisão Codex (0 P0): as 18 linhas são travadas (FOR UPDATE) ANTES da guarda — o sync não muda uma gêmea
-- entre a validação e o DELETE; o par é conferido contra os valores MEDIDOS (alteração igual nos dois lados
-- não passa); só apaga o que ESTA rodada arquivou (arquivo antigo com o mesmo UUID aborta); re-rodada só
-- aceita arquivo com a marca desta correção; o pós confere cada (empresa, baixa).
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
  -- Valores MEDIDOS em 2026-12-02 (psql-ro + Omie): o par tem de bater com eles, não só entre si.
  CREATE TEMP TABLE _pares (company text, legado bigint, baixa bigint, titulo bigint, natureza text,
                            data date, valor numeric, conta bigint) ON COMMIT DROP;
  INSERT INTO _pares VALUES
    ('colacor',    7454513419140241416,  5156027691,  5156027673, 'MANP', '2026-03-11',    0.00,  394054131),
    ('colacor',    4080250039216062438,  5171185006,  5169700113, 'BAXP', '2026-06-08',  200.61,  394054131),
    ('colacor_sc', 6499338934549467987,  4062733386,  4062733345, 'BAXP', '2026-05-15',  283.00, 3556818698),
    ('colacor_sc', 4894323215764072407,  4075327911,  4072341688, 'BAXP', '2026-06-15',  308.00, 3556818698),
    ('oben',       6932200058063934839, 12060658355, 12060658303, 'BAXR', '2026-03-05',  422.45, 8713019941),
    ('oben',       7672895180629362719, 12101791399, 12098537601, 'BAXR', '2026-06-11',  114.00, 8686372969),
    ('oben',       7716470428577343696, 12098847490, 12098749839, 'BAXR', '2026-05-27', 2000.00, 8693825504),
    ('oben',       3447439734644762493, 12101579827, 12099438568, 'BAXP', '2026-06-10',  750.00, 8693825504),
    ('oben',       3028033418171079833, 12106043316, 12106010392, 'BAXR', '2026-06-19',  956.40, 8713019941);
  SELECT count(*) INTO v_alvos FROM _pares;

  -- Trava legados E gêmeas antes de qualquer conferência (ordem estável). Uma conciliação nova do legado
  -- espera a trava (a FK pede FOR KEY SHARE); o sync espera o COMMIT.
  PERFORM 1
     FROM public.fin_movimentacoes m
     JOIN _pares p ON p.company = m.company AND m.omie_ncodmov IN (p.legado, -p.baixa)
    ORDER BY m.id
      FOR UPDATE OF m;

  CREATE TEMP TABLE _presentes ON COMMIT DROP AS
  SELECT p.*, l.id AS legado_id
    FROM _pares p
    JOIN public.fin_movimentacoes l
      ON l.company = p.company AND l.omie_ncodmov = p.legado AND l.omie_ncodbaixa IS NULL;
  SELECT count(*) INTO v_presentes FROM _presentes;

  -- Guarda: legado e gêmea batem com o MEDIDO; nenhum dos dois conciliado.
  CREATE TEMP TABLE _validos ON COMMIT DROP AS
  SELECT pr.legado_id
    FROM _presentes pr
    JOIN public.fin_movimentacoes l ON l.id = pr.legado_id
    JOIN public.fin_movimentacoes g
      ON g.company = pr.company AND g.omie_ncodbaixa = pr.baixa AND g.omie_ncodmov = -pr.baixa
   WHERE l.omie_codigo_lancamento = pr.titulo AND g.omie_codigo_lancamento = pr.titulo
     AND l.natureza = pr.natureza AND g.natureza = pr.natureza
     AND l.data_movimento = pr.data AND g.data_movimento = pr.data
     AND l.valor = pr.valor AND g.valor = pr.valor
     AND l.omie_ncodcc = pr.conta AND g.omie_ncodcc = pr.conta
     AND NOT EXISTS (SELECT 1 FROM public.fin_conciliacao c WHERE c.mov_id IN (l.id, g.id));
  SELECT count(*) INTO v_validos FROM _validos;
  IF v_validos IS DISTINCT FROM v_presentes THEN
    RAISE EXCEPTION 'PARES_LEGADO_GUARDA: % legado(s) presente(s), só % com gêmea -id igual ao medido e sem conciliação — nada removido, leia',
      v_presentes, v_validos;
  END IF;

  -- Ausente só vale se já estiver no arquivo POR ESTA correção (re-rodada).
  SELECT count(*) INTO v_ja_arquivados
    FROM _pares p
   WHERE NOT EXISTS (SELECT 1 FROM _presentes pr WHERE pr.legado = p.legado AND pr.company = p.company)
     AND EXISTS (SELECT 1 FROM public.fin_movimentacoes_ausentes a
                  WHERE a.company = p.company AND a.omie_ncodmov = p.legado::text
                    AND a.linha ->> '_motivo_arquivo' = 'par_legado_id_2026-12-02');
  IF v_presentes + v_ja_arquivados IS DISTINCT FROM v_alvos THEN
    RAISE EXCEPTION 'PARES_LEGADO_SUMIU: % alvo(s), % presente(s), % já arquivado(s) — legado ausente sem arquivo desta correção, leia',
      v_alvos, v_presentes, v_ja_arquivados;
  END IF;

  SELECT coalesce(sum(m.valor), 0) INTO v_valor
    FROM public.fin_movimentacoes m JOIN _validos v ON v.legado_id = m.id;

  CREATE TEMP TABLE _arquivados (id uuid) ON COMMIT DROP;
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
  INSERT INTO _arquivados SELECT id FROM arq;
  SELECT count(*) INTO v_arquivadas FROM _arquivados;
  -- Arquivo ANTIGO com o mesmo UUID não autoriza apagar a versão atual (Codex P1).
  IF v_arquivadas IS DISTINCT FROM v_validos THEN
    RAISE EXCEPTION 'PARES_LEGADO_ARQUIVO_PREEXISTENTE: validos=% arquivadas_agora=% — já há arquivo com o mesmo id, leia',
      v_validos, v_arquivadas;
  END IF;

  DELETE FROM public.fin_movimentacoes m
   USING _arquivados a
   WHERE m.id = a.id;
  GET DIAGNOSTICS v_removidas = ROW_COUNT;

  IF v_removidas IS DISTINCT FROM v_validos THEN
    RAISE EXCEPTION 'PARES_LEGADO_REMOCAO_PARCIAL: validos=% removidas=%', v_validos, v_removidas;
  END IF;

  RAISE NOTICE 'pares legado+id: alvos=% presentes=% ja_arquivados=% arquivadas=% removidas=% valor_removido=%',
    v_alvos, v_presentes, v_ja_arquivados, v_arquivadas, v_removidas, v_valor;

  -- PÓS (na mesma transação): nenhum legado da lista ficou; CADA (empresa, baixa) tem sua gêmea -id.
  IF EXISTS (SELECT 1 FROM _pares p JOIN public.fin_movimentacoes m
                ON m.company = p.company AND m.omie_ncodmov = p.legado) THEN
    RAISE EXCEPTION 'POST FALHOU: legado da lista segue em fin_movimentacoes';
  END IF;
  IF EXISTS (SELECT 1 FROM _pares p
              WHERE NOT EXISTS (SELECT 1 FROM public.fin_movimentacoes g
                                 WHERE g.company = p.company AND g.omie_ncodbaixa = p.baixa AND g.omie_ncodmov = -p.baixa)) THEN
    RAISE EXCEPTION 'POST FALHOU: gêmea -id ausente para algum par — a baixa viva sumiu';
  END IF;
  IF EXISTS (SELECT 1 FROM public.fin_movimentacoes m JOIN public.fin_movimentacoes_ausentes a ON a.id = m.id) THEN
    RAISE EXCEPTION 'POST FALHOU: linha arquivada continua em fin_movimentacoes (contaria em dobro)';
  END IF;
  RAISE NOTICE 'PARES_LEGADO_OK';
END
$fix$;
