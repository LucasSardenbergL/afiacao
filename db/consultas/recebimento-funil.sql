-- Funil do recebimento de NF-e (Recebimento Fase 0 · PR 0.5) — SÓ LEITURA.
--
-- Pergunta que a Fase 1 exige respondida com denominador (docs/historico/fase-sem-sinal.md): a
-- conferência/efetivação NO APP está sendo usada? Em 2026-12-13: 0 de 111 — tudo efetivado fora.
--
-- Rodar:
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/consultas/recebimento-funil.sql
-- e conferir a última linha FUNIL-FIM (marcador positivo: sem ela, a consulta não terminou).
--
-- Fontes (todas DURÁVEIS no domínio — o analytics_outbox purga em 7 dias e não serve de série):
--   nfe_recebimentos            → importadas, conferidas (conferido_at), efetivadas (status)
--   nfe_efetivacao_tentativas   → QUEM efetivou: o botão do app escreve os passos
--                                 alterar_recebimento/alterar_etapa/concluir_recebimento; o
--                                 `reconciliado` (botão, Omie já recebido) e o `reconciliado_auto`
--                                 (omie-nfe-reconcile) são recebimento FEITO NO OMIE, fora do app.
--   acoes_execucoes             → a sync (slug recebimento.sincronizar_omie): cron × botão.
--   nfe_importacao_falhas       → NF-es estacionadas (tentativas ≥ 3) que a sync não importa mais.
--
-- Janela: por mês de importação (created_at, fuso SP), últimos 6 meses.

\echo '== funil por mês de importação e empresa =='
WITH nfe AS (
  SELECT
    r.id,
    w.code AS empresa,
    date_trunc('month', r.created_at AT TIME ZONE 'America/Sao_Paulo')::date AS mes,
    r.status,
    r.conferido_at IS NOT NULL AS conferida_no_app,
    EXISTS (
      SELECT 1 FROM public.nfe_efetivacao_tentativas t
      WHERE t.nfe_recebimento_id = r.id
        AND t.sucesso
        AND t.operacao IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento')
    ) AS escrita_pelo_app
  FROM public.nfe_recebimentos r
  JOIN public.warehouses w ON w.id = r.warehouse_id
  WHERE r.created_at >= date_trunc('month', now() AT TIME ZONE 'America/Sao_Paulo') - interval '5 months'
)
SELECT
  mes,
  empresa,
  count(*) FILTER (WHERE status <> 'descartado')                              AS importadas,
  count(*) FILTER (WHERE status = 'descartado')                               AS descartadas,
  count(*) FILTER (WHERE conferida_no_app)                                    AS conferidas_no_app,
  count(*) FILTER (WHERE status = 'efetivado' AND escrita_pelo_app)           AS efetivadas_pelo_app,
  count(*) FILTER (WHERE status = 'efetivado' AND NOT escrita_pelo_app)       AS efetivadas_fora_do_app,
  count(*) FILTER (WHERE status IN ('pendente', 'em_conferencia', 'conferido', 'divergente', 'falha_efetivacao'))
                                                                              AS abertas
FROM nfe
GROUP BY ROLLUP (mes, empresa)
ORDER BY mes NULLS LAST, empresa NULLS LAST;

\echo '== sync (acoes_execucoes): últimos 7 dias, origem × status =='
SELECT origem, status, count(*) AS execucoes, max(iniciado_em) AS ultima
FROM public.acoes_execucoes
WHERE acao = 'recebimento.sincronizar_omie'
  AND iniciado_em >= now() - interval '7 days'
GROUP BY origem, status
ORDER BY origem, status;

\echo '== NF-es estacionadas em nfe_importacao_falhas (tentativas >= 3) =='
SELECT w.code AS empresa, f.origem, f.sqlstate, left(f.erro, 120) AS erro, f.tentativas, f.ultima_em
FROM public.nfe_importacao_falhas f
LEFT JOIN public.warehouses w ON w.id = f.warehouse_id
WHERE f.tentativas >= 3
ORDER BY f.ultima_em DESC
LIMIT 50;

SELECT 'FUNIL-FIM' AS marcador;
