# /sales/print — leva 6b: o "fora desta leva" da leva 6 (2026-11-29)

Fecha o que [sales-print-leva6.md](sales-print-leva6.md) deixou anotado. Só front: sem migration e sem edge.

## Antes de mexer: o que já estava na main

Dois dos quatro itens já tinham saído na leva 7 ([edicao-pedido-leva7-recibo-da-releitura.md](edicao-pedido-leva7-recibo-da-releitura.md)), conferido no código da main:

- `buildPrintHtml` `unidade || 'UN'` → "—" (P2-9 parcial).
- `OrderPrintLayout` `/vista/i` → só a condição exatamente "à vista" (P2-12).

## O que mudou

| # | Achado | Correção |
|---|---|---|
| 1 | **Horário de verão do navegador.** `paredeSP` montava `new Date(ano, mês, dia, hora…)` com os campos de SP no fuso do NAVEGADOR. Num fuso com horário de verão, a hora de SP que cai na hora PULADA do navegador não existe localmente, e o Date escorregava 1 h. Exemplo: 02:30 de SP em 08/03/2026, num navegador em Los Angeles, virava 03:30 no cupom, na lista e no "atualizado às". | `relogioSP(d)` devolve os campos lidos do `Intl` (nunca um Date local) e `horaMinutoSP(d)` devolve "HH:mm". `formatarDataPedido` passa a aceitar só os 2 formatos em uso (`FormatoDataPedido`), montados das partes de SP, sem `date-fns`. Consumidores: `getPeriod` (`print/types.ts`), `horaDoPedido` e a hora dos dados em `SalesOrders`. |
| 2 | **"Cliente" no lugar do nome.** O resto do P2-9: quando o cadastro foi LIDO mas não tem nome (ex.: alias fiscal sem `profiles`), a via saía com "Cliente", que no papel parece um nome. A leitura que FALHA já travava a impressão (leva 3, L2-d). | `NOME_CLIENTE_AUSENTE = 'Cliente sem nome no cadastro'` (`print/types.ts`), usado no enriquecimento do painel e no fallback do `buildPrintHtml`. |
| 3 | **TintDashboard no fuso do navegador.** A data da última importação e a do último sync de fórmulas usavam `toLocale*` sem `timeZone`. Em Tóquio, o run das 19:45 de SP em 16/10 aparecia como 17/10, e o teste `TintDashboard.leitura-falhou` ficava vermelho fora de SP. O teste estava certo; a tela, não. | `timeZone: 'America/Sao_Paulo'` nas duas. Teste novo: a importação de 22:30 de SP em 07/09 (01:30Z de 08/09) mostra 07/09. |

## Prova

- Testes:
  - `data-pedido.test.ts`: `relogioSP`, mais 02:30 de SP na hora pulada de Los Angeles em `horaDoPedido` e nos dois formatos de `formatarDataPedido`.
  - `buildPrintHtml.test.ts`: fallback do nome.
  - `SalesPrintDashboard.leituras.test.tsx`: cadastro com nome (controle) e cadastro lido sem nome.
  - `TintDashboard.leitura-falhou.test.tsx`: data da importação na borda do dia.
- Falsificação com o código commitado, uma sabotagem por vez, controle verde na MESMA invocação. Matriz TZ {America/Sao_Paulo, Asia/Tokyo, America/Los_Angeles, UTC} × `LC_ALL` {C, pt_BR.UTF-8}. Cada sabotagem tem de ficar vermelha onde o bug existe:
  - F1, hora por Date local: Los Angeles.
  - F2/F3, "Cliente" no painel e no cupom: todos os fusos.
  - F4, importação sem fuso: Tóquio e UTC.
  - F5, sync sem fuso: Tóquio.
  - Resultado: controle verde nos 8, 40/40 combinações como esperado, `falha=0`.

## Fora (anotado)

- `TintDashboard`: `registros_importados ?? 0` imprime "0 importados" quando o campo vem nulo (ausente ≠ zero). Outro módulo, sem incidente.
- A edge `omie-cliente/perfil-placeholder.ts` grava `"Cliente"` como NOME do perfil placeholder quando o Omie não tem fantasia nem razão social. Esse caso chega ao cupom como nome "lido". É edge, fora deste PR de front.

## Revisão Fable no lugar do Codex (2026-11-29, sobre as levas 5, 6 e 6b)

A revisão olhou os 5 squash em prod (#4336, #4338, #4339, #4344, #4347). Não achou P0 nem P1. Três P2 foram corrigidos e falsificados: 8 de 8 sabotagens vermelhas, em `TZ=UTC` e `America/Sao_Paulo`, nos locales `C` e `pt_BR`.

- **Formas de pagamento ainda carregando.** `formasMap` vazio e nenhuma conta degradada faziam a via sair com "Prazo: 001" sem aviso. Agora `bloqueioImpressao` espera `formasPendentes` quando há pedido de venda.
- **Teste do horário de verão sem dente.** O teste não fixava o fuso, então CI (UTC) e Mac (SP) ficavam verdes com o Date local. Agora ele fixa `process.env.TZ = 'America/Los_Angeles'`, com um controle de que o processo está nesse fuso.
- **Desempate `.order('id')` sem teste.** O mock passa a registrar as colunas de `.order`. Há assert de `['created_at','id']` em `sales_orders` e em `orders`.

Nits ficaram anotados, sem correção:
- o KPI de `VendasFerramentas` lê `hojeSP()` sem o tick de `useDiaDeHoje`, e conta itens que a folha exclui;
- `PARTES_SP` e `spOffsetMs` são dois formatadores `Intl` de SP.
