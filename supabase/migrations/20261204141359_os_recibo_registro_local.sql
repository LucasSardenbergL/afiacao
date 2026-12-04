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
--   registrar_exclusao_os  — grava a LÁPIDE (afiacao_os_exclusao) DEPOIS da ausência provada no Omie e ANTES dos
--       deletes locais; daí em diante nenhuma gravação local da OS do recibo passa — nem pela RPC nem por INSERT
--       direto do caminho legado (trigger os_recibo_recusa_excluida em orders e no espelho).
--   confirmar_recibo_na_versao — o confirmar_recibo do PR-A1 sob a versão que a edge leu ANTES de consultar o Omie:
--       leitura velha de uma OS ainda pendente nunca ganha versão nova (Codex pós-migration #3).
-- Carimbo (recibo_id, recibo_seq, recibo_versao) em COLUNAS do espelho, não no resposta_omie (o update_order o
-- reescreve inteiro — sinal money-path nunca em jsonb multi-writer).
-- O delete_order LEGADO (pedido sem recibo) chama só registrar_exclusao_os_legado, no-op com a flag false; os
-- triggers são inertes em pedido sem recibo.
--
-- Aplicação: `bun run db:aplicar` (a transação é do executor — sem BEGIN/COMMIT aqui). Só aditiva e idempotente.
-- ============================================================

CREATE TABLE IF NOT EXISTS public.afiacao_os_exclusao (
  order_id        uuid PRIMARY KEY,
  omie_codigo_os  bigint,
  excluida_em     timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.afiacao_os_exclusao IS
  'Lápide da OS por recibo excluída (delete_order). Gravada DEPOIS da ausência provada no Omie e ANTES dos deletes locais; gravar_local_os_recibo e o trigger os_recibo_recusa_excluida recusam a OS com lápide. Escrita só pelas RPCs.';
ALTER TABLE public.afiacao_os_exclusao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.afiacao_os_exclusao FROM PUBLIC, anon, authenticated;
-- Escrita direta fechada para TODO papel além do dono (o default ACL da prod dá INSERT a sandbox_exec*, e a
-- service_role recebe DML por default): a lápide só nasce pela registrar_exclusao_os (SECURITY DEFINER).
DO $acl$
DECLARE
  g regrole;
BEGIN
  FOR g IN SELECT DISTINCT a.grantee::regrole
             FROM pg_class c, aclexplode(c.relacl) a
            WHERE c.oid = 'public.afiacao_os_exclusao'::regclass AND a.grantee <> 0 AND a.grantee <> c.relowner LOOP
    EXECUTE format('REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.afiacao_os_exclusao FROM %s', g);
  END LOOP;
END
$acl$;
GRANT SELECT ON TABLE public.afiacao_os_exclusao TO service_role;

-- Carimbo do recibo no espelho (colunas próprias; o legado não as escreve).
ALTER TABLE public.omie_ordens_servico ADD COLUMN IF NOT EXISTS recibo_id uuid;
ALTER TABLE public.omie_ordens_servico ADD COLUMN IF NOT EXISTS recibo_seq integer;
ALTER TABLE public.omie_ordens_servico ADD COLUMN IF NOT EXISTS recibo_versao integer;
-- O total que o RECIBO gravou em `orders` por último (dono do total): diferente do atual = o app reajustou.
ALTER TABLE public.omie_ordens_servico ADD COLUMN IF NOT EXISTS recibo_total numeric;
-- O trigger abaixo pergunta "este pedido tem recibo?" a cada INSERT em orders/espelho.
CREATE INDEX IF NOT EXISTS pedido_recibo_conta_os_order_idx ON public.pedido_recibo_conta (os_order_id)
  WHERE os_order_id IS NOT NULL;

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
  -- Ordem do PR-A1: advisory do rascunho (o id da OS É o do rascunho) → reserva → recibos. Serializa com o
  -- preparar_envio (que adota a reserva), com o confirmar_recibo, com o registrar_despacho e com gravar_local.
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  PERFORM 1 FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  PERFORM 1 FROM public.pedido_recibo_conta o
   WHERE o.os_order_id = p_order_id AND o.account = 'afiacao' ORDER BY o.id FOR UPDATE;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_SEM_RECIBO: % nao e OS de recibo', p_order_id USING ERRCODE = 'P0002';
  END IF;
  -- Despacho ABERTO e recente = um IncluirOS pode estar em voo: a ausência que a edge provou antes pode não valer
  -- mais. Recusa (a exclusão relê o Omie de novo). Aberto há mais de 10 min é edge morta (a função não vive tanto).
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d JOIN public.pedido_recibo_conta o ON o.id = d.recibo_id
              WHERE o.os_order_id = p_order_id AND d.concluido_em IS NULL
                AND d.despachado_em > clock_timestamp() - interval '10 minutes') THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_EM_VOO: envio da OS de % em andamento — exclua de novo em instantes', p_order_id
      USING ERRCODE = '55000';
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

-- Lápide do caminho LEGADO (pedido sem recibo: delete_order e sync_deleted_orders), ANTES de qualquer efeito.
-- Fecha a corrida em que a exclusão lê "zero recibos" e outra aba adota a reserva (preparar_envio) no meio: sob o
-- MESMO advisory do rascunho que o preparar_envio pega primeiro, ou o recibo já existe (recusa — a edge relê e segue
-- pelo ramo do recibo, com a ausência provada) ou a lápide entra antes e o recibo novo é recusado pelo trigger
-- os_recibo_recusa_excluida_recibo. Desligada (flag false) é no-op SEM erro: o legado não muda.
CREATE OR REPLACE FUNCTION public.registrar_exclusao_os_legado(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pid bigint;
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
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_order_id::text, 0));
  SELECT e.omie_codigo_os INTO v_pid FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id) THEN
    RAISE EXCEPTION 'REGISTRAR_EXCLUSAO_OS_LEGADO_COM_RECIBO: o pedido % passou a ter recibo — exclua de novo', p_order_id
      USING ERRCODE = '55000';
  END IF;
  INSERT INTO public.afiacao_os_exclusao (order_id, omie_codigo_os)
  VALUES (p_order_id, v_pid)
  ON CONFLICT (order_id) DO NOTHING;
  RETURN jsonb_build_object('order_id', p_order_id, 'gravada', true);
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
  v_esp_total numeric;
  v_total_atual numeric;
  v_reescreve boolean;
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
  INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os, status, payload_enviado, resposta_omie,
                                         recibo_id, recibo_seq, recibo_versao)
  VALUES (p_order_id, v_numero, v_o.erp_id, 'enviado', p_payload, v_resposta, v_o.id, v_o.seq, v_o.versao)
  ON CONFLICT (order_id) DO NOTHING;
  GET DIAGNOSTICS v_ins_esp = ROW_COUNT;
  SELECT s.omie_codigo_os, s.recibo_seq, s.recibo_versao, s.recibo_total
    INTO v_esp_pid, v_esp_seq, v_esp_versao, v_esp_total
    FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id FOR UPDATE;
  IF v_esp_pid IS DISTINCT FROM v_o.erp_id THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_OUTRO_PID: o registro local de % aponta para a OS % (recibo: %)',
      p_order_id, v_esp_pid, v_o.erp_id USING ERRCODE = '23514';
  END IF;
  v_avancou := v_ins_esp = 1 OR v_esp_seq IS NULL OR v_esp_versao IS NULL
               OR (v_o.seq, v_o.versao) > (v_esp_seq, v_esp_versao);
  IF v_avancou AND v_ins_esp = 0 THEN
    UPDATE public.omie_ordens_servico
       SET omie_numero_os = v_numero, resposta_omie = v_resposta,
           recibo_id = v_o.id, recibo_seq = v_o.seq, recibo_versao = v_o.versao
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
  SELECT o.user_id, o.total INTO v_dono, v_total_atual FROM public.orders o WHERE o.id = p_order_id FOR UPDATE;
  IF v_dono IS DISTINCT FROM v_titular THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_OUTRO_CLIENTE: o pedido % no app e de outro cliente', p_order_id USING ERRCODE = '23514';
  END IF;
  -- O total de um `orders` que JÁ existia só muda quando o valor atual é o que um RECIBO gravou por último
  -- (espelho.recibo_total): o legado, a 1ª adoção (Codex r3 #4) e qualquer reajuste do admin depois da gravação
  -- (Codex r4 #4 — a 2ª leitura do mesmo recibo também sobe a versão) deixam o total com o app.
  v_reescreve := v_ins_ped = 1
                 OR (v_avancou AND v_ins_esp = 0 AND v_esp_total IS NOT NULL AND v_total_atual = v_esp_total);
  IF v_reescreve AND v_ins_ped = 0 THEN
    UPDATE public.orders SET total = v_total, subtotal = v_total WHERE id = p_order_id;
  END IF;
  IF v_reescreve THEN
    UPDATE public.omie_ordens_servico SET recibo_total = v_total WHERE order_id = p_order_id;
  END IF;

  RETURN jsonb_build_object('total', (SELECT o.total FROM public.orders o WHERE o.id = p_order_id),
                            'omie_numero_os', v_numero, 'omie_codigo_os', v_o.erp_id, 'estado', v_o.estado,
                            'atualizou', v_avancou,
                            'adotou', v_ins_ped = 0 AND (v_ins_esp = 1 OR v_esp_seq IS NULL OR v_esp_versao IS NULL),
                            'reescreveu_total', v_reescreve);
END;
$$;

-- ── Lápide também contra o INSERT direto (caminho legado: upsert do espelho e de `orders` fora da RPC) ─────────────
-- Inerte em pedido sem recibo (o legado não muda). Com recibo: espera o lock da reserva (FOR SHARE — uma exclusão em
-- curso segura FOR UPDATE) e, ao soltar, relê a lápide. A coluna do id vem do argumento do trigger.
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
  IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = v_id) THEN
    RETURN NEW;
  END IF;
  PERFORM 1 FROM public.afiacao_os_envio e WHERE e.order_id = v_id FOR SHARE;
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

-- Lápide também contra RECIBO novo (preparar_envio — mesmo advisory do rascunho que as RPCs de lápide pegam) e
-- contra DESPACHO novo (registrar_despacho — segura a reserva FOR UPDATE, como as RPCs): depois da lápide nenhum
-- IncluirOS do recibo sai. É a conferência que a edge fazia antes, em chamada separada, agora dentro da transação.
CREATE OR REPLACE FUNCTION private.os_recibo_recusa_excluida_recibo()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_os uuid;
BEGIN
  IF TG_TABLE_NAME = 'pedido_recibo_despacho' THEN
    SELECT o.os_order_id INTO v_os FROM public.pedido_recibo_conta o WHERE o.id = NEW.recibo_id;
  ELSE
    v_os := NEW.os_order_id;
  END IF;
  IF v_os IS NOT NULL AND EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = v_os) THEN
    RAISE EXCEPTION 'OS_RECIBO_EXCLUIDA: a OS do pedido % foi excluida — envio recusado', v_os USING ERRCODE = '55000';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_recusa_excluida_recibo() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS os_recibo_recusa_excluida ON public.pedido_recibo_conta;
CREATE TRIGGER os_recibo_recusa_excluida BEFORE INSERT ON public.pedido_recibo_conta
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_recusa_excluida_recibo();
DROP TRIGGER IF EXISTS os_recibo_recusa_excluida ON public.pedido_recibo_despacho;
CREATE TRIGGER os_recibo_recusa_excluida BEFORE INSERT ON public.pedido_recibo_despacho
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_recusa_excluida_recibo();

-- ── Confirmação sob a versão lida ────────────────────────────────────────────────────────────────────────────────
-- Mesmos argumentos do confirmar_recibo (PR-A1, intocado) + a versão do recibo que a edge leu ANTES de consultar o
-- Omie. Recibo ainda PENDENTE (despachada) com versão diferente = outra chamada confirmou no meio: recusa (a edge
-- relê). Terminal: delega — o confirmar_recibo já trata a reentrada (ja_resolvida). Locks: reserva → recibo.
CREATE OR REPLACE FUNCTION public.confirmar_recibo_na_versao(
  p_recibo_id uuid,
  p_despacho_id uuid,
  p_erp_id bigint,
  p_erp_numero text,
  p_valor_observado numeric,
  p_linhas_erp jsonb,
  p_prova jsonb,
  p_desfecho text,
  p_omie_payload jsonb,
  p_omie_response jsonb,
  p_versao_esperada integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_versao integer;
  v_estado text;
  v_ras uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_NA_VERSAO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_NA_VERSAO_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  -- 1º o advisory do RASCUNHO (o mesmo que o confirmar_recibo pega primeiro): pegar a reserva antes dele e deixá-lo
  -- para o confirmar_recibo travaria contra um preparar_envio que segura o advisory e espera a reserva (40P01).
  SELECT o.rascunho_id INTO v_ras FROM public.pedido_recibo_conta o WHERE o.id = p_recibo_id;
  IF v_ras IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_ras::text, 0));
  END IF;
  PERFORM 1 FROM public.afiacao_os_envio e JOIN public.pedido_recibo_conta o ON o.os_order_id = e.order_id
   WHERE o.id = p_recibo_id FOR UPDATE OF e;
  SELECT o.versao, o.estado INTO v_versao, v_estado FROM public.pedido_recibo_conta o WHERE o.id = p_recibo_id FOR UPDATE;
  IF FOUND AND v_estado = 'despachada' AND v_versao IS DISTINCT FROM p_versao_esperada THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_VERSAO_MUDOU: recibo % na versao %, leitura feita na %', p_recibo_id, v_versao, p_versao_esperada
      USING ERRCODE = '55000';
  END IF;
  RETURN public.confirmar_recibo(p_recibo_id, p_despacho_id, p_erp_id, p_erp_numero, p_valor_observado, p_linhas_erp,
                                 p_prova, p_desfecho, p_omie_payload, p_omie_response);
END;
$$;

REVOKE ALL ON FUNCTION public.registrar_exclusao_os(uuid), public.registrar_exclusao_os_legado(uuid), public.gravar_local_os_recibo(uuid, uuid, jsonb, jsonb),
  public.confirmar_recibo_na_versao(uuid, uuid, bigint, text, numeric, jsonb, jsonb, text, jsonb, jsonb, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.registrar_exclusao_os(uuid), public.registrar_exclusao_os_legado(uuid), public.gravar_local_os_recibo(uuid, uuid, jsonb, jsonb),
  public.confirmar_recibo_na_versao(uuid, uuid, bigint, text, numeric, jsonb, jsonb, text, jsonb, jsonb, integer)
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
  IF NOT EXISTS (SELECT 1 FROM pg_constraint k JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = ALL (k.conkey)
                  WHERE k.conrelid = 'public.afiacao_os_exclusao'::regclass AND k.contype = 'p' AND a.attname = 'order_id'
                    AND array_length(k.conkey, 1) = 1) THEN
    RAISE EXCEPTION 'A6 FALHOU: afiacao_os_exclusao sem PK em order_id — o ON CONFLICT da lápide falha em execução';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_class c, aclexplode(c.relacl) x
              WHERE c.oid = 'public.afiacao_os_exclusao'::regclass AND x.grantee <> c.relowner
                AND x.privilege_type IN ('INSERT', 'UPDATE', 'DELETE', 'TRUNCATE')) THEN
    RAISE EXCEPTION 'A7 FALHOU: algum papel além do dono escreve direto na lápide — lápide sem exclusão provada';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'omie_ordens_servico'
        AND column_name IN ('recibo_id', 'recibo_seq', 'recibo_versao', 'recibo_total')) <> 4 THEN
    RAISE EXCEPTION 'A8 FALHOU: carimbo do recibo ausente no espelho';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgname = 'os_recibo_recusa_excluida' AND NOT tgisinternal
        AND tgrelid IN ('public.orders'::regclass, 'public.omie_ordens_servico'::regclass)) <> 2 THEN
    RAISE EXCEPTION 'A9 FALHOU: trigger da lápide ausente em orders/espelho — o legado ressuscita OS excluída';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgname = 'os_recibo_recusa_excluida' AND NOT tgisinternal
        AND tgrelid IN ('public.pedido_recibo_conta'::regclass, 'public.pedido_recibo_despacho'::regclass)) <> 2 THEN
    RAISE EXCEPTION 'A10 FALHOU: trigger da lápide ausente em recibo/despacho — recibo ou IncluirOS novo depois da exclusão';
  END IF;
  FOREACH f IN ARRAY ARRAY['public.registrar_exclusao_os(uuid)', 'public.registrar_exclusao_os_legado(uuid)',
                           'private.os_recibo_recusa_excluida_recibo()', 'public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)',
                           'public.confirmar_recibo_na_versao(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb,integer)',
                           'private.os_recibo_recusa_excluida()'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'A3 FALHOU: % ausente', f;
    END IF;
    IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE')
       OR (f NOT LIKE 'private.%' AND NOT has_function_privilege('service_role', f, 'EXECUTE')) THEN
      RAISE EXCEPTION 'A4 FALHOU: ACL de % errada (anon/authenticated executam ou service_role não)', f;
    END IF;
    IF NOT (SELECT prosecdef AND coalesce(array_to_string(proconfig, ',') LIKE '%search_path=public, pg_temp%', false)
              FROM pg_proc WHERE oid = to_regprocedure(f)) THEN
      RAISE EXCEPTION 'A5 FALHOU: % não é SECURITY DEFINER com search_path fixo', f;
    END IF;
  END LOOP;
  RAISE NOTICE 'os_recibo_registro_local: lápide (RPC e legado) + triggers + carimbo + RPCs de serviço OK';
END
$post$;
