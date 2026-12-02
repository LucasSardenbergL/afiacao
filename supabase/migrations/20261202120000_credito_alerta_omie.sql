-- Crédito-IA — opção A do memo dos pedidos que nascem no Omie: ALERTA com sensor, sem bloqueio.
-- Decisão: docs/historico/credito-memo-pedidos-omie-2026-11.md §"Decisão (2026-12-01)".
-- Prova: db/test-credito-alerta-omie.sh (PG17, C e pt_BR.UTF-8, sombra REAL, falsificação por camada).
--
-- O que entra:
--   * um job SQL PRÓPRIO (cron 15 min) que LÊ o ledger append-only da sombra (credito_sombra_decisao).
--     Não altera credito_sombra_lote/avaliar nem o gate efetivo: a pós-condição confere os corpos por md5.
--   * 🔴 piso_vencido_60d → episódio por (RAIZ do grupo, motivo). Colacor SC + Oben = 1 raiz = 1 episódio.
--     PV novo no mesmo episódio só entra na contagem. 1 envio por episódio; re-envio só com 7 d sem
--     abertura, ou 7 d desde o último envio E PV novo depois dele. Motivo que muda / episódio que fecha e
--     reabre = episódio novo = envio novo.
--   * destinatário = dono da carteira (carteira_assignments, elegível, papel employee/master); sem dono →
--     o aprovador (founder). O push é AGRUPADO por destinatário (1 push por tick: "N clientes · R$"),
--     sem nome de cliente na tela bloqueada; o link abre /credito/alerta/abrir/<lote>, que grava o "aberto".
--   * fechamento só com EVIDÊNCIA: a mesma avaliação da sombra, reexecutada, passou do piso E do sync
--     (motivo de estágio posterior, mesma raiz). Piso indeterminado ou sync defasado NÃO fecham
--     (ausente ≠ pago). PVs ainda abertos no fechamento = "segurado até regularizar".
--   * sensor no ledger, nasce junto: envio (emitido / sem canal) → aberto → desfecho por PV
--     (faturado com 🔴 reconfirmado / faturado com piso não confirmado / faturado após regularizar /
--     segurado até regularizar / cancelado / excluído). Denominador = envios emitidos.
--   * revisão adversária independente (Caminho B, Codex sem cota) em 2026-12-02: exceção de um pedido
--     não fecha episódio; PV excluído tem desfecho; envio só com 🔴 reconfirmado; ver o PR.
--   * founder: resumo diário (contagem, R$, top 5), não push por PV. 🟡 sem_limite: só contador na fila.
--   * a aprovação de crédito continua do founder na tela: nada aqui grava decisão de crédito.
-- Triggers com nome PRÓPRIO (credito_alerta_guarda_*): mesma função de guarda das tabelas de crédito,
-- sem colidir de nome com os triggers delas.
-- Sem BEGIN/COMMIT: a transação é do `bun run db:aplicar`.

-- ── 0. pré-condições + guarda de drift do contrato lido ───────────────────────────────────────
DO $pre$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
      'private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)',
      'private.credito_sombra_lote(integer,integer)', 'private.credito_fila_alertar()',
      'public._push_enviar(uuid[],text,text,text,text)', 'public.credito_portao(text)',
      'public.credito_guarda_escrita()', 'public.pode_ver_carteira_completa(uuid)'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'PRE credito-alerta-omie: % não existe', f;
    END IF;
  END LOOP;
  FOREACH f IN ARRAY ARRAY['public.credito_sombra_decisao', 'public.sales_orders', 'public.carteira_assignments',
                           'public.credito_aprovador', 'public.push_subscriptions', 'public.user_roles',
                           'public.profiles', 'vault.decrypted_secrets'] LOOP
    IF to_regclass(f) IS NULL THEN
      RAISE EXCEPTION 'PRE credito-alerta-omie: % não existe', f;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'credito_sombra_decisao'
         AND column_name IN ('sales_order_id','company','motivo','grupo_user_id','valor_brl','prazo_dias',
                             'omie_codigo_cliente','piso','avaliado_em')) <> 9
     OR (SELECT count(*) FROM information_schema.columns
          WHERE table_schema = 'public' AND table_name = 'carteira_assignments'
            AND column_name IN ('customer_user_id','owner_user_id','eligible')) <> 3 THEN
    RAISE EXCEPTION 'PRE credito-alerta-omie: colunas lidas ausentes';
  END IF;
END
$pre$;

-- O job confia no CONTRATO de credito_sombra_avaliar (motivo + grupo_user_id + ordem dos estágios).
-- Corpo diferente do medido em prod (psql-ro 2026-12-02) = contrato não conferido → aborta.
DO $guarda$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc
       WHERE oid = 'private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)'::regprocedure)
     IS DISTINCT FROM 'c9e700abc0d56d2ed6b3e8ca0c681c6d' THEN
    RAISE EXCEPTION 'GUARDA credito-alerta-omie: corpo de credito_sombra_avaliar diverge do conferido — reler o contrato';
  END IF;
END
$guarda$;

-- corpos que esta migration NÃO pode tocar: a pós-condição exige igualdade
CREATE TEMP TABLE _alerta_omie_antes ON COMMIT DROP AS
  SELECT v.sig, md5(p.prosrc) AS corpo
    FROM (VALUES ('private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)'),
                 ('private.credito_sombra_lote(integer,integer)'),
                 ('private.credito_fila_alertar()'),
                 ('public._push_enviar(uuid[],text,text,text,text)')) v(sig)
    JOIN pg_proc p ON p.oid = to_regprocedure(v.sig);

-- ── 1. Tabelas (ledger do alerta) ──────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.credito_alerta_omie_rodada (
  id uuid PRIMARY KEY,
  iniciado_em timestamptz NOT NULL DEFAULT now(),
  terminado_em timestamptz,
  contagens jsonb,
  erros integer,
  status text NOT NULL DEFAULT 'rodando' CHECK (status IN ('rodando','ok')),
  CHECK ((status = 'rodando') = (terminado_em IS NULL)),
  CHECK (status = 'rodando' OR (contagens IS NOT NULL AND erros IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS credito_alerta_omie_rodada_ini_idx ON public.credito_alerta_omie_rodada (iniciado_em DESC);

CREATE TABLE IF NOT EXISTS public.credito_alerta_omie_episodio (
  id uuid PRIMARY KEY,
  grupo_user_id uuid NOT NULL,                     -- a RAIZ do grupo (credito_grupo_raiz), não o cadastro
  motivo text NOT NULL CHECK (motivo IN ('piso_vencido_60d')),
  status text NOT NULL DEFAULT 'aberto' CHECK (status IN ('aberto','fechado')),
  aberto_em timestamptz NOT NULL DEFAULT now(),
  fechado_em timestamptz,
  motivo_fechamento text CHECK (motivo_fechamento IN ('piso_regularizado')),
  reconferido_em timestamptz,
  ultimo_motivo text,                              -- motivo da última reconferência (episódio preso fica visível)
  CHECK ((status = 'aberto') = (fechado_em IS NULL)),
  CHECK ((status = 'fechado') = (motivo_fechamento IS NOT NULL))
);
-- o DEDUP: 1 episódio aberto por (raiz, motivo)
CREATE UNIQUE INDEX IF NOT EXISTS credito_alerta_omie_episodio_um_aberto
  ON public.credito_alerta_omie_episodio (grupo_user_id, motivo) WHERE status = 'aberto';

CREATE TABLE IF NOT EXISTS public.credito_alerta_omie_pv (
  id uuid PRIMARY KEY,
  episodio_id uuid NOT NULL REFERENCES public.credito_alerta_omie_episodio(id),
  sales_order_id uuid NOT NULL,
  company text NOT NULL CHECK (company IN ('oben','colacor','colacor_sc')),
  decisao_id uuid NOT NULL REFERENCES public.credito_sombra_decisao(id),   -- a decisão 🔴 que o trouxe
  valor_brl numeric NOT NULL CHECK (valor_brl > 0),
  entrou_em timestamptz NOT NULL DEFAULT now(),
  desfecho text CHECK (desfecho IN ('faturado_com_episodio_aberto','faturado_piso_nao_confirmado',
                                    'faturado_apos_regularizar','segurado_ate_regularizar','cancelado','excluido')),
  desfecho_em timestamptz,
  alertado_antes boolean,                          -- havia envio emitido (push enfileirado) antes do desfecho?
  UNIQUE (episodio_id, sales_order_id, company),
  CHECK ((desfecho IS NULL) = (desfecho_em IS NULL)),
  CHECK ((desfecho IS NULL) = (alertado_antes IS NULL))
);
CREATE INDEX IF NOT EXISTS credito_alerta_omie_pv_pedido_idx ON public.credito_alerta_omie_pv (sales_order_id, company);

CREATE TABLE IF NOT EXISTS public.credito_alerta_omie_envio (
  id uuid PRIMARY KEY,
  episodio_id uuid NOT NULL REFERENCES public.credito_alerta_omie_episodio(id),
  gatilho text NOT NULL CHECK (gatilho IN ('abertura','sem_acao_7d','pv_novo_7d')),
  destino text NOT NULL CHECK (destino IN ('vendedor','founder_sem_vendedor')),
  destinatarios uuid[] NOT NULL,
  status text NOT NULL DEFAULT 'pendente' CHECK (status IN ('pendente','sem_canal','enfileirado')),
  motivo_sem_canal text CHECK (motivo_sem_canal IN
    ('sem_destinatario','sem_cron_secret','sem_assinatura_push')),
  pvs integer NOT NULL CHECK (pvs >= 1),           -- foto na criação
  valor_brl numeric NOT NULL CHECK (valor_brl > 0),
  vencido_brl numeric,                             -- NULL = a evidência não trouxe o valor (nunca 0 fabricado)
  tentativas integer NOT NULL DEFAULT 0 CHECK (tentativas >= 0),
  ultima_tentativa_em timestamptz,
  criado_em timestamptz NOT NULL DEFAULT now(),
  enfileirado_em timestamptz,
  push_lote_id uuid,
  aberto_em timestamptz,
  aberto_por uuid,
  CHECK ((status = 'enfileirado') = (enfileirado_em IS NOT NULL AND push_lote_id IS NOT NULL)),
  CHECK ((status = 'sem_canal') = (motivo_sem_canal IS NOT NULL)),
  CHECK (aberto_em IS NULL OR status = 'enfileirado'),
  CHECK ((aberto_em IS NULL) = (aberto_por IS NULL)),
  CHECK (aberto_por IS NULL OR aberto_por = ANY (destinatarios))
);
-- só 1 envio NÃO emitido por episódio (o retry reaproveita a linha)
CREATE UNIQUE INDEX IF NOT EXISTS credito_alerta_omie_envio_um_pendente
  ON public.credito_alerta_omie_envio (episodio_id) WHERE status <> 'enfileirado';
CREATE INDEX IF NOT EXISTS credito_alerta_omie_envio_lote_idx ON public.credito_alerta_omie_envio (push_lote_id);
CREATE INDEX IF NOT EXISTS credito_alerta_omie_envio_ep_idx ON public.credito_alerta_omie_envio (episodio_id, criado_em DESC);

CREATE TABLE IF NOT EXISTS public.credito_alerta_omie_resumo (
  id uuid PRIMARY KEY,
  dia date NOT NULL UNIQUE,                        -- dia de São Paulo
  criado_em timestamptz NOT NULL DEFAULT now(),
  episodios_abertos integer NOT NULL,
  episodios_novos_24h integer NOT NULL,
  pvs_pendentes integer NOT NULL,
  valor_pendente_brl numeric NOT NULL,
  top5 jsonb NOT NULL,
  amarelo_pvs integer NOT NULL,
  amarelo_grupos integer NOT NULL,
  amarelo_valor_brl numeric NOT NULL,
  destinatarios uuid[] NOT NULL,
  status text NOT NULL CHECK (status IN ('enfileirado','sem_canal','sem_conteudo')),
  motivo_sem_canal text CHECK (motivo_sem_canal IN ('sem_destinatario','sem_cron_secret','sem_assinatura_push')),
  CHECK ((status = 'sem_canal') = (motivo_sem_canal IS NOT NULL))
);

-- ── 2. RLS, grants e guardas (molde da fila: gestor lê, ninguém escreve fora das funções) ─────
DO $rls$
DECLARE
  t text;
  r record;
BEGIN
  FOREACH t IN ARRAY ARRAY['credito_alerta_omie_rodada','credito_alerta_omie_episodio','credito_alerta_omie_pv',
                           'credito_alerta_omie_envio','credito_alerta_omie_resumo'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon', t);
    -- fecho por ALLOWLIST: o default ACL dá INSERT também a sandbox_exec* (builder do Lovable)
    FOR r IN SELECT DISTINCT a.grantee::regrole::text AS papel
               FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a
              WHERE c.oid = ('public.' || t)::regclass AND a.grantee <> 0 AND a.grantee <> c.relowner LOOP
      EXECUTE format('REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER, MAINTAIN ON public.%I FROM %s', t, r.papel);
      IF r.papel NOT IN ('authenticated', 'service_role', 'claude_ro') THEN
        EXECUTE format('REVOKE SELECT ON public.%I FROM %s', t, r.papel);
      END IF;
    END LOOP;
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated, service_role', t);
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'claude_ro') THEN
      EXECUTE format('GRANT SELECT ON public.%I TO claude_ro', t);
    END IF;
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_select_gestor', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated '
                   'USING ((SELECT public.pode_ver_carteira_completa((SELECT auth.uid()))))',
                   t || '_select_gestor', t);
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', 'credito_alerta_guarda_truncate', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE TRUNCATE ON public.%I '
                   'FOR EACH STATEMENT EXECUTE FUNCTION public.credito_guarda_escrita(''id'')',
                   'credito_alerta_guarda_truncate', t);
  END LOOP;

  FOR r IN SELECT * FROM (VALUES
      ('credito_alerta_omie_rodada',   'terminado_em,contagens,erros,status', 'rodando'),
      ('credito_alerta_omie_episodio', 'status,fechado_em,motivo_fechamento,reconferido_em,ultimo_motivo', 'aberto'),
      ('credito_alerta_omie_pv',       'desfecho,desfecho_em,alertado_antes', NULL),
      ('credito_alerta_omie_envio',
         'status,motivo_sem_canal,tentativas,ultima_tentativa_em,enfileirado_em,push_lote_id,aberto_em,aberto_por', NULL),
      ('credito_alerta_omie_resumo',   NULL, NULL)
    ) v(tabela, mutaveis, aberto) LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', 'credito_alerta_guarda_linha', r.tabela);
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE OR DELETE ON public.%I '
                   'FOR EACH ROW EXECUTE FUNCTION public.credito_guarda_escrita(%s)',
                   'credito_alerta_guarda_linha', r.tabela,
                   concat_ws(', ', quote_literal('id'), quote_literal(r.mutaveis), quote_literal(r.aberto)));
  END LOOP;
END
$rls$;

-- ── 3. 🟡 sem_limite: PVs ABERTOS cuja decisão MAIS RECENTE da sombra é sem_limite ─────────────
CREATE OR REPLACE FUNCTION private.credito_alerta_omie_amarelo()
RETURNS TABLE (pvs integer, grupos integer, valor_brl numeric)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH ult AS (
    SELECT DISTINCT ON (d.sales_order_id, d.company)
           d.sales_order_id, d.motivo, d.grupo_user_id, d.valor_brl AS valor
      FROM public.credito_sombra_decisao d
     WHERE d.avaliado_em > now() - interval '60 days'
     ORDER BY d.sales_order_id, d.company, d.avaliado_em DESC, d.id DESC
  )
  SELECT count(*)::integer, count(DISTINCT u.grupo_user_id)::integer, COALESCE(sum(u.valor), 0)
    FROM ult u
    JOIN public.sales_orders s ON s.id = u.sales_order_id
   WHERE u.motivo = 'sem_limite' AND s.status NOT IN ('faturado','cancelado') AND s.deleted_at IS NULL;
$$;

-- ── 4. O job (cron 15 min) ─────────────────────────────────────────────────────────────────
-- Ordem (revisão adversária 2026-12-02): entrada → reconferência → desfecho → envio → push.
--   * a reconferência vem ANTES do envio: decisão 🔴 velha (o cliente pagou depois dela) é reavaliada
--     antes de qualquer push, e o envio exige o último resultado da reconferência = 🔴;
--   * o desfecho "faturado com episódio aberto" exige 🔴 reconfirmado NO MESMO tick; sem isso
--     (sync defasado, piso indeterminado) fica "faturado com piso não confirmado" — o sensor que libera
--     o bloqueio (fase B) não conta alerta ignorado sem evidência de dívida.
CREATE OR REPLACE FUNCTION private.credito_alerta_omie_tick()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c_motivo constant text := 'piso_vencido_60d';
  -- estágios DEPOIS do piso e do sync na cadeia da sombra: só eles provam que a dívida sumiu
  c_pos_sync constant text[] := ARRAY['sem_limite','grupo_mudou','limite_desatualizado','risco_alto',
    'risco_sem_evidencia','prazo_ilegivel','prazo_acima','exposicao_indeterminada','estoura_limite','dentro_limite'];
  v_rodada uuid := gen_random_uuid();
  v_reconf uuid[] := '{}';                 -- episódios reavaliados NESTE tick
  v_vermelho uuid[] := '{}';               -- ... cujo resultado foi 🔴 piso de novo
  r record;
  e record;
  g record;
  v_ult record;
  v_id uuid;
  v_ep uuid;
  v_res jsonb;
  v_motivo text;
  v_dest uuid[];
  v_destino text;
  v_gatilho text;
  v_canal text;
  v_lote uuid;
  v_valor numeric;
  v_desf text;
  n_desf integer := 0;
  n_fech integer := 0;
  n_ep integer := 0;
  n_pv integer := 0;
  n_env integer := 0;
  n_push integer := 0;
  n_sem integer := 0;
  n_err integer := 0;
BEGIN
  -- um tick por vez: o 2º espera e enxerga o que o 1º gravou
  PERFORM pg_advisory_xact_lock(hashtext('credito.alerta_omie'));
  PERFORM public.credito_portao(v_rodada::text);
  INSERT INTO public.credito_alerta_omie_rodada (id) VALUES (v_rodada);
  PERFORM public.credito_portao(NULL);

  -- 1. entrada: PV ABERTO cuja decisão MAIS RECENTE é 🔴 piso, posterior ao último fechamento da raiz
  --    (decisão velha de antes do pagamento não reabre episódio: a sombra não reavalia quando o título é pago).
  --    Limite conhecido: PV que ficou "segurado" num episódio fechado não entra no episódio NOVO da mesma
  --    raiz até a sombra reavaliá-lo (perda de recall, nunca de precisão).
  FOR r IN
    WITH ult AS (
      SELECT DISTINCT ON (d.sales_order_id, d.company)
             d.id, d.sales_order_id, d.company, d.motivo, d.grupo_user_id, d.valor_brl, d.avaliado_em
        FROM public.credito_sombra_decisao d
       WHERE d.avaliado_em > now() - interval '60 days'
       ORDER BY d.sales_order_id, d.company, d.avaliado_em DESC, d.id DESC
    )
    SELECT u.* FROM ult u
      JOIN public.sales_orders s ON s.id = u.sales_order_id
     WHERE u.motivo = c_motivo AND u.grupo_user_id IS NOT NULL
       AND s.status NOT IN ('faturado','cancelado') AND s.deleted_at IS NULL
       AND u.avaliado_em > COALESCE((SELECT max(x.fechado_em) FROM public.credito_alerta_omie_episodio x
                                      WHERE x.grupo_user_id = u.grupo_user_id AND x.motivo = c_motivo),
                                    '-infinity'::timestamptz)
       AND NOT EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p
                         JOIN public.credito_alerta_omie_episodio x ON x.id = p.episodio_id
                        WHERE x.status = 'aberto' AND p.sales_order_id = u.sales_order_id AND p.company = u.company)
     ORDER BY u.avaliado_em, u.id
  LOOP
    BEGIN
      SELECT x.id INTO v_ep FROM public.credito_alerta_omie_episodio x
       WHERE x.grupo_user_id = r.grupo_user_id AND x.motivo = c_motivo AND x.status = 'aberto';
      IF NOT FOUND THEN
        v_ep := gen_random_uuid();
        PERFORM public.credito_portao(v_ep::text);
        INSERT INTO public.credito_alerta_omie_episodio (id, grupo_user_id, motivo)
        VALUES (v_ep, r.grupo_user_id, c_motivo);
        n_ep := n_ep + 1;
      END IF;
      v_id := gen_random_uuid();
      PERFORM public.credito_portao(v_id::text);
      INSERT INTO public.credito_alerta_omie_pv (id, episodio_id, sales_order_id, company, decisao_id, valor_brl)
      VALUES (v_id, v_ep, r.sales_order_id, r.company, r.id, r.valor_brl);
      n_pv := n_pv + 1;
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] entrada do PV %: % (%)', r.sales_order_id, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 2. reconferência: a avaliação da sombra, reexecutada. Entra quem nunca foi reconferido, quem não é
  --    há 1 h, e — fora da fila de 1 h — quem tem PV que acabou de sair (faturado/cancelado/excluído).
  FOR e IN SELECT ep.id, ep.grupo_user_id, d.sales_order_id, d.company, d.omie_codigo_cliente,
                  d.valor_brl, d.prazo_dias
             FROM public.credito_alerta_omie_episodio ep
             CROSS JOIN LATERAL (
               SELECT dd.* FROM public.credito_alerta_omie_pv p
                 JOIN public.credito_sombra_decisao dd ON dd.id = p.decisao_id
                WHERE p.episodio_id = ep.id
                ORDER BY dd.avaliado_em DESC, dd.id DESC LIMIT 1) d
             CROSS JOIN LATERAL (
               SELECT EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p
                                LEFT JOIN public.sales_orders s ON s.id = p.sales_order_id
                               WHERE p.episodio_id = ep.id AND p.desfecho IS NULL
                                 AND (s.id IS NULL OR s.deleted_at IS NOT NULL
                                      OR s.status IN ('faturado','cancelado'))) AS saiu) sx
            WHERE ep.status = 'aberto'
              AND (sx.saiu OR ep.reconferido_em IS NULL OR ep.reconferido_em < now() - interval '1 hour')
            ORDER BY sx.saiu DESC, ep.reconferido_em NULLS FIRST, ep.id
            LIMIT 60 LOOP
    BEGIN
      v_res := private.credito_sombra_avaliar(e.sales_order_id, e.company, e.omie_codigo_cliente,
                                              e.valor_brl, e.prazo_dias);
      v_motivo := v_res ->> 'motivo';
      PERFORM public.credito_portao(e.id::text);
      -- fecha só com EVIDÊNCIA: estágio posterior ao sync, mesma raiz, e o piso limpo por PAGAMENTO —
      -- exceção de crédito de UM pedido (excecao_id/excecao_valida) não prova que a dívida sumiu
      IF v_motivo = ANY (c_pos_sync)
         AND (v_res ->> 'grupo_user_id') IS NOT NULL
         AND (v_res ->> 'grupo_user_id')::uuid = e.grupo_user_id
         AND (v_res -> 'piso' ->> 'excecao_id') IS NULL
         AND (v_res -> 'piso' ->> 'motivo') IS DISTINCT FROM 'excecao_valida' THEN
        UPDATE public.credito_alerta_omie_episodio
           SET status = 'fechado', fechado_em = now(), motivo_fechamento = 'piso_regularizado',
               reconferido_em = now(), ultimo_motivo = v_motivo
         WHERE id = e.id AND status = 'aberto';
        FOR r IN SELECT p.id, s.status, (s.id IS NULL OR s.deleted_at IS NOT NULL) AS excluido
                   FROM public.credito_alerta_omie_pv p
                   LEFT JOIN public.sales_orders s ON s.id = p.sales_order_id
                  WHERE p.episodio_id = e.id AND p.desfecho IS NULL LOOP
          PERFORM public.credito_portao(r.id::text);
          UPDATE public.credito_alerta_omie_pv p
             SET desfecho = CASE WHEN r.status = 'faturado' THEN 'faturado_apos_regularizar'
                                 WHEN r.excluido THEN 'excluido'
                                 WHEN r.status = 'cancelado' THEN 'cancelado'
                                 ELSE 'segurado_ate_regularizar' END,
                 desfecho_em = now(),
                 alertado_antes = EXISTS (SELECT 1 FROM public.credito_alerta_omie_envio v
                                           WHERE v.episodio_id = e.id AND v.status = 'enfileirado')
           WHERE p.id = r.id AND p.desfecho IS NULL;
        END LOOP;
        n_fech := n_fech + 1;
      ELSE
        UPDATE public.credito_alerta_omie_episodio SET reconferido_em = now(), ultimo_motivo = v_motivo
         WHERE id = e.id AND status = 'aberto';
        IF v_motivo = c_motivo THEN
          v_vermelho := v_vermelho || e.id;
        END IF;
      END IF;
      v_reconf := v_reconf || e.id;
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] reconferir episódio %: % (%)', e.id, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 3. desfecho dos PVs que saíram, em episódios ainda abertos E reconferidos neste tick
  FOR r IN SELECT p.id, p.episodio_id, s.status, (s.id IS NULL OR s.deleted_at IS NOT NULL) AS excluido
             FROM public.credito_alerta_omie_pv p
             JOIN public.credito_alerta_omie_episodio ep ON ep.id = p.episodio_id AND ep.status = 'aberto'
             LEFT JOIN public.sales_orders s ON s.id = p.sales_order_id
            WHERE p.desfecho IS NULL AND p.episodio_id = ANY (v_reconf)
              AND (s.id IS NULL OR s.deleted_at IS NOT NULL OR s.status IN ('faturado','cancelado')) LOOP
    v_desf := CASE
      WHEN r.status = 'faturado' AND r.episodio_id = ANY (v_vermelho) THEN 'faturado_com_episodio_aberto'
      WHEN r.status = 'faturado' THEN 'faturado_piso_nao_confirmado'
      WHEN r.excluido THEN 'excluido'
      ELSE 'cancelado' END;
    PERFORM public.credito_portao(r.id::text);
    UPDATE public.credito_alerta_omie_pv p
       SET desfecho = v_desf, desfecho_em = now(),
           alertado_antes = EXISTS (SELECT 1 FROM public.credito_alerta_omie_envio v
                                     WHERE v.episodio_id = r.episodio_id AND v.status = 'enfileirado')
     WHERE p.id = r.id AND p.desfecho IS NULL;
    n_desf := n_desf + 1;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 4. envios: episódio aberto, com PV pendente, cuja ÚLTIMA reconferência deu 🔴 piso
  FOR e IN SELECT ep.id, ep.grupo_user_id,
                  (SELECT count(*) FROM public.credito_alerta_omie_pv p
                    WHERE p.episodio_id = ep.id AND p.desfecho IS NULL)::integer AS pvs,
                  (SELECT sum(p.valor_brl) FROM public.credito_alerta_omie_pv p
                    WHERE p.episodio_id = ep.id AND p.desfecho IS NULL) AS valor,
                  (SELECT max(p.entrou_em) FROM public.credito_alerta_omie_pv p WHERE p.episodio_id = ep.id) AS ult_entrada,
                  (SELECT (dd.piso ->> 'vencido')::numeric
                     FROM public.credito_alerta_omie_pv p JOIN public.credito_sombra_decisao dd ON dd.id = p.decisao_id
                    WHERE p.episodio_id = ep.id ORDER BY dd.avaliado_em DESC, dd.id DESC LIMIT 1) AS vencido
             FROM public.credito_alerta_omie_episodio ep
            WHERE ep.status = 'aberto' AND ep.ultimo_motivo = c_motivo
              AND EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p WHERE p.episodio_id = ep.id AND p.desfecho IS NULL)
            ORDER BY ep.aberto_em, ep.id LOOP
    BEGIN
      SELECT v.status, v.criado_em, v.enfileirado_em INTO v_ult
        FROM public.credito_alerta_omie_envio v
       WHERE v.episodio_id = e.id ORDER BY v.criado_em DESC, v.id DESC LIMIT 1;
      IF NOT FOUND THEN
        v_gatilho := 'abertura';
      ELSIF v_ult.status <> 'enfileirado' OR v_ult.enfileirado_em > now() - interval '7 days' THEN
        v_gatilho := NULL;                      -- envio em retry, ou avisado há menos de 7 d
      ELSIF NOT EXISTS (SELECT 1 FROM public.credito_alerta_omie_envio v
                         WHERE v.episodio_id = e.id AND v.aberto_em >= v_ult.enfileirado_em) THEN
        -- abertura conta por EPISÓDIO: abrir o link de um aviso antigo depois do último também vale
        v_gatilho := 'sem_acao_7d';
      ELSIF e.ult_entrada > v_ult.criado_em THEN
        v_gatilho := 'pv_novo_7d';
      ELSE
        v_gatilho := NULL;
      END IF;
      CONTINUE WHEN v_gatilho IS NULL;

      v_dest := NULL;
      SELECT ARRAY[a.owner_user_id] INTO v_dest
        FROM public.carteira_assignments a
       WHERE a.customer_user_id = e.grupo_user_id AND a.eligible AND a.owner_user_id IS NOT NULL
         AND EXISTS (SELECT 1 FROM public.user_roles ur
                      WHERE ur.user_id = a.owner_user_id AND ur.role::text IN ('employee','master'));
      IF v_dest IS NOT NULL THEN
        v_destino := 'vendedor';
      ELSE
        v_destino := 'founder_sem_vendedor';
        SELECT array_agg(x.user_id ORDER BY x.user_id) INTO v_dest FROM public.credito_aprovador x;
      END IF;

      v_id := gen_random_uuid();
      PERFORM public.credito_portao(v_id::text);
      INSERT INTO public.credito_alerta_omie_envio
        (id, episodio_id, gatilho, destino, destinatarios, pvs, valor_brl, vencido_brl)
      VALUES (v_id, e.id, v_gatilho, v_destino, COALESCE(v_dest, '{}'), e.pvs, e.valor, e.vencido);
      n_env := n_env + 1;
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] envio do episódio %: % (%)', e.id, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 5. push AGRUPADO por destinatário: envios não emitidos de episódios que ainda têm PV pendente.
  --    Canal medido ANTES (sem segredo ou sem assinatura, _push_enviar volta em silêncio).
  FOR g IN SELECT v.destinatarios, array_agg(v.id ORDER BY v.id) AS ids,
                  array_agg(DISTINCT v.episodio_id) AS eps
             FROM public.credito_alerta_omie_envio v
             JOIN public.credito_alerta_omie_episodio ep ON ep.id = v.episodio_id AND ep.status = 'aberto'
                                                         AND ep.ultimo_motivo = 'piso_vencido_60d'
            WHERE v.status IN ('pendente','sem_canal')
              AND EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p WHERE p.episodio_id = ep.id AND p.desfecho IS NULL)
            GROUP BY v.destinatarios LOOP
    BEGIN
      v_canal := CASE
        WHEN cardinality(g.destinatarios) = 0 THEN 'sem_destinatario'
        WHEN NOT EXISTS (SELECT 1 FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET'
                          AND COALESCE(decrypted_secret, '') <> '') THEN 'sem_cron_secret'
        WHEN NOT EXISTS (SELECT 1 FROM public.push_subscriptions ps
                          WHERE ps.user_id = ANY (g.destinatarios)) THEN 'sem_assinatura_push'
      END;
      v_lote := NULL;
      IF v_canal IS NULL THEN
        v_lote := gen_random_uuid();
        SELECT sum(p.valor_brl) INTO v_valor FROM public.credito_alerta_omie_pv p
         WHERE p.episodio_id = ANY (g.eps) AND p.desfecho IS NULL;
        -- sem nome de cliente na tela bloqueada; separadores fixos (to_char G/D seguem lc_numeric)
        PERFORM public._push_enviar(g.destinatarios, 'Crédito: título vencido há mais de 60 dias',
          format('%s cliente(s) com pedido aberto no Omie · R$ %s', cardinality(g.eps),
                 translate(to_char(v_valor, 'FM999,999,990.00'), ',.', '.,')),
          '/credito/alerta/abrir/' || v_lote::text, 'credito-omie-' || v_lote::text);
        n_push := n_push + 1;
      END IF;
      FOREACH v_id IN ARRAY g.ids LOOP
        PERFORM public.credito_portao(v_id::text);
        IF v_canal IS NULL THEN
          UPDATE public.credito_alerta_omie_envio
             SET status = 'enfileirado', motivo_sem_canal = NULL, enfileirado_em = now(), push_lote_id = v_lote,
                 tentativas = tentativas + 1, ultima_tentativa_em = now()
           WHERE id = v_id AND status <> 'enfileirado';
        ELSE
          UPDATE public.credito_alerta_omie_envio
             SET status = 'sem_canal', motivo_sem_canal = v_canal,
                 tentativas = tentativas + 1, ultima_tentativa_em = now()
           WHERE id = v_id AND status <> 'enfileirado';
          n_sem := n_sem + 1;
        END IF;
      END LOOP;
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] push para %: % (%)', g.destinatarios, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  PERFORM public.credito_portao(v_rodada::text);
  UPDATE public.credito_alerta_omie_rodada
     SET status = 'ok', terminado_em = clock_timestamp(), erros = n_err,
         contagens = jsonb_build_object('desfechos', n_desf, 'fechados', n_fech, 'episodios_novos', n_ep,
                       'pvs_novos', n_pv, 'envios_novos', n_env, 'pushes', n_push, 'sem_canal', n_sem)
   WHERE id = v_rodada;
  PERFORM public.credito_portao(NULL);
  RETURN jsonb_build_object('rodada', v_rodada, 'erros', n_err, 'desfechos', n_desf, 'fechados', n_fech,
           'episodios_novos', n_ep, 'pvs_novos', n_pv, 'envios_novos', n_env, 'pushes', n_push, 'sem_canal', n_sem);
END;
$$;

-- ── 5. Resumo diário do founder (contagem, R$, top 5) ────────────────────────────────────────
CREATE OR REPLACE FUNCTION private.credito_alerta_omie_resumo_diario()
RETURNS text
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_dia date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_id uuid := gen_random_uuid();
  v_dest uuid[];
  v_canal text;
  v_status text;
  v_ab integer;
  v_novos integer;
  v_pvs integer;
  v_valor numeric;
  v_top jsonb;
  v_am record;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('credito.alerta_omie'));
  IF EXISTS (SELECT 1 FROM public.credito_alerta_omie_resumo WHERE dia = v_dia) THEN
    RETURN 'ja_existe';
  END IF;

  WITH pend AS (
    SELECT ep.id, ep.grupo_user_id, count(*)::integer AS pvs, sum(p.valor_brl) AS valor
      FROM public.credito_alerta_omie_episodio ep
      JOIN public.credito_alerta_omie_pv p ON p.episodio_id = ep.id AND p.desfecho IS NULL
     WHERE ep.status = 'aberto'
     GROUP BY ep.id, ep.grupo_user_id
  )
  SELECT count(*)::integer, COALESCE(sum(pvs), 0)::integer, COALESCE(sum(valor), 0),
         COALESCE((SELECT jsonb_agg(t ORDER BY t.valor_brl DESC, t.grupo_user_id)
                     FROM (SELECT x.grupo_user_id, COALESCE(pr.razao_social, pr.name) AS nome,
                                  x.pvs, x.valor AS valor_brl
                             FROM pend x
                             LEFT JOIN public.profiles pr ON pr.user_id = x.grupo_user_id
                            ORDER BY x.valor DESC, x.grupo_user_id LIMIT 5) t), '[]'::jsonb)
    INTO v_ab, v_pvs, v_valor, v_top
    FROM pend;
  SELECT count(*)::integer INTO v_novos FROM public.credito_alerta_omie_episodio
   WHERE aberto_em > now() - interval '24 hours';
  SELECT * INTO v_am FROM private.credito_alerta_omie_amarelo();

  SELECT array_agg(x.user_id ORDER BY x.user_id) INTO v_dest FROM public.credito_aprovador x;
  v_canal := CASE
    WHEN v_dest IS NULL THEN 'sem_destinatario'
    WHEN NOT EXISTS (SELECT 1 FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET'
                      AND COALESCE(decrypted_secret, '') <> '') THEN 'sem_cron_secret'
    WHEN NOT EXISTS (SELECT 1 FROM public.push_subscriptions ps WHERE ps.user_id = ANY (v_dest)) THEN 'sem_assinatura_push'
  END;
  IF v_ab = 0 AND v_am.pvs = 0 THEN
    v_status := 'sem_conteudo'; v_canal := NULL;
  ELSIF v_canal IS NOT NULL THEN
    v_status := 'sem_canal';
  ELSE
    v_status := 'enfileirado';
    PERFORM public._push_enviar(v_dest, 'Crédito: resumo dos pedidos do Omie',
      format('🔴 %s cliente(s) com vencido > 60 d · R$ %s em pedidos abertos · 🟡 %s pedido(s) sem limite',
             v_ab, translate(to_char(v_valor, 'FM999,999,990.00'), ',.', '.,'), v_am.pvs),
      '/credito/fila?aba=omie', 'credito-omie-resumo');
  END IF;

  PERFORM public.credito_portao(v_id::text);
  INSERT INTO public.credito_alerta_omie_resumo
    (id, dia, episodios_abertos, episodios_novos_24h, pvs_pendentes, valor_pendente_brl, top5,
     amarelo_pvs, amarelo_grupos, amarelo_valor_brl, destinatarios, status, motivo_sem_canal)
  VALUES (v_id, v_dia, v_ab, v_novos, v_pvs, v_valor, v_top, v_am.pvs, v_am.grupos, v_am.valor_brl,
          COALESCE(v_dest, '{}'), v_status, v_canal);
  PERFORM public.credito_portao(NULL);
  RETURN v_status;
END;
$$;

-- ── 6. Leitura do gestor (/credito/fila, aba Omie) ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.credito_alerta_omie_painel()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_am record;
BEGIN
  IF NOT COALESCE(public.pode_ver_carteira_completa(auth.uid()), false) THEN
    RAISE EXCEPTION 'credito_alerta_omie_painel: sem permissão' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_am FROM private.credito_alerta_omie_amarelo();
  RETURN jsonb_build_object(
    'amarelo', jsonb_build_object('pvs', v_am.pvs, 'grupos', v_am.grupos, 'valor_brl', v_am.valor_brl),
    'vermelho', COALESCE((
      SELECT jsonb_agg(x ORDER BY x.valor_brl DESC, x.episodio_id)
        FROM (SELECT ep.id AS episodio_id, ep.grupo_user_id, COALESCE(pr.razao_social, pr.name) AS nome,
                     ep.aberto_em, ep.ultimo_motivo, ep.reconferido_em, pp.pvs, pp.valor_brl, ue.vencido_brl,
                     ue.status AS envio_status, ue.destino AS envio_destino, ue.motivo_sem_canal,
                     ue.enfileirado_em, ue.aberto_em AS envio_aberto_em
                FROM public.credito_alerta_omie_episodio ep
                CROSS JOIN LATERAL (SELECT count(*)::integer AS pvs, sum(p.valor_brl) AS valor_brl
                                      FROM public.credito_alerta_omie_pv p
                                     WHERE p.episodio_id = ep.id AND p.desfecho IS NULL) pp
                LEFT JOIN LATERAL (SELECT v.* FROM public.credito_alerta_omie_envio v
                                    WHERE v.episodio_id = ep.id ORDER BY v.criado_em DESC, v.id DESC LIMIT 1) ue ON true
                LEFT JOIN public.profiles pr ON pr.user_id = ep.grupo_user_id
               WHERE ep.status = 'aberto' AND pp.pvs > 0
               ORDER BY pp.valor_brl DESC, ep.id
               LIMIT 50) x), '[]'::jsonb),
    'sensor', (SELECT jsonb_build_object(
        'episodios', (SELECT count(*) FROM public.credito_alerta_omie_episodio),
        'episodios_regularizados', (SELECT count(*) FROM public.credito_alerta_omie_episodio
                                     WHERE motivo_fechamento = 'piso_regularizado'),
        'envios_emitidos', (SELECT count(*) FROM public.credito_alerta_omie_envio WHERE status = 'enfileirado'),
        'envios_sem_canal', (SELECT count(*) FROM public.credito_alerta_omie_envio WHERE status = 'sem_canal'),
        'envios_abertos', (SELECT count(*) FROM public.credito_alerta_omie_envio WHERE aberto_em IS NOT NULL),
        'pv_faturado_com_episodio_aberto', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                             WHERE desfecho = 'faturado_com_episodio_aberto'),
        'pv_faturado_apos_alerta', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                     WHERE desfecho = 'faturado_com_episodio_aberto' AND alertado_antes),
        -- segurado só conta se houve aviso emitido antes (fechar no mesmo tick da entrada não é "segurado")
        'pv_segurado', (SELECT count(*) FROM public.credito_alerta_omie_pv
                         WHERE desfecho = 'segurado_ate_regularizar' AND alertado_antes),
        'pv_faturado_piso_nao_confirmado', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                             WHERE desfecho = 'faturado_piso_nao_confirmado'),
        'pv_faturado_apos_regularizar', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                          WHERE desfecho = 'faturado_apos_regularizar'),
        'pv_excluido', (SELECT count(*) FROM public.credito_alerta_omie_pv WHERE desfecho = 'excluido'),
        'pv_cancelado', (SELECT count(*) FROM public.credito_alerta_omie_pv WHERE desfecho = 'cancelado'),
        'pv_pendente', (SELECT count(*) FROM public.credito_alerta_omie_pv WHERE desfecho IS NULL))),
    'resumo', (SELECT to_jsonb(r) FROM public.credito_alerta_omie_resumo r ORDER BY r.dia DESC LIMIT 1),
    'rodada', (SELECT jsonb_build_object('iniciado_em', r.iniciado_em, 'terminado_em', r.terminado_em,
                                         'status', r.status, 'erros', r.erros)
                 FROM public.credito_alerta_omie_rodada r ORDER BY r.iniciado_em DESC LIMIT 1));
END;
$$;

-- ── 7. Abertura do alerta (destino do push) — grava o "aberto" do sensor ─────────────────────
-- Só um DESTINATÁRIO daquele lote abre (grava em nome de quem clicou, nunca de outro). Devolve os
-- clientes do lote para a página listar. Na lente "Ver como" o front não chama (write-guard).
CREATE OR REPLACE FUNCTION public.credito_alerta_omie_abrir(p_lote uuid)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  r record;
BEGIN
  IF v_uid IS NULL OR p_lote IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.credito_alerta_omie_envio v
        WHERE v.push_lote_id = p_lote AND v_uid = ANY (v.destinatarios)) THEN
    RAISE EXCEPTION 'credito_alerta_omie_abrir: alerta inexistente ou de outro destinatário' USING ERRCODE = '42501';
  END IF;
  FOR r IN SELECT v.id FROM public.credito_alerta_omie_envio v
            WHERE v.push_lote_id = p_lote AND v.aberto_em IS NULL
            ORDER BY v.id FOR UPDATE LOOP
    PERFORM public.credito_portao(r.id::text);
    UPDATE public.credito_alerta_omie_envio SET aberto_em = now(), aberto_por = v_uid
     WHERE id = r.id AND aberto_em IS NULL;
  END LOOP;
  PERFORM public.credito_portao(NULL);
  RETURN COALESCE((
    SELECT jsonb_agg(x ORDER BY x.valor_brl DESC NULLS LAST, x.grupo_user_id)
      FROM (SELECT ep.grupo_user_id, COALESCE(pr.razao_social, pr.name) AS nome,
                   ep.status = 'aberto' AS episodio_aberto,
                   pp.pvs, pp.valor_brl, v.vencido_brl
              FROM public.credito_alerta_omie_envio v
              JOIN public.credito_alerta_omie_episodio ep ON ep.id = v.episodio_id
              CROSS JOIN LATERAL (SELECT count(*)::integer AS pvs, sum(p.valor_brl) AS valor_brl
                                    FROM public.credito_alerta_omie_pv p
                                   WHERE p.episodio_id = ep.id AND p.desfecho IS NULL) pp
              LEFT JOIN public.profiles pr ON pr.user_id = ep.grupo_user_id
             WHERE v.push_lote_id = p_lote) x), '[]'::jsonb);
END;
$$;

-- ── 8. Grants (fecho por allowlist) ─────────────────────────────────────────────────────────
DO $grants$
DECLARE
  f record;
  g record;
BEGIN
  FOR f IN SELECT p.oid::regprocedure::text AS sig
             FROM pg_proc p
            WHERE p.oid IN ('private.credito_alerta_omie_amarelo()'::regprocedure,
                            'private.credito_alerta_omie_tick()'::regprocedure,
                            'private.credito_alerta_omie_resumo_diario()'::regprocedure,
                            'public.credito_alerta_omie_painel()'::regprocedure,
                            'public.credito_alerta_omie_abrir(uuid)'::regprocedure) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', f.sig);
    FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
               FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid = f.sig::regprocedure AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f.sig, g.papel);
    END LOOP;
  END LOOP;
END
$grants$;
REVOKE ALL ON FUNCTION public.credito_alerta_omie_painel() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.credito_alerta_omie_abrir(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.credito_alerta_omie_painel() TO authenticated;
GRANT EXECUTE ON FUNCTION public.credito_alerta_omie_abrir(uuid) TO authenticated;

-- ── 9. Cron (SQL puro; sem http direto — o push vai pelo _push_enviar, que já tem timeout) ─────
DO $cron$
BEGIN
  IF to_regnamespace('cron') IS NULL OR to_regprocedure('cron.schedule(text,text,text)') IS NULL THEN
    RAISE NOTICE 'pg_cron ausente: jobs do alerta Omie não agendados';
    RETURN;
  END IF;
  -- re-aplicar não duplica: desagenda pelo nome antes de agendar
  PERFORM cron.unschedule(j.jobid) FROM cron.job j
   WHERE j.jobname IN ('credito-alerta-omie', 'credito-alerta-omie-resumo');
  -- 7,22,37,52: depois do lote da sombra (3-59/10) ter tido tempo de gravar
  PERFORM cron.schedule('credito-alerta-omie', '7-59/15 * * * *', 'SELECT private.credito_alerta_omie_tick();');
  -- 11:00 UTC = 08:00 em São Paulo
  PERFORM cron.schedule('credito-alerta-omie-resumo', '0 11 * * *', 'SELECT private.credito_alerta_omie_resumo_diario();');
END
$cron$;

-- ── 10. Pós-condição ───────────────────────────────────────────────────────────────────────
DO $pos$
DECLARE
  t text;
  f text;
  v_ruim text;
BEGIN
  FOREACH t IN ARRAY ARRAY['credito_alerta_omie_rodada','credito_alerta_omie_episodio','credito_alerta_omie_pv',
                           'credito_alerta_omie_envio','credito_alerta_omie_resumo'] LOOP
    IF NOT (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid = ('public.' || t)::regclass) THEN
      RAISE EXCEPTION 'POS credito-alerta-omie: % sem RLS', t;
    END IF;
    IF has_table_privilege('anon', 'public.' || t, 'SELECT')
       OR has_table_privilege('authenticated', 'public.' || t, 'INSERT')
       OR has_table_privilege('authenticated', 'public.' || t, 'UPDATE')
       OR has_table_privilege('authenticated', 'public.' || t, 'DELETE') THEN
      RAISE EXCEPTION 'POS credito-alerta-omie: % com privilégio aberto', t;
    END IF;
    IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = ('public.' || t)::regclass
          AND tgname IN ('credito_alerta_guarda_linha','credito_alerta_guarda_truncate') AND NOT tgisinternal) <> 2 THEN
      RAISE EXCEPTION 'POS credito-alerta-omie: % sem as guardas de escrita', t;
    END IF;
  END LOOP;
  IF to_regclass('public.credito_alerta_omie_episodio_um_aberto') IS NULL
     OR to_regclass('public.credito_alerta_omie_envio_um_pendente') IS NULL THEN
    RAISE EXCEPTION 'POS credito-alerta-omie: índice de dedup ausente';
  END IF;

  -- ACL: ninguém por PUBLIC; anon nunca; authenticated só nas duas públicas
  FOREACH f IN ARRAY ARRAY['private.credito_alerta_omie_amarelo()', 'private.credito_alerta_omie_tick()',
                           'private.credito_alerta_omie_resumo_diario()', 'public.credito_alerta_omie_painel()',
                           'public.credito_alerta_omie_abrir(uuid)'] LOOP
    IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                WHERE p.oid = f::regprocedure AND a.grantee = 0) THEN
      RAISE EXCEPTION 'POS credito-alerta-omie: % executável por PUBLIC', f;
    END IF;
    IF has_function_privilege('anon', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS credito-alerta-omie: % executável por anon', f;
    END IF;
    IF has_function_privilege('authenticated', f, 'EXECUTE') <> (f LIKE 'public.%') THEN
      RAISE EXCEPTION 'POS credito-alerta-omie: ACL de authenticated errada em %', f;
    END IF;
  END LOOP;

  -- nada fora do escopo mudou (sombra, fila e push)
  SELECT string_agg(a.sig, ', ') INTO v_ruim
    FROM _alerta_omie_antes a
    LEFT JOIN pg_proc p ON p.oid = to_regprocedure(a.sig)
   WHERE p.oid IS NULL OR md5(p.prosrc) IS DISTINCT FROM a.corpo;
  IF v_ruim IS NOT NULL OR (SELECT count(*) FROM _alerta_omie_antes) <> 4 THEN
    RAISE EXCEPTION 'POS credito-alerta-omie: corpo fora do escopo mudou: %', COALESCE(v_ruim, 'contagem');
  END IF;

  IF to_regnamespace('cron') IS NOT NULL AND (
       (SELECT count(*) FROM cron.job WHERE jobname = 'credito-alerta-omie'
           AND command = 'SELECT private.credito_alerta_omie_tick();' AND active) <> 1
    OR (SELECT count(*) FROM cron.job WHERE jobname = 'credito-alerta-omie-resumo'
           AND command = 'SELECT private.credito_alerta_omie_resumo_diario();' AND active) <> 1
    OR EXISTS (SELECT 1 FROM cron.job WHERE jobname LIKE 'credito-alerta-omie%' AND username <> 'postgres')) THEN
    RAISE EXCEPTION 'POS credito-alerta-omie: cron ausente, duplicado ou com dono errado';
  END IF;
END
$pos$;
