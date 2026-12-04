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
-- ║ Codex (2026-12-04, sem P1): as 21 linhas e o hash ficam FIXADOS como medidos e travados ║
-- ║ (FOR UPDATE) — a soma sozinha aceitaria descontos trocados entre SKUs ou preço NULL.    ║
-- ╚════════════════════════════════════════════════════════════════════════════════════════╝
SET LOCAL lock_timeout = '5s';

-- As 21 linhas dos 3 pedidos como medidas (psql-ro 2026-12-04). `alvo` = as 6 gêmeas NULL que
-- recebem o desconto do Omie; as outras 15 têm de estar EXATAMENTE como medidas (e batem com o Omie).
CREATE TEMP TABLE d3_linha (
  id uuid PRIMARY KEY, pedido uuid NOT NULL, sku bigint NOT NULL, qtd numeric NOT NULL,
  preco numeric NOT NULL, desconto numeric NOT NULL, alvo boolean NOT NULL
) ON COMMIT DROP;
INSERT INTO d3_linha VALUES
  -- 10068
  ('cef461b8-7d34-4c82-8595-c2e710135c9c', 'cdd01ee0-63b9-403b-85a6-731f751adc98',  8689743841, 1, 830,    0,     true),
  ('1d36a163-d2c5-410a-a068-629875bad9d1', 'cdd01ee0-63b9-403b-85a6-731f751adc98',  8689743841, 1, 830,    0,     true),
  ('b00d87ab-0109-4742-bcca-40f2306ef408', 'cdd01ee0-63b9-403b-85a6-731f751adc98',  8689743956, 1, 835,    0,     false),
  ('0eac0d81-6467-439a-93e7-932256153b5f', 'cdd01ee0-63b9-403b-85a6-731f751adc98',  8689776554, 1, 695,    69.5,  false),
  ('ffe04b01-f054-453c-a9c0-8f91cdf5e6b6', 'cdd01ee0-63b9-403b-85a6-731f751adc98', 11892839175, 1, 495,    0,     false),
  ('7cb2dad3-3dc0-4e7f-aa2d-ab9877fde585', 'cdd01ee0-63b9-403b-85a6-731f751adc98', 11973701972, 1, 890,    0,     false),
  ('e54bf468-f238-4496-83a2-98bdd0012846', 'cdd01ee0-63b9-403b-85a6-731f751adc98', 12024558848, 1, 75,     0,     false),
  -- 10116
  ('e364e372-ac69-4855-8d5e-d25f7c381d0d', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515',  8689743841, 1, 830,    0,     true),
  ('76f2ed10-8f4a-4168-9bb6-5fe217695ad7', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515',  8689743841, 1, 830,    0,     true),
  ('90813f74-5f24-4219-a0ad-940c4444aeeb', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515',  8689743956, 1, 835,    0,     false),
  ('1a7bb1a0-4dec-405b-beb8-b7c71aa3c7e1', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515',  8689776554, 1, 695,    69.5,  false),
  ('cd20d75f-4c77-46b4-8089-0665db1969a1', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515', 11892839175, 1, 495,    0,     false),
  ('fd782251-fe78-43a2-8939-2d241ac570d5', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515', 11973701972, 1, 890,    0,     false),
  ('f87afb9d-a202-465a-96d0-1dc43207a28c', '8d4f1f68-b6a1-495d-ba8c-1fff77c0e515', 12024558848, 1, 75,     0,     false),
  -- 12227
  ('b332e5d6-c64f-4126-8641-2dda56765ba6', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8689781893, 1, 118.2,  5.91,  false),
  ('7c83ac05-0481-4b24-83dd-7e789d19c20d', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8689782431, 1, 94.3,   9.43,  false),
  ('c9801cbe-642b-47fd-89a7-b4f0b5813f4a', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8689787325, 1, 584.5,  58.45, false),
  ('6a8c373a-67bf-422b-83f8-2c295678cb7c', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8689791246, 2, 483.45, 48.35, false),
  ('b3ac6fec-efc6-4bd9-bc43-4642b433a128', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8689791322, 1, 175.9,  8.8,   false),
  ('7c4e1b6b-bfff-4778-a18b-13b87bffe3d3', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8690087234, 1, 153.9,  15.39, true),
  ('aa3e0074-26d1-4e63-9d64-9f48e0898ce1', '05eab421-dbc7-4cda-b41b-4def317ade9f',  8690087234, 1, 153.9,  15.39, true);

CREATE TEMP TABLE d3_pedido (
  id uuid PRIMARY KEY, numero text NOT NULL, hash text NOT NULL, antes numeric NOT NULL, depois numeric NOT NULL
) ON COMMIT DROP;
INSERT INTO d3_pedido VALUES
  ('cdd01ee0-63b9-403b-85a6-731f751adc98', '10068', 'omie_oben_12051571317', 4650,   4580.50),
  ('8d4f1f68-b6a1-495d-ba8c-1fff77c0e515', '10116', 'omie_oben_12053016115', 4650,   4580.50),
  ('05eab421-dbc7-4cda-b41b-4def317ade9f', '12227', 'omie_oben_12155972321', 2247.6, 2085.88);

DO $aplicar$
DECLARE
  v_deriva text;
  v_ret    jsonb;
  v_upd    int;
BEGIN
  -- Locks: pais por id, depois TODAS as linhas dos pais por (pedido, id). A pré roda nos comandos
  -- seguintes (READ COMMITTED: snapshot novo, já sob as travas).
  PERFORM 1 FROM public.sales_orders so JOIN d3_pedido p ON p.id = so.id ORDER BY so.id FOR UPDATE OF so;
  PERFORM 1 FROM public.order_items oi JOIN d3_pedido p ON p.id = oi.sales_order_id
   ORDER BY oi.sales_order_id, oi.id FOR UPDATE OF oi;

  -- DERIVA: cada pedido no estado medido (pré-voo psql-ro 2026-12-04) ou no final; senão aborta.
  SELECT string_agg(p.numero, ', ') INTO v_deriva
    FROM d3_pedido p
    LEFT JOIN public.sales_orders so ON so.id = p.id
   WHERE so.id IS NULL
      OR so.deleted_at IS NOT NULL
      OR so.account IS DISTINCT FROM 'oben'
      OR so.hash_payload IS DISTINCT FROM p.hash
      OR so.total IS DISTINCT FROM so.subtotal
      OR NOT (so.total IS NOT DISTINCT FROM p.antes OR so.total IS NOT DISTINCT FROM p.depois)
      -- o pedido tem EXATAMENTE as 7 linhas medidas (nem a mais, nem a menos)
      OR (SELECT count(*) FROM public.order_items oi WHERE oi.sales_order_id = p.id)
         IS DISTINCT FROM (SELECT count(*) FROM d3_linha l WHERE l.pedido = p.id)
      OR EXISTS (SELECT 1 FROM d3_linha l
                  LEFT JOIN public.order_items oi ON oi.id = l.id
                  WHERE l.pedido = p.id
                    AND (oi.id IS NULL
                         OR oi.sales_order_id IS DISTINCT FROM l.pedido
                         OR oi.omie_codigo_produto IS DISTINCT FROM l.sku
                         OR oi.quantity IS DISTINCT FROM l.qtd
                         OR oi.unit_price IS DISTINCT FROM l.preco
                         -- não-alvo: o desconto medido, exato; alvo: NULL ou já o do Omie
                         OR (NOT l.alvo AND oi.desconto_valor IS DISTINCT FROM l.desconto)
                         OR (l.alvo AND oi.desconto_valor IS NOT NULL
                                    AND oi.desconto_valor IS DISTINCT FROM l.desconto)))
      -- o líquido das linhas medidas tem de ser o do Omie (valor_total_pedido)
      OR (SELECT sum(round(l.qtd * l.preco - l.desconto, 2)) FROM d3_linha l WHERE l.pedido = p.id)
         IS DISTINCT FROM p.depois;
  IF v_deriva IS NOT NULL THEN
    RAISE EXCEPTION 'DERIVA_FALHOU: pedido(s) fora do estado medido em 2026-12-04 — refaça o pré-voo: %', v_deriva;
  END IF;

  -- Escrita das 6 gêmeas pelo writer do backfill (CAS na base; só onde ainda é NULL).
  v_ret := public.desconto_backfill_aplicar((
    SELECT jsonb_agg(jsonb_build_object('id', id, 'desconto_valor', desconto, 'base_quantity', qtd,
                                        'base_unit_price', preco, 'base_sku', sku))
      FROM d3_linha WHERE alvo));
  IF (v_ret->>'pedidas')::int IS DISTINCT FROM 6
     OR ((v_ret->>'aplicadas')::int + (v_ret->>'ja_apuradas')::int) IS DISTINCT FROM 6 THEN
    RAISE EXCEPTION 'POS_FALHOU: desconto_backfill_aplicar devolveu % (esperado aplicadas + ja_apuradas = 6)', v_ret;
  END IF;

  UPDATE public.sales_orders so
     SET total = p.depois, subtotal = p.depois
    FROM d3_pedido p
   WHERE so.id = p.id AND so.total = p.antes;
  GET DIAGNOSTICS v_upd = ROW_COUNT;
  -- O estado EFETIVO de partida fica no log do apply (aplicadas = quantas gêmeas eram NULL).
  RAISE NOTICE 'd3: rpc=% cabecalhos_atualizados=%', v_ret, v_upd;
END
$aplicar$;

-- A coerência itens×linhas é DEFERRED: dispara aqui, dentro do envelope, e não só no COMMIT.
SET CONSTRAINTS ALL IMMEDIATE;

DO $pos$
BEGIN
  -- as 21 linhas exatamente como medidas, agora com o desconto do Omie nas 6 gêmeas
  IF EXISTS (SELECT 1 FROM d3_linha l LEFT JOIN public.order_items oi ON oi.id = l.id
              WHERE oi.id IS NULL
                 OR oi.sales_order_id IS DISTINCT FROM l.pedido
                 OR oi.omie_codigo_produto IS DISTINCT FROM l.sku
                 OR oi.quantity IS DISTINCT FROM l.qtd
                 OR oi.unit_price IS DISTINCT FROM l.preco
                 OR oi.desconto_valor IS DISTINCT FROM l.desconto)
     OR (SELECT count(*) FROM public.order_items oi JOIN d3_pedido p ON p.id = oi.sales_order_id) IS DISTINCT FROM 21 THEN
    RAISE EXCEPTION 'POS_FALHOU: linhas dos 3 pedidos fora do estado esperado (21 linhas, desconto do Omie)';
  END IF;
  IF (SELECT count(*) FROM d3_pedido p JOIN public.sales_orders so ON so.id = p.id
       WHERE so.total = p.depois AND so.subtotal = p.depois AND so.hash_payload = p.hash
         AND (SELECT sum(round(oi.quantity * oi.unit_price - oi.desconto_valor, 2))
                FROM public.order_items oi WHERE oi.sales_order_id = p.id) = p.depois) IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'POS_FALHOU: cabeçalho sem total = subtotal = Σ linhas líquidas = Omie';
  END IF;
END
$pos$;

SELECT 'FIM_APLICACAO_OK';
