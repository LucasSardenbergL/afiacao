-- FASE 0 / PR0.3 — Relatório exploratório fiscal e de margem do espelho de NF de venda (Oben). SÓ LEITURA.
-- Programa: Auditoria Fiscal e de Margem (docs/superpowers/specs/2026-12-12-auditoria-fiscal-margem-design.md).
-- Leitura e conclusões: docs/historico/fiscal-fase0-medicao.md (seção PR0.3). Entregue ao revisor fiscal.
--
-- Como rodar (no Mac):
--   ~/.config/afiacao/psql-ro -q -v ON_ERROR_STOP=1 -f db/2026-12-12-fiscal-fase0-relatorio-exploratorio-oben.sql
--   Só conta se a última linha for RELATORIO_FIM_OK e o exit for 0.
--
-- Regras do relatório (money-path): ausente ≠ zero. Todo total vem com a sua COBERTURA (itens/valor em que o
-- campo existe), porque SUM ignora NULL. nCMCUnitario = 0 é sentinela "sem movimento", não custo zero: fica fora
-- da margem. IBS/CBS de 2026 destacado é teste, não custo. O espelho NÃO tem CST, ST retida, UF do destinatário
-- nem indIEDest — esses vêm da amostra de XML do PR0.2, não daqui.
-- Base: venda_items_history OBEN, menos as NFs que o PR0.1/PR0.2 provaram não ser venda NÃO estão filtradas aqui
-- (o espelho não sabe quais são) — o viés é de ~1,8% do valor, declarado no histórico.

\pset footer off

-- 0) Universo e cobertura de cada campo usado abaixo.
SELECT count(*) AS itens, count(DISTINCT nfe_chave_acesso) AS nfs, round(sum(valor_total)) AS vprod_bruto,
       round(sum((raw_data->'prod'->>'vDesc')::numeric)) AS vdesc,
       count(*) FILTER (WHERE raw_data->'prod' ? 'vICMS') AS itens_com_vicms,
       count(*) FILTER (WHERE (raw_data->'prod'->>'nCMCUnitario')::numeric > 0) AS itens_com_cmc,
       round(100.0 * sum(valor_total) FILTER (WHERE (raw_data->'prod'->>'nCMCUnitario')::numeric > 0)
             / sum(valor_total), 1) AS pct_valor_com_cmc,
       min(data_emissao) AS de, max(data_emissao) AS ate
  FROM public.venda_items_history WHERE empresa = 'OBEN';

-- 1) Pareto de SKUs por receita líquida (vProd − vDesc): quantos SKUs fazem 50/80/95%.
WITH s AS (
  SELECT sku_codigo, sum(valor_total - coalesce((raw_data->'prod'->>'vDesc')::numeric, 0)) AS liq
    FROM public.venda_items_history WHERE empresa = 'OBEN' GROUP BY 1
), r AS (
  SELECT sku_codigo, liq, sum(liq) OVER (ORDER BY liq DESC, sku_codigo) / sum(liq) OVER () AS acum FROM s
)
SELECT count(*) AS skus_total,
       count(*) FILTER (WHERE acum <= 0.50) + 1 AS skus_50pct,
       count(*) FILTER (WHERE acum <= 0.80) + 1 AS skus_80pct,
       count(*) FILTER (WHERE acum <= 0.95) + 1 AS skus_95pct
  FROM r;

-- 2) Pareto de cenários fiscais visíveis no espelho: CFOP × família (NCM 4 dígitos) × origem.
SELECT cfop, left(sku_ncm, 4) AS ncm4, raw_data->'prod'->>'cOrigem' AS origem,
       count(DISTINCT nfe_chave_acesso) AS nfs, count(*) AS itens,
       round(sum(valor_total - coalesce((raw_data->'prod'->>'vDesc')::numeric, 0))) AS receita_liq,
       round(100.0 * sum(valor_total) / sum(sum(valor_total)) OVER (), 1) AS pct,
       round(avg((raw_data->'prod'->>'pICMS')::numeric), 2) AS picms_medio,
       count(DISTINCT (raw_data->'prod'->>'pICMS')) AS picms_distintos
  FROM public.venda_items_history WHERE empresa = 'OBEN'
 GROUP BY 1, 2, 3 ORDER BY receita_liq DESC LIMIT 25;

-- 3) Alíquota de ICMS por CFOP (interna 5xxx × interestadual 6xxx) — dispersão é o 1º sinal de cadastro errado.
SELECT cfop, raw_data->'prod'->>'pICMS' AS picms, count(*) AS itens,
       round(sum(valor_total)) AS vprod, count(DISTINCT left(sku_ncm, 4)) AS familias
  FROM public.venda_items_history WHERE empresa = 'OBEN'
 GROUP BY 1, 2 ORDER BY 1, itens DESC;

-- 4) ST no espelho: base e MVA (o espelho NÃO tem vICMSST/vICMSSTRet/CST; a amostra do PR0.2 mediu CST 00 e 0 ST).
SELECT count(*) FILTER (WHERE (raw_data->'prod'->>'vBCST')::numeric > 0) AS itens_vbcst_pos,
       count(*) FILTER (WHERE (raw_data->'prod'->>'pMVAST')::numeric > 0) AS itens_mva_pos,
       count(*) FILTER (WHERE raw_data->'prod' ? 'vICMSST' OR raw_data->'prod' ? 'vST') AS itens_com_chave_vst,
       count(*) AS itens
  FROM public.venda_items_history WHERE empresa = 'OBEN';

-- 5) DIFAL (EC 87): itens com ICMS da UF de destino.
SELECT cfop, count(DISTINCT nfe_chave_acesso) AS nfs, count(*) AS itens,
       round(sum((raw_data->'prod'->>'vICMDest')::numeric), 2) AS vicms_uf_dest,
       round(sum((raw_data->'prod'->>'vICMRemet')::numeric), 2) AS vicms_remet
  FROM public.venda_items_history
 WHERE empresa = 'OBEN' AND (raw_data->'prod'->>'vICMDest')::numeric > 0
 GROUP BY 1;

-- 6) IBS/CBS 2026 (destaque de TESTE, não custo): totais, alíquotas e cobertura das chaves.
SELECT to_char(date_trunc('month', data_emissao), 'YYYY-MM') AS mes,
       count(*) AS itens,
       count(*) FILTER (WHERE raw_data->'prod' ? 'vIBS') AS com_vIBS,
       count(*) FILTER (WHERE raw_data->'prod' ? 'vCbs') AS com_vCbs,
       round(sum((raw_data->'prod'->>'vIBS')::numeric), 2) AS vibs,
       round(sum((raw_data->'prod'->>'vCbs')::numeric), 2) AS vcbs,
       string_agg(DISTINCT (raw_data->'prod'->>'pAliqIBSUf') || '/' || (raw_data->'prod'->>'pAliqCbs'), ' ') AS aliq_ibs_cbs
  FROM public.venda_items_history WHERE empresa = 'OBEN' AND data_emissao >= '2026-01-01'
 GROUP BY 1 ORDER BY 1;

-- 7) Variantes de chave de tributo no raw_data (o extrator da fase 1 tem de reconhecer todas e contar o resto).
SELECT k AS chave, count(*) AS itens
  FROM public.venda_items_history, jsonb_object_keys(raw_data->'prod') k
 WHERE empresa = 'OBEN' AND k ~* '(ibs|cbs|icms|icm|st$|ipi|pis|cofins|fcp)'
 GROUP BY 1 ORDER BY lower(k), 1;

-- 8) CMC: sentinela zero e incoerência unitário × total (margem só com CMC real).
SELECT count(*) FILTER (WHERE (raw_data->'prod'->>'nCMCUnitario')::numeric = 0) AS cmc_unit_zero,
       round(sum(valor_total) FILTER (WHERE (raw_data->'prod'->>'nCMCUnitario')::numeric = 0)) AS vprod_cmc_zero,
       count(*) FILTER (WHERE (raw_data->'prod'->>'nCMCUnitario')::numeric > 0
                          AND (raw_data->'prod'->>'nCMCTotal')::numeric = 0) AS unit_pos_total_zero,
       count(*) FILTER (WHERE (raw_data->'prod'->>'nCMCUnitario')::numeric > 0
                          AND abs((raw_data->'prod'->>'nCMCTotal')::numeric
                                  - (raw_data->'prod'->>'nCMCUnitario')::numeric * quantidade) > 0.05
                          AND (raw_data->'prod'->>'nCMCTotal')::numeric > 0) AS unit_x_qtd_diverge_total
  FROM public.venda_items_history WHERE empresa = 'OBEN';

-- 9) Margem bruta aproximada por família — receita líquida − ICMS − PIS − COFINS − CMC (unitário × qtd),
--    SÓ itens com CMC > 0 (cobertura na coluna). Exploratório: não é a margem oficial, é onde olhar.
SELECT left(sku_ncm, 4) AS ncm4,
       count(*) AS itens,
       round(100.0 * count(*) FILTER (WHERE cmc > 0) / count(*), 1) AS pct_itens_com_cmc,
       round(sum(liq) FILTER (WHERE cmc > 0)) AS receita_liq_coberta,
       round(100.0 * sum(liq - icms - pis - cofins - cmc * quantidade) FILTER (WHERE cmc > 0)
             / nullif(sum(liq) FILTER (WHERE cmc > 0), 0), 1) AS margem_pct,
       round(100.0 * sum(icms + pis + cofins) FILTER (WHERE cmc > 0)
             / nullif(sum(liq) FILTER (WHERE cmc > 0), 0), 1) AS tributo_pct_receita
  FROM (
    SELECT sku_ncm, quantidade,
           valor_total - coalesce((raw_data->'prod'->>'vDesc')::numeric, 0) AS liq,
           (raw_data->'prod'->>'vICMS')::numeric AS icms, (raw_data->'prod'->>'vPIS')::numeric AS pis,
           (raw_data->'prod'->>'vCOFINS')::numeric AS cofins,
           (raw_data->'prod'->>'nCMCUnitario')::numeric AS cmc
      FROM public.venda_items_history WHERE empresa = 'OBEN'
  ) x
 GROUP BY 1 HAVING count(*) >= 50 ORDER BY receita_liq_coberta DESC NULLS LAST LIMIT 15;

-- 10) NFs do espelho SEM título no CR, por cliente (PR0.2: parte é número inutilizado; o resto, venda sem parcela).
WITH crn AS (
  SELECT DISTINCT nullif(regexp_replace(numero_documento_fiscal, '\D', '', 'g'), '')::bigint AS num
    FROM public.fin_contas_receber WHERE company = 'oben' AND coalesce(numero_documento_fiscal, '') <> ''
)
SELECT cliente_codigo_omie, count(DISTINCT nfe_numero) AS nfs, round(sum(valor_total)) AS vprod, min(cfop) AS cfop
  FROM public.venda_items_history
 WHERE empresa = 'OBEN' AND nfe_numero::bigint NOT IN (SELECT num FROM crn WHERE num IS NOT NULL)
 GROUP BY 1 ORDER BY 2 DESC LIMIT 10;

-- 11) Hipótese H1 — itens com pICMS 31% e a exposição CONTRAFACTUAL se a alíquota correta fosse 18% (não é
--     afirmação de erro: quem decide a alíquota é o contador). Itens sem vICMS/vBC ficam fora e são contados.
SELECT cfop, count(*) AS itens, count(DISTINCT sku_codigo) AS skus,
       count(*) FILTER (WHERE NOT (raw_data->'prod' ? 'vICMS') OR NOT (raw_data->'prod' ? 'vBC')) AS itens_sem_vicms_ou_vbc,
       round(sum(valor_total)) AS vprod, round(sum((raw_data->'prod'->>'vBC')::numeric)) AS vbc,
       round(sum((raw_data->'prod'->>'vICMS')::numeric)) AS vicms,
       round(sum((raw_data->'prod'->>'vICMS')::numeric - 0.18 * (raw_data->'prod'->>'vBC')::numeric), 2) AS contrafactual_vs_18,
       min(data_emissao) AS de, max(data_emissao) AS ate
  FROM public.venda_items_history
 WHERE empresa = 'OBEN' AND raw_data->'prod'->>'pICMS' = '31'
 GROUP BY 1 ORDER BY 1;

SELECT 'RELATORIO_FIM_OK' AS marcador;
