-- /sales leva 11 (B2) — total dos pedidos IMPORTADOS = Σ das linhas líquidas, arredondadas por linha.   [money-path]
-- Prova: db/test-backfill-total-liquido-leva11.sh (PG17: alvo, fora do alvo, deriva, idempotência, backup, falsificação)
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
-- O trigger de coerência (pedido_venda_exigir_coerencia, CONSTRAINT DEFERRED) dispara no UPDATE do pai e
-- compara items×order_items, não o total: os 37 foram conferidos coerentes por fora (psql-ro). Nenhuma linha
-- de order_items muda. `SET CONSTRAINTS ALL IMMEDIATE` faz ele rodar já dentro da transação.
-- Reversível: o valor antigo de cada pedido fica em private.leva11_backfill_total (RLS ligada, sem
-- policy, schema private — só service_role/postgres leem).
--
-- APLICAR: bun run db:aplicar <este arquivo> — o executor fornece a transação (sem BEGIN/COMMIT).
-- ALVO FECHADO (revisão Codex): só os 37 (id, total antes, total depois) medidos no pré-voo de 2026-12-02 —
-- nunca "qualquer importado que divergir". Antes de escrever, com o pai TRAVADO e as linhas RELIDAS num
-- comando posterior ao lock, cada um precisa estar EXATAMENTE como medido (total = antes, Σ das linhas =
-- depois, toda linha apurada e com 0 ≤ desconto ≤ bruto da linha). Qualquer deriva aborta o lote inteiro.
-- Idempotente: pedido já em `depois` com o backup desta migration é pulado; reaplicar não muda nada.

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

CREATE TEMP TABLE leva11_esperado (id uuid PRIMARY KEY, antes numeric NOT NULL, depois numeric NOT NULL) ON COMMIT DROP;
-- ALVO:INICIO
INSERT INTO leva11_esperado (id, antes, depois) VALUES
  ('f5880d22-de95-4011-8969-e974db5c262b'::uuid, 92.5, 91.60),  -- colacor 20654
  ('f414e8bd-e408-4e06-bc65-28a83ae9b4c6'::uuid, 241, 234.00),  -- colacor 20695
  ('7a7b6727-6146-45e5-b8a1-f7afec77e4d0'::uuid, 153.48, 153.47),  -- colacor 20768
  ('7ac7ec92-81e2-49c5-a5b8-b3b33f6b8f41'::uuid, 421.49, 421.50),  -- colacor 21075
  ('ecee7f11-07a9-496f-b768-d20e665d62be'::uuid, 164.74, 164.75),  -- colacor 21141
  ('90ad506f-ac36-49c9-86c7-bcada4992956'::uuid, 153.48, 153.47),  -- colacor 21147
  ('e7e52058-c788-49aa-b5fe-bae054e31a4f'::uuid, 27.49, 27.50),  -- colacor 21349
  ('f6c1f7e5-4a1f-4b8a-a3af-4c7b76baf5db'::uuid, 921, 921.01),  -- colacor 21601
  ('f06e665e-ae3c-46c1-b638-d736e1cb4562'::uuid, 78.04, 78.03),  -- colacor 21680
  ('b0c9804e-41ea-45b0-a4f8-c43d1e65e918'::uuid, 183.99, 184.00),  -- colacor 21870
  ('f2938776-e7a9-4736-97c0-b238fd74551f'::uuid, 81.34, 81.35),  -- colacor 21906
  ('3491fa63-578c-4191-86f6-db2e51e8c7f0'::uuid, 412.6, 412.61),  -- colacor 21982
  ('37b61bb1-b6cb-46de-91a5-6cd9e19467cd'::uuid, 114.99, 115.00),  -- colacor 22332
  ('8dd5e5b8-0d9a-4d6c-bb6c-a65b30f1f79c'::uuid, 706.26, 706.25),  -- oben 10140
  ('716464f1-fd95-4715-91ca-efb0be93295e'::uuid, 127.9, 127.89),  -- oben 10550
  ('e4222182-0ee4-4476-a2bb-9948a8dd1ca2'::uuid, 3679.72, 3679.71),  -- oben 11052
  ('16cb833e-ed3a-4608-825b-a8c94ce52672'::uuid, 1451.5, 1300.00),  -- oben 7480
  ('3f3164ed-d241-46bf-8994-2b6e52bafa09'::uuid, 1451.5, 1300.00),  -- oben 7482
  ('e4204db4-33aa-4ed9-b0b9-f60b51353332'::uuid, 1048, 910.00),  -- oben 7483
  ('67d9e4d0-c362-4bf8-b70a-2f1984877d7a'::uuid, 3310.9, 3079.00),  -- oben 7496
  ('22883a96-51c1-4ff0-9afc-edbaee71b5e5'::uuid, 757.78, 572.00),  -- oben 7499
  ('06412399-6e30-419d-8c3d-d60caa939ced'::uuid, 3310.9, 3079.00),  -- oben 7501
  ('8c3465a0-8a48-4264-9f47-e11177ff10ad'::uuid, 2832.3, 2690.66),  -- oben 7514
  ('ee87bc9c-1431-4017-b0a7-5b2dfc0c88f9'::uuid, 1079.1, 971.19),  -- oben 7516
  ('c1bf5ffb-f862-4c17-9184-1d763d710975'::uuid, 163.4, 158.50),  -- oben 7520
  ('217a6d39-fe00-47ac-9a1d-82d1b3a07125'::uuid, 369.44, 140.00),  -- oben 7529
  ('8694f8b6-623a-4c5f-9a9b-e15b78f3673c'::uuid, 369.44, 140.00),  -- oben 7530
  ('e2d87293-7da9-482c-b054-fadf92059c27'::uuid, 4012.9, 3364.90),  -- oben 7537
  ('4c213791-d1ed-4466-a1ab-fc2f101b7c5b'::uuid, 2280, 2260.00),  -- oben 7542
  ('9066de41-b58c-4061-a691-944fa9d4f7eb'::uuid, 691.54, 322.10),  -- oben 7574
  ('8f3dd623-82c1-4ea7-9f69-184315b84faf'::uuid, 1006, 520.00),  -- oben 7580
  ('f6ce0078-5db7-4a0d-a898-c4f9c847de24'::uuid, 541.8, 514.71),  -- oben 7598
  ('e0b0be7e-f153-448e-8dfe-d84c2cbdfe31'::uuid, 1667.85, 1440.00),  -- oben 7613
  ('66b09050-1944-41d9-b4f7-952dc697a00b'::uuid, 1440, 1300.00),  -- oben 7616
  ('7585fce1-6f42-4be3-87f7-2ff2ae7e6d76'::uuid, 3319.29, 2956.90),  -- oben 7637
  ('78c51ecc-d0b8-4ddf-a4af-4f2d51a0daa6'::uuid, 335.01, 335.00),  -- oben 8162
  ('a56db148-8c49-4e26-9c2f-e16e9995e6d3'::uuid, 335.01, 335.00)   -- oben 8164
;
-- ALVO:FIM

DO $backfill$
DECLARE
  v_esperado int;
  v_ja       int;
  v_deriva   text;
  v_update   int;
BEGIN
  SELECT count(*) INTO v_esperado FROM leva11_esperado;

  -- 1) trava os pais ANTES de ler as linhas (comando próprio: o cálculo abaixo pega snapshot novo)
  PERFORM 1 FROM public.sales_orders so JOIN leva11_esperado e ON e.id = so.id ORDER BY so.id FOR UPDATE OF so;

  -- 2) relê o estado ATUAL de cada alvo, depois do lock
  CREATE TEMP TABLE leva11_atual ON COMMIT DROP AS
  SELECT e.id, e.antes, e.depois, so.total, so.subtotal, so.deleted_at, so.hash_payload,
         l.liq, l.n, l.apurado, l.linha_ok,
         EXISTS (SELECT 1 FROM private.leva11_backfill_total b WHERE b.sales_order_id = e.id) AS tem_backup
  FROM leva11_esperado e
  LEFT JOIN public.sales_orders so ON so.id = e.id
  LEFT JOIN LATERAL (
    SELECT sum(round(oi.quantity * oi.unit_price - oi.desconto_valor, 2)) AS liq,
           count(*) AS n,
           bool_and(oi.desconto_valor IS NOT NULL AND oi.unit_price IS NOT NULL AND oi.quantity IS NOT NULL) AS apurado,
           bool_and(oi.desconto_valor >= 0 AND oi.desconto_valor <= round(oi.quantity * oi.unit_price, 2) + 0.005) AS linha_ok
    FROM public.order_items oi WHERE oi.sales_order_id = e.id
  ) l ON true;

  -- 3) já aplicado (reaplicação): total = depois e backup existe → pula
  SELECT count(*) INTO v_ja FROM leva11_atual
   WHERE total = depois AND subtotal = depois AND tem_backup;

  -- 4) deriva: qualquer alvo pendente fora do estado medido aborta TUDO (fail-closed)
  SELECT string_agg(id::text, ', ') INTO v_deriva FROM leva11_atual a
   WHERE NOT (a.total = a.depois AND a.subtotal = a.depois AND a.tem_backup)
     AND NOT (a.hash_payload LIKE 'omie\_%' AND a.deleted_at IS NULL
              AND a.total = a.antes AND a.n > 0 AND a.apurado AND a.linha_ok AND a.liq = a.depois);
  IF v_deriva IS NOT NULL THEN
    RAISE EXCEPTION 'DERIVA_FALHOU: pedido(s) fora do estado medido em 2026-12-02 — refaça o pré-voo: %', v_deriva;
  END IF;

  INSERT INTO private.leva11_backfill_total (sales_order_id, total_antes, subtotal_antes, total_depois)
  SELECT id, total, subtotal, depois FROM leva11_atual WHERE total = antes AND NOT tem_backup
  ON CONFLICT (sales_order_id) DO NOTHING;

  UPDATE public.sales_orders so
     SET total = a.depois, subtotal = a.depois
    FROM leva11_atual a
   WHERE so.id = a.id AND a.total = a.antes;
  GET DIAGNOSTICS v_update = ROW_COUNT;

  IF v_update + v_ja <> v_esperado THEN
    RAISE EXCEPTION 'POS_FALHOU: % atualizados + % já aplicados ≠ % esperados', v_update, v_ja, v_esperado;
  END IF;
  RAISE NOTICE 'leva11 backfill: esperados=% atualizados=% ja_aplicados=%', v_esperado, v_update, v_ja;
END
$backfill$;

-- O trigger de coerência (CONSTRAINT, DEFERRED) dispara em qualquer UPDATE de sales_orders: roda AGORA,
-- dentro da transação — assim um ensaio com ROLLBACK também o exercita (revisão Codex).
SET CONSTRAINTS ALL IMMEDIATE;

-- PÓS (por EXECUÇÃO, só sobre os alvos desta migration) ──────────────────────────────────────────────
DO $pos$
BEGIN
  -- 1) todo alvo está no `depois`, com subtotal = total, e tem backup com o MESMO antes/depois do pré-voo
  IF EXISTS (SELECT 1 FROM leva11_esperado e
             LEFT JOIN public.sales_orders so ON so.id = e.id
             LEFT JOIN private.leva11_backfill_total b ON b.sales_order_id = e.id
             WHERE so.total IS DISTINCT FROM e.depois OR so.subtotal IS DISTINCT FROM e.depois
                OR b.total_antes IS DISTINCT FROM e.antes OR b.total_depois IS DISTINCT FROM e.depois) THEN
    RAISE EXCEPTION 'POS_FALHOU: alvo sem o total recalculado ou sem backup coerente com o pré-voo';
  END IF;
  -- 2) o backup é fechado: RLS ligada e nenhum papel de cliente lê
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'private.leva11_backfill_total'::regclass)
     OR has_table_privilege('authenticated', 'private.leva11_backfill_total', 'SELECT')
     OR has_table_privilege('anon', 'private.leva11_backfill_total', 'SELECT') THEN
    RAISE EXCEPTION 'POS_FALHOU: private.leva11_backfill_total sem RLS ou legível por authenticated/anon';
  END IF;
END
$pos$;
