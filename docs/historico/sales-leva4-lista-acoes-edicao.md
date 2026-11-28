# Revisão /sales — leva 4 (última): lista, ações, painel e edição (2026-11-28)

Achados da revisão Codex r3 + Fable (2026-11-25), leva 4: #37 #38 #39 #41 #42 #43 #44 #45 #46 #47 #49
#50 #51 #52. **Só front** (sem migration, sem edge). Precisa de **Publish**.

Na transcrição da revisão, os achados 33+ só aparecem como título + arquivos, sem a coluna de evidência.
A evidência foi re-derivada lendo a main de 2026-11-28. Nenhum dos 14 já estava resolvido.

## O que mudou

| # | Antes | Agora |
|---|---|---|
| 37 | A lista só carregava a página seguinte pelo IntersectionObserver. Todas as linhas lidas ficavam no DOM, cada uma com layout e pintura. | Botão "Carregar mais pedidos" no fim da lista (Tab, zoom, sem IO). `content-visibility:auto` na linha: fora da tela não gasta layout nem pintura, e o foco, o Ctrl+F e o leitor de tela continuam alcançando todas. **Sem virtualização**: ela brigaria com o roving tabindex, o j/k e o cabeçalho do dia grudado. |
| 38 | O editor esperava o catálogo paginado inteiro, além das formas, antes de abrir. | O catálogo carrega em segundo plano, guardado por `velha()` e com o estado próprio de "carregando". As formas continuam aguardadas, porque o salvar mantém a condição do pedido por elas. |
| 39 | Passar o mouse numa linha (prefetch) e abrir o painel liam o contato pela RPC operacional, que grava no ledger LGPD. O painel nem mostra o contato. | `fetchOrderDetail` não lê mais contato. `fetchContatoDoPedido` (key `order-contato`) só roda no clique de **imprimir**. O WhatsApp não usa contato. A falha lança, não fica em cache e vira aviso no toast. |
| 41 | O chip "Pedidos de …" pegava o nome da 1ª linha da tela, que na transição ainda era do cliente anterior. | `nomeDoClienteDoFiltro`: usa só uma linha deste `customer_user_id` e só fora da transição. Sem isso, mostra "um cliente". |
| 42 | "Limpar filtros" com uma digitação ainda no debounce (termo da URL já vazio) deixava a busca reaparecer 300 ms depois. | Contador `limpezas` → prop `limpeza` da toolbar, que zera o rascunho. |
| 43 | O preço aparecia como "12,5" e "R$ 12,50" colado não era lido. | O campo mostra os centavos ("12,50"; mais casas ficam como vieram). `lerPrecoPtBr` aceita só o prefixo "R$". Espaço no meio continua inválido. |
| 44 | Todo card tinha "Quantidade" e "Valor unitário" sem dizer o item, e a lixeira não tinha nome. | Nome por item, `<label htmlFor>`, erro ligado por `aria-describedby`, "Remover <item>". |
| 45 | No celular, o rodapé do painel (5 botões) transbordava, e os botões só de ícone não tinham nome. | `flex-wrap` (Imprimir ocupa a linha inteira no celular) e `aria-label` em Editar e Exceção de crédito. |
| 46 | Cada linha punha checkbox, nome e "⋯" no Tab: a ordem de tabulação crescia com a lista. | Roving tabindex também por dentro: só a linha ativa põe os controles dela no Tab. |
| 47 | Imprimir e WhatsApp faziam `window.open` depois dos `await`. Com o cache frio, o bloqueador barrava em silêncio. | `reservarJanela()` antes do 1º await, com "Preparando o pedido…". Se a janela for bloqueada, um toast explica e nada é lido. Recusa ou falha fecha a janela. O WhatsApp navega a janela com `opener = null`. |
| 49 | Salvar a edição voltava sempre para `/sales` crua, sem o filtro. | A lista manda `state.voltarPara` e o editor volta por `destinoDaVolta`, que só aceita `/sales` ou `/sales?…`. |
| 50 | "R$ 1.234,50" e "1.234,50" não achavam nada, porque a coluna `busca` guarda "1234,50". | `valorBrlDaBusca` normaliza o termo que é um valor. "1.234" sem "R$" é ambíguo e passa como veio. |
| 51 | "orcamento" aparecia cru, "Orcamento". O chip não dizia quais status do card ele junta. | Rótulo "Orçamento". `dicaDoChipStatus` (title do chip) usa as palavras do card e sai da mesma tabela do filtro (`statusDoFiltro`). |
| 52 | A linha dizia "12,5 itens" (soma das quantidades) e o painel "Itens (3)" (linhas). | A linha mostra "qtd. 12,5", e zero ou ilegível não aparece. O painel mostra "Itens (3 · qtd. 12,5)", com a qtd. só quando todas as linhas se leem. |

De passagem, no mesmo arquivo do #44: o selo da edição mostrava **"Oben" para Colacor SC** (fallback). Agora
usa `rotuloEmpresa`, e o status usa o rótulo do card.

## Validação

- Testes por achado em `salesOrders/__tests__/{leva4,useSalesOrders.acoes}.test.tsx`,
  `salesOrderEdit/__tests__/leva4.test.tsx`, nos testes de `useSalesOrderDetail`, `SalesOrderDetailSheet`,
  `catalogAccount` (#38) e `envio` (#49).
- Falsificação: 15 sabotagens, uma camada por vez, com controle verde na mesma invocação, em `LC_ALL=C` e
  `pt_BR.UTF-8`.
- **Codex sem cota** até 02/12 (exit 75). Caminho B: uma revisão adversária independente por subagente sobre
  o diff. **REVISÃO INDEPENDENTE DO CODEX PENDENTE** na revisão final.

## Fica para depois (exige migration, vai para a revisão final)

- `private.busca_base_pedido` faz `COALESCE(p_total, 0)`, então buscar "0,00" acha pedidos com total **nulo**
  (ausente ≠ zero na busca).
- `order_feed.item_quantity`: no pedido de venda, a quantidade malformada conta 0; na afiação, conta **1**
  (valor fabricado). A tela já esconde o zero (#52), mas o "1" da afiação é dado inventado na view.
- Restaurar a posição de rolagem ao voltar da edição (#49 devolve o recorte, não o scroll).
