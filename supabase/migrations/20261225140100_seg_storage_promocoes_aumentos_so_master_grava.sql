-- ============================================================================
-- Buckets promocoes e aumentos: os PDFs do fornecedor só o MASTER grava, troca ou apaga
-- ============================================================================
-- P2 da revisão dos lotes 8 a 11 do scanner (25/12/2026). Os arquivos são gravados pelas edges, como
-- service_role (não passa por RLS); nenhuma tela grava, troca ou apaga nesses buckets. Antes, um
-- funcionário podia sobrescrever ou apagar o PDF que originou uma promoção ou um aumento de preço.
-- A leitura de staff não muda (as telas abrem o arquivo por link assinado).
-- Mesmo molde da 20261223190100 (portal_screenshots). Separada da 20261225140000 porque
-- storage.objects é de outro dono.
-- SEM envelope BEGIN/COMMIT: a transação é do `bun run db:aplicar`.
-- ============================================================================

SET LOCAL lock_timeout = '5s';

ALTER POLICY "Staff can upload promocoes" ON storage.objects
  WITH CHECK ((bucket_id = 'promocoes' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));
ALTER POLICY "Staff atualiza promocoes" ON storage.objects
  USING ((bucket_id = 'promocoes' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))))
  WITH CHECK ((bucket_id = 'promocoes' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));
ALTER POLICY "Staff deleta promocoes" ON storage.objects
  USING ((bucket_id = 'promocoes' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));
ALTER POLICY "Staff upload aumentos" ON storage.objects
  WITH CHECK ((bucket_id = 'aumentos' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));
ALTER POLICY "Staff can update aumentos" ON storage.objects
  USING ((bucket_id = 'aumentos' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))))
  WITH CHECK ((bucket_id = 'aumentos' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));
ALTER POLICY "Staff can delete aumentos" ON storage.objects
  USING ((bucket_id = 'aumentos' AND (SELECT public.has_role((SELECT auth.uid()), 'master'::public.app_role))));

DO $post$
DECLARE
  v_b text;
  v_ruins integer;
  v_boas integer;
  v_le integer;
BEGIN
  FOREACH v_b IN ARRAY ARRAY['promocoes', 'aumentos'] LOOP
    SELECT count(*) FILTER (WHERE p.cmd <> 'SELECT' AND p.roles <> '{service_role}'
                              AND coalesce(p.qual, '') || coalesce(p.with_check, '') ~ 'employee'),
           count(*) FILTER (WHERE p.cmd <> 'SELECT' AND p.roles <> '{service_role}'
                              AND coalesce(p.qual, p.with_check) ~ 'master' AND coalesce(p.with_check, p.qual) ~ 'master'
                              AND coalesce(p.qual, '') || coalesce(p.with_check, '') !~ 'employee'),
           count(*) FILTER (WHERE p.cmd = 'SELECT' AND p.qual ~ 'employee')
      INTO v_ruins, v_boas, v_le
      FROM pg_catalog.pg_policies p
     WHERE p.schemaname = 'storage' AND p.tablename = 'objects'
       AND coalesce(p.qual, '') || coalesce(p.with_check, '') ~ ('''' || v_b || '''');
    IF v_ruins <> 0 OR v_boas <> 3 THEN
      RAISE EXCEPTION 'A1 FALHOU: escrita do bucket % com % policy(s) de staff e % de master (esperado 0 e 3)', v_b, v_ruins, v_boas;
    END IF;
    IF v_le < 1 THEN
      RAISE EXCEPTION 'A2 FALHOU: staff perdeu a leitura do bucket %', v_b;
    END IF;
  END LOOP;
END
$post$;
