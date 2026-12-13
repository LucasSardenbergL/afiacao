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
--  7. Revogações DURÁVEIS (whatsapp_consentimento_revogacoes, requisitos a–e da 5ª rodada do Codex
--     no PR-6): a revogação é um FATO com instante do evento (evento_em = wa_timestamp no inbound),
--     sem FK para a conversa (sobrevive à exclusão dela), deduplicada por (wa_message_id,
--     finalidade). Escopo: o telefone com as variantes do 9 (revogar alcança mais; autorizar,
--     nunca); em 'ofertas', também o CLIENTE (PARAR em qualquer telefone
--     do cliente revoga as ofertas dele — inferido pelo telefone quando o escritor não sabe o
--     cliente). Triggers valem para QUALQUER escritor: inserir uma revogação revoga as linhas
--     vigentes com aceito_em <= evento_em; inserir um aceite com aceito_em <= a última revogação
--     que o alcança é recusado (23514) — OFERTAS velho reentregue ou fora de ordem não ressuscita.
--  8. Trava compartilhada private.whatsapp_consentimento_travar(finalidade, phone_key, cliente):
--     telefone → cliente, ordem fixa. Registrar, revogar, o inbound e a RESERVA do envio usam a
--     mesma (serializa a reserva em A contra um PARAR em B do mesmo cliente).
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
-- sem DDI, 55 na frente de 12-13 dígitos é o DDI; zero de tronco à esquerda só sai SEM DDI (depois do 55
-- um '0' fica e o DDD '0x' é recusado — Codex r9 P0: '+55 (01) 93234-5678' não vira (19) 3234-5678);
-- DDD da lista Anatel; 11 dígitos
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
  v_tinha_ddi boolean := false;
BEGIN
  -- FORMATO inteiro (Codex r7/r8 P0): ramal ('(55) 3298-7654 ramal 321', '(55) 3199-8877 (204)',
  -- '(37) 9999-1234 2') viraria OUTRO celular. Ou só dígitos (wa_id), ou um telefone brasileiro bem
  -- formado: [+55|0055|0] [(]DDD[)] [9] NNNN[-.]NNNN. Fora disso ⇒ NULL — inclusive todo DDI que não
  -- seja 55 ('+33 …', 'tel:+33…', '(+33) …', Codex r5) e '+' fora do início ('+55 +33 …', Codex r6).
  -- Codex r10 P0: o DDD formatado NUNCA começa com 0 ([1-9][0-9]); o zero de tronco só vale ANTES do
  -- DDD ('037 …', '0 37 …', '(037) …'). Assim '(04) 93234-5678' / '04 93234-5678' ⇒ NULL, em vez de
  -- perder o zero e virar o fixo (49) 3234-5678 de outra pessoa. Entrada só de dígitos não muda
  -- (ambiguidade aceita: '04932345678' é lido como tronco + (49) 3234-5678).
  IF s !~ '^[0-9]+$'
     AND lower(s) !~ '^(tel:)?[[:space:]]*(\+[[:space:]]*55|0055|0)?[[:space:]]*\(?[[:space:]]*0?[1-9][0-9][[:space:]]*\)?[[:space:].-]*(9[[:space:].-]?)?[0-9]{4}[[:space:].-]?[0-9]{4}$' THEN
    RETURN NULL;
  END IF;
  IF position('+' in s) > 0 OR left(d, 2) = '00' THEN
    d := regexp_replace(d, '^0+', '');
    IF left(d, 2) <> '55' OR length(d) NOT IN (12, 13) THEN
      RETURN NULL;
    END IF;
    d := substr(d, 3);
    v_tinha_ddi := true;
  ELSIF left(d, 2) = '55' AND length(d) IN (12, 13) THEN
    d := substr(d, 3);
    v_tinha_ddi := true;
  END IF;
  -- Zero de tronco só sem DDI (Codex r9 P0): depois do 55 o zero desloca o número para OUTRO telefone.
  IF NOT v_tinha_ddi THEN
    d := regexp_replace(d, '^0+', '');
  END IF;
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

-- Variantes do 9 de uma chave — SÓ para REVOGAR (assimetria deliberada): autorizar exige a chave
-- exata (aceite de um número nunca libera a variante); revogar alcança as duas, porque a Meta
-- entrega o `from` muitas vezes SEM o 9 e o PARAR de '553799991234' tem de achar o aceite gravado
-- como '37999991234'. Revogar a mais (um fixo da série 6 com o mesmo final) só deixa de enviar.
-- Mesmas variantes de whatsapp_phone_candidates do PR-6. A chave em si (whatsapp_consentimento_chave)
-- coincide com whatsapp_chave_telefone do PR-6 em todo número BR válido (1º candidato = número
-- nacional como veio); onde diverge (DDI estrangeiro, DDD inexistente, 11 dígitos sem o 9) esta
-- devolve NULL — nenhum consentimento existe para esse número (fail-closed).
-- Chave de um número que TRAZ o código do país (+55… / 0055… / 55 + 10-11 dígitos) — o que a Meta
-- entrega (wa_id) e o que o envio usa. Sem DDI explícito ⇒ NULL: o wa_id francês 33987654321 não vira o
-- celular de DDD 33 (Codex r4 P0). A forma nacional sem DDI só é aceita na digitação do staff.
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_chave_e164(p_telefone text)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN position('+' in COALESCE(p_telefone, '')) > 0
      OR left(regexp_replace(COALESCE(p_telefone, ''), '\D', '', 'g'), 2) = '00'
      OR (left(regexp_replace(COALESCE(p_telefone, ''), '\D', '', 'g'), 2) = '55'
          AND length(regexp_replace(COALESCE(p_telefone, ''), '\D', '', 'g')) IN (12, 13))
    THEN private.whatsapp_consentimento_chave(p_telefone)
  END;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimento_chave_e164(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_variantes(p_phone_key text)
RETURNS text[]
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_phone_key IS NULL THEN ARRAY[]::text[]
    -- simétrica: o curto só é variante se ele mesmo for celular antigo (3º dígito 6-9); (11) 9323-…
    -- sem o 9 seria fixo — outra linha (Codex rodada 3: a relação precisa ser a mesma nos 2 sentidos).
    WHEN length(p_phone_key) = 11 AND substr(p_phone_key, 3, 1) = '9' AND substr(p_phone_key, 4, 1) IN ('6', '7', '8', '9')
      THEN ARRAY[p_phone_key, left(p_phone_key, 2) || substr(p_phone_key, 4)]
    WHEN length(p_phone_key) = 10 AND substr(p_phone_key, 3, 1) IN ('6', '7', '8', '9')
      THEN ARRAY[p_phone_key, left(p_phone_key, 2) || '9' || substr(p_phone_key, 3)]
    ELSE ARRAY[p_phone_key]
  END;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimento_variantes(text) FROM PUBLIC, anon, authenticated;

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
      OR (origem = 'inbound_palavra' AND finalidade = 'ofertas' AND wa_message_id IS NOT NULL
          AND private.whatsapp_consentimento_chave_e164(telefone) IS NOT NULL)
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
-- 4b. Trava compartilhada (protocolo: telefone ANTES de cliente; quem já tem uma e precisa de
--     outro telefone na mesma transação está fora do protocolo).
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_travar(
  p_finalidade text,
  p_phone_key text,
  p_customer_user_id uuid
)
RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF p_phone_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('wa_consentimento:tel:' || p_finalidade || ':' || p_phone_key, 0));
  END IF;
  IF p_customer_user_id IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('wa_consentimento:cli:' || p_finalidade || ':' || p_customer_user_id::text, 0));
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimento_travar(text, text, uuid) FROM PUBLIC, anon, authenticated;

-- ------------------------------------------------------------
-- 4c. Revogações duráveis
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.whatsapp_consentimento_revogacoes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  finalidade text NOT NULL CHECK (finalidade IN ('status_pedido', 'ofertas')),
  phone_key text CHECK (phone_key IS NULL OR phone_key ~ '^[1-9][0-9]{9,10}$'),
  customer_user_id uuid,
  -- Instante do EVENTO (inbound: wa_timestamp da mensagem PARAR; staff: now()). É ele que ordena.
  evento_em timestamptz NOT NULL,
  origem text NOT NULL,
  wa_message_id text,
  registrado_por uuid REFERENCES auth.users(id),
  motivo text,
  -- Clientes que o fato alcança, CONGELADOS na gravação (o trigger calcula; o escritor não escolhe).
  clientes_alcancados uuid[] NOT NULL DEFAULT ARRAY[]::uuid[],
  -- Cadastro em que o staff registrou o pedido (Codex r11 P1). NÃO é escopo (não revoga nada — isso é
  -- customer_user_id/clientes_alcancados): só diz em qual linha o motivo integral pode ficar.
  cliente_origem uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT whatsapp_consentimento_revogacoes_alvo_ck
    CHECK (phone_key IS NOT NULL OR customer_user_id IS NOT NULL),
  -- Escopo de cliente só em 'ofertas': o PARAR de um comprador não cala o aviso de pedido de outro.
  CONSTRAINT whatsapp_consentimento_revogacoes_cliente_ck
    CHECK (customer_user_id IS NULL OR finalidade = 'ofertas'),
  CONSTRAINT whatsapp_consentimento_revogacoes_origem_ck
    CHECK (
      (origem = 'staff' AND registrado_por IS NOT NULL AND wa_message_id IS NULL
       AND length(btrim(COALESCE(motivo, ''))) >= 5)
      OR (origem = 'inbound_parar' AND wa_message_id IS NOT NULL)
      OR (origem = 'substituicao' AND registrado_por IS NOT NULL AND wa_message_id IS NULL)
    )
);

ALTER TABLE public.whatsapp_consentimento_revogacoes ADD COLUMN IF NOT EXISTS cliente_origem uuid;

CREATE UNIQUE INDEX IF NOT EXISTS uq_whatsapp_consentimento_revogacoes_wa_message
  ON public.whatsapp_consentimento_revogacoes (wa_message_id, finalidade)
  WHERE wa_message_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_whatsapp_consentimento_revogacoes_telefone
  ON public.whatsapp_consentimento_revogacoes (phone_key, finalidade, evento_em)
  WHERE phone_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_whatsapp_consentimento_revogacoes_cliente
  ON public.whatsapp_consentimento_revogacoes (customer_user_id, finalidade, evento_em)
  WHERE customer_user_id IS NOT NULL;

ALTER TABLE public.whatsapp_consentimento_revogacoes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.whatsapp_consentimento_revogacoes FROM anon;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_consentimento_revogacoes
  FROM PUBLIC, anon, authenticated, service_role;

DROP POLICY IF EXISTS "whatsapp_consentimento_revogacoes_select_staff" ON public.whatsapp_consentimento_revogacoes;
CREATE POLICY "whatsapp_consentimento_revogacoes_select_staff"
  ON public.whatsapp_consentimento_revogacoes FOR SELECT TO authenticated
  USING (
    ((SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))
     OR (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)))
    AND (SELECT COALESCE(private.pode_ver_carteira_completa((SELECT auth.uid())), false))
  );

-- Clientes ligados a um telefone (qualquer variante do 9): pelos consentimentos (qualquer finalidade,
-- histórico incluído) E pelo cadastro (profiles.phone e customer_contacts.phone — o comprador). É o escopo de cliente do PARAR do inbound em
-- 'ofertas': sem escolher UM cliente (os aliases fiscais do grupo são 2 cadastros legítimos — Codex
-- adversarial P0), revoga as ofertas de TODOS os plausíveis. Revogar a mais só deixa de enviar.
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_clientes_do_telefone(p_phone_key text)
RETURNS uuid[]
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(array_agg(DISTINCT k ORDER BY k), ARRAY[]::uuid[])
    FROM (
      SELECT c.customer_user_id AS k
        FROM public.whatsapp_consentimentos c
       WHERE c.phone_key = ANY (private.whatsapp_consentimento_variantes(p_phone_key))
         AND c.customer_user_id IS NOT NULL
      UNION
      SELECT cc.customer_user_id
        FROM public.customer_contacts cc
       WHERE cc.phone IS NOT NULL AND cc.customer_user_id IS NOT NULL
         -- Codex r11 P0: cadastro com o DDI colado sem '+' ('55 (37) 99999-1234') dá chave NULL e o PARAR
         -- não o alcançava. SÓ neste escopo (revogar a mais só deixa de enviar) vale TAMBÉM a leitura com
         -- '+' na frente. É OU, não troca: '55 3222-1234' (DDD 55, fixo) só é válido na leitura original.
         AND (private.whatsapp_consentimento_chave(cc.phone) = ANY (private.whatsapp_consentimento_variantes(p_phone_key))
              OR (position('+' in cc.phone) = 0
                  AND private.whatsapp_consentimento_chave('+' || btrim(cc.phone)) = ANY (private.whatsapp_consentimento_variantes(p_phone_key))))
      UNION
      SELECT p.user_id
        FROM public.profiles p
       WHERE p.phone IS NOT NULL
         -- Codex r11 P0: idem (leitura original OU com '+' na frente).
         AND (private.whatsapp_consentimento_chave(p.phone) = ANY (private.whatsapp_consentimento_variantes(p_phone_key))
              OR (position('+' in p.phone) = 0
                  AND private.whatsapp_consentimento_chave('+' || btrim(p.phone)) = ANY (private.whatsapp_consentimento_variantes(p_phone_key))))
    ) u
   WHERE p_phone_key IS NOT NULL;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimento_clientes_do_telefone(text) FROM PUBLIC, anon, authenticated;

-- Alguma revogação alcança (finalidade, telefone, cliente) com evento_em >= p_aceito_em? Alcança se
-- casa uma variante do telefone, ou se o cliente é o do fato ou está no conjunto congelado dele.
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_revogado(
  p_finalidade text,
  p_phone_key text,
  p_customer_user_id uuid,
  p_aceito_em timestamptz
)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.whatsapp_consentimento_revogacoes r
     WHERE r.finalidade = p_finalidade
       AND r.evento_em >= p_aceito_em
       AND (r.phone_key = ANY (private.whatsapp_consentimento_variantes(p_phone_key))
            OR (p_customer_user_id IS NOT NULL AND r.customer_user_id = p_customer_user_id)
            OR (p_customer_user_id IS NOT NULL AND p_customer_user_id = ANY (r.clientes_alcancados)))
  );
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimento_revogado(text, text, uuid, timestamptz) FROM PUBLIC, anon, authenticated;

-- Antes de gravar a revogação: trava as variantes do telefone e, no PARAR do inbound em 'ofertas',
-- os clientes que ele alcança (ordem: telefones, depois clientes, cada grupo ordenado). Deadlock
-- residual entre caminhos é detectado pelo Postgres (40P01) e aborta uma transação inteira.
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_revogacao_antes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  PERFORM private.whatsapp_consentimento_travar(NEW.finalidade, v, NULL)
     FROM unnest(private.whatsapp_consentimento_variantes(NEW.phone_key)) AS v ORDER BY v;
  -- O escritor não escolhe o escopo: só o PARAR do inbound em 'ofertas' alcança os clientes do telefone.
  NEW.clientes_alcancados := CASE
    WHEN NEW.origem = 'inbound_parar' AND NEW.finalidade = 'ofertas'
      THEN private.whatsapp_consentimento_clientes_do_telefone(NEW.phone_key)
    ELSE ARRAY[]::uuid[] END;
  PERFORM private.whatsapp_consentimento_travar(NEW.finalidade, NULL, k)
     FROM unnest(NEW.clientes_alcancados
       || CASE WHEN NEW.customer_user_id IS NOT NULL THEN ARRAY[NEW.customer_user_id] ELSE ARRAY[]::uuid[] END) AS k
     GROUP BY k ORDER BY k;
  RETURN NEW;
END;
$$;

-- Depois de gravar: revoga o que a revogação alcança e que foi aceito ATÉ o instante do evento.
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_revogacao_aplicar()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  UPDATE public.whatsapp_consentimentos c
     SET revogado_em = now(),
         revogacao_origem = NEW.origem,
         revogado_por = NEW.registrado_por,
         -- Codex r10 P1 / r11 P1: o texto livre do motivo não atravessa o cadastro. O integral fica só
         -- na(s) linha(s) do cliente de ORIGEM do pedido (e no fato, …_revogacoes, só gestão); toda outra
         -- linha alcançada (variante do 9, sem cliente) recebe o neutro — seja quem for que revogou: a
         -- gestão opera tudo, então a regra não pode depender de permissão. Inbound (sem staff) mantém.
         -- A origem vem de cliente_origem (o fato de staff é do TELEFONE: customer_user_id fica NULL
         -- para não virar escopo de cliente), com customer_user_id de reserva.
         revogacao_motivo = CASE WHEN NEW.registrado_por IS NOT NULL AND c.customer_user_id IS DISTINCT FROM COALESCE(NEW.cliente_origem, NEW.customer_user_id)
           THEN 'revogado por pedido registrado em outro cadastro' ELSE NEW.motivo END,
         revogacao_wa_message_id = NEW.wa_message_id
   WHERE c.revogado_em IS NULL
     AND c.finalidade = NEW.finalidade
     AND c.aceito_em <= NEW.evento_em
     AND (c.phone_key = ANY (private.whatsapp_consentimento_variantes(NEW.phone_key))
          OR (NEW.customer_user_id IS NOT NULL AND c.customer_user_id = NEW.customer_user_id)
          OR c.customer_user_id = ANY (NEW.clientes_alcancados));
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_revogacoes_imutavel()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'whatsapp_consentimento_revogacoes: revogação é fato imutável' USING ERRCODE = '42501';
END;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimento_revogacao_antes() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.whatsapp_consentimento_revogacao_aplicar() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.whatsapp_consentimento_revogacoes_imutavel() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_whatsapp_consentimento_revogacao_antes ON public.whatsapp_consentimento_revogacoes;
CREATE TRIGGER trg_whatsapp_consentimento_revogacao_antes
  BEFORE INSERT ON public.whatsapp_consentimento_revogacoes
  FOR EACH ROW EXECUTE FUNCTION private.whatsapp_consentimento_revogacao_antes();
DROP TRIGGER IF EXISTS trg_whatsapp_consentimento_revogacao_aplicar ON public.whatsapp_consentimento_revogacoes;
CREATE TRIGGER trg_whatsapp_consentimento_revogacao_aplicar
  AFTER INSERT ON public.whatsapp_consentimento_revogacoes
  FOR EACH ROW EXECUTE FUNCTION private.whatsapp_consentimento_revogacao_aplicar();
DROP TRIGGER IF EXISTS trg_whatsapp_consentimento_revogacoes_imutavel ON public.whatsapp_consentimento_revogacoes;
CREATE TRIGGER trg_whatsapp_consentimento_revogacoes_imutavel
  BEFORE UPDATE OR DELETE ON public.whatsapp_consentimento_revogacoes
  FOR EACH ROW EXECUTE FUNCTION private.whatsapp_consentimento_revogacoes_imutavel();

-- Aceite novo: trava e recusa o que é anterior (ou simultâneo) à última revogação que o alcança.
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_aceite_antes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  -- coluna gerada ainda não existe no BEFORE: recalcula a chave pela MESMA função.
  v_chave text := private.whatsapp_consentimento_chave(NEW.telefone);
BEGIN
  -- Vale para QUALQUER escritor (o PR-5 só olha revogado_em; aceite futuro viraria vigente sozinho).
  IF NEW.aceito_em > now() THEN
    RAISE EXCEPTION 'aceite no futuro' USING ERRCODE = '22023';
  END IF;
  PERFORM private.whatsapp_consentimento_travar(NEW.finalidade, v_chave, NEW.customer_user_id);
  IF private.whatsapp_consentimento_revogado(NEW.finalidade, v_chave, NEW.customer_user_id, NEW.aceito_em) THEN
    RAISE EXCEPTION 'aceite anterior à última revogação deste telefone/cliente — só um aceite posterior reativa'
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.whatsapp_consentimento_aceite_antes() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_whatsapp_consentimentos_aceite_antes ON public.whatsapp_consentimentos;
CREATE TRIGGER trg_whatsapp_consentimentos_aceite_antes
  BEFORE INSERT ON public.whatsapp_consentimentos
  FOR EACH ROW EXECUTE FUNCTION private.whatsapp_consentimento_aceite_antes();

-- ------------------------------------------------------------
-- 5. ACL/RLS: staff lê; ninguém do app escreve direto (só pelas RPCs abaixo).
-- ------------------------------------------------------------
DROP POLICY IF EXISTS "whatsapp_consentimentos_master_all" ON public.whatsapp_consentimentos;

-- Leitura com a MESMA regra de contato da v_perfil_contato (telefone e evidência são contato): staff vê o
-- cliente da sua carteira/cobertura; gestão vê tudo, inclusive aceite de inbound ainda sem cliente.
DROP POLICY IF EXISTS "whatsapp_consentimentos_select_staff" ON public.whatsapp_consentimentos;
CREATE POLICY "whatsapp_consentimentos_select_staff"
  ON public.whatsapp_consentimentos FOR SELECT TO authenticated
  USING (
    ((SELECT public.has_role((SELECT auth.uid()), 'employee'::public.app_role))
     OR (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role)))
    AND ((SELECT COALESCE(private.pode_ver_carteira_completa((SELECT auth.uid())), false))
         OR customer_user_id IN (SELECT private.clientes_contato_visiveis((SELECT auth.uid()))))
  );
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.whatsapp_consentimentos FROM PUBLIC, anon, authenticated, service_role;

-- ------------------------------------------------------------
-- 6. RPCs de staff
-- ------------------------------------------------------------
-- Carteira nas ESCRITAS (Codex r5 P1): a mesma regra da policy de leitura. Gestão (carteira completa)
-- opera tudo; o resto só clientes da própria carteira/cobertura. Linha sem cliente ⇒ só a gestão.
CREATE OR REPLACE FUNCTION private.whatsapp_consentimento_pode_operar(p_uid uuid, p_customer uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p_uid IS NOT NULL
     AND (COALESCE(private.pode_ver_carteira_completa(p_uid), false)
          OR (p_customer IS NOT NULL
              AND p_customer IN (SELECT private.clientes_contato_visiveis(p_uid))));
$$;
REVOKE ALL ON FUNCTION private.whatsapp_consentimento_pode_operar(uuid, uuid) FROM PUBLIC, anon, authenticated;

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
  v_atual public.whatsapp_consentimentos%ROWTYPE;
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
  IF NOT private.whatsapp_consentimento_pode_operar(v_uid, p_customer_user_id) THEN
    RAISE EXCEPTION 'cliente fora da sua carteira' USING ERRCODE = '42501';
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
  PERFORM private.whatsapp_consentimento_travar(p_finalidade, v_chave, p_customer_user_id);

  -- Mesmo (cliente, finalidade, telefone) já vigente: a MESMA evidência (aceite igual ou mais
  -- antigo) devolve o registro existente; um aceite POSTERIOR comprovado é renovação — vira linha
  -- nova (senão um PARAR atrasado, entre os dois aceites, derrubaria o último evento real).
  SELECT * INTO v_atual
    FROM public.whatsapp_consentimentos c
   WHERE c.customer_user_id = p_customer_user_id AND c.finalidade = p_finalidade
     AND c.phone_key = v_chave AND c.revogado_em IS NULL;
  IF FOUND THEN
    IF p_aceito_em <= v_atual.aceito_em THEN
      RETURN v_atual.id;
    END IF;
    UPDATE public.whatsapp_consentimentos c
       SET revogado_em = now(), revogado_por = v_uid, revogacao_origem = 'substituicao',
           revogacao_motivo = 'renovado por aceite posterior'
     WHERE c.id = v_atual.id;
  ELSE
    -- O telefone já autorizou esta finalidade em OUTRO registro.
    SELECT * INTO v_atual
      FROM public.whatsapp_consentimentos c
     WHERE c.phone_key = v_chave AND c.finalidade = p_finalidade AND c.revogado_em IS NULL;
    IF FOUND THEN
      IF v_atual.customer_user_id IS NULL AND v_atual.origem = 'inbound_palavra' THEN
        -- Vínculo verificado pelo staff: o aceite do WhatsApp sem cliente passa a ser deste cliente.
        UPDATE public.whatsapp_consentimentos c
           SET revogado_em = now(), revogado_por = v_uid, revogacao_origem = 'substituicao',
               revogacao_motivo = 'vinculado ao cliente pela equipe'
         WHERE c.id = v_atual.id;
      ELSE
        -- Codex r9 P1: não confirmar consentimento de cliente fora da carteira.
        IF NOT COALESCE(private.whatsapp_consentimento_pode_operar(v_uid, v_atual.customer_user_id), false) THEN
          RAISE EXCEPTION 'não foi possível registrar este telefone para esta finalidade — peça à gestão' USING ERRCODE = '42501';
        END IF;
        RAISE EXCEPTION 'este telefone já tem consentimento vigente para esta finalidade em outro registro — revogue-o antes'
          USING ERRCODE = '23505';
      END IF;
    END IF;
  END IF;

  -- status_pedido: 1 destino por cliente. Telefone novo substitui o anterior e deixa um FATO durável
  -- para o telefone retirado (reapresentar o aceite antigo dele não restaura o destino). Se o novo é
  -- a variante do 9 do MESMO número, é correção de cadastro: carimba sem fato.
  IF p_finalidade = 'status_pedido' THEN
    SELECT * INTO v_atual
      FROM public.whatsapp_consentimentos c
     WHERE c.customer_user_id = p_customer_user_id AND c.finalidade = 'status_pedido'
       AND c.revogado_em IS NULL;
    IF FOUND THEN
      -- Só um aceite POSTERIOR ao do destino vigente troca o destino (ficha antiga não reverte a troca).
      IF p_aceito_em <= v_atual.aceito_em THEN
        RAISE EXCEPTION 'aceite anterior ao do destino vigente — só um aceite posterior troca o telefone'
          USING ERRCODE = '23514';
      END IF;
      -- Fato durável do telefone retirado. Na correção para a variante do 9 do MESMO número o fato vale
      -- até um instante antes do novo aceite (as variantes se alcançam: com now() ele barraria o novo).
      INSERT INTO public.whatsapp_consentimento_revogacoes
        (finalidade, phone_key, evento_em, origem, registrado_por, motivo, cliente_origem)
      VALUES
        ('status_pedido', v_atual.phone_key,
         CASE WHEN v_chave = ANY (private.whatsapp_consentimento_variantes(v_atual.phone_key))
              THEN p_aceito_em - interval '1 microsecond' ELSE now() END,
         'substituicao', v_uid, 'substituído por novo telefone', p_customer_user_id);
    END IF;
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
  v_alvo public.whatsapp_consentimentos%ROWTYPE;
  v_calou boolean;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'revogar consentimento exige staff' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(COALESCE(p_motivo, ''))) < 5 THEN
    RAISE EXCEPTION 'motivo obrigatório (mínimo 5 caracteres)' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_alvo FROM public.whatsapp_consentimentos c WHERE c.id = p_consentimento_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'consentimento não encontrado' USING ERRCODE = 'P0002';
  END IF;
  IF NOT private.whatsapp_consentimento_pode_operar(v_uid, v_alvo.customer_user_id) THEN
    RAISE EXCEPTION 'consentimento fora da sua carteira' USING ERRCODE = '42501';
  END IF;
  -- Trava ANTES do lock de linha (mesma ordem do registrar e do inbound) e relê.
  PERFORM private.whatsapp_consentimento_travar(v_alvo.finalidade, v_alvo.phone_key, NULL);
  SELECT * INTO v_alvo FROM public.whatsapp_consentimentos c WHERE c.id = p_consentimento_id FOR UPDATE;
  -- Todo pedido de parada é um FATO novo, mesmo sobre uma linha já revogada (Codex r4 P0): o pedido
  -- das 12h vale contra um aceite das 11h que chegue atrasado, e alcança a linha renovada/corrigida
  -- para a variante do 9 que a tela não viu. Repetir é inócuo (só reforça a revogação).
  -- Devolve se havia algo vigente que este pedido calou (a tela diz o que de fato aconteceu).
  v_calou := EXISTS (SELECT 1 FROM public.whatsapp_consentimentos c
                      WHERE c.revogado_em IS NULL AND c.finalidade = v_alvo.finalidade
                        AND c.phone_key = ANY (private.whatsapp_consentimento_variantes(v_alvo.phone_key))
                        AND private.whatsapp_consentimento_pode_operar(v_uid, c.customer_user_id));
  -- Revogação durável do TELEFONE nesta finalidade (não do cliente: outro comprador segue com o dele).
  INSERT INTO public.whatsapp_consentimento_revogacoes
    (finalidade, phone_key, evento_em, origem, registrado_por, motivo, cliente_origem)
  VALUES
    (v_alvo.finalidade, v_alvo.phone_key, now(), 'staff', v_uid, btrim(p_motivo), v_alvo.customer_user_id);
  RETURN v_calou;
END;
$$;

-- Pedido de parada SEM registro prévio (Codex r6 P0): o cliente pede para parar no balcão às 10h e a
-- ficha de aceite das 9h só é lançada às 11h. O fato tem de existir antes de qualquer linha, por
-- telefone e finalidade — a guarda de aceite (aceito_em <= evento_em) barra a ficha atrasada.
CREATE OR REPLACE FUNCTION public.whatsapp_consentimento_registrar_parada(
  p_customer_user_id uuid,
  p_finalidade text,
  p_telefone text,
  p_motivo text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_chave text := private.whatsapp_consentimento_chave(p_telefone);
  v_calou boolean;
BEGIN
  IF v_uid IS NULL
     OR NOT (COALESCE(public.has_role(v_uid, 'employee'::public.app_role), false)
             OR COALESCE(public.has_role(v_uid, 'master'::public.app_role), false)) THEN
    RAISE EXCEPTION 'registrar pedido de parada exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_finalidade IS NULL OR p_finalidade NOT IN ('status_pedido', 'ofertas') THEN
    RAISE EXCEPTION 'finalidade inválida' USING ERRCODE = '22023';
  END IF;
  IF p_customer_user_id IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = p_customer_user_id) THEN
    RAISE EXCEPTION 'cliente não encontrado' USING ERRCODE = 'P0002';
  END IF;
  IF NOT COALESCE(private.whatsapp_consentimento_pode_operar(v_uid, p_customer_user_id), false) THEN
    RAISE EXCEPTION 'pedido de parada: cliente fora da sua carteira' USING ERRCODE = '42501';
  END IF;
  IF v_chave IS NULL THEN
    RAISE EXCEPTION 'telefone inválido (use DDD + número brasileiro)' USING ERRCODE = '22023';
  END IF;
  IF length(btrim(COALESCE(p_motivo, ''))) < 5 THEN
    RAISE EXCEPTION 'motivo obrigatório (mínimo 5 caracteres)' USING ERRCODE = '22023';
  END IF;
  PERFORM private.whatsapp_consentimento_travar(p_finalidade, v_chave, NULL);
  v_calou := EXISTS (SELECT 1 FROM public.whatsapp_consentimentos c
                      WHERE c.revogado_em IS NULL AND c.finalidade = p_finalidade
                        AND c.phone_key = ANY (private.whatsapp_consentimento_variantes(v_chave))
                        -- Só o que o staff enxerga (Codex r8 P1): o retorno não revela consentimento alheio.
                        AND private.whatsapp_consentimento_pode_operar(v_uid, c.customer_user_id));
  -- Fato do TELEFONE (como o revogar): não cala outro comprador do mesmo cliente.
  INSERT INTO public.whatsapp_consentimento_revogacoes
    (finalidade, phone_key, evento_em, origem, registrado_por, motivo, cliente_origem)
  VALUES
    (p_finalidade, v_chave, now(), 'staff', v_uid, btrim(p_motivo), p_customer_user_id);
  RETURN v_calou;
END;
$$;

-- ------------------------------------------------------------
-- 7. Leitor único (service_role): há consentimento vigente para ESTE telefone nesta finalidade?
-- ------------------------------------------------------------
-- Igualdade da chave, nunca "algum telefone do cliente": dois compradores da mesma empresa são
-- dois consentimentos. p_customer_user_id, quando vem, também tem de casar (status_pedido: o
-- telefone reatribuído a outro cliente não libera o aviso do antigo; um aceite de inbound ainda
-- SEM cliente não autoriza a proposta de cliente nenhum até o staff vincular — Codex adversarial P0).
-- Qualquer revogação que alcance o telefone — ou, em 'ofertas',
-- o cliente — com evento_em >= aceito_em derruba. Telefone ilegível ⇒ false.
-- Na RESERVA do envio: chame private.whatsapp_consentimento_travar(finalidade, chave, cliente) antes.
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
     WHERE c.phone_key = private.whatsapp_consentimento_chave_e164(p_telefone)
       AND c.finalidade = p_finalidade
       AND c.revogado_em IS NULL
       AND c.aceito_em <= now()
       AND (p_customer_user_id IS NULL OR c.customer_user_id = p_customer_user_id)
       AND NOT private.whatsapp_consentimento_revogado(
             c.finalidade, c.phone_key, COALESCE(p_customer_user_id, c.customer_user_id), c.aceito_em)
  );
$$;

REVOKE ALL ON FUNCTION public.whatsapp_consentimento_vigente(text, text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_vigente(text, text, uuid) TO service_role;

REVOKE ALL ON FUNCTION public.whatsapp_consentimento_registrar(uuid, text, text, text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.whatsapp_consentimento_revogar(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_registrar(uuid, text, text, text, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_revogar(uuid, text) TO authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_consentimento_registrar_parada(uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.whatsapp_consentimento_registrar_parada(uuid, text, text, text) TO authenticated;

-- ------------------------------------------------------------
-- Postcondição (aborta a transação se algo não pegou)
-- ------------------------------------------------------------
DO $post$
DECLARE
  v_reg oid := to_regprocedure('public.whatsapp_consentimento_registrar(uuid,text,text,text,timestamptz)');
  v_rev oid := to_regprocedure('public.whatsapp_consentimento_revogar(uuid,text)');
  v_vig oid := to_regprocedure('public.whatsapp_consentimento_vigente(text,text,uuid)');
  v_par oid := to_regprocedure('public.whatsapp_consentimento_registrar_parada(uuid,text,text,text)');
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
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'whatsapp_consentimentos'
                  AND policyname = 'whatsapp_consentimentos_select_staff' AND qual LIKE '%clientes_contato_visiveis%') THEN
    RAISE EXCEPTION 'C3b FALHOU: leitura de consentimento não segue a carteira — telefone/evidência vazam fora dela';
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
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = 'public.whatsapp_consentimento_revogacoes'::regclass AND relrowsecurity)
     OR has_table_privilege('anon', 'public.whatsapp_consentimento_revogacoes', 'SELECT')
     OR has_table_privilege('authenticated', 'public.whatsapp_consentimento_revogacoes', 'INSERT')
     OR has_table_privilege('service_role', 'public.whatsapp_consentimento_revogacoes', 'INSERT')
     OR has_table_privilege('service_role', 'public.whatsapp_consentimento_revogacoes', 'DELETE') THEN
    RAISE EXCEPTION 'C10 FALHOU: whatsapp_consentimento_revogacoes sem RLS ou com escrita direta';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgenabled = 'O' AND tgname IN (
        'trg_whatsapp_consentimentos_aceite_antes', 'trg_whatsapp_consentimento_revogacao_antes',
        'trg_whatsapp_consentimento_revogacao_aplicar', 'trg_whatsapp_consentimento_revogacoes_imutavel')) <> 4 THEN
    RAISE EXCEPTION 'C11 FALHOU: triggers de revogação durável ausentes';
  END IF;
  IF v_reg IS NULL OR v_rev IS NULL OR v_vig IS NULL OR v_par IS NULL THEN
    RAISE EXCEPTION 'C7 FALHOU: RPC ausente (registrar=% revogar=% vigente=%)', v_reg, v_rev, v_vig;
  END IF;
  IF has_function_privilege('anon', v_vig, 'EXECUTE') OR has_function_privilege('authenticated', v_vig, 'EXECUTE')
     OR has_function_privilege('public', v_vig, 'EXECUTE') OR NOT has_function_privilege('service_role', v_vig, 'EXECUTE') THEN
    RAISE EXCEPTION 'C8 FALHOU: ACL do leitor vigente errada (só service_role executa)';
  END IF;
  FOREACH v_f IN ARRAY ARRAY[v_reg, v_rev, v_par] LOOP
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
     OR private.whatsapp_consentimento_chave('tel:+33987654321') IS NOT NULL
     OR private.whatsapp_consentimento_chave('+55 +33 9 87 65 43 21') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(55) 3298-7654 ramal 321') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(+33) 9 87 65 43 21') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(55) 3199-8877 (204)') IS NOT NULL
     OR private.whatsapp_consentimento_chave('0037999991234') IS NOT NULL
     OR private.whatsapp_consentimento_chave('037999991234') IS DISTINCT FROM '37999991234'
     OR private.whatsapp_consentimento_chave('+55 (01) 93234-5678') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(04) 93234-5678') IS NOT NULL
     OR private.whatsapp_consentimento_chave('04 93234-5678') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(01) 3234-5678') IS NOT NULL
     OR private.whatsapp_consentimento_chave('+55 (04) 93234-5678') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(037) 99999-1234') IS DISTINCT FROM '37999991234'
     OR private.whatsapp_consentimento_chave('037 99999-1234') IS DISTINCT FROM '37999991234'
     OR private.whatsapp_consentimento_chave('0 37 99999-1234') IS DISTINCT FROM '37999991234'
     OR private.whatsapp_consentimento_chave('(37) 99999-1234') IS DISTINCT FROM '37999991234'
     OR private.whatsapp_consentimento_chave('019 3234-5678') IS DISTINCT FROM '1932345678'
     OR private.whatsapp_consentimento_chave('5501932345678') IS NOT NULL
     OR private.whatsapp_consentimento_chave('+55 (05) 93234-5678') IS NOT NULL
     OR private.whatsapp_consentimento_chave('0055 01 93234-5678') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(37) 9999-1234 2') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(37) 89999-1234') IS NOT NULL
     OR private.whatsapp_consentimento_chave('(05) 99999-1234') IS NOT NULL THEN
    RAISE EXCEPTION 'C9 FALHOU: chave canônica do telefone não confere';
  END IF;
  RAISE NOTICE 'whatsapp_consentimento_unico OK: 2 finalidades, escrita só por RPC staff, unicidade por telefone e cliente, revogação durável';
END
$post$;
