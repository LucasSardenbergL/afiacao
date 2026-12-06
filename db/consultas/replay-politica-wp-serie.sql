-- replay-politica-wp-serie.sql — entradas do replay da política WP (giro de corante, Fase 2, spec §7.2)
--
-- Read-only. Gera os três CSV que scripts/replay-politica-wp.ts lê (análise, não roda em produção).
-- Rodar com o wrapper read-only, um bloco por arquivo (o wrapper imprime "SET" na 1ª linha — filtre):
--   ~/.config/afiacao/psql-ro -q -At -F, -v ON_ERROR_STOP=1 -f <bloco>.sql | grep -v '^SET$' > <dir>/serie.csv
-- Depois: bun scripts/replay-politica-wp.ts <dir>
--
-- Recorte de 2026-12-05: série de 26/01 a 04/12 (o início da série completa do feed da M01 até ontem). Ao refazer,
-- troque a data final por ontem. Só preparações 'valida' (as editadas e substituídas não contam — mesma regra do
-- tint_politica_wp_serie_em da migration 20261205160000). Dia = data de São Paulo.

-- ── serie.csv: wp,dia,ml_dia,maior_dose_dia (todos os dias, zeros incluídos) ──────────────────────────────────
WITH wp AS (
  SELECT tc.id, substring(op.descricao FROM '^(WP[0-9]{2})\.3900QT') AS wp
    FROM tint_corantes tc
    JOIN omie_products op ON op.id = tc.omie_product_id
   WHERE tc.account = 'oben' AND op.descricao ~ '^WP[0-9]{2}\.3900QT'
), dias AS (
  SELECT g::date AS dia FROM generate_series('2026-01-26'::date, '2026-12-04'::date, '1 day') g
), dos AS (
  SELECT c.tint_corante_id, (c.data_dosagem AT TIME ZONE 'America/Sao_Paulo')::date AS dia,
         sum(c.qtd_ml) AS q, max(c.qtd_ml) AS mx
    FROM tint_consumo_corante c
    JOIN tint_consumo_preparacao p
      ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
   WHERE c.account = 'oben' AND p.situacao = 'valida'
   GROUP BY 1, 2
)
SELECT wp.wp, d.dia, COALESCE(dos.q, 0), COALESCE(dos.mx, 0)
  FROM wp CROSS JOIN dias d
  LEFT JOIN dos ON dos.tint_corante_id = wp.id AND dos.dia = d.dia
 ORDER BY 1, 2;

-- ── lt.csv: wp,emb,sku,lt_medio_du,lt_p95_du,pp,max,habilitado,minimo_forcado ─────────────────────────────────
-- (separe num arquivo próprio)
-- SELECT substring(op.descricao FROM '^(WP[0-9]{2})') AS wp,
--        CASE WHEN op.descricao ~ '3900QT' THEN 'QT' ELSE 'GL' END AS emb,
--        sp.sku_codigo_omie, sp.lt_medio_dias_uteis, sp.lt_p95_dias, sp.ponto_pedido, sp.estoque_maximo,
--        sp.habilitado_reposicao_automatica, sp.minimo_forcado_manual
--   FROM sku_parametros sp
--   JOIN omie_products op ON op.omie_codigo_produto = sp.sku_codigo_omie AND op.account = 'oben'
--  WHERE sp.empresa = 'OBEN' AND op.descricao ~ '^WP[0-9]{2}\.3900(QT|GL)'
--  ORDER BY 1, 2;

-- ── cmc.csv: wp,cmc_por_litro (CMC do QT; só para o caixa médio em R$ — ausente fica vazio, nunca zero) ────────
-- (separe num arquivo próprio)
-- SELECT substring(op.descricao FROM '^(WP[0-9]{2})') AS wp,
--        round((SELECT ip.cmc FROM inventory_position ip
--                WHERE ip.omie_codigo_produto = op.omie_codigo_produto AND ip.account IN ('vendas', 'oben') AND ip.cmc > 0
--                ORDER BY ip.synced_at DESC NULLS LAST LIMIT 1), 2) AS cmc_qt_l
--   FROM omie_products op
--  WHERE op.account = 'oben' AND op.descricao ~ '^WP[0-9]{2}\.3900QT'
--  ORDER BY 1;
