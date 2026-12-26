-- Meta manual por item (ponto de pedido + estoque máximo) que o recálculo NÃO altera.
--
-- Antes: "Editar valores manualmente" na ficha do item gravava ponto_pedido/estoque_maximo, e o recálculo
-- diário sobrescrevia. O pin (reposicao_param_pin) só vale enquanto a sugestão for IGUAL à rejeitada.
--
-- Agora: meta_manual_* em sku_parametros é a decisão humana. A garantia é o gatilho BEFORE (vale para todos
-- os escritores: recálculo, cold-start, preenchimento, promoção, substituição e a tela). O recálculo é
-- recriado só para o LOG não dizer 'aplicado' (o item fixado fica fora do log). Desfixar = NULL nas duas.
-- Usuário que tenta trocar o ponto/máximo de um item fixado sem mexer na meta recebe ERRO (senão a tela
-- diria "salvo" sem ter salvo); rotina do sistema (auth.uid() nulo) é contida em silêncio.
-- Limite: item com política WP ativa segue a política (o motor lê dw.pp_ef antes de sp.ponto_pedido).
SET LOCAL lock_timeout = '10s';
LOCK TABLE public.sku_parametros IN ACCESS EXCLUSIVE MODE;

DO $pre$
DECLARE v text;
BEGIN
  SELECT md5(prosrc) INTO v FROM pg_proc WHERE oid = 'public.atualizar_parametros_numericos_skus(text,uuid)'::regprocedure;
  IF v NOT IN ('8207508fb5b5ac9f551b6cd60f3e4011','6689c2929ce5efa253681b3f5185b5a8') THEN
    RAISE EXCEPTION 'PRE FALHOU: atualizar_parametros_numericos_skus mudou em producao (md5 %)', v; END IF;
  SELECT md5(prosrc) INTO v FROM pg_proc WHERE oid = 'public.reverter_parametro_auto(uuid)'::regprocedure;
  IF v NOT IN ('b25631486db63f6bbcd660a3061472ed','35d3b1e6c2b8a828dd10a61d39068e87') THEN
    RAISE EXCEPTION 'PRE FALHOU: reverter_parametro_auto mudou em producao (md5 %)', v; END IF;
END
$pre$;

ALTER TABLE public.sku_parametros
  ADD COLUMN IF NOT EXISTS meta_manual_ponto_pedido numeric,
  ADD COLUMN IF NOT EXISTS meta_manual_estoque_maximo numeric,
  ADD COLUMN IF NOT EXISTS meta_manual_em timestamptz,
  ADD COLUMN IF NOT EXISTS meta_manual_por uuid;

ALTER TABLE public.sku_parametros DROP CONSTRAINT IF EXISTS sku_parametros_meta_manual_valida;
ALTER TABLE public.sku_parametros ADD CONSTRAINT sku_parametros_meta_manual_valida CHECK (
  (meta_manual_ponto_pedido IS NULL AND meta_manual_estoque_maximo IS NULL)
  OR (meta_manual_ponto_pedido IS NOT NULL AND meta_manual_estoque_maximo IS NOT NULL
      AND meta_manual_ponto_pedido >= 0
      AND meta_manual_estoque_maximo > 0
      AND meta_manual_estoque_maximo >= meta_manual_ponto_pedido
      AND meta_manual_estoque_maximo < 'Infinity'::numeric));

COMMENT ON COLUMN public.sku_parametros.meta_manual_ponto_pedido IS
  'Ponto de pedido fixado por humano; NULL = segue o cálculo. Imposto pelo gatilho sku_parametros_impor_meta_manual.';
COMMENT ON COLUMN public.sku_parametros.meta_manual_estoque_maximo IS
  'Estoque máximo fixado por humano; anda sempre junto com meta_manual_ponto_pedido.';

CREATE OR REPLACE FUNCTION public.trg_sku_parametros_impor_meta_manual()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  -- Autoria: carimbada aqui, nunca aceita do cliente.
  IF NEW.meta_manual_ponto_pedido IS NULL AND NEW.meta_manual_estoque_maximo IS NULL THEN
    NEW.meta_manual_em := NULL;
    NEW.meta_manual_por := NULL;
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.meta_manual_em := now();
    NEW.meta_manual_por := auth.uid();
  ELSIF NEW.meta_manual_ponto_pedido IS DISTINCT FROM OLD.meta_manual_ponto_pedido
     OR NEW.meta_manual_estoque_maximo IS DISTINCT FROM OLD.meta_manual_estoque_maximo THEN
    NEW.meta_manual_em := now();
    NEW.meta_manual_por := auth.uid();
  ELSE
    NEW.meta_manual_em := OLD.meta_manual_em;
    NEW.meta_manual_por := OLD.meta_manual_por;
    IF auth.uid() IS NOT NULL
       AND (NEW.ponto_pedido IS DISTINCT FROM NEW.meta_manual_ponto_pedido
            OR NEW.estoque_maximo IS DISTINCT FROM NEW.meta_manual_estoque_maximo) THEN
      RAISE EXCEPTION 'Meta fixada no item % (%): desmarque "Fixar" na ficha do item antes de mudar o ponto de pedido ou o máximo.',
        NEW.sku_codigo_omie, COALESCE(NEW.sku_descricao, 'sem descrição') USING ERRCODE = 'P0001';
    END IF;
  END IF;
  -- Meio par (só uma das duas) não é imposto: o CHECK rejeita a linha.
  IF NEW.meta_manual_ponto_pedido IS NOT NULL AND NEW.meta_manual_estoque_maximo IS NOT NULL THEN
    NEW.ponto_pedido := NEW.meta_manual_ponto_pedido;
    NEW.estoque_maximo := NEW.meta_manual_estoque_maximo;
    -- Nunca acima do ponto. Ausente continua ausente (LEAST ignoraria o NULL e fabricaria um número).
    IF NEW.estoque_minimo > NEW.meta_manual_ponto_pedido THEN
      NEW.estoque_minimo := NEW.meta_manual_ponto_pedido; END IF;
    IF NEW.estoque_seguranca > NEW.meta_manual_ponto_pedido THEN
      NEW.estoque_seguranca := NEW.meta_manual_ponto_pedido; END IF;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.trg_sku_parametros_impor_meta_manual() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS sku_parametros_impor_meta_manual ON public.sku_parametros;
CREATE TRIGGER sku_parametros_impor_meta_manual
  BEFORE INSERT OR UPDATE ON public.sku_parametros
  FOR EACH ROW EXECUTE FUNCTION public.trg_sku_parametros_impor_meta_manual();

CREATE OR REPLACE FUNCTION public.atualizar_parametros_numericos_skus(p_empresa text, p_run_id uuid DEFAULT NULL::uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  atualizados int := 0;
  v_mult numeric := COALESCE((SELECT value::numeric FROM public.company_config WHERE key='param_auto_fusivel_mult'), 3);
BEGIN
  PERFORM set_config('app.param_auto', CASE WHEN p_run_id IS NULL THEN 'manual' ELSE 'auto' END, true);

  DROP TABLE IF EXISTS tmp_param_decidido;
  CREATE TEMP TABLE tmp_param_decidido ON COMMIT DROP AS
  WITH base AS (
    SELECT sp.id, sp.empresa, sp.sku_codigo_omie,
           sp.ponto_pedido AS pp_antes, sp.estoque_minimo AS min_antes, sp.estoque_maximo AS max_antes,
           sp.estoque_seguranca AS ss_antes, sp.cobertura_alvo_dias AS cob_antes,
           sp.habilitado_reposicao_automatica AS habilitado,
           COALESCE(sp.tipo_reposicao,'automatica') AS tipo,
           sp.meta_manual_ponto_pedido IS NOT NULL AS meta_fixada,  -- [META MANUAL]
           v.sku_descricao, v.fornecedor_nome,
           v.estoque_minimo_sugerido AS min_sug, v.ponto_pedido_sugerido AS pp_sug,
           v.estoque_maximo_sugerido AS max_sug, v.estoque_seguranca_sugerido AS ss_sug,
           v.cobertura_alvo_dias AS cob_sug,
           v.demanda_media_diaria, v.demanda_sigma_diario, v.coef_variacao_ordem, v.num_ordens,
           v.valor_total_90d, v.lead_time_medio, v.lead_time_desvio, v.lt_p95_dias, v.fonte_leadtime,
           v.z_aplicado, v.classe_consolidada,
           pin.ponto_pedido_rejeitado, pin.estoque_maximo_rejeitado
    FROM public.sku_parametros sp
    JOIN public.v_sku_parametros_sugeridos v
      ON v.empresa = sp.empresa AND v.sku_codigo_omie = sp.sku_codigo_omie
    LEFT JOIN public.reposicao_param_pin pin
      ON pin.empresa = sp.empresa AND pin.sku_codigo_omie = sp.sku_codigo_omie::text
    WHERE sp.empresa = p_empresa
  )
  SELECT b.*,
    CASE
      WHEN b.pp_sug IS NULL OR b.max_sug IS NULL OR b.min_sug IS NULL
           OR b.ss_sug IS NULL OR b.cob_sug IS NULL THEN 'sem_mudanca'
      WHEN b.meta_fixada THEN 'meta_manual'  -- [META MANUAL] nada a aplicar nem a logar; só sai quando o humano desfixa
      WHEN b.pp_sug = 'NaN'::numeric OR b.max_sug = 'NaN'::numeric OR b.min_sug = 'NaN'::numeric
           OR b.ss_sug = 'NaN'::numeric OR b.cob_sug = 'NaN'::numeric
           OR b.min_sug < 0 OR b.pp_sug < 0 OR b.max_sug < 0 OR b.ss_sug < 0
           OR b.max_sug < b.pp_sug OR b.pp_sug < b.min_sug OR b.cob_sug <= 0 THEN 'bloqueado_validacao'
      WHEN b.max_antes IS NULL OR b.max_antes <= 0 THEN 'bloqueado_validacao'
      WHEN b.ponto_pedido_rejeitado IS NOT NULL
           AND round(b.pp_sug) = round(b.ponto_pedido_rejeitado)
           AND round(b.max_sug) = round(b.estoque_maximo_rejeitado) THEN 'pinado'
      WHEN round(b.pp_sug) = round(b.pp_antes) AND round(b.max_sug) = round(b.max_antes) THEN 'sem_mudanca'
      WHEN b.max_antes > 0 AND round(b.max_sug) > v_mult * round(b.max_antes) THEN 'segurado'
      ELSE 'aplicado'
    END AS status
  FROM base b;

  UPDATE public.sku_parametros sp SET
    sku_descricao = CASE WHEN NULLIF(trim(sp.sku_descricao), '') IS NULL THEN d.sku_descricao ELSE sp.sku_descricao END,  -- o nome é do catálogo (atualizar_descricao_sku_parametros); daqui só preenche o vazio
    fornecedor_nome = COALESCE(d.fornecedor_nome, sp.fornecedor_nome),
    demanda_media_diaria = d.demanda_media_diaria,
    demanda_desvio_padrao = d.demanda_sigma_diario,
    demanda_coef_variacao = d.coef_variacao_ordem,
    demanda_dias_com_movimento = d.num_ordens,
    valor_vendido_90d = d.valor_total_90d,
    lt_medio_dias_uteis = d.lead_time_medio,
    lt_desvio_padrao_dias = d.lead_time_desvio,
    lt_p95_dias = d.lt_p95_dias,
    fonte_leadtime = d.fonte_leadtime,
    z_score = d.z_aplicado,
    estoque_seguranca   = CASE WHEN d.status='aplicado' THEN d.ss_sug  ELSE sp.estoque_seguranca END,
    ponto_pedido        = CASE WHEN d.status='aplicado' THEN d.pp_sug  ELSE sp.ponto_pedido END,
    estoque_minimo      = CASE WHEN d.status='aplicado' THEN d.min_sug ELSE sp.estoque_minimo END,
    cobertura_alvo_dias = CASE WHEN d.status='aplicado' THEN d.cob_sug ELSE sp.cobertura_alvo_dias END,
    estoque_maximo      = CASE WHEN d.status='aplicado' THEN d.max_sug ELSE sp.estoque_maximo END,
    ultima_atualizacao_calculo = NOW()
  FROM tmp_param_decidido d WHERE sp.id = d.id;

  SELECT count(*) FILTER (WHERE status='aplicado') INTO atualizados FROM tmp_param_decidido;

  DELETE FROM public.reposicao_param_pin p
  USING tmp_param_decidido d
  WHERE p.empresa = d.empresa AND p.sku_codigo_omie = d.sku_codigo_omie::text
    AND d.status = 'aplicado' AND d.ponto_pedido_rejeitado IS NOT NULL;

  IF p_run_id IS NOT NULL THEN
    INSERT INTO public.reposicao_param_auto_log (
      run_id, empresa, sku_codigo_omie, sku_descricao, status,
      ponto_pedido_antes, ponto_pedido_depois, estoque_minimo_antes, estoque_minimo_depois,
      estoque_maximo_antes, estoque_maximo_depois, estoque_seguranca_antes, estoque_seguranca_depois,
      cobertura_antes, cobertura_depois,
      ponto_pedido_sugerido, estoque_maximo_sugerido,   -- NOVO: o que o cálculo propôs (p/ segurado = o barrado)
      demanda_media_diaria, lt_medio_dias_uteis, classe_consolidada, z_score
    )
    SELECT p_run_id, d.empresa, d.sku_codigo_omie::text, d.sku_descricao, d.status,
      d.pp_antes,  CASE WHEN d.status='aplicado' THEN d.pp_sug  ELSE d.pp_antes END,
      d.min_antes, CASE WHEN d.status='aplicado' THEN d.min_sug ELSE d.min_antes END,
      d.max_antes, CASE WHEN d.status='aplicado' THEN d.max_sug ELSE d.max_antes END,
      d.ss_antes,  CASE WHEN d.status='aplicado' THEN d.ss_sug  ELSE d.ss_antes END,
      d.cob_antes, CASE WHEN d.status='aplicado' THEN d.cob_sug ELSE d.cob_antes END,
      d.pp_sug, d.max_sug,   -- NOVO: sugerido cru (independe do status; p/ segurado NÃO é depois=antes)
      d.demanda_media_diaria, d.lead_time_medio, d.classe_consolidada, d.z_aplicado
    FROM tmp_param_decidido d
    WHERE d.status IN ('aplicado','segurado','pinado','bloqueado_validacao')
      AND d.habilitado = true AND d.tipo = 'automatica';

    WITH em_transito AS (
      SELECT pcs2.empresa, pci.sku_codigo_omie::text AS sku_codigo_omie, SUM(pci.qtde_final) AS qtde
      FROM public.pedido_compra_item pci
      JOIN public.pedido_compra_sugerido pcs2 ON pcs2.id = pci.pedido_id
      WHERE pcs2.empresa = p_empresa
        AND pcs2.status IN ('aprovado_aguardando_disparo','disparado','disparado_simulado','concluido_recebido')  -- [SIMULADO] PO real do dry_run
        AND pcs2.data_ciclo >= ((now() AT TIME ZONE 'America/Sao_Paulo')::date - INTERVAL '7 days')
      GROUP BY pcs2.empresa, pci.sku_codigo_omie
    ),
    posicao AS (
      SELECT l.id AS log_id,
             (COALESCE(sea.estoque_fisico,0) + COALESCE(sea.estoque_pendente_entrada,0)
                + COALESCE(et.qtde,0)) AS pos,
             ip.custo, ip.custo_fonte
      FROM public.reposicao_param_auto_log l
      LEFT JOIN public.sku_estoque_atual sea
        ON sea.empresa = l.empresa AND sea.sku_codigo_omie = l.sku_codigo_omie
      LEFT JOIN em_transito et
        ON et.empresa = l.empresa AND et.sku_codigo_omie = l.sku_codigo_omie
      LEFT JOIN LATERAL (
        SELECT CASE WHEN ip0.cmc > 0 THEN ip0.cmc
                    WHEN ip0.preco_medio > 0 THEN ip0.preco_medio
                    ELSE NULL END AS custo,
               CASE WHEN ip0.cmc > 0 THEN 'cmc'
                    WHEN ip0.preco_medio > 0 THEN 'preco_medio'
                    ELSE NULL END AS custo_fonte
        FROM public.inventory_position ip0
        WHERE ip0.omie_codigo_produto::text = l.sku_codigo_omie
          AND ip0.account = lower(p_empresa)
        LIMIT 1
      ) ip ON true
      WHERE l.run_id = p_run_id
        AND l.status IN ('aplicado','segurado')
    )
    UPDATE public.reposicao_param_auto_log l SET
      custo_unitario   = p.custo,
      custo_fonte      = p.custo_fonte,
      qtde_compra_antes  = CASE WHEN p.pos <= l.ponto_pedido_antes  THEN GREATEST(0, l.estoque_maximo_antes  - p.pos) ELSE 0 END,
      qtde_compra_depois = CASE WHEN p.pos <= l.ponto_pedido_depois THEN GREATEST(0, l.estoque_maximo_depois - p.pos) ELSE 0 END,
      impacto_rs = CASE WHEN p.custo IS NULL THEN NULL ELSE
        ( (CASE WHEN p.pos <= l.ponto_pedido_depois THEN GREATEST(0, l.estoque_maximo_depois - p.pos) ELSE 0 END)
        - (CASE WHEN p.pos <= l.ponto_pedido_antes  THEN GREATEST(0, l.estoque_maximo_antes  - p.pos) ELSE 0 END)
        ) * p.custo END
    FROM posicao p
    WHERE l.id = p.log_id;
  END IF;

  RETURN atualizados;
END;
$function$;

CREATE OR REPLACE FUNCTION public.reverter_parametro_auto(p_log_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE r record; v_uid uuid := auth.uid();
BEGIN
  IF private.cap_compras_escrever(v_uid) IS NOT TRUE THEN RAISE EXCEPTION 'sem permissão'; END IF;
  SELECT * INTO r FROM public.reposicao_param_auto_log
    WHERE id=p_log_id AND status='aplicado' AND revertido_em IS NULL;
  IF NOT FOUND THEN RETURN 'nao_encontrado'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.sku_parametros sp
    WHERE sp.empresa=r.empresa AND sp.sku_codigo_omie::text=r.sku_codigo_omie
      AND round(COALESCE(sp.ponto_pedido,-1))      = round(COALESCE(r.ponto_pedido_depois,-1))
      AND round(COALESCE(sp.estoque_maximo,-1))    = round(COALESCE(r.estoque_maximo_depois,-1))
      AND round(COALESCE(sp.estoque_minimo,-1))    = round(COALESCE(r.estoque_minimo_depois,-1))
      AND round(COALESCE(sp.estoque_seguranca,-1)) = round(COALESCE(r.estoque_seguranca_depois,-1))
      AND round(COALESCE(sp.cobertura_alvo_dias,-1))= round(COALESCE(r.cobertura_depois,-1))
  ) THEN RETURN 'conflito'; END IF;
  -- [META MANUAL] item fixado: o gatilho manteria a meta e isto responderia 'revertido' sem reverter nada.
  IF EXISTS (SELECT 1 FROM public.sku_parametros sp
             WHERE sp.empresa=r.empresa AND sp.sku_codigo_omie::text=r.sku_codigo_omie
               AND sp.meta_manual_ponto_pedido IS NOT NULL) THEN RETURN 'conflito'; END IF;
  UPDATE public.sku_parametros sp SET
    ponto_pedido=r.ponto_pedido_antes, estoque_minimo=r.estoque_minimo_antes,
    estoque_maximo=r.estoque_maximo_antes, estoque_seguranca=r.estoque_seguranca_antes,
    cobertura_alvo_dias=r.cobertura_antes, ultima_atualizacao_calculo=now()
  WHERE sp.empresa=r.empresa AND sp.sku_codigo_omie::text=r.sku_codigo_omie;
  INSERT INTO public.reposicao_param_pin (empresa, sku_codigo_omie, ponto_pedido_rejeitado, estoque_maximo_rejeitado, pinado_por)
    VALUES (r.empresa, r.sku_codigo_omie, round(r.ponto_pedido_depois), round(r.estoque_maximo_depois), v_uid)
    ON CONFLICT (empresa, sku_codigo_omie) DO UPDATE
      SET ponto_pedido_rejeitado=excluded.ponto_pedido_rejeitado,
          estoque_maximo_rejeitado=excluded.estoque_maximo_rejeitado, pinado_em=now(), pinado_por=v_uid;
  UPDATE public.reposicao_param_auto_log SET revertido_em=now(), revertido_por=v_uid WHERE id=p_log_id;
  RETURN 'revertido';
END;
$function$;

NOTIFY pgrst, 'reload schema';

DO $post$
BEGIN
  IF (SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='sku_parametros'
      AND column_name IN ('meta_manual_ponto_pedido','meta_manual_estoque_maximo','meta_manual_em','meta_manual_por')) <> 4 THEN
    RAISE EXCEPTION 'POS FALHOU: colunas da meta manual ausentes'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.sku_parametros'::regclass
      AND conname='sku_parametros_meta_manual_valida' AND convalidated) THEN
    RAISE EXCEPTION 'POS FALHOU: CHECK da meta manual ausente'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid='public.sku_parametros'::regclass
      AND tgname='sku_parametros_impor_meta_manual' AND tgenabled='O') THEN
    RAISE EXCEPTION 'POS FALHOU: gatilho da meta manual ausente ou desligado'; END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid='public.atualizar_parametros_numericos_skus(text,uuid)'::regprocedure) <> '6689c2929ce5efa253681b3f5185b5a8' THEN
    RAISE EXCEPTION 'POS FALHOU: recalculo sem a meta manual'; END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid='public.reverter_parametro_auto(uuid)'::regprocedure) <> '35d3b1e6c2b8a828dd10a61d39068e87' THEN
    RAISE EXCEPTION 'POS FALHOU: reverter sem a meta manual'; END IF;
END
$post$;
