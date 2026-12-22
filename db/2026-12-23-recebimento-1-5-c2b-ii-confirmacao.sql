-- ============================================================
-- Recebimento Fase 1.5-C2b-ii — confirmação durável do Concluir, juiz no banco e cron. Money-path (estoque/fiscal).
-- Desenho v3 (3ª revisão), Fable 2x. Idempotente; a transação é do executor (`bun run db:aplicar`).
-- Aplicar DEPOIS de db/2026-12-22-recebimento-aceite-divergencia.sql e ANTES da edge v2.6.
--
--   1. `nfe_recebimentos.confirmacao_intencao_id` + `nfe_confirmacao` + `nfe_confirmacao_job` (privadas).
--   2. `autorizar_envio_concluir_nfe` arma a confirmação na transação que autoriza o envio.
--   3. Guarda RCB31: NF armada só muda de status por função do dono.
--   4. `resolver_confirmacao_nfe`: compara a leitura do Omie com a intenção pela régua única
--      (`nfe_confrontar_itens_recebimento`). RCB30 leitura fora do contrato · RCB32 intenção/estado.
--      NULL = posse perdida ou despacho velho.
--   5. Reserva, fechamento e liberação do cron; jobs de despacho e coleta, um vigiando o outro.
-- Não escreve no Omie nem liga a escrita. PRÉ por md5: aborta se alguém recriou uma destas funções depois.
-- ============================================================
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.nfe_recebimentos, public.nfe_efetivacao_tentativas, public.nfe_concluir_decisao IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE r record; v_md5 text;
BEGIN
  IF to_regprocedure('public.nfe_confrontar_itens_recebimento(jsonb,jsonb)') IS NULL
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute WHERE attrelid = 'public.nfe_recebimentos'::regclass
                       AND attname = 'divergencia_aceita_em' AND NOT attisdropped) THEN
    RAISE EXCEPTION 'PRE FALHOU: aplique antes db/2026-12-22-recebimento-aceite-divergencia.sql';
  END IF;
  IF to_regprocedure('cron.schedule(text,text,text)') IS NULL
     OR to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') IS NULL
     OR to_regclass('vault.decrypted_secrets') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: pg_cron, pg_net ou vault ausente';
  END IF;
  FOR r IN SELECT * FROM (VALUES
      ('public.nfe_efetivacao_controle_guarda()', '0bf360308534078cf17b0d24fded0660', 'be890ae4eb40684bc8c0df16d53bb827'),
      ('public.autorizar_envio_concluir_nfe(uuid,timestamptz,bigint,uuid,uuid)', 'b3326c16e1ce3a71877d0fc1878911bc', '088dab75eb0f82cc2c48b0237eb57424'),
      ('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', 'a1fe1059feea29a21ce92cbabea47dad', 'b92007155a37112b16920786716abbc7'),
      ('public.nfe_confrontar_itens_recebimento(jsonb,jsonb)', 'bd2cc111444a11e449c40501bec2eceb', 'bd2cc111444a11e449c40501bec2eceb')
    ) AS t(assinatura, predecessor, propria)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.predecessor, r.propria) THEN
      RAISE EXCEPTION 'PRE FALHOU: corpo vivo de % (%) não é o predecessor revisado nem o desta migration', r.assinatura, coalesce(v_md5, 'ausente');
    END IF;
  END LOOP;
  -- Envio já autorizado antes desta migration não teria confirmação armada: parar e decidir caso a caso.
  IF to_regclass('public.nfe_confirmacao') IS NULL
     AND EXISTS (SELECT 1 FROM public.nfe_concluir_decisao WHERE decisao = 'envio_autorizado') THEN
    RAISE EXCEPTION 'PRE FALHOU: há Concluir autorizado sem confirmação armada';
  END IF;
END
$pre$;

-- ── 1. Estado ──
ALTER TABLE public.nfe_recebimentos ADD COLUMN IF NOT EXISTS confirmacao_intencao_id uuid
  REFERENCES public.nfe_efetivacao_tentativas(id) ON DELETE RESTRICT;
COMMENT ON COLUMN public.nfe_recebimentos.confirmacao_intencao_id IS
  'Concluir autorizado cuja confirmação está em aberto: enquanto preenchida, status e efetivado_at só mudam por função do dono. Fica preenchida em NF com divergência aceita.';

CREATE TABLE IF NOT EXISTS public.nfe_confirmacao (
  intencao_id         uuid PRIMARY KEY REFERENCES public.nfe_efetivacao_tentativas(id) ON DELETE RESTRICT,
  nfe_recebimento_id  uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE RESTRICT,
  estado              text NOT NULL DEFAULT 'aguardando' CHECK (estado IN ('aguardando', 'divergente', 'confirmada', 'encerrada')),
  armada_em           timestamptz NOT NULL,
  resolvida_em        timestamptz,
  verificacoes        integer NOT NULL DEFAULT 0 CHECK (verificacoes >= 0),
  sem_verificacao     integer NOT NULL DEFAULT 0 CHECK (sem_verificacao >= 0),
  falhas_transporte   integer NOT NULL DEFAULT 0 CHECK (falhas_transporte >= 0),
  ultimo_erro         text,
  proxima_em          timestamptz NOT NULL,
  despacho            uuid,
  request_id          bigint,
  despachado_em       timestamptz,
  consumido_em        timestamptz,
  parada_em           timestamptz,
  parada_motivo       text,
  parada_avisada_em   timestamptz,
  CONSTRAINT ck_nfe_confirmacao_despacho CHECK ((despacho IS NULL) = (despachado_em IS NULL) AND (consumido_em IS NULL OR despacho IS NOT NULL)),
  CONSTRAINT ck_nfe_confirmacao_parada CHECK ((parada_em IS NULL) = (parada_motivo IS NULL))
);
COMMENT ON TABLE public.nfe_confirmacao IS
  'Uma linha por Concluir autorizado. verificacoes = o Omie respondeu e não confirmou; sem_verificacao = a edge não conseguiu consultar; falhas_transporte = entregas/despachos seguidos que falharam.';
CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_confirmacao_ativa ON public.nfe_confirmacao (nfe_recebimento_id)
  WHERE estado IN ('aguardando', 'divergente');

-- Batimento dos jobs: `ultimo_ciclo_em` = terminou em condição de trabalhar; `ultima_vigia_em` = rodou.
CREATE TABLE IF NOT EXISTS public.nfe_confirmacao_job (
  job              text PRIMARY KEY CHECK (job IN ('despachar', 'coletar')),
  ultimo_ciclo_em  timestamptz NOT NULL,
  ultima_vigia_em  timestamptz NOT NULL
);
INSERT INTO public.nfe_confirmacao_job (job, ultimo_ciclo_em, ultima_vigia_em)
VALUES ('despachar', clock_timestamp(), clock_timestamp()), ('coletar', clock_timestamp(), clock_timestamp())
ON CONFLICT (job) DO NOTHING;
ALTER TABLE public.nfe_confirmacao ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.nfe_confirmacao_job ENABLE ROW LEVEL SECURITY;

-- ── 2 e 3. Funções recriadas a partir do corpo vivo ──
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
    IF current_user <> 'postgres' AND NEW.confirmacao_intencao_id IS NOT NULL THEN
      RAISE EXCEPTION 'NF nova não nasce esperando confirmação' USING ERRCODE = 'RCB31';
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
  -- Confirmação armada (1.5-C2b-ii): o estado final só sai por função do dono, comparada com a intenção.
  IF current_user <> 'postgres'
     AND (NEW.confirmacao_intencao_id IS DISTINCT FROM OLD.confirmacao_intencao_id
          OR (OLD.confirmacao_intencao_id IS NOT NULL
              AND (NEW.status IS DISTINCT FROM OLD.status OR NEW.efetivado_at IS DISTINCT FROM OLD.efetivado_at))) THEN
    RAISE EXCEPTION 'NF esperando confirmação do Omie: status e efetivação só mudam pela RPC do dono' USING ERRCODE = 'RCB31';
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
  IF v_ok IS NULL THEN
    RETURN false;
  END IF;
  -- Arma a confirmação na MESMA transação (1.5-C2b-ii): antes deste COMMIT nada pode ter saído para o Omie.
  INSERT INTO public.nfe_confirmacao (intencao_id, nfe_recebimento_id, armada_em, proxima_em)
  VALUES (p_intencao_id, p_nfe_id, clock_timestamp(), clock_timestamp() + interval '2 minutes');
  UPDATE public.nfe_recebimentos SET confirmacao_intencao_id = p_intencao_id WHERE id = p_nfe_id;
  RETURN true;
END;
$function$;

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
           'confirmacao_intencao_id', n.confirmacao_intencao_id,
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
                          'retomada_encerrada',
                          -- O aceite de divergência leva o recebido aceito, para a edge comparar depois.
                          'divergencia_aceita')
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

-- ── 4. Internas (só o dono) ──
-- Conta UMA tentativa sem confirmação e solta o despacho, por compare-and-update. false = não era mais a vez.
CREATE OR REPLACE FUNCTION public.nfe_confirmacao_contar(p_intencao_id uuid, p_despacho uuid, p_contador text, p_erro text)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  c public.nfe_confirmacao%ROWTYPE;
  v_agora timestamptz := clock_timestamp();
  v_n integer;
  v_teto integer;
  v_espera interval;
  v_causa text;
BEGIN
  SELECT * INTO c FROM public.nfe_confirmacao x
   WHERE x.intencao_id = p_intencao_id AND x.estado = 'aguardando' AND x.despacho IS NOT DISTINCT FROM p_despacho
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  CASE p_contador
    WHEN 'verificacoes' THEN
      v_n := c.verificacoes + 1; v_teto := 12; v_causa := 'o Omie não mostrou a NF recebida como foi pedida';
      v_espera := least(interval '2 minutes' * power(2, least(v_n, 20)), interval '4 hours');
    WHEN 'sem_verificacao' THEN
      v_n := c.sem_verificacao + 1; v_teto := 12; v_causa := 'o app não conseguiu consultar o Omie';
      v_espera := least(interval '5 minutes' * power(2, least(v_n, 20)), interval '1 hour');
    WHEN 'falhas_transporte' THEN
      v_n := c.falhas_transporte + 1; v_teto := 6; v_causa := 'falhas seguidas ao chamar a conferência';
      v_espera := least(interval '5 minutes' * power(2, least(v_n, 20)), interval '1 hour');
    ELSE
      RAISE EXCEPTION 'contador desconhecido: %', p_contador USING ERRCODE = '22023';
  END CASE;
  UPDATE public.nfe_confirmacao x
     SET verificacoes = CASE WHEN p_contador = 'verificacoes' THEN v_n ELSE x.verificacoes END,
         sem_verificacao = CASE WHEN p_contador = 'sem_verificacao' THEN v_n ELSE x.sem_verificacao END,
         falhas_transporte = CASE WHEN p_contador = 'falhas_transporte' THEN v_n ELSE 0 END,
         ultimo_erro = left(p_erro, 500),
         proxima_em = v_agora + v_espera,
         despacho = NULL, request_id = NULL, despachado_em = NULL, consumido_em = NULL,
         parada_em = CASE WHEN x.parada_em IS NULL AND v_n >= v_teto THEN v_agora ELSE x.parada_em END,
         parada_motivo = CASE WHEN x.parada_em IS NULL AND v_n >= v_teto THEN v_causa ELSE x.parada_motivo END
   WHERE x.intencao_id = p_intencao_id;
  RETURN true;
END;
$function$;

-- Leva à NF o motivo das paradas ainda não avisadas. NF em execução fica para o ciclo seguinte.
CREATE OR REPLACE FUNCTION public.nfe_confirmacao_avisar_paradas()
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  c_marca constant text := '[o Omie já mostrou esta NF recebida]';
  r record; v_nfe public.nfe_recebimentos%ROWTYPE; v_txt text; v_n integer := 0;
BEGIN
  FOR r IN SELECT x.intencao_id, x.nfe_recebimento_id, x.parada_motivo FROM public.nfe_confirmacao x
            WHERE x.estado = 'aguardando' AND x.parada_em IS NOT NULL AND x.parada_avisada_em IS NULL
            ORDER BY x.parada_em LIMIT 200 LOOP
    BEGIN
      SELECT * INTO v_nfe FROM public.nfe_recebimentos n WHERE n.id = r.nfe_recebimento_id
         AND (n.efetivacao_lock_at IS NULL OR n.efetivacao_lock_at < clock_timestamp() - interval '10 minutes')
         FOR UPDATE SKIP LOCKED;
      CONTINUE WHEN NOT FOUND;
      v_txt := CASE WHEN r.parada_motivo = 'cancelada no Omie'
        THEN 'concluir_recebimento: esta NF aparece cancelada no Omie — NÃO receba manualmente; confira no Omie e chame o responsável'
        ELSE format('concluir_recebimento: NÃO receba manualmente no Omie — a confirmação automática parou (%s); use "Já recebida no Omie?"', r.parada_motivo) END;
      IF left(coalesce(v_nfe.efetivacao_erro, ''), length(c_marca)) = c_marca THEN
        v_txt := c_marca || ' ' || v_txt;
      END IF;
      -- Nunca por cima do estado final, do aceite nem da orientação que o dono deixou ao encerrar.
      UPDATE public.nfe_recebimentos n SET efetivacao_erro = v_txt
       WHERE n.id = r.nfe_recebimento_id AND n.status = 'efetivacao_parcial' AND n.confirmacao_intencao_id = r.intencao_id
         AND n.divergencia_aceita_em IS NULL
         AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                          WHERE t.nfe_recebimento_id = n.id AND t.operacao = 'retomada_encerrada');
      UPDATE public.nfe_confirmacao x SET parada_avisada_em = clock_timestamp() WHERE x.intencao_id = r.intencao_id;
      v_n := v_n + 1;
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'confirmação: aviso da parada de % não gravado (%): %', r.nfe_recebimento_id, SQLSTATE, SQLERRM;
    END;
  END LOOP;
  RETURN v_n;
END;
$function$;

-- Um job vigia o outro. Só age se o PRÓPRIO batimento anterior é recente: depois de uma queda geral, os dois
-- estão velhos e ninguém pode acusar ninguém.
CREATE OR REPLACE FUNCTION public.nfe_confirmacao_vigiar(p_eu text, p_outro text, p_motivo text)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_minha timestamptz; v_dele timestamptz; v_n integer := 0; r record;
BEGIN
  SELECT j.ultima_vigia_em INTO v_minha FROM public.nfe_confirmacao_job j WHERE j.job = p_eu FOR UPDATE;
  SELECT j.ultimo_ciclo_em INTO v_dele FROM public.nfe_confirmacao_job j WHERE j.job = p_outro;
  IF v_minha >= clock_timestamp() - interval '15 minutes' AND v_dele < clock_timestamp() - interval '1 hour' THEN
    FOR r IN SELECT x.intencao_id FROM public.nfe_confirmacao x
              WHERE x.estado = 'aguardando' AND x.parada_em IS NULL
                -- Encerrada pelo dono não espera job nenhum: a coleta dá o motivo certo.
                AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                                 WHERE t.nfe_recebimento_id = x.nfe_recebimento_id AND t.operacao = 'retomada_encerrada')
              FOR UPDATE OF x SKIP LOCKED LOOP
      UPDATE public.nfe_confirmacao x SET parada_em = clock_timestamp(), parada_motivo = p_motivo
       WHERE x.intencao_id = r.intencao_id;
      v_n := v_n + 1;
    END LOOP;
  END IF;
  UPDATE public.nfe_confirmacao_job j SET ultima_vigia_em = clock_timestamp() WHERE j.job = p_eu;
  RETURN v_n;
END;
$function$;

-- ── 5. RPCs da edge (só service_role) ──
CREATE OR REPLACE FUNCTION public.reservar_confirmacao_nfe(
  p_nfe_id uuid, p_lock_ts timestamptz, p_cutoff timestamptz, p_intencao_id uuid, p_despacho uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_nfe public.nfe_recebimentos%ROWTYPE; v_epoca bigint; v_armazem text;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_cutoff IS NULL OR p_intencao_id IS NULL OR p_despacho IS NULL THEN
    RAISE EXCEPTION 'nfe, lock, corte, intenção e despacho são obrigatórios' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_nfe FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id FOR UPDATE;
  IF NOT FOUND OR v_nfe.divergencia_aceita_em IS NOT NULL OR v_nfe.status IS DISTINCT FROM 'efetivacao_parcial'
     OR v_nfe.confirmacao_intencao_id IS DISTINCT FROM p_intencao_id THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'obsoleto');
  END IF;
  PERFORM 1 FROM public.nfe_confirmacao x
   WHERE x.intencao_id = p_intencao_id AND x.nfe_recebimento_id = p_nfe_id AND x.estado = 'aguardando'
     AND x.despacho = p_despacho AND x.consumido_em IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'obsoleto');
  END IF;
  v_epoca := public.reservar_efetivacao_nfe(p_nfe_id, p_lock_ts, p_cutoff);
  IF v_epoca IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'lock');
  END IF;
  UPDATE public.nfe_confirmacao x SET consumido_em = clock_timestamp() WHERE x.intencao_id = p_intencao_id;
  SELECT w.code INTO v_armazem FROM public.warehouses w WHERE w.id = v_nfe.warehouse_id;
  RETURN jsonb_build_object('ok', true, 'epoca', v_epoca, 'tentativa', greatest(v_nfe.efetivacao_tentativas, 1),
    'omie_id_receb', v_nfe.omie_id_receb, 'chave_acesso', v_nfe.chave_acesso, 'armazem', v_armazem);
END;
$function$;

CREATE OR REPLACE FUNCTION public.fechar_despacho_confirmacao_nfe(
  p_nfe_id uuid, p_intencao_id uuid, p_despacho uuid, p_desfecho text, p_erro text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_consumido boolean;
BEGIN
  IF p_nfe_id IS NULL OR p_intencao_id IS NULL OR p_despacho IS NULL
     OR coalesce(p_desfecho, '') NOT IN ('nao_recebida', 'sem_verificacao', 'cancelada') THEN
    RAISE EXCEPTION 'nfe, intenção, despacho e desfecho (nao_recebida, sem_verificacao ou cancelada) são obrigatórios' USING ERRCODE = '22023';
  END IF;
  PERFORM 1 FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id FOR UPDATE;
  SELECT x.consumido_em IS NOT NULL INTO v_consumido FROM public.nfe_confirmacao x
   WHERE x.intencao_id = p_intencao_id AND x.nfe_recebimento_id = p_nfe_id AND x.estado = 'aguardando' AND x.despacho = p_despacho
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  -- Quem não consumiu o despacho não consultou o Omie: só pode dizer que não verificou.
  IF NOT v_consumido AND p_desfecho <> 'sem_verificacao' THEN
    RAISE EXCEPTION 'despacho não consumido não prova consulta ao Omie' USING ERRCODE = 'RCB32';
  END IF;
  IF p_desfecho = 'cancelada' THEN
    UPDATE public.nfe_confirmacao x
       SET parada_em = coalesce(x.parada_em, clock_timestamp()), parada_motivo = coalesce(x.parada_motivo, 'cancelada no Omie'),
           falhas_transporte = 0, ultimo_erro = left(p_erro, 500),
           despacho = NULL, request_id = NULL, despachado_em = NULL, consumido_em = NULL
     WHERE x.intencao_id = p_intencao_id;
    RETURN true;
  END IF;
  RETURN public.nfe_confirmacao_contar(p_intencao_id, p_despacho,
    CASE p_desfecho WHEN 'nao_recebida' THEN 'verificacoes' ELSE 'sem_verificacao' END, p_erro);
END;
$function$;

CREATE OR REPLACE FUNCTION public.liberar_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
BEGIN
  UPDATE public.nfe_recebimentos n SET efetivacao_lock_at = NULL
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca;
  RETURN FOUND;
END;
$function$;

CREATE OR REPLACE FUNCTION public.resolver_confirmacao_nfe(
  p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint, p_execucao_id uuid, p_tentativa integer,
  p_intencao_id uuid, p_leitura jsonb, p_despacho uuid, p_executado_por uuid, p_versao text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  c_marca constant text := '[o Omie já mostrou esta NF recebida]';
  c_chaves constant text[] := ARRAY['cCancelada', 'cChaveNfe', 'cEtapa', 'cRecebido', 'chaveConflitante', 'itensOmie', 'nIdReceb'];
  v_nfe public.nfe_recebimentos%ROWTYPE;
  c public.nfe_confirmacao%ROWTYPE;
  v_code text; v_itens jsonb; v_chaves text[]; v_conf jsonb;
  v_dif jsonb; v_inc jsonb; v_desfecho text; v_erro text; v_agora timestamptz; v_det jsonb;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_epoca IS NULL OR p_execucao_id IS NULL OR p_tentativa IS NULL
     OR p_intencao_id IS NULL OR p_versao IS NULL OR jsonb_typeof(p_leitura) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'nfe, posse, execução, tentativa, intenção, leitura e versão são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- 1. Posse: lock E época, dentro do TTL do lock.
  SELECT * INTO v_nfe FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '10 minutes' THEN
    RETURN NULL;
  END IF;
  -- 2. Estado: aceite primeiro, depois a intenção que armou.
  IF v_nfe.divergencia_aceita_em IS NOT NULL OR v_nfe.confirmacao_intencao_id IS DISTINCT FROM p_intencao_id
     OR v_nfe.status IS DISTINCT FROM 'efetivacao_parcial' THEN
    RAISE EXCEPTION 'NF em "%" não espera a confirmação da intenção %', coalesce(v_nfe.status, '<null>'), p_intencao_id USING ERRCODE = 'RCB32';
  END IF;
  SELECT * INTO c FROM public.nfe_confirmacao x WHERE x.intencao_id = p_intencao_id AND x.nfe_recebimento_id = p_nfe_id FOR UPDATE;
  IF NOT FOUND OR c.estado NOT IN ('aguardando', 'divergente') THEN
    RAISE EXCEPTION 'a confirmação da intenção % não está aberta', p_intencao_id USING ERRCODE = 'RCB32';
  END IF;
  IF p_despacho IS NOT NULL AND (c.despacho IS DISTINCT FROM p_despacho OR c.consumido_em IS NULL) THEN
    RETURN NULL;
  END IF;
  -- 3. A intenção é o Concluir desta NF, conta, recebimento e chave.
  SELECT w.code INTO v_code FROM public.warehouses w WHERE w.id = v_nfe.warehouse_id;
  SELECT t.detalhe -> 'itens' INTO v_itens FROM public.nfe_efetivacao_tentativas t
   WHERE t.id = p_intencao_id AND t.nfe_recebimento_id = p_nfe_id
     AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao'
     AND t.detalhe ->> 'conta' = upper(v_code) AND t.detalhe ->> 'chave' = v_nfe.chave_acesso
     AND t.detalhe ->> 'nIdReceb' = v_nfe.omie_id_receb::text;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'a intenção % não é o Concluir desta NF, conta, recebimento e chave', p_intencao_id USING ERRCODE = 'RCB32';
  END IF;
  -- 4. A leitura mostra ESTA NF recebida.
  SELECT array_agg(k ORDER BY k COLLATE "C") INTO v_chaves FROM jsonb_object_keys(p_leitura) AS k;
  IF v_chaves IS DISTINCT FROM c_chaves
     OR NOT coalesce(p_leitura -> 'cRecebido' = '"S"'::jsonb AND p_leitura -> 'cCancelada' = '"N"'::jsonb
                     AND p_leitura -> 'chaveConflitante' = 'false'::jsonb
                     AND p_leitura -> 'nIdReceb' = to_jsonb(v_nfe.omie_id_receb)
                     AND p_leitura -> 'cChaveNfe' = to_jsonb(v_nfe.chave_acesso::text), false) THEN
    RAISE EXCEPTION 'a leitura não mostra esta NF recebida no Omie' USING ERRCODE = 'RCB30';
  END IF;
  -- 5. A evidência foi gravada antes da decisão, por esta execução.
  IF NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                  WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'omie_recebida_vista' AND t.sucesso IS TRUE
                    AND t.execucao_id = p_execucao_id AND t.epoca = p_epoca) THEN
    RAISE EXCEPTION 'a recebida vista desta execução não está no ledger' USING ERRCODE = 'RCB30';
  END IF;
  -- 6. Régua única.
  v_conf := public.nfe_confrontar_itens_recebimento(v_itens, p_leitura -> 'itensOmie');
  v_dif := v_conf -> 'diferencas'; v_inc := v_conf -> 'inconclusivos';
  v_desfecho := CASE
    WHEN jsonb_array_length(v_dif) > 0 THEN 'divergente'
    WHEN coalesce((v_conf ->> 'integro')::boolean AND jsonb_array_length(v_inc) = 0, false) THEN 'confirmada'
    ELSE 'inconclusiva' END;
  v_agora := clock_timestamp();
  v_det := jsonb_build_object('execucao', p_execucao_id::text, 'epoca', p_epoca, 'com_intencao', true,
                              'intencao_id', p_intencao_id::text, 'desfecho', v_desfecho, 'cron', p_despacho IS NOT NULL);
  v_erro := v_nfe.efetivacao_erro;

  IF v_desfecho = 'confirmada' THEN
    UPDATE public.nfe_recebimentos
       SET status = 'efetivado', efetivado_at = v_agora, alterar_recebimento_ok = true, alterar_etapa_ok = true,
           concluir_recebimento_ok = true, efetivacao_erro = NULL, confirmacao_intencao_id = NULL
     WHERE id = p_nfe_id;
    v_erro := NULL;
  ELSIF v_desfecho = 'divergente' THEN
    -- Os campos ausentes vão junto: são eles que impedem o aceite.
    SELECT string_agg('reconsulta: ' || e.txt, ' | ' ORDER BY e.o, e.n) INTO v_erro FROM (
      SELECT 1 AS o, n, txt FROM jsonb_array_elements_text(v_dif) WITH ORDINALITY AS d(txt, n)
      UNION ALL SELECT 2, n, txt FROM jsonb_array_elements_text(v_inc) WITH ORDINALITY AS i(txt, n)) e;
    IF length(v_erro) > 500 THEN v_erro := left(v_erro, 499) || '…'; END IF;
    v_det := v_det || jsonb_build_object('diferencas', v_dif, 'inconclusivos', v_inc);
    INSERT INTO public.nfe_efetivacao_tentativas
      (nfe_recebimento_id, tentativa, operacao, sucesso, erro, fase, detalhe, execucao_id, executado_por, versao, epoca)
    VALUES (p_nfe_id, p_tentativa, 'reconciliado', false, v_erro, 'resultado', v_det, p_execucao_id, p_executado_por, p_versao, p_epoca);
    IF left(coalesce(v_nfe.efetivacao_erro, ''), length(c_marca)) = c_marca THEN v_erro := c_marca || ' ' || v_erro; END IF;
    UPDATE public.nfe_recebimentos SET efetivacao_erro = v_erro WHERE id = p_nfe_id;
  ELSE
    INSERT INTO public.nfe_efetivacao_tentativas
      (nfe_recebimento_id, tentativa, operacao, sucesso, erro, fase, detalhe, execucao_id, executado_por, versao, epoca)
    VALUES (p_nfe_id, p_tentativa, 'confirmacao_inconclusiva', false, left(v_inc ->> 0, 500), 'resultado',
            v_det || jsonb_build_object('inconclusivos', v_inc), p_execucao_id, p_executado_por, p_versao, p_epoca);
  END IF;

  IF v_desfecho = 'inconclusiva' THEN
    -- Só o cron gasta tentativa; um clique que não concluiu não aproxima a parada.
    IF p_despacho IS NOT NULL THEN
      PERFORM public.nfe_confirmacao_contar(p_intencao_id, p_despacho, 'verificacoes', v_inc ->> 0);
    END IF;
  ELSE
    UPDATE public.nfe_confirmacao x
       SET estado = v_desfecho, resolvida_em = v_agora, falhas_transporte = 0,
           despacho = NULL, request_id = NULL, despachado_em = NULL, consumido_em = NULL
     WHERE x.intencao_id = p_intencao_id;
  END IF;
  IF v_desfecho = 'confirmada' THEN
    INSERT INTO public.nfe_efetivacao_tentativas
      (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao, epoca)
    VALUES (p_nfe_id, p_tentativa, 'reconciliado', true, 'resultado', v_det, p_execucao_id, p_executado_por, p_versao, p_epoca);
  END IF;
  RETURN jsonb_build_object('desfecho', v_desfecho, 'diferencas', v_dif, 'inconclusivos', v_inc, 'efetivacao_erro', v_erro);
END;
$function$;
COMMENT ON FUNCTION public.resolver_confirmacao_nfe(uuid,timestamptz,bigint,uuid,integer,uuid,jsonb,uuid,uuid,text) IS
  'Recebimento 1.5-C2b-ii: única promoção de NF armada. confirmada → efetivado; divergente → motivo; inconclusiva → nada muda. NULL = posse perdida ou despacho velho.';

-- ── 6. Jobs ──
CREATE OR REPLACE FUNCTION public.recebimento_confirmacao_despachar()
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  c_url constant text := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-nfe-recebimento';
  v_paradas integer; v_avisos integer; v_n integer; v_segredo text; r record;
  v_despacho uuid; v_req bigint; v_ok integer := 0; v_err integer := 0; v_estado text; v_msg text;
BEGIN
  v_paradas := public.nfe_confirmacao_vigiar('despachar', 'coletar', 'a coleta das respostas não está rodando');
  -- Segredo único e não vazio. Sem ele: WARNING, nenhum despacho e NENHUM batimento (a coleta acusa em 1 h).
  -- Não lança: desfaria a vigia acima.
  SELECT count(*), max(s.decrypted_secret) INTO v_n, v_segredo FROM vault.decrypted_secrets s
   WHERE s.name = 'CRON_SECRET' AND s.decrypted_secret <> '';
  IF v_n <> 1 THEN
    RAISE WARNING 'confirmação de NF: esperava 1 CRON_SECRET no vault, achei % — nada despachado', v_n;
    v_avisos := public.nfe_confirmacao_avisar_paradas();
    RETURN jsonb_build_object('despachadas', 0, 'erros', 0, 'paradas', v_paradas, 'avisos', v_avisos, 'sem_segredo', true);
  END IF;
  -- Uma por conta (a trava do Omie é por conta), no máximo 3, da espera mais antiga para a mais nova.
  FOR r IN
    SELECT q.intencao_id, q.nfe_recebimento_id FROM (
      SELECT DISTINCT ON (upper(w.code)) x.intencao_id, x.nfe_recebimento_id, x.proxima_em
        FROM public.nfe_confirmacao x
        JOIN public.nfe_recebimentos n ON n.id = x.nfe_recebimento_id
        JOIN public.warehouses w ON w.id = n.warehouse_id
       WHERE x.estado = 'aguardando' AND x.despacho IS NULL AND x.parada_em IS NULL AND x.proxima_em <= clock_timestamp()
         AND n.status = 'efetivacao_parcial' AND n.confirmacao_intencao_id = x.intencao_id AND n.divergencia_aceita_em IS NULL
         AND (n.efetivacao_lock_at IS NULL OR n.efetivacao_lock_at < clock_timestamp() - interval '10 minutes')
         AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                          WHERE t.nfe_recebimento_id = n.id AND t.operacao = 'retomada_encerrada')
       ORDER BY upper(w.code), x.proxima_em, x.intencao_id) q
     ORDER BY q.proxima_em LIMIT 3
  LOOP
    BEGIN
      -- NF primeiro, confirmação depois; tudo reconferido com as linhas travadas.
      PERFORM 1 FROM public.nfe_recebimentos n
       WHERE n.id = r.nfe_recebimento_id AND n.status = 'efetivacao_parcial' AND n.confirmacao_intencao_id = r.intencao_id
         AND n.divergencia_aceita_em IS NULL
         AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                          WHERE t.nfe_recebimento_id = n.id AND t.operacao = 'retomada_encerrada')
         FOR UPDATE SKIP LOCKED;
      CONTINUE WHEN NOT FOUND;
      PERFORM 1 FROM public.nfe_confirmacao x
       WHERE x.intencao_id = r.intencao_id AND x.estado = 'aguardando' AND x.despacho IS NULL AND x.parada_em IS NULL
         AND x.proxima_em <= clock_timestamp()
         FOR UPDATE;
      CONTINUE WHEN NOT FOUND;
      v_despacho := gen_random_uuid();
      v_req := net.http_post(
        url := c_url,
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', v_segredo),
        body := jsonb_build_object('origem', 'cron', 'acao', 'reconciliar', 'nfe_recebimento_id', r.nfe_recebimento_id,
                                   'intencao_id', r.intencao_id, 'despacho', v_despacho),
        timeout_milliseconds := 150000);
      UPDATE public.nfe_confirmacao x
         SET despacho = v_despacho, request_id = v_req, despachado_em = clock_timestamp(), consumido_em = NULL
       WHERE x.intencao_id = r.intencao_id;
      v_ok := v_ok + 1;
    EXCEPTION WHEN OTHERS THEN
      -- O bloco desfeito levou junto o despacho e o POST. A falha conta, e no teto a NF para com motivo.
      GET STACKED DIAGNOSTICS v_estado = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
      v_err := v_err + 1;
      RAISE WARNING 'confirmação de NF: despacho de % falhou (%)', r.nfe_recebimento_id, v_estado;
      BEGIN
        PERFORM public.nfe_confirmacao_contar(r.intencao_id, NULL, 'falhas_transporte', v_estado || ': ' || v_msg);
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'confirmação de NF: falha de % não contada (%)', r.nfe_recebimento_id, SQLSTATE;
      END;
    END;
  END LOOP;
  v_avisos := public.nfe_confirmacao_avisar_paradas();
  UPDATE public.nfe_confirmacao_job j SET ultimo_ciclo_em = clock_timestamp() WHERE j.job = 'despachar';
  RETURN jsonb_build_object('despachadas', v_ok, 'erros', v_err, 'paradas', v_paradas, 'avisos', v_avisos, 'sem_segredo', false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.recebimento_confirmacao_coletar()
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_paradas integer; v_avisos integer; r record; v_nfe public.nfe_recebimentos%ROWTYPE; x public.nfe_confirmacao%ROWTYPE;
  v_http text; v_venc integer := 0; v_fech integer := 0; v_err integer := 0; v_estado text; v_msg text; v_encerrada boolean;
BEGIN
  v_paradas := public.nfe_confirmacao_vigiar('coletar', 'despachar', 'o envio automático não está rodando');
  FOR r IN
    SELECT c.intencao_id, c.nfe_recebimento_id, c.despacho
      FROM public.nfe_confirmacao c JOIN public.nfe_recebimentos n ON n.id = c.nfe_recebimento_id
     WHERE c.estado IN ('aguardando', 'divergente')
       AND (n.status IS DISTINCT FROM 'efetivacao_parcial' OR n.divergencia_aceita_em IS NOT NULL
            OR (c.estado = 'aguardando' AND coalesce(c.consumido_em, c.despachado_em) < clock_timestamp() - interval '10 minutes')
            OR (c.estado = 'aguardando' AND c.parada_avisada_em IS NULL
                AND EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                             WHERE t.nfe_recebimento_id = n.id AND t.operacao = 'retomada_encerrada')))
     ORDER BY coalesce(c.despachado_em, c.armada_em) LIMIT 200
  LOOP
    BEGIN
      SELECT * INTO v_nfe FROM public.nfe_recebimentos n WHERE n.id = r.nfe_recebimento_id
         AND (n.efetivacao_lock_at IS NULL OR n.efetivacao_lock_at < clock_timestamp() - interval '10 minutes')
         FOR UPDATE SKIP LOCKED;
      CONTINUE WHEN NOT FOUND;
      SELECT * INTO x FROM public.nfe_confirmacao c WHERE c.intencao_id = r.intencao_id AND c.estado IN ('aguardando', 'divergente') FOR UPDATE;
      CONTINUE WHEN NOT FOUND;
      -- A NF já saiu por outro caminho (aceite): nada mais a confirmar.
      IF v_nfe.status IS DISTINCT FROM 'efetivacao_parcial' OR v_nfe.divergencia_aceita_em IS NOT NULL THEN
        UPDATE public.nfe_confirmacao c
           SET estado = 'encerrada', resolvida_em = clock_timestamp(),
               despacho = NULL, request_id = NULL, despachado_em = NULL, consumido_em = NULL
         WHERE c.intencao_id = r.intencao_id;
        v_fech := v_fech + 1;
        CONTINUE;
      END IF;
      CONTINUE WHEN x.estado <> 'aguardando';
      IF coalesce(x.consumido_em, x.despachado_em) < clock_timestamp() - interval '10 minutes' THEN
        -- A resposta HTTP só explica a falha; a contagem não depende dela.
        BEGIN
          SELECT concat_ws(' ', 'HTTP', h.status_code::text, left(h.error_msg, 200)) INTO v_http FROM net._http_response h WHERE h.id = x.request_id;
        EXCEPTION WHEN OTHERS THEN v_http := NULL;
        END;
        PERFORM public.nfe_confirmacao_contar(x.intencao_id, x.despacho, 'falhas_transporte',
          CASE WHEN x.consumido_em IS NULL THEN 'a edge não assumiu a conferência' ELSE 'a conferência começou e não terminou' END
          || coalesce(' (' || v_http || ')', ''));
        v_venc := v_venc + 1;
      END IF;
      -- Encerrada pelo dono: o cron sai de cena, sem tocar na orientação que ele deixou.
      v_encerrada := EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                              WHERE t.nfe_recebimento_id = v_nfe.id AND t.operacao = 'retomada_encerrada');
      IF v_encerrada THEN
        UPDATE public.nfe_confirmacao c
           SET parada_em = coalesce(c.parada_em, clock_timestamp()), parada_motivo = 'encerrada pelo dono', parada_avisada_em = clock_timestamp()
         WHERE c.intencao_id = r.intencao_id;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_estado = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
      v_err := v_err + 1;
      RAISE WARNING 'confirmação de NF: coleta de % falhou (%)', r.nfe_recebimento_id, v_estado;
      BEGIN
        PERFORM public.nfe_confirmacao_contar(r.intencao_id, r.despacho, 'falhas_transporte', v_estado || ': ' || v_msg);
      EXCEPTION WHEN OTHERS THEN
        RAISE WARNING 'confirmação de NF: falha de % não contada (%)', r.nfe_recebimento_id, SQLSTATE;
      END;
    END;
  END LOOP;
  v_avisos := public.nfe_confirmacao_avisar_paradas();
  UPDATE public.nfe_confirmacao_job j SET ultimo_ciclo_em = clock_timestamp() WHERE j.job = 'coletar';
  RETURN jsonb_build_object('vencidas', v_venc, 'encerradas', v_fech, 'erros', v_err, 'paradas', v_paradas, 'avisos', v_avisos);
END;
$function$;

-- ── 7. ACL por allowlist ──
DO $acl$
DECLARE r record; v_papel text; v_tab text;
BEGIN
  FOREACH v_tab IN ARRAY ARRAY['public.nfe_confirmacao', 'public.nfe_confirmacao_job'] LOOP
    EXECUTE format('REVOKE ALL ON %s FROM PUBLIC', v_tab);
    FOR v_papel IN SELECT DISTINCT a.grantee::regrole::text FROM pg_catalog.pg_class c, LATERAL aclexplode(c.relacl) a
                    WHERE c.oid = v_tab::regclass AND a.grantee <> 0 AND a.grantee <> c.relowner LOOP
      EXECUTE format('REVOKE ALL ON %s FROM %s', v_tab, v_papel);
    END LOOP;
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'claude_ro') THEN
      EXECUTE format('GRANT SELECT ON %s TO claude_ro', v_tab);
    END IF;
  END LOOP;
  FOR r IN SELECT * FROM (VALUES
      ('public.reservar_confirmacao_nfe(uuid,timestamptz,timestamptz,uuid,uuid)', true),
      ('public.fechar_despacho_confirmacao_nfe(uuid,uuid,uuid,text,text)', true),
      ('public.liberar_efetivacao_nfe(uuid,timestamptz,bigint)', true),
      ('public.resolver_confirmacao_nfe(uuid,timestamptz,bigint,uuid,integer,uuid,jsonb,uuid,uuid,text)', true),
      ('public.nfe_confirmacao_contar(uuid,uuid,text,text)', false),
      ('public.nfe_confirmacao_avisar_paradas()', false),
      ('public.nfe_confirmacao_vigiar(text,text,text)', false),
      ('public.recebimento_confirmacao_despachar()', false),
      ('public.recebimento_confirmacao_coletar()', false)
    ) AS t(assinatura, service_role)
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', r.assinatura);
    FOR v_papel IN SELECT DISTINCT a.grantee::regrole::text FROM pg_catalog.pg_proc p, LATERAL aclexplode(p.proacl) a
                    WHERE p.oid = to_regprocedure(r.assinatura) AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', r.assinatura, v_papel);
    END LOOP;
    IF r.service_role THEN EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', r.assinatura); END IF;
  END LOOP;
END
$acl$;

-- ── 8. Agenda (defasada em 2 min) ──
SELECT cron.schedule('recebimento-confirmacao-despachar', '*/5 * * * *', 'SELECT public.recebimento_confirmacao_despachar()');
SELECT cron.schedule('recebimento-confirmacao-coletar', '2-59/5 * * * *', 'SELECT public.recebimento_confirmacao_coletar()');

DO $pos$
DECLARE r record; v_fora text; v_md5 text; v_tab text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.nfe_efetivacao_controle_guarda()', 'be890ae4eb40684bc8c0df16d53bb827'),
      ('public.autorizar_envio_concluir_nfe(uuid,timestamptz,bigint,uuid,uuid)', '088dab75eb0f82cc2c48b0237eb57424'),
      ('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', 'b92007155a37112b16920786716abbc7'),
      ('public.resolver_confirmacao_nfe(uuid,timestamptz,bigint,uuid,integer,uuid,jsonb,uuid,uuid,text)', 'b02d74e38678671beb48de365e30e42f'),
      ('public.reservar_confirmacao_nfe(uuid,timestamptz,timestamptz,uuid,uuid)', '739e5edbeeb120de74cc5e66d39c32e2'),
      ('public.fechar_despacho_confirmacao_nfe(uuid,uuid,uuid,text,text)', '5d496b0501c6233ed2784d5b0714f5d4'),
      ('public.liberar_efetivacao_nfe(uuid,timestamptz,bigint)', '5a5a83d47ab092b1d04720bc53af4add'),
      ('public.nfe_confirmacao_contar(uuid,uuid,text,text)', 'c2eb4f46fa306684ab10085410e147ab'),
      ('public.nfe_confirmacao_avisar_paradas()', '9ab358a54ed788bd9bd7a51a0900bc19'),
      ('public.nfe_confirmacao_vigiar(text,text,text)', 'ea02f56c6395ff90059c6d30a32a45da'),
      ('public.recebimento_confirmacao_despachar()', '9ca5b7d61a45f7d943ef4e7edf06f9a1'),
      ('public.recebimento_confirmacao_coletar()', 'a83e480b4ee879a084aadd04fa991ef6')
    ) AS t(assinatura, md5)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'POS FALHOU: corpo de % é %, esperado %', r.assinatura, coalesce(v_md5, 'ausente'), r.md5;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute WHERE attrelid = 'public.nfe_recebimentos'::regclass
                    AND attname = 'confirmacao_intencao_id' AND atttypid = 'uuid'::regtype AND NOT attisdropped) THEN
    RAISE EXCEPTION 'POS FALHOU: nfe_recebimentos.confirmacao_intencao_id ausente';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_index i WHERE i.indexrelid = to_regclass('public.uq_nfe_confirmacao_ativa') AND i.indisvalid AND i.indisunique) THEN
    RAISE EXCEPTION 'POS FALHOU: índice único da confirmação ativa';
  END IF;
  FOREACH v_tab IN ARRAY ARRAY['public.nfe_confirmacao', 'public.nfe_confirmacao_job'] LOOP
    IF NOT (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = v_tab::regclass)
       OR EXISTS (SELECT 1 FROM pg_catalog.pg_policy WHERE polrelid = v_tab::regclass) THEN
      RAISE EXCEPTION 'POS FALHOU: % sem RLS ou com policy', v_tab;
    END IF;
    SELECT string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END || '=' || a.privilege_type, ',') INTO v_fora
      FROM pg_catalog.pg_class c, LATERAL aclexplode(c.relacl) a
     WHERE c.oid = v_tab::regclass AND a.grantee <> c.relowner
       AND NOT (a.privilege_type = 'SELECT' AND a.grantee <> 0 AND a.grantee::regrole::text = 'claude_ro');
    IF v_fora IS NOT NULL THEN
      RAISE EXCEPTION 'POS FALHOU: privilégio fora da allowlist em %: %', v_tab, v_fora;
    END IF;
  END LOOP;
  -- EXECUTE: o dono e, nas quatro RPCs da edge, service_role. Nada mais, nada menos.
  FOR r IN SELECT p.oid::regprocedure::text AS f, p.proacl, p.proowner,
                  p.proname IN ('reservar_confirmacao_nfe', 'fechar_despacho_confirmacao_nfe', 'liberar_efetivacao_nfe', 'resolver_confirmacao_nfe') AS da_edge
             FROM pg_catalog.pg_proc p WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('reservar_confirmacao_nfe', 'fechar_despacho_confirmacao_nfe', 'liberar_efetivacao_nfe', 'resolver_confirmacao_nfe',
                                'nfe_confirmacao_contar', 'nfe_confirmacao_avisar_paradas', 'nfe_confirmacao_vigiar',
                                'recebimento_confirmacao_despachar', 'recebimento_confirmacao_coletar') LOOP
    SELECT coalesce(string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END, ','), '') INTO v_fora
      FROM aclexplode(coalesce(r.proacl, acldefault('f', r.proowner))) a WHERE a.grantee <> r.proowner;
    IF v_fora <> (CASE WHEN r.da_edge THEN 'service_role' ELSE '' END) THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de % está em "%"', r.f, v_fora;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM cron.job j WHERE j.active AND (j.jobname, j.schedule, j.command) IN (
        ('recebimento-confirmacao-despachar', '*/5 * * * *', 'SELECT public.recebimento_confirmacao_despachar()'),
        ('recebimento-confirmacao-coletar', '2-59/5 * * * *', 'SELECT public.recebimento_confirmacao_coletar()'))) IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS FALHOU: agenda dos dois jobs';
  END IF;
  -- As guardas e os jobs dependem de rodar como `postgres`: dono errado falharia só em runtime.
  SELECT string_agg(p.proname, ', ') INTO v_fora FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proowner <> 'postgres'::regrole
     AND p.proname IN ('nfe_efetivacao_controle_guarda', 'autorizar_envio_concluir_nfe', 'ler_estado_efetivacao_nfe',
       'resolver_confirmacao_nfe', 'reservar_confirmacao_nfe', 'fechar_despacho_confirmacao_nfe', 'liberar_efetivacao_nfe',
       'nfe_confirmacao_contar', 'nfe_confirmacao_avisar_paradas', 'nfe_confirmacao_vigiar',
       'recebimento_confirmacao_despachar', 'recebimento_confirmacao_coletar');
  IF v_fora IS NOT NULL THEN RAISE EXCEPTION 'POS FALHOU: função sem dono postgres: %', v_fora; END IF;
  SELECT string_agg(j.jobname, ', ') INTO v_fora FROM cron.job j
   WHERE j.jobname IN ('recebimento-confirmacao-despachar', 'recebimento-confirmacao-coletar') AND j.username IS DISTINCT FROM 'postgres';
  IF v_fora IS NOT NULL THEN RAISE EXCEPTION 'POS FALHOU: job que não roda como postgres: %', v_fora; END IF;
  RAISE NOTICE 'confirmação durável: estado, guarda, juiz, jobs, agenda e ACL ok';
END
$pos$;
