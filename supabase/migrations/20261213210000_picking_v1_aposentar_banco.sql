-- =================================================================================================
-- Picking Fase 0 · PR 0.4d — aposenta o picking v1 no BANCO.
-- Plano: docs/superpowers/plans/2026-12-13-picking-estoque-estado-da-arte.md (§Fase 0, 0.4d)
-- Spec:  docs/superpowers/specs/2026-12-13-picking-estoque-estado-da-arte-design.md (§6.0)
--
-- O front parou de ler e escrever o v1 em #4653/#4654. Pré-voo PROD (psql-ro, 2026-12-13):
--   · picking_tasks / picking_task_items / picking_events: 0 linhas cada;
--   · dependentes: só FKs internas + picking_tasks→sales_orders (sai junto), 2 triggers
--     update_*_updated_at (a função update_updated_at_column é compartilhada e FICA), 3 policies
--     staff_*_all, picking_tasks na publicação supabase_realtime (o DROP TABLE a retira);
--     nenhuma view, matview, cron, policy externa ou trigger em outra tabela;
--   · prosrc que cita o v1: as 4 funções v1 abaixo + contato_cliente_operacional (ramo 'expedicao').
--
-- 1. contato_cliente_operacional: SAI o tipo 'expedicao' (motivo 'separacao'). Nenhum consumidor vivo
--    o passa (front: pedido/ordem_servico/rota/aprovacao/novo_pedido; edges: pedido/novo_pedido) —
--    `git grep` na origin/main em 2026-12-13. Reescrever para o v2 abriria um caminho NOVO de leitura
--    de PII sem tela que o use; aposentar é o movimento conservador. Quem chamar 'expedicao' passa a
--    receber 22023 'tipo/motivo invalido', como qualquer tipo desconhecido. O CHECK do ledger
--    contato_acesso_operacional continua aceitando o par (histórico; nenhum writer novo o grava).
--    Corpo = o de PROD (md5 7d8af427…, igual ao da 20261126230000) menos as duas menções; REPLACE
--    preserva o ACL, e o REVOKE/GRANT é reemitido assim mesmo, nomeando PUBLIC e anon.
-- 2. DROP das funções v1 (sem CASCADE: dependente imprevisto aborta em vez de sumir junto).
-- 3. DROP das tabelas v1, folhas primeiro (sem CASCADE pelo mesmo motivo).
--
-- DDL destrutivo: aplica o founder no SQL Editor (database.md §1). Prova: db/test-picking-v1-aposentar.sh.
-- =================================================================================================
BEGIN;

-- TRAVA, antes de ler: prende a função que a PRE guarda e este arquivo recria (volatilidade VIVA = v).
DO $trava$
BEGIN
  IF to_regprocedure('public.contato_cliente_operacional(text,uuid[],text)') IS NOT NULL THEN
    ALTER FUNCTION public.contato_cliente_operacional(text, uuid[], text) VOLATILE;
  END IF;
END
$trava$;

-- PRE: o corpo vivo é o predecessor revisado (PROD em 2026-12-13) ou este. Ausente ou outro ABORTA.
DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
                   WHERE p.oid = to_regprocedure('public.contato_cliente_operacional(text,uuid[],text)'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('7d8af42792f5f603a597a5ecafea50ff', '64aa7164f95c292b14bef5e471b45c67') THEN
    RAISE EXCEPTION 'PRE FALHOU: contato_cliente_operacional vivo (md5 %) não é o predecessor revisado nem este — outra mudança chegou antes; re-pré-voe', v_vivo;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.contato_cliente_operacional(p_objeto_tipo text, p_objeto_ids uuid[], p_motivo text)
 RETURNS TABLE(objeto_id uuid, customer_user_id uuid, via_excecao boolean, email text, phone text, document text, cnpj text, enderecos jsonb, pedido_documento text, pedido_endereco text, pedido_telefone text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_uid    uuid := auth.uid();
  v_ids    uuid[];
  v_gestao boolean;
  v_hoje   timestamptz := date_trunc('day', now() AT TIME ZONE 'America/Sao_Paulo') AT TIME ZONE 'America/Sao_Paulo';
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'contato_cliente_operacional: sem permissao' USING ERRCODE = '42501';
  END IF;
  IF p_objeto_tipo IS NULL OR p_motivo IS NULL
     OR (p_objeto_tipo, p_motivo) NOT IN (
       ('pedido', 'detalhe_pedido'), ('pedido', 'impressao_pedido'),
       ('ordem_servico', 'detalhe_os'), ('ordem_servico', 'lista_os'), ('ordem_servico', 'roteirizar_entrega'),
       ('rota', 'visita_agendada'),
       ('aprovacao', 'aprovar_cadastro'),
       ('novo_pedido', 'novo_pedido'), ('novo_pedido', 'proposta_recompra')) THEN
    RAISE EXCEPTION 'contato_cliente_operacional: tipo/motivo invalido' USING ERRCODE = '22023';
  END IF;
  -- teto sobre a cardinalidade BRUTA (antes do unnest/DISTINCT): protege também o servidor
  IF cardinality(p_objeto_ids) > 200 THEN
    RAISE EXCEPTION 'contato_cliente_operacional: mais de 200 objetos por chamada' USING ERRCODE = '22023';
  END IF;

  SELECT array_agg(DISTINCT u.i) INTO v_ids FROM unnest(p_objeto_ids) AS u(i) WHERE u.i IS NOT NULL;
  IF v_ids IS NULL THEN
    RETURN;
  END IF;
  IF p_objeto_tipo = 'novo_pedido' AND cardinality(v_ids) > 1 THEN
    RAISE EXCEPTION 'contato_cliente_operacional: novo_pedido e um cliente por chamada' USING ERRCODE = '22023';
  END IF;
  v_gestao := COALESCE(private.pode_ver_carteira_completa(v_uid), false);

  -- serializa dedupe e teto diário deste staff (chamadas concorrentes esperam, não duplicam)
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('contato_cliente_operacional:' || v_uid::text, 0));

  RETURN QUERY
  WITH alvo AS (
    SELECT so.id AS oid, so.customer_user_id AS cid,
           so.customer_document AS pdoc, so.customer_address AS pend, so.customer_phone AS ptel
      FROM public.sales_orders so
     WHERE p_objeto_tipo = 'pedido' AND so.id = ANY (v_ids)
    UNION ALL
    SELECT o.id, o.user_id, NULL, NULL, NULL
      FROM public.orders o
     WHERE p_objeto_tipo = 'ordem_servico' AND o.id = ANY (v_ids)
    UNION ALL
    SELECT va.id, va.customer_user_id, NULL, NULL, NULL
      FROM public.visitas_agendadas va
     WHERE p_objeto_tipo = 'rota' AND va.id = ANY (v_ids)
       AND va.scheduled_by = v_uid
    UNION ALL
    SELECT p.user_id, p.user_id, NULL, NULL, NULL
      FROM public.profiles p
     WHERE p_objeto_tipo IN ('aprovacao', 'novo_pedido') AND p.user_id = ANY (v_ids)
       AND (p_objeto_tipo = 'novo_pedido' OR p.is_approved IS NOT TRUE)
       AND p.is_employee IS NOT TRUE
       AND NOT EXISTS (SELECT 1 FROM public.user_roles ur
                        WHERE ur.user_id = p.user_id
                          AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role))
  ), vis AS MATERIALIZED (
    SELECT x.c FROM private.clientes_contato_visiveis(v_uid) x(c) WHERE x.c IS NOT NULL AND NOT v_gestao
  ), classif AS MATERIALIZED (
    -- NULL-safe (Codex P1): exceção é TRUE a menos que gestão/conjunto PROVEM o contrário.
    -- Titular STAFF (papel ou flag) nunca dispensa o ledger de quem não é gestão (4b-1, Codex P1): o
    -- fallback do front grava o vendedor como titular e o snapshot é do comprador, então a carteira do
    -- titular não diz nada sobre de quem é o contato (prod: 12 pedidos com titular staff numa carteira).
    SELECT a.oid, a.cid, a.pdoc, a.pend, a.ptel,
           NOT COALESCE(v_gestao OR (EXISTS (SELECT 1 FROM vis WHERE vis.c = a.cid) AND NOT a.titular_staff), false) AS exc
      FROM (SELECT a0.*,
                   (EXISTS (SELECT 1 FROM public.user_roles ur
                             WHERE ur.user_id = a0.cid
                               AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role))
                    OR EXISTS (SELECT 1 FROM public.profiles pf WHERE pf.user_id = a0.cid AND pf.is_employee IS TRUE)
                   ) AS titular_staff
              FROM alvo a0) a
     WHERE a.cid IS NOT NULL
  ), teto AS MATERIALIZED (
    -- novo_pedido: clientes distintos fora da carteira já lidos hoje + o desta chamada
    SELECT count(DISTINCT u.c) AS n
      FROM (SELECT l.customer_user_id AS c FROM public.contato_acesso_operacional l
             WHERE p_objeto_tipo = 'novo_pedido' AND l.staff_user_id = v_uid
               AND l.objeto_tipo = 'novo_pedido' AND l.acessado_em >= v_hoje
            UNION
            SELECT c.cid FROM classif c WHERE p_objeto_tipo = 'novo_pedido' AND c.exc) u
  ), barra AS MATERIALIZED (
    SELECT CASE WHEN (SELECT n FROM teto) > 80
                THEN private.contato_operacional_teto_estourado() END AS x
  ), grava AS (
    -- CTE de escrita: o Postgres a executa SEMPRE, até o fim, leia o SELECT final dela ou não.
    INSERT INTO public.contato_acesso_operacional (staff_user_id, customer_user_id, objeto_tipo, objeto_id, motivo)
    SELECT v_uid, c.cid, p_objeto_tipo, c.oid, p_motivo
      FROM classif c, barra
     WHERE c.exc
       AND NOT EXISTS (
         SELECT 1 FROM public.contato_acesso_operacional l
          WHERE l.staff_user_id = v_uid AND l.objeto_tipo = p_objeto_tipo AND l.objeto_id = c.oid
            AND l.customer_user_id = c.cid AND l.motivo = p_motivo
            AND l.acessado_em > now() - interval '10 minutes')
    RETURNING 1
  )
  SELECT c.oid, c.cid, c.exc,
         CASE WHEN p_objeto_tipo = 'aprovacao' THEN pr.email END,
         pr.phone,
         CASE WHEN p_objeto_tipo IN ('pedido', 'ordem_servico', 'aprovacao', 'novo_pedido') THEN pr.document END,
         CASE WHEN p_objeto_tipo IN ('pedido', 'ordem_servico', 'aprovacao', 'novo_pedido') THEN pr.cnpj END,
         CASE WHEN p_objeto_tipo = 'aprovacao' THEN '[]'::jsonb ELSE COALESCE((
           SELECT jsonb_agg(jsonb_build_object(
                    'id', ad.id, 'label', ad.label, 'street', ad.street, 'number', ad.number,
                    'complement', ad.complement, 'neighborhood', ad.neighborhood, 'city', ad.city,
                    'state', ad.state, 'zip_code', ad.zip_code, 'is_default', ad.is_default)
                  ORDER BY ad.is_default DESC NULLS LAST, ad.created_at, ad.id)
             FROM public.addresses ad WHERE ad.user_id = c.cid), '[]'::jsonb) END,
         c.pdoc, c.pend, c.ptel
    FROM classif c
    CROSS JOIN barra
    LEFT JOIN public.profiles pr ON pr.user_id = c.cid;
END
$function$;

REVOKE ALL ON FUNCTION public.contato_cliente_operacional(text, uuid[], text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.contato_cliente_operacional(text, uuid[], text) TO authenticated;

-- 2. Funções v1.
DROP FUNCTION IF EXISTS public.confirmar_item_picking(uuid, uuid, uuid, integer, text, text, timestamp with time zone);
DROP FUNCTION IF EXISTS public.recalcular_picking_task(uuid);
DROP FUNCTION IF EXISTS public.ensure_picking_task_for_sales_order(uuid);
DROP FUNCTION IF EXISTS public.listar_pedidos_a_separar(text);

-- 3. Tabelas v1 (folhas primeiro). Policies, triggers, índices e a entrada na supabase_realtime saem junto.
DROP TABLE IF EXISTS public.picking_events;
DROP TABLE IF EXISTS public.picking_task_items;
DROP TABLE IF EXISTS public.picking_tasks;

-- PÓS: o estado inteiro, relido do catálogo. Qualquer item fora aborta a transação.
DO $pos$
DECLARE
  v_fn  oid := to_regprocedure('public.contato_cliente_operacional(text,uuid[],text)');
  v_res text;
BEGIN
  IF v_fn IS NULL THEN
    RAISE EXCEPTION 'POS FALHOU: contato_cliente_operacional sumiu — o front (pedido/OS/rota/aprovação/novo pedido) quebraria';
  END IF;
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_fn) IS DISTINCT FROM '64aa7164f95c292b14bef5e471b45c67' THEN
    RAISE EXCEPTION 'POS FALHOU: contato_cliente_operacional não ficou com o corpo deste arquivo';
  END IF;
  IF has_function_privilege('anon', v_fn, 'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_catalog.pg_proc p, aclexplode(p.proacl) a
                 WHERE p.oid = v_fn AND a.grantee = 0 AND a.privilege_type = 'EXECUTE')
     OR NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: ACL de contato_cliente_operacional (PUBLIC/anon fechados, authenticated aberto)';
  END IF;

  SELECT string_agg(x, ', ') INTO v_res FROM unnest(ARRAY[
    'public.picking_tasks', 'public.picking_task_items', 'public.picking_events']) AS x
   WHERE to_regclass(x) IS NOT NULL;
  IF v_res IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: tabela v1 ainda existe: %', v_res;
  END IF;

  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_res
    FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
     AND (p.proname IN ('confirmar_item_picking', 'recalcular_picking_task',
                        'ensure_picking_task_for_sales_order', 'listar_pedidos_a_separar')
          OR p.prosrc ~* '(picking_tasks|picking_task_items|picking_events)');
  IF v_res IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: função v1 ou que lê o v1 ainda existe (late-bound, quebraria em runtime): %', v_res;
  END IF;

  SELECT string_agg(x, ', ') INTO v_res FROM unnest(ARRAY[
    'public.picking_tarefas', 'public.picking_linhas', 'public.picking_leituras', 'public.picking_eventos']) AS x
   WHERE to_regclass(x) IS NULL;
  IF v_res IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: tabela do picking v2 ausente: %', v_res;
  END IF;
END
$pos$;

COMMIT;
