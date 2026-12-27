-- Dois registros de cancelamento de pedido de compra sugerido que saíam com dados de acontecimentos diferentes
-- (P1 1 e 2 da revisão retroativa do Codex de 26/12 sobre as migrations 20261225131000 e 20261226030100).
--
-- 1. public.cancelar_pedido_sugerido: pedido em 'cancelado' (cancelamento automático ou legado) ainda aceitava o
--    cancelamento humano. Desde a 20261226030100 o gatilho congela autor e data de pedido já cancelado, então o pedido
--    virava 'cancelado_humano' com o autor e a data do primeiro cancelamento e a justificativa do segundo. Agora todo
--    status cancelad% é tratado como já cancelado: nada é gravado e a RPC devolve 'pedido já estava cancelado por
--    <quem> em <quando> — nada foi alterado'. Pendente, bloqueado, expirado, split e falha de envio seguem canceláveis.
-- 2. public.corrigir_cancelamento_pos_disparo: gravava p_usuario (texto do navegador) em cancelamento_pos_disparo_por e
--    na trilha reposicao_cancelamento_pos_disparo_audit, enquanto o gatilho gravava o e-mail de quem está logado em
--    cancelado_por — e a trilha guardava o nome informado ao lado do uid real. Agora o autor é resolvido uma vez no
--    servidor e usado nos três lugares. Sem usuário (service_role, a edge de varredura) continua valendo p_usuario.
--    A RPC confere o que ficou gravado: se o gatilho carimbou outro autor (e-mail trocado no meio da operação), aborta.
--
-- Fora daqui: UPDATE direto de justificativa_cancelamento e de cancelamento_pos_disparo_por/_em por quem tem
-- cap_compras_escrever (pendência 1 de docs/historico/seg-p2-revisao-retroativa-2512.md), e o campo usuario de
-- pedido_sugerido_evento, que remover_itens_pedido_sugerido ainda grava com o p_usuario do navegador.
--
-- Medido em prod (psql-ro, 2026-12-26): 17 pedidos em 'cancelado', nenhum recancelado depois do gatilho; 2 correções
-- pós-disparo, as duas do servidor e com os três autores iguais; a tela só oferece cancelar em status não cancelado e
-- nenhuma tela chama a correção pós-disparo. Prova: db/test-pedido-sugerido-cancelamento-um-acontecimento.sh.
-- Molde TRAVA → PRE anti-deriva → CREATE → PÓS; predecessor = md5 do corpo vivo na PROD.
-- Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

DO $trava$
BEGIN
  IF to_regprocedure('public.cancelar_pedido_sugerido(bigint,text,text)') IS NOT NULL THEN
    ALTER FUNCTION public.cancelar_pedido_sugerido(bigint,text,text) VOLATILE;
  END IF;
  IF to_regprocedure('public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)') IS NOT NULL THEN
    ALTER FUNCTION public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text) VOLATILE;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_can text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.cancelar_pedido_sugerido(bigint,text,text)'));
  v_cor text := (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)'));
BEGIN
  IF v_can IS NULL OR v_can NOT IN ('6d4ef95b20095a5571a07ee751932d64', '4f3d456e73284c6aedf54c5d4e750887') THEN
    RAISE EXCEPTION 'PRE: cancelar_pedido_sugerido viva nao e a revisada (md5 %)', COALESCE(v_can, 'ausente');
  END IF;
  IF v_cor IS NULL OR v_cor NOT IN ('88f59e91896243080c126038d2382548', 'daa9738de872e99881e7c8b97de4f82b') THEN
    RAISE EXCEPTION 'PRE: corrigir_cancelamento_pos_disparo viva nao e a revisada (md5 %)', COALESCE(v_cor, 'ausente');
  END IF;
  -- A TRAVA acima não mexe em privilégio: quem roda como quem tem de ser o que foi revisado.
  IF (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure('public.cancelar_pedido_sugerido(bigint,text,text)'))
     OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure('public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)')) THEN
    RAISE EXCEPTION 'PRE: SECURITY DEFINER fora do revisado (cancelar e INVOKER, corrigir e DEFINER)';
  END IF;
  -- O gatilho que congela autor e data precisa estar no ar: é com ele que as duas funções combinam o autor.
  IF to_regprocedure('private.pedido_sugerido_carimba_cancelamento()') IS NULL THEN
    RAISE EXCEPTION 'PRE: private.pedido_sugerido_carimba_cancelamento nao existe - aplique a 20261226030100 antes';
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
    AND status NOT IN ('disparado', 'disparado_simulado', 'concluido_recebido')
    AND status NOT LIKE 'cancelad%'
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
  -- Vale para todo cancelad% (o automático 'cancelado' também): o gatilho trg_carimba_cancelamento congela autor e data
  -- de pedido já cancelado, então regravar aqui deixaria a justificativa nova sob o autor e a data antigos.
  IF v_status LIKE 'cancelad%' THEN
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
  v_quem     text;
  v_gravado  text;
  v_pos      text;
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

  -- UM autor para os três registros (cancelado_por, cancelamento_pos_disparo_por e a trilha). Com usuário logado é o
  -- e-mail dele em auth.users (sem e-mail, o id) — a mesma regra do gatilho trg_carimba_cancelamento, que já decide
  -- cancelado_por; p_usuario, que vem do navegador, não é gravado. Sem usuário (service_role) vale o rótulo que o
  -- sistema mandou em p_usuario, como 'sistema:varredura_portal'.
  v_quem := CASE WHEN v_uid IS NULL THEN p_usuario
                 ELSE COALESCE((SELECT NULLIF(btrim(u.email), '') FROM auth.users u WHERE u.id = v_uid), v_uid::text) END;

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
         cancelado_por                      = v_quem,
         cancelado_em                       = v_agora,
         justificativa_cancelamento         = p_justificativa,
         cancelamento_pos_disparo_motivo    = p_motivo,
         cancelamento_pos_disparo_evidencia = v_evid,
         cancelamento_pos_disparo_por       = v_quem,
         cancelamento_pos_disparo_em        = v_agora,
         status_envio_portal                = 'nao_aplicavel',  -- mesma higiene do portal da RPC normal
         portal_proximo_retry_em            = NULL,
         atualizado_em                      = v_agora
   WHERE id = p_pedido_id
     AND status IN ('disparado', 'disparado_simulado', 'concluido_recebido')  -- redundante sob o lock; barato e fail-closed
  RETURNING cancelado_por, cancelamento_pos_disparo_por INTO v_gravado, v_pos;

  IF NOT FOUND THEN
    -- Sob o lock isto é inalcançável. Se acontecer, algo mudou a linha sem respeitar o lock:
    -- abortar é a única resposta honesta — jamais devolver "ok" sobre zero linhas (#2231).
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-ZERO-LINHAS] o UPDATE do pedido % nao pegou nenhuma linha sob lock', p_pedido_id
      USING ERRCODE = 'P0001';
  END IF;

  -- O gatilho de carimbo resolve o autor por conta própria, numa leitura posterior à de v_quem. Se o que ficou gravado
  -- (RETURNING devolve a linha já passada pelos gatilhos) não é o mesmo autor, a operação inteira volta: nunca dois nomes.
  IF v_gravado IS DISTINCT FROM v_quem OR v_pos IS DISTINCT FROM v_quem THEN
    RAISE EXCEPTION '[CANCEL-POS-DISPARO-AUTOR] o autor gravado no pedido % nao e o mesmo nos dois campos - nada foi alterado, tente de novo', p_pedido_id
      USING ERRCODE = '40001';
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
     v_omie, v_valor, v_quem, v_uid, v_agora);

  RETURN jsonb_build_object(
    'status', 'ok',
    'pedido_id', p_pedido_id,
    'status_anterior', v_ant,
    'omie_pedido_compra_id', v_omie,
    'motivo', p_motivo
  );
END;
$function$;

DO $post$
DECLARE
  f_can regprocedure := to_regprocedure('public.cancelar_pedido_sugerido(bigint,text,text)');
  f_cor regprocedure := to_regprocedure('public.corrigir_cancelamento_pos_disparo(bigint,text,text,text,text)');
  f_car regprocedure := to_regprocedure('private.pedido_sugerido_carimba_cancelamento()');
  v_md5 text;
BEGIN
  IF f_can IS NULL OR f_cor IS NULL THEN RAISE EXCEPTION 'POS: funcao ausente'; END IF;

  v_md5 := (SELECT md5(prosrc) FROM pg_proc WHERE oid = f_can);
  IF v_md5 <> '4f3d456e73284c6aedf54c5d4e750887' THEN
    RAISE EXCEPTION 'POS: cancelar_pedido_sugerido com corpo diferente do provado (md5 %)', v_md5;
  END IF;
  IF (SELECT prosecdef FROM pg_proc WHERE oid = f_can) THEN
    RAISE EXCEPTION 'POS: cancelar_pedido_sugerido virou SECURITY DEFINER - quem pode cancelar deixaria de ser decidido pela RLS';
  END IF;
  IF (SELECT proconfig FROM pg_proc WHERE oid = f_can) IS DISTINCT FROM ARRAY['search_path=public, pg_temp'] THEN
    RAISE EXCEPTION 'POS: cancelar_pedido_sugerido com search_path diferente de public, pg_temp';
  END IF;
  IF has_function_privilege('anon', f_can, 'EXECUTE') OR has_function_privilege('public', f_can, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/PUBLIC executam cancelar_pedido_sugerido';
  END IF;
  IF NOT has_function_privilege('authenticated', f_can, 'EXECUTE') OR NOT has_function_privilege('service_role', f_can, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: authenticated e service_role precisam executar cancelar_pedido_sugerido';
  END IF;

  v_md5 := (SELECT md5(prosrc) FROM pg_proc WHERE oid = f_cor);
  IF v_md5 <> 'daa9738de872e99881e7c8b97de4f82b' THEN
    RAISE EXCEPTION 'POS: corrigir_cancelamento_pos_disparo com corpo diferente do provado (md5 %)', v_md5;
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = f_cor) THEN
    RAISE EXCEPTION 'POS: corrigir_cancelamento_pos_disparo deixou de ser SECURITY DEFINER - nao leria auth.users nem gravaria a trilha';
  END IF;
  IF (SELECT proconfig FROM pg_proc WHERE oid = f_cor) IS DISTINCT FROM ARRAY['search_path=public, pg_temp'] THEN
    RAISE EXCEPTION 'POS: corrigir_cancelamento_pos_disparo com search_path diferente de public, pg_temp';
  END IF;
  IF has_function_privilege('anon', f_cor, 'EXECUTE') OR has_function_privilege('public', f_cor, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: anon/PUBLIC executam corrigir_cancelamento_pos_disparo';
  END IF;
  IF NOT has_function_privilege('authenticated', f_cor, 'EXECUTE') OR NOT has_function_privilege('service_role', f_cor, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS: authenticated e service_role precisam executar corrigir_cancelamento_pos_disparo';
  END IF;
  -- O dono precisa ler o e-mail em auth.users, senão toda correção feita por master logado quebraria.
  IF NOT EXISTS (
       SELECT 1 FROM pg_proc p
         JOIN pg_namespace n ON n.nspname = 'auth'
         JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = 'users'
        WHERE p.oid = f_cor
          AND has_schema_privilege(p.proowner, n.oid, 'USAGE')
          AND has_column_privilege(p.proowner, c.oid, 'id', 'SELECT')
          AND has_column_privilege(p.proowner, c.oid, 'email', 'SELECT')) THEN
    RAISE EXCEPTION 'POS: o dono de corrigir_cancelamento_pos_disparo nao le auth.users (id, email)';
  END IF;
  -- O gatilho com que as duas funções combinam segue ativo: por linha, antes, no INSERT e em TODO UPDATE (tgtype 23 =
  -- ROW + BEFORE + INSERT + UPDATE), sem WHEN e sem lista de colunas. O corpo dele é contrato da migration que o cria,
  -- não desta: aqui não se confere o md5. A correção pós-disparo se protege sozinha (confere o autor gravado).
  IF f_car IS NULL OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('public.pedido_compra_sugerido') AND tgfoid = f_car
                   AND NOT tgisinternal AND tgenabled IN ('O', 'A') AND tgtype = 23 AND tgqual IS NULL
                   AND cardinality(tgattr::int2[]) = 0) THEN
    RAISE EXCEPTION 'POS: public.pedido_compra_sugerido sem o gatilho de carimbo do cancelamento ativo por linha, antes de todo INSERT e UPDATE';
  END IF;
END
$post$;
