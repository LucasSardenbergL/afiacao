-- ============================================================
-- Edição de pedido com PV no Omie — leva 7 da revisão /sales (revisão final Fable, 2026-11-29)
--
-- P1-1: liberar a divergência durável NÃO reconciliava o recibo. `pedido_edicao_omie_resolver` só encerrava a
--       tentativa e movia `updated_at`: `items`, `total` e `order_items` ficavam os de ANTES da edição que tocou
--       o Omie, e o cupom e o WhatsApp saíam com o valor velho. Agora a liberação passa pela edge
--       (`resolver_divergencia_edicao`, omie-vendas-sync v1.59), que relê o PV e chama
--       `pedido_edicao_omie_resolver_com_recibo`: o recibo DO PV é gravado (pela função de 8 args, a mesma do
--       write-back da edição) na MESMA transação que encerra a divergência. A RPC antiga passa a RECUSAR
--       ("atualize o app") — ela soltaria a edição com o recibo velho.
-- P2-4: o Omie que RECUSA o 1º AlterarPedidoVenda (fault definitivo, sem tentativa ambígua antes) não mudou nada no
--       ERP, mas a tentativa ficava DIVERGENTE (só master tirava). Novo desfecho `recusada` (despachada, encerrada):
--       `pedido_edicao_omie_recusada_pelo_omie`.
-- Residuais da leva 1 (PR 2):
--   • `sales_order_excluir_sem_envio` sem chamador (edge ≥ v1.55 usa a conferida; nenhuma função a chama) → DROP;
--   • o overload de 8 args de `aplicar_edicao_pedido_omie` gravava a edição SEM posse para qualquer service_role.
--     Ele é o motor do de 9 args e do resolver com recibo, então não some: perde o EXECUTE de todo papel (só o
--     dono), e os dois que o chamam viram SECURITY DEFINER (search_path '' já fixo; nenhum lê auth.uid()).
--
-- Pré-voo PROD (psql-ro, 2026-11-29): dono postgres em todas; único chamador da de 8 args = a de 9; tentativas = 0;
-- a constraint do desfecho chama-se pedido_edicao_omie_tentativa_desfecho_check.
-- Ordem: ESTA migration → edge omie-vendas-sync v1.59 → Publish. Entre a migration e o Publish, "Liberar edição"
-- da tela antiga mostra "atualize o app" (fail-closed; 0 divergências em prod no pré-voo).
-- ============================================================
BEGIN;

-- ── TRAVA: serializa contra outra sessão recriando as mesmas funções no meio. ──
LOCK TABLE public.pedido_edicao_omie_tentativa IN SHARE ROW EXCLUSIVE MODE;

-- ── PRE: o que esta migration supõe da PROD. ──
DO $pre$
BEGIN
  IF to_regprocedure('public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)') IS NULL
     OR to_regprocedure('public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid)') IS NULL
     OR to_regprocedure('public.pedido_edicao_omie_resolver(uuid, uuid)') IS NULL
     OR to_regprocedure('public.pedido_edicao_omie_situacao(timestamptz, timestamptz, text)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: a posse durável (migration 20261127120100) não está aplicada — aplique-a antes';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
              WHERE p.pronamespace = 'public'::regnamespace
                AND p.oid <> 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid)'::regprocedure
                AND p.oid <> 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)'::regprocedure
                AND p.proname <> 'pedido_edicao_omie_resolver_com_recibo'
                AND (p.prosrc ILIKE '%aplicar_edicao_pedido_omie(%' OR p.prosrc ILIKE '%sales_order_excluir_sem_envio%')) THEN
    RAISE EXCEPTION 'PRE FALHOU: outra função chama a aplicar_edicao_pedido_omie ou a sales_order_excluir_sem_envio — tirar o EXECUTE/dropar a quebraria';
  END IF;
END
$pre$;

-- ── 1) Desfecho `recusada`: despachada, o Omie respondeu recusando a 1ª mutação — nada mudou no ERP. ──
ALTER TABLE public.pedido_edicao_omie_tentativa DROP CONSTRAINT IF EXISTS pedido_edicao_omie_tentativa_desfecho_check;
ALTER TABLE public.pedido_edicao_omie_tentativa ADD CONSTRAINT pedido_edicao_omie_tentativa_desfecho_check
  CHECK (desfecho IN ('concluida', 'liberada', 'divergente', 'resolvida', 'expirada', 'abandonada', 'recusada'));
ALTER TABLE public.pedido_edicao_omie_tentativa DROP CONSTRAINT IF EXISTS pedido_edicao_omie_tentativa_recusada_despachada;
ALTER TABLE public.pedido_edicao_omie_tentativa ADD CONSTRAINT pedido_edicao_omie_tentativa_recusada_despachada
  CHECK (desfecho IS DISTINCT FROM 'recusada' OR despachada_em IS NOT NULL);

-- Mesma régua de 20261127120100, com `recusada` entre as encerradas.
CREATE OR REPLACE FUNCTION public.pedido_edicao_omie_situacao(
  p_reivindicada_em timestamptz,
  p_despachada_em   timestamptz,
  p_desfecho        text
)
RETURNS text
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  SELECT CASE
    WHEN p_desfecho IN ('concluida', 'liberada', 'resolvida', 'expirada', 'abandonada', 'recusada') THEN 'encerrada'
    WHEN p_desfecho IS NOT NULL THEN 'divergente'
    WHEN p_despachada_em IS NOT NULL THEN
      CASE WHEN p_despachada_em >= now() - interval '10 minutes' THEN 'em_voo' ELSE 'divergente' END
    WHEN p_reivindicada_em >= now() - interval '10 minutes' THEN 'reservada'
    ELSE 'vencida'
  END;
$$;

-- ── 2) Recusa do Omie na 1ª mutação. Só a despachada sem desfecho (a divergente não volta por aqui). ──
CREATE OR REPLACE FUNCTION public.pedido_edicao_omie_recusada_pelo_omie(p_token uuid, p_motivo text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
BEGIN
  UPDATE public.pedido_edicao_omie_tentativa
     SET desfecho = 'recusada', desfecho_em = now(), motivo = left(coalesce(p_motivo, 'sem motivo'), 2000)
   WHERE token = p_token AND despachada_em IS NOT NULL AND desfecho IS NULL;
  RETURN FOUND;
END;
$$;

-- ── 3) Liberar a divergência GRAVANDO o recibo relido do PV. Chamada pela edge (service_role) com o ator do JWT. ──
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
  -- do lido_em, coerência items × order_items). A nota fica a do app (o cupom imprime a do app). Lança → nada muda.
  v_res := public.aplicar_edicao_pedido_omie(
    p_sales_order_id, p_items, p_itens, p_total, v_notes, p_omie_payload, p_omie_response, p_lido_em);

  UPDATE public.pedido_edicao_omie_tentativa
     SET desfecho = 'resolvida', desfecho_em = now(), resolvida_por = p_ator
   WHERE token = p_token;

  RETURN v_res || jsonb_build_object('resultado', 'resolvida');
END;
$$;

-- ── 4) A RPC antiga da tela soltaria a edição com o recibo VELHO: recusa, mandando atualizar o app. ──
CREATE OR REPLACE FUNCTION public.pedido_edicao_omie_resolver(p_sales_order_id uuid, p_token uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'a liberação agora relê o pedido no Omie e grava o recibo antes de soltar a edição. Atualize o app (recarregue a página) e libere de novo.'
    USING ERRCODE = '0A000';
END;
$$;

-- ── 5) Residuais da leva 1. ──
DROP FUNCTION IF EXISTS public.sales_order_excluir_sem_envio(uuid, boolean);

-- O de 9 args chama o de 8 como DONO (o de 8 perde o EXECUTE de todo papel abaixo).
ALTER FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid) SECURITY DEFINER;

-- ── Privilégios (o default do Supabase concede EXECUTE a anon/authenticated/sandbox em função nova). ──
REVOKE ALL ON FUNCTION public.pedido_edicao_omie_recusada_pelo_omie(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pedido_edicao_omie_recusada_pelo_omie(uuid, text) TO service_role;
REVOKE ALL ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz) TO service_role;
REVOKE ALL ON FUNCTION public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz) FROM PUBLIC, anon, authenticated, service_role;

DO $acl$
DECLARE
  f text;
  permitidos text[];
  r record;
BEGIN
  FOR f, permitidos IN
    SELECT * FROM (VALUES
      ('public.pedido_edicao_omie_recusada_pelo_omie(uuid, text)', ARRAY['service_role']),
      ('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)', ARRAY['service_role']),
      ('public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)', ARRAY[]::text[])
    ) v(f, p)
  LOOP
    FOR r IN SELECT DISTINCT a.grantee::regrole::text AS papel
               FROM pg_catalog.pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid = f::regprocedure
                AND a.grantee <> 0 AND a.grantee <> p.proowner
                AND NOT (a.grantee::regrole::text = ANY (permitidos)) LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, r.papel);
    END LOOP;
  END LOOP;
END
$acl$;

COMMENT ON FUNCTION public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz) IS
  'Libera a divergência VISTA (token) gravando o recibo relido do PV na mesma transação: resolvida | nada_a_resolver. Só master (p_ator); só service_role executa. Migration 20261129120000.';
COMMENT ON FUNCTION public.pedido_edicao_omie_recusada_pelo_omie(uuid, text) IS
  'O Omie recusou a 1ª mutação (fault definitivo): a tentativa despachada sai como recusada, não divergente. Só service_role. Migration 20261129120000.';
COMMENT ON FUNCTION public.pedido_edicao_omie_resolver(uuid, uuid) IS
  'DESATIVADA (migration 20261129120000): soltava a edição com o recibo velho. A liberação é a action resolver_divergencia_edicao da edge.';

-- ── PÓS ──
DO $post$
DECLARE
  v_ok text;
BEGIN
  IF to_regprocedure('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)') IS NULL
     OR to_regprocedure('public.pedido_edicao_omie_recusada_pelo_omie(uuid, text)') IS NULL THEN
    RAISE EXCEPTION 'A1 FALHOU: RPC nova ausente — a edge v1.59 não libera nem registra a recusa do Omie';
  END IF;
  IF to_regprocedure('public.sales_order_excluir_sem_envio(uuid, boolean)') IS NOT NULL THEN
    RAISE EXCEPTION 'A2 FALHOU: sales_order_excluir_sem_envio ainda existe';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid = 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)'::regprocedure
                AND a.grantee <> p.proowner)
     OR has_function_privilege('service_role', 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A3 FALHOU: o overload de 8 args ainda é executável por algum papel — grava a edição sem posse';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_catalog.pg_proc WHERE oid = 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid)'::regprocedure)
     OR NOT (SELECT prosecdef FROM pg_catalog.pg_proc WHERE oid = 'public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)'::regprocedure) THEN
    RAISE EXCEPTION 'A4 FALHOU: quem chama o de 8 args não é SECURITY DEFINER — toda edição falharia em 42501';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.pedido_edicao_omie_recusada_pelo_omie(uuid, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A5 FALHOU: a edge (service_role) ficou sem EXECUTE';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid IN ('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)'::regprocedure,
                              'public.pedido_edicao_omie_recusada_pelo_omie(uuid, text)'::regprocedure)
                AND a.grantee <> p.proowner
                AND (a.grantee = 0 OR a.grantee::regrole::text <> 'service_role')) THEN
    RAISE EXCEPTION 'A6 FALHOU: RPC nova executável fora de service_role — cliente forjaria recibo ou desfecho';
  END IF;
  IF public.pedido_edicao_omie_situacao(now(), now(), 'recusada') IS DISTINCT FROM 'encerrada'
     OR public.pedido_edicao_omie_situacao(now() - interval '20 minutes', now() - interval '11 minutes', NULL) IS DISTINCT FROM 'divergente'
     OR public.pedido_edicao_omie_situacao(now(), now(), 'divergente') IS DISTINCT FROM 'divergente' THEN
    RAISE EXCEPTION 'A7 FALHOU: régua da situação errada';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conrelid = 'public.pedido_edicao_omie_tentativa'::regclass
                    AND conname = 'pedido_edicao_omie_tentativa_desfecho_check'
                    AND pg_get_constraintdef(oid) LIKE '%recusada%' AND convalidated) THEN
    RAISE EXCEPTION 'A8 FALHOU: CHECK do desfecho sem recusada';
  END IF;
  -- A RPC antiga RECUSA (executada, SQLSTATE exata).
  BEGIN
    PERFORM public.pedido_edicao_omie_resolver(gen_random_uuid(), gen_random_uuid());
    RAISE EXCEPTION 'A9 FALHOU: pedido_edicao_omie_resolver ainda libera sem recibo';
  EXCEPTION WHEN feature_not_supported THEN
    v_ok := 'ok';
  END;
  RAISE NOTICE 'leva 7: resolver com recibo + recusada + 8 args fechado + excluir_sem_envio dropada';
END
$post$;

COMMIT;
