-- Backfill dos 5 dias de maio/2026 que ficaram com 0 NF no espelho `venda_items_history` (OBEN).
-- Medição: docs/historico/fiscal-fase0-medicao.md §PR0.1 — 2026-05-11, 15, 18, 19 e 20 (61 NFs de
-- venda, ~R$ 73 mil no CR). Causa: o cron chama a edge com dias=3 e nunca revisitava dia perdido.
--
-- ⚠️ SÓ DEPOIS do deploy da `omie-sync-vendas-items` v1.4-janela-explicita-chaves-paginadas
-- (`bun run pendencias:deploy` sem ela na lista). A edge velha IGNORA data_inicial/data_final e cai
-- no default de 180 dias — o PASSO 2 acusa isso (sem `janela` no corpo).
--
-- Onde rodar: SQL Editor do Supabase (founder). Escreve em `venda_items_history` via a edge
-- (upsert idempotente por (nfe_chave_acesso, sku_codigo_omie); NF já gravada é pulada). Rodar de novo
-- não duplica nada.
--
-- Pré-conferência (2026-12-12, só leitura): o ListarNF de 11–20/05 devolve 116 NFs, 55 já no espelho e
-- 61 faltando (12+5+16+21+7 por dia), todas finNFe=1, nenhuma cancelada, e as 61 têm XML AUTORIZADO
-- no ObterNfe (nenhum "documento de inutilização"). O backfill não acrescenta documento inválido.

-- PASSO 1 — dispara o backfill e ESCREVE o PASSO 2. Copie inteira a célula devolvida.
WITH disparo AS (
  SELECT net.http_post(
           url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-sync-vendas-items',
           headers := jsonb_build_object('Content-Type','application/json',
             'x-cron-secret',(SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET' LIMIT 1)),
           body := jsonb_build_object('empresa','OBEN','data_inicial','2026-05-11','data_final','2026-05-20'),
           timeout_milliseconds := 60000) AS request_id  -- EXPLÍCITO: o default de 5s mata silencioso
)
SELECT format($f$
-- PASSO 2 — espere ~40s e rode ISTO. Esperado: status 200, ok=true, completo=true (já exige erros=0),
-- janela = {"inicio":"2026-05-11","fim":"2026-05-20","origem":"explicita"}, resumo com
-- nfes_processadas≈61 e nfes_fora_da_janela=0. completo=false → rode o PASSO 1 de novo (retoma pelas
-- chaves já gravadas). A conferência por fora (NFs por dia e valor contra o ListarNF) é da sessão Claude.
SELECT h.status_code,
       c->>'ok'        AS ok,
       c->>'completo'  AS completo,
       c->'janela'     AS janela,
       c->>'versao'    AS versao,
       c->'summary'->0 AS resumo,
       c->>'error'     AS erro
FROM net._http_response h, LATERAL (SELECT h.content::jsonb AS c) x
WHERE h.id = %s;
$f$, request_id) AS passo_2
FROM disparo;
