-- A trava da falha recomprada passa a valer também para o pedido com DISPARO SEM DESFECHO (disparo_claim_em preenchido).
--
-- Nenhuma falha limpa disparo_claim_em (20260906190615): toda falha depois do claim fica com ele. A 20261224190000 isentava esse
-- pedido porque reenviar também recupera o PO que o Omie criou e cuja resposta se perdeu. Mas, se a tentativa NÃO criou o PO,
-- reenviar compra de novo o que já está em pedido mais novo: compra em dobro.
-- A recuperação não se perde: a edge (v1.22) só CONSULTA o Omie por AFI-<id>. Achou o PO, registra; não achou, não cria.
--
-- Ordem: esta migration e depois a edge v1.22. Entre as duas, a edge v1.21 recusa esse pedido sem consultar: não compra e não recupera.
-- O claim, o veto de cancelamento e a assinatura não mudam. Medido em prod (psql-ro, 2026-12-24): nenhum pedido com claim aberto.
-- Prova: db/test-falha-recomprada.sh. Molde TRAVA → PRE anti-deriva → CREATE → PÓS; predecessor = md5 da 20261224230000 na PROD.

DO $trava$
BEGIN
  IF to_regprocedure('public.reposicao_falha_recomprada(bigint[])') IS NOT NULL THEN
    ALTER FUNCTION public.reposicao_falha_recomprada(bigint[]) STABLE;
  END IF;
END
$trava$;

DO $pre$
DECLARE v_vivo text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.reposicao_falha_recomprada(bigint[])'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('d03cad67965aa14ffaef364de2e74aed', '60489c412c1f6c07a508391e99fbab40') THEN
    RAISE EXCEPTION 'PRE: reposicao_falha_recomprada viva nao e a revisada (md5 %)', COALESCE(v_vivo, 'ausente');
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.reposicao_falha_recomprada(p_pedido_ids bigint[])
 RETURNS TABLE(pedido_id bigint, bloqueado boolean, pedidos_novos bigint[], skus text[])
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT f.id, COALESCE(cardinality(r.novos), 0) > 0, COALESCE(r.novos, '{}'::bigint[]), COALESCE(r.skus, '{}'::text[])
  FROM public.pedido_compra_sugerido f
  LEFT JOIN LATERAL (
    SELECT array_agg(DISTINCT n.id ORDER BY n.id) AS novos, array_agg(DISTINCT fi.sku_codigo_omie ORDER BY fi.sku_codigo_omie) AS skus
    FROM public.pedido_compra_item fi
    -- o código do item e, se ele foi substituído, o código novo: é por ele que o motor compra a demanda dos dois
    CROSS JOIN LATERAL (
      SELECT fi.sku_codigo_omie AS sku
      UNION
      SELECT s.sku_codigo_novo
      FROM public.sku_substituicao s
      WHERE s.empresa = f.empresa AND s.sku_codigo_antigo = fi.sku_codigo_omie
        AND s.status = 'aplicada' AND s.acao_parametros = 'consolidar_demanda'
    ) c
    JOIN public.pedido_compra_item ni
      ON ni.sku_codigo_omie = c.sku
      OR ni.sku_codigo_omie IN (
           SELECT par.sku_codigo_omie
           FROM public.sku_embalagem_equivalencia meu
           JOIN public.sku_embalagem_equivalencia par ON par.empresa = meu.empresa AND par.grupo_id = meu.grupo_id AND par.ativo
           WHERE meu.empresa = lower(f.empresa) AND meu.ativo AND meu.sku_codigo_omie = c.sku)
    JOIN public.pedido_compra_sugerido n ON n.id = ni.pedido_id
    WHERE fi.pedido_id = f.id
      AND n.id > f.id
      AND n.empresa = f.empresa
      AND n.status IN ('pendente_aprovacao', 'bloqueado_guardrail', 'aprovado_aguardando_disparo', 'falha_envio',
                       'disparado', 'disparado_simulado', 'concluido_recebido')
      AND (f.split_parent_id IS NULL OR n.split_parent_id IS DISTINCT FROM f.split_parent_id)
      AND COALESCE(ni.qtde_final, ni.qtde_sugerida) > 0
  ) r ON f.status = 'falha_envio'
     AND NULLIF(btrim(f.portal_protocolo), '') IS NULL
     AND NULLIF(btrim(f.omie_pedido_compra_numero), '') IS NULL
     AND NULLIF(btrim(f.omie_pedido_compra_id), '') IS NULL
     AND COALESCE(f.status_envio_portal, 'nao_aplicavel') IN
         ('nao_aplicavel', 'pendente_envio_portal', 'erro_retentavel', 'erro_nao_retentavel', 'falha_envio_portal')
  WHERE f.id = ANY(p_pedido_ids)
$function$;

COMMENT ON FUNCTION public.reposicao_falha_recomprada(bigint[]) IS
  'Pedido em falha_envio sem PO nem protocolo cujos SKUs (ou o código que os substituiu) já estão em pedido mais novo ativo: reenviar compraria em dobro. Com disparo_claim_em preenchido, a edge só consulta o Omie.';

REVOKE ALL ON FUNCTION public.reposicao_falha_recomprada(bigint[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reposicao_falha_recomprada(bigint[]) TO authenticated, service_role;

DO $post$
DECLARE f regprocedure := to_regprocedure('public.reposicao_falha_recomprada(bigint[])');
BEGIN
  IF f IS NULL THEN RAISE EXCEPTION 'POS: reposicao_falha_recomprada ausente'; END IF;
  IF (SELECT position('public.sku_substituicao' IN prosrc) FROM pg_proc WHERE oid = f) = 0 THEN
    RAISE EXCEPTION 'POS: reposicao_falha_recomprada sem a regra do codigo substituido';
  END IF;
  IF (SELECT position('disparo_claim_em' IN prosrc) FROM pg_proc WHERE oid = f) > 0 THEN
    RAISE EXCEPTION 'POS: reposicao_falha_recomprada ainda isenta o disparo sem desfecho';
  END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') THEN RAISE EXCEPTION 'POS: anon executa reposicao_falha_recomprada'; END IF;
  IF NOT has_function_privilege('authenticated', f, 'EXECUTE') OR NOT has_function_privilege('service_role', f, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: authenticated e service_role precisam executar reposicao_falha_recomprada';
  END IF;
  IF (SELECT prosecdef FROM pg_proc WHERE oid = f) THEN RAISE EXCEPTION 'POS: reposicao_falha_recomprada nao pode ser SECURITY DEFINER'; END IF;
END
$post$;
