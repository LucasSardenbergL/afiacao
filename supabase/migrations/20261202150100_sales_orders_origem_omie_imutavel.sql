-- /sales leva 11 (revisão final Codex, P2-6) — pedido de origem Omie imutável para authenticated/anon.  [money-path]
-- Irmã de 20261202150000 (feed sem gêmeo + RPC por centavos). Separada de propósito: DDL em sales_orders entra na
-- cadeia das provas de corpo vivo (db/lib/corpo-vivo.sh: whatsapp-funil, whatsapp-proposta…), que passam a exercitar
-- o trigger sobre o snapshot; a PRE estrita da irmã (md5 da view/RPC de prod) não rodaria lá.
-- Prova: db/test-sales-leva11.sh (T1–T7, sabotagens do trigger).
--
-- Trigger BEFORE INSERT OR UPDATE em sales_orders: `authenticated`/`anon` não alteram linha importada do Omie
-- (hash_payload omie_*) nem inserem uma com hash Omie (42501 ORIGEM_OMIE_IMUTAVEL). A invariante "origem Omie não
-- editável" só existia na UI/edge; a policy sales_orders_update_staff deixava PATCH em total/items/omie_payload.
-- Função SECURITY INVOKER de propósito: `current_user` é o papel de quem executa (DEFINER o trocaria pelo dono).
-- Escritores legítimos de importados rodam como service_role (sync, reprocess) ou postgres (DEFINER: baixa,
-- vendedor, condição) — mapeados um a um, nenhum é authenticated.
--
-- Sem BEGIN/COMMIT: a transação é do `bun run db:aplicar`. Idempotente (CREATE OR REPLACE + DROP/CREATE TRIGGER).
-- Independe da irmã: pode ir antes ou depois dela.

CREATE OR REPLACE FUNCTION private.sales_orders_origem_omie_imutavel()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO ''
AS $fn$
BEGIN
  -- current_user, não auth.role(): SQL Editor, pg_cron e migrations rodam sem JWT; dentro de função DEFINER o
  -- current_user é o dono (postgres). Só o papel do PostgREST do usuário é barrado.
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND (OLD.hash_payload LIKE 'omie\_%' OR NEW.hash_payload LIKE 'omie\_%') THEN
    RAISE EXCEPTION 'ORIGEM_OMIE_IMUTAVEL: pedido importado do Omie (%) — o app só espelha; altere no Omie', OLD.id
      USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'INSERT' AND NEW.hash_payload LIKE 'omie\_%' THEN
    RAISE EXCEPTION 'ORIGEM_OMIE_IMUTAVEL: só o sync cria pedido com hash do Omie (%)', NEW.hash_payload
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$fn$;

COMMENT ON FUNCTION private.sales_orders_origem_omie_imutavel() IS
  '/sales leva 11 (P2-6): authenticated/anon não alteram pedido importado do Omie (hash_payload omie_*) nem inserem um. SECURITY INVOKER de propósito — current_user é quem executa. Escritores legítimos: service_role (sync/reprocess) e postgres (funções DEFINER).';

-- Trigger não exige EXECUTE de quem faz o DML (PG17); ninguém chama esta função diretamente.
REVOKE ALL ON FUNCTION private.sales_orders_origem_omie_imutavel() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_sales_orders_origem_omie_imutavel ON public.sales_orders;
CREATE TRIGGER trg_sales_orders_origem_omie_imutavel
  BEFORE INSERT OR UPDATE ON public.sales_orders
  FOR EACH ROW EXECUTE FUNCTION private.sales_orders_origem_omie_imutavel();

-- PÓS ────────────────────────────────────────────────────────────────────────────────────────────
DO $pos$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_proc p ON p.oid = t.tgfoid
     WHERE t.tgrelid = 'public.sales_orders'::regclass AND t.tgname = 'trg_sales_orders_origem_omie_imutavel'
       AND t.tgenabled = 'O' AND NOT p.prosecdef
       AND t.tgfoid = 'private.sales_orders_origem_omie_imutavel()'::regprocedure
       -- EXATO: ROW(1) + BEFORE(2) + INSERT(4) + UPDATE(16) = 23 — sem DELETE, sem `UPDATE OF <col>`, sem WHEN.
       AND t.tgtype = 23 AND cardinality(t.tgattr::int2[]) = 0 AND t.tgqual IS NULL
  ) THEN
    RAISE EXCEPTION 'POS_FALHOU: trigger de origem Omie ausente, desligado, DEFINER ou diferente de BEFORE INSERT OR UPDATE FOR EACH ROW (sem colunas, sem WHEN)';
  END IF;
  IF has_function_privilege('authenticated', 'private.sales_orders_origem_omie_imutavel()', 'EXECUTE')
     OR has_function_privilege('anon', 'private.sales_orders_origem_omie_imutavel()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS_FALHOU: função do trigger executável por authenticated/anon';
  END IF;
END
$pos$;
