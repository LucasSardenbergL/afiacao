-- ============================================================================
-- Scanner Lovable, lote 8 (2026-12-22): o banco passa a negar o que a tela já nega
-- ============================================================================
-- Decisões do founder (2026-12-22): compras é só do MASTER (aprovar, disparar, conciliar, cancelar, alterar);
-- a lista da Caça é de quem abre a tela da Caça; o destino do pedido programado é só do MASTER.
--
--   1. pedido_compra_sugerido: INSERT/UPDATE/DELETE por private.cap_compras_escrever. Antes era staff, e um
--      employee punha status='aprovado_aguardando_disparo' por PATCH, pulando aprovar_pedido_sugerido (master).
--      SELECT continua de staff.
--   2. corrigir_cancelamento_pos_disparo, pedido_compra_split, sayerlack_aceitar_portal: SECURITY DEFINER com
--      gate de staff; o gate passa a master. O resto do corpo é o de produção, byte a byte.
--   3. v_caca_candidatos / v_caca_compradores: gate private.cap_caca_ler, espelho do RequireCaca. service_role
--      segue (cost-compute e omie-analytics-sync leem v_caca_compradores).
--   4. pedidos_programados_config: staff lê, master escreve.
--   5. standard_processes: employee só insere rascunho ou em revisão, em nome próprio e sem revisor (idem no UPDATE).
--   6. get_data_health.freshness_basis e get_carteira_saude.last_error só para quem vê o diagnóstico completo.
--   7. v_cron_jobs_status / v_cron_jobs_falhas: sem grant de API (nada no app lê).
--
-- SEM envelope BEGIN/COMMIT: a transação é do `bun run db:aplicar`.
-- get_data_health parte do corpo da 20261222231500 (PR #4771), que tem de estar aplicada antes: a PRE cobra.
-- Nada é dropado.
-- ============================================================================

SET LOCAL lock_timeout = '5s';

-- ─── TRAVA: antes de ler o corpo vivo, segura cada objeto que a PRE guarda e este arquivo recria ───
DO $trava$
BEGIN
  IF to_regprocedure('public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)') IS NOT NULL THEN
    ALTER FUNCTION public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text) VOLATILE;
  END IF;
  IF to_regprocedure('public.pedido_compra_split(bigint,integer)') IS NOT NULL THEN
    ALTER FUNCTION public.pedido_compra_split(bigint,integer) VOLATILE;
  END IF;
  IF to_regprocedure('public.sayerlack_aceitar_portal(bigint,bigint,text)') IS NOT NULL THEN
    ALTER FUNCTION public.sayerlack_aceitar_portal(bigint,bigint,text) VOLATILE;
  END IF;
  IF to_regprocedure('public.get_data_health()') IS NOT NULL THEN
    ALTER FUNCTION public.get_data_health() STABLE;
  END IF;
  IF to_regprocedure('public.get_carteira_saude()') IS NOT NULL THEN
    ALTER FUNCTION public.get_carteira_saude() VOLATILE;
  END IF;
  IF to_regclass('public.v_caca_candidatos') IS NOT NULL THEN
    ALTER VIEW public.v_caca_candidatos SET (security_invoker = on);
  END IF;
  IF to_regclass('public.v_caca_compradores') IS NOT NULL THEN
    ALTER VIEW public.v_caca_compradores SET (security_invoker = on);
  END IF;
END
$trava$;

-- ─── PRE: o corpo vivo é o predecessor revisado (produção, 2026-12-22) ou já é este ───
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, x.vivo, x.predecessor, x.este
      FROM (VALUES
        ('corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)')),
         '8ba90ff53e8b61d7af3f9b138e9a573a', '88f59e91896243080c126038d2382548'),
        ('pedido_compra_split(bigint,integer)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.pedido_compra_split(bigint,integer)')),
         'e1a72573ce8f9e2780aec6bea7f8a6af', 'c63b848867f0c5c3eccfd63723da846c'),
        ('sayerlack_aceitar_portal(bigint,bigint,text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.sayerlack_aceitar_portal(bigint,bigint,text)')),
         'bab7a30ecad9ab71301925422125c039', '0e5d1bbd9598a203b1423a99105c91e0'),
        ('get_data_health()',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_data_health()')),
         '22b0b93af5c087b313fff94ded4da88f', '3ff3203a52883e26d1e9af956efbd742'),
        ('get_carteira_saude()',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_carteira_saude()')),
         '06739db517fc7efaa19018605b66fe69', '49cf7f107e58400892b95996e47765ff'),
        ('v_caca_candidatos',
         (SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.v_caca_candidatos')),
         'e780ac28e7fa55c9f8493bc7b94f4ce9', '8f76233d2f489d413558062ff4c75c0f'),
        ('v_caca_compradores',
         (SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.v_caca_compradores')),
         'f989aa8a27acb9dec76a7034a0aa057f', 'f238cb176680d8958143e23f397b6d5e')
      ) AS x(alvo, vivo, predecessor, este)
  LOOP
    IF r.vivo IS NULL OR r.vivo NOT IN (r.predecessor, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o predecessor revisado nem este', r.alvo, r.vivo;
    END IF;
  END LOOP;
END
$pre$;

-- ─── 1. pedido_compra_sugerido: escrita só de quem tem a capacidade de compras ───
ALTER POLICY staff_pedido_compra_sugerido_insert ON public.pedido_compra_sugerido
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_pedido_compra_sugerido_update ON public.pedido_compra_sugerido
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))))
  WITH CHECK ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));
ALTER POLICY staff_pedido_compra_sugerido_delete ON public.pedido_compra_sugerido
  USING ((SELECT private.cap_compras_escrever((SELECT auth.uid()))));

-- ─── 2. RPCs SECURITY DEFINER de compras: gate de staff → master ───
CREATE OR REPLACE FUNCTION public.corrigir_cancelamento_pos_disparo(p_pedido_id bigint, p_usuario text, p_motivo text, p_evidencia text, p_justificativa text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_uid      uuid := auth.uid();
  v_agora    timestamptz := now();
  v_evid     text := btrim(COALESCE(p_evidencia, ''));
  v_ant      text;
  v_omie     text;
  v_valor    numeric;
BEGIN
  -- GATE. SECURITY DEFINER bypassa RLS ⇒ a autorização tem de ser explícita, na fronteira.
  -- A FORMA importa tanto quanto a semântica. `NOT COALESCE(gate(), false)` — o que estava aqui —
  -- é fail-CLOSED e mesmo assim REPROVA no `authz:check`: o matcher só aceita a negação como
  -- CABEÇA da condição, e ali o `false` é argumento (limite declarado em lib/authz-contract.ts).
  -- Esta forma casa o ramo `NOT ( … )` do matcher E mantém o fail-closed, com o COALESCE movido
  -- para DENTRO de cada parcela: sem ele, um ramo NULL faria `NOT (NULL)` ser NULL, o IF não
  -- dispararia e o gate falharia ABERTO — que é o defeito que o COALESCE existia para impedir.
  -- Um gate que a fronteira do CI não enxerga é um gate que ninguém defende na próxima edição.
  IF NOT (
       COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)
       OR COALESCE(auth.role() = 'service_role', false)
     ) THEN
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-FORBIDDEN] apenas o master corrige cancelamento pos-disparo'
      USING ERRCODE = '42501';
  END IF;

  -- Validação ANTES de qualquer escrita. Depois da primeira, toda falha teria de ser RAISE
  -- (o PostgREST commita a transação que termina sem erro SQL — lição do #2231); aqui ainda
  -- não escrevemos nada, e mesmo assim usamos RAISE para que a recusa seja indistinguível de
  -- um abort — nunca um `{error}` que uma via distraída leia como sucesso.
  IF p_motivo IS NULL OR p_motivo NOT IN
       ('cancelado_junto_ao_fornecedor', 'po_excluido_no_omie', 'duplicidade_operacional') THEN
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-MOTIVO] motivo invalido: % (esperado cancelado_junto_ao_fornecedor | po_excluido_no_omie | duplicidade_operacional)',
      COALESCE(p_motivo, '(nulo)') USING ERRCODE = 'P0001';
  END IF;

  IF length(v_evid) < 4 THEN
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-EVIDENCIA] evidencia obrigatoria: informe o protocolo do fornecedor, o numero do chamado ou o id do PO excluido no Omie (minimo 4 caracteres, veio %)',
      length(v_evid) USING ERRCODE = 'P0001';
  END IF;

  IF p_usuario IS NULL OR btrim(p_usuario) = '' THEN
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-USUARIO] usuario obrigatorio' USING ERRCODE = 'P0001';
  END IF;

  -- LOCK antes de qualquer escrita. Preciso do status ANTERIOR para a trilha, e `RETURNING` só
  -- devolve os valores NOVOS (PG17 não tem `RETURNING OLD.*`). Ler antes SEM lock recriaria
  -- exatamente o TOCTOU da 20260905224959. `FOR NO KEY UPDATE` — não `FOR SHARE`, que faria dois
  -- corretores adquirirem o lock juntos e deadlockarem na promoção (achado Codex no #2231).
  SELECT status, omie_pedido_compra_id, valor_total
    INTO v_ant, v_omie, v_valor
    FROM public.pedido_compra_sugerido
   WHERE id = p_pedido_id
     FOR NO KEY UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-AUSENTE] pedido % nao encontrado', p_pedido_id
      USING ERRCODE = 'P0001';
  END IF;

  -- ALLOWLIST, não denylist (lição do #2231): esta RPC existe SÓ para o caso pós-disparo. Pedido
  -- em qualquer outro estado tem a porta normal (`cancelar_pedido_sugerido`) — esta não é atalho
  -- para ela, e deixar passar aqui seria abrir um segundo caminho sem o guard daquela.
  IF v_ant NOT IN ('disparado', 'disparado_simulado', 'concluido_recebido') THEN
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-ESTADO] pedido % esta em "%" — a correcao pos-disparo so se aplica a disparado/disparado_simulado/concluido_recebido. Use cancelar_pedido_sugerido().',
      p_pedido_id, v_ant USING ERRCODE = 'P0001';
  END IF;

  -- Abre a porta para ESTE pedido e só para ele. `is_local => true` ⇒ morre no fim da transação
  -- mesmo se algo abaixo lançar.
  PERFORM set_config('app.correcao_cancelamento_pos_disparo', p_pedido_id::text, true);

  UPDATE public.pedido_compra_sugerido
     SET status                             = 'cancelado_humano',
         cancelado_por                      = p_usuario,
         cancelado_em                       = v_agora,
         justificativa_cancelamento         = p_justificativa,
         cancelamento_pos_disparo_motivo    = p_motivo,
         cancelamento_pos_disparo_evidencia = v_evid,
         cancelamento_pos_disparo_por       = p_usuario,
         cancelamento_pos_disparo_em        = v_agora,
         status_envio_portal                = 'nao_aplicavel',  -- mesma higiene do portal da RPC normal
         portal_proximo_retry_em            = NULL,
         atualizado_em                      = v_agora
   WHERE id = p_pedido_id
     AND status IN ('disparado', 'disparado_simulado', 'concluido_recebido');  -- redundante sob o lock; barato e fail-closed

  IF NOT FOUND THEN
    -- Sob o lock isto é inalcançável. Se acontecer, algo mudou a linha sem respeitar o lock:
    -- abortar é a única resposta honesta — jamais devolver "ok" sobre zero linhas (#2231).
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-ZERO-LINHAS] o UPDATE do pedido % nao pegou nenhuma linha sob lock', p_pedido_id
      USING ERRCODE = 'P0001';
  END IF;

  -- Fecha a porta ANTES da trilha: nada depois deste ponto precisa dela, e uma função futura que
  -- chame esta e siga escrevendo não herda a autorização.
  PERFORM set_config('app.correcao_cancelamento_pos_disparo', '', true);

  -- A trilha. Mesma transação: se o INSERT falhar, o cancelamento não acontece. Sem trilha,
  -- sem correção — é essa a diferença entre esta porta e o SQL na mão que ela substitui.
  INSERT INTO public.reposicao_cancelamento_pos_disparo_audit
    (pedido_id, status_anterior, status_novo, motivo, evidencia, justificativa,
     omie_pedido_compra_id, valor_total, executado_por, executado_por_uid, executado_em)
  VALUES
    (p_pedido_id, v_ant, 'cancelado_humano', p_motivo, v_evid, p_justificativa,
     v_omie, v_valor, p_usuario, v_uid, v_agora);

  RETURN jsonb_build_object(
    'status', 'ok',
    'pedido_id', p_pedido_id,
    'status_anterior', v_ant,
    'omie_pedido_compra_id', v_omie,
    'motivo', p_motivo
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.pedido_compra_split(p_pedido_id bigint, p_chunk_size integer DEFAULT 4)
 RETURNS TABLE(filho_id bigint, lote integer, total integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_status        text;
  v_split_parent  bigint;
  v_selo_pai      text;
  v_portal_pai    text;
  v_itens_total   integer;
  v_total_chunks  integer;
  v_chunk_idx     integer;
  v_filho_id      bigint;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.has_role(auth.uid(), 'master'::app_role) THEN
      RAISE EXCEPTION 'Acesso negado: só o master divide pedido de compra' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF p_chunk_size < 1 THEN
    RAISE EXCEPTION 'chunk_size deve ser >= 1';
  END IF;

  SELECT status, split_parent_id, aprovacao_selo, COALESCE(status_envio_portal, 'nao_aplicavel')
    INTO v_status, v_split_parent, v_selo_pai, v_portal_pai
    FROM public.pedido_compra_sugerido WHERE id = p_pedido_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pedido % não encontrado', p_pedido_id;
  END IF;
  IF v_status <> 'aprovado_aguardando_disparo' THEN
    RAISE EXCEPTION 'Pedido % com status=% não pode ser dividido (esperado: aprovado_aguardando_disparo)', p_pedido_id, v_status;
  END IF;
  IF v_split_parent IS NOT NULL THEN
    RAISE EXCEPTION 'Pedido % já é filho de um split (parent=%)', p_pedido_id, v_split_parent;
  END IF;

  -- P0-1 (challenge Codex): o lock do pai serializa as transações, mas sem LER o status do
  -- PORTAL o predicado fica incompleto. Sequência que duplicava pedido no fornecedor:
  --   claim marca `enviando_portal` (NÃO mexe no status principal) → a edge lê os itens em
  --   memória → o split pega o lock DEPOIS, vê só `aprovado_aguardando_disparo`, move os itens e
  --   cria filhos aprovados → a edge envia o PAI com o payload que tinha → os filhos também
  --   ficam elegíveis ⇒ PO do pai + POs dos filhos.
  -- Fail-closed: só divide quem NUNCA tocou o portal.
  IF v_portal_pai <> 'nao_aplicavel' THEN
    RAISE EXCEPTION 'Pedido % está em status_envio_portal=% — dividir agora pode duplicar o pedido no fornecedor',
      p_pedido_id, v_portal_pai USING ERRCODE = 'SA009';
  END IF;

  -- P1-3 (challenge Codex): `v_selo_pai IS NOT NULL` provava que o pai FOI selado um dia, não que
  -- ele continua íntegro. Como a M1 ainda não tem o trigger de trava, uma edição posterior pode
  -- ter invalidado o pai — e o split abençoaria o estado alterado gerando selos VÁLIDOS para os
  -- filhos. Reusar snapshot exige o selo do pai BATENDO agora.
  IF v_selo_pai IS NOT NULL AND v_selo_pai IS DISTINCT FROM public.reposicao_selo_itens(p_pedido_id) THEN
    RAISE EXCEPTION 'Pedido % foi alterado depois de aprovado (selo não confere) — cancele e aguarde o ciclo',
      p_pedido_id USING ERRCODE = 'SA010';
  END IF;

  SELECT count(*) INTO v_itens_total FROM public.pedido_compra_item WHERE pedido_id = p_pedido_id;
  IF v_itens_total <= p_chunk_size THEN
    RETURN;
  END IF;

  -- Mover item de pedido SELADO é escrita em coluna selada: o split é o único
  -- caminho legítimo. O GUC só é honrado para postgres/service_role (M2).
  PERFORM set_config('reposicao.selo_bypass', 'on', true);

  v_total_chunks := ceil(v_itens_total::numeric / p_chunk_size)::integer;
  FOR v_chunk_idx IN 1..v_total_chunks LOOP
    INSERT INTO public.pedido_compra_sugerido (
      empresa, fornecedor_nome, grupo_codigo, data_ciclo,
      horario_geracao, horario_corte_planejado,
      valor_total, num_skus,
      status,
      condicao_pagamento_codigo, condicao_pagamento_descricao,
      num_parcelas, dias_parcelas, condicao_origem,
      aprovado_em, aprovado_por,
      criado_em, atualizado_em,
      split_parent_id, split_lote, split_total
    )
    SELECT
      p.empresa, p.fornecedor_nome, p.grupo_codigo, p.data_ciclo,
      p.horario_geracao, p.horario_corte_planejado,
      0, 0,
      'pendente_aprovacao',
      p.condicao_pagamento_codigo, p.condicao_pagamento_descricao,
      p.num_parcelas, p.dias_parcelas, p.condicao_origem,
      p.aprovado_em, p.aprovado_por,
      now(), now(),
      p_pedido_id, v_chunk_idx, v_total_chunks
    FROM public.pedido_compra_sugerido p
    WHERE p.id = p_pedido_id
    RETURNING id INTO v_filho_id;

    WITH lote_ids AS (
      SELECT id FROM public.pedido_compra_item
       WHERE pedido_id = p_pedido_id
       ORDER BY id
       LIMIT p_chunk_size
    )
    UPDATE public.pedido_compra_item pci
       SET pedido_id = v_filho_id
      FROM lote_ids
     WHERE pci.id = lote_ids.id;

    UPDATE public.pedido_compra_sugerido f
       SET num_skus = (SELECT count(*) FROM public.pedido_compra_item WHERE pedido_id = f.id),
           valor_total = COALESCE(
             (SELECT sum(COALESCE(valor_linha, qtde_final * preco_unitario, 0))
                FROM public.pedido_compra_item WHERE pedido_id = f.id), 0)
     WHERE f.id = v_filho_id;

    PERFORM public.reposicao_selar_pedido(v_filho_id, v_selo_pai IS NOT NULL);

    UPDATE public.pedido_compra_sugerido
       SET status = 'aprovado_aguardando_disparo', atualizado_em = now()
     WHERE id = v_filho_id;

    filho_id := v_filho_id;
    lote := v_chunk_idx;
    total := v_total_chunks;
    RETURN NEXT;
  END LOOP;

  UPDATE public.pedido_compra_sugerido SET
    status = 'split_em_filhos',
    status_envio_portal = 'nao_aplicavel',
    split_total = v_total_chunks,
    atualizado_em = now()
  WHERE id = p_pedido_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.sayerlack_aceitar_portal(p_pedido_id bigint, p_divergencia_id bigint, p_justificativa text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_ator        uuid := auth.uid();
  v_just        text := btrim(COALESCE(p_justificativa, ''));
  r             public.pedido_compra_sugerido%ROWTYPE;
  d             public.sayerlack_portal_divergencia%ROWTYPE;
  v_leitura     jsonb;
  v_total       numeric;
  v_n           integer;
  v_po_espelho  text;
  v_sem_depara  text;
  v_fracionados text;
  v_fornecedor  text;
  v_n_fornec    integer;
  v_cond_codigo text;
  v_cond_desc   text;
  v_cond_parc   integer;
  v_antes       jsonb;
  v_depois      jsonb;
  v_payload     jsonb;
  v_atualizados integer;
  v_conf        jsonb;
  v_exec        uuid;
BEGIN
  -- Gate na fronteira: master pelo JWT (identidade REAL; a lente "Ver como" não muda auth.uid()).
  IF v_ator IS NULL OR NOT public.has_role(v_ator, 'master'::app_role) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = '[ACEITAR-STAFF] só o master aceita o pedido do portal';
  END IF;
  IF p_pedido_id IS NULL OR p_divergencia_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = '[ACEITAR-ENTRADA] pedido e divergência são obrigatórios';
  END IF;
  IF length(v_just) < 10 OR length(v_just) > 1000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = '[ACEITAR-JUSTIFICATIVA] justificativa de 10 a 1000 caracteres';
  END IF;

  -- 1. Pedido sob a trava e as recusas de negócio.
  SELECT * INTO r FROM public.pedido_compra_sugerido WHERE id = p_pedido_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'pedido_nao_encontrado');
  END IF;
  IF r.empresa IS DISTINCT FROM 'OBEN' OR btrim(COALESCE(r.portal_protocolo, '')) = '' THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'sem_protocolo_do_portal');
  END IF;
  IF NULLIF(NULLIF(btrim(COALESCE(r.omie_pedido_compra_id, '')), ''), '0') IS NOT NULL
     OR r.omie_pedido_compra_numero IS NOT NULL THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'tem_po');
  END IF;
  IF r.status IS NULL OR r.status NOT IN ('aprovado_aguardando_disparo', 'falha_envio') THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'status_nao_aceitavel', 'status', r.status);
  END IF;
  IF r.status_envio_portal IS DISTINCT FROM 'sucesso_portal' THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'portal_nao_confirmado', 'status_envio_portal', r.status_envio_portal);
  END IF;
  -- Claim aberto, de QUALQUER idade: uma tentativa pode ter criado o AFI-<id> no Omie com a resposta perdida — e com
  -- o pedido ANTIGO. Quem resolve é a conciliação por consulta do disparador; reescrever aqui arriscaria o 2º PO.
  IF r.disparo_claim_em IS NOT NULL THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'disparo_pendente', 'pendente_desde', r.disparo_claim_em);
  END IF;
  -- Situação do portal: só Aberto (1) ou Suspenso (5), lida DESTE protocolo. Ausente ≠ aberto.
  IF r.portal_situacao_codigo IS NULL OR r.portal_situacao_codigo NOT IN ('1', '5')
     OR r.portal_situacao_protocolo IS DISTINCT FROM r.portal_protocolo THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'situacao_nao_aceitavel', 'situacao', r.portal_situacao_codigo);
  END IF;
  IF r.portal_divergencia_aberta_id IS NULL THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'sem_divergencia');
  END IF;
  -- O humano só aceita o diff que VIU: substituída por uma leitura mais nova, a tela tem de recarregar.
  IF r.portal_divergencia_aberta_id IS DISTINCT FROM p_divergencia_id THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'divergencia_mudou',
                              'divergencia_aberta_id', r.portal_divergencia_aberta_id);
  END IF;
  -- PO vivo no espelho do Omie (Codex c): o AFI-<id> do app ou o protocolo como token do contrato (split '/' + btrim,
  -- a gramática da varredura). Soltar o gate com ele deixaria o cron criar o 2º PO. Quem resolve: a vinculação (7.1)
  -- ou a conciliação. Limite: a defasagem do sync do espelho (a mesma do IP006 e do encerrar).
  SELECT string_agg(COALESCE(t.numero_pedido, '?'), ', ') INTO v_po_espelho
    FROM public.purchase_orders_tracking t
   WHERE t.empresa::text = 'OBEN'
     AND t.status::text IS DISTINCT FROM 'CANCELADO'
     AND (btrim(COALESCE(t.omie_codigo_integracao, '')) = 'AFI-' || r.id
          OR EXISTS (SELECT 1 FROM unnest(string_to_array(t.numero_contrato_fornecedor, '/')) AS c(n)
                      WHERE btrim(c.n) = btrim(r.portal_protocolo)));
  IF v_po_espelho IS NOT NULL THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'po_no_espelho', 'po_numero', v_po_espelho);
  END IF;

  -- 2. A divergência sob a trava: aberta, deste pedido, a do gate. Fora disso o gate e a tabela discordam.
  SELECT * INTO d FROM public.sayerlack_portal_divergencia WHERE id = p_divergencia_id FOR UPDATE;
  -- Já aceita, gate mantido até a releitura (Codex código P1): não há o que aceitar de novo — falta reler o portal.
  IF FOUND AND d.pedido_id = r.id AND d.resolucao = 'aceito_portal' THEN
    RETURN jsonb_build_object('aceito', false, 'motivo', 'aguardando_releitura', 'divergencia_id', d.id);
  END IF;
  IF NOT FOUND OR d.pedido_id IS DISTINCT FROM r.id OR d.resolvida_em IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = '[ACEITAR-CORRIDA] a divergência mudou durante o aceite';
  END IF;
  v_leitura := d.leitura;

  -- 3. A leitura vira itens pelo MESMO caminho da importação (sayerlack_importar_pedido_portal), com os mesmos códigos.
  IF jsonb_typeof(v_leitura->'itens') IS DISTINCT FROM 'array' OR jsonb_array_length(v_leitura->'itens') = 0
     OR jsonb_typeof(v_leitura->'valor_total') IS DISTINCT FROM 'number'
     OR jsonb_typeof(v_leitura->'condicao') IS DISTINCT FROM 'string'
     OR EXISTS (
       SELECT 1 FROM jsonb_array_elements(v_leitura->'itens') e
        WHERE jsonb_typeof(e) IS DISTINCT FROM 'object'
           OR jsonb_typeof(e->'sku_portal') IS DISTINCT FROM 'string'
           OR btrim(e->>'sku_portal') = ''
           OR CASE WHEN jsonb_typeof(e->'qtde_portal') = 'number' THEN (e->>'qtde_portal')::numeric <= 0 ELSE true END
           OR CASE WHEN jsonb_typeof(e->'valor_mercadoria') = 'number' THEN (e->>'valor_mercadoria')::numeric <= 0 ELSE true END) THEN
    RAISE EXCEPTION 'aceitar_portal: a leitura da divergência % não tem itens com qtde e valor > 0', d.id USING ERRCODE = 'IP001';
  END IF;
  v_total := (v_leitura->>'valor_total')::numeric;
  IF NOT (v_total > 0) THEN
    RAISE EXCEPTION 'aceitar_portal: valor_total da leitura ≤ 0' USING ERRCODE = 'IP001';
  END IF;
  v_n := jsonb_array_length(v_leitura->'itens');
  IF (SELECT count(DISTINCT upper(btrim(e->>'sku_portal'))) FROM jsonb_array_elements(v_leitura->'itens') e) <> v_n THEN
    RAISE EXCEPTION 'aceitar_portal: SKU repetido na leitura do portal' USING ERRCODE = 'IP005';
  END IF;
  -- IP007 — condição pela MESMA função (de-para do founder primeiro; B13 sem "(C)", "30 DIAS" → T54 moram lá).
  SELECT c.codigo, c.descricao, c.num_parcelas INTO v_cond_codigo, v_cond_desc, v_cond_parc
    FROM public.sayerlack_condicao_portal_para_omie(v_leitura->>'condicao') c;

  CREATE TEMP TABLE IF NOT EXISTS _aceitar_portal_itens (
    ordem int, sku_portal text, qtde_portal numeric, valor_mercadoria numeric,
    n_map int, sku_omie text, fornecedor_nome text, fator numeric, qtde_omie numeric, descricao text
  ) ON COMMIT DROP;
  TRUNCATE _aceitar_portal_itens;
  INSERT INTO _aceitar_portal_itens (ordem, sku_portal, qtde_portal, valor_mercadoria, n_map, sku_omie, fornecedor_nome, fator)
  SELECT e.ord::int,
         upper(btrim(e.val->>'sku_portal')),
         (e.val->>'qtde_portal')::numeric,
         (e.val->>'valor_mercadoria')::numeric,
         (SELECT count(*) FROM public.sku_fornecedor_externo x
           WHERE x.empresa = 'OBEN' AND x.ativo AND upper(btrim(x.sku_portal)) = upper(btrim(e.val->>'sku_portal'))),
         (SELECT min(x.sku_omie) FROM public.sku_fornecedor_externo x
           WHERE x.empresa = 'OBEN' AND x.ativo AND upper(btrim(x.sku_portal)) = upper(btrim(e.val->>'sku_portal'))),
         (SELECT min(x.fornecedor_nome) FROM public.sku_fornecedor_externo x
           WHERE x.empresa = 'OBEN' AND x.ativo AND upper(btrim(x.sku_portal)) = upper(btrim(e.val->>'sku_portal'))),
         (SELECT min(x.fator_conversao) FROM public.sku_fornecedor_externo x
           WHERE x.empresa = 'OBEN' AND x.ativo AND upper(btrim(x.sku_portal)) = upper(btrim(e.val->>'sku_portal')))
    FROM jsonb_array_elements(v_leitura->'itens') WITH ORDINALITY AS e(val, ord);

  SELECT string_agg(sku_portal || CASE WHEN n_map > 1 THEN ' (ambíguo: ' || n_map || ' SKUs Omie)' ELSE '' END, ', ' ORDER BY ordem)
    INTO v_sem_depara FROM _aceitar_portal_itens WHERE n_map <> 1;
  IF v_sem_depara IS NOT NULL THEN
    RAISE EXCEPTION 'aceitar_portal: sem de-para ativo no app para: %', v_sem_depara USING ERRCODE = 'IP002';
  END IF;
  SELECT count(DISTINCT fornecedor_nome), min(fornecedor_nome) INTO v_n_fornec, v_fornecedor FROM _aceitar_portal_itens;
  IF v_n_fornec <> 1 OR v_fornecedor IS NULL OR v_fornecedor !~* 'sayerlack' THEN
    RAISE EXCEPTION 'aceitar_portal: de-para aponta fornecedor(es) inesperado(s): %',
      (SELECT string_agg(DISTINCT coalesce(fornecedor_nome, 'null'), ', ') FROM _aceitar_portal_itens) USING ERRCODE = 'IP004';
  END IF;
  -- IP003 — fator = unidades do PORTAL por unidade do Omie ⇒ qtde_omie = qtde_portal ÷ fator, INTEIRA.
  UPDATE _aceitar_portal_itens SET qtde_omie = CASE WHEN fator > 0 THEN qtde_portal / fator END WHERE qtde_omie IS NULL;
  SELECT string_agg(sku_portal || ' (' || trim_scale(qtde_portal) || ' ÷ fator ' || coalesce(trim_scale(fator)::text, 'null') || ')', ', ' ORDER BY ordem)
    INTO v_fracionados FROM _aceitar_portal_itens
   WHERE qtde_omie IS NULL OR NOT (qtde_omie > 0) OR qtde_omie <> trunc(qtde_omie);
  IF v_fracionados IS NOT NULL THEN
    RAISE EXCEPTION 'aceitar_portal: quantidade não vira inteira no Omie: %', v_fracionados USING ERRCODE = 'IP003';
  END IF;
  UPDATE _aceitar_portal_itens t
     SET descricao = (SELECT p.descricao FROM public.omie_products p
                       WHERE p.account = 'oben' AND p.omie_codigo_produto::text = t.sku_omie LIMIT 1)
   WHERE t.descricao IS NULL;

  -- 4. ANTES (cabeçalho + itens inteiros), para a trilha.
  v_antes := jsonb_build_object(
    'cabecalho', jsonb_build_object(
      'valor_total', r.valor_total, 'num_skus', r.num_skus,
      'condicao_pagamento_codigo', r.condicao_pagamento_codigo, 'condicao_pagamento_descricao', r.condicao_pagamento_descricao,
      'num_parcelas', r.num_parcelas, 'condicao_origem', r.condicao_origem, 'condicao_portal_lida', r.condicao_portal_lida,
      'valor_total_portal_provado', r.valor_total_portal_provado),
    'itens', (SELECT COALESCE(jsonb_agg(to_jsonb(i) ORDER BY i.id), '[]'::jsonb)
                FROM public.pedido_compra_item i WHERE i.pedido_id = r.id));

  -- 5. Itens: sai o pedido antigo, entra o do portal. Do item antigo do MESMO SKU Omie herda só o retrato de estoque
  --    do motor (o porquê da compra); preço, promoção e IPI são do portal e da prova de custo — o que era do preço
  --    antigo (desconto, economia) fica nulo, nunca herdado como se valesse para o preço novo.
  CREATE TEMP TABLE IF NOT EXISTS _aceitar_portal_antigos ON COMMIT DROP AS
    SELECT * FROM public.pedido_compra_item WITH NO DATA;
  TRUNCATE _aceitar_portal_antigos;
  INSERT INTO _aceitar_portal_antigos SELECT * FROM public.pedido_compra_item WHERE pedido_id = r.id;
  DELETE FROM public.pedido_compra_item WHERE pedido_id = r.id;
  INSERT INTO public.pedido_compra_item (
    pedido_id, sku_codigo_omie, sku_descricao, qtde_sugerida, qtde_final, preco_unitario, valor_linha,
    sku_portal_aprovado, fator_portal_aprovado,
    estoque_atual, ponto_pedido, estoque_maximo, primeira_compra, estoque_fisico, estoque_a_caminho,
    estoque_comprometido, qtde_sem_teto, teto_cobertura_aplicado, fator_embalagem_portal
  )
  SELECT r.id, t.sku_omie, coalesce(t.descricao, a.sku_descricao, t.sku_portal), coalesce(a.qtde_sugerida, t.qtde_omie),
         t.qtde_omie, t.valor_mercadoria / t.qtde_omie, t.valor_mercadoria, t.sku_portal, t.fator,
         a.estoque_atual, a.ponto_pedido, a.estoque_maximo, a.primeira_compra, a.estoque_fisico, a.estoque_a_caminho,
         a.estoque_comprometido, a.qtde_sem_teto, coalesce(a.teto_cobertura_aplicado, false), a.fator_embalagem_portal
    FROM _aceitar_portal_itens t
    LEFT JOIN LATERAL (SELECT * FROM _aceitar_portal_antigos o WHERE btrim(o.sku_codigo_omie) = t.sku_omie
                        ORDER BY o.id LIMIT 1) a ON true
   ORDER BY t.ordem;

  -- 6. Cabeçalho (o valor_total é provisório: a prova de custo regrava com o IPI). O WHERE repete as guardas: sob o
  --    FOR UPDATE é impossível falhar; se falhar, nada fica meio feito.
  UPDATE public.pedido_compra_sugerido
     SET valor_total = (SELECT sum(valor_mercadoria) FROM _aceitar_portal_itens),
         num_skus = v_n,
         condicao_pagamento_codigo = v_cond_codigo,
         condicao_pagamento_descricao = v_cond_desc,
         num_parcelas = v_cond_parc,
         condicao_origem = 'portal_sayerlack',
         condicao_portal_lida = btrim(v_leitura->>'condicao'),
         atualizado_em = now()
   WHERE id = r.id
     AND status = r.status
     AND disparo_claim_em IS NULL
     AND portal_divergencia_aberta_id = d.id
     AND NULLIF(NULLIF(btrim(COALESCE(omie_pedido_compra_id, '')), ''), '0') IS NULL;
  GET DIAGNOSTICS v_atualizados = ROW_COUNT;
  IF v_atualizados <> 1 THEN
    RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = '[ACEITAR-CORRIDA] o pedido mudou durante o aceite';
  END IF;

  -- 7. O custo pela MESMA prova da importação: IPI do payload = a conta da RPC de custo sobre a alíquota de
  --    `sayerlack_ipi_itens`; a prova EXTERNA é o total cobrado pelo portal na leitura aceita. Alíquota ausente vira 0
  --    só no payload — a RPC de custo recusa antes (CP006) e nada é gravado.
  SELECT jsonb_agg(jsonb_build_object(
           'item_id', i.id, 'qtde_final', i.qtde_final, 'valor_mercadoria', i.valor_linha,
           'valor_ipi', round(round(i.valor_linha, 2) * coalesce(x.aliquota_pct, 0) / 100, 2)) ORDER BY i.id)
    INTO v_payload
    FROM public.pedido_compra_item i
    LEFT JOIN public.sayerlack_ipi_itens(r.id) x ON x.item_id = i.id
   WHERE i.pedido_id = r.id;
  v_atualizados := public.sayerlack_aplicar_custo_portal(r.id, v_payload, v_total);
  IF v_atualizados IS DISTINCT FROM v_n THEN
    RAISE EXCEPTION 'aceitar_portal: custo aplicado em % de % itens — nada gravado', v_atualizados, v_n USING ERRCODE = 'IP001';
  END IF;

  -- 8. A porta única: prova que os itens batem com a leitura, grava o retrato v+1, fecha a divergência, solta o gate.
  PERFORM set_config('app.sayerlack_aceitar_portal', r.id || ':' || d.id || ':' || v_ator, true);
  v_conf := public.sayerlack_conferir_portal(r.id, v_leitura, d.evidencia_id, 'aceito_portal');
  PERFORM set_config('app.sayerlack_aceitar_portal', '', true);
  IF v_conf->>'aceito' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'aceitar_portal: a porta não aceitou (%)', left(v_conf::text, 300) USING ERRCODE = 'AP009';
  END IF;

  -- 9. DEPOIS + trilha, na MESMA transação.
  SELECT jsonb_build_object(
           'cabecalho', jsonb_build_object(
             'valor_total', p.valor_total, 'num_skus', p.num_skus,
             'condicao_pagamento_codigo', p.condicao_pagamento_codigo, 'condicao_pagamento_descricao', p.condicao_pagamento_descricao,
             'num_parcelas', p.num_parcelas, 'condicao_origem', p.condicao_origem, 'condicao_portal_lida', p.condicao_portal_lida,
             'valor_total_portal_provado', p.valor_total_portal_provado),
           'itens', (SELECT COALESCE(jsonb_agg(to_jsonb(i) ORDER BY i.id), '[]'::jsonb)
                       FROM public.pedido_compra_item i WHERE i.pedido_id = r.id))
    INTO v_depois FROM public.pedido_compra_sugerido p WHERE p.id = r.id;

  INSERT INTO public.acoes_execucoes (acao, origem, executado_por, iniciado_em, finalizado_em, status, detalhes)
  VALUES ('sayerlack_aceitar_portal', 'manual', v_ator, now(), now(), 'sucesso',
          jsonb_build_object(
            'pedido_id', r.id, 'protocolo', r.portal_protocolo, 'divergencia_id', d.id, 'evidencia_id', d.evidencia_id,
            'justificativa', v_just, 'diferencas', d.diferencas, 'leitura_lido_de', d.lido_de,
            'leitura_lido_ate', GREATEST(d.lido_ate, d.ultima_lido_ate), 'retrato_versao_antes', d.retrato_versao,
            'retrato_versao', (v_conf->>'retrato_versao')::int, 'situacao_portal', r.portal_situacao_codigo,
            'antes', v_antes, 'depois', v_depois))
  RETURNING id INTO v_exec;

  RETURN jsonb_build_object('aceito', true, 'motivo', 'aceito', 'pedido_id', r.id, 'protocolo', r.portal_protocolo,
                            'divergencia_id', d.id, 'retrato_versao', (v_conf->>'retrato_versao')::int,
                            'valor_total', (v_depois->'cabecalho'->>'valor_total')::numeric, 'execucao_id', v_exec);
END;
$function$;

-- ─── 3. Caça: capability espelho do RequireCaca (master, ou employee com papel hunter/master/super_admin) ───
CREATE OR REPLACE FUNCTION private.cap_caca_ler(_uid uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(
    _uid IS NOT NULL
    AND (
      public.has_role(_uid, 'master'::public.app_role)
      OR (
        public.has_role(_uid, 'employee'::public.app_role)
        AND EXISTS (
          SELECT 1 FROM public.commercial_roles cr
           WHERE cr.user_id = _uid
             AND cr.commercial_role IN ('hunter','master','super_admin')
        )
      )
    ), false);
$function$;
REVOKE ALL ON FUNCTION private.cap_caca_ler(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.cap_caca_ler(uuid) TO authenticated, service_role;

CREATE OR REPLACE VIEW public.v_caca_candidatos WITH (security_invoker = on) AS
 WITH cli AS (
         SELECT p.user_id,
            p.name,
            k.phone,
            p.cnae,
                CASE
                    WHEN length(
                    CASE
                        WHEN COALESCE(k.document, ''::text) ~ '[A-Za-z]'::text THEN normalizar_documento(COALESCE(k.document, ''::text))
                        ELSE regexp_replace(COALESCE(k.document, ''::text), '\D'::text, ''::text, 'g'::text)
                    END) = ANY (ARRAY[11, 14]) THEN
                    CASE
                        WHEN COALESCE(k.document, ''::text) ~ '[A-Za-z]'::text THEN normalizar_documento(COALESCE(k.document, ''::text))
                        ELSE regexp_replace(COALESCE(k.document, ''::text), '\D'::text, ''::text, 'g'::text)
                    END
                    WHEN length(
                    CASE
                        WHEN COALESCE(k.cnpj, ''::text) ~ '[A-Za-z]'::text THEN normalizar_documento(COALESCE(k.cnpj, ''::text))
                        ELSE regexp_replace(COALESCE(k.cnpj, ''::text), '\D'::text, ''::text, 'g'::text)
                    END) = ANY (ARRAY[11, 14]) THEN
                    CASE
                        WHEN COALESCE(k.cnpj, ''::text) ~ '[A-Za-z]'::text THEN normalizar_documento(COALESCE(k.cnpj, ''::text))
                        ELSE regexp_replace(COALESCE(k.cnpj, ''::text), '\D'::text, ''::text, 'g'::text)
                    END
                    ELSE NULL::text
                END AS documento
           FROM profiles p
             JOIN private.v_perfil_chaves_internas k ON k.user_id = p.user_id
          WHERE COALESCE(p.is_employee, false) = false
            AND (CURRENT_USER = 'service_role'::name OR ( SELECT private.cap_caca_ler(( SELECT auth.uid() AS uid)) AS cap_caca_ler))
        ), cli_valid AS (
         SELECT DISTINCT ON (cli.user_id) cli.user_id,
            cli.documento,
            cli.name,
            cli.phone,
            cli.cnae
           FROM cli
          WHERE cli.documento IS NOT NULL
          ORDER BY cli.user_id, cli.documento
        ), cli_doc AS (
         SELECT DISTINCT ON (cli_valid.documento) cli_valid.documento,
            cli_valid.user_id,
            cli_valid.name,
            cli_valid.phone,
            cli_valid.cnae
           FROM cli_valid
          ORDER BY cli_valid.documento, cli_valid.user_id
        ), so_ok AS (
         SELECT so.id,
            so.account,
            so.total,
            so.order_date_kpi AS dt,
            cv.documento
           FROM sales_orders so
             JOIN cli_valid cv ON cv.user_id = so.customer_user_id
          WHERE (so.status <> ALL (ARRAY['cancelado'::text, 'rascunho'::text, 'pendente'::text, 'orcamento'::text])) AND so.deleted_at IS NULL AND so.order_date_kpi IS NOT NULL AND (so.account = ANY (ARRAY['oben'::text, 'colacor'::text]))
        ), ativ AS (
         SELECT so_ok.documento,
            so_ok.account,
            max(so_ok.dt) >= ((now() AT TIME ZONE 'America/Sao_Paulo'::text) - '6 mons'::interval)::date AS ativo_6m
           FROM so_ok
          GROUP BY so_ok.documento, so_ok.account
        ), contas_ativas AS MATERIALIZED (
         SELECT ativ.documento,
            COALESCE(array_agg(ativ.account) FILTER (WHERE ativ.ativo_6m), ARRAY[]::text[]) AS contas
           FROM ativ
          GROUP BY ativ.documento
        ), grupo AS MATERIALIZED (
         SELECT so_ok.documento,
            max(so_ok.dt) AS ultima_grupo,
            sum(so_ok.total) AS volume_grupo,
            count(*) AS pedidos_grupo
           FROM so_ok
          GROUP BY so_ok.documento
        ), oi_dedup AS (
         SELECT DISTINCT ON (oi.sales_order_id, oi.omie_codigo_produto) oi.sales_order_id,
            oi.product_id
           FROM order_items oi
          ORDER BY oi.sales_order_id, oi.omie_codigo_produto, oi.id
        ), fam_grupo AS MATERIALIZED (
         SELECT s.documento,
            array_agg(DISTINCT op.familia) FILTER (WHERE op.familia IS NOT NULL AND op.familia <> ''::text) AS familias
           FROM so_ok s
             JOIN oi_dedup d ON d.sales_order_id = s.id
             JOIN omie_products op ON op.id = d.product_id AND op.account = s.account
          GROUP BY s.documento
        ), cid AS MATERIALIZED (
         SELECT DISTINCT ON (addresses.user_id) addresses.user_id,
            (addresses.city || '-'::text) || addresses.state AS cidade_uf
           FROM addresses
          WHERE COALESCE(addresses.city, ''::text) <> ''::text AND COALESCE(addresses.state, ''::text) <> ''::text
          ORDER BY addresses.user_id, addresses.is_default DESC NULLS LAST, addresses.created_at DESC NULLS LAST
        ), optout_doc AS MATERIALIZED (
         SELECT DISTINCT cv.documento
           FROM whatsapp_conversations wc
             JOIN cli_valid cv ON cv.user_id = wc.customer_user_id
          WHERE wc.opt_in_status = 'opt_out'::text
        UNION
         SELECT DISTINCT cv.documento
           FROM whatsapp_conversations wc
             JOIN cli_valid cv ON "right"(regexp_replace(COALESCE(cv.phone, ''::text), '\D'::text, ''::text, 'g'::text), 11) = "right"(regexp_replace(COALESCE(wc.phone_e164, wc.phone_key, ''::text), '\D'::text, ''::text, 'g'::text), 11)
          WHERE wc.opt_in_status = 'opt_out'::text AND length(regexp_replace(COALESCE(cv.phone, ''::text), '\D'::text, ''::text, 'g'::text)) >= 10
        ), alvos AS (
         SELECT unnest(ARRAY['oben'::text, 'colacor'::text]) AS empresa_alvo
        ), cand AS MATERIALIZED (
         SELECT cd.documento,
            a.empresa_alvo,
            cd.user_id,
            cd.name,
            cd.phone,
            cd.cnae,
            (EXISTS ( SELECT 1
                   FROM unnest(COALESCE(ca.contas, ARRAY[]::text[])) c(conta)
                  WHERE c.conta <> a.empresa_alvo)) AS compra_em_outra_empresa
           FROM cli_doc cd
             CROSS JOIN alvos a
             LEFT JOIN contas_ativas ca ON ca.documento = cd.documento
          WHERE NOT (a.empresa_alvo = ANY (COALESCE(ca.contas, ARRAY[]::text[]))) AND NOT (EXISTS ( SELECT 1
                   FROM optout_doc oo
                  WHERE oo.documento = cd.documento))
        ), contato AS MATERIALIZED (
         SELECT vpc_1.user_id,
            vpc_1.phone,
            vpc_1.contato_visivel
           FROM v_perfil_contato vpc_1
        )
 SELECT cand.documento,
    cand.empresa_alvo,
    cid.cidade_uf,
    cand.cnae AS ramo,
        CASE
            WHEN g.pedidos_grupo > 0 THEN round(g.volume_grupo / g.pedidos_grupo::numeric, 2)
            ELSE NULL::numeric
        END AS ticket_faixa,
    COALESCE(fg.familias, ARRAY[]::text[]) AS familias,
    cand.compra_em_outra_empresa,
        CASE
            WHEN g.ultima_grupo IS NOT NULL THEN (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date - g.ultima_grupo
            ELSE NULL::integer
        END AS ultima_compra_grupo_dias,
    cand.name AS nome,
    vpc.phone AS telefone,
    cand.user_id AS cliente_user_id,
    COALESCE(vpc.contato_visivel, false) AS contato_visivel
   FROM cand
     LEFT JOIN contato vpc ON vpc.user_id = cand.user_id
     LEFT JOIN grupo g ON g.documento = cand.documento
     LEFT JOIN fam_grupo fg ON fg.documento = cand.documento
     LEFT JOIN cid ON cid.user_id = cand.user_id;

CREATE OR REPLACE VIEW public.v_caca_compradores WITH (security_invoker = on) AS
 WITH cli AS (
         SELECT p.user_id,
            p.name,
            k.phone,
            p.cnae,
                CASE
                    WHEN length(
                    CASE
                        WHEN COALESCE(k.document, ''::text) ~ '[A-Za-z]'::text THEN normalizar_documento(COALESCE(k.document, ''::text))
                        ELSE regexp_replace(COALESCE(k.document, ''::text), '\D'::text, ''::text, 'g'::text)
                    END) = ANY (ARRAY[11, 14]) THEN
                    CASE
                        WHEN COALESCE(k.document, ''::text) ~ '[A-Za-z]'::text THEN normalizar_documento(COALESCE(k.document, ''::text))
                        ELSE regexp_replace(COALESCE(k.document, ''::text), '\D'::text, ''::text, 'g'::text)
                    END
                    WHEN length(
                    CASE
                        WHEN COALESCE(k.cnpj, ''::text) ~ '[A-Za-z]'::text THEN normalizar_documento(COALESCE(k.cnpj, ''::text))
                        ELSE regexp_replace(COALESCE(k.cnpj, ''::text), '\D'::text, ''::text, 'g'::text)
                    END) = ANY (ARRAY[11, 14]) THEN
                    CASE
                        WHEN COALESCE(k.cnpj, ''::text) ~ '[A-Za-z]'::text THEN normalizar_documento(COALESCE(k.cnpj, ''::text))
                        ELSE regexp_replace(COALESCE(k.cnpj, ''::text), '\D'::text, ''::text, 'g'::text)
                    END
                    ELSE NULL::text
                END AS documento
           FROM profiles p
             JOIN private.v_perfil_chaves_internas k ON k.user_id = p.user_id
          WHERE COALESCE(p.is_employee, false) = false
            AND (CURRENT_USER = 'service_role'::name OR ( SELECT private.cap_caca_ler(( SELECT auth.uid() AS uid)) AS cap_caca_ler))
        ), cli_valid AS (
         SELECT DISTINCT ON (cli.user_id) cli.user_id,
            cli.documento,
            cli.name,
            cli.phone,
            cli.cnae
           FROM cli
          WHERE cli.documento IS NOT NULL
          ORDER BY cli.user_id, cli.documento
        ), cli_doc AS (
         SELECT DISTINCT ON (cli_valid.documento) cli_valid.documento,
            cli_valid.user_id,
            cli_valid.name,
            cli_valid.phone,
            cli_valid.cnae
           FROM cli_valid
          ORDER BY cli_valid.documento, cli_valid.user_id
        ), so_ok AS (
         SELECT so.id,
            so.account,
            so.total,
            so.order_date_kpi AS dt,
            cv.documento
           FROM sales_orders so
             JOIN cli_valid cv ON cv.user_id = so.customer_user_id
          WHERE (so.status <> ALL (ARRAY['cancelado'::text, 'rascunho'::text, 'pendente'::text, 'orcamento'::text])) AND so.deleted_at IS NULL AND so.order_date_kpi IS NOT NULL AND (so.account = ANY (ARRAY['oben'::text, 'colacor'::text]))
        ), compras AS (
         SELECT so_ok.documento,
            so_ok.account,
            count(*) AS n_pedidos,
            sum(so_ok.total) AS volume,
            max(so_ok.dt) AS ultima
           FROM so_ok
          GROUP BY so_ok.documento, so_ok.account
        ), oi_dedup AS (
         SELECT DISTINCT ON (oi.sales_order_id, oi.omie_codigo_produto) oi.sales_order_id,
            oi.product_id,
            oi.quantity,
            oi.unit_price
           FROM order_items oi
          ORDER BY oi.sales_order_id, oi.omie_codigo_produto, oi.id
        ), itens AS (
         SELECT s.documento,
            s.account,
            d.quantity,
            d.unit_price,
            op.familia,
            COALESCE(
                CASE
                    WHEN pc.custo_producao_status = 'ok'::text THEN pc.custo_producao
                    ELSE NULL::numeric
                END, NULLIF(pc.cmc, 0::numeric)) AS custo_efetivo
           FROM so_ok s
             JOIN oi_dedup d ON d.sales_order_id = s.id
             JOIN omie_products op ON op.id = d.product_id AND op.account = s.account
             LEFT JOIN product_costs pc ON pc.product_id = op.id
        ), fam AS (
         SELECT itens.documento,
            itens.account,
            array_agg(DISTINCT itens.familia) FILTER (WHERE itens.familia IS NOT NULL AND itens.familia <> ''::text) AS familias
           FROM itens
          GROUP BY itens.documento, itens.account
        ), luc AS (
         SELECT itens.documento,
            itens.account,
            sum(itens.quantity * itens.unit_price - itens.quantity * itens.custo_efetivo) FILTER (WHERE itens.custo_efetivo > 0::numeric) AS lucro_com_custo,
            sum(itens.quantity * itens.unit_price) AS receita,
            sum(itens.quantity * itens.unit_price) FILTER (WHERE itens.custo_efetivo > 0::numeric) AS receita_com_custo
           FROM itens
          GROUP BY itens.documento, itens.account
        ), cid AS (
         SELECT DISTINCT ON (addresses.user_id) addresses.user_id,
            (addresses.city || '-'::text) || addresses.state AS cidade_uf
           FROM addresses
          WHERE COALESCE(addresses.city, ''::text) <> ''::text AND COALESCE(addresses.state, ''::text) <> ''::text
          ORDER BY addresses.user_id, addresses.is_default DESC NULLS LAST, addresses.created_at DESC NULLS LAST
        )
 SELECT c.documento,
    c.account AS empresa,
    cid.cidade_uf,
    cd.cnae AS ramo,
        CASE
            WHEN c.n_pedidos > 0 THEN round(c.volume / c.n_pedidos::numeric, 2)
            ELSE NULL::numeric
        END AS ticket_faixa,
    COALESCE(f.familias, ARRAY[]::text[]) AS familias,
    c.volume,
    c.n_pedidos,
    (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date - c.ultima AS recencia_dias,
        CASE
            WHEN l.lucro_com_custo IS NOT NULL THEN round(l.lucro_com_custo, 2)
            ELSE NULL::numeric
        END AS lucro_proxy,
        CASE
            WHEN COALESCE(l.receita, 0::numeric) > 0::numeric THEN round(COALESCE(l.receita_com_custo, 0::numeric) / l.receita, 2)
            ELSE 0::numeric
        END AS lucro_cobertura
   FROM compras c
     JOIN cli_doc cd ON cd.documento = c.documento
     LEFT JOIN fam f ON f.documento = c.documento AND f.account = c.account
     LEFT JOIN luc l ON l.documento = c.documento AND l.account = c.account
     LEFT JOIN cid ON cid.user_id = cd.user_id;

COMMENT ON VIEW public.v_caca_candidatos IS 'Gate por private.cap_caca_ler: fora de service_role, master e hunter devolve ZERO linhas sem erro (inclusive postgres no SQL Editor). Zero aqui não prova ausência de candidatos.';
COMMENT ON VIEW public.v_caca_compradores IS 'Gate por private.cap_caca_ler: fora de service_role, master e hunter devolve ZERO linhas sem erro (inclusive postgres no SQL Editor). Zero aqui não prova ausência de compradores.';

-- ─── 4. pedidos_programados_config: staff lê, master escreve ───
DO $pp$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies WHERE schemaname = 'public'
                  AND tablename = 'pedidos_programados_config' AND policyname = 'pp_config_staff_select') THEN
    CREATE POLICY pp_config_staff_select ON public.pedidos_programados_config
      FOR SELECT TO authenticated
      USING ((SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))
          OR (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)));
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_policies WHERE schemaname = 'public'
              AND tablename = 'pedidos_programados_config' AND policyname = 'pp_config_staff_all') THEN
    ALTER POLICY pp_config_staff_all ON public.pedidos_programados_config RENAME TO pp_config_master_all;
  END IF;
END
$pp$;
ALTER POLICY pp_config_master_all ON public.pedidos_programados_config
  TO authenticated
  USING ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)))
  WITH CHECK ((SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)));

-- ─── 5. standard_processes: publicar é do master; employee insere só o próprio rascunho ───
ALTER POLICY standard_processes_insert_staff ON public.standard_processes
  TO authenticated
  WITH CHECK (
    created_by = (SELECT auth.uid())
    AND (
      (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
      OR (
        (SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))
        AND status IN ('draft', 'in_review')
        AND reviewed_by IS NULL
        AND reviewed_at IS NULL
      )
    )
  );
-- Sem WITH CHECK o UPDATE reusava o USING: o status ficava preso, mas o autor forjava o revisor do próprio rascunho.
ALTER POLICY standard_processes_update_owner_or_master ON public.standard_processes
  TO authenticated
  USING (
    (created_by = (SELECT auth.uid()) AND status IN ('draft', 'in_review'))
    OR (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
  )
  WITH CHECK (
    (created_by = (SELECT auth.uid()) AND status IN ('draft', 'in_review')
      AND reviewed_by IS NULL AND reviewed_at IS NULL)
    OR (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))
  );
REVOKE ALL ON public.standard_processes FROM anon;

-- ─── 6. Nomes internos e erro cru só no diagnóstico completo ───
CREATE OR REPLACE FUNCTION public.get_data_health()
 RETURNS TABLE(source text, domain text, status text, age_seconds bigint, expected_max_age_seconds bigint, freshness_basis text, message text, last_error text, probable_cause text, how_to_fix text, severity text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_full boolean;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Acesso negado: não autenticado' USING ERRCODE = '42501';
  END IF;
  -- Saude de dados e do STAFF: todo consumidor do app ja e de staff (useDataHealth; o badge ainda filtra
  -- master/gestor). Sem este gate, qualquer sessao logada, cliente inclusive, lia via /rpc a message dos
  -- 31 checks, e a de vendas_empurradas_sem_gemeo traz conta e valor (achado Codex C1, 2026-10-05).
  IF NOT (public.has_role(auth.uid(), 'employee'::public.app_role)
          OR public.has_role(auth.uid(), 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'Acesso negado: requer perfil staff' USING ERRCODE = '42501';
  END IF;
  v_full := COALESCE(public.pode_ver_carteira_completa(auth.uid()), false);
  RETURN QUERY
  SELECT c.source, c.domain, c.status,
    c.age_seconds, c.expected_max_age_seconds,
    CASE WHEN v_full THEN c.freshness_basis ELSE NULL END,
    -- Produto sem familia: a message ganha a lista do e-mail do watchdog, numa linha e sem o cabecalho nem o
    -- "veja no painel" (o painel e este). Lista NULL (nada a classificar) deixa a message intacta.
    CASE WHEN c.source = 'vendas_familia_ausente' AND c.status <> 'ok' THEN
      c.message || COALESCE(': ' || replace(regexp_replace(regexp_replace(
        public._vendas_familia_ausente_lista_email(10),
        '^[^\n]*\n', ''), '(\n… e mais [0-9]+ produto\(s\)).*$', '\1'), E'\n', ' '), '')
    ELSE c.message END,
    CASE WHEN v_full THEN c.last_error ELSE NULL END,
    CASE WHEN v_full THEN c.probable_cause ELSE NULL END,
    CASE WHEN v_full THEN c.how_to_fix ELSE NULL END,
    c.severity
  FROM public._data_health_compute() c;
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_carteira_saude()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  uid uuid := auth.uid();
  result jsonb;
BEGIN
  IF uid IS NULL THEN RETURN NULL; END IF;
  IF NOT (has_role(uid, 'master'::app_role) OR has_role(uid, 'employee'::app_role)) THEN
    RETURN NULL;
  END IF;

  SELECT jsonb_build_object(
    'crons', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'jobname', j.jobname,
        'last_status', COALESCE(r.status,
                                CASE WHEN ef.effect_at IS NOT NULL THEN 'succeeded' END),
        'last_run_at', COALESCE(r.start_time, ef.effect_at),
        'age_hours', CASE WHEN COALESCE(r.start_time, ef.effect_at) IS NULL THEN NULL
                          ELSE round(extract(epoch FROM (now() - COALESCE(r.start_time, ef.effect_at))) / 3600.0, 1) END,
        'last_error', CASE WHEN lower(coalesce(r.status, '')) IN ('failed','failure','error')
                                AND COALESCE(public.pode_ver_carteira_completa(uid), false)
                           THEN r.return_message ELSE NULL END
      ) ORDER BY j.jobname)
      FROM cron.job j
      LEFT JOIN LATERAL (
        SELECT d.status, d.start_time, d.return_message
        FROM cron.job_run_details d
        WHERE d.jobid = j.jobid
        ORDER BY d.start_time DESC NULLS LAST
        LIMIT 1
      ) r ON true
      LEFT JOIN LATERAL (
        -- Fallback por EFEITO (só o cron mensal): o purge diário de
        -- job_run_details apaga o run mensal na maior parte do mês; o
        -- snapshot gravado é a verdade de que ele rodou.
        SELECT max(s.created_at) AS effect_at
        FROM public.carteira_positivacao_snapshot s
        WHERE j.jobname = 'carteira-positivacao-snapshot-mensal'
      ) ef ON true
      WHERE j.jobname IN (
        'carteira-rebuild-nightly',
        'scoring-recalc-batch-nightly',
        'visit-score-recalc-batch-nightly',
        'carteira-positivacao-snapshot-mensal'
      )
    ), '[]'::jsonb),
    'sync', (
      SELECT jsonb_build_object(
        'max_last_synced_at', max(last_synced_at),
        'age_hours', CASE WHEN max(last_synced_at) IS NULL THEN NULL
                          ELSE round(extract(epoch FROM (now() - max(last_synced_at))) / 3600.0, 1) END,
        'stale_count', count(*) FILTER (
          WHERE last_synced_at IS NULL OR last_synced_at < now() - interval '48 hours')
      )
      FROM public.carteira_assignments
      WHERE eligible
    ),
    'score_coverage', jsonb_build_object(
      'carteira', (SELECT count(*) FROM public.carteira_assignments WHERE eligible),
      'fcs_clientes', (
        SELECT count(*) FROM public.carteira_assignments ca
        WHERE ca.eligible
          AND EXISTS (SELECT 1 FROM public.farmer_client_scores f WHERE f.customer_user_id = ca.customer_user_id)
      ),
      'cvs_clientes', (
        SELECT count(*) FROM public.carteira_assignments ca
        WHERE ca.eligible
          AND EXISTS (SELECT 1 FROM public.customer_visit_scores c WHERE c.customer_user_id = ca.customer_user_id)
      )
    )
  ) INTO result;

  RETURN result;
END;
$function$;

-- ─── 7. Views de cron fora da API ───
REVOKE ALL ON public.v_cron_jobs_status, public.v_cron_jobs_falhas FROM PUBLIC, anon, authenticated;

-- ─── PÓS: aborta tudo se algo não pegou ───
DO $post$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, x.vivo, x.este
      FROM (VALUES
        ('corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)')),
         '88f59e91896243080c126038d2382548'),
        ('pedido_compra_split(bigint,integer)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.pedido_compra_split(bigint,integer)')),
         'c63b848867f0c5c3eccfd63723da846c'),
        ('sayerlack_aceitar_portal(bigint,bigint,text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.sayerlack_aceitar_portal(bigint,bigint,text)')),
         '0e5d1bbd9598a203b1423a99105c91e0'),
        ('get_data_health()',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_data_health()')),
         '3ff3203a52883e26d1e9af956efbd742'),
        ('get_carteira_saude()',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.get_carteira_saude()')),
         '49cf7f107e58400892b95996e47765ff'),
        ('v_caca_candidatos',
         (SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.v_caca_candidatos')),
         '8f76233d2f489d413558062ff4c75c0f'),
        ('v_caca_compradores',
         (SELECT md5(pg_catalog.pg_get_viewdef(c.oid, true)) FROM pg_catalog.pg_class c WHERE c.oid = to_regclass('public.v_caca_compradores')),
         'f238cb176680d8958143e23f397b6d5e')
      ) AS x(alvo, vivo, este)
  LOOP
    IF r.vivo IS DISTINCT FROM r.este THEN
      RAISE EXCEPTION 'PÓS FALHOU: % ficou com md5 %, esperado %', r.alvo, r.vivo, r.este;
    END IF;
  END LOOP;

  IF (SELECT count(*) FROM pg_catalog.pg_policies
       WHERE schemaname = 'public' AND tablename = 'pedido_compra_sugerido' AND cmd <> 'SELECT'
         AND permissive = 'PERMISSIVE'
         AND COALESCE(qual, with_check) ~ 'cap_compras_escrever'
         AND COALESCE(with_check, qual) ~ 'cap_compras_escrever'
         AND COALESCE(qual, '') || COALESCE(with_check, '') !~ 'employee') <> 3
     OR EXISTS (SELECT 1 FROM pg_catalog.pg_policies
                 WHERE schemaname = 'public' AND tablename = 'pedido_compra_sugerido' AND cmd <> 'SELECT'
                   AND COALESCE(qual, '') || COALESCE(with_check, '') !~ 'cap_compras_escrever') THEN
    RAISE EXCEPTION 'PÓS FALHOU: pedido_compra_sugerido ainda aceita escrita fora de cap_compras_escrever';
  END IF;

  IF EXISTS (SELECT 1 FROM pg_catalog.pg_policies
              WHERE schemaname = 'public' AND tablename = 'pedidos_programados_config' AND cmd <> 'SELECT'
                AND COALESCE(qual, '') || COALESCE(with_check, '') ~ 'employee')
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies
                     WHERE schemaname = 'public' AND tablename = 'pedidos_programados_config' AND cmd = 'SELECT') THEN
    RAISE EXCEPTION 'PÓS FALHOU: pedidos_programados_config fora de staff-lê/master-escreve';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies
                  WHERE schemaname = 'public' AND tablename = 'standard_processes' AND cmd = 'INSERT'
                    AND with_check ~ 'reviewed_by IS NULL' AND with_check ~ 'in_review')
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies
                  WHERE schemaname = 'public' AND tablename = 'standard_processes' AND cmd = 'UPDATE'
                    AND with_check ~ 'reviewed_by IS NULL') THEN
    RAISE EXCEPTION 'PÓS FALHOU: standard_processes ainda aceita publicação sem revisão';
  END IF;

  IF EXISTS (SELECT 1 FROM pg_catalog.pg_class c
              WHERE c.oid IN ('public.v_caca_candidatos'::regclass, 'public.v_caca_compradores'::regclass)
                AND NOT COALESCE(c.reloptions @> ARRAY['security_invoker=on'], false)) THEN
    RAISE EXCEPTION 'PÓS FALHOU: view da Caça perdeu security_invoker';
  END IF;

  IF has_function_privilege('anon', 'private.cap_caca_ler(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'private.cap_caca_ler(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'private.cap_caca_ler(uuid)', 'EXECUTE')
     OR has_table_privilege('anon', 'public.standard_processes', 'SELECT')
     OR has_table_privilege('anon', 'public.v_cron_jobs_status', 'SELECT')
     OR has_table_privilege('authenticated', 'public.v_cron_jobs_status', 'SELECT')
     OR has_table_privilege('anon', 'public.v_cron_jobs_falhas', 'SELECT')
     OR has_table_privilege('authenticated', 'public.v_cron_jobs_falhas', 'SELECT') THEN
    RAISE EXCEPTION 'PÓS FALHOU: ACL divergente do desenho';
  END IF;

  RAISE NOTICE 'LOTE 8 OK: compras, Caça, programados, guias e diagnóstico';
END
$post$;
