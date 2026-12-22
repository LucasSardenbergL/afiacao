-- ============================================================
-- Recebimento Fase 1 · PR 1.5-C2b-i — coordenação da escrita (época, intenção com prova, decisão do
-- Concluir, retomada, trégua no banco, premissa fiscal, RLS do ledger)
-- Histórico: docs/historico/recebimento-1-5-c2b-i-coordenacao.md
-- Desenho: notas da sessão (c2b-i-desenho-v3.md). Money-path (estoque/fiscal): o erro caro é a 2ª
-- entrada de estoque (2º ConcluirRecebimento) ou uma escrita com quantidade que o app não provou.
--
--   1. Época (fencing token): `nfe_recebimentos.efetivacao_epoca` sobe na MESMA instrução que reserva o
--      lock (`reservar_efetivacao_nfe`; o claim legado também sobe). Toda RPC que escreve exige lock E
--      época; a guarda `trg_nfe_efetivacao_controle_guarda` impede quem não é o dono de mexer nela.
--   2. Ledger: CHECK de prova (época, execução e o JSON coerentes) para intenção, Concluir e linha com
--      época; unicidade do Concluir por (NF, época) e (NF, execução); pendência/resolução únicas por
--      execução; guarda de INSERT (intenção, encerramento e prova de não envio só pelas RPCs; resultado
--      de Concluir vinculado à intenção; resolvida só com a pendência da mesma execução); REC27 recriado
--      (imutabilidade ampliada, cascata de NF apagada permitida); TRUNCATE recusado (RCB04).
--   3. `registrar_intencao_escrita_nfe`: intenção com prova quantitativa integral, conversão revalidada
--      sob SHARE lock, regra de pedido do Concluir, e status/motivo de retomada na MESMA transação;
--      devolve o uuid. A antiga `registrar_intencao_efetivacao_nfe` passa a recusar (RCB24).
--   4. `nfe_concluir_decisao` (privada, imutável) + `autorizar_envio_concluir_nfe` (true só para quem fez a
--      transição) + `registrar_concluir_nao_enviado_nfe` (única prova de não envio; fecha a pendência).
--   5. `recebimento_encerrar_retomada_nfe` — saída manual do estado E4, SÓ o dono (founder no SQL Editor).
--   6. Trégua do Omie por (conta, método, parâmetro canônico): `omie_tregua_parametro` +
--      `omie_tregua_reservar`/`omie_tregua_liberar`.
--   7. Premissa fiscal congelada (CNPJ/emissão: RCB18) e importador com NFE05 no reparo divergente.
--   8. RLS do ledger por armazém (`recebimento_pode_nfe`).
--
-- SQLSTATEs novos (família RCB; REC28/REC29 já são da contagem 1.2): RCB04 TRUNCATE · RCB05 guarda de
-- INSERT do ledger · RCB06 época/controle · RCB07 marca removida · RCB08 trégua: parâmetro inválido ·
-- RCB09 encerramento: pré-condição · RCB10 decisão imutável · RCB14 conversão instável · RCB15 prova
-- quantitativa · RCB16 status não escreve · RCB17 identidade · RCB18 premissa fiscal · RCB19 SET depois
-- do Concluir · RCB20 Concluir pedido/decisão existente · RCB21 retomada encerrada · RCB22 Concluir sem
-- Alterar igual · RCB23 intenção da decisão inválida · RCB24 RPC antiga · NFE05 reparo divergente.
--
-- Funções recriadas a partir da PROD (md5(prosrc) medido em 2026-12-21 via psql-ro): claim 61e8f0f8,
-- registrar_intencao_efetivacao_nfe 38a82f07, ler_estado d1e4024e, guarda REC27 b425c709, importador
-- 3b25058f. `CREATE OR REPLACE` preserva a ACL viva. A escrita no Omie continua DESLIGADA na edge
-- (`ARMAZENS_COM_ESCRITA` vazia). Compatível com a v2.4 no ar (ver o diário).
-- Aplicação: `bun run db:aplicar db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql`
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── TRAVA, antes de ler: ALTER sem efeito nos objetos vivos que a PRE guarda e este arquivo recria ──
DO $trava$
BEGIN
  IF to_regprocedure('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.claim_nfe_efetivacao_lock(uuid, timestamptz, timestamptz) VOLATILE;
  END IF;
  IF to_regprocedure('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)') IS NOT NULL THEN
    ALTER FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) VOLATILE;
  END IF;
  IF to_regprocedure('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)') IS NOT NULL THEN
    ALTER FUNCTION public.ler_estado_efetivacao_nfe(uuid, timestamptz, uuid) VOLATILE;
  END IF;
  IF to_regprocedure('public.nfe_efetivacao_guarda_intencao()') IS NOT NULL THEN
    ALTER FUNCTION public.nfe_efetivacao_guarda_intencao() VOLATILE;
  END IF;
  IF to_regprocedure('public.importar_nfe_recebimento(jsonb,jsonb,text)') IS NOT NULL THEN
    ALTER FUNCTION public.importar_nfe_recebimento(jsonb, jsonb, text) VOLATILE;
  END IF;
END
$trava$;

-- ── 0. PRE ─────────────────────────────────────────────────────────────
DO $pre$
DECLARE
  v_vivo text;
  v_n integer;
  r record;
BEGIN
  IF to_regclass('public.nfe_recebimentos') IS NULL OR to_regclass('public.nfe_efetivacao_tentativas') IS NULL
     OR to_regclass('public.produto_conversao_fornecedor') IS NULL OR to_regclass('public.warehouses') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: tabelas do recebimento ausentes';
  END IF;
  -- Corpos recriados: o predecessor revisado (prod 2026-12-21) ou já este.
  FOR r IN
    SELECT * FROM (VALUES
      ('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)', '61e8f0f84683720be85eee6d379a55d4', 'b4c795e5bd383eb8e3a0ca4ce15b7e1c'),
      ('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)', '38a82f07a1692a379009cf037367e08b', 'f7829a06c0cbc406a9d1c33c71e4cd25'),
      ('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', 'd1e4024ebd5ec4233159373873452052', '31147166fb54b513fb534a5f5115992e'),
      ('public.nfe_efetivacao_guarda_intencao()', 'b425c7093995d2695916cd6c2adc61bb', 'e0f1f26c8883823ca5274a30842d0d08'),
      ('public.importar_nfe_recebimento(jsonb,jsonb,text)', '3b25058ff56aac2d42d1623e51d34870', 'a6881bc283d5ec9a596d92a0e1e95ace')
    ) AS t(assinatura, antes, depois)
  LOOP
    SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_vivo IS NULL OR v_vivo NOT IN (r.antes, r.depois) THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o predecessor revisado nem este', r.assinatura, coalesce(v_vivo, '<ausente>');
    END IF;
  END LOOP;
  -- Funções novas: ausentes (1ª aplicação) ou já com este corpo.
  FOR r IN
    SELECT * FROM (VALUES
      ('public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)', '0e1b0822abe9ec7ae82775835cebf7da'),
      ('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz,bigint)', '71fb9979a80c898686bed3d5d99a331c'),
      ('public.registrar_intencao_escrita_nfe(uuid,timestamptz,bigint,uuid,integer,text,jsonb,uuid,text)', 'b90ff3dcf4923998f94be6f7e51721ec'),
      ('public.autorizar_envio_concluir_nfe(uuid,timestamptz,bigint,uuid,uuid)', 'b3326c16e1ce3a71877d0fc1878911bc'),
      ('public.registrar_concluir_nao_enviado_nfe(uuid,timestamptz,bigint,uuid,integer,uuid,text,uuid,text)', '45815bc8063573271abd6a0329addd96'),
      ('public.recebimento_encerrar_retomada_nfe(uuid,text,uuid)', 'b87aa71f7a3c83534dd8db79572b57c9'),
      ('public.omie_tregua_canonizar(text,text,jsonb)', '4bb8a5348344351a9cd3ddaa1b76c65d'),
      ('public.omie_tregua_reservar(text,text,jsonb,uuid,uuid)', '5c88c866ac32ada4ca67f1f6ce3e1da4'),
      ('public.omie_tregua_liberar(text,text,jsonb,uuid,uuid,boolean,boolean)', '3a23ecd051149035a7df2d2d90631833'),
      ('public.nfe_efetivacao_controle_guarda()', '0bf360308534078cf17b0d24fded0660'),
      ('public.nfe_premissa_fiscal_guarda()', '8a87ebcd3533bc5cf0f627dfc3763136'),
      ('public.nfe_efetivacao_guarda_insert()', 'f85ed4ad62dffc77e517892d41797881'),
      ('public.nfe_efetivacao_recusa_truncate()', '1f0e8c4b53f738deb9345acd9678f3a9'),
      ('public.nfe_concluir_decisao_imutavel()', '9c49413ca41cf9d9fa18999e4a4d6024')
    ) AS t(assinatura, depois)
  LOOP
    SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_vivo IS NOT NULL AND v_vivo IS DISTINCT FROM r.depois THEN
      RAISE EXCEPTION 'PRE FALHOU: % já existe com outro corpo (md5 %)', r.assinatura, v_vivo;
    END IF;
  END LOOP;
  -- Policies do ledger: a da prod (staff) ou já a deste arquivo — outra = alguém mexeu.
  SELECT count(*) INTO v_n FROM pg_catalog.pg_policy
   WHERE polrelid = 'public.nfe_efetivacao_tentativas'::regclass
     AND polname NOT IN ('staff_select_nfe_efetivacao_tentativas', 'select_nfe_efetivacao_por_armazem');
  IF v_n > 0 THEN
    RAISE EXCEPTION 'PRE FALHOU: % policy(ies) inesperada(s) no ledger', v_n;
  END IF;
  -- Antes do CHECK de prova: nenhuma intenção nem linha de Concluir (prod 2026-12-21: 0) — as legadas não
  -- teriam época. Depois de aplicado (CHECK presente), a v2.5 as grava válidas e a PRE não as mede.
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conrelid = 'public.nfe_efetivacao_tentativas'::regclass AND conname = 'ck_nfe_efetivacao_prova') THEN
    SELECT count(*) INTO v_n FROM public.nfe_efetivacao_tentativas
     WHERE fase = 'intencao' OR operacao = 'concluir_recebimento';
    IF v_n > 0 THEN
      RAISE EXCEPTION 'PRE FALHOU: % intenção(ões)/linha(s) de Concluir sem época no ledger — decidir antes', v_n;
    END IF;
  END IF;
  -- Duplicata de pendência/resolução por execução derrubaria o índice único com 23505 cru.
  SELECT count(*) INTO v_n FROM (
    SELECT 1 FROM public.nfe_efetivacao_tentativas
     WHERE operacao IN ('consulta_pendente', 'consulta_resolvida') AND execucao_id IS NOT NULL
     GROUP BY operacao, nfe_recebimento_id, execucao_id HAVING count(*) > 1) d;
  IF v_n > 0 THEN
    RAISE EXCEPTION 'PRE FALHOU: % pendência(s)/resolução(ões) duplicada(s) por execução', v_n;
  END IF;
END
$pre$;

-- ── 1. Época ─────────────────────────────────────────────────────────
ALTER TABLE public.nfe_recebimentos ADD COLUMN IF NOT EXISTS efetivacao_epoca bigint NOT NULL DEFAULT 0;
ALTER TABLE public.nfe_efetivacao_tentativas ADD COLUMN IF NOT EXISTS epoca bigint;

DO $ck$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conrelid = 'public.nfe_recebimentos'::regclass AND conname = 'ck_nfe_efetivacao_epoca') THEN
    ALTER TABLE public.nfe_recebimentos ADD CONSTRAINT ck_nfe_efetivacao_epoca CHECK (efetivacao_epoca >= 0);
  END IF;
  -- Prova: intenção, Concluir ou linha com época carregam época >= 1, a execução na coluna e as duas
  -- no JSON, com o uuid canônico (minúsculo). coalesce(…, false): o CHECK aceitaria UNKNOWN.
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint
                  WHERE conrelid = 'public.nfe_efetivacao_tentativas'::regclass AND conname = 'ck_nfe_efetivacao_prova') THEN
    ALTER TABLE public.nfe_efetivacao_tentativas ADD CONSTRAINT ck_nfe_efetivacao_prova CHECK (
      NOT (fase = 'intencao' OR operacao = 'concluir_recebimento' OR epoca IS NOT NULL)
      OR coalesce(epoca >= 1
                  AND execucao_id IS NOT NULL
                  AND detalhe ->> 'execucao' = execucao_id::text
                  AND detalhe -> 'epoca' = to_jsonb(epoca), false));
  END IF;
END
$ck$;

-- Reserva do lock E da época numa instrução: o mesmo predicado do claim da prod (md5 61e8f0f8).
CREATE OR REPLACE FUNCTION public.reservar_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamptz, p_cutoff timestamptz)
 RETURNS bigint
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.nfe_recebimentos AS n
     SET efetivacao_lock_at = p_lock_ts,
         efetivacao_epoca   = n.efetivacao_epoca + 1
   WHERE n.id = p_nfe_id
     -- clock_timestamp(), não now(): now() é o início da TRANSAÇÃO (Codex código 1.5 P1.3).
     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.efetivacao_epoca;
$function$;

COMMENT ON FUNCTION public.reservar_efetivacao_nfe(uuid, timestamptz, timestamptz) IS
  'Recebimento 1.5-C2b-i: reserva o lock da efetivação e sobe a época na MESMA instrução; devolve a época (NULL = não pegou).';

-- Claim legado (rollback v2.4 e omie-nfe-reconcile): corpo da prod + a época sobe junto.
CREATE OR REPLACE FUNCTION public.claim_nfe_efetivacao_lock(p_nfe_id uuid, p_lock_ts timestamp with time zone, p_cutoff timestamp with time zone)
 RETURNS TABLE(id uuid)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.nfe_recebimentos AS n
     SET efetivacao_lock_at = p_lock_ts,
         -- Recebimento 1.5-C2b-i: todo claim é uma época nova (fencing da execução anterior).
         efetivacao_epoca   = n.efetivacao_epoca + 1
   WHERE n.id = p_nfe_id
     -- clock_timestamp(), não now(): now() é o início da TRANSAÇÃO (Codex código 1.5 P1.3).
     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.id;
$function$;

-- Tentativa com época (a de 2 argumentos fica para o reconcile legado, que não escreve no Omie).
CREATE OR REPLACE FUNCTION public.incrementar_tentativa_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tentativa integer;
  v_erro text;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_epoca IS NULL THEN
    RAISE EXCEPTION 'nfe, lock e época são obrigatórios' USING ERRCODE = '22023';
  END IF;
  UPDATE public.nfe_recebimentos
     SET efetivacao_tentativas = efetivacao_tentativas + 1
   WHERE id = p_nfe_id AND efetivacao_lock_at = p_lock_ts AND efetivacao_epoca = p_epoca
  RETURNING efetivacao_tentativas, efetivacao_erro INTO v_tentativa, v_erro;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'lock/época da NF não é desta execução' USING ERRCODE = 'RCB01';
  END IF;
  RETURN jsonb_build_object('tentativa', v_tentativa, 'efetivacao_erro', v_erro);
END;
$function$;

COMMENT ON FUNCTION public.incrementar_tentativa_efetivacao_nfe(uuid, timestamptz, bigint) IS
  'Recebimento 1.5-C2b-i: efetivacao_tentativas + 1 no primário só para o dono do lock E da época. RCB01 posse alheia.';

-- Guarda de controle da NF: a época e a marca de "recebida vista" só mudam pelo dono (postgres).
CREATE OR REPLACE FUNCTION public.nfe_efetivacao_controle_guarda()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  c_marca constant text := '[o Omie já mostrou esta NF recebida]';
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF current_user <> 'postgres' AND NEW.efetivacao_epoca IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'NF nova nasce na época 0' USING ERRCODE = 'RCB06';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.efetivacao_epoca IS DISTINCT FROM OLD.efetivacao_epoca THEN
    IF current_user <> 'postgres' THEN
      RAISE EXCEPTION 'a época da efetivação só sobe pela reserva do lock' USING ERRCODE = 'RCB06';
    END IF;
    IF NEW.efetivacao_epoca IS DISTINCT FROM OLD.efetivacao_epoca + 1 THEN
      RAISE EXCEPTION 'a época da efetivação só sobe de 1 em 1 (% → %)', OLD.efetivacao_epoca, NEW.efetivacao_epoca
        USING ERRCODE = 'RCB06';
    END IF;
  END IF;
  -- Marca monotônica: o que o Omie já mostrou não se desmente; só a reconciliação confirmada (efetivado)
  -- limpa o motivo.
  IF current_user <> 'postgres'
     AND left(coalesce(OLD.efetivacao_erro, ''), length(c_marca)) = c_marca
     AND left(coalesce(NEW.efetivacao_erro, ''), length(c_marca)) IS DISTINCT FROM c_marca
     AND NEW.status IS DISTINCT FROM 'efetivado' THEN
    RAISE EXCEPTION 'a marca de recebida no Omie não sai do motivo antes da efetivação' USING ERRCODE = 'RCB07';
  END IF;
  RETURN NEW;
END
$function$;

DROP TRIGGER IF EXISTS trg_nfe_efetivacao_controle_guarda ON public.nfe_recebimentos;
CREATE TRIGGER trg_nfe_efetivacao_controle_guarda
  BEFORE INSERT OR UPDATE ON public.nfe_recebimentos
  FOR EACH ROW EXECUTE FUNCTION public.nfe_efetivacao_controle_guarda();

-- ── 9. Premissa fiscal congelada (CNPJ/emissão decidem a conversão) ──
CREATE OR REPLACE FUNCTION public.nfe_premissa_fiscal_guarda()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF current_user <> 'postgres'
     AND (NEW.cnpj_emitente IS DISTINCT FROM OLD.cnpj_emitente
          OR NEW.data_emissao IS DISTINCT FROM OLD.data_emissao) THEN
    RAISE EXCEPTION 'CNPJ do emitente e data de emissão da NF não mudam: são a premissa da conversão'
      USING ERRCODE = 'RCB18';
  END IF;
  RETURN NEW;
END
$function$;

DROP TRIGGER IF EXISTS trg_nfe_premissa_fiscal_guarda ON public.nfe_recebimentos;
CREATE TRIGGER trg_nfe_premissa_fiscal_guarda
  BEFORE UPDATE OF cnpj_emitente, data_emissao ON public.nfe_recebimentos
  FOR EACH ROW EXECUTE FUNCTION public.nfe_premissa_fiscal_guarda();

-- ── 2. Ledger: unicidade, guarda de INSERT, imutabilidade ──
DROP INDEX IF EXISTS public.uq_nfe_concluir_intencao;
CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_concluir_intencao_epoca
  ON public.nfe_efetivacao_tentativas (nfe_recebimento_id, epoca)
  WHERE operacao = 'concluir_recebimento' AND fase = 'intencao';
CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_concluir_intencao_execucao
  ON public.nfe_efetivacao_tentativas (nfe_recebimento_id, execucao_id)
  WHERE operacao = 'concluir_recebimento' AND fase = 'intencao';
CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_consulta_pendente_execucao
  ON public.nfe_efetivacao_tentativas (nfe_recebimento_id, execucao_id)
  WHERE operacao = 'consulta_pendente';
CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_consulta_resolvida_execucao
  ON public.nfe_efetivacao_tentativas (nfe_recebimento_id, execucao_id)
  WHERE operacao = 'consulta_resolvida';

CREATE OR REPLACE FUNCTION public.nfe_efetivacao_guarda_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  c_uuid constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_int record;
  v_pend record;
BEGIN
  IF current_user = 'postgres' THEN
    RETURN NEW;
  END IF;
  IF NEW.fase = 'intencao' THEN
    RAISE EXCEPTION 'intenção de escrita só pela RPC registrar_intencao_escrita_nfe' USING ERRCODE = 'RCB05';
  END IF;
  IF NEW.operacao = 'retomada_encerrada' THEN
    RAISE EXCEPTION 'encerramento da retomada só pela RPC do dono' USING ERRCODE = 'RCB05';
  END IF;
  IF NEW.operacao IN ('consulta_pendente', 'consulta_resolvida')
     AND NOT coalesce(NEW.execucao_id IS NOT NULL AND NEW.detalhe ->> 'execucao' = NEW.execucao_id::text, false) THEN
    RAISE EXCEPTION '% sem a execução na coluna e no detalhe', NEW.operacao USING ERRCODE = 'RCB05';
  END IF;
  IF NEW.operacao = 'consulta_resolvida' THEN
    SELECT t.epoca INTO v_pend FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = NEW.nfe_recebimento_id AND t.operacao = 'consulta_pendente'
       AND t.execucao_id = NEW.execucao_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'consulta_resolvida sem a pendência da mesma execução' USING ERRCODE = 'RCB05';
    END IF;
    IF v_pend.epoca IS NOT NULL AND NEW.epoca IS DISTINCT FROM v_pend.epoca THEN
      RAISE EXCEPTION 'consulta_resolvida de outra época que a pendência' USING ERRCODE = 'RCB05';
    END IF;
  END IF;
  IF NEW.operacao = 'concluir_recebimento' THEN
    -- Só a RPC de não envio produz a prova; o transporte que não enviou grava nao_enviado_transporte.
    IF NEW.detalhe ?| ARRAY['nao_enviado', 'decisao'] THEN
      RAISE EXCEPTION 'prova de não envio do Concluir só pela RPC' USING ERRCODE = 'RCB05';
    END IF;
    IF NOT coalesce(NEW.detalhe ->> 'intencao_id' ~ c_uuid, false) THEN
      RAISE EXCEPTION 'resultado de Concluir sem o vínculo com a intenção' USING ERRCODE = 'RCB05';
    END IF;
    SELECT t.execucao_id, t.epoca INTO v_int FROM public.nfe_efetivacao_tentativas t
     WHERE t.id = (NEW.detalhe ->> 'intencao_id')::uuid
       AND t.nfe_recebimento_id = NEW.nfe_recebimento_id
       AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao';
    IF NOT FOUND OR v_int.execucao_id IS DISTINCT FROM NEW.execucao_id OR v_int.epoca IS DISTINCT FROM NEW.epoca THEN
      RAISE EXCEPTION 'resultado de Concluir não corresponde à intenção desta NF, execução e época' USING ERRCODE = 'RCB05';
    END IF;
  END IF;
  RETURN NEW;
END
$function$;

DROP TRIGGER IF EXISTS trg_nfe_efetivacao_guarda_insert ON public.nfe_efetivacao_tentativas;
CREATE TRIGGER trg_nfe_efetivacao_guarda_insert
  BEFORE INSERT ON public.nfe_efetivacao_tentativas
  FOR EACH ROW EXECUTE FUNCTION public.nfe_efetivacao_guarda_insert();

-- REC27 recriado (prod md5 b425c709): imutabilidade ampliada; a cascata de uma NF já apagada passa.
CREATE OR REPLACE FUNCTION public.nfe_efetivacao_guarda_intencao()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  c_imutaveis constant text[] := ARRAY['concluir_recebimento', 'omie_recebida_vista', 'reconciliado',
    'leitura_regressiva', 'consulta_pendente', 'consulta_resolvida', 'retomada_encerrada'];
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.fase = 'intencao' OR OLD.operacao = ANY (c_imutaveis) THEN
      -- Cascata: a NF já saiu (só sai sem intenção — REC26) e leva o seu ledger.
      IF NOT EXISTS (SELECT 1 FROM public.nfe_recebimentos n WHERE n.id = OLD.nfe_recebimento_id) THEN
        RETURN OLD;
      END IF;
      RAISE EXCEPTION 'linha % (%) do ledger e imutavel', OLD.id, OLD.operacao USING ERRCODE = 'REC27';
    END IF;
    RETURN OLD;
  END IF;
  IF OLD.fase = 'intencao' OR NEW.fase = 'intencao'
     OR OLD.operacao = ANY (c_imutaveis) OR NEW.operacao = ANY (c_imutaveis) THEN
    RAISE EXCEPTION 'linha % (%) do ledger e imutavel', OLD.id, OLD.operacao USING ERRCODE = 'REC27';
  END IF;
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION public.nfe_efetivacao_recusa_truncate()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  RAISE EXCEPTION '% não é truncada: é prova da efetivação', TG_TABLE_NAME USING ERRCODE = 'RCB04';
END
$function$;

DROP TRIGGER IF EXISTS trg_nfe_efetivacao_recusa_truncate ON public.nfe_efetivacao_tentativas;
CREATE TRIGGER trg_nfe_efetivacao_recusa_truncate
  BEFORE TRUNCATE ON public.nfe_efetivacao_tentativas
  FOR EACH STATEMENT EXECUTE FUNCTION public.nfe_efetivacao_recusa_truncate();
DROP TRIGGER IF EXISTS trg_nfe_recebimentos_recusa_truncate ON public.nfe_recebimentos;
CREATE TRIGGER trg_nfe_recebimentos_recusa_truncate
  BEFORE TRUNCATE ON public.nfe_recebimentos
  FOR EACH STATEMENT EXECUTE FUNCTION public.nfe_efetivacao_recusa_truncate();

-- ── 4. Decisão do Concluir (privada) ──
CREATE TABLE IF NOT EXISTS public.nfe_concluir_decisao (
  intencao_id        uuid PRIMARY KEY REFERENCES public.nfe_efetivacao_tentativas(id) ON DELETE RESTRICT,
  nfe_recebimento_id uuid NOT NULL,
  decisao            text NOT NULL CHECK (decisao IN ('envio_autorizado', 'nao_enviado')),
  execucao_id        uuid NOT NULL,
  epoca              bigint NOT NULL CHECK (epoca >= 1),
  criado_em          timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.nfe_concluir_decisao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.nfe_concluir_decisao FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON TABLE public.nfe_concluir_decisao IS
  'Recebimento 1.5-C2b-i: decisão por intenção de Concluir (envio_autorizado | nao_enviado). Só as RPCs (dono) escrevem; imutável.';

CREATE OR REPLACE FUNCTION public.nfe_concluir_decisao_imutavel()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  RAISE EXCEPTION 'decisão do Concluir é imutável (%)', TG_OP USING ERRCODE = 'RCB10';
END
$function$;

DROP TRIGGER IF EXISTS trg_nfe_concluir_decisao_imutavel ON public.nfe_concluir_decisao;
CREATE TRIGGER trg_nfe_concluir_decisao_imutavel
  BEFORE UPDATE OR DELETE ON public.nfe_concluir_decisao
  FOR EACH ROW EXECUTE FUNCTION public.nfe_concluir_decisao_imutavel();
DROP TRIGGER IF EXISTS trg_nfe_concluir_decisao_recusa_truncate ON public.nfe_concluir_decisao;
CREATE TRIGGER trg_nfe_concluir_decisao_recusa_truncate
  BEFORE TRUNCATE ON public.nfe_concluir_decisao
  FOR EACH STATEMENT EXECUTE FUNCTION public.nfe_efetivacao_recusa_truncate();

-- ── 3. Intenção de escrita com prova ──
CREATE OR REPLACE FUNCTION public.registrar_intencao_escrita_nfe(
  p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint, p_execucao_id uuid, p_tentativa integer,
  p_operacao text, p_detalhe jsonb, p_executado_por uuid, p_versao text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  c_marca constant text := '[o Omie já mostrou esta NF recebida]';
  c_chaves constant text[] := ARRAY['codigo_local_estoque', 'conversao_status', 'nIdProduto', 'nQtdeRecebida',
                                    'nSequencia', 'quantidade_nfe', 'unidade_estoque', 'unidade_nfe'];
  v_nfe     public.nfe_recebimentos%ROWTYPE;
  v_item    public.nfe_recebimento_itens%ROWTYPE;
  v_code    text;
  v_cnpj    text;
  v_metodo  text;
  v_itens   jsonb;
  v_el      jsonb;
  v_chaves  text[];
  v_seq     numeric;
  v_seqs    integer[] := '{}';
  v_n_banco integer;
  v_total   integer;
  v_iguais  integer;
  v_alterar jsonb;
  v_orient  text;
  v_erro    text;
  v_id      uuid;
BEGIN
  -- 1. Argumentos.
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_epoca IS NULL OR p_execucao_id IS NULL OR p_tentativa IS NULL
     OR p_versao IS NULL THEN
    RAISE EXCEPTION 'nfe, lock, época, execução, tentativa e versão são obrigatórios' USING ERRCODE = '22023';
  END IF;
  IF p_operacao IS NULL OR p_operacao NOT IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento') THEN
    RAISE EXCEPTION 'operação de escrita desconhecida: %', coalesce(p_operacao, '<null>') USING ERRCODE = '22023';
  END IF;
  IF p_detalhe IS NULL OR jsonb_typeof(p_detalhe) <> 'object' THEN
    RAISE EXCEPTION 'intenção sem detalhe (objeto) — o ledger é a prova do que foi pedido' USING ERRCODE = '22023';
  END IF;
  IF p_detalhe ?| ARRAY['execucao', 'epoca', 'intencao_id', 'nao_enviado', 'decisao'] THEN
    RAISE EXCEPTION 'chave reservada no detalhe da intenção' USING ERRCODE = '22023';
  END IF;
  v_metodo := CASE p_operacao WHEN 'alterar_recebimento' THEN 'AlterarRecebimento'
                              WHEN 'alterar_etapa' THEN 'AlterarEtapaRecebimento'
                              ELSE 'ConcluirRecebimento' END;

  -- 2. Posse: lock E época, a linha trancada até o COMMIT; folga de 7 min lida DEPOIS da trava.
  SELECT * INTO v_nfe FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  IF p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN NULL;
  END IF;

  -- 3. Status que escreve.
  IF v_nfe.status IS NULL OR v_nfe.status NOT IN ('conferido', 'falha_efetivacao', 'efetivacao_parcial') THEN
    RAISE EXCEPTION 'NF em "%" não escreve no Omie', coalesce(v_nfe.status, '<null>') USING ERRCODE = 'RCB16';
  END IF;

  -- 4. Identidade: conta, recebimento, chave e método do pedido = os da NF.
  SELECT w.code INTO v_code FROM public.warehouses w WHERE w.id = v_nfe.warehouse_id;
  IF v_code IS NULL OR p_detalhe ->> 'conta' IS DISTINCT FROM upper(v_code)
     OR p_detalhe ->> 'metodo' IS DISTINCT FROM v_metodo
     OR p_detalhe ->> 'chave' IS DISTINCT FROM v_nfe.chave_acesso
     OR v_nfe.omie_id_receb IS NULL
     OR jsonb_typeof(p_detalhe -> 'nIdReceb') IS DISTINCT FROM 'number' THEN
    RAISE EXCEPTION 'identidade do pedido diverge da NF (conta, recebimento, chave ou método)' USING ERRCODE = 'RCB17';
  END IF;
  IF (p_detalhe ->> 'nIdReceb')::numeric IS DISTINCT FROM v_nfe.omie_id_receb::numeric THEN
    RAISE EXCEPTION 'identidade do pedido diverge da NF (recebimento)' USING ERRCODE = 'RCB17';
  END IF;

  -- 5. Retomada encerrada pelo dono: o app não escreve mais.
  IF EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
              WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'retomada_encerrada') THEN
    RAISE EXCEPTION 'retomada encerrada nesta NF: o app não escreve mais' USING ERRCODE = 'RCB21';
  END IF;

  -- 6. Nenhum SET depois de qualquer intenção de Concluir.
  IF p_operacao IN ('alterar_recebimento', 'alterar_etapa') AND EXISTS (
       SELECT 1 FROM public.nfe_efetivacao_tentativas t
        WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao') THEN
    RAISE EXCEPTION 'SET depois de intenção de Concluir' USING ERRCODE = 'RCB19';
  END IF;

  -- 7 + 8. Prova quantitativa integral e conversão estável (sob SHARE: a suspensão espera o COMMIT).
  LOCK TABLE public.produto_conversao_fornecedor IN SHARE MODE;
  v_cnpj := nullif(regexp_replace(coalesce(v_nfe.cnpj_emitente, ''), '[^0-9]', '', 'g'), '');
  v_itens := p_detalhe -> 'itens';
  IF jsonb_typeof(v_itens) IS DISTINCT FROM 'array' OR jsonb_array_length(v_itens) = 0 THEN
    RAISE EXCEPTION 'intenção sem itens pretendidos' USING ERRCODE = 'RCB15';
  END IF;
  FOR v_el IN SELECT e.el FROM jsonb_array_elements(v_itens) AS e(el) LOOP
    IF jsonb_typeof(v_el) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'item pretendido não é objeto' USING ERRCODE = 'RCB15';
    END IF;
    SELECT array_agg(k ORDER BY k COLLATE "C") INTO v_chaves FROM jsonb_object_keys(v_el) AS k;
    IF v_chaves IS DISTINCT FROM c_chaves THEN
      RAISE EXCEPTION 'item pretendido com chaves %', v_chaves USING ERRCODE = 'RCB15';
    END IF;
    IF jsonb_typeof(v_el -> 'nSequencia') <> 'number' OR jsonb_typeof(v_el -> 'nIdProduto') <> 'number'
       OR jsonb_typeof(v_el -> 'nQtdeRecebida') <> 'number' OR jsonb_typeof(v_el -> 'quantidade_nfe') <> 'number'
       OR jsonb_typeof(v_el -> 'codigo_local_estoque') <> 'number'
       OR jsonb_typeof(v_el -> 'unidade_estoque') <> 'string' OR jsonb_typeof(v_el -> 'conversao_status') <> 'string'
       OR jsonb_typeof(v_el -> 'unidade_nfe') <> 'string' THEN
      RAISE EXCEPTION 'item pretendido com tipo inválido' USING ERRCODE = 'RCB15';
    END IF;
    v_seq := (v_el ->> 'nSequencia')::numeric;
    IF v_seq <> trunc(v_seq) OR v_seq < 1 OR v_seq > 2147483647 THEN
      RAISE EXCEPTION 'sequência inválida: %', v_seq USING ERRCODE = 'RCB15';
    END IF;
    IF v_seq::integer = ANY (v_seqs) THEN
      RAISE EXCEPTION 'sequência % repetida nos pretendidos', v_seq USING ERRCODE = 'RCB15';
    END IF;
    v_seqs := v_seqs || v_seq::integer;
    SELECT * INTO v_item FROM public.nfe_recebimento_itens i
     WHERE i.nfe_recebimento_id = p_nfe_id AND i.sequencia = v_seq::integer;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'sequência % não é desta NF', v_seq USING ERRCODE = 'RCB15';
    END IF;
    IF NOT coalesce(
         v_item.status_item = 'conferido'
         AND v_item.quantidade_esperada > 0
         AND v_item.quantidade_conferida = v_item.quantidade_esperada
         AND (v_el ->> 'nQtdeRecebida')::numeric = v_item.quantidade_esperada
         AND (v_el ->> 'nIdProduto')::numeric = v_item.produto_omie_id
         AND v_el ->> 'unidade_estoque' = v_item.unidade_estoque
         AND v_el ->> 'conversao_status' = v_item.conversao_status
         AND v_item.conversao_status IN ('conhecida', 'mesma_unidade')
         AND v_el ->> 'unidade_nfe' = v_item.unidade_nfe
         AND (v_el ->> 'quantidade_nfe')::numeric = v_item.quantidade_nfe
         AND upper(btrim(v_item.unidade_nfe)) = upper(btrim(v_item.conversao_evidencia -> 'omie' ->> 'unidade_nfe'))
         AND (v_el ->> 'codigo_local_estoque')::numeric = trunc((v_el ->> 'codigo_local_estoque')::numeric)
         AND (v_el ->> 'codigo_local_estoque')::numeric > 0, false) THEN
      RAISE EXCEPTION 'item seq % sem prova: conferência, quantidade, produto, unidade, conversão ou local divergem', v_seq
        USING ERRCODE = 'RCB15';
    END IF;
    SELECT count(*)::integer,
           count(*) FILTER (WHERE d.r_status = v_item.conversao_status
                              AND d.r_conversao_id IS NOT DISTINCT FROM v_item.conversao_id
                              AND d.r_quantidade_esperada = v_item.quantidade_esperada
                              AND d.r_unidade_estoque = v_item.unidade_estoque)::integer
      INTO v_total, v_iguais
      FROM public.recebimento_resolver_conversao(v_code, v_item.produto_omie_id, v_cnpj, v_item.quantidade_nfe,
                                                 v_nfe.data_emissao, v_item.conversao_evidencia -> 'omie') AS d;
    IF v_total IS DISTINCT FROM 1 OR v_iguais IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'item seq %: a conversão de hoje não é a decisão gravada', v_seq USING ERRCODE = 'RCB14';
    END IF;
  END LOOP;
  SELECT count(*)::integer INTO v_n_banco FROM public.nfe_recebimento_itens i WHERE i.nfe_recebimento_id = p_nfe_id;
  IF v_n_banco IS DISTINCT FROM cardinality(v_seqs) THEN
    RAISE EXCEPTION 'pretendidos (%) ≠ itens da NF (%)', cardinality(v_seqs), v_n_banco USING ERRCODE = 'RCB15';
  END IF;

  -- 9. Concluir: Alterar anterior com os MESMOS itens e nenhuma conclusão pedida.
  IF p_operacao = 'concluir_recebimento' THEN
    SELECT t.detalhe -> 'itens' INTO v_alterar FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'alterar_recebimento' AND t.fase = 'intencao'
     ORDER BY t.created_at DESC, t.id DESC LIMIT 1;
    IF v_alterar IS NULL OR jsonb_typeof(v_alterar) IS DISTINCT FROM 'array'
       OR (SELECT jsonb_agg(e.el ORDER BY (e.el ->> 'nSequencia')::numeric) FROM jsonb_array_elements(v_alterar) AS e(el))
          IS DISTINCT FROM
          (SELECT jsonb_agg(e.el ORDER BY (e.el ->> 'nSequencia')::numeric) FROM jsonb_array_elements(v_itens) AS e(el)) THEN
      RAISE EXCEPTION 'Concluir sem intenção de Alterar com os mesmos itens' USING ERRCODE = 'RCB22';
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.nfe_efetivacao_tentativas t
       WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao'
         AND NOT EXISTS (SELECT 1 FROM public.nfe_concluir_decisao d
                          WHERE d.intencao_id = t.id AND d.decisao = 'nao_enviado')) THEN
      RAISE EXCEPTION 'conclusão já pedida nesta NF (sem prova de não envio)' USING ERRCODE = 'RCB20';
    END IF;
  END IF;

  -- 10. Retomada exclusiva, atômica com a intenção (a marca é preservada).
  v_orient := CASE WHEN p_operacao = 'concluir_recebimento'
    THEN 'concluir_recebimento: NÃO receba manualmente no Omie — o app pediu a conclusão desta NF; use "Já recebida no Omie?" para confirmar'
    ELSE p_operacao || ': NÃO receba manualmente no Omie — o app está escrevendo esta NF; se parar, use Reprocessar' END;
  v_erro := CASE WHEN left(coalesce(v_nfe.efetivacao_erro, ''), length(c_marca)) = c_marca
                 THEN c_marca || ' ' || v_orient ELSE v_orient END;
  UPDATE public.nfe_recebimentos SET status = 'efetivacao_parcial', efetivacao_erro = v_erro WHERE id = p_nfe_id;

  -- 11. A intenção, com execução e época canônicas.
  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao, epoca)
  VALUES
    (p_nfe_id, p_tentativa, p_operacao, NULL, 'intencao',
     p_detalhe || jsonb_build_object('execucao', p_execucao_id::text, 'epoca', p_epoca),
     p_execucao_id, p_executado_por, p_versao, p_epoca)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('intencao_id', v_id, 'status', 'efetivacao_parcial', 'efetivacao_erro', v_erro);
END;
$function$;

COMMENT ON FUNCTION public.registrar_intencao_escrita_nfe(uuid, timestamptz, bigint, uuid, integer, text, jsonb, uuid, text) IS
  'Recebimento 1.5-C2b-i: intenção de escrita com prova quantitativa e conversão revalidada; status/motivo de retomada na mesma transação. Devolve {intencao_id,status,efetivacao_erro}; NULL = posse perdida.';

-- A antiga deixa de gravar (a v2.4 só a chamaria com escrita ligada, que nunca esteve).
CREATE OR REPLACE FUNCTION public.registrar_intencao_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamp with time zone, p_tentativa integer, p_operacao text, p_detalhe jsonb, p_execucao_id uuid, p_executado_por uuid, p_versao text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
BEGIN
  RAISE EXCEPTION 'registrar_intencao_efetivacao_nfe foi substituída por registrar_intencao_escrita_nfe (Recebimento 1.5-C2b-i)'
    USING ERRCODE = 'RCB24';
END;
$function$;

-- Conferência comum às RPCs de decisão: posse (lock + época, dentro do TTL) e a intenção certa.
CREATE OR REPLACE FUNCTION public.autorizar_envio_concluir_nfe(
  p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint, p_execucao_id uuid, p_intencao_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_ok uuid;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_epoca IS NULL OR p_execucao_id IS NULL OR p_intencao_id IS NULL THEN
    RAISE EXCEPTION 'nfe, lock, época, execução e intenção são obrigatórios' USING ERRCODE = '22023';
  END IF;
  PERFORM 1 FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN false;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                  WHERE t.id = p_intencao_id AND t.nfe_recebimento_id = p_nfe_id
                    AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao'
                    AND t.execucao_id = p_execucao_id AND t.epoca = p_epoca) THEN
    RAISE EXCEPTION 'intenção % não é o Concluir desta NF, execução e época', p_intencao_id USING ERRCODE = 'RCB23';
  END IF;
  IF EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
              WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'retomada_encerrada') THEN
    RETURN false;
  END IF;
  INSERT INTO public.nfe_concluir_decisao (intencao_id, nfe_recebimento_id, decisao, execucao_id, epoca)
  VALUES (p_intencao_id, p_nfe_id, 'envio_autorizado', p_execucao_id, p_epoca)
  ON CONFLICT (intencao_id) DO NOTHING
  RETURNING intencao_id INTO v_ok;
  RETURN v_ok IS NOT NULL;
END;
$function$;

COMMENT ON FUNCTION public.autorizar_envio_concluir_nfe(uuid, timestamptz, bigint, uuid, uuid) IS
  'Recebimento 1.5-C2b-i: true SÓ para quem gravou a decisão envio_autorizado da intenção de Concluir; repetição/decisão existente/posse perdida = false.';

CREATE OR REPLACE FUNCTION public.registrar_concluir_nao_enviado_nfe(
  p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint, p_execucao_id uuid, p_tentativa integer,
  p_intencao_id uuid, p_erro text, p_executado_por uuid, p_versao text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  c_marca constant text := '[o Omie já mostrou esta NF recebida]';
  c_orient constant text := 'concluir_recebimento: NÃO receba manualmente no Omie — a conclusão NÃO foi enviada e o app a retoma; use Reprocessar';
  v_nfe  public.nfe_recebimentos%ROWTYPE;
  v_erro text;
  v_pend record;
  v_fechou boolean := false;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_epoca IS NULL OR p_execucao_id IS NULL OR p_tentativa IS NULL
     OR p_intencao_id IS NULL OR p_versao IS NULL THEN
    RAISE EXCEPTION 'nfe, lock, época, execução, tentativa, intenção e versão são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- Posse dentro do TTL do lock (10 min): ninguém mais pode ter a época antes disso.
  SELECT * INTO v_nfe FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '10 minutes' THEN
    RETURN NULL;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                  WHERE t.id = p_intencao_id AND t.nfe_recebimento_id = p_nfe_id
                    AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao'
                    AND t.execucao_id = p_execucao_id AND t.epoca = p_epoca) THEN
    RAISE EXCEPTION 'intenção % não é o Concluir desta NF, execução e época', p_intencao_id USING ERRCODE = 'RCB23';
  END IF;
  IF EXISTS (SELECT 1 FROM public.nfe_concluir_decisao d WHERE d.intencao_id = p_intencao_id) THEN
    RAISE EXCEPTION 'a intenção % já tem decisão: não envio não se prova depois', p_intencao_id USING ERRCODE = 'RCB20';
  END IF;
  INSERT INTO public.nfe_concluir_decisao (intencao_id, nfe_recebimento_id, decisao, execucao_id, epoca)
  VALUES (p_intencao_id, p_nfe_id, 'nao_enviado', p_execucao_id, p_epoca);
  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, erro, fase, detalhe, execucao_id, executado_por, versao, epoca)
  VALUES
    (p_nfe_id, p_tentativa, 'concluir_recebimento', false, p_erro, 'resultado',
     jsonb_build_object('nao_enviado', true, 'intencao_id', p_intencao_id::text,
                        'execucao', p_execucao_id::text, 'epoca', p_epoca),
     p_execucao_id, p_executado_por, p_versao, p_epoca);
  v_erro := CASE WHEN left(coalesce(v_nfe.efetivacao_erro, ''), length(c_marca)) = c_marca
                 THEN c_marca || ' ' || c_orient ELSE c_orient END;
  UPDATE public.nfe_recebimentos SET efetivacao_erro = v_erro WHERE id = p_nfe_id;
  -- A pendência DESTA execução fecha aqui (nada foi enviado; a leitura não vira evidência perdida).
  SELECT t.epoca INTO v_pend FROM public.nfe_efetivacao_tentativas t
   WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'consulta_pendente' AND t.execucao_id = p_execucao_id;
  IF FOUND AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                            WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'consulta_resolvida'
                              AND t.execucao_id = p_execucao_id) THEN
    INSERT INTO public.nfe_efetivacao_tentativas
      (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao, epoca)
    VALUES
      (p_nfe_id, p_tentativa, 'consulta_resolvida', true, 'resultado',
       CASE WHEN v_pend.epoca IS NULL THEN jsonb_build_object('execucao', p_execucao_id::text)
            ELSE jsonb_build_object('execucao', p_execucao_id::text, 'epoca', v_pend.epoca) END,
       p_execucao_id, p_executado_por, p_versao, v_pend.epoca);
    v_fechou := true;
  END IF;
  RETURN jsonb_build_object('efetivacao_erro', v_erro, 'pendencia_fechada', v_fechou);
END;
$function$;

COMMENT ON FUNCTION public.registrar_concluir_nao_enviado_nfe(uuid, timestamptz, bigint, uuid, integer, uuid, text, uuid, text) IS
  'Recebimento 1.5-C2b-i: única prova de não envio do Concluir (decisão nao_enviado + resultado + motivo de retomada + pendência desta execução fechada). RCB20 se já há decisão.';

-- ── 7. Saída manual do E4 (só o dono) ──
CREATE OR REPLACE FUNCTION public.recebimento_encerrar_retomada_nfe(p_nfe_id uuid, p_justificativa text, p_por uuid DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  c_marca constant text := '[o Omie já mostrou esta NF recebida]';
  c_msg constant text := 'retomada_encerrada: o app NÃO escreve mais nesta NF — confira no Omie: se não estiver recebida lá, receba no Omie e use "Já recebida no Omie?"';
  v_nfe public.nfe_recebimentos%ROWTYPE;
  v_ultima timestamptz;
BEGIN
  -- Autor: `p_por` quando dado; senão quem executa (`session_user`) — o runbook roda sem dado pessoal.
  IF p_nfe_id IS NULL OR length(btrim(coalesce(p_justificativa, ''))) < 15 THEN
    RAISE EXCEPTION 'NF e justificativa (>= 15 caracteres) são obrigatórias' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_nfe FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'NF % não existe', p_nfe_id USING ERRCODE = 'RCB09';
  END IF;
  IF v_nfe.efetivacao_lock_at IS NOT NULL AND v_nfe.efetivacao_lock_at >= clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivação em andamento (lock vivo): espere ou tente depois' USING ERRCODE = 'RCB09';
  END IF;
  -- `falha_efetivacao` COM intenção (exigida abaixo) também sai: uma edge que rebaixe a NF depois da intenção
  -- não pode deixá-la em retomada sem saída (revisão Fable C2b-i; condição "nenhuma NF presa sem saída").
  IF v_nfe.status IS DISTINCT FROM 'efetivacao_parcial' AND v_nfe.status IS DISTINCT FROM 'falha_efetivacao' THEN
    RAISE EXCEPTION 'só NF em efetivacao_parcial ou falha_efetivacao com intenção (está em "%")', coalesce(v_nfe.status, '<null>') USING ERRCODE = 'RCB09';
  END IF;
  IF EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
              WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'retomada_encerrada') THEN
    RAISE EXCEPTION 'retomada já encerrada nesta NF' USING ERRCODE = 'RCB09';
  END IF;
  SELECT max(t.created_at) INTO v_ultima FROM public.nfe_efetivacao_tentativas t
   WHERE t.nfe_recebimento_id = p_nfe_id AND t.fase = 'intencao';
  IF v_ultima IS NULL THEN
    RAISE EXCEPTION 'NF sem intenção de escrita: nada a encerrar' USING ERRCODE = 'RCB09';
  END IF;
  IF v_ultima > clock_timestamp() - interval '30 minutes' THEN
    RAISE EXCEPTION 'última intenção há menos de 30 min (%): espere', v_ultima USING ERRCODE = 'RCB09';
  END IF;
  IF left(coalesce(v_nfe.efetivacao_erro, ''), length(c_marca)) = c_marca
     OR EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                 WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao IN ('omie_recebida_vista', 'reconciliado')) THEN
    RAISE EXCEPTION 'o Omie já mostrou esta NF recebida: reconcilie com "Já recebida no Omie?"' USING ERRCODE = 'RCB09';
  END IF;
  -- Concluir com sucesso ou "já concluído" (benigno) = o Omie tem a conclusão: reconciliar, não encerrar.
  -- Indeterminado/sem resposta é o próprio E4 (o founder confere no Omie antes — runbook).
  IF EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
              WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'concluir_recebimento' AND t.fase = 'resultado'
                AND (t.sucesso IS TRUE OR t.detalhe ->> 'benigno' = 'true')) THEN
    RAISE EXCEPTION 'há Concluir com sucesso ou "já concluído": reconcilie com "Já recebida no Omie?"' USING ERRCODE = 'RCB09';
  END IF;
  INSERT INTO public.nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe)
  VALUES (p_nfe_id, greatest(v_nfe.efetivacao_tentativas, 1), 'retomada_encerrada', true, 'resultado',
          jsonb_build_object('justificativa', btrim(p_justificativa), 'por', coalesce(p_por::text, session_user::text)));
  UPDATE public.nfe_recebimentos SET efetivacao_erro = c_msg WHERE id = p_nfe_id;
  RETURN jsonb_build_object('encerrada', true, 'efetivacao_erro', c_msg);
END;
$function$;

COMMENT ON FUNCTION public.recebimento_encerrar_retomada_nfe(uuid, text, uuid) IS
  'Recebimento 1.5-C2b-i: saída manual do estado E4 (Concluir pedido que o Omie nunca mostra recebido). SÓ o dono (founder no SQL Editor). Não muda status nem flags; só acrescenta retomada_encerrada e o motivo.';

-- C1 recriada (prod md5 d1e4024e): SÓ acrescenta 'retomada_encerrada' ao conjunto.
CREATE OR REPLACE FUNCTION public.ler_estado_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamp with time zone, p_execucao_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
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
                          'omie_recebida_vista', 'consulta_pendente', 'consulta_resolvida',
                          -- Recebimento 1.5-C2b-i: o encerramento manual da retomada (§7) entra no estado.
                          'retomada_encerrada')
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

-- ── 8. Trégua do Omie por (conta, método, parâmetro canônico) ──
CREATE TABLE IF NOT EXISTS public.omie_tregua_parametro (
  conta           text NOT NULL,
  metodo          text NOT NULL,
  parametro_hash  text NOT NULL,
  parametro       jsonb NOT NULL,
  em_voo_execucao uuid,
  em_voo_chamada  uuid,
  em_voo_ate      timestamptz,
  ultima_fim      timestamptz,
  bloqueado_ate   timestamptz,
  atualizado_em   timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (conta, metodo, parametro_hash),
  CONSTRAINT ck_omie_tregua_em_voo CHECK (
    (em_voo_chamada IS NULL) = (em_voo_ate IS NULL) AND (em_voo_chamada IS NULL) = (em_voo_execucao IS NULL))
);
ALTER TABLE public.omie_tregua_parametro ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.omie_tregua_parametro FROM PUBLIC, anon, authenticated, service_role;
-- A prod tem DEFAULT PRIVILEGES em public que dão SELECT(+INSERT) a toda tabela nova para
-- sandbox_exec, sandbox_exec_<ref> e claude_ro (pg_default_acl, psql-ro 2026-12-22; o ensaio
-- do db:aplicar barrou na postcondição). Tabela privada = nenhum papel além do dono: revoga
-- nomeando cada papel, só onde ele existe (o PG17 local e outro ambiente podem não tê-lo).
-- O claude_ro (read-only do diagnóstico, BYPASSRLS) volta a LER: sem SELECT, o psql-ro não vê
-- uma decisão do Concluir nem uma trégua presa. Nenhuma das duas guarda dado sensível
-- (ids/decisão/época; parâmetro do método Omie — a credencial vai fora dele).
DO $revoga_extras$
DECLARE v_papel text;
BEGIN
  FOREACH v_papel IN ARRAY ARRAY['sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai', 'claude_ro'] LOOP
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_papel) THEN
      EXECUTE format('REVOKE ALL ON public.nfe_concluir_decisao, public.omie_tregua_parametro FROM %I', v_papel);
      IF v_papel = 'claude_ro' THEN
        GRANT SELECT ON public.nfe_concluir_decisao, public.omie_tregua_parametro TO claude_ro;
      END IF;
    END IF;
  END LOOP;
END
$revoga_extras$;
COMMENT ON TABLE public.omie_tregua_parametro IS
  'Recebimento 1.5-C2b-i: trégua do Omie (REDUNDANT por conta+método+parâmetro idêntico) coordenada entre execuções. Só as RPCs (dono) escrevem.';

-- Canonização fechada por método: outra chave ou tipo é recusa (RCB08), nunca hash de lixo.
CREATE OR REPLACE FUNCTION public.omie_tregua_canonizar(p_conta text, p_metodo text, p_parametro jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
DECLARE
  v_chaves text[];
  v_n numeric;
  v_out jsonb := '{}'::jsonb;
BEGIN
  IF p_conta IS NULL OR p_conta !~ '^[A-Z]{2,10}$' THEN
    RAISE EXCEPTION 'conta inválida para a trégua: %', coalesce(p_conta, '<null>') USING ERRCODE = 'RCB08';
  END IF;
  IF p_parametro IS NULL OR jsonb_typeof(p_parametro) <> 'object' THEN
    RAISE EXCEPTION 'parâmetro da trégua não é objeto' USING ERRCODE = 'RCB08';
  END IF;
  SELECT coalesce(array_agg(k ORDER BY k COLLATE "C"), '{}') INTO v_chaves FROM jsonb_object_keys(p_parametro) AS k;
  IF p_metodo = 'ConsultarRecebimento' THEN
    IF cardinality(v_chaves) = 0 OR NOT (v_chaves <@ ARRAY['cChaveNfe', 'nIdReceb']) THEN
      RAISE EXCEPTION 'ConsultarRecebimento: chaves %', v_chaves USING ERRCODE = 'RCB08';
    END IF;
    IF p_parametro ? 'nIdReceb' THEN
      IF jsonb_typeof(p_parametro -> 'nIdReceb') <> 'number' THEN
        RAISE EXCEPTION 'ConsultarRecebimento: nIdReceb não numérico' USING ERRCODE = 'RCB08';
      END IF;
      v_n := (p_parametro ->> 'nIdReceb')::numeric;
      IF v_n <> trunc(v_n) OR v_n < 1 OR v_n > 9223372036854775807 THEN
        RAISE EXCEPTION 'ConsultarRecebimento: nIdReceb inválido' USING ERRCODE = 'RCB08';
      END IF;
      v_out := v_out || jsonb_build_object('nIdReceb', v_n::bigint);
    END IF;
    IF p_parametro ? 'cChaveNfe' THEN
      IF jsonb_typeof(p_parametro -> 'cChaveNfe') <> 'string' OR (p_parametro ->> 'cChaveNfe') !~ '^[0-9]{44}$' THEN
        RAISE EXCEPTION 'ConsultarRecebimento: cChaveNfe inválida' USING ERRCODE = 'RCB08';
      END IF;
      v_out := v_out || jsonb_build_object('cChaveNfe', p_parametro ->> 'cChaveNfe');
    END IF;
    RETURN v_out;
  ELSIF p_metodo = 'ConsultarProduto' THEN
    IF v_chaves IS DISTINCT FROM ARRAY['codigo_produto'] OR jsonb_typeof(p_parametro -> 'codigo_produto') <> 'number' THEN
      RAISE EXCEPTION 'ConsultarProduto: parâmetro inválido' USING ERRCODE = 'RCB08';
    END IF;
    v_n := (p_parametro ->> 'codigo_produto')::numeric;
    IF v_n <> trunc(v_n) OR v_n < 1 OR v_n > 9223372036854775807 THEN
      RAISE EXCEPTION 'ConsultarProduto: codigo_produto inválido' USING ERRCODE = 'RCB08';
    END IF;
    RETURN jsonb_build_object('codigo_produto', v_n::bigint);
  END IF;
  RAISE EXCEPTION 'método sem trégua coordenada: %', coalesce(p_metodo, '<null>') USING ERRCODE = 'RCB08';
END
$function$;

CREATE OR REPLACE FUNCTION public.omie_tregua_reservar(
  p_conta text, p_metodo text, p_parametro jsonb, p_execucao uuid, p_chamada uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  c_tregua constant interval := interval '61 seconds';
  v_canon jsonb;
  v_hash  text;
  v_agora timestamptz;
  v_livre timestamptz;
  r public.omie_tregua_parametro%ROWTYPE;
BEGIN
  IF p_execucao IS NULL OR p_chamada IS NULL THEN
    RAISE EXCEPTION 'execução e chamada são obrigatórias' USING ERRCODE = '22023';
  END IF;
  v_canon := public.omie_tregua_canonizar(p_conta, p_metodo, p_parametro);
  v_hash := md5(v_canon::text);
  -- A trava da linha é o ÚNICO serializador quando ela já existe (o INSERT só roda na 1ª vez: um
  -- ON CONFLICT incondicional também esperava a transação alheia e mascarava a falta do FOR UPDATE).
  SELECT * INTO r FROM public.omie_tregua_parametro t
   WHERE t.conta = p_conta AND t.metodo = p_metodo AND t.parametro_hash = v_hash
   FOR UPDATE;
  IF NOT FOUND THEN
    INSERT INTO public.omie_tregua_parametro (conta, metodo, parametro_hash, parametro)
    VALUES (p_conta, p_metodo, v_hash, v_canon)
    ON CONFLICT (conta, metodo, parametro_hash) DO NOTHING;
    SELECT * INTO r FROM public.omie_tregua_parametro t
     WHERE t.conta = p_conta AND t.metodo = p_metodo AND t.parametro_hash = v_hash
     FOR UPDATE;
  END IF;
  -- Relógio lido DEPOIS da trava (a espera por ela conta).
  v_agora := clock_timestamp();
  IF r.em_voo_chamada IS NOT NULL THEN
    IF r.em_voo_ate > v_agora THEN
      IF r.em_voo_chamada = p_chamada AND r.em_voo_execucao = p_execucao THEN
        RETURN jsonb_build_object('ok', true, 'espera_ms', 0);
      END IF;
      RETURN jsonb_build_object('ok', false,
        'espera_ms', ceil(extract(epoch FROM (r.em_voo_ate - v_agora + c_tregua)) * 1000)::bigint);
    END IF;
    -- Em voo vencido: conta como fim em em_voo_ate (a chamada pode ter ido).
    r.ultima_fim := greatest(coalesce(r.ultima_fim, r.em_voo_ate), r.em_voo_ate);
    UPDATE public.omie_tregua_parametro t
       SET ultima_fim = r.ultima_fim, em_voo_execucao = NULL, em_voo_chamada = NULL, em_voo_ate = NULL,
           atualizado_em = v_agora
     WHERE t.conta = p_conta AND t.metodo = p_metodo AND t.parametro_hash = v_hash;
  END IF;
  v_livre := greatest(r.ultima_fim + c_tregua, r.bloqueado_ate);
  IF v_livre IS NOT NULL AND v_livre > v_agora THEN
    RETURN jsonb_build_object('ok', false, 'espera_ms', ceil(extract(epoch FROM (v_livre - v_agora)) * 1000)::bigint);
  END IF;
  UPDATE public.omie_tregua_parametro t
     SET em_voo_execucao = p_execucao, em_voo_chamada = p_chamada, em_voo_ate = v_agora + interval '180 seconds',
         atualizado_em = v_agora
   WHERE t.conta = p_conta AND t.metodo = p_metodo AND t.parametro_hash = v_hash;
  RETURN jsonb_build_object('ok', true, 'espera_ms', 0);
END;
$function$;

COMMENT ON FUNCTION public.omie_tregua_reservar(text, text, jsonb, uuid, uuid) IS
  'Recebimento 1.5-C2b-i: reserva a chamada ao Omie por (conta, método, parâmetro canônico): {ok, espera_ms}. Posse de 180 s; trégua de 61 s após o fim e após REDUNDANT.';

CREATE OR REPLACE FUNCTION public.omie_tregua_liberar(
  p_conta text, p_metodo text, p_parametro jsonb, p_execucao uuid, p_chamada uuid, p_chamou boolean, p_redundant boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_hash  text;
  v_agora timestamptz;
  r public.omie_tregua_parametro%ROWTYPE;
BEGIN
  IF p_execucao IS NULL OR p_chamada IS NULL OR p_chamou IS NULL OR p_redundant IS NULL THEN
    RAISE EXCEPTION 'execução, chamada, chamou e redundant são obrigatórios' USING ERRCODE = '22023';
  END IF;
  v_hash := md5(public.omie_tregua_canonizar(p_conta, p_metodo, p_parametro)::text);
  SELECT * INTO r FROM public.omie_tregua_parametro t
   WHERE t.conta = p_conta AND t.metodo = p_metodo AND t.parametro_hash = v_hash
   FOR UPDATE;
  IF NOT FOUND OR r.em_voo_chamada IS DISTINCT FROM p_chamada OR r.em_voo_execucao IS DISTINCT FROM p_execucao THEN
    RETURN false;
  END IF;
  v_agora := clock_timestamp();
  UPDATE public.omie_tregua_parametro t
     SET ultima_fim = CASE WHEN p_chamou THEN v_agora ELSE t.ultima_fim END,
         bloqueado_ate = CASE WHEN p_redundant THEN greatest(t.bloqueado_ate, v_agora + interval '61 seconds')
                              ELSE t.bloqueado_ate END,
         em_voo_execucao = NULL, em_voo_chamada = NULL, em_voo_ate = NULL, atualizado_em = v_agora
   WHERE t.conta = p_conta AND t.metodo = p_metodo AND t.parametro_hash = v_hash;
  RETURN true;
END;
$function$;

COMMENT ON FUNCTION public.omie_tregua_liberar(text, text, jsonb, uuid, uuid, boolean, boolean) IS
  'Recebimento 1.5-C2b-i: libera a reserva da MESMA (execução, chamada); chamou → fim agora; REDUNDANT → bloqueio de 61 s. false = não era a dona.';

-- ── 9b. Importador recriado (prod md5 3b25058f): reparo com premissa fiscal divergente = NFE05 ──
CREATE OR REPLACE FUNCTION public.importar_nfe_recebimento(p_cabecalho jsonb, p_itens jsonb, p_origem text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_chave       text;
  v_n           integer;
  v_sem_seq     integer;
  v_repetidas   integer;
  v_cab         public.nfe_recebimentos%ROWTYPE;
  v_novo        public.nfe_recebimentos%ROWTYPE;
  v_id          uuid;
  v_existentes  integer;
  v_diferentes  integer;
  v_resultado   text;
  v_inserir     boolean := false;
  v_motivo      text;
  v_conta       text;
  v_cnpj        text;
  v_emissao     date;
  v_restricao   text;
  v_outra       text;
BEGIN
  -- Entrada inválida é NFE01: determinístico, reenviar o MESMO payload não conserta. A edge responde
  -- 4xx com o motivo e registra em nfe_importacao_falhas (o Omie tenta 3× e manda à DLQ por 5 dias
  -- em QUALQUER não-2xx — o registro durável é nosso, não dele).
  IF p_origem IS NULL OR p_origem NOT IN ('webhook', 'sync', 'importacao_chave') THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: origem invalida (%)', coalesce(p_origem, 'NULL')
      USING ERRCODE = 'NFE01';
  END IF;
  IF p_cabecalho IS NULL OR jsonb_typeof(p_cabecalho) <> 'object' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: cabecalho precisa ser um objeto JSON'
      USING ERRCODE = 'NFE01';
  END IF;
  v_chave := p_cabecalho ->> 'chave_acesso';
  IF v_chave IS NULL OR v_chave !~ '^[0-9]{44}$' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: chave_acesso invalida — sao 44 digitos'
      USING ERRCODE = 'NFE01';
  END IF;
  -- NULL SQL e `null` JSON valem "sem itens"; qualquer outra coisa que não seja array é NFE01.
  IF p_itens IS NULL OR jsonb_typeof(p_itens) = 'null' THEN
    p_itens := '[]'::jsonb;
  END IF;
  IF jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: itens precisa ser um array JSON'
      USING ERRCODE = 'NFE01';
  END IF;
  v_n := jsonb_array_length(p_itens);
  -- Lote vazio NÃO materializa nem CERTIFICA recebimento: cabeçalho sem itens é NF-e invisível para a
  -- conferência, e 2xx diria ao Omie "pode descartar o evento". Vale para chave nova E existente
  -- (parecer adversarial: "já importada" com payload vazio era a exceção ao certificado por conjunto).
  IF v_n = 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: lote sem itens nao materializa nem certifica recebimento'
      USING ERRCODE = 'NFE03';
  END IF;

  -- Sequência: obrigatória em cada item e ÚNICA no payload. (`e ->> 'sequencia'` ausente é NULL: o
  -- coalesce é o que faz "ausente" contar como inválida. Número em string — "3", como o nItem do
  -- XML — vale, e "01" é o MESMO 1: a comparação é numérica.) Repetida é NFE02 — não se fabrica
  -- sequência (ocorrência/posição) para caber na UNIQUE: quem decide é quem olha a NF-e.
  SELECT count(*) FILTER (WHERE coalesce(e ->> 'sequencia', '') !~ '^[0-9]+$')
    INTO v_sem_seq
    FROM jsonb_array_elements(p_itens) AS e;
  IF v_sem_seq > 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: item sem sequencia numerica' USING ERRCODE = 'NFE01';
  END IF;
  SELECT count(*) - count(DISTINCT (e ->> 'sequencia')::bigint)
    INTO v_repetidas
    FROM jsonb_array_elements(p_itens) AS e;
  IF v_repetidas > 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: sequencia repetida no payload (% repeticoes)', v_repetidas
      USING ERRCODE = 'NFE02';
  END IF;

  -- Serializa TODOS os writers desta chave — inclusive quando o cabeçalho ainda não existe (aí não há
  -- linha para o FOR UPDATE prender). Namespace próprio para não colidir com outros usos consultivos.
  PERFORM pg_advisory_xact_lock(hashtext('nfe_recebimento'), hashtext(v_chave));

  -- FOR UPDATE: o reconcile (UPDATE … WHERE status='pendente') espera o nosso commit; se ele commitou
  -- antes, lemos a versão promovida (READ COMMITTED relê a tupla ao travar) e caímos em `bloqueada`.
  SELECT * INTO v_cab FROM public.nfe_recebimentos WHERE chave_acesso = v_chave FOR UPDATE;

  IF NOT FOUND THEN
    BEGIN
      INSERT INTO public.nfe_recebimentos (
        warehouse_id, numero_nfe, serie_nfe, chave_acesso, cnpj_emitente, razao_social_emitente,
        data_emissao, valor_total, xml_completo, status, omie_nfe_id, omie_id_receb, origem
      )
      SELECT c.warehouse_id, c.numero_nfe, c.serie_nfe, v_chave, c.cnpj_emitente, c.razao_social_emitente,
             c.data_emissao, c.valor_total, c.xml_completo, 'pendente', c.omie_nfe_id, c.omie_id_receb, p_origem
        FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho) AS c
      RETURNING id INTO v_id;
    EXCEPTION WHEN unique_violation THEN
      -- Recebimento 1.5-C2a: o mesmo recebimento do Omie em OUTRA chave deste armazém (NF gêmea) é
      -- erro de DADO (NFE04, registrado em nfe_importacao_falhas), nunca infra. Outra unicidade relança.
      GET STACKED DIAGNOSTICS v_restricao = CONSTRAINT_NAME;
      IF v_restricao IS DISTINCT FROM 'uq_nfe_recebimentos_armazem_receb' THEN
        RAISE;
      END IF;
      SELECT * INTO v_novo FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho);
      SELECT n.numero_nfe || ' (chave ' || n.chave_acesso || ')' INTO v_outra
        FROM public.nfe_recebimentos n
       WHERE n.warehouse_id = coalesce(v_cab.warehouse_id, v_novo.warehouse_id)
         AND n.omie_id_receb = coalesce(v_cab.omie_id_receb, v_novo.omie_id_receb)
         AND n.chave_acesso <> v_chave
       LIMIT 1;
      RAISE EXCEPTION 'importar_nfe_recebimento: o recebimento % do Omie ja esta na NF % deste armazem — duas chaves para o mesmo recebimento; confira no Omie qual chave vale',
        coalesce(v_cab.omie_id_receb, v_novo.omie_id_receb), coalesce(v_outra, '<outra>')
        USING ERRCODE = 'NFE04';
    END;
    v_resultado := 'importada';
    v_inserir   := true;
  ELSE
    v_id := v_cab.id;
    SELECT count(*) INTO v_existentes FROM public.nfe_recebimento_itens WHERE nfe_recebimento_id = v_id;
    -- O payload fala do MESMO recebimento? Armazém e id do recebimento no Omie compatíveis (NULL de um
    -- lado é metadado ausente, não conflito). Vale ANTES de qualquer sucesso — reparo OU certificado:
    -- conjunto igual com cabeçalho de outro armazém não é "já importada". Conflito é divergência.
    SELECT * INTO v_novo FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho);
    IF (v_novo.warehouse_id IS NOT NULL AND v_novo.warehouse_id IS DISTINCT FROM v_cab.warehouse_id)
       OR (v_novo.omie_id_receb IS NOT NULL AND v_cab.omie_id_receb IS NOT NULL
           AND v_novo.omie_id_receb IS DISTINCT FROM v_cab.omie_id_receb) THEN
      RETURN jsonb_build_object('resultado', 'divergente', 'id', v_id, 'itens', v_existentes, 'esperados', v_n,
                                'motivo', 'cabecalho de outro armazem ou outro recebimento do Omie');
    END IF;
    IF v_existentes = 0 THEN
      -- Reparável = ainda não entrou na conferência/efetivação e ninguém o tocou (os 4 sinais NULL).
      IF NOT (v_cab.status = 'pendente'
              AND v_cab.conferente_id IS NULL AND v_cab.conferido_at IS NULL
              AND v_cab.efetivado_at IS NULL AND v_cab.efetivacao_lock_at IS NULL) THEN
        v_motivo := CASE WHEN v_cab.status IS DISTINCT FROM 'pendente' THEN 'status ' || v_cab.status
                         ELSE 'em uso (conferencia ou efetivacao em curso)' END;
        RETURN jsonb_build_object('resultado', 'bloqueada', 'id', v_id, 'itens', 0, 'motivo', v_motivo);
      END IF;
      -- Recebimento 1.5-C2b-i (P0.2): CNPJ e emissão são a premissa da conversão — o reparo não os troca
      -- calado. Payload com outro CNPJ (só dígitos) ou outra emissão = NFE05 (dado), antes dos itens.
      IF (nullif(regexp_replace(coalesce(v_novo.cnpj_emitente, ''), '[^0-9]', '', 'g'), '') IS NOT NULL
          AND nullif(regexp_replace(coalesce(v_novo.cnpj_emitente, ''), '[^0-9]', '', 'g'), '')
              IS DISTINCT FROM nullif(regexp_replace(coalesce(v_cab.cnpj_emitente, ''), '[^0-9]', '', 'g'), ''))
         OR (v_novo.data_emissao IS NOT NULL AND v_novo.data_emissao IS DISTINCT FROM v_cab.data_emissao) THEN
        RAISE EXCEPTION 'importar_nfe_recebimento: reparo com CNPJ do emitente ou data de emissao diferentes dos importados — confira a NF no Omie'
          USING ERRCODE = 'NFE05';
      END IF;
      -- Metadados AUSENTES no cabeçalho são preenchidos pelo payload (procedência: o mesmo lock e o
      -- mesmo Omie); os presentes não mudam.
      BEGIN
        UPDATE public.nfe_recebimentos
           SET omie_id_receb   = coalesce(omie_id_receb, v_novo.omie_id_receb),
               omie_nfe_id     = coalesce(omie_nfe_id, v_novo.omie_nfe_id),
               xml_completo    = coalesce(xml_completo, v_novo.xml_completo),
               reparada_origem = p_origem,
               reparada_em     = now()
         WHERE id = v_id;
      EXCEPTION WHEN unique_violation THEN
        -- Recebimento 1.5-C2a: o mesmo recebimento do Omie em OUTRA chave deste armazém (NF gêmea) é
        -- erro de DADO (NFE04, registrado em nfe_importacao_falhas), nunca infra. Outra unicidade relança.
        GET STACKED DIAGNOSTICS v_restricao = CONSTRAINT_NAME;
        IF v_restricao IS DISTINCT FROM 'uq_nfe_recebimentos_armazem_receb' THEN
          RAISE;
        END IF;
        SELECT * INTO v_novo FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho);
        SELECT n.numero_nfe || ' (chave ' || n.chave_acesso || ')' INTO v_outra
          FROM public.nfe_recebimentos n
         WHERE n.warehouse_id = coalesce(v_cab.warehouse_id, v_novo.warehouse_id)
           AND n.omie_id_receb = coalesce(v_cab.omie_id_receb, v_novo.omie_id_receb)
           AND n.chave_acesso <> v_chave
         LIMIT 1;
        RAISE EXCEPTION 'importar_nfe_recebimento: o recebimento % do Omie ja esta na NF % deste armazem — duas chaves para o mesmo recebimento; confira no Omie qual chave vale',
          coalesce(v_cab.omie_id_receb, v_novo.omie_id_receb), coalesce(v_outra, '<outra>')
          USING ERRCODE = 'NFE04';
      END;
      v_resultado := 'reparada';
      v_inserir   := true;
    ELSE
      -- Com itens gravados, "já importada" exige o MESMO CONJUNTO (sequência, código do produto,
      -- quantidade da NF-e) — cardinalidade igual com conteúdo diferente é outra obrigação de
      -- conferência. Diferença em qualquer direção é `divergente`: não apaga, não completa, não
      -- certifica.
      WITH payload AS (
        SELECT r.sequencia, btrim(coalesce(r.codigo_produto, '')) AS codigo, r.quantidade_nfe
          FROM jsonb_populate_recordset(NULL::public.nfe_recebimento_itens, p_itens) AS r
      ), banco AS (
        SELECT i.sequencia, btrim(coalesce(i.codigo_produto, '')) AS codigo, i.quantidade_nfe
          FROM public.nfe_recebimento_itens AS i
         WHERE i.nfe_recebimento_id = v_id
      )
      SELECT count(*) INTO v_diferentes
        FROM ((TABLE payload EXCEPT TABLE banco) UNION ALL (TABLE banco EXCEPT TABLE payload)) AS d;
      IF v_existentes IS DISTINCT FROM v_n OR v_diferentes > 0 THEN
        RETURN jsonb_build_object('resultado', 'divergente', 'id', v_id, 'itens', v_existentes, 'esperados', v_n,
                                  'motivo', CASE WHEN v_existentes IS DISTINCT FROM v_n THEN 'cardinalidade' ELSE 'conteudo dos itens' END);
      END IF;
      RETURN jsonb_build_object('resultado', 'ja_importada', 'id', v_id, 'itens', v_existentes);
    END IF;
  END IF;

  IF v_inserir THEN
    -- Conversão (Recebimento 1.1, db/2026-12-14-recebimento-conversao-versionada.sql): a RPC DECIDE
    -- unidade_estoque/quantidade_convertida/quantidade_esperada pelo resolvedor — o que o payload
    -- trouxer nessas colunas é IGNORADO (a edge antiga ainda manda o smartRound legado). A evidência
    -- do Omie vem crua em `evidencia_omie` de cada item (chave que o recordset não conhece).
    SELECT w.code, nullif(regexp_replace(coalesce(r.cnpj_emitente, ''), '[^0-9]', '', 'g'), ''), r.data_emissao
      INTO v_conta, v_cnpj, v_emissao
      FROM public.nfe_recebimentos AS r
      LEFT JOIN public.warehouses AS w ON w.id = r.warehouse_id
     WHERE r.id = v_id;
    -- Colunas explícitas: chave desconhecida no JSON (id, nfe_recebimento_id, …) é ignorada; o `id`
    -- vem do default. Conferência nasce zerada e pendente — o payload não manda nisso. Tipo que não
    -- cabe (ncm > 8, descricao NULL) aborta a transação INTEIRA: nunca cabeçalho sem itens.
    INSERT INTO public.nfe_recebimento_itens (
      nfe_recebimento_id, sequencia, codigo_produto, descricao, ncm, ean, unidade_nfe, quantidade_nfe,
      valor_unitario, valor_total, unidade_estoque, quantidade_convertida, quantidade_conferida,
      quantidade_esperada, status_item, produto_omie_id, conversao_status, conversao_id, conversao_evidencia
    )
    SELECT v_id, r.sequencia, r.codigo_produto, r.descricao, r.ncm, r.ean, r.unidade_nfe, r.quantidade_nfe,
           r.valor_unitario, r.valor_total, d.r_unidade_estoque, d.r_quantidade_convertida, 0,
           d.r_quantidade_esperada, 'pendente', r.produto_omie_id, d.r_status, d.r_conversao_id, d.r_evidencia
      FROM jsonb_array_elements(p_itens) AS e(el)
      CROSS JOIN LATERAL jsonb_populate_record(NULL::public.nfe_recebimento_itens, e.el) AS r
      CROSS JOIN LATERAL public.recebimento_resolver_conversao(
        v_conta, r.produto_omie_id, v_cnpj, r.quantidade_nfe, v_emissao, e.el -> 'evidencia_omie') AS d;
    -- A chave importou: o registro de falha (se houver) sai na MESMA transação.
    DELETE FROM public.nfe_importacao_falhas WHERE chave_acesso = v_chave;
  END IF;

  RETURN jsonb_build_object('resultado', v_resultado, 'id', v_id, 'itens', v_n);
END
$function$;

-- ── 10. RLS do ledger por armazém ──
DROP POLICY IF EXISTS staff_select_nfe_efetivacao_tentativas ON public.nfe_efetivacao_tentativas;
DROP POLICY IF EXISTS select_nfe_efetivacao_por_armazem ON public.nfe_efetivacao_tentativas;
CREATE POLICY select_nfe_efetivacao_por_armazem ON public.nfe_efetivacao_tentativas
  FOR SELECT TO authenticated USING (public.recebimento_pode_nfe(nfe_recebimento_id));

-- ── 11. ACL por ALLOWLIST nas funções novas ──
DO $acl$
DECLARE
  r record;
  g record;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)', true),
      ('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz,bigint)', true),
      ('public.registrar_intencao_escrita_nfe(uuid,timestamptz,bigint,uuid,integer,text,jsonb,uuid,text)', true),
      ('public.autorizar_envio_concluir_nfe(uuid,timestamptz,bigint,uuid,uuid)', true),
      ('public.registrar_concluir_nao_enviado_nfe(uuid,timestamptz,bigint,uuid,integer,uuid,text,uuid,text)', true),
      ('public.omie_tregua_reservar(text,text,jsonb,uuid,uuid)', true),
      ('public.omie_tregua_liberar(text,text,jsonb,uuid,uuid,boolean,boolean)', true),
      ('public.recebimento_encerrar_retomada_nfe(uuid,text,uuid)', false),
      ('public.omie_tregua_canonizar(text,text,jsonb)', false)
    ) AS t(assinatura, service_role)
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', to_regprocedure(r.assinatura));
    FOR g IN
      SELECT DISTINCT a.grantee
        FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
       WHERE p.oid = to_regprocedure(r.assinatura)
         AND a.grantee <> 0 AND a.grantee <> p.proowner
    LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', to_regprocedure(r.assinatura), g.grantee::regrole::text);
    END LOOP;
    IF r.service_role THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', to_regprocedure(r.assinatura));
    END IF;
  END LOOP;
END
$acl$;

-- ── 12. PÓS ───────────────────────────────────────────────────────────
DO $pos$
DECLARE
  r record;
  v_md5 text;
  v_fora text;
  v_papel text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)', 'b4c795e5bd383eb8e3a0ca4ce15b7e1c'),
      ('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)', 'f7829a06c0cbc406a9d1c33c71e4cd25'),
      ('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', '31147166fb54b513fb534a5f5115992e'),
      ('public.nfe_efetivacao_guarda_intencao()', 'e0f1f26c8883823ca5274a30842d0d08'),
      ('public.importar_nfe_recebimento(jsonb,jsonb,text)', 'a6881bc283d5ec9a596d92a0e1e95ace'),
      ('public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)', '0e1b0822abe9ec7ae82775835cebf7da'),
      ('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz,bigint)', '71fb9979a80c898686bed3d5d99a331c'),
      ('public.registrar_intencao_escrita_nfe(uuid,timestamptz,bigint,uuid,integer,text,jsonb,uuid,text)', 'b90ff3dcf4923998f94be6f7e51721ec'),
      ('public.autorizar_envio_concluir_nfe(uuid,timestamptz,bigint,uuid,uuid)', 'b3326c16e1ce3a71877d0fc1878911bc'),
      ('public.registrar_concluir_nao_enviado_nfe(uuid,timestamptz,bigint,uuid,integer,uuid,text,uuid,text)', '45815bc8063573271abd6a0329addd96'),
      ('public.recebimento_encerrar_retomada_nfe(uuid,text,uuid)', 'b87aa71f7a3c83534dd8db79572b57c9'),
      ('public.omie_tregua_canonizar(text,text,jsonb)', '4bb8a5348344351a9cd3ddaa1b76c65d'),
      ('public.omie_tregua_reservar(text,text,jsonb,uuid,uuid)', '5c88c866ac32ada4ca67f1f6ce3e1da4'),
      ('public.omie_tregua_liberar(text,text,jsonb,uuid,uuid,boolean,boolean)', '3a23ecd051149035a7df2d2d90631833'),
      ('public.nfe_efetivacao_controle_guarda()', '0bf360308534078cf17b0d24fded0660'),
      ('public.nfe_premissa_fiscal_guarda()', '8a87ebcd3533bc5cf0f627dfc3763136'),
      ('public.nfe_efetivacao_guarda_insert()', 'f85ed4ad62dffc77e517892d41797881'),
      ('public.nfe_efetivacao_recusa_truncate()', '1f0e8c4b53f738deb9345acd9678f3a9'),
      ('public.nfe_concluir_decisao_imutavel()', '9c49413ca41cf9d9fa18999e4a4d6024')
    ) AS t(assinatura, md5)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'POS FALHOU: % com corpo inesperado (md5 %)', r.assinatura, coalesce(v_md5, '<ausente>');
    END IF;
  END LOOP;
  -- RPCs SECURITY DEFINER com search_path fixo.
  IF EXISTS (
    SELECT 1 FROM unnest(ARRAY[
      'public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)',
      'public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz,bigint)',
      'public.registrar_intencao_escrita_nfe(uuid,timestamptz,bigint,uuid,integer,text,jsonb,uuid,text)',
      'public.autorizar_envio_concluir_nfe(uuid,timestamptz,bigint,uuid,uuid)',
      'public.registrar_concluir_nao_enviado_nfe(uuid,timestamptz,bigint,uuid,integer,uuid,text,uuid,text)',
      'public.recebimento_encerrar_retomada_nfe(uuid,text,uuid)',
      'public.omie_tregua_reservar(text,text,jsonb,uuid,uuid)',
      'public.omie_tregua_liberar(text,text,jsonb,uuid,uuid,boolean,boolean)']) AS a(s)
    LEFT JOIN pg_catalog.pg_proc p ON p.oid = to_regprocedure(a.s)
     WHERE p.oid IS NULL OR NOT p.prosecdef OR NOT (p.proconfig @> ARRAY['search_path=public'])
  ) THEN
    RAISE EXCEPTION 'POS FALHOU: RPC sem SECURITY DEFINER ou sem search_path';
  END IF;
  -- Colunas, CHECKs (validados) e índices.
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                  AND table_name = 'nfe_recebimentos' AND column_name = 'efetivacao_epoca'
                  AND data_type = 'bigint' AND is_nullable = 'NO')
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                     AND table_name = 'nfe_efetivacao_tentativas' AND column_name = 'epoca' AND data_type = 'bigint') THEN
    RAISE EXCEPTION 'POS FALHOU: colunas de época ausentes';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_constraint
       WHERE conname IN ('ck_nfe_efetivacao_epoca', 'ck_nfe_efetivacao_prova') AND convalidated) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS FALHOU: CHECK de época/prova ausente ou não validado';
  END IF;
  IF to_regclass('public.uq_nfe_concluir_intencao') IS NOT NULL
     OR (SELECT count(*) FROM pg_catalog.pg_index i
          WHERE i.indexrelid IN (to_regclass('public.uq_nfe_concluir_intencao_epoca'),
                                 to_regclass('public.uq_nfe_concluir_intencao_execucao'),
                                 to_regclass('public.uq_nfe_consulta_pendente_execucao'),
                                 to_regclass('public.uq_nfe_consulta_resolvida_execucao'))
            AND i.indisunique AND i.indisvalid AND i.indisready) IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'POS FALHOU: índices de unicidade do ledger';
  END IF;
  -- Triggers habilitados.
  IF (SELECT count(*) FROM pg_catalog.pg_trigger
       WHERE NOT tgisinternal AND tgenabled = 'O' AND tgname IN (
         'trg_nfe_efetivacao_controle_guarda', 'trg_nfe_premissa_fiscal_guarda', 'trg_nfe_efetivacao_guarda_insert',
         'trg_nfe_efetivacao_guarda_intencao', 'trg_nfe_efetivacao_recusa_truncate', 'trg_nfe_recebimentos_recusa_truncate',
         'trg_nfe_concluir_decisao_imutavel', 'trg_nfe_concluir_decisao_recusa_truncate')) IS DISTINCT FROM 8 THEN
    RAISE EXCEPTION 'POS FALHOU: triggers de guarda ausentes ou desabilitados';
  END IF;
  -- RLS: ligada no ledger, só a policy de SELECT por armazém; tabelas novas com RLS e sem grant.
  IF NOT (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.nfe_efetivacao_tentativas'::regclass)
     OR (SELECT string_agg(polname || ':' || polcmd::text, ',') FROM pg_catalog.pg_policy
          WHERE polrelid = 'public.nfe_efetivacao_tentativas'::regclass) IS DISTINCT FROM 'select_nfe_efetivacao_por_armazem:r' THEN
    RAISE EXCEPTION 'POS FALHOU: policies do ledger inesperadas';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.nfe_concluir_decisao'::regclass)
     OR NOT (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.omie_tregua_parametro'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: tabela nova sem RLS';
  END IF;
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles
                  WHERE rolname IN ('anon', 'authenticated', 'service_role', 'sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai')
  LOOP
    IF has_table_privilege(v_papel, 'public.nfe_concluir_decisao', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
       OR has_table_privilege(v_papel, 'public.omie_tregua_parametro', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE') THEN
      RAISE EXCEPTION 'POS FALHOU: % tem privilégio em tabela privada nova', v_papel;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'claude_ro')
     AND (NOT has_table_privilege('claude_ro', 'public.nfe_concluir_decisao', 'SELECT')
          OR NOT has_table_privilege('claude_ro', 'public.omie_tregua_parametro', 'SELECT')
          OR has_table_privilege('claude_ro', 'public.nfe_concluir_decisao', 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
          OR has_table_privilege('claude_ro', 'public.omie_tregua_parametro', 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')) THEN
    RAISE EXCEPTION 'POS FALHOU: claude_ro deveria só LER (SELECT) as tabelas privadas novas';
  END IF;
  -- ACL das funções novas: allowlist provada pela ACL viva e pelo privilégio efetivo.
  FOR r IN
    SELECT * FROM (VALUES
      ('public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)', true),
      ('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz,bigint)', true),
      ('public.registrar_intencao_escrita_nfe(uuid,timestamptz,bigint,uuid,integer,text,jsonb,uuid,text)', true),
      ('public.autorizar_envio_concluir_nfe(uuid,timestamptz,bigint,uuid,uuid)', true),
      ('public.registrar_concluir_nao_enviado_nfe(uuid,timestamptz,bigint,uuid,integer,uuid,text,uuid,text)', true),
      ('public.omie_tregua_reservar(text,text,jsonb,uuid,uuid)', true),
      ('public.omie_tregua_liberar(text,text,jsonb,uuid,uuid,boolean,boolean)', true),
      ('public.recebimento_encerrar_retomada_nfe(uuid,text,uuid)', false),
      ('public.omie_tregua_canonizar(text,text,jsonb)', false)
    ) AS t(assinatura, service_role)
  LOOP
    SELECT string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END, ',')
      INTO v_fora
      FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     WHERE p.oid = to_regprocedure(r.assinatura)
       AND a.privilege_type = 'EXECUTE'
       AND a.grantee <> p.proowner
       AND NOT (r.service_role AND a.grantee = 'service_role'::regrole);
    IF v_fora IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de % fora da allowlist: %', r.assinatura, v_fora;
    END IF;
    FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles
                    WHERE rolname IN ('anon', 'authenticated', 'sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai', 'claude_ro')
    LOOP
      IF has_function_privilege(v_papel, to_regprocedure(r.assinatura), 'EXECUTE') THEN
        RAISE EXCEPTION 'POS FALHOU: % executa %', v_papel, r.assinatura;
      END IF;
    END LOOP;
    IF has_function_privilege('service_role', to_regprocedure(r.assinatura), 'EXECUTE') IS DISTINCT FROM r.service_role THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de service_role em % deveria ser %', r.assinatura, r.service_role;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('service_role', 'public.importar_nfe_recebimento(jsonb,jsonb,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: service_role perdeu EXECUTE numa função recriada';
  END IF;
  RAISE NOTICE 'recebimento 1.5-C2b-i: época, ledger com prova, intenção, decisão, encerramento, trégua, premissa e RLS ok';
END
$pos$;
