-- Trava da compra em dobro por pedido em `falha_envio`: diz se os itens de um pedido que falhou já estão em pedido mais novo.
--
-- O motor normal nunca conta `falha_envio` como a caminho e recompra o SKU já na rodada seguinte; o ciclo de oportunidade faz o
-- mesmo depois de 7 dias. O pedido antigo continuava disparável por clique: reproduzido em PG17, 74 un novas + 98 antigas = 172.
-- Em produção, 6 dos 9 pedidos com erro de disparo tiveram SKU recomprado em até 15 dias (ex.: #772 -> #776, no mesmo dia).
--
-- Decisão do Lucas (2026-12-24): pedido mais novo PENDENTE de aprovação também trava. Cancela-se o antigo e aprova-se o novo.
--
-- Só trava o que seria um envio NOVO. Com protocolo, nº no Omie, disparo sem desfecho (disparo_claim_em) ou portal em voo /
-- aceito / a conciliar, o disparo é conciliação de uma compra que pode existir: não trava, e a tela não oferece cancelar.
-- erro_retentavel e falha_envio_portal entram na trava: não têm compra no fornecedor, e o retry automático os reenviaria.
--
-- "Mais novo" é pelo id. Lote irmão do mesmo pedido dividido não conta. Outra embalagem do mesmo grupo de equivalência conta (o
-- motor troca quartinho por galão); lá `empresa` é minúscula. Pedido mais novo que também falhou conta: senão um clique em cada.
--
-- Só leitura, SECURITY INVOKER: a tela lê sob a RLS de quem está logado. Uma linha por pedido ENCONTRADO, mesmo sem trava: para
-- a edge, linha ausente é "não conferido" e o disparo é recusado.
-- Usada por disparar-pedidos-aprovados e pela tela de pedidos. Prova: db/test-falha-recomprada.sh.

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
    JOIN public.pedido_compra_item ni
      ON ni.sku_codigo_omie = fi.sku_codigo_omie
      OR ni.sku_codigo_omie IN (
           SELECT par.sku_codigo_omie
           FROM public.sku_embalagem_equivalencia meu
           JOIN public.sku_embalagem_equivalencia par ON par.empresa = meu.empresa AND par.grupo_id = meu.grupo_id AND par.ativo
           WHERE meu.empresa = lower(f.empresa) AND meu.ativo AND meu.sku_codigo_omie = fi.sku_codigo_omie)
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
     AND f.disparo_claim_em IS NULL
     AND COALESCE(f.status_envio_portal, 'nao_aplicavel') IN
         ('nao_aplicavel', 'pendente_envio_portal', 'erro_retentavel', 'erro_nao_retentavel', 'falha_envio_portal')
  WHERE f.id = ANY(p_pedido_ids)
$function$;

COMMENT ON FUNCTION public.reposicao_falha_recomprada(bigint[]) IS
  'Pedido em falha_envio sem sinal de envio cujos SKUs já estão em pedido mais novo ativo: reenviar compraria em dobro.';

REVOKE ALL ON FUNCTION public.reposicao_falha_recomprada(bigint[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reposicao_falha_recomprada(bigint[]) TO authenticated, service_role;

DO $post$
DECLARE f regprocedure := to_regprocedure('public.reposicao_falha_recomprada(bigint[])');
BEGIN
  IF f IS NULL THEN RAISE EXCEPTION 'POS: reposicao_falha_recomprada ausente'; END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') THEN RAISE EXCEPTION 'POS: anon executa reposicao_falha_recomprada'; END IF;
  IF NOT has_function_privilege('authenticated', f, 'EXECUTE') OR NOT has_function_privilege('service_role', f, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: authenticated e service_role precisam executar reposicao_falha_recomprada';
  END IF;
  IF (SELECT prosecdef FROM pg_proc WHERE oid = f) THEN RAISE EXCEPTION 'POS: reposicao_falha_recomprada nao pode ser SECURITY DEFINER'; END IF;
END
$post$;
