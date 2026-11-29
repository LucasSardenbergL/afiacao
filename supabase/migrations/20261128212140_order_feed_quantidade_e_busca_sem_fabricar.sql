-- /sales leva 5 (revisão final pós-leva 4) — order_feed e a busca sem número fabricado.   [money-path]
-- Prova: db/test-order-feed-leva5.sh (PG17: view executada, paridade, RLS, falsificação)
--
-- M1 private.busca_base_pedido fazia COALESCE(p_total, 0): um total NULO entrava no texto de busca
--    como "0.00"/"0,00", e buscar "0,00" achava o pedido sem total (ausente ≠ zero). Agora total nulo
--    não escreve nada nas duas linhas do total. Para total NÃO nulo o texto é IDÊNTICO ao de antes —
--    o contrato IMMUTABLE segue valendo e a coluna gerada sales_orders.busca_base (STORED) não precisa
--    ser recalculada: sales_orders.total e orders.total são NOT NULL (psql-ro 2026-11-28: 0 linhas
--    nulas). O efeito hoje é latente; a correção é a régua, não um backfill.
-- M2 order_feed.item_quantity somava a quantidade de cada item com um PADRÃO para o item ilegível:
--    afiação contava 1, venda contava 0 — a soma parcial saía com cara de total ("qtd. 3"). Agora,
--    se QUALQUER item não tem quantidade numérica (ou `items` não é lista), item_quantity é NULL (a
--    lista não mostra "qtd."). Lista vazia segue 0. psql-ro 2026-11-28: 0 itens ilegíveis na prod
--    (afiação e venda) — nenhuma linha muda de valor hoje.
--
-- Colunas, ordem e tipos da view: os MESMOS (só o corpo de item_quantity muda). security_invoker
-- repetido no CREATE (omitir resetaria a opção e a view leria como OWNER, furando a RLS).
--
-- Molde TRAVA → PRE → CREATE → PÓS. Transacional (BEGIN/COMMIT): cole INTEIRO no SQL Editor.
-- Idempotente: re-colar é seguro. ORDEM: só DEPOIS do Publish do front da leva 5 — o front antigo exige
-- item_quantity não nulo (COLUNAS_FEED_EXIGIDAS) e uma linha NULL derrubaria a página da lista. Hoje são
-- 0 linhas afetadas, mas a ordem é Publish → migration (revisão independente da leva 5).

BEGIN;

-- TRAVA: ALTER sem efeito (security_invoker já é true na prod) prende a view até o COMMIT.
DO $trava$
BEGIN
  IF to_regclass('public.order_feed') IS NULL THEN
    RAISE EXCEPTION 'TRAVA: public.order_feed ausente — esta migration recria a view, não a cria';
  END IF;
  ALTER VIEW public.order_feed SET (security_invoker = true);
END
$trava$;

-- PRE: corpos vivos = os de 20261127214433 (md5 conferidos na prod em 2026-11-28) ou já os desta.
DO $pre$
DECLARE
  v_view text := (SELECT md5(pg_catalog.pg_get_viewdef('public.order_feed'::regclass, true)));
  v_fn   text := (SELECT md5(pg_catalog.pg_get_functiondef(p))
                    FROM (SELECT to_regprocedure('private.busca_base_pedido(text,jsonb,text,numeric)') AS p) x
                   WHERE p IS NOT NULL);
BEGIN
  IF v_view IS NULL OR v_view NOT IN ('7f74d95f5205b25fa9e35c64f20bb44e', '777cd218e819867f7aadd1af432e5101') THEN
    RAISE EXCEPTION 'PRE_FALHOU: order_feed vivo (md5 %) não é o de 20261127214433 nem este — outra sessão mudou a view; confira antes de recriar', v_view;
  END IF;
  IF v_fn IS NULL OR v_fn NOT IN ('96644bddea4c35d52f4af675a55e3a43', 'c3ea4577ebec12901c83fb33efab85ce') THEN
    RAISE EXCEPTION 'PRE_FALHOU: private.busca_base_pedido viva (md5 %) não é a de 20261127214433 nem esta', v_fn;
  END IF;
END
$pre$;

-- M1 ─ texto de busca sem o total nulo ──────────────────────────────────────────────────────────
-- IMMUTABLE de verdade: só jsonb/texto/numeric. Mudar o corpo NÃO recalcula as linhas gravadas
-- (coluna gerada STORED): para total não nulo a saída é a mesma de antes, por construção.
CREATE OR REPLACE FUNCTION private.busca_base_pedido(p_origin text, p_items jsonb, p_numero text, p_total numeric)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path TO 'pg_catalog'
AS $fn$
  SELECT translate(lower(
    E'\n' || COALESCE(p_numero, '')
    || E'\n' || CASE WHEN jsonb_typeof(p_items) = 'array' THEN COALESCE((
         SELECT string_agg(n.nome, ' ' ORDER BY t.ord)
         FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(elem, ord)
         CROSS JOIN LATERAL (SELECT CASE WHEN p_origin = 'sales'
           THEN NULLIF(t.elem->>'descricao', '')
           ELSE COALESCE(NULLIF(t.elem->>'category', ''), NULLIF(t.elem->>'name', ''), 'Afiação') END AS nome) n
       ), '') ELSE '' END
    -- Total nulo = não se sabe: as duas linhas ficam vazias (nunca "0,00").
    || E'\n' || COALESCE(round(p_total, 2)::text, '')
    || E'\n' || COALESCE(replace(round(p_total, 2)::text, '.', ','), '')
  ), 'áàâãäåéèêëíìîïóòôõöúùûüçñýÿÁÀÂÃÄÅÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇÑÝ',
     'aaaaaaeeeeiiiiooooouuuucnyyaaaaaaeeeeiiiiooooouuuucny')
$fn$;

COMMENT ON FUNCTION private.busca_base_pedido(text, jsonb, text, numeric) IS
  'Parte da coluna order_feed.busca que não depende do cliente: \n número \n itens \n total \n total com vírgula, em minúsculas e sem acento. Total nulo deixa as linhas do total vazias (ausente ≠ zero). Base da coluna gerada sales_orders.busca_base.';

-- EXECUTE segue no padrão (PUBLIC), como em 20261127214433: função pura e lida por todo papel que grava
-- sales_orders ou lê order_feed. CREATE OR REPLACE preserva o ACL.

-- M2 ─ a view ────────────────────────────────────────────────────────────────────────────────────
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
  'Read model da listagem de pedidos (/sales): UNION de sales_orders + orders (afiação) com nome do cliente. Enxuto — detalhe busca por (origin,id). busca = nome do cliente + sales_orders.busca_base (gerada) para .ilike no servidor. origem_omie = procedência Omie (hash_payload omie_*), não o status. item_quantity = soma das quantidades, NULL se algum item não tem quantidade legível. Sem CTE de propósito. security_invoker.';

-- PÓS ────────────────────────────────────────────────────────────────────────────────────────────
DO $pos$
BEGIN
  IF (SELECT md5(pg_catalog.pg_get_viewdef('public.order_feed'::regclass, true))) IS DISTINCT FROM '777cd218e819867f7aadd1af432e5101' THEN
    RAISE EXCEPTION 'POS_FALHOU: order_feed não ficou com o corpo desta migration';
  END IF;
  IF (SELECT md5(pg_catalog.pg_get_functiondef('private.busca_base_pedido(text,jsonb,text,numeric)'::regprocedure)))
     IS DISTINCT FROM 'c3ea4577ebec12901c83fb33efab85ce' THEN
    RAISE EXCEPTION 'POS_FALHOU: private.busca_base_pedido não ficou com o corpo desta migration';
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
    RAISE EXCEPTION 'POS_FALHOU: colunas/tipos de order_feed mudaram — a view só pode trocar o corpo de item_quantity';
  END IF;
  -- M1 por EXECUÇÃO (não só o corpo): total nulo não escreve "0"; total não nulo segue igual.
  IF private.busca_base_pedido('afiacao', '[]'::jsonb, NULL, NULL) IS DISTINCT FROM E'\n\n\n\n' THEN
    RAISE EXCEPTION 'POS_FALHOU: busca_base_pedido com total nulo ainda escreve o total';
  END IF;
  IF private.busca_base_pedido('sales', '[{"descricao":"Verniz"}]'::jsonb, '12', 100.005) IS DISTINCT FROM E'\n12\nverniz\n100.01\n100,01' THEN
    RAISE EXCEPTION 'POS_FALHOU: busca_base_pedido mudou o texto de um total NÃO nulo — a coluna gerada ficaria inconsistente';
  END IF;
END
$pos$;

COMMIT;
