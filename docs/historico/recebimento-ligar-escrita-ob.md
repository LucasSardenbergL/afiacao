# Recebimento — PR D: escrita no Omie ligada só para o armazém OB

**Data:** 2026-12-23 · **Edge:** `omie-nfe-recebimento` `v2.9-escrita-ob` · **Sem migration · sem Publish.**
**Estado:** PR em draft. Nada deployado. A escrita só liga com o deploy desta versão.

## O que mudou

- `ARMAZENS_COM_ESCRITA = ["OB"]` em `regras.ts`. Os demais armazéns continuam em `escrita_desligada`.
- Testes: a lista de produção é exatamente `["OB"]`; sem injeção, o OB faz os dois ajustes e um só Concluir, e o CC não
  escreve. Dois testes novos do desligamento: entre os ajustes e o Concluir (não conclui) e depois do Concluir (a
  confirmação por consulta continua). O teste de "desligada com intenção anterior" passou a injetar `[]`; os asserts são os mesmos.
- Falsificação, com controle verde antes e depois: lista vazia (2 vermelhos), lista com CC (2), gate removido (15).

## Não há trava por NF

A lista vale para o armazém inteiro, e `RecebimentoConferencia.tsx` chama `acao: "efetivar"` ao finalizar uma
conferência sem divergência. Depois do deploy, **toda** NF do OB finalizada no app é ajustada no Omie. O piloto de uma
NF só depende de ninguém finalizar outra. Medido em 2026-12-23 (`psql-ro`): nenhuma NF do OB em `conferido`, uma em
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
| Revisão do Codex (este PR, #4744, #4764) | **aberto** | sem cota até 26/12/2026 18:50; só o Lucas dispensa |

**Nunca exercido com dado real:** as três escritas pelo app, a confirmação pelo cron, o aceite de divergência e a
resolução do PostgREST entre as assinaturas de 11 e 12 parâmetros do aceite.

## Runbook

O passo a passo do piloto, o critério de parada e o desligamento estão no corpo do PR.
