-- Aprovação confere a condição de pagamento no banco, com o pedido travado: agora também na aprovação individual.
--
-- Uma regra só para as duas telas: a condição gravada tem de ser a que a pessoa viu E continuar ativa no catálogo do Omie. A tela só
-- oferece condição ativa, mas a leitura dela pode ter minutos; ninguém reconferia na hora de aprovar.
--
-- `aprovar_pedido_com_condicao` é NOVA. `aprovar_pedido_do_lote` é recriada com a MESMA assinatura e passa a delegar a ela: fica só com
-- a regra que é do lote (guardrail exige olhar individual). A tela publicada continua funcionando antes do próximo Publish.
-- Sem BEGIN/COMMIT: a transação é do executor.

-- Trava antes da conferência: outra sessão não recria a função entre a PRE e o CREATE.
SELECT pg_advisory_xact_lock(hashtext('public.aprovar_pedido_do_lote'));

DO $pre$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure('public.aprovar_pedido_do_lote(bigint,text,jsonb,text,text)');
  IF v_md5 IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: aprovar_pedido_do_lote ausente: aplique antes a 20261230214406';
  END IF;
  -- Os dois corpos aceitos: o da 20261230214406 e o desta migration (reaplicação).
  IF v_md5 NOT IN ('d07b30d9537003a08fb196128cd9021a', '9a5b9274b886299939dc692c409c8097') THEN
    RAISE EXCEPTION 'PRE FALHOU: aprovar_pedido_do_lote mudou fora do repositório (md5 %): confira antes de recriar', v_md5;
  END IF;
  -- Na reaplicação a função nova já existe: só segue se ainda for a desta migration.
  SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure('public.aprovar_pedido_com_condicao(bigint,text,jsonb,text,text)');
  IF v_md5 <> 'b652e058581a56ae0d06993da7a80dc7' THEN
    RAISE EXCEPTION 'PRE FALHOU: aprovar_pedido_com_condicao mudou fora do repositório (md5 %): confira antes de recriar', v_md5;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.aprovar_pedido_com_condicao(p_pedido_id bigint, p_usuario text, p_itens_vistos jsonb, p_condicao_codigo text, p_condicao_origem text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_empresa text;
  v_status  text;
  v_codigo  text;
  v_origem  text;
  v_erro    text;
BEGIN
  IF auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN
    RAISE EXCEPTION 'Acesso negado: requer capacidade de compras' USING ERRCODE = '42501';
  END IF;

  SELECT empresa, status, condicao_pagamento_codigo, condicao_origem INTO v_empresa, v_status, v_codigo, v_origem
    FROM public.pedido_compra_sugerido WHERE id = p_pedido_id FOR UPDATE;

  -- Pedido inexistente e os outros estados seguem para a função de sempre, que já os recusa e registra.
  IF FOUND AND v_status IN ('pendente_aprovacao', 'bloqueado_guardrail') THEN
    IF NULLIF(btrim(p_condicao_codigo), '') IS NULL THEN
      v_erro := 'condição de pagamento conferida ausente: abra o pedido de novo e confira';
    ELSIF v_codigo IS DISTINCT FROM p_condicao_codigo OR v_origem IS DISTINCT FROM p_condicao_origem THEN
      v_erro := 'a condição de pagamento mudou depois que você conferiu: abra o pedido de novo e confira';
    ELSIF NOT EXISTS (SELECT 1 FROM public.omie_condicao_pagamento_catalogo c
                       WHERE c.empresa = v_empresa AND c.codigo = v_codigo AND c.ativo) THEN
      v_erro := 'a condição de pagamento deste pedido não está mais ativa: abra o pedido e escolha outra';
    END IF;
  END IF;

  IF v_erro IS NULL THEN
    RETURN public.aprovar_pedido_conferido(p_pedido_id, p_usuario, p_itens_vistos);
  END IF;

  -- Falha ao registrar não pode mudar a resposta (mesma regra de `aprovar_pedido_conferido`).
  BEGIN
    PERFORM private.registrar_evento_pedido_sugerido(p_pedido_id, 'aprovacao_recusada', p_usuario, jsonb_build_object('erro', v_erro));
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'aprovar_pedido_com_condicao: recusa do pedido % sem trilha (% %)', p_pedido_id, SQLSTATE, SQLERRM;
  END;
  RETURN jsonb_build_object('error', v_erro);
END;
$function$;
REVOKE ALL ON FUNCTION public.aprovar_pedido_com_condicao(bigint, text, jsonb, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.aprovar_pedido_com_condicao(bigint, text, jsonb, text, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.aprovar_pedido_do_lote(p_pedido_id bigint, p_usuario text, p_itens_vistos jsonb, p_condicao_codigo text, p_condicao_origem text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_status text;
  v_erro   text := 'pedido bloqueado por guardrail: abra e aprove este pedido sozinho';
BEGIN
  IF auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN
    RAISE EXCEPTION 'Acesso negado: requer capacidade de compras' USING ERRCODE = '42501';
  END IF;

  -- A trava fica até o fim da transação: o status lido aqui é o que a função abaixo aprova.
  SELECT status INTO v_status FROM public.pedido_compra_sugerido WHERE id = p_pedido_id FOR UPDATE;

  IF v_status IS DISTINCT FROM 'bloqueado_guardrail' THEN
    RETURN public.aprovar_pedido_com_condicao(p_pedido_id, p_usuario, p_itens_vistos, p_condicao_codigo, p_condicao_origem);
  END IF;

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
  v_fn regprocedure;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY['public.aprovar_pedido_com_condicao(bigint,text,jsonb,text,text)'::regprocedure,
                              'public.aprovar_pedido_do_lote(bigint,text,jsonb,text,text)'::regprocedure] LOOP
    IF has_function_privilege('anon', v_fn, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'POST FALHOU: permissão de %', v_fn;
    END IF;
  END LOOP;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.aprovar_pedido_do_lote(bigint,text,jsonb,text,text)'::regprocedure)
     IS DISTINCT FROM '9a5b9274b886299939dc692c409c8097'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.aprovar_pedido_com_condicao(bigint,text,jsonb,text,text)'::regprocedure)
     IS DISTINCT FROM 'b652e058581a56ae0d06993da7a80dc7' THEN
    RAISE EXCEPTION 'POST FALHOU: o corpo não é o desta migration';
  END IF;
  -- Executa de verdade as duas, com um número que não existe: atravessa a cadeia inteira e nada é aprovado nem registrado.
  IF public.aprovar_pedido_com_condicao(NULL, 'postcondicao', '[]'::jsonb, 'x', NULL) ->> 'error' IS DISTINCT FROM 'pedido não encontrado'
     OR public.aprovar_pedido_do_lote(NULL, 'postcondicao', '[]'::jsonb, 'x', NULL) ->> 'error' IS DISTINCT FROM 'pedido não encontrado' THEN
    RAISE EXCEPTION 'POST FALHOU: a função não respondeu como esperado';
  END IF;
END
$post$;
