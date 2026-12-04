-- ============================================================
-- Exclusão PROVADA da OS (fatia A3 do 2.2) — fecha os bloqueadores de exclusão que impedem ligar
-- private.recibo_por_conta_habilitado(). Continua DESLIGADO: ligar a flag é decisão do founder, não desta migration.
-- Depende da 20261204141359_os_recibo_registro_local.sql (PR-A2): aplique as duas nessa ordem.
--
-- POR QUE EXISTE (Codex r4 do PR-A2, itens do handoff A3):
--   B1  a lápide do recibo era gravada com o PID que a RPC lia NA HORA, não com o que a edge provou ausente no Omie:
--       a exclusão consulta a chave (ausente), outra aba despacha, cria, confirma e fecha antes da lápide → lápide com
--       um PID nunca consultado e a OS viva no Omie. Agora a edge passa a PROVA (recibos com o nº de despachos que viu
--       + PIDs provados ausentes) e a RPC recusa, sob os locks, se o estado mudou ou se algum PID local não foi provado.
--   B2  o delete_order legado decidia o ExcluirOS só pelo espelho e tolerava a falha do Omie, e a lápide do legado
--       (gravada ANTES) ficava definitiva sobre uma OS viva. Agora a lápide do legado também exige a prova: PID do
--       espelho e da reserva, sob lock, só entram se provados ausentes. Desligada, a RPC segue no-op (legado igual).
--   B3  o trigger de orders/espelho era inerte sem recibo: a aba legada recriava o pedido depois da exclusão legada.
--       Agora lápide gravada recusa SEMPRE; sem recibo, o trigger espera a exclusão legada em curso (advisory do
--       rascunho, compartilhado) e relê.
--   B6  virada da flag: uma exclusão legada que recebeu o no-op (flag false) pode apagar o local DEPOIS de a 1ª adoção
--       habilitada criar o recibo. Agora o DELETE em orders/espelho de pedido COM recibo exige a lápide (trigger), e
--       o trigger espera o preparar_envio em voo (mesmo advisory) antes de decidir.
--   B7  a postcondição do PR-A2 conferia só nome e tabela dos triggers; esta confere também tgenabled, a função, o
--       tipo (BEFORE ROW INSERT/DELETE) e o argumento de todos.
--   Codex r1 da A3: a prova leva a VERSÃO de cada recibo (despacho já contado que fecha sem PID depois da consulta
--       muda a versão) e as CHAVES consultadas (reserva sem PID só sai com a chave provada ausente); reserva sem PID
--       adquirida há < 5 min por quem não é recibo = IncluirOS legado em voo → recusa; o legado registra a INTENÇÃO
--       sob o advisory antes do HTTP (bloqueia adoção e aquisição da reserva) e a lápide provada a confirma ou a
--       desfaz; a aquisição da reserva respeita a lápide; o apagar local é UMA transação (apagar_registro_local_os).
-- As assinaturas antigas de 1 argumento ficam (a edge velha as chama até o deploy): desligadas, o comportamento é o
-- de antes; ligadas, recusam — sem prova não há lápide.
--
-- Aplicação: `bun run db:aplicar` (a transação é do executor — sem BEGIN/COMMIT aqui). Só aditiva e idempotente.
-- ============================================================

-- Lápide PENDENTE (intenção do legado, antes do HTTP) × PROVADA. As existentes (A2) são provadas.
ALTER TABLE public.afiacao_os_exclusao ADD COLUMN IF NOT EXISTS provada boolean NOT NULL DEFAULT true;
-- Dono da lápide PENDENTE (Codex r2 da A3, P0 #3): só a tentativa que a iniciou a promove ou desfaz; outra exclusão
-- do mesmo pedido recusa enquanto ela é recente (10 min > o teto de parede da edge), e a velha (edge morta) é retomada.
ALTER TABLE public.afiacao_os_exclusao ADD COLUMN IF NOT EXISTS tentativa uuid;
ALTER TABLE public.afiacao_os_exclusao ADD COLUMN IF NOT EXISTS iniciada_em timestamptz;

-- ── Prova: forma conferida antes de qualquer lock ────────────────────────────────────────────────────────────────
-- p_prova = {"recibos": [{"id": uuid, "despachos": int ≥ 0, "versao": int ≥ 0}, ...], "ausentes": [pid > 0, ...],
--            "chaves": [chave consultada e provada sem OS viva, ...]}   (o legado não leva "recibos")
-- Ilegível = 22023 com marca, nunca cast que estoura com outra SQLSTATE.
CREATE OR REPLACE FUNCTION private.os_exclusao_ausentes(p_prova jsonb, p_marca text)
RETURNS bigint[]
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_prova IS NULL OR jsonb_typeof(p_prova) <> 'object' OR jsonb_typeof(p_prova -> 'ausentes') IS DISTINCT FROM 'array'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_prova -> 'ausentes') x
                 WHERE jsonb_typeof(x) <> 'number' OR x::text !~ '^[1-9][0-9]{0,17}$') THEN
    RAISE EXCEPTION '%: prova ilegivel (ausentes)', p_marca USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(p_prova -> 'chaves') IS DISTINCT FROM 'array'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_prova -> 'chaves') x WHERE jsonb_typeof(x) <> 'string') THEN
    RAISE EXCEPTION '%: prova ilegivel (chaves)', p_marca USING ERRCODE = '22023';
  END IF;
  RETURN ARRAY(SELECT (x::text)::bigint FROM jsonb_array_elements(p_prova -> 'ausentes') x);
END;
$$;
REVOKE ALL ON FUNCTION private.os_exclusao_ausentes(jsonb, text) FROM PUBLIC, anon, authenticated;

-- Reserva da OS sem PID, adquirida há < 5 min por quem não é o recibo (o legado renova reservado_em ao ADQUIRIR,
-- antes do IncluirOS; a janela dele é 3 min): um IncluirOS antigo pode estar em voo e a consulta da chave não o vê.
CREATE OR REPLACE FUNCTION private.os_reserva_legada_em_voo(p_order_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM public.afiacao_os_envio e
                  WHERE e.order_id = p_order_id AND e.omie_codigo_os IS NULL
                    AND coalesce(e.assinatura, '') NOT LIKE 'recibo:%'
                    AND e.reservado_em > clock_timestamp() - interval '5 minutes')
$$;
REVOKE ALL ON FUNCTION private.os_reserva_legada_em_voo(uuid) FROM PUBLIC, anon, authenticated;

-- ── Lápide do recibo com a prova (B1) ────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.registrar_exclusao_os(p_order_id uuid, p_prova jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pids bigint[];
  v_ausentes bigint[];
  v_n int;
  v_pid_esp bigint;
  v_pid_res bigint;
  v_chave_res text;
  v_fora bigint;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  v_ausentes := private.os_exclusao_ausentes(p_prova, 'REGISTRAR_EXCLUSAO_OS_PROVA');
  IF jsonb_typeof(p_prova -> 'recibos') IS DISTINCT FROM 'array'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_prova -> 'recibos') x
                 WHERE jsonb_typeof(x) <> 'object' OR jsonb_typeof(x -> 'id') IS DISTINCT FROM 'string'
                    OR (x ->> 'id') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
                    OR jsonb_typeof(x -> 'despachos') IS DISTINCT FROM 'number' OR (x -> 'despachos')::text !~ '^[0-9]{1,9}$'
                    OR jsonb_typeof(x -> 'versao') IS DISTINCT FROM 'number' OR (x -> 'versao')::text !~ '^[0-9]{1,9}$') THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_PROVA: prova ilegivel (recibos)' USING ERRCODE = '22023';
  END IF;
  -- Ordem do PR-A1/A2: advisory do rascunho → reserva → recibos → espelho.
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  SELECT e.omie_codigo_os, e.chave_integracao INTO v_pid_res, v_chave_res
    FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  PERFORM 1 FROM public.pedido_recibo_conta o
   WHERE o.os_order_id = p_order_id ORDER BY o.id FOR UPDATE;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_SEM_RECIBO: % nao e OS de recibo', p_order_id USING ERRCODE = 'P0002';
  END IF;
  SELECT s.omie_codigo_os INTO v_pid_esp FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id FOR UPDATE;
  -- Despacho ABERTO e recente = um IncluirOS pode estar em voo (PR-A2): recusa, a exclusão relê o Omie. Fechado
  -- como erro_transporte há < 10 min também (Codex r2 da A3, P0 #6): a escrita no Omie é INDETERMINADA — a OS pode
  -- nascer depois de a consulta da chave dizer ausente.
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d JOIN public.pedido_recibo_conta o ON o.id = d.recibo_id
              WHERE o.os_order_id = p_order_id
                AND ((d.concluido_em IS NULL AND d.despachado_em > clock_timestamp() - interval '10 minutes')
                     OR (d.desfecho = 'erro_transporte' AND d.concluido_em > clock_timestamp() - interval '10 minutes'))) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_EM_VOO: envio da OS de % em andamento — exclua de novo em instantes', p_order_id
      USING ERRCODE = '55000';
  END IF;
  -- Reserva sem PID adquirida há pouco por quem NÃO é o recibo (assinatura legada) = IncluirOS do caminho antigo em
  -- voo com a mesma chave (Codex r1 da A3, P0 #2): a consulta da chave pode ter precedido a criação. Recusa.
  IF private.os_reserva_legada_em_voo(p_order_id) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_EM_VOO: envio legado da OS de % em andamento — exclua de novo em instantes', p_order_id
      USING ERRCODE = '55000';
  END IF;
  SELECT array_agg(DISTINCT o.erp_id) INTO v_pids
    FROM public.pedido_recibo_conta o
   WHERE o.os_order_id = p_order_id AND o.erp_id IS NOT NULL;
  IF coalesce(array_length(v_pids, 1), 0) > 1 THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_CONFLITO: recibos de % apontam para OS diferentes %', p_order_id, v_pids
      USING ERRCODE = '23514';
  END IF;
  -- B1: os recibos, os despachos e a VERSÃO de cada um são EXATAMENTE os que a prova viu antes de consultar o Omie
  -- (despacho novo = IncluirOS que a consulta não cobriu; despacho já contado que fechou depois — concluir_despacho
  -- sobe a versão — idem; recibo novo idem). Sob a reserva FOR UPDATE nenhum despacho entra.
  IF EXISTS (
       (SELECT o.id, (SELECT count(*) FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id)::int, o.versao
          FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id
        EXCEPT
        SELECT (x ->> 'id')::uuid, (x ->> 'despachos')::int, (x ->> 'versao')::int FROM jsonb_array_elements(p_prova -> 'recibos') x)
       UNION ALL
       (SELECT (x ->> 'id')::uuid, (x ->> 'despachos')::int, (x ->> 'versao')::int FROM jsonb_array_elements(p_prova -> 'recibos') x
        EXCEPT
        SELECT o.id, (SELECT count(*) FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id)::int, o.versao
          FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id)) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_PROVA_MUDOU: os recibos de % mudaram desde a consulta ao Omie — exclua de novo', p_order_id
      USING ERRCODE = '40001';
  END IF;
  -- Todo PID que o banco conhece para esta OS (recibos, reserva, espelho) tem de ter sido provado ausente.
  SELECT p INTO v_fora
    FROM unnest(coalesce(v_pids, '{}'::bigint[]) || ARRAY[v_pid_res, v_pid_esp]) p
   WHERE p IS NOT NULL AND NOT (p = ANY (v_ausentes))
   LIMIT 1;
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_PROVA_MUDOU: a OS % do pedido % nao foi provada ausente no Omie — exclua de novo', v_fora, p_order_id
      USING ERRCODE = '40001';
  END IF;
  -- Reserva SEM PID: a chave dela pode ter uma OS criada cujo PID nunca voltou — só sai com a chave consultada.
  IF v_chave_res IS NOT NULL AND v_pid_res IS NULL
     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(p_prova -> 'chaves') c WHERE c = v_chave_res) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_PROVA_MUDOU: a chave % da reserva de % nao foi consultada no Omie — exclua de novo', v_chave_res, p_order_id
      USING ERRCODE = '40001';
  END IF;
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os, provada)
  VALUES (p_order_id, coalesce(v_pids[1], v_pid_res, v_pid_esp, v_ausentes[1]), true)
  ON CONFLICT (order_id) DO UPDATE SET provada = true;
  RETURN jsonb_build_object('order_id', p_order_id, 'omie_codigo_os', coalesce(v_pids[1], v_pid_res, v_pid_esp, v_ausentes[1]));
END;
$$;

-- Assinatura antiga (edge do PR-A2): desligada, igual a antes; ligada, recusa — sem prova não há lápide.
CREATE OR REPLACE FUNCTION public.registrar_exclusao_os(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_SEM_PROVA: a lapide de % exige a prova de ausencia (edge desatualizada)', p_order_id
    USING ERRCODE = '22023';
END;
$$;

-- ── Lápide do legado em DUAS fases (B2 + Codex r1 da A3) ─────────────────────────────────────────────────────────
-- 1. iniciar_exclusao_os_legado — ANTES de qualquer HTTP, sob o advisory do rascunho: recusa pedido que já tem recibo
--    e reserva com IncluirOS legado em voo; grava a lápide PENDENTE (provada = false). Daí em diante nenhum recibo
--    nasce (trigger do recibo), nenhuma aquisição da reserva passa (trigger da reserva) e a aba legada não recria o
--    pedido — a adoção não pode mais confirmar uma OS que esta exclusão vai apagar no Omie.
-- 2. registrar_exclusao_os_legado(uuid, jsonb) — DEPOIS do ExcluirOS + ConsultarOS: PID do espelho e da reserva só
--    entram se provados ausentes, e reserva sem PID só com a chave consultada. Provou → lápide PROVADA. Não provou →
--    DESFAZ a pendente na mesma transação e devolve gravada=false com o motivo (o pedido fica, e volta a enviar).
-- Desligadas (flag false): no-op sem erro e sem conferir a prova — o legado não muda.
CREATE OR REPLACE FUNCTION public.iniciar_exclusao_os_legado(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_chave text;
  v_provada boolean;
  v_ini timestamptz;
  v_tentativa uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'INICIAR_EXCLUSAO_OS_LEGADO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_order_id IS NULL THEN
    RAISE EXCEPTION 'INICIAR_EXCLUSAO_OS_LEGADO_ARGS: pedido obrigatorio' USING ERRCODE = '22023';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RETURN jsonb_build_object('order_id', p_order_id, 'iniciada', false, 'motivo', 'desligado');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  SELECT e.chave_integracao INTO v_chave FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO: o pedido % passou a ter recibo — exclua de novo', p_order_id
      USING ERRCODE = '55000';
  END IF;
  IF private.os_reserva_legada_em_voo(p_order_id) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_EM_VOO: envio da OS de % em andamento — exclua de novo em instantes', p_order_id
      USING ERRCODE = '55000';
  END IF;
  SELECT x.provada, x.iniciada_em INTO v_provada, v_ini
    FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id FOR UPDATE;
  IF v_provada THEN
    -- Já provada (a limpeza anterior falhou depois da lápide): nada a consultar, só apagar.
    RETURN jsonb_build_object('order_id', p_order_id, 'iniciada', true, 'provada', true);
  END IF;
  IF v_provada IS NOT NULL AND v_ini > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_EM_ANDAMENTO: outra exclusao do pedido % esta em curso — tente de novo em instantes', p_order_id
      USING ERRCODE = '55000';
  END IF;
  v_tentativa := gen_random_uuid();
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os, provada, tentativa, iniciada_em)
  VALUES (p_order_id, NULL, false, v_tentativa, clock_timestamp())
  ON CONFLICT (order_id) DO UPDATE SET tentativa = EXCLUDED.tentativa, iniciada_em = EXCLUDED.iniciada_em
    WHERE NOT afiacao_os_exclusao.provada;
  RETURN jsonb_build_object('order_id', p_order_id, 'iniciada', true, 'provada', false, 'tentativa', v_tentativa, 'chave_reserva', v_chave);
END;
$$;

CREATE OR REPLACE FUNCTION public.registrar_exclusao_os_legado(p_order_id uuid, p_prova jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ausentes bigint[];
  v_pid_res bigint;
  v_chave_res text;
  v_tem_res boolean;
  v_pid_esp bigint;
  v_fora bigint;
  v_provada boolean;
  v_dono uuid;
  v_tentativa uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_order_id IS NULL THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_ARGS: pedido obrigatorio' USING ERRCODE = '22023';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    -- Desligada: o legado não tem lápide — a pendente que sobrou de uma fase ligada sai (Codex r2 da A3, P1 #1).
    DELETE FROM public.afiacao_os_exclusao WHERE order_id = p_order_id AND NOT provada;
    RETURN jsonb_build_object('order_id', p_order_id, 'gravada', false, 'motivo', 'desligado');
  END IF;
  v_ausentes := private.os_exclusao_ausentes(p_prova, 'REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA');
  IF jsonb_typeof(p_prova -> 'tentativa') NOT IN ('string', 'null')
     OR (jsonb_typeof(p_prova -> 'tentativa') = 'string'
         AND (p_prova ->> 'tentativa') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA: prova ilegivel (tentativa)' USING ERRCODE = '22023';
  END IF;
  v_tentativa := (p_prova ->> 'tentativa')::uuid;
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  SELECT e.omie_codigo_os, e.chave_integracao, true INTO v_pid_res, v_chave_res, v_tem_res
    FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO: o pedido % passou a ter recibo — exclua de novo', p_order_id
      USING ERRCODE = '55000';
  END IF;
  SELECT x.provada, x.tentativa INTO v_provada, v_dono
    FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id FOR UPDATE;
  IF v_provada THEN
    RETURN jsonb_build_object('order_id', p_order_id, 'gravada', true, 'ja_provada', true);
  END IF;
  -- Pendente de OUTRA tentativa (ou o sync, sem tentativa): só o dono promove ou desfaz (Codex r2 da A3, P0 #3).
  IF v_provada IS NOT NULL AND v_dono IS DISTINCT FROM v_tentativa THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_EM_ANDAMENTO: outra exclusao do pedido % esta em curso — tente de novo em instantes', p_order_id
      USING ERRCODE = '55000';
  END IF;
  -- Sem a intenção (o sync_deleted_orders, que só consulta): a reserva legada em voo também recusa aqui.
  IF v_provada IS NULL
     AND private.os_reserva_legada_em_voo(p_order_id) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_EM_VOO: envio da OS de % em andamento — exclua de novo em instantes', p_order_id
      USING ERRCODE = '55000';
  END IF;
  SELECT s.omie_codigo_os INTO v_pid_esp FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id FOR UPDATE;
  SELECT p INTO v_fora FROM unnest(ARRAY[v_pid_esp, v_pid_res]) p
   WHERE p IS NOT NULL AND NOT (p = ANY (v_ausentes)) LIMIT 1;
  IF v_fora IS NOT NULL
     OR (v_tem_res AND v_pid_res IS NULL
         AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(p_prova -> 'chaves') c WHERE c = v_chave_res)) THEN
    DELETE FROM public.afiacao_os_exclusao WHERE order_id = p_order_id AND provada = false;
    RETURN jsonb_build_object('order_id', p_order_id, 'gravada', false,
                              'motivo', CASE WHEN v_fora IS NOT NULL THEN 'os_viva' ELSE 'chave_nao_consultada' END,
                              'omie_codigo_os', v_fora, 'chave', CASE WHEN v_fora IS NULL THEN v_chave_res END);
  END IF;
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os, provada)
  VALUES (p_order_id, coalesce(v_pid_esp, v_pid_res), true)
  ON CONFLICT (order_id) DO UPDATE SET provada = true, omie_codigo_os = coalesce(EXCLUDED.omie_codigo_os, afiacao_os_exclusao.omie_codigo_os);
  RETURN jsonb_build_object('order_id', p_order_id, 'gravada', true);
END;
$$;

-- ── Apagar o registro local: UMA transação (Codex r1 da A3, P0 #5 e P1 #1) ───────────────────────────────────────
-- Advisory do rascunho PRIMEIRO (exclusivo: serializa com as lápides e com o preparar_envio — nenhum DELETE trava a
-- linha antes do advisory, o deadlock espelho × advisory some), depois: pedido com recibo só sai com a lápide
-- PROVADA, lápide pendente nunca sai, e as 6 tabelas saem juntas — ou nada sai (sem pedido sem histórico, sem
-- espelho apagado que tira o pedido da próxima varredura).
CREATE OR REPLACE FUNCTION public.apagar_registro_local_os(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_n int;
  v_ped int;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'APAGAR_REGISTRO_LOCAL_OS_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_order_id IS NULL THEN
    RAISE EXCEPTION 'APAGAR_REGISTRO_LOCAL_OS_ARGS: pedido obrigatorio' USING ERRCODE = '22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  IF EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id AND NOT x.provada) THEN
    RAISE EXCEPTION 'APAGAR_REGISTRO_LOCAL_OS_PENDENTE: a exclusao de % nao foi provada no Omie', p_order_id USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id)
     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id AND x.provada) THEN
    RAISE EXCEPTION 'OS_RECIBO_SEM_LAPIDE: o pedido % tem OS de recibo — so sai pelo delete_order com a ausencia provada', p_order_id
      USING ERRCODE = '55000';
  END IF;
  -- Ligada, TODO pedido só sai com a lápide provada, decidida sob este lock (Codex r2 da A3, P0 #5: a flag que vira
  -- entre as fases não deixa a limpeza ignorar uma recusa da prova).
  IF private.recibo_por_conta_habilitado() IS TRUE
     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id AND x.provada) THEN
    RAISE EXCEPTION 'APAGAR_REGISTRO_LOCAL_OS_SEM_PROVA: a exclusao de % no Omie nao foi provada', p_order_id USING ERRCODE = '55000';
  END IF;
  DELETE FROM public.omie_ordens_servico WHERE order_id = p_order_id;
  DELETE FROM public.order_messages WHERE order_id = p_order_id;
  DELETE FROM public.order_reviews WHERE order_id = p_order_id;
  DELETE FROM public.loyalty_points WHERE order_id = p_order_id;
  DELETE FROM public.sending_quality_logs WHERE order_id = p_order_id;
  DELETE FROM public.orders WHERE id = p_order_id;
  GET DIAGNOSTICS v_ped = ROW_COUNT;
  RETURN jsonb_build_object('order_id', p_order_id, 'orders', v_ped);
END;
$$;

-- ── A aquisição da reserva respeita a lápide (Codex r1 da A3, P0 #2) ─────────────────────────────────────────────
-- Com lápide (pendente ou provada): nenhuma reserva nova e nenhuma aquisição (reservado_em/chave) — o legado não
-- começa um IncluirOS depois da intenção de excluir. Gravar o PID de uma inclusão que JÁ estava em voo passa: é
-- informação (a lápide só nasce fora da janela de voo, e perder o PID esconderia a OS).
CREATE OR REPLACE FUNCTION private.os_reserva_respeita_lapide()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  -- A 1ª reserva não tem linha para a lápide travar (Codex r2 da A3, P0 #4): o INSERT espera a lápide em curso pelo
  -- advisory do rascunho (compartilhado; quem já segura o exclusivo — preparar_envio, registrar_despacho — reentra).
  -- A aquisição (UPDATE) não pega o advisory: a lápide trava a linha FOR UPDATE depois do advisory, e esperar o
  -- advisory segurando a linha fecharia o ciclo.
  IF TG_OP = 'INSERT' THEN
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('rascunho:' || NEW.order_id::text, 0));
  END IF;
  IF (TG_OP = 'INSERT' OR NEW.reservado_em IS DISTINCT FROM OLD.reservado_em
      OR NEW.chave_integracao IS DISTINCT FROM OLD.chave_integracao)
     AND EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = NEW.order_id) THEN
    RAISE EXCEPTION 'OS_RECIBO_EXCLUIDA: a OS do pedido % foi excluida — reserva recusada', NEW.order_id USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.os_reserva_respeita_lapide() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS os_reserva_respeita_lapide ON public.afiacao_os_envio;
CREATE TRIGGER os_reserva_respeita_lapide BEFORE INSERT OR UPDATE ON public.afiacao_os_envio
  FOR EACH ROW EXECUTE FUNCTION private.os_reserva_respeita_lapide();

-- Assinatura antiga (edge do PR-A2): desligada, o no-op de sempre; ligada, recusa — sem prova não há lápide.
CREATE OR REPLACE FUNCTION public.registrar_exclusao_os_legado(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_order_id IS NULL THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_ARGS: pedido obrigatorio' USING ERRCODE = '22023';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RETURN jsonb_build_object('order_id', p_order_id, 'gravada', false, 'motivo', 'desligado');
  END IF;
  RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_SEM_PROVA: a lapide de % exige a prova de ausencia (edge desatualizada)', p_order_id
    USING ERRCODE = '22023';
END;
$$;

-- ── B3: lápide gravada recusa SEMPRE (com ou sem recibo) ─────────────────────────────────────────────────────────
-- Com recibo: espera a reserva (FOR SHARE — a exclusão segura FOR UPDATE), como no PR-A2 (gravar_local segura a
-- reserva e insere: pegar o advisory aqui travaria contra a exclusão, que pega advisory → reserva). Sem recibo:
-- espera a exclusão legada em curso pelo advisory do rascunho (compartilhado; ela pega exclusivo) e relê.
CREATE OR REPLACE FUNCTION private.os_recibo_recusa_excluida()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id uuid;
BEGIN
  v_id := (to_jsonb(NEW) ->> TG_ARGV[0])::uuid;
  IF v_id IS NULL THEN
    RETURN NEW;
  END IF;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = v_id) THEN
    PERFORM 1 FROM public.afiacao_os_envio e WHERE e.order_id = v_id FOR SHARE;
  ELSE
    PERFORM pg_advisory_xact_lock_shared(hashtextextended('rascunho:' || v_id::text, 0));
  END IF;
  IF EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = v_id) THEN
    RAISE EXCEPTION 'OS_RECIBO_EXCLUIDA: a OS do pedido % foi excluida — registro local recusado', v_id USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_recusa_excluida() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS os_recibo_recusa_excluida ON public.orders;
CREATE TRIGGER os_recibo_recusa_excluida BEFORE INSERT ON public.orders
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_recusa_excluida('id');
DROP TRIGGER IF EXISTS os_recibo_recusa_excluida ON public.omie_ordens_servico;
CREATE TRIGGER os_recibo_recusa_excluida BEFORE INSERT ON public.omie_ordens_servico
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_recusa_excluida('order_id');

-- ── B6: OS de recibo só sai do app com a lápide ──────────────────────────────────────────────────────────────────
-- O DELETE em orders/espelho espera o preparar_envio em voo (advisory do rascunho, compartilhado) e, se o pedido tem
-- recibo, exige a lápide — a exclusão legada que recebeu o no-op antes da virada da flag não apaga o local de um
-- pedido que a 1ª adoção habilitada já transformou em recibo. Pedido sem recibo: inerte (o legado não muda).
CREATE OR REPLACE FUNCTION private.os_recibo_exige_lapide()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_id uuid;
BEGIN
  v_id := (to_jsonb(OLD) ->> TG_ARGV[0])::uuid;
  IF v_id IS NULL THEN
    RETURN OLD;
  END IF;
  PERFORM pg_advisory_xact_lock_shared(hashtextextended('rascunho:' || v_id::text, 0));
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = v_id)
     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = v_id AND x.provada) THEN
    RAISE EXCEPTION 'OS_RECIBO_SEM_LAPIDE: o pedido % tem OS de recibo — so sai pelo delete_order com a ausencia provada', v_id
      USING ERRCODE = '55000';
  END IF;
  RETURN OLD;
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_exige_lapide() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS os_recibo_exige_lapide ON public.orders;
CREATE TRIGGER os_recibo_exige_lapide BEFORE DELETE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_exige_lapide('id');
DROP TRIGGER IF EXISTS os_recibo_exige_lapide ON public.omie_ordens_servico;
CREATE TRIGGER os_recibo_exige_lapide BEFORE DELETE ON public.omie_ordens_servico
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_exige_lapide('order_id');

-- ACL: só o dono e a service_role executam as RPCs (o default ACL da prod dá EXECUTE a sandbox_exec* em função
-- nova — Codex r1 da A3, P1 #3); as privadas, só o dono.
DO $acl$
DECLARE
  f regprocedure;
  g regrole;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.registrar_exclusao_os(uuid,jsonb)', 'public.registrar_exclusao_os(uuid)',
                           'public.registrar_exclusao_os_legado(uuid,jsonb)', 'public.registrar_exclusao_os_legado(uuid)',
                           'public.iniciar_exclusao_os_legado(uuid)', 'public.apagar_registro_local_os(uuid)',
                           'private.os_exclusao_ausentes(jsonb,text)', 'private.os_reserva_legada_em_voo(uuid)',
                           'private.os_recibo_recusa_excluida()', 'private.os_recibo_exige_lapide()',
                           'private.os_reserva_respeita_lapide()']::regprocedure[] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    FOR g IN SELECT DISTINCT a.grantee::regrole FROM pg_proc p, aclexplode(p.proacl) a
              WHERE p.oid = f AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);
    END LOOP;
    -- f::text sai SEM o schema quando ele está no search_path: decide pelo namespace, nunca pelo texto.
    IF (SELECT p.pronamespace = 'public'::regnamespace FROM pg_proc p WHERE p.oid = f) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
    END IF;
  END LOOP;
END
$acl$;

-- ── Postcondição (B7: triggers conferidos por estado, função, tipo, argumento e sem WHEN) ────────────────────────
DO $post$
DECLARE
  f text;
  t record;
BEGIN
  IF (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'afiacao_os_exclusao'
        AND column_name = 'provada' AND is_nullable = 'NO') <> 1 THEN
    RAISE EXCEPTION 'B0 FALHOU: afiacao_os_exclusao.provada ausente ou anulável';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'afiacao_os_exclusao'
        AND column_name IN ('tentativa', 'iniciada_em')) <> 2 THEN
    RAISE EXCEPTION 'B0 FALHOU: afiacao_os_exclusao.tentativa/iniciada_em ausentes';
  END IF;
  FOREACH f IN ARRAY ARRAY['public.registrar_exclusao_os(uuid,jsonb)', 'public.registrar_exclusao_os_legado(uuid,jsonb)',
                           'public.registrar_exclusao_os(uuid)', 'public.registrar_exclusao_os_legado(uuid)',
                           'public.iniciar_exclusao_os_legado(uuid)', 'public.apagar_registro_local_os(uuid)',
                           'private.os_recibo_recusa_excluida()', 'private.os_recibo_exige_lapide()',
                           'private.os_reserva_respeita_lapide()', 'private.os_recibo_recusa_excluida_recibo()'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'B1 FALHOU: % ausente', f;
    END IF;
    IF NOT (SELECT prosecdef AND coalesce(array_to_string(proconfig, ',') LIKE '%search_path=public, pg_temp%', false)
              FROM pg_proc WHERE oid = to_regprocedure(f)) THEN
      RAISE EXCEPTION 'B3 FALHOU: % não é SECURITY DEFINER com search_path fixo', f;
    END IF;
  END LOOP;
  FOREACH f IN ARRAY ARRAY['public.registrar_exclusao_os(uuid,jsonb)', 'public.registrar_exclusao_os_legado(uuid,jsonb)',
                           'public.registrar_exclusao_os(uuid)', 'public.registrar_exclusao_os_legado(uuid)',
                           'public.iniciar_exclusao_os_legado(uuid)', 'public.apagar_registro_local_os(uuid)',
                           'private.os_exclusao_ausentes(jsonb,text)', 'private.os_reserva_legada_em_voo(uuid)',
                           'private.os_recibo_recusa_excluida()', 'private.os_recibo_exige_lapide()',
                           'private.os_reserva_respeita_lapide()'] LOOP
    IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                WHERE p.oid = to_regprocedure(f) AND a.privilege_type = 'EXECUTE' AND a.grantee <> p.proowner
                  AND (f LIKE 'private.%' OR a.grantee = 0 OR a.grantee::regrole::text <> 'service_role')) THEN
      RAISE EXCEPTION 'B2 FALHOU: ACL de % com EXECUTE além do dono e da service_role', f;
    END IF;
    IF f LIKE 'public.%' AND NOT has_function_privilege('service_role', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'B2 FALHOU: service_role não executa %', f;
    END IF;
  END LOOP;
  -- tgtype: ROW=1, BEFORE=2, INSERT=4, DELETE=8, UPDATE=16 → INSERT 7, DELETE 11, INSERT OR UPDATE 23.
  FOR t IN SELECT * FROM (VALUES
      ('public.orders', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida()', 7, 'id'),
      ('public.omie_ordens_servico', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida()', 7, 'order_id'),
      ('public.pedido_recibo_conta', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida_recibo()', 7, NULL),
      ('public.pedido_recibo_despacho', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida_recibo()', 7, NULL),
      ('public.orders', 'os_recibo_exige_lapide', 'private.os_recibo_exige_lapide()', 11, 'id'),
      ('public.omie_ordens_servico', 'os_recibo_exige_lapide', 'private.os_recibo_exige_lapide()', 11, 'order_id'),
      ('public.afiacao_os_envio', 'os_reserva_respeita_lapide', 'private.os_reserva_respeita_lapide()', 23, NULL)
    ) v(tabela, nome, funcao, tipo, arg) LOOP
    IF NOT EXISTS (
         SELECT 1 FROM pg_trigger g
          WHERE g.tgrelid = t.tabela::regclass AND g.tgname = t.nome AND NOT g.tgisinternal
            AND g.tgenabled = 'O' AND g.tgfoid = to_regprocedure(t.funcao) AND g.tgtype = t.tipo AND g.tgqual IS NULL
            AND cardinality(g.tgattr::int2[]) = 0
            AND g.tgnargs = CASE WHEN t.arg IS NULL THEN 0 ELSE 1 END
            AND (t.arg IS NULL OR g.tgargs = convert_to(t.arg, 'UTF8') || '\x00'::bytea)) THEN
      RAISE EXCEPTION 'B5 FALHOU: trigger % em % ausente, desabilitado ou fora do desenho (função %, tipo %, arg %)',
        t.nome, t.tabela, t.funcao, t.tipo, t.arg;
    END IF;
  END LOOP;
  RAISE NOTICE 'os_recibo_exclusao_provada: lápides com prova (recibo e legado em 2 fases) + reserva + apagar atômico + triggers conferidos OK';
END
$post$;
