-- Recibo por conta do Novo Pedido — PR-A do 2.2 (Onda 3 da rodada 3).  [money-path]
--
-- Desenho aprovado (Lucas, 03/12/2026, "v3 e direto ao PR-A"): rascunho no servidor; a TENTATIVA por conta é
-- congelada antes de qualquer chamada externa; cada IncluirPedido/IncluirOS HTTP real vira um DESPACHO gravado
-- antes (commit próprio); o valor confirmado é o LIDO do ERP, confirmado na MESMA transação do write-back.
--
--   pedido_rascunho          a intenção (identidade durável; id = checkout_id de sales_orders / order_id da OS)
--   pedido_recibo_conta      a tentativa congelada por conta (linhas canônicas, marca r1, total pela F1)
--   pedido_recibo_despacho   uma linha por chamada externa (denominador)
--
-- Chave externa FIXA por (rascunho, conta), para sempre: PV = 'PV_'||sales_order_id; OS v2 = hash só do order_id
-- (reserva v1 já gravada em afiacao_os_envio mantém a chave original). Conteúdo novo entra como seq novo sob a
-- MESMA chave, e só depois de `sem_efeito` PROVADO (consulta pela chave com todos os despachos terminais + CAS).
-- Ordem de locks: advisory do rascunho (transação curta) → atp:checkout → SKUs ordenados → recibo → sales_orders.
-- sales_orders.checkout_id segue SEM FK (o vínculo é validado na RPC). Caminho antigo das edges intacto (PR-B
-- corta). Toda linha/total pelo dono da F1: public.valor_da_linha (20261203000000).
--
-- Aplicação: `bun run db:aplicar` (o executor fornece a transação — este arquivo NÃO leva BEGIN/COMMIT).
-- Prova: db/test-pedido-recibo-conta.sh (PG17, duas conexões com barreira, falsificação).

-- ════════════════════════════════════════════════════════════════════════════
-- 1. Funções puras de canonização (private)
-- ════════════════════════════════════════════════════════════════════════════
CREATE SCHEMA IF NOT EXISTS private;

-- Número de uma chave do JSON: number, ou string decimal com PONTO. Normalizado sem zeros à direita
-- (7.1200 ≡ 7.12). NULL só quando a chave está ausente/null; qualquer outra coisa ilegível LANÇA (inválido ≠ ausente).
CREATE OR REPLACE FUNCTION private.recibo_numero(p_v jsonb, p_campo text)
RETURNS numeric
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_t text;
  v_n numeric;
BEGIN
  IF p_v IS NULL OR jsonb_typeof(p_v) = 'null' THEN
    RETURN NULL;
  END IF;
  IF jsonb_typeof(p_v) = 'number' THEN
    v_t := p_v #>> '{}';
  ELSIF jsonb_typeof(p_v) = 'string' AND (p_v #>> '{}') ~ '^-?[0-9]{1,12}(\.[0-9]{1,10})?$' THEN
    v_t := p_v #>> '{}';
  ELSE
    RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: % ilegivel (%)', p_campo, p_v USING ERRCODE = '22023';
  END IF;
  v_n := v_t::numeric;
  IF v_n = 'NaN'::numeric OR abs(v_n) >= 1000000000 THEN
    RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: % fora da faixa (%)', p_campo, v_t USING ERRCODE = '22023';
  END IF;
  RETURN trim_scale(v_n);
END;
$$;

-- Uma linha canônica. PV (oben/colacor): codigo = SKU inteiro positivo, quantidade > 0, unitario > 0 obrigatório,
-- desconto ≥ 0, cor = o rótulo que vai ao obs_item do Omie ("Cor: …") ou null. OS (afiacao): codigo = serviço Omie ou
-- null (avulso, comparado pela descricao), unitario null = "a orçar" (ausente ≠ zero). `x` = campos que só montam o
-- payload (descrição, tingimento, ferramenta): congelados, fora da comparação e da marca.
CREATE OR REPLACE FUNCTION private.recibo_linha_canonica(p_account text, p_l jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_cod text;
  v_q numeric;
  v_u numeric;
  v_d numeric;
  v_cor text;
  v_desc text;
BEGIN
  IF p_l IS NULL OR jsonb_typeof(p_l) <> 'object' THEN
    RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: linha nao e objeto' USING ERRCODE = '22023';
  END IF;
  v_cod := NULLIF(btrim(p_l ->> 'codigo'), '');
  IF v_cod IS NOT NULL AND v_cod !~ '^[1-9][0-9]{0,17}$' THEN
    RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: codigo % nao e inteiro positivo', v_cod USING ERRCODE = '22023';
  END IF;
  v_q := private.recibo_numero(p_l -> 'quantidade', 'quantidade');
  v_u := private.recibo_numero(p_l -> 'unitario', 'unitario');
  v_d := COALESCE(private.recibo_numero(p_l -> 'desconto', 'desconto'), 0);
  v_cor := NULLIF(btrim(p_l ->> 'cor'), '');
  v_desc := NULLIF(btrim(p_l ->> 'descricao'), '');
  IF v_q IS NULL OR v_q <= 0 OR v_q > 1000000 THEN
    RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: quantidade %', v_q USING ERRCODE = '22023';
  END IF;
  IF v_d < 0 THEN
    RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: desconto negativo' USING ERRCODE = '22023';
  END IF;
  IF p_account IN ('oben', 'colacor') THEN
    IF v_cod IS NULL THEN
      RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: PV sem codigo de produto' USING ERRCODE = '22023';
    END IF;
    IF v_u IS NULL OR v_u <= 0 OR v_u > 10000000 THEN
      RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: PV com unitario ausente ou fora da faixa' USING ERRCODE = '22023';
    END IF;
    v_desc := NULL;            -- o PV compara pelo SKU; a descrição só monta o payload (vai em x)
  ELSIF p_account = 'afiacao' THEN
    IF v_u IS NOT NULL AND (v_u < 0 OR v_u > 10000000) THEN
      RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: OS com unitario fora da faixa' USING ERRCODE = '22023';
    END IF;
    IF v_cod IS NULL AND v_desc IS NULL THEN
      RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: servico avulso sem descricao' USING ERRCODE = '22023';
    END IF;
    IF v_cod IS NOT NULL THEN
      v_desc := NULL;          -- serviço cadastrado compara pelo código
    END IF;
    v_cor := NULL;
  ELSE
    RAISE EXCEPTION 'RECIBO_CONTA_INVALIDA: %', p_account USING ERRCODE = '22023';
  END IF;
  IF v_u IS NOT NULL AND v_d > v_q * v_u THEN
    RAISE EXCEPTION 'RECIBO_LINHA_INVALIDA: desconto maior que a linha' USING ERRCODE = '22023';
  END IF;
  RETURN jsonb_build_object(
    'codigo', v_cod,
    'descricao', v_desc,
    'quantidade', v_q,
    'unitario', v_u,
    'desconto', v_d,
    'cor', v_cor,
    'x', COALESCE(CASE WHEN jsonb_typeof(p_l -> 'x') = 'object' THEN p_l -> 'x' END, '{}'::jsonb));
END;
$$;

-- Array canônico: cada linha canonizada, ORDENADO pelo texto da linha (permutação confere; multiplicidade preservada).
CREATE OR REPLACE FUNCTION private.recibo_linhas_canonicas(p_account text, p_linhas jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v jsonb;
BEGIN
  IF p_linhas IS NULL OR jsonb_typeof(p_linhas) <> 'array' OR jsonb_array_length(p_linhas) = 0
     OR jsonb_array_length(p_linhas) > 500 THEN
    RAISE EXCEPTION 'RECIBO_LINHAS_INVALIDAS: precisa ser array com 1..500 linhas' USING ERRCODE = '22023';
  END IF;
  SELECT jsonb_agg(c ORDER BY (c - 'x')::text, c::text)
    INTO v
    FROM (SELECT private.recibo_linha_canonica(p_account, e) AS c FROM jsonb_array_elements(p_linhas) e) s;
  RETURN v;
END;
$$;

-- Chaves de comparação (multiconjunto): o que o ERP representa. `com_unitario=false` = OS "a orçar".
CREATE OR REPLACE FUNCTION private.recibo_chaves(p_canonicas jsonb, p_com_unitario boolean)
RETURNS text[]
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT COALESCE(array_agg(k ORDER BY k), '{}'::text[])
    FROM (SELECT CASE WHEN p_com_unitario THEN (e - 'x')::text
                      ELSE (e - 'x' - 'unitario')::text END AS k
            FROM jsonb_array_elements(p_canonicas) e) s
$$;

-- Marca versionada do conteúdo: linhas (sem x) + condições. Permutação-invariante (o array já vem ordenado).
CREATE OR REPLACE FUNCTION private.recibo_marca(p_canonicas jsonb, p_condicoes jsonb)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT 'r1:' || encode(sha256(convert_to(
           array_to_string(private.recibo_chaves(p_canonicas, true), E'\n') || E'\n|' || COALESCE(p_condicoes, '{}'::jsonb)::text,
           'UTF8')), 'hex')
$$;

-- Total pelo dono da F1: Σ valor_da_linha(q, u, desconto). Qualquer unitário desconhecido → NULL (nunca SUM que pula NULL).
CREATE OR REPLACE FUNCTION private.recibo_total(p_canonicas jsonb)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN bool_and(jsonb_typeof(e -> 'unitario') = 'number')
              THEN sum(public.valor_da_linha((e ->> 'quantidade')::numeric, (e ->> 'unitario')::numeric,
                                             (e ->> 'desconto')::numeric))
         END
    FROM jsonb_array_elements(p_canonicas) e
$$;

-- Chave da OS v2: fixa por order_id (sem assinatura de conteúdo). Espelho TS: omie-sync/recibo-os.ts (chaveOsV2).
CREATE OR REPLACE FUNCTION private.recibo_chave_os_v2(p_order_id uuid)
RETURNS text
LANGUAGE sql
IMMUTABLE
STRICT
SET search_path = ''
AS $$
  SELECT 'OS_' || left(encode(sha256(convert_to('v2|' || lower(p_order_id::text), 'UTF8')), 'hex'), 22)
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. Tabelas
-- ════════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS public.pedido_rascunho (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  vendedor_id        uuid NOT NULL,
  titular_user_id    uuid NOT NULL,
  cliente_oben       bigint CHECK (cliente_oben IS NULL OR cliente_oben > 0),
  cliente_colacor    bigint CHECK (cliente_colacor IS NULL OR cliente_colacor > 0),
  cliente_colacor_sc bigint CHECK (cliente_colacor_sc IS NULL OR cliente_colacor_sc > 0),
  contas_pretendidas text[] CHECK (contas_pretendidas IS NULL OR (
                       cardinality(contas_pretendidas) BETWEEN 1 AND 3
                       AND contas_pretendidas <@ ARRAY['oben', 'colacor', 'afiacao']::text[])),
  estado             text NOT NULL DEFAULT 'aberto' CHECK (estado IN ('aberto', 'encerrado', 'descartado')),
  chave_comando      text CHECK (chave_comando IS NULL OR length(chave_comando) BETWEEN 8 AND 120),
  criado_em          timestamptz NOT NULL DEFAULT clock_timestamp(),
  encerrado_em       timestamptz,
  CONSTRAINT pedido_rascunho_encerrado_coerente CHECK ((estado = 'aberto') = (encerrado_em IS NULL))
);
CREATE UNIQUE INDEX IF NOT EXISTS pedido_rascunho_comando_uniq
  ON public.pedido_rascunho (vendedor_id, chave_comando) WHERE chave_comando IS NOT NULL;
CREATE INDEX IF NOT EXISTS pedido_rascunho_vendedor_titular_idx
  ON public.pedido_rascunho (vendedor_id, titular_user_id, estado);

CREATE TABLE IF NOT EXISTS public.pedido_recibo_conta (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  rascunho_id      uuid NOT NULL REFERENCES public.pedido_rascunho(id),
  account          text NOT NULL CHECK (account IN ('oben', 'colacor', 'afiacao')),
  seq              integer NOT NULL CHECK (seq >= 1),
  chave_externa    text NOT NULL,
  sales_order_id   uuid,
  os_order_id      uuid,
  cliente_conta    bigint NOT NULL CHECK (cliente_conta > 0),
  linhas           jsonb NOT NULL CHECK (jsonb_typeof(linhas) = 'array' AND jsonb_array_length(linhas) > 0),
  condicoes        jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(condicoes) = 'object'),
  marca            text NOT NULL CHECK (marca ~ '^r1:[0-9a-f]{64}$'),
  total_enviado    numeric(14,2),
  total_completo   boolean NOT NULL,
  estado           text NOT NULL DEFAULT 'aberta'
                     CHECK (estado IN ('aberta', 'despachada', 'confirmada', 'divergente', 'sem_efeito')),
  versao           integer NOT NULL DEFAULT 1 CHECK (versao >= 1),
  erp_id           bigint CHECK (erp_id IS NULL OR erp_id > 0),
  erp_numero       text,
  valor_observado  numeric(14,2),
  prova            jsonb,
  resolvida_por    text,
  confirmada_em    timestamptz,
  criado_em        timestamptz NOT NULL DEFAULT clock_timestamp(),
  atualizado_em    timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT pedido_recibo_conta_seq_uniq UNIQUE (rascunho_id, account, seq),
  CONSTRAINT pedido_recibo_conta_vinculo CHECK (
    (account IN ('oben', 'colacor') AND sales_order_id IS NOT NULL AND os_order_id IS NULL
       AND chave_externa = 'PV_' || sales_order_id::text)
    OR (account = 'afiacao' AND os_order_id IS NOT NULL AND sales_order_id IS NULL
       AND chave_externa ~ '^OS_[0-9a-f]{22}$')),
  CONSTRAINT pedido_recibo_conta_total CHECK (
    (total_completo IS TRUE AND total_enviado IS NOT NULL)
    OR (total_completo IS FALSE AND total_enviado IS NULL)),
  CONSTRAINT pedido_recibo_conta_faixa CHECK (
    (total_enviado IS NULL OR (total_enviado <> 'NaN' AND total_enviado >= 0 AND total_enviado < 1000000000))
    AND (valor_observado IS NULL OR (valor_observado <> 'NaN' AND valor_observado >= 0 AND valor_observado < 1000000000))),
  CONSTRAINT pedido_recibo_conta_confirmada CHECK (
    estado <> 'confirmada' OR (
      total_completo IS TRUE AND total_enviado IS NOT NULL AND valor_observado IS NOT NULL
      AND valor_observado = total_enviado AND erp_id IS NOT NULL AND prova IS NOT NULL
      AND confirmada_em IS NOT NULL)),
  CONSTRAINT pedido_recibo_conta_divergente CHECK (
    estado <> 'divergente' OR (erp_id IS NOT NULL AND prova IS NOT NULL))
);
-- Um documento ocupado por (rascunho, conta): divergente e confirmada também ocupam. 2ª tentativa = 23505.
CREATE UNIQUE INDEX IF NOT EXISTS pedido_recibo_conta_ocupante_uniq
  ON public.pedido_recibo_conta (rascunho_id, account) WHERE estado <> 'sem_efeito';
CREATE INDEX IF NOT EXISTS pedido_recibo_conta_sales_order_idx
  ON public.pedido_recibo_conta (sales_order_id) WHERE sales_order_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.pedido_recibo_despacho (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  recibo_id      uuid NOT NULL REFERENCES public.pedido_recibo_conta(id),
  despachado_em  timestamptz NOT NULL DEFAULT clock_timestamp(),
  concluido_em   timestamptz,
  desfecho       text CHECK (desfecho IN ('criado', 'duplicidade', 'erro_transporte', 'recusado')),
  CONSTRAINT pedido_recibo_despacho_coerente CHECK ((concluido_em IS NULL) = (desfecho IS NULL))
);
CREATE INDEX IF NOT EXISTS pedido_recibo_despacho_recibo_idx ON public.pedido_recibo_despacho (recibo_id);

-- ════════════════════════════════════════════════════════════════════════════
-- 3. Invariantes na TABELA (o próximo writer não reabre o buraco)
-- ════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION private.pedido_rascunho_guarda()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER   -- a invariante vale para QUALQUER writer (inclusive service_role direto)
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.vendedor_id IS DISTINCT FROM OLD.vendedor_id
     OR NEW.titular_user_id IS DISTINCT FROM OLD.titular_user_id
     OR NEW.chave_comando IS DISTINCT FROM OLD.chave_comando OR NEW.criado_em IS DISTINCT FROM OLD.criado_em
     OR (OLD.cliente_oben IS NOT NULL AND NEW.cliente_oben IS DISTINCT FROM OLD.cliente_oben)
     OR (OLD.cliente_colacor IS NOT NULL AND NEW.cliente_colacor IS DISTINCT FROM OLD.cliente_colacor)
     OR (OLD.cliente_colacor_sc IS NOT NULL AND NEW.cliente_colacor_sc IS DISTINCT FROM OLD.cliente_colacor_sc)
     OR (OLD.contas_pretendidas IS NOT NULL AND NEW.contas_pretendidas IS DISTINCT FROM OLD.contas_pretendidas) THEN
    RAISE EXCEPTION 'RASCUNHO_CONGELADO: identidade, cliente da conta e contas pretendidas nao mudam depois de gravados'
      USING ERRCODE = '23514';
  END IF;
  IF OLD.estado <> 'aberto' AND NEW.estado IS DISTINCT FROM OLD.estado THEN
    RAISE EXCEPTION 'RASCUNHO_TERMINAL: % nao muda de estado', OLD.estado USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_pedido_rascunho_guarda ON public.pedido_rascunho;
CREATE TRIGGER trg_pedido_rascunho_guarda
  BEFORE UPDATE ON public.pedido_rascunho
  FOR EACH ROW EXECUTE FUNCTION private.pedido_rascunho_guarda();

CREATE OR REPLACE FUNCTION private.pedido_recibo_conta_guarda()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER   -- a invariante vale para QUALQUER writer (inclusive service_role direto)
SET search_path = public, pg_temp
AS $$
DECLARE
  v_r public.pedido_rascunho%ROWTYPE;
  v_cli bigint;
  v_can jsonb;
  v_tot numeric;
BEGIN
  IF TG_OP = 'INSERT' THEN
    -- Desligado (até o PR-B), recibo não nasce por writer algum — nem por INSERT direto da service_role.
    IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
      RAISE EXCEPTION 'RECIBO_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
    END IF;
    IF NEW.estado <> 'aberta' OR NEW.erp_id IS NOT NULL OR NEW.valor_observado IS NOT NULL OR NEW.prova IS NOT NULL
       OR NEW.versao <> 1 THEN
      RAISE EXCEPTION 'RECIBO_NASCE_ABERTO: tentativa nasce aberta, sem ERP' USING ERRCODE = '23514';
    END IF;
    -- O conteúdo gravado é o canônico, a marca e o total são os da F1 (nenhum writer grava outra coisa).
    v_can := private.recibo_linhas_canonicas(NEW.account, NEW.linhas);
    IF v_can IS DISTINCT FROM NEW.linhas OR NEW.marca IS DISTINCT FROM private.recibo_marca(v_can, NEW.condicoes) THEN
      RAISE EXCEPTION 'RECIBO_CONTEUDO_NAO_CANONICO: linhas/marca nao sao as canonicas' USING ERRCODE = '23514';
    END IF;
    v_tot := private.recibo_total(v_can);
    IF NEW.total_enviado IS DISTINCT FROM v_tot OR NEW.total_completo IS DISTINCT FROM (v_tot IS NOT NULL) THEN
      RAISE EXCEPTION 'RECIBO_TOTAL_FORA_DA_F1: total % <> soma das linhas %', NEW.total_enviado, v_tot
        USING ERRCODE = '23514';
    END IF;
    SELECT * INTO v_r FROM public.pedido_rascunho WHERE id = NEW.rascunho_id;
    v_cli := CASE NEW.account WHEN 'oben' THEN v_r.cliente_oben WHEN 'colacor' THEN v_r.cliente_colacor
                              ELSE v_r.cliente_colacor_sc END;
    IF v_cli IS DISTINCT FROM NEW.cliente_conta THEN
      RAISE EXCEPTION 'RECIBO_CLIENTE_DIVERGE: cliente da tentativa % <> cliente do rascunho %', NEW.cliente_conta, v_cli
        USING ERRCODE = '23514';
    END IF;
    IF v_r.contas_pretendidas IS NULL OR NOT (NEW.account = ANY (v_r.contas_pretendidas)) THEN
      RAISE EXCEPTION 'RECIBO_CONTA_NAO_PRETENDIDA: % fora das contas do rascunho', NEW.account USING ERRCODE = '23514';
    END IF;
    -- Uma chave externa por (rascunho, conta), para sempre.
    IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                WHERE o.rascunho_id = NEW.rascunho_id AND o.account = NEW.account
                  AND (o.chave_externa <> NEW.chave_externa
                       OR o.sales_order_id IS DISTINCT FROM NEW.sales_order_id
                       OR o.os_order_id IS DISTINCT FROM NEW.os_order_id)) THEN
      RAISE EXCEPTION 'RECIBO_CHAVE_FIXA: a chave externa e o vinculo de (rascunho, conta) nao mudam entre tentativas'
        USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.rascunho_id IS DISTINCT FROM OLD.rascunho_id
     OR NEW.account IS DISTINCT FROM OLD.account OR NEW.seq IS DISTINCT FROM OLD.seq
     OR NEW.chave_externa IS DISTINCT FROM OLD.chave_externa OR NEW.sales_order_id IS DISTINCT FROM OLD.sales_order_id
     OR NEW.os_order_id IS DISTINCT FROM OLD.os_order_id OR NEW.cliente_conta IS DISTINCT FROM OLD.cliente_conta
     OR NEW.linhas IS DISTINCT FROM OLD.linhas OR NEW.condicoes IS DISTINCT FROM OLD.condicoes
     OR NEW.marca IS DISTINCT FROM OLD.marca OR NEW.total_enviado IS DISTINCT FROM OLD.total_enviado
     OR NEW.total_completo IS DISTINCT FROM OLD.total_completo OR NEW.criado_em IS DISTINCT FROM OLD.criado_em THEN
    RAISE EXCEPTION 'RECIBO_CONGELADO: o conteudo da tentativa e congelado desde a abertura' USING ERRCODE = '23514';
  END IF;
  IF OLD.estado IN ('confirmada', 'divergente', 'sem_efeito') THEN
    RAISE EXCEPTION 'RECIBO_TERMINAL: tentativa % nao muda mais', OLD.estado USING ERRCODE = '23514';
  END IF;
  IF OLD.erp_id IS NOT NULL AND NEW.erp_id IS DISTINCT FROM OLD.erp_id THEN
    RAISE EXCEPTION 'RECIBO_PID_TARDIO: documento % ja vinculado; % nao sobrescreve', OLD.erp_id, NEW.erp_id
      USING ERRCODE = '23514';
  END IF;
  IF NEW.estado = 'aberta' AND OLD.estado <> 'aberta' THEN
    RAISE EXCEPTION 'RECIBO_TRANSICAO: despachada nao volta a aberta' USING ERRCODE = '23514';
  END IF;
  IF NEW.estado IN ('confirmada', 'divergente', 'sem_efeito') AND auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RECIBO_RESOLUCAO_SO_SERVICO: % so pelo edge (service_role)', NEW.estado USING ERRCODE = '42501';
  END IF;
  IF NEW.versao <> OLD.versao + 1 THEN
    RAISE EXCEPTION 'RECIBO_VERSAO: toda mudanca avanca a versao em 1 (CAS)' USING ERRCODE = '23514';
  END IF;
  NEW.atualizado_em := clock_timestamp();
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_pedido_recibo_conta_guarda ON public.pedido_recibo_conta;
CREATE TRIGGER trg_pedido_recibo_conta_guarda
  BEFORE INSERT OR UPDATE ON public.pedido_recibo_conta
  FOR EACH ROW EXECUTE FUNCTION private.pedido_recibo_conta_guarda();

CREATE OR REPLACE FUNCTION private.pedido_recibo_despacho_guarda()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER   -- a invariante vale para QUALQUER writer (inclusive service_role direto)
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.concluido_em IS NOT NULL THEN
      RAISE EXCEPTION 'DESPACHO_NASCE_EM_VOO: o despacho e gravado ANTES da chamada' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.pedido_recibo_conta r
                    WHERE r.id = NEW.recibo_id AND r.estado IN ('aberta', 'despachada')) THEN
      RAISE EXCEPTION 'DESPACHO_RECIBO_TERMINAL: tentativa resolvida nao despacha' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.recibo_id IS DISTINCT FROM OLD.recibo_id
     OR NEW.despachado_em IS DISTINCT FROM OLD.despachado_em OR OLD.concluido_em IS NOT NULL THEN
    RAISE EXCEPTION 'DESPACHO_CONGELADO: despacho concluido nao muda' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_pedido_recibo_despacho_guarda ON public.pedido_recibo_despacho;
CREATE TRIGGER trg_pedido_recibo_despacho_guarda
  BEFORE INSERT OR UPDATE ON public.pedido_recibo_despacho
  FOR EACH ROW EXECUTE FUNCTION private.pedido_recibo_despacho_guarda();

-- RLS + ACL: escrita SÓ pelas RPCs SECURITY DEFINER; staff lê (diagnóstico); service_role escreve.
ALTER TABLE public.pedido_rascunho ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pedido_recibo_conta ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.pedido_recibo_despacho ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pedido_rascunho, public.pedido_recibo_conta, public.pedido_recibo_despacho
  FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.pedido_rascunho, public.pedido_recibo_conta, public.pedido_recibo_despacho TO authenticated;
GRANT ALL ON public.pedido_rascunho, public.pedido_recibo_conta, public.pedido_recibo_despacho TO service_role;

DROP POLICY IF EXISTS "pedido_rascunho_select_staff" ON public.pedido_rascunho;
CREATE POLICY "pedido_rascunho_select_staff" ON public.pedido_rascunho FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = auth.uid()
                   AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role)));
DROP POLICY IF EXISTS "pedido_recibo_conta_select_staff" ON public.pedido_recibo_conta;
CREATE POLICY "pedido_recibo_conta_select_staff" ON public.pedido_recibo_conta FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = auth.uid()
                   AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role)));
DROP POLICY IF EXISTS "pedido_recibo_despacho_select_staff" ON public.pedido_recibo_despacho;
CREATE POLICY "pedido_recibo_despacho_select_staff" ON public.pedido_recibo_despacho FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = auth.uid()
                   AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role)));

-- ════════════════════════════════════════════════════════════════════════════
-- 4. RPCs
-- ════════════════════════════════════════════════════════════════════════════

-- Abre ou retoma o rascunho do (vendedor, titular). Advisory lock: FOR UPDATE sobre busca vazia não serializa a 1ª
-- criação. Encerrado sem id = escolha explícita (nunca adota nem cria sozinho); >1 aberto = indeterminado.
CREATE OR REPLACE FUNCTION public.abrir_ou_retomar_rascunho(
  p_titular uuid,
  p_novo boolean DEFAULT false,
  p_rascunho_id uuid DEFAULT NULL,
  p_chave_comando text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_vend uuid := auth.uid();
  v_r public.pedido_rascunho%ROWTYPE;
  v_ids uuid[];
  v_id uuid;
BEGIN
  IF NOT private.cap_pedido_escrever(v_vend) THEN
    RAISE EXCEPTION 'RASCUNHO_ACESSO: requer quem escreve pedido' USING ERRCODE = '42501';
  END IF;
  IF p_titular IS NULL THEN
    RAISE EXCEPTION 'RASCUNHO_ARGS: titular obrigatorio (cliente confirmado)' USING ERRCODE = '22023';
  END IF;
  IF COALESCE(p_novo, false) AND (p_rascunho_id IS NOT NULL OR p_chave_comando IS NULL
                                  OR length(p_chave_comando) NOT BETWEEN 8 AND 120) THEN
    RAISE EXCEPTION 'RASCUNHO_ARGS: novo pedido exige chave do comando (8..120) e nenhum id' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_vend::text || ':' || p_titular::text, 0));

  IF p_rascunho_id IS NOT NULL THEN
    SELECT * INTO v_r FROM public.pedido_rascunho WHERE id = p_rascunho_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'RASCUNHO_AUSENTE: %', p_rascunho_id USING ERRCODE = 'P0002';
    END IF;
    IF v_r.vendedor_id <> v_vend OR v_r.titular_user_id <> p_titular THEN
      RAISE EXCEPTION 'RASCUNHO_CONFLITO_CLIENTE: o rascunho e de outro vendedor ou cliente' USING ERRCODE = '42501';
    END IF;
    RETURN jsonb_build_object('decisao', 'retomado', 'rascunho_id', v_r.id, 'estado', v_r.estado);
  END IF;

  IF COALESCE(p_novo, false) THEN
    SELECT * INTO v_r FROM public.pedido_rascunho WHERE vendedor_id = v_vend AND chave_comando = p_chave_comando;
    IF FOUND THEN
      IF v_r.titular_user_id <> p_titular THEN
        RAISE EXCEPTION 'RASCUNHO_CONFLITO_CLIENTE: chave do comando ja usada para outro cliente' USING ERRCODE = '42501';
      END IF;
      RETURN jsonb_build_object('decisao', 'criado', 'rascunho_id', v_r.id, 'estado', v_r.estado);
    END IF;
    INSERT INTO public.pedido_rascunho (vendedor_id, titular_user_id, chave_comando)
      VALUES (v_vend, p_titular, p_chave_comando) RETURNING id INTO v_id;
    RETURN jsonb_build_object('decisao', 'criado', 'rascunho_id', v_id, 'estado', 'aberto');
  END IF;

  SELECT array_agg(id ORDER BY criado_em DESC, id) INTO v_ids
    FROM public.pedido_rascunho
   WHERE vendedor_id = v_vend AND titular_user_id = p_titular AND estado = 'aberto';
  IF cardinality(v_ids) = 1 THEN
    RETURN jsonb_build_object('decisao', 'adotado', 'rascunho_id', v_ids[1], 'estado', 'aberto');
  ELSIF cardinality(v_ids) > 1 THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'rascunho_id', NULL, 'candidatos', to_jsonb(v_ids));
  END IF;

  SELECT array_agg(id ORDER BY encerrado_em DESC, id) INTO v_ids
    FROM (SELECT id, encerrado_em FROM public.pedido_rascunho
           WHERE vendedor_id = v_vend AND titular_user_id = p_titular AND estado = 'encerrado'
           ORDER BY encerrado_em DESC, id LIMIT 5) e;
  IF cardinality(v_ids) > 0 THEN
    RETURN jsonb_build_object('decisao', 'escolha_explicita', 'rascunho_id', NULL, 'candidatos', to_jsonb(v_ids));
  END IF;

  INSERT INTO public.pedido_rascunho (vendedor_id, titular_user_id)
    VALUES (v_vend, p_titular) RETURNING id INTO v_id;
  RETURN jsonb_build_object('decisao', 'criado', 'rascunho_id', v_id, 'estado', 'aberto');
END;
$$;

-- Decisão antes de enviar UMA conta. Congela a tentativa (recibo) quando é para enviar.
-- enviar | reenviar_mesma | resolver_antes | ja_enviado | ja_enviado_diverge | conflito_cliente | indeterminado
-- Caminho por recibo DESLIGADO até o PR-B (2.2): a edição de PV divergente, o cancelamento observado sob lock e a
-- cobertura da reserva na recuperação nascem lá, com a trava de impressão do front. Desligado, nenhum recibo nasce
-- (preparar_envio) e a edge não despacha por recibo (recibo_para_envio) — o envio legado segue intocado. O PR-B
-- recria esta função devolvendo true.
CREATE OR REPLACE FUNCTION private.recibo_por_conta_habilitado()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$ SELECT false $$;
REVOKE ALL ON FUNCTION private.recibo_por_conta_habilitado() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.preparar_envio(
  p_rascunho_id uuid,
  p_account text,
  p_contas text[],
  p_linhas jsonb,
  p_sales_order_id uuid DEFAULT NULL,
  p_condicoes jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_service boolean := auth.role() IS NOT DISTINCT FROM 'service_role';
  v_r public.pedido_rascunho%ROWTYPE;
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_contas text[];
  v_can jsonb;
  v_marca text;
  v_tot numeric;
  v_cli bigint;
  v_cli_r bigint;
  v_cli_res bigint;
  v_chave text;
  v_os uuid;
  v_seq integer;
  v_id uuid;
  v_ndesp integer;
  v_decisao text;
BEGIN
  IF NOT v_service AND NOT private.cap_pedido_escrever(auth.uid()) THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ACESSO: requer quem escreve pedido' USING ERRCODE = '42501';
  END IF;
  IF NOT private.recibo_por_conta_habilitado() THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  IF p_rascunho_id IS NULL OR p_account IS NULL OR p_account NOT IN ('oben', 'colacor', 'afiacao') THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: rascunho e conta (oben|colacor|afiacao) obrigatorios' USING ERRCODE = '22023';
  END IF;
  SELECT array_agg(DISTINCT c ORDER BY c) INTO v_contas FROM unnest(p_contas) c;
  IF v_contas IS NULL OR NOT (v_contas <@ ARRAY['oben', 'colacor', 'afiacao']::text[])
     OR cardinality(v_contas) <> cardinality(p_contas) OR NOT (p_account = ANY (v_contas)) THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: contas pretendidas invalidas ou sem a conta enviada' USING ERRCODE = '22023';
  END IF;
  IF p_condicoes IS NULL OR jsonb_typeof(p_condicoes) <> 'object' THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: condicoes precisa ser objeto' USING ERRCODE = '22023';
  END IF;
  v_can := private.recibo_linhas_canonicas(p_account, p_linhas);   -- 22023 em linha inválida
  v_marca := private.recibo_marca(v_can, p_condicoes);
  v_tot := private.recibo_total(v_can);

  -- 1º lock: o advisory do rascunho (serializa preparar_envio do mesmo rascunho entre abas).
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_rascunho_id::text, 0));
  SELECT * INTO v_r FROM public.pedido_rascunho WHERE id = p_rascunho_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_RASCUNHO_AUSENTE: %', p_rascunho_id USING ERRCODE = 'P0002';
  END IF;
  IF NOT v_service AND v_r.vendedor_id <> auth.uid() THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ACESSO: rascunho de outro vendedor' USING ERRCODE = '42501';
  END IF;

  -- Cliente da conta pelo vínculo CANÔNICO do titular (Afiação = colacor_sc). Sem vínculo positivo = indeterminado.
  SELECT m.omie_codigo_cliente INTO v_cli
    FROM public.omie_customer_account_map m
   WHERE m.user_id = v_r.titular_user_id
     AND m.account = CASE p_account WHEN 'afiacao' THEN 'colacor_sc' ELSE p_account END;
  IF v_cli IS NULL OR v_cli <= 0 THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'sem_vinculo_cliente', 'account', p_account);
  END IF;
  v_cli_r := CASE p_account WHEN 'oben' THEN v_r.cliente_oben WHEN 'colacor' THEN v_r.cliente_colacor
                            ELSE v_r.cliente_colacor_sc END;
  IF v_cli_r IS NOT NULL AND v_cli_r <> v_cli THEN
    RETURN jsonb_build_object('decisao', 'conflito_cliente', 'motivo', 'cliente_da_conta_mudou', 'account', p_account);
  END IF;
  IF v_r.contas_pretendidas IS NOT NULL AND v_r.contas_pretendidas IS DISTINCT FROM v_contas THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'contas_mudaram', 'account', p_account);
  END IF;

  -- Vínculo do documento: PV pela linha de sales_orders DESTE rascunho e conta; OS pelo próprio rascunho.
  IF p_account IN ('oben', 'colacor') THEN
    IF p_sales_order_id IS NULL OR NOT EXISTS (
         SELECT 1 FROM public.sales_orders so
          WHERE so.id = p_sales_order_id AND so.checkout_id = p_rascunho_id AND so.account = p_account
            AND so.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'PREPARAR_ENVIO_VINCULO: pedido % nao e deste rascunho e conta', p_sales_order_id
        USING ERRCODE = '22023';
    END IF;
    v_chave := 'PV_' || p_sales_order_id::text;
  ELSE
    IF p_sales_order_id IS NOT NULL THEN
      RAISE EXCEPTION 'PREPARAR_ENVIO_VINCULO: OS nao leva sales_order' USING ERRCODE = '22023';
    END IF;
    v_os := p_rascunho_id;
    -- Cria ou ADOTA a reserva na MESMA transação que congela o recibo: só ler deixaria o legado inserir a v1 entre o
    -- preparo e o despacho, e o recibo nasceria com uma chave que o despacho recusa. Reserva v1 já gravada mantém a
    -- chave original (não se troca chave com possibilidade de efeito).
    INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, assinatura, omie_codigo_cliente)
      VALUES (v_os, private.recibo_chave_os_v2(v_os), 'recibo:preparo', v_cli)
      ON CONFLICT (order_id) DO NOTHING;
    SELECT e.chave_integracao, e.omie_codigo_cliente INTO v_chave, v_cli_res
      FROM public.afiacao_os_envio e WHERE e.order_id = v_os FOR UPDATE;
    IF v_cli_res IS DISTINCT FROM v_cli THEN
      RETURN jsonb_build_object('decisao', 'conflito_cliente', 'motivo', 'reserva_os_de_outro_cliente', 'account', p_account);
    END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
              WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account
                AND (o.chave_externa <> v_chave OR o.sales_order_id IS DISTINCT FROM p_sales_order_id)) THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'vinculo_mudou', 'account', p_account);
  END IF;

  -- Ocupante (sob lock de linha).
  SELECT * INTO v_o FROM public.pedido_recibo_conta o
   WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account AND o.estado <> 'sem_efeito'
   FOR UPDATE;
  IF FOUND THEN
    SELECT count(*) INTO v_ndesp FROM public.pedido_recibo_despacho d WHERE d.recibo_id = v_o.id;
    v_decisao := CASE
      WHEN v_o.estado = 'confirmada' AND v_o.marca = v_marca THEN 'ja_enviado'
      WHEN v_o.estado IN ('confirmada', 'divergente') THEN 'ja_enviado_diverge'
      WHEN v_o.marca <> v_marca THEN 'resolver_antes'
      WHEN v_ndesp = 0 THEN 'enviar'
      ELSE 'reenviar_mesma' END;
    RETURN jsonb_build_object(
      'decisao', v_decisao, 'account', p_account, 'recibo_id', v_o.id, 'seq', v_o.seq, 'estado', v_o.estado,
      'versao', v_o.versao, 'chave_externa', v_o.chave_externa, 'marca', v_o.marca, 'total_enviado', v_o.total_enviado,
      'total_completo', v_o.total_completo, 'erp_numero', v_o.erp_numero, 'valor_observado', v_o.valor_observado,
      'despachos', v_ndesp);
  END IF;

  IF v_r.estado <> 'aberto' THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'rascunho_' || v_r.estado, 'account', p_account);
  END IF;

  -- 1ª tentativa desta conta (ou nova depois de sem_efeito provado): grava cliente e contas, congela a tentativa.
  UPDATE public.pedido_rascunho
     SET cliente_oben = CASE WHEN p_account = 'oben' THEN COALESCE(cliente_oben, v_cli) ELSE cliente_oben END,
         cliente_colacor = CASE WHEN p_account = 'colacor' THEN COALESCE(cliente_colacor, v_cli) ELSE cliente_colacor END,
         cliente_colacor_sc = CASE WHEN p_account = 'afiacao' THEN COALESCE(cliente_colacor_sc, v_cli) ELSE cliente_colacor_sc END,
         contas_pretendidas = COALESCE(contas_pretendidas, v_contas)
   WHERE id = p_rascunho_id;
  SELECT COALESCE(max(o.seq), 0) + 1 INTO v_seq
    FROM public.pedido_recibo_conta o WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account;
  INSERT INTO public.pedido_recibo_conta
    (rascunho_id, account, seq, chave_externa, sales_order_id, os_order_id, cliente_conta, linhas, condicoes, marca,
     total_enviado, total_completo)
  VALUES
    (p_rascunho_id, p_account, v_seq, v_chave, p_sales_order_id, v_os, v_cli, v_can, p_condicoes, v_marca,
     v_tot, v_tot IS NOT NULL)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object(
    'decisao', 'enviar', 'account', p_account, 'recibo_id', v_id, 'seq', v_seq, 'estado', 'aberta', 'versao', 1,
    'chave_externa', v_chave, 'marca', v_marca, 'total_enviado', v_tot, 'total_completo', v_tot IS NOT NULL,
    'despachos', 0);
END;
$$;

-- Despacho: gravado ANTES de cada IncluirPedido/IncluirOS HTTP real, em transação própria (o PostgREST comita).
-- OS: garante a reserva em afiacao_os_envio com a chave DO RECIBO (a mesma linha que o caminho antigo usaria).
CREATE OR REPLACE FUNCTION public.registrar_despacho(p_recibo_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_res record;
  v_id uuid;
  v_n integer;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_DESPACHO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL THEN
    RAISE EXCEPTION 'REGISTRAR_DESPACHO_ARGS: recibo obrigatorio' USING ERRCODE = '22023';
  END IF;
  -- OS: a reserva ANTES do recibo, a mesma ordem do preparar_envio e do confirmar_recibo (reserva → recibo). Na
  -- ordem oposta, preparo/confirmação e despacho simultâneos travam um ao outro (40P01). Sem advisory do rascunho:
  -- o despacho segue livre enquanto uma confirmação espera o ATP.
  PERFORM 1 FROM public.afiacao_os_envio e JOIN public.pedido_recibo_conta o ON o.os_order_id = e.order_id
   WHERE o.id = p_recibo_id FOR UPDATE OF e;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'REGISTRAR_DESPACHO_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  IF v_o.estado NOT IN ('aberta', 'despachada') THEN
    RAISE EXCEPTION 'REGISTRAR_DESPACHO_TERMINAL: tentativa % nao despacha', v_o.estado USING ERRCODE = '55000';
  END IF;
  IF v_o.account = 'afiacao' THEN
    INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, assinatura, omie_codigo_cliente)
      VALUES (v_o.os_order_id, v_o.chave_externa, 'recibo:' || v_o.marca, v_o.cliente_conta)
      ON CONFLICT (order_id) DO NOTHING;
    SELECT e.chave_integracao, e.omie_codigo_cliente INTO v_res
      FROM public.afiacao_os_envio e WHERE e.order_id = v_o.os_order_id;
    IF v_res.chave_integracao IS DISTINCT FROM v_o.chave_externa
       OR v_res.omie_codigo_cliente IS DISTINCT FROM v_o.cliente_conta THEN
      RAISE EXCEPTION 'REGISTRAR_DESPACHO_RESERVA_OS: a reserva da OS tem outra chave ou cliente' USING ERRCODE = '23514';
    END IF;
    -- Renova a janela: o IncluirOS deste despacho está em voo (o reenvio legado não reabre reserva "recente").
    UPDATE public.afiacao_os_envio SET reservado_em = now()
     WHERE order_id = v_o.os_order_id AND omie_codigo_os IS NULL;
  END IF;
  IF v_o.estado = 'aberta' THEN
    UPDATE public.pedido_recibo_conta SET estado = 'despachada', versao = versao + 1 WHERE id = p_recibo_id;
  END IF;
  INSERT INTO public.pedido_recibo_despacho (recibo_id) VALUES (p_recibo_id) RETURNING id INTO v_id;
  SELECT count(*) INTO v_n FROM public.pedido_recibo_despacho WHERE recibo_id = p_recibo_id;
  RETURN jsonb_build_object('despacho_id', v_id, 'chave_externa', v_o.chave_externa, 'despachos', v_n);
END;
$$;

-- A chave da reserva da OS é a do recibo enquanto houver QUALQUER recibo da OS (inclusive sem_efeito: a 1ª OS pode
-- aparecer no ERP depois): a reabertura do caminho legado (carrinho mudou → chave v1 nova) trocaria a chave com um
-- IncluirOS do recibo possivelmente efetivado = 2 OS no ERP. Recusa (23514): o legado lança.
CREATE OR REPLACE FUNCTION private.afiacao_os_envio_chave_do_recibo()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.chave_integracao IS DISTINCT FROM OLD.chave_integracao
     AND EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = OLD.order_id) THEN
    RAISE EXCEPTION 'AFIACAO_OS_ENVIO_CHAVE_DO_RECIBO: a OS % tem recibo — a chave % nao muda', OLD.order_id, OLD.chave_integracao
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.afiacao_os_envio_chave_do_recibo() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS afiacao_os_envio_chave_do_recibo ON public.afiacao_os_envio;
CREATE TRIGGER afiacao_os_envio_chave_do_recibo
  BEFORE UPDATE OF chave_integracao ON public.afiacao_os_envio
  FOR EACH ROW EXECUTE FUNCTION private.afiacao_os_envio_chave_do_recibo();

-- Fecha um despacho sem confirmação: transporte/recusa (nada que se saiba) ou duplicidade (o documento EXISTE, a leitura
-- falhou — e então o resolver nunca o lê como ausência). Idempotente: concluído não muda. Fecha SOB o lock do recibo
-- e avança a versão dele: uma consulta (EOF) feita com o despacho ainda em voo nunca passa no CAS do resolver.
CREATE OR REPLACE FUNCTION public.concluir_despacho(p_despacho_id uuid, p_desfecho text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_n integer;
  v_rec uuid;
  v_estado text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CONCLUIR_DESPACHO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_despacho_id IS NULL OR p_desfecho IS NULL OR p_desfecho NOT IN ('erro_transporte', 'recusado', 'duplicidade') THEN
    RAISE EXCEPTION 'CONCLUIR_DESPACHO_ARGS: desfecho erro_transporte|recusado|duplicidade' USING ERRCODE = '22023';
  END IF;
  SELECT d.recibo_id INTO v_rec FROM public.pedido_recibo_despacho d WHERE d.id = p_despacho_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CONCLUIR_DESPACHO_AUSENTE: %', p_despacho_id USING ERRCODE = 'P0002';
  END IF;
  SELECT o.estado INTO v_estado FROM public.pedido_recibo_conta o WHERE o.id = v_rec FOR UPDATE;
  UPDATE public.pedido_recibo_despacho
     SET concluido_em = clock_timestamp(), desfecho = p_desfecho
   WHERE id = p_despacho_id AND concluido_em IS NULL;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 1 AND v_estado IN ('aberta', 'despachada') THEN
    UPDATE public.pedido_recibo_conta SET versao = versao + 1 WHERE id = v_rec;
  END IF;
  RETURN v_n = 1;
END;
$$;

-- Confirmação atômica: ATP + vínculo (PV: atp_confirmar_pv; OS: afiacao_os_envio) + recibo + valor em sales_orders,
-- na MESMA transação. Locks na ordem global: atp:checkout → SKUs ordenados → recibo → sales_orders.
--   chave/cliente/cancelado errados nunca chegam aqui (a edge lança antes, como hoje);
--   leitura inconclusiva (linhas ou valor ausentes) → fica 'despachada' com erp_id (PENDENTE);
--   linhas ≠ (multiconjunto, cor inclusa) → 'divergente'; linhas = e valor = total ao centavo → 'confirmada';
--   OS "a orçar" (total incompleto) nunca 'confirmada'; PID tardio diferente não sobrescreve (23514); P0002 preservado.
CREATE OR REPLACE FUNCTION public.confirmar_recibo(
  p_recibo_id uuid,
  p_despacho_id uuid,
  p_erp_id bigint,
  p_erp_numero text,
  p_valor_observado numeric,
  p_linhas_erp jsonb,
  p_prova jsonb,
  p_desfecho text,
  p_omie_payload jsonb DEFAULT NULL,
  p_omie_response jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_acc text;
  v_so uuid;
  v_ras uuid;
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_lock record;
  v_det jsonb;
  v_pid_local bigint;
  v_numero text;
  v_wb jsonb;
  v_n integer;
  v_can_erp jsonb;
  v_estado text;
  v_valor numeric(14,2);
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL OR p_despacho_id IS NULL OR p_erp_id IS NULL OR p_erp_id <= 0
     OR p_desfecho IS NULL OR p_desfecho NOT IN ('criado', 'duplicidade')
     OR p_prova IS NULL OR jsonb_typeof(p_prova) <> 'object' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: recibo, despacho, erp_id>0, desfecho criado|duplicidade e prova obrigatorios'
      USING ERRCODE = '22023';
  END IF;
  IF p_valor_observado IS NOT NULL AND (p_valor_observado = 'NaN'::numeric OR p_valor_observado < 0
                                        OR p_valor_observado >= 1000000000) THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: valor observado fora da faixa' USING ERRCODE = '22023';
  END IF;
  IF p_valor_observado IS NOT NULL AND round(p_valor_observado, 2) <> p_valor_observado THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: valor observado com fracao de centavo' USING ERRCODE = '22023';
  END IF;
  v_valor := p_valor_observado;

  SELECT account, sales_order_id, rascunho_id INTO v_acc, v_so, v_ras FROM public.pedido_recibo_conta WHERE id = p_recibo_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  -- O advisory do RASCUNHO vem primeiro (o mesmo do preparar_envio): duas contas confirmando juntas se serializam, e o
  -- encerramento lá embaixo enxerga a confirmação da outra (senão as duas veem a outra pendente e o rascunho vendido
  -- fica 'aberto' — a próxima abertura o adotaria).
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_ras::text, 0));

  IF v_so IS NOT NULL THEN
    -- Pré-lock na ordem do ATP, com um SUPERCONJUNTO do que atp_confirmar_pv vai travar: assim todo lock que ela
    -- pedir já é nosso (reentrante) e a ordem global checkout → SKUs ordenados se mantém.
    -- O checkout do PRÓPRIO pedido entra mesmo sem reserva viva: uma 1ª reserva que nasça no meio faria o ATP
    -- interno pedir o checkout já segurando um SKU (deadlock com quem reserva: checkout → SKU).
    FOR v_lock IN SELECT x.checkout_id FROM (
                    SELECT r.checkout_id FROM public.estoque_reservas r
                     WHERE r.sales_order_id = v_so AND r.status = 'ativa'
                    UNION
                    SELECT so.checkout_id FROM public.sales_orders so WHERE so.id = v_so AND so.checkout_id IS NOT NULL) x
                   ORDER BY 1 LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('atp:checkout:' || v_lock.checkout_id::text, 0));
    END LOOP;
    v_det := COALESCE(p_omie_response #> '{consulta,pedido_venda_produto,det}', p_omie_response #> '{consulta,det}');
    FOR v_lock IN
      SELECT DISTINCT x.pool, x.sku
        FROM (SELECT r.pool, r.omie_codigo_produto AS sku FROM public.estoque_reservas r
               WHERE r.sales_order_id = v_so AND r.status = 'ativa'
              UNION
              SELECT 'oben', (e #>> '{produto,codigo_produto}')::bigint
                FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_det) = 'array' THEN v_det ELSE '[]'::jsonb END) e
               WHERE COALESCE(e #>> '{produto,codigo_produto}', '') ~ '^[0-9]{1,18}$') x
       ORDER BY x.sku, x.pool
    LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
    END LOOP;
  END IF;
  -- OS: a reserva antes do recibo (a mesma ordem do preparar_envio e do registrar_despacho).
  IF v_acc = 'afiacao' THEN
    PERFORM 1 FROM public.afiacao_os_envio e JOIN public.pedido_recibo_conta o ON o.os_order_id = e.order_id
     WHERE o.id = p_recibo_id FOR UPDATE OF e;
  END IF;

  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d WHERE d.id = p_despacho_id AND d.recibo_id = p_recibo_id) THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_DESPACHO: despacho % nao e desta tentativa', p_despacho_id USING ERRCODE = '22023';
  END IF;
  IF v_o.estado = 'sem_efeito' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_SEM_EFEITO: tentativa ja provada sem efeito' USING ERRCODE = '23514';
  END IF;
  IF v_o.estado = 'aberta' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_SEM_DESPACHO: tentativa nunca despachada' USING ERRCODE = '23514';
  END IF;
  IF v_o.erp_id IS NOT NULL AND v_o.erp_id <> p_erp_id THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_PID_TARDIO: tentativa ja vinculada ao documento %, nao a %', v_o.erp_id, p_erp_id
      USING ERRCODE = '23514';
  END IF;
  -- Número comercial já gravado do MESMO documento vence a chave (duas abas: a 2ª leu o recibo antes do número).
  v_numero := CASE WHEN v_o.erp_numero IS NOT NULL AND v_o.erp_numero <> v_o.chave_externa AND v_o.erp_id = p_erp_id
                        AND (p_erp_numero IS NULL OR p_erp_numero = v_o.chave_externa)
                   THEN v_o.erp_numero ELSE p_erp_numero END;
  IF v_o.estado IN ('confirmada', 'divergente') THEN
    -- Resposta perdida + reenvio: devolve o que já está gravado (o mesmo documento).
    UPDATE public.pedido_recibo_despacho SET concluido_em = clock_timestamp(), desfecho = p_desfecho
     WHERE id = p_despacho_id AND concluido_em IS NULL;
    RETURN jsonb_build_object('ok', true, 'estado', v_o.estado, 'erp_id', v_o.erp_id, 'erp_numero', v_o.erp_numero,
                              'valor_observado', v_o.valor_observado, 'total_enviado', v_o.total_enviado,
                              'ja_resolvida', true);
  END IF;

  -- Vínculo/ATP na MESMA transação.
  IF v_o.account IN ('oben', 'colacor') THEN
    SELECT so.omie_pedido_id INTO v_pid_local FROM public.sales_orders so WHERE so.id = v_o.sales_order_id FOR UPDATE;
    IF v_pid_local IS NOT NULL AND v_pid_local <> p_erp_id THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_PID_TARDIO: o pedido local ja aponta para o PV %, nao %', v_pid_local, p_erp_id
        USING ERRCODE = '23514';
    END IF;
    v_wb := public.atp_confirmar_pv(v_o.sales_order_id, v_o.account, p_erp_id, v_numero,
                                    p_omie_payload, p_omie_response);   -- P0002 se não casar 1 linha
  ELSE
    UPDATE public.afiacao_os_envio
       SET omie_codigo_os = p_erp_id, omie_numero_os = v_numero,
           desfecho = CASE p_desfecho WHEN 'criado' THEN 'incluida' ELSE 'reconciliada' END,
           confirmado_em = now()
     WHERE order_id = v_o.os_order_id AND chave_integracao = v_o.chave_externa AND omie_codigo_os IS NULL;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n = 0 AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_envio e
                                WHERE e.order_id = v_o.os_order_id AND e.chave_integracao = v_o.chave_externa
                                  AND e.omie_codigo_os = p_erp_id) THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_VINCULO_OS: reserva da OS ausente ou vinculada a outra OS'
        USING ERRCODE = 'P0002';
    END IF;
    v_wb := jsonb_build_object('ok', true, 'os_vinculada', v_n = 1);
  END IF;

  -- Veredito sobre o que o ERP TEM.
  IF p_linhas_erp IS NULL OR v_valor IS NULL THEN
    v_estado := 'despachada';                 -- erp_id conhecido, leitura inconclusiva: PENDENTE
  ELSE
    BEGIN
      v_can_erp := private.recibo_linhas_canonicas(v_o.account, p_linhas_erp);
    EXCEPTION WHEN invalid_parameter_value THEN
      -- Linha do ERP que nem cabe na gramática do recibo (ex.: unitário 0 num PV) não é a do recibo: diverge.
      -- Não lança: lançar desfaria o write-back de um documento que EXISTE.
      v_can_erp := NULL;
    END;
    IF v_can_erp IS NULL
       OR private.recibo_chaves(v_can_erp, v_o.total_completo) IS DISTINCT FROM private.recibo_chaves(v_o.linhas, v_o.total_completo) THEN
      v_estado := 'divergente';
    ELSIF v_o.total_completo AND v_valor = v_o.total_enviado THEN
      v_estado := 'confirmada';
    ELSIF v_o.total_completo THEN
      v_estado := 'divergente';               -- mesmas linhas, outro valor no ERP
    ELSE
      v_estado := 'despachada';               -- "a orçar": o valor ainda não é o do recibo — nunca confirmada
    END IF;
  END IF;

  UPDATE public.pedido_recibo_conta
     SET estado = v_estado,
         erp_id = p_erp_id,
         erp_numero = v_numero,
         valor_observado = v_valor,
         prova = p_prova || jsonb_build_object('linhas_erp', COALESCE(v_can_erp, p_linhas_erp), 'desfecho', p_desfecho),
         resolvida_por = CASE WHEN v_estado = 'despachada' THEN NULL ELSE 'edge' END,
         confirmada_em = CASE WHEN v_estado = 'confirmada' THEN clock_timestamp() END,
         versao = versao + 1
   WHERE id = p_recibo_id;

  UPDATE public.pedido_recibo_despacho SET concluido_em = clock_timestamp(), desfecho = p_desfecho
   WHERE id = p_despacho_id AND concluido_em IS NULL;

  -- Reimpressão/listagem leem sales_orders: o total passa a ser o OBSERVADO no ERP — na confirmada (= recibo) e na
  -- divergente com leitura válida (o vínculo foi gravado pelo ATP; o local não pode seguir com o valor antigo).
  IF v_estado IN ('confirmada', 'divergente') AND v_valor IS NOT NULL AND v_o.sales_order_id IS NOT NULL THEN
    UPDATE public.sales_orders SET total = v_valor WHERE id = v_o.sales_order_id AND account = v_o.account;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_TOTAL: valor observado nao casou 1 linha de sales_orders' USING ERRCODE = 'P0002';
    END IF;
  END IF;

  -- Rascunho encerra quando TODAS as contas pretendidas têm tentativa confirmada (ele não some: a aba atrasada lê).
  UPDATE public.pedido_rascunho r
     SET estado = 'encerrado', encerrado_em = clock_timestamp()
   WHERE r.id = v_o.rascunho_id AND r.estado = 'aberto' AND r.contas_pretendidas IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM unnest(r.contas_pretendidas) c
                      WHERE NOT EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                                         WHERE o.rascunho_id = r.id AND o.account = c AND o.estado = 'confirmada'));

  RETURN jsonb_build_object('ok', true, 'estado', v_estado, 'erp_id', p_erp_id, 'erp_numero', v_numero,
                            'valor_observado', v_valor, 'total_enviado', v_o.total_enviado,
                            'total_completo', v_o.total_completo, 'ja_resolvida', false, 'write_back', v_wb);
END;
$$;

-- Resolução de tentativa sem documento: "não existe" só vira sem_efeito com TODOS os despachos concluídos sem
-- criação afirmada, nenhum erp_id, a consulta pela chave devolvendo o EOF canônico, e CAS (versão + nº de despachos)
-- contra despacho concorrente. Zero despachos = nenhuma chamada externa existiu: sem_efeito direto. sem_efeito libera
-- só o CONTEÚDO (seq novo); a chave segue a mesma.
CREATE OR REPLACE FUNCTION public.resolver_recibo(
  p_recibo_id uuid,
  p_versao integer,
  p_despachos integer,
  p_consulta text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_n integer;
  v_r text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL OR p_versao IS NULL OR p_despachos IS NULL
     OR p_consulta IS NULL OR p_consulta NOT IN ('ausente_eof', 'inconclusiva', 'nao_consultada') THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ARGS: versao, despachos e consulta (ausente_eof|inconclusiva|nao_consultada)'
      USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  SELECT count(*) INTO v_n FROM public.pedido_recibo_despacho WHERE recibo_id = p_recibo_id;
  v_r := CASE
    WHEN v_o.estado NOT IN ('aberta', 'despachada') THEN 'nao_aplica'
    WHEN v_o.versao <> p_versao OR v_n <> p_despachos THEN 'cas_falhou'
    -- PV já vinculado na linha local (uma aba sem recibo enviou depois do preparo): existe documento — nunca sem_efeito.
    WHEN v_o.sales_order_id IS NOT NULL AND EXISTS (
           SELECT 1 FROM public.sales_orders so
            WHERE so.id = v_o.sales_order_id AND so.omie_pedido_id IS NOT NULL) THEN 'consultar'
    WHEN v_n = 0 THEN 'sem_efeito'
    WHEN v_o.erp_id IS NOT NULL THEN 'consultar'
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                  WHERE d.recibo_id = p_recibo_id AND d.concluido_em IS NULL) THEN 'despacho_em_voo'
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                  WHERE d.recibo_id = p_recibo_id AND d.desfecho IN ('criado', 'duplicidade')) THEN 'consultar'
    WHEN p_consulta <> 'ausente_eof' THEN 'consultar'
    ELSE 'sem_efeito' END;
  IF v_r = 'sem_efeito' THEN
    UPDATE public.pedido_recibo_conta
       SET estado = 'sem_efeito', resolvida_por = 'resolver_recibo', versao = versao + 1,
           prova = jsonb_build_object('consulta', p_consulta, 'despachos', v_n)
     WHERE id = p_recibo_id;
  END IF;
  RETURN jsonb_build_object('resultado', v_r, 'estado', CASE WHEN v_r = 'sem_efeito' THEN 'sem_efeito' ELSE v_o.estado END,
                            'versao', v_o.versao + CASE WHEN v_r = 'sem_efeito' THEN 1 ELSE 0 END, 'despachos', v_n,
                            'erp_id', v_o.erp_id, 'chave_externa', v_o.chave_externa);
END;
$$;

-- Leitura do recibo pela edge (carrega o que monta o payload). Só service_role.
CREATE OR REPLACE FUNCTION public.recibo_para_envio(p_recibo_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RECIBO_PARA_ENVIO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF NOT private.recibo_por_conta_habilitado() THEN
    RAISE EXCEPTION 'RECIBO_PARA_ENVIO_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  SELECT jsonb_build_object(
           'id', o.id, 'rascunho_id', o.rascunho_id, 'account', o.account, 'seq', o.seq, 'estado', o.estado,
           'versao', o.versao, 'chave_externa', o.chave_externa, 'sales_order_id', o.sales_order_id,
           'os_order_id', o.os_order_id, 'cliente_conta', o.cliente_conta, 'linhas', o.linhas,
           'condicoes', o.condicoes, 'marca', o.marca, 'total_enviado', o.total_enviado,
           'total_completo', o.total_completo, 'erp_id', o.erp_id, 'erp_numero', o.erp_numero,
           'valor_observado', o.valor_observado, 'titular_user_id', r.titular_user_id, 'vendedor_id', r.vendedor_id,
           'despachos', (SELECT count(*) FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id))
    INTO v
    FROM public.pedido_recibo_conta o
    JOIN public.pedido_rascunho r ON r.id = o.rascunho_id
   WHERE o.id = p_recibo_id;
  IF v IS NULL THEN
    RAISE EXCEPTION 'RECIBO_PARA_ENVIO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  RETURN v;
END;
$$;

-- ACL: duas pontas (PUBLIC e anon) em toda função; as de serviço também fecham authenticated.
REVOKE ALL ON FUNCTION private.recibo_numero(jsonb, text), private.recibo_linha_canonica(text, jsonb),
  private.recibo_linhas_canonicas(text, jsonb), private.recibo_chaves(jsonb, boolean),
  private.recibo_marca(jsonb, jsonb), private.recibo_total(jsonb), private.recibo_chave_os_v2(uuid),
  private.pedido_rascunho_guarda(), private.pedido_recibo_conta_guarda(), private.pedido_recibo_despacho_guarda()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.abrir_ou_retomar_rascunho(uuid, boolean, uuid, text),
  public.preparar_envio(uuid, text, text[], jsonb, uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.abrir_ou_retomar_rascunho(uuid, boolean, uuid, text),
  public.preparar_envio(uuid, text, text[], jsonb, uuid, jsonb) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.registrar_despacho(uuid), public.concluir_despacho(uuid, text),
  public.confirmar_recibo(uuid, uuid, bigint, text, numeric, jsonb, jsonb, text, jsonb, jsonb),
  public.resolver_recibo(uuid, integer, integer, text), public.recibo_para_envio(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.registrar_despacho(uuid), public.concluir_despacho(uuid, text),
  public.confirmar_recibo(uuid, uuid, bigint, text, numeric, jsonb, jsonb, text, jsonb, jsonb),
  public.resolver_recibo(uuid, integer, integer, text), public.recibo_para_envio(uuid)
  TO service_role;

-- ════════════════════════════════════════════════════════════════════════════
-- 5. Postcondição
-- ════════════════════════════════════════════════════════════════════════════
DO $post$
DECLARE
  t text;
  f text;
  r text;
BEGIN
  FOREACH t IN ARRAY ARRAY['pedido_rascunho', 'pedido_recibo_conta', 'pedido_recibo_despacho'] LOOP
    IF to_regclass('public.' || t) IS NULL THEN
      RAISE EXCEPTION 'POS FALHOU TABELA: public.% nao existe', t;
    END IF;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || t)::regclass) THEN
      RAISE EXCEPTION 'POS FALHOU RLS: public.% sem RLS', t;
    END IF;
    FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
      IF has_table_privilege(r, 'public.' || t, 'INSERT') OR has_table_privilege(r, 'public.' || t, 'UPDATE')
         OR has_table_privilege(r, 'public.' || t, 'DELETE') OR has_table_privilege(r, 'public.' || t, 'TRUNCATE') THEN
        RAISE EXCEPTION 'POS FALHOU ACL: % escreve em public.%', r, t;
      END IF;
    END LOOP;
    IF has_table_privilege('anon', 'public.' || t, 'SELECT') THEN
      RAISE EXCEPTION 'POS FALHOU ACL: anon le public.%', t;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND indexname = 'pedido_recibo_conta_ocupante_uniq'
                   AND indexdef LIKE '%UNIQUE%' AND indexdef LIKE '%sem_efeito%') THEN
    RAISE EXCEPTION 'POS FALHOU OCUPANTE: sem o indice unico parcial de (rascunho, conta) — 2a tentativa passaria';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'afiacao_os_envio_chave_do_recibo'
                  AND tgrelid = 'public.afiacao_os_envio'::regclass AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'POS FALHOU CHAVE OS: sem o trigger que fixa a chave da reserva com recibo vivo — 2 OS possiveis';
  END IF;
  FOREACH f IN ARRAY ARRAY['public.registrar_despacho(uuid)', 'public.concluir_despacho(uuid,text)',
      'public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)',
      'public.resolver_recibo(uuid,integer,integer,text)', 'public.recibo_para_envio(uuid)'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'POS FALHOU FUNCAO: % nao existe', f;
    END IF;
    IF has_function_privilege('public', f, 'EXECUTE') OR has_function_privilege('anon', f, 'EXECUTE')
       OR has_function_privilege('authenticated', f, 'EXECUTE') OR NOT has_function_privilege('service_role', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU ACL: % precisa ser so de service_role', f;
    END IF;
  END LOOP;
  FOREACH f IN ARRAY ARRAY['public.abrir_ou_retomar_rascunho(uuid,boolean,uuid,text)',
      'public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'POS FALHOU FUNCAO: % nao existe', f;
    END IF;
    IF has_function_privilege('public', f, 'EXECUTE') OR has_function_privilege('anon', f, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU ACL: % fechada para PUBLIC/anon e aberta a authenticated', f;
    END IF;
  END LOOP;
  -- Âncoras executadas (late-bound): F1 e canonização.
  IF private.recibo_total(private.recibo_linhas_canonicas('oben',
       '[{"codigo":1,"quantidade":2,"unitario":10.0026},{"codigo":2,"quantidade":1,"unitario":9.9974}]')) IS DISTINCT FROM 30.01
     OR private.recibo_marca(private.recibo_linhas_canonicas('oben', '[{"codigo":7,"quantidade":1,"unitario":7.1200}]'), '{}')
        IS DISTINCT FROM private.recibo_marca(private.recibo_linhas_canonicas('oben', '[{"codigo":7,"quantidade":1,"unitario":"7.12"}]'), '{}')
     OR private.recibo_total(private.recibo_linhas_canonicas('afiacao', '[{"descricao":"faca","quantidade":1}]')) IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU ANCORAS: canonizacao/total nao reproduzem 30,01 · 7,1200≡7,12 · a orcar=NULL';
  END IF;
  IF private.recibo_chave_os_v2('00000000-0000-0000-0000-000000000001') !~ '^OS_[0-9a-f]{22}$' THEN
    RAISE EXCEPTION 'POS FALHOU CHAVE OS: formato da chave v2';
  END IF;
  IF private.recibo_por_conta_habilitado() IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'POS FALHOU FLAG: o caminho por recibo tem de nascer DESLIGADO (liga no PR-B)';
  END IF;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta) THEN
    RAISE EXCEPTION 'POS FALHOU FLAG: ha recibo com o caminho desligado (reaplicar esta migration depois do PR-B desligaria recibos vivos)';
  END IF;
  RAISE NOTICE 'pedido_recibo_por_conta OK: 3 tabelas + RLS + ACL + ocupante unico + 7 RPCs + ancoras + desligado';
END
$post$;
