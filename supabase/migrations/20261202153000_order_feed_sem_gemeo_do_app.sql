-- /sales leva 11 (B1) — o mesmo PV não conta duas vezes: order_feed esconde a linha do APP que tem gêmeo importado.   [money-path]
-- Prova: db/test-order-feed-leva11-gemeo.sh (PG17: view executada, soma, recorte "Meus", RLS, falsificação)
--
-- O QUE: o pedido que o app empurrou ao Omie (linha do APP) e o mesmo pedido trazido pelo importador
-- (linha IMPORTADA, hash 'omie_*') são duas linhas de sales_orders. A contagem canônica (kpi) já conta
-- uma só desde 20261001100001 — a IMPORTADA é a autoridade (é o que o Omie fatura) e a do app aponta
-- para ela em `gemeo_importado_id`. A view do feed não sabia disso: UNION ALL das duas → o PV aparecia
-- duas vezes na lista e order_feed_total (que lê esta view, também no ramo "Meus" via
-- order_feed_do_vendedor) somava o valor em dobro.
--   Prod (psql-ro 2026-12-02): 24 pares ativos, abr–jun/2026, R$ 13.419,56 em dobro em "Todos".
--   Nos 24 a linha do app tem vendedor_user_id NULL e a importada tem o vendedor → "Meus" não perde nada.
--   Em 7 o total difere e em 3 o cliente difere (o Omie mudou depois) — mostrar a importada é mostrar o
--   que o Omie fatura.
-- Casa pela chave do PV (account + hash canônico), não pelo ponteiro: mesmos 24 pares na prod (psql-ro).
-- A linha do app NÃO é apagada (é o recibo do envio: vendedor, checkout, edição pelo id dela) — só sai
-- desta view. Abrir pelo link direto (origin,id) segue funcionando.
--
-- Colunas, ordem e tipos da view: os MESMOS (só o WHERE do ramo sales_orders muda). security_invoker
-- repetido no CREATE (omitir resetaria a opção e a view leria como OWNER, furando a RLS).
-- Molde TRAVA → PRE → CREATE → PÓS. APLICAR: bun run db:aplicar <este arquivo> — o executor fornece a
-- transação (não há BEGIN/COMMIT aqui). Idempotente: reaplicar é seguro.
-- ORDEM: independente do Publish — a view não muda de forma e não há GRANT novo; o front velho segue ok.

-- TRAVA: ALTER sem efeito (security_invoker já é true na prod) prende a view até o COMMIT.
DO $trava$
BEGIN
  IF to_regclass('public.order_feed') IS NULL THEN
    RAISE EXCEPTION 'TRAVA: public.order_feed ausente — esta migration recria a view, não a cria';
  END IF;
  ALTER VIEW public.order_feed SET (security_invoker = true);
END
$trava$;

-- PRE: corpo vivo = o de 20261128212140 (md5 conferido na prod por psql-ro em 2026-12-02) ou já o desta.
DO $pre$
DECLARE
  v_view text := (SELECT md5(pg_catalog.pg_get_viewdef('public.order_feed'::regclass, true)));
BEGIN
  IF v_view IS NULL OR v_view NOT IN ('777cd218e819867f7aadd1af432e5101', '6dfdfa04b9c682f9b0adc4c8bd4e87b8') THEN
    RAISE EXCEPTION 'PRE_FALHOU: order_feed vivo (md5 %) não é o de 20261128212140 nem este — outra sessão mudou a view; confira antes de recriar', v_view;
  END IF;
END
$pre$;

-- Sem GRANT novo: o filtro usa account/hash_payload/omie_pedido_id/deleted_at, todas já legíveis por
-- authenticated (grant por coluna). gemeo_importado_id segue FECHADA (revisão Codex: abri-la mostraria ao
-- dono do recibo o UUID da importada de OUTRO cliente).

-- ─ a view ───────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW public.order_feed
WITH (security_invoker = true)
AS
SELECT
  f.origin,
  f.id,
  f.created_at,
  f.account,
  f.order_number,
  f.omie_pedido_id,
  f.customer_user_id,
  p.name::text AS customer_name,
  -- Nome de cada item: sales usa 'descricao' (vazio fica de fora); afiação usa category → name → 'Afiação'.
  CASE WHEN jsonb_typeof(f.items) = 'array' THEN COALESCE((
    SELECT array_agg(n.nome ORDER BY t.ord) FILTER (WHERE n.nome IS NOT NULL)
    FROM jsonb_array_elements(f.items) WITH ORDINALITY AS t(elem, ord)
    CROSS JOIN LATERAL (SELECT CASE WHEN f.origin = 'sales'
      THEN NULLIF(t.elem->>'descricao', '')
      ELSE COALESCE(NULLIF(t.elem->>'category', ''), NULLIF(t.elem->>'name', ''), 'Afiação') END AS nome) n
  ), '{}'::text[]) ELSE '{}'::text[] END AS item_names,
  -- Quantidade: sales soma 'quantidade', afiação soma 'quantity'. Um item sem quantidade numérica (ou
  -- `items` que não é lista) deixa a soma NULL — a soma parcial teria cara de total. Lista vazia = 0.
  CASE WHEN jsonb_typeof(f.items) = 'array' THEN (
    -- O cast só roda no item legível (o agregado avalia toda linha, antes do CASE de fora).
    SELECT CASE WHEN bool_and(q.legivel) IS DISTINCT FROM false
                THEN COALESCE(sum(CASE WHEN q.legivel THEN q.texto::numeric END), 0) END
    FROM jsonb_array_elements(f.items) AS elem
    CROSS JOIN LATERAL (SELECT CASE WHEN f.origin = 'sales' THEN 'quantidade' ELSE 'quantity' END AS chave) k
    CROSS JOIN LATERAL (SELECT elem->>k.chave AS texto,
                               COALESCE((elem->>k.chave) ~ '^-?[0-9]+(\.[0-9]+)?$', false) AS legivel) q
  ) END::numeric AS item_quantity,
  f.status,
  f.subtotal,
  f.total,
  -- Nome do cliente (minúsculo, sem acento, entidades HTML decodificadas) + a base pré-calculada.
  (translate(lower(
    COALESCE(replace(replace(replace(replace(replace(p.name,
      '&amp;', '&'), '&apos;', ''''), '&quot;', '"'), '&lt;', '<'), '&gt;', '>'), '')
  ), 'áàâãäåéèêëíìîïóòôõöúùûüçñýÿÁÀÂÃÄÅÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇÑÝ',
    'aaaaaaeeeeiiiiooooouuuucnyyaaaaaaeeeeiiiiooooouuuucny') || f.busca_base)::text AS busca,
  f.origem_omie
FROM (
    SELECT
      'sales'::text               AS origin,
      so.id::uuid                 AS id,
      so.created_at::timestamptz  AS created_at,
      so.account::text            AS account,
      so.omie_numero_pedido::text AS order_number,
      so.omie_pedido_id::bigint   AS omie_pedido_id,
      so.customer_user_id::uuid   AS customer_user_id,
      so.items                    AS items,
      so.status::text             AS status,
      so.subtotal::numeric        AS subtotal,
      so.total::numeric           AS total,
      so.busca_base               AS busca_base,
      COALESCE(so.hash_payload LIKE 'omie\_%', false) AS origem_omie
    FROM public.sales_orders so
    WHERE so.deleted_at IS NULL
      -- Linha do APP (hash nulo, com pid) cujo PV tem importada VIVA: o PV já está aqui pela IMPORTADA (a
      -- autoridade). Leva 11. Casa pela CHAVE do PV — (account, hash canônico 'omie_<conta>_<pid>', índice
      -- único uniq_sales_orders_omie_hash) —, não pelo ponteiro gemeo_importado_id: só colunas que o
      -- authenticated já lê, sem expor a outro cliente o UUID da gêmea, e imune a ponteiro velho.
      -- Importada apagada (ou fora da RLS de quem lê) → a linha do app fica: o PV nunca some da lista.
      AND NOT (so.hash_payload IS NULL AND so.omie_pedido_id IS NOT NULL AND EXISTS (
            SELECT 1 FROM public.sales_orders g
            WHERE g.account = so.account
              AND g.hash_payload = 'omie_' || so.account || '_' || so.omie_pedido_id
              AND g.deleted_at IS NULL))

    UNION ALL

    SELECT
      'afiacao'::text             AS origin,
      o.id::uuid                  AS id,
      o.created_at::timestamptz   AS created_at,
      'colacor_sc'::text          AS account,
      NULL::text                  AS order_number,
      NULL::bigint                AS omie_pedido_id,
      o.user_id::uuid             AS customer_user_id,
      o.items                     AS items,
      o.status::text              AS status,
      o.subtotal::numeric         AS subtotal,
      o.total::numeric            AS total,
      private.busca_base_pedido('afiacao', o.items, NULL, o.total::numeric) AS busca_base,
      false                       AS origem_omie
    FROM public.orders o
) f
LEFT JOIN public.profiles p ON p.user_id = f.customer_user_id;

COMMENT ON VIEW public.order_feed IS
  'Read model da listagem de pedidos (/sales): UNION de sales_orders + orders (afiação) com nome do cliente. Enxuto — detalhe busca por (origin,id). busca = nome do cliente + sales_orders.busca_base (gerada) para .ilike no servidor. origem_omie = procedência Omie (hash_payload omie_*), não o status. item_quantity = soma das quantidades, NULL se algum item não tem quantidade legível. A linha do APP cujo PV (account + hash omie_<conta>_<pid>) tem importada viva fica de fora (o PV aparece uma vez, pela importada). Sem CTE de propósito. security_invoker.';

-- PÓS ────────────────────────────────────────────────────────────────────────────────────────────
DO $pos$
BEGIN
  IF has_column_privilege('authenticated', 'public.sales_orders', 'gemeo_importado_id', 'SELECT')
     OR has_column_privilege('authenticated', 'public.sales_orders', 'vendedor_user_id', 'SELECT')
     OR has_column_privilege('authenticated', 'public.sales_orders', 'omie_payload', 'SELECT') THEN
    RAISE EXCEPTION 'POS_FALHOU: authenticated lê coluna fechada de propósito (gemeo_importado_id/vendedor_user_id/omie_payload)';
  END IF;
  IF (SELECT md5(pg_catalog.pg_get_viewdef('public.order_feed'::regclass, true))) IS DISTINCT FROM '6dfdfa04b9c682f9b0adc4c8bd4e87b8' THEN
    RAISE EXCEPTION 'POS_FALHOU: order_feed não ficou com o corpo desta migration';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_class c, unnest(c.reloptions) o
    WHERE c.oid = 'public.order_feed'::regclass AND o IN ('security_invoker=true', 'security_invoker=on')
  ) THEN
    RAISE EXCEPTION 'POS_FALHOU: order_feed perdeu security_invoker — leria como OWNER e furaria a RLS';
  END IF;
  IF (SELECT string_agg(attname || ':' || format_type(atttypid, atttypmod), ',' ORDER BY attnum) FROM pg_catalog.pg_attribute
      WHERE attrelid = 'public.order_feed'::regclass AND attnum > 0 AND NOT attisdropped)
     IS DISTINCT FROM 'origin:text,id:uuid,created_at:timestamp with time zone,account:text,order_number:text,omie_pedido_id:bigint,customer_user_id:uuid,customer_name:text,item_names:text[],item_quantity:numeric,status:text,subtotal:numeric,total:numeric,busca:text,origem_omie:boolean' THEN
    RAISE EXCEPTION 'POS_FALHOU: colunas/tipos de order_feed mudaram — a view só pode trocar o WHERE';
  END IF;
  -- Por EXECUÇÃO sobre os dados reais: (1) nenhuma linha do app cujo PV tem importada viva sobra na view;
  -- (2) cobertura — todo pedido de venda VIVO aparece, por si ou pela importada viva do mesmo PV.
  IF EXISTS (SELECT 1 FROM public.order_feed f JOIN public.sales_orders so ON so.id = f.id
             JOIN public.sales_orders g ON g.account = so.account
                                       AND g.hash_payload = 'omie_' || so.account || '_' || so.omie_pedido_id
                                       AND g.deleted_at IS NULL
             WHERE f.origin = 'sales' AND so.hash_payload IS NULL) THEN
    RAISE EXCEPTION 'POS_FALHOU: a view ainda mostra linha do app cujo PV tem importada viva';
  END IF;
  IF EXISTS (SELECT 1 FROM public.sales_orders so
             WHERE so.deleted_at IS NULL
               AND NOT EXISTS (SELECT 1 FROM public.order_feed f WHERE f.origin = 'sales' AND f.id = so.id)
               AND NOT EXISTS (SELECT 1 FROM public.sales_orders g JOIN public.order_feed f ON f.origin = 'sales' AND f.id = g.id
                               WHERE g.account = so.account
                                 AND g.hash_payload = 'omie_' || so.account || '_' || so.omie_pedido_id)) THEN
    RAISE EXCEPTION 'POS_FALHOU: um PV vivo sumiu da view — nem a linha dele nem a importada estão lá';
  END IF;
END
$pos$;
