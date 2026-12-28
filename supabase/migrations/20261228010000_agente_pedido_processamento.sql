-- ============================================================
-- Agente de pedido por WhatsApp: reivindicar, ler e gravar (a parte SQL da F1.6)
-- Plano docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md (spec §6.1, §6.2, §6.4, §6.8).
--
-- Quatro funções SECURITY DEFINER, EXECUTE só de service_role, para a edge agente-pedido-whatsapp (que vem depois da F0.2):
--   · reivindicar(run)            → uma entrada em silêncio vira 'processando', com lease de 5 minutos;
--   · mensagens(entrada, run)     → as mensagens dela, num jsonb só;
--   · gravar_transcricao(...)     → o único escritor de whatsapp_messages.transcript;
--   · gravar_resultado(...)       → grava a leitura. QUEM DECIDE A EMPRESA É O BANCO: o payload traz candidatos, e chave
--                                   a mais (empresa, preço) é ignorada. Sem quantidade dita, NULL: nunca 0 nem 1.
-- Nada aqui escreve em sales_orders nem leva ao Omie. O cron entra com a edge: sem ela, chamaria uma URL que não existe.
--
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-agente-pedido-gravacao.sh.
-- ============================================================

DO $pre$
BEGIN
  IF to_regclass('public.agente_pedido_linha') IS NULL OR to_regprocedure('private.agente_pedido_triar()') IS NULL
     OR to_regclass('private.agente_pedido_mensagem_pendente') IS NULL
     OR to_regprocedure('private.whatsapp_cliente_do_telefone_com_origem(text)') IS NULL THEN
    RAISE EXCEPTION 'PRE_AGENTE_PROCESSAMENTO_FALHOU: falta a F1.1 ou a F1.2';
  END IF;
END
$pre$;

-- ── 0) Chegou mensagem desta linha que a triagem ainda não destinou? mensagens_seq só conta a já triada ──
CREATE OR REPLACE FUNCTION private.agente_pedido_tem_pendente(p_telefone_chave text)
RETURNS boolean
LANGUAGE sql STABLE SET search_path = ''
AS $fn$
  SELECT EXISTS (SELECT 1 FROM private.agente_pedido_mensagem_pendente p
                  WHERE p_telefone_chave = (SELECT min(k) FROM unnest(private.whatsapp_linha_provada(p.phone_key)) AS k))
$fn$;
REVOKE ALL ON FUNCTION private.agente_pedido_tem_pendente(text) FROM PUBLIC, anon, authenticated, service_role;

-- ── 1) Reivindicar ───────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.agente_pedido_reivindicar(p_run_id uuid)
RETURNS TABLE (entrada_id uuid, mensagens_seq integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
  v_silencio integer;
  v_agora    timestamptz := clock_timestamp();
  v_id       uuid;
  v_seq      integer;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'agente_pedido_reivindicar: falta o run_id' USING ERRCODE = '22023';
  END IF;
  SELECT c.silencio_inicial_seg INTO v_silencio FROM public.agente_pedido_config c WHERE c.id AND c.ativo;
  IF NOT FOUND THEN RETURN; END IF;  -- desligado, ou sem configuração: ninguém lê

  SELECT e.id, e.mensagens_seq INTO v_id, v_seq
    FROM public.agente_pedido_entrada e
   WHERE e.estado = 'coletando' AND e.ultima_mensagem_em <= v_agora - make_interval(secs => v_silencio)
     AND NOT private.agente_pedido_tem_pendente(e.telefone_chave)  -- a triagem destina no próximo minuto
   ORDER BY e.rodada_desde NULLS LAST, e.id
   LIMIT 1 FOR UPDATE SKIP LOCKED;
  IF NOT FOUND THEN RETURN; END IF;

  UPDATE public.agente_pedido_entrada e
     SET estado = 'processando', run_id = p_run_id, lease_ate = v_agora + interval '5 minutes'
   WHERE e.id = v_id;
  INSERT INTO public.agente_pedido_evento (entrada_id, tipo, de, para, ator)
  VALUES (v_id, 'reivindicada', 'coletando', 'processando', 'agente');
  RETURN QUERY SELECT v_id, v_seq;
END
$fn$;

-- ── 2) As mensagens da entrada reivindicada ──────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.agente_pedido_mensagens(p_entrada_id uuid, p_run_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $fn$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.agente_pedido_entrada e
                  WHERE e.id = p_entrada_id AND e.estado = 'processando' AND e.run_id = p_run_id AND e.lease_ate > clock_timestamp()) THEN
    RAISE EXCEPTION 'agente_pedido_mensagens: a entrada nao e deste run' USING ERRCODE = '42501';
  END IF;
  RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', m.id, 'type', m.type, 'body', m.body, 'media_id', m.media_id,
                                                       'transcript', m.transcript, 'wa_timestamp', m.wa_timestamp)
                                    ORDER BY m.created_at, m.id), '[]'::jsonb)
            FROM public.agente_pedido_mensagem_destino d JOIN public.whatsapp_messages m ON m.id = d.message_id
           WHERE d.entrada_id = p_entrada_id);
END
$fn$;

-- ── 3) A transcrição de um áudio ─────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.agente_pedido_gravar_transcricao(p_message_id uuid, p_run_id uuid, p_texto text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE v_ent public.agente_pedido_entrada%ROWTYPE;
BEGIN
  IF NULLIF(btrim(p_texto), '') IS NULL THEN
    RAISE EXCEPTION 'agente_pedido_gravar_transcricao: texto vazio' USING ERRCODE = '22023';
  END IF;
  -- trava a entrada: a triagem não devolve o lease no meio
  SELECT e.* INTO v_ent FROM public.agente_pedido_mensagem_destino d JOIN public.agente_pedido_entrada e ON e.id = d.entrada_id
   WHERE d.message_id = p_message_id FOR UPDATE OF e;
  -- o relógio só depois da trava; nulo não passa
  IF (v_ent.estado = 'processando' AND v_ent.run_id = p_run_id AND v_ent.lease_ate > clock_timestamp()) IS NOT TRUE THEN
    RAISE EXCEPTION 'agente_pedido_gravar_transcricao: a mensagem nao e deste run' USING ERRCODE = '42501';
  END IF;
  UPDATE public.whatsapp_messages SET transcript = p_texto WHERE id = p_message_id AND type = 'audio';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'agente_pedido_gravar_transcricao: a mensagem nao e audio' USING ERRCODE = '22023';
  END IF;
END
$fn$;

-- ── 4) O resultado da leitura ────────────────────────────────────────────────────────────────
-- p_classe nulo = a leitura falhou, e p_motivo diz por quê. Com classe, motivo vindo de fora é erro de quem chama: motivo
-- numa entrada lida quer dizer "a mensagem nova não foi lida" (a fila mostra assim), menos 'midia_parcial', que sai daqui.
CREATE OR REPLACE FUNCTION public.agente_pedido_gravar_resultado(
  p_entrada_id uuid, p_run_id uuid, p_mensagens_seq integer, p_classe text, p_motivo text, p_midia_parcial boolean, p_linhas jsonb)
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
  c_contas  constant text[] := ARRAY['oben', 'colacor'];
  c_uuid    constant text   := '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$';
  v_ent     public.agente_pedido_entrada%ROWTYPE;
  v_agora   timestamptz;
  v_linhas  jsonb := COALESCE(NULLIF(p_linhas, 'null'::jsonb), '[]'::jsonb);
  v_classe  text;
  v_versao  integer;
  v_cli     record;
  v_tipo    text;
  v_cand    uuid[];
  v_gemeos  uuid[];
  v_contas  text[];
  v_produto uuid;
  v_servico uuid;
  v_empresa text;
  v_pend    text;
  v_rasc    uuid;
  v_qtd     numeric;
  v_sug     numeric;
  r record;
BEGIN
  IF (p_classe IS NULL) <> (p_motivo IS NOT NULL) THEN
    RAISE EXCEPTION 'agente_pedido_gravar_resultado: motivo existe se, e so se, a leitura falhou' USING ERRCODE = '23514';
  END IF;
  IF p_motivo = 'midia_parcial' THEN  -- é de leitura concluída: a fila não mostraria que esta falhou
    RAISE EXCEPTION 'agente_pedido_gravar_resultado: midia_parcial nao e motivo de falha' USING ERRCODE = '23514';
  END IF;
  IF jsonb_typeof(v_linhas) <> 'array' THEN
    RAISE EXCEPTION 'agente_pedido_gravar_resultado: p_linhas nao e array' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_ent FROM public.agente_pedido_entrada e WHERE e.id = p_entrada_id FOR UPDATE;
  v_agora := clock_timestamp();  -- depois da trava
  IF NOT FOUND OR v_ent.estado <> 'processando' OR v_ent.run_id IS DISTINCT FROM p_run_id OR (v_ent.lease_ate > v_agora) IS NOT TRUE THEN
    RETURN 'perdeu_o_lease';
  END IF;
  IF v_ent.mensagens_seq IS DISTINCT FROM p_mensagens_seq OR private.agente_pedido_tem_pendente(v_ent.telefone_chave) THEN
    -- tentativas a zero: mensagem nova zera, e a triagem deixa -1 quando ela chega no meio da leitura
    UPDATE public.agente_pedido_entrada SET estado = 'coletando', tentativas = 0, run_id = NULL, lease_ate = NULL WHERE id = p_entrada_id;
    INSERT INTO public.agente_pedido_evento (entrada_id, tipo, de, para, ator)
    VALUES (p_entrada_id, 'resultado_descartado', 'processando', 'coletando', 'agente');
    RETURN 'reprocessar';
  END IF;

  IF p_classe IS NULL THEN
    -- já lida: resultado, linhas e rascunhos da última leitura boa ficam (a mesma regra de private.agente_pedido_desistir)
    UPDATE public.agente_pedido_entrada
       SET estado = 'processada', resultado = CASE WHEN v_ent.versao >= 1 THEN v_ent.resultado ELSE 'nao_lida' END,
           motivo = p_motivo, run_id = NULL, lease_ate = NULL, rodada_desde = NULL, processada_em = v_agora
     WHERE id = p_entrada_id;
    INSERT INTO public.agente_pedido_evento (entrada_id, tipo, de, para, ator, detalhe)
    VALUES (p_entrada_id, CASE WHEN v_ent.versao >= 1 THEN 'releitura_falhou' ELSE 'nao_lida' END, 'processando', 'processada', 'agente',
            jsonb_build_object('motivo', p_motivo));
    RETURN 'gravado';
  END IF;

  v_classe := CASE
    WHEN p_classe NOT IN ('pedido', 'incerto', 'nao_pedido') THEN 'incerto'
    WHEN COALESCE(p_midia_parcial, false) THEN 'incerto'
    WHEN (p_classe = 'pedido') <> (jsonb_array_length(v_linhas) > 0) THEN 'incerto'  -- pedido sem linha, ou linha sem pedido
    ELSE p_classe END;
  v_versao := v_ent.versao + 1;

  -- o cliente pode ter sido escolhido pela equipe depois que a entrada abriu
  SELECT o.cliente, o.origem, o.escolhido_em INTO v_cli
    FROM public.whatsapp_conversations c CROSS JOIN LATERAL private.whatsapp_cliente_do_telefone_com_origem(c.phone_key) o
   WHERE c.id = v_ent.conversation_id;

  UPDATE public.agente_pedido_entrada
     SET estado = 'processada', resultado = v_classe, motivo = CASE WHEN p_midia_parcial THEN 'midia_parcial' END, versao = v_versao,
         tentativas = 0, run_id = NULL, lease_ate = NULL, rodada_desde = NULL, processada_em = v_agora,
         cliente_user_id = v_cli.cliente, cliente_origem = v_cli.origem, cliente_escolhido_em = v_cli.escolhido_em
   WHERE id = p_entrada_id;
  DELETE FROM public.agente_pedido_linha l WHERE l.entrada_id = p_entrada_id;

  FOR r IN SELECT x.linha, x.ordem::integer AS ordem FROM jsonb_array_elements(v_linhas) WITH ORDINALITY x(linha, ordem) ORDER BY x.ordem LOOP
    v_tipo := CASE WHEN r.linha->>'tipo' = 'servico' THEN 'servico' ELSE 'produto' END;
    v_qtd := CASE WHEN jsonb_typeof(r.linha->'quantidade') = 'number' THEN (r.linha->>'quantidade')::numeric END;
    v_sug := CASE WHEN jsonb_typeof(r.linha->'quantidade_sugerida') = 'number' THEN (r.linha->>'quantidade_sugerida')::numeric END;
    IF NOT (v_qtd > 0 AND v_qtd < 1000000) THEN v_qtd := NULL; END IF;
    IF NOT (v_sug > 0 AND v_sug < 1000000) THEN v_sug := NULL; END IF;
    v_cand := '{}'; v_produto := NULL; v_servico := NULL; v_empresa := NULL; v_pend := NULL; v_rasc := NULL;

    IF v_tipo = 'servico' THEN
      SELECT s.id INTO v_servico FROM public.omie_servicos s
       WHERE s.id = CASE WHEN r.linha->>'servico_id' ~ c_uuid THEN (r.linha->>'servico_id')::uuid END AND s.inativo IS FALSE;
      IF v_servico IS NULL THEN v_pend := 'sem_candidato'; ELSE v_empresa := 'colacor_sc'; END IF;
    ELSE
      SELECT COALESCE(array_agg(p.id ORDER BY p.account, p.codigo, p.id), '{}'), array_agg(DISTINCT p.account)
        INTO v_cand, v_contas
        FROM public.omie_products p
       WHERE p.ativo AND p.account = ANY (c_contas)
         AND p.id IN (SELECT CASE WHEN j.v ~ c_uuid THEN j.v::uuid END
                        FROM jsonb_array_elements_text(CASE WHEN jsonb_typeof(r.linha->'candidatos') = 'array'
                                                            THEN r.linha->'candidatos' ELSE '[]'::jsonb END) j(v));
      IF cardinality(v_cand) = 0 THEN v_pend := 'sem_candidato';
      ELSIF cardinality(v_contas) > 1 THEN v_pend := 'empresa';
      ELSIF cardinality(v_cand) > 1 THEN v_pend := 'produto';
      ELSE
        -- um só, mas o mesmo código está ativo na outra conta: a leitura não decide a empresa por omissão
        SELECT array_agg(g.id ORDER BY g.account, g.id) INTO v_gemeos
          FROM public.omie_products p JOIN public.omie_products g ON g.codigo = p.codigo AND g.ativo AND g.account = ANY (c_contas)
         WHERE p.id = v_cand[1] AND g.account <> p.account;
        IF v_gemeos IS NOT NULL THEN v_pend := 'empresa'; v_cand := v_cand || v_gemeos;
        ELSE v_produto := v_cand[1]; v_empresa := v_contas[1]; v_cand := '{}'; END IF;
      END IF;
    END IF;

    IF v_empresa IS NOT NULL THEN
      IF v_qtd IS NULL THEN v_pend := 'quantidade'; END IF;
      SELECT d.id INTO v_rasc FROM public.agente_pedido_rascunho d WHERE d.entrada_id = p_entrada_id AND d.empresa = v_empresa AND d.versao = v_versao;
      IF v_rasc IS NULL THEN  -- a primeira linha desta empresa nesta leitura
        WITH antes AS (SELECT d.estado FROM public.agente_pedido_rascunho d WHERE d.entrada_id = p_entrada_id AND d.empresa = v_empresa),
        grava AS (
          INSERT INTO public.agente_pedido_rascunho AS d (entrada_id, empresa, estado, versao) VALUES (p_entrada_id, v_empresa, 'pendente', v_versao)
          ON CONFLICT (entrada_id, empresa) DO UPDATE SET estado = 'pendente', versao = v_versao, atualizado_em = v_agora
          RETURNING d.id)
        INSERT INTO public.agente_pedido_evento (entrada_id, rascunho_id, tipo, de, para, ator)
        SELECT p_entrada_id, g.id, CASE WHEN a.estado IS NULL THEN 'rascunho_criado' ELSE 'rascunho_atualizado' END, a.estado, 'pendente', 'agente'
          FROM grava g LEFT JOIN antes a ON true
        RETURNING rascunho_id INTO v_rasc;
      END IF;
    END IF;

    INSERT INTO public.agente_pedido_linha (entrada_id, rascunho_id, versao, ordem, tipo, trecho_original, product_id, servico_id,
                                            quantidade, quantidade_sugerida, pendencia, candidatos)
    VALUES (p_entrada_id, v_rasc, v_versao, r.ordem, v_tipo, NULLIF(btrim(r.linha->>'trecho'), ''), v_produto, v_servico,
            v_qtd, v_sug, v_pend, v_cand);
  END LOOP;

  WITH fora AS (
    UPDATE public.agente_pedido_rascunho d SET estado = 'retirado', versao = v_versao, atualizado_em = v_agora
     WHERE d.entrada_id = p_entrada_id AND d.versao < v_versao AND d.estado = 'pendente' RETURNING d.id)
  INSERT INTO public.agente_pedido_evento (entrada_id, rascunho_id, tipo, de, para, ator)
  SELECT p_entrada_id, f.id, 'rascunho_retirado', 'pendente', 'retirado', 'agente' FROM fora f;

  INSERT INTO public.agente_pedido_evento (entrada_id, tipo, de, para, ator, detalhe)
  VALUES (p_entrada_id, 'leitura_gravada', 'processando', 'processada', 'agente',
          jsonb_build_object('resultado', v_classe, 'versao', v_versao, 'linhas', jsonb_array_length(v_linhas)));
  RETURN 'gravado';
END
$fn$;

-- ── 5) Privilégios e pós-condição ────────────────────────────────────────────────────────────
DO $acl$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['agente_pedido_reivindicar(uuid)', 'agente_pedido_mensagens(uuid, uuid)', 'agente_pedido_gravar_transcricao(uuid, uuid, text)',
                           'agente_pedido_gravar_resultado(uuid, uuid, integer, text, text, boolean, jsonb)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon, authenticated, service_role', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO service_role', f);
  END LOOP;
END
$acl$;

DO $pos$
DECLARE n integer; v_livre integer;
BEGIN
  -- a lista INTEIRA de quem executa: papel concedido por default (os sandbox_exec do Lovable já apareceram assim) derruba aqui
  SELECT count(*) FILTER (WHERE p.prosecdef AND p.proconfig = ARRAY['search_path=""']
                            AND (SELECT array_agg(a.grantee ORDER BY a.grantee) FROM aclexplode(p.proacl) a)
                              = (SELECT array_agg(o.r ORDER BY o.r) FROM unnest(ARRAY[p.proowner, 'service_role'::regrole::oid]) o(r)))
    INTO n FROM pg_catalog.pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('agente_pedido_reivindicar', 'agente_pedido_mensagens', 'agente_pedido_gravar_transcricao', 'agente_pedido_gravar_resultado');
  IF n <> 4 THEN RAISE EXCEPTION 'POS_AGENTE_PROCESSAMENTO_FALHOU: % de 4 funções certas', n; END IF;
  -- executa de verdade (plpgsql só falha rodando), sem tocar em nada: com o agente desligado, zero entradas
  IF NOT EXISTS (SELECT 1 FROM public.agente_pedido_config c WHERE c.ativo) THEN
    SELECT count(*) INTO v_livre FROM public.agente_pedido_reivindicar('00000000-0000-0000-0000-000000000000');
    IF v_livre <> 0 THEN RAISE EXCEPTION 'POS_AGENTE_PROCESSAMENTO_FALHOU: reivindicou com o agente desligado'; END IF;
  END IF;
  IF public.agente_pedido_gravar_resultado('00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000000', 0, 'incerto', NULL, false, '[]')
     IS DISTINCT FROM 'perdeu_o_lease' THEN
    RAISE EXCEPTION 'POS_AGENTE_PROCESSAMENTO_FALHOU: gravou em entrada que não existe';
  END IF;
  RAISE NOTICE 'POS_AGENTE_PROCESSAMENTO_OK';
END
$pos$;
