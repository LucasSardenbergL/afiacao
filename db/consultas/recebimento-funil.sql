-- Funil do recebimento de NF-e (Recebimento Fase 0 · PR 0.5) — SÓ LEITURA.
--
-- Pergunta que a Fase 1 exige respondida com denominador (docs/historico/fase-sem-sinal.md): a
-- conferência/efetivação NO APP está sendo usada? Em 2026-12-13: 0 de 111 — tudo efetivado fora (111 contava 28
-- CT-es; sem eles, 0 conferidas de 83 NF-e em toda a história).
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
--
-- CT-e (modelo 57 nas posições 21–22 da chave) NÃO é recebimento de mercadoria: é frete, sem itens.
-- A sync o pula desde #2821 (2026-10), mas 28 CT-es antigos ficaram em nfe_recebimentos (26
-- `efetivado`, 2 `descartado`) e 3 em nfe_importacao_falhas — contá-los inflava o denominador com
-- notas que nunca poderiam ser conferidas no app. Saem do funil e das estacionadas; a contagem do
-- que saiu fica visível na 1ª seção (ausente ≠ zero: o recorte é declarado, não silencioso).

\echo '== CT-e (frete) fora do funil: linhas legadas, por tabela =='
SELECT 'nfe_recebimentos' AS tabela, count(*) AS ctes
FROM public.nfe_recebimentos WHERE substr(chave_acesso, 21, 2) = '57'
UNION ALL
SELECT 'nfe_importacao_falhas', count(*)
FROM public.nfe_importacao_falhas WHERE substr(chave_acesso, 21, 2) = '57';

\echo '== funil por mês de importação e empresa =='
WITH nfe AS (
  SELECT
    r.id,
    w.code AS empresa,
    date_trunc('month', r.created_at AT TIME ZONE 'America/Sao_Paulo')::date AS mes,
    r.status,
    r.conferido_at IS NOT NULL AS conferida_no_app,
    EXISTS (
      SELECT 1 FROM public.nfe_efetivacao_tentativas a
      WHERE a.nfe_recebimento_id = r.id AND a.operacao = 'divergencia_aceita'
    ) AS aceita_com_divergencia,
    EXISTS (
      SELECT 1 FROM public.nfe_efetivacao_tentativas t
      WHERE t.nfe_recebimento_id = r.id
        AND t.sucesso IS TRUE   -- a linha de INTENÇÃO (PR 1.4) tem sucesso NULL: não conta como escrita
        AND t.operacao IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento')
    ) AS escrita_pelo_app
  FROM public.nfe_recebimentos r
  JOIN public.warehouses w ON w.id = r.warehouse_id
  WHERE r.created_at >= date_trunc('month', now() AT TIME ZONE 'America/Sao_Paulo') - interval '5 months'
    AND substr(r.chave_acesso, 21, 2) IS DISTINCT FROM '57'   -- CT-e é frete (ver cabeçalho)
)
SELECT
  mes,
  empresa,
  count(*) FILTER (WHERE status <> 'descartado')                              AS importadas,
  count(*) FILTER (WHERE status = 'descartado')                               AS descartadas,
  count(*) FILTER (WHERE conferida_no_app)                                    AS conferidas_no_app,
  count(*) FILTER (WHERE status = 'efetivado' AND escrita_pelo_app AND NOT aceita_com_divergencia)           AS efetivadas_pelo_app,
  count(*) FILTER (WHERE status = 'efetivado' AND NOT escrita_pelo_app AND NOT aceita_com_divergencia)       AS efetivadas_fora_do_app,
  -- Fora das duas colunas acima: master aceitou o Omie diferente do pedido (não é confirmação que bateu).
  count(*) FILTER (WHERE aceita_com_divergencia)                              AS aceitas_com_divergencia,
  count(*) FILTER (WHERE status IN ('pendente', 'em_conferencia', 'conferido', 'divergencia', 'falha_efetivacao', 'efetivacao_parcial'))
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
  AND substr(f.chave_acesso, 21, 2) <> '57'   -- CT-e: a sync o pula de propósito (ver cabeçalho)
ORDER BY f.ultima_em DESC
LIMIT 50;

SELECT 'FUNIL-FIM' AS marcador;
