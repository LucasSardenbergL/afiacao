-- ============================================================================================
-- SENSOR — o assinante abre o extrato Prime (/prime)? COM denominador. Read-only.
--
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/sensor-prime-extrato.sql
--
-- Pergunta: dos assinantes que PODIAM abrir o extrato (assinatura ativa ou suspensa, cliente aprovado),
-- quantos abriram, em quantos dias? É a régua da fase seguinte do programa (painel do piloto, extrato
-- por WhatsApp) — docs/historico/fase-sem-sinal.md. Spec: docs/superpowers/specs/2026-07-09-prime-colacor-design.md.
--
-- Fonte: public.analytics_outbox, evento `navegacao.rota_servida` com props.rota = '/prime' (gravado pelo
-- PageViewTracker, 1 linha por titular × rota × dia). Contagens são USUÁRIOS e USUÁRIO-DIAS, nunca cliques.
-- ⚠️ Retenção curta (~7 dias após drenar, `purgar_em`): fora da janela não há dado — ausente ≠ não abriu.
--    Rode dentro da janela e guarde o resultado no PR/histórico se precisar de série.
-- ⚠️ Sob a lente "Ver como" o front não grava: inspeção do staff não infla o numerador.
-- ⚠️ Staff que abre /prime (visão do cliente) aparece em `abriu_sem_ser_assinante` — não conta como adoção.
-- ============================================================================================

-- 0) JANELA observada no ledger para /prime. Sem linha → o resto é ausência de dado, não "zero uso".
SELECT 'janela' AS secao,
       min((o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date) AS desde,
       max((o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date) AS ate,
       count(*) AS linhas
FROM public.analytics_outbox o
WHERE o.evento = 'navegacao.rota_servida';

-- 1) DENOMINADOR × NUMERADOR.
WITH assinantes AS (
  SELECT DISTINCT a.customer_user_id AS user_id
  FROM public.prime_assinaturas a
  JOIN public.profiles p ON p.user_id = a.customer_user_id AND p.is_approved
  WHERE a.status IN ('ativa', 'suspensa')
), aberturas AS (
  SELECT o.user_id, (o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia
  FROM public.analytics_outbox o
  WHERE o.evento = 'navegacao.rota_servida'
    AND o.props->>'rota' = '/prime'
    AND o.user_id IS NOT NULL
)
SELECT 'adocao' AS secao,
       (SELECT count(*) FROM assinantes) AS assinantes_que_podiam,
       count(DISTINCT ab.user_id) FILTER (WHERE ab.user_id IN (SELECT user_id FROM assinantes)) AS assinantes_que_abriram,
       count(DISTINCT (ab.user_id, ab.dia)) FILTER (WHERE ab.user_id IN (SELECT user_id FROM assinantes)) AS assinante_dias,
       count(DISTINCT ab.user_id) FILTER (WHERE ab.user_id NOT IN (SELECT user_id FROM assinantes)) AS abriu_sem_ser_assinante
FROM aberturas ab;
