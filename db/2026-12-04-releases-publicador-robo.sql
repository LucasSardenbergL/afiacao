-- ═══════════════════════════════════════════════════════════════════════════════════════════════
-- Bucket `releases` — escrita do PUBLICADOR AUTOMÁTICO (usuário-robô do workflow sayersync-release).
-- Sucede db/2026-12-04-releases-escrita-estreita.sql (que estreitou a escrita do master).
--
-- POR QUÊ: o workflow .github/workflows/sayersync-release.yml publica o conector com um usuário de
-- Auth DEDICADO (sem papel, sem profile — no app ele não enxerga nada, pela regra fail-closed), cuja
-- senha só existe como secret do Environment `sayersync-release` (aprovação do founder, só main).
-- Assim nenhuma `service_role` vai para o GitHub e a credencial do CI escreve SÓ o que o conector lê.
-- Criado pelo founder com connector/sayersync/configurar-publicador.sh em 2026-12-04.
--
-- DESENHO (mesmo contrato de nome do master; sem DROP — re-rodar reescreve o mesmo predicado):
--   · SELECT robô: só `sayersync/%` (o upsert do manifest e o RETURNING da Storage API precisam
--     enxergar a linha; leitura pública é pela rota /object/public, que não passa por RLS);
--   · INSERT robô: `sayersync/manifest.json` OU `sayersync/sayersync-X.Y.Z.exe` (semver estrito);
--   · UPDATE robô: SÓ o manifest, em USING e WITH CHECK — o banco impede sobrescrever um `.exe`;
--   · sem DELETE.
-- O robô é identificado pelo UUID (auth.uid()), não por papel: ele NÃO pode ganhar `master` (que o
-- faria enxergar o app inteiro) e um papel novo seria vocabulário para um único usuário.
--
-- CORTAR o robô na hora (vazamento): ALTER POLICY das 3 para `false` (ou DROP), pelo envelope.
-- Sem BEGIN/COMMIT: a transação é do envelope (`bun run db:aplicar`).
-- Prova (PG17, com falsificação na mesma invocação): db/test-releases-publicador-robo.sh.
-- ═══════════════════════════════════════════════════════════════════════════════════════════════

DO $prevoo$
BEGIN
  -- O estreitamento do master tem de estar no ar: sem ele, o contrato de nome não vale para ninguém.
  IF NOT EXISTS (SELECT 1 FROM pg_policies
                  WHERE schemaname = 'storage' AND tablename = 'objects'
                    AND policyname = 'releases_insert_master'
                    AND with_check LIKE '%^sayersync/sayersync-(0|[1-9][0-9]*)%.exe$%') THEN
    RAISE EXCEPTION 'pre-voo: aplique db/2026-12-04-releases-escrita-estreita.sql antes';
  END IF;
END
$prevoo$;

-- Nasce fechada (false) se ausente; o predicado real vem no ALTER logo abaixo, na mesma transação.
DO $cria$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects'
                    AND policyname = 'releases_select_publicador') THEN
    CREATE POLICY releases_select_publicador ON storage.objects FOR SELECT TO authenticated USING (false);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects'
                    AND policyname = 'releases_insert_publicador') THEN
    CREATE POLICY releases_insert_publicador ON storage.objects FOR INSERT TO authenticated WITH CHECK (false);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects'
                    AND policyname = 'releases_update_publicador') THEN
    CREATE POLICY releases_update_publicador ON storage.objects FOR UPDATE TO authenticated
      USING (false) WITH CHECK (false);
  END IF;
END
$cria$;

ALTER POLICY releases_select_publicador ON storage.objects
  TO authenticated
  USING (
    bucket_id = 'releases'
    AND (SELECT auth.uid()) = '537b3ab2-6873-4537-ae9f-39ccc39d54ec'::uuid
    AND name LIKE 'sayersync/%'
  );

ALTER POLICY releases_insert_publicador ON storage.objects
  TO authenticated
  WITH CHECK (
    bucket_id = 'releases'
    AND (SELECT auth.uid()) = '537b3ab2-6873-4537-ae9f-39ccc39d54ec'::uuid
    AND (name = 'sayersync/manifest.json'
         OR name ~ '^sayersync/sayersync-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.exe$')
  );

ALTER POLICY releases_update_publicador ON storage.objects
  TO authenticated
  USING (
    bucket_id = 'releases'
    AND (SELECT auth.uid()) = '537b3ab2-6873-4537-ae9f-39ccc39d54ec'::uuid
    AND name = 'sayersync/manifest.json'
  )
  WITH CHECK (
    bucket_id = 'releases'
    AND (SELECT auth.uid()) = '537b3ab2-6873-4537-ae9f-39ccc39d54ec'::uuid
    AND name = 'sayersync/manifest.json'
  );

-- Postcondição pelo catálogo (o comportamento quem prova é o db/test-*.sh, por execução).
DO $post$
DECLARE
  v_sel text;
  v_ins text;
  v_upd_q text;
  v_upd_c text;
  v_del int;
BEGIN
  SELECT qual INTO v_sel FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'releases_select_publicador'
     AND cmd = 'SELECT' AND roles = '{authenticated}'::name[];
  IF v_sel IS NULL
     OR v_sel NOT LIKE '%537b3ab2-6873-4537-ae9f-39ccc39d54ec%'
     OR v_sel NOT LIKE '%name ~~ ''sayersync/\%''%' THEN
    RAISE EXCEPTION 'postcondicao: releases_select_publicador sem o predicado (qual=%)', v_sel;
  END IF;

  SELECT with_check INTO v_ins FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'releases_insert_publicador'
     AND cmd = 'INSERT' AND roles = '{authenticated}'::name[];
  IF v_ins IS NULL
     OR v_ins NOT LIKE '%537b3ab2-6873-4537-ae9f-39ccc39d54ec%'
     OR v_ins NOT LIKE '%sayersync/manifest.json%'
     OR v_ins NOT LIKE '%^sayersync/sayersync-(0|[1-9][0-9]*)%.exe$%' THEN
    RAISE EXCEPTION 'postcondicao: releases_insert_publicador sem o predicado estreito (with_check=%)', v_ins;
  END IF;

  SELECT qual, with_check INTO v_upd_q, v_upd_c FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname = 'releases_update_publicador'
     AND cmd = 'UPDATE' AND roles = '{authenticated}'::name[];
  IF v_upd_q IS NULL OR v_upd_c IS NULL
     OR v_upd_q NOT LIKE '%537b3ab2-6873-4537-ae9f-39ccc39d54ec%'
     OR v_upd_c NOT LIKE '%537b3ab2-6873-4537-ae9f-39ccc39d54ec%'
     OR v_upd_q NOT LIKE '%name = ''sayersync/manifest.json''%'
     OR v_upd_c NOT LIKE '%name = ''sayersync/manifest.json''%' THEN
    RAISE EXCEPTION 'postcondicao: releases_update_publicador nao restrita ao manifest (qual=% / with_check=%)', v_upd_q, v_upd_c;
  END IF;

  -- Sem DELETE no bucket, de ninguém do domínio releases_*.
  SELECT count(*) INTO v_del FROM pg_policies
   WHERE schemaname = 'storage' AND tablename = 'objects'
     AND cmd IN ('DELETE', 'ALL')
     AND coalesce(qual, '') || coalesce(with_check, '') LIKE '%''releases''%';
  IF v_del IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'postcondicao: % policy(ies) de DELETE/ALL citam o bucket releases', v_del;
  END IF;
END
$post$;
