-- ============================================================
-- Remove a LÁPIDE pedido_edicao_omie_resolver_com_recibo de 9 args.
--
-- A 20261201113627 trocou o corpo dela por um RAISE 0A000: servia para a edge de ANTES da v1.60
-- (que mandava 9 args) receber uma recusa legível em vez de liberar a edição com a nota e o prazo
-- velhos. Em 2026-12-04 a edge servida é a v1.66 (sonda, ledger deploy_atestacoes) e manda SEMPRE
-- os 11 args (argsDaLiberacao, recibo-da-releitura.ts). A lápide ficou inalcançável.
--
-- Sem ela, uma edge antiga que voltasse receberia "função não encontrada" (PGRST202/42883): a
-- falha continua FECHADA, nada é liberado. A de 11 args não tem DEFAULT (pronargdefaults = 0),
-- então 9 args nomeados nunca resolvem para ela.
--
-- NÃO toca: a de 11 args (resolver vigente), aplicar_edicao_pedido_omie de 8 (núcleo) e de 9 (posse).
-- Prova: db/test-drop-resolver-recibo-9args.sh (PG17, executando e falsificando, 2 locales).
-- ============================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

-- PRE: o corpo vivo da de 9 args é a LÁPIDE (md5 do prosrc lido da PROD em 2026-12-04). Se alguém a
-- reviveu com corpo real, este DROP apagaria comportamento — ABORTA. Ausente = já aplicada (idempotente).
DO $pre$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(p.prosrc) INTO v_md5
    FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)');
  IF v_md5 IS NOT NULL AND v_md5 <> 'f1b02813b6fcf030557b8b775eb33fa7' THEN
    RAISE EXCEPTION 'PRE FALHOU: a resolver_com_recibo de 9 args nao e mais a lapide (md5 %) — algo a reviveu; nao dropo comportamento vivo', v_md5;
  END IF;
END
$pre$;

DROP FUNCTION IF EXISTS public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz) RESTRICT;

-- PÓS: a lápide sumiu e as três vizinhas seguem com o contrato de segurança intacto.
DO $post$
DECLARE
  c_res11  constant text := 'public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz, boolean, text)';
  c_apl8   constant text := 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz)';
  c_apl9   constant text := 'public.aplicar_edicao_pedido_omie(uuid, jsonb, jsonb, numeric, text, jsonb, jsonb, timestamptz, uuid)';
  v_r text;
BEGIN
  IF to_regprocedure('public.pedido_edicao_omie_resolver_com_recibo(uuid, uuid, uuid, jsonb, jsonb, numeric, jsonb, jsonb, timestamptz)') IS NOT NULL THEN
    RAISE EXCEPTION 'D1 FALHOU: a lapide de 9 args continua no banco';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_proc
       WHERE proname = 'pedido_edicao_omie_resolver_com_recibo' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'D2 FALHOU: deveria sobrar exatamente UMA resolver_com_recibo (a de 11 args)';
  END IF;
  -- Resolver vigente e posse: existem, SECURITY DEFINER, sem DEFAULT, só service_role entre as roles da aplicação.
  FOREACH v_r IN ARRAY ARRAY[c_res11, c_apl9] LOOP
    IF to_regprocedure(v_r) IS NULL THEN
      RAISE EXCEPTION 'D3 FALHOU: % sumiu — o DROP pegou a assinatura errada', v_r;
    END IF;
    IF NOT (SELECT prosecdef AND pronargdefaults = 0 FROM pg_catalog.pg_proc WHERE oid = to_regprocedure(v_r))
       OR NOT has_function_privilege('service_role', v_r, 'EXECUTE')
       OR has_function_privilege('authenticated', v_r, 'EXECUTE')
       OR has_function_privilege('anon', v_r, 'EXECUTE') THEN
      RAISE EXCEPTION 'D3 FALHOU: % perdeu DEFINER/sem-default/ACL so-service_role', v_r;
    END IF;
  END LOOP;
  -- Núcleo de 8 args: existe, INVOKER, ninguém da aplicação executa direto.
  IF to_regprocedure(c_apl8) IS NULL
     OR (SELECT prosecdef FROM pg_catalog.pg_proc WHERE oid = to_regprocedure(c_apl8))
     OR has_function_privilege('service_role', c_apl8, 'EXECUTE')
     OR has_function_privilege('authenticated', c_apl8, 'EXECUTE')
     OR has_function_privilege('anon', c_apl8, 'EXECUTE') THEN
    RAISE EXCEPTION 'D4 FALHOU: o nucleo aplicar_edicao_pedido_omie de 8 args sumiu ou abriu o ACL';
  END IF;
END
$post$;

COMMIT;
