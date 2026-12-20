-- ============================================================
-- Recebimento Fase 1 · PR 1.5-C1 — leitura decisória no PRIMÁRIO, sob o lock
-- Histórico: docs/historico/recebimento-1-5-c1-leitura-primario.md
-- Money-path (estoque/fiscal). O erro caro é a 2ª entrada de estoque (2º ConcluirRecebimento).
--
--   1. `ler_estado_efetivacao_nfe(p_nfe_id, p_lock_ts, p_execucao_id)` (nova) — devolve, NUMA consulta
--      ao primário (RPC = POST), a NF e o histórico de escrita/evidência/pendência que a edge
--      `omie-nfe-recebimento` usa para decidir. Antes: GET da NF e GET do histórico pelo PostgREST,
--      que podem ser servidos por réplica atrasada (Codex 1.5-C 2ª rodada) e dependiam do `count`
--      do PostgREST (residual 3 do B).
--      Só responde a quem tem o lock (`efetivacao_lock_at = p_lock_ts`) e exige a testemunha do B: a
--      `consulta_pendente` DESTA execução, gravada pela edge antes. Pares pendente/resolvida da MESMA
--      execução saem do conjunto e do teto (prod: até 3 linhas por NF; o teto de 1.000 fica alcançável
--      só por ~500 escritas/evidências reais). Teto atingido = RAISE (fail-closed).
--   (Fora do C1, founder 2026-12-20: o índice único armazém+recebimento Omie — o import classificaria a
--    duplicata como infra sem registro durável; vai ao C2. Prod 2026-12-20: 118 NFs, 0 duplicatas.)
--
-- Grants por ALLOWLIST (docs/historico/aplicar-sql-acl-allowlist.md): o default ACL do schema public
-- dá EXECUTE a anon, authenticated, service_role e sandbox_exec_* em toda função nova. Revogar por nome
-- deixaria passar papel não citado: a ACL viva é varrida e só sobram o dono e o service_role.
-- A escrita no Omie continua DESLIGADA na edge (`ARMAZENS_COM_ESCRITA` vazia).
-- Aplicação: `bun run db:aplicar db/2026-12-20-recebimento-1-5-c1-leitura-primario.sql`
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── 0. PRE (função NOVA: sem objeto vivo a travar) ─────────────────────

DO $pre$
DECLARE
  v_vivo text;
BEGIN
  IF to_regclass('public.nfe_efetivacao_tentativas') IS NULL
     OR to_regclass('public.nfe_recebimentos') IS NULL
     OR to_regclass('public.warehouses') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: tabelas do recebimento ausentes';
  END IF;
  -- A RPC: ausente (1ª aplicação) ou já esta (re-aplicação). Outra versão = alguém a mudou.
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)');
  IF v_vivo IS NOT NULL AND v_vivo IS DISTINCT FROM 'd1e4024ebd5ec4233159373873452052' THEN
    RAISE EXCEPTION 'PRE FALHOU: ler_estado_efetivacao_nfe já existe com outro corpo (md5 %)', v_vivo;
  END IF;
END
$pre$;

-- ── 1. Leitura decisória no primário ──
CREATE OR REPLACE FUNCTION public.ler_estado_efetivacao_nfe(
  p_nfe_id uuid,
  p_lock_ts timestamptz,
  p_execucao_id uuid
)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_nfe jsonb;
  v_hist jsonb;
  v_total integer;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_execucao_id IS NULL THEN
    RAISE EXCEPTION 'nfe, lock e execução são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- Posse: só quem tem o lock lê o estado para decidir.
  SELECT jsonb_build_object(
           'id', n.id,
           'numero_nfe', n.numero_nfe,
           'status', n.status,
           'omie_id_receb', n.omie_id_receb,
           'chave_acesso', n.chave_acesso,
           'efetivacao_tentativas', n.efetivacao_tentativas,
           'alterar_recebimento_ok', n.alterar_recebimento_ok,
           'alterar_etapa_ok', n.alterar_etapa_ok,
           'concluir_recebimento_ok', n.concluir_recebimento_ok,
           'efetivacao_erro', n.efetivacao_erro,
           'armazem', w.code)
    INTO v_nfe
    FROM public.nfe_recebimentos n
    LEFT JOIN public.warehouses w ON w.id = n.warehouse_id
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts;
  IF v_nfe IS NULL THEN
    RAISE EXCEPTION 'lock da NF não é desta execução' USING ERRCODE = 'RCB01';
  END IF;
  -- Testemunha de leitura atual (a mesma do B): a pendência desta execução já está gravada.
  IF NOT EXISTS (
    SELECT 1 FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao = 'consulta_pendente'
       AND t.detalhe->>'execucao' = p_execucao_id::text
  ) THEN
    RAISE EXCEPTION 'a pendência desta execução não está no ledger' USING ERRCODE = 'RCB02';
  END IF;
  -- Conjunto: escrita, evidência e pendência; sem os pares pendente/resolvida da MESMA execução.
  WITH resolvidas AS (
    SELECT DISTINCT t.detalhe->>'execucao' AS execucao
      FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao = 'consulta_resolvida'
       -- Só UUID VÁLIDO (minúsculo, como a edge grava) pareia — comparação exata (Codex código C1 2ª P1.1).
       AND t.detalhe->>'execucao' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  ), pendentes AS (
    SELECT DISTINCT t.detalhe->>'execucao' AS execucao
      FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao = 'consulta_pendente'
       -- Só UUID VÁLIDO (minúsculo, como a edge grava) pareia — comparação exata (Codex código C1 2ª P1.1).
       AND t.detalhe->>'execucao' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  ), pares AS (
    SELECT r.execucao FROM resolvidas r JOIN pendentes p USING (execucao)
     WHERE r.execucao IS DISTINCT FROM p_execucao_id::text
  ), conjunto AS (
    SELECT t.id, t.operacao, t.fase, t.sucesso, t.detalhe, t.created_at
      FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento', 'reconciliado',
                          'omie_recebida_vista', 'consulta_pendente', 'consulta_resolvida')
       -- NOT EXISTS (não NOT IN): pendência sem execução legível FICA no conjunto (trava a edge).
       AND NOT (t.operacao IN ('consulta_pendente', 'consulta_resolvida')
                AND EXISTS (SELECT 1 FROM pares pr WHERE pr.execucao = t.detalhe->>'execucao'))
  )
  SELECT count(*)::integer,
         coalesce(jsonb_agg(jsonb_build_object(
           'id', c.id, 'operacao', c.operacao, 'fase', c.fase, 'sucesso', c.sucesso,
           'detalhe', c.detalhe, 'created_at', c.created_at)
           ORDER BY c.created_at DESC, c.id DESC), '[]'::jsonb)
    INTO v_total, v_hist
    FROM conjunto c;
  IF v_total >= 1000 THEN
    RAISE EXCEPTION 'histórico da NF acima do teto (% linhas)', v_total USING ERRCODE = 'RCB03';
  END IF;
  RETURN jsonb_build_object('nfe', v_nfe, 'historico', v_hist, 'total', v_total);
END;
$function$;

COMMENT ON FUNCTION public.ler_estado_efetivacao_nfe(uuid, timestamptz, uuid) IS
  'Recebimento 1.5-C1: NF + histórico de escrita/evidência/pendência numa leitura do primário, só para o dono do lock e com a pendência desta execução gravada. RCB01 lock alheio · RCB02 sem testemunha · RCB03 teto.';

-- ALLOWLIST: fora o dono e o service_role, ninguém executa (inclui PUBLIC = grantee 0).
DO $acl$
DECLARE
  r record;
  v_dono oid;
BEGIN
  SELECT p.proowner INTO v_dono FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)');
  REVOKE ALL ON FUNCTION public.ler_estado_efetivacao_nfe(uuid, timestamptz, uuid) FROM PUBLIC;
  FOR r IN
    SELECT DISTINCT a.grantee
      FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     WHERE p.oid = to_regprocedure('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)')
       AND a.grantee <> 0 AND a.grantee <> v_dono
       AND a.grantee <> 'service_role'::regrole
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.ler_estado_efetivacao_nfe(uuid, timestamptz, uuid) FROM %I', r.grantee::regrole::text);
  END LOOP;
END
$acl$;
GRANT EXECUTE ON FUNCTION public.ler_estado_efetivacao_nfe(uuid, timestamptz, uuid) TO service_role;

-- ── 2. PÓS ───────────────────────────────────────────────────────────
DO $pos$
DECLARE
  v_md5 text;
  v_fora text;
BEGIN
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)');
  IF v_md5 IS DISTINCT FROM 'd1e4024ebd5ec4233159373873452052' THEN
    RAISE EXCEPTION 'POS FALHOU: ler_estado_efetivacao_nfe com corpo inesperado (md5 %)', coalesce(v_md5, '<ausente>');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
     WHERE p.oid = to_regprocedure('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)')
       AND p.prosecdef AND p.proconfig @> ARRAY['search_path=public'] AND p.provolatile = 'v'
  ) THEN
    RAISE EXCEPTION 'POS FALHOU: ler_estado_efetivacao_nfe sem SECURITY DEFINER, sem search_path ou não VOLATILE';
  END IF;
  -- Allowlist provada pela ACL viva: só dono e service_role; PUBLIC ausente.
  SELECT string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END, ',')
    INTO v_fora
    FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
   WHERE p.oid = to_regprocedure('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)')
     AND a.privilege_type = 'EXECUTE'
     AND a.grantee <> p.proowner
     AND a.grantee <> 'service_role'::regrole;
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: EXECUTE de ler_estado_efetivacao_nfe fora da allowlist: %', v_fora;
  END IF;
  -- 2ª testemunha, pelo caminho que o banco usa de fato (herança de papel incluída).
  FOR v_md5 IN SELECT rolname FROM pg_catalog.pg_roles
                WHERE rolname IN ('anon', 'authenticated', 'sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai', 'claude_ro')
  LOOP
    IF has_function_privilege(v_md5, 'public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: % executa ler_estado_efetivacao_nfe', v_md5;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('service_role', 'public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: service_role sem EXECUTE em ler_estado_efetivacao_nfe';
  END IF;
  RAISE NOTICE 'recebimento 1.5-C1: leitura no primário com allowlist ok';
END
$pos$;
