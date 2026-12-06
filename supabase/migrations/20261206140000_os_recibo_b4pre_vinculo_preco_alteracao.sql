-- ============================================================
-- OS por recibo — os 4 bloqueadores residuais do B2 (#4495) para ligar private.recibo_por_conta_habilitado().
-- A FLAG CONTINUA DESLIGADA: ligar é o B4 (depende também do B1a/B1b/B3). Depende das migrations
-- 20261204141359 (PR-A2) e 20261204223000 (A3a): aplique nessa ordem.
--
--   1  VÍNCULO PROTEGIDO. `omie_ordens_servico.recibo_*` (e order_id/omie_codigo_os de uma linha carimbada) só mudam
--      em escrita CONTROLADA. Antes, a policy FOR ALL do espelho deixava o staff apagar o recibo_id — e a OS caía no
--      legado, que ignora o desconto.
--   2  PREÇO VIGENTE NO SERVIDOR. Em pedido COM recibo, `orders.items/subtotal/total/delivery_fee` (e id/user_id) só
--      mudam em escrita controlada. Antes, o titular (RLS "Users can update their own orders") e o staff reescreviam
--      o unitário que o AlterarOS manda como "intocado". Agora `orders.items` de OS de recibo é a fonte do servidor —
--      e o registro local só grava itens que CONFEREM com as linhas do recibo (código/descrição, q, u, desconto).
--   3  gravar_local_os_recibo deixa de ignorar o `items` de um `orders` que já existe: reescreve junto com o total
--      quando o app não mexeu desde a última gravação do recibo (`recibo_itens`, coluna dedicada, 1 escritor), e na
--      1ª adoção materializa a chave `desconto` pelas linhas do recibo SEM tocar o unitário (pareamento 1:1 e não
--      ambíguo; senão nada muda e a resposta diz `itens_conferidos: false`).
--   4  OMIE ACEITOU E O APP NÃO GRAVOU. A troca de preço de OS de recibo passa por uma INTENÇÃO
--      (`os_recibo_alteracao`): preparar (antes do AlterarOS) → resolver aplicada/descartada (depois). Intenção
--      pendente bloqueia a próxima troca de preço e o registro local até ser reconciliada pela edge (ConsultarOS
--      comparando as linhas do Omie com a intenção e com a base). Precisão > recall: divergente fica pendente; a
--      saída manual é do founder no SQL Editor (resolver com o JWT de service_role), depois de conferir no Omie.
--
-- ESCRITA CONTROLADA (`private.os_recibo_escrita_controlada()`): GUC transaction-local `afiacao.os_recibo_escrita`
-- = 'on' — ligado SÓ pelas RPCs desta frente, e desligado antes de elas retornarem — e a sessão não é papel de
-- cliente (authenticated/anon, pelo `role` da sessão E pelo JWT); OU a sessão é o DONO das tabelas sem SET ROLE
-- (SQL Editor do founder). Cliente nunca passa, nem forjando o GUC. A service_role direta (edge fora da RPC) não passa.
--
-- Legado (pedido sem recibo) idêntico: os triggers só agem no pedido que tem recibo; com a flag false não há recibo
-- (0 em prod — psql-ro 2026-12-06) e nenhuma RPC antiga muda de comportamento.
-- Aplicação: `bun run db:aplicar` (a transação é do executor — sem BEGIN/COMMIT aqui). Aditiva e idempotente.
-- ============================================================

-- O que o RECIBO gravou em `orders.items` por último (dono dos itens, como recibo_total é do total). 1 escritor.
ALTER TABLE public.omie_ordens_servico ADD COLUMN IF NOT EXISTS recibo_itens jsonb;

-- ── Escrita controlada ───────────────────────────────────────────────────────────────────────────────────────────
-- NÃO é SECURITY DEFINER: lê o papel da SESSÃO (dentro de trigger/RPC SECURITY DEFINER, `role` e o JWT continuam os
-- do chamador; só o current_user muda). Nunca devolve NULL.
CREATE OR REPLACE FUNCTION private.os_recibo_escrita_controlada()
RETURNS boolean
LANGUAGE plpgsql
STABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_role text := coalesce(nullif(current_setting('role', true), ''), 'none');
  v_jwt text := coalesce(auth.role(), '');
BEGIN
  IF v_role IN ('authenticated', 'anon') OR v_jwt IN ('authenticated', 'anon') THEN
    RETURN false;
  END IF;
  IF coalesce(current_setting('afiacao.os_recibo_escrita', true), '') = 'on' THEN
    RETURN true;
  END IF;
  -- Dono das tabelas sem SET ROLE (SQL Editor). PostgREST entra como `authenticator` + SET ROLE.
  RETURN coalesce(v_role = 'none'
                  AND (SELECT r.oid FROM pg_roles r WHERE r.rolname = session_user)
                      = (SELECT c.relowner FROM pg_class c WHERE c.oid = 'public.orders'::regclass), false);
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_escrita_controlada() FROM PUBLIC, anon, authenticated;

-- "Este pedido tem recibo?" — a mesma pergunta nos dois triggers (recibo criado OU espelho carimbado).
CREATE OR REPLACE FUNCTION private.os_recibo_pedido_tem_recibo(p_order_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p_order_id IS NOT NULL
     AND (EXISTS (SELECT 1 FROM public.pedido_recibo_conta o WHERE o.os_order_id = p_order_id)
          OR EXISTS (SELECT 1 FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id AND s.recibo_id IS NOT NULL))
$$;
REVOKE ALL ON FUNCTION private.os_recibo_pedido_tem_recibo(uuid) FROM PUBLIC, anon, authenticated;

-- ── 1. Vínculo protegido (espelho) ───────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION private.os_recibo_vinculo_protegido()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.recibo_id IS NULL AND NEW.recibo_seq IS NULL AND NEW.recibo_versao IS NULL
       AND NEW.recibo_total IS NULL AND NEW.recibo_itens IS NULL THEN
      RETURN NEW;
    END IF;
  ELSIF NEW.recibo_id IS NOT DISTINCT FROM OLD.recibo_id AND NEW.recibo_seq IS NOT DISTINCT FROM OLD.recibo_seq
        AND NEW.recibo_versao IS NOT DISTINCT FROM OLD.recibo_versao AND NEW.recibo_total IS NOT DISTINCT FROM OLD.recibo_total
        AND NEW.recibo_itens IS NOT DISTINCT FROM OLD.recibo_itens
        AND (OLD.recibo_id IS NULL
             OR (NEW.order_id IS NOT DISTINCT FROM OLD.order_id AND NEW.omie_codigo_os IS NOT DISTINCT FROM OLD.omie_codigo_os)) THEN
    RETURN NEW;
  END IF;
  IF private.os_recibo_escrita_controlada() IS TRUE THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'OS_RECIBO_VINCULO_PROTEGIDO: o vinculo do recibo no espelho da OS de % so muda pelo registro local', NEW.order_id
    USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_vinculo_protegido() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS os_recibo_vinculo_protegido ON public.omie_ordens_servico;
CREATE TRIGGER os_recibo_vinculo_protegido BEFORE INSERT OR UPDATE ON public.omie_ordens_servico
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_vinculo_protegido();

-- ── 2. Dinheiro do pedido de recibo protegido (orders) ───────────────────────────────────────────────────────────
-- INSERT sobre id que JÁ existe vai conflitar (upsert ignoreDuplicates do legado = no-op): passa, como antes — um
-- ON CONFLICT DO UPDATE cai no BEFORE UPDATE. INSERT NOVO de pedido que já tem recibo = só o registro local.
CREATE OR REPLACE FUNCTION private.os_recibo_dinheiro_protegido()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.items IS NOT DISTINCT FROM OLD.items AND NEW.subtotal IS NOT DISTINCT FROM OLD.subtotal
       AND NEW.total IS NOT DISTINCT FROM OLD.total AND NEW.delivery_fee IS NOT DISTINCT FROM OLD.delivery_fee
       AND NEW.id IS NOT DISTINCT FROM OLD.id AND NEW.user_id IS NOT DISTINCT FROM OLD.user_id THEN
      RETURN NEW;
    END IF;
    IF NOT (private.os_recibo_pedido_tem_recibo(OLD.id) OR private.os_recibo_pedido_tem_recibo(NEW.id)) THEN
      RETURN NEW;
    END IF;
  ELSE
    IF NOT private.os_recibo_pedido_tem_recibo(NEW.id) OR EXISTS (SELECT 1 FROM public.orders o WHERE o.id = NEW.id) THEN
      RETURN NEW;
    END IF;
  END IF;
  IF private.os_recibo_escrita_controlada() IS TRUE THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'OS_RECIBO_DINHEIRO_PROTEGIDO: itens e total do pedido % (OS de recibo) so mudam pela alteracao controlada', NEW.id
    USING ERRCODE = '42501';
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_dinheiro_protegido() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS os_recibo_dinheiro_protegido ON public.orders;
CREATE TRIGGER os_recibo_dinheiro_protegido BEFORE INSERT OR UPDATE ON public.orders
  FOR EACH ROW EXECUTE FUNCTION private.os_recibo_dinheiro_protegido();

-- ── Chaves de conferência item ↔ linha do recibo (mesma régua do servicos-alterar-os / itensDoRecibo da edge) ────
-- Código: número > 0 do item (omie_codigo_servico) ou texto não vazio; sem código, a descrição (category do item,
-- descricao da linha). Quantidade e unitário canônicos (trim_scale); unitário ausente = '?' (a orçar).
CREATE OR REPLACE FUNCTION private.os_recibo_chave_item(p_e jsonb, p_com_preco boolean)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT CASE WHEN c.cod IS NULL THEN '-|' || btrim(coalesce(p_e ->> 'category', '')) ELSE c.cod || '|-' END
         || '|' || trim_scale((p_e ->> 'quantity')::numeric)::text
         || CASE WHEN p_com_preco THEN
                   '|' || coalesce(CASE WHEN jsonb_typeof(p_e -> 'unitPrice') = 'number'
                                        THEN trim_scale((p_e ->> 'unitPrice')::numeric)::text END, '?')
                   || '|' || trim_scale((p_e ->> 'desconto')::numeric)::text
                 ELSE '' END
    FROM (SELECT CASE WHEN jsonb_typeof(p_e -> 'omie_codigo_servico') = 'number' AND (p_e ->> 'omie_codigo_servico')::numeric > 0
                        THEN trim_scale((p_e ->> 'omie_codigo_servico')::numeric)::text
                      WHEN jsonb_typeof(p_e -> 'omie_codigo_servico') = 'string' AND btrim(p_e ->> 'omie_codigo_servico') <> ''
                        THEN btrim(p_e ->> 'omie_codigo_servico') END AS cod) c
$$;
CREATE OR REPLACE FUNCTION private.os_recibo_chave_linha(p_l jsonb, p_com_preco boolean)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
  SELECT CASE WHEN nullif(btrim(p_l ->> 'codigo'), '') IS NULL THEN '-|' || btrim(coalesce(p_l ->> 'descricao', ''))
              ELSE btrim(p_l ->> 'codigo') || '|-' END
         || '|' || trim_scale((p_l ->> 'quantidade')::numeric)::text
         || CASE WHEN p_com_preco THEN
                   '|' || coalesce(CASE WHEN jsonb_typeof(p_l -> 'unitario') = 'number'
                                        THEN trim_scale((p_l ->> 'unitario')::numeric)::text END, '?')
                   || '|' || trim_scale(coalesce((p_l ->> 'desconto')::numeric, 0))::text
                 ELSE '' END
$$;
REVOKE ALL ON FUNCTION private.os_recibo_chave_item(jsonb, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.os_recibo_chave_linha(jsonb, boolean) FROM PUBLIC, anon, authenticated;

-- Os itens que o registro local vai gravar CONFEREM 1:1 com as linhas do recibo (código/descrição, q, u, desconto)?
-- O unitário e o desconto gravados são os DO RECIBO — nunca do chamador. Item sem a chave `desconto` não confere
-- (item de recibo sempre a materializa — contrato do B2).
CREATE OR REPLACE FUNCTION private.os_recibo_itens_conferem(p_itens jsonb, p_linhas jsonb)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
BEGIN
  IF jsonb_typeof(p_itens) IS DISTINCT FROM 'array' OR jsonb_typeof(p_linhas) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_itens) = 0 OR jsonb_array_length(p_itens) <> jsonb_array_length(p_linhas) THEN
    RETURN false;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_itens) e
              WHERE jsonb_typeof(e) <> 'object' OR jsonb_typeof(e -> 'quantity') IS DISTINCT FROM 'number'
                 OR jsonb_typeof(e -> 'desconto') IS DISTINCT FROM 'number'
                 OR (e ? 'unitPrice' AND jsonb_typeof(e -> 'unitPrice') IS DISTINCT FROM 'number')) THEN
    RETURN false;
  END IF;
  RETURN NOT EXISTS (
    (SELECT private.os_recibo_chave_item(e, true) FROM jsonb_array_elements(p_itens) e
     EXCEPT ALL SELECT private.os_recibo_chave_linha(l, true) FROM jsonb_array_elements(p_linhas) l)
    UNION ALL
    (SELECT private.os_recibo_chave_linha(l, true) FROM jsonb_array_elements(p_linhas) l
     EXCEPT ALL SELECT private.os_recibo_chave_item(e, true) FROM jsonb_array_elements(p_itens) e));
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_itens_conferem(jsonb, jsonb) FROM PUBLIC, anon, authenticated;

-- Adoção: o desconto de cada item pelas linhas do recibo, pareando por (código | descrição, quantidade) — o unitário
-- do app fica. Só com bijeção por grupo e grupo sem descontos diferentes; item que já tem desconto tem de bater.
-- NULL = não materializa.
CREATE OR REPLACE FUNCTION private.os_recibo_itens_com_desconto(p_itens jsonb, p_linhas jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_out jsonb;
BEGIN
  IF jsonb_typeof(p_itens) IS DISTINCT FROM 'array' OR jsonb_typeof(p_linhas) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_itens) = 0 OR jsonb_array_length(p_itens) <> jsonb_array_length(p_linhas) THEN
    RETURN NULL;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_itens) e
              WHERE jsonb_typeof(e) <> 'object' OR jsonb_typeof(e -> 'quantity') IS DISTINCT FROM 'number'
                 OR (e ? 'desconto' AND jsonb_typeof(e -> 'desconto') IS DISTINCT FROM 'number')) THEN
    RETURN NULL;
  END IF;
  WITH ik AS (
    SELECT e, i, private.os_recibo_chave_item(e, false) AS k FROM jsonb_array_elements(p_itens) WITH ORDINALITY x(e, i)
  ), grupos AS (
    SELECT private.os_recibo_chave_linha(l, false) AS k, count(*) AS n,
           min(coalesce((l ->> 'desconto')::numeric, 0)) AS d,
           count(DISTINCT coalesce((l ->> 'desconto')::numeric, 0)) AS nd
      FROM jsonb_array_elements(p_linhas) l GROUP BY 1
  ), cont AS (
    SELECT k, count(*) AS n FROM ik GROUP BY k
  )
  SELECT CASE
           WHEN EXISTS (SELECT 1 FROM cont c FULL JOIN grupos g USING (k)
                         WHERE c.n IS DISTINCT FROM g.n OR g.nd IS DISTINCT FROM 1) THEN NULL
           WHEN EXISTS (SELECT 1 FROM ik JOIN grupos g USING (k)
                         WHERE ik.e ? 'desconto' AND (ik.e ->> 'desconto')::numeric IS DISTINCT FROM g.d) THEN NULL
           ELSE (SELECT jsonb_agg(ik.e || jsonb_build_object('desconto', g.d) ORDER BY ik.i) FROM ik JOIN grupos g USING (k))
         END
    INTO v_out;
  RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_itens_com_desconto(jsonb, jsonb) FROM PUBLIC, anon, authenticated;

-- ── 4. Intenção da troca de preço ────────────────────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.os_recibo_alteracao (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  order_id      uuid NOT NULL,
  recibo_id     uuid NOT NULL,
  itens_base    jsonb NOT NULL,
  itens         jsonb NOT NULL,
  subtotal      numeric NOT NULL,
  total         numeric NOT NULL,
  estado        text NOT NULL DEFAULT 'preparada' CHECK (estado IN ('preparada', 'aplicada', 'descartada')),
  criada_em     timestamptz NOT NULL DEFAULT clock_timestamp(),
  resolvida_em  timestamptz,
  reconciliada  boolean
);
COMMENT ON TABLE public.os_recibo_alteracao IS
  'Intenção da troca de preço de OS de recibo (2.2 B4-pré): preparada ANTES do AlterarOS, aplicada (grava orders) ou descartada DEPOIS. Pendente bloqueia nova troca e o registro local até a edge reconciliar pelo ConsultarOS. Escrita só pelas RPCs.';
CREATE UNIQUE INDEX IF NOT EXISTS os_recibo_alteracao_pendente_uidx ON public.os_recibo_alteracao (order_id)
  WHERE estado = 'preparada';
ALTER TABLE public.os_recibo_alteracao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.os_recibo_alteracao FROM PUBLIC, anon, authenticated;
DO $acl$
DECLARE
  g regrole;
BEGIN
  FOR g IN SELECT DISTINCT a.grantee::regrole FROM pg_class c, aclexplode(c.relacl) a
            WHERE c.oid = 'public.os_recibo_alteracao'::regclass AND a.grantee <> 0 AND a.grantee <> c.relowner LOOP
    EXECUTE format('REVOKE ALL ON TABLE public.os_recibo_alteracao FROM %s', g);
  END LOOP;
END
$acl$;
GRANT SELECT ON TABLE public.os_recibo_alteracao TO service_role;

-- Itens novos × base: só o unitPrice muda; números legíveis; unitário com até 2 casas (o Omie devolve centavos e a
-- reconciliação compara EXATO); desconto ausente = 0 (contrato do B2), presente e ilegível recusa; linha negativa
-- (comparação EXATA, antes do arredondamento) recusa. Devolve {subtotal, total} pela régua única
-- (public.valor_da_linha) + a taxa do PRÓPRIO pedido.
CREATE OR REPLACE FUNCTION private.os_recibo_conta_itens(p_base jsonb, p_itens jsonb, p_taxa numeric)
RETURNS numeric[]
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  r record;
  v_q numeric;
  v_u numeric;
  v_d numeric;
  v_sub numeric := 0;
BEGIN
  IF jsonb_typeof(p_base) IS DISTINCT FROM 'array' OR jsonb_typeof(p_itens) IS DISTINCT FROM 'array'
     OR jsonb_array_length(p_itens) = 0 OR jsonb_array_length(p_itens) <> jsonb_array_length(p_base) THEN
    RAISE EXCEPTION 'ALTERACAO_ITENS: itens e base precisam ser listas do mesmo tamanho' USING ERRCODE = '22023';
  END IF;
  FOR r IN SELECT n.e AS it, b.e AS base, n.i
             FROM jsonb_array_elements(p_itens) WITH ORDINALITY n(e, i)
             JOIN jsonb_array_elements(p_base) WITH ORDINALITY b(e, i) USING (i) LOOP
    IF jsonb_typeof(r.it) <> 'object' OR jsonb_typeof(r.base) <> 'object' OR (r.it - 'unitPrice') <> (r.base - 'unitPrice') THEN
      RAISE EXCEPTION 'ALTERACAO_ITENS: item % mudou alem do preco', r.i USING ERRCODE = '22023';
    END IF;
    IF jsonb_typeof(r.it -> 'unitPrice') IS DISTINCT FROM 'number' OR jsonb_typeof(r.it -> 'quantity') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'ALTERACAO_ITENS: item % com preco ou quantidade ilegivel', r.i USING ERRCODE = '22023';
    END IF;
    IF r.it ? 'desconto' AND jsonb_typeof(r.it -> 'desconto') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'ALTERACAO_ITENS: item % com desconto ilegivel', r.i USING ERRCODE = '22023';
    END IF;
    v_q := (r.it ->> 'quantity')::numeric;
    v_u := (r.it ->> 'unitPrice')::numeric;
    v_d := coalesce((r.it ->> 'desconto')::numeric, 0);
    IF v_q <= 0 OR v_u < 0 OR v_d < 0 OR v_q * v_u - v_d < 0 THEN
      RAISE EXCEPTION 'ALTERACAO_ITENS: item % com valor negativo ou desconto maior que a linha', r.i USING ERRCODE = '22023';
    END IF;
    IF v_u <> round(v_u, 2) THEN
      RAISE EXCEPTION 'ALTERACAO_ITENS: item % com preco em fracao de centavo', r.i USING ERRCODE = '22023';
    END IF;
    v_sub := v_sub + public.valor_da_linha(v_q, v_u, v_d);
  END LOOP;
  IF p_taxa IS NULL OR p_taxa < 0 THEN
    RAISE EXCEPTION 'ALTERACAO_ITENS: taxa de entrega ilegivel' USING ERRCODE = '22023';
  END IF;
  RETURN ARRAY[v_sub, v_sub + round(p_taxa, 2)];
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_conta_itens(jsonb, jsonb, numeric) FROM PUBLIC, anon, authenticated;

-- Locks na ordem global (reserva → recibo → espelho → orders) + conferência da OS de recibo. Devolve o recibo_id.
CREATE OR REPLACE FUNCTION private.os_recibo_travar_os(p_order_id uuid, p_marca text)
RETURNS uuid
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_rec uuid;
  v_pid bigint;
  v_o public.pedido_recibo_conta%ROWTYPE;
BEGIN
  PERFORM 1 FROM public.afiacao_os_envio e WHERE e.order_id = p_order_id FOR UPDATE;
  SELECT s.recibo_id INTO v_rec FROM public.omie_ordens_servico s WHERE s.order_id = p_order_id;
  IF v_rec IS NULL THEN
    RAISE EXCEPTION '%_SEM_RECIBO: o pedido % nao e OS de recibo registrada', p_marca, p_order_id USING ERRCODE = 'P0002';
  END IF;
  SELECT * INTO v_o FROM public.pedido_recibo_conta WHERE id = v_rec FOR UPDATE;
  SELECT s.omie_codigo_os INTO v_pid FROM public.omie_ordens_servico s
   WHERE s.order_id = p_order_id AND s.recibo_id = v_rec FOR UPDATE;
  IF NOT FOUND OR v_o.id IS NULL OR v_o.account IS DISTINCT FROM 'afiacao' OR v_o.os_order_id IS DISTINCT FROM p_order_id
     OR v_o.erp_id IS NULL OR v_o.erp_id IS DISTINCT FROM v_pid THEN
    RAISE EXCEPTION '%_OUTRA_OS: o recibo vinculado nao e da OS do pedido %', p_marca, p_order_id USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.afiacao_os_exclusao x WHERE x.order_id = p_order_id) THEN
    RAISE EXCEPTION '%_EXCLUIDA: a OS do pedido % foi excluida', p_marca, p_order_id USING ERRCODE = '55000';
  END IF;
  PERFORM 1 FROM public.orders o WHERE o.id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION '%_SEM_PEDIDO: o pedido % nao existe no app', p_marca, p_order_id USING ERRCODE = 'P0002';
  END IF;
  RETURN v_rec;
END;
$$;
REVOKE ALL ON FUNCTION private.os_recibo_travar_os(uuid, text) FROM PUBLIC, anon, authenticated;

-- Preparar: ANTES do AlterarOS. Não toca `orders`.
CREATE OR REPLACE FUNCTION public.os_recibo_preparar_alteracao(
  p_order_id uuid,
  p_itens_base jsonb,
  p_itens jsonb,
  p_total numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_rec uuid;
  v_pend uuid;
  v_atual jsonb;
  v_taxa numeric;
  v_conta numeric[];
  v_id uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'ALTERACAO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_order_id IS NULL OR p_total IS NULL THEN
    RAISE EXCEPTION 'ALTERACAO_ARGS: pedido e total obrigatorios' USING ERRCODE = '22023';
  END IF;
  v_rec := private.os_recibo_travar_os(p_order_id, 'ALTERACAO');
  SELECT a.id INTO v_pend FROM public.os_recibo_alteracao a WHERE a.order_id = p_order_id AND a.estado = 'preparada';
  IF v_pend IS NOT NULL THEN
    RAISE EXCEPTION 'ALTERACAO_PENDENTE: a troca de preco % do pedido % ainda nao foi reconciliada', v_pend, p_order_id
      USING ERRCODE = '55000';
  END IF;
  SELECT o.items, o.delivery_fee INTO v_atual, v_taxa FROM public.orders o WHERE o.id = p_order_id;
  IF p_itens_base IS NULL OR p_itens_base IS DISTINCT FROM v_atual THEN
    RAISE EXCEPTION 'ALTERACAO_BASE_MUDOU: os itens do pedido % mudaram desde que a tela abriu — recarregue', p_order_id
      USING ERRCODE = '40001';
  END IF;
  v_conta := private.os_recibo_conta_itens(v_atual, p_itens, v_taxa);
  IF p_total IS DISTINCT FROM v_conta[2] THEN
    RAISE EXCEPTION 'ALTERACAO_TOTAL: total % diferente da soma das linhas mais a taxa (%)', p_total, v_conta[2]
      USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.os_recibo_alteracao (order_id, recibo_id, itens_base, itens, subtotal, total)
  VALUES (p_order_id, v_rec, v_atual, p_itens, v_conta[1], v_conta[2])
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('alteracao_id', v_id, 'itens', p_itens, 'subtotal', trim_scale(v_conta[1]),
                            'total', trim_scale(v_conta[2]));
END;
$$;

-- Resolver: DEPOIS do AlterarOS (ou na reconciliação). `aplicada` grava `orders` em escrita controlada.
-- p_reconciliacao = outra requisição decidindo: só depois de 15 min (a edge vive no máximo 400 s, a espera de cota
-- do Omie incluída — uma alteração mais nova ainda pode estar em voo).
CREATE OR REPLACE FUNCTION public.os_recibo_resolver_alteracao(
  p_alteracao_id uuid,
  p_desfecho text,
  p_reconciliacao boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_ord uuid;
  v_a public.os_recibo_alteracao%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'ALTERACAO_ACESSO: exclusiva do edge (service_role)' USING ERRCODE = '42501';
  END IF;
  IF p_desfecho IS NULL OR p_desfecho NOT IN ('aplicada', 'descartada') OR p_reconciliacao IS NULL THEN
    RAISE EXCEPTION 'ALTERACAO_ARGS: desfecho aplicada|descartada' USING ERRCODE = '22023';
  END IF;
  SELECT a.order_id INTO v_ord FROM public.os_recibo_alteracao a WHERE a.id = p_alteracao_id;
  IF v_ord IS NULL THEN
    RAISE EXCEPTION 'ALTERACAO_AUSENTE: %', p_alteracao_id USING ERRCODE = 'P0002';
  END IF;
  PERFORM private.os_recibo_travar_os(v_ord, 'ALTERACAO');
  SELECT * INTO v_a FROM public.os_recibo_alteracao a WHERE a.id = p_alteracao_id FOR UPDATE;
  IF v_a.estado = p_desfecho THEN
    RETURN jsonb_build_object('alteracao_id', v_a.id, 'estado', v_a.estado, 'repetida', true);
  END IF;
  IF v_a.estado <> 'preparada' THEN
    RAISE EXCEPTION 'ALTERACAO_JA_RESOLVIDA: a troca de preco % ja foi %', v_a.id, v_a.estado USING ERRCODE = '55000';
  END IF;
  IF p_reconciliacao AND v_a.criada_em > clock_timestamp() - interval '15 minutes' THEN
    RAISE EXCEPTION 'ALTERACAO_EM_VOO: a troca de preco % ainda pode estar em andamento — tente em instantes', v_a.id
      USING ERRCODE = '55000';
  END IF;
  IF p_desfecho = 'aplicada' THEN
    IF NOT EXISTS (SELECT 1 FROM public.orders o WHERE o.id = v_a.order_id AND o.items = v_a.itens_base) THEN
      RAISE EXCEPTION 'ALTERACAO_BASE_MUDOU: os itens do pedido % mudaram antes de aplicar a troca %', v_a.order_id, v_a.id
        USING ERRCODE = '40001';
    END IF;
    PERFORM set_config('afiacao.os_recibo_escrita', 'on', true);
    UPDATE public.orders SET items = v_a.itens, subtotal = v_a.subtotal, total = v_a.total WHERE id = v_a.order_id;
    PERFORM set_config('afiacao.os_recibo_escrita', 'off', true);
  END IF;
  UPDATE public.os_recibo_alteracao
     SET estado = p_desfecho, resolvida_em = clock_timestamp(), reconciliada = p_reconciliacao
   WHERE id = v_a.id;
  RETURN jsonb_build_object('alteracao_id', v_a.id, 'estado', p_desfecho, 'repetida', false,
                            'total', CASE WHEN p_desfecho = 'aplicada' THEN trim_scale(v_a.total) END);
END;
$$;

-- ── 3. Registro local (recria a da A2 — pré-voo: a da PROD = o texto da 20261204141359) ──────────────────────────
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
  v_esp_itens jsonb;
  v_total_atual numeric;
  v_itens_atual jsonb;
  v_itens jsonb;
  v_reescreve boolean;
  v_dono uuid;
  v_avancou boolean;
  v_adotou boolean;
  v_conferidos boolean;
  v_materializados jsonb;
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
  -- B4-pré #4: troca de preço pendente = `orders` com outro escritor em voo (ou sem reconciliar). Sob a reserva FOR
  -- UPDATE, que preparar/resolver também pegam primeiro: nenhuma intenção nasce entre esta leitura e o fim.
  IF EXISTS (SELECT 1 FROM public.os_recibo_alteracao a WHERE a.order_id = p_order_id AND a.estado = 'preparada') THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_ALTERACAO_PENDENTE: o pedido % tem troca de preco sem reconciliar', p_order_id
      USING ERRCODE = '55000';
  END IF;
  -- B4-pré #2: o unitário e o desconto que vão a `orders` são os DO RECIBO (a fonte do preço vigente), nunca do chamador.
  v_itens := p_pedido -> 'items';
  IF NOT private.os_recibo_itens_conferem(v_itens, v_o.linhas) THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_ITENS: os itens nao conferem com as linhas do recibo % (codigo, quantidade, preco, desconto)', p_recibo_id
      USING ERRCODE = '22023';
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

  -- Escrita controlada (B4-pré #1/#2): os triggers do espelho e de `orders` deixam esta transação gravar.
  PERFORM set_config('afiacao.os_recibo_escrita', 'on', true);

  -- Espelho.
  INSERT INTO public.omie_ordens_servico (order_id, omie_numero_os, omie_codigo_os, status, payload_enviado, resposta_omie,
                                         recibo_id, recibo_seq, recibo_versao)
  VALUES (p_order_id, v_numero, v_o.erp_id, 'enviado', p_payload, v_resposta, v_o.id, v_o.seq, v_o.versao)
  ON CONFLICT (order_id) DO NOTHING;
  GET DIAGNOSTICS v_ins_esp = ROW_COUNT;
  SELECT s.omie_codigo_os, s.recibo_seq, s.recibo_versao, s.recibo_total, s.recibo_itens
    INTO v_esp_pid, v_esp_seq, v_esp_versao, v_esp_total, v_esp_itens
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
  VALUES (p_order_id, v_titular, 'pedido_recebido', v_itens,
          coalesce(nullif(p_pedido ->> 'service_type', ''), 'padrao'), p_pedido ->> 'delivery_option',
          p_pedido -> 'address', p_pedido ->> 'time_slot', p_pedido ->> 'notes', v_total, 0, v_total)
  ON CONFLICT (id) DO NOTHING;
  GET DIAGNOSTICS v_ins_ped = ROW_COUNT;
  SELECT o.user_id, o.total, o.items INTO v_dono, v_total_atual, v_itens_atual FROM public.orders o WHERE o.id = p_order_id FOR UPDATE;
  IF v_dono IS DISTINCT FROM v_titular THEN
    RAISE EXCEPTION 'GRAVAR_LOCAL_OS_OUTRO_CLIENTE: o pedido % no app e de outro cliente', p_order_id USING ERRCODE = '23514';
  END IF;
  -- Total E itens de um `orders` que JÁ existia só mudam quando os valores atuais são os que um RECIBO gravou por
  -- último (espelho.recibo_total E recibo_itens): o legado, a 1ª adoção (Codex r3 #4) e qualquer troca de preço
  -- posterior deixam total e itens com o app. Sem recibo_itens (carimbo anterior), nada é reescrito.
  v_reescreve := v_ins_ped = 1
                 OR (v_avancou AND v_ins_esp = 0 AND v_esp_total IS NOT NULL AND v_total_atual = v_esp_total
                     AND v_esp_itens IS NOT NULL AND v_itens_atual = v_esp_itens);
  IF v_reescreve AND v_ins_ped = 0 THEN
    UPDATE public.orders SET total = v_total, subtotal = v_total, items = v_itens WHERE id = p_order_id;
  END IF;
  IF v_reescreve THEN
    UPDATE public.omie_ordens_servico SET recibo_total = v_total, recibo_itens = v_itens WHERE order_id = p_order_id;
  END IF;
  -- 1ª adoção: o desconto do recibo chega aos itens do app sem mexer no unitário (B4-pré #3).
  v_adotou := v_ins_ped = 0 AND (v_ins_esp = 1 OR v_esp_seq IS NULL OR v_esp_versao IS NULL);
  IF v_adotou AND NOT v_reescreve THEN
    v_materializados := private.os_recibo_itens_com_desconto(v_itens_atual, v_o.linhas);
    v_conferidos := v_materializados IS NOT NULL;
    IF v_conferidos AND v_materializados IS DISTINCT FROM v_itens_atual THEN
      UPDATE public.orders SET items = v_materializados WHERE id = p_order_id;
    END IF;
  END IF;
  PERFORM set_config('afiacao.os_recibo_escrita', 'off', true);

  RETURN jsonb_build_object('total', (SELECT o.total FROM public.orders o WHERE o.id = p_order_id),
                            'omie_numero_os', v_numero, 'omie_codigo_os', v_o.erp_id, 'estado', v_o.estado,
                            'atualizou', v_avancou,
                            'adotou', v_adotou,
                            'reescreveu_total', v_reescreve,
                            'itens_conferidos', v_conferidos);
END;
$$;

-- ACL: RPCs só do dono e da service_role (o default ACL da prod dá EXECUTE a sandbox_exec* em função nova);
-- privadas só do dono.
DO $acl$
DECLARE
  f regprocedure;
  g regrole;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.os_recibo_preparar_alteracao(uuid,jsonb,jsonb,numeric)',
                           'public.os_recibo_resolver_alteracao(uuid,text,boolean)',
                           'public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)',
                           'private.os_recibo_escrita_controlada()', 'private.os_recibo_pedido_tem_recibo(uuid)',
                           'private.os_recibo_vinculo_protegido()', 'private.os_recibo_dinheiro_protegido()',
                           'private.os_recibo_chave_item(jsonb,boolean)', 'private.os_recibo_chave_linha(jsonb,boolean)',
                           'private.os_recibo_itens_conferem(jsonb,jsonb)', 'private.os_recibo_itens_com_desconto(jsonb,jsonb)',
                           'private.os_recibo_conta_itens(jsonb,jsonb,numeric)', 'private.os_recibo_travar_os(uuid,text)']::regprocedure[] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    FOR g IN SELECT DISTINCT a.grantee::regrole FROM pg_proc p, aclexplode(p.proacl) a
              WHERE p.oid = f AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g);
    END LOOP;
    IF (SELECT p.pronamespace = 'public'::regnamespace FROM pg_proc p WHERE p.oid = f) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
    END IF;
  END LOOP;
END
$acl$;

-- ── Postcondição ─────────────────────────────────────────────────────────────────────────────────────────────────
DO $post$
DECLARE
  f text;
  t record;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.os_recibo_preparar_alteracao(uuid,jsonb,jsonb,numeric)',
                           'public.os_recibo_resolver_alteracao(uuid,text,boolean)',
                           'public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)',
                           'private.os_recibo_pedido_tem_recibo(uuid)',
                           'private.os_recibo_vinculo_protegido()', 'private.os_recibo_dinheiro_protegido()'] LOOP
    IF NOT coalesce((SELECT prosecdef AND coalesce(array_to_string(proconfig, ',') LIKE '%search_path=public, pg_temp%', false)
                       FROM pg_proc WHERE oid = to_regprocedure(f)), false) THEN
      RAISE EXCEPTION 'B4P1 FALHOU: % ausente ou não é SECURITY DEFINER com search_path fixo', f;
    END IF;
  END LOOP;
  -- A escrita controlada NÃO pode ser SECURITY DEFINER: ela lê o papel da sessão.
  IF (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure('private.os_recibo_escrita_controlada()')) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'B4P1 FALHOU: os_recibo_escrita_controlada ausente ou SECURITY DEFINER';
  END IF;
  FOREACH f IN ARRAY ARRAY['public.os_recibo_preparar_alteracao(uuid,jsonb,jsonb,numeric)',
                           'public.os_recibo_resolver_alteracao(uuid,text,boolean)',
                           'public.gravar_local_os_recibo(uuid,uuid,jsonb,jsonb)',
                           'private.os_recibo_escrita_controlada()', 'private.os_recibo_pedido_tem_recibo(uuid)',
                           'private.os_recibo_vinculo_protegido()', 'private.os_recibo_dinheiro_protegido()',
                           'private.os_recibo_chave_item(jsonb,boolean)', 'private.os_recibo_chave_linha(jsonb,boolean)',
                           'private.os_recibo_itens_conferem(jsonb,jsonb)', 'private.os_recibo_itens_com_desconto(jsonb,jsonb)',
                           'private.os_recibo_conta_itens(jsonb,jsonb,numeric)', 'private.os_recibo_travar_os(uuid,text)'] LOOP
    IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                WHERE p.oid = to_regprocedure(f) AND a.privilege_type = 'EXECUTE' AND a.grantee <> p.proowner
                  AND (f LIKE 'private.%' OR a.grantee = 0 OR a.grantee::regrole::text <> 'service_role')) THEN
      RAISE EXCEPTION 'B4P2 FALHOU: ACL de % com EXECUTE além do dono e da service_role', f;
    END IF;
  END LOOP;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.os_recibo_alteracao'::regclass)
     OR EXISTS (SELECT 1 FROM pg_class c, aclexplode(c.relacl) a
                 WHERE c.oid = 'public.os_recibo_alteracao'::regclass AND a.grantee <> c.relowner
                   AND (a.grantee = 0 OR a.grantee::regrole::text <> 'service_role' OR a.privilege_type <> 'SELECT')) THEN
    RAISE EXCEPTION 'B4P3 FALHOU: os_recibo_alteracao sem RLS ou com privilégio além do SELECT da service_role';
  END IF;
  -- tgtype: ROW=1, BEFORE=2, INSERT=4, UPDATE=16 → INSERT OR UPDATE = 23.
  FOR t IN SELECT * FROM (VALUES
      ('public.omie_ordens_servico', 'os_recibo_vinculo_protegido', 'private.os_recibo_vinculo_protegido()'),
      ('public.orders', 'os_recibo_dinheiro_protegido', 'private.os_recibo_dinheiro_protegido()')
    ) v(tabela, nome, funcao) LOOP
    IF NOT EXISTS (
         SELECT 1 FROM pg_trigger g
          WHERE g.tgrelid = t.tabela::regclass AND g.tgname = t.nome AND NOT g.tgisinternal AND g.tgenabled = 'O'
            AND g.tgfoid = to_regprocedure(t.funcao) AND g.tgtype = 23 AND g.tgqual IS NULL
            AND cardinality(g.tgattr::int2[]) = 0 AND g.tgnargs = 0) THEN
      RAISE EXCEPTION 'B4P4 FALHOU: trigger % em % ausente, desabilitado ou fora do desenho', t.nome, t.tabela;
    END IF;
  END LOOP;
  IF to_regclass('public.os_recibo_alteracao_pendente_uidx') IS NULL THEN
    RAISE EXCEPTION 'B4P5 FALHOU: índice único da troca pendente ausente';
  END IF;
  RAISE NOTICE 'os_recibo_b4pre: vínculo e dinheiro de OS de recibo protegidos + troca de preço por intenção + itens do recibo no registro local OK';
END
$post$;
