-- Corpos VIVOS em producao de public.cancelar_pedido_sugerido(bigint,text,text) e private.carimba_autoria(), lidos por psql-ro em 2026-12-25.
-- Predecessores da correcao; nao editar.
CREATE OR REPLACE FUNCTION public.cancelar_pedido_sugerido(p_pedido_id bigint, p_usuario text, p_justificativa text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_id       bigint;
  v_status   text;
  v_portal   text;
  v_omie     text;
  v_disparo  timestamptz;
BEGIN
  -- ⚠️ Guard e escrita são UMA instrução. Não separe: é o predicado preso a este WHERE que faz
  -- o Postgres re-avaliá-lo contra a versão nova da linha depois de esperar o lock.
  UPDATE pedido_compra_sugerido
  SET status = 'cancelado_humano',
      cancelado_por = p_usuario,
      cancelado_em = NOW(),
      justificativa_cancelamento = p_justificativa,
      status_envio_portal = 'nao_aplicavel',
      portal_proximo_retry_em = NULL,
      atualizado_em = NOW()
  WHERE id = p_pedido_id
    AND status NOT IN ('disparado', 'disparado_simulado', 'concluido_recebido')
    AND COALESCE(status_envio_portal, 'nao_aplicavel') NOT IN (
          'enviando_portal', 'enviado_portal', 'sucesso_portal',
          'aceito_portal_sem_protocolo', 'indeterminado_requer_conciliacao')
  RETURNING id INTO v_id;

  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'ok', 'pedido_id', p_pedido_id);
  END IF;

  -- 0 linhas. A DECISÃO já foi tomada pelo predicado — esta leitura só MONTA A MENSAGEM.
  SELECT status, status_envio_portal, horario_disparo_real, omie_pedido_compra_id
    INTO v_status, v_portal, v_disparo, v_omie
    FROM pedido_compra_sugerido WHERE id = p_pedido_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'pedido não encontrado');
  END IF;

  IF v_status IN ('disparado', 'concluido_recebido') THEN
    RETURN jsonb_build_object('error', 'pedido já foi disparado em ' || COALESCE(v_disparo::text, '(sem carimbo)'));
  END IF;

  -- `disparado_simulado` tem mensagem PRÓPRIA porque a intuição do operador é o inimigo aqui:
  -- "simulado" soa como "não aconteceu", e é justamente o contrário. Reaproveitar a mensagem
  -- acima ("já foi disparado") seria correto e inútil — quem lê iria discordar dela e procurar
  -- outro caminho. A mensagem tem de dizer o que o nome do status esconde.
  IF v_status = 'disparado_simulado' THEN
    RETURN jsonb_build_object('error',
      'pedido em dry-run ("disparado_simulado") em ' || COALESCE(v_disparo::text, '(sem carimbo)') ||
      ' — apesar do nome, o pedido de compra FOI criado no Omie' ||
      CASE WHEN v_omie IS NOT NULL THEN ' (PO ' || v_omie || ')' ELSE '' END ||
      '. Cancele junto ao fornecedor primeiro e depois use corrigir_cancelamento_pos_disparo(), que exige evidência e deixa trilha.');
  END IF;

  IF COALESCE(v_portal, 'nao_aplicavel') IN (
       'enviando_portal', 'enviado_portal', 'sucesso_portal',
       'aceito_portal_sem_protocolo', 'indeterminado_requer_conciliacao') THEN
    RETURN jsonb_build_object('error',
      'envio ao portal em ' || v_portal ||
      ' — cancelar agora deixaria o fornecedor com um pedido que aqui consta cancelado. Aguarde o desfecho ou concilie.');
  END IF;

  -- Estado cancelável AGORA mas o UPDATE não pegou ⇒ mudou entre as instruções. Não FABRICAR
  -- motivo: dizer "já está em X" seria mentira quando X é cancelável.
  RETURN jsonb_build_object('error',
    'pedido mudou de estado durante o cancelamento (estado atual: ' || COALESCE(v_status, '(desconhecido)') || ') - tente de novo');
END;
$function$
;
CREATE OR REPLACE FUNCTION private.carimba_autoria()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN NEW; END IF;
  IF TG_TABLE_NAME IN ('cliente_grupos', 'pedidos_programados', 'carteira_coverage') THEN
    NEW.created_by := CASE TG_OP WHEN 'INSERT' THEN v_uid ELSE OLD.created_by END;
  ELSIF TG_TABLE_NAME = 'cliente_grupo_membros' THEN
    -- Mudou o vínculo, quem mudou confirma; o resto (observação, vigência) não troca quem confirmou.
    IF TG_OP = 'INSERT' OR (NEW.grupo_id, NEW.documento, NEW.relation_type)
         IS DISTINCT FROM (OLD.grupo_id, OLD.documento, OLD.relation_type) THEN
      NEW.confirmed_by := v_uid;
      NEW.confirmed_at := now();
    ELSE
      NEW.confirmed_by := OLD.confirmed_by;
      NEW.confirmed_at := OLD.confirmed_at;
    END IF;
  ELSIF TG_TABLE_NAME = 'acoes_execucoes' THEN
    IF TG_OP = 'INSERT' THEN
      NEW.executado_por_nome := (SELECT p.name FROM public.profiles p WHERE p.user_id = NEW.executado_por LIMIT 1);
    ELSE
      NEW.acao := OLD.acao;
      NEW.origem := OLD.origem;
      NEW.executado_por := OLD.executado_por;
      NEW.executado_por_nome := OLD.executado_por_nome;
      NEW.iniciado_em := OLD.iniciado_em;
    END IF;
  END IF;
  RETURN NEW;
END
$function$
;
