-- ============================================================================================
-- SENSOR — o assinante abre o extrato Prime (/prime)? COM denominador. Read-only.
--
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/sensor-prime-extrato.sql
--
-- Pergunta: dos assinantes VIGENTES na janela (cliente aprovado),
-- quantos abriram, em quantos dias? É a régua da fase seguinte do programa (painel do piloto, extrato
-- por WhatsApp) — docs/historico/fase-sem-sinal.md. Spec: docs/superpowers/specs/2026-07-09-prime-colacor-design.md.
--
-- Fonte: public.analytics_outbox, evento `navegacao.rota_servida` com props.rota = '/prime' (gravado pelo
-- PageViewTracker, 1 linha por titular × rota × dia). Contagens são USUÁRIOS e USUÁRIO-DIAS, nunca cliques.
-- ⚠️ Retenção curta (~7 dias após drenar, `purgar_em`): fora da janela não há dado — ausente ≠ não abriu.
--    Rode dentro da janela e guarde o resultado no PR/histórico se precisar de série.
-- ⚠️ Sob a lente "Ver como" o front não grava: inspeção do staff não infla o numerador.
-- ⚠️ Staff que abre /prime (visão do cliente) aparece em `abriu_fora_da_vigencia` — não conta como adoção.
-- ============================================================================================

-- 0) JANELA observada no ledger para /prime. Sem linha → o resto é ausência de dado, não "zero uso".
SELECT 'janela' AS secao,
       min((o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date) AS desde,
       max((o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date) AS ate,
       count(*) AS linhas
FROM public.analytics_outbox o
WHERE o.evento = 'navegacao.rota_servida';

-- 1) DENOMINADOR × NUMERADOR, cruzando a VIGÊNCIA no dia da abertura (não o status de hoje):
--    quem abriu antes de aderir, ou depois de sair, NÃO conta como adoção. O denominador é quem esteve
--    vigente em algum dia da janela observada. Sem linha nenhuma no ledger → 'sem_dado', nunca zeros.
--    ⚠️ O numerador é "a rota foi servida", não "o extrato foi lido": conta também a abertura em que a
--    leitura falhou. A pergunta é de ALCANCE (o assinante chega à tela?), e é isso que ela responde.
WITH janela AS (
  SELECT min((o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date) AS desde,
         max((o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date) AS ate
  FROM public.analytics_outbox o
  WHERE o.evento = 'navegacao.rota_servida'
), vigencias AS (
  SELECT a.customer_user_id AS user_id, a.data_inicio, a.data_fim
  FROM public.prime_assinaturas a
  JOIN public.profiles p ON p.user_id = a.customer_user_id AND p.is_approved
), aberturas AS (
  SELECT o.user_id, (o.ocorrido_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia
  FROM public.analytics_outbox o
  WHERE o.evento = 'navegacao.rota_servida'
    AND o.props->>'rota' = '/prime'
    AND o.user_id IS NOT NULL
), classificadas AS (
  SELECT ab.user_id, ab.dia,
         EXISTS (SELECT 1 FROM vigencias v
                 WHERE v.user_id = ab.user_id AND v.data_inicio <= ab.dia
                   AND (v.data_fim IS NULL OR ab.dia <= v.data_fim)) AS vigente_no_dia
  FROM aberturas ab
)
SELECT CASE WHEN j.desde IS NULL THEN 'sem_dado' ELSE 'adocao' END AS secao,
       j.desde, j.ate,
       (SELECT count(DISTINCT v.user_id) FROM vigencias v
         WHERE j.desde IS NOT NULL AND v.data_inicio <= j.ate
           AND (v.data_fim IS NULL OR v.data_fim >= j.desde)) AS assinantes_vigentes_na_janela,
       (SELECT count(DISTINCT c.user_id) FROM classificadas c WHERE c.vigente_no_dia) AS assinantes_que_abriram,
       (SELECT count(DISTINCT (c.user_id, c.dia)) FROM classificadas c WHERE c.vigente_no_dia) AS assinante_dias,
       (SELECT count(DISTINCT c.user_id) FROM classificadas c WHERE NOT c.vigente_no_dia) AS abriu_fora_da_vigencia
FROM janela j;
