# Leva 6 da revisão /sales: orçamentos e repetir pedido (2026-11-29)

Fecha os achados da revisão final do Fable (origin/main @ a3527dcff) em telas que as levas 1 a 5 não tocaram. Só front, sem migration e sem edge.

## Entregue
| Achado | Onde | Correção |
|---|---|---|
| **P1** Erro de leitura virava "Nenhum orçamento encontrado" + CTA "criar", e o vendedor recriava e duplicava | `SalesQuotes.tsx` | Mostra o erro explícito com `mensagemDoErroDaLista` (a causa vem do `cause` do `fetchAllPages`) e um botão "Tentar de novo". Um orçamento com item fora da forma degrada só o próprio card (`itensIlegiveis`), que não converte. |
| **P2-1** A conversão só invalidava `['sales-quotes']` | `SalesQuotes.tsx` | Também chama `invalidarCachesDoPedido`, que cobre lista, total, detalhe e descontos, no sucesso e no `[pedido_alterado]`. |
| **P2-2** A trava de conversão era por UM id | `SalesQuotes.tsx` | Usa um `Set` de ids em voo: o fim de A não reabilita B. |
| **P2-4** "Repetir pedido" transformava quantidade ilegível ou < 1 em 1 | `replicar-pedido.ts`, `UnifiedOrder.tsx` | A quantidade fracionária legível (0,5) é mantida. A ilegível fica fora do carrinho, vai para `quantidadeIlegivel` e é contada no toast (`resumoDaReplicacao`). |
| **P2-5** A lista de orçamentos não paginava | `SalesQuotes.tsx` | `fetchAllPages` com ordem estável `created_at, id`. Volume medido via psql-ro: 1 orçamento aberto e pico de 68 pedidos/dia. O risco era teórico, mas a correção custa pouco. |

## Fora desta leva
- `/sales/print` (P2-3 payload e invoke, e P2-5 nas leituras do dia) ficou com a sessão-irmã "Leva /sales/print: fuso SP e payload calado", que já tinha o arquivo em voo. Combinado para não colidir.

## Prova
- TDD: os testes ficaram vermelhos antes das correções. Os testes estão em `SalesQuotes.leituras.test.tsx` e `replicar-pedido.test.ts`.
- Falsificação: a correção foi commitada e depois sabotada camada por camada (9 sabotagens), com um controle verde na mesma invocação. Cada sabotagem deixou os testes vermelhos.

## Lição
- Um `queryFn` que lê o jsonb com um parser que **lança** troca "1 linha ruim" por "lista vazia" quando a tela só testa `!data?.length`. Leia por linha, com degradação local, e a tela trata `isError` antes do vazio.
