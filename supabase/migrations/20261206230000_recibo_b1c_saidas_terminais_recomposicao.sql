-- ============================================================
-- Recibo por conta — PR-B1c do 2.2: saídas terminais do recibo, chave cancelada no ATP e recomposição da reserva.
-- A flag private.recibo_por_conta_habilitado() CONTINUA DESLIGADA (quem liga é o B4).
-- Depende da 20261203230000 (PR-A), 20261205200000 (B1a) e 20261206200000 (B1b).
--
--   cancelado_no_erp  vira ESTADO terminal da tentativa (antes era só um resultado do resolver_recibo, e o recibo
--                     ficava 'despachada' para sempre). Nasce só sobre o FATO (pedido_recibo_cancelamento da chave,
--                     mesmo PID), pelo registrar_cancelamento_observado ou pelo resolver_recibo. Ocupa a conta (a
--                     chave é fixa por pedido: o caminho é um pedido novo).
--   rascunho          sai de 'aberto' quando nenhuma conta pretendida pode mais avançar (confirmada, divergente ou
--                     cancelada): 'encerrado' se há documento vivo, 'descartado' se tudo foi cancelado. Antes a
--                     divergente/cancelada o deixava aberto e ADOTÁVEL pelo próximo abrir_ou_retomar_rascunho.
--   divergente        a edição pelo app deixa de ser barrada (era a única saída, e ficava barrada para sempre).
--   atp_confirmar_pv  recusa a chave vista CANCELADA (ATP_CONFIRMAR_PV_CHAVE_CANCELADA) — também para a aba legada,
--                     que não passa pelo confirmar_recibo (P1-3 r1 + P1-b da revisão do B1a).
--   recomposição      todas as reservas expiraram e o PV no Omie é legível e VIVO → reserva o que o PV compromete, firma
--                     e mede (tipo 'recomposta'), uma vez por pedido. Sem PV legível segue a pendência 'todas_expiradas'.
--                     ATENÇÃO: vale já no apply, com a flag desligada, também para a aba LEGADA (é correção do ATP,
--                     não do recibo — o mesmo mecanismo do ajuste ao PV do B1b).
--   preparar_envio    ocupante cancelado → decisão 'ja_cancelado' (antes: 'enviar'/'reenviar_mesma' e erro opaco).
--
-- Ordem de locks (inalterada): rascunho → atp:checkout → atp:sku → afiacao_os_envio → recibo → gêmeo → sales_orders.
-- O resolver_recibo passa a tomar o advisory do rascunho ANTES do recibo; o atp_confirmar_pv toma KEY SHARE nas
-- tentativas da chave DEPOIS dos advisories do ATP.
-- ============================================================

SET LOCAL lock_timeout = '10s';

-- ── Pré-voo: as funções da prod têm de ser as do repo (md5 do prosrc lido via psql-ro em 2026-12-06, igual ao do
--    PG17 com as migrations do repo). Re-aplicação passa pelo marcador do B1c.
DO $pre$
DECLARE
  v_src text;
  v record;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)', '8b09d5ce0b0c567d9d5a14fcfdf0a830', 'B1C_RECOMPOE'),
      ('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)', '29b59a4879453f4816f20dd920a9e47c', 'B1C_ENCERRA'),
      ('public.registrar_cancelamento_observado(text,text,bigint,jsonb,uuid)', '745e14fd0d8e9527b4f744b5d83c415b', 'B1C_TRANSICAO'),
      ('public.resolver_recibo(uuid,integer,integer,text)', 'c752f21370317e2a3a2ab3b5d910d316', 'B1C_RESOLVER'),
      ('private.pedido_recibo_conta_guarda()', 'b6fe93a40554fc618f0fdcb2c5c97cc2', 'B1C_CANCELADO'),
      ('private.edicao_omie_respeita_recibo()', '4a921feec66987b2505985f99cc4b17a', 'B1C_DIVERGENTE'),
      ('public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)', '885d241da5827f68f57e25776b846c1e', 'B1C_PREPARO')) t(f, md5_base, marca)
  LOOP
    SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure(v.f);
    IF v_src IS NULL THEN
      RAISE EXCEPTION 'B1C PRE-VOO: % ausente', v.f;
    END IF;
    IF md5(v_src) <> v.md5_base AND position(v.marca in v_src) = 0 THEN
      RAISE EXCEPTION 'B1C PRE-VOO: % da base diverge do repo (md5 %) — reconcilie antes', v.f, md5(v_src);
    END IF;
  END LOOP;
END
$pre$;

-- ═════════════════════════════════════════════════════════════
-- 1. Estado terminal 'cancelado_no_erp' (prod: 0 tentativas — a troca do CHECK não varre nada).
-- ═════════════════════════════════════════════════════════════
ALTER TABLE public.pedido_recibo_conta DROP CONSTRAINT IF EXISTS pedido_recibo_conta_estado_check;
ALTER TABLE public.pedido_recibo_conta ADD CONSTRAINT pedido_recibo_conta_estado_check
  CHECK (estado IN ('aberta', 'despachada', 'confirmada', 'divergente', 'sem_efeito', 'cancelado_no_erp'));
ALTER TABLE public.pedido_recibo_conta DROP CONSTRAINT IF EXISTS pedido_recibo_conta_cancelado;
ALTER TABLE public.pedido_recibo_conta ADD CONSTRAINT pedido_recibo_conta_cancelado
  CHECK (estado <> 'cancelado_no_erp' OR (erp_id IS NOT NULL AND prova IS NOT NULL));

CREATE OR REPLACE FUNCTION private.pedido_recibo_conta_guarda()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER   -- a invariante vale para QUALQUER writer (inclusive service_role direto)
SET search_path = public, pg_temp
AS $$
DECLARE
  v_r public.pedido_rascunho%ROWTYPE;
  v_cli bigint;
  v_can jsonb;
  v_tot numeric;
BEGIN
  IF TG_OP = 'INSERT' THEN
    -- Desligado (até o PR-B), recibo não nasce por writer algum — nem por INSERT direto da service_role.
    IF private.recibo_por_conta_habilitado() IS NOT TRUE THEN
      RAISE EXCEPTION 'RECIBO_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
    END IF;
    IF NEW.estado <> 'aberta' OR NEW.erp_id IS NOT NULL OR NEW.valor_observado IS NOT NULL OR NEW.prova IS NOT NULL
       OR NEW.versao <> 1 THEN
      RAISE EXCEPTION 'RECIBO_NASCE_ABERTO: tentativa nasce aberta, sem ERP' USING ERRCODE = '23514';
    END IF;
    -- O conteúdo gravado é o canônico, a marca e o total são os da F1 (nenhum writer grava outra coisa).
    v_can := private.recibo_linhas_canonicas(NEW.account, NEW.linhas);
    IF v_can IS DISTINCT FROM NEW.linhas OR NEW.marca IS DISTINCT FROM private.recibo_marca(v_can, NEW.condicoes) THEN
      RAISE EXCEPTION 'RECIBO_CONTEUDO_NAO_CANONICO: linhas/marca nao sao as canonicas' USING ERRCODE = '23514';
    END IF;
    v_tot := private.recibo_total(v_can);
    IF NEW.total_enviado IS DISTINCT FROM v_tot OR NEW.total_completo IS DISTINCT FROM (v_tot IS NOT NULL) THEN
      RAISE EXCEPTION 'RECIBO_TOTAL_FORA_DA_F1: total % <> soma das linhas %', NEW.total_enviado, v_tot
        USING ERRCODE = '23514';
    END IF;
    SELECT * INTO v_r FROM public.pedido_rascunho WHERE id = NEW.rascunho_id;
    v_cli := CASE NEW.account WHEN 'oben' THEN v_r.cliente_oben WHEN 'colacor' THEN v_r.cliente_colacor
                              ELSE v_r.cliente_colacor_sc END;
    IF v_cli IS DISTINCT FROM NEW.cliente_conta THEN
      RAISE EXCEPTION 'RECIBO_CLIENTE_DIVERGE: cliente da tentativa % <> cliente do rascunho %', NEW.cliente_conta, v_cli
        USING ERRCODE = '23514';
    END IF;
    IF v_r.contas_pretendidas IS NULL OR NOT (NEW.account = ANY (v_r.contas_pretendidas)) THEN
      RAISE EXCEPTION 'RECIBO_CONTA_NAO_PRETENDIDA: % fora das contas do rascunho', NEW.account USING ERRCODE = '23514';
    END IF;
    -- Uma chave externa por (rascunho, conta), para sempre.
    IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                WHERE o.rascunho_id = NEW.rascunho_id AND o.account = NEW.account
                  AND (o.chave_externa <> NEW.chave_externa
                       OR o.sales_order_id IS DISTINCT FROM NEW.sales_order_id
                       OR o.os_order_id IS DISTINCT FROM NEW.os_order_id)) THEN
      RAISE EXCEPTION 'RECIBO_CHAVE_FIXA: a chave externa e o vinculo de (rascunho, conta) nao mudam entre tentativas'
        USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.rascunho_id IS DISTINCT FROM OLD.rascunho_id
     OR NEW.account IS DISTINCT FROM OLD.account OR NEW.seq IS DISTINCT FROM OLD.seq
     OR NEW.chave_externa IS DISTINCT FROM OLD.chave_externa OR NEW.sales_order_id IS DISTINCT FROM OLD.sales_order_id
     OR NEW.os_order_id IS DISTINCT FROM OLD.os_order_id OR NEW.cliente_conta IS DISTINCT FROM OLD.cliente_conta
     OR NEW.linhas IS DISTINCT FROM OLD.linhas OR NEW.condicoes IS DISTINCT FROM OLD.condicoes
     OR NEW.marca IS DISTINCT FROM OLD.marca OR NEW.total_enviado IS DISTINCT FROM OLD.total_enviado
     OR NEW.total_completo IS DISTINCT FROM OLD.total_completo OR NEW.criado_em IS DISTINCT FROM OLD.criado_em THEN
    RAISE EXCEPTION 'RECIBO_CONGELADO: o conteudo da tentativa e congelado desde a abertura' USING ERRCODE = '23514';
  END IF;
  IF OLD.estado IN ('confirmada', 'divergente', 'sem_efeito', 'cancelado_no_erp') THEN
    RAISE EXCEPTION 'RECIBO_TERMINAL: tentativa % nao muda mais', OLD.estado USING ERRCODE = '23514';
  END IF;
  IF OLD.erp_id IS NOT NULL AND NEW.erp_id IS DISTINCT FROM OLD.erp_id THEN
    RAISE EXCEPTION 'RECIBO_PID_TARDIO: documento % ja vinculado; % nao sobrescreve', OLD.erp_id, NEW.erp_id
      USING ERRCODE = '23514';
  END IF;
  IF NEW.estado = 'aberta' AND OLD.estado <> 'aberta' THEN
    RAISE EXCEPTION 'RECIBO_TRANSICAO: despachada nao volta a aberta' USING ERRCODE = '23514';
  END IF;
  IF NEW.estado IN ('confirmada', 'divergente', 'sem_efeito', 'cancelado_no_erp') AND auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RECIBO_RESOLUCAO_SO_SERVICO: % so pelo edge (service_role)', NEW.estado USING ERRCODE = '42501';
  END IF;
  -- B1C_CANCELADO: o terminal 'cancelado_no_erp' só existe sobre o FATO gravado (pedido_recibo_cancelamento desta
  -- chave, com o MESMO PID) — para qualquer writer, inclusive a service_role direta. Nunca por palpite da edge.
  IF NEW.estado = 'cancelado_no_erp' AND NOT EXISTS (
       SELECT 1 FROM public.pedido_recibo_cancelamento c
        WHERE c.account = OLD.account AND c.chave_externa = OLD.chave_externa AND c.erp_id = NEW.erp_id) THEN
    RAISE EXCEPTION 'RECIBO_CANCELADO_SEM_FATO: cancelado_no_erp exige o cancelamento observado desta chave e deste PV'
      USING ERRCODE = '23514';
  END IF;
  IF NEW.versao <> OLD.versao + 1 THEN
    RAISE EXCEPTION 'RECIBO_VERSAO: toda mudanca avanca a versao em 1 (CAS)' USING ERRCODE = '23514';
  END IF;
  NEW.atualizado_em := clock_timestamp();
  RETURN NEW;
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 2. Helpers (privados, só o dono executa): a transição e o encerramento do rascunho têm UM texto.
-- ═════════════════════════════════════════════════════════════
-- Chamador segura o advisory do rascunho e o recibo FOR UPDATE. Devolve 1 se transitou.
CREATE OR REPLACE FUNCTION private.recibo_marcar_cancelado(p_recibo_id uuid, p_origem text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_n integer;
BEGIN
  UPDATE public.pedido_recibo_conta o
     SET estado = 'cancelado_no_erp',
         erp_id = c.erp_id,
         resolvida_por = p_origem,
         prova = jsonb_build_object('cancelamento', c.prova, 'observado_em', c.observado_em,
                                    'estado_anterior', o.estado, 'prova_anterior', o.prova),
         versao = o.versao + 1
    FROM public.pedido_recibo_cancelamento c
   WHERE o.id = p_recibo_id AND o.estado IN ('aberta', 'despachada')
     AND c.account = o.account AND c.chave_externa = o.chave_externa
     AND (o.erp_id IS NULL OR o.erp_id = c.erp_id);
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$;

-- Chamador segura o advisory do rascunho. Encerra só quando TODA conta pretendida tem tentativa terminal que ocupa.
CREATE OR REPLACE FUNCTION private.recibo_encerrar_rascunho(p_rascunho_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_estado text;
BEGIN
  UPDATE public.pedido_rascunho r
     SET estado = CASE WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                                     WHERE o.rascunho_id = r.id AND o.estado IN ('confirmada', 'divergente'))
                       THEN 'encerrado' ELSE 'descartado' END,
         encerrado_em = clock_timestamp()
   WHERE r.id = p_rascunho_id AND r.estado = 'aberto' AND r.contas_pretendidas IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM unnest(r.contas_pretendidas) c
                      WHERE NOT EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                                         WHERE o.rascunho_id = r.id AND o.account = c
                                           AND o.estado IN ('confirmada', 'divergente', 'cancelado_no_erp')))
  RETURNING r.estado INTO v_estado;
  RETURN v_estado;
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 3. registrar_cancelamento_observado — o fato encerra a tentativa e o rascunho.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.registrar_cancelamento_observado(
  p_account text, p_chave text, p_erp_id bigint, p_prova jsonb, p_leitura_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_lock record;
  v_recibo uuid;
  v_atual bigint;
  v_n integer;
  v_canc integer := 0;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_account IS NULL OR p_account NOT IN ('oben', 'colacor') OR p_chave IS NULL OR btrim(p_chave) = ''
     OR p_erp_id IS NULL OR p_erp_id <= 0 OR p_prova IS NULL OR jsonb_typeof(p_prova) <> 'object' THEN
    RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_ARGS: conta oben|colacor, chave, erp_id>0 e prova obrigatorios'
      USING ERRCODE = '22023';
  END IF;
  -- Fato permanente só com prova EXPLÍCITA: marca ausente/ilegível é "não sei" e admite releitura (P0-2a).
  IF NOT (p_prova->>'cancelado' IS NOT DISTINCT FROM 'S' OR p_prova->>'etapa' IS NOT DISTINCT FROM '80') THEN
    RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_SEM_PROVA: exige cancelado=S ou etapa 80' USING ERRCODE = '22023';
  END IF;
  -- Mesmo prefixo de locks do confirmar_recibo: advisory do(s) rascunho(s) → recibo(s) FOR UPDATE.
  FOR v_lock IN SELECT DISTINCT o.rascunho_id FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave ORDER BY 1 LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_lock.rascunho_id::text, 0));
  END LOOP;
  FOR v_lock IN SELECT o.id FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave ORDER BY o.id FOR UPDATE LOOP
    v_recibo := v_lock.id;              -- o último (por id) fica como origem; a chave é a identidade
  END LOOP;
  -- Identidade ECOADA (Codex r1 do código, P0-2): o fato só vale para o documento que o Omie devolveu COM esta
  -- chave, este PID e o cliente do recibo. Uma consulta de PV_A que devolve o PV de B (outra chave, outro cliente)
  -- nunca libera A. Sem recibo desta chave não há a quem a observação sirva — e o cliente não é conferível.
  IF v_recibo IS NULL THEN
    RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_SEM_RECIBO: nenhuma tentativa do recibo com a chave %', p_chave
      USING ERRCODE = '22023';
  END IF;
  IF p_prova->>'chave_ecoada' IS DISTINCT FROM p_chave OR p_prova->>'pid' IS DISTINCT FROM p_erp_id::text
     OR EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave
                   AND (p_prova->>'cliente' IS DISTINCT FROM o.cliente_conta::text
                        OR (o.erp_id IS NOT NULL AND o.erp_id <> p_erp_id))) THEN
    RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_IDENTIDADE: a consulta nao ecoou a chave %, o PV % e o cliente do recibo', p_chave, p_erp_id
      USING ERRCODE = '22023';
  END IF;
  IF p_leitura_id IS NOT NULL THEN
    SELECT l.recibo_id INTO v_recibo FROM public.pedido_recibo_leitura l
     WHERE l.id = p_leitura_id AND l.account = p_account AND l.chave_externa = p_chave;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_LEITURA: leitura % nao e desta chave', p_leitura_id USING ERRCODE = '22023';
    END IF;
  END IF;
  INSERT INTO public.pedido_recibo_cancelamento (account, chave_externa, erp_id, recibo_id, prova)
    VALUES (p_account, p_chave, p_erp_id, v_recibo, p_prova)
    ON CONFLICT (account, chave_externa) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 0 THEN
    SELECT c.erp_id INTO v_atual FROM public.pedido_recibo_cancelamento c
     WHERE c.account = p_account AND c.chave_externa = p_chave;
    IF v_atual <> p_erp_id THEN
      RAISE EXCEPTION 'CANCELAMENTO_OBSERVADO_PID_CONFLITANTE: chave % ja observada cancelada no PV %, nao %',
        p_chave, v_atual, p_erp_id USING ERRCODE = '23514';
    END IF;
  END IF;
  IF p_leitura_id IS NOT NULL THEN
    UPDATE public.pedido_recibo_leitura SET concluida_em = clock_timestamp(), desfecho = 'cancelado'
     WHERE id = p_leitura_id AND concluida_em IS NULL;
  END IF;
  -- B1C_TRANSICAO: o fato encerra a tentativa. Toda tentativa ainda aberta/despachada desta chave (já travada acima)
  -- vira 'cancelado_no_erp' (terminal, ocupa a conta — a chave é fixa por pedido: o caminho é um pedido novo) e o
  -- rascunho deixa de ser adotável quando nenhuma conta pretendida pode mais avançar.
  FOR v_lock IN SELECT o.id FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave AND o.estado IN ('aberta', 'despachada')
                 ORDER BY o.id LOOP
    v_canc := v_canc + private.recibo_marcar_cancelado(v_lock.id, 'cancelamento_observado');
  END LOOP;
  FOR v_lock IN SELECT DISTINCT o.rascunho_id FROM public.pedido_recibo_conta o
                 WHERE o.account = p_account AND o.chave_externa = p_chave ORDER BY 1 LOOP
    PERFORM private.recibo_encerrar_rascunho(v_lock.rascunho_id);
  END LOOP;
  RETURN jsonb_build_object('registrado', v_n = 1, 'erp_id', p_erp_id, 'chave_externa', p_chave,
                            'recibos_cancelados', v_canc);
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 4. resolver_recibo — devolve e materializa cancelado_no_erp.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.resolver_recibo(p_recibo_id uuid, p_versao integer, p_despachos integer, p_consulta text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_n integer;
  v_r text;
  v_ras uuid;
  v_canc integer := 0;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL OR p_versao IS NULL OR p_despachos IS NULL
     OR p_consulta IS NULL OR p_consulta NOT IN ('ausente_eof', 'inconclusiva', 'nao_consultada') THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_ARGS: versao, despachos e consulta (ausente_eof|inconclusiva|nao_consultada)'
      USING ERRCODE = '22023';
  END IF;
  -- B1C_RESOLVER: a transição para cancelado_no_erp encerra o rascunho — o advisory do RASCUNHO vem ANTES do lock do
  -- recibo (a ordem do confirmar_recibo e do registrar_cancelamento_observado). rascunho_id é imutável.
  SELECT o.rascunho_id INTO v_ras FROM public.pedido_recibo_conta o WHERE o.id = p_recibo_id;
  IF v_ras IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_ras::text, 0));
  END IF;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'RESOLVER_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  SELECT count(*) INTO v_n FROM public.pedido_recibo_despacho WHERE recibo_id = p_recibo_id;
  v_r := CASE
    WHEN v_o.estado = 'cancelado_no_erp' THEN 'cancelado_no_erp'
    WHEN v_o.estado NOT IN ('aberta', 'despachada') THEN 'nao_aplica'
    WHEN v_o.versao <> p_versao OR v_n <> p_despachos THEN 'cas_falhou'
    -- Cancelamento observado desta chave (B1a): o documento EXISTIU no Omie — nunca sem_efeito, nem por EOF posterior.
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_cancelamento c
                  WHERE c.account = v_o.account AND c.chave_externa = v_o.chave_externa) THEN 'cancelado_no_erp'
    -- Leitura desta chave em aberto e recente: ela pode ter visto o cancelamento sem gravá-lo — o EOF trazido de
    -- uma consulta anterior não prova ausência enquanto ela não se encerrar (revisão independente do B1a, P1-4).
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_leitura l
                  WHERE l.account = v_o.account AND l.chave_externa = v_o.chave_externa
                    AND l.concluida_em IS NULL AND l.iniciada_em > clock_timestamp() - interval '10 minutes') THEN 'leitura_em_aberto'
    -- PV já vinculado na linha local (uma aba sem recibo enviou depois do preparo): existe documento — nunca sem_efeito.
    WHEN v_o.sales_order_id IS NOT NULL AND EXISTS (
           SELECT 1 FROM public.sales_orders so
            WHERE so.id = v_o.sales_order_id AND so.omie_pedido_id IS NOT NULL) THEN 'consultar'
    WHEN v_n = 0 THEN 'sem_efeito'
    WHEN v_o.erp_id IS NOT NULL THEN 'consultar'
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                  WHERE d.recibo_id = p_recibo_id AND d.concluido_em IS NULL) THEN 'despacho_em_voo'
    WHEN EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d
                  WHERE d.recibo_id = p_recibo_id AND d.desfecho IN ('criado', 'duplicidade')) THEN 'consultar'
    WHEN p_consulta <> 'ausente_eof' THEN 'consultar'
    ELSE 'sem_efeito' END;
  -- Cancelamento observado sobre tentativa ainda aberta/despachada (ex.: nova tentativa da chave depois de uma
  -- sem_efeito): vira o terminal agora, sob o mesmo lock.
  IF v_r = 'cancelado_no_erp' AND v_o.estado IN ('aberta', 'despachada') THEN
    v_canc := private.recibo_marcar_cancelado(p_recibo_id, 'resolver_recibo');
    PERFORM private.recibo_encerrar_rascunho(v_o.rascunho_id);
  END IF;
  IF v_r = 'sem_efeito' THEN
    UPDATE public.pedido_recibo_conta
       SET estado = 'sem_efeito', resolvida_por = 'resolver_recibo', versao = versao + 1,
           prova = jsonb_build_object('consulta', p_consulta, 'despachos', v_n)
     WHERE id = p_recibo_id;
  END IF;
  IF v_canc = 1 THEN
    SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id;
    RETURN jsonb_build_object('resultado', v_r, 'estado', v_o.estado, 'versao', v_o.versao, 'despachos', v_n,
                              'erp_id', v_o.erp_id, 'chave_externa', v_o.chave_externa);
  END IF;
  RETURN jsonb_build_object('resultado', v_r, 'estado', CASE WHEN v_r = 'sem_efeito' THEN 'sem_efeito' ELSE v_o.estado END,
                            'versao', v_o.versao + CASE WHEN v_r = 'sem_efeito' THEN 1 ELSE 0 END, 'despachos', v_n,
                            'erp_id', v_o.erp_id, 'chave_externa', v_o.chave_externa);
END;
$function$;

-- ═════════════════════════════════════════════════════════════
-- 5. Posse da edição: a divergente sai (a edição é a correção); a cancelada segue barrada.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION private.edicao_omie_respeita_recibo()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_estado text;
BEGIN
  -- Só a posse VIVA: a lápide 'abandonada' do encerrar_envio (desfecho já preenchido) impede um token atrasado e
  -- tem de nascer sempre.
  IF NEW.desfecho IS NOT NULL THEN
    RETURN NEW;
  END IF;
  SELECT o.estado INTO v_estado FROM public.pedido_recibo_conta o
   -- B1C_DIVERGENTE: a divergente é terminal (nenhum writer do recibo mexe mais no PV) e a edição pelo app é a SAÍDA
   -- dela — antes ficava barrada para sempre. A cancelada segue barrada (não há venda viva para editar).
   WHERE o.sales_order_id = NEW.sales_order_id AND o.estado NOT IN ('confirmada', 'sem_efeito', 'divergente')
   ORDER BY o.seq DESC LIMIT 1;
  IF FOUND AND v_estado = 'cancelado_no_erp' THEN
    RAISE EXCEPTION 'EDICAO_RECIBO_CANCELADO: o PV deste pedido foi visto CANCELADO no Omie — nao ha venda para editar; faca um pedido novo'
      USING ERRCODE = '23514';
  END IF;
  IF FOUND THEN
    RAISE EXCEPTION 'EDICAO_RECIBO_PENDENTE: o pedido tem recibo % (pendente) — a edicao pelo app fica barrada ate o envio se resolver', v_estado
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 6. atp_confirmar_pv — chave cancelada recusa; todas expiradas recompõe pelo PV.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.atp_confirmar_pv(
  p_sales_order_id uuid,
  p_account text,
  p_omie_pedido_id bigint,
  p_omie_numero_pedido text,
  p_omie_payload jsonb,
  p_omie_response jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_ck uuid;
  v_lock record;
  v_n_so integer;
  v_n_res integer;
  v_reconciliado boolean := COALESCE(p_omie_response->>'reconciled', '') = 'true';
  v_det jsonb;
  v_pv jsonb;            -- {sku: quantidade} do PV no Omie, agregado por SKU
  v_legivel boolean;     -- NULL = não se aplica (envio normal ou conta sem reserva)
  v_cks uuid[];
  v_cks_sob_lock uuid[];
  v_expira timestamptz;
  v_aj record;
  v_ajustes jsonb := '[]'::jsonb;
  v_falha text;
  v_n integer;
  v_ck_ref uuid;
  v_sem jsonb := '[]'::jsonb;   -- B1b: o que o PV compromete e o saldo NÃO cobria (sinal; a reserva firma igual)
  v_novos bigint[] := '{}'::bigint[];  -- B1b: SKUs cuja reserva este ajuste criou ou aumentou
  v_pv_lido jsonb;       -- B1c: o PV legível ANTES da conferência do checkout (a recomposição usa)
  v_ck_rec uuid;         -- B1c: checkout da reserva expirada mais recente (todas expiraram)
  v_recompostos bigint[] := '{}'::bigint[];
  v_recomp jsonb := '[]'::jsonb;
  v_recomp_falha text;
BEGIN
  -- Defesa em profundidade: o EXECUTE já é só de service_role (REVOKE da 3.1).
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'atp_confirmar_pv é exclusiva do edge (service_role)'
      USING ERRCODE = '42501';
  END IF;
  IF p_sales_order_id IS NULL THEN
    RAISE EXCEPTION 'p_sales_order_id é obrigatório' USING ERRCODE = '22023';
  END IF;
  IF p_account IS NULL OR btrim(p_account) = '' THEN
    RAISE EXCEPTION 'p_account é obrigatório' USING ERRCODE = '22023';
  END IF;
  IF p_omie_pedido_id IS NULL OR p_omie_pedido_id <= 0 THEN
    RAISE EXCEPTION 'p_omie_pedido_id inválido: %', p_omie_pedido_id USING ERRCODE = '22023';
  END IF;

  -- Itens do PV reconciliado, lidos da resposta do ConsultarPedido. Só o pool
  -- oben reserva. Qualquer item fora do formato (código não inteiro positivo,
  -- quantidade não numérica ou ≤ 0, soma fora do domínio da reserva) torna a
  -- leitura INTEIRA ilegível: ajustar metade seria fabricar reserva.
  IF v_reconciliado AND p_account = 'oben' THEN
    v_det := COALESCE(p_omie_response #> '{consulta,pedido_venda_produto,det}',
                      p_omie_response #> '{consulta,det}');
    -- CASE (não AND): jsonb_array_length/jsonb_array_elements LANÇAM sobre
    -- não-array, e um erro aqui desfaria o write-back de um PV que existe.
    v_legivel := CASE
      WHEN COALESCE(jsonb_typeof(v_det), '') <> 'array' THEN false
      WHEN jsonb_array_length(v_det) = 0 THEN false
      ELSE NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_det) e
         WHERE NOT (
           CASE WHEN COALESCE(e #>> '{produto,codigo_produto}', '') !~ '^[0-9]{1,18}$' THEN false
                WHEN jsonb_typeof(e #> '{produto,quantidade}') IS DISTINCT FROM 'number' THEN false
                ELSE (e #>> '{produto,quantidade}')::numeric > 0 END))
    END;
    IF v_legivel THEN
      -- Item que o Omie não baixa do estoque (nao_movimentar_estoque = 'S') não
      -- é reservado. PV só com esses itens ⇒ {} (o pedido não compromete estoque).
      SELECT COALESCE(jsonb_object_agg(s.sku::text, s.qtd), '{}'::jsonb),
             COALESCE(bool_and(s.sku > 0 AND s.qtd > 0 AND s.qtd <= 1000000), true)
        INTO v_pv, v_legivel
        FROM (SELECT (e #>> '{produto,codigo_produto}')::bigint AS sku,
                     sum((e #>> '{produto,quantidade}')::numeric) AS qtd
                FROM jsonb_array_elements(v_det) e
               WHERE COALESCE(e #>> '{inf_adic,nao_movimentar_estoque}', 'N') <> 'S'
               GROUP BY 1) s;
    END IF;
    IF NOT v_legivel THEN
      v_pv := NULL;
    END IF;
  END IF;

  -- O ajuste só existe sobre reserva viva do pedido, num checkout só (o índice
  -- único da reserva é por checkout; dois checkouts no mesmo pedido = estado
  -- que nenhum writer produz, e então não se ajusta nada).
  SELECT array_agg(DISTINCT r.checkout_id ORDER BY r.checkout_id)
    INTO v_cks
    FROM public.estoque_reservas r
   WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa';

  -- Serialização com reservar_estoque, na MESMA ordem global dele: checkout(s)
  -- primeiro, depois SKUs em ordem crescente, mesmo namespace. O conjunto de
  -- SKUs inclui os do PV: o ajuste pode CRIAR reserva de SKU que o pedido não
  -- tinha.
  -- B1C_RECOMPOE: o pedido não tem reserva viva, mas teve (todas expiraram) e o PV no Omie é legível. O checkout da
  -- expirada mais recente entra no prefixo de locks (checkout → SKUs), e a recomposição abaixo reserva o que o PV
  -- compromete — a prova é o próprio PV, não o carrinho.
  -- Só sobre PV VIVO: marca 'N' explícita e etapa ≠ 80 (a exclusão legada vincula PV cancelado — revisão
  -- independente, P1-1); marca ausente/ilegível = não recompõe. E só uma vez: pedido que já teve reserva FIRMADA
  -- (qualquer status — consumida/liberada pela reconciliação) não recompõe de novo (P2-1).
  IF v_pv IS NOT NULL AND v_cks IS NULL
     AND COALESCE(p_omie_response #> '{consulta,pedido_venda_produto}', p_omie_response -> 'consulta') #>> '{infoCadastro,cancelado}' = 'N'
     AND COALESCE(COALESCE(p_omie_response #> '{consulta,pedido_venda_produto}', p_omie_response -> 'consulta') #>> '{cabecalho,etapa}', '') <> '80'
     AND NOT EXISTS (SELECT 1 FROM public.estoque_reservas f
                      WHERE f.sales_order_id = p_sales_order_id AND f.omie_pedido_id IS NOT NULL) THEN
    SELECT r.checkout_id INTO v_ck_rec
      FROM public.estoque_reservas r
     WHERE r.sales_order_id = p_sales_order_id AND r.status = 'expirada' AND r.omie_pedido_id IS NULL
       AND r.pool = 'oben'
     ORDER BY r.atualizado_em DESC, r.id DESC
     LIMIT 1;
  END IF;
  FOREACH v_ck IN ARRAY COALESCE(v_cks, CASE WHEN v_ck_rec IS NOT NULL THEN ARRAY[v_ck_rec] END, '{}'::uuid[])
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('atp:checkout:' || v_ck::text, 0));
  END LOOP;
  FOR v_lock IN
    SELECT DISTINCT x.pool, x.sku
      FROM (SELECT r.pool, r.omie_codigo_produto AS sku
              FROM public.estoque_reservas r
             WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa'
            UNION
            SELECT 'oben', k::bigint
              FROM jsonb_object_keys(COALESCE(v_pv, '{}'::jsonb)) k) x
     ORDER BY x.sku, x.pool
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
  END LOOP;

  -- B1C_CANCELAMENTO (P1-3 r1 + P1-b da revisão do B1a): a chave PV_<pedido> vista CANCELADA no Omie nunca vira venda
  -- ativa por aqui — nem pela aba LEGADA (sem recibo), que não passa pelo confirmar_recibo. KEY SHARE nas tentativas
  -- da chave serializa com o registrar_cancelamento_observado (FOR UPDATE nelas) na ordem global (atp → recibo):
  -- quem chega depois enxerga o fato. Só existe fato para chave COM recibo: o legado puro não muda.
  PERFORM 1 FROM public.pedido_recibo_conta o
    WHERE o.account = p_account AND o.chave_externa = 'PV_' || p_sales_order_id::text
    ORDER BY o.id
    FOR KEY SHARE;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_cancelamento c
              WHERE c.account = p_account AND c.chave_externa = 'PV_' || p_sales_order_id::text) THEN
    RAISE EXCEPTION 'ATP_CONFIRMAR_PV_CHAVE_CANCELADA: a chave PV_% foi vista CANCELADA no Omie — o PV % nao vira venda ativa',
      p_sales_order_id, p_omie_pedido_id USING ERRCODE = '23514';
  END IF;

  -- B1B_LINHA (P2-1 da revisão do código): trava as LINHAS das reservas ativas antes da releitura. O cron de
  -- expiração não toma advisory; sem este lock ele podia expirar a vencida entre a releitura e o carimbo — o PV
  -- ficava sem reserva e SEM sinal. Com ele: o cron espera e, ao reavaliar, vê o PID e pula; se o cron chegou
  -- antes, a releitura já não vê a reserva e o 'todas_expiradas' dispara. Deadlock com o cron (ordem de linhas
  -- diferente) não pode derrubar o write-back de um PV que existe: a subtransação solta as linhas e tenta de novo.
  FOR v_tent IN 1..2 LOOP
    BEGIN
      PERFORM 1 FROM public.estoque_reservas r
        WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa'
        ORDER BY r.id
        FOR UPDATE OF r;
      EXIT;
    EXCEPTION WHEN deadlock_detected THEN
      RAISE WARNING 'atp_confirmar_pv: deadlock com o cron nas reservas do pedido % (tentativa %)', p_sales_order_id, v_tent;
    END;
  END LOOP;

  -- Releitura SOB o lock (Codex 3.3): a leitura acima foi feita antes de esperar
  -- o lock do checkout; uma substituição concorrente pode ter trocado o conjunto.
  SELECT array_agg(DISTINCT r.checkout_id ORDER BY r.checkout_id), max(r.expira_em)
    INTO v_cks_sob_lock, v_expira
    FROM public.estoque_reservas r
   WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa';
  v_pv_lido := v_pv;
  IF v_pv IS NOT NULL
     AND (v_cks_sob_lock IS DISTINCT FROM v_cks OR COALESCE(array_length(v_cks_sob_lock, 1), 0) <> 1) THEN
    v_pv := NULL;
  END IF;

  UPDATE public.sales_orders
     SET omie_pedido_id = p_omie_pedido_id,
         omie_numero_pedido = p_omie_numero_pedido,
         omie_payload = p_omie_payload,
         omie_response = p_omie_response,
         status = 'enviado'
   WHERE id = p_sales_order_id
     AND account = p_account;
  GET DIAGNOSTICS v_n_so = ROW_COUNT;
  IF v_n_so <> 1 THEN
    RAISE EXCEPTION 'write-back do PV % não casou exatamente 1 linha (id=%, account=%)',
      p_omie_pedido_id, p_sales_order_id, p_account
      USING ERRCODE = 'P0002';
  END IF;

  -- #1: a reserva passa a ser a do PV. ANTES do carimbo: a reserva criada
  -- aqui nasce sem par (o trigger write-once exige) e é carimbada abaixo.
  -- Subtransação: o ajuste pode falhar; o write-back acima NÃO.
  IF v_pv IS NOT NULL THEN
    BEGIN
      FOR v_aj IN
        SELECT COALESCE(r.sku, p.sku) AS sku, r.id, r.quantidade AS antes, p.qtd AS depois
          FROM (SELECT er.id, er.omie_codigo_produto AS sku, er.quantidade
                  FROM public.estoque_reservas er
                 WHERE er.sales_order_id = p_sales_order_id AND er.status = 'ativa'
                   AND er.pool = 'oben') r
          FULL JOIN (SELECT k::bigint AS sku, (v_pv ->> k)::numeric AS qtd
                       FROM jsonb_object_keys(v_pv) k) p ON p.sku = r.sku
         WHERE r.quantidade IS DISTINCT FROM p.qtd
         ORDER BY 1
      LOOP
        IF v_aj.id IS NULL THEN
          INSERT INTO public.estoque_reservas
            (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id,
             status, expira_em, motivo)
          VALUES
            ('oben', v_aj.sku, v_aj.depois, v_cks_sob_lock[1], p_sales_order_id,
             -- B1b: nunca nasce vencida (o max(expira_em) das ativas podia estar no passado); o carimbo a firma logo abaixo.
             'ativa', GREATEST(v_expira, clock_timestamp() + interval '30 minutes'), 'pv_divergente: item do PV no Omie sem reserva');
          v_novos := v_novos || v_aj.sku;
        ELSIF v_aj.depois IS NULL THEN
          UPDATE public.estoque_reservas
             SET status = 'liberada',
                 motivo = 'pv_divergente: SKU fora do PV no Omie',
                 atualizado_em = now()
           WHERE id = v_aj.id;
        ELSE
          UPDATE public.estoque_reservas
             SET quantidade = v_aj.depois,
                 atualizado_em = now()
           WHERE id = v_aj.id;
          IF v_aj.depois > v_aj.antes THEN
            v_novos := v_novos || v_aj.sku;
          END IF;
        END IF;
        v_ajustes := v_ajustes || jsonb_build_object(
          'sku', v_aj.sku, 'antes', COALESCE(v_aj.antes, 0), 'depois', COALESCE(v_aj.depois, 0));
      END LOOP;
    EXCEPTION WHEN OTHERS THEN
      -- desfaz SÓ o ajuste; a reserva fica a do carrinho e a falha é exposta
      v_ajustes := '[]'::jsonb;
      v_novos := '{}'::bigint[];
      v_falha := SQLSTATE || ': ' || SQLERRM;
    END;
  END IF;
  -- B1C_RECOMPOE: ainda sem nenhuma reserva viva SOB o lock (o checkout não ganhou reserva no intervalo) → reserva o
  -- que o PV legível compromete, no checkout da expirada mais recente; o carimbo abaixo a firma e a medição a confere
  -- (tipo 'recomposta'). Falha (ex.: índice único do checkout) desfaz SÓ a recomposição e volta a ser pendência.
  IF v_ck_rec IS NOT NULL AND v_cks_sob_lock IS NULL AND v_pv_lido IS NOT NULL THEN
    BEGIN
      FOR v_aj IN SELECT k::bigint AS sku, (v_pv_lido ->> k)::numeric AS qtd
                    FROM jsonb_object_keys(v_pv_lido) k ORDER BY 1
      LOOP
        INSERT INTO public.estoque_reservas
          (pool, omie_codigo_produto, quantidade, checkout_id, sales_order_id, status, expira_em, motivo)
        VALUES
          ('oben', v_aj.sku, v_aj.qtd, v_ck_rec, p_sales_order_id, 'ativa', clock_timestamp() + interval '30 minutes',
           'recomposta: reservas do pedido expiraram antes do PV no Omie');
        v_recompostos := v_recompostos || v_aj.sku;
        v_recomp := v_recomp || jsonb_build_object('sku', v_aj.sku, 'quantidade', v_aj.qtd);
      END LOOP;
    EXCEPTION WHEN OTHERS THEN
      v_recompostos := '{}'::bigint[];
      v_recomp := '[]'::jsonb;
      v_recomp_falha := SQLSTATE || ': ' || SQLERRM;
    END;
  END IF;

  -- B1B_COBERTURA (P0-3a do 2.2). Quando esta função roda, o PV JÁ EXISTE no Omie: as unidades estão comprometidas,
  -- cobertas ou não. Expirar ou recusar a reserva esconderia demanda real (o ATP voltaria a prometer o que já foi
  -- vendido). Por isso a reserva FIRMA sempre (carimbo abaixo, como antes) e a falta de cobertura vira SINAL: a
  -- reserva vencida antes do carimbo (o saldo pode ter sido prometido a outro checkout no intervalo) e a reserva
  -- criada/aumentada pelo ajuste ao PV reconciliado são medidas contra o saldo — atp_disponivel EXCLUINDO o próprio
  -- checkout (o pedido já tem PID e a reserva dele contaria como firme, provando contra si mesma), pela quantidade
  -- TOTAL. Saldo não confiável (NULL) também é sinal. Bloco próprio: medir nunca desfaz o write-back nem o ajuste.
  BEGIN
    SELECT COALESCE(jsonb_agg(jsonb_build_object('sku', m.sku, 'reserva_id', m.id, 'tipo', m.tipo,
                                                 'quantidade', m.quantidade, 'disponivel', m.disponivel)
                              ORDER BY m.sku, m.id), '[]'::jsonb)
      INTO v_sem
      FROM (SELECT r.id, r.omie_codigo_produto AS sku, r.quantidade,
                   CASE WHEN r.omie_codigo_produto = ANY (v_recompostos) THEN 'recomposta'
                        WHEN r.omie_codigo_produto = ANY (v_novos) THEN 'ajuste_ao_pv' ELSE 'vencida' END AS tipo,
                   (SELECT d.disponivel FROM private.atp_disponivel(r.pool, r.omie_codigo_produto, r.checkout_id) d) AS disponivel
              FROM public.estoque_reservas r
             WHERE r.sales_order_id = p_sales_order_id AND r.status = 'ativa' AND r.omie_pedido_id IS NULL
               AND (r.expira_em <= clock_timestamp() OR r.omie_codigo_produto = ANY (v_novos)
                    OR r.omie_codigo_produto = ANY (v_recompostos))) m
     WHERE m.disponivel IS NULL OR m.disponivel < m.quantidade;
    -- Nenhuma reserva viva, mas o pedido teve reserva do pool e todas expiraram: o PV fica sem reserva nenhuma.
    -- Não se recompõe aqui (sem checkout vivo, e recompor seria reservar sem prova); a pendência é registrada.
    -- B1c: recomposta (ou PV legível que não compromete estoque) não é pendência; recomposição que falhou é.
    IF p_account = 'oben' AND v_cks_sob_lock IS NULL
       AND NOT (v_ck_rec IS NOT NULL AND v_pv_lido IS NOT NULL AND v_recomp_falha IS NULL)
       AND EXISTS (SELECT 1 FROM public.estoque_reservas r
                    WHERE r.sales_order_id = p_sales_order_id AND r.status = 'expirada' AND r.omie_pedido_id IS NULL) THEN
      v_sem := v_sem || jsonb_build_array(CASE WHEN v_recomp_falha IS NULL THEN jsonb_build_object('tipo', 'todas_expiradas')
                                               ELSE jsonb_build_object('tipo', 'todas_expiradas', 'erro', v_recomp_falha) END);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    v_sem := jsonb_build_array(jsonb_build_object('tipo', 'medicao_falhou', 'erro', SQLSTATE || ': ' || SQLERRM));
  END;

  -- Carimba SÓ as ativas: reserva já encerrada (expirada/liberada/consumida)
  -- continua encerrada — o cálculo exige 'ativa' e a fase 3 já travou que
  -- expirada não ressuscita (assert A5). O trigger write-once barra PID trocado.
  UPDATE public.estoque_reservas r
     SET omie_pedido_id = p_omie_pedido_id,
         omie_account = p_account,
         atualizado_em = now()
   WHERE r.sales_order_id = p_sales_order_id
     AND r.status = 'ativa';
  GET DIAGNOSTICS v_n_res = ROW_COUNT;

  IF jsonb_array_length(v_ajustes) > 0 OR v_falha IS NOT NULL OR jsonb_array_length(v_sem) > 0
     OR jsonb_array_length(v_recomp) > 0 OR v_recomp_falha IS NOT NULL THEN
    -- B1b: a auditoria nunca derruba o write-back (o PV existe). checkout_id é NOT NULL: sem reserva viva, o da
    -- reserva mais recente do pedido; sem nenhuma, o próprio pedido (padrão do gate da fase 2).
    BEGIN
      v_ck_ref := COALESCE(v_cks_sob_lock[1],
                           (SELECT r.checkout_id FROM public.estoque_reservas r
                             WHERE r.sales_order_id = p_sales_order_id AND r.checkout_id IS NOT NULL
                             ORDER BY r.atualizado_em DESC, r.id LIMIT 1),
                           p_sales_order_id);
      INSERT INTO public.atp_decisoes
        (sales_order_id, checkout_id, pool, account, decisao, contexto, enforcement, atp_snapshot)
      VALUES
        (p_sales_order_id, v_ck_ref, 'oben', p_account,
         CASE WHEN v_falha IS NULL AND jsonb_array_length(v_sem) = 0 THEN 'reservado' ELSE 'verificacao_indisponivel' END,
         'reconciliacao', true,
         jsonb_build_object('reserva_ajustada', v_falha IS NULL AND jsonb_array_length(v_ajustes) > 0,
                            'omie_pedido_id', p_omie_pedido_id,
                            'ajustes', v_ajustes,
                            'ajuste_falhou', v_falha,
                            'sem_cobertura', v_sem,
                            'recomposta', v_recomp,
                            'recomposicao_falhou', v_recomp_falha));
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'atp_confirmar_pv: auditoria do PV % nao gravada (%: %)', p_omie_pedido_id, SQLSTATE, SQLERRM;
    END;
  END IF;

  RETURN jsonb_build_object('ok', true,
                            'sales_order_id', p_sales_order_id,
                            'omie_pedido_id', p_omie_pedido_id,
                            'reservas_firmadas', v_n_res,
                            'pv_itens_legiveis', v_legivel,
                            'reserva_ajustada', jsonb_array_length(v_ajustes) > 0,
                            'ajuste_falhou', v_falha,
                            'ajustes', v_ajustes,
                            'sem_cobertura', v_sem,
                            'recomposta', v_recomp,
                            'recomposicao_falhou', v_recomp_falha);
END;
$function$;

-- ═════════════════════════════════════════════════════════════
-- 7. confirmar_recibo — tentativa cancelada recusa; pré-lock do checkout da recomposição; encerramento único.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.confirmar_recibo(p_recibo_id uuid, p_despacho_id uuid, p_erp_id bigint, p_erp_numero text, p_valor_observado numeric, p_linhas_erp jsonb, p_prova jsonb, p_desfecho text, p_omie_payload jsonb DEFAULT NULL::jsonb, p_omie_response jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_acc text;
  v_so uuid;
  v_ras uuid;
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_lock record;
  v_det jsonb;
  v_pid_local bigint;
  v_numero text;
  v_wb jsonb;
  v_sem_ledger jsonb;
  v_n integer;
  v_can_erp jsonb;
  v_estado text;
  v_valor numeric(14,2);
  v_leitura_id uuid;
  v_lei public.pedido_recibo_leitura%ROWTYPE;
  v_cancelado bigint;
  v_versao timestamptz;
  v_payload_local jsonb;
  v_resp_local jsonb;
  v_payload jsonb;
  v_resp jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_recibo_id IS NULL OR p_despacho_id IS NULL OR p_erp_id IS NULL OR p_erp_id <= 0
     OR p_desfecho IS NULL OR p_desfecho NOT IN ('criado', 'duplicidade')
     OR p_prova IS NULL OR jsonb_typeof(p_prova) <> 'object' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: recibo, despacho, erp_id>0, desfecho criado|duplicidade e prova obrigatorios'
      USING ERRCODE = '22023';
  END IF;
  IF p_valor_observado IS NOT NULL AND (p_valor_observado = 'NaN'::numeric OR p_valor_observado < 0
                                        OR p_valor_observado >= 1000000000) THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: valor observado fora da faixa' USING ERRCODE = '22023';
  END IF;
  IF p_valor_observado IS NOT NULL AND round(p_valor_observado, 2) <> p_valor_observado THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: valor observado com fracao de centavo' USING ERRCODE = '22023';
  END IF;
  v_valor := p_valor_observado;

  SELECT account, sales_order_id, rascunho_id INTO v_acc, v_so, v_ras FROM public.pedido_recibo_conta WHERE id = p_recibo_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_AUSENTE: %', p_recibo_id USING ERRCODE = 'P0002';
  END IF;
  -- B1A_LEITURA: no PV, a leitura do ERP tem de ter sido registrada ANTES do HTTP (iniciar_leitura_recibo).
  IF v_acc IN ('oben', 'colacor') THEN
    IF COALESCE(p_prova->>'leitura_id', '') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_ARGS: prova.leitura_id obrigatoria no PV (leitura registrada antes da consulta)'
        USING ERRCODE = '22023';
    END IF;
    v_leitura_id := (p_prova->>'leitura_id')::uuid;
  END IF;
  -- O advisory do RASCUNHO vem primeiro (o mesmo do preparar_envio): duas contas confirmando juntas se serializam, e o
  -- encerramento lá embaixo enxerga a confirmação da outra (senão as duas veem a outra pendente e o rascunho vendido
  -- fica 'aberto' — a próxima abertura o adotaria).
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || v_ras::text, 0));

  IF v_so IS NOT NULL THEN
    -- Pré-lock na ordem do ATP, com um SUPERCONJUNTO do que atp_confirmar_pv vai travar: assim todo lock que ela
    -- pedir já é nosso (reentrante) e a ordem global checkout → SKUs ordenados se mantém.
    -- O checkout do PRÓPRIO pedido entra mesmo sem reserva viva: uma 1ª reserva que nasça no meio faria o ATP
    -- interno pedir o checkout já segurando um SKU (deadlock com quem reserva: checkout → SKU).
    FOR v_lock IN SELECT x.checkout_id FROM (
                    SELECT r.checkout_id FROM public.estoque_reservas r
                     WHERE r.sales_order_id = v_so AND r.status = 'ativa'
                    UNION
                    SELECT so.checkout_id FROM public.sales_orders so WHERE so.id = v_so AND so.checkout_id IS NOT NULL
                    UNION
                    -- B1C_PRELOCK: o checkout de onde a recomposição (todas expiraram) reserva.
                    SELECT r.checkout_id FROM public.estoque_reservas r
                     WHERE r.sales_order_id = v_so AND r.status = 'expirada' AND r.omie_pedido_id IS NULL) x
                   ORDER BY 1 LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('atp:checkout:' || v_lock.checkout_id::text, 0));
    END LOOP;
    v_det := COALESCE(p_omie_response #> '{consulta,pedido_venda_produto,det}', p_omie_response #> '{consulta,det}');
    FOR v_lock IN
      SELECT DISTINCT x.pool, x.sku
        FROM (SELECT r.pool, r.omie_codigo_produto AS sku FROM public.estoque_reservas r
               WHERE r.sales_order_id = v_so AND r.status = 'ativa'
              UNION
              SELECT 'oben', (e #>> '{produto,codigo_produto}')::bigint
                FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_det) = 'array' THEN v_det ELSE '[]'::jsonb END) e
               WHERE COALESCE(e #>> '{produto,codigo_produto}', '') ~ '^[0-9]{1,18}$') x
       ORDER BY x.sku, x.pool
    LOOP
      PERFORM pg_advisory_xact_lock(hashtextextended('atp:sku:' || v_lock.pool || ':' || v_lock.sku::text, 0));
    END LOOP;
  END IF;
  -- OS: a reserva antes do recibo (a mesma ordem do preparar_envio e do registrar_despacho).
  IF v_acc = 'afiacao' THEN
    PERFORM 1 FROM public.afiacao_os_envio e JOIN public.pedido_recibo_conta o ON o.os_order_id = e.order_id
     WHERE o.id = p_recibo_id FOR UPDATE OF e;
  END IF;

  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = p_recibo_id FOR UPDATE;
  IF NOT EXISTS (SELECT 1 FROM public.pedido_recibo_despacho d WHERE d.id = p_despacho_id AND d.recibo_id = p_recibo_id) THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_DESPACHO: despacho % nao e desta tentativa', p_despacho_id USING ERRCODE = '22023';
  END IF;
  IF v_o.estado = 'sem_efeito' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_SEM_EFEITO: tentativa ja provada sem efeito' USING ERRCODE = '23514';
  END IF;
  IF v_o.estado = 'cancelado_no_erp' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO: tentativa encerrada como cancelada no Omie (PV %) — nada confirmado', v_o.erp_id
      USING ERRCODE = '23514';
  END IF;
  IF v_o.estado = 'aberta' THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_SEM_DESPACHO: tentativa nunca despachada' USING ERRCODE = '23514';
  END IF;
  IF v_o.erp_id IS NOT NULL AND v_o.erp_id <> p_erp_id THEN
    RAISE EXCEPTION 'CONFIRMAR_RECIBO_PID_TARDIO: tentativa ja vinculada ao documento %, nao a %', v_o.erp_id, p_erp_id
      USING ERRCODE = '23514';
  END IF;
  -- Número comercial já gravado do MESMO documento vence a chave (duas abas: a 2ª leu o recibo antes do número).
  v_numero := CASE WHEN v_o.erp_numero IS NOT NULL AND v_o.erp_numero <> v_o.chave_externa AND v_o.erp_id = p_erp_id
                        AND (p_erp_numero IS NULL OR p_erp_numero = v_o.chave_externa)
                   THEN v_o.erp_numero ELSE p_erp_numero END;
  IF v_o.estado IN ('confirmada', 'divergente') THEN
    -- Resposta perdida + reenvio: devolve o que já está gravado (o mesmo documento).
    UPDATE public.pedido_recibo_despacho SET concluido_em = clock_timestamp(), desfecho = p_desfecho
     WHERE id = p_despacho_id AND concluido_em IS NULL;
    UPDATE public.pedido_recibo_leitura SET concluida_em = clock_timestamp(), desfecho = 'usada'
     WHERE id = v_leitura_id AND recibo_id = p_recibo_id AND concluida_em IS NULL;
    RETURN jsonb_build_object('ok', true, 'estado', v_o.estado, 'erp_id', v_o.erp_id, 'erp_numero', v_o.erp_numero,
                              'valor_observado', v_o.valor_observado, 'total_enviado', v_o.total_enviado,
                              'ja_resolvida', true,
                              -- B1B_AVISO: a pendência de estoque da 1ª confirmação volta no replay (a resposta se
                              -- perdeu). Fonte = ledger atp_decisoes (escritor único: atp_confirmar_pv), nunca a prova.
                              'write_back', (SELECT jsonb_build_object('ajuste_falhou', d.atp_snapshot -> 'ajuste_falhou',
                                                                      'sem_cobertura', d.atp_snapshot -> 'sem_cobertura')
                                               FROM public.atp_decisoes d
                                              WHERE v_o.sales_order_id IS NOT NULL AND d.sales_order_id = v_o.sales_order_id
                                                AND d.atp_snapshot ->> 'omie_pedido_id' = v_o.erp_id::text
                                              ORDER BY d.created_at DESC, d.id DESC LIMIT 1));
  END IF;

  -- Vínculo/ATP na MESMA transação.
  IF v_o.account IN ('oben', 'colacor') THEN
    -- B1A_LEITURA (sob o lock do recibo, ANTES do ATP): a leitura é desta chave, está aberta e é recente.
    SELECT * INTO v_lei FROM public.pedido_recibo_leitura l WHERE l.id = v_leitura_id;
    IF NOT FOUND OR v_lei.account <> v_o.account OR v_lei.chave_externa <> v_o.chave_externa THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_LEITURA: leitura % nao registrada para esta chave', v_leitura_id
        USING ERRCODE = '23514';
    END IF;
    IF v_lei.concluida_em IS NOT NULL THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_LEITURA: leitura % ja encerrada (%) — consulte de novo', v_leitura_id, v_lei.desfecho
        USING ERRCODE = '23514';
    END IF;
    IF v_lei.iniciada_em < clock_timestamp() - interval '10 minutes' THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_LEITURA: leitura % vencida (iniciada em %) — consulte de novo', v_leitura_id, v_lei.iniciada_em
        USING ERRCODE = '23514';
    END IF;
    -- Cancelamento observado (por qualquer aba, tentativa ou caminho) desta chave: nunca venda ativa.
    SELECT c.erp_id INTO v_cancelado FROM public.pedido_recibo_cancelamento c
     WHERE c.account = v_o.account AND c.chave_externa = v_o.chave_externa;
    IF FOUND THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_CANCELADO: a chave % foi vista CANCELADA no Omie (PV %) — nada confirmado', v_o.chave_externa, v_cancelado
        USING ERRCODE = '23514';
    END IF;
    -- Outra leitura ainda não concluída que pode ser MAIS NOVA que esta (começou depois, ou antes mas dentro da vida
    -- de uma invocação): ela pode ter visto o cancelamento sem conseguir gravá-lo. Esta leitura não vale; consulte de novo.
    IF EXISTS (SELECT 1 FROM public.pedido_recibo_leitura l
                WHERE l.account = v_o.account AND l.chave_externa = v_o.chave_externa AND l.id <> v_lei.id
                  AND l.concluida_em IS NULL AND l.iniciada_em > v_lei.iniciada_em - interval '10 minutes') THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_LEITURA_CONCORRENTE: outra leitura desta chave esta em aberto — consulte de novo em instantes'
        USING ERRCODE = '23514';
    END IF;

    -- O advisory do gêmeo ANTES do lock da linha (Codex r1 do código, P1-2): o write-back do ATP dispara o trigger
    -- do gêmeo (trg_sales_orders_gemeo_app), que pede este advisory; o importador o pega primeiro e depois atualiza a
    -- MESMA linha. Linha → advisory aqui e advisory → linha lá fechavam um 40P01. Reentrante para o trigger.
    PERFORM pg_advisory_xact_lock(hashtextextended('sales_orders.gemeo:' || v_o.account || ':' || p_erp_id, 0));
    SELECT so.omie_pedido_id, so.updated_at, so.omie_payload, so.omie_response
      INTO v_pid_local, v_versao, v_payload_local, v_resp_local
      FROM public.sales_orders so WHERE so.id = v_o.sales_order_id FOR UPDATE;
    IF v_pid_local IS NOT NULL AND v_pid_local <> p_erp_id THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_PID_TARDIO: o pedido local ja aponta para o PV %, nao %', v_pid_local, p_erp_id
        USING ERRCODE = '23514';
    END IF;
    -- Sob o lock de sales_orders (o mesmo da reivindicação da edição): o pedido local não mudou desde a leitura e
    -- nenhuma edição está reservada, em voo ou divergente.
    IF v_versao IS DISTINCT FROM v_lei.so_versao THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_PEDIDO_ALTERADO: o pedido local mudou depois da leitura do Omie — consulte de novo'
        USING ERRCODE = '23514';
    END IF;
    IF EXISTS (SELECT 1 FROM public.pedido_edicao_omie_tentativa t
                WHERE (t.sales_order_id = v_o.sales_order_id OR (t.account = v_o.account AND t.omie_pedido_id = p_erp_id))
                  AND public.pedido_edicao_omie_situacao(t.reivindicada_em, t.despachada_em, t.desfecho)
                      IN ('reservada', 'em_voo', 'divergente')) THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_EDICAO_EM_CURSO: ha edicao do PV % reservada, em voo ou divergente — nada confirmado', p_erp_id
        USING ERRCODE = '23514';
    END IF;
    -- PID já gravado por uma aba legada (recuperação do 'aberta', Codex r1 do código, P1-1): o payload que ELA
    -- enviou é a âncora de cliente da edição — não troca pelo consultado; a origem dele segue a da linha.
    IF v_pid_local IS NOT NULL AND v_payload_local IS NOT NULL THEN
      v_payload := v_payload_local;
      v_resp := COALESCE(p_omie_response, '{}'::jsonb) || jsonb_build_object('payload_origem',
                  CASE WHEN COALESCE(v_resp_local->>'reconciled', '') <> 'true'
                         OR v_resp_local->>'payload_origem' IS NOT DISTINCT FROM 'enviado'
                       THEN 'enviado' ELSE 'consulta' END);
    ELSE
      v_payload := p_omie_payload;
      v_resp := p_omie_response;
    END IF;
    v_wb := public.atp_confirmar_pv(v_o.sales_order_id, v_o.account, p_erp_id, v_numero,
                                    v_payload, v_resp);   -- P0002 se não casar 1 linha
    -- B1B_RECONF (P2-2 da revisão): na reconfirmação (recibo que ficou 'despachada', sem replay) a reserva já está
    -- firmada e não é medida de novo; a pendência registrada na 1ª vez volta do ledger (mesmo pedido, mesmo PID).
    IF COALESCE(jsonb_array_length(CASE WHEN jsonb_typeof(v_wb -> 'sem_cobertura') = 'array'
                                        THEN v_wb -> 'sem_cobertura' END), 0) = 0 THEN
      SELECT d.atp_snapshot -> 'sem_cobertura' INTO v_sem_ledger
        FROM public.atp_decisoes d
       WHERE d.sales_order_id = v_o.sales_order_id
         AND d.atp_snapshot ->> 'omie_pedido_id' = p_erp_id::text
         AND jsonb_typeof(d.atp_snapshot -> 'sem_cobertura') = 'array'
         AND jsonb_array_length(d.atp_snapshot -> 'sem_cobertura') > 0
       ORDER BY d.created_at DESC, d.id DESC
       LIMIT 1;
      IF v_sem_ledger IS NOT NULL THEN
        v_wb := v_wb || jsonb_build_object('sem_cobertura', v_sem_ledger, 'sem_cobertura_do_ledger', true);
      END IF;
    END IF;
  ELSE
    UPDATE public.afiacao_os_envio
       SET omie_codigo_os = p_erp_id, omie_numero_os = v_numero,
           desfecho = CASE p_desfecho WHEN 'criado' THEN 'incluida' ELSE 'reconciliada' END,
           confirmado_em = now()
     WHERE order_id = v_o.os_order_id AND chave_integracao = v_o.chave_externa AND omie_codigo_os IS NULL;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n = 0 AND NOT EXISTS (SELECT 1 FROM public.afiacao_os_envio e
                                WHERE e.order_id = v_o.os_order_id AND e.chave_integracao = v_o.chave_externa
                                  AND e.omie_codigo_os = p_erp_id) THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_VINCULO_OS: reserva da OS ausente ou vinculada a outra OS'
        USING ERRCODE = 'P0002';
    END IF;
    v_wb := jsonb_build_object('ok', true, 'os_vinculada', v_n = 1);
  END IF;

  -- Veredito sobre o que o ERP TEM.
  IF p_linhas_erp IS NULL OR v_valor IS NULL THEN
    v_estado := 'despachada';                 -- erp_id conhecido, leitura inconclusiva: PENDENTE
  ELSE
    BEGIN
      v_can_erp := private.recibo_linhas_canonicas(v_o.account, p_linhas_erp);
    EXCEPTION WHEN invalid_parameter_value THEN
      -- Linha do ERP que nem cabe na gramática do recibo (ex.: unitário 0 num PV) não é a do recibo: diverge.
      -- Não lança: lançar desfaria o write-back de um documento que EXISTE.
      v_can_erp := NULL;
    END;
    IF v_can_erp IS NULL
       OR private.recibo_chaves(v_can_erp, v_o.total_completo) IS DISTINCT FROM private.recibo_chaves(v_o.linhas, v_o.total_completo) THEN
      v_estado := 'divergente';
    ELSIF v_o.total_completo AND v_valor = v_o.total_enviado THEN
      v_estado := 'confirmada';
    ELSIF v_o.total_completo THEN
      v_estado := 'divergente';               -- mesmas linhas, outro valor no ERP
    ELSE
      v_estado := 'despachada';               -- "a orçar": o valor ainda não é o do recibo — nunca confirmada
    END IF;
  END IF;

  UPDATE public.pedido_recibo_conta
     SET estado = v_estado,
         erp_id = p_erp_id,
         erp_numero = v_numero,
         valor_observado = v_valor,
         prova = p_prova || jsonb_build_object('linhas_erp', COALESCE(v_can_erp, p_linhas_erp), 'desfecho', p_desfecho),
         resolvida_por = CASE WHEN v_estado = 'despachada' THEN NULL ELSE 'edge' END,
         confirmada_em = CASE WHEN v_estado = 'confirmada' THEN clock_timestamp() END,
         versao = versao + 1
   WHERE id = p_recibo_id;

  UPDATE public.pedido_recibo_despacho SET concluido_em = clock_timestamp(), desfecho = p_desfecho
   WHERE id = p_despacho_id AND concluido_em IS NULL;
  UPDATE public.pedido_recibo_leitura SET concluida_em = clock_timestamp(), desfecho = 'usada'
   WHERE id = v_leitura_id AND concluida_em IS NULL;

  -- Reimpressão/listagem leem sales_orders: o total passa a ser o OBSERVADO no ERP — na confirmada (= recibo) e na
  -- divergente com leitura válida (o vínculo foi gravado pelo ATP; o local não pode seguir com o valor antigo).
  -- B1B_TOTAL (P0-3c): também na 'despachada' (linhas inconclusivas, "a orçar"), porque a identidade do documento já
  -- foi validada acima — mas aí só valor POSITIVO: uma resposta truncada com total 0 não é o total (ausente ≠ zero).
  IF v_valor IS NOT NULL AND v_o.sales_order_id IS NOT NULL
     AND (v_estado IN ('confirmada', 'divergente') OR v_valor > 0) THEN
    UPDATE public.sales_orders SET total = v_valor WHERE id = v_o.sales_order_id AND account = v_o.account;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'CONFIRMAR_RECIBO_TOTAL: valor observado nao casou 1 linha de sales_orders' USING ERRCODE = 'P0002';
    END IF;
  END IF;

  -- B1C_ENCERRA: o rascunho sai de 'aberto' quando nenhuma conta pretendida pode mais avançar (confirmada,
  -- divergente ou cancelada) — antes a divergente o deixava aberto para sempre (e adotável). Ele não some.
  PERFORM private.recibo_encerrar_rascunho(v_o.rascunho_id);

  RETURN jsonb_build_object('ok', true, 'estado', v_estado, 'erp_id', p_erp_id, 'erp_numero', v_numero,
                            'valor_observado', v_valor, 'total_enviado', v_o.total_enviado,
                            'total_completo', v_o.total_completo, 'ja_resolvida', false, 'write_back', v_wb);
END;
$function$;

-- ═════════════════════════════════════════════════════════════
-- 7b. preparar_envio (texto da prod/PR-A) — ocupante cancelado decide 'ja_cancelado' (revisão independente, P1-2).
--     Antes devolvia 'reenviar_mesma'/'enviar', e o despacho morria em REGISTRAR_DESPACHO_TERMINAL sem explicação.
-- ═════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.preparar_envio(
  p_rascunho_id uuid,
  p_account text,
  p_contas text[],
  p_linhas jsonb,
  p_sales_order_id uuid DEFAULT NULL,
  p_condicoes jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_service boolean := auth.role() IS NOT DISTINCT FROM 'service_role';
  v_r public.pedido_rascunho%ROWTYPE;
  v_o public.pedido_recibo_conta%ROWTYPE;
  v_contas text[];
  v_can jsonb;
  v_marca text;
  v_tot numeric;
  v_cli bigint;
  v_cli_r bigint;
  v_cli_res bigint;
  v_chave text;
  v_os uuid;
  v_seq integer;
  v_id uuid;
  v_ndesp integer;
  v_decisao text;
BEGIN
  IF NOT v_service AND NOT private.cap_pedido_escrever(auth.uid()) THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ACESSO: requer quem escreve pedido' USING ERRCODE = '42501';
  END IF;
  IF NOT private.recibo_por_conta_habilitado() THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_DESLIGADO: recibo por conta ainda nao habilitado (PR-B do 2.2)' USING ERRCODE = '55000';
  END IF;
  IF p_rascunho_id IS NULL OR p_account IS NULL OR p_account NOT IN ('oben', 'colacor', 'afiacao') THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: rascunho e conta (oben|colacor|afiacao) obrigatorios' USING ERRCODE = '22023';
  END IF;
  SELECT array_agg(DISTINCT c ORDER BY c) INTO v_contas FROM unnest(p_contas) c;
  IF v_contas IS NULL OR NOT (v_contas <@ ARRAY['oben', 'colacor', 'afiacao']::text[])
     OR cardinality(v_contas) <> cardinality(p_contas) OR NOT (p_account = ANY (v_contas)) THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: contas pretendidas invalidas ou sem a conta enviada' USING ERRCODE = '22023';
  END IF;
  IF p_condicoes IS NULL OR jsonb_typeof(p_condicoes) <> 'object' THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ARGS: condicoes precisa ser objeto' USING ERRCODE = '22023';
  END IF;
  v_can := private.recibo_linhas_canonicas(p_account, p_linhas);   -- 22023 em linha inválida
  v_marca := private.recibo_marca(v_can, p_condicoes);
  v_tot := private.recibo_total(v_can);

  -- 1º lock: o advisory do rascunho (serializa preparar_envio do mesmo rascunho entre abas).
  PERFORM pg_advisory_xact_lock(hashtextextended('rascunho:' || p_rascunho_id::text, 0));
  SELECT * INTO v_r FROM public.pedido_rascunho WHERE id = p_rascunho_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_RASCUNHO_AUSENTE: %', p_rascunho_id USING ERRCODE = 'P0002';
  END IF;
  IF NOT v_service AND v_r.vendedor_id <> auth.uid() THEN
    RAISE EXCEPTION 'PREPARAR_ENVIO_ACESSO: rascunho de outro vendedor' USING ERRCODE = '42501';
  END IF;

  -- Cliente da conta pelo vínculo CANÔNICO do titular (Afiação = colacor_sc). Sem vínculo positivo = indeterminado.
  SELECT m.omie_codigo_cliente INTO v_cli
    FROM public.omie_customer_account_map m
   WHERE m.user_id = v_r.titular_user_id
     AND m.account = CASE p_account WHEN 'afiacao' THEN 'colacor_sc' ELSE p_account END;
  IF v_cli IS NULL OR v_cli <= 0 THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'sem_vinculo_cliente', 'account', p_account);
  END IF;
  v_cli_r := CASE p_account WHEN 'oben' THEN v_r.cliente_oben WHEN 'colacor' THEN v_r.cliente_colacor
                            ELSE v_r.cliente_colacor_sc END;
  IF v_cli_r IS NOT NULL AND v_cli_r <> v_cli THEN
    RETURN jsonb_build_object('decisao', 'conflito_cliente', 'motivo', 'cliente_da_conta_mudou', 'account', p_account);
  END IF;
  IF v_r.contas_pretendidas IS NOT NULL AND v_r.contas_pretendidas IS DISTINCT FROM v_contas THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'contas_mudaram', 'account', p_account);
  END IF;

  -- Vínculo do documento: PV pela linha de sales_orders DESTE rascunho e conta; OS pelo próprio rascunho.
  IF p_account IN ('oben', 'colacor') THEN
    IF p_sales_order_id IS NULL OR NOT EXISTS (
         SELECT 1 FROM public.sales_orders so
          WHERE so.id = p_sales_order_id AND so.checkout_id = p_rascunho_id AND so.account = p_account
            AND so.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'PREPARAR_ENVIO_VINCULO: pedido % nao e deste rascunho e conta', p_sales_order_id
        USING ERRCODE = '22023';
    END IF;
    v_chave := 'PV_' || p_sales_order_id::text;
  ELSE
    IF p_sales_order_id IS NOT NULL THEN
      RAISE EXCEPTION 'PREPARAR_ENVIO_VINCULO: OS nao leva sales_order' USING ERRCODE = '22023';
    END IF;
    v_os := p_rascunho_id;
    -- Cria ou ADOTA a reserva na MESMA transação que congela o recibo: só ler deixaria o legado inserir a v1 entre o
    -- preparo e o despacho, e o recibo nasceria com uma chave que o despacho recusa. Reserva v1 já gravada mantém a
    -- chave original (não se troca chave com possibilidade de efeito).
    INSERT INTO public.afiacao_os_envio (order_id, chave_integracao, assinatura, omie_codigo_cliente)
      VALUES (v_os, private.recibo_chave_os_v2(v_os), 'recibo:preparo', v_cli)
      ON CONFLICT (order_id) DO NOTHING;
    SELECT e.chave_integracao, e.omie_codigo_cliente INTO v_chave, v_cli_res
      FROM public.afiacao_os_envio e WHERE e.order_id = v_os FOR UPDATE;
    IF v_cli_res IS DISTINCT FROM v_cli THEN
      RETURN jsonb_build_object('decisao', 'conflito_cliente', 'motivo', 'reserva_os_de_outro_cliente', 'account', p_account);
    END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM public.pedido_recibo_conta o
              WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account
                AND (o.chave_externa <> v_chave OR o.sales_order_id IS DISTINCT FROM p_sales_order_id)) THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'vinculo_mudou', 'account', p_account);
  END IF;

  -- Ocupante (sob lock de linha).
  SELECT * INTO v_o FROM public.pedido_recibo_conta o
   WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account AND o.estado <> 'sem_efeito'
   FOR UPDATE;
  IF FOUND THEN
    SELECT count(*) INTO v_ndesp FROM public.pedido_recibo_despacho d WHERE d.recibo_id = v_o.id;
    v_decisao := CASE
      -- B1C_PREPARO: a tentativa cancelada no Omie ocupa a conta para sempre (chave fixa): nunca 'enviar' sobre ela.
      WHEN v_o.estado = 'cancelado_no_erp' THEN 'ja_cancelado'
      WHEN v_o.estado = 'confirmada' AND v_o.marca = v_marca THEN 'ja_enviado'
      WHEN v_o.estado IN ('confirmada', 'divergente') THEN 'ja_enviado_diverge'
      WHEN v_o.marca <> v_marca THEN 'resolver_antes'
      WHEN v_ndesp = 0 THEN 'enviar'
      ELSE 'reenviar_mesma' END;
    RETURN jsonb_build_object(
      'decisao', v_decisao, 'account', p_account, 'recibo_id', v_o.id, 'seq', v_o.seq, 'estado', v_o.estado,
      'versao', v_o.versao, 'chave_externa', v_o.chave_externa, 'marca', v_o.marca, 'total_enviado', v_o.total_enviado,
      'total_completo', v_o.total_completo, 'erp_numero', v_o.erp_numero, 'valor_observado', v_o.valor_observado,
      'despachos', v_ndesp);
  END IF;

  IF v_r.estado <> 'aberto' THEN
    RETURN jsonb_build_object('decisao', 'indeterminado', 'motivo', 'rascunho_' || v_r.estado, 'account', p_account);
  END IF;

  -- 1ª tentativa desta conta (ou nova depois de sem_efeito provado): grava cliente e contas, congela a tentativa.
  UPDATE public.pedido_rascunho
     SET cliente_oben = CASE WHEN p_account = 'oben' THEN COALESCE(cliente_oben, v_cli) ELSE cliente_oben END,
         cliente_colacor = CASE WHEN p_account = 'colacor' THEN COALESCE(cliente_colacor, v_cli) ELSE cliente_colacor END,
         cliente_colacor_sc = CASE WHEN p_account = 'afiacao' THEN COALESCE(cliente_colacor_sc, v_cli) ELSE cliente_colacor_sc END,
         contas_pretendidas = COALESCE(contas_pretendidas, v_contas)
   WHERE id = p_rascunho_id;
  SELECT COALESCE(max(o.seq), 0) + 1 INTO v_seq
    FROM public.pedido_recibo_conta o WHERE o.rascunho_id = p_rascunho_id AND o.account = p_account;
  INSERT INTO public.pedido_recibo_conta
    (rascunho_id, account, seq, chave_externa, sales_order_id, os_order_id, cliente_conta, linhas, condicoes, marca,
     total_enviado, total_completo)
  VALUES
    (p_rascunho_id, p_account, v_seq, v_chave, p_sales_order_id, v_os, v_cli, v_can, p_condicoes, v_marca,
     v_tot, v_tot IS NOT NULL)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object(
    'decisao', 'enviar', 'account', p_account, 'recibo_id', v_id, 'seq', v_seq, 'estado', 'aberta', 'versao', 1,
    'chave_externa', v_chave, 'marca', v_marca, 'total_enviado', v_tot, 'total_completo', v_tot IS NOT NULL,
    'despachos', 0);
END;
$$;

-- ═════════════════════════════════════════════════════════════
-- 8. ACL: helpers só do dono (o default ACL da prod dá EXECUTE a sandbox_exec* em função nova — revoga por
--    grantee). REPLACE preserva o ACL das existentes; a PÓS confere.
-- ═════════════════════════════════════════════════════════════
DO $acl$
DECLARE
  f regprocedure;
  g regrole;
BEGIN
  FOREACH f IN ARRAY ARRAY['private.recibo_marcar_cancelado(uuid,text)', 'private.recibo_encerrar_rascunho(uuid)']::regprocedure[] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    FOR g IN SELECT DISTINCT a.grantee::regrole FROM pg_proc p, aclexplode(p.proacl) a
              WHERE p.oid = f AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);
    END LOOP;
  END LOOP;
END
$acl$;

-- ═════════════════════════════════════════════════════════════
-- 9. Postcondição.
-- ═════════════════════════════════════════════════════════════
DO $post$
DECLARE
  v record;
  v_oid regprocedure;
BEGIN
  FOR v IN SELECT * FROM (VALUES
      ('public.atp_confirmar_pv(uuid,text,bigint,text,jsonb,jsonb)', 'search_path=public', true,
       ARRAY['B1C_RECOMPOE', 'B1C_CANCELAMENTO', 'ATP_CONFIRMAR_PV_CHAVE_CANCELADA', 'B1B_COBERTURA', 'B1B_LINHA']),
      ('public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)', 'search_path=public, pg_temp', true,
       ARRAY['B1C_ENCERRA', 'B1C_PRELOCK', 'B1B_TOTAL', 'B1B_RECONF', 'B1A_LEITURA', 'CONFIRMAR_RECIBO_CANCELADO']),
      ('public.registrar_cancelamento_observado(text,text,bigint,jsonb,uuid)', 'search_path=public, pg_temp', true,
       ARRAY['B1C_TRANSICAO', 'CANCELAMENTO_OBSERVADO_IDENTIDADE']),
      ('public.resolver_recibo(uuid,integer,integer,text)', 'search_path=public, pg_temp', true,
       ARRAY['B1C_RESOLVER', 'leitura_em_aberto']),
      ('private.pedido_recibo_conta_guarda()', 'search_path=public, pg_temp', false, ARRAY['B1C_CANCELADO', 'RECIBO_TERMINAL']),
      ('private.edicao_omie_respeita_recibo()', 'search_path=public, pg_temp', false, ARRAY['B1C_DIVERGENTE', 'EDICAO_RECIBO_CANCELADO']),
      ('private.recibo_marcar_cancelado(uuid,text)', 'search_path=public, pg_temp', false, ARRAY['cancelado_no_erp']),
      ('private.recibo_encerrar_rascunho(uuid)', 'search_path=public, pg_temp', false, ARRAY['descartado'])) t(f, cfg, servico, marcas)
  LOOP
    v_oid := to_regprocedure(v.f);
    IF v_oid IS NULL THEN
      RAISE EXCEPTION 'B1C POS: % ausente', v.f;
    END IF;
    IF NOT (SELECT prosecdef AND array_to_string(proconfig, ',') = v.cfg FROM pg_proc WHERE oid = v_oid) THEN
      RAISE EXCEPTION 'B1C POS: % perdeu SECURITY DEFINER ou o search_path (%)', v.f, v.cfg;
    END IF;
    IF EXISTS (SELECT 1 FROM unnest(v.marcas) m WHERE position(m in (SELECT prosrc FROM pg_proc WHERE oid = v_oid)) = 0) THEN
      RAISE EXCEPTION 'B1C POS: % sem as marcas do B1c', v.f;
    END IF;
    IF has_function_privilege('anon', v_oid, 'EXECUTE') OR has_function_privilege('authenticated', v_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'B1C POS: % executavel por anon/authenticated', v.f;
    END IF;
    IF has_function_privilege('service_role', v_oid, 'EXECUTE') IS DISTINCT FROM v.servico THEN
      RAISE EXCEPTION 'B1C POS: % EXECUTE da service_role <> % (a edge quebraria ou o helper vazou)', v.f, v.servico;
    END IF;
  END LOOP;
  -- preparar_envio: o front (authenticated) executa; anon não.
  v_oid := to_regprocedure('public.preparar_envio(uuid,text,text[],jsonb,uuid,jsonb)');
  IF position('B1C_PREPARO' in (SELECT prosrc FROM pg_proc WHERE oid = v_oid)) = 0
     OR NOT (SELECT prosecdef AND array_to_string(proconfig, ',') = 'search_path=public, pg_temp' FROM pg_proc WHERE oid = v_oid)
     OR has_function_privilege('anon', v_oid, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'B1C POS: preparar_envio sem a marca, o SECURITY DEFINER/search_path ou o ACL do PR-A';
  END IF;
  -- Os helpers só têm EXECUTE do dono: o dono deles tem de ser o das funções que os chamam (senão permission denied
  -- em runtime — revisão independente, P2-6).
  IF EXISTS (SELECT 1 FROM pg_proc h
              WHERE h.oid IN ('private.recibo_marcar_cancelado(uuid,text)'::regprocedure, 'private.recibo_encerrar_rascunho(uuid)'::regprocedure)
                AND h.proowner IS DISTINCT FROM (SELECT p.proowner FROM pg_proc p
                                                  WHERE p.oid = 'public.registrar_cancelamento_observado(text,text,bigint,jsonb,uuid)'::regprocedure))
     OR (SELECT count(DISTINCT p.proowner) FROM pg_proc p
          WHERE p.oid IN ('public.registrar_cancelamento_observado(text,text,bigint,jsonb,uuid)'::regprocedure,
                          'public.resolver_recibo(uuid,integer,integer,text)'::regprocedure,
                          'public.confirmar_recibo(uuid,uuid,bigint,text,numeric,jsonb,jsonb,text,jsonb,jsonb)'::regprocedure)) <> 1 THEN
    RAISE EXCEPTION 'B1C POS: dono dos helpers difere do dono das funcoes que os chamam';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.pedido_recibo_conta'::regclass
                  AND conname = 'pedido_recibo_conta_estado_check'
                  AND pg_get_constraintdef(oid) LIKE '%cancelado_no_erp%') THEN
    RAISE EXCEPTION 'B1C POS: CHECK de estado sem cancelado_no_erp';
  END IF;
END
$post$;
