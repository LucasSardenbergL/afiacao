-- ============================================================================================
-- Prime Colacor — PR-5: painel do piloto (spec docs/superpowers/specs/2026-07-09-prime-colacor-design.md §6/§7).
--
-- Pergunta do piloto (spec §6): quem RECEBEU A OFERTA passa a comprar mais do grupo do que um controle
-- pareado que não a recebeu? Desenho revisado após challenge Codex (2026-12-10) e decisão do founder:
--
-- 1. COORTE PRÉ-REGISTRADA (`prime_piloto_coorte`): cada cliente entra com braço (oferta|controle), par e
--    data do convite ANTES de ser abordado. Comparação = OFERTA × CONTROLE por intenção de tratar: quem
--    recusou o convite SEGUE no braço oferta; controle que assinou por fora SEGUE no controle (e é contado
--    em `aderiram`). Ninguém troca de braço (sem UPDATE). Excluir só na janela de correção (24h do
--    registro, ou convite ainda no futuro) — senão tirar um controle "ruim" reescreveria o histórico.
--    O cliente é gravado como CANÔNICO (trigger resolve o alias fiscal) → o mesmo cliente não cabe em
--    dois braços pela porta do alias.
--    Convite RETROATIVO é recusado pela RLS (data_convite ≥ hoje SP): incluir hoje alguém convidado há 3
--    meses seria escolher pelo resultado já visto. `created_at` é do servidor (trigger), não do cliente.
-- 2. RELÓGIO POR CLIENTE e PAINEL BALANCEADO: o mês 0 é o mês do convite DAQUELE cliente. Só entra no
--    comparativo quem já tem o mês +1 FECHADO, e todos com o MESMO horizonte H (o menor entre eles): base
--    −6..−1 e piloto +1..+H sobre o mesmo conjunto de clientes — sem isso a mudança de composição entre
--    base e piloto fabrica ganho sem mudança de compra (contraexemplo Codex, 2ª rodada). O mês corrente
--    (aberto) fica fora; o mês 0 mistura antes/depois e a tela não o usa no delta.
--    Identidade relida na LEITURA: se um alias for ativado depois do registro e dois membros virarem o
--    mesmo canônico, os dois saem do comparativo e `colisoes_identidade` acusa.
-- 3. RECEITA (decisão do founder: métrica PROVISÓRIA — o spec manda margem incremental, e não há custo por
--    pedido em `sales_orders`). Duas séries SEPARADAS, nunca somadas aqui:
--      • pedidos de venda Oben/Colacor: `sales_orders` no universo canônico, mês de `order_date_kpi`;
--      • títulos Colacor SC (afiação): `fin_contas_receber` não cancelado e presente no Omie, mês de
--        `data_emissao`, cliente via `omie_customer_account_map` da conta colacor_sc. Face do título
--        (parcela/desconto não conciliados) e PODE conter a mensalidade do Prime se ela for faturada
--        pela SC — a tela avisa. `sc_sem_cliente_valor` mostra o que não casou com cliente nenhum.
--    Membro sem compra no mês = 0 (os syncs cobrem a conta inteira; ausência de pedido = não comprou).
-- ============================================================================================

CREATE TABLE IF NOT EXISTS public.prime_piloto_coorte (
  customer_user_id uuid PRIMARY KEY,
  braco text NOT NULL CHECK (braco IN ('oferta', 'controle')),
  par text,
  data_convite date NOT NULL,
  motivo text,
  incluido_por uuid NOT NULL DEFAULT auth.uid(),
  created_at timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE public.prime_piloto_coorte IS
  'Prime PR-5: coorte pré-registrada do piloto (braço oferta|controle, par, data do convite). Intenção de tratar: ninguém troca de braço.';

-- Grava o cliente CANÔNICO (alias fiscal servicos→vendas) — a PK então impede o mesmo cliente em 2 braços.
CREATE OR REPLACE FUNCTION public.prime_piloto_coorte_canonico()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
BEGIN
  NEW.created_at := now();  -- relógio do servidor: o cliente não alonga a janela de correção nem esconde atraso
  NEW.customer_user_id := coalesce(
    (SELECT ca.canonical_user_id FROM public.customer_canonical_alias ca
      WHERE ca.alias_user_id = NEW.customer_user_id AND ca.status = 'active'),
    NEW.customer_user_id);
  RETURN NEW;
END;
$fn$;
REVOKE ALL ON FUNCTION public.prime_piloto_coorte_canonico() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prime_piloto_coorte_canonico() FROM anon;
REVOKE ALL ON FUNCTION public.prime_piloto_coorte_canonico() FROM authenticated;

DROP TRIGGER IF EXISTS trg_prime_piloto_coorte_canonico ON public.prime_piloto_coorte;
CREATE TRIGGER trg_prime_piloto_coorte_canonico
  BEFORE INSERT ON public.prime_piloto_coorte
  FOR EACH ROW EXECUTE FUNCTION public.prime_piloto_coorte_canonico();

ALTER TABLE public.prime_piloto_coorte ENABLE ROW LEVEL SECURITY;
-- ACL explícita: o default do Supabase dá ALL (inclusive TRUNCATE, que passa por fora da RLS).
REVOKE ALL ON TABLE public.prime_piloto_coorte FROM PUBLIC;
REVOKE ALL ON TABLE public.prime_piloto_coorte FROM anon;
REVOKE ALL ON TABLE public.prime_piloto_coorte FROM authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.prime_piloto_coorte TO authenticated;

DROP POLICY IF EXISTS prime_piloto_coorte_staff_select ON public.prime_piloto_coorte;
CREATE POLICY prime_piloto_coorte_staff_select ON public.prime_piloto_coorte FOR SELECT TO authenticated
  USING ((SELECT public.has_role(auth.uid(), 'employee'::app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::app_role)));
-- INSERT: staff, e o autor é quem está logado (não forja `incluido_por`).
DROP POLICY IF EXISTS prime_piloto_coorte_staff_insert ON public.prime_piloto_coorte;
CREATE POLICY prime_piloto_coorte_staff_insert ON public.prime_piloto_coorte FOR INSERT TO authenticated
  WITH CHECK (((SELECT public.has_role(auth.uid(), 'employee'::app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::app_role)))
              AND incluido_por = auth.uid()
              AND data_convite >= (now() AT TIME ZONE 'America/Sao_Paulo')::date);
-- DELETE só na janela de correção: registro de até 24h, ou convite ainda no futuro.
DROP POLICY IF EXISTS prime_piloto_coorte_staff_delete ON public.prime_piloto_coorte;
CREATE POLICY prime_piloto_coorte_staff_delete ON public.prime_piloto_coorte FOR DELETE TO authenticated
  USING (((SELECT public.has_role(auth.uid(), 'employee'::app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::app_role)))
         AND (created_at > now() - interval '24 hours'
              OR data_convite > (now() AT TIME ZONE 'America/Sao_Paulo')::date));

-- `date_trunc` sobre `date` promove a timestamptz no fuso da SESSÃO: cast explícito a `timestamp` (gate fuso-da-sessao).
CREATE OR REPLACE FUNCTION public.prime_painel_piloto()
RETURNS TABLE (
  braco text,
  mes_relativo integer,
  clientes integer,
  clientes_com_compra integer,
  receita_pedidos numeric,
  receita_servicos_sc numeric,
  media_pedidos_por_cliente numeric,
  media_servicos_sc_por_cliente numeric,
  membros integer,
  aderiram integer,
  registrados_apos_convite integer,
  sc_sem_cliente_valor numeric,
  membros_no_comparativo integer,
  horizonte integer,
  colisoes_identidade integer
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $fn$
BEGIN
  -- SECURITY DEFINER lê sales_orders/fin_contas_receber de todos: o gate é AQUI, na fronteira.
  IF NOT (public.has_role(auth.uid(), 'employee'::app_role) OR public.has_role(auth.uid(), 'master'::app_role)) THEN
    RAISE EXCEPTION 'prime_painel_piloto: so staff' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  WITH corrente AS (
    SELECT date_trunc('month', (now() AT TIME ZONE 'America/Sao_Paulo'))::date AS m
  ), canon AS (
    SELECT ca.alias_user_id, ca.canonical_user_id
    FROM public.customer_canonical_alias ca
    WHERE ca.status = 'active'
  ), membros AS (
    SELECT coalesce(c.canonical_user_id, pc.customer_user_id) AS u, pc.braco AS b,
           date_trunc('month', pc.data_convite::timestamp)::date AS m0,
           (pc.created_at AT TIME ZONE 'America/Sao_Paulo')::date > pc.data_convite AS tardio
    FROM public.prime_piloto_coorte pc
    LEFT JOIN canon c ON c.alias_user_id = pc.customer_user_id
  ), colisoes AS (
    SELECT mb.u FROM membros mb GROUP BY mb.u HAVING count(*) > 1
  ), elegiveis AS (
    -- Sem colisão de identidade e com o mês +1 já fechado; rel_max = último mês fechado relativo ao convite.
    SELECT mb.u, mb.b, mb.m0,
           ((extract(year FROM cr.m) - extract(year FROM mb.m0)) * 12
             + extract(month FROM cr.m) - extract(month FROM mb.m0))::integer - 1 AS rel_max
    FROM membros mb
    CROSS JOIN corrente cr
    WHERE NOT EXISTS (SELECT 1 FROM colisoes co WHERE co.u = mb.u)
      AND mb.m0 + interval '2 months' <= cr.m
  ), horizonte AS (
    SELECT min(e.rel_max) AS h FROM elegiveis e
  ), assinantes AS (
    SELECT DISTINCT coalesce(c.canonical_user_id, pa.customer_user_id) AS u
    FROM public.prime_assinaturas pa
    LEFT JOIN canon c ON c.alias_user_id = pa.customer_user_id
  ), membro_mes AS (
    -- Do mês −6 até +H (o mesmo horizonte para todos; nunca passa do último mês fechado).
    SELECT e.u, e.b, gs.m::date AS m,
           ((extract(year FROM gs.m) - extract(year FROM e.m0)) * 12
             + extract(month FROM gs.m) - extract(month FROM e.m0))::integer AS rel
    FROM elegiveis e
    CROSS JOIN horizonte hz
    CROSS JOIN LATERAL generate_series(e.m0 - interval '6 months', e.m0 + make_interval(months => hz.h), interval '1 month') gs(m)
  ), limites AS (
    SELECT min(mm.m) AS de, max(mm.m) AS ate FROM membro_mes mm
  ), receita_pedidos AS (
    SELECT coalesce(c.canonical_user_id, so.customer_user_id) AS u,
           date_trunc('month', so.order_date_kpi::timestamp)::date AS m,
           sum(so.total) AS v
    FROM public.sales_orders so
    CROSS JOIN limites l
    LEFT JOIN canon c ON c.alias_user_id = so.customer_user_id
    WHERE so.status NOT IN ('cancelado', 'rascunho', 'pendente', 'orcamento')
      AND so.deleted_at IS NULL
      AND so.account IN ('oben', 'colacor')
      AND so.order_date_kpi IS NOT NULL
      AND so.order_date_kpi >= l.de
      AND so.order_date_kpi < (l.ate + interval '1 month')
      AND so.customer_user_id IS NOT NULL
    GROUP BY 1, 2
  ), titulos_sc AS (
    SELECT map.user_id AS mapeado,
           date_trunc('month', r.data_emissao::timestamp)::date AS m,
           r.valor_documento AS v
    FROM public.fin_contas_receber r
    CROSS JOIN limites l
    LEFT JOIN public.omie_customer_account_map map
      ON map.account = 'colacor_sc' AND map.omie_codigo_cliente = r.omie_codigo_cliente
    WHERE r.company = 'colacor_sc'
      AND r.status_titulo IS DISTINCT FROM 'CANCELADO'
      AND r.ausente_omie_desde IS NULL
      AND r.data_emissao >= l.de
      AND r.data_emissao < (l.ate + interval '1 month')
  ), receita_sc AS (
    SELECT coalesce(c.canonical_user_id, t.mapeado) AS u, t.m, sum(t.v) AS v
    FROM titulos_sc t
    LEFT JOIN canon c ON c.alias_user_id = t.mapeado
    WHERE t.mapeado IS NOT NULL
    GROUP BY 1, 2
  ), por_cliente_mes AS (
    SELECT mm.b, mm.rel, mm.u,
           coalesce(rp.v, 0) AS vp,
           coalesce(rs.v, 0) AS vs
    FROM membro_mes mm
    LEFT JOIN receita_pedidos rp ON rp.u = mm.u AND rp.m = mm.m
    LEFT JOIN receita_sc rs ON rs.u = mm.u AND rs.m = mm.m
  )
  SELECT pcm.b,
         pcm.rel,
         count(*)::integer,
         (count(*) FILTER (WHERE pcm.vp + pcm.vs > 0))::integer,
         sum(pcm.vp),
         sum(pcm.vs),
         round(sum(pcm.vp) / count(*), 2),
         round(sum(pcm.vs) / count(*), 2),
         (SELECT count(*)::integer FROM membros m2 WHERE m2.b = pcm.b),
         (SELECT count(*)::integer FROM membros m3 JOIN assinantes s ON s.u = m3.u WHERE m3.b = pcm.b),
         (SELECT count(*)::integer FROM membros m4 WHERE m4.b = pcm.b AND m4.tardio),
         (SELECT coalesce(sum(t2.v), 0) FROM titulos_sc t2 WHERE t2.mapeado IS NULL),
         (SELECT count(*)::integer FROM elegiveis e2 WHERE e2.b = pcm.b),
         (SELECT hz2.h FROM horizonte hz2),
         (SELECT count(*)::integer FROM colisoes)
  FROM por_cliente_mes pcm
  GROUP BY pcm.b, pcm.rel
  ORDER BY pcm.b, pcm.rel;
END;
$fn$;

REVOKE ALL ON FUNCTION public.prime_painel_piloto() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prime_painel_piloto() FROM anon;
GRANT EXECUTE ON FUNCTION public.prime_painel_piloto() TO authenticated;

-- ── Pós-condição: migration que não pegou não termina em silêncio ──
DO $pos$
BEGIN
  IF to_regclass('public.prime_piloto_coorte') IS NULL THEN
    RAISE EXCEPTION 'POS FALHOU: prime_piloto_coorte ausente';
  END IF;
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.prime_piloto_coorte'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: prime_piloto_coorte sem RLS';
  END IF;
  -- As 3 policies desta migration, pelo NOME e pelo comando (contagem pura aprovaria predicado trocado).
  IF (SELECT count(*) FROM pg_catalog.pg_policies
       WHERE schemaname = 'public' AND tablename = 'prime_piloto_coorte'
         AND (policyname, cmd) IN (('prime_piloto_coorte_staff_select', 'SELECT'),
                                   ('prime_piloto_coorte_staff_insert', 'INSERT'),
                                   ('prime_piloto_coorte_staff_delete', 'DELETE'))) <> 3 THEN
    RAISE EXCEPTION 'POS FALHOU: policies da coorte ausentes ou com comando trocado';
  END IF;
  -- Policy PERMISSIVA fora das 3 esperadas amplia acesso (OR); restritiva extra só aperta e é aceita.
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_policies
              WHERE schemaname = 'public' AND tablename = 'prime_piloto_coorte'
                AND permissive = 'PERMISSIVE'
                AND policyname NOT IN ('prime_piloto_coorte_staff_select', 'prime_piloto_coorte_staff_insert',
                                       'prime_piloto_coorte_staff_delete')) THEN
    RAISE EXCEPTION 'POS FALHOU: policy permissiva inesperada na coorte (amplia quem lê/grava/apaga)';
  END IF;
  IF has_table_privilege('anon', 'public.prime_piloto_coorte', 'SELECT')
     OR has_table_privilege('anon', 'public.prime_piloto_coorte', 'INSERT')
     OR has_table_privilege('authenticated', 'public.prime_piloto_coorte', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.prime_piloto_coorte', 'TRUNCATE') THEN
    RAISE EXCEPTION 'POS FALHOU: coorte legível/gravável por anon, ou atualizável/truncável por authenticated';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger
                  WHERE tgrelid = 'public.prime_piloto_coorte'::regclass
                    AND tgname = 'trg_prime_piloto_coorte_canonico' AND NOT tgisinternal) THEN
    RAISE EXCEPTION 'POS FALHOU: trigger de canônico da coorte ausente (alias entraria nos 2 braços)';
  END IF;
  IF to_regprocedure('public.prime_painel_piloto()') IS NULL
     OR NOT (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.prime_painel_piloto()')) THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() ausente ou não SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', 'public.prime_painel_piloto()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() executável por anon';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.prime_painel_piloto()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() sem EXECUTE para authenticated (a tela do staff quebraria)';
  END IF;
END
$pos$;
