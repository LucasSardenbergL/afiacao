# Rescan do scanner Lovable Security — lote 11 (2026-12-24)

Continuação do [lote 10](scanner-lovable-rescan-lote10.md). Scan das 22:49Z, já com o lote 10 no ar: **29 achados** (2 críticos, 27 avisos). Primeiro lido inteiro pelo agente do Lovable, com arquivo citado, em vez de prints.

## Corrigido

Três funções aceitavam qualquer funcionário e nenhuma tela as chama. Humano agora só master, pela decisão do founder no lote 10 para as sincronizações sem tela; o cron segue passando.

| Achado | Função | Alcance real |
|---|---|---|
| Histórico de custo regravável (crítico) | `cmc-snapshot-backfill` | O valor vem sempre do Omie; quem chama escolhe conta e data. O CMC alimenta contribuição, CMV e PCP |
| Vínculo de fornecedor (crítico) | `reposicao-depara-sayerlack-auto` | O vínculo sai do catálogo, com gabarito; quem chama só antecipa o cron |
| Análise das ligações em lote | `sinais-batch` | Processa ligações de todos e gasta IA; nenhuma transcrição nos últimos 30 dias |

Prova: as 3 entraram em `_shared/gate-master_test.ts`, que exercita o handler de cada edge (as 3 sabotagens ficam vermelhas). `sinais-batch` ganhou marcador de versão e sonda; `disparo_test.ts` prende que o cron sem corpo segue o fluxo normal.

## Real, com data

Para 26/12, com Codex: cancelar de novo sobrescreve autor e motivo (`cancelar_pedido_sugerido`), e o financeiro pode mudar a data de criação de grupo e vínculo (`carimba_autoria` não prende `created_at`). **Feito em 2026-12-25, sem o Codex:** [seg-historico-forjavel-cancelamento-created-at.md](seg-historico-forjavel-cancelamento-created-at.md).

**Revisão por Fable no lugar do Codex (2026-12-25, decisão do founder):** revisor adversarial em contexto separado, conferindo em produção. Nenhum P0/P1. P2 e P3 em [scanner-lovable-revisao-fable-lotes-8-a-11.md](scanner-lovable-revisao-fable-lotes-8-a-11.md).

Quando a telefonia voltar (última ligação em 09/06/2026): 4 avisos de `call_log`, gravado pelo navegador.

## Sem mudança

- **Nome de tabela na mensagem de erro** (5): mesma classe aceita no lote 10. RLS controla o dado.
- **Contas bancárias inativas** (6) e **pedidos removidos**: previstos, aceitos no lote 10 em tabelas vizinhas.
- **Cobertura para qualquer funcionário:** decisão do founder no lote 10 (só para a equipe).
- **`omie-sonda-recebimento`:** já é só master desde o lote 10.
- **`kb_documents`:** já corrigido; a policy exige `created_by = auth.uid()` na inserção e na edição.
- **Nota de outro armazém, busca na URL, execução registrada pelo próprio usuário, campo extra em item de OS:** risco baixo, sem efeito em dinheiro nem dado novo a quem já é da equipe.

## Painel

Por ordem do founder, 19 aceitos com motivo: os 17 de "Sem mudança" que não são correção e os 2 já corrigidos (`omie-sonda-recebimento`, `kb_documents`). Ficaram 10 ativos: os 3 deste lote (saem no próximo scan), 3 para 26/12 e 4 da telefonia.

## Produção (2026-12-24)

PR #4822 mergeado às 23:52Z. As 3 edges publicadas pela sessão (18 arquivos conferidos por sha256, sem edição do agente) e em `CONFERE` no ledger às 23:57Z: `reposicao-depara-sayerlack-auto` pelo relé OPTIONS (tentativa #2132), `cmc-snapshot-backfill` e `sinais-batch` pela sonda (#2133). Sem migration e sem Publish.

`pendencias:pacote` lendo o ledger deixa de fora edge `NUNCA_ATESTADA`: recém-instrumentada precisa ser nomeada no comando.
