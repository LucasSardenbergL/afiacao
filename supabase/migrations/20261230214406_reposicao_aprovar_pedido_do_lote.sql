-- Aprovação em lote: status e condição de pagamento conferidos no banco, com o pedido travado.
--
-- A tela relia os dois antes de cada aprovação, mas entre a releitura e a aprovação outra pessoa (ou o motor) podia mudar o pedido:
-- `aprovar_pedido_conferido` compara só os ITENS e aceita `bloqueado_guardrail`. Aqui a trava vem primeiro, e ela só solta no fim
-- da transação: o que foi conferido é o que é aprovado.
--
-- Função NOVA, que delega. Nenhuma função em uso é recriada: a tela publicada continua como está até o próximo Publish.
-- Sem BEGIN/COMMIT: a transação é do executor.

CREATE OR REPLACE FUNCTION public.aprovar_pedido_do_lote(p_pedido_id bigint, p_usuario text, p_itens_vistos jsonb, p_condicao_codigo text, p_condicao_origem text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_status text;
  v_codigo text;
  v_origem text;
  v_erro   text;
BEGIN
  IF auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN
    RAISE EXCEPTION 'Acesso negado: requer capacidade de compras' USING ERRCODE = '42501';
  END IF;

  SELECT status, condicao_pagamento_codigo, condicao_origem INTO v_status, v_codigo, v_origem
    FROM public.pedido_compra_sugerido WHERE id = p_pedido_id FOR UPDATE;

  -- Pedido inexistente e os outros estados seguem para a função de sempre, que já os recusa e registra.
  IF FOUND THEN
    IF v_status = 'bloqueado_guardrail' THEN
      v_erro := 'pedido bloqueado por guardrail: abra e aprove este pedido sozinho';
    ELSIF v_status = 'pendente_aprovacao' THEN
      IF NULLIF(btrim(p_condicao_codigo), '') IS NULL THEN
        v_erro := 'condição de pagamento conferida ausente: revise de novo';
      ELSIF v_codigo IS DISTINCT FROM p_condicao_codigo OR v_origem IS DISTINCT FROM p_condicao_origem THEN
        v_erro := 'a condição de pagamento mudou depois do resumo: revise de novo';
      END IF;
    END IF;
  END IF;

  IF v_erro IS NULL THEN
    RETURN public.aprovar_pedido_conferido(p_pedido_id, p_usuario, p_itens_vistos);
  END IF;

  -- Falha ao registrar não pode mudar a resposta (mesma regra de `aprovar_pedido_conferido`).
  BEGIN
    PERFORM private.registrar_evento_pedido_sugerido(p_pedido_id, 'aprovacao_recusada', p_usuario, jsonb_build_object('erro', v_erro));
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'aprovar_pedido_do_lote: recusa do pedido % sem trilha (% %)', p_pedido_id, SQLSTATE, SQLERRM;
  END;
  RETURN jsonb_build_object('error', v_erro);
END;
$function$;
REVOKE ALL ON FUNCTION public.aprovar_pedido_do_lote(bigint, text, jsonb, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aprovar_pedido_do_lote(bigint, text, jsonb, text, text) TO authenticated, service_role;

DO $post$
DECLARE
  v_fn regprocedure := to_regprocedure('public.aprovar_pedido_do_lote(bigint,text,jsonb,text,text)');
BEGIN
  IF v_fn IS NULL OR to_regprocedure('public.aprovar_pedido_conferido(bigint,text,jsonb)') IS NULL THEN
    RAISE EXCEPTION 'POST FALHOU: função ausente';
  END IF;
  IF has_function_privilege('anon', v_fn, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'POST FALHOU: permissão da aprovação do lote';
  END IF;
  -- Executa de verdade, com um número que não existe: chega à função delegada e nada é aprovado nem registrado.
  IF public.aprovar_pedido_do_lote(NULL, 'postcondicao', '[]'::jsonb, 'x', NULL) ->> 'error' IS DISTINCT FROM 'pedido não encontrado' THEN
    RAISE EXCEPTION 'POST FALHOU: a função não respondeu como esperado';
  END IF;
END
$post$;
