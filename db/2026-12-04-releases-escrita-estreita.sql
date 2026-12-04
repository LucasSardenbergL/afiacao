-- ═══════════════════════════════════════════════════════════════════════════════════════════════
-- Bucket `releases` — escrita ESTREITA: master só cria os 2 nomes que o conector lê e só atualiza o
-- manifest. Sucede db/2026-10-11-bucket-releases-sayersync.sql (que continua criando bucket/policies).
--
-- POR QUÊ (revisão Fable + Codex do publicador automático, 2026-12-04): as policies de 2026-10-11
-- liberavam INSERT/UPDATE de master em QUALQUER objeto do bucket. Consequências:
--   · o `.exe` publicado só era "imutável" porque a TELA sobe com upsert=false — uma chamada direta
--     à Storage API (ou um upsert) sobrescrevia o binário já conferido, sob o mesmo nome;
--   · qualquer nome podia ser criado no bucket público (inclusive `sayersync-01.2.3.exe`, que nenhum
--     conector leria, ou lixo fora de `sayersync/`).
-- O conector (connector/sayersync/update.go) aceita só `<pasta do manifest>/sayersync-<X.Y.Z>.exe`
-- em semver estrito; a policy passa a dizer o mesmo.
--
-- DESENHO (só ALTER POLICY — nada é dropado; re-rodar reescreve o mesmo predicado):
--   · INSERT master: `sayersync/manifest.json` OU `sayersync/sayersync-X.Y.Z.exe` (X.Y.Z sem zero à
--     esquerda — o mesmo contrato de release.sh, src/lib/tint/release-sayersync.ts e update.go);
--   · UPDATE master: SÓ `sayersync/manifest.json`, em USING (qual linha pode ser alvo) E em WITH CHECK
--     (o nome não pode ser trocado para outro) — sem UPDATE em `.exe`, o banco impede sobrescrever;
--   · SELECT master inalterada (o upsert do manifest precisa enxergar a linha; leitura pública é pela
--     rota /object/public, que não passa por RLS); sem DELETE, como antes.
--
-- Sem BEGIN/COMMIT: a transação é do envelope (`bun run db:aplicar`).
-- Prova (PG17, com falsificação na mesma invocação): db/test-releases-escrita-estreita.sh.
-- ═══════════════════════════════════════════════════════════════════════════════════════════════

DO $prevoo$
BEGIN
  IF (SELECT count(*) FROM pg_policies
       WHERE schemaname = 'storage' AND tablename = 'objects'
         AND policyname IN ('releases_select_master', 'releases_insert_master', 'releases_update_master')) IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'pre-voo: as 3 policies releases_*_master de 2026-10-11 nao estao todas presentes — aplique db/2026-10-11-bucket-releases-sayersync.sql antes';
  END IF;
END
$prevoo$;

ALTER POLICY releases_insert_master ON storage.objects
  TO authenticated
  WITH CHECK (
    bucket_id = 'releases'
    AND public.has_role((SELECT auth.uid()), 'master'::public.app_role)
    AND (name = 'sayersync/manifest.json'
         OR name ~ '^sayersync/sayersync-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.exe$')
  );

ALTER POLICY releases_update_master ON storage.objects
  TO authenticated
  USING (
    bucket_id = 'releases'
    AND public.has_role((SELECT auth.uid()), 'master'::public.app_role)
    AND name = 'sayersync/manifest.json'
  )
  WITH CHECK (
    bucket_id = 'releases'
    AND public.has_role((SELECT auth.uid()), 'master'::public.app_role)
    AND name = 'sayersync/manifest.json'
  );

-- Postcondição: o catálogo tem de mostrar o predicado NOVO nas duas pontas. O comportamento (master
-- não sobrescreve .exe, não cria nome fora do contrato) quem prova é o db/test-*.sh, por execução.
DO $post$
DECLARE
  v_ins text;
  v_upd_q text;
  v_upd_c text;
  v_soltas int;
BEGIN
  SELECT with_check INTO v_ins FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'releases_insert_master'
     AND cmd = 'INSERT' AND roles = '{authenticated}'::name[];
  IF v_ins IS NULL
     OR v_ins NOT LIKE '%has_role%master%'
     OR v_ins NOT LIKE '%sayersync/manifest.json%'
     OR v_ins NOT LIKE '%^sayersync/sayersync-(0|[1-9][0-9]*)%.exe$%' THEN
    RAISE EXCEPTION 'postcondicao: releases_insert_master sem o predicado estreito (with_check=%)', v_ins;
  END IF;

  SELECT qual, with_check INTO v_upd_q, v_upd_c FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'releases_update_master'
     AND cmd = 'UPDATE' AND roles = '{authenticated}'::name[];
  IF v_upd_q IS NULL OR v_upd_c IS NULL
     OR v_upd_q NOT LIKE '%has_role%master%' OR v_upd_c NOT LIKE '%has_role%master%'
     OR v_upd_q NOT LIKE '%name = ''sayersync/manifest.json''%'
     OR v_upd_c NOT LIKE '%name = ''sayersync/manifest.json''%' THEN
    RAISE EXCEPTION 'postcondicao: releases_update_master nao restrita ao manifest (qual=% / with_check=%)', v_upd_q, v_upd_c;
  END IF;

  -- Nenhuma policy ALHEIA pode reabrir escrita no bucket (permissivas se somam por OR). Mesmo
  -- critério da migration de 2026-10-11: as releases_* são as deste domínio (inclusive as do
  -- publicador automático), revisadas junto.
  SELECT count(*) INTO v_soltas FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects'
     AND policyname NOT LIKE 'releases\_%'
     AND coalesce(qual, '') || coalesce(with_check, '') LIKE '%''releases''%';
  IF v_soltas IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'postcondicao: % policy(ies) alheias citam o bucket releases', v_soltas;
  END IF;
END
$post$;
