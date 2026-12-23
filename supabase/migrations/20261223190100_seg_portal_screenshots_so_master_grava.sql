-- ============================================================================
-- Bucket portal_screenshots: a captura que prova o envio do pedido só o MASTER grava, troca ou apaga
-- ============================================================================
-- A captura é gravada pelas edges, como service_role (não passa por RLS). Nenhuma tela grava nesse bucket.
-- Antes, um funcionário podia apagar ou sobrescrever a prova do envio. A leitura de staff não muda.
-- has_role direto, como a policy de leitura vizinha.
-- Separada da 20261223190000 porque storage.objects é de outro dono.
-- SEM envelope BEGIN/COMMIT: a transação é do `bun run db:aplicar`.
-- ============================================================================

SET LOCAL lock_timeout = '5s';

ALTER POLICY "Staff can upload portal_screenshots" ON storage.objects
  WITH CHECK ((bucket_id = 'portal_screenshots' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));
ALTER POLICY "Staff can update portal_screenshots" ON storage.objects
  USING ((bucket_id = 'portal_screenshots' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))))
  WITH CHECK ((bucket_id = 'portal_screenshots' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));
ALTER POLICY "Staff can delete portal_screenshots" ON storage.objects
  USING ((bucket_id = 'portal_screenshots' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));

DO $post$
DECLARE
  v_ruins integer;
  v_boas integer;
BEGIN
  SELECT count(*) FILTER (WHERE p.cmd <> 'SELECT' AND coalesce(p.qual, '') || coalesce(p.with_check, '') ~ 'employee'),
         count(*) FILTER (WHERE p.cmd <> 'SELECT' AND coalesce(p.qual, p.with_check) ~ 'has_role' AND coalesce(p.with_check, p.qual) ~ 'has_role')
    INTO v_ruins, v_boas
    FROM pg_catalog.pg_policies p
   WHERE p.schemaname = 'storage' AND p.tablename = 'objects'
     AND coalesce(p.qual, '') || coalesce(p.with_check, '') ~ 'portal_screenshots';
  IF v_ruins <> 0 OR v_boas <> 3 THEN
    RAISE EXCEPTION 'A1 FALHOU: escrita do bucket com % policy(s) de staff e % de master (esperado 0 e 3)', v_ruins, v_boas;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies p
                  WHERE p.schemaname = 'storage' AND p.policyname = 'portal_screenshots_select_staff'
                    AND p.cmd = 'SELECT' AND p.qual ~ 'employee') THEN
    RAISE EXCEPTION 'A2 FALHOU: staff perdeu a leitura das capturas';
  END IF;
END
$post$;
