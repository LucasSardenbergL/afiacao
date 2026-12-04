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
-- As assinaturas antigas de 1 argumento ficam (a edge velha as chama até o deploy): desligadas, o comportamento é o
-- de antes; ligadas, recusam — sem prova não há lápide.
--
-- Aplicação: `bun run db:aplicar` (a transação é do executor — sem BEGIN/COMMIT aqui). Só aditiva e idempotente.
-- ============================================================

-- ── Prova: forma conferida antes de qualquer lock ────────────────────────────────────────────────────────────────
-- p_prova = {"recibos": [{"id": uuid, "despachos": int ≥ 0}, ...], "ausentes": [pid > 0, ...]}
-- (o legado só usa "ausentes"). Ilegível = 22023 com marca, nunca cast que estoura com outra SQLSTATE.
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
  RETURN ARRAY(SELECT (x::text)::bigint FROM jsonb_array_elements(p_prova -> 'ausentes') x);
END;
$$;
REVOKE ALL ON FUNCTION private.os_exclusao_ausentes(jsonb, text) FROM PUBLIC, anon, authenticated;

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
                    OR jsonb_typeof(x -> 'despachos') IS DISTINCT FROM 'number' OR (x -> 'despachos')::text !~ '^[0-9]{1,9}$') THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_PROVA: prova ilegivel (recibos)' USING ERRCODE = '22023';
  END IF;
  -- Ordem do PR-A1/A2: advisory do rascunho → reserva → recibos → espelho.
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  SELECT e.omie_codigo_os INTO v_pid_res FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  PERFORM 1 FROM public.pedido_recibo_conta o
   WHERE o.os_order_id = p_order_id ORDER BY o.id FOR UPDATE;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_SEM_RECIBO: % nao e OS de recibo', p_order_id USING ERRCODE = 'P0002';
  END IF;
  SELECT s.omie_codigo_os INTO v_pid_esp FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id FOR UPDATE;
  -- Despacho ABERTO e recente = um IncluirOS pode estar em voo (PR-A2): recusa, a exclusão relê o Omie.
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d JOIN public.pedido_recibo_conta o ON o.id = d.recibo_id
              WHERE o.os_order_id = p_order_id AND d.concluido_em IS NULL
                AND d.despachado_em > clock_timestamp() - interval '10 minutes') THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_EM_VOO: envio da OS de % em andamento — exclua de novo em instantes', p_order_id
      USING ERRCODE = '55000';
  END IF;
  SELECT array_agg(DISTINCT o.erp_id) INTO v_pids
    FROM public.pedido_recibo_conta o
   WHERE o.os_order_id = p_order_id AND o.erp_id IS NOT NULL;
  IF coalesce(array_length(v_pids, 1), 0) > 1 THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_CONFLITO: recibos de % apontam para OS diferentes %', p_order_id, v_pids
      USING ERRCODE = '23514';
  END IF;
  -- B1: os recibos e os despachos de cada um são EXATAMENTE os que a prova viu antes de consultar o Omie (despacho
  -- novo = IncluirOS que a consulta não cobriu; recibo novo idem). Sob a reserva FOR UPDATE nenhum despacho entra.
  IF EXISTS (
       (SELECT o.id, (SELECT count(*) FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id)::int
          FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id
        EXCEPT
        SELECT (x ->> 'id')::uuid, (x ->> 'despachos')::int FROM jsonb_array_elements(p_prova -> 'recibos') x)
       UNION ALL
       (SELECT (x ->> 'id')::uuid, (x ->> 'despachos')::int FROM jsonb_array_elements(p_prova -> 'recibos') x
        EXCEPT
        SELECT o.id, (SELECT count(*) FROM public.pedido_recibo_despacho d WHERE d.recibo_id = o.id)::int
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
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os)
  VALUES (p_order_id, coalesce(v_pids[1], v_pid_res, v_pid_esp, v_ausentes[1]))
  ON CONFLICT (order_id) DO NOTHING;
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

-- ── Lápide do legado com a prova (B2) ────────────────────────────────────────────────────────────────────────────
-- Chamada DEPOIS do ExcluirOS + ConsultarOS do legado e ANTES dos deletes locais. Desligada: no-op sem erro e sem
-- conferir a prova (o legado não muda). Ligada: sob o advisory do rascunho, recibo já existente recusa (a exclusão
-- relê pelo ramo do recibo) e PID do espelho ou da reserva que a edge não provou ausente recusa (OS viva no Omie).
CREATE OR REPLACE FUNCTION public.registrar_exclusao_os_legado(p_order_id uuid, p_prova jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ausentes bigint[];
  v_pid_res bigint;
  v_pid_esp bigint;
  v_fora bigint;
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
  v_ausentes := private.os_exclusao_ausentes(p_prova, 'REGISTRAR_EXCLUSAO_OS_LEGADO_PROVA');
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  SELECT e.omie_codigo_os INTO v_pid_res FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO: o pedido % passou a ter recibo — exclua de novo', p_order_id
      USING ERRCODE = '55000';
  END IF;
  SELECT s.omie_codigo_os INTO v_pid_esp FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id FOR UPDATE;
  SELECT p INTO v_fora FROM unnest(ARRAY[v_pid_esp, v_pid_res]) p
   WHERE p IS NOT NULL AND NOT (p = ANY (v_ausentes)) LIMIT 1;
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_OS_VIVA: a OS % do pedido % nao foi provada ausente no Omie — nada excluido', v_fora, p_order_id
      USING ERRCODE = '55000';
  END IF;
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os)
  VALUES (p_order_id, coalesce(v_pid_esp, v_pid_res))
  ON CONFLICT (order_id) DO NOTHING;
  RETURN jsonb_build_object('order_id', p_order_id, 'gravada', true);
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

REVOKE ALL ON FUNCTION public.registrar_exclusao_os(uuid, jsonb), public.registrar_exclusao_os_legado(uuid, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.registrar_exclusao_os(uuid, jsonb), public.registrar_exclusao_os_legado(uuid, jsonb)
  TO service_role;

-- ── Postcondição (B7: triggers conferidos por estado, função, tipo e argumento) ──────────────────────────────────
DO $post$
DECLARE
  f text;
  t record;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.registrar_exclusao_os(uuid,jsonb)', 'public.registrar_exclusao_os_legado(uuid,jsonb)',
                           'public.registrar_exclusao_os(uuid)', 'public.registrar_exclusao_os_legado(uuid)',
                           'private.os_recibo_recusa_excluida()', 'private.os_recibo_exige_lapide()',
                           'private.os_recibo_recusa_excluida_recibo()'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'B1 FALHOU: % ausente', f;
    END IF;
    IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE')
       OR (f NOT LIKE 'private.%' AND NOT has_function_privilege('service_role', f, 'EXECUTE')) THEN
      RAISE EXCEPTION 'B2 FALHOU: ACL de % errada (anon/authenticated executam ou service_role não)', f;
    END IF;
    IF NOT (SELECT prosecdef AND coalesce(array_to_string(proconfig, ',') LIKE '%search_path=public, pg_temp%', false)
              FROM pg_proc WHERE oid = to_regprocedure(f)) THEN
      RAISE EXCEPTION 'B3 FALHOU: % não é SECURITY DEFINER com search_path fixo', f;
    END IF;
  END LOOP;
  IF has_function_privilege('anon', 'private.os_exclusao_ausentes(jsonb,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'private.os_exclusao_ausentes(jsonb,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'B4 FALHOU: private.os_exclusao_ausentes executável por anon/authenticated';
  END IF;
  -- tgtype: ROW=1, BEFORE=2, INSERT=4, DELETE=8 → BEFORE ROW INSERT = 7, BEFORE ROW DELETE = 11.
  FOR t IN SELECT * FROM (VALUES
      ('public.orders', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida()', 7, 'id'),
      ('public.omie_ordens_servico', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida()', 7, 'order_id'),
      ('public.pedido_recibo_conta', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida_recibo()', 7, NULL),
      ('public.pedido_recibo_despacho', 'os_recibo_recusa_excluida', 'private.os_recibo_recusa_excluida_recibo()', 7, NULL),
      ('public.orders', 'os_recibo_exige_lapide', 'private.os_recibo_exige_lapide()', 11, 'id'),
      ('public.omie_ordens_servico', 'os_recibo_exige_lapide', 'private.os_recibo_exige_lapide()', 11, 'order_id')
    ) v(tabela, nome, funcao, tipo, arg) LOOP
    IF NOT EXISTS (
         SELECT 1 FROM pg_trigger g
          WHERE g.tgrelid = t.tabela::regclass AND g.tgname = t.nome AND NOT g.tgisinternal
            AND g.tgenabled = 'O' AND g.tgfoid = to_regprocedure(t.funcao) AND g.tgtype = t.tipo
            AND g.tgnargs = CASE WHEN t.arg IS NULL THEN 0 ELSE 1 END
            AND (t.arg IS NULL OR g.tgargs = convert_to(t.arg, 'UTF8') || '\x00'::bytea)) THEN
      RAISE EXCEPTION 'B5 FALHOU: trigger % em % ausente, desabilitado ou fora do desenho (função %, tipo %, arg %)',
        t.nome, t.tabela, t.funcao, t.tipo, t.arg;
    END IF;
  END LOOP;
  RAISE NOTICE 'os_recibo_exclusao_provada: lápides com prova + recusa sem recibo + DELETE exige lápide + triggers conferidos OK';
END
$post$;
