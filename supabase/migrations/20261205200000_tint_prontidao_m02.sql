-- ============================================================================================================
-- Giro de corante, Fase 2, PR 6: prontidão para a 2ª máquina (M02) — banco.
--
-- Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §10 e §11 item 6.
-- Prova: db/test-tint-prontidao-m02.sh (PG17, controle + --falsificar, C e pt_BR.UTF-8).
--
-- O que muda (nenhuma M02 é cadastrada aqui; a M02 entra só como CAPACIDADE):
--   1. Modo 'preparations_only' no enum tint_integration_mode (a edge e o conector decidem por rota; nenhuma função
--      SQL lê o modo além da promoção abaixo, que só compara com 'automatic_primary').
--   2. sync_token ÚNICO: a edge passa a localizar o agente PELO TOKEN e conferir o store_code declarado.
--   3. Mapa de corantes por origem (tint_corante_origem): a promoção resolve o WP pelo trio (account, store_code,
--      id local). A M01 nasce com o mapa atual, validado. A ponte da conta (tint_corantes.id_corante_sayersystem) só
--      vale para a origem dona do catálogo (automatic_primary): a M01 instalada segue igual, inclusive para um corante
--      novo no catálogo dela; a M02 resolve só pelo mapa. Corante conhecido fora do escopo (PU) aponta para a linha
--      PU de tint_corantes; id desconhecido fica NULL. Validar o mapa de uma origem RECOMPÕE os fatos NULL dela, num
--      passo explícito e auditado (tint_corante_origem_validar → tint_corante_origem_recomposicao).
--   4. O giro da Fase 1 (tint_corante_consumo_diario_em / tint_corante_giro_em) troca "uma loja só" pela soma das
--      origens do depósito, e os literais oben/OBEN viram parâmetro de empresa (as versões de 1 argumento, lidas
--      pelas views, delegam para 'OBEN': a aba continua só OBEN). O estado 'mais_de_uma_loja' deixa de existir.
--   5. Estimador: a desativação formal de uma origem depois da contagem tira da máquina o líquido que restava no
--      canister (descartado sai do total; transferido vai para a sobra); a origem que projeta com a taxa de outra
--      (menos de 30 d cobertos) marca 'projetada'.
--
-- Recria 4 funções VIVAS no molde TRAVA → PRE anti-deriva → CREATE → PÓS. Predecessores (md5 do prosrc na PROD,
-- psql-ro 2026-12-05): tint_promote_preparacoes 36eca0852f570cc1f464b4b1553b6333 (= 20261028100000);
-- tint_corante_consumo_diario_em(timestamptz) 21db89fd14532d57082c406f333d82eb e tint_corante_giro_em(timestamptz)
-- d674c7c24eb7d7be8f19c60944881bdf (= 20261028100100); tint_estoque_wp_estimado_em_interno
-- acf0c49cce4fd75ed0b57844058f5da4 (= 20261205110000). CREATE OR REPLACE preserva o ACL; a PÓS confere.
--
-- Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação é do executor). O valor novo do enum não é
-- USADO nesta transação (só comparado em texto pela edge), o que o ALTER TYPE ... ADD VALUE exige.
-- ============================================================================================================

-- ── TRAVA, antes de ler: ALTER sem efeito em cada função VIVA que a PRE guarda e que este arquivo recria ─────
DO $trava$
BEGIN
  IF to_regprocedure('public.tint_promote_preparacoes(uuid)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_promote_preparacoes(uuid) VOLATILE;
  END IF;
  IF to_regprocedure('public.tint_corante_consumo_diario_em(timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_corante_consumo_diario_em(timestamptz) STABLE;
  END IF;
  IF to_regprocedure('public.tint_corante_giro_em(timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_corante_giro_em(timestamptz) STABLE;
  END IF;
  IF to_regprocedure('public.tint_estoque_wp_estimado_em_interno(text, timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_estoque_wp_estimado_em_interno(text, timestamptz) STABLE;
  END IF;
END
$trava$;

-- ── PRE: md5 EXATO do corpo vivo ∈ {predecessor revisado, este}. Ausente ou outro ABORTA ─────────────────────
DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT x.alvo, (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.' || x.alvo)) AS vivo,
           x.predecessor, x.este
      FROM (VALUES
        ('tint_promote_preparacoes(uuid)', '36eca0852f570cc1f464b4b1553b6333', 'e2da27921f1a42b89dc405e87bcdaae7'),
        ('tint_corante_consumo_diario_em(timestamptz)', '21db89fd14532d57082c406f333d82eb', '34722614b96bf02c9c26171eda29ba2d'),
        ('tint_corante_giro_em(timestamptz)', 'd674c7c24eb7d7be8f19c60944881bdf', '5534354ada6e4528e18816ae01e7b34c'),
        ('tint_estoque_wp_estimado_em_interno(text, timestamptz)', 'acf0c49cce4fd75ed0b57844058f5da4', '2590b9f2db31238358d9d954a8b03aaa')
      ) AS x(alvo, predecessor, este)
  LOOP
    IF r.vivo IS NULL OR r.vivo NOT IN (r.predecessor, r.este) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o predecessor revisado nem este — reconcilie antes de aplicar',
        r.alvo, r.vivo;
    END IF;
  END LOOP;
  IF to_regclass('public.tint_estoque_origem') IS NULL OR to_regclass('public.tint_integration_settings') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: tint_estoque_origem/tint_integration_settings ausentes';
  END IF;
  -- O token passa a ser chave: dois agentes com o mesmo token tornariam a identidade ambígua.
  IF EXISTS (SELECT 1 FROM public.tint_integration_settings s WHERE s.sync_token IS NOT NULL
              GROUP BY s.sync_token HAVING count(*) > 1) THEN
    RAISE EXCEPTION 'PRE FALHOU: sync_token repetido em tint_integration_settings';
  END IF;
END
$pre$;

-- ── 1. Modo "só preparações" (§10) ──────────────────────────────────────────────────────────────────────────
ALTER TYPE public.tint_integration_mode ADD VALUE IF NOT EXISTS 'preparations_only';

-- ── 2. Identidade pelo token (§10): a edge busca por sync_token e confere o store_code declarado ────────────
CREATE UNIQUE INDEX IF NOT EXISTS tint_integration_settings_sync_token_key
  ON public.tint_integration_settings (sync_token) WHERE sync_token IS NOT NULL;

-- ── 3. Mapa de corantes por origem (§10) ────────────────────────────────────────────────────────────────────
-- Toda linha é VALIDADA (não há rascunho): id local sem linha = desconhecido (WP NULL no fato). O corante conhecido
-- fora do escopo (PU) aponta para a linha dele em tint_corantes, que não é WP (sem omie_product_id).
CREATE TABLE IF NOT EXISTS public.tint_corante_origem (
  account               text NOT NULL,
  store_code            text NOT NULL,
  id_corante_origem     text NOT NULL,
  codigo_corante_origem text,
  tint_corante_id       uuid NOT NULL REFERENCES public.tint_corantes(id),
  validado_em           timestamptz NOT NULL,
  validado_por          uuid,
  validado_via          text NOT NULL,
  recomposicao_id       bigint,
  PRIMARY KEY (account, store_code, id_corante_origem),
  CONSTRAINT tint_corante_origem_id_nao_vazio CHECK (btrim(id_corante_origem) <> ''),
  CONSTRAINT tint_corante_origem_via CHECK (validado_via IN ('ponte_catalogo', 'rpc_master', 'envelope')),
  CONSTRAINT tint_corante_origem_autor CHECK ((validado_via = 'rpc_master') = (validado_por IS NOT NULL))
);

-- Recibo de cada validação: o que foi mapeado e quantos fatos NULL daquela origem foram recompostos.
CREATE TABLE IF NOT EXISTS public.tint_corante_origem_recomposicao (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  account           text NOT NULL,
  store_code        text NOT NULL,
  executado_em      timestamptz NOT NULL,
  executado_por     uuid,
  via               text NOT NULL CHECK (via IN ('rpc_master', 'envelope')),
  itens             jsonb NOT NULL,
  novos             integer NOT NULL,
  ja_validados      integer NOT NULL,
  fatos_recompostos integer NOT NULL
);

ALTER TABLE public.tint_corante_origem ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_corante_origem_recomposicao ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS tint_corante_origem_staff_le ON public.tint_corante_origem;
CREATE POLICY tint_corante_origem_staff_le ON public.tint_corante_origem FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_corante_origem_recomposicao_staff_le ON public.tint_corante_origem_recomposicao;
CREATE POLICY tint_corante_origem_recomposicao_staff_le ON public.tint_corante_origem_recomposicao FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
REVOKE ALL ON public.tint_corante_origem, public.tint_corante_origem_recomposicao
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.tint_corante_origem, public.tint_corante_origem_recomposicao TO authenticated, service_role;

-- Seed: a M01 nasce com o mapa ATUAL (a ponte da conta), validado; o código local é o último visto nos fatos.
INSERT INTO public.tint_corante_origem (account, store_code, id_corante_origem, codigo_corante_origem, tint_corante_id,
                                        validado_em, validado_por, validado_via)
SELECT o.account, o.store_code, tc.id_corante_sayersystem,
       (SELECT c.codigo_corante_origem FROM public.tint_consumo_corante c
         WHERE c.account = o.account AND c.store_code = o.store_code AND c.id_corante_origem = tc.id_corante_sayersystem
           AND c.codigo_corante_origem IS NOT NULL
         ORDER BY c.data_dosagem DESC LIMIT 1),
       tc.id, now(), NULL, 'ponte_catalogo'
  FROM public.tint_estoque_origem o
  JOIN public.tint_corantes tc ON tc.account = o.account
 WHERE o.account = 'oben' AND o.store_code = 'M01'
   AND tc.id_corante_sayersystem IS NOT NULL AND btrim(tc.id_corante_sayersystem) <> ''
ON CONFLICT (account, store_code, id_corante_origem) DO NOTHING;

CREATE OR REPLACE FUNCTION public.tint_promote_preparacoes(p_run_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  k          record;
  r          record;
  m          record;
  pl         record;
  ex         record;
  v_np       int;
  v_nr       int;
  v_nd       int;
  v_ni       int;
  v_min      text;
  v_max      text;
  v_fora     boolean;
  v_ids      text[];
  v_itens    int;
  v_sem      int;
  v_lotes    int;
  v_completa boolean := false;
  v_falha    text;
  v_herda    boolean;
BEGIN
  SELECT * INTO k FROM public.tint_corante_constantes();
  SELECT sr.id, sr.account, sr.store_code, sr.sync_type, sr.started_at INTO r
    FROM public.tint_sync_runs sr WHERE sr.id = p_run_id;
  IF r.id IS NULL OR r.sync_type IS DISTINCT FROM 'preparations' THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'tipo_errado');
  END IF;
  IF EXISTS (SELECT 1 FROM public.tint_consumo_runs_aplicados ra WHERE ra.sync_run_id = p_run_id) THEN
    RETURN jsonb_build_object('ok', true, 'acao', 'ja_aplicado');
  END IF;
  SELECT * INTO m FROM public.tint_staging_preparacao_manifestos sm WHERE sm.sync_run_id = p_run_id;
  IF m.sync_run_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sem_manifesto');
  END IF;

  -- Identidade: a extração foi emitida pelo plano desta loja, com esta janela.
  SELECT * INTO pl FROM public.tint_consumo_planos p WHERE p.extracao_id = m.extracao_id;
  IF pl.extracao_id IS NULL OR pl.account <> r.account OR pl.store_code <> r.store_code
     OR m.account <> r.account OR m.store_code <> r.store_code
     OR pl.modo <> m.modo OR pl.janela_desde <> m.janela_desde OR m.janela_ate > pl.janela_ate THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'extracao_nao_planejada');
  END IF;

  -- Coerência do lote.
  SELECT count(*) FILTER (WHERE s.rejeicao_motivo IS NULL), count(*) FILTER (WHERE s.rejeicao_motivo IS NOT NULL),
         count(DISTINCT s.preparacao_id), min(s.preparacao_id COLLATE "C"), max(s.preparacao_id COLLATE "C"),
         bool_or(s.data_preparacao IS NULL OR s.data_preparacao < m.janela_desde OR s.data_preparacao >= m.janela_ate)
    INTO v_np, v_nr, v_nd, v_min, v_max, v_fora
    FROM public.tint_staging_preparacoes s WHERE s.sync_run_id = p_run_id;
  SELECT count(*) INTO v_ni FROM public.tint_staging_preparacao_itens i WHERE i.sync_run_id = p_run_id;
  v_falha := CASE
    WHEN v_np <> m.n_preparacoes OR v_nr <> m.n_rejeitadas OR v_ni <> m.n_itens THEN 'contagem_divergente'
    WHEN v_nd <> v_np + v_nr THEN 'preparacao_duplicada'
    WHEN v_min IS DISTINCT FROM m.primeira_preparacao_id OR v_max IS DISTINCT FROM m.ultima_preparacao_id
      THEN 'preparacao_fora_da_faixa_do_lote'
    WHEN v_fora THEN 'dosagem_fora_da_janela'
    WHEN m.consultado_em > r.started_at + k.relogio_tolerancia THEN 'relogio_origem_adiantado'
    WHEN m.total_lotes > k.max_lotes_extracao THEN 'extracao_grande'
    WHEN EXISTS (SELECT 1 FROM public.tint_staging_preparacao_itens i
                   LEFT JOIN public.tint_staging_preparacoes s
                          ON s.id = i.staging_preparacao_id AND s.sync_run_id = p_run_id
                  WHERE i.sync_run_id = p_run_id
                    AND (s.id IS NULL OR s.rejeicao_motivo IS NOT NULL OR i.ordem IS NULL
                         OR i.ordem NOT BETWEEN 1 AND 6 OR i.qtd_ml IS NULL OR i.qtd_ml = 'NaN'
                         OR NOT (i.qtd_ml > 0 AND i.qtd_ml <= 18000))) THEN 'item_invalido'
    WHEN EXISTS (SELECT 1 FROM public.tint_staging_preparacao_itens i WHERE i.sync_run_id = p_run_id
                  GROUP BY i.staging_preparacao_id, i.ordem HAVING count(*) > 1) THEN 'item_invalido'
  END;
  IF v_falha IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', v_falha);
  END IF;

  -- Coerência da extração (metadados imutáveis; lotes 1..N disjuntos).
  SELECT * INTO ex FROM public.tint_consumo_extracoes e WHERE e.extracao_id = m.extracao_id FOR UPDATE;
  IF ex.extracao_id IS NOT NULL THEN
    v_falha := CASE
      WHEN ex.janela_ate <> m.janela_ate OR ex.consultado_em <> m.consultado_em OR ex.total_lotes <> m.total_lotes
        THEN 'extracao_divergente'
      WHEN m.lote > ex.total_lotes THEN 'lote_fora_da_faixa'
      WHEN EXISTS (SELECT 1 FROM public.tint_consumo_extracao_lotes l
                    WHERE l.extracao_id = m.extracao_id AND l.lote = m.lote) THEN 'lote_duplicado'
      WHEN m.primeira_preparacao_id IS NOT NULL AND EXISTS (
             SELECT 1 FROM public.tint_consumo_extracao_lotes l
              WHERE l.extracao_id = m.extracao_id AND l.primeira_preparacao_id IS NOT NULL
                AND l.primeira_preparacao_id COLLATE "C" <= m.ultima_preparacao_id COLLATE "C"
                AND m.primeira_preparacao_id COLLATE "C" <= l.ultima_preparacao_id COLLATE "C")
        THEN 'lotes_sobrepostos'
    END;
    IF v_falha IS NOT NULL THEN
      RETURN jsonb_build_object('ok', false, 'motivo', v_falha);
    END IF;
  ELSE
    INSERT INTO public.tint_consumo_extracoes (extracao_id, account, store_code, modo, janela_desde, janela_ate,
                                               consultado_em, total_lotes, criada_em)
    VALUES (m.extracao_id, r.account, r.store_code, m.modo, m.janela_desde, m.janela_ate,
            m.consultado_em, m.total_lotes, clock_timestamp());
  END IF;

  -- Mapa de corantes por origem (§10): a validação do mapa desta origem e esta promoção não se cruzam (a validação
  -- recompõe os fatos com WP NULL; sem a trava, um lote promovido no meio ficaria NULL para sempre).
  PERFORM pg_advisory_xact_lock_shared(hashtext('tint_corante_origem|' || r.account || '|' || r.store_code));
  -- A ponte da conta (tint_corantes.id_corante_sayersystem) só vale para a origem DONA do catálogo: a que roda em
  -- automatic_primary, cujo catálogo é o que preenche tint_corantes. Outra origem (M02) resolve só pelo mapa dela.
  v_herda := EXISTS (SELECT 1 FROM public.tint_integration_settings st
                      WHERE st.account = r.account AND st.store_code = r.store_code
                        AND st.integration_mode = 'automatic_primary');

  -- Versão = (started_at, id) do run: a ORDEM DE CHEGADA (correção 3). Só as mais novas aplicam.
  SELECT array_agg(s.preparacao_id) INTO v_ids
    FROM public.tint_staging_preparacoes s
    LEFT JOIN public.tint_consumo_preparacao h
           ON h.account = r.account AND h.store_code = r.store_code AND h.preparacao_id = s.preparacao_id
   WHERE s.sync_run_id = p_run_id
     AND (h.preparacao_id IS NULL OR (h.run_criado_em, h.sync_run_id) < (r.started_at, r.id));
  v_ids := COALESCE(v_ids, '{}'::text[]);

  INSERT INTO public.tint_consumo_preparacao AS h (account, store_code, preparacao_id, data_dosagem, situacao,
                                                   motivo_rejeicao, versao_fonte_em, run_criado_em, sync_run_id)
  SELECT r.account, r.store_code, s.preparacao_id, s.data_preparacao,
         CASE WHEN s.rejeicao_motivo IS NULL THEN 'valida' ELSE 'rejeitada' END,
         s.rejeicao_motivo, m.consultado_em, r.started_at, r.id
    FROM public.tint_staging_preparacoes s
   WHERE s.sync_run_id = p_run_id AND s.preparacao_id = ANY (v_ids)
  ON CONFLICT (account, store_code, preparacao_id) DO UPDATE
     SET data_dosagem = EXCLUDED.data_dosagem, situacao = EXCLUDED.situacao,
         motivo_rejeicao = EXCLUDED.motivo_rejeicao, versao_fonte_em = EXCLUDED.versao_fonte_em,
         run_criado_em = EXCLUDED.run_criado_em, sync_run_id = EXCLUDED.sync_run_id;

  -- Apaga TODOS os itens das preparações aplicadas e insere os do run (edição na origem converge).
  DELETE FROM public.tint_consumo_corante cc
   WHERE cc.account = r.account AND cc.store_code = r.store_code AND cc.preparacao_id = ANY (v_ids);
  INSERT INTO public.tint_consumo_corante (account, store_code, preparacao_id, ordem, id_corante_origem,
                                           codigo_corante_origem, tint_corante_id, qtd_ml, peso_especifico,
                                           data_dosagem, sync_run_id, run_criado_em)
  SELECT r.account, r.store_code, s.preparacao_id, i.ordem, i.id_corante, i.codigo_corante,
         COALESCE((SELECT mo.tint_corante_id FROM public.tint_corante_origem mo
                    WHERE mo.account = r.account AND mo.store_code = r.store_code
                      AND mo.id_corante_origem = i.id_corante),
                  CASE WHEN v_herda THEN (SELECT tc.id FROM public.tint_corantes tc
                                           WHERE tc.account = r.account AND tc.id_corante_sayersystem = i.id_corante) END),
         i.qtd_ml, i.peso_especifico, s.data_preparacao, r.id, r.started_at
    FROM public.tint_staging_preparacao_itens i
    JOIN public.tint_staging_preparacoes s ON s.id = i.staging_preparacao_id AND s.sync_run_id = p_run_id
   WHERE i.sync_run_id = p_run_id AND s.rejeicao_motivo IS NULL AND s.preparacao_id = ANY (v_ids);
  GET DIAGNOSTICS v_itens = ROW_COUNT;
  SELECT count(*) INTO v_sem FROM public.tint_consumo_corante cc
   WHERE cc.account = r.account AND cc.store_code = r.store_code AND cc.sync_run_id = r.id
     AND cc.tint_corante_id IS NULL;

  INSERT INTO public.tint_consumo_extracao_lotes (extracao_id, lote, sync_run_id, n_preparacoes, n_rejeitadas,
                                                  n_itens, primeira_preparacao_id, ultima_preparacao_id,
                                                  promovido_em)
  VALUES (m.extracao_id, m.lote, p_run_id, m.n_preparacoes, m.n_rejeitadas, m.n_itens,
          m.primeira_preparacao_id, m.ultima_preparacao_id, clock_timestamp());
  INSERT INTO public.tint_consumo_runs_aplicados (sync_run_id, extracao_id, lote, aplicado_em)
  VALUES (p_run_id, m.extracao_id, m.lote, clock_timestamp());
  SELECT count(*) INTO v_lotes FROM public.tint_consumo_extracao_lotes l WHERE l.extracao_id = m.extracao_id;
  IF v_lotes = m.total_lotes THEN
    UPDATE public.tint_consumo_extracoes e SET completa_em = clock_timestamp()
     WHERE e.extracao_id = m.extracao_id AND e.completa_em IS NULL;
    v_completa := true;
  END IF;

  -- Retenção por estado (correção 5): o staging do run sai na mesma transação.
  DELETE FROM public.tint_staging_preparacao_itens i WHERE i.sync_run_id = p_run_id;
  DELETE FROM public.tint_staging_preparacoes s WHERE s.sync_run_id = p_run_id;
  DELETE FROM public.tint_staging_preparacao_manifestos sm WHERE sm.sync_run_id = p_run_id;

  RETURN jsonb_build_object('ok', true, 'acao', 'aplicado',
                            'preparacoes_aplicadas', cardinality(v_ids),
                            'preparacoes_ignoradas_mais_antigas', v_np + v_nr - cardinality(v_ids),
                            'itens', v_itens, 'itens_sem_ponte', v_sem, 'rejeitadas', v_nr,
                            'extracao', CASE WHEN v_completa THEN 'completa' ELSE 'incompleta' END);
END
$fn$;


-- ── 4. Validação do mapa de uma origem + recomposição dos fatos NULL dela (§10) ────────────────────────────
-- Passo EXPLÍCITO e auditado: o recibo idempotente do run (tint_consumo_runs_aplicados) impede reaplicar o lote, então
-- o fato que chegou com WP NULL só ganha o WP aqui. Só fatos NULL da origem; um WP já validado não se troca por aqui
-- (TM002: corrigir um mapa errado é decisão à parte, com os fatos já resolvidos). Master pelo app, ou a sessão
-- postgres do envelope. Serializa com a promoção da mesma origem (trava exclusiva × compartilhada).
CREATE OR REPLACE FUNCTION public.tint_corante_origem_validar(p_account text, p_store_code text, p_itens jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_via text;
  v_it jsonb;
  v_id text;
  v_cod text;
  v_wp uuid;
  v_atual public.tint_corante_origem%ROWTYPE;
  v_novos integer := 0;
  v_ja integer := 0;
  v_fatos integer;
  v_rec bigint;
BEGIN
  IF v_uid IS NOT NULL AND public.has_role(v_uid, 'master'::public.app_role) THEN
    v_via := 'rpc_master';
  ELSIF v_uid IS NULL AND session_user = 'postgres' THEN
    v_via := 'envelope';
  ELSE
    RAISE EXCEPTION 'tint_corante_origem_validar: só master (ou o envelope)' USING ERRCODE = '42501';
  END IF;

  IF p_account IS NULL OR btrim(p_account) = '' OR p_store_code IS NULL OR btrim(p_store_code) = ''
     OR p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' OR jsonb_array_length(p_itens) = 0 THEN
    RAISE EXCEPTION 'tint_corante_origem_validar: account, store_code e itens (array não vazio) obrigatórios'
      USING ERRCODE = 'TM001';
  END IF;
  IF (SELECT count(*) FROM jsonb_array_elements(p_itens) x) <>
     (SELECT count(DISTINCT x ->> 'id_corante_origem') FROM jsonb_array_elements(p_itens) x) THEN
    RAISE EXCEPTION 'tint_corante_origem_validar: id local repetido no payload' USING ERRCODE = 'TM001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('tint_corante_origem|' || p_account || '|' || p_store_code));
  INSERT INTO public.tint_corante_origem_recomposicao (account, store_code, executado_em, executado_por, via, itens,
                                                       novos, ja_validados, fatos_recompostos)
  VALUES (p_account, p_store_code, clock_timestamp(), v_uid, v_via, p_itens, 0, 0, 0)
  RETURNING id INTO v_rec;

  FOR v_it IN SELECT x FROM jsonb_array_elements(p_itens) x
  LOOP
    IF jsonb_typeof(v_it) <> 'object' OR jsonb_typeof(v_it -> 'id_corante_origem') IS DISTINCT FROM 'string'
       OR btrim(v_it ->> 'id_corante_origem') = '' OR jsonb_typeof(v_it -> 'tint_corante_id') IS DISTINCT FROM 'string' THEN
      RAISE EXCEPTION 'tint_corante_origem_validar: item sem id_corante_origem/tint_corante_id: %', v_it
        USING ERRCODE = 'TM001';
    END IF;
    v_id := v_it ->> 'id_corante_origem';
    v_cod := NULLIF(btrim(COALESCE(v_it ->> 'codigo_corante_origem', '')), '');
    BEGIN
      v_wp := (v_it ->> 'tint_corante_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'tint_corante_origem_validar: tint_corante_id não é uuid: %', v_it USING ERRCODE = 'TM001';
    END;
    -- o corante tem de ser DA CONTA da origem
    IF NOT EXISTS (SELECT 1 FROM public.tint_corantes tc WHERE tc.id = v_wp AND tc.account = p_account) THEN
      RAISE EXCEPTION 'tint_corante_origem_validar: corante % não é da conta %', v_wp, p_account USING ERRCODE = 'TM003';
    END IF;

    SELECT * INTO v_atual FROM public.tint_corante_origem mo
     WHERE mo.account = p_account AND mo.store_code = p_store_code AND mo.id_corante_origem = v_id;
    IF FOUND THEN
      IF v_atual.tint_corante_id <> v_wp THEN
        RAISE EXCEPTION 'tint_corante_origem_validar: id local % de %/% já validado para outro corante', v_id, p_account,
          p_store_code USING ERRCODE = 'TM002';
      END IF;
      v_ja := v_ja + 1;
    ELSE
      INSERT INTO public.tint_corante_origem (account, store_code, id_corante_origem, codigo_corante_origem,
                                              tint_corante_id, validado_em, validado_por, validado_via, recomposicao_id)
      VALUES (p_account, p_store_code, v_id, v_cod, v_wp, clock_timestamp(),
              CASE WHEN v_via = 'rpc_master' THEN v_uid END, v_via, v_rec);
      v_novos := v_novos + 1;
    END IF;
  END LOOP;

  -- Recomposição: só os fatos NULL desta origem cujo id local agora tem mapa.
  UPDATE public.tint_consumo_corante c
     SET tint_corante_id = mo.tint_corante_id
    FROM public.tint_corante_origem mo
   WHERE c.account = p_account AND c.store_code = p_store_code AND c.tint_corante_id IS NULL
     AND mo.account = c.account AND mo.store_code = c.store_code AND mo.id_corante_origem = c.id_corante_origem;
  GET DIAGNOSTICS v_fatos = ROW_COUNT;

  UPDATE public.tint_corante_origem_recomposicao
     SET novos = v_novos, ja_validados = v_ja, fatos_recompostos = v_fatos
   WHERE id = v_rec;
  RETURN jsonb_build_object('ok', true, 'recomposicao_id', v_rec, 'novos', v_novos, 'ja_validados', v_ja,
                            'fatos_recompostos', v_fatos);
END
$$;

-- ── 5. Cobertura do DEPÓSITO (§10): dia coberto = toda origem esperada naquele dia com o dia inteiro coberto ──
-- Esperada = registrada no depósito e ativa em algum instante do dia SP ([ativa_desde, desativada_em)); dia sem
-- origem esperada não é coberto. A janela é a ilha MAIS RECENTE de dias cobertos. coberto_ate = a menor fronteira
-- contínua (ilha_ate) entre as origens esperadas AGORA; uma delas sem cobertura nenhuma = NULL (ausente ≠ zero).
-- Com uma origem só, reproduz a cobertura dela (primeiro/último dia coberto e ilha_ate).
CREATE OR REPLACE FUNCTION public.tint_corante_cobertura_deposito_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (account text, primeiro_dia_coberto date, ultimo_dia_coberto date, coberto_ate timestamptz)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $fn$
  WITH dep AS (
    SELECT d.account FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa
  ), cob AS (
    SELECT * FROM public.tint_consumo_cobertura_em(p_agora)
  ), ori AS (
    SELECT o.ativa_desde, o.desativada_em, c.primeiro_dia_coberto AS pd, c.ultimo_dia_coberto AS ud, c.ilha_ate
      FROM public.tint_estoque_origem o
      LEFT JOIN cob c ON c.account = o.account AND c.store_code = o.store_code
     WHERE o.empresa = p_empresa AND o.ativa_desde <= p_agora
  ), agora AS (
    SELECT CASE WHEN count(*) = 0 OR bool_or(o.ilha_ate IS NULL) THEN NULL ELSE min(o.ilha_ate) END AS coberto_ate
      FROM ori o WHERE o.desativada_em IS NULL OR o.desativada_em > p_agora
  ), dias AS (
    SELECT g::date AS dia
      FROM generate_series((SELECT min(o.pd) FROM ori o)::timestamp, (SELECT max(o.ud) FROM ori o)::timestamp,
                           interval '1 day') g
  ), cobertos AS (
    SELECT d.dia
      FROM dias d
      JOIN ori o ON o.ativa_desde < ((d.dia + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
               AND (o.desativada_em IS NULL OR o.desativada_em > (d.dia::timestamp AT TIME ZONE 'America/Sao_Paulo'))
     GROUP BY d.dia
    HAVING bool_and(o.pd IS NOT NULL AND d.dia BETWEEN o.pd AND o.ud)
  ), ilha AS (
    SELECT c.dia, c.dia - (row_number() OVER (ORDER BY c.dia))::int AS g FROM cobertos c
  ), recente AS (
    SELECT min(i.dia) AS pd, max(i.dia) AS ud
      FROM ilha i WHERE i.g = (SELECT i2.g FROM ilha i2 ORDER BY i2.dia DESC LIMIT 1)
  )
  SELECT dep.account, r.pd, r.ud, a.coberto_ate
    FROM dep CROSS JOIN agora a CROSS JOIN recente r
$fn$;

-- ── 6. Giro da Fase 1 por depósito (§10): versões com p_empresa ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_corante_consumo_diario_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (tint_corante_id uuid, wp_codigo text, dia date, qtd_ml numeric)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $fn$
  WITH k AS (SELECT * FROM public.tint_corante_constantes()),
  cob AS (
    -- Cobertura do DEPÓSITO (§10): dia coberto = toda origem esperada naquele dia coberta; a ilha mais recente.
    SELECT c.* FROM public.tint_corante_cobertura_deposito_em(p_empresa, p_agora) c
     WHERE c.primeiro_dia_coberto IS NOT NULL
  ), ori AS (
    SELECT o.account, o.store_code, o.ativa_desde, o.desativada_em
      FROM public.tint_estoque_origem o WHERE o.empresa = p_empresa
  ), janela AS (
    SELECT cob.account, greatest(cob.primeiro_dia_coberto, cob.ultimo_dia_coberto - (k.horizonte_dias - 1)) AS ini,
           cob.ultimo_dia_coberto AS fim
      FROM cob, k
  ), wp AS (
    SELECT tc.id, substring(op.descricao FROM '^(WP[0-9]{2})\.3900QT') AS wp_codigo
      FROM public.tint_corantes tc
      JOIN public.omie_products op ON op.id = tc.omie_product_id
     WHERE tc.account = (SELECT j.account FROM janela j) AND tc.omie_product_id IS NOT NULL
  ), dias AS (
    SELECT g::date AS dia FROM janela, generate_series(janela.ini::timestamp, janela.fim::timestamp, interval '1 day') g
  ), dosado AS (
    SELECT c.tint_corante_id, (c.data_dosagem AT TIME ZONE 'America/Sao_Paulo')::date AS dia, sum(c.qtd_ml) AS q
      FROM public.tint_consumo_corante c
      JOIN public.tint_consumo_preparacao p
        ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
      -- a soma das origens do depósito, cada dose dentro da janela ATIVA da sua origem
      JOIN ori o ON o.account = c.account AND o.store_code = c.store_code
               AND c.data_dosagem >= o.ativa_desde AND (o.desativada_em IS NULL OR c.data_dosagem < o.desativada_em)
      CROSS JOIN janela j
     WHERE p.situacao = 'valida' AND c.tint_corante_id IS NOT NULL
       AND (c.data_dosagem AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN j.ini AND j.fim
     GROUP BY 1, 2
  )
  SELECT wp.id, wp.wp_codigo, dias.dia, COALESCE(dosado.q, 0)  -- dia COBERTO sem dosagem = zero legítimo
    FROM wp CROSS JOIN dias
    LEFT JOIN dosado ON dosado.tint_corante_id = wp.id AND dosado.dia = dias.dia
$fn$;

-- ── 2. Giro por WP: faixa, regra, teto, excesso ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_corante_giro_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (tint_corante_id uuid, wp_codigo text, descricao text, faixa text, faixa_ultimo_calculo text,
               motivo text, consumo_ml_dia numeric, consumo_ml_dia_60d numeric, giro_mudando boolean,
               ponto_pedido_ml numeric, maior_dosagem_ml numeric, lt_dias_corridos int, lt_fonte text,
               recarga_ml numeric, k_latas int, teto_l numeric, estoque_fechado_l numeric, excesso_l numeric,
               cmc_l numeric, capital_parado numeric, demanda_motor_l_dia numeric, dias_cobertos int,
               confianca text, fresco boolean, coberto_ate timestamptz, capacidade_confirmada boolean)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $fn$
  WITH k AS (SELECT * FROM public.tint_corante_constantes()),
  staff AS (
    SELECT public.has_role(auth.uid(), 'master'::public.app_role)
           OR public.has_role(auth.uid(), 'employee'::public.app_role) AS ok
  ),
  -- Cobertura do DEPÓSITO (§10): a soma das origens dele; o estado 'mais_de_uma_loja' deixou de existir.
  cob AS (SELECT c.* FROM public.tint_corante_cobertura_deposito_em(p_empresa, p_agora) c),
  ori AS (
    SELECT o.account, o.store_code, o.ativa_desde, o.desativada_em
      FROM public.tint_estoque_origem o WHERE o.empresa = p_empresa
  ),
  janela AS (
    SELECT cob.account, cob.coberto_ate AS ilha_ate,
           greatest(cob.primeiro_dia_coberto, cob.ultimo_dia_coberto - (k.horizonte_dias - 1)) AS ini,
           cob.ultimo_dia_coberto AS fim
      FROM cob, k WHERE cob.primeiro_dia_coberto IS NOT NULL
  ),
  ausencia AS (
    -- Volume sem ponte e preparações rejeitadas na janela: acima do limite, faixa 1 em TODOS.
    SELECT (SELECT sum(c.qtd_ml) FILTER (WHERE c.tint_corante_id IS NULL) / NULLIF(sum(c.qtd_ml), 0)
              FROM public.tint_consumo_corante c
              JOIN ori o ON o.account = c.account AND o.store_code = c.store_code
                            AND c.data_dosagem >= o.ativa_desde AND (o.desativada_em IS NULL OR c.data_dosagem < o.desativada_em)
              CROSS JOIN janela j
             WHERE (c.data_dosagem AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN j.ini AND j.fim) AS frac_sem_ponte,
           (SELECT count(*) FILTER (WHERE p.situacao = 'rejeitada')::numeric / NULLIF(count(*), 0)
              FROM public.tint_consumo_preparacao p
              JOIN ori o ON o.account = p.account AND o.store_code = p.store_code
                            AND p.data_dosagem >= o.ativa_desde AND (o.desativada_em IS NULL OR p.data_dosagem < o.desativada_em)
              CROSS JOIN janela j
             WHERE (p.data_dosagem AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN j.ini AND j.fim) AS frac_rejeitadas
  ),
  wp AS (
    SELECT tc.id, tc.descricao, tc.capacidade_canister_ml, tc.capacidade_confirmada,
           op.omie_codigo_produto AS qt_codigo,
           substring(op.descricao FROM '^(WP[0-9]{2})\.3900QT') AS wp_codigo
      FROM public.tint_corantes tc
      JOIN public.omie_products op ON op.id = tc.omie_product_id
     WHERE tc.account = (SELECT d.account FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa)
       AND tc.omie_product_id IS NOT NULL
  ),
  gl AS (
    SELECT DISTINCT ON (wp.id) wp.id, op.omie_codigo_produto AS gl_codigo
      FROM wp JOIN public.omie_products op
        ON op.account = (SELECT d.account FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa)
       AND op.descricao ~ ('^' || wp.wp_codigo || '\.3900GL')
     ORDER BY wp.id, op.omie_codigo_produto
  ),
  diario AS (SELECT * FROM public.tint_corante_consumo_diario_em(p_empresa, p_agora)),
  consumo AS (
    SELECT wp.id,
           count(d.dia)::int AS dias,
           sum(d.qtd_ml) / NULLIF(count(d.dia), 0) AS d,
           sum(d.qtd_ml) FILTER (WHERE d.dia > j.fim - k.regime_janela_dias)
             / NULLIF(count(d.dia) FILTER (WHERE d.dia > j.fim - k.regime_janela_dias), 0) AS d60
      FROM wp CROSS JOIN k
      LEFT JOIN janela j ON true
      LEFT JOIN diario d ON d.tint_corante_id = wp.id
     GROUP BY wp.id
  ),
  maior AS (
    SELECT c.tint_corante_id AS id, max(c.qtd_ml) AS m
      FROM public.tint_consumo_corante c
      JOIN ori o ON o.account = c.account AND o.store_code = c.store_code
                            AND c.data_dosagem >= o.ativa_desde AND (o.desativada_em IS NULL OR c.data_dosagem < o.desativada_em)
              CROSS JOIN janela j
     WHERE (c.data_dosagem AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN j.ini AND j.fim
     GROUP BY c.tint_corante_id
  ),
  lt_sku AS (
    SELECT sp.sku_codigo_omie, ceil(greatest(sp.lt_medio_dias_uteis, sp.lt_p95_dias))::int AS n
      FROM public.sku_parametros sp WHERE sp.empresa = p_empresa
  ),
  lt_proprio AS (
    SELECT wp.id, lq.n AS n_qt, lg.n AS n_gl
      FROM wp LEFT JOIN gl ON gl.id = wp.id
      LEFT JOIN lt_sku lq ON lq.sku_codigo_omie = wp.qt_codigo
      LEFT JOIN lt_sku lg ON lg.sku_codigo_omie = gl.gl_codigo
  ),
  lt_mediana AS (
    SELECT percentile_disc(0.5) WITHIN GROUP (ORDER BY COALESCE(n_qt, n_gl)) AS n
      FROM lt_proprio WHERE COALESCE(n_qt, n_gl) IS NOT NULL
  ),
  lt AS (
    SELECT lp.id, x.n, x.n + 2 * ceil(x.n / 5.0)::int AS ltc,
           CASE WHEN lp.n_qt IS NOT NULL THEN 'QT' WHEN lp.n_gl IS NOT NULL THEN 'GL'
                WHEN x.n IS NOT NULL THEN 'mediana_wp' END AS fonte
      FROM lt_proprio lp CROSS JOIN lt_mediana lm
      CROSS JOIN LATERAL (SELECT COALESCE(lp.n_qt, lp.n_gl, lm.n) AS n) x
  ),
  p90 AS (
    -- P90 das somas em janelas deslizantes de LTc dias INTEIRAMENTE cobertas.
    SELECT lt.id, (percentile_cont(0.9) WITHIN GROUP (ORDER BY w.soma))::numeric AS v
      FROM lt
      JOIN LATERAL (
        SELECT d1.dia, (SELECT sum(d2.qtd_ml) FROM diario d2
                         WHERE d2.tint_corante_id = lt.id AND d2.dia BETWEEN d1.dia AND d1.dia + lt.ltc - 1) AS soma
          FROM diario d1
         WHERE d1.tint_corante_id = lt.id
           AND d1.dia + lt.ltc - 1 <= (SELECT max(d3.dia) FROM diario d3 WHERE d3.tint_corante_id = lt.id)
      ) w ON true
     WHERE lt.ltc IS NOT NULL
     GROUP BY lt.id
  ),
  estoque AS (
    SELECT wp.id,
           CASE WHEN eq.estoque_fisico IS NULL THEN NULL
                WHEN gl.gl_codigo IS NULL THEN eq.estoque_fisico               -- GL não existe: só o QT
                WHEN eg.estoque_fisico IS NULL THEN NULL                       -- GL existe sem estoque: desconhecido
                ELSE eq.estoque_fisico + eg.estoque_fisico END AS fechado_l,
           CASE WHEN pq.demanda_media_diaria IS NULL THEN NULL
                WHEN gl.gl_codigo IS NULL THEN pq.demanda_media_diaria
                WHEN pg.demanda_media_diaria IS NULL THEN NULL                 -- correção 11
                ELSE pq.demanda_media_diaria + pg.demanda_media_diaria END AS demanda_l_dia,
           ip.cmc
      FROM wp LEFT JOIN gl ON gl.id = wp.id
      LEFT JOIN public.sku_estoque_atual eq ON eq.empresa = p_empresa AND eq.sku_codigo_omie = wp.qt_codigo::text
      LEFT JOIN public.sku_estoque_atual eg ON eg.empresa = p_empresa AND eg.sku_codigo_omie = gl.gl_codigo::text
      LEFT JOIN public.sku_parametros pq ON pq.empresa = p_empresa AND pq.sku_codigo_omie = wp.qt_codigo
      LEFT JOIN public.sku_parametros pg ON pg.empresa = p_empresa AND pg.sku_codigo_omie = gl.gl_codigo
      LEFT JOIN public.inventory_position ip ON ip.account = (SELECT d.account FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa) AND ip.omie_codigo_produto = wp.qt_codigo
  ),
  base AS (
    SELECT wp.*, c.dias, c.d, c.d60, m.m AS maior, lt.ltc, lt.fonte AS lt_fonte, p90.v AS p90,
           least(k.lata_ml, wp.capacidade_canister_ml) AS u,
           greatest(c.d * lt.ltc, p90.v, m.m) AS s,
           cob.coberto_ate AS coberto_ate,
           (cob.coberto_ate > p_agora - make_interval(days => k.frescor_dias)) AS fresco,
           e.fechado_l, e.demanda_l_dia, e.cmc, k.*, a.frac_sem_ponte, a.frac_rejeitadas
      FROM wp CROSS JOIN k CROSS JOIN ausencia a
      LEFT JOIN consumo c ON c.id = wp.id
      LEFT JOIN maior m ON m.id = wp.id
      LEFT JOIN lt ON lt.id = wp.id
      LEFT JOIN p90 ON p90.id = wp.id
      LEFT JOIN estoque e ON e.id = wp.id
      LEFT JOIN cob ON true
  ),
  faixas AS (
    SELECT b.*,
           -- motivo da faixa 1, na ordem do plano; o 2º ignora só o "desatualizado" (último cálculo)
           CASE WHEN b.coberto_ate IS NULL OR COALESCE(b.dias, 0) = 0 THEN 'sem_cobertura'
                WHEN NOT b.fresco THEN 'dado_desatualizado'
                WHEN b.dias < b.cobertura_min_dias THEN 'cobertura_insuficiente'
                WHEN NOT b.capacidade_confirmada OR b.capacidade_canister_ml IS NULL THEN 'capacidade_nao_confirmada'
                WHEN b.ltc IS NULL THEN 'lt_sem_fonte'
                WHEN b.frac_sem_ponte > b.limite_ausencia THEN 'dosagens_sem_ponte'
                WHEN b.frac_rejeitadas > b.limite_ausencia THEN 'preparacoes_rejeitadas'
                WHEN b.d = 0 AND b.dias < b.cobertura_plena_dias THEN 'sem_consumo_cobertura_parcial'
           END AS motivo,
           CASE WHEN b.coberto_ate IS NULL OR COALESCE(b.dias, 0) = 0 THEN 'sem_cobertura'
                WHEN b.dias < b.cobertura_min_dias THEN 'cobertura_insuficiente'
                WHEN NOT b.capacidade_confirmada OR b.capacidade_canister_ml IS NULL THEN 'capacidade_nao_confirmada'
                WHEN b.ltc IS NULL THEN 'lt_sem_fonte'
                WHEN b.frac_sem_ponte > b.limite_ausencia THEN 'dosagens_sem_ponte'
                WHEN b.frac_rejeitadas > b.limite_ausencia THEN 'preparacoes_rejeitadas'
                WHEN b.d = 0 AND b.dias < b.cobertura_plena_dias THEN 'sem_consumo_cobertura_parcial'
           END AS motivo_calc,
           CASE WHEN (b.d = 0 AND b.dias >= b.cobertura_plena_dias) OR (b.d > 0 AND b.u / b.d > b.validade_dias)
                  THEN 'parado'
                WHEN b.d > 0 AND 2 * b.u / b.d - b.ltc > b.validade_dias THEN 'muito_pouco'
                WHEN b.s <= b.u THEN 'devagar'
                WHEN b.s > b.u THEN 'rapido'
           END AS banda
      FROM base b
  )
  SELECT f.id, f.wp_codigo, f.descricao,
         CASE WHEN f.motivo IS NOT NULL THEN 'sem_recomendacao' ELSE f.banda END,
         CASE WHEN f.motivo_calc IS NOT NULL THEN 'sem_recomendacao' ELSE f.banda END,
         f.motivo,
         f.d, f.d60,
         (f.d > 0 AND (f.d60 > f.regime_fator * f.d OR f.d60 < f.d / f.regime_fator)),
         f.s, f.maior, f.ltc, f.lt_fonte, f.u,
         CASE WHEN f.motivo IS NULL AND f.banda = 'rapido' THEN ceil((f.s - f.u) / f.u)::int END,
         t.teto,
         f.fechado_l,
         CASE WHEN f.fechado_l IS NULL OR t.teto IS NULL THEN NULL ELSE greatest(0, f.fechado_l - t.teto) END,
         f.cmc,
         CASE WHEN f.fechado_l IS NULL OR t.teto IS NULL THEN NULL
              ELSE greatest(0, f.fechado_l - t.teto) * f.cmc END,      -- correção 1: L × R$/L, sem ÷ 0,81
         f.demanda_l_dia,
         f.dias,
         CASE WHEN f.dias IS NULL THEN NULL WHEN f.dias < f.cobertura_plena_dias THEN 'baixa' ELSE 'alta' END,
         f.fresco, f.coberto_ate, f.capacidade_confirmada
    FROM faixas f
    CROSS JOIN staff
    CROSS JOIN LATERAL (
      SELECT CASE WHEN f.motivo IS NOT NULL THEN NULL
                  WHEN f.banda IN ('parado', 'muito_pouco') THEN 0::numeric
                  WHEN f.banda = 'devagar' THEN f.lata_l
                  WHEN f.banda = 'rapido' THEN (ceil((f.s - f.u) / f.u) + 1) * f.u / 1000 END AS teto
    ) t
   WHERE staff.ok   -- customer (e sessão sem usuário) recebe 0 linhas
$fn$;

-- As versões de 1 argumento (lidas pelas views v_corante_consumo_diario / v_corante_giro) delegam para a OBEN.
CREATE OR REPLACE FUNCTION public.tint_corante_consumo_diario_em(p_agora timestamptz)
RETURNS TABLE (tint_corante_id uuid, wp_codigo text, dia date, qtd_ml numeric)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $fn$
  SELECT * FROM public.tint_corante_consumo_diario_em('OBEN', p_agora)
$fn$;

CREATE OR REPLACE FUNCTION public.tint_corante_giro_em(p_agora timestamptz)
RETURNS TABLE (tint_corante_id uuid, wp_codigo text, descricao text, faixa text, faixa_ultimo_calculo text,
               motivo text, consumo_ml_dia numeric, consumo_ml_dia_60d numeric, giro_mudando boolean,
               ponto_pedido_ml numeric, maior_dosagem_ml numeric, lt_dias_corridos int, lt_fonte text,
               recarga_ml numeric, k_latas int, teto_l numeric, estoque_fechado_l numeric, excesso_l numeric,
               cmc_l numeric, capital_parado numeric, demanda_motor_l_dia numeric, dias_cobertos int,
               confianca text, fresco boolean, coberto_ate timestamptz, capacidade_confirmada boolean)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $fn$
  SELECT * FROM public.tint_corante_giro_em('OBEN', p_agora)
$fn$;

-- ── 7. Estimador (§10): destino do canister na desativação formal; taxa emprestada marca 'projetada' ────────
CREATE OR REPLACE FUNCTION public.tint_estoque_wp_estimado_em_interno(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  tint_corante_id uuid, wp_codigo text, estado text, motivos text[],
  contagem_id uuid, contado_em timestamptz,
  contado_ml numeric, entradas_ml numeric, dosado_ml numeric, projetado_ml numeric,
  total_ml numeric, lacrado_ml numeric, sobra_ml numeric, canister_ml numeric,
  indisponivel_ml numeric, total_util_ml numeric, tolerancia_ml numeric,
  a_caminho_ml numeric, vencido_ml numeric, canisters jsonb
)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_dep public.tint_estoque_deposito%ROWTYPE;
  v_liv record;
  v_item public.tint_contagem_item%ROWTYPE;
  v_or record;
  v_cob tstzmultirange;
  v_jan tstzrange;
  v_lo timestamptz;
  v_hi timestamptz;
  v_desc tstzmultirange;
  v_dur numeric;
  v_maior numeric;
  v_dos numeric;
  v_d numeric;
  v_can0 numeric;
  v_rec numeric;
  v_morto numeric;
  v_res numeric;
  v_can numeric;
  v_resol numeric;
  v_rec_lata numeric;
  v_rec_sobra_entra numeric;
  v_rec_sobra_sai numeric;
  v_desconhecido boolean;
  v_projetada boolean;
  v_taxas jsonb;
  v_proprias jsonb;
  v_fim numeric;
  v_descartado numeric;
  v_transferido numeric;
  v_desc_total numeric;
  v_transf_total numeric;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  SELECT * INTO v_dep FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa;
  IF NOT FOUND THEN
    RETURN;
  END IF;

  -- Taxa diária por origem e WP (d_origem): média nos trechos cobertos dos últimos 90 dias. Com menos de 30 dias
  -- cobertos a origem não tem taxa própria e usa a média das outras origens para o WP (§10); sem nenhuma, NULL.
  -- A visibilidade histórica é só pela completa_em da extração: a repromoção da preparação reescreve o
  -- run_criado_em e não pode apagar a dose do passado (P1 do Codex). (Chave do jsonb: account|store_code|wp.)
  WITH taxa AS (
    SELECT o.account, o.store_code, cat.tint_corante_id,
           CASE WHEN cj.dias >= k.taxa_min_dias THEN
             COALESCE((SELECT sum(c.qtd_ml)
                         FROM public.tint_consumo_corante c
                         JOIN public.tint_consumo_preparacao p
                           ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
                        WHERE c.account = o.account AND c.store_code = o.store_code
                          AND c.tint_corante_id = cat.tint_corante_id AND p.situacao = 'valida'
                          AND cj.cob @> c.data_dosagem), 0) / cj.dias
           END AS ml_dia
      FROM public.tint_estoque_origem o
      CROSS JOIN LATERAL (
        SELECT x.cob, COALESCE((SELECT sum(extract(epoch FROM upper(r) - lower(r))) FROM unnest(x.cob) r), 0) / 86400 AS dias
          FROM (SELECT COALESCE(range_agg(tstzrange(e.janela_desde, e.janela_ate, '[)')), '{}'::tstzmultirange)
                       * tstzmultirange(tstzrange(p_agora - make_interval(days => k.taxa_janela_dias), p_agora, '[)')) AS cob
                  FROM public.tint_consumo_extracoes e
                 WHERE e.account = o.account AND e.store_code = o.store_code
                   AND e.completa_em IS NOT NULL AND e.completa_em <= p_agora) x
      ) cj
      CROSS JOIN (SELECT DISTINCT c.tint_corante_id FROM public.tint_estoque_wp_catalogo(p_empresa) c) cat
     WHERE o.empresa = p_empresa
  )
  SELECT COALESCE(jsonb_object_agg(t.account || '|' || t.store_code || '|' || t.tint_corante_id::text,
                                   COALESCE(t.ml_dia,
                                            (SELECT avg(t2.ml_dia) FROM taxa t2
                                              WHERE t2.tint_corante_id = t.tint_corante_id AND t2.ml_dia IS NOT NULL
                                                AND (t2.account, t2.store_code) <> (t.account, t.store_code)))),
                  '{}'::jsonb),
         -- origens com taxa PRÓPRIA (≥ 30 d cobertos): a emprestada projeta e marca 'projetada' (§10).
         COALESCE(jsonb_object_agg(t.account || '|' || t.store_code || '|' || t.tint_corante_id::text, true)
                    FILTER (WHERE t.ml_dia IS NOT NULL), '{}'::jsonb)
    INTO v_taxas, v_proprias
    FROM taxa t;

  FOR v_liv IN SELECT * FROM public.tint_entrada_wp_em_interno(p_empresa, p_agora) ORDER BY 2
  LOOP
    tint_corante_id := v_liv.tint_corante_id;
    wp_codigo := v_liv.wp_codigo;
    a_caminho_ml := v_liv.a_caminho_ml;
    vencido_ml := v_liv.vencido_ml;
    motivos := ARRAY[]::text[];
    contagem_id := v_liv.ultima_contagem_id;
    contado_em := v_liv.ultima_contagem_em;
    contado_ml := NULL; entradas_ml := NULL; dosado_ml := NULL; projetado_ml := NULL; total_ml := NULL;
    lacrado_ml := NULL; sobra_ml := NULL; canister_ml := NULL; indisponivel_ml := NULL; total_util_ml := NULL;
    tolerancia_ml := NULL; canisters := NULL;
    v_desconhecido := false;
    v_projetada := false;

    IF v_liv.nf_sem_litros > 0 THEN
      motivos := array_append(motivos, 'nf_unidade_desconhecida'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.nf_divergente > 0 THEN
      motivos := array_append(motivos, 'nf_recebida_diverge'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.inconsistente THEN
      motivos := array_append(motivos, 'livro_inconsistente'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.vencido_ml > 0 THEN
      motivos := array_append(motivos, 'pedido_sem_nf'::text);
    END IF;
    IF v_liv.ambiguo_ml > 0 THEN
      motivos := array_append(motivos, 'nf_absorvida_pela_contagem'::text);
    END IF;

    IF contagem_id IS NULL THEN
      estado := 'sem_contagem';
      motivos := array_append(motivos, 'sem_contagem'::text);
      RETURN NEXT;
      CONTINUE;
    END IF;

    SELECT * INTO v_item FROM public.tint_contagem_item ti
     WHERE ti.contagem_id = v_liv.ultima_contagem_id AND ti.tint_corante_id = v_liv.tint_corante_id;

    entradas_ml := v_liv.incorporado_ml - v_liv.incorporado_na_contagem_ml;

    -- Recargas depois da contagem (§4.2): lata aberta sai do lacrado inteira; o que não coube vai para a sobra.
    SELECT COALESCE(sum(r.latas * CASE r.origem WHEN 'lata_qt' THEN k.lata_qt_ml WHEN 'lata_gl' THEN k.lata_gl_ml ELSE 0 END), 0),
           COALESCE(sum(CASE WHEN r.origem <> 'sobra'
                             THEN r.latas * CASE r.origem WHEN 'lata_qt' THEN k.lata_qt_ml ELSE k.lata_gl_ml END - r.ml_despejado
                             ELSE 0 END), 0),
           COALESCE(sum(r.ml_despejado) FILTER (WHERE r.origem = 'sobra'), 0)
      INTO v_rec_lata, v_rec_sobra_entra, v_rec_sobra_sai
      FROM public.tint_recarga r
     WHERE r.empresa = p_empresa AND r.tint_corante_id = v_liv.tint_corante_id
       AND r.registrada_em > v_liv.ultima_contagem_em AND r.registrada_em <= p_agora;

    -- Canister por origem: contado + despejado − dosado (só nos trechos cobertos) − projetado (o complemento).
    dosado_ml := 0; projetado_ml := 0; canister_ml := 0; indisponivel_ml := 0; v_resol := 0; canisters := '[]'::jsonb;
    v_desc_total := 0; v_transf_total := 0;
    FOR v_or IN
      SELECT o.account, o.store_code, o.ativa_desde, o.desativada_em, o.destino_canister
        FROM public.tint_estoque_origem o
       WHERE o.empresa = p_empresa
       ORDER BY o.account, o.store_code
    LOOP
      SELECT cc.ml, cv.volume_morto_ml, cv.resolucao_ml INTO v_can0, v_morto, v_res
        FROM public.tint_contagem_canister cc
        JOIN public.tint_canister_conversao cv ON cv.id = cc.conversao_id
       WHERE cc.contagem_id = v_liv.ultima_contagem_id AND cc.tint_corante_id = v_liv.tint_corante_id
         AND cc.account = v_or.account AND cc.store_code = v_or.store_code;
      IF NOT FOUND THEN
        v_can0 := NULL; v_morto := NULL; v_res := 0;
      END IF;

      -- Janela da origem dentro de (c, agora]: a origem vale em [ativa_desde, desativada_em). Origem futura ou já
      -- encerrada dá janela VAZIA, nunca um tstzrange invertido (que lançaria exceção e derrubaria o depósito).
      v_lo := greatest(v_liv.ultima_contagem_em, v_or.ativa_desde);
      v_hi := least(p_agora, COALESCE(v_or.desativada_em, p_agora));
      IF v_hi < v_lo THEN
        v_jan := 'empty'::tstzrange;
      ELSE
        v_jan := tstzrange(v_lo, v_hi,
                           CASE WHEN v_or.ativa_desde > v_liv.ultima_contagem_em THEN '[' ELSE '(' END
                           || CASE WHEN v_or.desativada_em IS NOT NULL AND v_or.desativada_em <= p_agora THEN ')' ELSE ']' END);
      END IF;
      IF v_can0 IS NULL AND (isempty(v_jan) OR v_or.ativa_desde > p_agora) THEN
        CONTINUE;   -- origem que não existia na contagem nem depois dela
      END IF;
      IF v_can0 IS NULL AND v_or.ativa_desde <= v_liv.ultima_contagem_em
         AND (v_or.desativada_em IS NULL OR v_or.desativada_em > v_liv.ultima_contagem_em) THEN
        -- Ativa na hora da contagem e sem leitura: a RPC recusa isto; se aparecer, não se supõe canister vazio.
        motivos := array_append(motivos, 'canister_sem_leitura'::text);
        v_desconhecido := true;
      END IF;

      SELECT COALESCE(range_agg(tstzrange(e.janela_desde, e.janela_ate, '[)')), '{}'::tstzmultirange) INTO v_cob
        FROM public.tint_consumo_extracoes e
       WHERE e.account = v_or.account AND e.store_code = v_or.store_code
         AND e.completa_em IS NOT NULL AND e.completa_em <= p_agora;

      IF isempty(v_jan) THEN
        v_dos := 0; v_dur := 0; v_maior := 0;
      ELSE
        SELECT COALESCE(sum(c.qtd_ml), 0) INTO v_dos
          FROM public.tint_consumo_corante c
          JOIN public.tint_consumo_preparacao p
            ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
         WHERE c.account = v_or.account AND c.store_code = v_or.store_code
           AND c.tint_corante_id = v_liv.tint_corante_id AND p.situacao = 'valida'
           AND v_jan @> c.data_dosagem AND v_cob @> c.data_dosagem;
        v_desc := tstzmultirange(v_jan) - v_cob;
        SELECT COALESCE(sum(extract(epoch FROM upper(r) - lower(r))), 0) / 86400,
               COALESCE(max(extract(epoch FROM upper(r) - lower(r))), 0) / 86400
          INTO v_dur, v_maior
          FROM unnest(v_desc) r;
      END IF;

      v_d := (v_taxas ->> (v_or.account || '|' || v_or.store_code || '|' || v_liv.tint_corante_id::text))::numeric;
      IF v_dur > 0 AND v_d IS NULL THEN
        motivos := array_append(motivos, 'sem_taxa_para_projetar'::text);
        v_desconhecido := true;
      END IF;
      IF v_maior >= k.lacuna_alerta_dias THEN
        v_projetada := true;
      END IF;
      -- Origem sem taxa própria (menos de 30 d cobertos) projeta com a média das outras: estimativa, não medida.
      IF v_dur > 0 AND v_d IS NOT NULL
         AND NOT (v_proprias ? (v_or.account || '|' || v_or.store_code || '|' || v_liv.tint_corante_id::text)) THEN
        v_projetada := true;
        motivos := array_append(motivos, 'taxa_de_outra_origem'::text);
      END IF;

      SELECT COALESCE(sum(r.ml_despejado), 0) INTO v_rec
        FROM public.tint_recarga r
       WHERE r.empresa = p_empresa AND r.tint_corante_id = v_liv.tint_corante_id
         AND r.account = v_or.account AND r.store_code = v_or.store_code
         AND r.registrada_em > v_liv.ultima_contagem_em AND r.registrada_em <= p_agora;

      v_can := COALESCE(v_can0, 0) + v_rec - v_dos - CASE WHEN v_dur > 0 THEN v_dur * v_d ELSE 0 END;
      -- Desativação formal DEPOIS da contagem (§10): o líquido que restava no canister sai da máquina. Descartado
      -- sai do total; transferido continua no depósito, fora de máquina (vai para a sobra e não tem volume morto).
      -- Canister negativo (recarga não registrada) não tem líquido a mover: fica como está, marcado pela divisão.
      v_descartado := 0; v_transferido := 0;
      IF v_or.desativada_em IS NOT NULL AND v_or.desativada_em > v_liv.ultima_contagem_em
         AND v_or.desativada_em <= p_agora THEN
        v_fim := greatest(v_can, 0);
        IF v_or.destino_canister = 'descartado' THEN
          v_descartado := v_fim;
        ELSE
          v_transferido := v_fim;
        END IF;
        v_can := v_can - v_fim;
        v_desc_total := v_desc_total + v_descartado;
        v_transf_total := v_transf_total + v_transferido;
      END IF;
      dosado_ml := dosado_ml + v_dos;
      projetado_ml := projetado_ml + CASE WHEN v_dur > 0 THEN v_dur * v_d ELSE 0 END;
      canister_ml := canister_ml + v_can;
      indisponivel_ml := indisponivel_ml + least(COALESCE(v_morto, 0), greatest(v_can, 0));
      v_resol := v_resol + COALESCE(v_res, 0);
      canisters := canisters || jsonb_build_object(
        'account', v_or.account, 'store_code', v_or.store_code,
        'contado_ml', v_can0, 'despejado_ml', v_rec, 'dosado_ml', v_dos,
        'dias_projetados', round(v_dur, 4), 'taxa_ml_dia', v_d, 'canister_ml', v_can,
        'volume_morto_ml', v_morto, 'destino', v_or.destino_canister,
        'descartado_ml', v_descartado, 'transferido_ml', v_transferido);
    END LOOP;

    contado_ml := v_item.ml_lacrado + v_item.ml_sobra
                  + COALESCE((SELECT sum(cc.ml) FROM public.tint_contagem_canister cc
                               WHERE cc.contagem_id = v_liv.ultima_contagem_id
                                 AND cc.tint_corante_id = v_liv.tint_corante_id), 0);
    lacrado_ml := v_item.ml_lacrado + entradas_ml - v_rec_lata;
    sobra_ml := v_item.ml_sobra + v_rec_sobra_entra - v_rec_sobra_sai + v_transf_total;
    total_ml := contado_ml + entradas_ml - dosado_ml - projetado_ml - v_desc_total;
    tolerancia_ml := greatest(k.tol_base_ml + CASE WHEN v_item.sobra_quartos > 0 THEN k.tol_sobra_ml ELSE 0 END + v_resol,
                              k.tol_frac * abs(entradas_ml - dosado_ml - projetado_ml));

    IF v_desconhecido THEN
      -- Sem taxa para projetar não há total honesto: NULL (ausente ≠ zero). O motor usa o provisório (§4.5).
      IF 'sem_taxa_para_projetar' = ANY (motivos) THEN
        total_ml := NULL; canister_ml := NULL; indisponivel_ml := NULL; projetado_ml := NULL;
      END IF;
    END IF;
    total_util_ml := total_ml - indisponivel_ml;

    IF total_util_ml < -tolerancia_ml THEN
      motivos := array_append(motivos, 'negativo'::text);
    END IF;
    IF v_liv.ultima_contagem_em < p_agora - make_interval(days => k.contagem_validade_dias) THEN
      motivos := array_append(motivos, 'vencida'::text);
    END IF;
    IF v_projetada THEN
      motivos := array_append(motivos, 'projetada'::text);
    END IF;

    estado := CASE
      WHEN v_desconhecido THEN 'desconhecido'
      WHEN 'negativo' = ANY (motivos) THEN 'negativo'
      WHEN 'vencida' = ANY (motivos) THEN 'vencida'
      WHEN v_projetada THEN 'projetada'
      ELSE 'ok' END;
    RETURN NEXT;
  END LOOP;
END
$$;

-- ── ACL das funções NOVAS (as recriadas preservam o delas; a PÓS confere) ─────────────────────────────────
REVOKE ALL ON FUNCTION public.tint_corante_origem_validar(text, text, jsonb) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.tint_corante_origem_validar(text, text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.tint_corante_cobertura_deposito_em(text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_corante_consumo_diario_em(text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_corante_giro_em(text, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tint_corante_cobertura_deposito_em(text, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_corante_consumo_diario_em(text, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_corante_giro_em(text, timestamptz) TO authenticated, service_role;

-- ── PÓS ─────────────────────────────────────────────────────────────────────────────────────────────────────
DO $pos$
DECLARE
  r record;
  v_t text;
  v_r text;
  v_p text;
BEGIN
  -- corpos vivos = ESTES (a régua da PRE), atributos preservados
  FOR r IN
    SELECT x.alvo, x.este, x.definer, x.vol, p.prosrc, p.prosecdef, p.provolatile, array_to_string(p.proconfig, ';') AS cfg
      FROM (VALUES
        ('tint_promote_preparacoes(uuid)', 'e2da27921f1a42b89dc405e87bcdaae7', true, 'v'),
        ('tint_corante_consumo_diario_em(timestamptz)', '34722614b96bf02c9c26171eda29ba2d', false, 's'),
        ('tint_corante_giro_em(timestamptz)', '5534354ada6e4528e18816ae01e7b34c', false, 's'),
        ('tint_estoque_wp_estimado_em_interno(text, timestamptz)', '2590b9f2db31238358d9d954a8b03aaa', false, 's')
      ) AS x(alvo, este, definer, vol)
      LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure('public.' || x.alvo)
  LOOP
    IF md5(r.prosrc) IS DISTINCT FROM r.este THEN
      RAISE EXCEPTION 'POS FALHOU: % não é o corpo desta migration (md5 %)', r.alvo, md5(r.prosrc);
    END IF;
    IF r.prosecdef IS DISTINCT FROM r.definer OR r.provolatile IS DISTINCT FROM r.vol
       OR r.cfg IS DISTINCT FROM 'search_path=public, pg_temp' THEN
      RAISE EXCEPTION 'POS FALHOU: atributos de % mudaram', r.alvo;
    END IF;
  END LOOP;

  -- ACL: internas seguem do dono; promoção só service_role; RPC de validação só authenticated (gate de master dentro)
  IF has_function_privilege('authenticated', 'public.tint_estoque_wp_estimado_em_interno(text, timestamptz)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_estoque_wp_estimado_em_interno(text, timestamptz)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.tint_promote_preparacoes(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.tint_promote_preparacoes(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.tint_promote_preparacoes(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: ACL do estimador interno ou da promoção mudou';
  END IF;
  IF has_function_privilege('anon', 'public.tint_corante_origem_validar(text, text, jsonb)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.tint_corante_origem_validar(text, text, jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.tint_corante_origem_validar(text, text, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: ACL de tint_corante_origem_validar';
  END IF;
  FOREACH v_p IN ARRAY ARRAY['tint_corante_cobertura_deposito_em(text, timestamptz)',
                             'tint_corante_consumo_diario_em(text, timestamptz)',
                             'tint_corante_giro_em(text, timestamptz)'] LOOP
    IF has_function_privilege('anon', 'public.' || v_p, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', 'public.' || v_p, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: ACL de %', v_p;
    END IF;
  END LOOP;

  -- tabelas novas: RLS, sem escrita para ninguém além do dono
  FOREACH v_t IN ARRAY ARRAY['tint_corante_origem', 'tint_corante_origem_recomposicao'] LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = to_regclass('public.' || v_t)) THEN
      RAISE EXCEPTION 'POS FALHOU: RLS desligada em %', v_t;
    END IF;
    FOREACH v_r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
      IF has_table_privilege(v_r, 'public.' || v_t, 'INSERT') OR has_table_privilege(v_r, 'public.' || v_t, 'UPDATE')
         OR has_table_privilege(v_r, 'public.' || v_t, 'DELETE') THEN
        RAISE EXCEPTION 'POS FALHOU: % escreve em %', v_r, v_t;
      END IF;
    END LOOP;
    IF has_table_privilege('anon', 'public.' || v_t, 'SELECT') THEN
      RAISE EXCEPTION 'POS FALHOU: anon lê %', v_t;
    END IF;
  END LOOP;

  -- enum, índice do token, views ainda com security_invoker
  IF NOT EXISTS (SELECT 1 FROM pg_enum WHERE enumtypid = 'public.tint_integration_mode'::regtype
                  AND enumlabel = 'preparations_only') THEN
    RAISE EXCEPTION 'POS FALHOU: modo preparations_only ausente';
  END IF;
  IF to_regclass('public.tint_integration_settings_sync_token_key') IS NULL THEN
    RAISE EXCEPTION 'POS FALHOU: índice único do sync_token ausente';
  END IF;
  FOREACH v_t IN ARRAY ARRAY['v_corante_consumo_diario', 'v_corante_giro'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = to_regclass('public.' || v_t)
                    AND c.reloptions @> ARRAY['security_invoker=on']) THEN
      RAISE EXCEPTION 'POS FALHOU: % sem security_invoker=on', v_t;
    END IF;
  END LOOP;

  -- o mapa da M01 cobre toda a ponte da conta (nenhum id da M01 deixa de resolver como antes)
  IF EXISTS (SELECT 1 FROM public.tint_estoque_origem o WHERE o.account = 'oben' AND o.store_code = 'M01')
     AND EXISTS (SELECT 1 FROM public.tint_corantes tc
                  WHERE tc.account = 'oben' AND tc.id_corante_sayersystem IS NOT NULL AND btrim(tc.id_corante_sayersystem) <> ''
                    AND NOT EXISTS (SELECT 1 FROM public.tint_corante_origem mo
                                     WHERE mo.account = 'oben' AND mo.store_code = 'M01'
                                       AND mo.id_corante_origem = tc.id_corante_sayersystem AND mo.tint_corante_id = tc.id)) THEN
    RAISE EXCEPTION 'POS FALHOU: mapa da M01 não cobre a ponte da conta';
  END IF;
END
$pos$;
