-- FASE 0 / PR0.4 — Template da REFERÊNCIA DO CONTADOR: as operações do Pareto da Oben, com o tratamento
-- aplicado hoje (medido no espelho e na amostra de XML) e colunas EM BRANCO para o contador escrever o esperado.
-- SÓ LEITURA. Programa: docs/superpowers/specs/2026-12-12-auditoria-fiscal-margem-design.md.
-- Leitura: docs/historico/fiscal-fase0-medicao.md (seção PR0.4).
--
-- Como gerar a planilha (no Mac) — CSV pronto para abrir no Excel/Sheets e mandar ao contador:
--   ~/.config/afiacao/psql-ro -q -v ON_ERROR_STOP=1 --csv -f db/2026-12-12-fiscal-fase0-referencia-contador-oben.sql > referencia-contador.csv
--   Só conta se a última linha for REFERENCIA_FIM_OK e o exit for 0 (apague essa linha antes de enviar).
--
-- Unidade da linha = cenário fiscal visível: CFOP × NCM (8 dígitos) × origem × alíquota de ICMS aplicada.
-- Corte: as 30 maiores por receita líquida (vProd − vDesc) — juntas cobrem a % indicada em pct_acumulado.
-- O que o espelho não tem (CST, ST retida, UF/indIEDest do destinatário) vem da amostra do PR0.2: CST 00 e
-- ST zero em 100% das 104 NFs; destino MG (interno) ou MA (a maior parte do interestadual).

WITH base AS (
  SELECT cfop, sku_ncm AS ncm, raw_data->'prod'->>'cOrigem' AS origem, raw_data->'prod'->>'pICMS' AS picms_aplicado,
         sku_codigo, sku_descricao,
         valor_total - coalesce((raw_data->'prod'->>'vDesc')::numeric, 0) AS liq
    FROM public.venda_items_history WHERE empresa = 'OBEN'
), cen AS (
  SELECT cfop, ncm, origem, picms_aplicado, count(DISTINCT sku_codigo) AS skus, round(sum(liq)) AS receita_liq_14m,
         (array_agg(sku_descricao ORDER BY liq DESC))[1] AS exemplo_produto
    FROM base GROUP BY 1, 2, 3, 4
), rank AS (
  SELECT *, round(100.0 * sum(receita_liq_14m) OVER (ORDER BY receita_liq_14m DESC, cfop, ncm, origem, picms_aplicado)
                / sum(receita_liq_14m) OVER (), 1) AS pct_acumulado,
         row_number() OVER (ORDER BY receita_liq_14m DESC, cfop, ncm, origem, picms_aplicado) AS n
    FROM cen
)
SELECT n, cfop, ncm, origem, exemplo_produto, skus, receita_liq_14m, pct_acumulado,
       picms_aplicado, 'CST 00' AS cst_aplicado, 'não' AS st_aplicada,
       CASE WHEN cfop LIKE '6%' THEN 'MA/outra UF (ver amostra)' ELSE 'MG' END AS destino_tipico,
       '' AS esperado_cst, '' AS esperado_aliquota_icms, '' AS esperado_st_sim_nao, '' AS esperado_mva_ou_base,
       '' AS esperado_reducao_base, '' AS esperado_fcp, '' AS fundamento_legal, '' AS observacao_contador
  FROM rank WHERE n <= 30 ORDER BY n;

SELECT 'REFERENCIA_FIM_OK' AS marcador;
