-- ============================================================
-- Agente de pedido por WhatsApp: a leitura da fila (tela /vendas/pedidos-whatsapp, modo sombra, só leitura)
-- Fatia F1.8 do plano docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md (spec §6.6, §6.2, §6.3).
--
-- Duas funções SECURITY DEFINER com portão de equipe (42501):
--   · agente_pedido_fila(p_dias)   → tudo que a tela mostra, numa tupla só (sem o corte de 1.000 linhas do PostgREST);
--   · agente_pedido_fila_vista()   → um evento 'fila_aberta' por abertura: é o sensor de uso.
-- Nenhuma escreve em pedido, e nada aqui leva ao Omie. O telefone sai só com os 4 últimos dígitos, e nunca há documento.
-- O texto da mensagem é conteúdo do cliente e sai inteiro: ler a mensagem é o propósito da tela.
--
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-agente-pedido-fila.sh.
-- ============================================================

DO $pre$
BEGIN
  IF to_regclass('private.agente_pedido_mensagem_pendente') IS NULL OR to_regprocedure('public.has_role(uuid, public.app_role)') IS NULL THEN
    RAISE EXCEPTION 'PRE_AGENTE_FILA_FALHOU: falta a F1.2 ou has_role';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION private.agente_pedido_exige_equipe()
RETURNS uuid
LANGUAGE plpgsql STABLE SET search_path = ''
AS $fn$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL OR NOT COALESCE(public.has_role(v_uid, 'employee'::public.app_role)
                                   OR public.has_role(v_uid, 'master'::public.app_role), false) THEN
    RAISE EXCEPTION 'agente_pedido: so a equipe' USING ERRCODE = '42501';
  END IF;
  RETURN v_uid;
END
$fn$;

CREATE OR REPLACE FUNCTION public.agente_pedido_fila(p_dias integer DEFAULT 2)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
  v_cfg public.agente_pedido_config%ROWTYPE;
  v_desde timestamptz;
BEGIN
  PERFORM private.agente_pedido_exige_equipe();
  IF p_dias IS NULL OR p_dias NOT BETWEEN 1 AND 30 THEN
    RAISE EXCEPTION 'agente_pedido_fila: p_dias de 1 a 30' USING ERRCODE = '22023';
  END IF;
  v_desde := now() - make_interval(days => p_dias);
  SELECT * INTO v_cfg FROM public.agente_pedido_config;  -- sem linha: desligado, com os prazos padrão

  RETURN (
    WITH base AS (  -- o período, mais tudo que ainda não fechou, de qualquer idade
      SELECT e.*, right(regexp_replace(e.telefone_chave, '\D', '', 'g'), 4) AS final,
             -- 'nao_pedido' que recebeu mensagem nova está sendo relido: volta à fila até a leitura sair. Com motivo, a
             -- releitura falhou e o veredito é o de ANTES da mensagem nova: fica na fila, senão um pedido some calado
             e.resultado IS NOT DISTINCT FROM 'nao_pedido' AND e.motivo IS NULL AND e.estado IN ('processada', 'fechada') AS nao_pedido
        FROM public.agente_pedido_entrada e
       WHERE e.estado <> 'fechada' OR e.primeira_mensagem_em >= v_desde
    ), fila AS (
      SELECT * FROM base WHERE resultado IS DISTINCT FROM 'antiga' AND NOT nao_pedido
    ), pagina AS (
      SELECT * FROM fila ORDER BY (estado = 'fechada'), primeira_mensagem_em DESC, id LIMIT 200
    ), nome AS (  -- um nome por cliente, sem o CPF/CNPJ que a razão social de MEI carrega
      SELECT DISTINCT ON (p.user_id) p.user_id,
             NULLIF(btrim(regexp_replace(COALESCE(NULLIF(btrim(p.razao_social), ''), p.name), '[0-9][0-9./-]{6,}[0-9]', '', 'g')), '') AS nome
        FROM public.profiles p
       WHERE p.user_id IN (SELECT b.cliente_user_id FROM base b)
       ORDER BY p.user_id, (NULLIF(btrim(p.razao_social), '') IS NULL), p.razao_social COLLATE "C", p.name COLLATE "C"
    )
    SELECT jsonb_build_object(
      'config', jsonb_build_object('ativo', COALESCE(v_cfg.ativo, false), 'modo', COALESCE(v_cfg.modo, 'sombra')),
      'total', (SELECT count(*) FROM fila),
      'entradas', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', e.id, 'estado', e.estado, 'resultado', e.resultado, 'motivo', e.motivo,
          'primeira_mensagem_em', e.primeira_mensagem_em, 'ultima_mensagem_em', e.ultima_mensagem_em,
          'telefone_final', e.final,
          -- contato salvo como número é telefone, não nome
          'contato_nome', CASE WHEN length(regexp_replace(COALESCE(e.contato_nome, ''), '\D', '', 'g')) < 8 THEN e.contato_nome END,
          'cliente', CASE WHEN e.cliente_user_id IS NOT NULL THEN
            jsonb_build_object('nome', n.nome, 'origem', e.cliente_origem, 'escolhido_em', e.cliente_escolhido_em) END,
          'mensagens', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('id', m.id, 'type', m.type, 'body', m.body, 'transcript', m.transcript,
                                                'tem_midia', m.media_id IS NOT NULL OR m.media_url IS NOT NULL, 'em', m.created_at)
                             ORDER BY m.created_at, m.id)
              FROM public.agente_pedido_mensagem_destino d JOIN public.whatsapp_messages m ON m.id = d.message_id
             WHERE d.entrada_id = e.id), '[]'::jsonb),
          'rascunhos', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('empresa', r.empresa, 'estado', r.estado, 'linhas', COALESCE((
                     SELECT jsonb_agg(jsonb_build_object('id', l.id, 'tipo', l.tipo, 'codigo', COALESCE(pr.codigo, s.omie_codigo_servico::text),
                                                         'descricao', COALESCE(pr.descricao, s.descricao), 'trecho', l.trecho_original,
                                                         'quantidade', l.quantidade, 'quantidade_sugerida', l.quantidade_sugerida,
                                                         'pendencia', l.pendencia) ORDER BY l.ordem)
                       FROM public.agente_pedido_linha l
                       LEFT JOIN public.omie_products pr ON pr.id = l.product_id
                       LEFT JOIN public.omie_servicos s ON s.id = l.servico_id
                      WHERE l.rascunho_id = r.id AND l.versao = e.versao), '[]'::jsonb))
                   ORDER BY array_position(ARRAY['oben', 'colacor', 'colacor_sc'], r.empresa))
              FROM public.agente_pedido_rascunho r WHERE r.entrada_id = e.id), '[]'::jsonb),
          'sem_empresa', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('id', l.id, 'trecho', l.trecho_original, 'quantidade', l.quantidade,
                                                'quantidade_sugerida', l.quantidade_sugerida, 'pendencia', l.pendencia,
                                                'candidatos', COALESCE((
                       SELECT jsonb_agg(jsonb_build_object('empresa', c.account, 'codigo', c.codigo, 'descricao', c.descricao)
                                        ORDER BY c.codigo, c.account, c.id)
                         FROM public.omie_products c WHERE c.id = ANY (l.candidatos)), '[]'::jsonb)) ORDER BY l.ordem)
              FROM public.agente_pedido_linha l
             WHERE l.entrada_id = e.id AND l.versao = e.versao AND l.rascunho_id IS NULL), '[]'::jsonb))
          ORDER BY (e.estado = 'fechada'), e.primeira_mensagem_em DESC, e.id)
          FROM pagina e LEFT JOIN nome n ON n.user_id = e.cliente_user_id), '[]'::jsonb),
      -- o mesmo prazo da sentinela: mensagem recém-chegada ainda não é atraso
      'sem_destino', (SELECT count(*) FROM private.agente_pedido_mensagem_pendente p
                       WHERE p.created_at < now() - make_interval(mins => COALESCE(v_cfg.sentinela_min, 15))),
      'paradas', (SELECT count(*) FROM base b WHERE b.estado IN ('coletando', 'processando')
                     AND b.rodada_desde < now() - make_interval(mins => COALESCE(v_cfg.sentinela_min, 15),
                                                                secs => COALESCE(v_cfg.silencio_inicial_seg, 180))),
      'nao_pedido_de_cliente', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('id', b.id, 'cliente', n.nome, 'telefone_final', b.final, 'em', b.primeira_mensagem_em,
                                            'texto', (SELECT CASE WHEN length(x.t) > 300 THEN left(x.t, 300) || '…' ELSE x.t END FROM (
                                                      SELECT string_agg(COALESCE(m.transcript, m.body), ' / ' ORDER BY m.created_at, m.id) AS t
                                                        FROM public.agente_pedido_mensagem_destino d JOIN public.whatsapp_messages m ON m.id = d.message_id
                                                       WHERE d.entrada_id = b.id) x)) ORDER BY b.primeira_mensagem_em DESC, b.id)
          FROM (SELECT * FROM base WHERE nao_pedido AND cliente_user_id IS NOT NULL ORDER BY primeira_mensagem_em DESC, id LIMIT 200) b
          LEFT JOIN nome n ON n.user_id = b.cliente_user_id), '[]'::jsonb),
      'nao_pedido_de_cliente_total', (SELECT count(*) FROM base WHERE nao_pedido AND cliente_user_id IS NOT NULL),
      'nao_pedido_sem_cliente', (SELECT count(*) FROM base WHERE nao_pedido AND cliente_user_id IS NULL),
      'antigas', (SELECT jsonb_build_object('total', count(*), 'por_telefone', COALESCE(
                           (jsonb_agg(jsonb_build_object('telefone_final', a.final, 'cliente', a.nome, 'mensagens', a.n)
                                      ORDER BY a.ultima DESC, a.telefone_chave)), '[]'::jsonb))
                    FROM (SELECT b.telefone_chave, b.final, max(n.nome) AS nome, sum(b.mensagens_seq) AS n, max(b.ultima_mensagem_em) AS ultima
                            FROM base b LEFT JOIN nome n ON n.user_id = b.cliente_user_id
                           WHERE b.resultado = 'antiga' GROUP BY b.telefone_chave, b.final) a),
      -- chegou num intervalo em que o agente estava desligado DEPOIS de já ter sido ligado; ninguém vai ler
      'nao_lidas_enquanto_desligado', (
        SELECT count(*) FROM public.whatsapp_messages m
         WHERE m.direction = 'in' AND m.created_at >= v_desde
           AND (SELECT NOT h.ativo FROM public.agente_pedido_config_historico h WHERE h.em <= m.created_at ORDER BY h.em DESC, h.id DESC LIMIT 1)
           AND NOT EXISTS (SELECT 1 FROM public.agente_pedido_mensagem_destino d WHERE d.message_id = m.id))
    )
  );
END
$fn$;
COMMENT ON FUNCTION public.agente_pedido_fila(integer) IS
  'Fila do agente de pedido (modo sombra), só leitura e só equipe. Telefone só com os 4 últimos dígitos; nunca documento.';

CREATE OR REPLACE FUNCTION public.agente_pedido_fila_vista()
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
BEGIN
  INSERT INTO public.agente_pedido_evento (tipo, ator) VALUES ('fila_aberta', private.agente_pedido_exige_equipe()::text);
END
$fn$;
COMMENT ON FUNCTION public.agente_pedido_fila_vista() IS 'Sensor de uso da fila: um evento por abertura, com quem abriu.';

REVOKE ALL ON FUNCTION private.agente_pedido_exige_equipe() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.agente_pedido_fila(integer)   FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.agente_pedido_fila_vista()    FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agente_pedido_fila(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.agente_pedido_fila_vista()  TO authenticated;

DO $pos$
DECLARE r record;
BEGIN
  FOR r IN SELECT x.f, to_regprocedure(x.f) AS oid, x.app FROM (VALUES
             ('public.agente_pedido_fila(integer)', true), ('public.agente_pedido_fila_vista()', true),
             ('private.agente_pedido_exige_equipe()', false)) x(f, app) LOOP
    IF r.oid IS NULL THEN RAISE EXCEPTION 'POS_AGENTE_FILA_FALHOU: % não existe', r.f; END IF;
    IF has_function_privilege('anon', r.oid, 'EXECUTE') OR has_function_privilege('authenticated', r.oid, 'EXECUTE') IS DISTINCT FROM r.app THEN
      RAISE EXCEPTION 'POS_AGENTE_FILA_FALHOU: EXECUTE errado em %', r.f;
    END IF;
    IF (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = r.oid) IS DISTINCT FROM r.app THEN
      RAISE EXCEPTION 'POS_AGENTE_FILA_FALHOU: SECURITY errado em %', r.f;
    END IF;
  END LOOP;
  -- sem usuário na sessão, o portão tem de recusar
  BEGIN
    PERFORM set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
    PERFORM public.agente_pedido_fila(2);
    RAISE EXCEPTION 'POS_AGENTE_FILA_FALHOU: a fila abriu sem usuário' USING ERRCODE = 'P0001';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'POS_AGENTE_FILA_OK';
END
$pos$;
