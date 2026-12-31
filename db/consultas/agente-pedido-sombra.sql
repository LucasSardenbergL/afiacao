-- Sombra do agente de pedido por WhatsApp: o relatório semanal (spec §8) — SÓ LEITURA.
--
-- Rodar:
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/consultas/agente-pedido-sombra.sql
-- e conferir a última linha SOMBRA-FIM (marcador positivo: sem ela, a consulta não terminou).
--
-- Período: do dia em que o agente foi ligado pela primeira vez até três dias antes do primeiro dia SEM PROVA de que os
-- pedidos chegaram do Omie nas DUAS contas, e não de hoje: a janela do pedido vai até D+2, e pedido que ainda não chegou
-- esconderia um faltou e inflaria o acerto. Sem essa prova, ou nunca ligado → acerto NULO, nunca 0% nem 100%.
-- Um dia tem prova quando, entre um e cinco dias depois dele, houve ao menos DUAS sincronizações do cron (que relê os
-- últimos 5 dias; são 12 por dia), completas e sem pular pedido por falha, desconto ou quantidade ilegível, falta de código,
-- falta de item ou divergência (os três últimos, desde a edge omie-vendas-sync v1.83). Duas porque uma resposta vazia do Omie, sem código de erro, passa por completa: sozinha não prova. Não provam: carga com cursor e chamada de pessoa
-- (datas livres, que o log não guarda) e contador ausente. Os dias são contínuos: o período para no primeiro buraco.
-- CUSTO: buraco que ninguém conserta em 5 dias segura o período ali para sempre; carga posterior não o fecha. A linha
-- "primeiro dia sem prova" mostra onde parou (o normal é hoje ou ontem). Dos pulados, fin_sync_log.results guarda até 20 ids
-- por execução e motivo; de falha na gravação, só a contagem.
-- Não detecta: chamada manual com o segredo do cron e datas antigas, igual à do cron no log; item acrescentado no Omie depois da
-- importação e ainda não reconciliado; e pedido cujo cliente não existe no app (skippedNoClient), que só avisa.
-- Cada proporção sai com numerador e denominador. Quem decide passar à F2a é o founder, lendo os números.
--
-- Vieses declarados: só entra telefone com cliente resolvido; pedido digitado no mesmo dia ANTES da mensagem pareia; o
-- intervalo de Wilson é por linha, e as linhas vêm agrupadas por entrada (leia junto o acerto por entrada).
\pset null '(nulo)'

WITH ligado AS (
  SELECT (min(em) FILTER (WHERE ativo) AT TIME ZONE 'America/Sao_Paulo')::date AS desde,
         (now() AT TIME ZONE 'America/Sao_Paulo')::date AS hoje
    FROM public.agente_pedido_config_historico
), conta AS (
  SELECT unnest(ARRAY['oben', 'colacor']) AS conta
), sincronizacao AS MATERIALIZED (  -- só a rolante do cron, terminada; contador ausente não é zero
  SELECT c.conta, (f.started_at AT TIME ZONE 'America/Sao_Paulo')::date AS dia,
         f.results ->> 'totalFailed' IS DISTINCT FROM '0' AS falhou,
         (f.results ->> 'pedidosDescontoIlegivel' IS DISTINCT FROM '0' OR f.results ->> 'pedidosQuantidadeIlegivel' IS DISTINCT FROM '0') AS ilegivel,
         f.results ->> 'pedidosSemCodigo' IS DISTINCT FROM '0' AS sem_codigo,
         f.results ->> 'pedidosSemItem' IS DISTINCT FROM '0' AS sem_item,
         f.results ->> 'pedidosItemSemCodigo' IS DISTINCT FROM '0' AS item_sem_codigo,
         f.results ->> 'pedidosDivergentes' IS DISTINCT FROM '0' AS divergente,
         f.results ->> 'skippedNoClient' IS DISTINCT FROM '0' AS sem_cliente
    FROM ligado l CROSS JOIN conta c JOIN public.fin_sync_log f ON c.conta = ANY (f.companies)
   WHERE f.action = 'sync_pedidos' AND f.status = 'complete' AND f.results ->> 'complete' = 'true'
     AND f.triggered_by = 'cron' AND f.results ->> 'use_cursor' IS NULL
     AND (f.started_at AT TIME ZONE 'America/Sao_Paulo')::date >= l.desde
), sem_prova AS (  -- hoje nunca tem prova (o dia não acabou), então o mínimo existe sempre que o agente foi ligado
  SELECT d.conta, min(d.dia) AS dia
    FROM (SELECT c.conta, l.desde + g AS dia FROM ligado l CROSS JOIN conta c CROSS JOIN LATERAL generate_series(0, l.hoje - l.desde) g) d
   WHERE (SELECT count(*) FROM sincronizacao s WHERE NOT s.falhou AND NOT s.ilegivel AND NOT s.sem_codigo AND NOT s.sem_item
             AND NOT s.item_sem_codigo AND NOT s.divergente
             AND s.conta = d.conta AND s.dia BETWEEN d.dia + 1 AND d.dia + 5) < 2
   GROUP BY d.conta
), periodo AS (
  SELECT l.desde, l.hoje, c.dia - 3 AS ate, c.dia AS sem_prova FROM ligado l CROSS JOIN (SELECT min(dia) AS dia FROM sem_prova) c
), pedido AS MATERIALIZED (
  SELECT v.* FROM periodo p JOIN public.agente_pedido_sombra_pedido v ON v.dia BETWEEN p.desde AND p.hoje
), entrada AS (  -- toda entrada fechada, com o dia e o cliente canônico; medida = dentro do período
  SELECT e.id, e.resultado, e.motivo, (e.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia,
         COALESCE(a.canonical_user_id, e.cliente_user_id) AS cli,
         COALESCE((e.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date <= p.ate, false) AS medida
    FROM public.agente_pedido_entrada e
    JOIN periodo p ON (e.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN p.desde AND p.hoje
    LEFT JOIN public.customer_canonical_alias a ON a.alias_user_id = e.cliente_user_id AND a.status = 'active'
   WHERE e.estado = 'fechada'
), todas AS MATERIALIZED (
  SELECT s.* FROM periodo p CROSS JOIN LATERAL public.agente_pedido_sombra_linhas(p.desde, p.hoje) s WHERE p.desde <= p.hoje
), fora_do_universo AS (  -- a função decide o universo; perguntar a ela impede a entrada de sumir ou contar em dobro
  SELECT e.* FROM entrada e WHERE e.medida AND NOT EXISTS (SELECT 1 FROM todas s WHERE s.entrada_id = e.id)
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
    FROM fora_do_universo e WHERE e.resultado = 'nao_pedido' AND e.motivo IS DISTINCT FROM 'agente_desligado'
), semanas AS (
  SELECT CASE WHEN desde IS NULL THEN 0 ELSE (hoje - desde) / 7 END AS n FROM periodo
), r (ordem, medida, numerador, denominador, valor) AS (
  SELECT 1, 'periodo', NULL::bigint, NULL::bigint, CASE WHEN desde IS NULL THEN 'agente nunca ligado'
                   WHEN sem_prova = desde THEN 'nenhum dia com prova dos pedidos nas duas contas: nada a medir'
                   WHEN desde > ate THEN 'cedo demais: ligado em ' || desde || ', pedidos completos so ate ' || sem_prova - 1
                   ELSE desde || ' a ' || ate END FROM periodo
  UNION ALL SELECT 1, 'periodo: primeiro dia sem prova dos pedidos, ' || conta, NULL, NULL, dia::text FROM sem_prova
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
             FROM fora_do_universo GROUP BY 2
  UNION ALL SELECT 11, 'pedido perdido (nao_pedido com pedido na janela)', count(*) FILTER (WHERE perdido), count(*) FILTER (WHERE com_cliente),
                   count(*) FILTER (WHERE NOT com_cliente) || ' nao_pedido sem cliente, sem como medir' FROM nao_pedido
  UNION ALL SELECT 12, 'limiar: 300 linhas e 85% de acerto', certo, n,
                   'atingido: ' || CASE WHEN n >= 300 AND certo >= 0.85 * n THEN 'sim' ELSE 'nao' END ||
                   '; semanas de Sombra: ' || (SELECT n FROM semanas) || ' de 6' FROM t
  UNION ALL SELECT 13, 'sincronizacoes com pedido pulado ou sem o contador: ' || m.motivo, count(*) FILTER (WHERE m.pulou), count(*), m.efeito
             FROM sincronizacao CROSS JOIN LATERAL (VALUES ('falhou', falhou, 'segura o periodo'), ('ilegivel', ilegivel, 'segura o periodo'),
                    ('sem codigo de cliente ou de pedido', sem_codigo, 'segura o periodo'), ('sem item valido', sem_item, 'segura o periodo'),
                    ('item sem codigo de produto', item_sem_codigo, 'segura o periodo'), ('divergente', divergente, 'segura o periodo'),
                    ('sem cliente no app', sem_cliente, 'so avisa: pode esconder um faltou')) m (motivo, pulou, efeito) GROUP BY m.motivo, m.efeito
)
SELECT medida, numerador, denominador, valor FROM r ORDER BY ordem, medida COLLATE "C";

SELECT 'SOMBRA-FIM' AS fim;
