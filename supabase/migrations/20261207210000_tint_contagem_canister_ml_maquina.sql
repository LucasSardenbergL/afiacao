-- ============================================================================================================
-- Giro de corante, Fase 2: a contagem dos WP lê o ml que o SOFTWARE DA MÁQUINA mostra em cada canister.
--
-- Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §5.2. Histórico: docs/historico/giro-corante-fase2.md.
-- Prova: db/test-tint-contagem-canister-ml.sh (PG17, controle + --falsificar, em LC_ALL=C e pt_BR.UTF-8).
--
-- A spec previa medir a ALTURA do canister com régua e converter por tabela (tint_canister_conversao + _ponto), que
-- ficou com 0 linhas. O founder informou (07/12) que o software da tintométrica já mostra quantos ml há em cada
-- canister, e decidiu ajustar a tela e o banco para aceitar esse ml, em vez de uma tabela 1:1 de gambiarra.
--
-- Fatos do founder (07/12), que viram a calibração da M01 abaixo:
--   - canister de 2,3 L (já é a tint_corantes.capacidade_canister_ml dos 14 WP: 2300, confirmada);
--   - o ml da tela é o TOTAL no canister; a máquina avisa para abastecer em 500 ml e, abaixo de 350 ml, a bomba
--     puxa AR (com 400 ml, uma dose de 100 ml sai com ar ao longo da dosagem) → volume morto = 350 ml, o que nunca
--     é dosado com segurança, igual em toda máquina do mesmo modelo (a 1ª resposta, "100 ml", foi corrigida pelo
--     founder para esta regra exata);
--   - a tela mostra casa decimal → resolução da leitura = 1 ml (entra na tolerância do §9, como a da régua).
--
-- Desenho: a calibração ganha um MODO, e a leitura guarda a sua FONTE.
--   - tint_canister_conversao.modo ∈ {'altura', 'ml_maquina'} (default 'altura': as linhas e o caminho de hoje
--     não mudam). Uma calibração 'ml_maquina' não tem marcações; carrega o volume morto e a resolução da máquina.
--     O estimador e o sensor contado × estimado já leem os dois pela conversao_id da leitura: NENHUM é recriado.
--   - tint_contagem_canister.fonte ∈ {'altura', 'ml_maquina'}, altura_mm NULL só na leitura em ml (CHECK de
--     coerência). conversao_id continua NOT NULL: toda leitura aponta para a calibração de onde vêm morto e resolução.
--   - tint_contagem_registrar: a calibração VIGENTE da máquina decide o que se lê. 'ml_maquina' exige `ml` (número
--     JSON, 0 ≤ ml ≤ capacidade do canister do corante, quando cadastrada) e recusa `altura_mm`; 'altura' segue o
--     caminho de hoje e recusa `ml`. Sem calibração: TC002, como antes (o WP não é contado). Máquina ativa sem
--     leitura continua recusada. O resto do corpo é o da corretiva 20261205180000 (o vivo em prod), byte a byte.
--   - Seed: cada origem ATIVA sem nenhuma calibração ganha a 'ml_maquina' do modelo (tint_corante_id NULL, morto
--     350, resolução 1), vigente desde a ativação. Prod em 07/12: só a M01 (0 calibrações). A M02, quando for
--     cadastrada em tint_estoque_origem, precisa da linha dela (até lá a contagem recusa com TC002: falha fechada).
--
-- Molde TRAVA → PRE → CREATE → PÓS. PRE: md5 do corpo vivo ∈ {prod medido em 07/12 via psql-ro, este}.
-- CREATE OR REPLACE preserva ACL e atributos; o ACL é reemitido nomeando os papéis (o de prod: authenticated executa,
-- PUBLIC e anon não). A PÓS executa a RPC e o estimador num sub-bloco desfeito por sentinela (nada fica gravado).
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor).
-- ============================================================================================================

-- ── TRAVA, antes de ler: ALTER sem efeito na função viva que a PRE guarda ─────────────────────────────────────
DO $trava$
BEGIN
  IF to_regprocedure('public.tint_contagem_registrar(jsonb)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_contagem_registrar(jsonb) VOLATILE;
  END IF;
END
$trava$;

-- ── PRE: md5 EXATO do corpo vivo ∈ {prod, este}. Ausente ou outro ABORTA ───────────────────────────────────────
DO $pre$
DECLARE
  v_vivo text;
BEGIN
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.tint_contagem_registrar(jsonb)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('1053728fc4975dd07da68ece583c7422', 'fe6a2899e100e0e15bc2ffbc4ab97a8c') THEN
    RAISE EXCEPTION 'PRE FALHOU: tint_contagem_registrar vivo (md5 %) não é o de prod (corretiva 20261205180000) nem este — reconcilie antes de aplicar',
      COALESCE(v_vivo, 'AUSENTE');
  END IF;
END
$pre$;

-- ── 1. A calibração ganha o modo; a leitura, a fonte ─────────────────────────────────────────────────────────
ALTER TABLE public.tint_canister_conversao
  ADD COLUMN IF NOT EXISTS modo text NOT NULL DEFAULT 'altura';
DO $chk$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conrelid = 'public.tint_canister_conversao'::regclass AND conname = 'tint_canister_conversao_modo_check') THEN
    ALTER TABLE public.tint_canister_conversao
      ADD CONSTRAINT tint_canister_conversao_modo_check CHECK (modo IN ('altura', 'ml_maquina'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conrelid = 'public.tint_contagem_canister'::regclass AND conname = 'tint_contagem_canister_fonte_check') THEN
    ALTER TABLE public.tint_contagem_canister
      ADD COLUMN IF NOT EXISTS fonte text NOT NULL DEFAULT 'altura';
    ALTER TABLE public.tint_contagem_canister ALTER COLUMN altura_mm DROP NOT NULL;
    -- Leitura por altura tem altura; leitura em ml não tem (a altura nunca é inventada a partir do ml).
    ALTER TABLE public.tint_contagem_canister
      ADD CONSTRAINT tint_contagem_canister_fonte_check CHECK (
        (fonte = 'altura' AND altura_mm IS NOT NULL) OR (fonte = 'ml_maquina' AND altura_mm IS NULL));
  END IF;
END
$chk$;
COMMENT ON COLUMN public.tint_canister_conversao.modo IS
  'altura = tabela altura → ml (tint_canister_conversao_ponto); ml_maquina = a contagem lê o ml que o software da máquina mostra (sem marcações). Os dois carregam o volume morto e a resolução da leitura.';
COMMENT ON COLUMN public.tint_contagem_canister.fonte IS
  'altura = ml convertido da altura pela tabela (altura_mm preenchida); ml_maquina = ml lido na tela da máquina (altura_mm NULL). ml é sempre o líquido BRUTO: o volume morto sai uma vez, no estimador.';

-- ── 2. Seed: a calibração da máquina (founder, 07/12): morto 350 ml, resolução 1 ml ─────────────────────────
-- Só origem ATIVA sem NENHUMA calibração: nunca sobrepõe tabela de altura cadastrada. Idempotente.
INSERT INTO public.tint_canister_conversao (account, store_code, tint_corante_id, versao, vigente_desde,
                                            volume_morto_ml, resolucao_ml, modo)
SELECT o.account, o.store_code, NULL, 1, o.ativa_desde, 350, 1, 'ml_maquina'
  FROM public.tint_estoque_origem o
 WHERE o.desativada_em IS NULL
   AND NOT EXISTS (SELECT 1 FROM public.tint_canister_conversao c
                    WHERE c.account = o.account AND c.store_code = o.store_code);

-- ── 3. RPC: registrar contagem (§5.3), com a leitura do canister pelo modo da calibração ───────────────────
-- payload: { client_uuid, empresa, contado_em (ISO com T, hora e fuso), itens: [ { tint_corante_id, latas_qt,
--            latas_gl, sobra_quartos (0..3), chegou_qt, chegou_gl,
--            canisters: [ { account, store_code, ml } (calibração ml_maquina) | { account, store_code, altura_mm } ] } ] }
-- Idempotente pelo client_uuid: o reenvio (inclusive concorrente) devolve o MESMO resultado; o mesmo client_uuid com
-- outro conteúdo é recusado (TC004). Tudo ou nada. As contagens da empresa são serializadas (advisory lock): o limite
-- do "chegou" lê as contagens já gravadas, inclusive as de instante POSTERIOR (sincronização offline fora de ordem).
-- O a caminho que a tela perguntou é o do PRÓPRIO instante, só com as contagens até ele (o livro direto, no horizonte
-- da leitura: a leitura pública usa todas as contagens e recusaria a contagem offline anterior).
CREATE OR REPLACE FUNCTION public.tint_contagem_registrar(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_uid uuid := auth.uid();
  v_client uuid;
  v_empresa text;
  v_em timestamptz;
  v_md5 text;
  v_id uuid;
  v_exist public.tint_contagem%ROWTYPE;
  v_it jsonb;
  v_can jsonb;
  v_wp uuid;
  v_qt integer; v_gl integer; v_sobra integer; v_cqt integer; v_cgl integer;
  v_altura numeric;
  v_ml numeric;
  v_cap numeric;
  v_conv public.tint_canister_conversao%ROWTYPE;
  v_caminho numeric;
  v_vencido numeric;
  v_limite numeric;
  v_limite_todas numeric;
  v_chegou numeric;
  v_aloca numeric;
  v_resto numeric;
  v_h timestamptz;
  v_ult timestamptz;
  v_nf_ids uuid[];
  v_nf_pend numeric[];
  v_i integer;
  v_leit record;
  v_n integer := 0;
  v_res jsonb;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'master'::public.app_role)
                           OR public.has_role(v_uid, 'employee'::public.app_role)) THEN
    RAISE EXCEPTION 'tint_contagem_registrar: sem permissão' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();

  -- O instante físico precisa de data, T, hora e fuso (P2 do Codex retroativo: '2026-11-18' passava, porque '-18'
  -- parecia offset, e o cast usava a meia-noite da sessão).
  IF jsonb_typeof(p_payload -> 'contado_em') IS DISTINCT FROM 'string'
     OR (p_payload ->> 'contado_em')
        !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN
    RAISE EXCEPTION 'contagem: contado_em precisa ser texto ISO com hora e fuso' USING ERRCODE = 'TC003';
  END IF;
  BEGIN
    v_client := (p_payload ->> 'client_uuid')::uuid;
    v_em := (p_payload ->> 'contado_em')::timestamptz;
  EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
    RAISE EXCEPTION 'contagem: client_uuid ou contado_em inválido' USING ERRCODE = 'TC003';
  END;
  v_empresa := p_payload ->> 'empresa';
  IF v_client IS NULL OR v_em IS NULL OR v_empresa IS NULL OR NOT isfinite(v_em) THEN
    RAISE EXCEPTION 'contagem: client_uuid, empresa e contado_em são obrigatórios' USING ERRCODE = 'TC003';
  END IF;
  v_md5 := md5(p_payload::text);

  -- Uma contagem por vez na empresa (P1 do Codex): duas sessões não leem o mesmo a caminho antes do commit.
  PERFORM pg_advisory_xact_lock(hashtextextended('tint_contagem|' || v_empresa, 0));

  SELECT * INTO v_exist FROM public.tint_contagem c WHERE c.client_uuid = v_client;
  IF FOUND THEN
    IF v_exist.payload_md5 <> v_md5 THEN
      RAISE EXCEPTION 'contagem: client_uuid % já usado com outro conteúdo', v_client USING ERRCODE = 'TC004';
    END IF;
    RETURN v_exist.resultado;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_deposito d WHERE d.empresa = v_empresa) THEN
    RAISE EXCEPTION 'contagem: depósito % não cadastrado', v_empresa USING ERRCODE = 'TC003';
  END IF;
  IF v_em > now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'contagem: contado_em no futuro (%)', v_em USING ERRCODE = 'TC003';
  END IF;
  IF jsonb_typeof(p_payload -> 'itens') IS DISTINCT FROM 'array' OR jsonb_array_length(p_payload -> 'itens') = 0 THEN
    RAISE EXCEPTION 'contagem: itens vazios' USING ERRCODE = 'TC003';
  END IF;

  INSERT INTO public.tint_contagem (client_uuid, empresa, contado_em, contado_por, payload_md5, resultado)
  VALUES (v_client, v_empresa, v_em, v_uid, v_md5, '{}'::jsonb)
  ON CONFLICT (client_uuid) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- Reenvio concorrente com outra empresa no payload (a trava é por empresa): o outro já gravou e comitou.
    SELECT * INTO v_exist FROM public.tint_contagem c WHERE c.client_uuid = v_client;
    IF v_exist.payload_md5 <> v_md5 THEN
      RAISE EXCEPTION 'contagem: client_uuid % já usado com outro conteúdo', v_client USING ERRCODE = 'TC004';
    END IF;
    RETURN v_exist.resultado;
  END IF;

  FOR v_it IN SELECT * FROM jsonb_array_elements(p_payload -> 'itens')
  LOOP
    BEGIN
      v_wp := (v_it ->> 'tint_corante_id')::uuid;
      v_qt := (v_it ->> 'latas_qt')::integer;
      v_gl := (v_it ->> 'latas_gl')::integer;
      v_sobra := (v_it ->> 'sobra_quartos')::integer;
      v_cqt := (v_it ->> 'chegou_qt')::integer;
      v_cgl := (v_it ->> 'chegou_gl')::integer;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION 'contagem: item com número ou id inválido' USING ERRCODE = 'TC003';
    END;
    IF v_wp IS NULL OR NOT EXISTS (SELECT 1 FROM public.tint_estoque_wp_catalogo(v_empresa) c WHERE c.tint_corante_id = v_wp) THEN
      RAISE EXCEPTION 'contagem: corante % não é WP do depósito %', v_wp, v_empresa USING ERRCODE = 'TC003';
    END IF;
    IF v_qt IS NULL OR v_gl IS NULL OR v_sobra IS NULL OR v_qt < 0 OR v_gl < 0 OR v_sobra NOT BETWEEN 0 AND 3 THEN
      RAISE EXCEPTION 'contagem: latas ≥ 0 e sobra em quartos (0 a 3) do corante % são obrigatórias', v_wp
        USING ERRCODE = 'TC003';
    END IF;

    -- O a caminho do WP no instante da contagem, só com as contagens até ele, no horizonte da leitura. O pedido
    -- VENCIDO (sem NF há > 30 d) também é confirmável; a resposta é obrigatória quando há qualquer um dos dois.
    SELECT max(tc.contado_em) INTO v_ult
      FROM public.tint_contagem tc
      JOIN public.tint_contagem_item ti ON ti.contagem_id = tc.id AND ti.tint_corante_id = v_wp
     WHERE tc.empresa = v_empresa AND tc.contado_em <= v_em;
    v_h := greatest(k.livro_inicio,
                    least(COALESCE(v_ult, 'infinity'::timestamptz), v_em - make_interval(days => k.pedido_validade_dias))
                      - make_interval(days => k.pedido_validade_dias));
    SELECT l.a_caminho_ml, l.vencido_ml INTO v_caminho, v_vencido
      FROM public.tint_entrada_wp_livro(v_empresa, v_wp, v_h, v_em) l WHERE l.tipo = 'saldo';
    v_caminho := COALESCE(v_caminho, 0);
    v_vencido := COALESCE(v_vencido, 0);
    v_limite := v_caminho + v_vencido;
    IF v_limite > 0 AND (v_cqt IS NULL OR v_cgl IS NULL) THEN
      RAISE EXCEPTION 'contagem: corante % tem % ml a caminho (% ml vencidos); informe quantas latas já chegaram',
        v_wp, v_caminho, v_vencido USING ERRCODE = 'TC003';
    END IF;
    v_cqt := COALESCE(v_cqt, 0);
    v_cgl := COALESCE(v_cgl, 0);
    IF v_cqt < 0 OR v_cgl < 0 THEN
      RAISE EXCEPTION 'contagem: latas chegadas ≥ 0' USING ERRCODE = 'TC003';
    END IF;
    v_chegou := v_cqt * k.lata_qt_ml + v_cgl * k.lata_gl_ml;
    IF v_chegou > v_limite + 0.5 THEN
      RAISE EXCEPTION 'contagem: corante % com % ml chegados, mas só % ml a caminho', v_wp, v_chegou, v_limite
        USING ERRCODE = 'TC003';
    END IF;
    v_chegou := least(v_chegou, v_limite);

    -- O limite com TODAS as contagens já gravadas (P1 do Codex): o que outra contagem já confirmou — inclusive uma de
    -- instante posterior, sincronizada antes — não se confirma de novo. A diferença não é recusa: a lata é a mesma.
    -- As NFs pendentes que recebem o "chegou" saem da MESMA leitura, ANTES de gravar o item: a própria contagem, já
    -- gravada, tornaria ambígua a NF conhecida nos 15 min anteriores e a tiraria da alocação (3º Codex).
    SELECT max(l.pendente_ml + l.aberto_ml) FILTER (WHERE l.tipo = 'saldo'),
           COALESCE(array_agg(l.nfe_item_id ORDER BY l.conhecida_em, l.nfe_item_id)
                      FILTER (WHERE l.tipo = 'nf' AND l.pendente_ml > 0), '{}'),
           COALESCE(array_agg(l.pendente_ml ORDER BY l.conhecida_em, l.nfe_item_id)
                      FILTER (WHERE l.tipo = 'nf' AND l.pendente_ml > 0), '{}')
      INTO v_limite_todas, v_nf_ids, v_nf_pend
      FROM public.tint_entrada_wp_livro(v_empresa, v_wp, v_h, v_em, 'infinity'::timestamptz) l;
    v_aloca := least(v_chegou, COALESCE(v_limite_todas, 0));

    BEGIN
      INSERT INTO public.tint_contagem_item (contagem_id, tint_corante_id, latas_qt, latas_gl, sobra_quartos,
                                             chegou_qt, chegou_gl, ml_lacrado, ml_sobra, chegou_ml, chegou_pedido_ml,
                                             a_caminho_ml, vencido_ml)
      VALUES (v_id, v_wp, v_qt, v_gl, v_sobra, v_cqt, v_cgl,
              v_qt * k.lata_qt_ml + v_gl * k.lata_gl_ml, v_sobra * k.quarto_ml, v_chegou, 0, v_caminho, v_vencido);
    EXCEPTION WHEN unique_violation THEN
      RAISE EXCEPTION 'contagem: corante % repetido', v_wp USING ERRCODE = 'TC003';
    END;

    -- Aloca o "chegou": primeiro às NFs pendentes, em ordem; o resto é pedido sem NF (o bolsão do §4.3).
    v_resto := v_aloca;
    FOR v_i IN 1 .. COALESCE(array_length(v_nf_ids, 1), 0) LOOP
      EXIT WHEN v_resto <= 0;
      INSERT INTO public.tint_contagem_entrada_vista (contagem_id, tint_corante_id, nfe_item_id, ml)
      VALUES (v_id, v_wp, v_nf_ids[v_i], least(v_resto, v_nf_pend[v_i]));
      v_resto := v_resto - least(v_resto, v_nf_pend[v_i]);
    END LOOP;
    UPDATE public.tint_contagem_item SET chegou_pedido_ml = v_resto
     WHERE contagem_id = v_id AND tint_corante_id = v_wp;

    -- Uma leitura por origem ativa no instante da contagem; nenhuma de origem inativa ou desconhecida.
    IF jsonb_typeof(COALESCE(v_it -> 'canisters', '[]'::jsonb)) <> 'array' THEN
      RAISE EXCEPTION 'contagem: canisters do corante % não é lista', v_wp USING ERRCODE = 'TC003';
    END IF;
    FOR v_can IN SELECT * FROM jsonb_array_elements(COALESCE(v_it -> 'canisters', '[]'::jsonb))
    LOOP
      IF jsonb_typeof(v_can) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'contagem: leitura de canister do corante % não é objeto', v_wp USING ERRCODE = 'TC003';
      END IF;
      IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_origem o
                      WHERE o.empresa = v_empresa AND o.account = v_can ->> 'account'
                        AND o.store_code = v_can ->> 'store_code'
                        AND o.ativa_desde <= v_em AND (o.desativada_em IS NULL OR o.desativada_em > v_em)) THEN
        RAISE EXCEPTION 'contagem: máquina %/% não está ativa no depósito', v_can ->> 'account', v_can ->> 'store_code'
          USING ERRCODE = 'TC003';
      END IF;
      -- A calibração vigente da máquina decide O QUE se lê (a mesma escolha da tint_canister_ml: a do WP vence a do
      -- modelo, depois a vigência mais recente, depois a versão): 'altura' (tabela altura → ml) ou 'ml_maquina' (o ml
      -- que o software da máquina mostra). Sem calibração, o WP não é contado: nunca se supõe canister vazio.
      SELECT c.* INTO v_conv
        FROM public.tint_canister_conversao c
       WHERE c.account = v_can ->> 'account' AND c.store_code = v_can ->> 'store_code'
         AND (c.tint_corante_id = v_wp OR c.tint_corante_id IS NULL)
         AND c.vigente_desde <= v_em
       ORDER BY (c.tint_corante_id IS NULL), c.vigente_desde DESC, c.versao DESC
       LIMIT 1;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'tabela de conversão do canister não cadastrada (%/%, corante %)',
          v_can ->> 'account', v_can ->> 'store_code', v_wp USING ERRCODE = 'TC002';
      END IF;

      IF v_conv.modo = 'ml_maquina' THEN
        -- O ml da tela da máquina é o TOTAL no canister (o volume morto da calibração sai uma vez, no estimador).
        -- Só número JSON (texto, nulo ou ausente é recusado: ausente ≠ zero); negativo ou acima da capacidade do
        -- canister do corante (quando cadastrada) é leitura errada, nunca truncada.
        IF v_can ? 'altura_mm' THEN
          RAISE EXCEPTION 'contagem: a máquina %/% é lida em ml, não em altura (corante %)',
            v_can ->> 'account', v_can ->> 'store_code', v_wp USING ERRCODE = 'TC003';
        END IF;
        IF jsonb_typeof(v_can -> 'ml') IS DISTINCT FROM 'number' THEN
          RAISE EXCEPTION 'contagem: falta o ml do canister da máquina %/% no corante %',
            v_can ->> 'account', v_can ->> 'store_code', v_wp USING ERRCODE = 'TC003';
        END IF;
        v_ml := (v_can ->> 'ml')::numeric;
        SELECT tc.capacidade_canister_ml INTO v_cap FROM public.tint_corantes tc WHERE tc.id = v_wp;
        IF v_ml < 0 OR v_ml > v_cap THEN
          RAISE EXCEPTION 'contagem: % ml fora do domínio do canister (0 a % ml) no corante %',
            v_ml, COALESCE(v_cap::text, 'sem teto'), v_wp USING ERRCODE = 'TC003';
        END IF;
        BEGIN
          INSERT INTO public.tint_contagem_canister (contagem_id, tint_corante_id, account, store_code, fonte, altura_mm,
                                                     conversao_id, ml)
          VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', 'ml_maquina', NULL, v_conv.id, v_ml);
        EXCEPTION WHEN unique_violation THEN
          RAISE EXCEPTION 'contagem: canister repetido no corante %', v_wp USING ERRCODE = 'TC003';
        END;
      ELSE
        IF v_can ? 'ml' THEN
          RAISE EXCEPTION 'contagem: a máquina %/% é lida em altura (tabela altura → ml), não em ml (corante %)',
            v_can ->> 'account', v_can ->> 'store_code', v_wp USING ERRCODE = 'TC003';
        END IF;
        BEGIN
          v_altura := (v_can ->> 'altura_mm')::numeric;
        EXCEPTION WHEN invalid_text_representation THEN
          RAISE EXCEPTION 'contagem: altura inválida no corante %', v_wp USING ERRCODE = 'TC003';
        END;
        IF v_altura IS NULL OR NOT (v_altura >= 0 AND v_altura < 'Infinity'::numeric) THEN
          RAISE EXCEPTION 'contagem: altura % fora do domínio no corante %', v_altura, v_wp USING ERRCODE = 'TC003';
        END IF;
        SELECT * INTO v_leit FROM public.tint_canister_ml(v_can ->> 'account', v_can ->> 'store_code', v_wp, v_altura, v_em);
        BEGIN
          INSERT INTO public.tint_contagem_canister (contagem_id, tint_corante_id, account, store_code, fonte, altura_mm,
                                                     conversao_id, ml)
          VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', 'altura', v_altura, v_leit.conversao_id, v_leit.ml);
        EXCEPTION WHEN unique_violation THEN
          RAISE EXCEPTION 'contagem: canister repetido no corante %', v_wp USING ERRCODE = 'TC003';
        END;
      END IF;
    END LOOP;
    IF EXISTS (SELECT 1 FROM public.tint_estoque_origem o
                WHERE o.empresa = v_empresa AND o.ativa_desde <= v_em
                  AND (o.desativada_em IS NULL OR o.desativada_em > v_em)
                  AND NOT EXISTS (SELECT 1 FROM public.tint_contagem_canister cc
                                   WHERE cc.contagem_id = v_id AND cc.tint_corante_id = v_wp
                                     AND cc.account = o.account AND cc.store_code = o.store_code)) THEN
      RAISE EXCEPTION 'contagem: falta a leitura do canister de alguma máquina ativa no corante %', v_wp
        USING ERRCODE = 'TC003';
    END IF;
    v_n := v_n + 1;
  END LOOP;

  v_res := jsonb_build_object('contagem_id', v_id, 'client_uuid', v_client, 'empresa', v_empresa,
                              'contado_em', v_em, 'itens', v_n);
  UPDATE public.tint_contagem SET resultado = v_res WHERE id = v_id;
  RETURN v_res;
END
$$;

REVOKE ALL ON FUNCTION public.tint_contagem_registrar(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tint_contagem_registrar(jsonb) TO authenticated;

-- ── PÓS: corpo = este, atributos e ACL, colunas, calibração de toda origem ativa — e a RPC RODA ──────────────
DO $pos$
DECLARE
  p record;
  v_staff uuid;
  v_wp uuid;
  v_n integer;
  v_r jsonb;
  v_cc record;
  v_est record;
  v_client uuid := gen_random_uuid();
BEGIN
  SELECT x.prosrc, x.prosecdef, x.provolatile, array_to_string(x.proconfig, ';') AS cfg INTO p
    FROM pg_catalog.pg_proc x WHERE x.oid = to_regprocedure('public.tint_contagem_registrar(jsonb)');
  IF md5(p.prosrc) IS DISTINCT FROM 'fe6a2899e100e0e15bc2ffbc4ab97a8c' THEN
    RAISE EXCEPTION 'POS FALHOU: tint_contagem_registrar não é o corpo desta migration (md5 %)', md5(p.prosrc);
  END IF;
  IF p.prosecdef IS NOT TRUE OR p.provolatile IS DISTINCT FROM 'v' OR p.cfg IS DISTINCT FROM 'search_path=public, pg_temp' THEN
    RAISE EXCEPTION 'POS FALHOU: atributos de tint_contagem_registrar mudaram';
  END IF;
  IF has_function_privilege('anon', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.tint_contagem_registrar(jsonb)', 'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_catalog.pg_proc x, aclexplode(x.proacl) a
                 WHERE x.oid = to_regprocedure('public.tint_contagem_registrar(jsonb)') AND a.grantee = 0) THEN
    RAISE EXCEPTION 'POS FALHOU: ACL de tint_contagem_registrar (anon ou PUBLIC executa, ou authenticated não)';
  END IF;
  IF (SELECT is_nullable FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'tint_contagem_canister' AND column_name = 'altura_mm') IS DISTINCT FROM 'YES' THEN
    RAISE EXCEPTION 'POS FALHOU: tint_contagem_canister.altura_mm continua NOT NULL';
  END IF;

  -- Toda origem ativa tem calibração vigente agora (a M01 da prod: a ml_maquina do seed, se não havia outra).
  SELECT count(*) INTO v_n
    FROM public.tint_estoque_origem o
   WHERE o.desativada_em IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.tint_canister_conversao c
                      WHERE c.account = o.account AND c.store_code = o.store_code AND c.vigente_desde <= now());
  IF v_n IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'POS FALHOU: % origem(ns) ativa(s) sem calibração vigente', v_n;
  END IF;

  -- A RPC RODA (PL/pgSQL é late-bound) e o estimador soma a leitura em ml: num sub-bloco DESFEITO pela sentinela.
  -- Só onde há o que exercitar: um staff, uma origem ativa com calibração ml_maquina e um WP no catálogo.
  SELECT ur.user_id INTO v_staff FROM public.user_roles ur
   WHERE ur.role IN ('master'::public.app_role, 'employee'::public.app_role) ORDER BY ur.user_id LIMIT 1;
  SELECT c.tint_corante_id INTO v_wp FROM public.tint_estoque_wp_catalogo('OBEN') c ORDER BY c.tint_corante_id LIMIT 1;
  -- Toda origem ativa do depósito precisa estar em ml_maquina para o payload só com `ml` (uma em altura recusaria).
  SELECT count(*) AS n, count(*) FILTER (WHERE (SELECT c.modo FROM public.tint_canister_conversao c
                                            WHERE c.account = o.account AND c.store_code = o.store_code
                                              AND (c.tint_corante_id = v_wp OR c.tint_corante_id IS NULL)
                                              AND c.vigente_desde <= now()
                                            ORDER BY (c.tint_corante_id IS NULL), c.vigente_desde DESC, c.versao DESC
                                            LIMIT 1) = 'ml_maquina') AS n_ml
    INTO v_cc
    FROM public.tint_estoque_origem o
   WHERE o.empresa = 'OBEN' AND o.desativada_em IS NULL;
  IF v_staff IS NULL OR v_wp IS NULL OR v_cc.n = 0 OR v_cc.n IS DISTINCT FROM v_cc.n_ml THEN
    -- WARNING (não NOTICE): o log do envelope mostra se a PÓS exercitou ou pulou — ausência de linha não é prova.
    RAISE WARNING 'POS PULADA: sem staff, WP ou máquina ml_maquina para exercitar a RPC';
    RETURN;
  END IF;
  BEGIN
    PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', v_staff, 'role', 'authenticated')::text, true);
    v_r := public.tint_contagem_registrar(jsonb_build_object(
      'client_uuid', v_client, 'empresa', 'OBEN',
      'contado_em', to_char(now() AT TIME ZONE 'UTC' - interval '1 minute', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
      'itens', jsonb_build_array(jsonb_build_object(
        'tint_corante_id', v_wp, 'latas_qt', 0, 'latas_gl', 0, 'sobra_quartos', 0, 'chegou_qt', 0, 'chegou_gl', 0,
        'canisters', (SELECT jsonb_agg(jsonb_build_object('account', o.account, 'store_code', o.store_code, 'ml', 543.5))
                        FROM public.tint_estoque_origem o
                       WHERE o.empresa = 'OBEN' AND o.desativada_em IS NULL)))));
    SELECT count(*) FILTER (WHERE cc.fonte = 'ml_maquina' AND cc.altura_mm IS NULL AND cc.ml = 543.5) AS ok, count(*) AS n
      INTO v_cc
      FROM public.tint_contagem_canister cc WHERE cc.contagem_id = (v_r ->> 'contagem_id')::uuid;
    IF v_cc.n IS DISTINCT FROM v_cc.ok OR v_cc.n < 1 THEN
      RAISE EXCEPTION 'POS FALHOU: a leitura em ml não foi gravada como ml_maquina (% de %)', v_cc.ok, v_cc.n;
    END IF;
    SELECT e.contado_ml, e.canisters INTO v_est
      FROM public.tint_estoque_wp_estimado_em_interno('OBEN', now()) e WHERE e.tint_corante_id = v_wp;
    IF v_est.contado_ml IS DISTINCT FROM 543.5 * v_cc.n
       OR (SELECT count(*) FROM jsonb_array_elements(v_est.canisters) j
            WHERE (j ->> 'contado_ml')::numeric = 543.5 AND (j ->> 'volume_morto_ml')::numeric IS NOT NULL) IS DISTINCT FROM v_cc.n::bigint THEN
      RAISE EXCEPTION 'POS FALHOU: o estimador não leu a contagem em ml (contado %, canisters %)', v_est.contado_ml, v_est.canisters;
    END IF;
    RAISE WARNING 'POS EXERCITADA: RPC gravou % leitura(s) em ml e o estimador leu (contado % ml) — desfazendo', v_cc.n, v_est.contado_ml;
    RAISE EXCEPTION USING ERRCODE = 'TPOS0', MESSAGE = 'PÓS: desfaz o cenário de contagem';
  EXCEPTION WHEN SQLSTATE 'TPOS0' THEN
    NULL;
  END;
  IF EXISTS (SELECT 1 FROM public.tint_contagem c WHERE c.client_uuid = v_client) THEN
    RAISE EXCEPTION 'POS FALHOU: o cenário de contagem da PÓS não foi desfeito';
  END IF;
END
$pos$;
