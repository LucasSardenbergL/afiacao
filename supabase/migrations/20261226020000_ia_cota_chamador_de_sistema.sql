-- ============================================================
-- Cota de IA para CHAMADOR DE SISTEMA (cron, sem usuário)
-- Fatia F0.3 do plano docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md (spec §6.9).
--
-- `ia_consumir_cota` conta por (user_id, funcao), com user_id NOT NULL REFERENCES auth.users, e recusa usuário
-- nulo (22023). O agente de pedido roda por cron, sem usuário: com ela, nasceria sem ler nenhuma mensagem. Criar
-- um usuário de serviço em auth.users seria criar identidade; esta variante não precisa de nenhuma.
--
-- O consumo é contado por FUNÇÃO, somando todos os chamadores. `chamador` é só rastro (quem gastou), nunca chave:
-- se fosse, trocar o rótulo renovaria a cota.
--
-- `ia_consumir_cota` e `ia_uso_evento` NÃO mudam. Os limites moram na mesma `ia_uso_limite`, ajustáveis por UPDATE.
--
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-ia-cota-sistema.sh.
-- ============================================================

-- ── 1) Eventos de consumo do sistema ────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.ia_uso_evento_sistema (
  id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  chamador  text NOT NULL,
  funcao    text NOT NULL,
  criado_em timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT ia_uso_evento_sistema_chamador_nao_vazio CHECK (btrim(chamador) <> ''),
  CONSTRAINT ia_uso_evento_sistema_funcao_nao_vazia CHECK (btrim(funcao) <> '')
);

CREATE INDEX IF NOT EXISTS ia_uso_evento_sistema_janela_idx
  ON public.ia_uso_evento_sistema (funcao, criado_em DESC);

COMMENT ON TABLE public.ia_uso_evento_sistema IS
  'Consumo de IA por chamador de sistema (cron). Escrita só por ia_consumir_cota_sistema, que também apaga, a cada consumo, o que passou de 7 dias.';

-- RLS sem policy = nega tudo para anon/authenticated. Sem FORCE: a RPC roda como owner e precisa gravar.
-- REVOKE nominal porque o default privileges do schema dá ALL a anon e authenticated.
ALTER TABLE public.ia_uso_evento_sistema ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.ia_uso_evento_sistema FROM PUBLIC, anon, authenticated;

-- ── 2) Limites iniciais (globais por função) ────────────────────────────────
-- Base: cerca de 24 pedidos por dia útil, reprocessamentos e mensagens que não são pedido. Rever com a primeira
-- semana de uso. DO NOTHING de propósito: reaplicar não desfaz ajuste do founder.
INSERT INTO public.ia_uso_limite (funcao, limite_hora, limite_dia) VALUES
  ('agente-pedido-extracao',    60, 400),
  ('agente-pedido-transcricao', 40, 200)
ON CONFLICT (funcao) DO NOTHING;

-- ── 3) Consumo atômico: decide e registra na mesma transação ────────────────
CREATE OR REPLACE FUNCTION public.ia_consumir_cota_sistema(
  p_chamador text,
  p_funcao   text
)
RETURNS TABLE (
  permitido          boolean,
  motivo             text,
  usado_hora         integer,
  limite_hora        integer,
  usado_dia          integer,
  limite_dia         integer,
  libera_em_segundos integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_agora       timestamptz;
  v_limite_hora integer;
  v_limite_dia  integer;
  v_usado_hora  integer;
  v_usado_dia   integer;
  v_espera_hora integer;  -- NULL = a janela tem vaga
  v_espera_dia  integer;
BEGIN
  IF p_chamador IS NULL OR btrim(p_chamador) = '' OR p_funcao IS NULL OR btrim(p_funcao) = '' THEN
    RAISE EXCEPTION 'ia_consumir_cota_sistema: p_chamador e p_funcao são obrigatórios'
      USING ERRCODE = '22023';
  END IF;

  -- Serializa por função: sem isto, duas execuções no último crédito leem o mesmo contador e ambas passam.
  -- O prefixo separa esta trava da de ia_consumir_cota. Cai sozinha no fim da transação.
  PERFORM pg_advisory_xact_lock(hashtextextended('ia_cota_sistema:' || p_funcao, 0));
  -- Depois da trava: now() seria o início da transação, anterior à espera.
  v_agora := clock_timestamp();

  SELECT l.limite_hora, l.limite_dia
    INTO v_limite_hora, v_limite_dia
    FROM public.ia_uso_limite l
   WHERE l.funcao = p_funcao;

  -- FAIL-CLOSED: função sem limite configurado não gasta orçamento.
  IF NOT FOUND THEN
    RETURN QUERY SELECT false, 'sem_limite'::text, 0, 0, 0, 0, 0;
    RETURN;
  END IF;

  SELECT
      count(*) FILTER (WHERE e.criado_em > v_agora - interval '1 hour')::integer,
      count(*)::integer
    INTO v_usado_hora, v_usado_dia
    FROM public.ia_uso_evento_sistema e
   WHERE e.funcao = p_funcao
     AND e.criado_em > v_agora - interval '24 hours';

  -- Janela deslizante: a vaga abre quando a `limite`-ésima chamada mais recente sai da janela. Vale também se o
  -- limite foi reduzido a quente (usado > limite).
  IF v_usado_hora >= v_limite_hora THEN
    v_espera_hora := (
      SELECT GREATEST(1, ceil(extract(epoch FROM (e.criado_em + interval '1 hour' - v_agora))))::integer
        FROM public.ia_uso_evento_sistema e
       WHERE e.funcao = p_funcao AND e.criado_em > v_agora - interval '1 hour'
       ORDER BY e.criado_em DESC
      OFFSET (v_limite_hora - 1) LIMIT 1);
  END IF;
  IF v_usado_dia >= v_limite_dia THEN
    v_espera_dia := (
      SELECT GREATEST(1, ceil(extract(epoch FROM (e.criado_em + interval '24 hours' - v_agora))))::integer
        FROM public.ia_uso_evento_sistema e
       WHERE e.funcao = p_funcao AND e.criado_em > v_agora - interval '24 hours'
       ORDER BY e.criado_em DESC
      OFFSET (v_limite_dia - 1) LIMIT 1);
  END IF;

  -- Com as DUAS janelas cheias, a vaga só existe quando a mais demorada abrir: o motivo e a espera são os dela.
  IF v_espera_hora IS NOT NULL OR v_espera_dia IS NOT NULL THEN
    RETURN QUERY SELECT false,
                        CASE WHEN COALESCE(v_espera_dia, 0) > COALESCE(v_espera_hora, 0) THEN 'dia' ELSE 'hora' END,
                        v_usado_hora, v_limite_hora, v_usado_dia, v_limite_dia,
                        GREATEST(v_espera_hora, v_espera_dia);
    RETURN;
  END IF;

  INSERT INTO public.ia_uso_evento_sistema (chamador, funcao, criado_em) VALUES (p_chamador, p_funcao, v_agora);

  -- Purga na própria escrita (sem cron novo): 7 dias, como em ia_uso_evento. É oportunista: função que deixar de
  -- ser usada guarda os últimos eventos (só rótulo e hora, nenhum dado de cliente).
  DELETE FROM public.ia_uso_evento_sistema e
   WHERE e.funcao = p_funcao AND e.criado_em < v_agora - interval '7 days';

  -- Os contadores já incluem esta chamada.
  RETURN QUERY SELECT true, 'ok'::text, v_usado_hora + 1, v_limite_hora,
                      v_usado_dia + 1, v_limite_dia, 0;
END;
$fn$;

REVOKE ALL ON FUNCTION public.ia_consumir_cota_sistema(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.ia_consumir_cota_sistema(text, text) TO service_role;

COMMENT ON FUNCTION public.ia_consumir_cota_sistema(text, text) IS
  'Cota de IA por função para chamador de sistema (cron): decide e registra numa transação só. '
  'Fail-closed: função sem linha em ia_uso_limite é negada com sem_limite. Só service_role executa.';

-- ── PÓS ─────────────────────────────────────────────────────────────────────
DO $post$
DECLARE
  v_fn  oid := to_regprocedure('public.ia_consumir_cota_sistema(text,text)')::oid;
  v_tab oid := to_regclass('public.ia_uso_evento_sistema')::oid;
BEGIN
  IF v_fn IS NULL OR v_tab IS NULL THEN
    RAISE EXCEPTION 'POS_COTA_SISTEMA_FALHOU: função ou tabela ausente';
  END IF;
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_fn) IS DISTINCT FROM 'ec16204a737d615b64ff2bc22f477cd1' THEN
    RAISE EXCEPTION 'POS_COTA_SISTEMA_FALHOU: corpo da função não é o provado';
  END IF;
  IF has_function_privilege('public', v_fn, 'EXECUTE') OR has_function_privilege('anon', v_fn, 'EXECUTE')
     OR has_function_privilege('authenticated', v_fn, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_COTA_SISTEMA_FALHOU: EXECUTE tem de ser só de service_role';
  END IF;
  -- IF NOT EXISTS aceitaria uma tabela homônima já aberta: o estado se confere, não se presume.
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = v_tab)
     OR EXISTS (SELECT 1 FROM pg_catalog.pg_policy p WHERE p.polrelid = v_tab)
     OR has_table_privilege('anon', v_tab, 'SELECT,INSERT,UPDATE,DELETE')
     OR has_table_privilege('authenticated', v_tab, 'SELECT,INSERT,UPDATE,DELETE') THEN
    RAISE EXCEPTION 'POS_COTA_SISTEMA_FALHOU: tabela sem RLS, com policy ou aberta ao JWT';
  END IF;
  -- Uma tabela homônima sem `chamador` passaria no apply e só falharia no primeiro consumo.
  IF (SELECT string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod) || ' ' || a.attnotnull || ' ' || a.atthasdef, ', '
                        ORDER BY a.attname)
        FROM pg_catalog.pg_attribute a WHERE a.attrelid = v_tab AND a.attnum > 0 AND NOT a.attisdropped)
     IS DISTINCT FROM 'chamador text true false, criado_em timestamp with time zone true true, funcao text true false, id uuid true true' THEN
    RAISE EXCEPTION 'POS_COTA_SISTEMA_FALHOU: colunas da tabela não são as desta migration';
  END IF;
  IF (SELECT count(*) FROM public.ia_uso_limite l
       WHERE l.funcao IN ('agente-pedido-extracao', 'agente-pedido-transcricao')) <> 2 THEN
    RAISE EXCEPTION 'POS_COTA_SISTEMA_FALHOU: limites do agente ausentes';
  END IF;
  RAISE NOTICE 'POS_COTA_SISTEMA_OK';
END
$post$;
