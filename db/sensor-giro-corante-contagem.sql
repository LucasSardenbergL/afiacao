-- ============================================================================================
-- SENSOR — uso da tela de contagem e recarga dos WP no balcão (/tintometrico/contagem), COM denominador.
-- Read-only.
--
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/sensor-giro-corante-contagem.sql
--
-- Pergunta (fase-sem-sinal.md): a Fase 2 do giro de corante só compra bem se a contagem acontecer. Por
-- semana: quantas contagens e recargas houve, de quantos WP, por quantas pessoas — e quantas pessoas
-- ABRIRAM a tela (o denominador). Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §5.3.
--
-- Fontes:
--  - NUMERADOR: public.tint_contagem / tint_contagem_item / tint_recarga (PR 2). São os próprios registros
--    do domínio, gravados server-side pelas RPCs SECURITY DEFINER: nenhum bloqueador de rastreador os
--    censura, e eles NÃO são purgados (série longa). `contado_em`/`registrada_em` = relógio do aparelho
--    (contagem offline vale pelo instante físico); `criado_em` = chegada no banco (a diferença mede a fila).
--  - DENOMINADOR: public.analytics_outbox, evento `navegacao.rota_servida`, chave '/tintometrico/contagem'
--    (1 linha por titular × dia UTC). ⚠️ Retenção curta (~7 dias após drenar): fora da janela, ausente ≠
--    não abriu. Rode dentro da janela e guarde o resultado no PR/histórico se precisar de série.
--  - Sob a lente "Ver como" o front não grava no ledger e a RPC grava com o auth.uid() REAL.
-- ⚠️ Se as tabelas do PR 2 não existirem (migration não aplicada), o script FALHA (ON_ERROR_STOP) — isso
-- é "não medido", nunca "zero uso".
-- ============================================================================================

-- 0) A tela existe para quem? Staff com papel (o universo que podia contar).
SELECT 'staff' AS secao,
       count(DISTINCT ur.user_id) FILTER (WHERE ur.role::text IN ('employee', 'master')) AS staff_total
FROM public.user_roles ur;

-- 1) NUMERADOR por semana (segunda-feira, fuso de São Paulo): contagens, WP contados, pessoas, e o atraso
--    da fila offline (criado_em − contado_em).
WITH c AS (
  SELECT date_trunc('week', tc.contado_em AT TIME ZONE 'America/Sao_Paulo')::date AS semana,
         tc.id, tc.contado_por, tc.criado_em - tc.contado_em AS atraso,
         (SELECT count(*) FROM public.tint_contagem_item ti WHERE ti.contagem_id = tc.id) AS wps
  FROM public.tint_contagem tc
  WHERE tc.empresa = 'OBEN'
)
SELECT 'contagens' AS secao, semana,
       count(*)                                   AS contagens,
       sum(wps)                                   AS wp_contados,
       count(DISTINCT contado_por)                AS pessoas,
       count(*) FILTER (WHERE atraso > interval '10 minutes') AS chegaram_pela_fila,
       max(atraso)                                AS maior_atraso
FROM c
GROUP BY semana
ORDER BY semana DESC
LIMIT 26;

SELECT 'recargas' AS secao,
       date_trunc('week', r.registrada_em AT TIME ZONE 'America/Sao_Paulo')::date AS semana,
       count(*)                       AS recargas,
       count(DISTINCT r.tint_corante_id) AS wps,
       count(DISTINCT r.registrada_por) AS pessoas,
       count(*) FILTER (WHERE r.criado_em - r.registrada_em > interval '10 minutes') AS chegaram_pela_fila
FROM public.tint_recarga r
WHERE r.empresa = 'OBEN'
GROUP BY 2
ORDER BY 2 DESC
LIMIT 26;

-- 2) Cobertura dos 14 WP: dias desde a última contagem de cada WP (a recomendação é contar a cada 14 dias;
--    > 35 dias o estimador marca `vencida`). `ultima_contagem` vazia = WP nunca contado.
SELECT 'cobertura' AS secao, c.wp_codigo,
       max(tc.contado_em) AS ultima_contagem,
       (now()::date - max(tc.contado_em)::date) AS dias
-- A lista dos WP repete a âncora QT de `tint_estoque_wp_catalogo` lendo as TABELAS: a função é DEFINER com
-- EXECUTE só para `authenticated`, e o psql-ro (claude_ro) recebe `permission denied` (medido em 2026-12-05).
FROM (SELECT DISTINCT tc.id AS tint_corante_id,
             substring(op.descricao FROM '^(WP[0-9]{2})\.3900QT') AS wp_codigo
        FROM public.tint_corantes tc
        JOIN public.tint_estoque_deposito d ON d.account = tc.account AND d.empresa = 'OBEN'
        JOIN public.omie_products op ON op.id = tc.omie_product_id
       WHERE op.descricao ~ '^WP[0-9]{2}\.3900QT') c
LEFT JOIN public.tint_contagem_item ti ON ti.tint_corante_id = c.tint_corante_id
LEFT JOIN public.tint_contagem tc ON tc.id = ti.contagem_id AND tc.empresa = 'OBEN'
GROUP BY c.wp_codigo
ORDER BY c.wp_codigo;

-- 3) DENOMINADOR na janela do ledger: quem ABRIU a tela, por dia, e quantos desses contaram/recarregaram
--    no mesmo dia (São Paulo). Janela vazia = sem dado (não "ninguém abriu").
WITH abriu AS (
  SELECT DISTINCT o.user_id, (o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia
  FROM public.analytics_outbox o
  WHERE o.evento = 'navegacao.rota_servida' AND o.props->>'rota' = '/tintometrico/contagem'
), usou AS (
  SELECT tc.contado_por AS user_id, (tc.contado_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia
  FROM public.tint_contagem tc
  UNION
  SELECT r.registrada_por, (r.registrada_em AT TIME ZONE 'America/Sao_Paulo')::date
  FROM public.tint_recarga r
)
SELECT 'denominador' AS secao, a.dia,
       count(DISTINCT a.user_id)                                   AS abriram,
       count(DISTINCT a.user_id) FILTER (WHERE u.user_id IS NOT NULL) AS abriram_e_registraram
FROM abriu a
LEFT JOIN usou u ON u.user_id = a.user_id AND u.dia = a.dia
GROUP BY a.dia
ORDER BY a.dia DESC;

SELECT 'fim' AS secao, 'sensor-giro-corante-contagem OK' AS marcador;
