-- ============================================================================================================
-- Reposição: "a fábrica não recebeu" deixa de valer para pedido que o portal ACEITOU (revisão do PR 4870).
--
-- Por quê: em aceito_portal_sem_protocolo o robô viu o portal aceitar o pedido e só não leu o número. Cancelar ali libera a
-- compra do item, e a fábrica fica com dois pedidos.
--
-- O que muda em reposicao_portal_nao_recebeu, e só nela:
--   1. aceito_portal_sem_protocolo é recusado, também quando a aceitação só ficou no histórico, na resposta do robô ou no ajuste de lote;
--   2. a recusa sem número manda procurar o número no portal e conciliar.
-- Consequência aceita pelo Lucas (2026-12-27): se a fábrica de fato não tiver um pedido aceito, o item segue preso até alguém tratar à mão.
-- ============================================================================================================
DO $trava$
BEGIN
  IF to_regprocedure('public.reposicao_portal_nao_recebeu(bigint,text,text)') IS NOT NULL THEN
    ALTER FUNCTION public.reposicao_portal_nao_recebeu(bigint,text,text) VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.reposicao_portal_nao_recebeu(bigint,text,text)'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('da10528618f02ad222cf2d45e56f0d52', '77c46f0988006c49a6d4469deb757910') THEN
    RAISE EXCEPTION 'PRE FALHOU: reposicao_portal_nao_recebeu viva (md5 %) não é a revisada nem esta', v_vivo;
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
  v_aceito boolean;
  v_numero text;
BEGIN
  IF NOT private.cap_compras_escrever(auth.uid()) THEN
    RAISE EXCEPTION 'Só o master pode declarar que a fábrica não recebeu o pedido' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(COALESCE(p_justificativa, ''))) < 10 THEN
    RETURN jsonb_build_object('error', 'escreva como você conferiu no portal (mínimo de 10 letras)');
  END IF;

  -- Trava o pedido antes de procurar a prova: a gravação de tentativa (FK) espera, ou termina e é lida abaixo.
  PERFORM 1 FROM public.pedido_compra_sugerido p WHERE p.id = p_pedido_id FOR UPDATE;

  -- Duas provas de que a fábrica recebeu: um número de protocolo, ou o portal ter aceitado sem mostrar o número. O robô rebaixa o aceite
  -- para incerto quando falha o registro do ajuste de lote: o original fica em portal_resposta.status e evidence.envelopeStatus. O número pode
  -- existir só no ajuste de lote, que é gravado antes do desfecho.
  SELECT true, jsonb_path_query_first(e.doc, '$.**.protocolo ? (@ != null && @ != "")') #>> '{}'
    INTO v_aceito, v_numero
    FROM (SELECT p.portal_resposta AS doc, p.status_envio_portal AS resultado FROM public.pedido_compra_sugerido p WHERE p.id = p_pedido_id
          UNION ALL
          SELECT t.evidence, t.status_resultado FROM public.pedidos_portal_tentativas t WHERE t.pedido_id = p_pedido_id
          UNION ALL
          SELECT jsonb_build_object('protocolo', a.portal_protocolo), a.status_envio FROM public.pedido_portal_ajuste_qtde a WHERE a.pedido_id = p_pedido_id) e
   WHERE jsonb_path_exists(e.doc, '$.**.protocolo ? (@ != null && @ != "")')
      OR ARRAY[e.resultado, e.doc->>'status', e.doc->>'envelopeStatus'] && ARRAY['sucesso_portal', 'enviado_portal', 'aceito_portal_sem_protocolo']
   ORDER BY jsonb_path_exists(e.doc, '$.**.protocolo ? (@ != null && @ != "")') DESC NULLS LAST
   LIMIT 1;
  IF v_numero IS NOT NULL THEN
    RETURN jsonb_build_object('error', 'o portal confirmou este pedido (protocolo ' || v_numero || '): a fábrica recebeu. Concilie com esse número');
  END IF;
  IF v_aceito THEN
    RETURN jsonb_build_object('error', 'o portal aceitou este pedido sem mostrar o número. Ache o número no portal e use "Conciliar manualmente"');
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
     AND p.status_envio_portal = 'indeterminado_requer_conciliacao'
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
  IF v_ped.status_envio_portal = 'indeterminado_requer_conciliacao'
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

COMMENT ON FUNCTION public.reposicao_portal_nao_recebeu(bigint,text,text) IS
  'Só master. Cancela o pedido com resultado incerto no portal que a fábrica não recebeu e libera a compra do item. Recusa o que o portal aceitou.';

DO $pos$
DECLARE
  v record;
BEGIN
  SELECT md5(p.prosrc) AS corpo, p.prosecdef, p.proconfig INTO v FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.reposicao_portal_nao_recebeu(bigint,text,text)');
  IF v.corpo IS DISTINCT FROM '77c46f0988006c49a6d4469deb757910' OR v.prosecdef OR v.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp'] THEN
    RAISE EXCEPTION 'POS FALHOU: reposicao_portal_nao_recebeu não é a deste arquivo';
  END IF;
  IF has_function_privilege('anon', 'public.reposicao_portal_nao_recebeu(bigint,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.reposicao_portal_nao_recebeu(bigint,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: acesso errado em reposicao_portal_nao_recebeu';
  END IF;
  RAISE NOTICE 'NAO-RECEBEU-ACEITO-OK';
END
$pos$;
