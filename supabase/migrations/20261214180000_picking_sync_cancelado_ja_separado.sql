-- Picking v2 — fecha a corrida do C4/K6 (Codex, edge picking-fila-omie v0.9): tarefa CONCLUÍDA
-- entre a releitura da edge e o lock desta RPC virava `saiu_da_etapa`.
--
-- Desde a v0.9, a edge só manda em p_confirmados_fora os pedidos CANCELADOS no Omie (era '{}'
-- antes dela; não há outro chamador). A edge nunca põe ali tarefa que ela leu `separado`, mas a
-- leitura dela é anterior ao lock: um separador que conclui no meio da rodada fazia o ramo
-- `separado ∈ p_confirmados_fora` gravar `fora_da_etapa_em` + evento `saiu_da_etapa`, o que
-- tira da vista um volume pronto de pedido morto.
--
-- Correção mínima: a decisão usa o estado relido SOB o lock da tarefa (advisory + FOR UPDATE,
-- o mesmo protocolo de picking_concluir). Separado e cancelado → nenhuma escrita (como a edge
-- já trata os separados: ficam no presente). Os demais status seguem para `interrompida_externa`,
-- como antes. Contador novo no resumo: `cancelados_ja_separados`. `saidas_da_etapa` continua no
-- resumo (a edge lê) e passa a ficar em 0.
--
-- CREATE OR REPLACE com a MESMA assinatura: preserva o ACL (sem DROP → sem REVOKE a reemitir).
-- Corpo de partida = 20261011140000_picking_v2_coleta_reserva.sql, conferido igual ao de PROD em
-- 2026-12-14 (md5(prosrc) 94b643b0bdebe5e6d7ab942555a3da3f). Idempotente; postcondição ao fim.
-- Prova: db/test-picking-sync-cancelado-separado.sh (PG17, corrida em 2 sessões, falsificação).

BEGIN;

-- Trava de catálogo: serializa contra outro CREATE OR REPLACE concorrente desta função (ALTER
-- toma o lock da linha em pg_proc; VOLATILE já é o valor vivo, então não muda nada).
ALTER FUNCTION public.picking_sincronizar_fila(text, uuid, bigint[], integer, jsonb, bigint[], boolean) VOLATILE;

-- Pré-condição: o corpo vivo é o predecessor revisado (PROD em 2026-12-14) ou já este (reaplicação).
-- Qualquer outro = alguém mudou a função por fora → aborta sem sobrescrever.
DO $pre$
DECLARE
  v_vivo text;
BEGIN
  SELECT md5(p.prosrc) INTO v_vivo
    FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('94b643b0bdebe5e6d7ab942555a3da3f', '573e6d1ef9a5a46cec1e4986e594281f') THEN
    RAISE EXCEPTION 'PRE_PICKING_SYNC_FALHOU: corpo vivo md5=% não é o predecessor revisado nem este', v_vivo;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.picking_sincronizar_fila(
  p_account text,
  p_lease_token uuid,
  p_presentes bigint[],
  p_total_de_registros integer,
  p_pedidos jsonb,
  p_confirmados_fora bigint[],
  p_listagem_suspeita boolean
)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_agora        timestamptz;
  v_ultima       timestamptz;
  v_token        uuid;
  v_achou        boolean;
  v_completa     boolean;
  v_ped          jsonb;
  v_cod          bigint;
  v_motivo       text;
  v_versao       text;
  v_hash         text;
  v_t            public.picking_tarefas%ROWTYPE;
  v_mudou        boolean;
  v_novo_status  text;
  v_ausentes     bigint[] := '{}'::bigint[];
  v_fora         bigint[] := coalesce(p_confirmados_fora, '{}'::bigint[]);
  v_criadas      integer := 0;
  v_revisadas    integer := 0;
  v_bloqueadas   integer := 0;
  v_interromp    integer := 0;
  v_saidas       integer := 0;
  v_canc_sep     integer := 0;
  v_resumo       jsonb;
BEGIN
  IF p_account IS NULL OR p_account NOT IN ('oben', 'colacor') THEN
    RAISE EXCEPTION 'picking_sincronizar_fila: conta inválida (%)', p_account USING ERRCODE = '22023';
  END IF;
  IF p_lease_token IS NULL OR p_presentes IS NULL OR p_total_de_registros IS NULL
     OR p_confirmados_fora IS NULL OR p_listagem_suspeita IS NULL
     OR p_total_de_registros < 0 OR jsonb_typeof(p_pedidos) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'picking_sincronizar_fila: parâmetros ausentes ou malformados' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(p_presentes) x WHERE x IS NULL OR x <= 0)
     OR EXISTS (SELECT 1 FROM unnest(v_fora) x WHERE x IS NULL OR x <= 0) THEN
    RAISE EXCEPTION 'picking_sincronizar_fila: código de pedido nulo ou não positivo' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_pedidos) e
              WHERE jsonb_typeof(e) IS DISTINCT FROM 'object'
                 OR coalesce(e ->> 'codigo_pedido', '') !~ '^[1-9][0-9]{0,17}$') THEN
    RAISE EXCEPTION 'picking_sincronizar_fila: pedido sem codigo_pedido válido' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_pedidos) e
              GROUP BY (e ->> 'codigo_pedido')::bigint HAVING count(*) > 1) THEN
    RAISE EXCEPTION 'picking_sincronizar_fila: pedido duplicado no lote' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_pedidos) e
              WHERE NOT ((e ->> 'codigo_pedido')::bigint = ANY (p_presentes))) THEN
    RAISE EXCEPTION 'picking_sincronizar_fila: pedido detalhado fora de p_presentes' USING ERRCODE = '22023';
  END IF;

  -- Só a coleta DONA da reserva vigente escreve (Codex 0.5b P1-1): reserva trocada por outra
  -- coleta, ou já consumida por esta (token NULL), = reserva perdida, sem efeito. A geração é a
  -- do lease, atribuída pelo servidor em picking_coleta_reservar.
  PERFORM pg_advisory_xact_lock(hashtextextended('picking_v2_conta:' || p_account, 0));
  v_agora := clock_timestamp();
  SELECT e.ultima_coleta_iniciada_em, e.lease_token INTO v_ultima, v_token
    FROM public.picking_coleta_estado e WHERE e.account = p_account FOR UPDATE;
  v_achou := FOUND;
  IF NOT v_achou OR (v_token = p_lease_token) IS NOT TRUE THEN
    RETURN jsonb_build_object('aplicada', false, 'motivo', 'reserva_perdida');
  END IF;

  -- O corte de data decide só a ADMISSÃO: tarefa acompanhada e presente tem de vir detalhada,
  -- senão uma alteração no Omie nunca chegaria a ela.
  IF EXISTS (SELECT 1 FROM public.picking_tarefas t
              WHERE t.account = p_account AND t.omie_codigo_pedido = ANY (p_presentes)
                AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_pedidos) e
                                 WHERE (e ->> 'codigo_pedido')::bigint = t.omie_codigo_pedido)) THEN
    RAISE EXCEPTION 'picking_sincronizar_fila: tarefa acompanhada presente na listagem sem detalhe' USING ERRCODE = '22023';
  END IF;

  -- Listagem só é fotografia se bate com o total do Omie e não tem duplicata (contrato 2).
  -- `p_listagem_suspeita` VETA a completude (Codex 0.5b P2-7): total mutável entre páginas pode
  -- coincidir na soma e esconder a falta.
  v_completa := cardinality(p_presentes) = p_total_de_registros
                AND (SELECT count(DISTINCT x) FROM unnest(p_presentes) x) = cardinality(p_presentes)
                AND NOT p_listagem_suspeita;

  FOR v_ped IN SELECT e FROM jsonb_array_elements(p_pedidos) e ORDER BY (e ->> 'codigo_pedido')::bigint LOOP
    v_cod    := (v_ped ->> 'codigo_pedido')::bigint;
    v_motivo := public.picking_v2_motivo_invalido(v_ped);
    v_versao := nullif(btrim(concat_ws(' ', v_ped ->> 'd_alt', v_ped ->> 'h_alt')), '');
    v_hash   := NULL;
    IF v_motivo IS NULL THEN
      SELECT md5(string_agg(i.hash_linha, ',' ORDER BY i.codigo_item)) INTO v_hash
        FROM public.picking_v2_itens(v_ped) i;
    END IF;

    SELECT * INTO v_t FROM public.picking_tarefas t
     WHERE t.account = p_account AND t.omie_codigo_pedido = v_cod;

    IF NOT FOUND THEN
      INSERT INTO public.picking_tarefas AS t
             (account, omie_codigo_pedido, numero_pedido, cliente_nome, status, versao_omie,
              hash_fisico, motivo_bloqueio, ultima_coleta_em, incluido_em)
      VALUES (p_account, v_cod, v_ped ->> 'numero_pedido', v_ped ->> 'cliente_nome',
              CASE WHEN v_motivo IS NULL THEN 'aguardando' ELSE 'bloqueado_dado' END,
              v_versao, v_hash, v_motivo, v_agora, public.picking_v2_data(v_ped ->> 'incluido_em'))
      RETURNING * INTO v_t;
      IF v_motivo IS NULL THEN
        INSERT INTO public.picking_linhas
               (account, tarefa_id, codigo_item, omie_codigo_produto, codigo_produto, descricao,
                quantidade, unidade, ean, fracionaria, hash_linha)
        SELECT p_account, v_t.id, i.codigo_item, i.omie_codigo_produto, i.codigo_produto, i.descricao,
               i.quantidade, i.unidade, i.ean, i.fracionaria, i.hash_linha
          FROM public.picking_v2_itens(v_ped) i;
      ELSE
        v_bloqueadas := v_bloqueadas + 1;
      END IF;
      INSERT INTO public.picking_eventos (account, tarefa_id, tipo, para_status, detalhe)
      VALUES (p_account, v_t.id, 'criada', v_t.status, jsonb_build_object('motivo', v_motivo));
      v_criadas := v_criadas + 1;
      CONTINUE;
    END IF;

    -- Estado relido DEPOIS do lock da tarefa.
    PERFORM pg_advisory_xact_lock(hashtextextended('picking_v2_tarefa:' || v_t.id::text, 0));
    SELECT * INTO v_t FROM public.picking_tarefas t WHERE t.id = v_t.id FOR UPDATE;

    UPDATE public.picking_tarefas t
       SET ausente_desde = NULL, fora_da_etapa_em = NULL, ultima_coleta_em = v_agora,
           ausente_rodadas = 0,
           estado_seq = t.estado_seq + CASE WHEN t.ausente_rodadas >= 2 THEN 1 ELSE 0 END,
           numero_pedido = coalesce(v_ped ->> 'numero_pedido', t.numero_pedido),
           cliente_nome  = coalesce(v_ped ->> 'cliente_nome', t.cliente_nome),
           incluido_em   = coalesce(public.picking_v2_data(v_ped ->> 'incluido_em'), t.incluido_em)
     WHERE t.id = v_t.id;

    -- Dado ilegível: a tarefa inteira para (nunca pula linha); leituras em voo param de valer.
    IF v_motivo IS NOT NULL THEN
      IF v_t.status <> 'bloqueado_dado' OR v_t.motivo_bloqueio IS DISTINCT FROM v_motivo THEN
        UPDATE public.picking_tarefas t
           SET status = 'bloqueado_dado', motivo_bloqueio = v_motivo, versao_omie = v_versao,
               separado_em = NULL,
               revisao = t.revisao + CASE WHEN v_t.status <> 'bloqueado_dado' THEN 1 ELSE 0 END,
               estado_seq = t.estado_seq + 1, atualizado_em = v_agora
         WHERE t.id = v_t.id;
        INSERT INTO public.picking_eventos (account, tarefa_id, tipo, de_status, para_status, detalhe)
        VALUES (p_account, v_t.id, 'bloqueada_dado', v_t.status, 'bloqueado_dado',
                jsonb_build_object('motivo', v_motivo));
        v_bloqueadas := v_bloqueadas + 1;
      END IF;
      CONTINUE;
    END IF;

    -- Descrição e código acompanham o Omie sem subir revisão (não decidem o bipe).
    UPDATE public.picking_linhas l
       SET codigo_produto = n.codigo_produto, descricao = n.descricao
      FROM public.picking_v2_itens(v_ped) n
     WHERE l.tarefa_id = v_t.id AND n.codigo_item = l.codigo_item
       AND (l.codigo_produto IS DISTINCT FROM n.codigo_produto OR l.descricao IS DISTINCT FROM n.descricao);

    -- Mudou só preço/imposto (hash igual) numa tarefa saudável: nada a recontar.
    IF v_hash = v_t.hash_fisico AND v_t.status NOT IN ('bloqueado_dado', 'interrompida_externa') THEN
      UPDATE public.picking_tarefas t SET versao_omie = v_versao WHERE t.id = v_t.id
         AND t.versao_omie IS DISTINCT FROM v_versao;
      CONTINUE;
    END IF;

    v_mudou := v_hash IS DISTINCT FROM v_t.hash_fisico;
    IF v_mudou THEN
      UPDATE public.picking_linhas l
         SET ativa = false, revisao = l.revisao + 1, atualizado_em = v_agora
       WHERE l.tarefa_id = v_t.id AND l.ativa
         AND NOT EXISTS (SELECT 1 FROM public.picking_v2_itens(v_ped) n WHERE n.codigo_item = l.codigo_item);

      UPDATE public.picking_linhas l
         SET omie_codigo_produto = n.omie_codigo_produto, quantidade = n.quantidade,
             unidade = n.unidade, ean = n.ean, fracionaria = n.fracionaria, hash_linha = n.hash_linha,
             ativa = true, revisao = l.revisao + 1, atualizado_em = v_agora
        FROM public.picking_v2_itens(v_ped) n
       WHERE l.tarefa_id = v_t.id AND n.codigo_item = l.codigo_item
         AND (NOT l.ativa OR l.hash_linha <> n.hash_linha);

      INSERT INTO public.picking_linhas
             (account, tarefa_id, codigo_item, omie_codigo_produto, codigo_produto, descricao,
              quantidade, unidade, ean, fracionaria, hash_linha)
      SELECT p_account, v_t.id, n.codigo_item, n.omie_codigo_produto, n.codigo_produto, n.descricao,
             n.quantidade, n.unidade, n.ean, n.fracionaria, n.hash_linha
        FROM public.picking_v2_itens(v_ped) n
       WHERE NOT EXISTS (SELECT 1 FROM public.picking_linhas l
                          WHERE l.tarefa_id = v_t.id AND l.codigo_item = n.codigo_item);
    END IF;

    -- Tarefa que JÁ FOI PEGA nunca volta direto à fila: o volume pode ter peças que o banco não
    -- conta (revisão perdida, leitura offline rejeitada) → reconciliação física em picking_retomar.
    v_novo_status := CASE WHEN v_t.pega_em IS NOT NULL THEN 'suspensa_alteracao' ELSE 'aguardando' END;

    UPDATE public.picking_tarefas t
       SET status = v_novo_status, hash_fisico = v_hash, versao_omie = v_versao,
           motivo_bloqueio = NULL, separado_em = NULL,
           revisao = t.revisao + CASE WHEN v_mudou THEN 1 ELSE 0 END,
           estado_seq = t.estado_seq + 1, atualizado_em = v_agora
     WHERE t.id = v_t.id;
    INSERT INTO public.picking_eventos (account, tarefa_id, tipo, de_status, para_status, detalhe)
    VALUES (p_account, v_t.id, CASE WHEN v_mudou THEN 'linha_revisada' ELSE 'recuperada' END,
            v_t.status, v_novo_status, jsonb_build_object('versao_omie', v_versao));
    v_revisadas := v_revisadas + 1;
  END LOOP;

  -- Presente na listagem: limpa as marcas de ausência (inclusive de quem não tem tarefa a revisar).
  UPDATE public.picking_tarefas t
     SET ausente_desde = NULL, fora_da_etapa_em = NULL, ausente_rodadas = 0,
         estado_seq = t.estado_seq + CASE WHEN t.ausente_rodadas >= 2 THEN 1 ELSE 0 END
   WHERE t.account = p_account AND t.omie_codigo_pedido = ANY (p_presentes)
     AND (t.ausente_desde IS NOT NULL OR t.fora_da_etapa_em IS NOT NULL OR t.ausente_rodadas > 0);

  -- Ausência: só com listagem completa (fail-closed) e só vira estado com confirmação individual.
  IF v_completa THEN
    FOR v_t IN SELECT * FROM public.picking_tarefas t
                WHERE t.account = p_account AND t.status <> 'interrompida_externa'
                  AND t.fora_da_etapa_em IS NULL AND NOT (t.omie_codigo_pedido = ANY (p_presentes))
                ORDER BY t.omie_codigo_pedido LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('picking_v2_tarefa:' || v_t.id::text, 0));
      SELECT * INTO v_t FROM public.picking_tarefas t WHERE t.id = v_t.id FOR UPDATE;
      IF v_t.omie_codigo_pedido = ANY (v_fora) THEN
        IF v_t.status = 'separado' THEN
          -- p_confirmados_fora = cancelado no Omie (edge v0.9). Separado e cancelado: a edge já
          -- mantém esses no presente; aqui é a corrida (concluída entre a releitura da edge e este
          -- lock). Decide pelo estado relido SOB o lock: não vira `saiu_da_etapa` (esconderia um
          -- volume pronto de pedido morto) nem é rebaixada. Nenhuma escrita: fica como estava.
          v_canc_sep := v_canc_sep + 1;
        ELSE
          UPDATE public.picking_tarefas t
             SET status = 'interrompida_externa', motivo_bloqueio = NULL, ausente_desde = NULL,
                 revisao = t.revisao + 1, estado_seq = t.estado_seq + 1, atualizado_em = v_agora
           WHERE t.id = v_t.id;
          INSERT INTO public.picking_eventos (account, tarefa_id, tipo, de_status, para_status)
          VALUES (p_account, v_t.id, 'interrompida_externa', v_t.status, 'interrompida_externa');
          v_interromp := v_interromp + 1;
        END IF;
      ELSE
        -- 2ª coleta seguida sem o pedido = começa o bloqueio: estado_seq sobe (a tela relê).
        UPDATE public.picking_tarefas t
           SET ausente_desde = coalesce(t.ausente_desde, v_agora), ausente_rodadas = t.ausente_rodadas + 1,
               estado_seq = t.estado_seq + CASE WHEN t.ausente_rodadas + 1 = 2 THEN 1 ELSE 0 END
         WHERE t.id = v_t.id;
        v_ausentes := v_ausentes || v_t.omie_codigo_pedido;
      END IF;
    END LOOP;
  END IF;

  v_resumo := jsonb_build_object(
    'aplicada', true, 'listagem_completa', v_completa, 'listagem_suspeita', p_listagem_suspeita,
    'coleta_iniciada_em', v_ultima, 'criadas', v_criadas,
    'revisadas', v_revisadas, 'bloqueadas', v_bloqueadas, 'interrompidas', v_interromp,
    'saidas_da_etapa', v_saidas, 'cancelados_ja_separados', v_canc_sep,
    'ausentes_a_confirmar', to_jsonb(v_ausentes));

  -- Aplicou: libera a reserva (o mesmo token não aplica duas vezes).
  UPDATE public.picking_coleta_estado e
     SET aplicada_em = v_agora, ultimo_resumo = v_resumo, lease_token = NULL, lease_ate = NULL
   WHERE e.account = p_account;

  RETURN v_resumo;
END;
$function$;

DO $post$
DECLARE
  v_oid regprocedure := 'public.picking_sincronizar_fila(text,uuid,bigint[],integer,jsonb,bigint[],boolean)'::regprocedure;
BEGIN
  -- Corpo fixado por md5 = exatamente o que db/test-picking-sync-cancelado-separado.sh exercitou
  -- (1 byte fora, inclusive de transcrição, aborta tudo).
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_oid)
     IS DISTINCT FROM '573e6d1ef9a5a46cec1e4986e594281f' THEN
    RAISE EXCEPTION 'postcondição: corpo de picking_sincronizar_fila não é o desta migration';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_oid) THEN
    RAISE EXCEPTION 'postcondição: picking_sincronizar_fila perdeu SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE')
     OR has_function_privilege('authenticated', v_oid, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'postcondição: ACL de picking_sincronizar_fila mudou';
  END IF;
  RAISE NOTICE 'POSTCONDICAO_OK picking_sincronizar_fila (cancelado ja separado)';
END
$post$;

COMMIT;
