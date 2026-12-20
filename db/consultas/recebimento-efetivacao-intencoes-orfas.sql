-- Sensor do PR 1.4 (efetivação única): intenções de escrita no Omie sem resultado registrado.
-- Exige a migration db/2026-12-15-recebimento-efetivacao-ledger-intencao.sql aplicada.
-- Uso: ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -f db/consultas/recebimento-efetivacao-intencoes-orfas.sql

\echo '== efetivação: intenção sem resultado =='
-- Uma intenção (fase='intencao') sem nenhum resultado da MESMA execução e operação = o pedido saiu
-- (ou pode ter saído) para o Omie e o app não sabe o desfecho. A próxima efetivação reconcilia pela
-- consulta; aqui é o sensor de que isso está acontecendo. Esperado: 0 linhas (ou só as de < 2 min).
SELECT i.nfe_recebimento_id, i.operacao, i.execucao_id, i.versao, i.created_at
FROM public.nfe_efetivacao_tentativas i
WHERE i.fase = 'intencao'
  AND NOT EXISTS (
    SELECT 1 FROM public.nfe_efetivacao_tentativas r
    WHERE r.fase = 'resultado'
      AND r.nfe_recebimento_id = i.nfe_recebimento_id
      AND r.execucao_id IS NOT DISTINCT FROM i.execucao_id
      AND r.operacao = i.operacao
  )
ORDER BY i.created_at DESC
LIMIT 50;

SELECT 'ORFAS-FIM' AS marcador;
