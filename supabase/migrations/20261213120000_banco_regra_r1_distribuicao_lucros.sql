-- ============================================================================================
-- banco_regra — R1_SOCIO_RETIRADA v2: a categoria proposta passa a ser "Distribuição de Lucros"
-- Decisão do founder (2026-12-13): a retirada do sócio é distribuição de lucros, o nome que já
-- existe no Omie da Colacor (2.03.76) e que será criado igual na Oben e na Colacor SC.
-- A v1 fica no histórico, desativada (banco_conciliacao guarda regra_codigo + regra_versao).
-- Idempotente; a transação é do executor (db:aplicar) — sem BEGIN/COMMIT aqui.
-- ============================================================================================

DO $pre$
BEGIN
  IF to_regclass('public.banco_regra') IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.banco_regra WHERE codigo = 'R1_SOCIO_RETIRADA' AND versao = 1) THEN
    RAISE EXCEPTION 'PRE FALHOU dependencia: banco_regra sem a R1_SOCIO_RETIRADA v1 (aplique a F2 20261212220000 antes).';
  END IF;
END
$pre$;

-- serializa com outro apply da mesma regra
LOCK TABLE public.banco_regra IN SHARE ROW EXCLUSIVE MODE;

-- 1o desativa a v1 (o indice unico parcial so admite UMA versao ativa por codigo)
UPDATE public.banco_regra SET ativa = false
 WHERE codigo = 'R1_SOCIO_RETIRADA' AND versao = 1 AND ativa
   AND NOT EXISTS (SELECT 1 FROM public.banco_regra WHERE codigo = 'R1_SOCIO_RETIRADA' AND versao > 2);

INSERT INTO public.banco_regra (codigo, versao, etapa, sentido, padrao, padrao_par, janela_dias, apelido_tipo,
                                estado_resultante, categoria, motivo, prioridade, ativa, descricao)
SELECT r.codigo, 2, r.etapa, r.sentido, r.padrao, r.padrao_par, r.janela_dias, r.apelido_tipo,
       r.estado_resultante, 'Distribuição de Lucros', r.motivo, r.prioridade, true,
       r.descricao || ' (v2: categoria Distribuição de Lucros, decisão do founder 2026-12-13)'
  FROM public.banco_regra r
 WHERE r.codigo = 'R1_SOCIO_RETIRADA' AND r.versao = 1
   AND NOT EXISTS (SELECT 1 FROM public.banco_regra WHERE codigo = 'R1_SOCIO_RETIRADA' AND versao > 2)
ON CONFLICT (codigo, versao) DO NOTHING;

DO $pos$
BEGIN
  -- so vale enquanto ninguem criou uma v3 (ai a v3 manda e esta migration nao mexe em nada)
  IF NOT EXISTS (SELECT 1 FROM public.banco_regra WHERE codigo = 'R1_SOCIO_RETIRADA' AND versao > 2)
     AND (SELECT count(*) FROM public.banco_regra
           WHERE codigo = 'R1_SOCIO_RETIRADA' AND ativa AND versao = 2
             AND categoria = 'Distribuição de Lucros' AND etapa = 'contraparte' AND apelido_tipo = 'socio') <> 1 THEN
    RAISE EXCEPTION 'POS FALHOU: R1_SOCIO_RETIRADA v2 (Distribuição de Lucros) nao ficou como a unica versao ativa.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.banco_regra WHERE codigo = 'R1_SOCIO_RETIRADA' AND versao = 1 AND NOT ativa) THEN
    RAISE EXCEPTION 'POS FALHOU: R1_SOCIO_RETIRADA v1 continua ativa.';
  END IF;
END
$pos$;
