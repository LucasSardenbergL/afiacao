-- Preço do portal para item sem preço: queda do PORTAL não gasta a tentativa do ITEM.
--
-- Rodada que morre no login ou no tempo grava 'falha' em todos os itens que ela ia ler. A lista do automático contava isso
-- como tentativa e só voltava ao item 20 h depois (rodadas b51cd7f3 e a86054ce). Agora:
--   • item que o portal respondeu (não encontrado, ilegível, em outra condição…): 20 h, como antes;
--   • item que NÃO chegou a ser lido porque o portal/navegador caiu: 90 minutos.
-- Lista de permitidos: motivo desconhecido espera 20 h. Senha recusada fica de fora de propósito (insistir pode bloquear a
-- conta que também envia pedido), assim como rascunho com linha de pessoa, cancelamento
-- não comprovado, rodada que deixou linha no rascunho (linhas_finais_portal > 0; -1 é 'página sem tabela', o caso da queda no
-- login) e rodada que não fechou ('running': o erro dela ainda não foi gravado).
-- 90 min, e não 2 h: o cron é de 2 em 2 h e o item é gravado minutos depois do início; 2 h perderia sempre a vez seguinte.
--
-- Só a função muda; assinatura, ordem e ACL ficam. Sem BEGIN/COMMIT: a transação é do executor.

DO $pre$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('ddl:reposicao_sem_preco_portal_skus'));
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure('public.reposicao_sem_preco_portal_skus(boolean,bigint[])')
                   AND prosrc LIKE '%interval ''20 hours''%') THEN
    RAISE EXCEPTION 'PRE FALHOU: reposicao_sem_preco_portal_skus ausente ou diferente da esperada';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.reposicao_sem_preco_portal_skus(p_automatico boolean DEFAULT true, p_pedido_ids bigint[] DEFAULT NULL)
RETURNS TABLE(sku_codigo_omie text, sku_portal text)
LANGUAGE sql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT t.sku_codigo_omie, t.sku_portal
    FROM public.reposicao_sem_preco_portal_alvo(p_pedido_ids) t
    LEFT JOIN LATERAL (
      SELECT max(r.criado_em) AS em,
             max(r.criado_em) FILTER (WHERE NOT (
                   r.resultado = 'falha'
               AND (COALESCE(r.detalhe, '') LIKE 'sem retorno do browser%' OR COALESCE(r.detalhe, '') LIKE 'não processado%')
               AND EXISTS (SELECT 1 FROM public.sku_preco_captura_run c
                            WHERE c.id = r.run_id AND c.status <> 'running'
                              AND COALESCE(c.linhas_finais_portal, 0) <= 0
                              AND (c.erro IS NULL OR c.erro ~ '^(EXCEPTION|NAVIGATION_FAILED|BUDGET_EXHAUSTED|browserless)')))) AS em_item
        FROM public.sku_preco_captura_run_item r
       WHERE r.empresa = 'oben' AND r.sku_codigo_omie = t.sku_codigo_omie AND r.sku_portal = t.sku_portal) u ON true
   WHERE t.impedimento IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.reposicao_preco_portal_valido(t.sku_codigo_omie, t.sku_portal))
     AND (NOT p_automatico OR (
           (u.em IS NULL OR u.em <= now() - interval '90 minutes')
       AND (u.em_item IS NULL OR u.em_item <= now() - interval '20 hours')))
   GROUP BY t.sku_codigo_omie, t.sku_portal, u.em
   ORDER BY u.em NULLS FIRST, t.sku_portal;
$function$;

DO $post$
DECLARE
  v_oid oid := to_regprocedure('public.reposicao_sem_preco_portal_skus(boolean,bigint[])');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = v_oid AND prosrc LIKE '%interval ''90 minutes''%'
                   AND prosrc LIKE '%interval ''20 hours''%' AND prosrc LIKE '%NAVIGATION_FAILED%' AND prosrc LIKE '%linhas_finais_portal%') THEN
    RAISE EXCEPTION 'POST FALHOU: espera curta ausente';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE') IS DISTINCT FROM false
     OR has_function_privilege('authenticated', v_oid, 'EXECUTE') IS DISTINCT FROM false
     OR has_function_privilege('service_role', v_oid, 'EXECUTE') IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'POST FALHOU: ACL da lista de itens mudou';
  END IF;
  PERFORM count(*) FROM public.reposicao_sem_preco_portal_skus(true);  -- corpo executa
END
$post$;
