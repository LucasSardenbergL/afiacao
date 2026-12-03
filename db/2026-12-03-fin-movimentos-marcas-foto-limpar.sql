-- ============================================================================
-- fin_movimentacoes — limpa as 140 marcas de ausência da v1 em FOTOS sem nCodBaixa (título em aberto e previsão)
--
-- Contexto (docs/historico/dre-mapa-proprio-nao-resultado.md, Item 7): a RPC v1 de ausência marcava TODA linha da
-- janela que a varredura não via. O hash legado da chave leva `cStatus` e os valores, então a virada de status do
-- título em aberto (A VENCER → VENCE HOJE → ATRASADO) e a edição da previsão geravam chave NOVA, e a foto antiga
-- ganhava a marca. Revisão de 03/12 (CSV na pasta de notas da sessão p0-sync-movimentos), sem releitura do Omie:
--   * classe b (127): foto antiga de título em aberto, `valor` 0, com linha viva do mesmo título e grupo;
--   * classe c (13, R$ 2.359,36): 12 previsões de pedido/OS (provável faturamento/cancelamento) e 1 CONTA_A_RECEBER
--     RECEBIDO da oben (título 9788: R$ 297,70 marcado, R$ 459,80 vivo). O founder dispensou a releitura no Omie.
--
-- Por que LIMPAR (e não apagar nem manter):
--   * a marca não pesa em número nenhum nessas linhas: o único leitor que a respeita é a DRE-caixa
--     (omie-financeiro/caixa-por-baixa.ts), e ele só lê baixas bancárias (CONTA_CORRENTE_*, nCodBaixa > 0);
--   * a v2 nunca confirma chave de hash, e a v1.34 nem as elege: sem esta limpeza as 140 ficariam marcadas para
--     sempre, e `ausente_omie_desde` deixaria de significar "o Omie confirmou duas vezes que sumiu";
--   * apagar é decisão de remoção (v_teto), que segue do founder. Aqui nenhuma linha sai do espelho.
--
-- Precisão: só as 140 chaves da revisão (empresa + chave) E o predicado da classe (sem nCodBaixa, grupo de foto).
-- Idempotente: re-rodar não acha marca para limpar. Sem `updated_at`: a linha não foi "vista" pela varredura.
-- Aplicação: `bun run db:aplicar` (o executor dá a transação; o arquivo não leva BEGIN/COMMIT).
-- ============================================================================

CREATE TEMP TABLE _marcas_foto_140 (company text NOT NULL, chave bigint NOT NULL, classe text NOT NULL,
  PRIMARY KEY (company, chave)) ON COMMIT DROP;

INSERT INTO _marcas_foto_140 (company, chave, classe) VALUES
    ('colacor', 7287026321968106076, 'b'),
    ('colacor', 2437180511969951010, 'b'),
    ('colacor', 3455052219139863847, 'b'),
    ('colacor', 1091410867819655702, 'b'),
    ('colacor', 8314162005126022852, 'b'),
    ('colacor', 6541933735913805835, 'b'),
    ('colacor', 6135590621762399600, 'b'),
    ('colacor', 1283658384886607285, 'b'),
    ('colacor', 3418696894634733859, 'b'),
    ('colacor', 4997779892603029335, 'b'),
    ('colacor', 1018961767404263848, 'c'),
    ('colacor', 1377618658578270560, 'c'),
    ('colacor', 7479327402596696919, 'c'),
    ('colacor', 305635102612690456, 'c'),
    ('colacor', 726057930464181907, 'c'),
    ('colacor', 5405445677197744340, 'b'),
    ('colacor', 8490454830213919697, 'b'),
    ('colacor', 5575328148963274032, 'b'),
    ('colacor', 1595492851081538605, 'b'),
    ('colacor', 9204480932889934739, 'b'),
    ('colacor', 8148748149192714030, 'b'),
    ('colacor', 6470089871824417221, 'b'),
    ('colacor', 7812224847458082512, 'b'),
    ('colacor', 4087496446423490842, 'b'),
    ('colacor', 5629743007049236727, 'b'),
    ('colacor', 759524078778425052, 'b'),
    ('colacor', 887893775505253544, 'b'),
    ('colacor', 1913747857316322311, 'b'),
    ('colacor', 7841346746007665206, 'b'),
    ('colacor', 8034510586864894177, 'b'),
    ('colacor', 4376837634115490136, 'c'),
    ('colacor', 5718811910013869996, 'b'),
    ('colacor', 1136803539529794023, 'b'),
    ('colacor_sc', 3685774121223690723, 'b'),
    ('colacor_sc', 3220234958957971470, 'b'),
    ('colacor_sc', 898408453510762828, 'b'),
    ('colacor_sc', 139211267961248598, 'b'),
    ('colacor_sc', 7329563384324007883, 'b'),
    ('colacor_sc', 852283900597254111, 'c'),
    ('colacor_sc', 6050712583702732231, 'c'),
    ('colacor_sc', 8963861795272463142, 'b'),
    ('colacor_sc', 5616777510862835990, 'b'),
    ('colacor_sc', 366084439651023917, 'b'),
    ('colacor_sc', 1624879791579214215, 'b'),
    ('colacor_sc', 3594293145873339624, 'b'),
    ('colacor_sc', 5098611399929730213, 'b'),
    ('colacor_sc', 2007824283553081447, 'b'),
    ('colacor_sc', 4708864772694232487, 'b'),
    ('colacor_sc', 7708212345795932625, 'b'),
    ('colacor_sc', 8790484409455627974, 'b'),
    ('colacor_sc', 1413709021775667841, 'c'),
    ('colacor_sc', 4586428082284546536, 'b'),
    ('colacor_sc', 2960711864143412006, 'b'),
    ('colacor_sc', 6284047937574880779, 'b'),
    ('colacor_sc', 5210795146790296734, 'b'),
    ('colacor_sc', 85976334757186912, 'b'),
    ('colacor_sc', 8512058390266208309, 'b'),
    ('oben', 4504658868441532736, 'b'),
    ('oben', 4056906613675493447, 'b'),
    ('oben', 6224880388683751747, 'c'),
    ('oben', 6129688458566500240, 'b'),
    ('oben', 4288179772973626247, 'b'),
    ('oben', 7839446087588807643, 'b'),
    ('oben', 8878477221615460916, 'b'),
    ('oben', 7714587846000783931, 'b'),
    ('oben', 2840679238307544617, 'b'),
    ('oben', 286080661329413346, 'b'),
    ('oben', 6651480104945005765, 'b'),
    ('oben', 2722029258337178530, 'b'),
    ('oben', 4318944761510028864, 'b'),
    ('oben', 2751856642375893177, 'b'),
    ('oben', 2895442193817375659, 'b'),
    ('oben', 7996502669268894836, 'b'),
    ('oben', 8305150238981802770, 'b'),
    ('oben', 6326713400200642671, 'b'),
    ('oben', 8835169591980418077, 'b'),
    ('oben', 8609328674324535162, 'b'),
    ('oben', 5212831913000407829, 'b'),
    ('oben', 8895047686723758972, 'b'),
    ('oben', 2632722355105184327, 'b'),
    ('oben', 8059439090050355514, 'b'),
    ('oben', 538228423242633181, 'b'),
    ('oben', 3850189656268845824, 'b'),
    ('oben', 2872324620047491258, 'b'),
    ('oben', 5277324185738498111, 'b'),
    ('oben', 6966117669386273613, 'b'),
    ('oben', 9130393226103575728, 'b'),
    ('oben', 2634683699313099298, 'b'),
    ('oben', 4283629194371050279, 'b'),
    ('oben', 7582620038111123993, 'b'),
    ('oben', 7061381485468062167, 'b'),
    ('oben', 4602622579475505158, 'b'),
    ('oben', 8303470158951558609, 'b'),
    ('oben', 7914399321353592467, 'b'),
    ('oben', 7718809397248424848, 'b'),
    ('oben', 3765350609417250916, 'b'),
    ('oben', 6735420827625456453, 'b'),
    ('oben', 73900008685980861, 'b'),
    ('oben', 408748781769166844, 'b'),
    ('oben', 184861630420923950, 'b'),
    ('oben', 184976594090724761, 'b'),
    ('oben', 6293940483692154300, 'b'),
    ('oben', 6045437308901263156, 'b'),
    ('oben', 9191263607554037541, 'b'),
    ('oben', 2907101748004572356, 'b'),
    ('oben', 6348529697135086826, 'b'),
    ('oben', 204193133094440587, 'b'),
    ('oben', 5643947428135699216, 'b'),
    ('oben', 2769891845813328639, 'b'),
    ('oben', 5344853514546155366, 'b'),
    ('oben', 3246249669455404069, 'b'),
    ('oben', 8002886567429263834, 'b'),
    ('oben', 3339597092531829585, 'b'),
    ('oben', 8514754243677038384, 'b'),
    ('oben', 3112612195452171724, 'b'),
    ('oben', 4755483695242184482, 'b'),
    ('oben', 1076642364710243677, 'b'),
    ('oben', 7272459876241142073, 'b'),
    ('oben', 6621454652349991219, 'b'),
    ('oben', 8792839472626264250, 'b'),
    ('oben', 5317186961315251431, 'b'),
    ('oben', 8914051161547831404, 'b'),
    ('oben', 2997184332176611281, 'b'),
    ('oben', 5643257876112380773, 'b'),
    ('oben', 4053646277950257705, 'b'),
    ('oben', 2514999353915898324, 'b'),
    ('oben', 8277014727706928145, 'b'),
    ('oben', 3143387017170617023, 'b'),
    ('oben', 4905286993585062221, 'b'),
    ('oben', 2561707077397686424, 'b'),
    ('oben', 4076243549704530859, 'b'),
    ('oben', 4047980529203877046, 'b'),
    ('oben', 1220121468426556778, 'c'),
    ('oben', 6155711919892650126, 'c'),
    ('oben', 5398387960097338816, 'c'),
    ('oben', 7773537530503520156, 'b'),
    ('oben', 8250729955595294069, 'b'),
    ('oben', 2489531147713338616, 'b'),
    ('oben', 7604031944177302735, 'b'),
    ('oben', 1051429366471536267, 'b');

-- PRE: a lista tem 140; nenhuma marca da classe FORA da lista (uma marca nova seria surpresa: a v2 não marca hash);
-- toda marcada da lista é foto sem nCodBaixa de grupo de título/previsão.
DO $pre$
DECLARE
  v_lista int;
  v_fora int;
  v_estranhas int;
BEGIN
  SELECT count(*) INTO v_lista FROM _marcas_foto_140;
  IF v_lista IS DISTINCT FROM 140 THEN RAISE EXCEPTION 'PRE: lista com % chaves (esperado 140)', v_lista; END IF;

  SELECT count(*) INTO v_fora
    FROM public.fin_movimentacoes m
   WHERE m.ausente_omie_desde IS NOT NULL AND m.omie_ncodbaixa IS NULL
     AND m.categoria_descricao IN ('CONTA_A_RECEBER', 'CONTA_A_PAGAR', 'PREVISAO_PEDIDO_VENDA', 'PREVISAO_ORDEM_SERVICO')
     AND NOT EXISTS (SELECT 1 FROM _marcas_foto_140 l WHERE l.company = m.company AND l.chave = m.omie_ncodmov);
  IF v_fora IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'PRE: % marca(s) de foto fora da revisão de 03/12 — revisar antes', v_fora; END IF;

  SELECT count(*) INTO v_estranhas
    FROM public.fin_movimentacoes m JOIN _marcas_foto_140 l ON l.company = m.company AND l.chave = m.omie_ncodmov
   WHERE m.ausente_omie_desde IS NOT NULL
     AND (m.omie_ncodbaixa IS NOT NULL OR m.omie_ncodmov < 0
          OR m.categoria_descricao IS NULL
          OR m.categoria_descricao NOT IN ('CONTA_A_RECEBER', 'CONTA_A_PAGAR', 'PREVISAO_PEDIDO_VENDA', 'PREVISAO_ORDEM_SERVICO'));
  IF v_estranhas IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'PRE: % chave(s) da lista não são foto sem nCodBaixa', v_estranhas; END IF;
END
$pre$;

UPDATE public.fin_movimentacoes m
   SET ausente_omie_desde = NULL
  FROM _marcas_foto_140 l
 WHERE l.company = m.company AND l.chave = m.omie_ncodmov
   AND m.ausente_omie_desde IS NOT NULL
   AND m.omie_ncodbaixa IS NULL AND m.omie_ncodmov >= 0
   AND m.categoria_descricao IN ('CONTA_A_RECEBER', 'CONTA_A_PAGAR', 'PREVISAO_PEDIDO_VENDA', 'PREVISAO_ORDEM_SERVICO');

-- POST: nenhuma marca de foto sem nCodBaixa sobra (na lista ou fora dela); as linhas continuam no espelho.
DO $post$
DECLARE
  v_marcadas int;
  v_classe int;
BEGIN
  SELECT count(*) INTO v_marcadas
    FROM public.fin_movimentacoes m JOIN _marcas_foto_140 l ON l.company = m.company AND l.chave = m.omie_ncodmov
   WHERE m.ausente_omie_desde IS NOT NULL;
  IF v_marcadas IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'POST: % chave(s) da lista seguem marcadas', v_marcadas; END IF;

  SELECT count(*) INTO v_classe
    FROM public.fin_movimentacoes m
   WHERE m.ausente_omie_desde IS NOT NULL AND m.omie_ncodbaixa IS NULL
     AND m.categoria_descricao IN ('CONTA_A_RECEBER', 'CONTA_A_PAGAR', 'PREVISAO_PEDIDO_VENDA', 'PREVISAO_ORDEM_SERVICO');
  IF v_classe IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'POST: % marca(s) de foto sem nCodBaixa sobraram', v_classe; END IF;
  RAISE NOTICE 'POSCONDICAO_OK marcas de foto limpas';
END
$post$;
