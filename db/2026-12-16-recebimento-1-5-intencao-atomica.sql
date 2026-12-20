-- ============================================================
-- Recebimento Fase 1 · PR 1.5 — lote não bloqueante: as guardas de BANCO da escrita no Omie
-- Plano: docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md (Fase 1, PR 1.5)
-- Histórico: docs/historico/recebimento-1-5-lote-nao-bloqueante.md
-- Money-path (estoque/fiscal). Fecha os pré-requisitos de banco herdados do 1.4 (Codex P1.3) e o
-- achado do challenge do 1.5 (Codex 2026-12-15) enquanto a prod tem ZERO intenções de escrita:
--
--   1. `claim_nfe_efetivacao_lock` — mesma assinatura, TTL ÚNICO no banco: o lock só é tomado se
--      tiver mais de 10 min, qualquer que seja o `p_cutoff` (o cron `omie-nfe-reconcile` usava 5 min
--      e podia roubar o lock de uma efetivação viva). E o token `p_lock_ts` tem de estar a ±60 s do
--      relógio do BANCO (Codex P1.1: TTL medido com dois relógios) — fora disso, não toma.
--   2. `registrar_intencao_efetivacao_nfe` (nova) — POSSE do lock + INTENÇÃO no ledger numa só
--      transação (antes: SELECT da posse, depois INSERT; o lock podia trocar de dono no meio). Só
--      grava se o lock é do chamador E tem menos de 7 min (folga de 3 min ≥ o teto de 140 s de uma
--      chamada ao Omie antes de o TTL de 10 min deixar outro tomar). `false` = não é dono → nada vai
--      ao Omie. EXECUTE só service_role.
--   3. índice único `uq_nfe_concluir_intencao` — NO MÁXIMO UMA intenção de `ConcluirRecebimento` por
--      NF, na vida inteira dela (Codex 1.5): o 2º Concluir (2ª entrada de estoque) falha no banco,
--      não depende só da leitura do histórico pela edge.
--
-- A escrita no Omie continua DESLIGADA na edge (v2.1, `ARMAZENS_COM_ESCRITA` vazia). Estas guardas
-- entram antes porque são estruturais e não há linha antiga a compatibilizar.
-- Aplicação: `bun run db:aplicar db/2026-12-16-recebimento-1-5-intencao-atomica.sql`
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── 0. TRAVA → PRE ───────────────────────────────────────────────────
DO $trava$
BEGIN
  IF to_regprocedure('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.claim_nfe_efetivacao_lock(uuid, timestamptz, timestamptz) VOLATILE;
  END IF;
END
$trava$;
LOCK TABLE public.nfe_efetivacao_tentativas IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE
  v_vivo text;
  v_dups integer;
BEGIN
  -- md5 do corpo vivo ∈ {predecessor revisado (psql-ro 2026-12-15), este}.
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('1b66e565a608d3336038846363728b33', '61e8f0f84683720be85eee6d379a55d4') THEN
    RAISE EXCEPTION 'PRE FALHOU: claim_nfe_efetivacao_lock vivo (md5 %) não é o predecessor revisado nem este', coalesce(v_vivo, '<ausente>');
  END IF;
  -- A RPC: ausente (1ª aplicação) ou já esta (re-aplicação). Outra versão = alguém a mudou.
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)');
  IF v_vivo IS NOT NULL AND v_vivo IS DISTINCT FROM '38a82f07a1692a379009cf037367e08b' THEN
    RAISE EXCEPTION 'PRE FALHOU: registrar_intencao_efetivacao_nfe já existe com outro corpo (md5 %)', v_vivo;
  END IF;
  IF to_regclass('public.nfe_efetivacao_tentativas') IS NULL
     OR to_regclass('public.nfe_recebimentos') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: tabelas do recebimento ausentes';
  END IF;
  -- O índice único não pode nascer sobre duplicata (prod: 0 linhas de escrita).
  SELECT count(*) INTO v_dups FROM (
    SELECT nfe_recebimento_id FROM public.nfe_efetivacao_tentativas
     WHERE operacao = 'concluir_recebimento' AND fase = 'intencao'
     GROUP BY 1 HAVING count(*) > 1) d;
  IF v_dups > 0 THEN
    RAISE EXCEPTION 'PRE FALHOU: % NF(s) já com 2+ intenções de Concluir — investigar antes', v_dups;
  END IF;
END
$pre$;

-- ── 1. Lock: TTL único no banco + token coerente com o relógio do banco ──
CREATE OR REPLACE FUNCTION public.claim_nfe_efetivacao_lock(p_nfe_id uuid, p_lock_ts timestamptz, p_cutoff timestamptz)
 RETURNS TABLE(id uuid)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.nfe_recebimentos AS n
     SET efetivacao_lock_at = p_lock_ts
   WHERE n.id = p_nfe_id
     -- clock_timestamp(), não now(): now() é o início da TRANSAÇÃO (Codex código 1.5 P1.3).
     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.id;
$function$;

-- ── 2. Intenção + posse numa transação ──
CREATE OR REPLACE FUNCTION public.registrar_intencao_efetivacao_nfe(
  p_nfe_id uuid,
  p_lock_ts timestamptz,
  p_tentativa integer,
  p_operacao text,
  p_detalhe jsonb,
  p_execucao_id uuid,
  p_executado_por uuid,
  p_versao text
)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
BEGIN
  IF p_operacao IS NULL OR p_operacao NOT IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento') THEN
    RAISE EXCEPTION 'operação de escrita desconhecida: %', coalesce(p_operacao, '<null>') USING ERRCODE = '22023';
  END IF;
  IF p_detalhe IS NULL OR jsonb_typeof(p_detalhe) <> 'object' THEN
    RAISE EXCEPTION 'intenção sem detalhe (objeto) — o ledger é a prova do que foi pedido' USING ERRCODE = '22023';
  END IF;
  IF p_lock_ts IS NULL OR p_tentativa IS NULL THEN
    RAISE EXCEPTION 'lock e tentativa são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- Posse: a linha da NF trancada até o fim da transação — o claim concorrente espera, e ao
  -- seguir já encontra a intenção gravada.
  PERFORM 1 FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  -- Folga: com menos de 3 min até o TTL, a chamada ao Omie (teto 140 s) poderia terminar com o lock
  -- já tomado por outro. Não é dono "o bastante" → não grava, nada vai ao Omie. O relógio é lido
  -- DEPOIS do FOR UPDATE (clock_timestamp): a espera pela trava conta (Codex código 1.5 P1.3); o
  -- lock_timeout da função limita essa espera a 5 s.
  IF p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN false;
  END IF;
  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao)
  VALUES
    (p_nfe_id, p_tentativa, p_operacao, NULL, 'intencao', p_detalhe, p_execucao_id, p_executado_por, p_versao);
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) TO service_role;

COMMENT ON FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) IS
  'Recebimento 1.5: grava a intenção de escrita no Omie SÓ com a posse do lock (mesma transação). false = não é dono; nada deve ser enviado.';

-- ── 3. No máximo UMA intenção de Concluir por NF, para sempre ──
CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_concluir_intencao
  ON public.nfe_efetivacao_tentativas (nfe_recebimento_id)
  WHERE operacao = 'concluir_recebimento' AND fase = 'intencao';

-- ── 4. PÓS ───────────────────────────────────────────────────────────
DO $pos$
DECLARE
  v_md5 text;
  v_def text;
  r record;
BEGIN
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)');
  IF v_md5 IS DISTINCT FROM '61e8f0f84683720be85eee6d379a55d4' THEN
    RAISE EXCEPTION 'POS FALHOU: claim_nfe_efetivacao_lock com corpo inesperado (md5 %)', coalesce(v_md5, '<ausente>');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
     WHERE p.oid = to_regprocedure('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)')
       AND p.prosecdef AND p.proconfig @> ARRAY['search_path=public'] AND p.provolatile = 'v'
  ) THEN
    RAISE EXCEPTION 'POS FALHOU: claim_nfe_efetivacao_lock sem SECURITY DEFINER, sem search_path ou não VOLATILE';
  END IF;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)');
  IF v_md5 IS DISTINCT FROM '38a82f07a1692a379009cf037367e08b' THEN
    RAISE EXCEPTION 'POS FALHOU: registrar_intencao_efetivacao_nfe com corpo inesperado (md5 %)', coalesce(v_md5, '<ausente>');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
     WHERE p.oid = to_regprocedure('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)')
       AND p.prosecdef AND p.proconfig @> ARRAY['search_path=public', 'lock_timeout=5s']
  ) THEN
    RAISE EXCEPTION 'POS FALHOU: registrar_intencao_efetivacao_nfe ausente, sem SECURITY DEFINER, search_path ou lock_timeout';
  END IF;
  -- As DUAS pontas fechadas (PUBLIC herdado por anon/authenticated) e o service_role aberto.
  FOR r IN SELECT x.papel, x.esperado FROM (VALUES ('anon', false), ('authenticated', false), ('service_role', true)) x(papel, esperado) LOOP
    IF has_function_privilege(r.papel, 'public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)', 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de % = % (esperado %)', r.papel, NOT r.esperado, r.esperado;
    END IF;
    IF has_function_privilege(r.papel, 'public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)', 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE do claim para % mudou (esperado %)', r.papel, r.esperado;
    END IF;
  END LOOP;
  SELECT pg_get_indexdef(i.indexrelid) INTO v_def FROM pg_catalog.pg_index i
   WHERE i.indexrelid = to_regclass('public.uq_nfe_concluir_intencao') AND i.indisunique AND i.indisvalid;
  IF v_def IS DISTINCT FROM
     'CREATE UNIQUE INDEX uq_nfe_concluir_intencao ON public.nfe_efetivacao_tentativas USING btree (nfe_recebimento_id) WHERE ((operacao = ''concluir_recebimento''::text) AND (fase = ''intencao''::text))' THEN
    RAISE EXCEPTION 'POS FALHOU: índice único de Concluir ausente, inválido ou com outro predicado (atual: %)', coalesce(v_def, '<nenhum>');
  END IF;
  RAISE NOTICE 'recebimento 1.5: claim com TTL único, intenção atômica e Concluir único ok';
END
$pos$;
