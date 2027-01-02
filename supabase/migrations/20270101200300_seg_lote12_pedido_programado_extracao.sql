-- Scanner de segurança do Lovable, lote 12 (F5) — extração de pedido programado: só reextrai quem está em extração,
-- e a gravação é uma transação só.
-- A edge pedido-programado-extrair aceitava QUALQUER pedido: chamada com o id de um pedido ativo, concluído ou
-- cancelado, apagava os itens sem envio, regravava e devolvia o pedido a 'ativo' — e, se falhasse no meio (itens
-- apagados, insert recusado), deixava o pedido sem itens e marcado como erro. Três funções, só para o service_role:
--   pedido_programado_extracao_reservar — antes de gastar IA: só 'extraindo' ou 'erro_extracao' reservam; a reserva
--     grava uma tentativa (uuid) no pedido e o deixa 'extraindo'. Uma reserva nova supera a anterior.
--   pedido_programado_extracao_gravar — itens e cabeçalho numa transação, com o pedido travado e o estado revalidado:
--     só grava se o pedido ainda está 'extraindo' COM a tentativa de quem chama.
--   pedido_programado_extracao_falhar — marca 'erro_extracao' só se a tentativa ainda é a vigente: o erro de uma
--     tentativa superada não derruba o pedido que outra tentativa já ativou.
-- Coluna nova: pedidos_programados.extracao_tentativa (uuid, nula fora de uma extração em curso).
-- Medido em prod (psql-ro, 2027-01-01): pedidos_programados e pedidos_programados_itens existem; o front só chama a
-- edge logo depois de criar o pedido 'extraindo'. Prova: db/test-seg-lote12-pedido-programado.sh.
-- Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

ALTER TABLE public.pedidos_programados ADD COLUMN IF NOT EXISTS extracao_tentativa uuid;

CREATE OR REPLACE FUNCTION public.pedido_programado_extracao_reservar(p_pedido_id uuid)
 RETURNS TABLE(resultado text, tentativa uuid, status_atual text)
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_tentativa uuid;
  v_status    text;
BEGIN
  UPDATE public.pedidos_programados AS p
     SET status = 'extraindo', erro_motivo = NULL, extracao_tentativa = pg_catalog.gen_random_uuid()
   WHERE p.id = p_pedido_id AND p.status IN ('extraindo', 'erro_extracao')
  RETURNING p.extracao_tentativa INTO v_tentativa;
  IF v_tentativa IS NOT NULL THEN
    RETURN QUERY SELECT 'reservado'::text, v_tentativa, 'extraindo'::text;
    RETURN;
  END IF;
  SELECT p.status INTO v_status FROM public.pedidos_programados p WHERE p.id = p_pedido_id;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'inexistente'::text, NULL::uuid, NULL::text;
  ELSE
    RETURN QUERY SELECT 'estado_invalido'::text, NULL::uuid, v_status;
  END IF;
END
$function$;

CREATE OR REPLACE FUNCTION public.pedido_programado_extracao_gravar(
  p_pedido_id uuid, p_tentativa uuid, p_cabecalho jsonb, p_itens jsonb)
 RETURNS TABLE(resultado text, itens integer)
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_status    text;
  v_tentativa uuid;
  v_numero    text := pg_catalog.btrim(p_cabecalho->>'numero_pedido_compra');
  v_n         integer;
BEGIN
  IF p_tentativa IS NULL THEN
    RAISE EXCEPTION 'pedido_programado_extracao_gravar: tentativa obrigatoria' USING ERRCODE = '22004';
  END IF;
  IF v_numero IS NULL OR v_numero = '' THEN
    RAISE EXCEPTION 'pedido_programado_extracao_gravar: numero do pedido de compra obrigatorio' USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NULL OR pg_catalog.jsonb_typeof(p_itens) <> 'array' OR pg_catalog.jsonb_array_length(p_itens) = 0 THEN
    RAISE EXCEPTION 'pedido_programado_extracao_gravar: lista de itens vazia ou invalida' USING ERRCODE = '22023';
  END IF;

  -- Trava o pedido e revalida: só a tentativa vigente, com o pedido ainda em extração, grava.
  SELECT p.status, p.extracao_tentativa INTO v_status, v_tentativa
    FROM public.pedidos_programados p WHERE p.id = p_pedido_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN QUERY SELECT 'inexistente'::text, 0;
    RETURN;
  END IF;
  IF v_status <> 'extraindo' OR v_tentativa IS DISTINCT FROM p_tentativa THEN
    RETURN QUERY SELECT 'tentativa_superada'::text, 0;
    RETURN;
  END IF;

  DELETE FROM public.pedidos_programados_itens i
   WHERE i.pedido_programado_id = p_pedido_id AND i.envio_id IS NULL;

  INSERT INTO public.pedidos_programados_itens
    (pedido_programado_id, codigo_item_cliente, num_ordem_cliente, descricao_cliente, quantidade, unidade,
     data_entrega_cliente, cod_forn, preco_pdf, preco_final, mapa_id)
  SELECT p_pedido_id, x.codigo_item_cliente, x.num_ordem_cliente, x.descricao_cliente, x.quantidade, x.unidade,
         x.data_entrega_cliente, x.cod_forn, x.preco_pdf, x.preco_final, x.mapa_id
    FROM pg_catalog.jsonb_to_recordset(p_itens) AS x(
           codigo_item_cliente text, num_ordem_cliente text, descricao_cliente text, quantidade numeric, unidade text,
           data_entrega_cliente date, cod_forn text, preco_pdf numeric, preco_final numeric, mapa_id uuid);
  GET DIAGNOSTICS v_n = ROW_COUNT;

  UPDATE public.pedidos_programados AS p
     SET numero_pedido_compra = v_numero,
         versao = p_cabecalho->>'versao',
         data_emissao_cliente = (p_cabecalho->>'data_emissao_cliente')::date,
         status = 'ativo',
         erro_motivo = NULL,
         extracao_bruta = p_cabecalho->'extracao_bruta',
         extracao_tentativa = NULL
   WHERE p.id = p_pedido_id;

  RETURN QUERY SELECT 'gravado'::text, v_n;
END
$function$;

CREATE OR REPLACE FUNCTION public.pedido_programado_extracao_falhar(p_pedido_id uuid, p_tentativa uuid, p_motivo text)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  UPDATE public.pedidos_programados AS p
     SET status = 'erro_extracao', erro_motivo = pg_catalog.left(p_motivo, 2000), extracao_tentativa = NULL
   WHERE p.id = p_pedido_id AND p.status = 'extraindo' AND p.extracao_tentativa = p_tentativa;
  RETURN FOUND;
END
$function$;

REVOKE ALL ON FUNCTION public.pedido_programado_extracao_reservar(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pedido_programado_extracao_gravar(uuid, uuid, jsonb, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pedido_programado_extracao_falhar(uuid, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pedido_programado_extracao_reservar(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.pedido_programado_extracao_gravar(uuid, uuid, jsonb, jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.pedido_programado_extracao_falhar(uuid, uuid, text) TO service_role;

DO $pos$
DECLARE
  f regprocedure;
  r record;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute WHERE attrelid = to_regclass('public.pedidos_programados')
                   AND attname = 'extracao_tentativa' AND NOT attisdropped AND atttypid = 'uuid'::regtype) THEN
    RAISE EXCEPTION 'POS FALHOU: pedidos_programados sem a coluna extracao_tentativa (uuid)';
  END IF;
  FOR r IN SELECT * FROM (VALUES
      ('public.pedido_programado_extracao_reservar(uuid)', 'aebc0b30852239fd14894abe6c042677'),
      ('public.pedido_programado_extracao_gravar(uuid,uuid,jsonb,jsonb)', 'd59f84e4e0ca7fdccad1fbac86d41132'),
      ('public.pedido_programado_extracao_falhar(uuid,uuid,text)', '8b494ff9cc4b66a55b45d72f87d7e23b')) v(assinatura, md5_corpo) LOOP
    f := to_regprocedure(r.assinatura);
    IF f IS NULL THEN RAISE EXCEPTION 'POS FALHOU: % ausente', r.assinatura; END IF;
    IF (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = f) IS DISTINCT FROM r.md5_corpo THEN
      RAISE EXCEPTION 'POS FALHOU: corpo de % diferente do provado', r.assinatura;
    END IF;
    IF (SELECT prosecdef FROM pg_catalog.pg_proc WHERE oid = f)
       OR (SELECT proconfig FROM pg_catalog.pg_proc WHERE oid = f) IS DISTINCT FROM ARRAY['search_path=""'] THEN
      RAISE EXCEPTION 'POS FALHOU: % deveria ser INVOKER com search_path vazio', r.assinatura;
    END IF;
    IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE')
       OR has_function_privilege('public', f, 'EXECUTE') OR NOT has_function_privilege('service_role', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: ACL de % (so service_role executa)', r.assinatura;
    END IF;
  END LOOP;
END
$pos$;
