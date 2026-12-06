-- ============================================================================================================
-- Giro de corante, Fase 2: corretiva pré-piloto da política WP (achados da revisão retroativa do PR 5, #4499).
--
-- Nada é ligado: os 14 WP seguem com tint_politica_wp_config.ativo = false e a chave
-- reposicao_politica_wp_oben_ativo segue como está. Esta migration só endurece o que vale QUANDO o piloto for ligado.
--
--   1. A política deixa de congelar em silêncio (P1-2 da revisão):
--      · tint_politica_wp_alertar(p_agora) — cron SQL próprio, 09:20 UTC, depois do recálculo das 09:10. Para cada WP
--        LIGADO (com o desligador global ligado), grava no canal de alertas de reposição (fornecedor_alerta, tipo
--        'outro', tipo_alerta abaixo; o dispatch-notifications manda por e-mail):
--          politica_wp_congelada        a versão mais nova é inválida (feed_parado e afins): o motor segue na aplicada
--          politica_wp_aceite_pendente  a versão válida mais nova espera aceite (fusível) há ≥ 3 dias
--          politica_wp_recalculo_parado a versão mais nova tem mais de 48 h (o cron do recálculo parou)
--          politica_wp_fora_da_decisao  a âncora do WP ligado saiu da régua do motor depois do ligar (item 3)
--        Um alerta aberto por (tipo_alerta, WP) a cada 7 dias: lembra enquanto durar, sem repetir todo dia.
--      · tint_politica_wp_ligar recusa ligar com a política congelada: versão mais nova inválida ou com mais de 48 h
--        (TP007).
--   2. tint_politica_wp_aceitar e _ligar só aceitam a versão MAIS NOVA gravada do WP (TP006; P2-3).
--   3. tint_politica_wp_ligar recusa o WP cuja âncora cairia fora da decisão do motor (TP005; P2-5): a régua é a
--      tint_politica_wp_fora_da_decisao (nova, só interna), espelho do WHERE de gerar_pedidos_sugeridos_ciclo sobre
--      a âncora — sem âncora QT, sem grupo de equivalência ativo, galão, sem sku_parametros, reposição automática
--      desligada (WP71 e WP88 em prod), manual, sem fornecedor, família não comprada, inativa, 450/405 ml, tipo 04.
--      Ligado assim, o WP seria comprado pelo legado (ou nem isso) sem aviso. A contagem do TP003 tem de ser passada.
--   4. tint_politica_wp_skus_piloto ganha o gate de staff da decisão (P2-7): desligado = vazio; ligado, só
--      service_role, quem tem capacidade de compras ou chamador sem JWT (o pg_cron da oportunidade diária) —
--      antes: qualquer authenticated, inclusive customer.
--   5. As duas tabelas da política: service_role fica só com SELECT (escritores únicos são as funções DEFINER) e a
--      tabela de versões ganha guarda contra TRUNCATE (o trigger append-only é por linha e não o vê).
--
-- Recria 3 funções VIVAS no molde TRAVA → PRE anti-deriva → CREATE → PÓS. Predecessores (md5 do prosrc na PROD,
-- psql-ro 2026-12-06): skus_piloto 1a69dc6ae450a210617282c0204a2c53, aceitar 318b3e681f7dc8c3dc9b60e94aa93110, ligar
-- ddd5ca75db26d9eff6292343e18b4b61 (= corpo da 20261205160000). A decisão, o recálculo e o motor NÃO mudam.
--
-- Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §7.4, §7.5, §8.
-- Prova: db/test-tint-politica-wp-motor.sh (PG17, LC_ALL=C e pt_BR.UTF-8, com falsificação).
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor).
-- ============================================================================================================

-- ── TRAVA, antes de ler: ALTER sem efeito (a volatilidade que já têm) em cada função viva que a PRE guarda ─────
DO $trava$
BEGIN
  IF to_regprocedure('public.tint_politica_wp_skus_piloto(text)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_politica_wp_skus_piloto(text) STABLE;
  END IF;
  IF to_regprocedure('public.tint_politica_wp_aceitar(bigint)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_politica_wp_aceitar(bigint) VOLATILE;
  END IF;
  IF to_regprocedure('public.tint_politica_wp_ligar(bigint, text)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_politica_wp_ligar(bigint, text) VOLATILE;
  END IF;
END
$trava$;

-- ── PRE: md5 EXATO do corpo vivo ∈ {predecessor revisado, este}. Ausente ou outro ABORTA ─────────────────────
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, x.vivo, x.predecessor, x.este
      FROM (VALUES
        ('tint_politica_wp_skus_piloto(text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.tint_politica_wp_skus_piloto(text)')),
         '1a69dc6ae450a210617282c0204a2c53', '7a972912eff895c294b2b6a05c1ca5ac'),
        ('tint_politica_wp_aceitar(bigint)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.tint_politica_wp_aceitar(bigint)')),
         '318b3e681f7dc8c3dc9b60e94aa93110', '435eb5d2d7b2e2a14bf9ff8751759fd8'),
        ('tint_politica_wp_ligar(bigint, text)',
         (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.tint_politica_wp_ligar(bigint, text)')),
         'ddd5ca75db26d9eff6292343e18b4b61', 'eafd16aac41848d030c406b70cea408f')
      ) AS x(alvo, vivo, predecessor, este)
  LOOP
    IF r.vivo IS NULL OR r.vivo NOT IN (r.predecessor, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o predecessor revisado nem este — reconcilie antes de aplicar',
        r.alvo, r.vivo;
    END IF;
  END LOOP;
END
$pre$;

-- ── SKUs dos grupos WP com piloto ligado, agora com o gate da decisão (§8.8) ──────────────────────────────
-- Lido pela oportunidade (normal → oportunidade) e pelo motor (oportunidade → normal), os dois INVOKER: rodam como a
-- edge (service_role), como o comprador com capacidade de compras ou sem JWT (pg_cron). Desligado = vazio ANTES do gate (o legado segue
-- igual para todos); ligado, quem não tem capacidade recebe 42501, como na tint_politica_wp_decisao_em.
CREATE OR REPLACE FUNCTION public.tint_politica_wp_skus_piloto(p_empresa text)
RETURNS TABLE (sku text, sku_par text)
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT COALESCE((SELECT lower(btrim(cc.value)) = 'true' FROM public.company_config cc
                    WHERE cc.key = 'reposicao_politica_wp_' || lower(p_empresa) || '_ativo' LIMIT 1), false) THEN
    RETURN;
  END IF;
  -- Sem JWT (auth.role() nulo) é chamador interno: o pg_cron da oportunidade diária (ciclo_oportunidade_do_dia →
  -- gerar_pedidos_oportunidade_ciclo) roda sem claims, e só papéis com EXECUTE chegam aqui (PUBLIC e anon revogados).
  IF auth.role() IS NOT NULL AND auth.role() <> 'service_role'
     AND NOT COALESCE(private.cap_compras_ler(auth.uid()), false) THEN
    RAISE EXCEPTION 'tint_politica_wp_skus_piloto: sem capacidade de compras' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  WITH ligado AS (
    SELECT cfg.tint_corante_id
      FROM public.tint_politica_wp_config cfg
     WHERE cfg.empresa = p_empresa AND cfg.ativo
  ), membro AS (
    SELECT c.tint_corante_id, c.sku_codigo_omie
      FROM public.tint_estoque_wp_catalogo(p_empresa) c JOIN ligado l ON l.tint_corante_id = c.tint_corante_id
  )
  SELECT m1.sku_codigo_omie, m2.sku_codigo_omie
    FROM membro m1 JOIN membro m2 ON m2.tint_corante_id = m1.tint_corante_id;
END
$$;

-- ── Aceite (§7.4): só master, só a versão MAIS NOVA gravada do WP ──────────────────────────────────────────
-- Aceitar uma versão velha (uma pendente do fusível depois de outra mais nova, ou a válida de antes do feed parar)
-- aplicaria números que o recálculo já substituiu. A mais nova inválida = política congelada (TP007); a mais nova é
-- outra = TP006.
CREATE OR REPLACE FUNCTION public.tint_politica_wp_aceitar(p_politica_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.tint_politica_wp%ROWTYPE;
  v_ult public.tint_politica_wp%ROWTYPE;
BEGIN
  IF NOT COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false) THEN
    RAISE EXCEPTION 'tint_politica_wp_aceitar: só master' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v FROM public.tint_politica_wp WHERE id = p_politica_id FOR UPDATE;
  IF NOT FOUND OR NOT v.valida THEN
    RAISE EXCEPTION 'tint_politica_wp_aceitar: versão % inexistente ou inválida', p_politica_id USING ERRCODE = 'TP004';
  END IF;
  SELECT * INTO v_ult FROM public.tint_politica_wp pw
   WHERE pw.empresa = v.empresa AND pw.tint_corante_id = v.tint_corante_id
   ORDER BY pw.id DESC LIMIT 1;
  IF NOT v_ult.valida THEN
    RAISE EXCEPTION 'tint_politica_wp_aceitar: política de % congelada — a versão mais nova (%) é inválida (%)',
      v.wp_codigo, v_ult.id, v_ult.motivo USING ERRCODE = 'TP007';
  END IF;
  IF v_ult.id <> v.id THEN
    RAISE EXCEPTION 'tint_politica_wp_aceitar: % tem versão mais nova (%) que a % — aceite a mais nova',
      v.wp_codigo, v_ult.id, v.id USING ERRCODE = 'TP006';
  END IF;
  IF v.aplicada_em IS NULL THEN
    UPDATE public.tint_politica_wp SET aceita_por = auth.uid(), aceita_em = now(), aplicada_em = now()
     WHERE id = p_politica_id;
  END IF;
  RETURN jsonb_build_object('politica_wp_id', p_politica_id, 'ja_aplicada', v.aplicada_em IS NOT NULL);
END
$$;

-- ── A régua do motor (§8.8): por que a âncora QT de um WP NÃO cai no ramo da decisão (NULL = cai) ────────────
-- Espelha a CTE `ancora` da tint_politica_wp_decisao_em (âncora pela descrição, conta do depósito, menor SKU) e o
-- WHERE de gerar_pedidos_sugeridos_ciclo sobre a âncora (grupo de equivalência ativo; SKU habilitado, automático, com
-- fornecedor; família comprada; ativo no catálogo e no Omie; não 450/405 ml; não tipo 04; não galão de outro grupo).
-- Usada pelo ligar (recusa, TP005) e pelo alerta diário (o WP ligado que saiu da decisão depois). Só interna.
CREATE OR REPLACE FUNCTION public.tint_politica_wp_fora_da_decisao(p_empresa text, p_tint_corante_id uuid)
RETURNS text
LANGUAGE sql STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH ancora AS (
    SELECT c.sku_codigo_omie AS sku
      FROM public.tint_estoque_wp_catalogo(p_empresa) c
      JOIN public.tint_estoque_deposito d ON d.empresa = p_empresa
      JOIN public.omie_products op ON op.omie_codigo_produto::text = c.sku_codigo_omie AND op.account = d.account
     WHERE c.tint_corante_id = p_tint_corante_id AND op.descricao ~ '^WP[0-9]{2}\.3900QT'
     ORDER BY c.sku_codigo_omie
     LIMIT 1
  )
  SELECT CASE
           WHEN a.sku IS NULL THEN 'sem âncora QT no catálogo'
           WHEN NOT EXISTS (SELECT 1 FROM public.sku_embalagem_equivalencia e
                             WHERE e.empresa = lower(p_empresa) AND e.ativo AND e.fator_para_base > 0
                               AND e.sku_codigo_omie::text = a.sku)
             THEN 'âncora ' || a.sku || ' sem grupo de equivalência ativo'
           WHEN EXISTS (SELECT 1 FROM public.sku_embalagem_equivalencia e
                         WHERE e.empresa = lower(p_empresa) AND e.ativo AND e.fator_para_base > 1
                           AND e.sku_codigo_omie::text = a.sku)
             THEN 'âncora ' || a.sku || ' é galão (fator > 1) de um grupo'
           WHEN sp.sku_codigo_omie IS NULL THEN 'âncora ' || a.sku || ' sem sku_parametros'
           WHEN sp.habilitado_reposicao_automatica IS NOT TRUE
             THEN 'âncora ' || a.sku || ' com reposição automática desligada'
           WHEN COALESCE(sp.tipo_reposicao, 'automatica') <> 'automatica'
             THEN 'âncora ' || a.sku || ' com reposição ' || sp.tipo_reposicao
           WHEN sp.fornecedor_nome IS NULL OR btrim(sp.fornecedor_nome) = '' THEN 'âncora ' || a.sku || ' sem fornecedor'
           WHEN fnc.id IS NOT NULL THEN 'âncora ' || a.sku || ' de família não comprada (' || COALESCE(op.familia, '?') || ')'
           WHEN op.ativo IS FALSE THEN 'âncora ' || a.sku || ' inativa no catálogo'
           WHEN sso.ativo_no_omie IS FALSE THEN 'âncora ' || a.sku || ' inativa no Omie'
           WHEN COALESCE(op.descricao, '') ILIKE '%450ML' OR COALESCE(op.descricao, '') ILIKE '%405ML'
             THEN 'âncora ' || a.sku || ' é embalagem de 450/405 ml'
           WHEN COALESCE(op.tipo_produto, op.metadata ->> 'tipo_produto', '') = '04'
             THEN 'âncora ' || a.sku || ' é tipo de produto 04'
         END
    FROM (SELECT 1) um
    LEFT JOIN ancora a ON true
    LEFT JOIN public.sku_parametros sp ON sp.empresa = p_empresa AND sp.sku_codigo_omie::text = a.sku
    LEFT JOIN LATERAL (SELECT o.familia, o.ativo, o.descricao, o.tipo_produto, o.metadata
                         FROM public.omie_products o
                        WHERE o.omie_codigo_produto::text = a.sku AND o.account = lower(p_empresa)
                        LIMIT 1) op ON true
    LEFT JOIN public.familia_nao_comprada fnc ON fnc.empresa = p_empresa AND fnc.familia = op.familia
    LEFT JOIN public.sku_status_omie sso ON sso.empresa = p_empresa AND sso.sku_codigo_omie = a.sku
$$;

-- ── Ligar o piloto de um WP (§7.5): só master, sensor em produção, versão válida, contagem, âncora no caminho da
--    decisão (não no legado) e a política viva (a versão é a mais nova gravada, válida e com até 48 h) ──────────
CREATE OR REPLACE FUNCTION public.tint_politica_wp_ligar(p_politica_id bigint, p_motivo text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v public.tint_politica_wp%ROWTYPE;
  v_ult public.tint_politica_wp%ROWTYPE;
  v_legado text;
BEGIN
  IF NOT COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false) THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: só master' USING ERRCODE = '42501';
  END IF;
  IF to_regclass('public.tint_contagem_conciliacao') IS NULL THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: o sensor contado × estimado (§9) ainda não está em produção'
      USING ERRCODE = 'TP002';
  END IF;
  SELECT * INTO v FROM public.tint_politica_wp WHERE id = p_politica_id FOR UPDATE;
  IF NOT FOUND OR NOT v.valida THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: versão % inexistente ou inválida', p_politica_id USING ERRCODE = 'TP004';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.tint_contagem tc
                   JOIN public.tint_contagem_item ti ON ti.contagem_id = tc.id
                  WHERE tc.empresa = v.empresa AND ti.tint_corante_id = v.tint_corante_id
                    AND tc.contado_em <= now()) THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: % sem contagem registrada', v.wp_codigo USING ERRCODE = 'TP003';
  END IF;

  -- A âncora QT tem de cair no ramo da decisão do motor (a régua é a tint_politica_wp_fora_da_decisao, a mesma
  -- que o alerta diário reaplica ao WP já ligado). Fora dela o WP ligado seria comprado pelo legado, ou nem isso.
  v_legado := public.tint_politica_wp_fora_da_decisao(v.empresa, v.tint_corante_id);
  IF v_legado IS NOT NULL THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: % cairia no motor legado (%)', v.wp_codigo, v_legado USING ERRCODE = 'TP005';
  END IF;

  -- A política viva: a versão pedida é a mais nova gravada do WP, válida, e o recálculo diário está andando.
  SELECT * INTO v_ult FROM public.tint_politica_wp pw
   WHERE pw.empresa = v.empresa AND pw.tint_corante_id = v.tint_corante_id
   ORDER BY pw.id DESC LIMIT 1;
  IF NOT v_ult.valida THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: política de % congelada — a versão mais nova (%) é inválida (%)',
      v.wp_codigo, v_ult.id, v_ult.motivo USING ERRCODE = 'TP007';
  END IF;
  IF v_ult.id <> v.id THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: % tem versão mais nova (%) que a % — ligue com a mais nova',
      v.wp_codigo, v_ult.id, v.id USING ERRCODE = 'TP006';
  END IF;
  IF v.calculada_em < now() - interval '48 hours' THEN
    RAISE EXCEPTION 'tint_politica_wp_ligar: política de % congelada — a versão mais nova (%) é de % (recálculo parado)',
      v.wp_codigo, v.id, v.calculada_em USING ERRCODE = 'TP007';
  END IF;

  IF v.aplicada_em IS NULL THEN
    UPDATE public.tint_politica_wp SET aceita_por = auth.uid(), aceita_em = now(), aplicada_em = now()
     WHERE id = p_politica_id;
  END IF;
  INSERT INTO public.tint_politica_wp_config AS c
    (empresa, tint_corante_id, wp_codigo, ativo, versao_aceita, ativado_por, ativado_em, motivo, atualizado_em)
  VALUES (v.empresa, v.tint_corante_id, v.wp_codigo, true, v.id, auth.uid(), now(), p_motivo, now())
  ON CONFLICT (empresa, tint_corante_id) DO UPDATE
    SET ativo = true, versao_aceita = EXCLUDED.versao_aceita, ativado_por = EXCLUDED.ativado_por,
        ativado_em = EXCLUDED.ativado_em, motivo = EXCLUDED.motivo, atualizado_em = EXCLUDED.atualizado_em;
  RETURN jsonb_build_object('wp', v.wp_codigo, 'politica_wp_id', v.id, 'ativo', true);
END
$$;

-- ── Alerta da política congelada (§7.4): escritor destes tipo_alerta em fornecedor_alerta. Cron SQL, sem JWT ────
CREATE OR REPLACE FUNCTION public.tint_politica_wp_alertar(p_agora timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  c_aceite_dias CONSTANT integer := 3;        -- aceite pendente: a versão válida mais nova espera há ≥ 3 dias
  c_recalculo_horas CONSTANT integer := 48;   -- recálculo parado: a versão mais nova tem mais de 48 h (o cron é diário)
  c_relembrar_dias CONSTANT integer := 7;     -- um alerta aberto por (tipo_alerta, WP) a cada 7 dias
  r record;
  v_n integer := 0;
BEGIN
  FOR r IN
    WITH ligado AS (
      SELECT cfg.empresa, cfg.tint_corante_id, cfg.wp_codigo
        FROM public.tint_politica_wp_config cfg
       WHERE cfg.ativo
         AND COALESCE((SELECT lower(btrim(cc.value)) = 'true' FROM public.company_config cc
                        WHERE cc.key = 'reposicao_politica_wp_' || lower(cfg.empresa) || '_ativo' LIMIT 1), false)
    ), ult AS (
      SELECT DISTINCT ON (pw.empresa, pw.tint_corante_id)
             pw.empresa, pw.tint_corante_id, pw.id, pw.valida, pw.motivo, pw.calculada_em, pw.aplicada_em
        FROM public.tint_politica_wp pw
        JOIN ligado l ON l.empresa = pw.empresa AND l.tint_corante_id = pw.tint_corante_id
       ORDER BY pw.empresa, pw.tint_corante_id, pw.id DESC
    ), apl AS (
      SELECT DISTINCT ON (pw.empresa, pw.tint_corante_id) pw.empresa, pw.tint_corante_id, pw.id
        FROM public.tint_politica_wp pw
        JOIN ligado l ON l.empresa = pw.empresa AND l.tint_corante_id = pw.tint_corante_id
       WHERE pw.valida AND pw.aplicada_em IS NOT NULL AND pw.aplicada_em <= p_agora
       ORDER BY pw.empresa, pw.tint_corante_id, pw.aplicada_em DESC, pw.id DESC
    ), pend AS (
      -- as versões válidas que esperam aceite DEPOIS da aplicada: a espera conta da primeira delas
      SELECT pw.empresa, pw.tint_corante_id, min(pw.calculada_em) AS desde
        FROM public.tint_politica_wp pw
        JOIN ligado l ON l.empresa = pw.empresa AND l.tint_corante_id = pw.tint_corante_id
        LEFT JOIN apl a ON a.empresa = pw.empresa AND a.tint_corante_id = pw.tint_corante_id
       WHERE pw.valida AND pw.exige_aceite AND pw.aplicada_em IS NULL AND pw.id > COALESCE(a.id, 0)
       GROUP BY pw.empresa, pw.tint_corante_id
    ), cand AS (
      SELECT l.empresa, l.tint_corante_id, l.wp_codigo, 'politica_wp_recalculo_parado'::text AS tipo_alerta,
             'urgente'::text AS severidade, u.id AS politica_wp_id, a.id AS aplicada_id, u.motivo, u.calculada_em AS desde
        FROM ligado l
        LEFT JOIN ult u ON u.empresa = l.empresa AND u.tint_corante_id = l.tint_corante_id
        LEFT JOIN apl a ON a.empresa = l.empresa AND a.tint_corante_id = l.tint_corante_id
       WHERE u.id IS NULL OR u.calculada_em < p_agora - make_interval(hours => c_recalculo_horas)
      UNION ALL
      SELECT l.empresa, l.tint_corante_id, l.wp_codigo, 'politica_wp_congelada', 'atencao', u.id, a.id, u.motivo,
             u.calculada_em
        FROM ligado l
        JOIN ult u ON u.empresa = l.empresa AND u.tint_corante_id = l.tint_corante_id
        LEFT JOIN apl a ON a.empresa = l.empresa AND a.tint_corante_id = l.tint_corante_id
       WHERE NOT u.valida
      UNION ALL
      SELECT l.empresa, l.tint_corante_id, l.wp_codigo, 'politica_wp_aceite_pendente', 'atencao', u.id, a.id,
             NULL::text, p.desde
        FROM ligado l
        JOIN ult u ON u.empresa = l.empresa AND u.tint_corante_id = l.tint_corante_id
        JOIN pend p ON p.empresa = l.empresa AND p.tint_corante_id = l.tint_corante_id
        LEFT JOIN apl a ON a.empresa = l.empresa AND a.tint_corante_id = l.tint_corante_id
       WHERE u.valida AND u.aplicada_em IS NULL
         AND p.desde <= p_agora - make_interval(days => c_aceite_dias)
      UNION ALL
      -- o WP ligado cuja âncora saiu da régua depois do ligar (desabilitada, manual, sem equivalência...): o motor
      -- o compra pelo legado, ou nem compra, com a tela dizendo "ligado"
      SELECT l.empresa, l.tint_corante_id, l.wp_codigo, 'politica_wp_fora_da_decisao', 'urgente', u.id, a.id, f.motivo,
             NULL::timestamptz
        FROM ligado l
        CROSS JOIN LATERAL (SELECT public.tint_politica_wp_fora_da_decisao(l.empresa, l.tint_corante_id) AS motivo) f
        LEFT JOIN ult u ON u.empresa = l.empresa AND u.tint_corante_id = l.tint_corante_id
        LEFT JOIN apl a ON a.empresa = l.empresa AND a.tint_corante_id = l.tint_corante_id
       WHERE f.motivo IS NOT NULL
    )
    SELECT cand.* FROM cand
     WHERE NOT EXISTS (SELECT 1 FROM public.fornecedor_alerta fa
                        WHERE fa.empresa = cand.empresa AND fa.tipo = 'outro' AND fa.tipo_alerta = cand.tipo_alerta
                          AND fa.metadata ->> 'tint_corante_id' = cand.tint_corante_id::text
                          AND fa.resolvido IS NOT TRUE
                          AND fa.criado_em > p_agora - make_interval(days => c_relembrar_dias))
     ORDER BY cand.wp_codigo, cand.tipo_alerta
  LOOP
    INSERT INTO public.fornecedor_alerta (empresa, tipo, tipo_alerta, severidade, titulo, mensagem, status, metadata, criado_em)
    VALUES (
      r.empresa, 'outro', r.tipo_alerta, r.severidade,
      CASE r.tipo_alerta
        WHEN 'politica_wp_recalculo_parado' THEN 'Política WP sem recálculo: ' || r.wp_codigo
        WHEN 'politica_wp_congelada' THEN 'Política WP congelada: ' || r.wp_codigo || ' (' || COALESCE(r.motivo, '?') || ')'
        WHEN 'politica_wp_fora_da_decisao' THEN 'Política WP ligada fora da decisão: ' || r.wp_codigo
        ELSE 'Política WP esperando aceite: ' || r.wp_codigo END,
      CASE r.tipo_alerta
        WHEN 'politica_wp_recalculo_parado' THEN
          'A versão mais nova da política do ' || r.wp_codigo || ' é de '
          || COALESCE(to_char(r.desde AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI'), 'nunca')
          || ': o recálculo diário (cron tint-politica-wp-recalcular) parou. O motor segue com a versão aplicada'
          || COALESCE(' nº ' || r.aplicada_id, '') || ', sem atualizar ponto de pedido e máximo.'
        WHEN 'politica_wp_congelada' THEN
          'O recálculo da política do ' || r.wp_codigo || ' saiu inválido (' || COALESCE(r.motivo, '?')
          || '). O motor segue com a versão aplicada' || COALESCE(' nº ' || r.aplicada_id, '')
          || ', sem atualizar ponto de pedido e máximo, até o recálculo voltar a ser válido.'
        WHEN 'politica_wp_fora_da_decisao' THEN
          'O ' || r.wp_codigo || ' está ligado na política WP, mas a régua do motor o recusa ('
          || COALESCE(r.motivo, '?') || '): o motor não decide por ele pela política (compra pelo legado, ou não compra). Corrija o cadastro'
          || ' ou desligue o WP.'
        ELSE
          'A versão nº ' || r.politica_wp_id || ' da política do ' || r.wp_codigo
          || ' passou do fusível e espera o aceite de um master desde '
          || to_char(r.desde AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY') || '. Enquanto isso o motor usa a versão'
          || COALESCE(' nº ' || r.aplicada_id, ' aplicada') || '.' END,
      'pendente_notificacao',
      jsonb_build_object('tint_corante_id', r.tint_corante_id, 'wp_codigo', r.wp_codigo,
                         'politica_wp_id', r.politica_wp_id, 'aplicada_id', r.aplicada_id, 'motivo', r.motivo,
                         'desde', r.desde, 'agora', p_agora),
      p_agora);
    v_n := v_n + 1;
  END LOOP;
  RETURN jsonb_build_object('alertas', v_n);
END
$$;

-- ── Append-only também contra TRUNCATE (o trigger por linha não vê o TRUNCATE) ────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_politica_wp_sem_truncate()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'tint_politica_wp é append-only (TRUNCATE recusado)' USING ERRCODE = 'TP001';
END
$$;
DROP TRIGGER IF EXISTS tint_politica_wp_sem_truncate ON public.tint_politica_wp;
CREATE TRIGGER tint_politica_wp_sem_truncate BEFORE TRUNCATE ON public.tint_politica_wp
  FOR EACH STATEMENT EXECUTE FUNCTION public.tint_politica_wp_sem_truncate();

-- ── ACL (nas DUAS pontas: PUBLIC e anon; CREATE OR REPLACE preserva, mas o estado é re-emitido nomeando as roles) ──
REVOKE ALL ON FUNCTION public.tint_politica_wp_skus_piloto(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_politica_wp_aceitar(bigint) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_ligar(bigint, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_alertar(timestamptz) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_fora_da_decisao(text, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_politica_wp_sem_truncate() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_skus_piloto(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_aceitar(bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.tint_politica_wp_ligar(bigint, text) TO authenticated;

-- service_role só lê as tabelas da política: os escritores são as funções DEFINER (recálculo, aceite, ligar,
-- desligar). Com escrita, a edge poderia gravar uma versão já aplicada ou ligar um WP sem nenhum dos gates.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.tint_politica_wp, public.tint_politica_wp_config
  FROM service_role;
GRANT SELECT ON public.tint_politica_wp, public.tint_politica_wp_config TO service_role;

-- ── Cron SQL (sem HTTP, sem JWT): depois do recálculo das 09:10 UTC ───────────────────────────────────────
SELECT cron.schedule('tint-politica-wp-alertar', '20 9 * * *',
                     $cron$SELECT public.tint_politica_wp_alertar(now())$cron$);

-- ── PÓS: corpo vivo = este, atributos e ACL; tabelas; trigger; cron; nada ligado ─────────────────────────────
DO $pos$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, x.este, x.vol, p.prosrc, p.prosecdef, p.provolatile, p.proconfig
      FROM (VALUES ('public.tint_politica_wp_skus_piloto(text)', '7a972912eff895c294b2b6a05c1ca5ac', 's'),
                   ('public.tint_politica_wp_aceitar(bigint)', '435eb5d2d7b2e2a14bf9ff8751759fd8', 'v'),
                   ('public.tint_politica_wp_ligar(bigint, text)', 'eafd16aac41848d030c406b70cea408f', 'v'),
                   ('public.tint_politica_wp_alertar(timestamptz)', '6bc8317db7ec0aaed2a48d00516f9cfc', 'v'),
                   ('public.tint_politica_wp_fora_da_decisao(text, uuid)', '70257195e81eba9d17c9cf02fa409f5e', 's')) x(alvo, este, vol)
      LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(x.alvo)
  LOOP
    IF md5(r.prosrc) IS DISTINCT FROM r.este THEN
      RAISE EXCEPTION 'POS-1 FALHOU: % não é o corpo desta migration (md5 %)', r.alvo, md5(r.prosrc);
    END IF;
    IF NOT r.prosecdef OR r.provolatile <> r.vol OR array_to_string(r.proconfig, ';') <> 'search_path=public, pg_temp' THEN
      RAISE EXCEPTION 'POS-2 FALHOU: atributos de % (DEFINER, volatilidade %, search_path)', r.alvo, r.vol;
    END IF;
  END LOOP;
  IF has_function_privilege('anon', 'public.tint_politica_wp_skus_piloto(text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.tint_politica_wp_skus_piloto(text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.tint_politica_wp_skus_piloto(text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_politica_wp_aceitar(bigint)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.tint_politica_wp_aceitar(bigint)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.tint_politica_wp_aceitar(bigint)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_politica_wp_ligar(bigint, text)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.tint_politica_wp_ligar(bigint, text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.tint_politica_wp_ligar(bigint, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_politica_wp_alertar(timestamptz)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.tint_politica_wp_alertar(timestamptz)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.tint_politica_wp_alertar(timestamptz)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_politica_wp_fora_da_decisao(text, uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.tint_politica_wp_fora_da_decisao(text, uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.tint_politica_wp_fora_da_decisao(text, uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-3 FALHOU: ACL das funções da política WP';
  END IF;
  IF has_table_privilege('service_role', 'public.tint_politica_wp', 'INSERT, UPDATE, DELETE, TRUNCATE')
     OR has_table_privilege('service_role', 'public.tint_politica_wp_config', 'INSERT, UPDATE, DELETE, TRUNCATE')
     OR NOT has_table_privilege('service_role', 'public.tint_politica_wp', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.tint_politica_wp_config', 'SELECT') THEN
    RAISE EXCEPTION 'POS-4 FALHOU: service_role com escrita (ou sem leitura) nas tabelas da política WP';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                  WHERE t.tgrelid = 'public.tint_politica_wp'::regclass AND t.tgname = 'tint_politica_wp_sem_truncate'
                    AND NOT t.tgisinternal AND t.tgenabled = 'O') THEN
    RAISE EXCEPTION 'POS-5 FALHOU: guarda de TRUNCATE ausente em tint_politica_wp';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'tint-politica-wp-alertar' AND schedule = '20 9 * * *'
                  AND command LIKE '%tint_politica_wp_alertar(now())%') THEN
    RAISE EXCEPTION 'POS-6 FALHOU: cron tint-politica-wp-alertar ausente';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tint_politica_wp_config WHERE ativo) THEN
    RAISE EXCEPTION 'POS-7 FALHOU: há WP ligado — esta migration não liga nada';
  END IF;
  RAISE NOTICE 'POLITICA-WP-PRE-PILOTO-OK';
END
$pos$;
