-- Sombra do agente de pedido por WhatsApp: o relatório semanal (spec §8) — SÓ LEITURA.
--
-- Rodar:
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/consultas/agente-pedido-sombra.sql
-- e conferir a última linha SOMBRA-FIM (marcador positivo: sem ela, a consulta não terminou).
--
-- Período: do dia em que o agente foi ligado pela primeira vez até três dias antes da última sincronização COMPLETA de
-- pedidos das DUAS contas (fin_sync_log), e não de hoje: a janela do pedido vai até D+2, e pedido digitado que ainda não
-- chegou do Omie esconderia um faltou e inflaria o acerto. Sem essa prova, ou nunca ligado → acerto NULO, nunca 0% nem
-- 100%. A sincronização relê os últimos 5 dias: parada por mais que isso deixa buraco que este corte não vê.
-- Cada proporção sai com numerador e denominador. Quem decide passar à F2a é o founder, lendo os números.
--
-- Vieses declarados: só entra telefone com cliente resolvido; pedido digitado no mesmo dia ANTES da mensagem pareia; o
-- intervalo de Wilson é por linha, e as linhas vêm agrupadas por entrada (leia junto o acerto por entrada).
\pset null '(nulo)'

WITH ligado AS (
  SELECT (min(em) FILTER (WHERE ativo) AT TIME ZONE 'America/Sao_Paulo')::date AS desde,
         (now() AT TIME ZONE 'America/Sao_Paulo')::date AS hoje
    FROM public.agente_pedido_config_historico
), cobertura AS (  -- o último dia INTEIRO já importado nas duas contas é a véspera da sincronização mais atrasada
  SELECT CASE WHEN count(x.dia) = 2 THEN min(x.dia) END AS dia
    FROM (SELECT c.conta, max((f.started_at AT TIME ZONE 'America/Sao_Paulo')::date) AS dia
            FROM unnest(ARRAY['oben', 'colacor']) AS c(conta)
            LEFT JOIN public.fin_sync_log f
                   ON f.action = 'sync_pedidos' AND c.conta = ANY (f.companies) AND f.status = 'complete'
                  AND f.results ->> 'complete' = 'true' AND f.results ->> 'totalFailed' = '0'
           GROUP BY c.conta) x
), periodo AS (
  SELECT l.desde, l.hoje, c.dia - 3 AS ate, c.dia AS sincronizado FROM ligado l CROSS JOIN cobertura c
), pedido AS MATERIALIZED (
  SELECT v.* FROM periodo p JOIN public.agente_pedido_sombra_pedido v ON v.dia BETWEEN p.desde AND p.hoje
), entrada AS (  -- toda entrada fechada, com o dia e o cliente canônico; medida = dentro do período
  SELECT e.id, e.resultado, e.motivo, (e.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia,
         COALESCE(a.canonical_user_id, e.cliente_user_id) AS cli,
         COALESCE((e.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date <= p.ate, false) AS medida,
         -- releitura que falhou não é leitura: essa entrada está no acerto, como não lida
         e.resultado = 'nao_pedido' AND COALESCE(e.motivo, 'midia_parcial') = 'midia_parcial' AS lida_nao_pedido
    FROM public.agente_pedido_entrada e
    JOIN periodo p ON (e.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN p.desde AND p.hoje
    LEFT JOIN public.customer_canonical_alias a ON a.alias_user_id = e.cliente_user_id AND a.status = 'active'
   WHERE e.estado = 'fechada'
), todas AS MATERIALIZED (
  SELECT s.* FROM periodo p CROSS JOIN LATERAL public.agente_pedido_sombra_linhas(p.desde, p.hoje) s WHERE p.desde <= p.hoje
), linhas AS (
  SELECT s.* FROM todas s JOIN entrada e ON e.id = s.entrada_id WHERE e.medida
), t AS (
  SELECT count(*) FILTER (WHERE veredito IS NOT NULL AND veredito <> 'servico_nao_medido') AS n,
         count(*) FILTER (WHERE veredito = 'certo') AS certo,
         count(*) FILTER (WHERE veredito = 'empresa_errada') AS empresa_errada,
         count(*) FILTER (WHERE veredito IN ('certo', 'quantidade_diferente', 'empresa_errada')) AS casadas
    FROM linhas
), por_entrada AS (
  SELECT count(*) AS n, count(*) FILTER (WHERE tudo_certo) AS certas
    FROM (SELECT entrada_id, bool_and(veredito = 'certo') AS tudo_certo FROM linhas
           WHERE situacao = 'pareado' AND veredito <> 'servico_nao_medido' GROUP BY entrada_id) x
), fora AS (  -- o que ficou fora do denominador, com os pedidos e os clientes
  SELECT s.situacao, count(DISTINCT s.entrada_id) AS entradas, count(DISTINCT s.cliente_canonico) AS clientes,
         count(DISTINCT p.pedido_id) AS pedidos
    FROM linhas s JOIN entrada e ON e.id = s.entrada_id
    LEFT JOIN pedido p
           ON p.cliente_canonico = s.cliente_canonico AND p.dia BETWEEN e.dia AND e.dia + 2
   GROUP BY s.situacao
), pareada AS (  -- também as posteriores ao corte: a entrada de amanhã pode ser a dona do pedido
  SELECT DISTINCT e.cli, e.dia FROM todas s JOIN entrada e ON e.id = s.entrada_id WHERE s.situacao = 'pareado'
), nao_pedido AS (
  SELECT e.cli IS NOT NULL AS com_cliente,
         EXISTS (SELECT 1 FROM pedido p
                  WHERE p.cliente_canonico = e.cli AND p.dia BETWEEN e.dia AND e.dia + 2
                    AND NOT EXISTS (SELECT 1 FROM pareada x WHERE x.cli = e.cli AND p.dia BETWEEN x.dia AND x.dia + 2)) AS perdido
    FROM entrada e WHERE e.medida AND e.lida_nao_pedido
), semanas AS (
  SELECT CASE WHEN desde IS NULL THEN 0 ELSE (hoje - desde) / 7 END AS n FROM periodo
), r (ordem, medida, numerador, denominador, valor) AS (
  SELECT 1, 'periodo', NULL::bigint, NULL::bigint, CASE WHEN desde IS NULL THEN 'agente nunca ligado'
                   WHEN sincronizado IS NULL THEN 'sem sincronizacao completa de pedidos nas duas contas: nada a medir'
                   WHEN desde > ate THEN 'cedo demais: ligado em ' || desde || ', pedidos completos so ate ' || sincronizado - 1
                   ELSE desde || ' a ' || ate END FROM periodo
  UNION ALL SELECT 2, 'acerto por linha', certo, n, round(100.0 * certo / NULLIF(n, 0), 1) || '%' FROM t
  UNION ALL SELECT 3, 'acerto por linha, Wilson 95%', certo, n,
    round((100 * ((certo::numeric / n + 1.9208 / n) - 1.96 * sqrt(certo::numeric / n * (1 - certo::numeric / n) / n + 0.9604 / (n::numeric * n)))
           / (1 + 3.8416 / n))::numeric, 1) || '% a ' ||
    round((100 * ((certo::numeric / n + 1.9208 / n) + 1.96 * sqrt(certo::numeric / n * (1 - certo::numeric / n) / n + 0.9604 / (n::numeric * n)))
           / (1 + 3.8416 / n))::numeric, 1) || '%'
    FROM (SELECT certo, NULLIF(n, 0) AS n FROM t) w
  UNION ALL SELECT 4, 'acerto por entrada', certas, n, round(100.0 * certas / NULLIF(n, 0), 1) || '%' FROM por_entrada
  UNION ALL SELECT 5, 'erro de empresa', empresa_errada, casadas, round(100.0 * empresa_errada / NULLIF(casadas, 0), 1) || '%' FROM t
  UNION ALL SELECT 6, 'veredito: ' || veredito, count(*), (SELECT n FROM t), NULL FROM linhas
             WHERE veredito IS NOT NULL AND veredito <> 'servico_nao_medido' GROUP BY veredito
  UNION ALL SELECT 7, 'linha do agente com pendencia: ' || pendencia, count(*), NULL, NULL FROM linhas WHERE pendencia IS NOT NULL GROUP BY pendencia
  UNION ALL SELECT 8, 'servico_nao_medido (fora da conta)', count(*) FILTER (WHERE veredito = 'servico_nao_medido'), NULL, NULL FROM linhas
  UNION ALL SELECT 9, 'entradas: ' || situacao, entradas, (SELECT count(DISTINCT entrada_id) FROM linhas),
                   clientes || ' clientes, ' || pedidos || ' pedidos' FROM fora
  UNION ALL SELECT 10, 'entradas fora do universo: ' || CASE WHEN motivo = 'agente_desligado' THEN motivo ELSE resultado END, count(*), NULL, NULL
             FROM entrada WHERE medida AND (motivo = 'agente_desligado' OR resultado = 'antiga' OR lida_nao_pedido) GROUP BY 2
  UNION ALL SELECT 11, 'pedido perdido (nao_pedido com pedido na janela)', count(*) FILTER (WHERE perdido), count(*) FILTER (WHERE com_cliente),
                   count(*) FILTER (WHERE NOT com_cliente) || ' nao_pedido sem cliente, sem como medir' FROM nao_pedido
  UNION ALL SELECT 12, 'limiar: 300 linhas e 85% de acerto', certo, n,
                   'atingido: ' || CASE WHEN n >= 300 AND certo >= 0.85 * n THEN 'sim' ELSE 'nao' END ||
                   '; semanas de Sombra: ' || (SELECT n FROM semanas) || ' de 6' FROM t
)
SELECT medida, numerador, denominador, valor FROM r ORDER BY ordem, medida COLLATE "C";

SELECT 'SOMBRA-FIM' AS fim;
