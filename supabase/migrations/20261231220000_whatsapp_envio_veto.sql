-- Canal WhatsApp — o veto do PARAR colado no POST (revisão retroativa do Codex, 2026-12-31, itens 1 e 2).
--
-- Texto livre (whatsapp-send) só olhava opt_out: um PARAR gravado no bruto cujo registro falhou já é pendência no banco
-- (whatsapp_inbound_pendencia) e a mensagem saía mesmo assim. E o template (whatsapp-send-template) não reconferia
-- nada entre a reserva e o POST. As funções que respondem isso são internas (sem EXECUTE para o service_role).
--
-- whatsapp_envio_veto: a única porta das edges. Não traz regra nova, só reaplica as da reserva no snapshot de agora:
--   sem p_envio (texto livre): whatsapp_reserva_gate_destino com opt_out — o mesmo que a origem 'manual' da reserva;
--   com p_envio (template já reservado): o mesmo ramo da reserva para a origem da linha.
-- STABLE: vale a foto do INÍCIO da consulta. Um PARAR confirmado depois dela não é visto (janela residual).
-- Devolve 'livre' (evidência positiva: NULL ou erro nunca autorizam) ou o motivo. Só lê; não trava nem grava nada.
-- Não recria nenhuma função existente. Ordem: esta migration ANTES das duas edges (sem ela, elas não enviam nada).
-- Prova: db/test-whatsapp-envio-veto.sh (PG17, C e pt_BR, com falsificação).

DO $pre$
DECLARE f text; v_md5 text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.whatsapp_reserva_gate_destino(text,uuid,uuid,boolean)',
    'public.whatsapp_reserva_veto_final(text,uuid,text,uuid,boolean,timestamptz)',
    'public.whatsapp_reserva_pedido_cliente(text,jsonb)',
    'public.whatsapp_chave_telefone(text)'] LOOP
    IF to_regprocedure(f) IS NULL THEN RAISE EXCEPTION 'PRE FALHOU: % ausente', f; END IF;
  END LOOP;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.whatsapp_envio_veto(uuid,uuid)');
  IF v_md5 IS NOT NULL AND v_md5 <> 'ae846f1c7df6b2520065d2df374f1b5a' THEN
    RAISE EXCEPTION 'PRE FALHOU: corpo alheio em public.whatsapp_envio_veto (md5 %) — conciliar antes', v_md5;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.whatsapp_envio_veto(p_conversa uuid, p_envio uuid DEFAULT NULL)
RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_chave text;
  v_cli   uuid;
  v_envio public.whatsapp_template_sends%ROWTYPE;
BEGIN
  SELECT c.phone_key INTO v_chave FROM public.whatsapp_conversations c WHERE c.id = p_conversa;
  IF NOT FOUND THEN RETURN 'conversa_inexistente'; END IF;
  IF p_envio IS NULL THEN
    RETURN COALESCE(public.whatsapp_reserva_gate_destino(v_chave, p_conversa, NULL, true), 'livre');
  END IF;

  SELECT t.* INTO v_envio FROM public.whatsapp_template_sends t WHERE t.id = p_envio AND t.conversation_id = p_conversa;
  IF NOT FOUND THEN RETURN 'envio_inexistente'; END IF;
  -- o destino é o telefone da LINHA reservada (o que vai no POST); o veto da proposta confere que a conversa segue nele
  v_chave := public.whatsapp_chave_telefone(v_envio.phone_e164);
  IF v_envio.origem = 'proposta' THEN
    -- o cliente é o da dedupe, que a reserva validou contra a conversa: se a conversa mudou de cliente, é conversa_divergente
    v_cli := pg_catalog.substring(v_envio.dedupe_key, '^proposta:([0-9a-f-]{36}):')::uuid;
    IF v_cli IS NULL OR v_chave IS NULL THEN RETURN 'conversa_sem_cliente'; END IF;
    -- o gate vem na frente só pela ORDEM do motivo: no veto final a falta de aceite precede o opt_out, e a tela mandaria
    -- registrar a autorização de quem acabou de pedir PARAR. p_motor = false: chave, janela e tier do motor foram decididos na reserva; aqui só o que o cliente pode ter mudado
    RETURN COALESCE(public.whatsapp_reserva_gate_destino(v_chave, p_conversa, v_cli, true),
                    public.whatsapp_reserva_veto_final('ofertas', p_conversa, v_chave, v_cli, false, pg_catalog.clock_timestamp()), 'livre');
  ELSIF v_envio.origem = 'status_pedido' THEN
    v_cli := public.whatsapp_reserva_pedido_cliente(v_envio.dedupe_key, v_envio.body_params);
    IF v_cli IS NULL OR v_chave IS NULL THEN RETURN 'pedido_sem_cliente'; END IF;
    RETURN COALESCE(public.whatsapp_reserva_gate_destino(v_chave, p_conversa, v_cli, true),
                    public.whatsapp_reserva_veto_final('status_pedido', p_conversa, v_chave, v_cli, false, pg_catalog.clock_timestamp()), 'livre');
  END IF;
  RETURN COALESCE(public.whatsapp_reserva_gate_destino(v_chave, p_conversa, NULL, true), 'livre');
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_envio_veto(uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_envio_veto(uuid,uuid) TO service_role;
COMMENT ON FUNCTION public.whatsapp_envio_veto(uuid,uuid) IS
  'Última conferência do PARAR antes do POST (whatsapp-send e whatsapp-send-template). ''livre'' autoriza; todo o resto recusa.';

DO $pos$
DECLARE v oid := to_regprocedure('public.whatsapp_envio_veto(uuid,uuid)');
BEGIN
  IF (SELECT md5(p.prosrc) || '|' || p.prosecdef::text || '|' || p.provolatile::text FROM pg_catalog.pg_proc p WHERE p.oid = v)
     IS DISTINCT FROM 'ae846f1c7df6b2520065d2df374f1b5a|true|s' THEN
    RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY/volatilidade de whatsapp_envio_veto';
  END IF;
  IF has_function_privilege('anon', v, 'EXECUTE') OR has_function_privilege('authenticated', v, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v, 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: ACL de whatsapp_envio_veto';
  END IF;
  -- o corpo resolve em runtime: executa um ramo de verdade
  IF public.whatsapp_envio_veto('00000000-0000-0000-0000-000000000000') IS DISTINCT FROM 'conversa_inexistente' THEN
    RAISE EXCEPTION 'PÓS FALHOU: whatsapp_envio_veto não respondeu';
  END IF;
END
$pos$;
