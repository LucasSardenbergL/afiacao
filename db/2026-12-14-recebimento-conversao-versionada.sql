-- ============================================================
-- Recebimento Fase 1 · PR 1.1 — conversão de unidade VERSIONADA por SKU × fornecedor
-- Plano: docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md (Fase 1, PR 1.1)
-- Histórico: docs/historico/recebimento-1-1-conversao-versionada.md
-- Money-path (estoque): a quantidade a conferir de cada item da NF-e.
--
-- O problema: o importador gravava `quantidade_esperada = smartRound(qtd da NF)` — NF Sayerlack
-- de 54 L virava "54 a conferir" quando são 3 baldes de 18 L. Daqui em diante a RPC que é a ÚNICA
-- porta de itens (`importar_nfe_recebimento`, chamada por sync, webhook e importação por chave)
-- DECIDE a conversão e IGNORA unidade_estoque/quantidade_convertida/quantidade_esperada do payload.
--
-- Regra (Codex challenge 2026-12-14 reprovou a v1: o histórico é AGREGADO por pedido e não prova
-- embalagem sozinho). Uma quantidade esperada só nasce com DUAS evidências que CONCORDAM:
--   · 'conhecida'     — regra vigente na tabela E o pré-preenchimento do Omie no MESMO recebimento
--                       (`itensAjustes.cUnidade`/`nQtdeRecebida`) batem dentro da tolerância do
--                       fator de 6 casas do Omie, e o resultado é inteiro em unidade CONTÁVEL;
--   · 'mesma_unidade' — sem regra, a unidade da NF e a de estoque são a MESMA, explícitas no Omie,
--                       contáveis, e o Omie tem a mesma quantidade da NF;
--   · 'divergente'    — as evidências se contradizem (fica gravado o quê, em `conversao_evidencia`);
--   · 'fracionada'    — conversão válida, mas o resultado físico não é inteiro;
--   · 'nao_movimenta' — o Omie marca o item como ignorado ou sem movimento de estoque;
--   · 'desconhecida'  — qualquer outra coisa (sem evidência do Omie, sem regra, cache, unidade
--                       não informada, unidade não contável como L→L).
-- Fora de 'conhecida'/'mesma_unidade', unidade_estoque/quantidade_convertida/quantidade_esperada
-- ficam NULL. NUNCA fator 1 implícito, nunca smartRound. Ausente ≠ 1 (docs/agent/money-path.md).
--
-- Itens anteriores a este arquivo ficam com `conversao_status` NULL (legado): sem backfill — mudar
-- a obrigação de uma conferência que pode já ter começado é pior que deixá-la como estava
-- (Codex P1.2). O gate da efetivação (`omie-nfe-recebimento`, `detectarConversao`) já recusa
-- qualquer item com `quantidade_convertida` preenchida: este arquivo NÃO abre escrita no Omie.
--
-- Aplicar por `bun run db:aplicar` (a transação é do executor: sem BEGIN/COMMIT aqui).
-- Prova executada: db/test-recebimento-conversao-versionada.sh (PG17 + falsificação).
-- ============================================================

-- ── 0. TRAVA → PRE anti-deriva da RPC viva (TRAVA antes de ler) ────────────────────────────────
-- md5(prosrc) da PROD lido por psql-ro em 2026-12-14: 53fcbfcdbc0c65d3bccdd4fce37b07d5.
DO $trava$
BEGIN
  IF to_regprocedure('public.importar_nfe_recebimento(jsonb, jsonb, text)') IS NOT NULL THEN
    ALTER FUNCTION public.importar_nfe_recebimento(jsonb, jsonb, text) SET search_path TO 'public', 'pg_temp';
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
                   WHERE p.oid = to_regprocedure('public.importar_nfe_recebimento(jsonb, jsonb, text)'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('53fcbfcdbc0c65d3bccdd4fce37b07d5', 'b71d7cc6641b31a317188dba30c01f28') THEN
    RAISE EXCEPTION 'PRE FALHOU: importar_nfe_recebimento viva (md5 %) não é a revisada nem esta — alguém a mudou depois do pré-voo', v_vivo;
  END IF;
END
$pre$;

-- ── 1. Catálogo de regras: produto_conversao_fornecedor (append-only) ─────────────────────────
-- fator = quantidade NA UNIDADE DA NF por 1 unidade de estoque (18 = balde de 18 L);
-- quantidade_convertida = quantidade_nfe / fator. O Omie usa o sentido INVERSO no
-- `nFatorConversao` (0,055556 = 1/18) — nunca misturar os dois.
-- Versão nova = linha nova. Revogar sem saber o fator certo = linha com `suspensa = true`.
-- A vigente para uma NF é a de maior (vigente_desde, publicado_em) com vigente_desde <= emissão.
CREATE TABLE IF NOT EXISTS public.produto_conversao_fornecedor (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conta            text NOT NULL CHECK (conta IN ('OB', 'CC')),
  produto_omie_id  bigint NOT NULL CHECK (produto_omie_id > 0),
  fornecedor_cnpj  text NOT NULL CHECK (fornecedor_cnpj ~ '^[0-9]{14}$'),
  unidade_nfe      text NOT NULL CHECK (unidade_nfe ~ '^[A-Z0-9]{1,10}$'),
  unidade_estoque  text CHECK (unidade_estoque ~ '^[A-Z0-9]{1,10}$'),
  -- faixa de negócio fecha também o NaN (NaN > 0 é verdadeiro no PG; NaN < 10000 não é).
  fator            numeric(15,6) CHECK (fator > 0 AND fator < 10000),
  suspensa         boolean NOT NULL DEFAULT false,
  vigente_desde    date NOT NULL,
  publicado_em     timestamptz NOT NULL DEFAULT clock_timestamp(),
  origem           text NOT NULL CHECK (origem IN ('historico_omie', 'manual')),
  evidencia        jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(evidencia) = 'object'),
  criado_por       uuid,
  CONSTRAINT produto_conversao_fornecedor_versao_ou_suspensao CHECK (
    (suspensa AND fator IS NULL AND unidade_estoque IS NULL)
    OR (NOT suspensa AND fator IS NOT NULL AND unidade_estoque IS NOT NULL AND unidade_estoque <> unidade_nfe)
  ),
  -- fator 1 entre unidades diferentes é o RESÍDUO conhecido (Omie não converteu): nunca automático.
  CONSTRAINT produto_conversao_fornecedor_historico_sem_fator_1 CHECK (origem <> 'historico_omie' OR fator IS DISTINCT FROM 1),
  CONSTRAINT produto_conversao_fornecedor_versao_unica
    UNIQUE (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, vigente_desde, publicado_em)
);

CREATE INDEX IF NOT EXISTS idx_produto_conversao_fornecedor_busca
  ON public.produto_conversao_fornecedor (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, vigente_desde DESC, publicado_em DESC);

CREATE OR REPLACE FUNCTION public.produto_conversao_fornecedor_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $fn$
BEGIN
  RAISE EXCEPTION 'produto_conversao_fornecedor e append-only: % recusado (publique versao nova ou suspensa)', TG_OP
    USING ERRCODE = 'REC10';
END
$fn$;

DROP TRIGGER IF EXISTS trg_produto_conversao_fornecedor_sem_alterar ON public.produto_conversao_fornecedor;
CREATE TRIGGER trg_produto_conversao_fornecedor_sem_alterar
  BEFORE UPDATE OR DELETE ON public.produto_conversao_fornecedor
  FOR EACH ROW EXECUTE FUNCTION public.produto_conversao_fornecedor_append_only();
DROP TRIGGER IF EXISTS trg_produto_conversao_fornecedor_sem_truncate ON public.produto_conversao_fornecedor;
CREATE TRIGGER trg_produto_conversao_fornecedor_sem_truncate
  BEFORE TRUNCATE ON public.produto_conversao_fornecedor
  FOR EACH STATEMENT EXECUTE FUNCTION public.produto_conversao_fornecedor_append_only();

ALTER TABLE public.produto_conversao_fornecedor ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS produto_conversao_fornecedor_select_staff ON public.produto_conversao_fornecedor;
CREATE POLICY produto_conversao_fornecedor_select_staff
  ON public.produto_conversao_fornecedor FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role) OR public.has_role(auth.uid(), 'employee'::public.app_role));
-- Escrita só pela service_role/migration. REVOKE ALL antes do GRANT estreito (o default privileges
-- do Supabase dá ALL a anon/authenticated em tabela nova).
REVOKE ALL ON public.produto_conversao_fornecedor FROM PUBLIC;
REVOKE ALL ON public.produto_conversao_fornecedor FROM anon;
REVOKE ALL ON public.produto_conversao_fornecedor FROM authenticated;
GRANT SELECT ON public.produto_conversao_fornecedor TO authenticated;
GRANT SELECT, INSERT ON public.produto_conversao_fornecedor TO service_role;
REVOKE ALL ON FUNCTION public.produto_conversao_fornecedor_append_only() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.produto_conversao_fornecedor_append_only() FROM anon;
REVOKE ALL ON FUNCTION public.produto_conversao_fornecedor_append_only() FROM authenticated;

-- ── 2. Itens: estado da conversão + quantidade esperada pode ser desconhecida ──────────────────
ALTER TABLE public.nfe_recebimento_itens ALTER COLUMN quantidade_esperada DROP NOT NULL;
ALTER TABLE public.nfe_recebimento_itens ADD COLUMN IF NOT EXISTS conversao_status text;
ALTER TABLE public.nfe_recebimento_itens ADD COLUMN IF NOT EXISTS conversao_id uuid;
ALTER TABLE public.nfe_recebimento_itens ADD COLUMN IF NOT EXISTS conversao_evidencia jsonb;

DO $cols$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'nfe_recebimento_itens_conversao_status_check') THEN
    ALTER TABLE public.nfe_recebimento_itens ADD CONSTRAINT nfe_recebimento_itens_conversao_status_check
      CHECK (conversao_status IS NULL OR conversao_status IN
        ('conhecida', 'mesma_unidade', 'desconhecida', 'divergente', 'fracionada', 'nao_movimenta'));
  END IF;
  -- Esperada só existe nos dois estados resolvidos; nos demais é NULL (nunca 0 nem fator 1).
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'nfe_recebimento_itens_conversao_coerente') THEN
    ALTER TABLE public.nfe_recebimento_itens ADD CONSTRAINT nfe_recebimento_itens_conversao_coerente
      CHECK (conversao_status IS NULL
             OR (conversao_status IN ('conhecida', 'mesma_unidade')
                 AND quantidade_esperada IS NOT NULL AND quantidade_esperada > 0
                 AND quantidade_convertida IS NOT NULL AND unidade_estoque IS NOT NULL)
             OR (conversao_status NOT IN ('conhecida', 'mesma_unidade')
                 AND quantidade_esperada IS NULL AND quantidade_convertida IS NULL AND unidade_estoque IS NULL));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'nfe_recebimento_itens_conversao_id_fkey') THEN
    ALTER TABLE public.nfe_recebimento_itens ADD CONSTRAINT nfe_recebimento_itens_conversao_id_fkey
      FOREIGN KEY (conversao_id) REFERENCES public.produto_conversao_fornecedor(id);
  END IF;
END
$cols$;

-- Guarda na FRONTEIRA DE ESCRITA (Codex P0.4/P1.7): o front transforma esperada NULL em 0 e
-- marcaria o item como conferido na primeira unidade. Até a RPC de contagem do PR 1.2, o banco
-- recusa (a) contar item sem esperada e (b) reescrever a decisão de conversão depois do import.
-- Itens legados (conversao_status NULL) seguem como antes.
CREATE OR REPLACE FUNCTION public.nfe_recebimento_itens_guarda_conversao()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public', 'pg_temp'
AS $fn$
BEGIN
  IF OLD.conversao_status IS NULL THEN
    RETURN NEW;
  END IF;
  IF NEW.unidade_estoque IS DISTINCT FROM OLD.unidade_estoque
     OR NEW.quantidade_convertida IS DISTINCT FROM OLD.quantidade_convertida
     OR NEW.quantidade_esperada IS DISTINCT FROM OLD.quantidade_esperada
     OR NEW.conversao_status IS DISTINCT FROM OLD.conversao_status
     OR NEW.conversao_id IS DISTINCT FROM OLD.conversao_id
     OR NEW.conversao_evidencia IS DISTINCT FROM OLD.conversao_evidencia THEN
    RAISE EXCEPTION 'decisao de conversao do item % e imutavel depois do import', OLD.id
      USING ERRCODE = 'REC12';
  END IF;
  IF NEW.quantidade_esperada IS NULL
     AND (NEW.quantidade_conferida IS DISTINCT FROM OLD.quantidade_conferida
          OR (NEW.status_item = 'conferido' AND NEW.status_item IS DISTINCT FROM OLD.status_item)) THEN
    RAISE EXCEPTION 'item % sem quantidade esperada (conversao %): nao pode ser contado nem conferido no app', OLD.id, OLD.conversao_status
      USING ERRCODE = 'REC11';
  END IF;
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS trg_nfe_recebimento_itens_guarda_conversao ON public.nfe_recebimento_itens;
CREATE TRIGGER trg_nfe_recebimento_itens_guarda_conversao
  BEFORE UPDATE ON public.nfe_recebimento_itens
  FOR EACH ROW EXECUTE FUNCTION public.nfe_recebimento_itens_guarda_conversao();
REVOKE ALL ON FUNCTION public.nfe_recebimento_itens_guarda_conversao() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nfe_recebimento_itens_guarda_conversao() FROM anon;
REVOKE ALL ON FUNCTION public.nfe_recebimento_itens_guarda_conversao() FROM authenticated;

-- ── 3. O resolvedor (STABLE: lê o catálogo; o resultado é MATERIALIZADO no item) ───────────────
-- p_evidencia = `evidencia_omie` que a edge manda por item (null na edge antiga e no webhook):
--   { unidade_nfe, unidade_estoque, quantidade_recebida, fator, ignorar_item, nao_movimenta }
-- tudo cru do ConsultarRecebimento (unidade sem default; número só se for número JSON).
CREATE OR REPLACE FUNCTION public.recebimento_resolver_conversao(
  p_conta           text,
  p_produto_omie_id bigint,
  p_cnpj            text,
  p_quantidade_nfe  numeric,
  p_data_emissao    date,
  p_evidencia       jsonb
)
RETURNS TABLE (
  r_status                text,
  r_unidade_estoque       text,
  r_quantidade_convertida numeric,
  r_quantidade_esperada   integer,
  r_conversao_id          uuid,
  r_evidencia             jsonb
)
LANGUAGE plpgsql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $fn$
DECLARE
  -- Unidades em que 1 leitura = 1 objeto. L, KG, M, M2, LT, GL ficam FORA (LT/GL são ambíguas).
  c_contaveis constant text[] := ARRAY['UN', 'UNID', 'PC', 'PCA', 'PCT', 'CX', 'CJ', 'KIT', 'PAR', 'JG'];
  v_un_nf   text;
  v_un_est  text;
  v_q_omie  numeric;
  v_f_omie  numeric;
  v_ign     text;
  v_nmov    text;
  v_tol     numeric;
  v_qc      numeric;
  v_regra   public.produto_conversao_fornecedor%ROWTYPE;
  v_achou   boolean := false;
  v_status  text;
  v_motivo  text;
  v_ev      jsonb;
BEGIN
  IF p_evidencia IS NOT NULL AND jsonb_typeof(p_evidencia) = 'object' THEN
    v_un_nf  := nullif(upper(btrim(p_evidencia ->> 'unidade_nfe')), '');
    v_un_est := nullif(upper(btrim(p_evidencia ->> 'unidade_estoque')), '');
    v_q_omie := CASE WHEN jsonb_typeof(p_evidencia -> 'quantidade_recebida') = 'number'
                     THEN (p_evidencia ->> 'quantidade_recebida')::numeric END;
    v_f_omie := CASE WHEN jsonb_typeof(p_evidencia -> 'fator') = 'number'
                     THEN (p_evidencia ->> 'fator')::numeric END;
    v_ign    := upper(btrim(p_evidencia ->> 'ignorar_item'));
    v_nmov   := upper(btrim(p_evidencia ->> 'nao_movimenta'));
  END IF;
  -- Tolerância = erro demonstrável de representação: o Omie guarda o fator com 6 casas
  -- (0,055556 para 1/18), o que desloca no máximo 5e-7 por unidade da NF. 3 × 2,99 diverge.
  v_tol := 1e-6 * greatest(abs(coalesce(p_quantidade_nfe, 0)), 1);

  IF p_evidencia IS NULL OR jsonb_typeof(p_evidencia) <> 'object' THEN
    v_status := 'desconhecida'; v_motivo := 'sem_evidencia_omie';
  ELSIF v_ign = 'S' OR v_nmov = 'S' THEN
    v_status := 'nao_movimenta'; v_motivo := 'omie_ignora_ou_nao_movimenta';
  ELSIF v_ign IS DISTINCT FROM 'N' OR v_nmov IS DISTINCT FROM 'N' THEN
    v_status := 'desconhecida'; v_motivo := 'flags_omie_ilegiveis';
  ELSIF p_conta IS NULL OR p_conta NOT IN ('OB', 'CC') THEN
    v_status := 'desconhecida'; v_motivo := 'conta_indeterminada';
  ELSIF p_cnpj IS NULL OR p_cnpj !~ '^[0-9]{14}$' THEN
    v_status := 'desconhecida'; v_motivo := 'cnpj_emitente_ausente';
  ELSIF p_data_emissao IS NULL THEN
    v_status := 'desconhecida'; v_motivo := 'data_emissao_ausente';
  ELSIF p_quantidade_nfe IS NULL OR p_quantidade_nfe <= 0 THEN
    v_status := 'desconhecida'; v_motivo := 'quantidade_nfe_invalida';
  ELSIF v_un_nf IS NULL OR v_un_est IS NULL OR v_q_omie IS NULL THEN
    v_status := 'desconhecida'; v_motivo := 'evidencia_omie_incompleta';
  ELSIF NOT (v_un_est = ANY (c_contaveis)) THEN
    v_status := 'desconhecida'; v_motivo := 'unidade_estoque_nao_contavel';
  ELSE
    IF p_produto_omie_id IS NOT NULL THEN
      SELECT * INTO v_regra
        FROM public.produto_conversao_fornecedor AS c
       WHERE c.conta = p_conta AND c.produto_omie_id = p_produto_omie_id
         AND c.fornecedor_cnpj = p_cnpj AND c.unidade_nfe = v_un_nf
         AND c.vigente_desde <= p_data_emissao
       ORDER BY c.vigente_desde DESC, c.publicado_em DESC, c.id DESC
       LIMIT 1;
      v_achou := FOUND;
    END IF;

    IF v_achou AND v_regra.suspensa THEN
      v_status := 'desconhecida'; v_motivo := 'regra_suspensa';
    ELSIF v_achou THEN
      v_qc := p_quantidade_nfe / v_regra.fator;
      IF v_regra.unidade_estoque IS DISTINCT FROM v_un_est THEN
        v_status := 'divergente'; v_motivo := 'unidade_estoque_diverge_da_regra';
      ELSIF abs(v_qc - v_q_omie) > v_tol THEN
        v_status := 'divergente'; v_motivo := 'quantidade_omie_diverge_da_regra';
      ELSIF v_f_omie IS NOT NULL AND abs(p_quantidade_nfe * v_f_omie - v_qc) > v_tol THEN
        v_status := 'divergente'; v_motivo := 'fator_omie_diverge_da_regra';
      ELSIF abs(v_qc - round(v_qc)) > v_tol OR round(v_qc) < 1 THEN
        v_status := 'fracionada'; v_motivo := 'conversao_nao_inteira';
      ELSE
        v_status := 'conhecida'; v_motivo := 'regra_concorda_com_omie';
      END IF;
    ELSIF v_un_nf = v_un_est THEN
      IF abs(v_q_omie - p_quantidade_nfe) > v_tol THEN
        v_status := 'divergente'; v_motivo := 'mesma_unidade_quantidade_omie_diverge';
      ELSIF v_f_omie IS NOT NULL AND abs(v_f_omie - 1) > 1e-9 THEN
        v_status := 'divergente'; v_motivo := 'mesma_unidade_com_fator_omie';
      ELSIF abs(p_quantidade_nfe - round(p_quantidade_nfe)) > v_tol OR round(p_quantidade_nfe) < 1 THEN
        v_status := 'fracionada'; v_motivo := 'quantidade_nao_inteira';
      ELSE
        v_status := 'mesma_unidade'; v_motivo := 'mesma_unidade_explicita_no_omie';
      END IF;
    ELSE
      -- O Omie converteu e nós não temos regra: vira SUGESTÃO auditável, não expectativa.
      v_status := 'desconhecida'; v_motivo := 'sem_regra_para_conversao';
    END IF;
  END IF;

  v_ev := jsonb_build_object(
    'motivo', v_motivo,
    'omie', p_evidencia,
    'conta', p_conta,
    'regra_id', CASE WHEN v_achou THEN v_regra.id END,
    'regra_fator', CASE WHEN v_achou THEN v_regra.fator END,
    'regra_unidade_estoque', CASE WHEN v_achou THEN v_regra.unidade_estoque END,
    'tolerancia', v_tol,
    'resolvedor', 'conv-v1',
    'decidido_em', clock_timestamp()
  );

  IF v_status = 'conhecida' THEN
    RETURN QUERY SELECT v_status, v_un_est, round(v_qc)::numeric, round(v_qc)::integer, v_regra.id, v_ev;
  ELSIF v_status = 'mesma_unidade' THEN
    RETURN QUERY SELECT v_status, v_un_est, round(p_quantidade_nfe)::numeric, round(p_quantidade_nfe)::integer, NULL::uuid, v_ev;
  ELSE
    RETURN QUERY SELECT v_status, NULL::text, NULL::numeric, NULL::integer,
                        CASE WHEN v_achou THEN v_regra.id END, v_ev;
  END IF;
END
$fn$;

REVOKE ALL ON FUNCTION public.recebimento_resolver_conversao(text, bigint, text, numeric, date, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.recebimento_resolver_conversao(text, bigint, text, numeric, date, jsonb) FROM anon;
REVOKE ALL ON FUNCTION public.recebimento_resolver_conversao(text, bigint, text, numeric, date, jsonb) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.recebimento_resolver_conversao(text, bigint, text, numeric, date, jsonb) TO service_role;

-- ── 4. A RPC: corpo da PROD (pg_get_functiondef 2026-12-14) + conversão decidida aqui ──────────
CREATE OR REPLACE FUNCTION public.importar_nfe_recebimento(p_cabecalho jsonb, p_itens jsonb, p_origem text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_chave       text;
  v_n           integer;
  v_sem_seq     integer;
  v_repetidas   integer;
  v_cab         public.nfe_recebimentos%ROWTYPE;
  v_novo        public.nfe_recebimentos%ROWTYPE;
  v_id          uuid;
  v_existentes  integer;
  v_diferentes  integer;
  v_resultado   text;
  v_inserir     boolean := false;
  v_motivo      text;
  v_conta       text;
  v_cnpj        text;
  v_emissao     date;
BEGIN
  -- Entrada inválida é NFE01: determinístico, reenviar o MESMO payload não conserta. A edge responde
  -- 4xx com o motivo e registra em nfe_importacao_falhas (o Omie tenta 3× e manda à DLQ por 5 dias
  -- em QUALQUER não-2xx — o registro durável é nosso, não dele).
  IF p_origem IS NULL OR p_origem NOT IN ('webhook', 'sync', 'importacao_chave') THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: origem invalida (%)', coalesce(p_origem, 'NULL')
      USING ERRCODE = 'NFE01';
  END IF;
  IF p_cabecalho IS NULL OR jsonb_typeof(p_cabecalho) <> 'object' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: cabecalho precisa ser um objeto JSON'
      USING ERRCODE = 'NFE01';
  END IF;
  v_chave := p_cabecalho ->> 'chave_acesso';
  IF v_chave IS NULL OR v_chave !~ '^[0-9]{44}$' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: chave_acesso invalida — sao 44 digitos'
      USING ERRCODE = 'NFE01';
  END IF;
  -- NULL SQL e `null` JSON valem "sem itens"; qualquer outra coisa que não seja array é NFE01.
  IF p_itens IS NULL OR jsonb_typeof(p_itens) = 'null' THEN
    p_itens := '[]'::jsonb;
  END IF;
  IF jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: itens precisa ser um array JSON'
      USING ERRCODE = 'NFE01';
  END IF;
  v_n := jsonb_array_length(p_itens);
  -- Lote vazio NÃO materializa nem CERTIFICA recebimento: cabeçalho sem itens é NF-e invisível para a
  -- conferência, e 2xx diria ao Omie "pode descartar o evento". Vale para chave nova E existente
  -- (parecer adversarial: "já importada" com payload vazio era a exceção ao certificado por conjunto).
  IF v_n = 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: lote sem itens nao materializa nem certifica recebimento'
      USING ERRCODE = 'NFE03';
  END IF;

  -- Sequência: obrigatória em cada item e ÚNICA no payload. (`e ->> 'sequencia'` ausente é NULL: o
  -- coalesce é o que faz "ausente" contar como inválida. Número em string — "3", como o nItem do
  -- XML — vale, e "01" é o MESMO 1: a comparação é numérica.) Repetida é NFE02 — não se fabrica
  -- sequência (ocorrência/posição) para caber na UNIQUE: quem decide é quem olha a NF-e.
  SELECT count(*) FILTER (WHERE coalesce(e ->> 'sequencia', '') !~ '^[0-9]+$')
    INTO v_sem_seq
    FROM jsonb_array_elements(p_itens) AS e;
  IF v_sem_seq > 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: item sem sequencia numerica' USING ERRCODE = 'NFE01';
  END IF;
  SELECT count(*) - count(DISTINCT (e ->> 'sequencia')::bigint)
    INTO v_repetidas
    FROM jsonb_array_elements(p_itens) AS e;
  IF v_repetidas > 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: sequencia repetida no payload (% repeticoes)', v_repetidas
      USING ERRCODE = 'NFE02';
  END IF;

  -- Serializa TODOS os writers desta chave — inclusive quando o cabeçalho ainda não existe (aí não há
  -- linha para o FOR UPDATE prender). Namespace próprio para não colidir com outros usos consultivos.
  PERFORM pg_advisory_xact_lock(hashtext('nfe_recebimento'), hashtext(v_chave));

  -- FOR UPDATE: o reconcile (UPDATE … WHERE status='pendente') espera o nosso commit; se ele commitou
  -- antes, lemos a versão promovida (READ COMMITTED relê a tupla ao travar) e caímos em `bloqueada`.
  SELECT * INTO v_cab FROM public.nfe_recebimentos WHERE chave_acesso = v_chave FOR UPDATE;

  IF NOT FOUND THEN
    INSERT INTO public.nfe_recebimentos (
      warehouse_id, numero_nfe, serie_nfe, chave_acesso, cnpj_emitente, razao_social_emitente,
      data_emissao, valor_total, xml_completo, status, omie_nfe_id, omie_id_receb, origem
    )
    SELECT c.warehouse_id, c.numero_nfe, c.serie_nfe, v_chave, c.cnpj_emitente, c.razao_social_emitente,
           c.data_emissao, c.valor_total, c.xml_completo, 'pendente', c.omie_nfe_id, c.omie_id_receb, p_origem
      FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho) AS c
    RETURNING id INTO v_id;
    v_resultado := 'importada';
    v_inserir   := true;
  ELSE
    v_id := v_cab.id;
    SELECT count(*) INTO v_existentes FROM public.nfe_recebimento_itens WHERE nfe_recebimento_id = v_id;
    -- O payload fala do MESMO recebimento? Armazém e id do recebimento no Omie compatíveis (NULL de um
    -- lado é metadado ausente, não conflito). Vale ANTES de qualquer sucesso — reparo OU certificado:
    -- conjunto igual com cabeçalho de outro armazém não é "já importada". Conflito é divergência.
    SELECT * INTO v_novo FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho);
    IF (v_novo.warehouse_id IS NOT NULL AND v_novo.warehouse_id IS DISTINCT FROM v_cab.warehouse_id)
       OR (v_novo.omie_id_receb IS NOT NULL AND v_cab.omie_id_receb IS NOT NULL
           AND v_novo.omie_id_receb IS DISTINCT FROM v_cab.omie_id_receb) THEN
      RETURN jsonb_build_object('resultado', 'divergente', 'id', v_id, 'itens', v_existentes, 'esperados', v_n,
                                'motivo', 'cabecalho de outro armazem ou outro recebimento do Omie');
    END IF;
    IF v_existentes = 0 THEN
      -- Reparável = ainda não entrou na conferência/efetivação e ninguém o tocou (os 4 sinais NULL).
      IF NOT (v_cab.status = 'pendente'
              AND v_cab.conferente_id IS NULL AND v_cab.conferido_at IS NULL
              AND v_cab.efetivado_at IS NULL AND v_cab.efetivacao_lock_at IS NULL) THEN
        v_motivo := CASE WHEN v_cab.status IS DISTINCT FROM 'pendente' THEN 'status ' || v_cab.status
                         ELSE 'em uso (conferencia ou efetivacao em curso)' END;
        RETURN jsonb_build_object('resultado', 'bloqueada', 'id', v_id, 'itens', 0, 'motivo', v_motivo);
      END IF;
      -- Metadados AUSENTES no cabeçalho são preenchidos pelo payload (procedência: o mesmo lock e o
      -- mesmo Omie); os presentes não mudam.
      UPDATE public.nfe_recebimentos
         SET omie_id_receb   = coalesce(omie_id_receb, v_novo.omie_id_receb),
             omie_nfe_id     = coalesce(omie_nfe_id, v_novo.omie_nfe_id),
             xml_completo    = coalesce(xml_completo, v_novo.xml_completo),
             reparada_origem = p_origem,
             reparada_em     = now()
       WHERE id = v_id;
      v_resultado := 'reparada';
      v_inserir   := true;
    ELSE
      -- Com itens gravados, "já importada" exige o MESMO CONJUNTO (sequência, código do produto,
      -- quantidade da NF-e) — cardinalidade igual com conteúdo diferente é outra obrigação de
      -- conferência. Diferença em qualquer direção é `divergente`: não apaga, não completa, não
      -- certifica.
      WITH payload AS (
        SELECT r.sequencia, btrim(coalesce(r.codigo_produto, '')) AS codigo, r.quantidade_nfe
          FROM jsonb_populate_recordset(NULL::public.nfe_recebimento_itens, p_itens) AS r
      ), banco AS (
        SELECT i.sequencia, btrim(coalesce(i.codigo_produto, '')) AS codigo, i.quantidade_nfe
          FROM public.nfe_recebimento_itens AS i
         WHERE i.nfe_recebimento_id = v_id
      )
      SELECT count(*) INTO v_diferentes
        FROM ((TABLE payload EXCEPT TABLE banco) UNION ALL (TABLE banco EXCEPT TABLE payload)) AS d;
      IF v_existentes IS DISTINCT FROM v_n OR v_diferentes > 0 THEN
        RETURN jsonb_build_object('resultado', 'divergente', 'id', v_id, 'itens', v_existentes, 'esperados', v_n,
                                  'motivo', CASE WHEN v_existentes IS DISTINCT FROM v_n THEN 'cardinalidade' ELSE 'conteudo dos itens' END);
      END IF;
      RETURN jsonb_build_object('resultado', 'ja_importada', 'id', v_id, 'itens', v_existentes);
    END IF;
  END IF;

  IF v_inserir THEN
    -- Conversão (Recebimento 1.1, db/2026-12-14-recebimento-conversao-versionada.sql): a RPC DECIDE
    -- unidade_estoque/quantidade_convertida/quantidade_esperada pelo resolvedor — o que o payload
    -- trouxer nessas colunas é IGNORADO (a edge antiga ainda manda o smartRound legado). A evidência
    -- do Omie vem crua em `evidencia_omie` de cada item (chave que o recordset não conhece).
    SELECT w.code, nullif(regexp_replace(coalesce(r.cnpj_emitente, ''), '[^0-9]', '', 'g'), ''), r.data_emissao
      INTO v_conta, v_cnpj, v_emissao
      FROM public.nfe_recebimentos AS r
      LEFT JOIN public.warehouses AS w ON w.id = r.warehouse_id
     WHERE r.id = v_id;
    -- Colunas explícitas: chave desconhecida no JSON (id, nfe_recebimento_id, …) é ignorada; o `id`
    -- vem do default. Conferência nasce zerada e pendente — o payload não manda nisso. Tipo que não
    -- cabe (ncm > 8, descricao NULL) aborta a transação INTEIRA: nunca cabeçalho sem itens.
    INSERT INTO public.nfe_recebimento_itens (
      nfe_recebimento_id, sequencia, codigo_produto, descricao, ncm, ean, unidade_nfe, quantidade_nfe,
      valor_unitario, valor_total, unidade_estoque, quantidade_convertida, quantidade_conferida,
      quantidade_esperada, status_item, produto_omie_id, conversao_status, conversao_id, conversao_evidencia
    )
    SELECT v_id, r.sequencia, r.codigo_produto, r.descricao, r.ncm, r.ean, r.unidade_nfe, r.quantidade_nfe,
           r.valor_unitario, r.valor_total, d.r_unidade_estoque, d.r_quantidade_convertida, 0,
           d.r_quantidade_esperada, 'pendente', r.produto_omie_id, d.r_status, d.r_conversao_id, d.r_evidencia
      FROM jsonb_array_elements(p_itens) AS e(el)
      CROSS JOIN LATERAL jsonb_populate_record(NULL::public.nfe_recebimento_itens, e.el) AS r
      CROSS JOIN LATERAL public.recebimento_resolver_conversao(
        v_conta, r.produto_omie_id, v_cnpj, r.quantidade_nfe, v_emissao, e.el -> 'evidencia_omie') AS d;
    -- A chave importou: o registro de falha (se houver) sai na MESMA transação.
    DELETE FROM public.nfe_importacao_falhas WHERE chave_acesso = v_chave;
  END IF;

  RETURN jsonb_build_object('resultado', v_resultado, 'id', v_id, 'itens', v_n);
END
$function$;


-- ── 5. Semente: 100 regras Sayerlack L→UN medidas no histórico (psql-ro, 2026-12-14) ───────────
-- Critério (Codex P0.1/P0.2 — candidato, não verdade: em runtime a regra SÓ vale se o Omie
-- concordar no mesmo recebimento): OB; fator em embalagem medida (18/3,6/0,9/0,81/5/3,24/20);
-- unidade de estoque contável no cadastro; n ≥ 3 recebimentos; ≥ 2 datas distintas; 100% das
-- amostras reproduzem a quantidade do Omie; vigente_desde = 1ª emissão da amostra.
-- Colunas: (produto_omie_id, cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, n, datas).
INSERT INTO public.produto_conversao_fornecedor
  (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, unidade_estoque, fator, vigente_desde, origem, evidencia)
SELECT 'OB', s.produto, s.cnpj, s.un_nf, s.un_est, s.fator, s.desde::date, 'historico_omie',
       jsonb_build_object('fonte', 'sku_leadtime_history', 'amostras', s.n, 'datas_distintas', s.datas,
                          'consistentes', s.n, 'medido_em', '2026-12-14')
  FROM (VALUES
    (8689717662, '61142865000691', 'L', 'UN', 3.6000, '2026-02-25', 16, 5),
    (8689718356, '61142865000691', 'L', 'UN', 0.9000, '2026-04-17', 6, 3),
    (8689721476, '61142865000691', 'L', 'UN', 0.8100, '2026-01-21', 11, 4),
    (8689721542, '61142865000691', 'L', 'UN', 0.8100, '2026-06-10', 5, 3),
    (8689722134, '61142865000691', 'L', 'UN', 3.2400, '2026-02-25', 24, 5),
    (8689722210, '61142865000691', 'L', 'UN', 3.2400, '2026-01-30', 13, 3),
    (8689723039, '61142865000691', 'L', 'UN', 3.6000, '2026-02-12', 20, 9),
    (8689723060, '61142865000691', 'L', 'UN', 3.6000, '2026-04-10', 14, 2),
    (8689723369, '61142865000691', 'L', 'UN', 0.9000, '2026-01-22', 38, 16),
    (8689723581, '61142865000691', 'L', 'UN', 0.9000, '2026-01-21', 10, 2),
    (8689723601, '61142865000691', 'L', 'UN', 18.0000, '2026-01-30', 34, 9),
    (8689724296, '61142865000691', 'L', 'UN', 3.6000, '2026-01-30', 34, 5),
    (8689727229, '61142865000691', 'L', 'UN', 5.0000, '2026-06-12', 5, 2),
    (8689729212, '61142865000691', 'L', 'UN', 3.2400, '2026-06-10', 16, 6),
    (8689729346, '61142865000691', 'L', 'UN', 0.8100, '2026-01-21', 39, 11),
    (8689731064, '61142865000691', 'L', 'UN', 20.0000, '2026-02-25', 21, 6),
    (8689733082, '61142865000691', 'L', 'UN', 20.0000, '2026-03-20', 19, 6),
    (8689733229, '61142865000691', 'L', 'UN', 0.9000, '2026-01-20', 27, 5),
    (8689733385, '61142865000691', 'L', 'UN', 5.0000, '2026-01-30', 13, 6),
    (8689733644, '61142865000691', 'L', 'UN', 3.6000, '2026-02-12', 6, 5),
    (8689734299, '61142865000691', 'L', 'UN', 18.0000, '2026-06-19', 6, 3),
    (8689736140, '61142865000691', 'L', 'UN', 0.9000, '2026-01-19', 8, 4),
    (8689736464, '61142865000691', 'L', 'UN', 18.0000, '2026-02-25', 13, 2),
    (8689743143, '61142865000691', 'L', 'UN', 3.2400, '2026-01-30', 43, 19),
    (8689743181, '61142865000691', 'L', 'UN', 0.8100, '2026-02-12', 28, 8),
    (8689743214, '61142865000691', 'L', 'UN', 3.2400, '2026-04-15', 15, 6),
    (8689743421, '61142865000691', 'L', 'UN', 0.8100, '2026-01-19', 9, 3),
    (8689743515, '61142865000691', 'L', 'UN', 0.8100, '2026-01-30', 59, 13),
    (8689743841, '61142865000691', 'L', 'UN', 20.0000, '2026-01-21', 45, 14),
    (8689743966, '61142865000691', 'L', 'UN', 0.9000, '2026-01-21', 59, 15),
    (8689744095, '61142865000691', 'L', 'UN', 3.6000, '2026-06-19', 9, 3),
    (8689744102, '61142865000691', 'L', 'UN', 5.0000, '2026-01-30', 30, 7),
    (8689744465, '61142865000691', 'L', 'UN', 18.0000, '2026-03-30', 7, 2),
    (8689757833, '61142865000691', 'L', 'UN', 0.9000, '2026-01-26', 20, 7),
    (8689767646, '61142865000691', 'L', 'UN', 0.8100, '2026-07-30', 3, 3),
    (8689767732, '61142865000691', 'L', 'UN', 0.8100, '2026-06-03', 8, 5),
    (8689767990, '61142865000691', 'L', 'UN', 0.8100, '2026-06-02', 16, 3),
    (8689768990, '61142865000691', 'L', 'UN', 0.8100, '2026-07-29', 3, 2),
    (8689774806, '61142865000691', 'L', 'UN', 0.9000, '2026-02-25', 10, 2),
    (8689774923, '61142865000691', 'L', 'UN', 5.0000, '2026-01-26', 57, 22),
    (8689775138, '61142865000691', 'L', 'UN', 5.0000, '2026-06-19', 9, 3),
    (8689775154, '61142865000691', 'L', 'UN', 3.6000, '2026-03-11', 17, 4),
    (8689776554, '61142865000691', 'L', 'UN', 18.0000, '2026-01-22', 45, 20),
    (8689776765, '61142865000691', 'L', 'UN', 18.0000, '2026-07-09', 12, 5),
    (8689776842, '61142865000691', 'L', 'UN', 0.9000, '2026-01-20', 3, 2),
    (8689783235, '61142865000691', 'L', 'UN', 3.6000, '2026-01-30', 44, 12),
    (8689783623, '61142865000691', 'L', 'UN', 20.0000, '2026-01-30', 34, 13),
    (8689783655, '61142865000691', 'L', 'UN', 0.9000, '2026-01-30', 25, 9),
    (8689786288, '61142865000691', 'L', 'UN', 5.0000, '2026-01-26', 45, 14),
    (8689790824, '61142865000691', 'L', 'UN', 0.9000, '2026-08-27', 3, 2),
    (8689791322, '61142865000691', 'L', 'UN', 0.8100, '2026-01-30', 39, 17),
    (8689792256, '61142865000691', 'L', 'UN', 5.0000, '2026-01-19', 47, 13),
    (8689792397, '61142865000691', 'L', 'UN', 5.0000, '2026-01-21', 22, 6),
    (8689830651, '61142865000691', 'L', 'UN', 3.6000, '2026-01-30', 15, 4),
    (8689953577, '61142865000691', 'L', 'UN', 3.2400, '2026-04-16', 5, 2),
    (8689960103, '61142865000691', 'L', 'UN', 20.0000, '2026-07-21', 8, 5),
    (8689962305, '61142865000691', 'L', 'UN', 5.0000, '2026-03-11', 16, 3),
    (8689962883, '61142865000691', 'L', 'UN', 5.0000, '2026-03-30', 30, 11),
    (8689966887, '61142865000691', 'L', 'UN', 5.0000, '2026-03-05', 8, 2),
    (8689966979, '61142865000691', 'L', 'UN', 5.0000, '2026-02-11', 20, 5),
    (8689969691, '61142865000691', 'L', 'UN', 20.0000, '2026-07-09', 11, 3),
    (8689980971, '61142865000691', 'L', 'UN', 5.0000, '2026-01-26', 42, 16),
    (8690067541, '61142865000691', 'L', 'UN', 0.9000, '2026-02-06', 9, 5),
    (8690086493, '61142865000691', 'L', 'UN', 0.8100, '2026-01-21', 18, 8),
    (8690087234, '61142865000691', 'L', 'UN', 0.8100, '2026-02-19', 9, 5),
    (8690097764, '61142865000691', 'L', 'UN', 3.2400, '2026-01-26', 12, 7),
    (8690101300, '61142865000691', 'L', 'UN', 3.2400, '2026-01-30', 10, 4),
    (8690166141, '61142865000691', 'L', 'UN', 3.2400, '2026-07-13', 9, 6),
    (11879317514, '61142865000691', 'L', 'UN', 0.9000, '2026-04-06', 3, 2),
    (11896869440, '61142865000691', 'L', 'UN', 20.0000, '2026-01-30', 20, 8),
    (11919812384, '61142865000691', 'L', 'UN', 18.0000, '2026-02-12', 14, 7),
    (11963134154, '61142865000691', 'L', 'UN', 20.0000, '2026-07-30', 17, 9),
    (11965567838, '61142865000691', 'L', 'UN', 0.9000, '2026-01-21', 6, 2),
    (11978465691, '61142865000691', 'L', 'UN', 18.0000, '2026-01-30', 28, 8),
    (11978609548, '61142865000691', 'L', 'UN', 3.2400, '2026-03-30', 9, 4),
    (11979471743, '61142865000691', 'L', 'UN', 20.0000, '2026-02-06', 5, 2),
    (11979532230, '61142865000691', 'L', 'UN', 20.0000, '2026-01-30', 6, 2),
    (11979532777, '61142865000691', 'L', 'UN', 0.9000, '2026-01-21', 13, 5),
    (11981109474, '61142865000691', 'L', 'UN', 5.0000, '2026-01-30', 23, 10),
    (11981112349, '61142865000691', 'L', 'UN', 3.6000, '2026-01-21', 18, 4),
    (11990219861, '61142865000691', 'L', 'UN', 3.2400, '2026-02-19', 13, 6),
    (11991964524, '61142865000691', 'L', 'UN', 3.2400, '2026-07-09', 9, 2),
    (11993378727, '61142865000691', 'L', 'UN', 0.8100, '2026-02-25', 18, 6),
    (12012892086, '61142865000691', 'L', 'UN', 20.0000, '2026-07-29', 4, 3),
    (12014781132, '61142865000691', 'L', 'UN', 3.6000, '2026-04-13', 5, 2),
    (12030582668, '61142865000691', 'L', 'UN', 5.0000, '2026-01-30', 14, 5),
    (12031626201, '61142865000691', 'L', 'UN', 18.0000, '2026-01-30', 30, 9),
    (12044994881, '61142865000691', 'L', 'UN', 0.9000, '2026-02-12', 5, 3),
    (12044994896, '61142865000691', 'L', 'UN', 3.6000, '2026-02-12', 7, 3),
    (12053035209, '61142865000691', 'L', 'UN', 0.9000, '2026-03-04', 8, 3),
    (12060446744, '61142865000691', 'L', 'UN', 5.0000, '2026-03-18', 3, 2),
    (12060446784, '61142865000691', 'L', 'UN', 18.0000, '2026-03-18', 3, 2),
    (12067285434, '61142865000691', 'L', 'UN', 18.0000, '2026-03-30', 15, 4),
    (12074056920, '61142865000691', 'L', 'UN', 3.2400, '2026-04-13', 7, 3),
    (12074056924, '61142865000691', 'L', 'UN', 3.2400, '2026-04-13', 5, 2),
    (12098385775, '61142865000691', 'L', 'UN', 3.2400, '2026-06-30', 5, 2),
    (12101100460, '61142865000691', 'L', 'UN', 5.0000, '2026-10-02', 4, 3),
    (12101724207, '61142865000691', 'L', 'UN', 20.0000, '2026-06-30', 5, 2),
    (12101724828, '61142865000691', 'L', 'UN', 0.9000, '2026-07-06', 3, 2),
    (12188292968, '61142865000691', 'L', 'UN', 20.0000, '2026-10-14', 3, 2)
  ) AS s(produto, cnpj, un_nf, un_est, fator, desde, n, datas)
 WHERE NOT EXISTS (
   SELECT 1 FROM public.produto_conversao_fornecedor AS c
    WHERE c.conta = 'OB' AND c.produto_omie_id = s.produto AND c.fornecedor_cnpj = s.cnpj
      AND c.unidade_nfe = s.un_nf AND c.origem = 'historico_omie');

-- ── 6. PÓS: o estado é o pretendido (aborta o apply inteiro se não) ────────────────────────────
DO $pos$
DECLARE
  v_n integer;
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('public.importar_nfe_recebimento(jsonb, jsonb, text)')) IS DISTINCT FROM 'b71d7cc6641b31a317188dba30c01f28' THEN
    RAISE EXCEPTION 'POS FALHOU: importar_nfe_recebimento não é a deste arquivo';
  END IF;
  IF NOT (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid = to_regclass('public.produto_conversao_fornecedor')) THEN
    RAISE EXCEPTION 'POS FALHOU: produto_conversao_fornecedor sem RLS';
  END IF;
  IF (SELECT count(*) FROM pg_trigger t
       WHERE t.tgrelid = to_regclass('public.produto_conversao_fornecedor') AND NOT t.tgisinternal) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS FALHOU: produto_conversao_fornecedor sem os 2 gatilhos de append-only';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger t
                  WHERE t.tgrelid = to_regclass('public.nfe_recebimento_itens')
                    AND t.tgname = 'trg_nfe_recebimento_itens_guarda_conversao' AND t.tgenabled = 'O') THEN
    RAISE EXCEPTION 'POS FALHOU: guarda de conversão dos itens ausente ou desabilitada';
  END IF;
  IF (SELECT a.attnotnull FROM pg_attribute a
       WHERE a.attrelid = to_regclass('public.nfe_recebimento_itens') AND a.attname = 'quantidade_esperada') THEN
    RAISE EXCEPTION 'POS FALHOU: quantidade_esperada ainda NOT NULL — desconhecida não teria onde morar';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_constraint WHERE conname IN ('nfe_recebimento_itens_conversao_status_check',
               'nfe_recebimento_itens_conversao_coerente', 'nfe_recebimento_itens_conversao_id_fkey') AND NOT convalidated)
     OR (SELECT count(*) FROM pg_constraint WHERE conname IN ('nfe_recebimento_itens_conversao_status_check',
               'nfe_recebimento_itens_conversao_coerente', 'nfe_recebimento_itens_conversao_id_fkey')) IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'POS FALHOU: constraints de conversão dos itens ausentes ou NOT VALID';
  END IF;
  IF has_function_privilege('anon', 'public.recebimento_resolver_conversao(text, bigint, text, numeric, date, jsonb)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.recebimento_resolver_conversao(text, bigint, text, numeric, date, jsonb)', 'EXECUTE')
     OR has_table_privilege('authenticated', 'public.produto_conversao_fornecedor', 'INSERT')
     OR has_table_privilege('anon', 'public.produto_conversao_fornecedor', 'SELECT') THEN
    RAISE EXCEPTION 'POS FALHOU: privilégio aberto além do desenho';
  END IF;
  SELECT count(*) INTO v_n FROM public.produto_conversao_fornecedor WHERE origem = 'historico_omie' AND conta = 'OB';
  IF v_n IS DISTINCT FROM 100 THEN
    RAISE EXCEPTION 'POS FALHOU: semente com % regras, esperado 100', v_n;
  END IF;
  RAISE NOTICE 'conversao versionada OK: % regras semeadas', v_n;
END
$pos$;
