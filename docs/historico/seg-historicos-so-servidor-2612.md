# Históricos gravados só pelo servidor (26/12/2026)

Fecha a pendência 4 de [seg-p2-revisao-retroativa-2512.md](seg-p2-revisao-retroativa-2512.md) ("125 tabelas"), recortada pelo que foi medido em produção.

## Triagem

191 tabelas aceitam UPDATE ou DELETE de algum logado; quase todas são tabela de trabalho, onde isso é o uso normal. 21 têm nome de histórico. Dessas:

| Grupo | Tabelas | Decisão |
|---|---|---|
| Só o servidor grava, equipe reescrevia, há dado | `sync_reprocess_log`, `sku_leadtime_history`, `health_score_history`, `priority_score_log`, `omie_webhook_events` | viram só-leitura para logado (`20261226220000`) |
| Uma tela ou RPC do logado atualiza | `acoes_execucoes`, `call_log`, `eventos_outlier`, `sending_quality_logs` | ficam |
| Só master altera | `carteira_membership_ledger`, `permission_change_log`, `gmail_webhook_log`, `des_trimestre_snapshot`, `promocao_negociacao_evento`, `fornecedor_email_polling_log` | ficam |
| Equipe altera, sem linha em produção | `tool_events`, `farmer_copilot_events` | ficam; rever quando houver uso |
| Nome parecido, mas é cadastro | `fin_eventos_*`, `fornecedor_cadeia_logistica`, `omie_condicao_pagamento_catalogo` | não é histórico |

`sync_reprocess_log` era o pior caso: guarda a prova durável dos disparos de compra e alimenta `_data_health_compute`.

## Prova

`db/test-seg-historicos-so-servidor.sh` (16 verificações, 120 casos por rodada, `C` e `pt_BR.UTF-8`). Leitura inalterada: a policy nova usa o mesmo predicado da antiga.
