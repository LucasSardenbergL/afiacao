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
-- Unidades: tudo em ml (numeric). A NF de WP traz litros (unidade_nfe = 'L'); o pedido do app traz embalagens
-- (qtde_final), convertidas pela sku_embalagem_equivalencia (QT 0,81 L · GL 3,24 L); o PO do Omie fora do app entra
-- pela contribuição do retrato, já em litros.
--
-- Revisão adversarial (Codex, 05/12) incorporada antes de aplicar: o livro virou replay cronológico (a NF só casa com
-- pedido enviado antes dela; avulsa emitida antes de uma contagem e registrada depois é absorvida); o pedido vencido é
-- confirmável na contagem; o PO manual não é convertido 2×; NF com divergência de recebimento vira litros
-- desconhecidos; contagens serializadas por empresa e limitadas por todas as contagens já gravadas; leitura DEFINER
-- com gate (a RLS de compras é master-only); janela de origem sem tstzrange invertido; dose histórica visível só pela
-- completa_em da extração; sobra 0..3, NaN/Infinity e timestamp sem fuso recusados.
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
  volume_morto_ml numeric NOT NULL CHECK (volume_morto_ml >= 0 AND volume_morto_ml < 'Infinity'),   -- < Infinity também recusa NaN
  resolucao_ml    numeric NOT NULL CHECK (resolucao_ml > 0 AND resolucao_ml < 'Infinity'),  -- incerteza de uma leitura (entra na tolerância do §9)
  criado_em       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT tint_canister_conversao_versao_uq UNIQUE NULLS NOT DISTINCT (account, store_code, tint_corante_id, versao)
);

CREATE TABLE IF NOT EXISTS public.tint_canister_conversao_ponto (
  conversao_id bigint NOT NULL REFERENCES public.tint_canister_conversao(id),
  altura_mm    numeric NOT NULL CHECK (altura_mm >= 0 AND altura_mm < 'Infinity'),
  ml           numeric NOT NULL CHECK (ml >= 0 AND ml < 'Infinity'),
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
  sobra_quartos   integer NOT NULL CHECK (sobra_quartos BETWEEN 0 AND 3),   -- 0, ¼, ½, ¾ do GL (§5.1)
  chegou_qt       integer NOT NULL CHECK (chegou_qt >= 0),   -- latas do a caminho que já estavam na loja (§4.4)
  chegou_gl       integer NOT NULL CHECK (chegou_gl >= 0),
  ml_lacrado      numeric NOT NULL CHECK (ml_lacrado >= 0),
  ml_sobra        numeric NOT NULL CHECK (ml_sobra >= 0),
  chegou_ml       numeric NOT NULL CHECK (chegou_ml >= 0),          -- o que a pessoa declarou (latas × volume)
  chegou_pedido_ml numeric NOT NULL CHECK (chegou_pedido_ml >= 0), -- a parte alocada que não coube em NF pendente
  a_caminho_ml    numeric NOT NULL CHECK (a_caminho_ml >= 0), -- o a caminho no instante (auditoria da resposta)
  vencido_ml      numeric NOT NULL CHECK (vencido_ml >= 0),   -- pedido sem NF há > 30 d no instante (também confirmável)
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
  altura_mm       numeric NOT NULL CHECK (altura_mm >= 0 AND altura_mm < 'Infinity'),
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
  ml_despejado    numeric NOT NULL CHECK (ml_despejado > 0 AND ml_despejado < 'Infinity'),   -- recusa NaN e Infinity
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

-- ── Linhas do livro, por WP (só o dono executa: são lidas de dentro das funções SECURITY DEFINER) ───────────
-- Linhas de pedido (ml), com o instante de envio, no horizonte [p_desde, p_agora].
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_pedidos(p_empresa text, p_tint_corante_id uuid,
                                                          p_desde timestamptz, p_agora timestamptz)
RETURNS TABLE (chave text, enviado_em timestamptz, ml numeric)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  WITH cat AS (
    SELECT c.sku_codigo_omie, c.ml_por_embalagem
      FROM public.tint_estoque_wp_catalogo(p_empresa) c
     WHERE c.tint_corante_id = p_tint_corante_id
  ), ultimo AS (
    -- O último retrato COMPLETO até p_agora; empate no concluido_em se desfaz pelo run_id (determinístico).
    SELECT r.run_id
      FROM public.reposicao_po_observado_run r
     WHERE r.empresa = p_empresa AND r.varredura_completa AND r.concluido_em <= p_agora
     ORDER BY r.concluido_em DESC, r.run_id DESC
     LIMIT 1
  )
  SELECT x.chave, x.enviado_em, x.ml FROM (
    -- Pedidos do app: os mesmos status do em_transito do motor (20261118120000), sem o corte de 7 dias.
    -- qtde_final vem em EMBALAGENS → ml pela embalagem do SKU.
    SELECT 'a' || pci.id::text AS chave,
           COALESCE(pcs.horario_disparo_real, pcs.enviado_portal_em, pcs.aprovado_em, pcs.horario_geracao, pcs.criado_em)
             AS enviado_em,
           pci.qtde_final * cat.ml_por_embalagem AS ml
      FROM public.pedido_compra_item pci
      JOIN public.pedido_compra_sugerido pcs ON pcs.id = pci.pedido_id
      JOIN cat ON cat.sku_codigo_omie = pci.sku_codigo_omie::text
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
    -- PO do Omie FORA do app, aberto no último retrato completo até p_agora (fechado: a NF dele, se houver, vira NF
    -- avulsa, mesma conta). A quantidade é a CONTRIBUIÇÃO daquele retrato, o saldo do item JÁ na unidade do estoque
    -- (litros): o sync converte só o PO do app e lê o PO manual em litros (omie-sync-estoque/unidade-omie.ts). Nunca
    -- quantidade × embalagem (P0 do Codex: o PO manual em litros virava 3,24 × 3.240 ml), nunca o máximo histórico.
    -- O item se identifica por id_item, ou pela sequência quando id_item é NULL; o envio é a 1ª vez que ele contou.
    SELECT 'o' || i.omie_codigo_pedido::text || ':' || COALESCE('i' || i.id_item::text, 's' || i.seq_item::text),
           (SELECT min(r0.concluido_em)
              FROM public.reposicao_po_observado_item i0
              JOIN public.reposicao_po_observado_run r0 ON r0.run_id = i0.run_id
             WHERE r0.empresa = p_empresa AND r0.concluido_em <= p_agora AND i0.exclusao IS NULL
               AND i0.omie_codigo_pedido = i.omie_codigo_pedido
               AND i0.id_item IS NOT DISTINCT FROM i.id_item
               AND (i.id_item IS NOT NULL OR i0.seq_item = i.seq_item)),
           i.contribuicao * 1000
      FROM ultimo u
      JOIN public.reposicao_po_observado_item i ON i.run_id = u.run_id
      JOIN cat ON cat.sku_codigo_omie = i.sku_codigo_omie::text
     WHERE i.exclusao IS NULL AND i.contribuicao > 0
       AND NOT EXISTS (SELECT 1 FROM public.pedido_compra_sugerido a
                        WHERE a.empresa = p_empresa AND a.omie_pedido_compra_id = i.omie_codigo_pedido::text)
  ) x
  WHERE x.enviado_em >= p_desde AND x.enviado_em <= p_agora
$$;

-- Linhas de NF de WP no depósito, conhecidas até p_agora e emitidas desde p_desde. Litros desconhecidos = ml NULL,
-- com o motivo: unidade ≠ L, ou recebimento com divergência registrada / conferido com outra quantidade (P0 do Codex:
-- a quantidade faturada não vira físico quando o app sabe que chegou outra). Sem conferência local (o caso de
-- todas as NFs efetivadas em prod, medido em 05/12: efetivação pela reconciliação com o Omie), vale a faturada.
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_nfs(p_empresa text, p_tint_corante_id uuid,
                                                      p_desde timestamptz, p_agora timestamptz)
RETURNS TABLE (nfe_item_id uuid, ml numeric, conhecida_em timestamptz, efetivado_em timestamptz,
               emitida_em timestamptz, desconhecido text)
LANGUAGE sql STABLE
SET search_path = public, pg_temp
AS $$
  SELECT i.id,
         CASE WHEN d.motivo IS NULL THEN i.quantidade_nfe * 1000 END,
         nr.created_at,
         CASE WHEN nr.status = 'efetivado' THEN nr.efetivado_at END,
         -- A NF-e sai antes do transporte: a lata não chega antes do dia da emissão (início do dia, lado seguro).
         COALESCE(nr.data_emissao::timestamp AT TIME ZONE 'America/Sao_Paulo', '-infinity'::timestamptz),
         d.motivo
    FROM public.nfe_recebimento_itens i
    JOIN public.nfe_recebimentos nr ON nr.id = i.nfe_recebimento_id
    JOIN public.tint_estoque_deposito dep ON dep.empresa = p_empresa
    JOIN public.warehouses w ON w.id = nr.warehouse_id AND w.code = dep.warehouse_code
    JOIN public.tint_estoque_wp_catalogo(p_empresa) cat
      ON cat.sku_codigo_omie = i.produto_omie_id::text AND cat.tint_corante_id = p_tint_corante_id
    CROSS JOIN LATERAL (
      SELECT CASE
        WHEN upper(btrim(COALESCE(i.unidade_nfe, ''))) <> 'L' OR i.quantidade_nfe IS NULL
             OR NOT (i.quantidade_nfe >= 0 AND i.quantidade_nfe < 'Infinity') THEN 'nf_unidade_desconhecida'
        WHEN i.status_item = 'divergencia' OR i.observacao_divergencia IS NOT NULL THEN 'nf_recebida_diverge'
        WHEN i.status_item = 'conferido'
             AND i.quantidade_conferida::numeric IS DISTINCT FROM i.quantidade_nfe          -- conferido em litros
             AND (i.quantidade_conferida * cat.ml_por_embalagem) IS DISTINCT FROM (i.quantidade_nfe * 1000)  -- ou em latas
          THEN 'nf_recebida_diverge'
      END AS motivo) d
   WHERE nr.status IS DISTINCT FROM 'descartado'
     AND nr.created_at <= p_agora
     AND COALESCE(nr.data_emissao::timestamp AT TIME ZONE 'America/Sao_Paulo', nr.created_at) >= p_desde
$$;

-- ── O livro de um WP: replay CRONOLÓGICO de pedidos, contagens e NFs no horizonte [p_desde, p_ate] (§4.3) ──────
-- Eventos em ordem de tempo (empate: pedido, depois contagem, depois NF — os dois desempates puxam para o lado seguro):
--   pedido   → entra na fila, ABERTO.
--   contagem → o "chegou" que sobrou para pedido sem NF (chegou_pedido) CONFIRMA a fila aberta mais antiga (vai para o
--              bolsão); sem pedido aberto, vira ÓRFÃO (pedido fora do horizonte, cancelado depois...).
--   NF       → 1) a parte vista numa contagem enquanto pendente é CONFIRMADA (tint_contagem_entrada_vista);
--              2) o resto é primeiro a nota de latas já confirmadas sem NF: ABSORVIDA (bolsão, depois órfão);
--              3) o que sobra casa com pedido ABERTO enviado ANTES da NF, em ordem (P0 do Codex: a NF anterior não
--                 consome o pedido futuro); o que não casa é AVULSA (não abate pedido nenhum);
--              4) a avulsa emitida antes de uma contagem do WP e conhecida depois dela é ABSORVIDA (ambíguo): as latas
--                 podem ter entrado naquela contagem sem que a tela pudesse perguntar (não estavam a caminho). Se eram
--                 latas novas, a posição fica BAIXA (lado seguro) até a próxima contagem;
--              5) o resto entra pelo efetivado_em ≤ p_ate, ou segue PENDENTE (a caminho).
-- Saldo: incorporado = Σ confirmado + Σ chegou_pedido + Σ efetivado; vencido = aberto de pedido enviado há > 30 d;
--        a_caminho = Σ pendente + aberto − vencido.
-- Identidade (cada litro num lugar só): pedido + avulsa + órfão_criado = incorporado + a_caminho + vencido + ambíguo.
-- p_contagens_ate (default p_ate) inclui contagens POSTERIORES a p_ate: é o limite da RPC com todas as contagens
-- já gravadas (offline fora de ordem). Linhas: uma 'nf' por item de NF e uma 'saldo' no fim.
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_livro(p_empresa text, p_tint_corante_id uuid,
                                                        p_desde timestamptz, p_ate timestamptz,
                                                        p_contagens_ate timestamptz DEFAULT NULL)
RETURNS TABLE (
  tipo text, nfe_item_id uuid, conhecida_em timestamptz, ml numeric, desconhecido text,
  confirmado_ml numeric, absorvido_ml numeric, ambiguo_ml numeric, efetivado_ml numeric, pendente_ml numeric,
  pedido_ml numeric, nf_ml numeric, nf_sem_litros integer, nf_divergente integer, avulsa_ml numeric,
  chegou_pedido_ml numeric, orfao_ml numeric, incorporado_ml numeric, aberto_ml numeric, vencido_ml numeric,
  a_caminho_ml numeric, inconsistente boolean
)
LANGUAGE plpgsql STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  k record;
  v_cont_ate timestamptz := COALESCE(p_contagens_ate, p_ate);
  v_ev record;
  v_ped_em timestamptz[] := '{}';
  v_ped_u numeric[] := '{}';     -- aberto: sem NF e sem confirmação
  v_ped_c numeric[] := '{}';     -- confirmado numa contagem, ainda sem a nota
  v_contagens timestamptz[] := '{}';
  v_orfao numeric := 0;          -- órfão ainda sem nota
  v_i integer;
  v_x numeric; v_take numeric;
  v_n numeric; v_conf numeric; v_abs numeric; v_q numeric; v_match numeric; v_av numeric; v_livre numeric;
  v_amb numeric;
  s_ped numeric := 0; s_nf numeric := 0; s_sem integer := 0; s_div integer := 0;
  s_conf numeric := 0; s_abs numeric := 0; s_amb numeric := 0; s_ef numeric := 0; s_pend numeric := 0;
  s_av numeric := 0; s_x numeric := 0; s_orfao numeric := 0;
  v_aberto numeric := 0; v_venc numeric := 0;
BEGIN
  SELECT * INTO k FROM public.tint_estoque_wp_constantes();

  FOR v_ev IN
    SELECT e.* FROM (
      SELECT 1 AS ord, p.enviado_em AS em, p.chave AS chave, p.ml AS ml, NULL::uuid AS nf_id,
             NULL::timestamptz AS efetivado_em, NULL::timestamptz AS emitida_em, NULL::text AS desconhecido
        FROM public.tint_entrada_wp_pedidos(p_empresa, p_tint_corante_id, p_desde, p_ate) p
      UNION ALL
      SELECT 2, tc.contado_em, tc.id::text, ti.chegou_pedido_ml, NULL, NULL, NULL, NULL
        FROM public.tint_contagem_item ti
        JOIN public.tint_contagem tc ON tc.id = ti.contagem_id
       WHERE ti.tint_corante_id = p_tint_corante_id AND tc.empresa = p_empresa
         AND tc.contado_em >= p_desde AND tc.contado_em <= v_cont_ate
      UNION ALL
      SELECT 3, n.conhecida_em, n.nfe_item_id::text, n.ml, n.nfe_item_id, n.efetivado_em, n.emitida_em, n.desconhecido
        FROM public.tint_entrada_wp_nfs(p_empresa, p_tint_corante_id, p_desde, p_ate) n
    ) e
    ORDER BY e.em, e.ord, e.chave
  LOOP
    IF v_ev.ord = 1 THEN
      v_ped_em := v_ped_em || v_ev.em;
      v_ped_u := v_ped_u || v_ev.ml;
      v_ped_c := v_ped_c || 0::numeric;
      s_ped := s_ped + v_ev.ml;

    ELSIF v_ev.ord = 2 THEN
      v_contagens := v_contagens || v_ev.em;
      v_x := v_ev.ml;
      s_x := s_x + v_x;
      FOR v_i IN 1 .. COALESCE(array_length(v_ped_u, 1), 0) LOOP
        EXIT WHEN v_x <= 0;
        v_take := least(v_ped_u[v_i], v_x);
        v_ped_u[v_i] := v_ped_u[v_i] - v_take;
        v_ped_c[v_i] := v_ped_c[v_i] + v_take;
        v_x := v_x - v_take;
      END LOOP;
      v_orfao := v_orfao + v_x;
      s_orfao := s_orfao + v_x;

    ELSE
      IF v_ev.desconhecido = 'nf_unidade_desconhecida' THEN
        s_sem := s_sem + 1;
      ELSIF v_ev.desconhecido IS NOT NULL THEN
        s_div := s_div + 1;
      END IF;
      v_n := COALESCE(v_ev.ml, 0);
      s_nf := s_nf + v_n;

      -- 1) confirmada numa contagem enquanto pendente
      SELECT COALESCE(sum(v.ml), 0) INTO v_conf
        FROM public.tint_contagem_entrada_vista v
        JOIN public.tint_contagem tc ON tc.id = v.contagem_id
       WHERE v.nfe_item_id = v_ev.nf_id AND v.tint_corante_id = p_tint_corante_id
         AND tc.empresa = p_empresa AND tc.contado_em <= v_cont_ate;
      v_conf := least(v_conf, v_n);
      v_livre := v_n - v_conf;

      -- 2) nota de latas já confirmadas sem NF: o bolsão em ordem de pedido, depois o órfão
      v_abs := 0;
      FOR v_i IN 1 .. COALESCE(array_length(v_ped_c, 1), 0) LOOP
        EXIT WHEN v_livre - v_abs <= 0;
        v_take := least(v_ped_c[v_i], v_livre - v_abs);
        v_ped_c[v_i] := v_ped_c[v_i] - v_take;
        v_abs := v_abs + v_take;
      END LOOP;
      v_take := least(v_orfao, v_livre - v_abs);
      v_orfao := v_orfao - v_take;
      v_abs := v_abs + v_take;

      -- 3) o resto da nota (inclusive a parte confirmada) casa com pedido aberto enviado antes dela
      v_q := v_n - v_abs;
      v_match := 0;
      FOR v_i IN 1 .. COALESCE(array_length(v_ped_u, 1), 0) LOOP
        EXIT WHEN v_q - v_match <= 0;
        v_take := least(v_ped_u[v_i], v_q - v_match);
        v_ped_u[v_i] := v_ped_u[v_i] - v_take;
        v_match := v_match + v_take;
      END LOOP;
      v_av := v_q - v_match;

      -- 4) avulsa emitida antes de uma contagem do WP e conhecida depois dela
      v_livre := v_livre - v_abs;
      v_amb := 0;
      IF v_av > 0 AND EXISTS (SELECT 1 FROM unnest(v_contagens) c(em) WHERE c.em >= v_ev.emitida_em) THEN
        v_amb := least(v_av, v_livre);
      END IF;

      tipo := 'nf';
      nfe_item_id := v_ev.nf_id;
      conhecida_em := v_ev.em;
      ml := v_ev.ml;
      desconhecido := v_ev.desconhecido;
      confirmado_ml := v_conf;
      absorvido_ml := v_abs;
      ambiguo_ml := v_amb;
      IF v_ev.efetivado_em IS NOT NULL AND v_ev.efetivado_em <= p_ate THEN
        efetivado_ml := v_livre - v_amb;
        pendente_ml := 0;
      ELSE
        efetivado_ml := 0;
        pendente_ml := v_livre - v_amb;
      END IF;
      s_conf := s_conf + v_conf; s_abs := s_abs + v_abs; s_amb := s_amb + v_amb; s_av := s_av + v_av;
      s_ef := s_ef + efetivado_ml; s_pend := s_pend + pendente_ml;
      RETURN NEXT;
    END IF;
  END LOOP;

  FOR v_i IN 1 .. COALESCE(array_length(v_ped_u, 1), 0) LOOP
    v_aberto := v_aberto + v_ped_u[v_i];
    IF v_ped_em[v_i] < p_ate - make_interval(days => k.pedido_validade_dias) THEN
      v_venc := v_venc + v_ped_u[v_i];
    END IF;
  END LOOP;

  tipo := 'saldo';
  nfe_item_id := NULL; conhecida_em := NULL; ml := NULL; desconhecido := NULL;
  confirmado_ml := s_conf; absorvido_ml := s_abs; ambiguo_ml := s_amb; efetivado_ml := s_ef; pendente_ml := s_pend;
  pedido_ml := s_ped;
  nf_ml := s_nf;
  nf_sem_litros := s_sem;
  nf_divergente := s_div;
  avulsa_ml := s_av;
  chegou_pedido_ml := s_x;
  orfao_ml := v_orfao;
  incorporado_ml := s_conf + s_x + s_ef;
  aberto_ml := v_aberto;
  vencido_ml := v_venc;
  a_caminho_ml := s_pend + v_aberto - v_venc;
  inconsistente := abs((s_ped + s_av + s_orfao) - (incorporado_ml + a_caminho_ml + v_venc + s_amb)) > 0.5;
  RETURN NEXT;
END
$$;

-- ── Livro de entradas WP no instante, por WP (§4.3) ────────────────────────────────────────────────────────
-- entradas(c, t] = incorporado(t) − incorporado(c), os dois no MESMO horizonte H = max(01/10, min(c, t − 30 d) − 30 d).
-- O incorporado não depende do conjunto de pedidos (só de contagens e NFs), então a diferença é estável.
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_em_interno(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  tint_corante_id uuid, wp_codigo text, horizonte timestamptz,
  pedido_ml numeric, nf_ml numeric, avulsa_ml numeric, incorporado_ml numeric, pendente_nf_ml numeric,
  aberto_ml numeric, a_caminho_ml numeric, vencido_ml numeric, orfao_ml numeric, ambiguo_ml numeric,
  nf_sem_litros integer, nf_divergente integer,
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

    SELECT * INTO v_s FROM public.tint_entrada_wp_livro(p_empresa, v_wp.tint_corante_id, horizonte, p_agora) l
     WHERE l.tipo = 'saldo';
    pedido_ml := v_s.pedido_ml;
    nf_ml := v_s.nf_ml;
    avulsa_ml := v_s.avulsa_ml;
    incorporado_ml := v_s.incorporado_ml;
    pendente_nf_ml := v_s.pendente_ml;
    aberto_ml := v_s.aberto_ml;
    a_caminho_ml := v_s.a_caminho_ml;
    vencido_ml := v_s.vencido_ml;
    orfao_ml := v_s.orfao_ml;
    ambiguo_ml := v_s.ambiguo_ml;
    nf_sem_litros := v_s.nf_sem_litros;
    nf_divergente := v_s.nf_divergente;
    inconsistente := v_s.inconsistente;
    incorporado_na_contagem_ml := NULL;
    IF ultima_contagem_em IS NOT NULL THEN
      SELECT l.incorporado_ml INTO incorporado_na_contagem_ml
        FROM public.tint_entrada_wp_livro(p_empresa, v_wp.tint_corante_id, horizonte, ultima_contagem_em) l
       WHERE l.tipo = 'saldo';
    END IF;
    RETURN NEXT;
  END LOOP;
END
$$;

-- ── Estimador (§4.1, §4.2, §4.5) ───────────────────────────────────────────────────────────────────────────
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
                  '{}'::jsonb)
    INTO v_taxas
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

-- ── Leitura para a tela e o motor: SECURITY DEFINER com gate na fronteira (P1 do Codex) ────────────────────
-- O livro lê pedido_compra_item, cuja RLS (cap_compras_ler) é master-only: como INVOKER, o funcionário do balcão
-- veria zero a caminho e a RPC (DEFINER) recusaria a contagem dele. As funções internas acima só o dono executa.
CREATE OR REPLACE FUNCTION public.tint_entrada_wp_em(p_empresa text, p_agora timestamptz)
RETURNS TABLE (
  tint_corante_id uuid, wp_codigo text, horizonte timestamptz,
  pedido_ml numeric, nf_ml numeric, avulsa_ml numeric, incorporado_ml numeric, pendente_nf_ml numeric,
  aberto_ml numeric, a_caminho_ml numeric, vencido_ml numeric, orfao_ml numeric, ambiguo_ml numeric,
  nf_sem_litros integer, nf_divergente integer,
  ultima_contagem_id uuid, ultima_contagem_em timestamptz, incorporado_na_contagem_ml numeric,
  inconsistente boolean
)
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT (COALESCE(auth.role() = 'service_role', false)
          OR COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false)
          OR COALESCE(public.has_role(auth.uid(), 'employee'::public.app_role), false)) THEN
    RAISE EXCEPTION 'tint_entrada_wp_em: sem permissão' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT * FROM public.tint_entrada_wp_em_interno(p_empresa, p_agora);
END
$$;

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
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NOT (COALESCE(auth.role() = 'service_role', false)
          OR COALESCE(public.has_role(auth.uid(), 'master'::public.app_role), false)
          OR COALESCE(public.has_role(auth.uid(), 'employee'::public.app_role), false)) THEN
    RAISE EXCEPTION 'tint_estoque_wp_estimado_em: sem permissão' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY SELECT * FROM public.tint_estoque_wp_estimado_em_interno(p_empresa, p_agora);
END
$$;

-- ── RPC: registrar contagem (§5.3) ─────────────────────────────────────────────────────────────────────────
-- payload: { client_uuid, empresa, contado_em (ISO com fuso), itens: [ { tint_corante_id, latas_qt, latas_gl,
--            sobra_quartos (0..3), chegou_qt, chegou_gl, canisters: [ { account, store_code, altura_mm } ] } ] }
-- Idempotente pelo client_uuid: o reenvio (inclusive concorrente) devolve o MESMO resultado; o mesmo client_uuid com
-- outro conteúdo é recusado (TC004). Tudo ou nada. As contagens da empresa são serializadas (advisory lock): o limite
-- do "chegou" lê as contagens já gravadas, inclusive as de instante POSTERIOR (sincronização offline fora de ordem).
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
  v_caminho numeric;
  v_vencido numeric;
  v_limite numeric;
  v_limite_todas numeric;
  v_chegou numeric;
  v_aloca numeric;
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

  -- O instante físico precisa do fuso: sem ele o PostgreSQL usaria o da sessão e a contagem trocaria de lado de
  -- uma NF ou dose (P2 do Codex).
  IF jsonb_typeof(p_payload -> 'contado_em') IS DISTINCT FROM 'string'
     OR (p_payload ->> 'contado_em') !~ '(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN
    RAISE EXCEPTION 'contagem: contado_em precisa ser texto ISO com fuso' USING ERRCODE = 'TC003';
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

    -- O a caminho do WP no instante da contagem, com as contagens anteriores. O pedido VENCIDO (sem NF há > 30 d)
    -- também é confirmável (P0 do Codex: a lata dele pode estar na loja, e a NF que chegar depois seria contada 2×);
    -- a resposta é obrigatória quando há qualquer um dos dois.
    SELECT l.a_caminho_ml, l.vencido_ml, l.horizonte INTO v_caminho, v_vencido, v_h
      FROM public.tint_entrada_wp_em_interno(v_empresa, v_em) l WHERE l.tint_corante_id = v_wp;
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
    SELECT l.pendente_ml + l.aberto_ml INTO v_limite_todas
      FROM public.tint_entrada_wp_livro(v_empresa, v_wp, v_h, v_em, 'infinity'::timestamptz) l
     WHERE l.tipo = 'saldo';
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
    FOR v_nf IN
      SELECT l.nfe_item_id, l.pendente_ml
        FROM public.tint_entrada_wp_livro(v_empresa, v_wp, v_h, v_em, 'infinity'::timestamptz) l
       WHERE l.tipo = 'nf' AND l.pendente_ml > 0
       ORDER BY l.conhecida_em, l.nfe_item_id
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
        INSERT INTO public.tint_contagem_canister (contagem_id, tint_corante_id, account, store_code, altura_mm, conversao_id, ml)
        VALUES (v_id, v_wp, v_can ->> 'account', v_can ->> 'store_code', v_altura, v_leit.conversao_id, v_leit.ml);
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
-- payload: { client_uuid, empresa, tint_corante_id, account, store_code, origem, latas, ml_despejado,
--            registrada_em (ISO com fuso) }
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

  IF jsonb_typeof(p_payload -> 'registrada_em') IS DISTINCT FROM 'string'
     OR (p_payload ->> 'registrada_em') !~ '(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN
    RAISE EXCEPTION 'recarga: registrada_em precisa ser texto ISO com fuso' USING ERRCODE = 'TC003';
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
     OR v_latas IS NULL OR v_ml IS NULL OR NOT isfinite(v_em) THEN
    RAISE EXCEPTION 'recarga: campos obrigatórios ausentes' USING ERRCODE = 'TC003';
  END IF;
  -- numeric aceita o texto 'NaN' e 'Infinity' (P2 do Codex): recusados aqui, não só na constraint.
  IF NOT (v_ml > 0 AND v_ml < 'Infinity'::numeric) THEN
    RAISE EXCEPTION 'recarga: ml_despejado % fora do domínio', v_ml USING ERRCODE = 'TC003';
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
-- Auxiliares que não leem dado de compra: INVOKER, para staff (a RLS de quem chama vale).
REVOKE ALL ON FUNCTION public.tint_estoque_wp_constantes() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_estoque_wp_catalogo(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_canister_ml(text, text, uuid, numeric, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tint_estoque_wp_constantes() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_estoque_wp_catalogo(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.tint_canister_ml(text, text, uuid, numeric, timestamptz) TO authenticated, service_role;
-- O livro e o estimador por dentro: só o dono (as funções DEFINER abaixo e o motor do PR 5).
REVOKE ALL ON FUNCTION public.tint_entrada_wp_pedidos(text, uuid, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_nfs(text, uuid, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_livro(text, uuid, timestamptz, timestamptz, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_entrada_wp_em_interno(text, timestamptz) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.tint_estoque_wp_estimado_em_interno(text, timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;
-- Leitura com gate (staff ou service_role) e escrita (staff, JWT de usuário).
REVOKE ALL ON FUNCTION public.tint_entrada_wp_em(text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_estoque_wp_estimado_em(text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.tint_contagem_registrar(jsonb) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.tint_recarga_registrar(jsonb) FROM PUBLIC, anon, service_role;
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
       OR has_table_privilege('authenticated', 'public.' || v_t, 'DELETE')
       OR has_table_privilege('service_role', 'public.' || v_t, 'INSERT')
       OR has_table_privilege('service_role', 'public.' || v_t, 'UPDATE')
       OR has_table_privilege('service_role', 'public.' || v_t, 'DELETE') THEN
      RAISE EXCEPTION 'PÓS: % com privilégio aberto (anon lê ou alguém escreve direto)', v_t;
    END IF;
  END LOOP;

  -- Escrita: DEFINER, só authenticated (nem anon, nem PUBLIC, nem service_role).
  FOREACH v_f IN ARRAY ARRAY['public.tint_contagem_registrar(jsonb)', 'public.tint_recarga_registrar(jsonb)']
  LOOP
    IF to_regprocedure(v_f) IS NULL THEN
      RAISE EXCEPTION 'PÓS: % ausente', v_f;
    END IF;
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR has_function_privilege('service_role', v_f, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: ACL errada em %', v_f;
    END IF;
    IF NOT (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY DEFINER', v_f;
    END IF;
  END LOOP;

  -- Leitura com gate: DEFINER, authenticated e service_role (nem anon, nem PUBLIC).
  FOREACH v_f IN ARRAY ARRAY['public.tint_estoque_wp_estimado_em(text,timestamptz)',
                             'public.tint_entrada_wp_em(text,timestamptz)']
  LOOP
    IF to_regprocedure(v_f) IS NULL THEN
      RAISE EXCEPTION 'PÓS: % ausente', v_f;
    END IF;
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', v_f, 'EXECUTE')
       OR NOT has_function_privilege('service_role', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: ACL errada em %', v_f;
    END IF;
    IF NOT (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY DEFINER', v_f;
    END IF;
  END LOOP;

  -- Por dentro: INVOKER e só o dono.
  FOREACH v_f IN ARRAY ARRAY['public.tint_estoque_wp_estimado_em_interno(text,timestamptz)',
                             'public.tint_entrada_wp_em_interno(text,timestamptz)',
                             'public.tint_entrada_wp_livro(text,uuid,timestamptz,timestamptz,timestamptz)',
                             'public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)',
                             'public.tint_entrada_wp_pedidos(text,uuid,timestamptz,timestamptz)']
  LOOP
    IF to_regprocedure(v_f) IS NULL THEN
      RAISE EXCEPTION 'PÓS: % ausente', v_f;
    END IF;
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR has_function_privilege('authenticated', v_f, 'EXECUTE')
       OR has_function_privilege('service_role', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS: % executável fora do dono', v_f;
    END IF;
    IF (SELECT p.prosecdef FROM pg_proc p WHERE p.oid = to_regprocedure(v_f)) THEN
      RAISE EXCEPTION 'PÓS: % deveria ser SECURITY INVOKER', v_f;
    END IF;
  END LOOP;

  FOREACH v_f IN ARRAY ARRAY['public.tint_canister_ml(text,text,uuid,numeric,timestamptz)',
                             'public.tint_estoque_wp_catalogo(text)', 'public.tint_estoque_wp_constantes()']
  LOOP
    IF to_regprocedure(v_f) IS NULL OR has_function_privilege('anon', v_f, 'EXECUTE')
       OR has_function_privilege('public', v_f, 'EXECUTE') THEN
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
