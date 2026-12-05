-- ============================================================================================================
-- Giro de corante, Fase 2, PR 2: estimador do estoque total de cada WP (contagem + entradas − dosado − projetado).
--
-- Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §4 (modelo), §4.3 (livro de entradas, com a
-- emenda do casamento FIFO por WP), §4.4 (chegada vista na contagem), §5 (contagem), §6 (recarga), §10 (origem).
-- Prova: db/test-tint-estoque-wp-estimador.sh (PG17, com falsificação).
--
-- Só ACRESCENTA objetos novos: nenhuma função ou view existente é recriada, e o motor de compra não lê nada daqui
-- ainda (a política e o motor entram no PR 5). Aplicação: `bun run db:aplicar` (sem BEGIN/COMMIT aqui: a transação
-- é do executor).
--
-- Unidades: tudo em ml (numeric). A NF de WP traz litros (unidade_nfe = 'L'); o pedido traz embalagens
-- (qtde_final), convertidas pela sku_embalagem_equivalencia (QT 0,81 L · GL 3,24 L).
-- ============================================================================================================

-- ── Constantes ──────────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_estoque_wp_constantes()
RETURNS TABLE (
  lata_qt_ml numeric, lata_gl_ml numeric, quarto_ml numeric,
  contagem_validade_dias integer, lacuna_alerta_dias integer,
  taxa_janela_dias integer, taxa_min_dias integer,
  pedido_validade_dias integer, livro_inicio timestamptz,
  tol_base_ml numeric, tol_sobra_ml numeric, tol_frac numeric
)
LANGUAGE sql IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT 810::numeric, 3240::numeric, 810::numeric,   -- ¼ de GL = 810 ml (§5.1)
         35, 4,                                       -- contagem vencida > 35 d; lacuna projetada ≥ 4 d vira alerta (§4.5)
         90, 30,                                      -- d_origem: média dos últimos 90 d cobertos; < 30 d cobertos = sem taxa própria (§10)
         30, timestamptz '2026-10-01 00:00:00-03',    -- pedido sem NF sai do a caminho em 30 d; NF de WP passa pelo app desde 01/10 (§4.3)
         50::numeric, 405::numeric, 0.10::numeric     -- tolerância do §9: 50 ml + 405 ml por sobra não vazia + resolução dos canisters; ou 10 %
$$;

-- ── Depósito e origens (§10) ────────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.tint_estoque_deposito (
  empresa        text PRIMARY KEY,
  account        text NOT NULL,          -- tint_corantes.account / omie_products.account / sku_embalagem_equivalencia.empresa
  warehouse_code text NOT NULL,          -- warehouses.code das NFs recebidas (OBEN = 'OB')
  criado_em      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.tint_estoque_origem (
  empresa          text NOT NULL REFERENCES public.tint_estoque_deposito(empresa),
  account          text NOT NULL,
  store_code       text NOT NULL,
  ativa_desde      timestamptz NOT NULL,
  desativada_em    timestamptz,
  destino_canister text,
  criado_em        timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (empresa, account, store_code),
  CONSTRAINT tint_estoque_origem_janela CHECK (desativada_em IS NULL OR desativada_em > ativa_desde),
  CONSTRAINT tint_estoque_origem_destino CHECK (
    (desativada_em IS NULL AND destino_canister IS NULL)
    OR (desativada_em IS NOT NULL AND destino_canister IN ('transferido', 'descartado')))
);

-- ── Tabela altura → ml do canister (§5.2): o founder mede; nenhuma linha nasce aqui ─────────────────────────
CREATE TABLE IF NOT EXISTS public.tint_canister_conversao (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  account         text NOT NULL,
  store_code      text NOT NULL,
  tint_corante_id uuid REFERENCES public.tint_corantes(id),   -- NULL = vale para todo canister da máquina (mesmo modelo)
  versao          integer NOT NULL CHECK (versao >= 1),
  vigente_desde   timestamptz NOT NULL,
  volume_morto_ml numeric NOT NULL CHECK (volume_morto_ml >= 0),
  resolucao_ml    numeric NOT NULL CHECK (resolucao_ml > 0),  -- incerteza de uma leitura (entra na tolerância do §9)
  criado_em       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT tint_canister_conversao_versao_uq UNIQUE NULLS NOT DISTINCT (account, store_code, tint_corante_id, versao)
);

CREATE TABLE IF NOT EXISTS public.tint_canister_conversao_ponto (
  conversao_id bigint NOT NULL REFERENCES public.tint_canister_conversao(id),
  altura_mm    numeric NOT NULL CHECK (altura_mm >= 0),
  ml           numeric NOT NULL CHECK (ml >= 0),
  PRIMARY KEY (conversao_id, altura_mm)
);

-- ── Contagem (§5) ───────────────────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.tint_contagem (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_uuid uuid NOT NULL UNIQUE,
  empresa     text NOT NULL REFERENCES public.tint_estoque_deposito(empresa),
  contado_em  timestamptz NOT NULL,       -- relógio do aparelho (contagem offline vale pelo instante físico)
  contado_por uuid NOT NULL,
  payload_md5 text NOT NULL,
  resultado   jsonb NOT NULL,
  criado_em   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_tint_contagem_empresa_em ON public.tint_contagem (empresa, contado_em);

CREATE TABLE IF NOT EXISTS public.tint_contagem_item (
  contagem_id     uuid NOT NULL REFERENCES public.tint_contagem(id),
  tint_corante_id uuid NOT NULL REFERENCES public.tint_corantes(id),
  latas_qt        integer NOT NULL CHECK (latas_qt >= 0),
  latas_gl        integer NOT NULL CHECK (latas_gl >= 0),
  sobra_quartos   integer NOT NULL CHECK (sobra_quartos >= 0),
  chegou_qt       integer NOT NULL CHECK (chegou_qt >= 0),   -- latas do a caminho que já estavam na loja (§4.4)
  chegou_gl       integer NOT NULL CHECK (chegou_gl >= 0),
  ml_lacrado      numeric NOT NULL CHECK (ml_lacrado >= 0),
  ml_sobra        numeric NOT NULL CHECK (ml_sobra >= 0),
  chegou_ml       numeric NOT NULL CHECK (chegou_ml >= 0),
  chegou_pedido_ml numeric NOT NULL CHECK (chegou_pedido_ml >= 0), -- a parte do "chegou" que não coube em NF pendente
  a_caminho_ml    numeric NOT NULL CHECK (a_caminho_ml >= 0), -- o a caminho no instante (auditoria da resposta)
  PRIMARY KEY (contagem_id, tint_corante_id),
  CONSTRAINT tint_contagem_item_chegou CHECK (chegou_pedido_ml <= chegou_ml)
);

-- A resposta "chegou" alocada às NFs pendentes do WP, em ordem (§4.4): litros daquela NF vistos na contagem.
CREATE TABLE IF NOT EXISTS public.tint_contagem_entrada_vista (
  contagem_id     uuid NOT NULL,
  tint_corante_id uuid NOT NULL,
  nfe_item_id     uuid NOT NULL REFERENCES public.nfe_recebimento_itens(id),
  ml              numeric NOT NULL CHECK (ml > 0),
  PRIMARY KEY (contagem_id, nfe_item_id),
  FOREIGN KEY (contagem_id, tint_corante_id) REFERENCES public.tint_contagem_item(contagem_id, tint_corante_id)
);
CREATE INDEX IF NOT EXISTS idx_tint_contagem_entrada_vista_nf ON public.tint_contagem_entrada_vista (nfe_item_id);
CREATE INDEX IF NOT EXISTS idx_tint_contagem_item_wp ON public.tint_contagem_item (tint_corante_id);

CREATE TABLE IF NOT EXISTS public.tint_contagem_canister (
  contagem_id     uuid NOT NULL,
  tint_corante_id uuid NOT NULL,
  account         text NOT NULL,
  store_code      text NOT NULL,
  altura_mm       numeric NOT NULL CHECK (altura_mm >= 0),
  conversao_id    bigint NOT NULL REFERENCES public.tint_canister_conversao(id),
  ml              numeric NOT NULL CHECK (ml >= 0),          -- líquido BRUTO (o volume morto sai uma vez, no estimador)
  PRIMARY KEY (contagem_id, tint_corante_id, account, store_code),
  FOREIGN KEY (contagem_id, tint_corante_id) REFERENCES public.tint_contagem_item(contagem_id, tint_corante_id)
);

-- ── Recarga (§6): transferência interna, não muda o total ───────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.tint_recarga (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  client_uuid     uuid NOT NULL UNIQUE,
  empresa         text NOT NULL REFERENCES public.tint_estoque_deposito(empresa),
  tint_corante_id uuid NOT NULL REFERENCES public.tint_corantes(id),
  account         text NOT NULL,
  store_code      text NOT NULL,
  origem          text NOT NULL CHECK (origem IN ('lata_qt', 'lata_gl', 'sobra')),
  latas           integer NOT NULL CHECK (latas >= 0),
  ml_despejado    numeric NOT NULL CHECK (ml_despejado > 0),
  registrada_em   timestamptz NOT NULL,
  registrada_por  uuid NOT NULL,
  payload_md5     text NOT NULL,
  resultado       jsonb NOT NULL,
  criado_em       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT tint_recarga_latas CHECK (
    (origem = 'sobra' AND latas = 0)
    OR (origem = 'lata_qt' AND latas >= 1 AND ml_despejado <= latas * 810)
    OR (origem = 'lata_gl' AND latas >= 1 AND ml_despejado <= latas * 3240))
);
CREATE INDEX IF NOT EXISTS idx_tint_recarga_wp_em ON public.tint_recarga (empresa, tint_corante_id, registrada_em);

-- ── RLS: staff lê; ninguém escreve direto (só as RPCs SECURITY DEFINER e o seed desta migration) ────────────
ALTER TABLE public.tint_estoque_deposito         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_estoque_origem           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_canister_conversao       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_canister_conversao_ponto ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_contagem                 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_contagem_item            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_contagem_canister        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_contagem_entrada_vista   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tint_recarga                  ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS tint_estoque_deposito_staff_le ON public.tint_estoque_deposito;
CREATE POLICY tint_estoque_deposito_staff_le ON public.tint_estoque_deposito FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_estoque_origem_staff_le ON public.tint_estoque_origem;
CREATE POLICY tint_estoque_origem_staff_le ON public.tint_estoque_origem FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_canister_conversao_staff_le ON public.tint_canister_conversao;
CREATE POLICY tint_canister_conversao_staff_le ON public.tint_canister_conversao FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_canister_conversao_ponto_staff_le ON public.tint_canister_conversao_ponto;
CREATE POLICY tint_canister_conversao_ponto_staff_le ON public.tint_canister_conversao_ponto FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_contagem_staff_le ON public.tint_contagem;
CREATE POLICY tint_contagem_staff_le ON public.tint_contagem FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_contagem_item_staff_le ON public.tint_contagem_item;
CREATE POLICY tint_contagem_item_staff_le ON public.tint_contagem_item FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_contagem_canister_staff_le ON public.tint_contagem_canister;
CREATE POLICY tint_contagem_canister_staff_le ON public.tint_contagem_canister FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_contagem_entrada_vista_staff_le ON public.tint_contagem_entrada_vista;
CREATE POLICY tint_contagem_entrada_vista_staff_le ON public.tint_contagem_entrada_vista FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));
DROP POLICY IF EXISTS tint_recarga_staff_le ON public.tint_recarga;
CREATE POLICY tint_recarga_staff_le ON public.tint_recarga FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role)
         OR public.has_role(auth.uid(), 'employee'::public.app_role));

REVOKE ALL ON public.tint_estoque_deposito, public.tint_estoque_origem, public.tint_canister_conversao,
              public.tint_canister_conversao_ponto, public.tint_contagem, public.tint_contagem_item,
              public.tint_contagem_canister, public.tint_contagem_entrada_vista, public.tint_recarga
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.tint_estoque_deposito, public.tint_estoque_origem, public.tint_canister_conversao,
                public.tint_canister_conversao_ponto, public.tint_contagem, public.tint_contagem_item,
                public.tint_contagem_canister, public.tint_contagem_entrada_vista, public.tint_recarga
  TO authenticated, service_role;

-- ── Seed: o depósito da Oben e a M01 (cobertura contínua desde o backfill de 26/01/2026) ────────────────────
INSERT INTO public.tint_estoque_deposito (empresa, account, warehouse_code)
VALUES ('OBEN', 'oben', 'OB')
ON CONFLICT (empresa) DO NOTHING;
INSERT INTO public.tint_estoque_origem (empresa, account, store_code, ativa_desde)
VALUES ('OBEN', 'oben', 'M01', timestamptz '2026-01-26 00:00:00-03')
ON CONFLICT (empresa, account, store_code) DO NOTHING;

-- ── Catálogo: os WP do depósito e as embalagens de cada um (QT âncora + GL pelo grupo de equivalência) ──────
CREATE OR REPLACE FUNCTION public.tint_estoque_wp_catalogo(p_empresa text)
RETURNS TABLE (tint_corante_id uuid, wp_codigo text, sku_codigo_omie text, ml_por_embalagem numeric)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  WITH dep AS (
    SELECT d.account FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa
  ), qt AS (
    SELECT tc.id AS tint_corante_id,
           substring(op.descricao FROM '^(WP[0-9]{2})\.3900QT') AS wp_codigo,
           op.omie_codigo_produto::text AS sku_qt
      FROM public.tint_corantes tc
      JOIN dep ON dep.account = tc.account
      JOIN public.omie_products op ON op.id = tc.omie_product_id
     WHERE op.descricao ~ '^WP[0-9]{2}\.3900QT'
  ), grupo AS (
    SELECT qt.tint_corante_id, e.grupo_id
      FROM qt
      JOIN dep ON true
      JOIN public.sku_embalagem_equivalencia e
        ON e.empresa = dep.account AND e.sku_codigo_omie = qt.sku_qt AND e.ativo
  )
  -- Âncora QT: o litro da embalagem vem da equivalência; sem ela, da própria definição do produto (3900QT = 810 ml).
  SELECT qt.tint_corante_id, qt.wp_codigo, qt.sku_qt,
         COALESCE((SELECT e.unidades_omie_por_embalagem * 1000
                     FROM public.sku_embalagem_equivalencia e, dep
                    WHERE e.empresa = dep.account AND e.sku_codigo_omie = qt.sku_qt AND e.ativo
                    LIMIT 1),
                  (SELECT k.lata_qt_ml FROM public.tint_estoque_wp_constantes() k))
    FROM qt
  UNION ALL
  -- Demais membros do grupo (o GL). O produto GL pode estar inativo no Omie: não se filtra por op.ativo.
  SELECT g.tint_corante_id, qt.wp_codigo, e.sku_codigo_omie, e.unidades_omie_por_embalagem * 1000
    FROM grupo g
    JOIN qt ON qt.tint_corante_id = g.tint_corante_id
    JOIN dep ON true
    JOIN public.sku_embalagem_equivalencia e
      ON e.empresa = dep.account AND e.grupo_id = g.grupo_id AND e.ativo AND e.sku_codigo_omie <> qt.sku_qt
$$;

-- ── Leitura do canister: altura → ml por interpolação linear; fora da faixa medida é RECUSADA (§5.2) ───────
CREATE OR REPLACE FUNCTION public.tint_canister_ml(
  p_account text, p_store_code text, p_tint_corante_id uuid, p_altura_mm numeric, p_em timestamptz)
RETURNS TABLE (conversao_id bigint, ml numeric, volume_morto_ml numeric, resolucao_ml numeric)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conv public.tint_canister_conversao%ROWTYPE;
  v_lo record;
  v_hi record;
  v_n integer;
  v_desordem integer;
BEGIN
  -- A tabela da máquina para ESTE WP vence a do modelo (tint_corante_id NULL); depois a vigência mais recente.
  SELECT c.* INTO v_conv
    FROM public.tint_canister_conversao c
   WHERE c.account = p_account AND c.store_code = p_store_code
     AND (c.tint_corante_id = p_tint_corante_id OR c.tint_corante_id IS NULL)
     AND c.vigente_desde <= p_em
   ORDER BY (c.tint_corante_id IS NULL), c.vigente_desde DESC, c.versao DESC
   LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'tabela de conversão do canister não cadastrada (%/%, corante %)', p_account, p_store_code, p_tint_corante_id
      USING ERRCODE = 'TC002';
  END IF;

  SELECT count(*), count(*) FILTER (WHERE x.ml < x.ml_ant)
    INTO v_n, v_desordem
    FROM (SELECT p.ml, lag(p.ml) OVER (ORDER BY p.altura_mm) AS ml_ant
            FROM public.tint_canister_conversao_ponto p WHERE p.conversao_id = v_conv.id) x;
  IF v_n < 2 OR v_desordem > 0 THEN
    RAISE EXCEPTION 'tabela de conversão % inválida: % pontos, % fora de ordem', v_conv.id, v_n, v_desordem
      USING ERRCODE = 'TC002';
  END IF;

  SELECT p.altura_mm, p.ml INTO v_lo
    FROM public.tint_canister_conversao_ponto p
   WHERE p.conversao_id = v_conv.id AND p.altura_mm <= p_altura_mm
   ORDER BY p.altura_mm DESC LIMIT 1;
  SELECT p.altura_mm, p.ml INTO v_hi
    FROM public.tint_canister_conversao_ponto p
   WHERE p.conversao_id = v_conv.id AND p.altura_mm >= p_altura_mm
   ORDER BY p.altura_mm ASC LIMIT 1;
  IF p_altura_mm IS NULL OR v_lo.altura_mm IS NULL OR v_hi.altura_mm IS NULL THEN
    RAISE EXCEPTION 'leitura de % mm fora da faixa medida da tabela %', p_altura_mm, v_conv.id
      USING ERRCODE = 'TC001';
  END IF;

  conversao_id := v_conv.id;
  volume_morto_ml := v_conv.volume_morto_ml;
  resolucao_ml := v_conv.resolucao_ml;
  IF v_hi.altura_mm = v_lo.altura_mm THEN
    ml := v_lo.ml;
  ELSE
    ml := v_lo.ml + (v_hi.ml - v_lo.ml) * (p_altura_mm - v_lo.altura_mm) / (v_hi.altura_mm - v_lo.altura_mm);
  END IF;
  RETURN NEXT;
END
$$;

-- ── Linhas do livro, por WP (auxiliares do tint_entrada_wp_em) ─────────────────────────────────────────────
-- Linhas de pedido (ml), com o instante de envio, no horizonte [p_desde, p_agora].
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_pedidos(p_empresa text, p_tint_corante_id uuid,
                                                          p_desde timestamptz, p_agora timestamptz)
RETURNS TABLE (chave text, enviado_em timestamptz, ml numeric)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  SELECT x.chave, x.enviado_em, x.ml FROM (
    -- Pedidos do app: os mesmos status do em_transito do motor (20261118120000), sem o corte de 7 dias.
    SELECT 'a' || pci.id::text AS chave,
           COALESCE(pcs.horario_disparo_real, pcs.enviado_portal_em, pcs.aprovado_em, pcs.horario_geracao, pcs.criado_em)
             AS enviado_em,
           pci.qtde_final * cat.ml_por_embalagem AS ml
      FROM public.pedido_compra_item pci
      JOIN public.pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
      JOIN public.tint_estoque_wp_catalogo(p_empresa) cat
        ON cat.sku_codigo_omie = pci.sku_codigo_omie::text AND cat.tint_corante_id = p_tint_corante_id
     WHERE pcs.empresa = p_empresa
       AND pci.qtde_final > 0
       AND (
         (pcs.status IN ('aprovado_aguardando_disparo', 'disparado', 'disparado_simulado', 'concluido_recebido')
          AND NOT (pcs.status = 'aprovado_aguardando_disparo'
                   AND pcs.status_envio_portal IS NOT DISTINCT FROM 'erro_nao_retentavel'
                   AND pcs.portal_protocolo IS NULL
                   AND pcs.omie_pedido_compra_numero IS NULL))
         OR (pcs.status_envio_portal IN ('sucesso_portal', 'enviado_portal') AND pcs.portal_protocolo IS NOT NULL
             AND pcs.omie_pedido_compra_numero IS NULL AND pcs.status NOT IN ('cancelado', 'expirado_sem_aprovacao')))
    UNION ALL
    -- PO do Omie FORA do app, ainda aberto no último retrato completo até p_agora (fechado: a NF dele, se houver,
    -- vira NF avulsa, mesma conta). Nunca o PO de um pedido do app (esse já está acima).
    SELECT 'o' || po.omie_codigo_pedido::text || ':' || po.id_item::text, po.enviado_em, po.ml
      FROM (
        SELECT i.omie_codigo_pedido, i.id_item,
               min(r.concluido_em) AS enviado_em,
               max(i.quantidade) * max(cat.ml_por_embalagem) AS ml
          FROM public.reposicao_po_observado_item i
          JOIN public.reposicao_po_observado_run r ON r.run_id = i.run_id
          JOIN public.tint_estoque_wp_catalogo(p_empresa) cat
            ON cat.sku_codigo_omie = i.sku_codigo_omie::text AND cat.tint_corante_id = p_tint_corante_id
         WHERE r.empresa = p_empresa AND r.concluido_em <= p_agora AND i.exclusao IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.pedido_compra_sugerido a
                            WHERE a.empresa = p_empresa AND a.omie_pedido_compra_id = i.omie_codigo_pedido::text)
         GROUP BY i.omie_codigo_pedido, i.id_item
      ) po
     WHERE EXISTS (
       SELECT 1
         FROM public.reposicao_po_observado_item i2
        WHERE i2.omie_codigo_pedido = po.omie_codigo_pedido AND i2.id_item = po.id_item AND i2.exclusao IS NULL
          AND i2.run_id = (SELECT r2.run_id FROM public.reposicao_po_observado_run r2
                            WHERE r2.empresa = p_empresa AND r2.varredura_completa AND r2.concluido_em <= p_agora
                            ORDER BY r2.concluido_em DESC LIMIT 1))
  ) x
  WHERE x.enviado_em >= p_desde AND x.enviado_em <= p_agora
$$;

-- Linhas de NF de WP no depósito (ml), conhecidas até p_agora e emitidas desde p_desde. Unidade ≠ L = ml NULL.
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_nfs(p_empresa text, p_tint_corante_id uuid,
                                                      p_desde timestamptz, p_agora timestamptz)
RETURNS TABLE (nfe_item_id uuid, ml numeric, conhecida_em timestamptz, efetivado_em timestamptz)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  SELECT i.id,
         CASE WHEN upper(btrim(i.unidade_nfe)) = 'L' THEN i.quantidade_nfe * 1000 END,
         nr.created_at,
         CASE WHEN nr.status = 'efetivado' THEN nr.efetivado_at END
    FROM public.nfe_recebimento_itens i
    JOIN public.nfe_recebimentos nr ON nr.id = i.nfe_recebimento_id
    JOIN public.tint_estoque_deposito d ON d.empresa = p_empresa
    JOIN public.warehouses w ON w.id = nr.warehouse_id AND w.code = d.warehouse_code
    JOIN public.tint_estoque_wp_catalogo(p_empresa) cat
      ON cat.sku_codigo_omie = i.produto_omie_id::text AND cat.tint_corante_id = p_tint_corante_id
   WHERE nr.status IS DISTINCT FROM 'descartado'
     AND nr.created_at <= p_agora
     AND COALESCE(nr.data_emissao::timestamp AT TIME ZONE 'America/Sao_Paulo', nr.created_at) >= p_desde
$$;

-- Estado de cada linha de NF no instante p_ate (§4.3/§4.4):
--   confirmado = latas daquela NF vistas numa contagem (a RPC aloca a resposta "chegou" primeiro às NFs pendentes);
--   absorvido  = parte da NF que chegou DEPOIS de uma contagem que já confirmou latas de pedido sem NF ("chegou_pedido"):
--                é a nota das latas já contadas, não lata nova (lado seguro: se for lata nova, a posição fica baixa);
--   o resto entra pelo efetivado_em, ou segue pendente (a caminho).
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_nf_estado(p_empresa text, p_tint_corante_id uuid,
                                                            p_desde timestamptz, p_ate timestamptz)
RETURNS TABLE (nfe_item_id uuid, ml numeric, conhecida_em timestamptz, efetivado_em timestamptz,
               confirmado_ml numeric, absorvido_ml numeric, efetivado_ml numeric, pendente_ml numeric)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_n record;
  v_absorvido numeric := 0;
  v_pool numeric;
  v_livre numeric;
BEGIN
  FOR v_n IN
    SELECT n.nfe_item_id, n.ml, n.conhecida_em, n.efetivado_em,
           COALESCE((SELECT sum(v.ml)
                       FROM public.tint_contagem_entrada_vista v
                       JOIN public.tint_contagem tc ON tc.id = v.contagem_id
                      WHERE v.nfe_item_id = n.nfe_item_id AND v.tint_corante_id = p_tint_corante_id
                        AND tc.empresa = p_empresa AND tc.contado_em <= p_ate), 0) AS conf
      FROM public.tint_entrada_wp_nfs(p_empresa, p_tint_corante_id, p_desde, p_ate) n
     ORDER BY n.conhecida_em, n.nfe_item_id
  LOOP
    nfe_item_id := v_n.nfe_item_id;
    ml := v_n.ml;
    conhecida_em := v_n.conhecida_em;
    efetivado_em := v_n.efetivado_em;
    confirmado_ml := least(v_n.conf, COALESCE(v_n.ml, v_n.conf));
    v_livre := greatest(COALESCE(v_n.ml, 0) - confirmado_ml, 0);
    -- Bolsão: latas de pedido confirmadas sem NF em contagens ANTERIORES a esta NF, ainda não absorvidas.
    SELECT COALESCE(sum(ti.chegou_pedido_ml), 0) INTO v_pool
      FROM public.tint_contagem_item ti
      JOIN public.tint_contagem tc ON tc.id = ti.contagem_id
     WHERE ti.tint_corante_id = p_tint_corante_id AND tc.empresa = p_empresa
       AND tc.contado_em >= p_desde AND tc.contado_em <= p_ate AND tc.contado_em < v_n.conhecida_em;
    absorvido_ml := least(greatest(v_pool - v_absorvido, 0), v_livre);
    v_absorvido := v_absorvido + absorvido_ml;
    v_livre := v_livre - absorvido_ml;
    IF v_n.efetivado_em IS NOT NULL AND v_n.efetivado_em <= p_ate THEN
      efetivado_ml := v_livre;
      pendente_ml := 0;
    ELSE
      efetivado_ml := 0;
      pendente_ml := v_livre;
    END IF;
    RETURN NEXT;
  END LOOP;
END
$$;

-- Saldo do livro de um WP no instante p_ate, no horizonte [p_desde, p_ate] (§4.3, emenda FIFO por WP):
--   pedido = litros pedidos · nf = litros faturados · R = max(0, pedido − nf) = pedido ainda sem NF
--   X = latas de pedido confirmadas sem NF (chegou_pedido) · X_rem = X − absorvido
--   incorporado = confirmado_nf + X + efetivado · vencido = parte de R além de X_rem, de pedido com mais de 30 d
--   a_caminho = pendente_nf + (R − X_rem − vencido)
-- Invariante: max(pedido, nf) = incorporado + a_caminho + vencido.
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_saldo(p_empresa text, p_tint_corante_id uuid,
                                                        p_desde timestamptz, p_ate timestamptz)
RETURNS TABLE (pedido_ml numeric, nf_ml numeric, nf_sem_litros integer, confirmado_nf_ml numeric,
               absorvido_ml numeric, efetivado_ml numeric, pendente_nf_ml numeric, chegou_pedido_ml numeric,
               incorporado_ml numeric, vencido_ml numeric, a_caminho_ml numeric, inconsistente boolean)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_r numeric;
  v_xrem numeric;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();

  SELECT COALESCE(sum(e.ml), 0), count(*) FILTER (WHERE e.ml IS NULL), COALESCE(sum(e.confirmado_ml), 0),
         COALESCE(sum(e.absorvido_ml), 0), COALESCE(sum(e.efetivado_ml), 0), COALESCE(sum(e.pendente_ml), 0)
    INTO nf_ml, nf_sem_litros, confirmado_nf_ml, absorvido_ml, efetivado_ml, pendente_nf_ml
    FROM public.tint_entrada_wp_nf_estado(p_empresa, p_tint_corante_id, p_desde, p_ate) e;

  SELECT COALESCE(sum(ti.chegou_pedido_ml), 0) INTO chegou_pedido_ml
    FROM public.tint_contagem_item ti
    JOIN public.tint_contagem tc ON tc.id = ti.contagem_id
   WHERE ti.tint_corante_id = p_tint_corante_id AND tc.empresa = p_empresa
     AND tc.contado_em >= p_desde AND tc.contado_em <= p_ate;

  SELECT COALESCE(sum(p.ml), 0) INTO pedido_ml
    FROM public.tint_entrada_wp_pedidos(p_empresa, p_tint_corante_id, p_desde, p_ate) p;

  v_r := greatest(pedido_ml - nf_ml, 0);
  v_xrem := chegou_pedido_ml - absorvido_ml;
  inconsistente := v_xrem > v_r + 0.5;   -- confirmou mais pedido sem NF do que há (pedido cancelado depois, etc.)

  -- Em coordenada acumulada (pedidos em ordem de envio), a parte além de nf + X_rem é a sem NF nem confirmação.
  SELECT COALESCE(sum(greatest(0, s.fim - greatest(s.ini, nf_ml + v_xrem)))
                    FILTER (WHERE s.enviado_em < p_ate - make_interval(days => k.pedido_validade_dias)), 0)
    INTO vencido_ml
    FROM (SELECT p.enviado_em,
                 sum(p.ml) OVER (ORDER BY p.enviado_em, p.chave) - p.ml AS ini,
                 sum(p.ml) OVER (ORDER BY p.enviado_em, p.chave) AS fim
            FROM public.tint_entrada_wp_pedidos(p_empresa, p_tint_corante_id, p_desde, p_ate) p) s;

  incorporado_ml := confirmado_nf_ml + chegou_pedido_ml + efetivado_ml;
  a_caminho_ml := pendente_nf_ml + greatest(v_r - v_xrem - vencido_ml, 0);
  RETURN NEXT;
END
$$;

-- ── Livro de entradas WP no instante, por WP (§4.3) ────────────────────────────────────────────────────────
-- entradas(c, t] = incorporado(t) − incorporado(c), os dois no MESMO horizonte H = max(01/10, min(c, t − 30 d) − 30 d).
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  tint_corante_id uuid, wp_codigo text, horizonte timestamptz,
  pedido_ml numeric, nf_ml numeric, incorporado_ml numeric, pendente_nf_ml numeric,
  a_caminho_ml numeric, vencido_ml numeric, nf_sem_litros integer,
  ultima_contagem_id uuid, ultima_contagem_em timestamptz, incorporado_na_contagem_ml numeric,
  inconsistente boolean
)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_wp record;
  v_s record;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa) THEN
    RETURN;
  END IF;

  FOR v_wp IN
    SELECT DISTINCT c.tint_corante_id, c.wp_codigo FROM public.tint_estoque_wp_catalogo(p_empresa) c ORDER BY c.wp_codigo
  LOOP
    tint_corante_id := v_wp.tint_corante_id;
    wp_codigo := v_wp.wp_codigo;
    ultima_contagem_id := NULL;
    ultima_contagem_em := NULL;
    SELECT tc.id, tc.contado_em INTO ultima_contagem_id, ultima_contagem_em
      FROM public.tint_contagem tc
      JOIN public.tint_contagem_item ti ON ti.contagem_id = tc.id AND ti.tint_corante_id = v_wp.tint_corante_id
     WHERE tc.empresa = p_empresa AND tc.contado_em <= p_agora
     ORDER BY tc.contado_em DESC, tc.criado_em DESC, tc.id DESC
     LIMIT 1;
    horizonte := greatest(k.livro_inicio,
                          least(COALESCE(ultima_contagem_em, 'infinity'::timestamptz),
                                p_agora - make_interval(days => k.pedido_validade_dias))
                            - make_interval(days => k.pedido_validade_dias));

    SELECT * INTO v_s FROM public.tint_entrada_wp_saldo(p_empresa, v_wp.tint_corante_id, horizonte, p_agora);
    pedido_ml := v_s.pedido_ml;
    nf_ml := v_s.nf_ml;
    incorporado_ml := v_s.incorporado_ml;
    pendente_nf_ml := v_s.pendente_nf_ml;
    a_caminho_ml := v_s.a_caminho_ml;
    vencido_ml := v_s.vencido_ml;
    nf_sem_litros := v_s.nf_sem_litros;
    inconsistente := v_s.inconsistente;
    incorporado_na_contagem_ml := NULL;
    IF ultima_contagem_em IS NOT NULL THEN
      SELECT s.incorporado_ml INTO incorporado_na_contagem_ml
        FROM public.tint_entrada_wp_saldo(p_empresa, v_wp.tint_corante_id, horizonte, ultima_contagem_em) s;
    END IF;
    RETURN NEXT;
  END LOOP;
END
$$;

-- ── Estimador (§4.1, §4.2, §4.5) ───────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.tint_estoque_wp_estimado_em(p_empresa text, p_agora timestamptz)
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
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();
  SELECT * INTO v_dep FROM public.tint_estoque_deposito d WHERE d.empresa = p_empresa;
  IF NOT FOUND THEN
    RETURN;
  END IF;

  -- Taxa diária por origem e WP (d_origem): média nos trechos cobertos dos últimos 90 dias. Com menos de 30 dias
  -- cobertos a origem não tem taxa própria e usa a média das outras origens para o WP (§10); sem nenhuma, NULL.
  -- (Chave do jsonb: account|store_code|tint_corante_id.)
  WITH taxa AS (
    SELECT o.account, o.store_code, cat.tint_corante_id,
           CASE WHEN cj.dias >= k.taxa_min_dias THEN
             COALESCE((SELECT sum(c.qtd_ml)
                         FROM public.tint_consumo_corante c
                         JOIN public.tint_consumo_preparacao p
                           ON p.account = c.account AND p.store_code = c.store_code AND p.preparacao_id = c.preparacao_id
                        WHERE c.account = o.account AND c.store_code = o.store_code
                          AND c.tint_corante_id = cat.tint_corante_id AND p.situacao = 'valida'
                          AND p.run_criado_em <= p_agora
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
                  '{}'::jsonb)
    INTO v_taxas
    FROM taxa t;

  FOR v_liv IN SELECT * FROM public.tint_entrada_wp_em(p_empresa, p_agora) ORDER BY 2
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
    IF v_liv.inconsistente THEN
      motivos := array_append(motivos, 'confirmacao_acima_do_livro'::text);
      v_desconhecido := true;
    END IF;
    IF v_liv.vencido_ml > 0 THEN
      motivos := array_append(motivos, 'pedido_sem_nf'::text);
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
    FOR v_or IN
      SELECT o.account, o.store_code, o.ativa_desde, o.desativada_em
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

      v_jan := tstzrange(greatest(v_liv.ultima_contagem_em, v_or.ativa_desde),
                         least(p_agora, COALESCE(v_or.desativada_em, p_agora)), '(]');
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
           AND p.run_criado_em <= p_agora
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

      SELECT COALESCE(sum(r.ml_despejado), 0) INTO v_rec
        FROM public.tint_recarga r
       WHERE r.empresa = p_empresa AND r.tint_corante_id = v_liv.tint_corante_id
         AND r.account = v_or.account AND r.store_code = v_or.store_code
         AND r.registrada_em > v_liv.ultima_contagem_em AND r.registrada_em <= p_agora;

      v_can := COALESCE(v_can0, 0) + v_rec - v_dos - CASE WHEN v_dur > 0 THEN v_dur * v_d ELSE 0 END;
      dosado_ml := dosado_ml + v_dos;
      projetado_ml := projetado_ml + CASE WHEN v_dur > 0 THEN v_dur * v_d ELSE 0 END;
      canister_ml := canister_ml + v_can;
      indisponivel_ml := indisponivel_ml + least(COALESCE(v_morto, 0), greatest(v_can, 0));
      v_resol := v_resol + COALESCE(v_res, 0);
      canisters := canisters || jsonb_build_object(
        'account', v_or.account, 'store_code', v_or.store_code,
        'contado_ml', v_can0, 'despejado_ml', v_rec, 'dosado_ml', v_dos,
        'dias_projetados', round(v_dur, 4), 'taxa_ml_dia', v_d, 'canister_ml', v_can,
        'volume_morto_ml', v_morto);
    END LOOP;

    contado_ml := v_item.ml_lacrado + v_item.ml_sobra
                  + COALESCE((SELECT sum(cc.ml) FROM public.tint_contagem_canister cc
                               WHERE cc.contagem_id = v_liv.ultima_contagem_id
                                 AND cc.tint_corante_id = v_liv.tint_corante_id), 0);
    lacrado_ml := v_item.ml_lacrado + entradas_ml - v_rec_lata;
    sobra_ml := v_item.ml_sobra + v_rec_sobra_entra - v_rec_sobra_sai;
    total_ml := contado_ml + entradas_ml - dosado_ml - projetado_ml;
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

-- ── RPC: registrar contagem (§5.3) ─────────────────────────────────────────────────────────────────────────
-- payload: { client_uuid, empresa, contado_em, itens: [ { tint_corante_id, latas_qt, latas_gl, sobra_quartos,
--            chegou_qt, chegou_gl, canisters: [ { account, store_code, altura_mm } ] } ] }
-- Idempotente pelo client_uuid: o reenvio (inclusive concorrente) devolve o MESMO resultado; o mesmo client_uuid com
-- outro conteúdo é recusado (TC004). Tudo ou nada.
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
  v_caminho numeric;
  v_chegou numeric;
  v_resto numeric;
  v_h timestamptz;
  v_nf record;
  v_leit record;
  v_n integer := 0;
  v_res jsonb;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'master'::public.app_role)
                           OR public.has_role(v_uid, 'employee'::public.app_role)) THEN
    RAISE EXCEPTION 'tint_contagem_registrar: sem permissão' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();

  BEGIN
    v_client := (p_payload ->> 'client_uuid')::uuid;
    v_em := (p_payload ->> 'contado_em')::timestamptz;
  EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow THEN
    RAISE EXCEPTION 'contagem: client_uuid ou contado_em inválido' USING ERRCODE = 'TC003';
  END;
  v_empresa := p_payload ->> 'empresa';
  IF v_client IS NULL OR v_em IS NULL OR v_empresa IS NULL THEN
    RAISE EXCEPTION 'contagem: client_uuid, empresa e contado_em são obrigatórios' USING ERRCODE = 'TC003';
  END IF;
  v_md5 := md5(p_payload::text);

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
    -- Reenvio concorrente: o outro já gravou e comitou (o ON CONFLICT esperou por ele).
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
    IF v_qt IS NULL OR v_gl IS NULL OR v_sobra IS NULL OR v_qt < 0 OR v_gl < 0 OR v_sobra < 0 THEN
      RAISE EXCEPTION 'contagem: latas e sobra do corante % são obrigatórias e ≥ 0', v_wp USING ERRCODE = 'TC003';
    END IF;

    -- O a caminho do WP no instante da contagem (com as contagens anteriores); a resposta é obrigatória se houver.
    SELECT l.a_caminho_ml, l.horizonte INTO v_caminho, v_h
      FROM public.tint_entrada_wp_em(v_empresa, v_em) l WHERE l.tint_corante_id = v_wp;
    v_caminho := COALESCE(v_caminho, 0);
    IF v_caminho > 0 AND (v_cqt IS NULL OR v_cgl IS NULL) THEN
      RAISE EXCEPTION 'contagem: corante % tem % ml a caminho; informe quantas latas já chegaram', v_wp, v_caminho
        USING ERRCODE = 'TC003';
    END IF;
    v_cqt := COALESCE(v_cqt, 0);
    v_cgl := COALESCE(v_cgl, 0);
    IF v_cqt < 0 OR v_cgl < 0 THEN
      RAISE EXCEPTION 'contagem: latas chegadas ≥ 0' USING ERRCODE = 'TC003';
    END IF;
    v_chegou := v_cqt * k.lata_qt_ml + v_cgl * k.lata_gl_ml;
    IF v_chegou > v_caminho + 0.5 THEN
      RAISE EXCEPTION 'contagem: corante % com % ml chegados, mas só % ml a caminho', v_wp, v_chegou, v_caminho
        USING ERRCODE = 'TC003';
    END IF;
    v_chegou := least(v_chegou, v_caminho);

    BEGIN
      INSERT INTO public.tint_contagem_item (contagem_id, tint_corante_id, latas_qt, latas_gl, sobra_quartos,
                                             chegou_qt, chegou_gl, ml_lacrado, ml_sobra, chegou_ml, chegou_pedido_ml,
                                             a_caminho_ml)
      VALUES (v_id, v_wp, v_qt, v_gl, v_sobra, v_cqt, v_cgl,
              v_qt * k.lata_qt_ml + v_gl * k.lata_gl_ml, v_sobra * k.quarto_ml, v_chegou, 0, v_caminho);
    EXCEPTION WHEN unique_violation THEN
      RAISE EXCEPTION 'contagem: corante % repetido', v_wp USING ERRCODE = 'TC003';
    END;

    -- Aloca o "chegou": primeiro às NFs pendentes, em ordem; o resto é pedido sem NF (vira o bolsão do §4.3).
    v_resto := v_chegou;
    FOR v_nf IN
      SELECT e.nfe_item_id, e.pendente_ml
        FROM public.tint_entrada_wp_nf_estado(v_empresa, v_wp, v_h, v_em) e
       WHERE e.pendente_ml > 0
       ORDER BY e.conhecida_em, e.nfe_item_id
    LOOP
      EXIT WHEN v_resto <= 0;
      INSERT INTO public.tint_contagem_entrada_vista (contagem_id, tint_corante_id, nfe_item_id, ml)
      VALUES (v_id, v_wp, v_nf.nfe_item_id, least(v_resto, v_nf.pendente_ml));
      v_resto := v_resto - least(v_resto, v_nf.pendente_ml);
    END LOOP;
    UPDATE public.tint_contagem_item SET chegou_pedido_ml = v_resto
     WHERE contagem_id = v_id AND tint_corante_id = v_wp;

    -- Uma leitura por origem ativa no instante da contagem; nenhuma de origem inativa ou desconhecida.
    IF jsonb_typeof(COALESCE(v_it -> 'canisters', '[]'::jsonb)) <> 'array' THEN
      RAISE EXCEPTION 'contagem: canisters do corante % não é lista', v_wp USING ERRCODE = 'TC003';
    END IF;
    FOR v_can IN SELECT * FROM jsonb_array_elements(COALESCE(v_it -> 'canisters', '[]'::jsonb))
    LOOP
      IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_origem o
                      WHERE o.empresa = v_empresa AND o.account = v_can ->> 'account'
                        AND o.store_code = v_can ->> 'store_code'
                        AND o.ativa_desde <= v_em AND (o.desativada_em IS NULL OR o.desativada_em > v_em)) THEN
        RAISE EXCEPTION 'contagem: máquina %/% não está ativa no depósito', v_can ->> 'account', v_can ->> 'store_code'
          USING ERRCODE = 'TC003';
      END IF;
      SELECT * INTO v_leit FROM public.tint_canister_ml(v_can ->> 'account', v_can ->> 'store_code', v_wp,
                                                        (v_can ->> 'altura_mm')::numeric, v_em);
      BEGIN
        INSERT INTO public.tint_contagem_canister (contagem_id, tint_corante_id, account, store_code, altura_mm, conversao_id, ml)
        VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', (v_can ->> 'altura_mm')::numeric,
                v_leit.conversao_id, v_leit.ml);
      EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION 'contagem: canister repetido no corante %', v_wp USING ERRCODE = 'TC003';
      END;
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

-- ── RPC: registrar recarga (§6) ────────────────────────────────────────────────────────────────────────────
-- payload: { client_uuid, empresa, tint_corante_id, account, store_code, origem, latas, ml_despejado, registrada_em }
CREATE OR REPLACE FUNCTION public.tint_recarga_registrar(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_client uuid;
  v_empresa text;
  v_wp uuid;
  v_em timestamptz;
  v_origem text;
  v_latas integer;
  v_ml numeric;
  v_md5 text;
  v_id uuid;
  v_exist public.tint_recarga%ROWTYPE;
  v_res jsonb;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'master'::public.app_role)
                           OR public.has_role(v_uid, 'employee'::public.app_role)) THEN
    RAISE EXCEPTION 'tint_recarga_registrar: sem permissão' USING ERRCODE = '42501';
  END IF;

  BEGIN
    v_client := (p_payload ->> 'client_uuid')::uuid;
    v_wp := (p_payload ->> 'tint_corante_id')::uuid;
    v_em := (p_payload ->> 'registrada_em')::timestamptz;
    v_latas := (p_payload ->> 'latas')::integer;
    v_ml := (p_payload ->> 'ml_despejado')::numeric;
  EXCEPTION WHEN invalid_text_representation OR invalid_datetime_format OR datetime_field_overflow
                 OR numeric_value_out_of_range THEN
    RAISE EXCEPTION 'recarga: campo inválido' USING ERRCODE = 'TC003';
  END;
  v_empresa := p_payload ->> 'empresa';
  v_origem := p_payload ->> 'origem';
  IF v_client IS NULL OR v_wp IS NULL OR v_em IS NULL OR v_empresa IS NULL OR v_origem IS NULL
     OR v_latas IS NULL OR v_ml IS NULL THEN
    RAISE EXCEPTION 'recarga: campos obrigatórios ausentes' USING ERRCODE = 'TC003';
  END IF;
  v_md5 := md5(p_payload::text);

  SELECT * INTO v_exist FROM public.tint_recarga r WHERE r.client_uuid = v_client;
  IF FOUND THEN
    IF v_exist.payload_md5 <> v_md5 THEN
      RAISE EXCEPTION 'recarga: client_uuid % já usado com outro conteúdo', v_client USING ERRCODE = 'TC004';
    END IF;
    RETURN v_exist.resultado;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_wp_catalogo(v_empresa) c WHERE c.tint_corante_id = v_wp) THEN
    RAISE EXCEPTION 'recarga: corante % não é WP do depósito %', v_wp, v_empresa USING ERRCODE = 'TC003';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_origem o
                  WHERE o.empresa = v_empresa AND o.account = p_payload ->> 'account'
                    AND o.store_code = p_payload ->> 'store_code'
                    AND o.ativa_desde <= v_em AND (o.desativada_em IS NULL OR o.desativada_em > v_em)) THEN
    RAISE EXCEPTION 'recarga: máquina não está ativa no depósito' USING ERRCODE = 'TC003';
  END IF;
  IF v_em > now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'recarga: registrada_em no futuro' USING ERRCODE = 'TC003';
  END IF;

  BEGIN
    INSERT INTO public.tint_recarga (client_uuid, empresa, tint_corante_id, account, store_code, origem, latas,
                                     ml_despejado, registrada_em, registrada_por, payload_md5, resultado)
    VALUES (v_client, v_empresa, v_wp, p_payload ->> 'account', p_payload ->> 'store_code', v_origem, v_latas,
            v_ml, v_em, v_uid, v_md5, '{}'::jsonb)
    ON CONFLICT (client_uuid) DO NOTHING
    RETURNING id INTO v_id;
  EXCEPTION WHEN check_violation THEN
    RAISE EXCEPTION 'recarga: origem, latas ou ml incompatíveis' USING ERRCODE = 'TC003';
  END;
  IF v_id IS NULL THEN
    SELECT * INTO v_exist FROM public.tint_recarga r WHERE r.client_uuid = v_client;
    IF v_exist.payload_md5 <> v_md5 THEN
      RAISE EXCEPTION 'recarga: client_uuid % já usado com outro conteúdo', v_client USING ERRCODE = 'TC004';
    END IF;
    RETURN v_exist.resultado;
  END IF;

  v_res := jsonb_build_object('recarga_id', v_id, 'client_uuid', v_client, 'empresa', v_empresa,
                              'tint_corante_id', v_wp, 'ml_despejado', v_ml);
  UPDATE public.tint_recarga SET resultado = v_res WHERE id = v_id;
  RETURN v_res;
END
$$;

-- ── ACL das funções ────────────────────────────────────────────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public.tint_estoque_wp_constantes() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_estoque_wp_catalogo(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_canister_ml(text, text, uuid, numeric, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_pedidos(text, uuid, timestamptz, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_nfs(text, uuid, timestamptz, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_nf_estado(text, uuid, timestamptz, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_saldo(text, uuid, timestamptz, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_em(text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_estoque_wp_estimado_em(text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_contagem_registrar(jsonb) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.tint_recarga_registrar(jsonb) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.tint_estoque_wp_constantes() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_estoque_wp_catalogo(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_canister_ml(text, text, uuid, numeric, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_entrada_wp_pedidos(text, uuid, timestamptz, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_entrada_wp_nfs(text, uuid, timestamptz, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_entrada_wp_nf_estado(text, uuid, timestamptz, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_entrada_wp_saldo(text, uuid, timestamptz, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_entrada_wp_em(text, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_estoque_wp_estimado_em(text, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_contagem_registrar(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.tint_recarga_registrar(jsonb) TO authenticated;

-- ── PÓS ────────────────────────────────────────────────────────────────────────────────────────────────────
DO $post$
DECLARE
  v_t text;
  v_f text;
BEGIN
  FOREACH v_t IN ARRAY ARRAY['tint_estoque_deposito', 'tint_estoque_origem', 'tint_canister_conversao',
                             'tint_canister_conversao_ponto', 'tint_contagem', 'tint_contagem_item',
                             'tint_contagem_canister', 'tint_contagem_entrada_vista', 'tint_recarga']
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND c.relname = v_t AND c.relrowsecurity) THEN
      RAISE EXCEPTION 'PÓS: % ausente ou sem RLS', v_t;
    END IF;
    IF has_table_privilege('anon', 'public.' || v_t, 'SELECT')
       OR has_table_privilege('authenticated', 'public.' || v_t, 'INSERT')
       OR has_table_privilege('authenticated', 'public.' || v_t, 'UPDATE')
       OR has_table_privilege('authenticated', 'public.' || v_t, 'DELETE') THEN
      RAISE EXCEPTION 'PÓS: % com privilégio aberto (anon lê ou authenticated escreve)', v_t;
    END IF;
  END LOOP;

  FOREACH v_f IN ARRAY ARRAY['public.tint_contagem_registrar(jsonb)', 'public.tint_recarga_registrar(jsonb)']
  LOOP
    IF to_regprocedure(v_f) IS NULL THEN
      RAISE EXCEPTION 'PÓS: % ausente', v_f;
    END IF;
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: ACL errada em %', v_f;
    END IF;
    IF NOT (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY DEFINER', v_f;
    END IF;
  END LOOP;

  FOREACH v_f IN ARRAY ARRAY['public.tint_estoque_wp_estimado_em(text,timestamptz)',
                             'public.tint_entrada_wp_em(text,timestamptz)',
                             'public.tint_entrada_wp_saldo(text,uuid,timestamptz,timestamptz)',
                             'public.tint_entrada_wp_nf_estado(text,uuid,timestamptz,timestamptz)',
                             'public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)',
                             'public.tint_entrada_wp_pedidos(text,uuid,timestamptz,timestamptz)',
                             'public.tint_canister_ml(text,text,uuid,numeric,timestamptz)',
                             'public.tint_estoque_wp_catalogo(text)']
  LOOP
    IF to_regprocedure(v_f) IS NULL OR has_function_privilege('anon', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: % ausente ou executável por anon', v_f;
    END IF;
    IF (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY INVOKER', v_f;
    END IF;
  END LOOP;

  IF NOT EXISTS (SELECT 1 FROM public.tint_estoque_origem
                  WHERE empresa = 'OBEN' AND account = 'oben' AND store_code = 'M01' AND desativada_em IS NULL) THEN
    RAISE EXCEPTION 'PÓS: origem OBEN/oben/M01 ausente';
  END IF;
END
$post$;
