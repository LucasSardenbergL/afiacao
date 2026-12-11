-- ============================================================================================
-- Prime Colacor — PR-5: painel do piloto (spec docs/superpowers/specs/2026-07-09-prime-colacor-design.md §6/§7).
--
-- Pergunta de vida-ou-morte do programa (spec §1.7): o assinante passa a comprar MAIS do grupo do que
-- um grupo controle pareado que não recebeu a oferta? Esta migration dá ao staff:
--   1. `prime_piloto_controle` — quem é o grupo controle (escolhido à mão, pareado por cidade/segmento/
--      ticket — spec §6). Configuração de staff, não ledger de dinheiro: entra e sai livremente.
--   2. `prime_painel_piloto()` — receita por grupo × mês, de 6 meses ANTES do início do piloto até o mês
--      corrente (SP). A base pré-piloto é o que torna o delta comparável.
--
-- Fontes da receita (todas por cliente CANÔNICO — `customer_canonical_alias` ativo resolve o alias fiscal):
--   • pedidos de VENDA Oben/Colacor: `sales_orders` no universo canônico (status fora de
--     cancelado/rascunho/pendente/orcamento, `deleted_at IS NULL`), mês de `order_date_kpi`, `total`;
--   • serviços Colacor SC (afiação): `fin_contas_receber` company='colacor_sc', título não cancelado e
--     presente no Omie, mês de `data_emissao`, `valor_documento`, cliente via `omie_customer_account_map`.
--     A Colacor SC não está no `sales_orders`; o financeiro já a traz (579/580 títulos de 12m casam com um
--     cliente do app, psql-ro 2026-12-10) — isso substitui o "PR-4 sync colacor_sc" para a MEDIÇÃO.
--
-- Honestidade (money-path): é RECEITA, não margem — o nome das colunas diz isso. Cliente do grupo sem
-- venda no mês entra com 0 de propósito: os dois syncs cobrem a conta inteira, então ausência de pedido
-- É ausência de compra (≠ dado faltante). Assinante que cancelou SEGUE no grupo (intenção de tratar —
-- tirar o churn inflaria o resultado). Quem está no controle e virou assinante sai do controle (conta
-- como assinante) e é contado em `controle_contaminado`. Sem assinatura nenhuma → zero linhas (o piloto
-- não começou; a tela diz isso, não mostra um painel de zeros).
-- ⚠️ Se a mensalidade do Prime for faturada pela Colacor SC, ela entra na receita de serviços do
-- assinante — a tela mostra as duas fontes separadas para isso ficar visível.
-- ============================================================================================

CREATE TABLE IF NOT EXISTS public.prime_piloto_controle (
  customer_user_id uuid PRIMARY KEY,
  motivo text,
  incluido_por uuid NOT NULL DEFAULT auth.uid(),
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.prime_piloto_controle ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.prime_piloto_controle FROM anon;
REVOKE UPDATE ON TABLE public.prime_piloto_controle FROM authenticated;

DROP POLICY IF EXISTS prime_piloto_controle_staff_select ON public.prime_piloto_controle;
CREATE POLICY prime_piloto_controle_staff_select ON public.prime_piloto_controle FOR SELECT
  USING ((SELECT public.has_role(auth.uid(), 'employee'::app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::app_role)));
-- INSERT: staff, e o autor é quem está logado (não forja `incluido_por`).
DROP POLICY IF EXISTS prime_piloto_controle_staff_insert ON public.prime_piloto_controle;
CREATE POLICY prime_piloto_controle_staff_insert ON public.prime_piloto_controle FOR INSERT
  WITH CHECK (((SELECT public.has_role(auth.uid(), 'employee'::app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::app_role)))
              AND incluido_por = auth.uid());
DROP POLICY IF EXISTS prime_piloto_controle_staff_delete ON public.prime_piloto_controle;
CREATE POLICY prime_piloto_controle_staff_delete ON public.prime_piloto_controle FOR DELETE
  USING ((SELECT public.has_role(auth.uid(), 'employee'::app_role)) OR (SELECT public.has_role(auth.uid(), 'master'::app_role)));
-- Sem UPDATE (nem grant, nem policy): trocar o motivo = tirar e incluir de novo, e o autor fica certo.

CREATE OR REPLACE FUNCTION public.prime_painel_piloto()
RETURNS TABLE (
  grupo text,
  competencia date,
  inicio_piloto date,
  clientes integer,
  clientes_com_receita integer,
  receita_pedidos numeric,
  receita_servicos_sc numeric,
  receita_total numeric,
  receita_media_por_cliente numeric,
  controle_contaminado integer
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
  WITH janela AS (
    SELECT (date_trunc('month', i.d) - interval '6 months')::date AS de,
           date_trunc('month', (now() AT TIME ZONE 'America/Sao_Paulo'))::date AS ate,
           i.d AS inicio_d
    FROM (SELECT min(a.data_inicio) AS d FROM public.prime_assinaturas a) i
    WHERE i.d IS NOT NULL
  ), meses AS (
    SELECT generate_series(j.de, j.ate, interval '1 month')::date AS m FROM janela j
  ), canon AS (
    SELECT ca.alias_user_id, ca.canonical_user_id
    FROM public.customer_canonical_alias ca
    WHERE ca.status = 'active'
  ), assinantes AS (
    SELECT DISTINCT coalesce(c.canonical_user_id, pa.customer_user_id) AS u
    FROM public.prime_assinaturas pa
    LEFT JOIN canon c ON c.alias_user_id = pa.customer_user_id
  ), controle_bruto AS (
    SELECT DISTINCT coalesce(c.canonical_user_id, pc.customer_user_id) AS u
    FROM public.prime_piloto_controle pc
    LEFT JOIN canon c ON c.alias_user_id = pc.customer_user_id
  ), membros AS (
    SELECT 'assinante'::text AS g, s.u FROM assinantes s
    UNION ALL
    SELECT 'controle'::text, cb.u FROM controle_bruto cb
    WHERE NOT EXISTS (SELECT 1 FROM assinantes s2 WHERE s2.u = cb.u)
  ), receita_pedidos AS (
    SELECT coalesce(c.canonical_user_id, so.customer_user_id) AS u,
           date_trunc('month', so.order_date_kpi)::date AS m,
           sum(so.total) AS v
    FROM public.sales_orders so
    CROSS JOIN janela j
    LEFT JOIN canon c ON c.alias_user_id = so.customer_user_id
    WHERE so.status NOT IN ('cancelado', 'rascunho', 'pendente', 'orcamento')
      AND so.deleted_at IS NULL
      AND so.order_date_kpi IS NOT NULL
      AND so.order_date_kpi >= j.de
      AND so.customer_user_id IS NOT NULL
    GROUP BY 1, 2
  ), receita_sc AS (
    SELECT coalesce(c.canonical_user_id, map.user_id) AS u,
           date_trunc('month', r.data_emissao)::date AS m,
           sum(r.valor_documento) AS v
    FROM public.fin_contas_receber r
    CROSS JOIN janela j
    JOIN public.omie_customer_account_map map
      ON map.account = 'colacor_sc' AND map.omie_codigo_cliente = r.omie_codigo_cliente
    LEFT JOIN canon c ON c.alias_user_id = map.user_id
    WHERE r.company = 'colacor_sc'
      AND r.status_titulo IS DISTINCT FROM 'CANCELADO'
      AND r.ausente_omie_desde IS NULL
      AND r.data_emissao >= j.de
      AND map.user_id IS NOT NULL
    GROUP BY 1, 2
  ), por_cliente_mes AS (
    SELECT mb.g, mb.u, ms.m,
           coalesce(rp.v, 0) AS vp,
           coalesce(rs.v, 0) AS vs
    FROM membros mb
    CROSS JOIN meses ms
    LEFT JOIN receita_pedidos rp ON rp.u = mb.u AND rp.m = ms.m
    LEFT JOIN receita_sc rs ON rs.u = mb.u AND rs.m = ms.m
  )
  SELECT pcm.g,
         pcm.m,
         (SELECT j.inicio_d FROM janela j),
         count(*)::integer,
         (count(*) FILTER (WHERE pcm.vp + pcm.vs > 0))::integer,
         sum(pcm.vp),
         sum(pcm.vs),
         sum(pcm.vp + pcm.vs),
         round(sum(pcm.vp + pcm.vs) / count(*), 2),
         (SELECT count(*)::integer FROM controle_bruto cb2
           WHERE EXISTS (SELECT 1 FROM assinantes s3 WHERE s3.u = cb2.u))
  FROM por_cliente_mes pcm
  GROUP BY pcm.g, pcm.m
  ORDER BY pcm.g, pcm.m;
END;
$fn$;

REVOKE ALL ON FUNCTION public.prime_painel_piloto() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.prime_painel_piloto() FROM anon;
GRANT EXECUTE ON FUNCTION public.prime_painel_piloto() TO authenticated;

-- ── Pós-condição: migration que não pegou não termina em silêncio ──
DO $pos$
BEGIN
  IF to_regclass('public.prime_piloto_controle') IS NULL THEN
    RAISE EXCEPTION 'POS FALHOU: prime_piloto_controle ausente';
  END IF;
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.prime_piloto_controle'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: prime_piloto_controle sem RLS';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_policies WHERE schemaname = 'public' AND tablename = 'prime_piloto_controle') <> 3 THEN
    RAISE EXCEPTION 'POS FALHOU: prime_piloto_controle sem as 3 policies (select/insert/delete)';
  END IF;
  IF has_table_privilege('anon', 'public.prime_piloto_controle', 'SELECT')
     OR has_table_privilege('authenticated', 'public.prime_piloto_controle', 'UPDATE') THEN
    RAISE EXCEPTION 'POS FALHOU: prime_piloto_controle legível por anon ou atualizável';
  END IF;
  IF to_regprocedure('public.prime_painel_piloto()') IS NULL THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() ausente';
  END IF;
  IF NOT (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.prime_painel_piloto()')) THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() não é SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', 'public.prime_painel_piloto()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() executável por anon';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.prime_painel_piloto()', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: prime_painel_piloto() sem EXECUTE para authenticated (a tela do staff quebraria)';
  END IF;
END
$pos$;
