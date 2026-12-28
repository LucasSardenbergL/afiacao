-- ============================================================
-- Agente de pedido por WhatsApp: a medição da Sombra (o que o agente leu × o que virou pedido no Omie)
-- Fatia F1.9 do plano docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md (spec §8).
--
-- Só LEITURA: uma view e uma função STABLE, SECURITY INVOKER. Nada escreve, nada liga o agente. Quem lê é o psql-ro
-- (claude_ro) e o service_role; o app não. O relatório é db/consultas/agente-pedido-sombra.sql.
--
-- Medido em produção (psql-ro, 2026-12-27) e que decide o desenho:
--   · pedido enviado pelo app existe em DUAS linhas de sales_orders; a do envio não tem order_items nem order_date_kpi,
--     e segue 'enviado' quando a gêmea da sincronização é cancelada → deduplica ANTES de olhar o status;
--   · 82 de 2.332 pares (pedido, produto) em 90 dias têm o produto em mais de um item → o casamento é um a um, por
--     item, nunca por join de product_id.
--
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-agente-pedido-sombra.sh.
-- ============================================================

DO $pre$
BEGIN
  IF to_regclass('public.agente_pedido_linha') IS NULL OR to_regclass('public.customer_canonical_alias') IS NULL
     OR to_regrole('claude_ro') IS NULL THEN
    RAISE EXCEPTION 'PRE_AGENTE_SOMBRA_FALHOU: falta a F1.1, customer_canonical_alias ou o papel claude_ro';
  END IF;
END
$pre$;

-- ── 1) Os pedidos comparáveis, um por pedido do Omie ───────────────────────────────────────────────
CREATE OR REPLACE VIEW public.agente_pedido_sombra_pedido WITH (security_invoker = on) AS
SELECT u.id AS pedido_id, u.account, COALESCE(a.canonical_user_id, u.customer_user_id) AS cliente_canonico, u.dia,
       EXISTS (SELECT 1 FROM public.order_items oi WHERE oi.sales_order_id = u.id) AS tem_itens
  FROM (SELECT DISTINCT ON (so.account, COALESCE(so.omie_pedido_id::text, so.id::text))
               so.id, so.account, so.customer_user_id, so.status,
               COALESCE(so.order_date_kpi, (so.created_at AT TIME ZONE 'America/Sao_Paulo')::date) AS dia
          FROM public.sales_orders so
         WHERE so.deleted_at IS NULL AND so.account IN ('oben', 'colacor')
         -- fica a gêmea da sincronização (hash_payload omie_<conta>_<pedido>): é a que tem itens, data e o status real
         ORDER BY so.account, COALESCE(so.omie_pedido_id::text, so.id::text),
                  (COALESCE(so.hash_payload, '') LIKE 'omie\_%') DESC, so.created_at, so.id) u
  LEFT JOIN public.customer_canonical_alias a ON a.alias_user_id = u.customer_user_id AND a.status = 'active'
 -- o universo canônico de pedidos (20261001014210_universo_pedidos_preco.sql)
 WHERE u.status NOT IN ('cancelado', 'rascunho', 'pendente', 'orcamento');
COMMENT ON VIEW public.agente_pedido_sombra_pedido IS
  'Pedidos da Oben e da Colacor comparáveis com o agente: um por (account, omie_pedido_id), cliente no cadastro canônico.';

-- ── 2) O pareamento, linha a linha ─────────────────────────────────────────────────────────────────
-- Devolve toda entrada do universo: a pareada, uma tupla por linha da união; as outras, uma tupla com veredito nulo.
CREATE OR REPLACE FUNCTION public.agente_pedido_sombra_linhas(p_de date, p_ate date)
RETURNS TABLE (entrada_id uuid, cliente_canonico uuid, situacao text, origem_da_linha text, linha_id uuid,
               order_item_id uuid, veredito text, pendencia text)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
#variable_conflict use_column
DECLARE
  e record; l record; v_item record;
  v_passo integer;
  v_itens_usados uuid[]; v_linhas_usadas uuid[]; v_linhas uuid[];
  v_saiu boolean;
BEGIN
  IF p_de IS NULL OR p_ate IS NULL OR p_de > p_ate THEN
    RAISE EXCEPTION 'agente_pedido_sombra_linhas: periodo invalido' USING ERRCODE = '22023';
  END IF;

  FOR e IN
    WITH universo AS (
      -- SEM o corte do período: a vizinha de véspera de p_de também torna a entrada ambígua
      SELECT en.id, en.versao, en.resultado, COALESCE(a.canonical_user_id, en.cliente_user_id) AS cli,
             (en.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia
        FROM public.agente_pedido_entrada en
        LEFT JOIN public.customer_canonical_alias a ON a.alias_user_id = en.cliente_user_id AND a.status = 'active'
       WHERE en.estado = 'fechada'
         AND en.resultado IS DISTINCT FROM 'nao_pedido'        -- tem medida própria: pedido perdido
         AND en.resultado IS DISTINCT FROM 'antiga'            -- histórico ou reentrega
         AND en.motivo IS DISTINCT FROM 'agente_desligado'     -- o agente não estava ligado
    ), pedido AS MATERIALIZED (  -- uma vez só: a view ordena a sales_orders inteira
      SELECT p.* FROM public.agente_pedido_sombra_pedido p WHERE p.dia BETWEEN p_de AND p_ate + 2
    )
    SELECT u.id, u.versao, u.resultado, u.cli, u.dia,
           CASE WHEN u.cli IS NULL THEN 'sem_cliente'
                WHEN j.pedidos = 0 THEN 'sem_pedido_na_janela'
                WHEN EXISTS (SELECT 1 FROM universo o WHERE o.cli = u.cli AND o.id <> u.id AND abs(o.dia - u.dia) <= 2)
                  THEN 'ambiguo'
                WHEN j.max_por_conta > 1 THEN 'varios_pedidos'
                -- a gêmea ainda não sincronizou: sem itens não há o que comparar, e não é erro do agente
                WHEN j.sem_itens THEN 'pedido_sem_itens'
                ELSE 'pareado' END AS sit,
           j.ids
      FROM universo u
     CROSS JOIN LATERAL (
       SELECT count(x.id) AS pedidos, max(x.n) AS max_por_conta, bool_or(x.sem) AS sem_itens,
              array_agg(x.id) AS ids
         FROM (SELECT count(*) OVER (PARTITION BY p.account) AS n, NOT p.tem_itens AS sem, p.pedido_id AS id
                 FROM pedido p
                WHERE p.cliente_canonico = u.cli AND p.dia BETWEEN u.dia AND u.dia + 2) x) j
     WHERE u.dia BETWEEN p_de AND p_ate
     ORDER BY u.dia, u.id
  LOOP
    entrada_id := e.id; cliente_canonico := e.cli; situacao := e.sit;
    origem_da_linha := NULL; linha_id := NULL; order_item_id := NULL; veredito := NULL; pendencia := NULL;
    IF e.sit <> 'pareado' THEN
      RETURN NEXT; CONTINUE;
    END IF;
    v_itens_usados := '{}'; v_linhas_usadas := '{}'; v_saiu := false;
    -- as linhas da última versão; 'não consegui ler' não tem linha que valha: tudo é faltou
    v_linhas := ARRAY(SELECT li.id FROM public.agente_pedido_linha li
                       WHERE li.entrada_id = e.id AND li.versao = e.versao AND e.resultado IS DISTINCT FROM 'nao_lida');

    -- Cada linha do agente e cada item do pedido casam UMA vez. Os passos vão do melhor casamento para o pior, sobre
    -- TODAS as linhas antes do passo seguinte: 1 produto e quantidade; 2 produto; 3 mesmo código na outra conta;
    -- 4 pendente com o item entre os candidatos (a de menos candidatos escolhe primeiro; em disputa cruzada pode sobrar
    -- um par sem casar, o que só REBAIXA o acerto: conta uma linha a mais, nunca um certo).
    FOR v_passo IN 1..4 LOOP
      FOR l IN SELECT li.* FROM public.agente_pedido_linha li
                WHERE li.id = ANY (v_linhas) AND li.tipo = 'produto'
                  -- 'sem_candidato' não casa com nada, mesmo que traga candidatos
                  AND CASE WHEN v_passo < 4 THEN li.product_id IS NOT NULL ELSE li.pendencia IN ('empresa', 'produto') END
                ORDER BY cardinality(li.candidatos), li.ordem LOOP
        CONTINUE WHEN l.id = ANY (v_linhas_usadas);
        SELECT oi.id, oi.quantity INTO v_item
          FROM public.order_items oi
          JOIN public.omie_products pp ON pp.id = oi.product_id
          LEFT JOIN public.omie_products pa ON pa.id = l.product_id
         WHERE oi.sales_order_id = ANY (e.ids) AND oi.id <> ALL (v_itens_usados)
           AND CASE v_passo
                 WHEN 1 THEN oi.product_id = l.product_id AND oi.quantity = l.quantidade
                 WHEN 2 THEN oi.product_id = l.product_id
                 WHEN 3 THEN pp.codigo = pa.codigo AND pp.account <> pa.account
                 ELSE oi.product_id = ANY (l.candidatos) END
         ORDER BY CASE WHEN v_passo = 4 THEN  -- o item que menos pendentes disputam: não tira de outra a única chance
                    (SELECT count(*) FROM public.agente_pedido_linha o
                      WHERE o.id = ANY (v_linhas) AND o.id <> ALL (v_linhas_usadas) AND oi.product_id = ANY (o.candidatos)) END,
                  (oi.quantity = l.quantidade) DESC NULLS LAST, oi.id
         LIMIT 1;
        CONTINUE WHEN NOT FOUND;
        v_linhas_usadas := v_linhas_usadas || l.id;
        v_itens_usados := v_itens_usados || v_item.id;
        origem_da_linha := 'ambos'; linha_id := l.id; order_item_id := v_item.id; pendencia := l.pendencia;
        veredito := CASE v_passo WHEN 1 THEN 'certo' WHEN 2 THEN 'quantidade_diferente'
                                 WHEN 3 THEN 'empresa_errada' ELSE 'pendente' END;
        v_saiu := true;
        RETURN NEXT;
      END LOOP;
    END LOOP;

    -- o que o agente trouxe e não estava no pedido; serviço não se mede (a ordem de serviço da SC não é sincronizada)
    FOR l IN SELECT li.* FROM public.agente_pedido_linha li
              WHERE li.id = ANY (v_linhas) AND li.id <> ALL (v_linhas_usadas)
              ORDER BY li.ordem LOOP
      origem_da_linha := 'agente'; linha_id := l.id; order_item_id := NULL; pendencia := l.pendencia;
      veredito := CASE l.tipo WHEN 'servico' THEN 'servico_nao_medido' ELSE 'nao_estava_no_pedido' END;
      v_saiu := true;
      RETURN NEXT;
    END LOOP;

    -- o que estava no pedido e o agente não trouxe
    FOR v_item IN SELECT oi.id FROM public.order_items oi
                   WHERE oi.sales_order_id = ANY (e.ids) AND oi.id <> ALL (v_itens_usados) ORDER BY oi.id LOOP
      origem_da_linha := 'pedido'; linha_id := NULL; order_item_id := v_item.id; pendencia := NULL;
      veredito := 'faltou';
      v_saiu := true;
      RETURN NEXT;
    END LOOP;

    -- pareada tem sempre item (pedido_sem_itens saiu antes); se um dia não tiver, a entrada não some calada
    IF NOT v_saiu THEN
      RAISE EXCEPTION 'agente_pedido_sombra_linhas: entrada pareada sem linha' USING ERRCODE = 'P0001';
    END IF;
  END LOOP;
END
$fn$;
COMMENT ON FUNCTION public.agente_pedido_sombra_linhas(date, date) IS
  'Sombra do agente de pedido: cada linha da união (agente × pedido do Omie) com o veredito. Acerto = certo ÷ todas as '
  'linhas menos servico_nao_medido. A janela do pedido vai até D+2: período recente demais mostra pedido pela metade.';

REVOKE ALL ON public.agente_pedido_sombra_pedido FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.agente_pedido_sombra_pedido TO service_role, claude_ro;
REVOKE ALL ON FUNCTION public.agente_pedido_sombra_linhas(date, date) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agente_pedido_sombra_linhas(date, date) TO service_role, claude_ro;

DO $pos$
DECLARE
  f regprocedure := to_regprocedure('public.agente_pedido_sombra_linhas(date, date)');
  v regclass := to_regclass('public.agente_pedido_sombra_pedido');
BEGIN
  IF f IS NULL OR v IS NULL THEN
    RAISE EXCEPTION 'POS_AGENTE_SOMBRA_FALHOU: a view ou a função não existe';
  END IF;
  IF (SELECT prosecdef OR provolatile <> 's' FROM pg_catalog.pg_proc WHERE oid = f) THEN
    RAISE EXCEPTION 'POS_AGENTE_SOMBRA_FALHOU: a função não é STABLE SECURITY INVOKER';
  END IF;
  IF NOT COALESCE((SELECT 'security_invoker=on' = ANY (reloptions) FROM pg_catalog.pg_class WHERE oid = v), false) THEN
    RAISE EXCEPTION 'POS_AGENTE_SOMBRA_FALHOU: a view perdeu o security_invoker';
  END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE')
     OR has_table_privilege('anon', v, 'SELECT') OR has_table_privilege('authenticated', v, 'SELECT') THEN
    RAISE EXCEPTION 'POS_AGENTE_SOMBRA_FALHOU: o app consegue ler a medição';
  END IF;
  IF NOT (has_function_privilege('claude_ro', f, 'EXECUTE') AND has_function_privilege('service_role', f, 'EXECUTE')
          AND has_table_privilege('claude_ro', v, 'SELECT') AND has_table_privilege('service_role', v, 'SELECT')) THEN
    RAISE EXCEPTION 'POS_AGENTE_SOMBRA_FALHOU: claude_ro ou service_role não lê a medição';
  END IF;
  PERFORM 1 FROM public.agente_pedido_sombra_linhas(date '2026-01-01', date '2026-01-02');  -- plpgsql só falha ao executar
  RAISE NOTICE 'POS_AGENTE_SOMBRA_OK';
END
$pos$;
