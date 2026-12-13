-- ============================================================================================
-- F2 — Conciliacao bancaria em LEITURA (fila humana): esquema, RLS, regras versionadas e a RPC
--      banco_conciliacao_classificar. NADA escreve no Omie; nada toca as tabelas fin_*.
-- ============================================================================================
-- Diagnostico: docs/conciliacao-diagnostico.md (§4.2 simulacao, §4.3 regras, §5 esquema, §7 regra R1).
-- Spec:        docs/superpowers/specs/2026-11-20-integracao-bancaria-itau-design.md (F2 + §4b).
-- Prova:       db/test-banco-conciliacao-f2.sh (PG17, os dois locales, --falsificar).
--
--   SECAO 0  PRE (dependencias + objeto alheio)
--   SECAO 1  tabelas: banco_regra, banco_contraparte_apelido, banco_conciliacao,
--            banco_conciliacao_baixa (vinculo exclusivo linha<->baixa), banco_conciliacao_evento
--   SECAO 2  RLS + privilegios (leitura por fin_user_can_access; escrita so pela RPC ou pelo founder)
--   SECAO 3  helper banco_extrato_doc_digitos + RPC banco_conciliacao_classificar
--   SECAO 4  seed das regras v1 (padroes medidos no OFX Itau Oben out/2026 — nenhum CPF/CNPJ)
--   SECAO 5  POS (postcondicao, sempre por ultimo)
--
-- Invariantes (diagnostico §5 + spec §4b):
--   * Estado de conciliacao mora AQUI (UNIQUE por linha de extrato, escritor unico = a RPC). Nunca em
--     fin_movimentacoes.conciliado (o sync regrava false). Nenhum 2o escritor nas fin_*.
--   * Ancora em (company, omie_ncodbaixa) / (company, omie_codigo_lancamento), nunca em id local.
--   * Uma baixa Omie sustenta NO MAXIMO uma linha do extrato: UNIQUE (company, omie_ncodbaixa) em
--     banco_conciliacao_baixa (vale para 1:1 e para grupo-soma).
--   * Precisao > recall: o que nao tem composicao demonstravel vira sem_evidencia, com motivo.
--   * O CPF do socio vive SO como linha de banco_contraparte_apelido (seed fora do repo). A RPC grava
--     o id do apelido na composicao, nunca o documento.
--   * A decisao humana (decidido_*) congela a linha: a RPC nao reclassifica linha decidida.
--
-- `bun run db:aplicar` fornece a transacao (por isso NAO ha BEGIN/COMMIT aqui); quem colar no SQL
-- Editor envolve em BEGIN; ... COMMIT;.
-- ============================================================================================

-- ── SECAO 0 — PRE ────────────────────────────────────────────────────────────────────────────
DO $pre$
DECLARE
  v_t     text;
  v_marca text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF to_regprocedure('public.fin_user_can_access(text)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU dependencia: public.fin_user_can_access(text) ausente.';
  END IF;
  IF to_regprocedure('public.has_role(uuid, public.app_role)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU dependencia: public.has_role(uuid, app_role) ausente.';
  END IF;
  IF to_regprocedure('auth.role()') IS NULL OR to_regprocedure('auth.uid()') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU dependencia: auth.role()/auth.uid() ausentes.';
  END IF;
  IF to_regclass('public.banco_conta') IS NULL OR to_regclass('public.banco_conta_omie') IS NULL
     OR to_regclass('public.banco_extrato_linha') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU dependencia: tabelas da F1 (banco_conta/banco_conta_omie/banco_extrato_linha) ausentes.';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'fin_movimentacoes'
         AND column_name IN ('id','company','omie_ncodcc','natureza','valor','omie_codigo_lancamento','omie_ncodbaixa',
                             'omie_ncodmov','updated_at','created_at','categoria_descricao','data_credito_omie',
                             'data_pagamento_omie','tipo_documento','ausente_omie_desde',
                             'resumo_val_pago','resumo_val_liquido','resumo_lido_em')) <> 18 THEN
    RAISE EXCEPTION 'PRE FALHOU dependencia: fin_movimentacoes sem as 18 colunas que a RPC le.';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'fin_contas_receber'
         AND column_name IN ('company','omie_codigo_lancamento','omie_codigo_cliente','cnpj_cpf','saldo',
                             'status_titulo','ausente_omie_desde')) <> 7 THEN
    RAISE EXCEPTION 'PRE FALHOU dependencia: fin_contas_receber sem as 7 colunas que a RPC le.';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'fin_contas_pagar'
         AND column_name IN ('company','omie_codigo_lancamento','omie_codigo_cliente_fornecedor','cnpj_cpf','saldo',
                             'status_titulo','ausente_omie_desde','excluido_omie_em')) <> 8 THEN
    RAISE EXCEPTION 'PRE FALHOU dependencia: fin_contas_pagar sem as 8 colunas que a RPC le.';
  END IF;

  -- re-apply: tabela que ja existe tem de ser DESTA migration (marca no COMMENT); senao e de outra sessao
  -- e o CREATE IF NOT EXISTS a aceitaria calado com outro formato.
  FOREACH v_t IN ARRAY ARRAY['banco_regra','banco_contraparte_apelido','banco_conciliacao',
                             'banco_conciliacao_baixa','banco_conciliacao_evento'] LOOP
    IF to_regclass('public.' || v_t) IS NOT NULL THEN
      v_marca := obj_description(to_regclass('public.' || v_t), 'pg_class');
      IF v_marca IS NULL OR v_marca NOT LIKE 'banco_conciliacao_f2:%' THEN
        RAISE EXCEPTION 'PRE FALHOU objeto_alheio: public.% ja existe sem a marca banco_conciliacao_f2. Nada foi criado.', v_t;
      END IF;
    END IF;
  END LOOP;
END
$pre$;

-- ── SECAO 1 — tabelas ────────────────────────────────────────────────────────────────────────
-- Regra de padrao, versionada. Uma versao ativa por codigo. padrao/padrao_par sao regex POSIX aplicadas a
-- upper(descricao) do extrato; o CHECK (''~padrao) recusa regex invalida no INSERT.
--   etapa contraparte : a linha casa padrao+sentido E o documento dela e um apelido do tipo apelido_tipo
--   etapa antes_busca : padrao inequivoco, roda ANTES da busca de baixas (tarifa, IOF, desconto)
--   etapa par_estorno : linha (sentido, padrao) + linha oposta (padrao_par) de MESMO valor em <= janela_dias
--   etapa depois_busca: so se nenhuma baixa/titulo casou (giro)
CREATE TABLE IF NOT EXISTS public.banco_regra (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  codigo             text NOT NULL CHECK (codigo ~ '^[A-Z][A-Z0-9_]+$'),
  versao             integer NOT NULL CHECK (versao >= 1),
  etapa              text NOT NULL CHECK (etapa IN ('contraparte','antes_busca','par_estorno','depois_busca')),
  sentido            char(1) CHECK (sentido IN ('C','D')),
  padrao             text NOT NULL CHECK (('' ~ padrao) IS NOT NULL),
  padrao_par         text CHECK (padrao_par IS NULL OR ('' ~ padrao_par) IS NOT NULL),
  janela_dias        integer CHECK (janela_dias BETWEEN 0 AND 31),
  apelido_tipo       text CHECK (apelido_tipo IN ('cliente','fornecedor','socio','intragrupo','banco')),
  estado_resultante  text NOT NULL CHECK (estado_resultante IN ('lancamento_proposto','sem_evidencia')),
  categoria          text,
  motivo             text CHECK (motivo IS NULL OR motivo ~ '^[a-z][a-z0-9_]+$'),
  prioridade         integer NOT NULL,
  ativa              boolean NOT NULL DEFAULT true,
  descricao          text NOT NULL,
  criado_em          timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT banco_regra_codigo_versao_key UNIQUE (codigo, versao),
  CONSTRAINT banco_regra_contraparte_ck CHECK ((etapa = 'contraparte') = (apelido_tipo IS NOT NULL)),
  CONSTRAINT banco_regra_par_ck CHECK ((etapa = 'par_estorno') = (padrao_par IS NOT NULL AND janela_dias IS NOT NULL)
                                       AND (etapa <> 'par_estorno' OR sentido IS NOT NULL)),
  CONSTRAINT banco_regra_resultado_ck CHECK (
        (estado_resultante = 'lancamento_proposto' AND categoria IS NOT NULL AND motivo IS NULL)
     OR (estado_resultante = 'sem_evidencia' AND motivo IS NOT NULL AND categoria IS NULL))
);
COMMENT ON TABLE public.banco_regra IS 'banco_conciliacao_f2: regra de padrao do extrato, versionada (uma versao ativa por codigo).';
CREATE UNIQUE INDEX IF NOT EXISTS banco_regra_uma_ativa_idx ON public.banco_regra (codigo) WHERE ativa;

-- Apelido de contraparte: o CPF/CNPJ (so digitos) que o OFX traz no texto -> quem e. Escrita: founder (SQL
-- Editor) — nenhuma role da API escreve. O CPF do socio so existe aqui, como LINHA (nunca no repo).
CREATE TABLE IF NOT EXISTS public.banco_contraparte_apelido (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company               text NOT NULL CHECK (company IN ('oben','colacor','colacor_sc')),
  doc_digitos           text NOT NULL CHECK (doc_digitos ~ '^([0-9]{11}|[0-9]{14})$'),
  tipo                  text NOT NULL CHECK (tipo IN ('cliente','fornecedor','socio','intragrupo','banco')),
  omie_codigo_cliente   bigint,
  categoria             text,
  omie_ncodcc_destino   bigint,
  observacao            text,
  criado_por            uuid,
  criado_em             timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT banco_contraparte_apelido_doc_key UNIQUE (company, doc_digitos)
);
COMMENT ON TABLE public.banco_contraparte_apelido IS 'banco_conciliacao_f2: CPF/CNPJ do texto do extrato -> tipo de contraparte (socio, intragrupo, cliente, fornecedor, banco).';

-- O estado da conciliacao de UMA linha do extrato. Escritor unico: banco_conciliacao_classificar.
-- decidido_* fica para a fila humana (fora desta entrega): linha decidida nao e reclassificada.
CREATE TABLE IF NOT EXISTS public.banco_conciliacao (
  id                            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company                       text NOT NULL,
  banco_conta_id                uuid NOT NULL,
  banco_extrato_linha_id        uuid NOT NULL,
  estado                        text NOT NULL CHECK (estado IN ('ja_registrado','baixa_proposta','lancamento_proposto','sem_evidencia')),
  regra_codigo                  text NOT NULL,
  regra_versao                  integer NOT NULL,
  motivo                        text,
  alvo_tipo                     text CHECK (alvo_tipo IN ('baixa','grupo_baixas','titulo','lanc_cc_proposto')),
  alvo_omie_ncodbaixa           bigint,
  alvo_omie_codigo_lancamento   bigint,
  categoria_proposta            text,
  diferenca_centavos            bigint,
  composicao                    jsonb NOT NULL DEFAULT '{}'::jsonb,
  classificado_em               timestamptz NOT NULL DEFAULT now(),
  decidido_por                  uuid,
  decidido_em                   timestamptz,
  decisao                       text CHECK (decisao IN ('confirmada','rejeitada')),
  CONSTRAINT banco_conciliacao_linha_key UNIQUE (banco_extrato_linha_id),
  CONSTRAINT banco_conciliacao_linha_fk FOREIGN KEY (banco_extrato_linha_id) REFERENCES public.banco_extrato_linha (id),
  CONSTRAINT banco_conciliacao_conta_fk FOREIGN KEY (banco_conta_id, company) REFERENCES public.banco_conta (id, company),
  CONSTRAINT banco_conciliacao_decisao_ck CHECK ((decidido_por IS NULL) = (decidido_em IS NULL)
                                                 AND (decidido_em IS NULL) = (decisao IS NULL)),
  CONSTRAINT banco_conciliacao_estado_ck CHECK (
        (estado = 'ja_registrado'       AND alvo_tipo IN ('baixa','grupo_baixas') AND motivo IS NULL
                                        AND (alvo_tipo <> 'baixa' OR alvo_omie_ncodbaixa IS NOT NULL))
     OR (estado = 'baixa_proposta'      AND alvo_tipo = 'titulo' AND alvo_omie_codigo_lancamento IS NOT NULL AND motivo IS NULL)
     OR (estado = 'lancamento_proposto' AND alvo_tipo = 'lanc_cc_proposto' AND categoria_proposta IS NOT NULL AND motivo IS NULL)
     OR (estado = 'sem_evidencia'       AND alvo_tipo IS NULL AND motivo IS NOT NULL))
);
COMMENT ON TABLE public.banco_conciliacao IS 'banco_conciliacao_f2: estado da conciliacao por linha do extrato (UNIQUE por linha, escritor unico = banco_conciliacao_classificar).';
CREATE INDEX IF NOT EXISTS banco_conciliacao_conta_estado_idx ON public.banco_conciliacao (banco_conta_id, estado);
-- um titulo proposto para no maximo UMA linha (spec §4b.3, lado do titulo)
CREATE UNIQUE INDEX IF NOT EXISTS banco_conciliacao_titulo_proposto_idx
  ON public.banco_conciliacao (company, alvo_omie_codigo_lancamento) WHERE estado = 'baixa_proposta';

-- Vinculo exclusivo linha <-> baixa Omie (1:1 ou grupo). UNIQUE (company, omie_ncodbaixa): a mesma baixa
-- nunca sustenta duas linhas (spec §4b.3, lado da baixa). Some junto com a classificacao (CASCADE).
CREATE TABLE IF NOT EXISTS public.banco_conciliacao_baixa (
  banco_extrato_linha_id  uuid NOT NULL,
  company                 text NOT NULL,
  omie_ncodbaixa          bigint NOT NULL,
  CONSTRAINT banco_conciliacao_baixa_pkey PRIMARY KEY (banco_extrato_linha_id, omie_ncodbaixa),
  CONSTRAINT banco_conciliacao_baixa_exclusiva_key UNIQUE (company, omie_ncodbaixa),
  CONSTRAINT banco_conciliacao_baixa_linha_fk FOREIGN KEY (banco_extrato_linha_id)
    REFERENCES public.banco_conciliacao (banco_extrato_linha_id) ON DELETE CASCADE
);
COMMENT ON TABLE public.banco_conciliacao_baixa IS 'banco_conciliacao_f2: vinculo exclusivo linha do extrato <-> omie_ncodbaixa (UNIQUE por baixa).';

-- Log append-only: cada mudanca de estado/regra/alvo de uma linha. UPDATE/DELETE/TRUNCATE barrados por trigger.
CREATE TABLE IF NOT EXISTS public.banco_conciliacao_evento (
  id                      bigserial PRIMARY KEY,
  company                 text NOT NULL,
  banco_conta_id          uuid NOT NULL,
  banco_extrato_linha_id  uuid NOT NULL,
  de_estado               text,
  para_estado             text NOT NULL,
  regra_codigo            text NOT NULL,
  regra_versao            integer NOT NULL,
  motivo                  text,
  ator                    uuid,
  origem                  text NOT NULL CHECK (origem IN ('classificador','fila')),
  ocorrido_em             timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.banco_conciliacao_evento IS 'banco_conciliacao_f2: log append-only das transicoes de estado da conciliacao.';
CREATE INDEX IF NOT EXISTS banco_conciliacao_evento_linha_idx ON public.banco_conciliacao_evento (banco_extrato_linha_id, id);

CREATE OR REPLACE FUNCTION public.banco_conciliacao_evento_imutavel()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $f$
BEGIN
  RAISE EXCEPTION 'banco_conciliacao_evento e append-only (% barrado)', TG_OP USING ERRCODE = '42501';
END
$f$;
REVOKE ALL ON FUNCTION public.banco_conciliacao_evento_imutavel() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS banco_conciliacao_evento_imutavel_row ON public.banco_conciliacao_evento;
CREATE TRIGGER banco_conciliacao_evento_imutavel_row BEFORE UPDATE OR DELETE ON public.banco_conciliacao_evento
  FOR EACH ROW EXECUTE FUNCTION public.banco_conciliacao_evento_imutavel();
DROP TRIGGER IF EXISTS banco_conciliacao_evento_imutavel_trunc ON public.banco_conciliacao_evento;
CREATE TRIGGER banco_conciliacao_evento_imutavel_trunc BEFORE TRUNCATE ON public.banco_conciliacao_evento
  FOR EACH STATEMENT EXECUTE FUNCTION public.banco_conciliacao_evento_imutavel();

-- ── SECAO 2 — RLS + privilegios ──────────────────────────────────────────────────────────────
-- Leitura: fin_user_can_access(company). O apelido (CPF do socio) exige tambem master.
-- Nenhuma policy de escrita: quem escreve e a RPC (SECURITY DEFINER) ou o founder no SQL Editor.
-- REVOKE ALL tira tambem TRUNCATE (fura a RLS) e o ALL do default ACL de prod.
ALTER TABLE public.banco_regra ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.banco_contraparte_apelido ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.banco_conciliacao ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.banco_conciliacao_baixa ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.banco_conciliacao_evento ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS banco_regra_select ON public.banco_regra;
CREATE POLICY banco_regra_select ON public.banco_regra FOR SELECT TO authenticated
  USING (public.fin_user_can_access(NULL::text));
DROP POLICY IF EXISTS banco_contraparte_apelido_select ON public.banco_contraparte_apelido;
CREATE POLICY banco_contraparte_apelido_select ON public.banco_contraparte_apelido FOR SELECT TO authenticated
  USING (public.has_role(auth.uid(), 'master'::public.app_role) AND public.fin_user_can_access(company));
DROP POLICY IF EXISTS banco_conciliacao_select ON public.banco_conciliacao;
CREATE POLICY banco_conciliacao_select ON public.banco_conciliacao FOR SELECT TO authenticated
  USING (public.fin_user_can_access(company));
DROP POLICY IF EXISTS banco_conciliacao_baixa_select ON public.banco_conciliacao_baixa;
CREATE POLICY banco_conciliacao_baixa_select ON public.banco_conciliacao_baixa FOR SELECT TO authenticated
  USING (public.fin_user_can_access(company));
DROP POLICY IF EXISTS banco_conciliacao_evento_select ON public.banco_conciliacao_evento;
CREATE POLICY banco_conciliacao_evento_select ON public.banco_conciliacao_evento FOR SELECT TO authenticated
  USING (public.fin_user_can_access(company));

REVOKE ALL ON TABLE public.banco_regra, public.banco_contraparte_apelido, public.banco_conciliacao,
                    public.banco_conciliacao_baixa, public.banco_conciliacao_evento
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SEQUENCE public.banco_conciliacao_evento_id_seq FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.banco_regra, public.banco_contraparte_apelido, public.banco_conciliacao,
                      public.banco_conciliacao_baixa, public.banco_conciliacao_evento
  TO authenticated, service_role;

-- ── SECAO 3 — helper + RPC ───────────────────────────────────────────────────────────────────
-- TODOS os CPF/CNPJ formatados do texto (so digitos, distintos, ordenados; vazio = nenhum).
-- Fronteiras: o documento nao pode estar colado a outro digito/ponto (senao "1.234.567.890-12" viraria CPF).
CREATE OR REPLACE FUNCTION public.banco_extrato_docs_digitos(p_texto text)
RETURNS text[] LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = pg_catalog AS $f$
  SELECT coalesce(array_agg(DISTINCT s.d ORDER BY s.d), '{}'::text[])
    FROM (SELECT regexp_replace(m[1], '[^0-9]', '', 'g') AS d
            FROM regexp_matches(coalesce(p_texto, ''),
                   '(?<![0-9.])([0-9]{2}\.[0-9]{3}\.[0-9]{3}/[0-9]{4}-[0-9]{2}|[0-9]{3}\.[0-9]{3}\.[0-9]{3}-[0-9]{2})(?![0-9])',
                   'g') AS m) s
$f$;
COMMENT ON FUNCTION public.banco_extrato_docs_digitos(text) IS
  'banco_conciliacao_f2: todos os CPF/CNPJ formatados do texto do extrato, so digitos.';
REVOKE ALL ON FUNCTION public.banco_extrato_docs_digitos(text) FROM PUBLIC, anon, authenticated, service_role;
-- O UNICO documento do texto. Zero ou dois documentos distintos -> NULL (sem chute).
CREATE OR REPLACE FUNCTION public.banco_extrato_doc_digitos(p_texto text)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = pg_catalog, public AS $f$
  SELECT CASE WHEN cardinality(d) = 1 THEN d[1] END FROM (SELECT public.banco_extrato_docs_digitos(p_texto) AS d) s
$f$;
COMMENT ON FUNCTION public.banco_extrato_doc_digitos(text) IS
  'banco_conciliacao_f2: o unico CPF/CNPJ formatado do texto do extrato, so digitos (NULL se 0 ou >1).';
REVOKE ALL ON FUNCTION public.banco_extrato_doc_digitos(text) FROM PUBLIC, anon, authenticated, service_role;

-- Classifica as linhas do extrato de UMA conta num periodo e grava o estado em banco_conciliacao.
-- Le so tabelas locais (nao chama o Omie). Ordem por linha (a 1a que casar vence):
--   1. contraparte (R1: CPF do socio) ............ lancamento_proposto; socio sem regra -> sem_evidencia
--   2. antes_busca (desconto, tarifa, IOF) ........ lancamento_proposto | sem_evidencia
--   3. par_estorno (DARF + estorno) ............... lancamento_proposto nas duas pernas
--   4. baixa ja existente no Omie (regra v1 do realizado): valor+data exatos; valor exato +-3 dias;
--      grupo de 2 ou 3 baixas (ate 3 dias antes) cuja soma bate e e a UNICA que bate .. ja_registrado
--   5. titulo em aberto UNICO com valor exato e referencia verificavel (CPF/CNPJ do texto = documento do
--      titulo, ou apelido cliente/fornecedor -> codigo do cadastro) ........................ baixa_proposta
--   6. depois_busca (capital de giro) ............. lancamento_proposto
--   7. candidato aproximado (+-10%, +-3 dias) ..... sem_evidencia 'aproximado_sem_composicao'
--   8. resto ...................................... sem_evidencia 'sem_candidato'
-- O CPF do socio (apelido tipo socio) sai das etapas 4-8.
CREATE OR REPLACE FUNCTION public.banco_conciliacao_classificar(p_company text, p_banco_conta_id uuid,
                                                               p_inicio date, p_fim date)
RETURNS TABLE (estado text, linhas integer, valor_centavos bigint)
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public, pg_temp
SET client_min_messages = warning
AS $fn$
#variable_conflict use_column
DECLARE
  c_motor  CONSTANT integer := 1;   -- versao das etapas 4, 5, 7 e 8 (as etapas 1-3 e 6 vem de banco_regra)
  c_janela CONSTANT integer := 3;
  x        record;
  y        record;
  b        record;
  v_n      integer;
  v_nt     integer;
  v_sub    bigint[];
  v_alvo   bigint;
BEGIN
  IF p_company IS NULL OR p_banco_conta_id IS NULL OR p_inicio IS NULL OR p_fim IS NULL THEN
    RAISE EXCEPTION 'banco_conciliacao_classificar: empresa, conta, inicio e fim sao obrigatorios' USING ERRCODE = '22004';
  END IF;
  IF p_fim < p_inicio OR p_fim - p_inicio > 400 THEN
    RAISE EXCEPTION 'banco_conciliacao_classificar: periodo invalido (% a %, maximo 401 dias)', p_inicio, p_fim USING ERRCODE = '22023';
  END IF;
  -- SECURITY DEFINER bypassa RLS => o gate mora AQUI, na fronteira.
  IF NOT (coalesce(auth.role(), '') = 'service_role' OR session_user IN ('postgres', 'supabase_admin')
          OR coalesce(public.fin_user_can_access(p_company), false)) THEN
    RAISE EXCEPTION 'banco_conciliacao_classificar: sem acesso financeiro a empresa %', p_company USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.banco_conta bc WHERE bc.id = p_banco_conta_id AND bc.company = p_company) THEN
    RAISE EXCEPTION 'banco_conciliacao_classificar: conta % nao pertence a empresa %', p_banco_conta_id, p_company USING ERRCODE = '22023';
  END IF;

  -- escritor unico por conta: duas classificacoes da mesma conta se enfileiram
  PERFORM pg_advisory_xact_lock(hashtextextended('banco_conciliacao:' || p_banco_conta_id::text, 0));

  DROP TABLE IF EXISTS pg_temp._bc_linha, pg_temp._bc_baixa, pg_temp._bc_res, pg_temp._bc_cand;

  -- linhas a (re)classificar: as do periodo que ainda nao tem decisao humana
  CREATE TEMP TABLE _bc_linha ON COMMIT DROP AS
  SELECT l.id, l.data, l.sentido, l.valor_centavos AS v, upper(l.descricao) AS d,
         public.banco_extrato_doc_digitos(l.descricao) AS doc,
         -- QUALQUER documento do texto (nao so o unico): uma linha com o CPF do socio E outro documento
         -- nao pode escapar da exclusao (Codex P1, 2026-12-13)
         EXISTS (SELECT 1 FROM public.banco_contraparte_apelido a
                  WHERE a.company = p_company AND a.tipo = 'socio'
                    AND a.doc_digitos = ANY (public.banco_extrato_docs_digitos(l.descricao))) AS socio
    FROM public.banco_extrato_linha l
   WHERE l.banco_conta_id = p_banco_conta_id AND l.company = p_company
     AND l.data BETWEEN p_inicio AND p_fim
     AND NOT EXISTS (SELECT 1 FROM public.banco_conciliacao c
                      WHERE c.banco_extrato_linha_id = l.id AND c.decidido_em IS NOT NULL);

  -- solta as baixas que ESTAS linhas seguravam (a reclassificacao pode trocar o vinculo)
  DELETE FROM public.banco_conciliacao_baixa cb USING _bc_linha x
   WHERE cb.banco_extrato_linha_id = x.id;

  -- baixas candidatas = a regra v1 do realizado (banco_extrato_omie_dia), restrita a baixa COM nCodBaixa:
  -- otica CONTA_CORRENTE_*, natureza de caixa, versao vencedora por nCodBaixa ANTES do filtro de valor,
  -- sem titulo cancelado, sem transferencia interna da mesma conta bancaria, nao ausente do Omie e
  -- nao vinculada a OUTRA linha. E mais (Codex P1, 2026-12-13):
  --   * baixa que o titulo vigente NAO sustenta fica de fora — a mesma regra do DFC realizado
  --     (20261127003000): titulo relido com nValPago = 0, ou >= 2 baixas somando mais que o liquido vigente
  --     (baixa cancelada que ficou no espelho ao lado da que valeu: qual sobra e arbitrario -> todas saem);
  --   * baixa de titulo ja comprometido por baixa_proposta de OUTRA linha (decidida ou fora do periodo)
  --     fica de fora: a baixa que nasce dessa proposta nao pode sustentar uma 2a linha.
  CREATE TEMP TABLE _bc_baixa ON COMMIT DROP AS
  WITH contas AS (
    SELECT bco.company, bco.omie_ncodcc FROM public.banco_conta_omie bco WHERE bco.banco_conta_id = p_banco_conta_id
  ),
  vencedoras_empresa AS (
    SELECT DISTINCT ON (m.omie_ncodbaixa) m.omie_codigo_lancamento, m.categoria_descricao, m.valor
      FROM public.fin_movimentacoes m
     WHERE m.company = p_company AND m.categoria_descricao IN ('CONTA_CORRENTE_REC', 'CONTA_CORRENTE_PAG')
       AND m.omie_ncodbaixa IS NOT NULL
     ORDER BY m.omie_ncodbaixa, (m.omie_ncodmov < 0) DESC, m.updated_at DESC, m.created_at DESC, m.id DESC
  ),
  soma_titulo AS (
    SELECT v.omie_codigo_lancamento, v.categoria_descricao, sum(v.valor) AS soma, count(*) AS n
      FROM vencedoras_empresa v
     WHERE v.valor > 0 AND v.omie_codigo_lancamento IS NOT NULL
     GROUP BY 1, 2
  ),
  titulo_vigente AS (
    SELECT DISTINCT ON (t.omie_codigo_lancamento, t.categoria_descricao)
           t.omie_codigo_lancamento,
           CASE t.categoria_descricao WHEN 'CONTA_A_RECEBER' THEN 'CONTA_CORRENTE_REC' ELSE 'CONTA_CORRENTE_PAG' END AS cc_categoria,
           t.resumo_val_pago AS pago, t.resumo_val_liquido AS liquido
      FROM public.fin_movimentacoes t
     WHERE t.company = p_company AND t.categoria_descricao IN ('CONTA_A_RECEBER', 'CONTA_A_PAGAR')
       AND t.resumo_lido_em IS NOT NULL AND t.omie_codigo_lancamento IS NOT NULL
     ORDER BY t.omie_codigo_lancamento, t.categoria_descricao, t.resumo_lido_em DESC, t.updated_at DESC, t.created_at DESC, t.id DESC
  ),
  cc AS (
    SELECT m.*, row_number() OVER (PARTITION BY m.company, m.omie_ncodbaixa
                                   ORDER BY (m.omie_ncodmov < 0) DESC, m.updated_at DESC, m.created_at DESC, m.id DESC) AS rn
      FROM public.fin_movimentacoes m
      JOIN contas c ON c.company = m.company AND c.omie_ncodcc = m.omie_ncodcc
     WHERE m.categoria_descricao IN ('CONTA_CORRENTE_REC', 'CONTA_CORRENTE_PAG')
       AND m.omie_ncodbaixa IS NOT NULL
  )
  SELECT a.omie_ncodbaixa AS ncodbaixa, a.omie_codigo_lancamento AS codlanc,
         CASE a.categoria_descricao WHEN 'CONTA_CORRENTE_REC' THEN 'C' ELSE 'D' END::char(1) AS sentido,
         round(a.valor * 100)::bigint AS v,
         COALESCE(a.data_credito_omie, a.data_pagamento_omie) AS data,
         a.natureza, a.tipo_documento, false AS usada
    FROM cc a
   WHERE a.rn = 1
     AND a.valor > 0
     AND a.ausente_omie_desde IS NULL
     AND a.natureza IN ('BAXR', 'APBR', 'TRAR', 'EXTR', 'BAXP', 'APEP', 'TRAP', 'EXTP')
     AND COALESCE(a.data_credito_omie, a.data_pagamento_omie) BETWEEN p_inicio - (c_janela + 1) AND p_fim + c_janela
     AND NOT (a.natureza IN ('BAXR', 'APBR') AND EXISTS (
            SELECT 1 FROM public.fin_contas_receber r
             WHERE r.company = a.company AND r.omie_codigo_lancamento = a.omie_codigo_lancamento
               AND r.status_titulo NOT IN ('RECEBIDO', 'PAGTO PARCIAL')))
     AND NOT (a.natureza = 'BAXP' AND EXISTS (
            SELECT 1 FROM public.fin_contas_pagar p
             WHERE p.company = a.company AND p.omie_codigo_lancamento = a.omie_codigo_lancamento
               AND p.status_titulo NOT IN ('PAGO', 'PAGTO PARCIAL')))
     AND NOT (a.natureza IN ('TRAP', 'TRAR') AND EXISTS (
            SELECT 1 FROM public.fin_movimentacoes o
              JOIN contas c2 ON c2.company = o.company AND c2.omie_ncodcc = o.omie_ncodcc
             WHERE o.company = a.company
               AND o.natureza = CASE a.natureza WHEN 'TRAP' THEN 'TRAR' ELSE 'TRAP' END
               AND o.omie_ncodcc <> a.omie_ncodcc
               AND o.valor = a.valor
               AND COALESCE(o.data_credito_omie, o.data_pagamento_omie) = COALESCE(a.data_credito_omie, a.data_pagamento_omie)))
     AND NOT EXISTS (SELECT 1 FROM public.banco_conciliacao_baixa cb
                      WHERE cb.company = a.company AND cb.omie_ncodbaixa = a.omie_ncodbaixa)
     AND NOT EXISTS (SELECT 1 FROM titulo_vigente tv
                      WHERE tv.omie_codigo_lancamento = a.omie_codigo_lancamento AND tv.cc_categoria = a.categoria_descricao
                        AND tv.pago = 0)
     AND NOT EXISTS (SELECT 1 FROM soma_titulo st JOIN titulo_vigente tv
                         ON tv.omie_codigo_lancamento = st.omie_codigo_lancamento AND tv.cc_categoria = st.categoria_descricao
                      WHERE st.omie_codigo_lancamento = a.omie_codigo_lancamento AND st.categoria_descricao = a.categoria_descricao
                        AND st.n >= 2 AND st.soma > tv.liquido + 0.01)
     AND NOT EXISTS (SELECT 1 FROM public.banco_conciliacao c
                      WHERE c.company = a.company AND c.estado = 'baixa_proposta'
                        AND c.alvo_omie_codigo_lancamento = a.omie_codigo_lancamento
                        AND NOT EXISTS (SELECT 1 FROM _bc_linha l2 WHERE l2.id = c.banco_extrato_linha_id));
  CREATE UNIQUE INDEX ON _bc_baixa (ncodbaixa);

  CREATE TEMP TABLE _bc_res (
    linha_id     uuid PRIMARY KEY,
    estado       text NOT NULL,
    regra_codigo text NOT NULL,
    regra_versao integer NOT NULL,
    motivo       text,
    alvo_tipo    text,
    alvo_baixa   bigint,
    alvo_titulo  bigint,
    categoria    text,
    diferenca    bigint,
    composicao   jsonb NOT NULL DEFAULT '{}'::jsonb,
    baixas       bigint[]
  ) ON COMMIT DROP;

  -- 1. contraparte (R1). Documento do texto = apelido do tipo da regra.
  INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, alvo_tipo, categoria, composicao)
  SELECT DISTINCT ON (x.id) x.id, g.estado_resultante, g.codigo, g.versao, 'lanc_cc_proposto', g.categoria,
         jsonb_build_object('contraparte_tipo', a.tipo, 'apelido_id', a.id)
    FROM _bc_linha x
    JOIN public.banco_contraparte_apelido a ON a.company = p_company AND a.doc_digitos = x.doc
    JOIN public.banco_regra g ON g.ativa AND g.etapa = 'contraparte' AND g.apelido_tipo = a.tipo
                             AND (g.sentido IS NULL OR g.sentido = x.sentido) AND x.d ~ g.padrao
   WHERE g.estado_resultante = 'lancamento_proposto'
   ORDER BY x.id, g.prioridade, g.codigo;
  -- o socio NUNCA vai para a busca de baixa/titulo: sem regra que o explique, fica sem evidencia
  INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, motivo)
  SELECT x.id, 'sem_evidencia', 'CONTRAPARTE_SOCIO', c_motor, 'contraparte_socio_sem_regra'
    FROM _bc_linha x
   WHERE x.socio AND NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = x.id);

  -- 2. antes_busca: padrao inequivoco
  INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, motivo, alvo_tipo, categoria)
  SELECT DISTINCT ON (x.id) x.id, g.estado_resultante, g.codigo, g.versao, g.motivo,
         CASE WHEN g.estado_resultante = 'lancamento_proposto' THEN 'lanc_cc_proposto' END, g.categoria
    FROM _bc_linha x
    JOIN public.banco_regra g ON g.ativa AND g.etapa = 'antes_busca'
                             AND (g.sentido IS NULL OR g.sentido = x.sentido) AND x.d ~ g.padrao
   WHERE NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = x.id)
   ORDER BY x.id, g.prioridade, g.codigo;

  -- 3. par_estorno: cada linha do padrao pega a perna oposta MAIS PROXIMA (mesmo valor, ate janela_dias,
  --    nunca depois dela), uma vez so.
  FOR x IN
    SELECT l.id, l.data, l.v, l.sentido, g.codigo, g.versao, g.categoria, g.padrao_par, g.janela_dias
      FROM _bc_linha l
      JOIN public.banco_regra g ON g.ativa AND g.etapa = 'par_estorno' AND g.sentido = l.sentido AND l.d ~ g.padrao
     WHERE NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = l.id)
     ORDER BY l.data, l.v DESC, l.id, g.prioridade, g.codigo
  LOOP
    CONTINUE WHEN EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = x.id);
    SELECT o.id INTO y
      FROM _bc_linha o
     WHERE o.sentido <> x.sentido AND o.v = x.v AND o.d ~ x.padrao_par
       AND o.data BETWEEN x.data - x.janela_dias AND x.data
       AND NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = o.id)
     ORDER BY x.data - o.data, o.id
     LIMIT 1;
    CONTINUE WHEN NOT FOUND;
    INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, alvo_tipo, categoria, composicao) VALUES
      (x.id, 'lancamento_proposto', x.codigo, x.versao, 'lanc_cc_proposto', x.categoria, jsonb_build_object('par_linha_id', y.id)),
      (y.id, 'lancamento_proposto', x.codigo, x.versao, 'lanc_cc_proposto', x.categoria, jsonb_build_object('par_linha_id', x.id));
  END LOOP;

  -- 4a. baixa com valor e data exatos (todas as linhas antes do +-3, como o motor nativo)
  FOR x IN SELECT l.* FROM _bc_linha l WHERE NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = l.id)
            ORDER BY l.data, l.v DESC, l.id LOOP
    SELECT k.ncodbaixa, k.codlanc, count(*) OVER () AS n INTO b
      FROM _bc_baixa k
     WHERE NOT k.usada AND k.sentido = x.sentido AND k.v = x.v AND k.data = x.data
     ORDER BY k.ncodbaixa LIMIT 1;
    CONTINUE WHEN NOT FOUND;
    UPDATE _bc_baixa SET usada = true WHERE ncodbaixa = b.ncodbaixa;
    INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, alvo_tipo, alvo_baixa, alvo_titulo, diferenca, composicao, baixas)
    VALUES (x.id, 'ja_registrado', 'BAIXA_EXATA', c_motor, 'baixa', b.ncodbaixa, b.codlanc, 0,
            jsonb_build_object('baixas', jsonb_build_array(b.ncodbaixa), 'candidatos_equivalentes', b.n), ARRAY[b.ncodbaixa]);
  END LOOP;

  -- 4b. valor exato, data +-3 dias (a mais proxima)
  FOR x IN SELECT l.* FROM _bc_linha l WHERE NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = l.id)
            ORDER BY l.data, l.v DESC, l.id LOOP
    SELECT k.ncodbaixa, k.codlanc, k.data, count(*) OVER () AS n INTO b
      FROM _bc_baixa k
     WHERE NOT k.usada AND k.sentido = x.sentido AND k.v = x.v AND abs(k.data - x.data) <= c_janela
     ORDER BY abs(k.data - x.data), k.data, k.ncodbaixa LIMIT 1;
    CONTINUE WHEN NOT FOUND;
    UPDATE _bc_baixa SET usada = true WHERE ncodbaixa = b.ncodbaixa;
    INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, alvo_tipo, alvo_baixa, alvo_titulo, diferenca, composicao, baixas)
    VALUES (x.id, 'ja_registrado', 'BAIXA_DATA_3D', c_motor, 'baixa', b.ncodbaixa, b.codlanc, 0,
            jsonb_build_object('baixas', jsonb_build_array(b.ncodbaixa), 'dias_de_diferenca', b.data - x.data,
                               'candidatos_equivalentes', b.n), ARRAY[b.ncodbaixa]);
  END LOOP;

  -- 4c. grupo de 2 ou 3 baixas (mesmo sentido, de 3 dias antes ate o dia) cuja soma bate EXATO, e e a UNICA
  --     combinacao que bate. Duas ou mais combinacoes -> sem_evidencia (qual delas e arbitrario).
  FOR x IN SELECT l.* FROM _bc_linha l WHERE NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = l.id)
            ORDER BY l.data, l.v DESC, l.id LOOP
    DROP TABLE IF EXISTS pg_temp._bc_cand;
    CREATE TEMP TABLE _bc_cand ON COMMIT DROP AS
      SELECT k.ncodbaixa, k.v FROM _bc_baixa k
       WHERE NOT k.usada AND k.sentido = x.sentido AND k.v < x.v AND k.data BETWEEN x.data - c_janela AND x.data;
    SELECT count(*), min(s.ids) INTO v_n, v_sub FROM (
      SELECT ARRAY[a.ncodbaixa, c.ncodbaixa] AS ids FROM _bc_cand a JOIN _bc_cand c
          ON a.ncodbaixa < c.ncodbaixa AND a.v + c.v = x.v
      UNION ALL
      SELECT ARRAY[a.ncodbaixa, c.ncodbaixa, e.ncodbaixa] FROM _bc_cand a
        JOIN _bc_cand c ON a.ncodbaixa < c.ncodbaixa AND a.v + c.v < x.v
        JOIN _bc_cand e ON c.ncodbaixa < e.ncodbaixa AND a.v + c.v + e.v = x.v
      LIMIT 2) s;
    IF v_n = 1 THEN
      UPDATE _bc_baixa SET usada = true WHERE ncodbaixa = ANY (v_sub);
      INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, alvo_tipo, diferenca, composicao, baixas)
      VALUES (x.id, 'ja_registrado', 'BAIXA_GRUPO', c_motor, 'grupo_baixas', 0,
              jsonb_build_object('baixas', to_jsonb(v_sub)), v_sub);
    ELSIF v_n > 1 THEN
      INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, motivo)
      VALUES (x.id, 'sem_evidencia', 'BAIXA_GRUPO', c_motor, 'grupo_ambiguo');
    END IF;
  END LOOP;

  -- 5. titulo em aberto UNICO, valor exato e referencia verificavel. Socio ja saiu (etapa 1).
  FOR x IN SELECT l.* FROM _bc_linha l
            WHERE l.doc IS NOT NULL AND NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = l.id)
            ORDER BY l.data, l.v DESC, l.id LOOP
    SELECT count(*), min(t.codlanc) INTO v_nt, v_alvo FROM (
      SELECT r.omie_codigo_lancamento AS codlanc
        FROM public.fin_contas_receber r
       WHERE x.sentido = 'C' AND r.company = p_company
         AND r.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE') AND r.ausente_omie_desde IS NULL
         AND round(r.saldo * 100)::bigint = x.v
         AND (regexp_replace(coalesce(r.cnpj_cpf, ''), '[^0-9]', '', 'g') = x.doc
              OR EXISTS (SELECT 1 FROM public.banco_contraparte_apelido a
                          WHERE a.company = p_company AND a.doc_digitos = x.doc AND a.tipo = 'cliente'
                            AND a.omie_codigo_cliente = r.omie_codigo_cliente))
      UNION
      SELECT p.omie_codigo_lancamento
        FROM public.fin_contas_pagar p
       WHERE x.sentido = 'D' AND p.company = p_company
         AND p.status_titulo IN ('A VENCER', 'ATRASADO', 'VENCE HOJE') AND p.ausente_omie_desde IS NULL
         AND p.excluido_omie_em IS NULL
         AND round(p.saldo * 100)::bigint = x.v
         AND (regexp_replace(coalesce(p.cnpj_cpf, ''), '[^0-9]', '', 'g') = x.doc
              OR EXISTS (SELECT 1 FROM public.banco_contraparte_apelido a
                          WHERE a.company = p_company AND a.doc_digitos = x.doc AND a.tipo = 'fornecedor'
                            AND a.omie_codigo_cliente = p.omie_codigo_cliente_fornecedor))
    ) t
    WHERE t.codlanc IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.alvo_titulo = t.codlanc AND r.estado = 'baixa_proposta')
      AND NOT EXISTS (SELECT 1 FROM public.banco_conciliacao c
                       WHERE c.company = p_company AND c.estado = 'baixa_proposta' AND c.alvo_omie_codigo_lancamento = t.codlanc
                         AND NOT EXISTS (SELECT 1 FROM _bc_linha l2 WHERE l2.id = c.banco_extrato_linha_id));
    IF v_nt = 1 THEN
      INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, alvo_tipo, alvo_titulo, diferenca, composicao)
      VALUES (x.id, 'baixa_proposta', 'TITULO_UNICO', c_motor, 'titulo', v_alvo, 0,
              jsonb_build_object('titulo', v_alvo, 'referencia', 'documento_do_texto'));
    ELSIF v_nt > 1 THEN
      INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, motivo)
      VALUES (x.id, 'sem_evidencia', 'TITULO_UNICO', c_motor, 'titulo_ambiguo');
    END IF;
  END LOOP;

  -- 6. depois_busca
  INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, motivo, alvo_tipo, categoria)
  SELECT DISTINCT ON (x.id) x.id, g.estado_resultante, g.codigo, g.versao, g.motivo,
         CASE WHEN g.estado_resultante = 'lancamento_proposto' THEN 'lanc_cc_proposto' END, g.categoria
    FROM _bc_linha x
    JOIN public.banco_regra g ON g.ativa AND g.etapa = 'depois_busca'
                             AND (g.sentido IS NULL OR g.sentido = x.sentido) AND x.d ~ g.padrao
   WHERE NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = x.id)
   ORDER BY x.id, g.prioridade, g.codigo;

  -- 7. aproximado: so SUGESTAO (nao vincula a baixa); a diferenca sem composicao nao vira estado proprio
  INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, motivo, diferenca, composicao)
  SELECT DISTINCT ON (x.id) x.id, 'sem_evidencia', 'APROXIMADO', c_motor, 'aproximado_sem_composicao', x.v - k.v,
         jsonb_build_object('sugestao_baixa', k.ncodbaixa, 'diferenca_centavos', x.v - k.v)
    FROM _bc_linha x
    JOIN _bc_baixa k ON NOT k.usada AND k.sentido = x.sentido AND abs(k.data - x.data) <= c_janela
                    AND abs(k.v - x.v) * 10 <= x.v
   WHERE NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = x.id)
   ORDER BY x.id, abs(k.v - x.v), abs(k.data - x.data), k.ncodbaixa;

  -- 8. resto
  INSERT INTO _bc_res (linha_id, estado, regra_codigo, regra_versao, motivo)
  SELECT x.id, 'sem_evidencia', 'SEM_CANDIDATO', c_motor, 'sem_candidato'
    FROM _bc_linha x WHERE NOT EXISTS (SELECT 1 FROM _bc_res r WHERE r.linha_id = x.id);

  IF (SELECT count(*) FROM _bc_res) <> (SELECT count(*) FROM _bc_linha) THEN
    RAISE EXCEPTION 'banco_conciliacao_classificar: invariante quebrada (% linhas, % resultados)',
      (SELECT count(*) FROM _bc_linha), (SELECT count(*) FROM _bc_res) USING ERRCODE = 'P0001';
  END IF;

  -- log: so o que mudou (estado, regra ou alvo)
  INSERT INTO public.banco_conciliacao_evento (company, banco_conta_id, banco_extrato_linha_id, de_estado, para_estado,
                                               regra_codigo, regra_versao, motivo, ator, origem)
  SELECT p_company, p_banco_conta_id, r.linha_id, c.estado, r.estado, r.regra_codigo, r.regra_versao, r.motivo,
         auth.uid(), 'classificador'
    FROM _bc_res r
    LEFT JOIN public.banco_conciliacao c ON c.banco_extrato_linha_id = r.linha_id
   WHERE c.id IS NULL
      OR (c.estado, c.regra_codigo, c.regra_versao, c.motivo, c.alvo_omie_ncodbaixa, c.alvo_omie_codigo_lancamento)
         IS DISTINCT FROM (r.estado, r.regra_codigo, r.regra_versao, r.motivo, r.alvo_baixa, r.alvo_titulo)
   ORDER BY r.linha_id;

  -- apaga e regrava (em vez de UPSERT linha a linha): duas linhas que TROCAM de titulo violariam o UNIQUE parcial
  -- de baixa_proposta no meio do UPDATE (Codex P1, 2026-12-13). classificado_em = a ultima rodada que avaliou a linha.
  DELETE FROM public.banco_conciliacao c USING _bc_res r
   WHERE c.banco_extrato_linha_id = r.linha_id AND c.decidido_em IS NULL;

  INSERT INTO public.banco_conciliacao (company, banco_conta_id, banco_extrato_linha_id, estado, regra_codigo, regra_versao,
                                             motivo, alvo_tipo, alvo_omie_ncodbaixa, alvo_omie_codigo_lancamento,
                                             categoria_proposta, diferenca_centavos, composicao, classificado_em)
  SELECT p_company, p_banco_conta_id, r.linha_id, r.estado, r.regra_codigo, r.regra_versao, r.motivo, r.alvo_tipo,
         r.alvo_baixa, r.alvo_titulo, r.categoria, r.diferenca, r.composicao, now()
    FROM _bc_res r;

  INSERT INTO public.banco_conciliacao_baixa (banco_extrato_linha_id, company, omie_ncodbaixa)
  SELECT r.linha_id, p_company, u.ncodbaixa
    FROM _bc_res r CROSS JOIN LATERAL unnest(r.baixas) AS u(ncodbaixa)
   WHERE r.baixas IS NOT NULL;

  RETURN QUERY
  SELECT r.estado, count(*)::integer, sum(l.v)::bigint
    FROM _bc_res r JOIN _bc_linha l ON l.id = r.linha_id
   GROUP BY r.estado
   ORDER BY r.estado;
END
$fn$;
COMMENT ON FUNCTION public.banco_conciliacao_classificar(text, uuid, date, date) IS
  'banco_conciliacao_f2: classifica as linhas do extrato (ja_registrado/baixa_proposta/lancamento_proposto/sem_evidencia), so leitura do espelho Omie.';
REVOKE ALL ON FUNCTION public.banco_conciliacao_classificar(text, uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.banco_conciliacao_classificar(text, uuid, date, date) TO authenticated, service_role;

-- ── SECAO 4 — seed das regras v1 ─────────────────────────────────────────────────────────────
-- Padroes do OFX Itau (Oben out/2026, prefixos conferidos em banco_extrato_linha). Nenhum documento aqui.
INSERT INTO public.banco_regra (codigo, versao, etapa, sentido, padrao, padrao_par, janela_dias, apelido_tipo,
                                estado_resultante, categoria, motivo, prioridade, descricao) VALUES
  ('R1_SOCIO_RETIRADA', 1, 'contraparte', 'D', '^PIX ENVIADO', NULL, NULL, 'socio',
   'lancamento_proposto', 'Retirada do sócio', NULL, 10,
   'R1 (founder 2026-12-12): PIX enviado ao CPF do socio = retirada do socio.'),
  ('R1_SOCIO_ENTRADA', 1, 'contraparte', 'C', '^PIX (RECEBIDO|QR)', NULL, NULL, 'socio',
   'lancamento_proposto', 'Conta corrente do sócio – entrada', NULL, 11,
   'R1 espelho: PIX recebido do CPF do socio; classificacao final pendente com a contabilidade.'),
  ('DESCONTO_DUPLICATAS', 1, 'antes_busca', NULL,
   '^(DESCONTO DUPLIC|DESC DP BAIXA|BX TIT DESC|TIT DESC PG|JR MORA DESC|EST DESC DP)', NULL, NULL, NULL,
   'sem_evidencia', NULL, 'desconto_nao_modelado', 20,
   'Operacao de desconto de duplicatas no Itau: fora do livro ate a contabilidade decidir a modelagem.'),
  ('TARIFA', 1, 'antes_busca', 'D', '^TAR', NULL, NULL, NULL,
   'lancamento_proposto', 'Tarifas bancárias', NULL, 30, 'Tarifa bancaria (prefixo TAR).'),
  ('IOF', 1, 'antes_busca', 'D', '^IOF', NULL, NULL, NULL,
   'lancamento_proposto', 'IOF', NULL, 31, 'IOF cobrado na conta.'),
  ('DARF_ESTORNO', 1, 'par_estorno', 'C', '^EST REC FED', '^DA REC FED', 5, NULL,
   'lancamento_proposto', 'DARF estornado (par que se anula)', NULL, 40,
   'DARF debitado e estornado com o mesmo valor em ate 5 dias: as duas pernas se anulam.'),
  ('CAPITAL_GIRO', 1, 'depois_busca', 'D', '(^| )GIRO( |$)', NULL, NULL, NULL,
   'lancamento_proposto', 'Capital de giro – parcela e juros', NULL, 50,
   'Parcela/juros de capital de giro sem baixa de CP correspondente no Omie.')
ON CONFLICT (codigo, versao) DO NOTHING;

-- ── SECAO 5 — POS ────────────────────────────────────────────────────────────────────────────
DO $post$
DECLARE
  v_t text;
BEGIN
  FOREACH v_t IN ARRAY ARRAY['banco_regra','banco_contraparte_apelido','banco_conciliacao',
                             'banco_conciliacao_baixa','banco_conciliacao_evento'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND c.relname = v_t AND c.relrowsecurity) THEN
      RAISE EXCEPTION 'POSTCONDICAO FALHOU: public.% ausente ou sem RLS — dado financeiro exposto entre empresas.', v_t;
    END IF;
    IF (SELECT count(*) FROM pg_policies WHERE schemaname = 'public' AND tablename = v_t) <> 1
       OR EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = v_t AND cmd <> 'SELECT') THEN
      RAISE EXCEPTION 'POSTCONDICAO FALHOU: public.% deveria ter exatamente 1 policy, de SELECT.', v_t;
    END IF;
    IF has_table_privilege('anon', 'public.' || v_t, 'SELECT')
       OR has_table_privilege('authenticated', 'public.' || v_t, 'INSERT, UPDATE, DELETE, TRUNCATE')
       OR has_table_privilege('service_role', 'public.' || v_t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'POSTCONDICAO FALHOU: public.% com privilegio de escrita (ou leitura anon) — o escritor unico quebrou.', v_t;
    END IF;
  END LOOP;

  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.banco_conciliacao_classificar(text, uuid, date, date)'::regprocedure
                                         AND prosecdef) THEN
    RAISE EXCEPTION 'POSTCONDICAO FALHOU: banco_conciliacao_classificar ausente ou sem SECURITY DEFINER.';
  END IF;
  IF has_function_privilege('anon', 'public.banco_conciliacao_classificar(text, uuid, date, date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.banco_extrato_doc_digitos(text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.banco_extrato_doc_digitos(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POSTCONDICAO FALHOU: EXECUTE aberto a anon (classificar) ou a API (doc_digitos).';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.banco_conciliacao_classificar(text, uuid, date, date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POSTCONDICAO FALHOU: authenticated sem EXECUTE em banco_conciliacao_classificar.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'banco_conciliacao_baixa_exclusiva_key' AND contype = 'u')
     OR NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'banco_conciliacao_linha_key' AND contype = 'u') THEN
    RAISE EXCEPTION 'POSTCONDICAO FALHOU: UNIQUE por baixa ou por linha ausente — evidencia reutilizavel.';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.banco_conciliacao_evento'::regclass
                                        AND tgname LIKE 'banco_conciliacao_evento_imutavel_%' AND tgenabled <> 'D') <> 2 THEN
    RAISE EXCEPTION 'POSTCONDICAO FALHOU: log de eventos sem as 2 travas de append-only.';
  END IF;
  IF (SELECT count(*) FROM public.banco_regra
       WHERE versao = 1
         AND codigo IN ('R1_SOCIO_RETIRADA','R1_SOCIO_ENTRADA','DESCONTO_DUPLICATAS','TARIFA','IOF','DARF_ESTORNO','CAPITAL_GIRO')) <> 7 THEN
    RAISE EXCEPTION 'POSTCONDICAO FALHOU: seed das 7 regras v1 incompleto.';
  END IF;
END
$post$;
