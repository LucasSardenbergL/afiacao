-- ============================================================
-- Exclusão PROVADA da OS (fatia A3a do 2.2) — fecha os bloqueadores de exclusão que impedem ligar
-- private.recibo_por_conta_habilitado(). Continua DESLIGADO: ligar a flag é decisão do founder, não desta migration.
-- Depende da 20261204141359_os_recibo_registro_local.sql (PR-A2): aplique as duas nessa ordem.
--
-- DESENHO (founder, 2026-12-04 — simplificar): com a flag LIGADA o app NÃO exclui a OS no Omie (sem ExcluirOS).
-- O delete_order só CONSULTA: todo PID e toda chave que o banco conhece para o pedido têm de estar provados
-- AUSENTES no Omie; OS viva (inclusive cancelada ou faturada) = recusa, e o operador a exclui no Omie antes. Sem
-- efeito remoto irreversível, a exclusão deixa de concorrer com a adoção da OS por outra aba (raiz das rodadas
-- r1–r3 do Codex que não convergiam). Com a flag DESLIGADA o legado segue como na main (ExcluirOS só do espelho,
-- tolerado, e apaga) — mas a limpeza local agora é UMA transação.
--
--   B1  a lápide do recibo só nasce com a PROVA que a edge levantou ANTES do Omie (recibos com nº de despachos e
--       VERSÃO, PIDs provados ausentes, chaves provadas sem OS, e o instante em que as consultas começaram —
--       relógio do banco). A RPC confere tudo sob os locks: estado mudado = recusa (40001).
--   B2  a lápide do legado (pedido sem recibo, flag ligada) exige a mesma prova — PID do espelho e da reserva,
--       chave da reserva sem PID e a do espelho sem PID (payload_enviado.Cabecalho.cCodIntOS).
--   B3  lápide gravada recusa SEMPRE o INSERT (e a troca de id por UPDATE) de orders/espelho; sem recibo, espera a exclusão em curso.
--   B6  DELETE em orders/espelho de pedido COM recibo exige a lápide.
--   B7  postcondição confere os triggers por estado, função, tipo, argumento, sem WHEN e sem colunas.
--   Janela de voo (Codex r3 da A3, P0 #3): a consulta ao Omie tem de ter COMEÇADO depois de qualquer IncluirOS
--       que ainda possa aterrissar: despacho aberto ou fechado como erro_transporte há < 10 min de
--       `consultado_desde`, ou reserva sem PID adquirida há < 5 min dele = recusa. A origem da reserva sai do
--       ESTADO do banco, nunca do prefixo da assinatura (r3 P0 #6).
-- As assinaturas antigas de 1 argumento ficam (a edge velha as chama até o deploy): desligadas, o comportamento é o
-- de antes; ligadas, recusam — sem prova não há lápide.
--
-- Aplicação: `bun run db:aplicar` (a transação é do executor — sem BEGIN/COMMIT aqui). Só aditiva e idempotente.
-- ============================================================

-- ── Modo da exclusão + relógio do banco (antes de a edge ler o estado local e consultar o Omie) ──────────────────
-- `agora` volta na prova como `consultado_desde`: a RPC mede a janela de voo contra ELE, no relógio do banco.
CREATE OR REPLACE FUNCTION public.exclusao_os_modo()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'EXCLUSAO_OS_MODO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  RETURN jsonb_build_object('habilitado', private.recibo_por_conta_habilitado() IS TRUE, 'agora', clock_timestamp());
END;
$$;

-- ── Prova: forma conferida antes de qualquer lock ────────────────────────────────────────────────────────────────
-- p_prova = {"recibos": [{"id": uuid, "despachos": int ≥ 0, "versao": int ≥ 0}, ...]   (só a do recibo)
--            "ausentes": [pid > 0, ...], "chaves": [chave provada sem OS, ...], "consultado_desde": timestamptz ISO}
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
  -- Formato ISO estrito: 'now'/'today'/'epoch' também são timestamptz válidos e não podem virar prova.
  IF jsonb_typeof(p_prova -> 'consultado_desde') IS DISTINCT FROM 'string'
     OR (p_prova ->> 'consultado_desde') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?(Z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN
    RAISE EXCEPTION '%: prova ilegivel (consultado_desde)', p_marca USING ERRCODE = '22023';
  END IF;
  RETURN ARRAY(SELECT (x::text)::bigint FROM jsonb_array_elements(p_prova -> 'ausentes') x);
END;
$$;
REVOKE ALL ON FUNCTION private.os_exclusao_ausentes(jsonb, text) FROM PUBLIC, anon, authenticated;

-- ── Conferência comum das lápides (recibo e legado), sob os locks ────────────────────────────────────────────────
-- Ordem do PR-A1/A2: advisory do rascunho → reserva → recibos → espelho. `p_com_recibo` é o ramo que a edge escolheu
-- (recibo × legado): o outro, conferido logo depois dos locks, recusa antes de tudo. Devolve o PID representativo.
-- Recusas: SEM_RECIBO (P0002) / COM_RECIBO (55000) — o pedido mudou de ramo, exclua de novo; EM_VOO (55000, tente em instantes), SEM_CHAVE (55000,
-- confira no Omie), PROVA_MUDOU (40001, exclua de novo) e prova vencida/ilegível.
CREATE OR REPLACE FUNCTION private.os_exclusao_conferir(p_order_id uuid, p_prova jsonb, p_marca text, p_com_recibo boolean)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ausentes bigint[];
  v_desde timestamptz;
  v_n int;
  v_tem_res boolean := false;
  v_pid_res bigint;
  v_chave_res text;
  v_reservado timestamptz;
  v_tem_esp boolean := false;
  v_pid_esp bigint;
  v_chave_esp text;
  v_pids bigint[];
  v_fora bigint;
  v_chave text;
BEGIN
  v_ausentes := private.os_exclusao_ausentes(p_prova, p_marca || '_PROVA');
  BEGIN
    v_desde := (p_prova ->> 'consultado_desde')::timestamptz;
  EXCEPTION WHEN data_exception THEN
    RAISE EXCEPTION '%_PROVA: prova ilegivel (consultado_desde)', p_marca USING ERRCODE = '22023';
  END;
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  -- O instante vem do exclusao_os_modo (relógio do banco) e a edge vive < 150 s: futuro ou > 10 min = não é desta
  -- tentativa. Conferido DEPOIS do advisory (Codex r4 da A3): uma prova não vence durante a espera pelo lock.
  IF v_desde > clock_timestamp() OR v_desde < clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION '%_PROVA_MUDOU: a consulta ao Omie de % venceu — exclua de novo', p_marca, p_order_id USING ERRCODE = '40001';
  END IF;
  SELECT true, e.omie_codigo_os, e.chave_integracao, e.reservado_em INTO v_tem_res, v_pid_res, v_chave_res, v_reservado
    FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  v_tem_res := coalesce(v_tem_res, false);
  PERFORM 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id ORDER BY o.id FOR UPDATE;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF p_com_recibo AND v_n = 0 THEN
    RAISE EXCEPTION '%_SEM_RECIBO: % nao e OS de recibo', p_marca, p_order_id USING ERRCODE = 'P0002';
  END IF;
  IF NOT p_com_recibo AND v_n > 0 THEN
    RAISE EXCEPTION '%_COM_RECIBO: o pedido % passou a ter recibo — exclua de novo', p_marca, p_order_id USING ERRCODE = '55000';
  END IF;
  -- Chave do espelho: a do payload ou, sem ela, o omie_numero_os NÃO numérico (Codex r5 da A3, P0 #4 — o legado sem
  -- reserva gravava ali a chave quando o IncluirOS vinha sem número comercial, e o update_order antigo trocava o
  -- payload por um AlterarOS sem chave). A MESMA regra de chaveDoEspelho na edge.
  SELECT true, s.omie_codigo_os,
         coalesce(nullif(s.payload_enviado -> 'Cabecalho' ->> 'cCodIntOS', ''),
                  CASE WHEN s.omie_numero_os <> '' AND s.omie_numero_os !~ '^[0-9]+$' THEN s.omie_numero_os END)
    INTO v_tem_esp, v_pid_esp, v_chave_esp
    FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id FOR UPDATE;
  v_tem_esp := coalesce(v_tem_esp, false);
  -- Recibo CONFIRMADO a menos de 10 min do consultado_desde (Codex r4 da A3, P0 #2): a confirmação releu o PID ativo
  -- ANTES de pegar o lock (< 150 s antes do commit) — o operador pode ter excluído a OS no Omie depois dessa releitura
  -- e a confirmação ter vencido a corrida pelo lock. O estado é contraditório: recusa para o operador conferir o
  -- recibo. Fora da janela, a confirmação é anterior a qualquer consulta desta exclusão (cancelamento informado).
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
              WHERE o.os_order_id = p_order_id AND o.confirmada_em > v_desde - interval '10 minutes') THEN
    RAISE EXCEPTION '%_CONFIRMADA: um recibo de % foi confirmado durante a exclusao — confira o recibo antes de excluir', p_marca, p_order_id
      USING ERRCODE = '55000';
  END IF;
  -- Janela de voo medida contra o INÍCIO da consulta (Codex r3 da A3, P0 #3): um IncluirOS que ainda pode aterrissar
  -- depois de a consulta dizer "ausente" — despacho aberto, ou fechado como erro_transporte (escrita indeterminada),
  -- a menos de 10 min do consultado_desde.
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d JOIN public.pedido_recibo_conta o ON o.id = d.recibo_id
              WHERE o.os_order_id = p_order_id
                AND ((d.concluido_em IS NULL AND d.despachado_em > v_desde - interval '10 minutes')
                     OR (d.desfecho = 'erro_transporte' AND d.concluido_em > v_desde - interval '10 minutes'))) THEN
    RAISE EXCEPTION '%_EM_VOO: envio da OS de % em andamento — exclua de novo em instantes', p_marca, p_order_id
      USING ERRCODE = '55000';
  END IF;
  -- Reserva adquirida a menos de 5 min do consultado_desde (o legado renova reservado_em ao ADQUIRIR, antes do
  -- IncluirOS; a janela dele é 3 min) = um IncluirOS pode estar em voo e a consulta não o viu. QUALQUER aquisição, com
  -- ou sem PID, de qualquer origem: um despacho do recibo que renovou a reserva não prova que a aquisição legada
  -- anterior já aterrissou (Codex r5 da A3, P0 #1 — a isenção do despacho encobria um IncluirOS legado em voo). O custo
  -- é excluir logo depois de enviar esperar a janela.
  IF v_tem_res AND v_reservado > v_desde - interval '5 minutes' THEN
    RAISE EXCEPTION '%_EM_VOO: envio da OS de % em andamento — exclua de novo em instantes', p_marca, p_order_id
      USING ERRCODE = '55000';
  END IF;
  SELECT array_agg(DISTINCT o.erp_id) INTO v_pids
    FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id AND o.erp_id IS NOT NULL;
  -- Todo PID que o banco conhece para esta OS (recibos, reserva, espelho) tem de ter sido provado ausente.
  SELECT p INTO v_fora
    FROM unnest(coalesce(v_pids, '{}'::bigint[]) || ARRAY[v_pid_res, v_pid_esp]) p
   WHERE p IS NOT NULL AND NOT (p = ANY (v_ausentes))
   LIMIT 1;
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION '%_PROVA_MUDOU: a OS % do pedido % nao foi provada ausente no Omie — exclua de novo', p_marca, v_fora, p_order_id
      USING ERRCODE = '40001';
  END IF;
  -- Espelho SEM PID (Codex r3 da A3, P0 #5): a linha existe, o PID não — a inclusão pode ter criado uma OS cuja
  -- resposta veio sem PID. Só sai com a chave do payload provada; sem chave, ninguém prova nada.
  IF v_tem_esp AND v_pid_esp IS NULL AND v_chave_esp IS NULL THEN
    RAISE EXCEPTION '%_SEM_CHAVE: o espelho da OS de % nao tem PID nem chave — confira no Omie', p_marca, p_order_id
      USING ERRCODE = '55000';
  END IF;
  -- Chaves exigidas: TODA chave conhecida, com ou sem PID (Codex r4 da A3, P0 #1 — o PID 7001 ausente não prova nada
  -- sobre a OS 7002 que um reenvio criou sob a mesma chave): a da reserva, a do espelho e a de cada recibo com PID ou
  -- despachado.
  FOR v_chave IN
    SELECT k FROM (
      SELECT CASE WHEN v_tem_res THEN v_chave_res END AS k
      UNION ALL SELECT CASE WHEN v_tem_esp THEN v_chave_esp END
      UNION ALL SELECT o.chave_externa FROM public.pedido_recibo_conta o
                 WHERE o.os_order_id = p_order_id
                   AND (o.erp_id IS NOT NULL
                        OR EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id))) c
     WHERE k IS NOT NULL
  LOOP
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(p_prova -> 'chaves') c WHERE c = v_chave) THEN
      RAISE EXCEPTION '%_PROVA_MUDOU: a chave % da OS de % nao foi provada no Omie — exclua de novo', p_marca, v_chave, p_order_id
        USING ERRCODE = '40001';
    END IF;
  END LOOP;
  RETURN jsonb_build_object('omie_codigo_os', coalesce(v_pids[1], v_pid_res, v_pid_esp, v_ausentes[1]));
END;
$$;
REVOKE ALL ON FUNCTION private.os_exclusao_conferir(uuid, jsonb, text, boolean) FROM PUBLIC, anon, authenticated;

-- ── Lápide do recibo com a prova (B1) ────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.registrar_exclusao_os(p_order_id uuid, p_prova jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_c jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_order_id IS NULL THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_ARGS: pedido obrigatorio' USING ERRCODE = '22023';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  IF jsonb_typeof(p_prova -> 'recibos') IS DISTINCT FROM 'array'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_prova -> 'recibos') x
                 WHERE jsonb_typeof(x) <> 'object' OR jsonb_typeof(x -> 'id') IS DISTINCT FROM 'string'
                    OR (x ->> 'id') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
                    OR jsonb_typeof(x -> 'despachos') IS DISTINCT FROM 'number' OR (x -> 'despachos')::text !~ '^[0-9]{1,9}$'
                    OR jsonb_typeof(x -> 'versao') IS DISTINCT FROM 'number' OR (x -> 'versao')::text !~ '^[0-9]{1,9}$') THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_PROVA: prova ilegivel (recibos)' USING ERRCODE = '22023';
  END IF;
  v_c := private.os_exclusao_conferir(p_order_id, p_prova, 'REGISTRAR_EXCLUSAO_OS', true);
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
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os)
  VALUES (p_order_id, (v_c ->> 'omie_codigo_os')::bigint)
  ON CONFLICT (order_id) DO NOTHING;
  RETURN jsonb_build_object('order_id', p_order_id, 'omie_codigo_os', (v_c ->> 'omie_codigo_os')::bigint);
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

-- ── Lápide do legado (pedido sem recibo) com a prova (B2) ────────────────────────────────────────────────────────
-- Desligada: no-op sem conferir a prova — o legado segue como na main; pedido que tem recibo (rollback da flag)
-- recusa antes de qualquer efeito. Ligada: a mesma conferência do recibo; provou → lápide.
CREATE OR REPLACE FUNCTION public.registrar_exclusao_os_legado(p_order_id uuid, p_prova jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_c jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_order_id IS NULL THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_ARGS: pedido obrigatorio' USING ERRCODE = '22023';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id) THEN
      RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO: o pedido % tem recibo e o recibo por conta esta desligado', p_order_id
        USING ERRCODE = '55000';
    END IF;
    RETURN jsonb_build_object('order_id', p_order_id, 'gravada', false, 'motivo', 'desligado');
  END IF;
  v_c := private.os_exclusao_conferir(p_order_id, p_prova, 'REGISTRAR_EXCLUSAO_OS_LEGADO', false);
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os)
  VALUES (p_order_id, (v_c ->> 'omie_codigo_os')::bigint)
  ON CONFLICT (order_id) DO NOTHING;
  RETURN jsonb_build_object('order_id', p_order_id, 'gravada', true, 'omie_codigo_os', (v_c ->> 'omie_codigo_os')::bigint);
END;
$$;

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

-- ── Apagar o registro local: UMA transação ───────────────────────────────────────────────────────────────────────
-- Advisory do rascunho PRIMEIRO (exclusivo: serializa com as lápides e com o preparar_envio — nenhum DELETE trava a
-- linha antes do advisory), depois: pedido com recibo só sai com a lápide; ligada, TODO pedido só sai com a lápide
-- (a flag que vira no meio não deixa a limpeza passar sem prova); e as 6 tabelas saem juntas — ou nada sai.
CREATE OR REPLACE FUNCTION public.apagar_registro_local_os(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ped int;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'APAGAR_REGISTRO_LOCAL_OS_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_order_id IS NULL THEN
    RAISE EXCEPTION 'APAGAR_REGISTRO_LOCAL_OS_ARGS: pedido obrigatorio' USING ERRCODE = '22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id)
     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id) THEN
    RAISE EXCEPTION 'OS_RECIBO_SEM_LAPIDE: o pedido % tem OS de recibo — so sai pelo delete_order com a ausencia provada', p_order_id
      USING ERRCODE = '55000';
  END IF;
  IF private.recibo_por_conta_habilitado() IS TRUE
     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id) THEN
    RAISE EXCEPTION 'APAGAR_REGISTRO_LOCAL_OS_SEM_PROVA: a ausencia da OS de % no Omie nao foi provada', p_order_id USING ERRCODE = '55000';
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

-- ── A aquisição da reserva respeita a lápide ─────────────────────────────────────────────────────────────────────
-- Com lápide: nenhuma reserva nova e nenhuma aquisição (reservado_em/chave). Gravar o PID de uma inclusão que JÁ
-- estava em voo passa: é informação (a lápide só nasce fora da janela de voo, e perder o PID esconderia a OS).
CREATE OR REPLACE FUNCTION private.os_reserva_respeita_lapide()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  -- A 1ª reserva não tem linha para a lápide travar: o INSERT precisa do advisory do rascunho (compartilhado). Linha
  -- já existente = o INSERT vai conflitar (ON CONFLICT do registrar_despacho): não pede o advisory — quem segura a
  -- linha e espera o advisory fecharia o ciclo com a lápide, que pega advisory → linha (Codex r3 da A3, P1 #1). E
  -- não ESPERA: lápide em curso (exclusivo de outra sessão) = recusa transitória; quem já segura o exclusivo
  -- (preparar_envio) reentra.
  IF TG_OP = 'INSERT' AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_envio e WHERE e.order_id = NEW.order_id) THEN
    IF NOT pg_try_advisory_xact_lock_shared(hashtextextended('rascunho:' || NEW.order_id::text, 0)) THEN
      RAISE EXCEPTION 'OS_EXCLUSAO_EM_CURSO: a OS do pedido % esta sendo excluida — reserva recusada', NEW.order_id USING ERRCODE = '55000';
    END IF;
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

-- ── A confirmação do recibo respeita a lápide (Codex r3 da A3, P1 #2) ────────────────────────────────────────────
-- Uma reconfirmação que releu a OS viva antes de o operador excluí-la no Omie não marca o recibo `confirmada` (nem
-- encerra o rascunho) depois da lápide. Serializa com a lápide pela reserva FOR UPDATE (as duas a pegam antes do
-- recibo): lápide primeiro = esta recusa; confirmação primeiro = a versão muda e a lápide recusa.
CREATE OR REPLACE FUNCTION private.os_recibo_confirmacao_respeita_lapide()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.os_order_id IS NOT NULL AND NEW.estado = 'confirmada' AND OLD.estado IS DISTINCT FROM 'confirmada'
     AND EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = NEW.os_order_id) THEN
    RAISE EXCEPTION 'OS_RECIBO_EXCLUIDA: a OS do pedido % foi excluida — confirmacao recusada', NEW.os_order_id USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_confirmacao_respeita_lapide() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS os_recibo_confirmacao_respeita_lapide ON public.pedido_recibo_conta;
CREATE TRIGGER os_recibo_confirmacao_respeita_lapide BEFORE UPDATE ON public.pedido_recibo_conta
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_confirmacao_respeita_lapide();

-- ── B3: lápide gravada recusa SEMPRE (com ou sem recibo) ─────────────────────────────────────────────────────────
-- Com recibo: espera a reserva (FOR SHARE — a exclusão segura FOR UPDATE), como no PR-A2 (gravar_local segura a
-- reserva e insere: pegar o advisory aqui travaria contra a exclusão, que pega advisory → reserva). Sem recibo:
-- espera a exclusão em curso pelo advisory do rascunho (compartilhado; ela pega exclusivo) e relê.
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
  -- UPDATE que não troca a identidade passa direto (sem lock); o que troca é uma inserção sob o id novo (Codex r5 da
  -- A3, P0 #6 — UPDATE orders SET id = <id excluído> ressuscitava o pedido sob a lápide).
  IF v_id IS NULL THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF v_id IS NOT DISTINCT FROM (to_jsonb(OLD) ->> TG_ARGV[0])::uuid THEN
      RETURN NEW;
    END IF;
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
CREATE TRIGGER os_recibo_recusa_excluida BEFORE INSERT OR UPDATE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_recusa_excluida('id');
DROP TRIGGER IF EXISTS os_recibo_recusa_excluida ON public.omie_ordens_servico;
CREATE TRIGGER os_recibo_recusa_excluida BEFORE INSERT OR UPDATE ON public.omie_ordens_servico
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_recusa_excluida('order_id');

-- ── B6: OS de recibo só sai do app com a lápide ──────────────────────────────────────────────────────────────────
-- O DELETE em orders/espelho espera o preparar_envio em voo (advisory do rascunho, compartilhado) e, se o pedido tem
-- recibo, exige a lápide; com a flag ligada, o espelho também a exige. Desligada e sem recibo: inerte (o legado não muda).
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
  -- Com a flag ligada, o ESPELHO também não sai sem lápide (Codex r4 da A3, P0 #6): num pedido histórico ele é o
  -- único vínculo com a OS — apagado direto, o delete_order acharia zero alvos e gravaria a lápide sem consultar nada.
  IF (EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = v_id)
      OR (TG_TABLE_NAME = 'omie_ordens_servico' AND private.recibo_por_conta_habilitado()))
     AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = v_id) THEN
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
-- nova); as privadas, só o dono. Inclui as da A2 (Codex r3 da A3, P2: o default ACL também as alcançou).
DO $acl$
DECLARE
  f regprocedure;
  g regrole;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.exclusao_os_modo()',
                           'public.registrar_exclusao_os(uuid,jsonb)', 'public.registrar_exclusao_os(uuid)',
                           'public.registrar_exclusao_os_legado(uuid,jsonb)', 'public.registrar_exclusao_os_legado(uuid)',
                           'public.apagar_registro_local_os(uuid)',
                           'public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)',
                           'public.confirmar_recibo_na_versao(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb,integer)',
                           'private.os_exclusao_ausentes(jsonb,text)', 'private.os_exclusao_conferir(uuid,jsonb,text,boolean)',
                           'private.os_recibo_recusa_excluida()', 'private.os_recibo_exige_lapide()',
                           'private.os_reserva_respeita_lapide()', 'private.os_recibo_confirmacao_respeita_lapide()',
                           'private.os_recibo_recusa_excluida_recibo()']::regprocedure[] LOOP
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

-- ── Postcondição (B7: triggers conferidos por estado, função, tipo, argumento, sem WHEN e sem colunas) ──────────
DO $post$
DECLARE
  f text;
  t record;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.exclusao_os_modo()',
                           'public.registrar_exclusao_os(uuid,jsonb)', 'public.registrar_exclusao_os_legado(uuid,jsonb)',
                           'public.registrar_exclusao_os(uuid)', 'public.registrar_exclusao_os_legado(uuid)',
                           'public.apagar_registro_local_os(uuid)',
                           'private.os_recibo_recusa_excluida()', 'private.os_recibo_exige_lapide()',
                           'private.os_reserva_respeita_lapide()', 'private.os_recibo_confirmacao_respeita_lapide()',
                           'private.os_recibo_recusa_excluida_recibo()'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'B1 FALHOU: % ausente', f;
    END IF;
    IF NOT (SELECT prosecdef AND coalesce(array_to_string(proconfig, ',') LIKE '%search_path=public, pg_temp%', false)
              FROM pg_proc WHERE oid = to_regprocedure(f)) THEN
      RAISE EXCEPTION 'B3 FALHOU: % não é SECURITY DEFINER com search_path fixo', f;
    END IF;
  END LOOP;
  IF to_regprocedure('public.iniciar_exclusao_os_legado(uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'B1 FALHOU: iniciar_exclusao_os_legado não pertence ao desenho simplificado';
  END IF;
  FOREACH f IN ARRAY ARRAY['public.exclusao_os_modo()',
                           'public.registrar_exclusao_os(uuid,jsonb)', 'public.registrar_exclusao_os_legado(uuid,jsonb)',
                           'public.registrar_exclusao_os(uuid)', 'public.registrar_exclusao_os_legado(uuid)',
                           'public.apagar_registro_local_os(uuid)',
                           'public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)',
                           'public.confirmar_recibo_na_versao(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb,integer)',
                           'private.os_exclusao_ausentes(jsonb,text)', 'private.os_exclusao_conferir(uuid,jsonb,text,boolean)',
                           'private.os_recibo_recusa_excluida()', 'private.os_recibo_exige_lapide()',
                           'private.os_reserva_respeita_lapide()', 'private.os_recibo_confirmacao_respeita_lapide()',
                           'private.os_recibo_recusa_excluida_recibo()'] LOOP
    IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                WHERE p.oid = to_regprocedure(f) AND a.privilege_type = 'EXECUTE' AND a.grantee <> p.proowner
                  AND (f LIKE 'private.%' OR a.grantee = 0 OR a.grantee::regrole::text <> 'service_role')) THEN
      RAISE EXCEPTION 'B2 FALHOU: ACL de % com EXECUTE além do dono e da service_role', f;
    END IF;
    IF f LIKE 'public.%' AND NOT has_function_privilege('service_role', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'B2 FALHOU: service_role não executa %', f;
    END IF;
  END LOOP;
  -- tgtype: ROW=1, BEFORE=2, INSERT=4, DELETE=8, UPDATE=16 → INSERT 7, DELETE 11, UPDATE 19, INSERT OR UPDATE 23.
  FOR t IN SELECT * FROM (VALUES
      ('public.orders', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida()', 23, 'id'),
      ('public.omie_ordens_servico', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida()', 23, 'order_id'),
      ('public.pedido_recibo_conta', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida_recibo()', 7, NULL),
      ('public.pedido_recibo_despacho', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida_recibo()', 7, NULL),
      ('public.orders', 'os_recibo_exige_lapide', 'private.os_recibo_exige_lapide()', 11, 'id'),
      ('public.omie_ordens_servico', 'os_recibo_exige_lapide', 'private.os_recibo_exige_lapide()', 11, 'order_id'),
      ('public.afiacao_os_envio', 'os_reserva_respeita_lapide', 'private.os_reserva_respeita_lapide()', 23, NULL),
      ('public.pedido_recibo_conta', 'os_recibo_confirmacao_respeita_lapide', 'private.os_recibo_confirmacao_respeita_lapide()', 19, NULL)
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
  RAISE NOTICE 'os_recibo_exclusao_provada: lápides só com a prova de ausência (sem ExcluirOS ligada) + reserva + confirmação + apagar atômico + triggers conferidos OK';
END
$post$;
