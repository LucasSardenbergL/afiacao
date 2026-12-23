# Recebimento — PR D: escrita no Omie ligada para uma NF do armazém OB (piloto)

**Data:** 2026-12-23 · **Edge:** `omie-nfe-recebimento` `v2.9-escrita-ob-piloto` · **Sem migration · sem Publish.**
**Estado:** PR em draft. Nada deployado. A escrita só liga com o deploy desta versão.

## O que mudou

- `ARMAZENS_COM_ESCRITA = ["OB"]` em `regras.ts`. Os demais armazéns continuam em `escrita_desligada`.
- Trava do piloto: `NFS_COM_ESCRITA`, por `nfe_recebimentos.id`, só com a NF 000098588 (decisão do Lucas, 23/12). As outras NFs do OB
  respondem `escrita_desligada`, sem escrever no Omie. `null` tira a trava; `[]` fecha para todas.
- Testes: a lista de produção é exatamente `["OB"]`; sem injeção, o OB faz os dois ajustes e um só Concluir, e o CC não
  escreve. Dois testes novos do desligamento: entre os ajustes e o Concluir (não conclui) e depois do Concluir (a
  confirmação por consulta continua). O teste de "desligada com intenção anterior" passou a injetar `[]`; os asserts são os mesmos.
- Falsificação, com controle verde antes e depois: lista vazia (2 vermelhos), lista com CC (2), gate removido (15); trava por NF trocada por `null` (2), ignorada (2), `ou` trocado por `e` (vários), ignorada em retomada (1).

## Por que a trava por NF

Sem ela, a lista de armazéns valeria para o OB inteiro: `RecebimentoConferencia.tsx` chama `acao: "efetivar"` ao finalizar uma
conferência sem divergência. **Toda** NF do OB finalizada no app seria ajustada no Omie, e o piloto
dependeria de ninguém finalizar outra. Tirar a trava traz isso de volta. Medido em 2026-12-23 (`psql-ro`): nenhuma NF do OB em `conferido`, uma em
`falha_efetivacao` (929476, sem itens: a edge recusa) e 6 pendentes, das quais 3 passam no gate de conversão.

## Mergear pode ligar a escrita

Quando o Publish fica retido por edge pendente, o vigia do Mac deploya a edge sozinho
(`scripts/lovable-vigia-edges.sh`). O merge deste PR deixa a v2.9 pendente, então o ok do merge tem de valer como ok do
deploy. Para separar os dois, criar antes do merge `~/.local/state/afiacao/lovable-vigia/sem-deploy-edge`: ele para o
deploy automático de **todas** as edges até ser apagado.

## Pré-requisitos e estado (2026-12-23)

| Pré-requisito | Estado | Evidência |
|---|---|---|
| P0.1 conferência congelada | fechado | #4687; `finalizar_conferencia` em prod com md5 `e5a9c0fa…`, o do diário 1.7; guardas habilitadas |
| P0.2/P0.8 ninguém mexe na NF no Omie durante a efetivação | código fechado, resto é processo | #4689: reconsulta antes de cada escrita e recusa se mudou. Entre a consulta e o envio sobra uma janela curta |
| P0.5 piloto só no OB | este PR | CC sem medição: segue desligado |
| P0.7 cadastro antes do Concluir | fechado com outro contrato | #4689, decisão do Lucas em 19/12: uma rodada de `ConsultarProduto` por chamada |
| P1-C época numerada | fechado | #4728; `uq_nfe_concluir_intencao` deu lugar a índices por época e por execução, ambos em prod |
| P1-D/P1.7 confirmação durável | fechado, nunca exercido com NF real | #4749; crons com 286 e 287 ciclos ok em 24 h; 0 linhas em `nfe_confirmacao` |
| P1.8 trégua coordenada | fechado | #4728; medição de 21/12: a trava do Omie é por parâmetro idêntico |
| P1.9 classificação da resposta | fechado | #4689 |
| P1.10 conversão revalidada | fechado | #4689 e `registrar_intencao_escrita_nfe` |
| Nome do campo de local | fechado | medição de 19/12: `itensAjustes.codigo_local_estoque` |
| Gate de armazém na edge | fechado | #4710; `recebimento_pode_nfe` sem EXECUTE para `anon` |
| NF sem estado terminal | fechado | #4744; tabela do aceite em prod, 0 aceites |
| NF cancelada ou com leitura incompleta | fechado | #4764; edge v2.8 atestada por sonda |
| `sandbox_exec*` forjar o ledger | fechado | sem INSERT, UPDATE nem DELETE no ledger, na NF e nos itens (`has_table_privilege`) |
| `verify_jwt = false` declarado | fechado | `supabase/config.toml` |
| Corante de NF aceita ou cancelada | fechado | migrations dos #4744 e #4764 |
| Política WP (spec do aceite, §7) | não bloqueia o D; **bloqueia ligar a política WP** | `tint_politica_wp_config`: 0 de 14 ativas |
| 2ª opinião (este PR, #4744, #4764) | fechado | Fable no lugar do Codex, por decisão do Lucas em 23/12; o Codex recusou por cota (até 26/12 18:50) |

**Nunca exercido com dado real:** as três escritas pelo app, a confirmação pelo cron, o aceite de divergência e a
resolução do PostgREST entre as assinaturas de 11 e 12 parâmetros do aceite.

## Revisão Fable (2026-12-23): aprovado com ressalvas, sem P0

Dois revisores independentes, só leitura. Nenhum achou caminho para dois Concluir na mesma NF, Concluir com leitura velha
ou de outra NF, nem aceite ou encerramento sem prova do Omie ou por quem não é master.

**P1, corrigido no runbook:** a NF é armada **antes** do envio. `confirmacao_intencao_id` e o estado `aguardando` ficam
iguais se o Omie recusar o Concluir. O sinal é o resultado de `concluir_recebimento` no ledger.
Também corrigidos lá: ajuste único com a NF já na etapa 40, botão de conferir só na aba Buscar, desligamento lento.

**P1, corrigido no código:** trava por NF. Entrou depois e teve revisão própria do Fable: aprovada, sem P0 nem
P1. O teste da trava em retomada, que ele apontou como falta, foi acrescentado.

**P2 em aberto, sem efeito em dinheiro:**

- NF ajustada, não armada, e cancelada pelo fornecedor: a lista segue dizendo "use Reprocessar", embora o clique abra o
  diálogo de encerramento.
- Execução que morre entre a leitura e o rastro não interrompe os 60 min de `nfe_leitura_omie_desde`.
- O diagnóstico zera esses 60 min e a tela não avisa.
- "Já recebida no Omie?" não aparece na lista principal para NF parcial ou em falha.

**Só dado real fecha:** o juiz do banco exige 9 campos por item, e nunca viu uma NF recebida de verdade. Se o Omie omitir
um, nenhuma confirmação fecha sozinha. Vai ao pré-voo do piloto.

## Runbook

O passo a passo do piloto, o critério de parada e o desligamento estão no corpo do PR.
