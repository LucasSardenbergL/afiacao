-- ============================================================
-- Recebimento Fase 1 · correção antes do D — saída para a NF travada depois do Concluir
-- Desenho: docs/superpowers/specs/2026-12-22-recebimento-saida-nf-travada-design.md. Money-path (estoque/fiscal).
-- Idempotente; a transação é do executor (`bun run db:aplicar`). Aplicar DEPOIS de
-- db/2026-12-24-tint-corante-nf-cancelada-encerrada.sql e ANTES da edge v2.8.
--
--   1. `nfe_leitura_omie_desde`: desde quando o Omie mostra a MESMA situação sem interrupção. As duas saídas exigem 60 min.
--   2. Saída A, `encerrar_nfe_cancelada_omie`: NF cancelada no Omie → 'descartado' + `cancelada_encerrada_em`.
--      RCB25 autor · RCB26 status · RCB27 pedido há < 30 min · RCB28 sem leitura desta chamada · RCB34 menos de 60 min.
--   3. Saída B, `aceitar_divergencia_recebimento_nfe` com 12 parâmetros: aceite com leitura incompleta, só com a ciência
--      de quem aceita. O 12º NÃO tem DEFAULT: com ele, a chamada de 11 chaves casaria com as duas (PGRST203).
--      A de 11 vira invólucro com `false`, para a edge no ar até o deploy.
--   4. Guardas: marca e estado final só pela RPC; linhas novas do ledger imutáveis.
-- `omie_cancelada_vista` e `encerrada_cancelada` ficam FORA de `ler_estado_efetivacao_nfe` de propósito: a edge v2.7
-- lança em operação desconhecida. Não escreve no Omie nem liga a escrita.
-- PRÉ por md5: aborta se alguém recriou uma destas funções depois.
-- ============================================================
SET LOCAL lock_timeout = '5s';
-- As duas que levam ALTER já entram no modo final: subir o lock depois derrubaria (40P01) quem está gravando a NF.
LOCK TABLE public.nfe_recebimentos, public.nfe_divergencia_aceita IN ACCESS EXCLUSIVE MODE;
LOCK TABLE public.nfe_efetivacao_tentativas IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE r record; v_md5 text;
BEGIN
  IF to_regclass('public.nfe_confirmacao') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: aplique antes db/2026-12-23-recebimento-1-5-c2b-ii-confirmacao.sql';
  END IF;
  -- O corante tem de conhecer a NF encerrada ANTES de alguém poder encerrar uma: sem isso ela some da conta.
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)')
                    AND p.prosrc LIKE '%nr.cancelada_encerrada_em IS NOT NULL THEN ''nf_cancelada_apos_conferida''%') THEN
    RAISE EXCEPTION 'PRE FALHOU: aplique antes db/2026-12-24-tint-corante-nf-cancelada-encerrada.sql';
  END IF;
  FOR r IN SELECT * FROM (VALUES
      ('public.nfe_efetivacao_guarda_insert()', '7c1ea6a5a930a1166e59aa8d687efb1d', 'ca2501f607e7b63015cddcf087adc0ac'),
      ('public.nfe_efetivacao_guarda_intencao()', '7cf9de6ad15f14445af3be2e063c0241', '860656f9459e98103ecc3c6e3a2576d5'),
      ('public.nfe_conferencia_guarda_nf()', '93127706710d65fc83ec8d205bfe6dad', '366fdaa995cff95960f231a17b473b27'),
      ('public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text)', 'fe3bdcce53f83c9f349af3fe4c5f3d4a', 'd05f3dbd0c058da5560fd51176f329c3'),
      ('public.nfe_confrontar_itens_recebimento(jsonb,jsonb)', 'bd2cc111444a11e449c40501bec2eceb', 'bd2cc111444a11e449c40501bec2eceb')
    ) AS t(assinatura, predecessor, propria)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.predecessor, r.propria) THEN
      RAISE EXCEPTION 'PRE FALHOU: corpo vivo de % (%) não é o predecessor revisado nem o desta migration', r.assinatura, coalesce(v_md5, 'ausente');
    END IF;
  END LOOP;
END
$pre$;

-- ── 1. Colunas (a primeira já veio com a do corante) ──
ALTER TABLE public.nfe_recebimentos ADD COLUMN IF NOT EXISTS cancelada_encerrada_em timestamptz;
COMMENT ON COLUMN public.nfe_recebimentos.cancelada_encerrada_em IS
  'NF cancelada no Omie depois de conferida, encerrada pelo master (status descartado). Só a RPC grava. O corante a trata como quantidade desconhecida.';
ALTER TABLE public.nfe_divergencia_aceita ADD COLUMN IF NOT EXISTS leitura_incompleta boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.nfe_divergencia_aceita.leitura_incompleta IS
  'true = o Omie não informou todos os campos. Em itens, o que faltou é null (nunca o valor do pedido).';

-- Entre a do corante e esta a coluna existe sem guarda: marca sem o ledger da RPC é forjada, e aborta.
DO $marca$
BEGIN
  IF EXISTS (SELECT 1 FROM public.nfe_recebimentos n WHERE n.cancelada_encerrada_em IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                               WHERE t.nfe_recebimento_id = n.id AND t.operacao = 'encerrada_cancelada')) THEN
    RAISE EXCEPTION 'PRE FALHOU: há NF marcada como cancelada e encerrada sem registro no ledger';
  END IF;
END
$marca$;

-- ── 2. Persistência da leitura ──
CREATE OR REPLACE FUNCTION public.nfe_leitura_omie_desde(p_nfe_id uuid, p_situacao text)
 RETURNS timestamptz
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
DECLARE
  v_desde timestamptz;
BEGIN
  IF p_nfe_id IS NULL OR coalesce(p_situacao, '') NOT IN ('cancelada', 'incompleta') THEN
    RAISE EXCEPTION 'nfe e situação (cancelada ou incompleta) são obrigatórias' USING ERRCODE = '22023';
  END IF;
  -- Toda leitura bem-sucedida deixa `consultar`; a que viu esta situação deixa ANTES a evidência, na MESMA execução.
  -- `consultar` sem evidência anterior na execução é leitura diferente: interrompe, mesmo que ela veja a situação depois.
  -- O diagnóstico não guarda o que leu: interrompe sempre (só atrasa, nunca libera antes da hora). Execução ausente (linha antiga) nunca pareia: interrompe.
  WITH leituras AS (
    SELECT t.created_at, t.execucao_id, t.operacao,
           CASE p_situacao
             WHEN 'cancelada' THEN t.operacao = 'omie_cancelada_vista'
                  AND coalesce(t.detalhe ->> 'chave' = n.chave_acesso AND t.detalhe ->> 'nIdReceb' = n.omie_id_receb::text, false)
             ELSE t.operacao = 'omie_recebida_vista' AND coalesce(t.detalhe -> 'leitura_incompleta' = 'true'::jsonb, false)
           END AS evidencia,
           coalesce(t.detalhe ->> 'recebido' = 'S', false) AS recebido
      FROM public.nfe_efetivacao_tentativas t JOIN public.nfe_recebimentos n ON n.id = t.nfe_recebimento_id
     WHERE t.nfe_recebimento_id = p_nfe_id AND t.sucesso IS TRUE
       AND t.operacao IN ('consultar', 'diagnostico', 'omie_recebida_vista', 'omie_cancelada_vista')
  ), interrupcao AS (
    SELECT max(l.created_at) AS em FROM leituras l
     WHERE NOT l.evidencia
       AND (NOT EXISTS (SELECT 1 FROM leituras e WHERE e.evidencia AND e.execucao_id = l.execucao_id
                          AND (e.created_at <= l.created_at
                               -- Recebida E cancelada na mesma resposta: a edge grava a recebida primeiro. Não é leitura diferente.
                               OR (p_situacao = 'cancelada' AND l.operacao = 'omie_recebida_vista' AND e.recebido)))
            -- Na mesma execução, uma leitura completa (ou cancelada) desmente a incompleta.
            OR (p_situacao = 'incompleta' AND l.operacao <> 'consultar'))
  )
  SELECT min(l.created_at) INTO v_desde FROM leituras l, interrupcao i
   WHERE l.evidencia AND l.created_at > coalesce(i.em, '-infinity'::timestamptz);
  RETURN v_desde;
END;
$function$;
COMMENT ON FUNCTION public.nfe_leitura_omie_desde(uuid,text) IS
  'Desde quando o Omie mostra a NF cancelada (ou recebida com leitura incompleta) sem leitura diferente no meio. NULL = nunca.';

-- ── 3. Saída A ──
CREATE OR REPLACE FUNCTION public.encerrar_nfe_cancelada_omie(
  p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint, p_execucao_id uuid, p_tentativa integer,
  p_justificativa text, p_executado_por uuid, p_versao text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_nfe public.nfe_recebimentos%ROWTYPE;
  v_evid record;
  v_desde timestamptz;
  v_recebida boolean;
  v_concluir boolean;
  v_agora timestamptz;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_epoca IS NULL OR p_execucao_id IS NULL OR p_tentativa IS NULL
     OR p_executado_por IS NULL OR p_versao IS NULL OR length(btrim(coalesce(p_justificativa, ''))) < 15 THEN
    RAISE EXCEPTION 'nfe, posse, execução, tentativa, autor, versão e justificativa (>= 15 caracteres) são obrigatórios'
      USING ERRCODE = '22023';
  END IF;
  -- 1. Posse: lock E época, a linha trancada até o COMMIT.
  SELECT * INTO v_nfe FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN NULL;
  END IF;
  -- 2. Só master, conferido no banco além do gate da edge.
  IF NOT EXISTS (SELECT 1 FROM public.user_roles u WHERE u.user_id = p_executado_por AND u.role = 'master'::public.app_role) THEN
    RAISE EXCEPTION 'só master encerra NF cancelada no Omie' USING ERRCODE = 'RCB25';
  END IF;
  -- 3. Conferida e ainda não efetivada. Efetivada que é cancelada depois já contou estoque: outra decisão.
  IF v_nfe.divergencia_aceita_em IS NOT NULL
     OR v_nfe.status IS NULL OR v_nfe.status NOT IN ('conferido', 'falha_efetivacao', 'efetivacao_parcial') THEN
    RAISE EXCEPTION 'NF em "%" não é encerrada como cancelada', coalesce(v_nfe.status, '<null>') USING ERRCODE = 'RCB26';
  END IF;
  -- 4. Nenhum pedido do app ao Omie ainda pode estar em trânsito.
  IF EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
              WHERE t.nfe_recebimento_id = p_nfe_id AND t.fase = 'intencao'
                AND t.created_at > clock_timestamp() - interval '30 minutes') THEN
    RAISE EXCEPTION 'o último pedido do app ao Omie tem menos de 30 min: espere' USING ERRCODE = 'RCB27';
  END IF;
  -- 5. O Omie mostrou ESTA NF cancelada NESTA execução.
  SELECT t.id, t.detalhe INTO v_evid FROM public.nfe_efetivacao_tentativas t
   WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'omie_cancelada_vista' AND t.sucesso IS TRUE
     AND t.execucao_id = p_execucao_id AND t.epoca = p_epoca
     AND t.detalhe ->> 'chave' = v_nfe.chave_acesso AND t.detalhe ->> 'nIdReceb' = v_nfe.omie_id_receb::text
   ORDER BY t.created_at DESC, t.id DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'o Omie não mostrou esta NF cancelada nesta chamada' USING ERRCODE = 'RCB28';
  END IF;
  -- 6. E já a mostrava há 60 min, sem desmentido: não há volta pelo app. O lock dura menos que isso, então a
  -- primeira leitura é sempre de outra execução.
  v_desde := public.nfe_leitura_omie_desde(p_nfe_id, 'cancelada');
  IF v_desde IS NULL OR v_desde > clock_timestamp() - interval '60 minutes' THEN
    RAISE EXCEPTION 'o Omie ainda não mostra esta NF cancelada há 60 min: espere e confira de novo' USING ERRCODE = 'RCB34';
  END IF;
  -- 7. Rastro de recebimento: o estoque do Omie pode ter subido antes do cancelamento.
  v_recebida := coalesce(v_evid.detalhe ->> 'recebido' = 'S', false) OR EXISTS (
    SELECT 1 FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao IN ('omie_recebida_vista', 'reconciliado'));
  v_concluir := EXISTS (
    SELECT 1 FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao'
       AND NOT EXISTS (SELECT 1 FROM public.nfe_concluir_decisao d WHERE d.intencao_id = t.id AND d.decisao = 'nao_enviado'));
  -- 8. Estado final, confirmação e ledger, com um só relógio.
  v_agora := clock_timestamp();
  UPDATE public.nfe_recebimentos
     SET status = 'descartado', cancelada_encerrada_em = v_agora, efetivado_at = NULL, confirmacao_intencao_id = NULL,
         efetivacao_erro = NULL,
         observacoes = concat_ws(E'\n', nullif(btrim(observacoes), ''),
           'Cancelada no Omie, encerrada em ' || to_char(v_agora AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI') || ': ' || btrim(p_justificativa))
   WHERE id = p_nfe_id;
  UPDATE public.nfe_confirmacao
     SET estado = 'encerrada', resolvida_em = v_agora,
         despacho = NULL, request_id = NULL, despachado_em = NULL, consumido_em = NULL
   WHERE nfe_recebimento_id = p_nfe_id AND estado IN ('aguardando', 'divergente');
  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao, epoca)
  VALUES
    (p_nfe_id, p_tentativa, 'encerrada_cancelada', true, 'resultado',
     jsonb_build_object('execucao', p_execucao_id::text, 'epoca', p_epoca, 'justificativa', btrim(p_justificativa),
                        'status_anterior', v_nfe.status, 'evidencia_id', v_evid.id, 'cancelada_desde', v_desde,
                        'recebida_no_omie', v_recebida, 'concluir_enviado', v_concluir),
     p_execucao_id, p_executado_por, p_versao, p_epoca);
  RETURN jsonb_build_object('status', 'descartado', 'encerrada_em', v_agora,
                            'recebida_no_omie', v_recebida, 'concluir_enviado', v_concluir);
END;
$function$;
COMMENT ON FUNCTION public.encerrar_nfe_cancelada_omie(uuid,timestamptz,bigint,uuid,integer,text,uuid,text) IS
  'Encerra NF que o Omie mostra cancelada há 60 min (só master). Grava descartado, a marca, a confirmação encerrada e encerrada_cancelada no ledger numa transação. NULL = posse perdida.';

-- ── 4. Saída B: aceite com leitura incompleta ──
CREATE OR REPLACE FUNCTION public.aceitar_divergencia_recebimento_nfe(
  p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint, p_execucao_id uuid, p_tentativa integer,
  p_justificativa text, p_impressao text, p_impressao_versao integer, p_lido jsonb,
  p_executado_por uuid, p_versao text, p_ciente_incompleta boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_nfe public.nfe_recebimentos%ROWTYPE;
  v_code text;
  v_ref record;
  v_evid uuid;
  v_conf jsonb;
  v_encerrada boolean;
  v_sem_desfecho boolean;
  v_agora timestamptz;
  v_incompleta boolean;
  v_itens jsonb;
  v_desde timestamptz;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_epoca IS NULL OR p_execucao_id IS NULL OR p_tentativa IS NULL
     OR p_executado_por IS NULL OR p_versao IS NULL OR p_impressao_versao IS NULL OR p_ciente_incompleta IS NULL
     OR NOT coalesce(p_impressao ~ '^[0-9a-f]{64}$', false) OR length(btrim(coalesce(p_justificativa, ''))) < 15 THEN
    RAISE EXCEPTION 'nfe, posse, execução, tentativa, autor, versão, impressão e justificativa (>= 15 caracteres) são obrigatórios'
      USING ERRCODE = '22023';
  END IF;
  -- 1. Posse: lock E época, a linha trancada até o COMMIT. Quem envia ao Omie segura este lock.
  SELECT * INTO v_nfe FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN NULL;
  END IF;
  -- 2. Só master, conferido no banco além do gate da edge.
  IF NOT EXISTS (SELECT 1 FROM public.user_roles u WHERE u.user_id = p_executado_por AND u.role = 'master'::public.app_role) THEN
    RAISE EXCEPTION 'só master aceita divergência de recebimento' USING ERRCODE = 'RCB25';
  END IF;
  -- 3. Status retomável e sem aceite anterior.
  IF v_nfe.divergencia_aceita_em IS NOT NULL
     OR v_nfe.status IS NULL OR v_nfe.status NOT IN ('efetivacao_parcial', 'falha_efetivacao') THEN
    RAISE EXCEPTION 'NF em "%" não recebe aceite de divergência', coalesce(v_nfe.status, '<null>') USING ERRCODE = 'RCB26';
  END IF;
  -- 4. Pedido do app: Concluir mais recente; senão, o último Alterar.
  SELECT t.id, t.detalhe INTO v_ref FROM public.nfe_efetivacao_tentativas t
   WHERE t.nfe_recebimento_id = p_nfe_id AND t.fase = 'intencao'
     AND t.operacao IN ('concluir_recebimento', 'alterar_recebimento')
   ORDER BY (t.operacao = 'concluir_recebimento') DESC, t.created_at DESC, t.id DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'o app não pediu nada nesta NF: reconcilie com "Já recebida no Omie?"' USING ERRCODE = 'RCB27';
  END IF;
  v_encerrada := EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                          WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'retomada_encerrada');
  -- Sem encerramento, a mesma espera dele: cobre a execução que morreu depois de enviar.
  IF NOT v_encerrada AND EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                                  WHERE t.nfe_recebimento_id = p_nfe_id AND t.fase = 'intencao'
                                    AND t.created_at > clock_timestamp() - interval '30 minutes') THEN
    RAISE EXCEPTION 'o último pedido do app ao Omie tem menos de 30 min: espere' USING ERRCODE = 'RCB27';
  END IF;
  -- 5. Toda intenção é desta conta, recebimento e chave: histórico contraditório não vira aceite.
  SELECT w.code INTO v_code FROM public.warehouses w WHERE w.id = v_nfe.warehouse_id;
  IF EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
              WHERE t.nfe_recebimento_id = p_nfe_id AND t.fase = 'intencao'
                AND NOT coalesce(t.detalhe ->> 'conta' = upper(v_code) AND t.detalhe ->> 'chave' = v_nfe.chave_acesso
                                 AND t.detalhe ->> 'nIdReceb' = v_nfe.omie_id_receb::text, false)) THEN
    RAISE EXCEPTION 'o histórico tem pedido de outra conta, recebimento ou chave' USING ERRCODE = 'RCB29';
  END IF;
  -- 6. Régua única. Leitura inconclusiva só passa com a ciência de quem aceita; completa e sem diferença é reconciliação.
  v_conf := public.nfe_confrontar_itens_recebimento(v_ref.detalhe -> 'itens', p_lido);
  v_incompleta := NOT (v_conf ->> 'integro')::boolean OR jsonb_array_length(v_conf -> 'inconclusivos') > 0;
  IF v_incompleta AND NOT p_ciente_incompleta THEN
    RAISE EXCEPTION 'leitura do Omie inconclusiva: %', left(v_conf ->> 'inconclusivos', 300) USING ERRCODE = 'RCB29';
  END IF;
  -- 7. O Omie foi lido como recebido NESTA execução, com estes números. A edge e a régua têm de concordar sobre a
  -- leitura estar completa: a marca da evidência é a da edge, `v_incompleta` é a do banco.
  SELECT t.id INTO v_evid FROM public.nfe_efetivacao_tentativas t
   WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'omie_recebida_vista' AND t.sucesso IS TRUE
     AND t.execucao_id = p_execucao_id AND t.epoca = p_epoca AND t.detalhe ->> 'impressao' = p_impressao
     AND coalesce(t.detalhe -> 'leitura_incompleta' = 'true'::jsonb, false) = v_incompleta
   ORDER BY t.created_at DESC, t.id DESC LIMIT 1;
  IF v_evid IS NULL THEN
    RAISE EXCEPTION 'o Omie não foi lido como recebido nesta chamada com estes números' USING ERRCODE = 'RCB28';
  END IF;
  -- Cancelada na mesma chamada: a saída é encerrar, nunca aceitar como recebida.
  IF EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
              WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'omie_cancelada_vista' AND t.sucesso IS TRUE
                AND t.execucao_id = p_execucao_id) THEN
    RAISE EXCEPTION 'o Omie mostrou a NF cancelada nesta chamada' USING ERRCODE = 'RCB28';
  END IF;
  v_itens := v_conf -> 'itens';
  IF v_incompleta THEN
    v_desde := public.nfe_leitura_omie_desde(p_nfe_id, 'incompleta');
    IF v_desde IS NULL OR v_desde > clock_timestamp() - interval '60 minutes' THEN
      RAISE EXCEPTION 'a leitura incompleta do Omie ainda não se repetiu por 60 min: espere e confira de novo' USING ERRCODE = 'RCB34';
    END IF;
    -- Lista quebrada: a régua não casa item nenhum. Fica o pedido, com o lido ausente — nunca o valor do pedido.
    IF NOT (v_conf ->> 'integro')::boolean THEN
      SELECT jsonb_agg(jsonb_build_object('nSequencia', e.el -> 'nSequencia', 'pedido', e.el, 'lido', NULL,
                                          'diferencas', '[]'::jsonb, 'inconclusivos', v_conf -> 'inconclusivos') ORDER BY e.ord)
        INTO v_itens FROM jsonb_array_elements(v_ref.detalhe -> 'itens') WITH ORDINALITY AS e(el, ord);
    END IF;
  ELSIF jsonb_array_length(v_conf -> 'diferencas') = 0 THEN
    RAISE EXCEPTION 'o Omie bate com o pedido: reconcilie com "Já recebida no Omie?"' USING ERRCODE = 'RCB33';
  END IF;
  v_sem_desfecho := EXISTS (
    SELECT 1 FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao'
       AND NOT EXISTS (SELECT 1 FROM public.nfe_concluir_decisao d WHERE d.intencao_id = t.id AND d.decisao = 'nao_enviado')
       AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas r
                        WHERE r.nfe_recebimento_id = p_nfe_id AND r.operacao = 'concluir_recebimento' AND r.fase = 'resultado'
                          AND r.detalhe ->> 'intencao_id' = t.id::text
                          AND (r.sucesso IS TRUE OR r.detalhe ->> 'benigno' = 'true')));
  -- 8. Aceite, estado final e ledger, com um só relógio.
  v_agora := clock_timestamp();
  INSERT INTO public.nfe_divergencia_aceita
    (nfe_recebimento_id, aceito_por, aceito_em, justificativa, execucao_id, epoca, intencao_id, evidencia_id,
     impressao, impressao_versao, itens, retomada_encerrada, concluir_sem_desfecho, versao, leitura_incompleta)
  VALUES
    (p_nfe_id, p_executado_por, v_agora, btrim(p_justificativa), p_execucao_id, p_epoca, v_ref.id, v_evid,
     p_impressao, p_impressao_versao, v_itens, v_encerrada, v_sem_desfecho, p_versao, v_incompleta);
  UPDATE public.nfe_recebimentos
     SET status = 'efetivado', efetivado_at = v_agora, divergencia_aceita_em = v_agora, efetivacao_erro = NULL
   WHERE id = p_nfe_id;
  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao, epoca)
  VALUES
    (p_nfe_id, p_tentativa, 'divergencia_aceita', true, 'resultado',
     jsonb_build_object('execucao', p_execucao_id::text, 'epoca', p_epoca, 'impressao', p_impressao,
                        'impressao_versao', p_impressao_versao, 'lido', p_lido, 'diferencas', v_conf -> 'diferencas',
                        'leitura_incompleta', v_incompleta, 'inconclusivos', v_conf -> 'inconclusivos'),
     p_execucao_id, p_executado_por, p_versao, p_epoca);
  RETURN jsonb_build_object('status', 'efetivado', 'aceito_em', v_agora, 'diferencas', v_conf -> 'diferencas',
                            'concluir_sem_desfecho', v_sem_desfecho, 'leitura_incompleta', v_incompleta);
END;
$function$;
COMMENT ON FUNCTION public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text,boolean) IS
  'Aceite de divergência com registro (só master). p_ciente_incompleta = true aceita leitura incompleta do Omie que se repete há 60 min (RCB34 antes disso). NULL = posse perdida.';

-- Invólucro para a edge v2.7. Remover depois da sonda da v2.8.
CREATE OR REPLACE FUNCTION public.aceitar_divergencia_recebimento_nfe(
  p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint, p_execucao_id uuid, p_tentativa integer,
  p_justificativa text, p_impressao text, p_impressao_versao integer, p_lido jsonb,
  p_executado_por uuid, p_versao text)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
  SELECT public.aceitar_divergencia_recebimento_nfe(p_nfe_id, p_lock_ts, p_epoca, p_execucao_id, p_tentativa,
    p_justificativa, p_impressao, p_impressao_versao, p_lido, p_executado_por, p_versao, false)
$function$;

-- ── 5. Funções recriadas a partir do corpo vivo da prod (2026-12-22) ──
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
  -- Aceite de divergência: só a RPC grava; e NF aceita nunca ganha confirmação que bateu.
  IF NEW.operacao = 'divergencia_aceita' THEN
    RAISE EXCEPTION 'aceite de divergência só pela RPC aceitar_divergencia_recebimento_nfe' USING ERRCODE = 'RCB05';
  END IF;
  IF NEW.operacao = 'encerrada_cancelada' THEN
    RAISE EXCEPTION 'encerramento de NF cancelada só pela RPC encerrar_nfe_cancelada_omie' USING ERRCODE = 'RCB05';
  END IF;
  IF NEW.operacao = 'reconciliado' AND NEW.sucesso IS TRUE
     AND EXISTS (SELECT 1 FROM public.nfe_recebimentos n
                  WHERE n.id = NEW.nfe_recebimento_id AND n.divergencia_aceita_em IS NOT NULL) THEN
    RAISE EXCEPTION 'NF com divergência aceita não é confirmação que bateu' USING ERRCODE = 'RCB33';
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

CREATE OR REPLACE FUNCTION public.nfe_efetivacao_guarda_intencao()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  c_imutaveis constant text[] := ARRAY['concluir_recebimento', 'omie_recebida_vista', 'reconciliado',
    'leitura_regressiva', 'consulta_pendente', 'consulta_resolvida', 'retomada_encerrada',
    'divergencia_aceita', 'omie_cancelada_vista', 'encerrada_cancelada'];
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

CREATE OR REPLACE FUNCTION public.nfe_conferencia_guarda_nf()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_cliente boolean := current_user IN ('authenticated', 'anon');
  v_desfecho text;
  v_editaveis constant text[] := ARRAY['pendente', 'em_conferencia', 'divergencia'];
BEGIN
  IF NOT v_cliente AND current_user <> 'service_role' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP = 'DELETE' THEN
    IF OLD.status IS NULL OR NOT (OLD.status = ANY (v_editaveis))
       OR (OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes')
       OR EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                   WHERE t.nfe_recebimento_id = OLD.id AND t.fase = 'intencao') THEN
      RAISE EXCEPTION 'NF em "%" com conferencia congelada, efetivacao em andamento ou intencao de escrita: nao e apagada', coalesce(OLD.status, '<sem status>')
        USING ERRCODE = 'REC26';
    END IF;
    RETURN OLD;
  END IF;

  -- Aceite de divergência: a marca só muda pela RPC (roda como o dono), e a NF aceita não sai do estado final.
  IF (TG_OP = 'INSERT' AND NEW.divergencia_aceita_em IS NOT NULL)
     OR (TG_OP = 'UPDATE' AND NEW.divergencia_aceita_em IS DISTINCT FROM OLD.divergencia_aceita_em)
     OR (TG_OP = 'UPDATE' AND OLD.divergencia_aceita_em IS NOT NULL
         AND (NEW.status IS DISTINCT FROM OLD.status OR NEW.efetivado_at IS DISTINCT FROM OLD.efetivado_at)) THEN
    RAISE EXCEPTION 'divergencia aceita: a marca e o estado final so mudam pela RPC do aceite'
      USING ERRCODE = 'REC25';
  END IF;

  -- Encerramento de NF cancelada no Omie: a mesma regra. Volta só por SQL do dono.
  IF (TG_OP = 'INSERT' AND NEW.cancelada_encerrada_em IS NOT NULL)
     OR (TG_OP = 'UPDATE' AND NEW.cancelada_encerrada_em IS DISTINCT FROM OLD.cancelada_encerrada_em)
     OR (TG_OP = 'UPDATE' AND OLD.cancelada_encerrada_em IS NOT NULL
         AND (NEW.status IS DISTINCT FROM OLD.status OR NEW.efetivado_at IS DISTINCT FROM OLD.efetivado_at)) THEN
    RAISE EXCEPTION 'NF cancelada encerrada: a marca e o estado final so mudam pela RPC do encerramento'
      USING ERRCODE = 'REC25';
  END IF;

  IF NOT v_cliente THEN
    -- service_role: a efetivação e a reconciliação gravam os seus resultados; voltar à conferência
    -- ou se declarar conferida, nunca.
    IF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status THEN
      IF NEW.status = 'conferido' THEN
        RAISE EXCEPTION 'conferido so pela finalizacao da conferencia' USING ERRCODE = 'REC22';
      END IF;
      IF NEW.status = ANY (v_editaveis) AND NOT (coalesce(OLD.status, '') = ANY (v_editaveis)) THEN
        RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e nao volta a conferencia', coalesce(OLD.status, '<sem status>')
          USING ERRCODE = 'REC20';
      END IF;
    END IF;
    -- Autoria congelada também para a edge (Codex re-verificação P2): nenhum escritor service grava
    -- conferente/data (o importador só os LÊ como sinal de uso).
    IF TG_OP = 'UPDATE'
       AND (NEW.conferente_id IS DISTINCT FROM OLD.conferente_id OR NEW.conferido_at IS DISTINCT FROM OLD.conferido_at)
       AND (NOT (coalesce(OLD.status, '') = ANY (v_editaveis))
            OR (OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes')) THEN
      RAISE EXCEPTION 'conferencia congelada: a autoria da conferencia nao muda pela edge'
        USING ERRCODE = 'REC20';
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF coalesce(NEW.status, 'pendente') <> 'pendente'
       OR NEW.efetivacao_lock_at IS NOT NULL OR NEW.efetivado_at IS NOT NULL
       OR coalesce(NEW.alterar_recebimento_ok, false) OR coalesce(NEW.alterar_etapa_ok, false)
       OR coalesce(NEW.concluir_recebimento_ok, false) OR coalesce(NEW.efetivacao_tentativas, 0) <> 0 THEN
      RAISE EXCEPTION 'NF nova pelo app nasce pendente e sem estado de efetivacao'
        USING ERRCODE = 'REC25';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.efetivacao_lock_at IS DISTINCT FROM OLD.efetivacao_lock_at
     OR NEW.alterar_recebimento_ok IS DISTINCT FROM OLD.alterar_recebimento_ok
     OR NEW.alterar_etapa_ok IS DISTINCT FROM OLD.alterar_etapa_ok
     OR NEW.concluir_recebimento_ok IS DISTINCT FROM OLD.concluir_recebimento_ok
     OR NEW.efetivacao_tentativas IS DISTINCT FROM OLD.efetivacao_tentativas
     OR NEW.efetivado_at IS DISTINCT FROM OLD.efetivado_at
     OR NEW.efetivacao_erro IS DISTINCT FROM OLD.efetivacao_erro
     OR NEW.omie_id_receb IS DISTINCT FROM OLD.omie_id_receb
     OR NEW.omie_nfe_id IS DISTINCT FROM OLD.omie_nfe_id
     OR NEW.chave_acesso IS DISTINCT FROM OLD.chave_acesso
     OR NEW.warehouse_id IS DISTINCT FROM OLD.warehouse_id THEN
    RAISE EXCEPTION 'estado de efetivacao e identidade da NF so mudam pela efetivacao, nunca pelo app'
      USING ERRCODE = 'REC25';
  END IF;
  -- Autoria da conferência congelada junto com ela (Codex código P1: o front antigo, repetindo a
  -- finalização direta, sobrescrevia conferente e data, inclusive com lock vivo).
  IF (NEW.conferente_id IS DISTINCT FROM OLD.conferente_id OR NEW.conferido_at IS DISTINCT FROM OLD.conferido_at)
     AND (NOT (coalesce(OLD.status, '') = ANY (v_editaveis))
          OR (OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes')) THEN
    RAISE EXCEPTION 'conferencia congelada: a autoria da conferencia nao muda mais'
      USING ERRCODE = 'REC20';
  END IF;
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  IF OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: o status nao muda ate ela terminar'
      USING ERRCODE = 'REC21';
  END IF;
  IF OLD.status IS NULL OR NOT (OLD.status = ANY (v_editaveis)) THEN
    RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e nao volta pela tela', coalesce(OLD.status, '<sem status>')
      USING ERRCODE = 'REC20';
  END IF;
  IF NEW.status IN ('em_conferencia', 'divergencia') THEN
    RETURN NEW;
  END IF;
  IF NEW.status = 'conferido' THEN
    v_desfecho := public.nfe_conferencia_desfecho(NEW.id);
    IF v_desfecho IS DISTINCT FROM 'conferido' THEN
      RAISE EXCEPTION 'conferencia nao finalizada: %', coalesce(v_desfecho, '<sem desfecho>')
        USING ERRCODE = 'REC23';
    END IF;
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'status "%" nao e gravado pela tela', coalesce(NEW.status, '<null>')
    USING ERRCODE = 'REC22';
END
$function$;

-- ── 6. EXECUTE por allowlist ──
DO $acl$
DECLARE v_assinatura text; v_papel text;
BEGIN
  FOREACH v_assinatura IN ARRAY ARRAY[
      'public.nfe_leitura_omie_desde(uuid,text)',
      'public.encerrar_nfe_cancelada_omie(uuid,timestamptz,bigint,uuid,integer,text,uuid,text)',
      'public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text,boolean)',
      'public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text)']
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', v_assinatura);
    FOR v_papel IN SELECT DISTINCT a.grantee::regrole::text FROM pg_catalog.pg_proc p, LATERAL aclexplode(p.proacl) a
                    WHERE p.oid = to_regprocedure(v_assinatura) AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', v_assinatura, v_papel);
    END LOOP;
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', v_assinatura);
  END LOOP;
END
$acl$;

DO $pos$
DECLARE r record; v_fora text; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.nfe_efetivacao_guarda_insert()', 'ca2501f607e7b63015cddcf087adc0ac'),
      ('public.nfe_efetivacao_guarda_intencao()', '860656f9459e98103ecc3c6e3a2576d5'),
      ('public.nfe_conferencia_guarda_nf()', '366fdaa995cff95960f231a17b473b27'),
      ('public.nfe_leitura_omie_desde(uuid,text)', 'b367669456869af0d9822018b9ee8f3d'),
      ('public.encerrar_nfe_cancelada_omie(uuid,timestamptz,bigint,uuid,integer,text,uuid,text)', 'd359a281dffca8c53bed7f807867db10'),
      ('public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text,boolean)', 'c980089a712ba58f9873f6032b97d489'),
      ('public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text)', 'd05f3dbd0c058da5560fd51176f329c3')
    ) AS t(assinatura, md5)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'POS FALHOU: corpo de % é %, esperado %', r.assinatura, coalesce(v_md5, 'ausente'), r.md5;
    END IF;
  END LOOP;
  IF (SELECT format_type(a.atttypid, a.atttypmod) FROM pg_catalog.pg_attribute a WHERE a.attrelid = 'public.nfe_recebimentos'::regclass
         AND a.attname = 'cancelada_encerrada_em' AND NOT a.attisdropped) IS DISTINCT FROM 'timestamp with time zone'
     OR (SELECT format_type(a.atttypid, a.atttypmod) || a.attnotnull FROM pg_catalog.pg_attribute a WHERE a.attrelid = 'public.nfe_divergencia_aceita'::regclass
         AND a.attname = 'leitura_incompleta' AND NOT a.attisdropped) IS DISTINCT FROM 'booleantrue' THEN
    RAISE EXCEPTION 'POS FALHOU: colunas cancelada_encerrada_em ou leitura_incompleta';
  END IF;
  -- As duas versões do aceite só convivem no PostgREST se nenhuma tiver parâmetro com DEFAULT.
  IF (SELECT string_agg(p.pronargs || ':' || p.pronargdefaults, ',' ORDER BY p.pronargs) FROM pg_catalog.pg_proc p
       WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'aceitar_divergencia_recebimento_nfe') IS DISTINCT FROM '11:0,12:0' THEN
    RAISE EXCEPTION 'POS FALHOU: versões do aceite diferentes de 11 e 12 parâmetros sem DEFAULT';
  END IF;
  -- RPCs que gravam no ledger: a guarda só aceita a linha se o dono for `postgres` (RCB05). E EXECUTE só de service_role.
  SELECT string_agg(p.oid::regprocedure::text, ',') INTO v_fora FROM pg_catalog.pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('aceitar_divergencia_recebimento_nfe', 'encerrar_nfe_cancelada_omie')
     AND NOT (pg_get_userbyid(p.proowner) = 'postgres' AND p.prosecdef);
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: RPC que não roda como postgres: %', v_fora;
  END IF;
  SELECT string_agg(p.proname || '→' || CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END, ',') INTO v_fora
    FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('aceitar_divergencia_recebimento_nfe', 'encerrar_nfe_cancelada_omie', 'nfe_leitura_omie_desde')
     AND a.grantee <> p.proowner AND a.grantee IS DISTINCT FROM 'service_role'::regrole;
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: EXECUTE fora da allowlist: %', v_fora;
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_proc p WHERE p.pronamespace = 'public'::regnamespace
         AND p.proname IN ('aceitar_divergencia_recebimento_nfe', 'encerrar_nfe_cancelada_omie', 'nfe_leitura_omie_desde')
         AND has_function_privilege('service_role', p.oid, 'EXECUTE')) IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'POS FALHOU: service_role sem EXECUTE numa das quatro funções';
  END IF;
  RAISE NOTICE 'saída para NF travada: encerramento, aceite incompleto, guardas e ACL ok';
END
$pos$;
