-- /sales leva 11 (B2) — total dos pedidos IMPORTADOS = Σ das linhas líquidas, arredondadas por linha.   [money-path]
-- Prova: db/test-backfill-total-liquido-leva11.sh (PG17: alvo, fora do alvo, idempotência, backup, teto, falsificação)
--
-- O QUE: `sales_orders.total`/`subtotal` de um pedido importado do Omie passa a ser
--   Σ round(quantity × unit_price − desconto_valor, 2) das suas linhas de order_items,
-- SÓ quando TODA linha tem desconto_valor, preço e quantidade apurados (ausente ≠ zero: linha com
-- desconto_valor NULL deixa o pedido FORA — o líquido dele não é conhecido).
--
-- POR QUÊ (psql-ro 2026-12-02, 37 pedidos, Σ R$ 4.092,58 a MENOS):
--  · 21 com total BRUTO (o desconto ficou fora): o writer antigo lia `prod.desconto`, chave que a API
--    do Omie não tem. Corrigido no writer em 31039c133 (2026-09-14); o último destes é de 30/09/2025.
--    Eles nunca se corrigiram porque `criar_pedidos_com_itens` pula pedido já completo e a
--    reconciliação só alcança a janela recente. Onde há título no financeiro (6 dos 21) ele bate AO
--    CENTAVO com a soma por linha (ex.: oben 7514 total 2.832,30 → 2.690,66 = título).
--  · 16 com R$ 0,01 de diferença: o total arredondava a soma no fim; o Omie arredonda por linha (ex.:
--    colacor 21680, 2 × 0,135: 78,04 → 78,03 = título). A reconciliação nunca os regrava (limiar
--    > R$ 0,01). O writer passa a arredondar por linha na mesma leva (PR da Frente A/B3).
--  · Ficam FORA, de propósito: 3 dos "24 brutos" do relatório (oben 10068, 10116, 12227) têm linha
--    com desconto_valor NULL — o líquido não é sabido, e trocar bruto por parcial seria fabricar.
--
-- O trigger de coerência (pedido_venda_exigir_coerencia) compara items×order_items, não o total:
-- o UPDATE só de total/subtotal não o dispara contra nada. Nenhuma linha de order_items muda.
-- Reversível: o valor antigo de cada pedido fica em private.leva11_backfill_total (RLS ligada, sem
-- policy, schema private — só service_role/postgres leem).
--
-- APLICAR: bun run db:aplicar <este arquivo> — o executor fornece a transação (sem BEGIN/COMMIT).
-- Idempotente: reaplicar não muda nada (o alvo já corrigido sai do predicado; o backup é ON CONFLICT).

SET LOCAL lock_timeout = '5s';

CREATE TABLE IF NOT EXISTS private.leva11_backfill_total (
  sales_order_id uuid PRIMARY KEY,
  total_antes    numeric NOT NULL,
  subtotal_antes numeric,
  total_depois   numeric NOT NULL,
  aplicado_em    timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE private.leva11_backfill_total ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.leva11_backfill_total FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE private.leva11_backfill_total IS
  'Backup do backfill da leva 11 (/sales): total/subtotal de pedido importado antes de virar Σ round(linha líquida, 2). Para auditar ou desfazer. Escrita única pela migration 20261202160000.';

DO $backfill$
DECLARE
  v_alvo    int;
  v_backup  int;
  v_update  int;
BEGIN
  CREATE TEMP TABLE leva11_alvo ON COMMIT DROP AS
  SELECT so.id, so.total, so.subtotal, l.liq
  FROM public.sales_orders so
  CROSS JOIN LATERAL (
    SELECT sum(round(oi.quantity * oi.unit_price - oi.desconto_valor, 2)) AS liq,
           count(*) AS n,
           bool_and(oi.desconto_valor IS NOT NULL AND oi.unit_price IS NOT NULL AND oi.quantity IS NOT NULL) AS apurado
    FROM public.order_items oi
    WHERE oi.sales_order_id = so.id
  ) l
  WHERE so.deleted_at IS NULL
    AND so.hash_payload LIKE 'omie\_%'
    AND l.n > 0
    AND l.apurado
    AND l.liq >= 0
    AND abs(so.total - l.liq) >= 0.005
  FOR UPDATE OF so;

  SELECT count(*) INTO v_alvo FROM leva11_alvo;
  -- TETO: o pré-voo de 2026-12-02 mediu 37. Muito acima disso é OUTRO fenômeno (ex.: desconto_valor
  -- regravado em massa por outro backfill) — aborta em vez de reescrever dinheiro às cegas.
  IF v_alvo > 60 THEN
    RAISE EXCEPTION 'TETO_FALHOU: % pedidos no alvo (pré-voo mediu 37) — confira antes de reescrever totais', v_alvo;
  END IF;

  INSERT INTO private.leva11_backfill_total (sales_order_id, total_antes, subtotal_antes, total_depois)
  SELECT id, total, subtotal, liq FROM leva11_alvo
  ON CONFLICT (sales_order_id) DO NOTHING;
  GET DIAGNOSTICS v_backup = ROW_COUNT;

  UPDATE public.sales_orders so
     SET total = a.liq, subtotal = a.liq
    FROM leva11_alvo a
   WHERE so.id = a.id;
  GET DIAGNOSTICS v_update = ROW_COUNT;

  IF v_update <> v_alvo THEN
    RAISE EXCEPTION 'POS_FALHOU: UPDATE tocou % de % pedidos do alvo', v_update, v_alvo;
  END IF;
  RAISE NOTICE 'leva11 backfill: alvo=% backup_novo=% atualizados=%', v_alvo, v_backup, v_update;
END
$backfill$;

-- PÓS (por EXECUÇÃO sobre os dados reais) ──────────────────────────────────────────────────────────
DO $pos$
BEGIN
  -- 1) nenhum importado vivo com linhas apuradas segue com total ≠ Σ round(linha líquida, 2)
  IF EXISTS (
    SELECT 1 FROM public.sales_orders so
    CROSS JOIN LATERAL (
      SELECT sum(round(oi.quantity * oi.unit_price - oi.desconto_valor, 2)) AS liq, count(*) AS n,
             bool_and(oi.desconto_valor IS NOT NULL AND oi.unit_price IS NOT NULL AND oi.quantity IS NOT NULL) AS apurado
      FROM public.order_items oi WHERE oi.sales_order_id = so.id) l
    WHERE so.deleted_at IS NULL AND so.hash_payload LIKE 'omie\_%' AND l.n > 0 AND l.apurado AND l.liq >= 0
      AND abs(so.total - l.liq) >= 0.005
  ) THEN
    RAISE EXCEPTION 'POS_FALHOU: ainda há importado com linhas apuradas e total ≠ Σ das linhas líquidas';
  END IF;
  -- 2) todo pedido do backup está com o total_depois e subtotal = total
  IF EXISTS (SELECT 1 FROM private.leva11_backfill_total b JOIN public.sales_orders so ON so.id = b.sales_order_id
             WHERE so.total IS DISTINCT FROM b.total_depois OR so.subtotal IS DISTINCT FROM so.total) THEN
    RAISE EXCEPTION 'POS_FALHOU: pedido do backup não ficou com o total recalculado';
  END IF;
  -- 3) o backup é fechado: RLS ligada e nenhum papel de cliente lê
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'private.leva11_backfill_total'::regclass)
     OR has_table_privilege('authenticated', 'private.leva11_backfill_total', 'SELECT')
     OR has_table_privilege('anon', 'private.leva11_backfill_total', 'SELECT') THEN
    RAISE EXCEPTION 'POS_FALHOU: private.leva11_backfill_total sem RLS ou legível por authenticated/anon';
  END IF;
END
$pos$;
