-- ============================================================
-- Registro LOCAL da OS por recibo (PR-A2 do 2.2) — DESLIGADO como o PR-A1 (o PR-B liga a flag).
--
-- POR QUE EXISTE (Codex r1 do PR-A2, P0 #3 e #7): a edge omie-sync gravava espelho (omie_ordens_servico), reserva e
-- `orders` em chamadas PostgREST separadas, com números que ELA trazia da sua leitura do Omie:
--   #7  duas edges concorrentes → a resposta VELHA sobrescrevia número/total gravados pela nova;
--   #3  reenvio de recibo terminal × delete_order → o reenvio recriava espelho/`orders` DEPOIS da exclusão
--       (pedido ressuscitado apontando para uma OS que não existe mais no Omie).
-- Aqui as duas pontas passam a ser UMA transação cada, com a MESMA ordem de locks do PR-A1 (reserva
-- afiacao_os_envio → recibo pedido_recibo_conta), e o conteúdo vem do RECIBO sob lock, nunca do chamador:
--   gravar_local_os_recibo — espelho + número da reserva + `orders`; recusa se houver lápide; só ATUALIZA o que já
--       existe quando o (seq, versao) do recibo AVANÇOU sobre o carimbo do espelho (resposta velha não regride nada,
--       recomposição terminal não desfaz ajuste posterior).
--   registrar_exclusao_os  — grava a LÁPIDE (afiacao_os_exclusao) ANTES do ExcluirOS; daí em diante nenhuma
--       gravação local da OS do recibo passa.
-- O delete_order LEGADO (pedido sem recibo) não chama nada disto: a lápide só nasce no ramo do recibo.
--
-- Aplicação: `bun run db:aplicar` (a transação é do executor — sem BEGIN/COMMIT aqui). Só aditiva e idempotente.
-- ============================================================

CREATE TABLE IF NOT EXISTS public.afiacao_os_exclusao (
  order_id        uuid PRIMARY KEY,
  omie_codigo_os  bigint,
  excluida_em     timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.afiacao_os_exclusao IS
  'Lápide da OS por recibo excluída (delete_order). Gravada ANTES do ExcluirOS; gravar_local_os_recibo recusa a OS com lápide. Só service_role (RPCs).';
ALTER TABLE public.afiacao_os_exclusao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.afiacao_os_exclusao FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.afiacao_os_exclusao TO service_role;

-- ── Lápide ───────────────────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.registrar_exclusao_os(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pids bigint[];
  v_n int;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  -- Ordem do PR-A1: reserva → recibos. Serializa com gravar_local_os_recibo e com confirmar_recibo.
  PERFORM 1 FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  PERFORM 1 FROM public.pedido_recibo_conta o
   WHERE o.os_order_id = p_order_id AND o.account = 'afiacao' ORDER BY o.id FOR UPDATE;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_SEM_RECIBO: % nao e OS de recibo', p_order_id USING ERRCODE = 'P0002';
  END IF;
  SELECT array_agg(DISTINCT o.erp_id) INTO v_pids
    FROM public.pedido_recibo_conta o
   WHERE o.os_order_id = p_order_id AND o.account = 'afiacao' AND o.erp_id IS NOT NULL;
  IF coalesce(array_length(v_pids, 1), 0) > 1 THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_CONFLITO: recibos de % apontam para OS diferentes %', p_order_id, v_pids
      USING ERRCODE = '23514';
  END IF;
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os)
  VALUES (p_order_id, v_pids[1])
  ON CONFLICT (order_id) DO NOTHING;
  RETURN jsonb_build_object('order_id', p_order_id, 'omie_codigo_os', v_pids[1]);
END;
$$;

-- ── Registro local ───────────────────────────────────────────────────────────────────────────────────────────────
-- p_pedido: os campos de `orders` que NÃO são dinheiro nem dono (items, service_type, delivery_option, address,
-- time_slot, notes). Dono = titular do rascunho; total = observado no ERP, senão o congelado completo, senão 0 (a
-- orçar — a semântica que `orders` sempre teve para OS sem preço). PID e número = os do recibo.
CREATE OR REPLACE FUNCTION public.gravar_local_os_recibo(
  p_order_id uuid,
  p_recibo_id uuid,
  p_pedido jsonb,
  p_payload jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_titular uuid;
  v_numero text;
  v_total numeric;
  v_resposta jsonb;
  v_ins_esp int;
  v_ins_ped int;
  v_esp_pid bigint;
  v_esp_seq int;
  v_esp_versao int;
  v_dono uuid;
  v_avancou boolean;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  IF p_pedido IS NULL OR jsonb_typeof(p_pedido) <> 'object' THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_PEDIDO: p_pedido precisa ser objeto' USING ERRCODE = '22023';
  END IF;

  -- Ordem do PR-A1: reserva → recibo.
  PERFORM 1 FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_AUSENTE: recibo %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  IF v_o.account IS DISTINCT FROM 'afiacao' OR v_o.os_order_id IS DISTINCT FROM p_order_id THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_OUTRA_OS: o recibo % nao e da OS %', p_recibo_id, p_order_id USING ERRCODE = '22023';
  END IF;
  IF v_o.erp_id IS NULL OR v_o.estado NOT IN ('despachada', 'confirmada', 'divergente') THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_SEM_VINCULO: recibo % sem OS vinculada (estado %)', p_recibo_id, v_o.estado
      USING ERRCODE = '55000';
  END IF;
  IF EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id) THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_EXCLUIDA: a OS do pedido % foi excluida' , p_order_id USING ERRCODE = '55000';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.afiacao_os_envio e
                  WHERE e.order_id = p_order_id AND e.chave_integracao = v_o.chave_externa
                    AND e.omie_codigo_os = v_o.erp_id) THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_RESERVA: a reserva de % nao esta vinculada a OS %', p_order_id, v_o.erp_id
      USING ERRCODE = '55000';
  END IF;
  SELECT r.titular_user_id INTO v_titular FROM public.pedido_rascunho r WHERE r.id = v_o.rascunho_id;

  v_numero := coalesce(nullif(btrim(v_o.erp_numero), ''), v_o.chave_externa);
  IF v_o.valor_observado IS NOT NULL AND v_o.valor_observado < 0 THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_VALOR: valor observado negativo (%)', v_o.valor_observado USING ERRCODE = '22023';
  END IF;
  v_total := coalesce(v_o.valor_observado, CASE WHEN v_o.total_completo THEN v_o.total_enviado END, 0);
  v_resposta := jsonb_build_object('recibo_id', v_o.id, 'estado', v_o.estado, 'valor_observado', v_o.valor_observado,
                                   'recibo_seq', v_o.seq, 'recibo_versao', v_o.versao);

  -- Espelho.
  INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os, status, payload_enviado, resposta_omie)
  VALUES (p_order_id, v_numero, v_o.erp_id, 'enviado', p_payload, v_resposta)
  ON CONFLICT (order_id) DO NOTHING;
  GET DIAGNOSTICS v_ins_esp = ROW_COUNT;
  SELECT s.omie_codigo_os, (s.resposta_omie ->> 'recibo_seq')::int, (s.resposta_omie ->> 'recibo_versao')::int
    INTO v_esp_pid, v_esp_seq, v_esp_versao
    FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id FOR UPDATE;
  IF v_esp_pid IS DISTINCT FROM v_o.erp_id THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_OUTRO_PID: o registro local de % aponta para a OS % (recibo: %)',
      p_order_id, v_esp_pid, v_o.erp_id USING ERRCODE = '23514';
  END IF;
  v_avancou := v_ins_esp = 1 OR v_esp_seq IS NULL OR v_esp_versao IS NULL
               OR (v_o.seq, v_o.versao) > (v_esp_seq, v_esp_versao);
  IF v_avancou AND v_ins_esp = 0 THEN
    UPDATE public.omie_ordens_servico SET omie_numero_os = v_numero, resposta_omie = v_resposta
     WHERE order_id = p_order_id;
  END IF;
  IF v_avancou THEN
    UPDATE public.afiacao_os_envio SET omie_numero_os = v_numero
     WHERE order_id = p_order_id AND omie_codigo_os = v_o.erp_id AND omie_numero_os IS DISTINCT FROM v_numero;
  END IF;

  -- `orders` (dono = titular; o trigger de fila do legado dispara igual ao INSERT da edge).
  IF p_pedido ->> 'delivery_option' IS NULL THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_PEDIDO: delivery_option ausente' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.orders (id, user_id, status, items, service_type, delivery_option, address, time_slot, notes,
                             subtotal, delivery_fee, total)
  VALUES (p_order_id, v_titular, 'pedido_recebido', coalesce(p_pedido -> 'items', '[]'::jsonb),
          coalesce(nullif(p_pedido ->> 'service_type', ''), 'padrao'), p_pedido ->> 'delivery_option',
          p_pedido -> 'address', p_pedido ->> 'time_slot', p_pedido ->> 'notes', v_total, 0, v_total)
  ON CONFLICT (id) DO NOTHING;
  GET DIAGNOSTICS v_ins_ped = ROW_COUNT;
  SELECT o.user_id INTO v_dono FROM public.orders o WHERE o.id = p_order_id FOR UPDATE;
  IF v_dono IS DISTINCT FROM v_titular THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_OUTRO_CLIENTE: o pedido % no app e de outro cliente', p_order_id USING ERRCODE = '23514';
  END IF;
  IF v_avancou AND v_ins_ped = 0 THEN
    UPDATE public.orders SET total = v_total, subtotal = v_total WHERE id = p_order_id;
  END IF;

  RETURN jsonb_build_object('total', (SELECT o.total FROM public.orders o WHERE o.id = p_order_id),
                            'omie_numero_os', v_numero, 'omie_codigo_os', v_o.erp_id, 'estado', v_o.estado,
                            'atualizou', v_avancou);
END;
$$;

REVOKE ALL ON FUNCTION public.registrar_exclusao_os(uuid), public.gravar_local_os_recibo(uuid, uuid, jsonb, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.registrar_exclusao_os(uuid), public.gravar_local_os_recibo(uuid, uuid, jsonb, jsonb)
  TO service_role;

-- ── Postcondição ─────────────────────────────────────────────────────────────────────────────────────────────────
DO $post$
DECLARE
  f text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = to_regclass('public.afiacao_os_exclusao') AND relrowsecurity) THEN
    RAISE EXCEPTION 'A1 FALHOU: afiacao_os_exclusao ausente ou sem RLS — lápide exposta ou inexistente';
  END IF;
  IF has_table_privilege('anon', 'public.afiacao_os_exclusao', 'SELECT')
     OR has_table_privilege('authenticated', 'public.afiacao_os_exclusao', 'INSERT') THEN
    RAISE EXCEPTION 'A2 FALHOU: afiacao_os_exclusao com privilégio para anon/authenticated';
  END IF;
  FOREACH f IN ARRAY ARRAY['public.registrar_exclusao_os(uuid)', 'public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'A3 FALHOU: % ausente', f;
    END IF;
    IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE')
       OR NOT has_function_privilege('service_role', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'A4 FALHOU: ACL de % errada (anon/authenticated executam ou service_role não)', f;
    END IF;
    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure(f)) THEN
      RAISE EXCEPTION 'A5 FALHOU: % não é SECURITY DEFINER', f;
    END IF;
  END LOOP;
  RAISE NOTICE 'os_recibo_registro_local: lápide + 2 RPCs de serviço OK';
END
$post$;
