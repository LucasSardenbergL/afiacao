-- Sensor da Fase 3 da Central de Telefonia ("Histórico útil") — leitura COM denominador.
--     ~/.config/afiacao/psql-ro -tA -F'|' -f db/sensor-telefonia-historico.sql
-- Plano: docs/superpowers/plans/2026-12-12-telefonia-fase-3-historico-util.md
--
-- A Fase 3 foi aberta sem o sinal do portão (0 ligações em 14 dias em 2026-12-12). Portão da Fase 4:
--   (a) ≥10 ligações em 14 dias no call_log (o SERVIDOR — cano que nenhum bloqueador censura), e
--   (b) ≥1 titular com telefonia.historico_servido na mesma janela (o histórico é usado, não só a ligação).
-- Ausente ≠ zero: janela sem nenhum dado sai "sem dado", nunca "0 = reprovado".
--
-- Saída (uma linha por seção):
--   portao|<ligacoes_14d>|<vendedoras_que_ligaram>|<dias_com_ligacao>|<titulares_historico>|<veredito>
--   ledger|<evento>|<titulares>|<eventos>
--   FIM_SENSOR_TELEFONIA_OK

WITH lig AS (
  SELECT count(*)                                   AS ligacoes,
         count(DISTINCT farmer_id)                  AS vendedoras,
         count(DISTINCT (started_at AT TIME ZONE 'America/Sao_Paulo')::date) AS dias
    FROM public.call_log
   WHERE started_at > now() - interval '14 days'
),
hist AS (
  SELECT count(DISTINCT user_id) AS titulares
    FROM public.analytics_outbox
   WHERE evento = 'telefonia.historico_servido'
     AND ocorrido_em > now() - interval '14 days'
)
SELECT 'portao', lig.ligacoes, lig.vendedoras, lig.dias, hist.titulares,
       CASE
         WHEN lig.ligacoes = 0 AND hist.titulares = 0 THEN 'sem dado'
         WHEN lig.ligacoes >= 10 AND hist.titulares >= 1 THEN 'abre fase 4'
         ELSE 'segura'
       END
  FROM lig, hist;

SELECT 'ledger', e.evento, count(DISTINCT o.user_id), count(o.user_id)
  FROM (VALUES ('telefonia.historico_servido'), ('telefonia.cliente_associado'), ('telefonia.religar_clicado'),
               ('telefonia.prospect_cadastrado')) AS e(evento)
  LEFT JOIN public.analytics_outbox o
         ON o.evento = e.evento AND o.ocorrido_em > now() - interval '14 days'
 GROUP BY e.evento
 ORDER BY e.evento;

-- Fase 3.5 — denominador do "cadastrar prospect": oportunidades = soma de `elegiveis_prospect` das
-- leituras do histórico que trazem a prop (versão do front com o botão). Sem nenhuma leitura com a prop →
-- 'sem dado' (ausente ≠ zero: não é "ninguém teve número desconhecido").
--   prospect|<oportunidades | sem dado>|<cadastros>
SELECT 'prospect',
       coalesce((SELECT sum((o.props->>'elegiveis_prospect')::int)::text
                   FROM public.analytics_outbox o
                  WHERE o.evento = 'telefonia.historico_servido' AND o.props ? 'elegiveis_prospect'
                    AND o.ocorrido_em > now() - interval '14 days'), 'sem dado'),
       (SELECT count(*) FROM public.analytics_outbox o
         WHERE o.evento = 'telefonia.prospect_cadastrado' AND o.ocorrido_em > now() - interval '14 days');

SELECT 'FIM_SENSOR_TELEFONIA_OK';
