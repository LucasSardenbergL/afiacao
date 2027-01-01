-- ============================================================================================================
-- Pedido com protocolo da fábrica nunca volta a ser reservado para envio ao portal da Sayerlack.
--
-- As duas funções que reservam o envio olhavam só o status do portal. Se ele voltasse a "pendente" com o protocolo já
-- gravado (conciliação ou importação no meio de um disparo, "Forçar reenvio"), a fábrica recebia o pedido outra vez.
-- A saída desses pedidos é o "Disparar": a edge fecha o estado do portal e só registra no Omie.
--
-- Corpos = os vivos em prod (md5 na PRE) + uma condição em cada.
-- Prova: db/test-portal-nao-reserva-com-protocolo.sh
-- ============================================================================================================

DO $trava$
BEGIN
  -- ALTER sem mudança: segura as funções até o COMMIT, para ninguém recriá-las entre a PRE e o CREATE.
  IF to_regprocedure('public.envio_portal_claim_ids(bigint[])') IS NOT NULL THEN
    ALTER FUNCTION public.envio_portal_claim_ids(bigint[]) VOLATILE;
  END IF;
  IF to_regprocedure('public.envio_portal_lock_candidatos(integer)') IS NOT NULL THEN
    ALTER FUNCTION public.envio_portal_lock_candidatos(integer) VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE v text;
BEGIN
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.envio_portal_claim_ids(bigint[])'));
  IF v IS NULL OR v NOT IN ('12fd70c853e88751fee734f5e5245f5e', '8529af936ffccbe70680a7521fc71c31') THEN
    RAISE EXCEPTION 'PRE FALHOU: envio_portal_claim_ids viva (md5 %) não é a revisada nem esta — reconcilie antes de aplicar', v;
  END IF;
  v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.envio_portal_lock_candidatos(integer)'));
  IF v IS NULL OR v NOT IN ('1945a8d41e3d3157f77dc12560a59814', '1038ad9246fb08b45f60e6ee3a3ffa01') THEN
    RAISE EXCEPTION 'PRE FALHOU: envio_portal_lock_candidatos viva (md5 %) não é a revisada nem esta — reconcilie antes de aplicar', v;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.envio_portal_claim_ids(p_ids bigint[])
 RETURNS TABLE(id bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
BEGIN
  IF auth.uid() IS NOT NULL
     AND NOT (public.has_role(auth.uid(), 'employee'::app_role)
              OR public.has_role(auth.uid(), 'master'::app_role)) THEN
    RAISE EXCEPTION 'Acesso negado: requer perfil staff' USING ERRCODE = '42501';
  END IF;
  -- [TRAVA ÚNICA] a do motor, que a oportunidade e a importação também pegam: um lock só = 5 s de espera no total.
  -- [RECOMPRA] Uma de cada vez com quem gera pedido: espera o gerador terminar e só então olha (cada comando abaixo lê
  -- o que ele acabou de gravar). Sem isto, a recompra nascida entre a conferência da edge e esta reserva não era vista.
  -- Quem chega depois desta reserva vê 'enviando_portal' e conta o pedido como a caminho.
  PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben'));
  RETURN QUERY
  UPDATE public.pedido_compra_sugerido p
     SET status_envio_portal = 'enviando_portal',
         portal_erro = NULL,
         -- P1-4 (Codex): sem este carimbo o claim nasce VELHO num retry de 15 min e o watchdog
         -- (stale = atualizado_em < now()-5min) o declara `indeterminado_requer_conciliacao`
         -- enquanto o Browserless ainda está executando. A irmã lock_candidatos já carimbava.
         atualizado_em = now()
   WHERE p.id = ANY(p_ids)
     AND public.reposicao_pedido_e_portal(p.empresa, p.fornecedor_nome)
     AND p.status IN ('aprovado_aguardando_disparo', 'disparado', 'falha_envio')
     AND p.portal_recusa_motivo IS NULL
     -- Com protocolo, a fábrica já tem o pedido, seja qual for o status do portal: reservar de novo seria outra encomenda.
     AND NULLIF(btrim(p.portal_protocolo), '') IS NULL
     AND p.status_envio_portal IN ('pendente_envio_portal', 'erro_retentavel')
     AND NOT EXISTS (SELECT 1 FROM public.reposicao_falha_recomprada(ARRAY[p.id]) r WHERE r.bloqueado)
  RETURNING p.id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.envio_portal_lock_candidatos(p_max integer DEFAULT 5)
 RETURNS TABLE(id bigint, empresa text, fornecedor_nome text, status_envio_portal text, portal_tentativas integer, portal_protocolo text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
BEGIN
  IF auth.uid() IS NOT NULL
     AND NOT (public.has_role(auth.uid(), 'employee'::app_role)
              OR public.has_role(auth.uid(), 'master'::app_role)) THEN
    RAISE EXCEPTION 'Acesso negado: requer perfil staff' USING ERRCODE = '42501';
  END IF;
  -- [TRAVA ÚNICA] a do motor, que a oportunidade e a importação também pegam: um lock só = 5 s de espera no total.
  -- [RECOMPRA] Uma de cada vez com quem gera pedido: espera o gerador terminar e só então olha (cada comando abaixo lê
  -- o que ele acabou de gravar). Sem isto, a recompra nascida entre a conferência da edge e esta reserva não era vista.
  -- Quem chega depois desta reserva vê 'enviando_portal' e conta o pedido como a caminho.
  PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:oben'));
  RETURN QUERY
  WITH candidatos AS (
    SELECT p.id, p.status_envio_portal AS status_anterior
      FROM public.pedido_compra_sugerido p
     WHERE public.reposicao_pedido_e_portal(p.empresa, p.fornecedor_nome)
       AND p.status IN ('aprovado_aguardando_disparo', 'disparado', 'falha_envio')
       AND p.portal_recusa_motivo IS NULL
       -- Com protocolo, a fábrica já tem o pedido, seja qual for o status do portal: reservar de novo seria outra encomenda.
       AND NULLIF(btrim(p.portal_protocolo), '') IS NULL
       AND p.status_envio_portal IN ('pendente_envio_portal', 'erro_retentavel')
       AND NOT EXISTS (SELECT 1 FROM public.reposicao_falha_recomprada(ARRAY[p.id]) r WHERE r.bloqueado)
       AND COALESCE(p.portal_tentativas, 0) < 3
       AND (p.portal_proximo_retry_em IS NULL OR p.portal_proximo_retry_em <= now())
     ORDER BY p.aprovado_em ASC NULLS LAST, p.id ASC
     LIMIT p_max FOR UPDATE SKIP LOCKED
  ),
  travados AS (
    UPDATE public.pedido_compra_sugerido p
       SET status_envio_portal = 'enviando_portal', atualizado_em = now()
      FROM candidatos c WHERE p.id = c.id
    RETURNING p.id, p.empresa, p.fornecedor_nome, c.status_anterior AS status_envio_portal,
              COALESCE(p.portal_tentativas, 0) AS portal_tentativas, p.portal_protocolo
  )
  SELECT t.id, t.empresa, t.fornecedor_nome, t.status_envio_portal, t.portal_tentativas, t.portal_protocolo
    FROM travados t;
END;
$function$;

DO $pos$
DECLARE f regprocedure;
BEGIN
  f := to_regprocedure('public.envio_portal_claim_ids(bigint[])');
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = f) IS DISTINCT FROM '8529af936ffccbe70680a7521fc71c31' THEN RAISE EXCEPTION 'POS-1 FALHOU: envio_portal_claim_ids não ficou com o corpo desta migration'; END IF;
  IF (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = f) IS NOT TRUE THEN RAISE EXCEPTION 'POS-2 FALHOU: envio_portal_claim_ids deixou de ser SECURITY DEFINER'; END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') IS NOT FALSE OR has_function_privilege('authenticated', f, 'EXECUTE') IS NOT FALSE
     OR has_function_privilege('service_role', f, 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS-3 FALHOU: só o servidor executa envio_portal_claim_ids';
  END IF;
  f := to_regprocedure('public.envio_portal_lock_candidatos(integer)');
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = f) IS DISTINCT FROM '1038ad9246fb08b45f60e6ee3a3ffa01' THEN RAISE EXCEPTION 'POS-1 FALHOU: envio_portal_lock_candidatos não ficou com o corpo desta migration'; END IF;
  IF (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = f) IS NOT TRUE THEN RAISE EXCEPTION 'POS-2 FALHOU: envio_portal_lock_candidatos deixou de ser SECURITY DEFINER'; END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') IS NOT FALSE OR has_function_privilege('authenticated', f, 'EXECUTE') IS NOT FALSE
     OR has_function_privilege('service_role', f, 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS-3 FALHOU: só o servidor executa envio_portal_lock_candidatos';
  END IF;
END
$pos$;
