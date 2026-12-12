-- FASE 0 / PR0.1 — Cobertura de venda_items_history (Oben) contra denominador INDEPENDENTE. SÓ LEITURA.
-- Programa: Auditoria Fiscal e de Margem (docs/superpowers/specs/2026-12-12-auditoria-fiscal-margem-design.md).
-- Resultado e leitura: docs/historico/fiscal-fase0-cobertura-nf-oben.md.
--
-- Como rodar (no Mac):
--   ~/.config/afiacao/psql-ro -q -v ON_ERROR_STOP=1 -f db/2026-12-12-fiscal-fase0-cobertura-nf-venda-oben.sql
--   Só conta se a última linha for COBERTURA_FIM_OK e o exit for 0.
--
-- Denominador: fin_contas_receber (módulo FINANCEIRO do Omie, ListarContasReceber — outro endpoint, outro sync,
-- outro writer). Cada NF de venda a prazo/à vista com título gera ≥ 1 parcela com numero_documento_fiscal.
-- Limitações (documentadas no histórico): NF sem título (bonificação, remessa, consignação) não entra no
-- denominador; título renegociado pode mudar a data. Não é SPED: é a melhor fonte independente que o banco tem.
--
-- Chave: só o NÚMERO da NF. O cliente do título NÃO serve de chave — título cedido/antecipado troca o
-- cliente (medido: 1.384 NFs casavam no número e divergiam no cliente). Série 001 e 004 não colidem na janela
-- (a coluna ambiguas_serie prova a cada execução).
-- Título CANCELADO (NF cancelada) sai do denominador junto com o ausente do Omie.

\pset footer off

-- 1) Cobertura por mês (janela = período que o espelho declara cobrir).
WITH cr AS (
  SELECT nullif(regexp_replace(numero_documento_fiscal, '\D', '', 'g'), '')::bigint AS num,
         min(data_emissao) AS dt, sum(valor_documento) AS valor,
         bool_and(ausente_omie_desde IS NOT NULL OR status_titulo = 'CANCELADO') AS ausente
    FROM public.fin_contas_receber
   WHERE company = 'oben' AND coalesce(numero_documento_fiscal, '') <> ''
   GROUP BY 1
), nf AS (
  SELECT nfe_numero::bigint AS num, count(DISTINCT nfe_serie) AS series
    FROM public.venda_items_history WHERE empresa = 'OBEN' GROUP BY 1
), base AS (
  SELECT cr.*, nf.num IS NOT NULL AS casou, nf.series
    FROM cr LEFT JOIN nf USING (num)
   WHERE cr.dt BETWEEN '2025-10-21' AND '2026-12-11' AND NOT cr.ausente
)
SELECT to_char(dt, 'YYYY-MM') AS mes,
       count(*) AS nfs_cr,
       count(*) FILTER (WHERE casou) AS casadas,
       round(100.0 * count(*) FILTER (WHERE casou) / count(*), 1) AS pct_chave,
       round(sum(valor)) AS valor_cr,
       round(100.0 * sum(valor) FILTER (WHERE casou) / sum(valor), 1) AS pct_valor,
       count(*) FILTER (WHERE series > 1) AS ambiguas_serie
  FROM base GROUP BY ROLLUP (1) ORDER BY 1;

-- 2) Onde estão os faltantes: dias com ≥ 3 NFs do denominador ausentes do espelho.
WITH cr AS (
  SELECT nullif(regexp_replace(numero_documento_fiscal, '\D', '', 'g'), '')::bigint AS num,
         min(data_emissao) AS dt, bool_and(ausente_omie_desde IS NOT NULL OR status_titulo = 'CANCELADO') AS ausente
    FROM public.fin_contas_receber
   WHERE company = 'oben' AND coalesce(numero_documento_fiscal, '') <> ''
   GROUP BY 1
), falt AS (
  SELECT dt, count(*) AS faltantes FROM cr
   WHERE dt BETWEEN '2025-10-21' AND '2026-12-11' AND NOT ausente
     AND num NOT IN (SELECT nfe_numero::bigint FROM public.venda_items_history WHERE empresa = 'OBEN')
   GROUP BY 1
), vih AS (
  SELECT data_emissao AS dt, count(DISTINCT nfe_numero) AS nfs_espelho
    FROM public.venda_items_history WHERE empresa = 'OBEN' GROUP BY 1
)
SELECT f.dt, f.faltantes, coalesce(v.nfs_espelho, 0) AS nfs_espelho
  FROM falt f LEFT JOIN vih v USING (dt)
 WHERE f.faltantes >= 3 ORDER BY 1;

-- 3) Sentido inverso: NFs do espelho sem título no financeiro (bonificação/remessa esperadas — informativo).
WITH crn AS (
  SELECT DISTINCT nullif(regexp_replace(numero_documento_fiscal, '\D', '', 'g'), '')::bigint AS num
    FROM public.fin_contas_receber WHERE company = 'oben' AND coalesce(numero_documento_fiscal, '') <> ''
)
SELECT cfop, count(DISTINCT nfe_numero) AS nfs_sem_titulo, round(sum(valor_total)) AS vprod
  FROM public.venda_items_history
 WHERE empresa = 'OBEN' AND nfe_numero::bigint NOT IN (SELECT num FROM crn WHERE num IS NOT NULL)
 GROUP BY 1 ORDER BY 2 DESC;

SELECT 'COBERTURA_FIM_OK' AS marcador;
