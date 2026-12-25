-- ============================================================================
-- P2 da revisão dos lotes 8 a 11 do scanner (25/12/2026) — parte do schema public
-- ============================================================================
-- 1. "Só equipe lê" em 7 tabelas que o lote 10 não cobriu. As policies de leitura delas têm um ramo
--    "sou o dono da linha" (assigned_to, farmer_id, criado_por, cobertura) que não confere papel:
--    quem perdeu o papel de equipe seguia lendo as próprias linhas antigas. Mesmo molde do lote 10:
--    RESTRICTIVE de SELECT, employee ou master. Escritas uma a uma, sem laço, para o inventário de
--    migrations enxergar cada uma.
-- 2. fin_alertas: a policy de UPDATE é de equipe e não distingue coluna, então um funcionário podia
--    reescrever mensagem, severidade, valor, empresa e tipo de um alerta de caixa. Os três botões da
--    tela (reconhecer, silenciar, encerrar) gravam só 5 colunas; o UPDATE de authenticated passa a
--    valer SÓ nelas. Quem cria e resolve alerta é service_role ou função SECURITY DEFINER: não muda.
-- SEM envelope BEGIN/COMMIT: a transação é do `bun run db:aplicar`.
-- ============================================================================

SET LOCAL lock_timeout = '5s';

DROP POLICY IF EXISTS so_equipe_le ON public.tarefas;
CREATE POLICY so_equipe_le ON public.tarefas AS RESTRICTIVE FOR SELECT TO public
  USING (((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role))));
DROP POLICY IF EXISTS so_equipe_le ON public.tarefa_eventos;
CREATE POLICY so_equipe_le ON public.tarefa_eventos AS RESTRICTIVE FOR SELECT TO public
  USING (((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role))));
DROP POLICY IF EXISTS so_equipe_le ON public.tarefa_satisfacao_candidatos;
CREATE POLICY so_equipe_le ON public.tarefa_satisfacao_candidatos AS RESTRICTIVE FOR SELECT TO public
  USING (((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role))));
DROP POLICY IF EXISTS so_equipe_le ON public.tarefa_templates;
CREATE POLICY so_equipe_le ON public.tarefa_templates AS RESTRICTIVE FOR SELECT TO public
  USING (((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role))));
DROP POLICY IF EXISTS so_equipe_le ON public.telefonia_prospects;
CREATE POLICY so_equipe_le ON public.telefonia_prospects AS RESTRICTIVE FOR SELECT TO public
  USING (((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role))));
DROP POLICY IF EXISTS so_equipe_le ON public.farmer_geracao_execucoes;
CREATE POLICY so_equipe_le ON public.farmer_geracao_execucoes AS RESTRICTIVE FOR SELECT TO public
  USING (((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role))));
DROP POLICY IF EXISTS so_equipe_le ON public.farmer_geracao_vigente;
CREATE POLICY so_equipe_le ON public.farmer_geracao_vigente AS RESTRICTIVE FOR SELECT TO public
  USING (((SELECT public.has_role(auth.uid(), 'employee'::public.app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::public.app_role))));

REVOKE UPDATE ON public.fin_alertas FROM PUBLIC, anon, authenticated;
GRANT UPDATE (dismissed_at, dismissed_by, dismissed_until, acknowledged_at, acknowledged_by) ON public.fin_alertas TO authenticated;

DO $post$
DECLARE
  v_faltam text;
  v_cols text;
BEGIN
  SELECT string_agg(x.t, ', ') INTO v_faltam
    FROM unnest(ARRAY['tarefas','tarefa_eventos','tarefa_satisfacao_candidatos','tarefa_templates','telefonia_prospects',
                      'farmer_geracao_execucoes','farmer_geracao_vigente']) AS x(t)
   WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies p
                      WHERE p.schemaname = 'public' AND p.tablename = x.t AND p.policyname = 'so_equipe_le'
                        AND p.permissive = 'RESTRICTIVE' AND p.cmd = 'SELECT' AND p.roles = '{public}'
                        AND p.qual ~ 'employee' AND p.qual ~ 'master')
      OR NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = ('public.' || x.t)::regclass);
  IF v_faltam IS NOT NULL THEN
    RAISE EXCEPTION 'P1 FALHOU: leitura sem trava de equipe em %', v_faltam;
  END IF;

  IF pg_catalog.has_table_privilege('authenticated', 'public.fin_alertas', 'UPDATE')
     OR pg_catalog.has_table_privilege('anon', 'public.fin_alertas', 'UPDATE')
     OR pg_catalog.has_any_column_privilege('anon', 'public.fin_alertas', 'UPDATE') THEN
    RAISE EXCEPTION 'P2 FALHOU: fin_alertas segue com UPDATE de tabela para authenticated ou anon';
  END IF;
  SELECT string_agg(a.attname, ',' ORDER BY a.attname) INTO v_cols
    FROM pg_catalog.pg_attribute a
   WHERE a.attrelid = 'public.fin_alertas'::regclass AND a.attnum > 0 AND NOT a.attisdropped
     AND pg_catalog.has_column_privilege('authenticated', a.attrelid, a.attnum, 'UPDATE');
  IF v_cols IS DISTINCT FROM 'acknowledged_at,acknowledged_by,dismissed_at,dismissed_by,dismissed_until' THEN
    RAISE EXCEPTION 'P3 FALHOU: authenticated altera em fin_alertas as colunas [%], esperado só as 5 dos botões', coalesce(v_cols, '');
  END IF;
  IF NOT pg_catalog.has_table_privilege('service_role', 'public.fin_alertas', 'UPDATE') THEN
    RAISE EXCEPTION 'P4 FALHOU: service_role perdeu o UPDATE de fin_alertas (o motor de caixa para de resolver alerta)';
  END IF;
END
$post$;
