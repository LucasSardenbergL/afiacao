-- Corpos VIVOS em producao (pg_get_functiondef por psql-ro, 2026-12-26) das funcoes que gravam ou vetam o cancelamento de
-- pedido_compra_sugerido. Ponto de partida da prova db/test-pedido-sugerido-carimbo-cancelamento.sh; nao editar.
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
$function$
;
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
$function$
;
CREATE OR REPLACE FUNCTION public.remover_itens_pedido_sugerido(p_pedido_id bigint, p_item_ids bigint[], p_usuario text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_status    text;
  v_removidos bigint[];
  v_snapshot  jsonb;
  v_restantes integer;
  v_total     numeric;
  v_cancelou  boolean := false;
BEGIN
  IF p_item_ids IS NULL OR cardinality(p_item_ids) = 0 THEN
    RETURN jsonb_build_object('error', 'nenhum item informado');
  END IF;

  -- (0) GATE na entrada (20261120120000, achado Codex): a RPC é INVOKER e a RLS do PAI deixa
  -- qualquer employee ler/atualizar o pedido, mas a dos ITENS exige capacidade de compras.
  -- Sem este gate, um employee sem a capacidade via 0 itens → o DELETE apagava 0 → count 0 →
  -- o pedido era carimbado `cancelado_humano` com os itens ainda lá.
  IF auth.uid() IS NOT NULL AND NOT private.cap_compras_ler(auth.uid()) THEN
    RAISE EXCEPTION 'Acesso negado: requer capacidade de compras' USING ERRCODE = '42501';
  END IF;

  -- (1) TRAVA O PAI ANTES DE QUALQUER ESCRITA. Esta é a linha que faz o guard valer:
  -- em READ COMMITTED, se o disparador/aprovador já segura a linha, este SELECT ESPERA o
  -- commit dele e relê a versão NOVA (EvalPlanQual) — então `v_status` abaixo é o status
  -- REAL, não um retrato. E o lock é mantido até o fim da transação, de modo que a decisão
  -- tomada sobre ele continua verdadeira enquanto as escritas acontecem.
  -- ⚠️ Não troque por um SELECT sem lock nem mova esta leitura para depois do DELETE:
  -- as duas coisas reabrem exatamente o [P1] que esta migration fecha.
  SELECT s.status INTO v_status
    FROM pedido_compra_sugerido s
   WHERE s.id = p_pedido_id
     FOR NO KEY UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'pedido não encontrado');
  END IF;

  -- (2) ALLOWLIST — a regra do cliente virando política de servidor. Ver o cabeçalho:
  -- `aprovado_aguardando_disparo` fica DE FORA de propósito (é o estado que o disparador pega).
  IF v_status NOT IN ('pendente_aprovacao', 'bloqueado_guardrail') THEN
    -- COALESCE porque `'texto' || NULL` colapsa a STRING INTEIRA para NULL: sem ele, se o
    -- NOT NULL de `status` algum dia cair, a recusa viraria {"error": null} e o front leria
    -- "sem erro" — a recusa SUMIRIA da tela. Mesma lição da 20260905224959.
    RETURN jsonb_build_object(
      'error', 'pedido não permite remoção de itens (status atual: ' || COALESCE(v_status, '(desconhecido)') || ')'
    );
  END IF;

  -- ⚠️ DAQUI PARA BAIXO JÁ HÁ ESCRITA. Toda falha vira RAISE (rollback da transação inteira),
  -- NUNCA `RETURN jsonb_build_object('error', …)`: devolver JSON de erro depois de um DELETE
  -- não desfaz o DELETE — o PostgREST commita a transação que termina sem erro SQL, e o
  -- operador veria "falhou" com os itens já apagados (achado Codex).

  -- (3) O DELETE é preso ao pedido JÁ TRAVADO. O `pedido_id = p_pedido_id` não é redundante:
  -- é ele que impede que um id de item de OUTRO pedido (que não passou pelo guard acima)
  -- seja apagado de carona. O RETURNING leva o SNAPSHOT do que saiu (20261120120000):
  -- é a trilha que faltou no 4497.
  WITH apagados AS (
    DELETE FROM pedido_compra_item
     WHERE pedido_id = p_pedido_id
       AND id = ANY(p_item_ids)
    RETURNING id, sku_codigo_omie, sku_descricao, qtde_sugerida, qtde_final, preco_unitario
  )
  SELECT array_agg(id ORDER BY id),
         jsonb_agg(jsonb_build_object(
           'id', id,
           'sku_codigo_omie', sku_codigo_omie,
           'sku_descricao', sku_descricao,
           'qtde_sugerida', qtde_sugerida,
           'qtde_final', qtde_final,
           'preco_unitario', preco_unitario
         ) ORDER BY id)
    INTO v_removidos, v_snapshot
    FROM apagados;

  -- Nada apagado (ids de outro pedido, ou itens invisíveis à RLS) = nada a recalcular e,
  -- sobretudo, NADA a cancelar: o DELETE de 0 linhas não escreveu, então devolver {error}
  -- aqui é seguro (não há escrita a desfazer). Antes seguia e podia carimbar cancelado.
  IF COALESCE(cardinality(v_removidos), 0) = 0 THEN
    RETURN jsonb_build_object('error', 'nenhum dos itens informados foi removido (não pertencem a este pedido ou já saíram)');
  END IF;

  -- (4) RECÁLCULO A PARTIR DO BANCO, não do retrato do browser. O total que o front somava
  -- vinha de um SELECT anterior ao DELETE: com dois removedores concorrentes, cada um contava
  -- o item que o outro ainda não tinha commitado e ambos gravavam um total errado. Somar aqui,
  -- sob o lock do pai, elimina isso.
  SELECT count(*)::integer,
         COALESCE(SUM(COALESCE(qtde_final, qtde_sugerida, 0) * COALESCE(preco_unitario, 0)), 0)
    INTO v_restantes, v_total
    FROM pedido_compra_item
   WHERE pedido_id = p_pedido_id;

  -- (5) O recálculo NÃO é condicional ao cancelamento: `valor_total`/`num_skus` são derivados
  -- legítimos e são gravados nos DOIS ramos. O que o guard condiciona é o CARIMBO DE STATUS.
  IF v_restantes = 0 THEN
    UPDATE pedido_compra_sugerido
       SET valor_total = 0,
           num_skus = 0,
           status = 'cancelado_humano',
           cancelado_por = p_usuario,
           cancelado_em = NOW(),
           justificativa_cancelamento = 'Todos os itens foram removidos manualmente',
           status_envio_portal = 'nao_aplicavel',  -- higiene do portal (20260530210001)
           portal_proximo_retry_em = NULL,         -- e cancela qualquer retry agendado
           atualizado_em = NOW()
     WHERE id = p_pedido_id;
    v_cancelou := true;
  ELSE
    UPDATE pedido_compra_sugerido
       SET valor_total = v_total,
           num_skus = v_restantes,
           atualizado_em = NOW()
     WHERE id = p_pedido_id;
  END IF;

  -- UPDATE que pega ZERO linhas não é sucesso (achado Codex): sob RLS, um chamador que
  -- enxerga a linha no SELECT pode não poder atualizá-la. Sem este assert a função devolveria
  -- 'ok' com os itens apagados e o cabeçalho intacto — pior que a falha original.
  IF NOT FOUND THEN
    RAISE EXCEPTION 'remover_itens_pedido_sugerido: o UPDATE do pedido % nao pegou nenhuma linha (RLS de escrita?) -- itens ja apagados, abortando para nao deixar cabecalho divergente', p_pedido_id;
  END IF;

  -- (6) TRILHA, na MESMA transação: se o registro falhar, a remoção inteira volta. Só registra
  -- quando algo saiu de fato (ids de outro pedido não apagam nada e não viram evento).
  PERFORM private.registrar_evento_pedido_sugerido(
    p_pedido_id, 'itens_removidos', p_usuario,
    jsonb_build_object(
      'itens', v_snapshot,
      'status_antes', v_status,
      'restantes', v_restantes,
      'cancelado', v_cancelou
    )
  );

  RETURN jsonb_build_object(
    'status', 'ok',
    'pedido_id', p_pedido_id,
    'removidos', COALESCE(cardinality(v_removidos), 0),
    'restantes', v_restantes,
    'valor_total', v_total,
    'cancelado', v_cancelou
  );
END;
$function$
;
CREATE OR REPLACE FUNCTION public.reposicao__valida_cancelamento_pos_disparo()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_portao text;
BEGIN
  -- Curto-circuito: a esmagadora maioria dos UPDATEs desta tabela não mexe em status
  -- (valor_total, portal, quantidades). Eles saem aqui, sem custo.
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;

  -- Só me interessa SAIR de um estado em que a compra existe no fornecedor.
  --
  -- ⚠️ `disparado_simulado` ENTRA na lista, e é toda a razão desta migration. O nome mente: o
  -- modo `dry_run` da edge `disparar-pedidos-aprovados` chama `IncluirPedCompra` INCONDICIONALMENTE
  -- (medido no index.ts: a chamada ao Omie acontece antes de `novoStatus` ser decidido) e CRIA UM
  -- PEDIDO DE COMPRA REAL no fornecedor. O que o dry_run muda é `cObs`/`cObsInt` e o status
  -- gravado aqui — não o efeito no Omie. Logo, sair de `disparado_simulado` para `cancelado*`
  -- carimba como cancelada uma compra que EXISTE, que é exatamente o dano que este trigger nasceu
  -- para impedir. Ficou de fora da lista original por acidente de nomenclatura, não por desenho.
  IF OLD.status NOT IN ('disparado', 'disparado_simulado', 'concluido_recebido') THEN
    RETURN NEW;
  END IF;

  -- ⚠️ PREFIXO, não lista. Cobre os DOIS vocabulários medidos (`cancelado` legado e
  -- `cancelado_humano`) e qualquer `cancelado_*` que nasça depois — que passa a ser barrado por
  -- DEFAULT, em vez de escapar até alguém lembrar de atualizar esta lista. A direção é
  -- deliberada: aqui errar barrando custa um round-trip; errar deixando passar custa uma compra
  -- real carimbada como cancelada. Não há CHECK constraint em `status` nesta tabela (medido —
  -- a coluna é `text` livre), então a lista fechada seria ainda mais frágil do que parece.
  IF NEW.status NOT LIKE 'cancelad%' THEN
    RETURN NEW;
  END IF;

  -- A PORTA. Carrega o id do pedido, não um booleano: autorização para UM pedido não vira
  -- autorização para o próximo UPDATE da mesma transação.
  v_portao := nullif(current_setting('app.correcao_cancelamento_pos_disparo', true), '');
  IF v_portao IS DISTINCT FROM OLD.id::text THEN
    RAISE EXCEPTION
      '[CANCEL-POS-DISPARO-SEM-PORTAO] pedido % esta em "%" (a compra existe no fornecedor) e nao pode ir para "%" por escrita direta. Use a RPC corrigir_cancelamento_pos_disparo(), que exige evidencia e deixa trilha.',
      OLD.id, OLD.status, NEW.status
      USING ERRCODE = 'P0001';
  END IF;

  -- REDE: mesmo com a porta aberta, a linha tem de sair carimbada. Uma RPC futura que abra o
  -- GUC e esqueça a evidência morre aqui — foi assim que a "segunda via" (#2231) nasceu.
  IF NEW.cancelamento_pos_disparo_motivo IS NULL
     OR NEW.cancelamento_pos_disparo_por IS NULL
     OR NEW.cancelamento_pos_disparo_em IS NULL
     OR length(btrim(COALESCE(NEW.cancelamento_pos_disparo_evidencia, ''))) < 4 THEN
    RAISE EXCEPTION
      '[CANCEL-POS-DISPARO-SEM-EVIDENCIA] pedido %: a porta foi aberta mas a linha nao carrega motivo/evidencia/autor/data do cancelamento junto ao fornecedor.',
      OLD.id
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.reposicao__veta_cancelamento_com_disparo_pendente()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  -- Curto-circuito: a esmagadora maioria dos UPDATEs desta tabela não mexe em status (valor_total,
  -- portal, quantidades — e o próprio claim). Eles saem aqui, sem custo.
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;

  -- PREFIXO, não lista: cobre `cancelado` (legado), `cancelado_humano` e qualquer `cancelado_*` que
  -- nasça depois, que passa a ser barrado por DEFAULT. Mesma direção deliberada do trigger irmão:
  -- errar barrando custa um round-trip; errar deixando passar custa uma compra real carimbada como
  -- cancelada. Não há CHECK em `status` nesta tabela (medido — a coluna é `text` livre).
  IF NEW.status NOT LIKE 'cancelad%' THEN
    RETURN NEW;
  END IF;

  IF OLD.disparo_claim_em IS NULL THEN
    RETURN NEW;
  END IF;

  -- ⚠️ SEM PORTA, e isso é decisão do 2º parecer Codex sobre um rascunho que TINHA porta (a GUC
  -- `app.correcao_cancelamento_pos_disparo` do trigger irmão). Uma porta significa "conciliei e sei
  -- o desfecho". Com uma pendência ABERTA ninguém sabe: uma execução ainda em voo pode comprar
  -- DEPOIS da conciliação, e "não achei PO agora" não é prova de que não haverá um.
  -- A saída é encerrar a pendência numa instrução ANTERIOR — explícita e auditável. E o Postgres
  -- força essa ordem sozinho: limpar o claim e cancelar na MESMA instrução continua barrado, porque
  -- o trigger lê OLD.
  RAISE EXCEPTION
    '[CANCEL-COM-DISPARO-PENDENTE] pedido % tem disparo pendente desde % (aberto por %): a compra pode ter sido criada no Omie e o cancelamento chegaria depois dela. Espere o disparo terminar. Se ele nao terminar: concilie no Omie e, so entao, encerre a pendencia numa instrucao propria -- UPDATE pedido_compra_sugerido SET disparo_claim_em=NULL, disparo_claim_por=NULL WHERE id=%; -- antes de cancelar.',
    OLD.id, OLD.disparo_claim_em, COALESCE(OLD.disparo_claim_por, '(sem autor)'), OLD.id
    USING ERRCODE = 'P0001';
END;
$function$
;
CREATE OR REPLACE FUNCTION public.reposicao_encerrar_recusas_definitivas(p_dias integer DEFAULT 3)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_ids bigint[];
BEGIN
  IF p_dias IS NULL OR p_dias < 1 THEN
    RAISE EXCEPTION '[ENCERRAR-RECUSA] p_dias invalido (%): minimo 1', p_dias USING ERRCODE = '22023';
  END IF;

  WITH encerrados AS (
    UPDATE public.pedido_compra_sugerido pcs
       SET status = 'cancelado',
           cancelado_por = 'sistema:recusa_portal',
           cancelado_em = now(),
           justificativa_cancelamento =
             'Encerrado automaticamente: recusa definitiva do portal Sayerlack há mais de ' || p_dias
             || ' dia(s), sem protocolo, sem PO no Omie e sem clique no Efetivar. Motivo do portal: '
             || COALESCE(NULLIF(btrim(portal_erro), ''), '(não registrado)')
             || '. Os itens ainda necessários voltam pelo ciclo normal.',
           status_envio_portal = 'nao_aplicavel',
           portal_proximo_retry_em = NULL,
           atualizado_em = now()
     WHERE status = 'aprovado_aguardando_disparo'
       AND status_envio_portal = 'erro_nao_retentavel'
       AND NULLIF(btrim(portal_protocolo), '') IS NULL
       AND NULLIF(btrim(omie_pedido_compra_id), '') IS NULL
       AND NULLIF(btrim(omie_pedido_compra_numero), '') IS NULL
       AND portal_resposta -> 'evidence' -> 'efetivarAttempted' = 'false'::jsonb
       AND disparo_claim_em IS NULL
       AND cancelado_em IS NULL
       -- Relógio = o CARIMBO da recusa (coluna + trigger abaixo), gravado na MESMA escrita que põe
       -- o pedido em erro_nao_retentavel. Não `atualizado_em` (salvar condição de pagamento renova a
       -- linha e adiaria o encerramento) e não a última linha de pedidos_portal_tentativas (achado
       -- Codex): o writer grava o estado ANTES da auditoria, que é best-effort — depois de um
       -- "Forçar reenvio", a NOVA recusa seria encerrada na hora usando a tentativa antiga. Sem
       -- carimbo → não encerra (precisão > recall).
       AND portal_recusa_definitiva_em < now() - make_interval(days => p_dias)
    RETURNING pcs.id
  )
  SELECT COALESCE(array_agg(e.id ORDER BY e.id), '{}') INTO v_ids FROM encerrados e;

  RETURN jsonb_build_object('encerrados', cardinality(v_ids), 'ids', to_jsonb(v_ids), 'dias', p_dias);
END;
$function$
;
