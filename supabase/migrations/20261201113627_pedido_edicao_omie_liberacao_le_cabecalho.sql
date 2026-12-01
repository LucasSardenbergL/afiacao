-- ============================================================
-- Edição de pedido com PV no Omie — leva 9 da revisão /sales (revisão final Fable, 2026-12-01, N1)
--
-- N1: liberar a divergência reconciliava itens e total, mas NÃO a condição de pagamento nem a observação. A edição
--     manda as duas no 1º AlterarPedidoVenda, ANTES da fase de itens; se o cabeçalho entrou e os itens falharam de
--     forma ambígua, o PV fica divergente com o prazo e a observação NOVOS no Omie. A liberação (edge v1.59)
--     regravava só o `det` do payload e esta RPC mantinha `notes` do app: o cupom e o /sales/print imprimiam o
--     prazo e a observação de ANTES da edição.
--     Agora a edge (omie-vendas-sync v1.60) lê `codigo_parcela` e `obs_venda` do MESMO ConsultarPedido: a parcela
--     vai no payload (sem ela, nada é liberado — recusa na edge) e a observação relida vira a nota, por esta RPC
--     nova de 11 args (`p_notes_relida`, `p_notes`). Observação não lida → a nota do app fica (leitura sem
--     `observacoes` é inconclusiva, não "PV sem nota").
--     A de 9 args passa a RECUSAR (como a leva 7 fez com `pedido_edicao_omie_resolver`): ela soltaria a edição
--     com a nota velha. Ordem do deploy: esta migration ANTES da edge v1.60 — entre as duas a liberação recusa
--     (fail-closed; 0 tentativas em prod).
--
-- Pré-voo PROD (psql-ro, 2026-12-01): a de 9 args existe, corpo = o da 20261129120000 (só comentários diferem),
-- ACL {postgres, service_role}; nenhuma outra função a chama; pedido_edicao_omie_tentativa = 0 linhas.
-- Prova: db/test-pedido-edicao-cabecalho.sh (PG17, com --falsificar).
-- ============================================================
BEGIN;

-- ── TRAVA: serializa contra outra sessão recriando as mesmas funções no meio. ──
LOCK TABLE public.pedido_edicao_omie_tentativa IN SHARE ROW EXCLUSIVE MODE;

-- ── PRE: o que esta migration supõe da PROD. ──
DO $pre$
BEGIN
  IF to_regprocedure('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)') IS NULL
     OR to_regprocedure('public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)') IS NULL
     OR to_regprocedure('public.pedido_edicao_omie_situacao(timestamptz, timestamptz, text)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: a migration 20261129120000 (recibo da releitura) não está aplicada — aplique-a antes';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
              WHERE p.pronamespace = 'public'::regnamespace
                AND p.proname <> 'pedido_edicao_omie_resolver_com_recibo'
                AND p.prosrc ILIKE '%pedido_edicao_omie_resolver_com_recibo%') THEN
    RAISE EXCEPTION 'PRE FALHOU: outra função chama a pedido_edicao_omie_resolver_com_recibo — desativar a de 9 args a quebraria';
  END IF;
END
$pre$;

-- ── 1) A de 9 args (edge v1.59) soltaria a edição com a nota e o prazo velhos: recusa. ──
-- (Antes da de 11 de propósito: o `universo-pedidos-sql-gate` lê o ÚLTIMO CREATE do nome, e é a de 11 que lê sales_orders.)
CREATE OR REPLACE FUNCTION public.pedido_edicao_omie_resolver_com_recibo(
  p_sales_order_id uuid,
  p_token          uuid,
  p_ator           uuid,
  p_items          jsonb,
  p_itens          jsonb,
  p_total          numeric,
  p_omie_payload   jsonb,
  p_omie_response  jsonb,
  p_lido_em        timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
BEGIN
  RAISE EXCEPTION 'a liberação agora relê também a condição de pagamento e a observação do pedido no Omie. Esta versão do sistema ainda não foi atualizada — nada foi liberado; tente de novo depois da atualização.'
    USING ERRCODE = '0A000';
END;
$$;

-- ── 2) A liberação de 11 args: o recibo relido + a nota relida, na transação que encerra a divergência. ──
CREATE OR REPLACE FUNCTION public.pedido_edicao_omie_resolver_com_recibo(
  p_sales_order_id uuid,
  p_token          uuid,
  p_ator           uuid,
  p_items          jsonb,
  p_itens          jsonb,
  p_total          numeric,
  p_omie_payload   jsonb,
  p_omie_response  jsonb,
  p_lido_em        timestamptz,
  p_notes_relida   boolean,
  p_notes          text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_conta     text;
  v_pv        bigint;
  v_notes     text;
  v_excluido  timestamptz;
  r           public.pedido_edicao_omie_tentativa%ROWTYPE;
  v_res       jsonb;
BEGIN
  IF p_ator IS NULL OR NOT public.has_role(p_ator, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'pedido_edicao_omie_resolver_com_recibo: só um master libera a divergência' USING ERRCODE = '42501';
  END IF;
  IF p_sales_order_id IS NULL OR p_token IS NULL THEN
    RAISE EXCEPTION 'pedido_edicao_omie_resolver_com_recibo: pedido e token são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- Ausente ≠ falso: sem dizer se a observação foi lida, a RPC não decide entre a nota do app e a relida.
  IF p_notes_relida IS NULL THEN
    RAISE EXCEPTION 'pedido_edicao_omie_resolver_com_recibo: p_notes_relida é obrigatório' USING ERRCODE = '22023';
  END IF;

  SELECT account, omie_pedido_id, notes, deleted_at
    INTO v_conta, v_pv, v_notes, v_excluido
    FROM public.sales_orders
   WHERE id = p_sales_order_id
     FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'pedido_edicao_omie_resolver_com_recibo: pedido % não existe', p_sales_order_id USING ERRCODE = 'P0002';
  END IF;
  IF v_excluido IS NOT NULL THEN
    RAISE EXCEPTION 'pedido_edicao_omie_resolver_com_recibo: pedido % foi excluído', p_sales_order_id USING ERRCODE = '55000';
  END IF;

  -- A divergência VISTA pela tela (token), deste pedido e do MESMO (conta, PV) — a releitura da edge foi deste PV.
  SELECT * INTO r
    FROM public.pedido_edicao_omie_tentativa t
   WHERE t.token = p_token
     AND t.sales_order_id = p_sales_order_id
     AND t.account = v_conta
     AND t.omie_pedido_id = v_pv
     FOR UPDATE;
  IF NOT FOUND
     OR public.pedido_edicao_omie_situacao(r.reivindicada_em, r.despachada_em, r.desfecho) <> 'divergente' THEN
    RETURN jsonb_build_object('resultado', 'nada_a_resolver');
  END IF;

  -- O recibo relido, pela gravação do write-back (régua de itens, total = Σ qtd×preço, desconto 0, compare-and-set
  -- do lido_em, coerência items × order_items). A nota: a relida do PV quando lida (NULL = só o padrão da conta);
  -- senão a do app. Lança → nada muda.
  v_res := public.aplicar_edicao_pedido_omie(
    p_sales_order_id, p_items, p_itens, p_total,
    CASE WHEN p_notes_relida THEN p_notes ELSE v_notes END,
    p_omie_payload, p_omie_response, p_lido_em);

  UPDATE public.pedido_edicao_omie_tentativa
     SET desfecho = 'resolvida', desfecho_em = now(), resolvida_por = p_ator
   WHERE token = p_token;

  RETURN v_res || jsonb_build_object('resultado', 'resolvida');
END;
$$;

-- ── Privilégios (o default do Supabase concede EXECUTE a anon/authenticated/sandbox em função nova). ──
REVOKE ALL ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text) TO service_role;

DO $acl$
DECLARE
  f text := 'public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)';
  r record;
BEGIN
  FOR r IN SELECT DISTINCT a.grantee::regrole::text AS papel
             FROM pg_catalog.pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
            WHERE p.oid = f::regprocedure
              AND a.grantee <> 0 AND a.grantee <> p.proowner
              AND a.grantee::regrole::text <> 'service_role' LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, r.papel);
  END LOOP;
END
$acl$;

COMMENT ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text) IS
  'Libera a divergência VISTA (token) gravando o recibo relido do PV e, se lida, a observação relida como nota, na mesma transação: resolvida | nada_a_resolver. Só master (p_ator); só service_role executa. Migration 20261201113627.';
COMMENT ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz) IS
  'DESATIVADA (migration 20261201113627): soltava a edição com a nota e o prazo de antes da edição. A edge v1.60 usa a de 11 args.';

-- ── PÓS ──
DO $post$
DECLARE
  v_ok   text;
  v_11   regprocedure := to_regprocedure('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)');
  v_8    regprocedure := to_regprocedure('public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)');
BEGIN
  IF v_11 IS NULL THEN
    RAISE EXCEPTION 'B1 FALHOU: a RPC de 11 args não existe — a edge v1.60 não libera';
  END IF;
  -- SECURITY DEFINER do MESMO dono da de 8 args: só o dono a executa (a leva 7 tirou o EXECUTE de todo papel).
  IF NOT (SELECT prosecdef FROM pg_catalog.pg_proc WHERE oid = v_11)
     OR (SELECT proowner FROM pg_catalog.pg_proc WHERE oid = v_11) IS DISTINCT FROM (SELECT proowner FROM pg_catalog.pg_proc WHERE oid = v_8)
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc WHERE oid = v_11 AND proconfig @> ARRAY['search_path=""']) THEN
    RAISE EXCEPTION 'B2 FALHOU: a de 11 args não é SECURITY DEFINER do dono da de 8 args com search_path vazio — toda liberação falharia em 42501';
  END IF;
  IF NOT has_function_privilege('service_role', v_11, 'EXECUTE') THEN
    RAISE EXCEPTION 'B3 FALHOU: a edge (service_role) ficou sem EXECUTE na de 11 args';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid = v_11
                AND a.grantee <> p.proowner
                AND (a.grantee = 0 OR a.grantee::regrole::text <> 'service_role')) THEN
    RAISE EXCEPTION 'B4 FALHOU: a de 11 args é executável fora de service_role — cliente forjaria recibo e nota';
  END IF;
  -- A de 9 args RECUSA (executada, SQLSTATE exata).
  BEGIN
    PERFORM public.pedido_edicao_omie_resolver_com_recibo(gen_random_uuid(), gen_random_uuid(), gen_random_uuid(),
      '[]'::jsonb, '[]'::jsonb, 0::numeric, '{}'::jsonb, '{}'::jsonb, now());
    RAISE EXCEPTION 'B5 FALHOU: a de 9 args ainda libera com a nota e o prazo velhos';
  EXCEPTION WHEN feature_not_supported THEN
    v_ok := 'ok';
  END;
  RAISE NOTICE 'leva 9: liberação de 11 args (nota relida) + a de 9 args recusa';
END
$post$;

COMMIT;
