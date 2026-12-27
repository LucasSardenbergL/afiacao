-- Saúde do agente de pedido por WhatsApp: a fila anda, por que não leu, quanto gastou de cota — SÓ LEITURA.
--
-- Rodar:
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/consultas/agente-pedido-saude.sql
-- e conferir a última linha SAUDE-FIM (marcador positivo: sem ela, a consulta não terminou).
-- Janela: sete dias. Denominador zero → proporção NULA, nunca 0% nem 100%.
\pset null '(nulo)'

SELECT CASE WHEN c.ativo THEN 'ligado' ELSE 'DESLIGADO' END AS agente, c.modo, c.ligado_em, c.desligado_em
  FROM (SELECT 1) u LEFT JOIN public.agente_pedido_config c ON true;

-- Mensagem de cliente que a triagem ainda não viu, e entrada esperando leitura além do aviso da sentinela
SELECT (SELECT count(*) FROM private.agente_pedido_mensagem_pendente) AS mensagens_sem_destino,
       count(*) FILTER (WHERE estado IN ('coletando', 'processando')) AS entradas_esperando,
       count(*) FILTER (WHERE estado IN ('coletando', 'processando')
                          AND rodada_desde < now() - make_interval(mins => COALESCE((SELECT sentinela_min FROM public.agente_pedido_config), 15),
                                                                   secs => COALESCE((SELECT silencio_inicial_seg FROM public.agente_pedido_config), 180)))
         AS entradas_paradas
  FROM public.agente_pedido_entrada;

-- Entradas dos últimos sete dias, por dia e resultado
SELECT (criada_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia, COALESCE(resultado, 'sem resultado ainda') AS resultado, count(*) AS entradas
  FROM public.agente_pedido_entrada WHERE criada_em >= now() - interval '7 days'
 GROUP BY 1, 2 ORDER BY 1, 2;

-- Por que não leu (inclui a releitura que falhou e manteve o resultado anterior)
SELECT motivo, resultado, count(*) AS entradas,
       round(100.0 * count(*) / NULLIF((SELECT count(*) FROM public.agente_pedido_entrada WHERE criada_em >= now() - interval '7 days'), 0), 1) AS pct_das_entradas
  FROM public.agente_pedido_entrada WHERE criada_em >= now() - interval '7 days' AND motivo IS NOT NULL
 GROUP BY 1, 2 ORDER BY 3 DESC, 1;

-- Tempo entre a primeira mensagem e a última leitura gravada (a releitura alonga: é teto, não a espera típica)
SELECT 'leituras' AS medida, count(*) AS lidas,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM processada_em - primeira_mensagem_em) / 60) AS mediana_min,
       percentile_cont(0.95) WITHIN GROUP (ORDER BY extract(epoch FROM processada_em - primeira_mensagem_em) / 60) AS p95_min
  FROM public.agente_pedido_entrada WHERE criada_em >= now() - interval '7 days' AND processada_em IS NOT NULL
   AND versao >= 1 AND motivo IS NULL;  -- desistência e releitura que falhou também carimbam processada_em, e não são leitura

-- Cota de IA do agente: usado na última hora e nas últimas 24 h contra o limite
SELECT l.funcao, l.limite_hora, count(e.id) FILTER (WHERE e.criado_em >= now() - interval '1 hour') AS usado_hora,
       l.limite_dia, count(e.id) AS usado_24h
  FROM public.ia_uso_limite l
  LEFT JOIN public.ia_uso_evento_sistema e ON e.funcao = l.funcao AND e.criado_em >= now() - interval '24 hours'
 WHERE l.funcao LIKE 'agente-pedido-%'
 GROUP BY l.funcao, l.limite_hora, l.limite_dia ORDER BY 1;

SELECT 'SAUDE-FIM' AS fim;
