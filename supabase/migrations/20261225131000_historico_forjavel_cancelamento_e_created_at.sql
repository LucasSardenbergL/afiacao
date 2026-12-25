-- Duas correções de histórico forjável (avisos do scanner f579f2dc3481a0ca, ea4ada55237374db_20656882 e ea4ada55237374db_6718a205).
--
-- 1. public.cancelar_pedido_sugerido: o UPDATE não excluía status = 'cancelado_humano'. Cancelar de novo um pedido já cancelado
--    trocava autor, data e motivo do primeiro cancelamento. Agora o segundo cancelamento não grava nada e devolve
--    'pedido já estava cancelado por <quem> em <quando> — nada foi alterado'. O primeiro cancelamento e os outros vetos não mudam.
-- 2. private.carimba_autoria: quem escreve logado mandava o created_at que quisesse. Agora, em cliente_grupos,
--    cliente_grupo_membros, pedidos_programados e carteira_coverage, o INSERT recebe now() e o UPDATE mantém o valor antigo.
--    Escrita sem usuário (service_role, cron) continua como estava. acoes_execucoes não tem created_at e não muda.
--    Limite: carteira_coverage só tem este trigger no UPDATE, então o created_at do INSERT dela segue vindo do cliente.
--
-- Limites do item 1 (revisão adversarial, 2026-12-25), fora desta migration:
--   a) a trava é da RPC. Quem tem cap_compras_escrever ainda consegue UPDATE direto em pedido_compra_sugerido (policy
--      staff_pedido_compra_sugerido_update) e trocar cancelado_por/cancelado_em. Fechar isso pede trigger na tabela.
--   b) pedido em 'cancelado', 'expirado_sem_aprovacao' ou 'split_em_filhos' continua aceitando o cancelamento humano pela RPC
--      (vira cancelado_humano). Já era assim; a tela não chega lá.
--
-- Medido em prod (psql-ro, 2026-12-25): 71 pedidos em cancelado_humano; nenhuma tela escreve created_at nessas 4 tabelas.
-- Prova: db/test-historico-forjavel-cancelamento-created-at.sh. Molde TRAVA → PRE anti-deriva → CREATE → PÓS;
-- predecessor = md5 do corpo vivo na PROD. Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

DO $trava$
BEGIN
  IF to_regprocedure('public.cancelar_pedido_sugerido(bigint,text,text)') IS NOT NULL THEN
    ALTER FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) VOLATILE;
  END IF;
  IF to_regprocedure('private.carimba_autoria()') IS NOT NULL THEN
    ALTER FUNCTION private.carimba_autoria() SECURITY DEFINER;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_can text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.cancelar_pedido_sugerido(bigint,text,text)'));
  v_car text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('private.carimba_autoria()'));
BEGIN
  IF v_can IS NULL OR v_can NOT IN ('8f49cbaf46816002731601c2121e5e4b', '6d4ef95b20095a5571a07ee751932d64') THEN
    RAISE EXCEPTION 'PRE: cancelar_pedido_sugerido viva nao e a revisada (md5 %)', COALESCE(v_can, 'ausente');
  END IF;
  IF v_car IS NULL OR v_car NOT IN ('063917ef940cfd121be5fdd67018200b', '54330e8483cc284998678de072b66ee1') THEN
    RAISE EXCEPTION 'PRE: carimba_autoria viva nao e a revisada (md5 %)', COALESCE(v_car, 'ausente');
  END IF;
END
$pre$;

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
  v_canc_por text;
  v_canc_em  timestamptz;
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
    AND status NOT IN ('disparado', 'disparado_simulado', 'concluido_recebido', 'cancelado_humano')
    AND COALESCE(status_envio_portal, 'nao_aplicavel') NOT IN (
          'enviando_portal', 'enviado_portal', 'sucesso_portal',
          'aceito_portal_sem_protocolo', 'indeterminado_requer_conciliacao')
  RETURNING id INTO v_id;

  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'ok', 'pedido_id', p_pedido_id);
  END IF;

  -- 0 linhas. A DECISÃO já foi tomada pelo predicado — esta leitura só MONTA A MENSAGEM.
  SELECT status, status_envio_portal, horario_disparo_real, omie_pedido_compra_id, cancelado_por, cancelado_em
    INTO v_status, v_portal, v_disparo, v_omie, v_canc_por, v_canc_em
    FROM pedido_compra_sugerido WHERE id = p_pedido_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'pedido não encontrado');
  END IF;

  -- Cancelar de novo não reescreve quem cancelou, quando nem por quê: o primeiro cancelamento é o registro.
  IF v_status = 'cancelado_humano' THEN
    RETURN jsonb_build_object('error',
      'pedido já estava cancelado' ||
      COALESCE(' por ' || NULLIF(btrim(v_canc_por), ''), '') ||
      COALESCE(' em ' || to_char(v_canc_em AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI'), '') ||
      ' — nada foi alterado');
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
$function$;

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
  -- Data de criação é do servidor: quem escreve logado não escolhe no INSERT nem troca no UPDATE.
  IF TG_TABLE_NAME IN ('cliente_grupos', 'cliente_grupo_membros', 'pedidos_programados', 'carteira_coverage') THEN
    NEW.created_at := CASE TG_OP WHEN 'INSERT' THEN now() ELSE OLD.created_at END;
  END IF;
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
$function$;

DO $post$
DECLARE
  f_can regprocedure := to_regprocedure('public.cancelar_pedido_sugerido(bigint,text,text)');
  f_car regprocedure := to_regprocedure('private.carimba_autoria()');
  v_src text;
  r record;
BEGIN
  IF f_can IS NULL OR f_car IS NULL THEN RAISE EXCEPTION 'POS: funcao ausente'; END IF;

  v_src := (SELECT prosrc FROM pg_proc WHERE oid = f_can);
  IF position('''concluido_recebido'', ''cancelado_humano'')' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS: cancelar_pedido_sugerido ainda regrava pedido ja cancelado - autor, data e motivo seguem forjaveis';
  END IF;
  IF (SELECT prosecdef FROM pg_proc WHERE oid = f_can) THEN
    RAISE EXCEPTION 'POS: cancelar_pedido_sugerido virou SECURITY DEFINER - quem pode cancelar deixaria de ser decidido pela RLS';
  END IF;
  IF has_function_privilege('anon', f_can, 'EXECUTE') THEN RAISE EXCEPTION 'POS: anon executa cancelar_pedido_sugerido'; END IF;
  IF NOT has_function_privilege('authenticated', f_can, 'EXECUTE') OR NOT has_function_privilege('service_role', f_can, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: authenticated e service_role precisam executar cancelar_pedido_sugerido';
  END IF;

  v_src := (SELECT prosrc FROM pg_proc WHERE oid = f_car);
  IF position('NEW.created_at := CASE TG_OP WHEN ''INSERT'' THEN now() ELSE OLD.created_at END' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS: carimba_autoria nao prende created_at - a data de criacao segue forjavel';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = f_car) THEN RAISE EXCEPTION 'POS: carimba_autoria deixou de ser SECURITY DEFINER'; END IF;
  IF (SELECT proconfig FROM pg_proc WHERE oid = f_car) IS DISTINCT FROM ARRAY['search_path=""'] THEN
    RAISE EXCEPTION 'POS: carimba_autoria com search_path diferente de vazio';
  END IF;
  IF has_function_privilege('anon', f_car, 'EXECUTE') OR has_function_privilege('authenticated', f_car, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/authenticated executam carimba_autoria diretamente';
  END IF;
  -- As 4 tabelas presas precisam TER a coluna (a função é late-bound: sem a coluna, toda escrita logada nelas quebraria)
  -- e o trigger ligado no UPDATE.
  FOR r IN SELECT t FROM unnest(ARRAY['cliente_grupos', 'cliente_grupo_membros', 'pedidos_programados', 'carteira_coverage']) t LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('public.' || r.t) AND attname = 'created_at'
                     AND NOT attisdropped AND atttypid = 'timestamptz'::regtype) THEN
      RAISE EXCEPTION 'POS: public.% sem created_at timestamptz - carimba_autoria quebraria a escrita nela', r.t;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.' || r.t) AND tgfoid = f_car
                     AND NOT tgisinternal AND tgenabled <> 'D' AND (tgtype & 16) = 16) THEN
      RAISE EXCEPTION 'POS: public.% sem o trigger carimba_autoria ativo no UPDATE', r.t;
    END IF;
  END LOOP;
END
$post$;
