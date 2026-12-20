-- ╔══════════════════════════════════════════════════════════════════════════════════════╗
-- ║ VÍNCULO MANUAL: pedido #4955 (portal 2157050) ↔ PO 1358 do Omie (2026-12-20)          ║
-- ╚══════════════════════════════════════════════════════════════════════════════════════╝
-- Decisão do founder (chat, 2026-12-20): "Vincular e corrigir".
--
-- O CASO: o disparo do app falhou em 07/12 15:31 (produto PRD03710 "BASE BRIL 30 GOLF TRANSP
-- WFOT.6857GL" DESATIVADO no Omie). ~19 min depois o PO 1358 foi lançado À MÃO, com o contrato
-- 2157050, o produto ativo equivalente (PRD02875 "BASE TEXT TRANSP GOLF30 WFOT.6857GL" — mesmo
-- código do fornecedor) e preço de NF (R$ 755 contra R$ 695,98 do app). NF 963994 faturada
-- 15/12, recebida 17/12; portal: "3 - Atendido Total". A porta automática
-- (`sayerlack_vincular_po_manual`) recusa por `conteudo_divergente` — CORRETAMENTE: SKU e valor
-- diferem. O humano olhou e atesta que é a mesma compra; este arquivo é esse atestado.
--
-- O QUE GRAVA: os MESMOS campos que a porta grava ao vincular (omie_pedido_compra_*, status
-- `disparado`, claim limpo) + a trilha em `acoes_execucoes` com ANTES/DEPOIS. As guardas de
-- contrato/dono/claim/espelho da porta são repetidas aqui — só o passo de CONTEÚDO é dispensado
-- (e a divergência vai registrada na trilha).
-- IDEMPOTENTE: já vinculado ao PO 1358 ⇒ no-op (nem UPDATE nem trilha nova); qualquer outro
-- estado inesperado ⇒ RAISE (nada gravado).
-- APLICAR: bun run db:aplicar db/vincular-pedido-4955-po-1358-20261220.sql (--ensaio antes).

DO $vinculo$
DECLARE
  c_pedido  constant bigint := 4955;
  c_proto   constant text   := '2157050';
  c_po_cod  constant text   := '12222206168';
  r         public.pedido_compra_sugerido%ROWTYPE;
  v_po      public.purchase_orders_tracking%ROWTYPE;
  v_cands   int;
  v_dono    bigint;
  v_sync_st text;
  v_sync_em timestamptz;
  v_n       int;
BEGIN
  SELECT * INTO r FROM public.pedido_compra_sugerido WHERE id = c_pedido FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'VINCULO-4955: pedido ausente'; END IF;

  IF btrim(COALESCE(r.omie_pedido_compra_id, '')) = c_po_cod THEN
    RAISE NOTICE 'VINCULO-4955: já vinculado ao PO 1358 — no-op';
    RETURN;
  END IF;

  IF r.empresa IS DISTINCT FROM 'OBEN' OR btrim(COALESCE(r.portal_protocolo, '')) <> c_proto THEN
    RAISE EXCEPTION 'VINCULO-4955: pedido não é o OBEN/2157050 esperado';
  END IF;
  IF NULLIF(NULLIF(btrim(COALESCE(r.omie_pedido_compra_id, '')), ''), '0') IS NOT NULL THEN
    RAISE EXCEPTION 'VINCULO-4955: pedido já tem OUTRO PO (%)', r.omie_pedido_compra_id;
  END IF;
  IF r.status IS DISTINCT FROM 'falha_envio' THEN
    RAISE EXCEPTION 'VINCULO-4955: status mudou (%), esperado falha_envio', r.status;
  END IF;
  IF r.disparo_claim_em IS NOT NULL THEN
    RAISE EXCEPTION 'VINCULO-4955: claim de disparo aberto desde %', r.disparo_claim_em;
  END IF;

  -- Contrato: exatamente UM PO vivo no espelho com o token 2157050, e é o 1358.
  SELECT count(*) INTO v_cands
    FROM public.purchase_orders_tracking t
   WHERE t.empresa::text = 'OBEN'
     AND t.status::text IS DISTINCT FROM 'CANCELADO'
     AND c_proto = ANY (SELECT btrim(x) FROM unnest(string_to_array(t.numero_contrato_fornecedor, '/')) AS x);
  IF v_cands <> 1 THEN
    RAISE EXCEPTION 'VINCULO-4955: % PO(s) vivos com o contrato 2157050 (esperado 1)', v_cands;
  END IF;
  SELECT t.* INTO v_po FROM public.purchase_orders_tracking t
   WHERE t.empresa::text = 'OBEN' AND t.omie_codigo_pedido::text = c_po_cod FOR UPDATE;
  IF NOT FOUND OR v_po.status::text = 'CANCELADO' OR v_po.numero_pedido::text <> '1358'
     OR NOT (c_proto = ANY (SELECT btrim(x) FROM unnest(string_to_array(v_po.numero_contrato_fornecedor, '/')) AS x)) THEN
    RAISE EXCEPTION 'VINCULO-4955: PO 1358 ausente, cancelado ou sem o contrato 2157050 no espelho';
  END IF;

  -- Dono: o PO não é de outro pedido (nem AFI-<outro>, nem já gravado em outra linha).
  IF btrim(COALESCE(v_po.omie_codigo_integracao, '')) ~ '^AFI-[0-9]+$'
     AND btrim(v_po.omie_codigo_integracao) <> 'AFI-' || c_pedido THEN
    RAISE EXCEPTION 'VINCULO-4955: PO 1358 é do app (%)', v_po.omie_codigo_integracao;
  END IF;
  SELECT p.id INTO v_dono FROM public.pedido_compra_sugerido p
   WHERE p.id <> c_pedido AND btrim(COALESCE(p.omie_pedido_compra_id, '')) = c_po_cod LIMIT 1;
  IF v_dono IS NOT NULL THEN
    RAISE EXCEPTION 'VINCULO-4955: PO 1358 já vinculado ao pedido %', v_dono;
  END IF;

  -- Espelho fresco (mesma régua da porta).
  SELECT s.status, s.last_sync_at INTO v_sync_st, v_sync_em
    FROM public.sync_state s WHERE s.entity_type = 'pedidos_compra' AND s.account = 'oben';
  IF v_sync_em IS NULL OR v_sync_st IS DISTINCT FROM 'complete' OR v_sync_em < now() - interval '2 hours' THEN
    RAISE EXCEPTION 'VINCULO-4955: espelho do Omie desatualizado (% em %)', v_sync_st, v_sync_em;
  END IF;

  UPDATE public.pedido_compra_sugerido
     SET omie_pedido_compra_id = c_po_cod,
         omie_pedido_compra_numero = v_po.numero_pedido,
         omie_registrado_em = now(),
         status = 'disparado',
         disparo_claim_em = NULL,
         disparo_claim_por = NULL,
         atualizado_em = now()
   WHERE id = c_pedido
     AND status = 'falha_envio'
     AND disparo_claim_em IS NULL
     AND NULLIF(NULLIF(btrim(COALESCE(omie_pedido_compra_id, '')), ''), '0') IS NULL;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n <> 1 THEN RAISE EXCEPTION 'VINCULO-4955: UPDATE pegou % linha(s)', v_n; END IF;

  INSERT INTO public.acoes_execucoes (acao, origem, executado_por, executado_por_nome, iniciado_em, finalizado_em, status, detalhes)
  VALUES ('sayerlack_vincular_po_manual', 'manual', NULL, 'founder (vínculo atestado no chat)', now(), now(), 'sucesso',
          jsonb_build_object(
            'pedido_id', c_pedido, 'protocolo', c_proto, 'origem', 'atestado_humano',
            'po_codigo', c_po_cod, 'po_numero', v_po.numero_pedido, 'contrato', v_po.numero_contrato_fornecedor,
            'codigo_integracao', v_po.omie_codigo_integracao, 'po_status_espelho', v_po.status::text,
            'espelho_sync_status', v_sync_st, 'espelho_sync_em', v_sync_em,
            'conteudo', 'divergente_atestado',
            'divergencia', 'app PRD03710 (desativado) 1×216,73 + PRD00117 6×79,875 = 695,98; PO PRD02875 1×209 + PRD00117 6×91 = 755 — mesmo WFOT.6857GL do fornecedor; disparo do app falhou por produto desativado',
            'arquivo', 'db/vincular-pedido-4955-po-1358-20261220.sql',
            'antes', jsonb_build_object('status', r.status, 'omie_pedido_compra_id', r.omie_pedido_compra_id,
                                        'omie_pedido_compra_numero', r.omie_pedido_compra_numero,
                                        'omie_registrado_em', r.omie_registrado_em, 'disparo_claim_em', r.disparo_claim_em),
            'depois', jsonb_build_object('status', 'disparado', 'omie_pedido_compra_id', c_po_cod,
                                         'omie_pedido_compra_numero', v_po.numero_pedido)));
  RAISE NOTICE 'VINCULO-4955: vinculado ao PO 1358';
END
$vinculo$;

-- POSTCONDIÇÃO: o #4955 está vinculado ao PO 1358, `disparado`, fora da fila de atenção, com trilha.
DO $post$
DECLARE
  v_ok    boolean;
  v_trilha int;
BEGIN
  SELECT (btrim(COALESCE(omie_pedido_compra_id, '')) = '12222206168'
          AND status = 'disparado' AND disparo_claim_em IS NULL)
    INTO v_ok FROM public.pedido_compra_sugerido WHERE id = 4955;
  IF v_ok IS NOT TRUE THEN
    RAISE EXCEPTION 'VINCULO-4955 POSTCONDIÇÃO: pedido não ficou vinculado/disparado';
  END IF;
  SELECT count(*) INTO v_trilha FROM public.acoes_execucoes
   WHERE acao = 'sayerlack_vincular_po_manual' AND detalhes->>'pedido_id' = '4955'
     AND detalhes->>'po_codigo' = '12222206168';
  IF v_trilha <> 1 THEN
    RAISE EXCEPTION 'VINCULO-4955 POSTCONDIÇÃO: % trilha(s) do vínculo (esperado 1)', v_trilha;
  END IF;
  RAISE NOTICE 'VINCULO-4955 POSTCONDIÇÃO OK';
END
$post$;
