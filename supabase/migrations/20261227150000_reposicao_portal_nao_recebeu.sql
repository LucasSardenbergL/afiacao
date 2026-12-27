-- ============================================================================================================
-- Reposição: saída para "a fábrica não recebeu" (pedida pelo Lucas em 2026-12-27).
--
-- Por quê: a 20261226040000 segura a compra nova do item enquanto o resultado no portal é incerto. Conciliar exige
-- protocolo e cancelar_pedido_sugerido recusa esse estado, então o pedido que a fábrica NÃO recebeu prendia o item sem saída.
--
-- O que faz: o master, depois de conferir no portal, cancela o pedido com justificativa. O item volta a ser comprado pelo
-- próximo ciclo. Guard e escrita são UMA instrução (como em cancelar_pedido_sugerido).
-- Recusa se o robô registrou protocolo em qualquer lugar (resposta ou tentativas): a gravação pode ter falhado no meio e a
-- compra existir. Recusa também se o estado mudou desde o que a tela mostrou.
-- Espera 15 min desde a última gravação: o robô que ainda estiver rodando grava o desfecho sem conferir o estado.
-- ============================================================================================================
DO $pre$
BEGIN
  IF to_regprocedure('private.cap_compras_escrever(uuid)') IS NULL OR to_regprocedure('public.reposicao_skus_em_envio(text)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: aplique antes a 20261226040000_reposicao_bloqueio_item_em_envio';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.reposicao_portal_nao_recebeu(p_pedido_id bigint, p_estado_visto text, p_justificativa text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_id  bigint;
  v_ped record;
  v_prova text;
BEGIN
  IF NOT private.cap_compras_escrever(auth.uid()) THEN
    RAISE EXCEPTION 'Só o master pode declarar que a fábrica não recebeu o pedido' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(COALESCE(p_justificativa, ''))) < 10 THEN
    RETURN jsonb_build_object('error', 'escreva como você conferiu no portal (mínimo de 10 letras)');
  END IF;

  -- Trava o pedido antes de procurar a prova: a gravação de tentativa (FK) espera, ou termina e é lida abaixo.
  PERFORM 1 FROM public.pedido_compra_sugerido p WHERE p.id = p_pedido_id FOR UPDATE;

  SELECT COALESCE(jsonb_path_query_first(e.doc, '$.**.protocolo ? (@ != null && @ != "")') #>> '{}', 'sem número')
    INTO v_prova
    FROM (SELECT p.portal_resposta AS doc, NULL::text AS resultado FROM public.pedido_compra_sugerido p WHERE p.id = p_pedido_id
          UNION ALL
          SELECT t.evidence, t.status_resultado FROM public.pedidos_portal_tentativas t WHERE t.pedido_id = p_pedido_id) e
   WHERE jsonb_path_exists(e.doc, '$.**.protocolo ? (@ != null && @ != "")') OR e.resultado IN ('sucesso_portal', 'enviado_portal')
   LIMIT 1;
  IF v_prova IS NOT NULL THEN
    RETURN jsonb_build_object('error', 'o portal confirmou este pedido (protocolo ' || v_prova || '): a fábrica recebeu. Concilie com esse número');
  END IF;

  UPDATE public.pedido_compra_sugerido p
     SET status = 'cancelado_humano',
         cancelado_por = auth.uid()::text,
         cancelado_em = now(),
         justificativa_cancelamento = '[PORTAL-NAO-RECEBEU] (estava em ' || p.status_envio_portal || ') ' || btrim(p_justificativa),
         status_envio_portal = 'nao_aplicavel',
         portal_proximo_retry_em = NULL,
         atualizado_em = now()
   WHERE p.id = p_pedido_id
     AND p.status IN ('aprovado_aguardando_disparo', 'falha_envio')
     AND p.status_envio_portal IN ('indeterminado_requer_conciliacao', 'aceito_portal_sem_protocolo')
     AND p.status_envio_portal = p_estado_visto
     AND NULLIF(btrim(p.portal_protocolo), '') IS NULL
     AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_id), ''), '0') = '0'
     AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_numero), ''), '0') = '0'
     AND p.atualizado_em < now() - interval '15 minutes'
  RETURNING p.id INTO v_id;
  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'ok', 'pedido_id', v_id);
  END IF;

  -- 0 linhas: a decisão já foi tomada acima; esta leitura só monta a mensagem.
  SELECT * INTO v_ped FROM public.pedido_compra_sugerido WHERE id = p_pedido_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'pedido não encontrado');
  END IF;
  IF NULLIF(btrim(v_ped.portal_protocolo), '') IS NOT NULL
     OR COALESCE(NULLIF(btrim(v_ped.omie_pedido_compra_id), ''), '0') <> '0'
     OR COALESCE(NULLIF(btrim(v_ped.omie_pedido_compra_numero), ''), '0') <> '0' THEN
    RETURN jsonb_build_object('error', 'o pedido já tem número no portal ou no Omie: a fábrica recebeu');
  END IF;
  IF v_ped.status_envio_portal IN ('indeterminado_requer_conciliacao', 'aceito_portal_sem_protocolo')
     AND v_ped.status IN ('aprovado_aguardando_disparo', 'falha_envio') THEN
    IF v_ped.status_envio_portal IS DISTINCT FROM p_estado_visto THEN
      RETURN jsonb_build_object('error', 'o resultado do portal mudou depois que você abriu esta tela. Reabra o pedido e confira de novo');
    END IF;
    RETURN jsonb_build_object('error', 'o robô mexeu neste pedido há menos de 15 minutos e ainda pode gravar o resultado. Espere, confira no portal de novo e repita');
  END IF;
  RETURN jsonb_build_object('error', 'só vale para pedido com resultado incerto no portal (este está em ' ||
    COALESCE(v_ped.status, '?') || ' / ' || COALESCE(v_ped.status_envio_portal, 'sem envio') || ')');
END;
$function$;

REVOKE ALL ON FUNCTION public.reposicao_portal_nao_recebeu(bigint, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reposicao_portal_nao_recebeu(bigint, text, text) TO authenticated;
COMMENT ON FUNCTION public.reposicao_portal_nao_recebeu(bigint, text, text) IS
  'Só master. Cancela o pedido com resultado incerto no portal que a fábrica não recebeu e libera a compra do item (reposicao_skus_em_envio).';

DO $pos$
BEGIN
  IF has_function_privilege('anon', 'public.reposicao_portal_nao_recebeu(bigint,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.reposicao_portal_nao_recebeu(bigint,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: acesso errado em reposicao_portal_nao_recebeu';
  END IF;
  RAISE NOTICE 'PORTAL-NAO-RECEBEU-OK';
END
$pos$;
