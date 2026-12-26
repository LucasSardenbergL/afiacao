# Agente de pedido, F0.4: `/sales/new` exige condição de pagamento? Serve pelo celular?

Tarefa F0.4 do plano `docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md` (spec §6.6.1 item 11 e
§9). Só investigação: nenhuma linha da tela mudou. Linhas citadas conferidas na main `425124b02`, em 2026-12-26.

## Conclusões

1. **A tela exige condição: sim**, por empresa, para a equipe. A trava está só na tela: o hook, o `submitOrder` e
   a edge aceitam vazio, e a edge troca vazio por `"999"` ("A Vista"). O item 11 da spec, que condicionava a F2a a
   essa exigência, está atendido para o botão "Enviar pedido" de `/sales/new`.
2. **A finalização pelo celular serve: sim, com defeito de layout.** Um pedido real saiu do celular, chegou ao Omie e o
   recibo foi confirmado, passando no caminho pela trava de crédito e pela de estoque. O founder primeiro disse que
   nada atrapalhou e depois corrigiu: **"no celular tem muito texto sobrepondo botões"** (achado A6). Alcance da
   prova: 1 pedido, 1 item, só Oben, feito pelo founder. Colacor, pedido nas duas empresas e uso pela Regina não
   foram exercitados.

Os dois requisitos que a F0.4 devia responder estão atendidos. Antes de ligar a F2a, pesar os achados A4 e A5: ambos
valem para qualquer aparelho.

## 1. Condição de pagamento, por empresa

| Camada | Barra o envio sem condição? | Evidência |
|---|---|---|
| Botão "Enviar pedido" | **Sim, por conta** | `src/components/unified-order/motivos-envio.ts:102-113`: com item da Oben e sem parcela Oben, ou item da Colacor e sem parcela Colacor, entra o motivo `sem_condicao` ("Escolha a condição de pagamento (Oben e Colacor)"). `envioBloqueado` (`:119-121`) desabilita o botão em `BarraEnvioPedido.tsx:34-35,73`, com o motivo escrito embaixo (`:88-93`) |
| "Enviar pedido agora" (volta da conexão) | **Sim** | mesma entrada e mesma função: `src/pages/UnifiedOrder.tsx:620-632,667` |
| Quem é obrigado | equipe | `exigeCondicao: !isCustomerMode` (`UnifiedOrder.tsx:629`); o autoatendimento não escolhe condição |
| Hook `submitOrder` | Não | `src/hooks/useUnifiedOrder.ts:1115-1123` só barra quando a lista do Omie degradou e a condição do cliente sumiu dela; não testa parcela vazia |
| Serviço `submitOrder` | Não | os guards iniciais (`src/services/orderSubmission/submitOrder.ts:145-263`) cobrem carrinho, cliente, preço, identidade e item ativo. A parcela segue como `\|\| null` no recibo (`:421` Oben, `:604` Colacor) e crua no corpo (`:442`, `:627`) |
| Edge `criar_pedido` | Não | `parcelaEfetiva` (`supabase/functions/omie-vendas-sync/revisao-credito.ts:41-50`) devolve `"999"`, origem `default_999`; chamada em `index.ts:3512` |

A exigência nasceu no PR #4086 (2026-11-21), com teste em
`src/components/unified-order/__tests__/motivos-envio.test.ts`. A spec dizia "não achamos exigência na tela" porque
olhou o `submitOrder`, e a regra mora no componente da barra.

### Achados (nenhum corrigido aqui)

- **A1. A trava é só do botão.** Os reenvios do ATP (`useUnifiedOrder.ts:1433-1445`) chamam `submitOrder` direto. Na
  prática só aparecem depois de um envio que já passou pelo botão, então não vi caminho real que chegue sem
  condição. Mas um caminho novo que chame o hook não herda a exigência. Para a F2a: abrir pela tela e enviar pelo
  botão está coberto; **não** criar atalho que chame `submitOrder` por fora.
- **A2. "Converter em pedido" de orçamento sai sem condição.** `src/pages/SalesQuotes.tsx:166` não manda
  `codigo_parcela`, então o pedido vai ao Omie como `"999"`. É caminho fora de `/sales/new`, e confirma a decisão da
  spec de desligar o "Orçamento" na tela aberta pelo agente: sem isso, o rascunho do agente teria uma saída sem
  condição.
- **A3. Exigir não é conferir.** A última condição do cliente vem pré-selecionada
  (`src/hooks/unifiedOrder/useCustomerSelection.ts:720-726`), e o botão acende sem ninguém tocar no campo. Se esse
  código estiver inativo no Omie e a lista não estiver degradada, o campo mostra o rótulo vazio
  (`CartSummaryBar.tsx:85,112-116`) e o envio segue liberado. Lido no código, não observado em uso.

## 2. Pedidos reais (computador e celular)

**Linha de base em produção, 2026-12-26, por `psql-ro`** (o papel ignora RLS, então zero é ausência):

- `pedido_rascunho`: 0 linhas. `pedido_recibo_conta`: 0 linhas. O recibo por conta está ligado nos dois lados
  (`private.recibo_por_conta_habilitado()` = `true`; `src/lib/pedido/recibo-por-conta-gate.ts:13`) e **nunca foi
  exercitado**: o primeiro pedido do teste será a primeira carga real dele.
- `sales_orders` com `checkout_id` (feitos pela tela): 3 em toda a história, todos Oben, o último em 2026-11-21,
  anterior ao recibo. Desses, 2 estão excluídos.
- Ledger `novo_pedido.*` (`analytics_outbox`): 1 evento `iniciado` (2026-12-22) e nenhum de envio. A tabela tem
  purga (`purgar_em`), então isto não prova ausência de uso; a prova são as duas linhas acima.

**Primeira rodada, 2026-12-26 (horários em UTC): nenhum dos dois pedidos chegou ao Omie.**

| | Pedido 1 (`b3c0c62b`) | Pedido 2 (`b55e9be5`) |
|---|---|---|
| Aparelho (dito pelo founder) | computador | celular |
| Tela aberta → envio tentado | 17:57:48 → 17:58:54 | 17:59:42 → 18:00:04 |
| Conta, itens, condição no recibo | Oben, 1 item, `T54` | Oben, 1 item, `T54` |
| `sales_orders` | `rascunho`, sem PV | `rascunho`, sem PV |
| `pedido_rascunho` | `aberto`, `{oben}` | `aberto`, `{oben}` |
| `pedido_recibo_conta` | seq 1, `aberta`, sem `erp_id` | seq 1, `aberta`, sem `erp_id` |
| `pedido_recibo_despacho` | 0 linhas | 0 linhas |
| O que barrou | trava de crédito (`venda_bloqueio_credito_log.acao` = `bloqueado`) | a mesma |
| Exceção de crédito | criada às 17:59:16 | criada às 18:00:19 |
| Reenvio depois da exceção | nenhum até 18:01:44 | nenhum até 18:01:44 |

O bloqueio foi o da regra (título vencido), não falha da trava. Aprovar a exceção **não envia** o pedido: a pessoa
tem de tocar em "Enviar pedido" outra vez (`src/pages/UnifiedOrder.tsx:989-991`). Nos dois casos isso não aconteceu.

- **A4. Pedido liberado e parado.** Depois da exceção, o pedido fica em `rascunho` com o recibo `aberta` até alguém
  reenviar. Na F2a é um lugar onde o pedido do agente pode parecer resolvido sem estar no Omie.

**Segunda rodada, 2026-12-26 (UTC).**

- **Celular (`b55e9be5`): finalizado.** Reenvio às 18:04:36 barrado por estoque (ATP); nova tentativa às 18:05:02;
  despacho 18:05:08 → 18:05:14, desfecho `criado`. `sales_orders` = `enviado`, com PV no Omie e parcela `T54`;
  `pedido_rascunho` = `encerrado`; recibo seq 1 `confirmada`, versão 3, `valor_observado` = `total_enviado`
  (177,20), `resolvida_por` = `edge`. É o primeiro recibo por conta confirmado em produção.
  A segunda tentativa foi com o estoque autorizado (`atp_override` = `true`).
- **Computador: finalizado, mas em outro pedido.** O `b3c0c62b` nunca foi reenviado. Às 18:07:37 começou uma jornada
  nova, com os mesmos itens (hash de `items` igual), que gerou outro checkout e a linha `f50cfb84`: barrada pelo
  crédito às 18:07:53, exceção nova às 18:08:00, reenvio às 18:08:05, despacho 18:08:12 → 18:08:18 `criado`. Ficou
  `enviado`, com PV e parcela `T54`; rascunho `encerrado`; recibo `confirmada`, versão 3, valor observado = enviado
  (13,00). No Omie há **um** PV só desta venda.

- **A5. O pedido barrado pelo crédito ficou órfão.** Às 18:10:29, `b3c0c62b` seguia `rascunho`, com
  `pedido_rascunho` `aberto`, recibo `aberta` e exceção de crédito válida por 7 dias, embora a venda já tivesse saído
  em `f50cfb84`. Se alguém o enviar, nasce um segundo PV da mesma venda. Não apurei por que a tela gerou checkout novo
  em vez de reusar o pendente (página recarregada, "repetir pedido" ou remontagem à mão). O servidor não barrou:
  um recibo `aberta` do mesmo cliente não impediu o pedido novo. Para a F2a, a fila precisa tratar "barrado e não
  reenviado" como estado próprio.

- **A6. Sobreposição e corte na tela pequena.** Relato do founder e duas capturas de iPhone, 2026-12-26 15:18
  (Brasília). Não impediu o envio. As capturas têm dado de cliente e não foram guardadas aqui.

  | Ponto | O que se vê | Causa no código |
  |---|---|---|
  | "Cores do cliente" | o nome do produto passa por baixo do botão de preço e do "Ajustar" | `src/components/unified-order/CoresDoClienteCard.tsx:116`: `truncate` num `<span>` inline. Sem `display` de bloco, só o `nowrap` vale: o texto não quebra nem é cortado e invade os botões |
  | "Assistente de pedido" | o texto de exemplo passa por baixo dos quatro ícones | `src/components/unifiedAI/AIInputArea.tsx`: o campo reserva `pr-48` (192px), mas no toque cada botão tem no mínimo 44px (`src/index.css:312-318`): 4 × 44 + 3 vãos de 6 + 12 de margem = 206px |
  | Página inteira | título, total e "A definir" cortados à esquerda; cabeçalho cortado dos dois lados | **hipótese:** zoom automático do iPhone ao focar um campo. A regra anti-zoom (`src/index.css:324-326`) está na camada `base` e perde para a classe `text-sm` do campo do assistente. Não reproduzido em aparelho |
  | Cabeçalho | some atrás da barra de status ou encosta nela | **hipótese:** consequência do mesmo zoom; sem ele, a altura já soma a área segura (`tailwind.config.ts:149`) |

  O conserto é tarefa à parte. As duas primeiras causas são fechadas; as duas últimas pedem teste num iPhone.

  **Corrigido em 2026-12-26 (falta o Publish e o teste do founder no iPhone).** Medido na página real com dados
  falsos, Chromium em modo toque, 375px:

  | Medida | Antes | Depois |
  |---|---|---|
  | largura da página (o nome da base a alargava) | 448px | 375px |
  | fonte dos campos com ponteiro grosso | 12 a 14px | 16px |
  | nome da base sob preço / "Ajustar" / "Pedir de novo" | 107 / 50 / 114px | 0 |
  | área de texto do assistente sob o 1º botão | 14px | 0 |
  | preço no carrinho | valor cortado, total fora do cartão | valor inteiro, na 2ª linha |
  | janela "bloqueado por crédito" | mais alta que a tela, sem rolar | rola |

  A causa 3 se confirmou no CSS: `text-sm`/`text-xs` do campo venciam a regra anti-zoom, em todos os campos do app.
  O corte tinha uma segunda causa, que a leitura não viu: o `nowrap` do nome da base alargava a página inteira.
  O zoom em si só existe no Safari do iPhone e não foi reproduzido aqui.

**Depois do teste:** o founder excluiu o rascunho órfão do A5; a linha `b3c0c62b` não existe mais em `sales_orders`
(conferido 18:14:45 UTC). As duas vendas seguem com um PV cada. O `pedido_rascunho` `35b0a6b8` e o recibo dele, porém, continuam `aberto` e `aberta`
depois da exclusão. Não apurei se isso provoca aviso no próximo pedido do mesmo cliente.
