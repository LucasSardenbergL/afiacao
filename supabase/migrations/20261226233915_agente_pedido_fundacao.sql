-- ============================================================
-- Agente de pedido por WhatsApp: tabelas, configuração DORMENTE, cliente com origem e expurgo dos campos novos
-- Fatia F1.1 do plano docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md (spec §6.3, §6.8, §6.9, §7).
--
-- Nada liga o agente: a configuração nasce com ativo = false, nenhum cron, edge ou RPC é criado, e nenhuma tabela
-- tem gatilho que escreva em pedido. Quem usa isto são a F1.2 (triagem) e a F1.6 (gravação).
--
-- O que muda no que já existe:
--   · public.whatsapp_cliente_do_telefone passa a ler private.whatsapp_cliente_do_telefone_com_origem, que tem o
--     corpo de antes e devolve também DE ONDE veio o cliente. Mesmo resultado, mesma assinatura, mesmo ACL.
--   · private.expurgar_conteudo_conversas ganha dois efeitos: linha.trecho_original e entrada.contato_nome. Os
--     demais ficam como na F0.1.
--
-- Retenção legal: a entrada pode juntar mensagens de DUAS conversas (o mesmo celular com e sem o 9). O conteúdo
-- fica se QUALQUER uma delas estiver em legal_hold, não só a de entrada.conversation_id.
--
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-agente-pedido-fundacao.sh.
-- ============================================================

-- TRAVA → PRE → REPLACE → PÓS (database.md §4, "A PRE anti-deriva TRAVA antes de ler")
DO $trava$
BEGIN
  ALTER FUNCTION public.whatsapp_cliente_do_telefone(text) STABLE;
  ALTER FUNCTION private.expurgar_conteudo_conversas(integer) VOLATILE;
END
$trava$;

-- PRE: corpos vivos lidos em produção via psql-ro em 2026-12-26, ou os desta migration. Outro → aborta.
DO $pre$
DECLARE r record; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.whatsapp_cliente_do_telefone(text)', 'a04f269291bdba54f18e9980d9db1b43', '371cd2a49dd68a0016e11c549f15cd79', false),
      ('private.expurgar_conteudo_conversas(integer)', 'c6e77903a41a7436863a6bb2627bf0e5', '74fe49d483af913234dee13a5647fe3e', false),
      ('private.whatsapp_cliente_do_telefone_com_origem(text)', NULL, 'c950a0713b8c732b0400d45dd94e88db', true)
    ) AS t(f, antes, depois, pode_faltar) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_md5 IS NULL AND r.pode_faltar THEN CONTINUE; END IF;
    IF v_md5 IS NULL OR (v_md5 IS DISTINCT FROM r.antes AND v_md5 IS DISTINCT FROM r.depois) THEN
      RAISE EXCEPTION 'PRE_AGENTE_FUNDACAO_FALHOU: corpo alheio ou ausente em % (md5 %); conciliar antes', r.f, v_md5;
    END IF;
  END LOOP;
END
$pre$;

-- ── 1) Configuração (uma linha, desligada) e o histórico de ligar e desligar ───────────────────────
CREATE TABLE IF NOT EXISTS public.agente_pedido_config (
  id                        boolean PRIMARY KEY DEFAULT true CHECK (id),
  ativo                     boolean NOT NULL DEFAULT false,
  modo                      text    NOT NULL DEFAULT 'sombra',
  telefone_da_conta         text,
  ligado_em                 timestamptz,
  desligado_em              timestamptz,
  silencio_inicial_seg      integer NOT NULL DEFAULT 180 CHECK (silencio_inicial_seg > 0),
  silencio_fechamento_min   integer NOT NULL DEFAULT 30  CHECK (silencio_fechamento_min > 0),
  idade_maxima_mensagem_min integer NOT NULL DEFAULT 720 CHECK (idade_maxima_mensagem_min > 0),
  prazo_leitura_min         integer NOT NULL DEFAULT 120 CHECK (prazo_leitura_min > 0),
  sentinela_min             integer NOT NULL DEFAULT 15  CHECK (sentinela_min > 0),
  updated_at                timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT apc_modo_valido CHECK (modo IN ('sombra', 'tela_de_venda', 'confirmacao')),
  CONSTRAINT apc_telefone_br CHECK (telefone_da_conta IS NULL OR telefone_da_conta ~ '^[1-9][0-9]{9,10}$'),
  CONSTRAINT apc_ligado_completo CHECK (NOT ativo OR (telefone_da_conta IS NOT NULL AND ligado_em IS NOT NULL))
);
COMMENT ON TABLE public.agente_pedido_config IS
  'Agente de pedido por WhatsApp: a chave. Nasce DESLIGADO. Liga no SQL Editor (founder): telefone_da_conta e '
  'ativo = true. O que chegou com o agente desligado não é lido.';
COMMENT ON COLUMN public.agente_pedido_config.ligado_em IS
  'Escrita só pelo gatilho: a hora em que ativo passou a verdadeiro (valor informado à mão é ignorado).';
COMMENT ON COLUMN public.agente_pedido_config.desligado_em IS
  'Escrita só pelo gatilho: a hora em que ativo passou a falso; nula enquanto ligado ou se nunca foi ligado.';

CREATE TABLE IF NOT EXISTS public.agente_pedido_config_historico (
  id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  ativo boolean NOT NULL,
  em    timestamptz NOT NULL DEFAULT clock_timestamp()
);
COMMENT ON TABLE public.agente_pedido_config_historico IS
  'Uma linha por troca de agente_pedido_config.ativo, escrita só pelo gatilho. Dá os intervalos em que o agente '
  'esteve desligado (desligado_em é anulado ao religar).';

-- ligado_em e desligado_em são SÓ do gatilho: um ligado_em escolhido à mão (ou a linha apagada e recriada) faria a
-- triagem ler o que chegou com o agente desligado. O histórico usa o MESMO instante.
CREATE OR REPLACE FUNCTION private.agente_pedido_config_carimbar()
RETURNS trigger
LANGUAGE plpgsql SET search_path = ''
AS $fn$
DECLARE
  v_agora timestamptz := clock_timestamp();
BEGIN
  NEW.updated_at := v_agora;
  IF TG_OP = 'INSERT' THEN
    NEW.ligado_em := CASE WHEN NEW.ativo THEN v_agora END;
    NEW.desligado_em := NULL;
  ELSIF NEW.ativo AND NOT OLD.ativo THEN
    NEW.ligado_em := v_agora;
    NEW.desligado_em := NULL;
  ELSIF OLD.ativo AND NOT NEW.ativo THEN
    NEW.ligado_em := OLD.ligado_em;
    NEW.desligado_em := v_agora;
  ELSE
    NEW.ligado_em := OLD.ligado_em;
    NEW.desligado_em := OLD.desligado_em;
  END IF;
  RETURN NEW;
END
$fn$;

CREATE OR REPLACE FUNCTION private.agente_pedido_config_historiar()
RETURNS trigger
LANGUAGE plpgsql SET search_path = ''
AS $fn$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.ativo THEN
      INSERT INTO public.agente_pedido_config_historico (ativo) VALUES (false);
    END IF;
  ELSIF NEW.ativo AND (TG_OP = 'INSERT' OR NOT OLD.ativo) THEN
    INSERT INTO public.agente_pedido_config_historico (ativo, em) VALUES (true, NEW.ligado_em);
  ELSIF TG_OP = 'UPDATE' AND OLD.ativo AND NOT NEW.ativo THEN
    INSERT INTO public.agente_pedido_config_historico (ativo, em) VALUES (false, NEW.desligado_em);
  END IF;
  RETURN NULL;
END
$fn$;
REVOKE ALL ON FUNCTION private.agente_pedido_config_carimbar()  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.agente_pedido_config_historiar() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE TRIGGER trg_agente_pedido_config_carimbar
  BEFORE INSERT OR UPDATE ON public.agente_pedido_config
  FOR EACH ROW EXECUTE FUNCTION private.agente_pedido_config_carimbar();
CREATE OR REPLACE TRIGGER trg_agente_pedido_config_historiar
  AFTER INSERT OR UPDATE OR DELETE ON public.agente_pedido_config
  FOR EACH ROW EXECUTE FUNCTION private.agente_pedido_config_historiar();

INSERT INTO public.agente_pedido_config (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

-- ── 2) Telefones internos: quem confirma e a equipe nunca viram entrada de cliente ─────────────────
CREATE TABLE IF NOT EXISTS public.agente_pedido_telefone_interno (
  telefone_chave text PRIMARY KEY,
  papel          text NOT NULL,
  nome           text NOT NULL,
  criado_em      timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT apti_telefone_br CHECK (telefone_chave ~ '^[1-9][0-9]{9,10}$'),
  CONSTRAINT apti_papel_valido CHECK (papel IN ('confirmador', 'equipe'))
);

-- ── 3) Entrada: as mensagens de um telefone até o silêncio ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.agente_pedido_entrada (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  telefone_chave       text NOT NULL,
  conversation_id      uuid NOT NULL REFERENCES public.whatsapp_conversations(id),
  cliente_user_id      uuid,
  cliente_origem       text,
  cliente_escolhido_em timestamptz,
  contato_nome         text,
  estado               text NOT NULL,
  resultado            text,
  motivo               text,
  versao               integer NOT NULL DEFAULT 0,
  mensagens_seq        integer NOT NULL DEFAULT 0,
  tentativas           integer NOT NULL DEFAULT 0,
  run_id               uuid,
  lease_ate            timestamptz,
  primeira_mensagem_em timestamptz NOT NULL,
  ultima_mensagem_em   timestamptz NOT NULL,
  rodada_desde         timestamptz,
  processada_em        timestamptz,
  fechada_em           timestamptz,
  criada_em            timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT ape_origem_valida CHECK (cliente_origem IN ('titular_unico', 'escolha_equipe')),
  CONSTRAINT ape_cliente_com_origem CHECK ((cliente_user_id IS NULL) = (cliente_origem IS NULL)),
  -- spec §6.3: a fila mostra "escolha da equipe em <data>", e a data é a da escolha que valeu nesta leitura
  CONSTRAINT ape_escolha_com_data CHECK (
    (cliente_escolhido_em IS NOT NULL) = (cliente_origem IS NOT DISTINCT FROM 'escolha_equipe')),
  CONSTRAINT ape_estado_valido CHECK (estado IN ('coletando', 'processando', 'processada', 'fechada')),
  CONSTRAINT ape_resultado_valido CHECK (resultado IN ('pedido', 'incerto', 'nao_pedido', 'nao_lida', 'antiga')),
  CONSTRAINT ape_motivo_valido CHECK (motivo IN (
    'cota_negada', 'transcricao_vazia', 'transcricao_falhou', 'midia_nao_suportada', 'midia_nao_baixada',
    'midia_parcial', 'modelo_falhou', 'saida_invalida', 'tentativas_esgotadas', 'sem_leitura_no_prazo',
    'agente_desligado')),
  -- "não consegui ler" sempre diz por quê
  CONSTRAINT ape_nao_lida_com_motivo CHECK (resultado IS DISTINCT FROM 'nao_lida' OR motivo IS NOT NULL)
);
COMMENT ON COLUMN public.agente_pedido_entrada.telefone_chave IS
  'A menor chave de private.whatsapp_linha_provada: a chave canônica da linha. NÃO usar whatsapp_consentimento_'
  'variantes aqui: na série 6 ela junta o celular com o fixo de outra pessoa numa entrada só.';
COMMENT ON COLUMN public.agente_pedido_entrada.contato_nome IS
  'Conteúdo do cliente: anulado em 90 dias por private.expurgar_conteudo_conversas, salvo legal_hold.';
COMMENT ON COLUMN public.agente_pedido_entrada.rodada_desde IS
  'A primeira mensagem ainda não lida (não a última); anulada quando a leitura é gravada.';

-- Camada 2 contra duplicata (spec §6.8): uma entrada não fechada por telefone.
CREATE UNIQUE INDEX IF NOT EXISTS agente_pedido_entrada_uma_aberta_idx
  ON public.agente_pedido_entrada (telefone_chave) WHERE estado <> 'fechada';
CREATE INDEX IF NOT EXISTS agente_pedido_entrada_conversa_idx ON public.agente_pedido_entrada (conversation_id);
CREATE INDEX IF NOT EXISTS agente_pedido_entrada_criada_idx   ON public.agente_pedido_entrada (criada_em);

-- ── 4) Destino de cada mensagem (exatamente um) ────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.agente_pedido_mensagem_destino (
  message_id uuid PRIMARY KEY REFERENCES public.whatsapp_messages(id) ON DELETE CASCADE,
  destino    text NOT NULL,
  entrada_id uuid REFERENCES public.agente_pedido_entrada(id),
  criado_em  timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT apmd_destino_valido CHECK (destino IN ('entrada', 'eco', 'interno')),
  CONSTRAINT apmd_entrada_so_no_destino_entrada CHECK ((destino = 'entrada') = (entrada_id IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS agente_pedido_mensagem_destino_entrada_idx
  ON public.agente_pedido_mensagem_destino (entrada_id);

-- ── 5) Rascunho: um por entrada e empresa ──────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.agente_pedido_rascunho (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entrada_id    uuid NOT NULL REFERENCES public.agente_pedido_entrada(id),
  empresa       text NOT NULL,
  estado        text NOT NULL,
  versao        integer NOT NULL,
  criado_em     timestamptz NOT NULL DEFAULT clock_timestamp(),
  atualizado_em timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT apr_empresa_valida CHECK (empresa IN ('oben', 'colacor', 'colacor_sc')),
  CONSTRAINT apr_estado_valido CHECK (estado IN ('pendente', 'retirado', 'expirado')),
  CONSTRAINT apr_um_por_empresa UNIQUE (entrada_id, empresa),
  -- alvo da chave composta de agente_pedido_linha
  CONSTRAINT apr_id_entrada UNIQUE (id, entrada_id)
);

-- ── 6) Linha: produto, quantidade e empresa são sinais de dinheiro, em coluna própria ──────────────
CREATE TABLE IF NOT EXISTS public.agente_pedido_linha (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entrada_id          uuid NOT NULL REFERENCES public.agente_pedido_entrada(id),
  rascunho_id         uuid,
  versao              integer NOT NULL,
  ordem               integer NOT NULL,
  tipo                text NOT NULL,
  trecho_original     text,
  product_id          uuid REFERENCES public.omie_products(id),
  servico_id          uuid REFERENCES public.omie_servicos(id),
  quantidade          numeric,
  quantidade_sugerida numeric,
  pendencia           text,
  candidatos          uuid[] NOT NULL DEFAULT '{}',
  CONSTRAINT apl_ordem_unica UNIQUE (entrada_id, versao, ordem),
  -- o rascunho é da MESMA entrada: linha nunca cai no rascunho de outro cliente
  CONSTRAINT apl_rascunho_da_entrada FOREIGN KEY (rascunho_id, entrada_id)
    REFERENCES public.agente_pedido_rascunho (id, entrada_id),
  CONSTRAINT apl_tipo_valido CHECK (tipo IN ('produto', 'servico')),
  CONSTRAINT apl_pendencia_valida CHECK (pendencia IN ('empresa', 'produto', 'sem_candidato', 'quantidade')),
  CONSTRAINT apl_quantidade_valida CHECK (quantidade IS NULL OR (quantidade > 0 AND quantidade < 1000000)),
  CONSTRAINT apl_sugerida_valida CHECK (quantidade_sugerida IS NULL
                                        OR (quantidade_sugerida > 0 AND quantidade_sugerida < 1000000)),
  -- COALESCE: com pendencia nula o IN daria NULL, e CHECK nulo PASSA (linha sem rascunho e sem pendência)
  CONSTRAINT apl_sem_rascunho_so_pendente CHECK (
    (rascunho_id IS NULL) = COALESCE(pendencia IN ('empresa', 'produto', 'sem_candidato'), false)),
  -- com rascunho, exatamente um item; sem rascunho, nenhum (nada foi decidido)
  CONSTRAINT apl_item_so_com_rascunho CHECK (
    num_nonnulls(product_id, servico_id) = CASE WHEN rascunho_id IS NULL THEN 0 ELSE 1 END),
  CONSTRAINT apl_item_do_tipo CHECK (
    (product_id IS NULL OR tipo = 'produto') AND (servico_id IS NULL OR tipo = 'servico')),
  -- no rascunho, quantidade nula é SEMPRE pendência visível, e só ela
  CONSTRAINT apl_sem_quantidade_e_pendencia CHECK (
    rascunho_id IS NULL OR (quantidade IS NULL) = (pendencia IS NOT DISTINCT FROM 'quantidade'))
);
COMMENT ON COLUMN public.agente_pedido_linha.trecho_original IS
  'Conteúdo do cliente: anulado em 90 dias por private.expurgar_conteudo_conversas, salvo legal_hold.';
COMMENT ON COLUMN public.agente_pedido_linha.quantidade IS
  'Só o que o cliente DISSE. Nula quando ele não disse (nunca 1); o palpite do modelo vai em quantidade_sugerida.';
COMMENT ON COLUMN public.agente_pedido_linha.candidatos IS 'Ids de omie_products, só para exibição.';
CREATE INDEX IF NOT EXISTS agente_pedido_linha_rascunho_idx ON public.agente_pedido_linha (rascunho_id);

-- ── 7) Eventos: um por mudança de estado ───────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.agente_pedido_evento (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  entrada_id  uuid REFERENCES public.agente_pedido_entrada(id),
  message_id  uuid REFERENCES public.whatsapp_messages(id) ON DELETE CASCADE,
  rascunho_id uuid,
  tipo        text NOT NULL,
  de          text,
  para        text,
  ator        text NOT NULL,
  detalhe     jsonb NOT NULL DEFAULT '{}'::jsonb,
  criado_em   timestamptz NOT NULL DEFAULT clock_timestamp(),
  -- UM alvo só: a entrada, ou a mensagem quando não há entrada (eco, telefone interno). Com os dois, apagar a
  -- mensagem levaria junto o histórico da entrada. Abrir a fila não tem alvo.
  CONSTRAINT apev_com_alvo CHECK (
    num_nonnulls(entrada_id, message_id) = CASE WHEN tipo = 'fila_aberta' THEN 0 ELSE 1 END),
  CONSTRAINT apev_rascunho_com_entrada CHECK (rascunho_id IS NULL OR entrada_id IS NOT NULL),
  CONSTRAINT apev_rascunho_da_entrada FOREIGN KEY (rascunho_id, entrada_id)
    REFERENCES public.agente_pedido_rascunho (id, entrada_id)
);
COMMENT ON COLUMN public.agente_pedido_evento.ator IS '''triagem'', ''agente'' ou o user_id de quem agiu, como texto.';
COMMENT ON COLUMN public.agente_pedido_evento.detalhe IS
  'Só códigos e contagens. NUNCA texto, nome, telefone ou documento do cliente: esta tabela não é expurgada.';
CREATE INDEX IF NOT EXISTS agente_pedido_evento_entrada_idx ON public.agente_pedido_evento (entrada_id, id);
CREATE INDEX IF NOT EXISTS agente_pedido_evento_mensagem_idx ON public.agente_pedido_evento (message_id)
  WHERE message_id IS NOT NULL;

-- ── 8) RLS e privilégios: equipe lê; ninguém escreve pelo app ──────────────────────────────────────
-- service_role entra no REVOKE: o default do Supabase dá ALL a ele, e GRANT é aditivo.
DO $rls$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['agente_pedido_config', 'agente_pedido_config_historico', 'agente_pedido_telefone_interno',
                           'agente_pedido_entrada', 'agente_pedido_mensagem_destino', 'agente_pedido_rascunho',
                           'agente_pedido_linha', 'agente_pedido_evento'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_equipe_le', t);
    EXECUTE format($p$CREATE POLICY %I ON public.%I FOR SELECT TO authenticated
      USING (EXISTS (SELECT 1 FROM public.user_roles ur
                      WHERE ur.user_id = (SELECT auth.uid()) AND ur.role IN ('employee', 'master')))$p$,
      t || '_equipe_le', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated, service_role', t);
  END LOOP;
END
$rls$;
-- configuração, histórico e telefones internos: escrita só pelo SQL Editor. Destino: só a triagem (roda como o dono);
-- apagar um destino a faria contar a mesma mensagem duas vezes.
GRANT INSERT, UPDATE, DELETE ON public.agente_pedido_entrada, public.agente_pedido_rascunho, public.agente_pedido_linha TO service_role;
GRANT INSERT ON public.agente_pedido_evento TO service_role;  -- registro: só acrescenta
REVOKE ALL ON SEQUENCE public.agente_pedido_config_historico_id_seq, public.agente_pedido_evento_id_seq
  FROM PUBLIC, anon, authenticated, service_role;

-- ── 9) Cliente do telefone, com a origem ───────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION private.whatsapp_cliente_do_telefone_com_origem(p_chave text)
RETURNS TABLE (cliente uuid, origem text, escolhido_em timestamptz)
LANGUAGE sql STABLE SET search_path = public, pg_temp
AS $fn$
  WITH v AS (
    SELECT private.whatsapp_consentimento_variantes(p_chave) AS var
     WHERE p_chave ~ '^[0-9]{10,11}$'
       AND private.whatsapp_consentimento_chave(p_chave) = p_chave
  ), titular AS (
    SELECT DISTINCT pr.user_id AS u
      FROM v CROSS JOIN public.profiles pr
     WHERE pr.phone IS NOT NULL
       -- a chave exata sempre prova; a variante do 9 só prova quando os 8 dígitos começam em 7-9. Em 6 o número
       -- curto pode ser um FIXO de outra pessoa: (37) 6123-4567 não prova o celular (37) 96123-4567, nem o inverso
       AND private.whatsapp_consentimento_chave(pr.phone) = ANY (v.var)
       AND (private.whatsapp_consentimento_chave(pr.phone) = p_chave OR left(right(p_chave, 8), 1) <> '6')
  ), largo AS (
    SELECT k.u
      FROM v CROSS JOIN LATERAL unnest(public.whatsapp_vinculos_largos(p_chave)
                                       || private.whatsapp_consentimento_clientes_do_telefone(p_chave)) AS k(u)
     WHERE k.u IS NOT NULL
  ), unico AS (
    SELECT t.u FROM titular t
     WHERE (SELECT count(*) FROM titular) = 1
       AND NOT EXISTS (SELECT 1 FROM largo l WHERE l.u <> t.u)
  ), escolhido AS (
    -- sem titular único: o cliente que a equipe ESCOLHEU para a linha, enquanto a escolha valer
    SELECT CASE WHEN count(DISTINCT c.customer_user_id) = 1
                     AND bool_or(public.whatsapp_vinculo_confirmado(p_chave, c.customer_user_id,
                                                                    public.whatsapp_vinculos_largos(p_chave)))
                THEN (array_agg(c.customer_user_id))[1] END AS u
      FROM public.whatsapp_conversations c
     WHERE c.phone_key = ANY (private.whatsapp_linha_provada(p_chave)) AND c.customer_user_id IS NOT NULL
  )
  SELECT unico.u, 'titular_unico'::text, NULL::timestamptz FROM unico
  UNION ALL
  SELECT escolhido.u, 'escolha_equipe'::text,
         -- a escolha mais recente entre as que VALEM (mesmo critério de public.whatsapp_vinculo_confirmado)
         (SELECT max(ult.escolhido_em)
            FROM public.whatsapp_conversations cv
           CROSS JOIN LATERAL (SELECT vi.para, vi.candidatos, vi.escolhido_em FROM public.whatsapp_conversa_vinculos vi
                                WHERE vi.conversation_id = cv.id ORDER BY vi.id DESC LIMIT 1) AS ult
           WHERE cv.phone_key = ANY (private.whatsapp_linha_provada(p_chave)) AND cv.customer_user_id = escolhido.u
             AND ult.para = escolhido.u AND public.whatsapp_vinculos_largos(p_chave) <@ ult.candidatos)
    FROM escolhido
   WHERE escolhido.u IS NOT NULL AND NOT EXISTS (SELECT 1 FROM unico)
$fn$;
REVOKE ALL ON FUNCTION private.whatsapp_cliente_do_telefone_com_origem(text)
  FROM PUBLIC, anon, authenticated, service_role;

-- REPLACE preserva o ACL (service_role executa; anon e authenticated não). A PÓS confere.
CREATE OR REPLACE FUNCTION public.whatsapp_cliente_do_telefone(p_chave text)
RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
  -- fonte única: a versão com origem (titular único, ou escolha da equipe com a data)
  SELECT o.cliente FROM private.whatsapp_cliente_do_telefone_com_origem(p_chave) AS o
$fn$;

-- ── 10) Expurgo LGPD: o corpo da F0.1 mais os dois campos do agente ────────────────────────────────
CREATE OR REPLACE FUNCTION private.expurgar_conteudo_conversas(p_dias int DEFAULT 90)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_corte timestamptz;
  v_calls bigint;
  v_sessoes bigint;
  v_eventos bigint;
  v_msgs bigint;
  v_webhook bigint;
  v_call_log bigint;
  v_prospects bigint;
  v_agente_trechos bigint;
  v_agente_contatos bigint;
  v_entradas uuid[];
  v_conversas uuid[];
BEGIN
  IF p_dias IS NULL OR p_dias < 90 THEN
    RAISE EXCEPTION 'retencao_minima: p_dias=% < 90', p_dias USING ERRCODE = '22023';
  END IF;
  v_corte := now() - make_interval(days => p_dias);

  UPDATE public.farmer_calls
     SET transcript = NULL
   WHERE created_at < v_corte AND NOT legal_hold AND transcript IS NOT NULL;
  GET DIAGNOSTICS v_calls = ROW_COUNT;

  UPDATE public.farmer_copilot_sessions
     SET transcript_summary = NULL
   WHERE started_at < v_corte AND NOT legal_hold AND transcript_summary IS NOT NULL;
  GET DIAGNOSTICS v_sessoes = ROW_COUNT;

  UPDATE public.farmer_copilot_events e
     SET transcript_snippet = NULL
   WHERE e.created_at < v_corte AND e.transcript_snippet IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.farmer_copilot_sessions s WHERE s.id = e.session_id AND s.legal_hold);
  GET DIAGNOSTICS v_eventos = ROW_COUNT;

  UPDATE public.whatsapp_messages m
     SET body = NULL, transcript = NULL, media_url = NULL, media_id = NULL
   WHERE m.created_at < v_corte
     AND (m.body IS NOT NULL OR m.transcript IS NOT NULL OR m.media_url IS NOT NULL OR m.media_id IS NOT NULL)
     AND NOT EXISTS (SELECT 1 FROM public.whatsapp_conversations c WHERE c.id = m.conversation_id AND c.legal_hold);
  GET DIAGNOSTICS v_msgs = ROW_COUNT;

  -- O bruto sai pela data de recebimento: nenhum escritor marca o processamento do WhatsApp.
  DELETE FROM public.whatsapp_webhook_events
   WHERE received_at < v_corte;
  GET DIAGNOSTICS v_webhook = ROW_COUNT;

  -- O vínculo com o prospect sai junto com o número: senão o join devolveria nome e telefone.
  UPDATE public.call_log
     SET display_name = NULL, phone_raw = NULL, phone_normalized = NULL, source_payload = NULL, prospect_id = NULL
   WHERE started_at < v_corte AND NOT legal_hold
     AND (display_name IS NOT NULL OR phone_raw IS NOT NULL OR phone_normalized IS NOT NULL
          OR source_payload IS NOT NULL OR prospect_id IS NOT NULL);
  GET DIAGNOSTICS v_call_log = ROW_COUNT;

  -- Prospect criado há mais de p_dias e sem NENHUMA ligação vinculada restante (as antigas acabaram de
  -- perder o vínculo; as em legal hold o mantêm) → anonimizado.
  UPDATE public.telefonia_prospects p
     SET nome = NULL, empresa = NULL, telefone_normalizado = NULL, anonimizado_em = now()
   WHERE p.anonimizado_em IS NULL AND p.created_at < v_corte
     AND NOT EXISTS (SELECT 1 FROM public.call_log c WHERE c.prospect_id = p.id);
  GET DIAGNOSTICS v_prospects = ROW_COUNT;

  -- Agente de pedido: o conteúdo do cliente sai; o dado estruturado (produto, quantidade, estado) fica. A entrada
  -- pode juntar as duas conversas da linha (com e sem o 9): basta UMA em legal_hold para preservar.
  -- Primeiro trava, depois apaga SÓ o que travou, sem nunca esperar: conversa ocupada (retenção sendo ativada,
  -- mensagem chegando) deixa a entrada inteira para a próxima noite. Sem a trava, o conteúdo sairia com a retenção
  -- recém-confirmada; esperando, esta rotina e o registro de mensagens poderiam se travar um ao outro.
  v_entradas := ARRAY(
    SELECT e.id FROM public.agente_pedido_entrada e
     WHERE e.criada_em < v_corte
       AND (e.contato_nome IS NOT NULL OR EXISTS (SELECT 1 FROM public.agente_pedido_linha l
                                                   WHERE l.entrada_id = e.id AND l.trecho_original IS NOT NULL))
     ORDER BY e.id FOR UPDATE SKIP LOCKED);
  v_conversas := ARRAY(
    SELECT c.id FROM public.whatsapp_conversations c
     WHERE NOT c.legal_hold AND c.id IN (
       SELECT e.conversation_id FROM public.agente_pedido_entrada e WHERE e.id = ANY (v_entradas)
       UNION
       SELECT m.conversation_id FROM public.agente_pedido_mensagem_destino d
         JOIN public.whatsapp_messages m ON m.id = d.message_id
        WHERE d.entrada_id = ANY (v_entradas))
     ORDER BY c.id FOR SHARE SKIP LOCKED);
  v_entradas := ARRAY(
    SELECT e.id FROM public.agente_pedido_entrada e
     WHERE e.id = ANY (v_entradas) AND e.conversation_id = ANY (v_conversas)
       AND NOT EXISTS (SELECT 1 FROM public.agente_pedido_mensagem_destino d
                         JOIN public.whatsapp_messages m ON m.id = d.message_id
                        WHERE d.entrada_id = e.id AND m.conversation_id <> ALL (v_conversas)));

  UPDATE public.agente_pedido_linha l
     SET trecho_original = NULL
   WHERE l.entrada_id = ANY (v_entradas) AND l.trecho_original IS NOT NULL;
  GET DIAGNOSTICS v_agente_trechos = ROW_COUNT;

  UPDATE public.agente_pedido_entrada e
     SET contato_nome = NULL
   WHERE e.id = ANY (v_entradas) AND e.contato_nome IS NOT NULL;
  GET DIAGNOSTICS v_agente_contatos = ROW_COUNT;

  RETURN jsonb_build_object(
    'corte', v_corte,
    'farmer_calls_transcript', v_calls,
    'copilot_sessions_summary', v_sessoes,
    'copilot_events_snippet', v_eventos,
    'whatsapp_messages_conteudo', v_msgs,
    'whatsapp_webhook_events_apagados', v_webhook,
    'call_log_identificacao', v_call_log,
    'telefonia_prospects_anonimizados', v_prospects,
    'agente_pedido_trechos', v_agente_trechos,
    'agente_pedido_contatos', v_agente_contatos
  );
END;
$function$;

-- ------------------------------------------------------------
-- PÓS: corpos por md5, ACL, RLS, restrições que seguram dinheiro e a configuração desligada.
-- Reaplicar com o agente LIGADO aborta aqui (sem efeito): é de propósito.
-- ------------------------------------------------------------
DO $post$
DECLARE
  r record;
  v_caminho text;
  v_impressao text;
  v_tabelas constant text[] := ARRAY['agente_pedido_config', 'agente_pedido_config_historico',
    'agente_pedido_telefone_interno', 'agente_pedido_entrada', 'agente_pedido_mensagem_destino',
    'agente_pedido_rascunho', 'agente_pedido_linha', 'agente_pedido_evento'];
  v_so_leitura constant text[] := v_tabelas[1:3] || 'agente_pedido_mensagem_destino'::text;
  v_escrita text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.whatsapp_cliente_do_telefone(text)', '371cd2a49dd68a0016e11c549f15cd79', true, 'search_path=public, pg_temp', true),
      ('private.whatsapp_cliente_do_telefone_com_origem(text)', 'c950a0713b8c732b0400d45dd94e88db', false, 'search_path=public, pg_temp', false),
      ('private.expurgar_conteudo_conversas(integer)', '74fe49d483af913234dee13a5647fe3e', false, 'search_path=public', false)
    ) AS t(f, corpo, definer, caminho, servico) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                    WHERE p.oid = to_regprocedure(r.f) AND md5(p.prosrc) = r.corpo
                      AND p.prosecdef = r.definer AND p.proconfig = ARRAY[r.caminho]) THEN
      RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: corpo, SECURITY ou search_path de %', r.f;
    END IF;
    IF has_function_privilege('public', to_regprocedure(r.f), 'EXECUTE')
       OR has_function_privilege('anon', to_regprocedure(r.f), 'EXECUTE')
       OR has_function_privilege('authenticated', to_regprocedure(r.f), 'EXECUTE')
       OR has_function_privilege('service_role', to_regprocedure(r.f), 'EXECUTE') IS DISTINCT FROM r.servico THEN
      RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: EXECUTE de %', r.f;
    END IF;
  END LOOP;
  IF (SELECT p.prosrc ~ 'processed_at' FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('private.expurgar_conteudo_conversas(integer)')) THEN
    RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: o expurgo voltou a condicionar o bruto à marca de processamento';
  END IF;

  IF (SELECT count(*) FROM pg_catalog.pg_class c
       WHERE c.relnamespace = 'public'::regnamespace AND c.relname = ANY (v_tabelas)
         AND c.relkind = 'r' AND c.relrowsecurity) IS DISTINCT FROM 8 THEN
    RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: as 8 tabelas não existem todas com RLS ligada';
  END IF;
  FOR r IN SELECT u.t, ('public.' || u.t)::regclass AS oid FROM unnest(v_tabelas) AS u(t) LOOP
    FOREACH v_escrita IN ARRAY ARRAY['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE'] LOOP
      IF has_table_privilege('anon', r.oid, v_escrita) OR has_table_privilege('authenticated', r.oid, v_escrita)
         OR has_table_privilege('service_role', r.oid, v_escrita) IS DISTINCT FROM
            (v_escrita <> 'TRUNCATE' AND NOT r.t = ANY (v_so_leitura)
             AND (r.t <> 'agente_pedido_evento' OR v_escrita = 'INSERT')) THEN
        RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: privilégio % em %', v_escrita, r.t;
      END IF;
    END LOOP;
    IF has_table_privilege('anon', r.oid, 'SELECT') OR NOT has_table_privilege('authenticated', r.oid, 'SELECT')
       OR NOT has_table_privilege('service_role', r.oid, 'SELECT') THEN
      RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: leitura de %', r.t;
    END IF;
    -- e ninguém mais escreve: os papéis da plataforma (sandbox_exec*) recebem só leitura pelo default do banco
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_class c, pg_catalog.aclexplode(c.relacl) x
                WHERE c.oid = r.oid AND x.privilege_type IN ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')
                  AND x.grantee NOT IN (c.relowner, 'service_role'::regrole)) THEN
      RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: papel inesperado escreve em %', r.t;
    END IF;
  END LOOP;

  -- As restrições e as policies das 8 tabelas, com a DEFINIÇÃO (não só o nome): CHECK trocado por true, ou uma
  -- policy a mais que abra a leitura ao cliente, abortam aqui. search_path vazio: tudo sai qualificado.
  v_caminho := current_setting('search_path');
  PERFORM set_config('search_path', '', true);
  SELECT md5(string_agg(d.x, E'\n' ORDER BY d.x COLLATE "C")) INTO v_impressao
    FROM (SELECT concat_ws('|', k.conrelid::regclass, k.conname, k.convalidated, pg_get_constraintdef(k.oid)) AS x
            FROM pg_catalog.pg_constraint k
           WHERE k.conrelid IN (SELECT ('public.' || u.t)::regclass FROM unnest(v_tabelas) AS u(t))
          UNION ALL
          SELECT concat_ws('|', p.tablename, p.policyname, p.permissive, p.roles, p.cmd, p.qual, p.with_check)
            FROM pg_catalog.pg_policies p
           WHERE p.schemaname = 'public' AND p.tablename = ANY (v_tabelas)) AS d;
  PERFORM set_config('search_path', v_caminho, true);
  IF v_impressao IS DISTINCT FROM 'bdfcbd672068fc673d6016c7631694bd' THEN
    RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: restrições ou policies diferentes das desta migration (%)', v_impressao;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index i
                  WHERE i.indexrelid = to_regclass('public.agente_pedido_entrada_uma_aberta_idx')
                    AND i.indrelid = 'public.agente_pedido_entrada'::regclass
                    AND i.indisunique AND i.indisvalid AND i.indnatts = 1
                    AND i.indkey[0] = (SELECT a.attnum FROM pg_catalog.pg_attribute a
                                        WHERE a.attrelid = i.indrelid AND a.attname = 'telefone_chave')
                    AND pg_get_expr(i.indpred, i.indrelid) = '(estado <> ''fechada''::text)') THEN
    RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: sem o índice único de uma entrada aberta por telefone';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_trigger g
       WHERE g.tgrelid = 'public.agente_pedido_config'::regclass AND NOT g.tgisinternal AND g.tgenabled = 'O'
         AND g.tgname IN ('trg_agente_pedido_config_carimbar', 'trg_agente_pedido_config_historiar'))
     IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: gatilhos da configuração ausentes ou desligados';
  END IF;

  IF (SELECT count(*) FROM public.agente_pedido_config) IS DISTINCT FROM 1
     OR (SELECT c.ativo FROM public.agente_pedido_config c) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'POS_AGENTE_FUNDACAO_FALHOU: a configuração precisa ter uma linha e estar desligada';
  END IF;
  RAISE NOTICE 'POS_AGENTE_FUNDACAO_OK';
END
$post$;
