-- ============================================================================================
-- /sales leva 10 — CONDIÇÃO DE PAGAMENTO dos pedidos importados do Omie.
-- Registro: docs/historico/condicao-pagamento-pedido-omie.md
--
-- O defeito: o cupom do /sales e o /sales/print leem o prazo SÓ de
-- `omie_payload.cabecalho.codigo_parcela`. O pedido importado do Omie (hash_payload omie_*) nunca
-- teve payload — em prod (psql-ro, 2026-12-01) os 513 pedidos ativos dos últimos 30 dias são todos
-- importados e todos têm `omie_payload` NULL. Todo cupom real saía sem "Prazo"/"Vencimentos",
-- igual ao de um pedido à vista. O Omie MANDA a condição: `ListarPedidos` real de 20/11–01/12 trouxe
-- `cabecalho.codigo_parcela` (string: A28, 000, S41…) e `cabecalho.qtde_parcelas` (int) em 167/167.
--
-- O que esta migration faz (só ADITIVA — compatível com a edge e o front que estão no ar):
--   1. Três colunas dedicadas, com UM escritor (a RPC do item 2, chamada pela edge):
--        condicao_parcela_codigo — `cabecalho.codigo_parcela` do PRÓPRIO pedido no Omie;
--        condicao_qtde_parcelas  — `cabecalho.qtde_parcelas` (0 é legítimo no '000');
--        condicao_lida_em        — quando a edge leu a condição (ou ela mudou). NULL = ainda não
--                                  lida ⇒ distingue "não sei" de "Omie sem condição".
--      NÃO no `omie_payload`: jsonb com vários escritores (criação, edição, liberação) — sinal
--      money-path vai em coluna dedicada com 1 escritor (CLAUDE.md).
--   2. `sales_orders_registrar_condicao_omie(account, pedidos)` — o escritor (service_role).
--   3. `staff_get_sales_order_impressao(ids)` — a leitura do cupom (payload + condição), gate staff.
--      Na linha do APP com gêmeo importado, devolve a condição do GÊMEO (a viva, relida do Omie).
--      Sem GRANT de coluna para `authenticated`: sales_orders é fechada por coluna desde
--      20260709163500 e o authz:check trata GRANT novo como reabertura (precedente: vendedor_*).
--
-- Caminho: `bun run db:aplicar` (a transação é do executor — sem BEGIN/COMMIT aqui).
-- ============================================================================================

-- ── 1. colunas ─────────────────────────────────────────────────────────────────────────────
ALTER TABLE public.sales_orders
  ADD COLUMN IF NOT EXISTS condicao_parcela_codigo text,
  ADD COLUMN IF NOT EXISTS condicao_qtde_parcelas integer,
  ADD COLUMN IF NOT EXISTS condicao_lida_em timestamptz;

COMMENT ON COLUMN public.sales_orders.condicao_parcela_codigo IS
  'cabecalho.codigo_parcela do PRÓPRIO pedido importado do Omie. Escritor único: '
  'sales_orders_registrar_condicao_omie. NULL = não lida ou Omie sem condição (ver condicao_lida_em). '
  'Pedido do APP (hash_payload NULL) guarda a condição no omie_payload, não aqui.';
COMMENT ON COLUMN public.sales_orders.condicao_qtde_parcelas IS
  'cabecalho.qtde_parcelas do pedido importado do Omie (0 é legítimo no 000). Mesmo escritor.';
COMMENT ON COLUMN public.sales_orders.condicao_lida_em IS
  'Quando o sync leu a condição deste pedido pela 1ª vez (ou ela mudou). NULL = ainda não lida.';

-- Invariantes: código não-vazio sem espaço nas pontas; quantidade plausível; valor ⇒ lido.
DO $chk$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
                  WHERE conrelid = 'public.sales_orders'::regclass
                    AND conname = 'sales_orders_condicao_coerente') THEN
    ALTER TABLE public.sales_orders ADD CONSTRAINT sales_orders_condicao_coerente CHECK (
      (condicao_parcela_codigo IS NULL
        OR (length(condicao_parcela_codigo) BETWEEN 1 AND 20
            AND condicao_parcela_codigo = btrim(condicao_parcela_codigo)))
      AND (condicao_qtde_parcelas IS NULL OR condicao_qtde_parcelas BETWEEN 0 AND 99)
      AND (condicao_qtde_parcelas IS NULL OR condicao_parcela_codigo IS NOT NULL)
      AND (condicao_parcela_codigo IS NULL OR condicao_lida_em IS NOT NULL)
    );
  END IF;
END
$chk$;

-- ── 2. o escritor ──────────────────────────────────────────────────────────────────────────
-- p_pedidos = [{ "codigo_pedido": <bigint>, "codigo_parcela": <text|null>, "qtde_parcelas": <int|null> }, …]
-- de UMA conta. Casa só o pedido IMPORTADO daquela conta, pelo hash canônico exato
-- `omie_<conta>_<codigo>` (único — índice parcial); a linha do APP (hash NULL) e a de outra conta
-- nunca são tocadas. O resto do lote (pedido que não está no banco) é ignorado e contado.
-- Ausente ≠ apagar: `codigo_parcela` null NÃO apaga um código já conhecido — o PAR (código,
-- quantidade) fica inteiro. Nunca lido + null ⇒ grava só `condicao_lida_em` ("Omie sem condição").
-- Idempotente: só escreve quando não lido, ou quando código/quantidade mudaram — re-ler o mesmo
-- pedido a cada 2h não toca a linha (nem o updated_at).
CREATE OR REPLACE FUNCTION public.sales_orders_registrar_condicao_omie(p_account text, p_pedidos jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_recebidos   integer;
  v_distintos   integer;
  v_casados     integer;
  v_atualizados integer;
BEGIN
  IF p_account IS NULL OR p_account NOT IN ('oben', 'colacor') THEN
    RAISE EXCEPTION 'CONDICAO_CONTA_INVALIDA: %', coalesce(p_account, '<null>') USING ERRCODE = '22023';
  END IF;
  IF p_pedidos IS NULL OR jsonb_typeof(p_pedidos) <> 'array' THEN
    RAISE EXCEPTION 'CONDICAO_PAYLOAD_INVALIDO: p_pedidos precisa ser array' USING ERRCODE = '22023';
  END IF;

  -- Validação por elemento: tipo errado é 22023 (bug do chamador), não um "sem condição" gravado.
  -- CASE (não OR): só ele garante a ORDEM — o cast numérico não pode rodar antes do teste de tipo.
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_pedidos) x
     WHERE CASE
             WHEN jsonb_typeof(x) <> 'object' THEN true
             WHEN jsonb_typeof(x->'codigo_pedido') IS DISTINCT FROM 'number' THEN true
             WHEN (x->>'codigo_pedido')::numeric NOT BETWEEN 1 AND 9000000000000000000 THEN true
             WHEN (x->>'codigo_pedido')::numeric <> trunc((x->>'codigo_pedido')::numeric) THEN true
             WHEN coalesce(jsonb_typeof(x->'codigo_parcela'), 'null') NOT IN ('string', 'null') THEN true
             WHEN jsonb_typeof(x->'codigo_parcela') = 'string'
                  AND (length(x->>'codigo_parcela') NOT BETWEEN 1 AND 20
                       OR x->>'codigo_parcela' <> btrim(x->>'codigo_parcela')) THEN true
             WHEN coalesce(jsonb_typeof(x->'qtde_parcelas'), 'null') NOT IN ('number', 'null') THEN true
             WHEN jsonb_typeof(x->'qtde_parcelas') = 'number' THEN
                  (x->>'qtde_parcelas')::numeric NOT BETWEEN 0 AND 99
                  OR (x->>'qtde_parcelas')::numeric <> trunc((x->>'qtde_parcelas')::numeric)
                  OR jsonb_typeof(x->'codigo_parcela') IS DISTINCT FROM 'string'
             ELSE false
           END
  ) THEN
    RAISE EXCEPTION 'CONDICAO_PAYLOAD_INVALIDO: codigo_pedido inteiro > 0, codigo_parcela texto aparado (1-20) ou null, qtde_parcelas inteiro 0-99 só com codigo_parcela'
      USING ERRCODE = '22023';
  END IF;

  SELECT count(*), count(DISTINCT (x->>'codigo_pedido')::bigint)
    INTO v_recebidos, v_distintos
    FROM jsonb_array_elements(p_pedidos) x;
  -- O mesmo pedido duas vezes no lote: qual condição vale? Ambíguo — recusa em vez de sortear.
  IF v_recebidos IS DISTINCT FROM v_distintos THEN
    RAISE EXCEPTION 'CONDICAO_PAYLOAD_DUPLICADO: % elementos, % pedidos distintos', v_recebidos, v_distintos
      USING ERRCODE = '22023';
  END IF;

  WITH l AS (
    SELECT (x->>'codigo_pedido')::bigint  AS codigo_pedido,
           x->>'codigo_parcela'           AS codigo,
           (x->>'qtde_parcelas')::integer AS qtde
      FROM jsonb_array_elements(p_pedidos) x
  ),
  alvo AS (
    SELECT so.id,
           -- O PAR inteiro: com código lido, vale o lido (código E quantidade); sem código, o conhecido.
           CASE WHEN l.codigo IS NOT NULL THEN l.codigo ELSE so.condicao_parcela_codigo END AS codigo_final,
           -- Quantidade ilegível (null) com o MESMO código não apaga a conhecida; código novo leva a quantidade lida.
           CASE WHEN l.codigo IS NULL THEN so.condicao_qtde_parcelas
                WHEN l.qtde IS NULL AND l.codigo = so.condicao_parcela_codigo THEN so.condicao_qtde_parcelas
                ELSE l.qtde END AS qtde_final
      FROM l
      JOIN public.sales_orders so
        ON so.hash_payload = 'omie_' || p_account || '_' || l.codigo_pedido::text
       AND so.account = p_account
  ),
  upd AS (
    UPDATE public.sales_orders so
       SET condicao_parcela_codigo = a.codigo_final,
           condicao_qtde_parcelas  = a.qtde_final,
           condicao_lida_em        = now()
      FROM alvo a
     WHERE so.id = a.id
       AND (so.condicao_lida_em IS NULL
            OR so.condicao_parcela_codigo IS DISTINCT FROM a.codigo_final
            OR so.condicao_qtde_parcelas  IS DISTINCT FROM a.qtde_final)
    RETURNING so.id
  )
  SELECT (SELECT count(*) FROM alvo), (SELECT count(*) FROM upd)
    INTO v_casados, v_atualizados;

  RETURN jsonb_build_object(
    'recebidos', v_recebidos,
    'casados', v_casados,
    'atualizados', v_atualizados,
    'fora_do_banco', v_recebidos - v_casados
  );
END
$fn$;

REVOKE ALL ON FUNCTION public.sales_orders_registrar_condicao_omie(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sales_orders_registrar_condicao_omie(text, jsonb) TO service_role;

-- ── 3. a leitura do cupom ──────────────────────────────────────────────────────────────────
-- Uma linha por pedido EXISTENTE do lote: o cupom trata id que não voltou como leitura incompleta
-- (nunca "sem condição"). Gate: o mesmo do staff_get_sales_order_payload (employee/master/service_role).
CREATE OR REPLACE FUNCTION public.staff_get_sales_order_impressao(p_order_ids uuid[])
RETURNS TABLE(
  id uuid,
  omie_payload jsonb,
  condicao_parcela_codigo text,
  condicao_qtde_parcelas integer,
  condicao_lida_em timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $fn$
BEGIN
  IF NOT (
    coalesce(auth.role(), '') = 'service_role'
    OR public.has_role(auth.uid(), 'employee'::public.app_role)
    OR public.has_role(auth.uid(), 'master'::public.app_role)
  ) THEN
    RAISE EXCEPTION 'Acesso negado: requer perfil de staff (employee/master)'
      USING ERRCODE = '42501';
  END IF;

  -- Gêmeo (linha do APP com `gemeo_importado_id` — o CHECK sales_orders_gemeo_e_recibo garante que só a do app o
  -- tem): a condição VIVA é a da linha importada, que o sync relê do Omie; o payload do app guarda a que o app
  -- ENVIOU, e o financeiro pode tê-la trocado no Omie depois. Mas só vence a leitura do gêmeo IGUAL OU MAIS NOVA que
  -- o último write-back do app (`omie_reconciliado_em`, gravado pela edição e pela liberação): editar o prazo pelo
  -- app depois da leitura faria o gêmeo velho imprimir o prazo de ANTES até o sync relê-lo — ou para sempre, fora da
  -- janela de 5 dias (revisão Fable do diff). Gêmeo não lido, ou mais velho → a própria linha (payload, no cupom).
  RETURN QUERY
  SELECT so.id,
         so.omie_payload,
         CASE WHEN g.id IS NOT NULL THEN g.condicao_parcela_codigo ELSE so.condicao_parcela_codigo END,
         CASE WHEN g.id IS NOT NULL THEN g.condicao_qtde_parcelas  ELSE so.condicao_qtde_parcelas  END,
         CASE WHEN g.id IS NOT NULL THEN g.condicao_lida_em        ELSE so.condicao_lida_em        END
    FROM public.sales_orders so
    LEFT JOIN public.sales_orders g
      ON g.id = so.gemeo_importado_id
     -- Gêmeo não lido devolve NULL nas três — o mesmo que a linha do app, que nunca tem condição própria (o escritor
     -- só toca importado). Por isso não há filtro de `g.condicao_lida_em IS NOT NULL` aqui: seria camada redundante.
     AND (so.omie_reconciliado_em IS NULL OR g.condicao_lida_em >= so.omie_reconciliado_em)
   WHERE so.id = ANY(p_order_ids);
END
$fn$;

REVOKE ALL ON FUNCTION public.staff_get_sales_order_impressao(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.staff_get_sales_order_impressao(uuid[]) TO authenticated, service_role;

-- ── postcondição ───────────────────────────────────────────────────────────────────────────
DO $post$
BEGIN
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'sales_orders'
         AND column_name IN ('condicao_parcela_codigo', 'condicao_qtde_parcelas', 'condicao_lida_em')) IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'P1_FALHOU: faltam colunas da condição em sales_orders — a edge nova falharia o escritor';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
                  WHERE conrelid = 'public.sales_orders'::regclass
                    AND conname = 'sales_orders_condicao_coerente' AND convalidated) THEN
    RAISE EXCEPTION 'P2_FALHOU: CHECK sales_orders_condicao_coerente ausente ou NOT VALID';
  END IF;
  IF has_column_privilege('authenticated', 'public.sales_orders', 'condicao_parcela_codigo', 'UPDATE')
     OR has_column_privilege('authenticated', 'public.sales_orders', 'condicao_parcela_codigo', 'SELECT') THEN
    RAISE EXCEPTION 'P3_FALHOU: authenticated lê/escreve condicao_parcela_codigo direto — coluna reaberta ou escritor deixou de ser único';
  END IF;
  IF has_function_privilege('anon', 'public.sales_orders_registrar_condicao_omie(text, jsonb)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.sales_orders_registrar_condicao_omie(text, jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.sales_orders_registrar_condicao_omie(text, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'P4_FALHOU: ACL do escritor errada (só service_role executa)';
  END IF;
  IF has_function_privilege('anon', 'public.staff_get_sales_order_impressao(uuid[])', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.staff_get_sales_order_impressao(uuid[])', 'EXECUTE') THEN
    RAISE EXCEPTION 'P5_FALHOU: ACL da leitura do cupom errada (anon fora, authenticated dentro com gate staff)';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'public.sales_orders_registrar_condicao_omie(text, jsonb)'::regprocedure)
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'public.staff_get_sales_order_impressao(uuid[])'::regprocedure) THEN
    RAISE EXCEPTION 'P6_FALHOU: escritor e leitura precisam ser SECURITY DEFINER (sales_orders é fechada por coluna)';
  END IF;
  RAISE NOTICE 'condicao_pagamento_omie: 3 colunas + CHECK, escritor service_role, leitura do cupom staff';
END
$post$;
