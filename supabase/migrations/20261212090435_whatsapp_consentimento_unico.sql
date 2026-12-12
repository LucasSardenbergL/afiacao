-- ============================================================
-- whatsapp_consentimento_unico — whatsapp_consentimentos vira a fonte ÚNICA de consentimento do
-- Canal WhatsApp, com as finalidades 'status_pedido' (PR-5) e 'ofertas' (PR-6), escrita só por RPC.
-- Programa: docs/historico/programa-canal-whatsapp.md (§Consentimento único)
-- Decisão do founder (2026-12-12): "uma tabela só com finalidade ofertas".
--
-- O que muda (tabela com 0 linhas em prod, medido via psql-ro 2026-12-12):
--  1. finalidade aceita 'ofertas'. customer_user_id passa a NULLABLE só para 'ofertas' (o aceite
--     "OFERTAS" do inbound chega por TELEFONE e pode não casar com cliente); status_pedido segue
--     exigindo cliente (a RPC do PR-5 casa por cliente).
--  2. phone_key GERADA a partir do telefone: o número nacional exatamente como validado (sem
--     inventar a variante do 9 — §1). É a identidade da unicidade e da leitura: igualdade exata.
--     O telefone gravado pela RPC de staff é E.164 ('+55' || chave), o formato que vai no envio.
--  3. Unicidade vigente: no máximo 1 linha por (phone_key, finalidade); e no máximo 1 status_pedido
--     por cliente (o LEFT JOIN da RPC do PR-5 depende disso para não duplicar o evento). Um cliente
--     pode ter vários telefones com 'ofertas' (dois compradores da mesma empresa).
--  4. origem ('staff' | 'inbound_palavra') + wa_message_id (evidência e idempotência do inbound) +
--     trilha de revogação (revogado_por, revogacao_origem, revogacao_motivo, revogacao_wa_message_id).
--     Revogar = carimbar, nunca DELETE; a linha só muda para ser revogada, uma vez (trigger).
--  5. Escrita só pelas RPCs SECURITY DEFINER whatsapp_consentimento_registrar/revogar (staff:
--     employee|master; registrado_por/revogado_por = auth.uid() forçado). A policy "master FOR
--     ALL" sai; authenticated E service_role perdem DML direto (as funções escrevem como dono).
--  6. Leitor ÚNICO whatsapp_consentimento_vigente(telefone, finalidade, cliente) — service_role:
--     a mesma chave e a mesma regra para o portão do PR-6 e a reserva do envio.
--
-- A RPC viva whatsapp_status_pedido_reivindicar NÃO é recriada: o JOIN dela (cliente +
-- finalidade='status_pedido' + vigente) continua correto, e o índice parcial do item 3 mantém <=1.
-- O inbound (OFERTAS aceita / PARAR revoga TODAS as finalidades do telefone) escreve aqui pela RPC
-- da sessão do PR-6, com o mesmo protocolo de locks (§6) e dedupe por evento inbound.
--
-- Aplicar por `bun run db:aplicar` (sem BEGIN/COMMIT: o executor dá a transação).
-- Idempotente: re-aplicar é no-op. Prova: db/test-whatsapp-consentimento-unico.sh
-- ============================================================

-- ------------------------------------------------------------
-- 1. Chave do telefone (BR) — IGUALDADE EXATA, sem inventar variante.
-- ------------------------------------------------------------
-- O 9º dígito NÃO é canonicalizado (Codex, desenho 2026-12-12): a série de 8 dígitos iniciada em
-- 2-6 é de fixo (Res. Anatel 749, art. 11), então (11) 6123-4567 e (11) 96123-4567 podem ser
-- destinatários distintos, e "tirar o 9" de (11) 93234-5678 dá um fixo válido. Aceite de um nunca
-- autoriza o outro: a chave é o número nacional exatamente como validado, e registro, leitura e
-- revogação comparam por IGUALDADE desta mesma chave (precisão > recall: variante ⇒ zero envio).
-- Regras: DDI explícito ('+' ou '00') só vale se for 55 (estrangeiro ⇒ NULL, nunca vira DDD);
-- sem DDI, 55 na frente de 12-13 dígitos é o DDI; zeros à esquerda saem; DDD da lista Anatel; 11 dígitos
-- só como celular (3º dígito 9); 10 dígitos aceitos como estão. Ilegível ⇒ NULL.
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_chave(p_telefone text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  s text := btrim(COALESCE(p_telefone, ''));
  d text := regexp_replace(COALESCE(p_telefone, ''), '\D', '', 'g');
BEGIN
  IF left(s, 1) = '+' OR left(d, 2) = '00' THEN
    d := regexp_replace(d, '^0+', '');
    IF left(d, 2) <> '55' OR length(d) NOT IN (12, 13) THEN
      RETURN NULL;
    END IF;
    d := substr(d, 3);
  ELSIF left(d, 2) = '55' AND length(d) IN (12, 13) THEN
    d := substr(d, 3);
  END IF;
  d := regexp_replace(d, '^0+', '');
  -- DDD tem de existir (plano de numeração da Anatel): zero de tronco a mais não vira DDD inventado.
  IF length(d) NOT IN (10, 11) OR left(d, 2) NOT IN (
       '11','12','13','14','15','16','17','18','19','21','22','24','27','28',
       '31','32','33','34','35','37','38','41','42','43','44','45','46','47','48','49',
       '51','53','54','55','61','62','63','64','65','66','67','68','69',
       '71','73','74','75','77','79','81','82','83','84','85','86','87','88','89',
       '91','92','93','94','95','96','97','98','99') THEN
    RETURN NULL;
  END IF;
  IF length(d) = 11 AND substr(d, 3, 1) <> '9' THEN
    RETURN NULL;
  END IF;
  RETURN d;
END;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimento_chave(text) FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------
-- 2. Forma da tabela
-- ------------------------------------------------------------
ALTER TABLE public.whatsapp_consentimentos ALTER COLUMN customer_user_id DROP NOT NULL;

ALTER TABLE public.whatsapp_consentimentos
  ADD COLUMN IF NOT EXISTS phone_key text
    GENERATED ALWAYS AS (private.whatsapp_consentimento_chave(telefone)) STORED,
  ADD COLUMN IF NOT EXISTS origem text NOT NULL DEFAULT 'staff',
  ADD COLUMN IF NOT EXISTS wa_message_id text,
  ADD COLUMN IF NOT EXISTS revogado_por uuid REFERENCES auth.users(id),
  ADD COLUMN IF NOT EXISTS revogacao_origem text,
  ADD COLUMN IF NOT EXISTS revogacao_motivo text,
  ADD COLUMN IF NOT EXISTS revogacao_wa_message_id text;

ALTER TABLE public.whatsapp_consentimentos
  DROP CONSTRAINT IF EXISTS whatsapp_consentimentos_finalidade_check,
  DROP CONSTRAINT IF EXISTS whatsapp_consentimentos_finalidade_ck,
  DROP CONSTRAINT IF EXISTS whatsapp_consentimentos_phone_key_ck,
  DROP CONSTRAINT IF EXISTS whatsapp_consentimentos_cliente_ck,
  DROP CONSTRAINT IF EXISTS whatsapp_consentimentos_origem_ck,
  DROP CONSTRAINT IF EXISTS whatsapp_consentimentos_revogacao_ck;

ALTER TABLE public.whatsapp_consentimentos
  ADD CONSTRAINT whatsapp_consentimentos_finalidade_ck
    CHECK (finalidade IN ('status_pedido', 'ofertas')),
  ADD CONSTRAINT whatsapp_consentimentos_phone_key_ck
    CHECK (phone_key IS NOT NULL),
  ADD CONSTRAINT whatsapp_consentimentos_cliente_ck
    CHECK (finalidade = 'ofertas' OR customer_user_id IS NOT NULL),
  ADD CONSTRAINT whatsapp_consentimentos_origem_ck
    CHECK (
      (origem = 'staff' AND registrado_por IS NOT NULL AND wa_message_id IS NULL)
      OR (origem = 'inbound_palavra' AND finalidade = 'ofertas' AND wa_message_id IS NOT NULL)
    ),
  ADD CONSTRAINT whatsapp_consentimentos_revogacao_ck
    CHECK (
      (revogado_em IS NULL AND revogacao_origem IS NULL AND revogado_por IS NULL
       AND revogacao_motivo IS NULL AND revogacao_wa_message_id IS NULL)
      OR (revogado_em IS NOT NULL AND (
            (revogacao_origem = 'staff' AND revogado_por IS NOT NULL
             AND length(btrim(COALESCE(revogacao_motivo, ''))) >= 5)
         OR (revogacao_origem = 'substituicao' AND revogado_por IS NOT NULL)
         OR (revogacao_origem = 'inbound_parar' AND revogacao_wa_message_id IS NOT NULL)))
    );

-- ------------------------------------------------------------
-- 3. Unicidade vigente
-- ------------------------------------------------------------
DROP INDEX IF EXISTS public.uq_whatsapp_consentimentos_vigente;
CREATE UNIQUE INDEX IF NOT EXISTS uq_whatsapp_consentimentos_status_pedido_cliente
  ON public.whatsapp_consentimentos (customer_user_id)
  WHERE finalidade = 'status_pedido' AND revogado_em IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_whatsapp_consentimentos_telefone_vigente
  ON public.whatsapp_consentimentos (phone_key, finalidade)
  WHERE revogado_em IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_whatsapp_consentimentos_wa_message
  ON public.whatsapp_consentimentos (wa_message_id)
  WHERE wa_message_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_whatsapp_consentimentos_cliente
  ON public.whatsapp_consentimentos (customer_user_id)
  WHERE customer_user_id IS NOT NULL;

-- ------------------------------------------------------------
-- 4. Imutabilidade: a linha só muda para ser revogada; DELETE nunca.
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.whatsapp_consentimentos_imutavel()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'whatsapp_consentimentos: revogue, não apague (trilha de consentimento)'
      USING ERRCODE = '42501';
  END IF;
  IF OLD.revogado_em IS NOT NULL THEN
    RAISE EXCEPTION 'whatsapp_consentimentos: consentimento revogado é imutável'
      USING ERRCODE = '42501';
  END IF;
  IF (NEW.id, NEW.customer_user_id, NEW.finalidade, NEW.telefone, NEW.evidencia, NEW.aceito_em,
      NEW.registrado_por, NEW.created_at, NEW.origem, NEW.wa_message_id)
     IS DISTINCT FROM
     (OLD.id, OLD.customer_user_id, OLD.finalidade, OLD.telefone, OLD.evidencia, OLD.aceito_em,
      OLD.registrado_por, OLD.created_at, OLD.origem, OLD.wa_message_id) THEN
    RAISE EXCEPTION 'whatsapp_consentimentos: só a revogação altera um consentimento'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimentos_imutavel() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_whatsapp_consentimentos_imutavel ON public.whatsapp_consentimentos;
CREATE TRIGGER trg_whatsapp_consentimentos_imutavel
  BEFORE UPDATE OR DELETE ON public.whatsapp_consentimentos
  FOR EACH ROW EXECUTE FUNCTION private.whatsapp_consentimentos_imutavel();

-- ------------------------------------------------------------
-- 5. ACL/RLS: staff lê; ninguém do app escreve direto (só pelas RPCs abaixo).
-- ------------------------------------------------------------
DROP POLICY IF EXISTS "whatsapp_consentimentos_master_all" ON public.whatsapp_consentimentos;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_consentimentos FROM PUBLIC, anon, authenticated, service_role;

-- ------------------------------------------------------------
-- 6. RPCs de staff
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.whatsapp_consentimento_registrar(
  p_customer_user_id uuid,
  p_finalidade text,
  p_telefone text,
  p_evidencia text,
  p_aceito_em timestamptz
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_chave text := private.whatsapp_consentimento_chave(p_telefone);
  v_id uuid;
BEGIN
  -- Fail-closed: sem sessão ou sem papel de staff, nega.
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'registrar consentimento exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_finalidade IS NULL OR p_finalidade NOT IN ('status_pedido', 'ofertas') THEN
    RAISE EXCEPTION 'finalidade inválida' USING ERRCODE = '22023';
  END IF;
  IF p_customer_user_id IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = p_customer_user_id) THEN
    RAISE EXCEPTION 'cliente não encontrado' USING ERRCODE = 'P0002';
  END IF;
  IF v_chave IS NULL THEN
    RAISE EXCEPTION 'telefone inválido (use DDD + número brasileiro)' USING ERRCODE = '22023';
  END IF;
  IF length(btrim(COALESCE(p_evidencia, ''))) < 10 THEN
    RAISE EXCEPTION 'evidência obrigatória (mínimo 10 caracteres)' USING ERRCODE = '22023';
  END IF;
  IF p_aceito_em IS NULL OR p_aceito_em > now() THEN
    RAISE EXCEPTION 'data do aceite obrigatória e não pode estar no futuro' USING ERRCODE = '22023';
  END IF;

  -- Protocolo de locks (o MESMO do inbound): 1º telefone, 2º cliente — ordem fixa, sem deadlock;
  -- tudo é relido DEPOIS dos locks. Chaves: 'wa_consentimento:tel:<finalidade>:<phone_key>' e
  -- 'wa_consentimento:cli:<finalidade>:<customer_user_id>', via hashtextextended(…, 0).
  PERFORM pg_advisory_xact_lock(hashtextextended('wa_consentimento:tel:' || p_finalidade || ':' || v_chave, 0));
  PERFORM pg_advisory_xact_lock(hashtextextended('wa_consentimento:cli:' || p_finalidade || ':' || p_customer_user_id::text, 0));

  -- Idempotente: o mesmo (cliente, finalidade, telefone) já vigente devolve o registro existente.
  SELECT c.id INTO v_id
    FROM public.whatsapp_consentimentos c
   WHERE c.customer_user_id = p_customer_user_id AND c.finalidade = p_finalidade
     AND c.phone_key = v_chave AND c.revogado_em IS NULL;
  IF FOUND THEN
    RETURN v_id;
  END IF;

  -- O telefone já autorizou esta finalidade em OUTRO registro: não sobrescreve.
  IF EXISTS (SELECT 1 FROM public.whatsapp_consentimentos c
              WHERE c.phone_key = v_chave AND c.finalidade = p_finalidade AND c.revogado_em IS NULL) THEN
    RAISE EXCEPTION 'este telefone já tem consentimento vigente para esta finalidade em outro registro — revogue-o antes'
      USING ERRCODE = '23505';
  END IF;

  -- status_pedido: 1 destino por cliente. Telefone novo substitui o anterior (trilha preservada).
  IF p_finalidade = 'status_pedido' THEN
    UPDATE public.whatsapp_consentimentos c
       SET revogado_em = now(), revogado_por = v_uid, revogacao_origem = 'substituicao',
           revogacao_motivo = 'substituído por novo telefone'
     WHERE c.customer_user_id = p_customer_user_id AND c.finalidade = 'status_pedido'
       AND c.revogado_em IS NULL;
  END IF;

  INSERT INTO public.whatsapp_consentimentos
    (customer_user_id, finalidade, telefone, evidencia, aceito_em, registrado_por, origem)
  VALUES
    (p_customer_user_id, p_finalidade, '+55' || v_chave, btrim(p_evidencia), p_aceito_em, v_uid, 'staff')
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.whatsapp_consentimento_revogar(
  p_consentimento_id uuid,
  p_motivo text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_revogado timestamptz;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'revogar consentimento exige staff' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(COALESCE(p_motivo, ''))) < 5 THEN
    RAISE EXCEPTION 'motivo obrigatório (mínimo 5 caracteres)' USING ERRCODE = '22023';
  END IF;

  SELECT c.revogado_em INTO v_revogado
    FROM public.whatsapp_consentimentos c
   WHERE c.id = p_consentimento_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'consentimento não encontrado' USING ERRCODE = 'P0002';
  END IF;
  IF v_revogado IS NOT NULL THEN
    RETURN false;
  END IF;

  UPDATE public.whatsapp_consentimentos c
     SET revogado_em = now(), revogado_por = v_uid, revogacao_origem = 'staff',
         revogacao_motivo = btrim(p_motivo)
   WHERE c.id = p_consentimento_id;
  RETURN true;
END;
$$;

-- ------------------------------------------------------------
-- 7. Leitor único (service_role): há consentimento vigente para ESTE telefone nesta finalidade?
-- ------------------------------------------------------------
-- Igualdade da chave, nunca "algum telefone do cliente": dois compradores da mesma empresa são
-- dois consentimentos. p_customer_user_id, quando vem, também tem de casar (status_pedido: o
-- telefone reatribuído a outro cliente não libera o aviso do antigo). Telefone ilegível ⇒ false.
CREATE OR REPLACE FUNCTION public.whatsapp_consentimento_vigente(
  p_telefone text,
  p_finalidade text,
  p_customer_user_id uuid DEFAULT NULL
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.whatsapp_consentimentos c
     WHERE c.phone_key = private.whatsapp_consentimento_chave(p_telefone)
       AND c.finalidade = p_finalidade
       AND c.revogado_em IS NULL
       AND c.aceito_em <= now()
       AND (p_customer_user_id IS NULL OR c.customer_user_id = p_customer_user_id)
  );
$$;

REVOKE ALL ON FUNCTION public.whatsapp_consentimento_vigente(text, text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_vigente(text, text, uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_consentimento_registrar(uuid, text, text, text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.whatsapp_consentimento_revogar(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_registrar(uuid, text, text, text, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_revogar(uuid, text) TO authenticated;

-- ------------------------------------------------------------
-- Postcondição (aborta a transação se algo não pegou)
-- ------------------------------------------------------------
DO $post$
DECLARE
  v_reg oid := to_regprocedure('public.whatsapp_consentimento_registrar(uuid,text,text,text,timestamptz)');
  v_rev oid := to_regprocedure('public.whatsapp_consentimento_revogar(uuid,text)');
  v_vig oid := to_regprocedure('public.whatsapp_consentimento_vigente(text,text,uuid)');
  v_f oid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = 'public.whatsapp_consentimentos'::regclass AND relrowsecurity) THEN
    RAISE EXCEPTION 'C1 FALHOU: whatsapp_consentimentos sem RLS';
  END IF;
  IF has_table_privilege('anon', 'public.whatsapp_consentimentos', 'SELECT')
     OR has_table_privilege('authenticated', 'public.whatsapp_consentimentos', 'INSERT')
     OR has_table_privilege('authenticated', 'public.whatsapp_consentimentos', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.whatsapp_consentimentos', 'DELETE')
     OR has_table_privilege('service_role', 'public.whatsapp_consentimentos', 'INSERT')
     OR has_table_privilege('service_role', 'public.whatsapp_consentimentos', 'UPDATE')
     OR has_table_privilege('service_role', 'public.whatsapp_consentimentos', 'DELETE') THEN
    RAISE EXCEPTION 'C2 FALHOU: anon lê ou authenticated/service_role escreve direto em whatsapp_consentimentos';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = 'public.whatsapp_consentimentos'::regclass
              AND polcmd <> 'r') THEN
    RAISE EXCEPTION 'C3 FALHOU: sobrou policy de escrita em whatsapp_consentimentos';
  END IF;
  IF pg_get_constraintdef((SELECT oid FROM pg_constraint WHERE conname = 'whatsapp_consentimentos_finalidade_ck'
                            AND conrelid = 'public.whatsapp_consentimentos'::regclass)) NOT LIKE '%ofertas%' THEN
    RAISE EXCEPTION 'C4 FALHOU: CHECK de finalidade sem ofertas';
  END IF;
  IF (SELECT count(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
       WHERE i.indrelid = 'public.whatsapp_consentimentos'::regclass AND i.indisunique AND i.indisvalid
         AND c.relname IN ('uq_whatsapp_consentimentos_status_pedido_cliente',
                           'uq_whatsapp_consentimentos_telefone_vigente',
                           'uq_whatsapp_consentimentos_wa_message')) <> 3 THEN
    RAISE EXCEPTION 'C5 FALHOU: índices únicos vigentes ausentes ou inválidos';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.whatsapp_consentimentos'::regclass
                  AND tgname = 'trg_whatsapp_consentimentos_imutavel' AND tgenabled = 'O') THEN
    RAISE EXCEPTION 'C6 FALHOU: trigger de imutabilidade ausente';
  END IF;
  IF v_reg IS NULL OR v_rev IS NULL OR v_vig IS NULL THEN
    RAISE EXCEPTION 'C7 FALHOU: RPC ausente (registrar=% revogar=% vigente=%)', v_reg, v_rev, v_vig;
  END IF;
  IF has_function_privilege('anon', v_vig, 'EXECUTE') OR has_function_privilege('authenticated', v_vig, 'EXECUTE')
     OR has_function_privilege('public', v_vig, 'EXECUTE') OR NOT has_function_privilege('service_role', v_vig, 'EXECUTE') THEN
    RAISE EXCEPTION 'C8 FALHOU: ACL do leitor vigente errada (só service_role executa)';
  END IF;
  FOREACH v_f IN ARRAY ARRAY[v_reg, v_rev] LOOP
    IF has_function_privilege('anon', v_f, 'EXECUTE') OR has_function_privilege('public', v_f, 'EXECUTE')
       OR NOT has_function_privilege('authenticated', v_f, 'EXECUTE') THEN
      RAISE EXCEPTION 'C8 FALHOU: ACL da RPC % errada (anon/PUBLIC executa ou authenticated não)', v_f::regprocedure;
    END IF;
    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_f) THEN
      RAISE EXCEPTION 'C8 FALHOU: RPC % não é SECURITY DEFINER', v_f::regprocedure;
    END IF;
  END LOOP;
  IF private.whatsapp_consentimento_chave('+55 (37) 99999-1234') IS DISTINCT FROM '37999991234'
     OR private.whatsapp_consentimento_chave('(37) 99999-1234') IS DISTINCT FROM '37999991234'
     OR private.whatsapp_consentimento_chave('(37) 9999-1234') IS DISTINCT FROM '3799991234'
     OR private.whatsapp_consentimento_chave('+33 9 87 65 43 21') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(37) 89999-1234') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(05) 99999-1234') IS NOT NULL THEN
    RAISE EXCEPTION 'C9 FALHOU: chave canônica do telefone não confere';
  END IF;
  RAISE NOTICE 'whatsapp_consentimento_unico OK: 2 finalidades, escrita só por RPC staff, unicidade por telefone e cliente';
END
$post$;
