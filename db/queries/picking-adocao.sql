-- Sensor B2 — adoção do picking v2 por COORTE semanal (spec 2026-12-13 §3 B2). SÓ LEITURA.
-- Gêmeo do cálculo da tela: src/lib/picking/adocao-coorte.ts (mesma definição — mude os dois juntos).
--
-- Rodar: ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/queries/picking-adocao.sql
--
-- Coorte    = tarefas com evento `criada` na semana (seg–dom, America/Sao_Paulo).
-- Desfecho  = ≥1 evento `concluir` com para_status = 'separado' (tarefas DISTINTAS; reabertura apaga
--             `separado_em`, então a coluna não serve).
-- À parte   = sem concluir: ausentes ≥2× (servidor recusa), bloqueadas por dado, e admitidas fora do
--             corte de 30 dias (incluido_em > 30 d antes da criação). Ficam fora do denominador.
-- Taxa      = concluidas / denominador; denominador 0 → NULL (ausência de medida, não 0%).
-- Cobertura da coleta é medida à parte (acoes_execucoes, `picking_fila.sincronizar_<conta>`).
WITH criadas AS (
  SELECT e.account, e.tarefa_id, min(e.criado_em) AS criado_em
    FROM public.picking_eventos e
   WHERE e.tipo = 'criada'
     AND e.criado_em >= now() - interval '8 weeks'
   GROUP BY 1, 2
), concluidas AS (
  SELECT DISTINCT e.tarefa_id
    FROM public.picking_eventos e
   WHERE e.tipo = 'concluir' AND e.para_status = 'separado'
), classe AS (
  SELECT c.account,
         date_trunc('week', c.criado_em AT TIME ZONE 'America/Sao_Paulo')::date AS semana,
         CASE
           WHEN k.tarefa_id IS NOT NULL                                   THEN 'concluida'
           WHEN t.id IS NULL                                              THEN 'sem_estado'
           WHEN t.incluido_em < c.criado_em - interval '30 days'          THEN 'fora_do_corte'
           WHEN t.ausente_rodadas >= 2                                    THEN 'ausente_bloqueada'
           WHEN t.status = 'bloqueado_dado'                               THEN 'bloqueada_dado'
           ELSE 'pendente'
         END AS classe
    FROM criadas c
    LEFT JOIN concluidas k ON k.tarefa_id = c.tarefa_id
    LEFT JOIN public.picking_tarefas t ON t.id = c.tarefa_id
)
SELECT account,
       semana,
       count(*)                                                        AS admitidas,
       count(*) FILTER (WHERE classe = 'concluida')                    AS concluidas,
       count(*) FILTER (WHERE classe IN ('concluida', 'pendente'))     AS denominador,
       round(count(*) FILTER (WHERE classe = 'concluida')::numeric
             / nullif(count(*) FILTER (WHERE classe IN ('concluida', 'pendente')), 0), 4) AS taxa,
       count(*) FILTER (WHERE classe = 'ausente_bloqueada')            AS ausentes_bloqueadas,
       count(*) FILTER (WHERE classe = 'bloqueada_dado')               AS bloqueadas_dado,
       count(*) FILTER (WHERE classe = 'fora_do_corte')                AS fora_do_corte,
       count(*) FILTER (WHERE classe = 'sem_estado')                   AS sem_estado
  FROM classe
 GROUP BY 1, 2
 ORDER BY 1, 2 DESC;
