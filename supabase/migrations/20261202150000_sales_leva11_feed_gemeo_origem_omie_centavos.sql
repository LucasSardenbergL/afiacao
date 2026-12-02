-- /sales leva 11 (revisão final Codex, 02/12/2026) — feed sem gêmeo, origem Omie imutável no banco, total por centavos.  [money-path]
-- Prova: db/test-sales-leva11.sh (PG17: execução, RLS como authenticated, negativos por SQLSTATE, falsificação nos 2 locales)
--
-- M1 (P2-2) order_feed: o recibo do app com espelho importado VIVO do mesmo PV sai do feed — o importado vence
--    (decisão do founder, 02/12). Prod (psql-ro 02/12): 24 pares vivos, R$ 13.419,56 contados em dobro na soma.
--    order_feed_total e order_feed_do_vendedor leem a view e herdam. Colunas, ordem e tipos: os MESMOS.
--    security_invoker repetido no CREATE (omitir resetaria a opção e a view leria como OWNER, furando a RLS).
-- M2 (P2-6) trigger BEFORE INSERT OR UPDATE em sales_orders: `authenticated`/`anon` não alteram linha importada
--    do Omie (hash_payload omie_*) nem inserem uma com hash Omie. A invariante "origem Omie não editável" só
--    existia na UI/edge; a policy sales_orders_update_staff deixava PATCH em total/items/omie_payload pelo PostgREST.
--    Função SECURITY INVOKER de propósito: `current_user` é o papel de quem executa (DEFINER o trocaria pelo dono).
--    Escritores legítimos de importados rodam como service_role (sync, reprocess) ou postgres (DEFINER: baixa,
--    vendedor, condição) — mapeados um a um, nenhum é authenticated.
-- M3 (P2-4) aplicar_edicao_pedido_omie (8 args): total = soma das LINHAS arredondadas, round(qtd*preco, 2). Aceita
--    p_total da edge v1.61 (soma crua) ou v1.62 (por linha) e grava sempre o canônico. CREATE OR REPLACE preserva
--    o ACL (EXECUTE revogado de todos; só os wrappers DEFINER chamam). Corpo = o vivo da prod (md5 69e492be…) + a régua.
--
-- Molde TRAVA → PRE → CREATE → PÓS. Sem BEGIN/COMMIT: a transação é do `bun run db:aplicar`.
-- Idempotente: re-aplicar é seguro. ORDEM: esta migration ANTES da edge omie-vendas-sync v1.62.

-- TRAVA: ALTERs sem efeito prendem a view e a função até o fim da transação (CREATE concorrente espera e falha na PRE).
DO $trava$
BEGIN
  IF to_regclass('public.order_feed') IS NULL THEN
    RAISE EXCEPTION 'TRAVA: public.order_feed ausente — esta migration recria a view, não a cria';
  END IF;
  ALTER VIEW public.order_feed SET (security_invoker = true);
  ALTER FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz) SET search_path = '';
END
$trava$;

-- PRE: corpos vivos = os conferidos na prod em 02/12 (psql-ro) ou já os desta.
DO $pre$
DECLARE
  v_view text := (SELECT md5(pg_catalog.pg_get_viewdef('public.order_feed'::regclass, true)));
  v_rpc  text := (SELECT md5(pg_catalog.pg_get_functiondef(
                     'public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz)'::regprocedure)));
BEGIN
  IF v_view IS NULL OR v_view NOT IN ('777cd218e819867f7aadd1af432e5101', '6dfdfa04b9c682f9b0adc4c8bd4e87b8') THEN
    RAISE EXCEPTION 'PRE_FALHOU: order_feed vivo (md5 %) não é o de 20261128212140 nem este — outra sessão mudou a view; confira antes de recriar', v_view;
  END IF;
  IF v_rpc IS NULL OR v_rpc NOT IN ('69e492beef84d7a8493f076a1adda77a', 'd889284b042c2a8e48eacd07f48c2a35') THEN
    RAISE EXCEPTION 'PRE_FALHOU: aplicar_edicao_pedido_omie (8 args) viva (md5 %) não é a conferida na prod nem esta', v_rpc;
  END IF;
END
$pre$;

-- M1 ─ a view ────────────────────────────────────────────────────────────────────────────────────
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
      -- Leva 11 (P2-2, decisão do founder: o IMPORTADO vence). O recibo do app cujo PV já tem o espelho
      -- importado VIVO sai do feed: o mesmo PV contava 2× na lista, na soma (order_feed_total) e no feed do
      -- vendedor. O par é achado pela identidade canônica do sync (conta + PID + hash `omie_<conta>_<pid>`),
      -- não por `gemeo_importado_id` — coluna fechada a `authenticated` (42501 sob security_invoker).
      -- Sob a RLS do chamador: quem não enxerga o importado continua vendo o recibo (nunca some o PV).
      AND NOT (
        so.hash_payload IS NULL AND so.omie_pedido_id IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM public.sales_orders g
           WHERE g.account = so.account
             AND g.hash_payload = 'omie_' || so.account || '_' || so.omie_pedido_id
             AND g.deleted_at IS NULL
        )
      )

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
  'Read model da listagem de pedidos (/sales): UNION de sales_orders + orders (afiação) com nome do cliente. Enxuto — detalhe busca por (origin,id). busca = nome do cliente + sales_orders.busca_base (gerada) para .ilike no servidor. origem_omie = procedência Omie (hash_payload omie_*), não o status. Recibo do app com espelho importado vivo do mesmo PV fica de fora (o importado vence). item_quantity = soma das quantidades, NULL se algum item não tem quantidade legível. Sem CTE de propósito. security_invoker.';


-- M2 ─ origem Omie imutável para authenticated/anon ──────────────────────────────────────────────
CREATE OR REPLACE FUNCTION private.sales_orders_origem_omie_imutavel()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO ''
AS $fn$
BEGIN
  -- current_user, não auth.role(): SQL Editor, pg_cron e migrations rodam sem JWT; dentro de função DEFINER o
  -- current_user é o dono (postgres). Só o papel do PostgREST do usuário é barrado.
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND (OLD.hash_payload LIKE 'omie\_%' OR NEW.hash_payload LIKE 'omie\_%') THEN
    RAISE EXCEPTION 'ORIGEM_OMIE_IMUTAVEL: pedido importado do Omie (%) — o app só espelha; altere no Omie', OLD.id
      USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'INSERT' AND NEW.hash_payload LIKE 'omie\_%' THEN
    RAISE EXCEPTION 'ORIGEM_OMIE_IMUTAVEL: só o sync cria pedido com hash do Omie (%)', NEW.hash_payload
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$fn$;

COMMENT ON FUNCTION private.sales_orders_origem_omie_imutavel() IS
  '/sales leva 11 (P2-6): authenticated/anon não alteram pedido importado do Omie (hash_payload omie_*) nem inserem um. SECURITY INVOKER de propósito — current_user é quem executa. Escritores legítimos: service_role (sync/reprocess) e postgres (funções DEFINER).';

-- Trigger não exige EXECUTE de quem faz o DML (PG17); ninguém chama esta função diretamente.
REVOKE ALL ON FUNCTION private.sales_orders_origem_omie_imutavel() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_sales_orders_origem_omie_imutavel ON public.sales_orders;
CREATE TRIGGER trg_sales_orders_origem_omie_imutavel
  BEFORE INSERT OR UPDATE ON public.sales_orders
  FOR EACH ROW EXECUTE FUNCTION private.sales_orders_origem_omie_imutavel();

-- M3 ─ aplicar_edicao_pedido_omie (8 args): total por linha ────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.aplicar_edicao_pedido_omie(p_sales_order_id uuid, p_items jsonb, p_itens jsonb, p_total numeric, p_notes text, p_omie_payload jsonb, p_omie_response jsonb, p_lido_em timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  -- O Omie aceita `codigo_item_integracao` de 1 a 999 (ver getOmieItemIntegrationCode no edge).
  -- Lote maior que isso não veio da edição — truncar em silêncio seria pior que recusar.
  c_max_itens constant integer := 999;
  v_customer     uuid;
  v_hash_pai     text;
  v_lido_atual   timestamptz;
  v_created_at   timestamptz;
  v_pid_por_sku  jsonb;
  v_n_antes      integer;
  v_n_itens      integer;
  v_n_items      integer;
  v_soma_itens   numeric;
  v_soma_crua    numeric;
  v_del          integer := 0;
  v_ins          integer := 0;
  v_divergiu     boolean;
BEGIN
  -- ── 1) Entrada fail-closed. Tudo LANÇA: o Omie já está mutado quando isto roda. ──
  IF p_sales_order_id IS NULL THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: p_sales_order_id ausente'
      USING ERRCODE = '22023';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: p_items deve ser array jsonb (veio %) — ausente nao e lista vazia',
      jsonb_typeof(p_items) USING ERRCODE = '22023';
  END IF;

  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: p_itens deve ser array jsonb (veio %) — ausente nao e lista vazia',
      jsonb_typeof(p_itens) USING ERRCODE = '22023';
  END IF;

  v_n_items := jsonb_array_length(p_items);
  v_n_itens := jsonb_array_length(p_itens);

  IF v_n_items = 0 OR v_n_itens = 0 THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: edicao sem itens (items=%, itens=%) — esvaziar o pedido local nao e desfecho de edicao',
      v_n_items, v_n_itens USING ERRCODE = '22023';
  END IF;

  IF v_n_itens > c_max_itens THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: % itens excede o teto de %',
      v_n_itens, c_max_itens USING ERRCODE = '54000';
  END IF;

  IF p_lido_em IS NULL THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: p_lido_em ausente — sem o instante da leitura final do Omie nao ha como impedir que um pull atrasado reverta esta edicao'
      USING ERRCODE = '22023';
  END IF;

  IF p_lido_em > now() + interval '1 minute' THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: p_lido_em no futuro (% > %) — relogio do chamador envenenaria o compare-and-set',
      p_lido_em, now() USING ERRCODE = '22023';
  END IF;

  IF p_total IS NULL THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: p_total ausente — ausente nao e zero'
      USING ERRCODE = '22023';
  END IF;

  -- Regua de finitude nao-negativa (mesma de criar_pedidos_com_itens/reconciliar_pedidos_omie).
  -- Pega NaN tambem: em numeric NaN ordena ACIMA de Infinity, entao `NaN < Infinity` e falso.
  IF NOT (p_total >= 0 AND p_total < 'Infinity'::numeric) THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: p_total invalido (%) — negativo/NaN/infinito nao e total',
      p_total USING ERRCODE = '22023';
  END IF;

  -- Contrato POR ELEMENTO (achado do Codex: dois arrays iguais podem carregar o mesmo dado
  -- invalido). `quantity` e NOT NULL na tabela, `omie_codigo_produto` e a identidade do item no
  -- espelho, e o preco precisa existir e ser finito nao-negativo — sem preco nao ha total.
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_itens) AS it
     WHERE (it->>'omie_codigo_produto') IS NULL
        OR (it->>'quantity') IS NULL
        OR (it->>'unit_price') IS NULL
        OR NOT ((it->>'quantity')::numeric  >= 0 AND (it->>'quantity')::numeric  < 'Infinity'::numeric)
        OR NOT ((it->>'unit_price')::numeric >= 0 AND (it->>'unit_price')::numeric < 'Infinity'::numeric)
  ) THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: item sem omie_codigo_produto/quantity/unit_price ou com valor negativo/NaN/infinito'
      USING ERRCODE = '22023';
  END IF;

  -- Desconto: este caminho NAO envia `desconto` ao Omie (ver inclPayload no edge), entao o ERP
  -- grava 0. Aceitar desconto aqui exigiria escolher a formula do total — e a semantica de
  -- `desconto` esta contraditoria entre escritores (o sync aplica qtd*preco*(1-d/100), o cockpit
  -- qtd*preco-d). Recusar e fail-closed: se a edicao ganhar desconto um dia, isto LANCA e forca a
  -- decisao de produto em vez de fabricar um numero.
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_itens) AS it
     WHERE (it->>'discount') IS NOT NULL AND (it->>'discount')::numeric <> 0
  ) THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: item com desconto <> 0 — a edicao nao envia desconto ao Omie; a formula do total precisa de decisao de produto'
      USING ERRCODE = '22023';
  END IF;

  -- Com desconto 0 por contrato, o total tem UMA formula so: a soma das LINHAS arredondadas a centavos,
  -- round(qtd*preco, 2) por item (/sales leva 11, P2-4: a regua do Omie, do cupom e do canon da edge).
  -- `p_total` finito nao prova que ele corresponde aos itens (achado do Codex) — esta comparacao prova.
  -- Transicao entre edges: a v1.61 manda a soma CRUA (sem arredondar), a v1.62 a soma por linha. Aceita
  -- p_total que bata com UMA das duas (meio centavo de folga para o ponto flutuante do JSON) e grava SEMPRE
  -- o total canonico por linha — o numero gravado nao depende de qual edge chamou.
  SELECT sum(round((it->>'quantity')::numeric * (it->>'unit_price')::numeric, 2)),
         sum((it->>'quantity')::numeric * (it->>'unit_price')::numeric)
    INTO v_soma_itens, v_soma_crua
    FROM jsonb_array_elements(p_itens) AS it;

  IF abs(p_total - v_soma_itens) > 0.005 AND abs(p_total - v_soma_crua) > 0.005 THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: p_total (%) nao bate com a soma das linhas (%) nem com a soma crua (%) — cabecalho e linhas contariam historias diferentes',
      p_total, v_soma_itens, v_soma_crua USING ERRCODE = '22023';
  END IF;

  -- ── 2) Trava o pai. FOR UPDATE serializa contra outra edicao/reconciliacao do MESMO pedido. ──
  SELECT customer_user_id, hash_payload, omie_reconciliado_em
    INTO v_customer, v_hash_pai, v_lido_atual
    FROM public.sales_orders
   WHERE id = p_sales_order_id
     FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: pedido % nao existe — o Omie ja foi mutado e nao ha onde gravar a revisao nova',
      p_sales_order_id USING ERRCODE = 'P0002';
  END IF;

  -- Compare-and-set de revisao. Sem isto, um pull que leu o Omie ANTES desta edicao e escreve
  -- DEPOIS reverte tudo — e reverte de forma COERENTE, entao a trigger aceita (achado do Codex).
  -- Escrever o marcador aqui faz a `reconciliar_pedidos_omie` recusar essa leitura velha como
  -- `stale`. O caso inverso (marcador ja mais novo que a nossa leitura) LANCA: e conflito real,
  -- e neste caminho pular em silencio e o pior desfecho possivel.
  IF v_lido_atual IS NOT NULL AND p_lido_em < v_lido_atual THEN
    RAISE EXCEPTION 'aplicar_edicao_pedido_omie: pedido % ja tem revisao mais nova gravada (lido_em % < %) — recarregue antes de re-salvar',
      p_sales_order_id, p_lido_em, v_lido_atual USING ERRCODE = '55000';
  END IF;

  -- ── 3) Linhas: substituicao INTEGRAL, e SO quando o pedido ja tinha linhas. ──
  -- Pedido sem linhas e push do app (desenho legitimo, isento da invariante): criar linhas aqui
  -- mudaria QUAIS pedidos sao canonicos — decisao de produto, nao conserto de escritor.
  SELECT count(*), min(created_at)
    INTO v_n_antes, v_created_at
    FROM public.order_items WHERE sales_order_id = p_sales_order_id;

  IF v_n_antes > 0 THEN
    -- `product_id` NAO viaja no items-jsonb do caminho de PULL (construirItemsJson nao grava a
    -- chave), entao a edicao de um pedido canonico manda `product_id` so nos itens que o usuario
    -- ACRESCENTOU pelo catalogo. Substituir as linhas sem mais nada ZERARIA o product_id dos
    -- itens preexistentes — e ele e FK para omie_products e a chave de custo da margem.
    -- Regra: payload vence; onde ele nao sabe, herda o da linha substituida do MESMO SKU, e so
    -- quando aquele SKU tem UM product_id so nas linhas atuais. Ambiguo => NULL (nao adivinha).
    SELECT coalesce(jsonb_object_agg(cod::text, pid), '{}'::jsonb)
      INTO v_pid_por_sku
      FROM (
        SELECT omie_codigo_produto AS cod, min(product_id::text) AS pid
          FROM public.order_items
         WHERE sales_order_id = p_sales_order_id
           AND omie_codigo_produto IS NOT NULL
           AND product_id IS NOT NULL
         GROUP BY omie_codigo_produto
        HAVING count(DISTINCT product_id) = 1
      ) m;

    DELETE FROM public.order_items WHERE sales_order_id = p_sales_order_id;
    GET DIAGNOSTICS v_del = ROW_COUNT;

    INSERT INTO public.order_items (
      sales_order_id, customer_user_id, product_id, omie_codigo_produto,
      quantity, unit_price, discount, desconto_valor, hash_payload, omie_codigo_item, created_at
    )
    SELECT p_sales_order_id,
           v_customer,                              -- do PAI travado, nunca do payload
           coalesce((it->>'product_id')::uuid,
                    (v_pid_por_sku->>(it->>'omie_codigo_produto'))::uuid),
           (it->>'omie_codigo_produto')::bigint,
           (it->>'quantity')::numeric,
           (it->>'unit_price')::numeric,
           -- SEM coalesce: desconto ausente vira NULL, nao 0. O espelho jsonb tem de dizer a
           -- MESMA coisa (a postcondicao cobra), e NULL=NULL nao e divergencia.
           (it->>'discount')::numeric,
           -- O desconto canonico ATRAVESSA a edicao. Esta funcao APAGA e reinsere as linhas do
           -- pedido; sem esta coluna aqui, editar um pedido zeraria para NULL um desconto ja
           -- apurado — perda silenciosa de dado money-path, sem erro e sem divergencia. Segue
           -- sem coalesce: quem edita sem informar desconto deixa a linha NAO APURADA, e o
           -- backfill a re-apura; fabricar 0 aqui afirmaria um fato que ninguem mediu.
           (it->>'desconto_valor')::numeric,
           -- Formato do repo: <hash do pai>_<codigo_produto> (ver o sync). Derivado do PAI de
           -- proposito: o chamador nao consegue forjar um hash de item de outro pedido.
           CASE WHEN v_hash_pai IS NULL THEN NULL
                ELSE v_hash_pai || '_' || (it->>'omie_codigo_produto') END,
           (it->>'omie_codigo_item')::bigint,
           -- Recencia: carrega a data de CARGA que as linhas substituidas ja tinham.
           coalesce(v_created_at, now())
      FROM jsonb_array_elements(p_itens) AS it;
    GET DIAGNOSTICS v_ins = ROW_COUNT;

    IF v_ins <> v_n_itens THEN
      RAISE EXCEPTION 'aplicar_edicao_pedido_omie: inseri % linhas para % itens do payload',
        v_ins, v_n_itens USING ERRCODE = '23514';
    END IF;
  END IF;

  -- ── 4) Cabecalho, na MESMA transacao das linhas. ──
  UPDATE public.sales_orders
     SET items                = p_items,
         subtotal             = v_soma_itens,
         total                = v_soma_itens,
         notes                = p_notes,
         omie_payload         = p_omie_payload,
         omie_response        = p_omie_response,
         omie_reconciliado_em = p_lido_em,
         updated_at           = now()
   WHERE id = p_sales_order_id;

  -- ── 5) Postcondicao: os dois espelhos, lidos do BANCO, com o predicado da trigger. ──
  IF v_n_antes > 0 THEN
    WITH lado_rel AS (
      SELECT omie_codigo_produto AS prod, quantity AS qtd, unit_price AS preco, discount AS desc_item
        FROM public.order_items WHERE sales_order_id = p_sales_order_id
    ),
    lado_json AS (
      SELECT (el->>'omie_codigo_produto')::bigint AS prod,
             (el->>'quantidade')::numeric         AS qtd,
             (el->>'valor_unitario')::numeric     AS preco,
             (el->>'desconto')::numeric           AS desc_item
        FROM public.sales_orders so CROSS JOIN LATERAL jsonb_array_elements(so.items) el
       WHERE so.id = p_sales_order_id AND jsonb_typeof(so.items) = 'array'
    )
    SELECT EXISTS (
      (TABLE lado_rel EXCEPT ALL TABLE lado_json)
      UNION ALL
      (TABLE lado_json EXCEPT ALL TABLE lado_rel)
    ) INTO v_divergiu;

    IF v_divergiu THEN
      RAISE EXCEPTION
        'aplicar_edicao_pedido_omie: pedido % ficaria incoerente — items(jsonb) e order_items descrevem conjuntos diferentes',
        p_sales_order_id
        USING ERRCODE = '23514',
              CONSTRAINT = 'pedido_venda_coerencia',
              HINT = 'p_items e p_itens tem de descrever os MESMOS (produto, quantidade, preco, desconto); confira a chave desconto/discount';
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'sales_order_id',   p_sales_order_id,
    'tinha_linhas',     v_n_antes > 0,
    'linhas_antes',     v_n_antes,
    'linhas_removidas', v_del,
    'linhas_inseridas', v_ins,
    'itens_payload',    v_n_itens);
END;
$function$;

-- PÓS ────────────────────────────────────────────────────────────────────────────────────────────
DO $pos$
BEGIN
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
    RAISE EXCEPTION 'POS_FALHOU: colunas/tipos de order_feed mudaram';
  END IF;
  IF (SELECT md5(pg_catalog.pg_get_functiondef(
        'public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz)'::regprocedure)))
     IS DISTINCT FROM 'd889284b042c2a8e48eacd07f48c2a35' THEN
    RAISE EXCEPTION 'POS_FALHOU: aplicar_edicao_pedido_omie (8 args) não ficou com o corpo desta migration';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
              WHERE p.oid = 'public.aplicar_edicao_pedido_omie(uuid,jsonb,jsonb,numeric,text,jsonb,jsonb,timestamptz)'::regprocedure
                AND (has_function_privilege('authenticated', p.oid, 'EXECUTE') OR has_function_privilege('anon', p.oid, 'EXECUTE')
                     OR has_function_privilege('service_role', p.oid, 'EXECUTE'))) THEN
    -- service_role também (20261129120000): o write-back passa pelos wrappers DEFINER que conferem a posse da edição.
    RAISE EXCEPTION 'POS_FALHOU: aplicar_edicao_pedido_omie (8 args) ficou executável por authenticated/anon/service_role';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_proc p ON p.oid = t.tgfoid
     WHERE t.tgrelid = 'public.sales_orders'::regclass AND t.tgname = 'trg_sales_orders_origem_omie_imutavel'
       AND t.tgenabled = 'O' AND NOT p.prosecdef
       AND t.tgfoid = 'private.sales_orders_origem_omie_imutavel()'::regprocedure
       -- EXATO: ROW(1) + BEFORE(2) + INSERT(4) + UPDATE(16) = 23 — sem DELETE, sem `UPDATE OF <col>`, sem WHEN.
       AND t.tgtype = 23 AND cardinality(t.tgattr::int2[]) = 0 AND t.tgqual IS NULL
  ) THEN
    RAISE EXCEPTION 'POS_FALHOU: trigger de origem Omie ausente, desligado, DEFINER ou diferente de BEFORE INSERT OR UPDATE FOR EACH ROW (sem colunas, sem WHEN)';
  END IF;
  IF has_function_privilege('authenticated', 'private.sales_orders_origem_omie_imutavel()', 'EXECUTE')
     OR has_function_privilege('anon', 'private.sales_orders_origem_omie_imutavel()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_FALHOU: função do trigger executável por authenticated/anon';
  END IF;
END
$pos$;
