-- ============================================================================================
-- SENSOR — uso do RECIBO POR CONTA (2.2, nasce com a virada do B4b), COM denominador. Read-only.
--
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -F'|' -tA -f db/sensor-recibo-por-conta.sql
--
-- Pergunta: depois da virada, quem está mandando pedido pelo recibo (vendedor real, não só o founder), quantas
-- tentativas por conta terminam CONFIRMADAS × divergentes × presas, e quanto do envio do app ainda sai pelo legado?
--
-- Fonte: as tabelas DURÁVEIS do recibo (pedido_rascunho, pedido_recibo_conta, pedido_recibo_despacho) — não o
-- analytics_outbox, que purga em ~7 dias. A jornada de tela (abriu → 1º item → envio) é do funil irmão
-- db/sensor-novo-pedido-funil.sql, que liga a jornada ao rascunho_id (B4a).
-- ⚠️ Taxa sem denominador sai NULL (nunca 0 nem 100%). Ausente ≠ zero.
-- ⚠️ QUANDO MEDIR (secao=veredito): só com ≥1 rascunho de vendedor que NÃO é master. Só o founder testando =
--    SEM_DADO_DE_USO, não sinal de fase (docs/historico/fase-sem-sinal.md). Na base de 2026-12-07 o Novo Pedido do
--    app tinha 1 pedido web_staff em 60 dias: o denominador pode ficar pequeno por semanas — é dado, não falha.
-- ============================================================================================

-- 0) Estado da virada (lido do corpo; o claude_ro não executa a flag) + janela observada.
SELECT 'virada' AS secao,
       CASE WHEN p.prosrc LIKE '%B4B_LIGADA%' THEN 'ligada'
            WHEN p.prosrc LIKE '%B4B_DESLIGADA%' THEN 'desligada_rollback'
            WHEN p.prosrc ~ 'SELECT\s+false' THEN 'desligada_pre_virada'
            ELSE 'corpo_desconhecido' END AS flag,
       (SELECT coalesce(min(criado_em)::text, 'sem dado') FROM public.pedido_rascunho) AS primeiro_rascunho,
       (SELECT coalesce(max(criado_em)::text, 'sem dado') FROM public.pedido_rascunho) AS ultimo_rascunho
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'private' AND p.proname = 'recibo_por_conta_habilitado';

-- 1) DENOMINADOR: rascunhos por papel do vendedor e estado. master = founder/teste.
WITH papel AS (SELECT user_id, CASE WHEN bool_or(role::text = 'master') THEN 'master' ELSE min(role::text) END AS role
               FROM public.user_roles GROUP BY user_id)
SELECT 'denominador' AS secao, coalesce(pa.role, 'sem_role') AS role, r.estado,
       count(DISTINCT r.vendedor_id) AS vendedores, count(*) AS rascunhos,
       count(DISTINCT r.titular_user_id) AS clientes
FROM public.pedido_rascunho r LEFT JOIN papel pa ON pa.user_id = r.vendedor_id
GROUP BY 2, 3 ORDER BY 2, 3;

-- 2) DESFECHO por conta: tentativas por estado e % sobre as tentativas da conta (NULL sem denominador).
--    confirmada = valor do ERP bateu com o enviado; divergente/cancelado_no_erp = o recibo segurou o que o ERP mudou;
--    aberta/despachada há > 1h = presa (o vendedor viu "conferir no Omie").
SELECT 'desfecho' AS secao, t.account, t.estado, count(*) AS tentativas,
       round(100.0 * count(*) / nullif(sum(count(*)) OVER (PARTITION BY t.account), 0), 1) AS pct_da_conta,
       count(*) FILTER (WHERE t.estado IN ('aberta', 'despachada') AND t.atualizado_em < now() - interval '1 hour') AS presas_1h
FROM public.pedido_recibo_conta t
GROUP BY t.account, t.estado ORDER BY t.account, t.estado;

-- 3) DESPACHOS (cada chamada externa): concluídos × em voo, por desfecho.
SELECT 'despacho' AS secao, coalesce(d.desfecho, CASE WHEN d.concluido_em IS NULL THEN 'em_voo' ELSE 'sem_desfecho' END) AS desfecho,
       count(*) AS despachos,
       count(*) FILTER (WHERE d.concluido_em IS NULL AND d.despachado_em < now() - interval '1 hour') AS em_voo_1h,
       round((percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM d.concluido_em - d.despachado_em)))::numeric, 1) AS p50_seg
FROM public.pedido_recibo_despacho d
GROUP BY 2 ORDER BY 2;

-- 4) RESÍDUO LEGADO desde o 1º rascunho: PV do app de STAFF (web_staff e ligação, origem.ts) cujo checkout NÃO é
--    rascunho = saiu pelo legado (bundle antigo que o SW ainda serve, orçamento, programado). Denominador = todo PV de
--    staff do app na janela. Sem rascunho ainda, a janela não existe: tudo NULL (ausente ≠ zero).
WITH ini AS (SELECT min(criado_em) AS t0 FROM public.pedido_rascunho),
pv AS (
  SELECT r.id AS rascunho
  FROM public.sales_orders so CROSS JOIN ini
  LEFT JOIN public.pedido_rascunho r ON r.id = so.checkout_id
  WHERE so.origem IN ('web_staff', 'ligacao_sainte', 'ligacao_entrante') AND so.created_at >= ini.t0
)
SELECT 'residuo_legado' AS secao,
       CASE WHEN ini.t0 IS NULL THEN 'sem janela (nenhum rascunho)' ELSE ini.t0::text END AS desde,
       CASE WHEN ini.t0 IS NULL THEN NULL ELSE (SELECT count(*) FROM pv) END AS pv_app_staff,
       CASE WHEN ini.t0 IS NULL THEN NULL ELSE (SELECT count(*) FROM pv WHERE rascunho IS NOT NULL) END AS pelo_recibo,
       CASE WHEN ini.t0 IS NULL THEN NULL ELSE (SELECT count(*) FROM pv WHERE rascunho IS NULL) END AS pelo_legado,
       (SELECT round(100.0 * count(*) FILTER (WHERE rascunho IS NOT NULL) / nullif(count(*), 0), 1) FROM pv) AS pct_recibo
FROM ini;

-- 5) VEREDITO "quando medir": a resposta é desta query, não de um recado.
WITH papel AS (SELECT user_id, CASE WHEN bool_or(role::text = 'master') THEN 'master' ELSE min(role::text) END AS role
               FROM public.user_roles GROUP BY user_id),
real AS (
  SELECT count(DISTINCT r.vendedor_id) AS vendedores, count(*) AS rascunhos
  FROM public.pedido_rascunho r LEFT JOIN papel pa ON pa.user_id = r.vendedor_id
  WHERE coalesce(pa.role, 'sem_role') <> 'master'
), conf AS (
  SELECT count(*) FILTER (WHERE t.estado = 'confirmada') AS confirmadas, count(*) AS tentativas
  FROM public.pedido_recibo_conta t
  JOIN public.pedido_rascunho r ON r.id = t.rascunho_id
  LEFT JOIN papel pa ON pa.user_id = r.vendedor_id
  WHERE coalesce(pa.role, 'sem_role') <> 'master'
)
SELECT 'veredito' AS secao,
       CASE WHEN real.rascunhos = 0 THEN 'SEM_DADO_DE_USO' ELSE 'MEDIR' END AS veredito,
       real.vendedores AS vendedores_reais, real.rascunhos AS rascunhos_reais,
       conf.confirmadas, conf.tentativas,
       round(100.0 * conf.confirmadas / nullif(conf.tentativas, 0), 1) AS pct_confirmadas
FROM real, conf;

SELECT 'FIM_SENSOR_RECIBO_OK';
