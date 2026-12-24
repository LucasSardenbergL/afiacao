-- Canal WhatsApp — a VENDEDORA escolhe de qual cliente é a conversa quando o telefone está em mais de um cadastro
-- (decisão do founder, 2026-12-23). Medido em prod: 75 dos 260 celulares de clientes que compraram em 180 dias estão em
-- mais de um cadastro (54 deles CPF + CNPJ). Até aqui a conversa nascia sem cliente e ninguém podia ligá-la depois.
--
-- 1. whatsapp_conversa_vinculos: trilha append-only de quem escolheu, de/para, e os cadastros do número NAQUELE instante.
-- 2. get_whatsapp_conversa_candidatos: os cadastros do número (fora da carteira: sem nome nem documento).
-- 3. whatsapp_conversa_vincular: a ÚNICA forma de o app trocar o cliente (o UPDATE direto passa a ser recusado).
-- 4. Motor: 'telefone_compartilhado' deixa de barrar o cliente ESCOLHIDO, enquanto nenhum cadastro novo entrar no número.
--    Consentimento, opt-out, pendências, cadastro, janela humana e legal hold continuam iguais.
-- O vínculo automático (titular único, senão NULL) não muda. Nenhuma edge muda.
-- Prova: db/test-whatsapp-vinculo-escolhido.sh (PG17, C e pt_BR, com falsificação).

DO $pre$
DECLARE r record; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz)', '82fd99220f13c36ff39213c18eb354e7', 'db85b550dcfa0701a83200a00efb8d31'),
      ('public.whatsapp_conversations_guarda_evidencia()', '0bab685f0f12306e08829c63464fb31e', 'ae9f37964d4400f7bc6b91a50ff49f75')) AS t(f, antes, depois) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.antes, r.depois) THEN
      RAISE EXCEPTION 'PRE FALHOU: corpo alheio ou ausente em % (md5 %) — conciliar antes', r.f, v_md5;
    END IF;
  END LOOP;
END
$pre$;

CREATE TABLE IF NOT EXISTS public.whatsapp_conversa_vinculos (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  conversation_id uuid NOT NULL REFERENCES public.whatsapp_conversations(id) ON DELETE CASCADE,
  de uuid,
  para uuid NOT NULL,
  candidatos uuid[] NOT NULL,
  escolhido_por uuid NOT NULL,
  consentimento_id uuid,
  escolhido_em timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT whatsapp_conversa_vinculos_para_chk CHECK (para = ANY (candidatos))
);
CREATE INDEX IF NOT EXISTS idx_whatsapp_conversa_vinculos_conversa
  ON public.whatsapp_conversa_vinculos (conversation_id, id DESC);
ALTER TABLE public.whatsapp_conversa_vinculos ENABLE ROW LEVEL SECURITY;
-- escrita só pela RPC (SECURITY DEFINER); leitura da equipe
REVOKE ALL ON public.whatsapp_conversa_vinculos FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.whatsapp_conversa_vinculos TO authenticated, service_role;
DROP POLICY IF EXISTS "whatsapp_conversa_vinculos_select_staff" ON public.whatsapp_conversa_vinculos;
CREATE POLICY "whatsapp_conversa_vinculos_select_staff" ON public.whatsapp_conversa_vinculos
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.user_id = (SELECT auth.uid())
                  AND ur.role IN ('employee'::public.app_role, 'master'::public.app_role)));

-- A última escolha da conversa ainda vale? Mesmo cliente na conversa e nenhum cadastro que a pessoa não tenha visto.
CREATE OR REPLACE FUNCTION public.whatsapp_vinculo_confirmado(p_chave text, p_cliente uuid, p_largos uuid[])
RETURNS boolean
LANGUAGE sql STABLE SET search_path = public, pg_temp
AS $fn$
  SELECT EXISTS (
    SELECT 1 FROM public.whatsapp_conversations c
     CROSS JOIN LATERAL (SELECT v.para, v.candidatos FROM public.whatsapp_conversa_vinculos v
                          WHERE v.conversation_id = c.id ORDER BY v.id DESC LIMIT 1) AS u
     WHERE c.phone_key = p_chave AND c.customer_user_id = p_cliente
       AND u.para = p_cliente AND p_largos <@ u.candidatos)
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_vinculo_confirmado(text, uuid, uuid[]) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_whatsapp_conversa_candidatos(p_conversa uuid)
RETURNS TABLE (cliente_id uuid, atual boolean, pode_escolher boolean, nome text, documento_tipo text,
               documento_final text, ultima_compra date)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_uid uuid := auth.uid();
  v_chave text;
  v_atual uuid;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'ver os cadastros da conversa exige staff' USING ERRCODE = '42501';
  END IF;
  SELECT c.phone_key, c.customer_user_id INTO v_chave, v_atual
    FROM public.whatsapp_conversations c WHERE c.id = p_conversa;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversa não encontrada' USING ERRCODE = 'P0002';
  END IF;
  -- Fora da carteira: a linha aparece (a pessoa precisa saber que existe outro cadastro), sem nome nem documento.
  RETURN QUERY
  SELECT k.id, COALESCE(k.id = v_atual, false), o.pode,
         CASE WHEN o.pode THEN COALESCE(NULLIF(pg_catalog.btrim(pr.razao_social), ''), pr.name) END,
         CASE WHEN o.pode THEN d.doc_tipo END,
         CASE WHEN o.pode THEN d.doc_final END,
         CASE WHEN o.pode THEN (
           SELECT max(COALESCE(so.order_date_kpi, (so.created_at AT TIME ZONE 'America/Sao_Paulo')::date))
             FROM public.sales_orders so
            WHERE so.customer_user_id = k.id AND so.deleted_at IS NULL AND so.status NOT IN ('cancelado','rascunho','pendente','orcamento')) END
    FROM unnest(public.whatsapp_vinculos_largos(v_chave)) AS k(id)
    CROSS JOIN LATERAL (SELECT COALESCE(private.whatsapp_consentimento_pode_operar(v_uid, k.id), false) AS pode) AS o
    LEFT JOIN public.profiles pr ON pr.user_id = k.id
    LEFT JOIN LATERAL (
      SELECT CASE length(n.num) WHEN 11 THEN 'CPF' WHEN 14 THEN 'CNPJ' END AS doc_tipo,
             CASE WHEN length(n.num) IN (11, 14) THEN right(n.num, 4) END AS doc_final
        FROM (SELECT regexp_replace(COALESCE(NULLIF(pr.document, ''), pr.cnpj, ''), '\D', '', 'g') AS num) AS n) AS d ON true
   ORDER BY 7 DESC NULLS LAST, 4 NULLS LAST, 1;
END
$fn$;
REVOKE ALL ON FUNCTION public.get_whatsapp_conversa_candidatos(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_whatsapp_conversa_candidatos(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.whatsapp_conversa_vincular(p_conversa uuid, p_cliente uuid, p_cliente_esperado uuid,
  p_candidatos_vistos uuid[])
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_uid uuid := auth.uid();
  v_conv public.whatsapp_conversations%ROWTYPE;
  v_chave text;
  v_br boolean;
  v_cands uuid[];
  v_operador uuid;
  v_aceite public.whatsapp_consentimentos%ROWTYPE;
  v_aceite_novo uuid;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'escolher o cliente da conversa exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_conversa IS NULL OR p_cliente IS NULL THEN
    RAISE EXCEPTION 'conversa e cliente obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- phone_key é imutável (guarda_opt_in): lê a chave, trava a LINHA e só então relê a conversa
  SELECT c.phone_key INTO v_chave FROM public.whatsapp_conversations c WHERE c.id = p_conversa;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversa não encontrada' USING ERRCODE = 'P0002';
  END IF;
  v_br := v_chave ~ '^[0-9]{10,11}$';
  -- As MESMAS travas e a MESMA ordem do inbound e do consentimento: linha → telefone → cliente. Um PARAR em voo
  -- termina antes (e aí a conversa relida está em opt_out) ou espera esta escolha.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('whatsapp_inbound:' || (
    SELECT min(k) FROM unnest(CASE WHEN v_br THEN private.whatsapp_consentimento_variantes(v_chave)
                                   ELSE ARRAY[v_chave] END) AS k), 0));
  PERFORM private.whatsapp_consentimento_travar('ofertas', v_chave, p_cliente);
  SELECT c.* INTO v_conv FROM public.whatsapp_conversations c WHERE c.id = p_conversa FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'conversa não encontrada' USING ERRCODE = 'P0002';
  END IF;
  IF v_conv.customer_user_id IS DISTINCT FROM p_cliente_esperado THEN
    RAISE EXCEPTION 'o cliente da conversa mudou enquanto a tela estava aberta' USING ERRCODE = 'WV001';
  END IF;
  -- a conversa em opt_out SUSTENTA o veto opt_out_cliente: trocar o cliente dela liberaria o de antes
  IF v_conv.opt_in_status = 'opt_out' THEN
    RAISE EXCEPTION 'conversa em opt_out não troca de cliente' USING ERRCODE = 'WV002';
  END IF;
  -- carteira: do escolhido E do atual (tirar a conversa de um cliente alheio é decisão da gestão)
  IF private.whatsapp_consentimento_pode_operar(v_uid, p_cliente) IS NOT TRUE THEN
    RAISE EXCEPTION 'cliente fora da sua carteira' USING ERRCODE = '42501';
  END IF;
  IF v_conv.customer_user_id IS NOT NULL
     AND private.whatsapp_consentimento_pode_operar(v_uid, v_conv.customer_user_id) IS NOT TRUE THEN
    RAISE EXCEPTION 'a conversa é de um cliente de outra carteira' USING ERRCODE = 'WV005';
  END IF;
  v_cands := public.whatsapp_vinculos_largos(v_chave);
  IF (p_cliente = ANY (v_cands)) IS NOT TRUE THEN
    RAISE EXCEPTION 'este número não está no cadastro do cliente escolhido' USING ERRCODE = 'WV003';
  END IF;
  -- cadastro que entrou no número com a tela aberta: a pessoa não o viu, e a trilha não pode dizer que viu
  IF (v_cands <@ p_candidatos_vistos) IS NOT TRUE THEN
    RAISE EXCEPTION 'entrou cadastro novo neste número enquanto a tela estava aberta' USING ERRCODE = 'WV004';
  END IF;

  IF v_conv.customer_user_id IS DISTINCT FROM p_cliente THEN
    SELECT ca.owner_user_id INTO v_operador FROM public.carteira_assignments ca
     WHERE ca.customer_user_id = p_cliente LIMIT 1;
    UPDATE public.whatsapp_conversations AS c
       SET customer_user_id = p_cliente, assigned_operator_id = COALESCE(v_operador, c.assigned_operator_id)
     WHERE c.id = p_conversa;
  END IF;

  -- O "OFERTAS" que chegou quando a conversa não tinha cliente passa a ser do escolhido, com a data do aceite real
  -- (a regra que whatsapp_consentimento_registrar já tem). Aceite que já é de OUTRO cliente não é herdado; e um PARAR
  -- que alcance o escolhido, posterior ao aceite, continua valendo.
  IF v_br THEN
    SELECT k.* INTO v_aceite FROM public.whatsapp_consentimentos k
     WHERE k.phone_key = v_chave AND k.finalidade = 'ofertas' AND k.revogado_em IS NULL
       AND k.customer_user_id IS NULL AND k.origem = 'inbound_palavra';
    IF FOUND AND NOT private.whatsapp_consentimento_revogado('ofertas', v_chave, p_cliente, v_aceite.aceito_em) THEN
      v_aceite_novo := public.whatsapp_consentimento_registrar(p_cliente, 'ofertas', '+55' || v_chave,
        'Aceite recebido no WhatsApp (mensagem ' || COALESCE(v_aceite.wa_message_id, 'sem id')
          || '), ligado ao cliente pela equipe', v_aceite.aceito_em);
    END IF;
  END IF;

  INSERT INTO public.whatsapp_conversa_vinculos (conversation_id, de, para, candidatos, escolhido_por, consentimento_id)
  VALUES (p_conversa, v_conv.customer_user_id, p_cliente, v_cands, v_uid, v_aceite_novo);
  RETURN CASE WHEN v_aceite_novo IS NOT NULL THEN 'vinculado_com_aceite' ELSE 'vinculado' END;
END
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_conversa_vincular(uuid, uuid, uuid, uuid[]) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_conversa_vincular(uuid, uuid, uuid, uuid[]) TO authenticated;

CREATE OR REPLACE FUNCTION public.whatsapp_conversations_guarda_evidencia()
RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp
AS $fn$
BEGIN
  IF current_user IN ('service_role', 'postgres', 'supabase_admin') THEN
    RETURN COALESCE(NEW, OLD);
  END IF;
  -- Codex D2 P1-8: a conversa em opt_out SUSTENTA o veto opt_out_cliente (opção B) — trocar o cliente dela
  -- liberaria o aceite antigo do cliente de antes em outro telefone
  IF TG_OP = 'UPDATE' THEN
    IF OLD.opt_in_status = 'opt_out' AND NEW.customer_user_id IS DISTINCT FROM OLD.customer_user_id THEN
      RAISE EXCEPTION 'conversa em opt_out não troca de cliente pelo client (o veto do cliente iria junto)'
        USING ERRCODE = '42501';
    END IF;
    -- a troca de cliente só pela RPC whatsapp_conversa_vincular (carteira, travas, trilha de quem escolheu)
    IF NEW.customer_user_id IS DISTINCT FROM OLD.customer_user_id THEN
      RAISE EXCEPTION 'o cliente da conversa só muda por whatsapp_conversa_vincular' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_messages m WHERE m.conversation_id = OLD.id AND m.direction = 'in') THEN
    RAISE EXCEPTION 'conversa com mensagem recebida não se apaga pelo client (a evidência do consentimento iria junto)'
      USING ERRCODE = '42501';
  END IF;
  RETURN OLD;
END
$fn$;

CREATE OR REPLACE FUNCTION public.whatsapp_disparo_rota_destino_leitura(p_customer_user_id uuid, v_keys text[], p_ref timestamptz)
RETURNS text
LANGUAGE plpgsql STABLE SET search_path = public, pg_temp
AS $fn$
DECLARE
  v_pend text;
  v_largos uuid[];
BEGIN
  -- decisão B (regra 6a): inbound não reconciliado, parada sem fato ou linha incoerente ⇒ não reserva
  v_pend := COALESCE(public.whatsapp_inbound_pendencia(v_keys[1]),
                     public.whatsapp_inbound_pendencia_cliente(p_customer_user_id));
  IF v_pend IS NOT NULL THEN
    RETURN v_pend;
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.opt_in_status = 'opt_out') THEN
    RETURN 'opt_out';
  END IF;
  -- o cliente pediu PARAR por QUALQUER telefone dele: revoga a proposta (a reserva final relê isto)
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.customer_user_id = p_customer_user_id AND c.opt_in_status = 'opt_out') THEN
    RETURN 'opt_out_cliente';
  END IF;
  -- o destino tem de SER o telefone do cadastro do cliente agora, pela MESMA chave. Comparar com QUALQUER
  -- variante do cadastro aprovaria o fixo (37) 3222-0001 depois de o cliente trocar para o celular
  -- (37) 93222-0001 (a variante sem o 9 do celular é o fixo).
  IF NOT EXISTS (SELECT 1 FROM public.profiles pr
                  WHERE pr.user_id = p_customer_user_id
                    AND public.whatsapp_chave_telefone(pr.phone) = v_keys[1]) THEN
    RETURN 'telefone_fora_do_cadastro';
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.legal_hold IS TRUE) THEN
    RETURN 'legal_hold';
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.customer_user_id IS DISTINCT FROM p_customer_user_id) THEN
    RETURN 'telefone_sem_dono_inequivoco';
  END IF;
  -- leitura LARGA (regra 5): QUALQUER outro cliente ligado à linha por qualquer vínculo e formato — errar para
  -- "compartilhado" só deixa de enviar. EXCEÇÃO (founder 2026-12-23): a equipe escolheu ESTE cliente para a conversa
  -- deste número, vendo todos os que hoje o usam — um cadastro novo no número depois da escolha volta a barrar.
  v_largos := public.whatsapp_vinculos_largos(v_keys[1]);
  IF EXISTS (SELECT 1 FROM unnest(v_largos) AS k(id) WHERE k.id IS DISTINCT FROM p_customer_user_id)
     AND public.whatsapp_vinculo_confirmado(v_keys[1], p_customer_user_id, v_largos) IS NOT TRUE THEN
    RETURN 'telefone_compartilhado';
  END IF;
  -- Marketing exige o consentimento OFERTAS vigente DESTE cliente NESTE telefone, na tabela única (aceite
  -- posterior à última revogação do telefone e do cliente). Responder ao atendimento não é aceite.
  IF NOT public.whatsapp_consentimento_vigente('+55' || v_keys[1], 'ofertas', p_customer_user_id) THEN
    RETURN 'sem_consentimento_ofertas';
  END IF;
  IF EXISTS (SELECT 1 FROM public.whatsapp_conversations c
              WHERE c.phone_key = ANY (v_keys) AND c.last_inbound_at >= p_ref - interval '24 hours') THEN
    RETURN 'janela_aberta_com_humano';
  END IF;
  RETURN NULL;
END
$fn$;

DO $pos$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.whatsapp_disparo_rota_destino_leitura(uuid,text[],timestamptz)', 'db85b550dcfa0701a83200a00efb8d31', false, false),
      ('public.whatsapp_conversations_guarda_evidencia()', 'ae9f37964d4400f7bc6b91a50ff49f75', false, false),
      ('public.whatsapp_vinculo_confirmado(text,uuid,uuid[])', '569ca2133ddf6061734550a957765b1f', false, false),
      ('public.get_whatsapp_conversa_candidatos(uuid)', '18d5721ca5ea2c15a68518ddfa6b69d5', true, true),
      ('public.whatsapp_conversa_vincular(uuid,uuid,uuid,uuid[])', 'ef8b1281f31797604bc1de6cf5cbca1d', true, true)) AS t(f, corpo, definer, app) LOOP
    IF (SELECT md5(p.prosrc) || p.prosecdef::text FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f))
       IS DISTINCT FROM r.corpo || r.definer::text THEN
      RAISE EXCEPTION 'PÓS FALHOU: corpo/SECURITY de %', r.f;
    END IF;
    IF has_function_privilege('anon', to_regprocedure(r.f), 'EXECUTE')
       OR has_function_privilege('authenticated', to_regprocedure(r.f), 'EXECUTE') <> r.app THEN
      RAISE EXCEPTION 'PÓS FALHOU: ACL de %', r.f;
    END IF;
  END LOOP;
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.whatsapp_conversa_vinculos'::regclass)
     OR has_table_privilege('authenticated', 'public.whatsapp_conversa_vinculos', 'INSERT, UPDATE, DELETE, TRUNCATE')
     OR has_table_privilege('anon', 'public.whatsapp_conversa_vinculos', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: RLS/ACL de whatsapp_conversa_vinculos';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t WHERE t.tgrelid = 'public.whatsapp_conversations'::regclass
                  AND t.tgfoid = to_regprocedure('public.whatsapp_conversations_guarda_evidencia()')
                  AND t.tgenabled = 'O' AND (t.tgtype & 16) = 16) THEN
    RAISE EXCEPTION 'PÓS FALHOU: a guarda da conversa não está ligada no UPDATE';
  END IF;
END
$pos$;
