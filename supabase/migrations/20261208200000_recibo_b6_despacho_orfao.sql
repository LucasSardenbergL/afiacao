-- ============================================================
-- Recibo por conta — B6 do 2.2: P2-2 da revisão adversarial do B5 (Fable, 2026-12-08). Só o resolver_recibo muda.
-- O recibo está LIGADO em produção (B4b). Depende da 20261208120000 (B5): o corpo abaixo é o do B5 com UMA regra a mais.
--
--   resolver_recibo  B6_DESPACHO_ORFAO: despacho aberto conta como "em voo" só por 10 min desde o despachado_em (a edge
--                    vive ≤ ~400s; o IncluirPedido tem teto de 140s). Antes, um despacho órfão (a edge morreu entre o
--                    registrar_despacho e o concluir_despacho, ou o concluir falhou e só gerou log) deixava o resolver
--                    em `despacho_em_voo` PARA SEMPRE — o vendedor preso sem saída.
--                    O órfão segue para a régua do EOF (B5_EOF_RECENTE): com EOF, `aguardar_omie` até despachado_em +
--                    20 min (os 10 min de espera depois do fim mais tardio possível do HTTP); depois, `sem_efeito` só com
--                    a ausência AFIRMADA pela consulta (EOF). Consulta inconclusiva continua `consultar` (nada muda).
--                    A exclusão da OS já usa a mesma janela de voo (20261204223000).
--
-- O P2-1 (recusa definitiva do Omie fechava como erro_transporte) é da EDGE: ela passa a fechar como `recusado`, que o
-- B5_EOF_RECENTE já ignorava. Nada no banco muda para isso.
-- Ordem de locks: inalterada (advisory do rascunho → recibo).
-- ACL: CREATE OR REPLACE preserva; o REVOKE abaixo é idempotente e a postcondição confere (anon e authenticated
-- fechados, service_role aberto).
-- Prova: db/test-recibo-b6.sh (PG17, B1a→B5 REAIS na base).
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ── Pré-voo: md5 do prosrc lido na prod via psql-ro em 2026-12-08 (= o do B5 no repo). Re-aplicação passa pela marca.
DO $pre$
DECLARE
  v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('public.resolver_recibo(uuid,integer,integer,text)');
  IF v_src IS NULL THEN
    RAISE EXCEPTION 'B6 PRE-VOO: public.resolver_recibo ausente';
  END IF;
  IF md5(v_src) <> 'e6688cd88e51cc9dced336234400621d' AND position('B6_DESPACHO_ORFAO' in v_src) = 0 THEN
    RAISE EXCEPTION 'B6 PRE-VOO: public.resolver_recibo da base diverge do repo (md5 %) — reconcilie antes', md5(v_src);
  END IF;
END
$pre$;

-- ═════════════════════════════════════════════════════════════
-- resolver_recibo: o despacho órfão não prende mais o vendedor (revisão adversarial do B5, P2-2).
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.resolver_recibo(p_recibo_id uuid, p_versao integer, p_despachos integer, p_consulta text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_n integer;
  v_r text;
  v_ras uuid;
  v_canc integer := 0;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL OR p_versao IS NULL OR p_despachos IS NULL
     OR p_consulta IS NULL OR p_consulta NOT IN ('ausente_eof', 'inconclusiva', 'nao_consultada') THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ARGS: versao, despachos e consulta (ausente_eof|inconclusiva|nao_consultada)'
      USING ERRCODE = '22023';
  END IF;
  -- B1C_RESOLVER: a transição para cancelado_no_erp encerra o rascunho — o advisory do RASCUNHO vem ANTES do lock do
  -- recibo (a ordem do confirmar_recibo e do registrar_cancelamento_observado). rascunho_id é imutável.
  SELECT o.rascunho_id INTO v_ras FROM public.pedido_recibo_conta o WHERE o.id = p_recibo_id;
  IF v_ras IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_ras::text, 0));
  END IF;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  SELECT count(*) INTO v_n FROM public.pedido_recibo_despacho WHERE recibo_id = p_recibo_id;
  v_r := CASE
    WHEN v_o.estado = 'cancelado_no_erp' THEN 'cancelado_no_erp'
    WHEN v_o.estado NOT IN ('aberta', 'despachada') THEN 'nao_aplica'
    WHEN v_o.versao <> p_versao OR v_n <> p_despachos THEN 'cas_falhou'
    -- Cancelamento observado desta chave (B1a): o documento EXISTIU no Omie — nunca sem_efeito, nem por EOF posterior.
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_cancelamento c
                  WHERE c.account = v_o.account AND c.chave_externa = v_o.chave_externa) THEN 'cancelado_no_erp'
    -- Leitura desta chave em aberto e recente: ela pode ter visto o cancelamento sem gravá-lo — o EOF trazido de
    -- uma consulta anterior não prova ausência enquanto ela não se encerrar (revisão independente do B1a, P1-4).
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_leitura l
                  WHERE l.account = v_o.account AND l.chave_externa = v_o.chave_externa
                    AND l.concluida_em IS NULL AND l.iniciada_em > clock_timestamp() - interval '10 minutes') THEN 'leitura_em_aberto'
    -- PV já vinculado na linha local (uma aba sem recibo enviou depois do preparo): existe documento — nunca sem_efeito.
    WHEN v_o.sales_order_id IS NOT NULL AND EXISTS (
           SELECT 1 FROM public.sales_orders so
            WHERE so.id = v_o.sales_order_id AND so.omie_pedido_id IS NOT NULL) THEN 'consultar'
    WHEN v_n = 0 THEN 'sem_efeito'
    WHEN v_o.erp_id IS NOT NULL THEN 'consultar'
    -- B6_DESPACHO_ORFAO: só é "em voo" o despacho aberto há < 10 min. A edge vive no máximo ~400s (o IncluirPedido tem
    -- teto de 140s); um despacho aberto mais velho que isso é ÓRFÃO (a edge morreu entre o registrar e o concluir, ou o
    -- concluir_despacho falhou e só deixou log) e prendia o vendedor para sempre. O órfão segue para a régua do EOF abaixo.
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                  WHERE d.recibo_id = p_recibo_id AND d.concluido_em IS NULL
                    AND d.despachado_em > clock_timestamp() - interval '10 minutes') THEN 'despacho_em_voo'
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                  WHERE d.recibo_id = p_recibo_id AND d.desfecho IN ('criado', 'duplicidade')) THEN 'consultar'
    -- B5_EOF_RECENTE: um despacho que caiu por tempo/transporte há pouco pode ter chegado ao Omie, que ainda não o
    -- grava — o EOF de agora não prova ausência. Sem esta janela, a conta sai do pedido (saída do contas_mudaram) e o
    -- PV tardio da chave fica órfão. Mesmo horizonte da leitura em aberto.
    -- B6_DESPACHO_ORFAO: o órfão não tem concluido_em; o HTTP dele terminou no máximo ~400s depois do despachado_em.
    -- Ele ganha a MESMA espera de 10 min depois do fim mais tardio possível: aguardar até despachado_em + 20 min.
    WHEN p_consulta = 'ausente_eof' AND EXISTS (
           SELECT 1 FROM public.pedido_recibo_despacho d
            WHERE d.recibo_id = p_recibo_id
              AND ((d.desfecho = 'erro_transporte'
                    AND d.concluido_em > clock_timestamp() - interval '10 minutes')
                   OR (d.concluido_em IS NULL
                       AND d.despachado_em > clock_timestamp() - interval '20 minutes'))) THEN 'aguardar_omie'
    WHEN p_consulta <> 'ausente_eof' THEN 'consultar'
    ELSE 'sem_efeito' END;
  -- Cancelamento observado sobre tentativa ainda aberta/despachada (ex.: nova tentativa da chave depois de uma
  -- sem_efeito): vira o terminal agora, sob o mesmo lock.
  IF v_r = 'cancelado_no_erp' AND v_o.estado IN ('aberta', 'despachada') THEN
    v_canc := private.recibo_marcar_cancelado(p_recibo_id, 'resolver_recibo');
    PERFORM private.recibo_encerrar_rascunho(v_o.rascunho_id);
  END IF;
  IF v_r = 'sem_efeito' THEN
    UPDATE public.pedido_recibo_conta
       SET estado = 'sem_efeito', resolvida_por = 'resolver_recibo', versao = versao + 1,
           prova = jsonb_build_object('consulta', p_consulta, 'despachos', v_n)
     WHERE id = p_recibo_id;
  END IF;
  IF v_canc = 1 THEN
    SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id;
    RETURN jsonb_build_object('resultado', v_r, 'estado', v_o.estado, 'versao', v_o.versao, 'despachos', v_n,
                              'erp_id', v_o.erp_id, 'chave_externa', v_o.chave_externa);
  END IF;
  RETURN jsonb_build_object('resultado', v_r, 'estado', CASE WHEN v_r = 'sem_efeito' THEN 'sem_efeito' ELSE v_o.estado END,
                            'versao', v_o.versao + CASE WHEN v_r = 'sem_efeito' THEN 1 ELSE 0 END, 'despachos', v_n,
                            'erp_id', v_o.erp_id, 'chave_externa', v_o.chave_externa);
END;
$function$

;

REVOKE ALL ON FUNCTION public.resolver_recibo(uuid,integer,integer,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resolver_recibo(uuid,integer,integer,text) TO service_role;

-- ── Postcondição: as marcas do B5 e do B6, SECURITY DEFINER com search_path fixo, e o ACL (só o edge executa).
DO $post$
DECLARE
  v_p pg_proc%ROWTYPE;
BEGIN
  SELECT * INTO v_p FROM pg_proc WHERE oid = to_regprocedure('public.resolver_recibo(uuid,integer,integer,text)');
  IF NOT FOUND OR position('B6_DESPACHO_ORFAO' in v_p.prosrc) = 0 OR position('B5_EOF_RECENTE' in v_p.prosrc) = 0 THEN
    RAISE EXCEPTION 'B6 POS FALHOU MARCA: resolver_recibo sem B6_DESPACHO_ORFAO/B5_EOF_RECENTE';
  END IF;
  IF NOT v_p.prosecdef OR NOT EXISTS (SELECT 1 FROM unnest(v_p.proconfig) c WHERE replace(c, '"', '') = 'search_path=public, pg_temp') THEN
    RAISE EXCEPTION 'B6 POS FALHOU DEFINER: resolver_recibo (secdef %, config %)', v_p.prosecdef, v_p.proconfig;
  END IF;
  IF has_function_privilege('anon', v_p.oid, 'EXECUTE') OR has_function_privilege('authenticated', v_p.oid, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v_p.oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'B6 POS FALHOU ACL: resolver_recibo (anon %, authenticated %, service_role %)',
      has_function_privilege('anon', v_p.oid, 'EXECUTE'), has_function_privilege('authenticated', v_p.oid, 'EXECUTE'),
      has_function_privilege('service_role', v_p.oid, 'EXECUTE');
  END IF;
END
$post$;
