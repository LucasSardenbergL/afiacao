-- ============================================================
-- Scanner Lovable Security, lote 9 (2026-12-23)
-- 1. Histórico de ligações e irmãs: escrever exige ser da EQUIPE. As policies só conferiam
--    "a linha está no meu nome", e qualquer cliente cadastrado passava.
-- 2. Base de conhecimento: o autor gravado é quem grava.
-- 3. profiles: desligado, ou quem ainda é da equipe, não edita o próprio perfil pela via do cliente.
-- 4. public.set_config: só service_role. Qualquer conta logada podia ligar 'fin.bypass_lock'
--    (trava de período do financeiro) ou forjar 'fin.origem' na auditoria.
-- 5. public._tint_preflight: ferramenta de diagnóstico, fora da API.
-- Registro: docs/historico/scanner-lovable-rescan-lote9.md
-- ============================================================
SET LOCAL lock_timeout = '5s';

-- 1. Policy RESTRITIVA: soma-se às existentes (AND), sem reescrever o recorte de cada uma.
DO $equipe$
DECLARE
  t text;
  papel constant text := '((SELECT public.has_role(auth.uid(), ''employee''::public.app_role))'
                      || ' OR (SELECT public.has_role(auth.uid(), ''master''::public.app_role)))';
BEGIN
  FOREACH t IN ARRAY ARRAY['call_log', 'farmer_calls', 'farmer_mixgap_feedback', 'farmer_copilot_sessions',
                           'farmer_recommendations', 'farmer_bundle_recommendations', 'route_visits'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS so_equipe_insere ON public.%I', t);
    EXECUTE format('DROP POLICY IF EXISTS so_equipe_altera ON public.%I', t);
    EXECUTE format('DROP POLICY IF EXISTS so_equipe_apaga ON public.%I', t);
    EXECUTE format('CREATE POLICY so_equipe_insere ON public.%I AS RESTRICTIVE FOR INSERT TO public WITH CHECK (%s)', t, papel);
    EXECUTE format('CREATE POLICY so_equipe_altera ON public.%I AS RESTRICTIVE FOR UPDATE TO public USING (%s) WITH CHECK (%s)', t, papel, papel);
    EXECUTE format('CREATE POLICY so_equipe_apaga ON public.%I AS RESTRICTIVE FOR DELETE TO public USING (%s)', t, papel);
  END LOOP;
END
$equipe$;

-- 2. Autoria na base de conhecimento.
DO $kb$
DECLARE
  t text;
  equipe constant text := '((SELECT public.has_role(auth.uid(), ''employee''::public.app_role))'
                       || ' OR (SELECT public.has_role(auth.uid(), ''master''::public.app_role)))';
  autor constant text := '((SELECT public.has_role(auth.uid(), ''master''::public.app_role))'
                      || ' OR ((SELECT public.has_role(auth.uid(), ''employee''::public.app_role)) AND created_by = (SELECT auth.uid())))';
BEGIN
  FOREACH t IN ARRAY ARRAY['kb_documents', 'kb_competitors', 'kb_competitor_products'] LOOP
    EXECUTE format('ALTER POLICY %I ON public.%I WITH CHECK (%s AND created_by = (SELECT auth.uid()))',
                   t || '_insert_staff', t, equipe);
    EXECUTE format('ALTER POLICY %I ON public.%I USING (%s) WITH CHECK (%s)',
                   CASE t WHEN 'kb_documents' THEN 'kb_documents_update_master' ELSE t || '_update_staff' END,
                   t, autor, autor);
  END LOOP;
END
$kb$;

-- 3. O WITH CHECK sozinho só enxerga a linha NOVA: quem mandava is_employee=false junto do nome passava.
--    STABLE lê o snapshot do início do comando, ou seja, a linha ANTIGA. Recusa com 42501, não em silêncio.
CREATE OR REPLACE FUNCTION private.perfil_proprio_editavel()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = auth.uid() AND p.is_employee = false)
     AND NOT EXISTS (SELECT 1 FROM public.funcionario_desligamentos d WHERE d.user_id = auth.uid())
     AND NOT EXISTS (SELECT 1 FROM public.user_roles r
                      WHERE r.user_id = auth.uid()
                        AND r.role IN ('employee'::public.app_role, 'master'::public.app_role));
$fn$;
REVOKE ALL ON FUNCTION private.perfil_proprio_editavel() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.perfil_proprio_editavel() TO authenticated, service_role;

ALTER POLICY "Users can update own profile" ON public.profiles
  WITH CHECK ((auth.uid() = user_id) AND (is_employee = false) AND (SELECT private.perfil_proprio_editavel()));

-- 4 e 5. Funções fora do alcance de conta logada. O único chamador do set_config é a edge
-- omie-financeiro, com service_role; o _tint_preflight não tem chamador no app.
REVOKE EXECUTE ON FUNCTION public.set_config(text, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_config(text, text, boolean) TO service_role;
REVOKE EXECUTE ON FUNCTION public._tint_preflight() FROM PUBLIC, anon, authenticated;

-- Postcondição
DO $post$
DECLARE n int;
BEGIN
  SELECT count(*) INTO n FROM pg_policy p
   WHERE NOT p.polpermissive AND p.polroles = '{0}'
     AND p.polname IN ('so_equipe_insere', 'so_equipe_altera', 'so_equipe_apaga')
     AND p.polrelid IN ('public.call_log'::regclass, 'public.farmer_calls'::regclass,
       'public.farmer_mixgap_feedback'::regclass, 'public.farmer_copilot_sessions'::regclass,
       'public.farmer_recommendations'::regclass, 'public.farmer_bundle_recommendations'::regclass,
       'public.route_visits'::regclass)
     AND (SELECT relrowsecurity FROM pg_class WHERE oid = p.polrelid);
  IF n IS DISTINCT FROM 21 THEN
    RAISE EXCEPTION 'A1 FALHOU: % de 21 policies restritivas de equipe — cliente segue gravando ligação falsa', n;
  END IF;

  SELECT count(*) INTO n FROM pg_policy p
   WHERE p.polrelid IN ('public.kb_documents'::regclass, 'public.kb_competitors'::regclass, 'public.kb_competitor_products'::regclass)
     AND p.polcmd IN ('a', 'w')
     AND pg_get_expr(p.polwithcheck, p.polrelid) LIKE '%created_by = %uid()%';
  IF n IS DISTINCT FROM 6 THEN
    RAISE EXCEPTION 'A2 FALHOU: % de 6 policies da base de conhecimento amarram o autor', n;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_policy p
                  WHERE p.polrelid = 'public.profiles'::regclass AND p.polname = 'Users can update own profile'
                    AND pg_get_expr(p.polwithcheck, p.polrelid) LIKE '%perfil_proprio_editavel%') THEN
    RAISE EXCEPTION 'A3 FALHOU: desligado segue editando o próprio perfil';
  END IF;
  IF has_function_privilege('anon', 'private.perfil_proprio_editavel()', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'private.perfil_proprio_editavel()', 'EXECUTE') THEN
    RAISE EXCEPTION 'A4 FALHOU: ACL de private.perfil_proprio_editavel — sem authenticated, nenhum cliente edita o perfil';
  END IF;

  IF has_function_privilege('authenticated', 'public.set_config(text,text,boolean)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.set_config(text,text,boolean)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.set_config(text,text,boolean)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A5 FALHOU: ACL de public.set_config — a trava de período segue contornável, ou a edge omie-financeiro perdeu o acesso';
  END IF;
  IF has_function_privilege('authenticated', 'public._tint_preflight()', 'EXECUTE')
     OR has_function_privilege('anon', 'public._tint_preflight()', 'EXECUTE') THEN
    RAISE EXCEPTION 'A6 FALHOU: public._tint_preflight segue na API';
  END IF;
END
$post$;
