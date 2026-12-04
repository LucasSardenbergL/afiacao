-- ╔════════════════════════════════════════════════════════════════════════════════════════╗
-- ║ Desconto dos 3 importados da Oben que o backfill recusa por AMBIGUIDADE (10068, 10116, ║
-- ║ 12227) + total do cabeçalho para o líquido (convenção da leva 11).                     ║
-- ║                                                                                        ║
-- ║ POR QUE ESTAVAM NULL: cada pedido tem DUAS linhas com o mesmo trio (SKU, qtd, preço).   ║
-- ║ O `omie-desconto-backfill` concilia por unicidade do trio e recusa `ambiguo` — certo    ║
-- ║ por desenho: sem identidade, ele não sabe QUAL desconto vai em QUAL linha.             ║
-- ║                                                                                        ║
-- ║ POR QUE AQUI É DECIDÍVEL: no Omie (ConsultarPedido, 2026-12-04, script                 ║
-- ║ `scripts/omie-consultar-desconto-pedidos.ts`, régua `descontoItemOmie`) os DOIS itens   ║
-- ║ gêmeos de cada pedido têm o MESMO desconto, e o total do Omie confere                   ║
-- ║ (`conferirTotalPedido` = confere):                                                     ║
-- ║   10068 / 10116  SKU 8689743841 ×1 @830   → tipo P, 0 %, valor 0  (zero INFORMADO)     ║
-- ║                  valor_descontos 69,50 = só a linha 8689776554 (10 %)                  ║
-- ║   12227          SKU 8690087234 ×1 @153,9 → tipo P, 10 %, valor 15,39 cada             ║
-- ║                  valor_descontos 161,72 = Σ das 7 linhas                               ║
-- ║ Linhas indistinguíveis com valores iguais: qualquer atribuição dá o mesmo multiconjunto.║
-- ║                                                                                        ║
-- ║ ESCRITA: pela RPC do próprio backfill (`desconto_backfill_aplicar`: compare-and-set na  ║
-- ║ base SKU/qtd/preço, só onde ainda é NULL). Depois, total/subtotal = Σ round(qtd×preço − ║
-- ║ desconto, 2) — o MESMO que a migration 20261202160000 fez com os outros 33 e que aqui   ║
-- ║ bate com o `valor_total_pedido` do Omie (4580,50 · 4580,50 · 2085,88).                  ║
-- ║ ANTES (para desfazer): total = subtotal = 4650 · 4650 · 2247,6; as 6 linhas NULL.       ║
-- ║                                                                                        ║
-- ║ Envelope: `bun run db:aplicar` (o executor dá a transação); idempotente; postcondição.  ║
-- ╚════════════════════════════════════════════════════════════════════════════════════════╝
SET LOCAL lock_timeout = '5s';

CREATE TEMP TABLE d3_linha (
  id uuid PRIMARY KEY, pedido uuid NOT NULL, sku bigint NOT NULL, qtd numeric NOT NULL,
  preco numeric NOT NULL, desconto numeric NOT NULL
) ON COMMIT DROP;
INSERT INTO d3_linha VALUES
  ('cef461b8-7d34-4c82-8595-c2e710135c9c', 'cdd01ee0-63b9-403b-85a6-731f751adc98',  8689743841, 1, 830,   0),     -- 10068
  ('1d36a163-d2c5-410a-a068-629875bad9d1', 'cdd01ee0-63b9-403b-85a6-731f751adc98',  8689743841, 1, 830,   0),     -- 10068
  ('e364e372-ac69-4855-8d5e-d25f7c381d0d', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515',  8689743841, 1, 830,   0),     -- 10116
  ('76f2ed10-8f4a-4168-9bb6-5fe217695ad7', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515',  8689743841, 1, 830,   0),     -- 10116
  ('7c4e1b6b-bfff-4778-a18b-13b87bffe3d3', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8690087234, 1, 153.9, 15.39), -- 12227
  ('aa3e0074-26d1-4e63-9d64-9f48e0898ce1', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8690087234, 1, 153.9, 15.39); -- 12227

CREATE TEMP TABLE d3_pedido (id uuid PRIMARY KEY, numero text NOT NULL, antes numeric NOT NULL, depois numeric NOT NULL) ON COMMIT DROP;
INSERT INTO d3_pedido VALUES
  ('cdd01ee0-63b9-403b-85a6-731f751adc98', '10068', 4650,   4580.50),
  ('8d4f1f68-b6a1-495d-ba8c-1fff77c0e515', '10116', 4650,   4580.50),
  ('05eab421-dbc7-4cda-b41b-4def317ade9f', '12227', 2247.6, 2085.88);

DO $aplicar$
DECLARE
  v_deriva text;
  v_ret    jsonb;
  v_upd    int;
BEGIN
  PERFORM 1 FROM public.sales_orders so JOIN d3_pedido p ON p.id = so.id ORDER BY so.id FOR UPDATE OF so;

  -- DERIVA: cada pedido tem de estar no estado medido (pré-voo psql-ro 2026-12-04) ou no final.
  SELECT string_agg(p.numero, ', ') INTO v_deriva
    FROM d3_pedido p
    LEFT JOIN public.sales_orders so ON so.id = p.id
   WHERE so.id IS NULL OR so.deleted_at IS NOT NULL OR so.account <> 'oben'
      OR so.hash_payload NOT LIKE 'omie\_oben\_%'
      OR so.total IS DISTINCT FROM so.subtotal
      OR so.total NOT IN (p.antes, p.depois)
      -- toda linha NULL do pedido é alvo deste arquivo (nenhuma outra linha nula)
      OR EXISTS (SELECT 1 FROM public.order_items oi
                  WHERE oi.sales_order_id = p.id AND oi.desconto_valor IS NULL
                    AND NOT EXISTS (SELECT 1 FROM d3_linha l WHERE l.id = oi.id))
      -- toda linha-alvo existe, com a base medida, NULL ou já com o desconto do Omie
      OR EXISTS (SELECT 1 FROM d3_linha l
                  LEFT JOIN public.order_items oi ON oi.id = l.id
                  WHERE l.pedido = p.id
                    AND (oi.id IS NULL OR oi.sales_order_id <> l.pedido
                         OR oi.omie_codigo_produto IS DISTINCT FROM l.sku
                         OR oi.quantity IS DISTINCT FROM l.qtd
                         OR oi.unit_price IS DISTINCT FROM l.preco
                         OR (oi.desconto_valor IS NOT NULL AND oi.desconto_valor <> l.desconto)))
      -- com as linhas-alvo preenchidas, o líquido do pedido tem de ser o do Omie
      OR (SELECT sum(round(oi.quantity * oi.unit_price - coalesce(oi.desconto_valor, l.desconto), 2))
            FROM public.order_items oi LEFT JOIN d3_linha l ON l.id = oi.id
           WHERE oi.sales_order_id = p.id) IS DISTINCT FROM p.depois;
  IF v_deriva IS NOT NULL THEN
    RAISE EXCEPTION 'DERIVA_FALHOU: pedido(s) fora do estado medido em 2026-12-04 — refaça o pré-voo: %', v_deriva;
  END IF;

  -- Escrita das linhas pelo writer do backfill (CAS na base; só onde ainda é NULL).
  v_ret := public.desconto_backfill_aplicar((
    SELECT jsonb_agg(jsonb_build_object('id', id, 'desconto_valor', desconto, 'base_quantity', qtd,
                                        'base_unit_price', preco, 'base_sku', sku))
      FROM d3_linha));
  IF (v_ret->>'pedidas')::int <> 6
     OR (v_ret->>'aplicadas')::int + (v_ret->>'ja_apuradas')::int <> 6 THEN
    RAISE EXCEPTION 'POS_FALHOU: desconto_backfill_aplicar devolveu % (esperado aplicadas + ja_apuradas = 6)', v_ret;
  END IF;

  UPDATE public.sales_orders so
     SET total = p.depois, subtotal = p.depois
    FROM d3_pedido p
   WHERE so.id = p.id AND so.total = p.antes;
  GET DIAGNOSTICS v_upd = ROW_COUNT;
  RAISE NOTICE 'd3: rpc=% cabecalhos_atualizados=%', v_ret, v_upd;
END
$aplicar$;

-- A coerência itens×linhas é DEFERRED: dispara aqui, dentro do envelope, e não só no COMMIT.
SET CONSTRAINTS ALL IMMEDIATE;

DO $pos$
BEGIN
  IF EXISTS (SELECT 1 FROM d3_linha l LEFT JOIN public.order_items oi ON oi.id = l.id
              WHERE oi.desconto_valor IS DISTINCT FROM l.desconto) THEN
    RAISE EXCEPTION 'POS_FALHOU: linha-alvo sem o desconto do Omie';
  END IF;
  IF EXISTS (SELECT 1 FROM d3_pedido p JOIN public.sales_orders so ON so.id = p.id
              WHERE so.total IS DISTINCT FROM p.depois OR so.subtotal IS DISTINCT FROM p.depois
                 OR (SELECT sum(round(oi.quantity * oi.unit_price - oi.desconto_valor, 2))
                       FROM public.order_items oi WHERE oi.sales_order_id = p.id) IS DISTINCT FROM p.depois
                 OR EXISTS (SELECT 1 FROM public.order_items oi
                             WHERE oi.sales_order_id = p.id AND oi.desconto_valor IS NULL))
     OR (SELECT count(*) FROM d3_pedido p JOIN public.sales_orders so ON so.id = p.id) <> 3 THEN
    RAISE EXCEPTION 'POS_FALHOU: pedido sem total líquido = Σ linhas = Omie, ou com linha NULL';
  END IF;
END
$pos$;

SELECT 'FIM_APLICACAO_OK';
