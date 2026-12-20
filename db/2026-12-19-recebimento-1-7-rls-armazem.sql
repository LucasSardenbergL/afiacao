-- ============================================================
-- Recebimento Fase 1 · PR 1.7 — higiene: RLS do recebimento (NF, itens, lotes) por ARMAZÉM do staff (R13.4)
-- Plano: docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md (Fase 1, PR 1.7)
-- Histórico: docs/historico/recebimento-1-7-higiene.md
-- Money-path (estoque/fiscal) + autorização.
--
-- Hoje qualquer staff (employee ou master) lê e escreve NF, itens e lotes de QUALQUER armazém. Não havia
-- vínculo staff↔armazém em lugar nenhum. Este arquivo:
--   1. cria `recebimento_staff_armazens` (user_id, warehouse_id) — o vínculo; só master escreve;
--   2. cria os helpers SECURITY DEFINER `recebimento_pode_armazem(warehouse)`, `recebimento_pode_nfe(nf)`
--      e `recebimento_pode_item(item)`: master sempre; employee só com vínculo; o resto, nunca;
--   3. troca as policies de staff de `nfe_recebimentos`, `nfe_recebimento_itens` e
--      `nfe_lotes_escaneados` pelas policies por armazém (USING e WITH CHECK). O `service_role`
--      (edges, sync, reconcile) segue sem RLS. O CABEÇALHO entra (challenge do Codex, P1): itens
--      invisíveis sob um cabeçalho visível a tela lê como "itens não carregados"/"recebida fora do app";
--   4. dá ao `finalizar_conferencia` (SECURITY DEFINER, bypassa RLS) o MESMO gate na fronteira;
--   5. semeia o vínculo do(s) employee(s) atual(is) com TODOS os armazéns ativos: o acesso de hoje se
--      preserva; employee NOVO nasce sem armazém (fail-closed) até um master conceder.
-- A tabela de eventos de contagem (PR 1.2) ainda não existe; quando nascer, usa `recebimento_pode_nfe`.
-- Fora daqui (efetivação/lock, sessão irmã): claim_nfe_efetivacao_lock e registrar_intencao_efetivacao_nfe
-- são SECURITY DEFINER mas sem EXECUTE para authenticated (só a edge, via service_role).
--
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── 0. TRAVA → PRE ───────────────────────────────────────────────────
LOCK TABLE public.nfe_recebimentos, public.nfe_recebimento_itens, public.nfe_lotes_escaneados
  IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE
  v_md5 text;
BEGIN
  -- finalizar_conferencia: o corpo do 1.3 (1ª aplicação) ou o deste arquivo (re-aplicação).
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.finalizar_conferencia(uuid,text)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('3382f9a8e273b14e67826fc426f94587', 'e5a9c0fa9041cdcb1e530777c4d59188') THEN
    RAISE EXCEPTION 'PRE FALHOU: finalizar_conferencia ausente ou com outro corpo (md5 %) — investigar antes', coalesce(v_md5, '<ausente>');
  END IF;
  -- As policies que este arquivo troca: as de staff da prod (1ª) ou as deste arquivo (re-aplicação).
  -- Qualquer OUTRA policy de authenticated/public nas duas tabelas seria somada (OR) e furaria o recorte.
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_policies p
              WHERE p.schemaname = 'public' AND p.tablename IN ('nfe_recebimentos', 'nfe_recebimento_itens', 'nfe_lotes_escaneados')
                AND p.policyname NOT IN (
                  'Staff can view nfe_recebimentos', 'Staff can insert nfe_recebimentos',
                  'Staff can update nfe_recebimentos', 'Service role full access nfe_recebimentos',
                  'receb_armazem_nf_select', 'receb_armazem_nf_insert', 'receb_armazem_nf_update',
                  'Staff can view nfe_recebimento_itens', 'Staff can insert nfe_recebimento_itens',
                  'Staff can update nfe_recebimento_itens', 'Staff can delete nfe_recebimento_itens',
                  'Service role full access nfe_recebimento_itens',
                  'Staff can view nfe_lotes_escaneados', 'Staff can insert nfe_lotes_escaneados',
                  'Staff can update nfe_lotes_escaneados',
                  'receb_armazem_itens_select', 'receb_armazem_itens_insert', 'receb_armazem_itens_update', 'receb_armazem_itens_delete',
                  'receb_armazem_lotes_select', 'receb_armazem_lotes_insert', 'receb_armazem_lotes_update', 'receb_armazem_lotes_delete')) THEN
    RAISE EXCEPTION 'PRE FALHOU: policy desconhecida em NF/itens/lotes — investigar antes';
  END IF;
END
$pre$;

-- ── 1. O vínculo staff↔armazém ───────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.recebimento_staff_armazens (
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE CASCADE,
  concedido_por uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, warehouse_id)
);
COMMENT ON TABLE public.recebimento_staff_armazens IS
  'Recebimento 1.7 (R13.4): em quais armazéns o employee confere NF. Master não precisa de linha. Sem linha = sem acesso a itens/lotes.';
ALTER TABLE public.recebimento_staff_armazens ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.recebimento_staff_armazens FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.recebimento_staff_armazens TO authenticated;
GRANT ALL ON public.recebimento_staff_armazens TO service_role;
DROP POLICY IF EXISTS receb_staff_armazens_select ON public.recebimento_staff_armazens;
DROP POLICY IF EXISTS receb_staff_armazens_insert ON public.recebimento_staff_armazens;
DROP POLICY IF EXISTS receb_staff_armazens_delete ON public.recebimento_staff_armazens;
CREATE POLICY receb_staff_armazens_select ON public.recebimento_staff_armazens FOR SELECT TO authenticated
  USING (user_id = (SELECT auth.uid()) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
CREATE POLICY receb_staff_armazens_insert ON public.recebimento_staff_armazens FOR INSERT TO authenticated
  WITH CHECK ((SELECT public.has_role(auth.uid(), 'master'::public.app_role)));
CREATE POLICY receb_staff_armazens_delete ON public.recebimento_staff_armazens FOR DELETE TO authenticated
  USING ((SELECT public.has_role(auth.uid(), 'master'::public.app_role)));

-- ── 2. Helpers (SECURITY DEFINER: leem o vínculo e o cabeçalho sem depender da RLS de quem chama) ──
CREATE OR REPLACE FUNCTION public.recebimento_pode_armazem(p_warehouse uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
  SELECT auth.uid() IS NOT NULL AND (
    public.has_role(auth.uid(), 'master'::public.app_role)
    OR (p_warehouse IS NOT NULL
        AND public.has_role(auth.uid(), 'employee'::public.app_role)
        AND EXISTS (SELECT 1 FROM public.recebimento_staff_armazens v
                     WHERE v.user_id = auth.uid() AND v.warehouse_id = p_warehouse)))
$fn$;

CREATE OR REPLACE FUNCTION public.recebimento_pode_nfe(p_nfe_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
  -- NF inexistente → warehouse NULL → só master passa (e o INSERT falha na FK de qualquer jeito).
  SELECT public.recebimento_pode_armazem((SELECT n.warehouse_id FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id))
$fn$;

CREATE OR REPLACE FUNCTION public.recebimento_pode_item(p_item_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
  SELECT public.recebimento_pode_armazem((SELECT n.warehouse_id
      FROM public.nfe_recebimento_itens i JOIN public.nfe_recebimentos n ON n.id = i.nfe_recebimento_id
     WHERE i.id = p_item_id))
$fn$;

REVOKE ALL ON FUNCTION public.recebimento_pode_armazem(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.recebimento_pode_nfe(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.recebimento_pode_item(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.recebimento_pode_armazem(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.recebimento_pode_nfe(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.recebimento_pode_item(uuid) TO authenticated, service_role;

-- ── 3. Policies por armazém ──────────────────────────────────────────
-- NF: sem DELETE para staff na prod; continua sem.
DROP POLICY IF EXISTS "Staff can view nfe_recebimentos" ON public.nfe_recebimentos;
DROP POLICY IF EXISTS "Staff can insert nfe_recebimentos" ON public.nfe_recebimentos;
DROP POLICY IF EXISTS "Staff can update nfe_recebimentos" ON public.nfe_recebimentos;
DROP POLICY IF EXISTS receb_armazem_nf_select ON public.nfe_recebimentos;
DROP POLICY IF EXISTS receb_armazem_nf_insert ON public.nfe_recebimentos;
DROP POLICY IF EXISTS receb_armazem_nf_update ON public.nfe_recebimentos;
CREATE POLICY receb_armazem_nf_select ON public.nfe_recebimentos FOR SELECT TO authenticated
  USING (public.recebimento_pode_armazem(warehouse_id));
CREATE POLICY receb_armazem_nf_insert ON public.nfe_recebimentos FOR INSERT TO authenticated
  WITH CHECK (public.recebimento_pode_armazem(warehouse_id));
-- WITH CHECK também barra MOVER a NF para um armazém sem vínculo.
CREATE POLICY receb_armazem_nf_update ON public.nfe_recebimentos FOR UPDATE TO authenticated
  USING (public.recebimento_pode_armazem(warehouse_id))
  WITH CHECK (public.recebimento_pode_armazem(warehouse_id));

DROP POLICY IF EXISTS "Staff can view nfe_recebimento_itens" ON public.nfe_recebimento_itens;
DROP POLICY IF EXISTS "Staff can insert nfe_recebimento_itens" ON public.nfe_recebimento_itens;
DROP POLICY IF EXISTS "Staff can update nfe_recebimento_itens" ON public.nfe_recebimento_itens;
DROP POLICY IF EXISTS "Staff can delete nfe_recebimento_itens" ON public.nfe_recebimento_itens;
DROP POLICY IF EXISTS receb_armazem_itens_select ON public.nfe_recebimento_itens;
DROP POLICY IF EXISTS receb_armazem_itens_insert ON public.nfe_recebimento_itens;
DROP POLICY IF EXISTS receb_armazem_itens_update ON public.nfe_recebimento_itens;
DROP POLICY IF EXISTS receb_armazem_itens_delete ON public.nfe_recebimento_itens;
CREATE POLICY receb_armazem_itens_select ON public.nfe_recebimento_itens FOR SELECT TO authenticated
  USING (public.recebimento_pode_nfe(nfe_recebimento_id));
CREATE POLICY receb_armazem_itens_insert ON public.nfe_recebimento_itens FOR INSERT TO authenticated
  WITH CHECK (public.recebimento_pode_nfe(nfe_recebimento_id));
CREATE POLICY receb_armazem_itens_update ON public.nfe_recebimento_itens FOR UPDATE TO authenticated
  USING (public.recebimento_pode_nfe(nfe_recebimento_id))
  WITH CHECK (public.recebimento_pode_nfe(nfe_recebimento_id));
CREATE POLICY receb_armazem_itens_delete ON public.nfe_recebimento_itens FOR DELETE TO authenticated
  USING (public.recebimento_pode_nfe(nfe_recebimento_id));

DROP POLICY IF EXISTS "Staff can view nfe_lotes_escaneados" ON public.nfe_lotes_escaneados;
DROP POLICY IF EXISTS "Staff can insert nfe_lotes_escaneados" ON public.nfe_lotes_escaneados;
DROP POLICY IF EXISTS "Staff can update nfe_lotes_escaneados" ON public.nfe_lotes_escaneados;
DROP POLICY IF EXISTS receb_armazem_lotes_select ON public.nfe_lotes_escaneados;
DROP POLICY IF EXISTS receb_armazem_lotes_insert ON public.nfe_lotes_escaneados;
DROP POLICY IF EXISTS receb_armazem_lotes_update ON public.nfe_lotes_escaneados;
DROP POLICY IF EXISTS receb_armazem_lotes_delete ON public.nfe_lotes_escaneados;
CREATE POLICY receb_armazem_lotes_select ON public.nfe_lotes_escaneados FOR SELECT TO authenticated
  USING (public.recebimento_pode_item(nfe_recebimento_item_id));
CREATE POLICY receb_armazem_lotes_insert ON public.nfe_lotes_escaneados FOR INSERT TO authenticated
  WITH CHECK (public.recebimento_pode_item(nfe_recebimento_item_id));
CREATE POLICY receb_armazem_lotes_update ON public.nfe_lotes_escaneados FOR UPDATE TO authenticated
  USING (public.recebimento_pode_item(nfe_recebimento_item_id))
  WITH CHECK (public.recebimento_pode_item(nfe_recebimento_item_id));
-- Lotes não tinham DELETE para staff na prod; continua sem (nenhuma policy de DELETE).

-- ── 4. finalizar_conferencia: o mesmo gate na fronteira SECURITY DEFINER ──
-- Corpo = pg_get_functiondef da PROD (2026-12-19, md5 3382f9a8…, igual ao do 1.3) + 4 linhas do gate.
-- REPLACE preserva o ACL (anon sem EXECUTE, authenticated com) — o POS confere.
CREATE OR REPLACE FUNCTION public.finalizar_conferencia(p_nfe_id uuid, p_desfecho_esperado text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_status text;
  v_lock timestamptz;
  v_tent integer;
  v_desfecho text;
  v_itens integer;
  v_unid bigint;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'employee'::public.app_role) OR public.has_role(v_uid, 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'finalizar conferencia exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_desfecho_esperado IS NOT NULL AND p_desfecho_esperado NOT IN ('conferido', 'divergencia') THEN
    RAISE EXCEPTION 'desfecho esperado invalido: %', p_desfecho_esperado USING ERRCODE = '22023';
  END IF;
  SELECT n.status, n.efetivacao_lock_at, n.efetivacao_tentativas INTO v_status, v_lock, v_tent
    FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'NF % nao encontrada', p_nfe_id USING ERRCODE = 'P0002';
  END IF;
  -- 1.7 (R13.4): a fronteira SECURITY DEFINER pede o mesmo vinculo de armazem que a RLS dos itens.
  IF NOT public.recebimento_pode_nfe(p_nfe_id) THEN
    RAISE EXCEPTION 'finalizar conferencia exige vinculo com o armazem desta NF' USING ERRCODE = '42501';
  END IF;
  IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: aguarde ela terminar' USING ERRCODE = 'REC21';
  END IF;
  IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia', 'conferido') THEN
    RAISE EXCEPTION 'conferencia congelada: a NF esta em "%"', coalesce(v_status, '<sem status>') USING ERRCODE = 'REC20';
  END IF;
  v_desfecho := public.nfe_conferencia_desfecho(p_nfe_id);
  IF v_status = 'conferido' AND v_desfecho IS DISTINCT FROM 'conferido' THEN
    RAISE EXCEPTION 'NF ja conferida, mas a contagem nao fecha: %', coalesce(v_desfecho, '<sem desfecho>') USING ERRCODE = 'REC23';
  END IF;
  IF v_desfecho IS NULL OR v_desfecho NOT IN ('conferido', 'divergencia') THEN
    RAISE EXCEPTION 'conferencia nao finalizada: %', coalesce(v_desfecho, '<sem desfecho>') USING ERRCODE = 'REC23';
  END IF;
  IF p_desfecho_esperado IS NOT NULL AND p_desfecho_esperado <> v_desfecho THEN
    RAISE EXCEPTION 'a conferencia mudou: a tela mostrava "%", o banco tem "%" — revise antes de finalizar', p_desfecho_esperado, v_desfecho
      USING ERRCODE = 'REC24';
  END IF;
  IF v_status = 'conferido' THEN
    RETURN 'conferido';  -- idempotente (revalidado acima): o 2º clique não é erro, e nada muda
  END IF;
  SELECT count(*), coalesce(sum(i.quantidade_conferida), 0) INTO v_itens, v_unid
    FROM public.nfe_recebimento_itens i WHERE i.nfe_recebimento_id = p_nfe_id;
  UPDATE public.nfe_recebimentos
     SET status = v_desfecho, conferente_id = v_uid, conferido_at = clock_timestamp()
   WHERE id = p_nfe_id;
  INSERT INTO public.nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, sucesso, fase, executado_por, versao, detalhe)
  VALUES (p_nfe_id, coalesce(v_tent, 0), 'finalizar_conferencia', true, 'resultado', v_uid, 'db-1.3',
          jsonb_build_object('status_anterior', v_status, 'desfecho', v_desfecho, 'itens', v_itens, 'unidades', v_unid));
  RETURN v_desfecho;
END
$function$
;

-- ── 5. Semente: o acesso de hoje se preserva ─────────────────────────
INSERT INTO public.recebimento_staff_armazens (user_id, warehouse_id)
SELECT ur.user_id, w.id
  FROM public.user_roles ur
  JOIN auth.users au ON au.id = ur.user_id
 CROSS JOIN public.warehouses w
 WHERE ur.role = 'employee'::public.app_role AND w.is_active
ON CONFLICT DO NOTHING;

-- ── 6. POS ───────────────────────────────────────────────────────────
DO $pos$
DECLARE
  r record;
  v_dono oid := (SELECT p.proowner FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.finalizar_conferencia(uuid,text)'));
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.finalizar_conferencia(uuid,text)'))
     IS DISTINCT FROM 'e5a9c0fa9041cdcb1e530777c4d59188' THEN
    RAISE EXCEPTION 'POS FALHOU: finalizar_conferencia sem o corpo deste arquivo';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.finalizar_conferencia(uuid,text)')
                   AND p.prosecdef AND p.proconfig @> ARRAY['search_path=public', 'lock_timeout=5s']) THEN
    RAISE EXCEPTION 'POS FALHOU: finalizar_conferencia perdeu SECURITY DEFINER/search_path/lock_timeout';
  END IF;
  -- Helpers: SECURITY DEFINER, STABLE, search_path fixo, mesmo dono do finalizar; EXECUTE só staff logado.
  FOR r IN SELECT x.assinatura FROM (VALUES ('public.recebimento_pode_armazem(uuid)'),
      ('public.recebimento_pode_nfe(uuid)'), ('public.recebimento_pode_item(uuid)')) x(assinatura) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura)
                     AND p.prosecdef AND p.provolatile = 's' AND p.proconfig @> ARRAY['search_path=public']
                     AND p.proowner = v_dono) THEN
      RAISE EXCEPTION 'POS FALHOU: % fora do esperado', r.assinatura;
    END IF;
    IF has_function_privilege('anon', r.assinatura, 'EXECUTE') OR NOT has_function_privilege('authenticated', r.assinatura, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de % (anon não, authenticated sim)', r.assinatura;
    END IF;
  END LOOP;
  FOR r IN SELECT x.papel, x.esperado FROM (VALUES ('anon', false), ('authenticated', true), ('service_role', true)) x(papel, esperado) LOOP
    IF has_function_privilege(r.papel, 'public.finalizar_conferencia(uuid,text)', 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de finalizar_conferencia para % (esperado %)', r.papel, r.esperado;
    END IF;
  END LOOP;
  -- Tabela do vínculo: RLS ligada; anon sem nada.
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.recebimento_staff_armazens'::regclass)
     OR has_table_privilege('anon', 'public.recebimento_staff_armazens', 'SELECT')
     OR has_table_privilege('authenticated', 'public.recebimento_staff_armazens', 'UPDATE') THEN
    RAISE EXCEPTION 'POS FALHOU: recebimento_staff_armazens sem RLS ou com grant indevido';
  END IF;
  -- NF, itens e lotes: RLS ligada, e TODA policy que não é só do service_role passa pelo helper.
  FOR r IN SELECT p.tablename, p.policyname, p.qual, p.with_check FROM pg_catalog.pg_policies p
            WHERE p.schemaname = 'public' AND p.tablename IN ('nfe_recebimentos', 'nfe_recebimento_itens', 'nfe_lotes_escaneados')
              AND NOT (p.roles = ARRAY['service_role']::name[]) LOOP
    IF coalesce(r.qual, r.with_check) IS NULL
       OR (r.qual IS NOT NULL AND r.qual NOT LIKE '%recebimento_pode_%')
       OR (r.with_check IS NOT NULL AND r.with_check NOT LIKE '%recebimento_pode_%') THEN
      RAISE EXCEPTION 'POS FALHOU: policy % de % sem o recorte por armazém', r.policyname, r.tablename;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_catalog.pg_policies p WHERE p.schemaname = 'public'
        AND p.policyname LIKE 'receb_armazem_%') IS DISTINCT FROM 10 THEN
    RAISE EXCEPTION 'POS FALHOU: esperadas 10 policies receb_armazem_*';
  END IF;
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.nfe_recebimentos'::regclass)
     OR NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.nfe_recebimento_itens'::regclass)
     OR NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.nfe_lotes_escaneados'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: RLS desligada em NF/itens/lotes';
  END IF;
  -- Semente: todo employee existente tem todo armazém ativo (o acesso de hoje não some).
  IF EXISTS (SELECT 1 FROM public.user_roles ur JOIN auth.users au ON au.id = ur.user_id CROSS JOIN public.warehouses w
              WHERE ur.role = 'employee'::public.app_role AND w.is_active
                AND NOT EXISTS (SELECT 1 FROM public.recebimento_staff_armazens v
                                 WHERE v.user_id = ur.user_id AND v.warehouse_id = w.id)) THEN
    RAISE EXCEPTION 'POS FALHOU: employee sem vínculo com armazém ativo após a semente';
  END IF;
  RAISE NOTICE 'recebimento 1.7: RLS por armazem em NF/itens/lotes + gate no finalizar_conferencia ok';
END
$pos$;
