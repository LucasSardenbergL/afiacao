# Agente de pedido de venda por WhatsApp — Oben, Colacor e Colacor SC (design)

> Desenho v1, 2026-12-24. **Money-path.** Só desenho: nenhuma linha de código de produto nasce deste documento.
> 1ª entrega do programa "tirar do Omie o trabalho mais repetido" (combinado com o Lucas em 2026-12-24).
> É o épico **E2 (pedido conversacional)** do programa Canal WhatsApp (`docs/historico/programa-canal-whatsapp.md`),
> com o E1 (áudio → rascunho) embutido.
> Base conferida em `origin/main` `deee14c3c`. Números de produção lidos por `psql-ro` em 2026-12-24.

## 1. Problema e porquê

O pedido de venda é o trabalho mais repetido do grupo e é todo digitado à mão no Omie.

| Medido em produção (90 dias, `sales_orders`, `deleted_at IS NULL`) | Valor |
|---|---|
| Pedidos de venda | 1.423 (1.090 Oben, 333 Colacor), cerca de 24 por dia útil |
| Pedidos com `origem` do app | 0 no período (3 `web_staff` em toda a história) |
| Concentração por vendedor | 1 código faz 1.068 dos 1.090 da Oben; outro faz 317 dos 333 da Colacor |
| Itens por pedido (média) | 2,6 Oben, 1,9 Colacor |
| Clientes distintos | 243 Oben, 155 Colacor; 145 e 65 compraram 2+ vezes e respondem por 992 e 243 pedidos |
| Contas de equipe em `user_roles` | 2 (1 master, 1 employee) |
| `whatsapp_conversations` / `whatsapp_messages` / `ia_uso_evento` | 0 / 0 / 0 |

O app não é usado para vender porque a equipe não está nele, não porque a tela é ruim. O Lucas informou que a
maioria dos pedidos chega por WhatsApp. O agente tem de tirar a digitação **sem depender de a equipe adotar a tela
de venda**: o que se pede da pessoa é conferir e confirmar, nunca digitar.

## 2. Decisões do Lucas (2026-12-24)

1. **Escrita no Omie só com confirmação humana.** O agente propõe; uma pessoa confirma cada pedido.
2. **Um pedido do cliente mistura as três empresas** (itens da Colacor, itens da Oben, serviços da Colacor SC).
   O agente **separa por empresa**: uma mensagem vira até três rascunhos.
3. **Colacor SC nesta entrega: separa e entrega pronto para digitar.** O rascunho de serviço sai completo e a
   pessoa lança a ordem de serviço no Omie da SC. O app **não** grava ordem de serviço na SC nesta entrega.
   (Isto reverte o briefing de origem, que deixava a SC inteira de fora.)
4. **Os clientes mandam o pedido pelo fixo** (o número do runbook de Coexistência). A entrada principal é a via
   cliente; a via equipe (§6.1) fica como recurso secundário e **não** faz parte da F1.
5. **Quem confirma: o Lucas ou a Regina.** A lista de quem pode confirmar nasce com os dois.
6. **O rascunho usa toda a inteligência de preço que o app já tem** (2026-12-24): preço antigo do cliente,
   sugestão de aumento e o que mais a tela de venda já mostra. O agente não cria regra de preço própria (§6.5.1).
7. **Aviso de pedido novo vai por WhatsApp** para o telefone de quem confirma (Lucas e Regina), com o link da
   fila. Mensagem da categoria utilidade, por template aprovado pela Meta. O aviso é só a campainha: a conferência
   é sempre na tela. No máximo um aviso por entrada; a notificação do navegador continua como reserva.
   Custo estimado: cerca de R$ 0,035 por mensagem (tabela de terceiros, a conferir no painel da 360dialog), perto
   de R$ 37 por mês para duas pessoas no volume medido.
8. Fora desta entrega, em sessões próprias: baixas/conciliação financeira; reposição dos 11 fornecedores; pontos
   cegos de sincronização (entrega 4 do programa, que inclui as ordens de serviço da SC).

## 3. Suposições minhas (não foram decididas; derrubar antes de implementar)

- **S1 — Quantas pessoas digitam hoje** não foi informado. O desenho não depende disso.
- **S2 — Conta da Regina.** Se ela ainda não tiver conta de equipe com login, criar é pré-requisito da F2.
- **S3 — O agente não conversa com o cliente.** Nenhuma resposta automática sai para o cliente nesta entrega; a
  conversa continua sendo da pessoa, no celular (modo Coexistência).

## 4. Objetivos, não-objetivos e o que seria fracasso

**Objetivos**
- Toda mensagem de pedido que chega ao número oficial vira rascunho conferível, separado por empresa, sem digitação.
- Confirmar um rascunho de Oben ou Colacor grava o pedido no Omie pela mesma porta do app, com todas as travas.
- O rascunho da Colacor SC sai pronto para digitar, e o app sabe quando foi digitado.
- Nascer com medição: quanto dos pedidos reais passou pelo agente e quanto ele acertou.

**Não-objetivos**
- Gravar ordem de serviço no Omie da SC (§12).
- Responder ao cliente, negociar, cobrar, mandar Pix ou boleto.
- Criar cadastro de cliente ou de produto. Falta de cadastro vira pendência para a pessoa.
- Substituir a tela `/sales/new`.

**Seria fracasso mesmo funcionando**
- Um pedido gravado no Omie com preço, cliente, empresa, prazo ou quantidade que nenhuma pessoa viu.
- A mesma mensagem virar dois pedidos, ou o pedido do agente somar-se ao que a pessoa digitou por hábito.
- Uma mensagem de pedido sumir sem deixar rastro visível na fila.
- Um caminho do agente até o Omie que pule uma trava que a tela `/sales/new` aplica.

## 5. Abordagens consideradas

| | Como funciona | Troca |
|---|---|---|
| **A. Número oficial + fila de confirmação no app** (escolhida) | Mensagem chega pelo número ligado à 360dialog; agente monta rascunhos; pessoa confirma numa tela com login | Depende do número ligado e de login para quem confirma |
| B. Encaminhamento + confirmação por resposta no WhatsApp | Vendedora encaminha ao agente e responde "confirmar" | A mensagem encaminhada perde o telefone do cliente; corrigir item por conversa é ruim; "respondeu de um celular" não é identidade para gravar pedido |
| C. Colar ou fotografar dentro do app | Já existe (`analyze-unified-order`) | 3 usos em toda a história; depende da adoção que não aconteceu |

**Escolha: A, com a entrada de B.** A confirmação é sempre na tela, com login (identidade e auditoria). A entrada
aceita também a mensagem encaminhada por telefone de equipe (§6.1), para o caso de os clientes escreverem para o
celular das vendedoras. O Lucas disse "pode seguir" sem escolher entre as três; a escolha é minha.

## 6. Desenho

### 6.1 Entrada

- Canal: o número oficial ligado à 360dialog em **Coexistência** (`docs/runbooks/360dialog-coexistence-onboarding.md`).
  A mensagem entra pelo `whatsapp-inbound`, que já grava o bruto em `whatsapp_webhook_events` e a mensagem em
  `whatsapp_messages` pela RPC `whatsapp_inbound_registrar`, com dedupe por `wa_message_id`. **Nada muda nessa porta.**
- Duas vias, decididas pelo telefone de quem manda:
  - **Via cliente:** telefone que não é de equipe. O cliente é resolvido pelo telefone (§6.3).
  - **Via equipe:** telefone cadastrado numa lista fechada de telefones de equipe (tabela nova, escrita só por
    master). O conteúdo é tratado como pedido de um cliente **ainda não identificado**: o agente pode sugerir o
    cliente pelo nome que aparecer no texto, e a pessoa escolhe na confirmação. Estar nessa lista não dá nenhum
    privilégio; só desliga a identificação por telefone.
- **Mídia.** Hoje só o `media_id` é guardado. O agente passa a baixar áudio e imagem na 360dialog e a produzir
  texto: áudio pela transcrição já usada no app (`elevenlabs-transcribe`), imagem pela leitura por visão que
  `analyze-unified-order` já faz. O texto resultante vai para `whatsapp_messages.transcript`. O binário não é
  guardado além do processamento.
- **Agrupamento.** O cliente manda o pedido em vários pedaços. Mensagens do mesmo telefone formam uma **entrada**
  enquanto houver rascunho dela ainda não decidido; a entrada é reprocessada quando chega mensagem nova, e a versão
  do rascunho sobe. Depois de decidida, mensagem nova abre outra entrada. O intervalo de silêncio que dispara o
  primeiro processamento é parâmetro de configuração (minha proposta: 3 minutos).
- **Congelamento da entrada.** Assim que **qualquer** rascunho da entrada é confirmado, a entrada congela: nenhum
  rascunho dela é reprocessado. Mensagem nova do mesmo telefone abre outra entrada, marcada como continuação da
  anterior, para a pessoa ver as duas juntas. Rascunho gravado nunca muda.
- **Fechamento da entrada.** Uma entrada não fica aberta para sempre: fecha para novas mensagens quando congela,
  quando expira (§6.8) ou após um período de silêncio de configuração (proposta: 30 minutos), o que vier primeiro.
  Isso vale também na Sombra, em que ninguém decide nada.
- **Via equipe não agrupa por telefone.** A vendedora encaminha pedidos de vários clientes em sequência. Na via
  equipe cada bloco de mensagens separado pelo silêncio curto (os 3 minutos) é uma entrada própria, e a entrada
  cujo texto pareça trazer mais de um cliente fica marcada como pendência "separar", sem rascunho confirmável.
- **Eco do celular.** Em Coexistência, o que a pessoa responde pelo celular também chega ao webhook. Mensagem de
  saída nunca abre entrada nem vira item; quem implementa confere em mensagem real como o eco chega.

### 6.2 É pedido?

O agente classifica cada entrada em `pedido`, `nao_pedido` ou `incerto`. Aqui o erro barato é o falso pedido (vira
um rascunho que a pessoa descarta) e o erro caro é o pedido perdido. Por isso `incerto` **entra na fila** como
"veja esta mensagem", e `nao_pedido` fica registrado e consultável. Esta é a única etapa em que o agente pende
para o lado de agir; ela não escreve nada fora do app.

### 6.3 Cliente

- Via cliente: `whatsapp_cliente_do_telefone`, que só devolve cliente quando o telefone tem **um único** titular.
  Telefone compartilhado é comum (19% dos clientes, `docs/agent/telefonia.md`): nesses casos e em telefone
  desconhecido o cliente fica **vazio** e a pessoa escolhe. O agente nunca escolhe entre candidatos.
- O cliente no app é um `user_id` canônico. O cadastro do cliente em cada empresa **não** é decidido pelo agente:
  `criar_pedido` já deriva a identidade Omie pelo documento na conta do pedido e recusa quando é ausente, ambígua
  ou divergente. Cliente sem cadastro naquela empresa aparece no rascunho como pendência "sem cadastro nesta
  empresa", para a pessoa resolver fora do agente.
- Os usuários `@placeholder.local` sem `profiles` são aliases fiscais legítimos. O agente não cria, não funde e
  não apaga cadastro.

### 6.4 Itens e separação por empresa

- Extração: reusar o núcleo de `analyze-unified-order` (catálogo ativo, serviços de `omie_servicos`, histórico do
  cliente, saída em lista fechada com `account` por produto). Hoje a edge só roda com login de equipe; o núcleo é
  extraído para módulo compartilhado e o agente o chama pelo servidor. O comportamento da tela que já usa a edge
  não pode mudar.
- **A empresa do item vem do cadastro, nunca do modelo:** produto com `omie_products.account = 'oben'` vai para o
  rascunho da Oben, `'colacor'` para o da Colacor, e serviço de `omie_servicos` para o da Colacor SC.
- Produto que existe nas duas contas, item que casa com mais de um produto e item que não casa com nenhum ficam
  como **linha pendente** com os candidatos; a pessoa escolhe. Linha pendente impede a confirmação daquele rascunho
  e não impede a dos outros.
- **Quantidade.** Quantidade que o cliente não disse fica vazia e pendente; `quantidade_inferida` do modelo é só
  sugestão exibida, não valor do rascunho. Quantidade muito fora do histórico do cliente para aquele item é
  destacada na tela.
- **Memória de de-para por cliente.** Quando a pessoa confirma que o texto "lixa 80 da azul" é o produto X, o par
  fica guardado por cliente e passa a ser o primeiro candidato nas próximas vezes, marcado como "aprendido". Segue
  o padrão de `cliente_item_mapa`, mas com chave por `user_id` do cliente. Nunca resolve sozinho uma linha que o
  cadastro considera ambígua entre empresas.

### 6.5 Preço, prazo, vendedor, crédito e estoque

O agente não calcula nem inventa nenhum destes. Regra geral: **ausente fica ausente e bloqueia a confirmação**.

| Dado | De onde vem | Se faltar |
|---|---|---|
| Preço unitário | A mesma fonte determinística da proposta 1-toque (`get_whatsapp_proposta_cotacao`: praticado, senão tabela, senão `NULL`) | Linha pendente; a pessoa digita o preço e isso fica registrado como preço informado por ela |
| Preço escrito pelo cliente na mensagem | Só exibido ao lado, como "cliente mencionou" | Nunca vira preço do rascunho |
| Condição de pagamento | Sugestão pela última condição do cliente naquela empresa (`sales_orders.condicao_parcela_codigo`) | Pendente. O padrão `"999"` da edge **não pode** ser alcançado pelo agente: a confirmação exige condição explícita |
| Vendedor | Sugestão pelo vendedor do último pedido do cliente naquela empresa | Pendente |
| Crédito, estoque (ATP), tintométrico, item ativo, preço > 0 | As travas de `criar_pedido`, na ordem em que já rodam | O bloqueio aparece no rascunho com o motivo; não existe botão de contornar na tela do agente |

### 6.5.1 Inteligência de preço: a mesma da tela de venda

Decisão do Lucas: o rascunho traz o que o app já sabe sobre preço, sem regra nova. Para cada linha a tela mostra:

- **Último preço praticado** com aquele cliente, naquela empresa (`src/hooks/unifiedOrder/precos-praticados.ts`,
  `src/lib/omie/ultimo-preco.ts`). Sem leitura fica "sem leitura", nunca R$ 0,00.
- **Preço alvo de repasse**, quando existe repasse **aprovado pelo founder e vigente** para aquele produto
  (RPC `venda_preco_alvo_comprador`, contrato em `src/lib/venda-cliente/preco.ts`), com a validade.
- **Faixa de margem qualitativa** (saudável, apertada, crítica, sem leitura). Quem confirma **nunca vê custo** nem
  número do qual o custo se deduza, como já vale na ficha de venda.

**Qual preço o rascunho propõe.** O mesmo que a tela de venda proporia para aquele cliente e produto, pela mesma
ordem de fontes; quem implementa **reusa** essa lógica (extraída para o servidor, vigiada por teste de paridade,
no padrão de `whatsapp-nucleo.parity.test.ts`) e não escreve outra. Quando há preço alvo vigente acima do último
praticado, a linha mostra os dois e destaca a diferença como **aumento sugerido**; a pessoa escolhe qual vale, e a
escolha fica registrada. O agente não inventa percentual de aumento: sugestão só existe quando há repasse aprovado.

Isso também entra na medição (§8): em quantas linhas com aumento sugerido a pessoa aceitou o preço alvo.

### 6.6 Confirmação

- Tela nova, fora das rotas congeladas (`/whatsapp`, `/rota`): proposta `/vendas/pedidos-whatsapp`. Só equipe.
  Tem de funcionar bem no celular: é por onde a Regina vai abrir o link do aviso.
- Mostra, lado a lado, **o que o cliente mandou** (texto, transcrição do áudio, imagem) e **os rascunhos, um por
  empresa**. Cada rascunho mostra cliente, itens, quantidades, preços com a origem de cada um, condição, vendedor,
  total e pendências.
- Ações por rascunho: **confirmar**, **corrigir** (qualquer campo) e **recusar com motivo**.
- A tela mostra os pedidos recentes do mesmo cliente naquela empresa (janela proposta: 48 horas), para a pessoa ver
  se aquele pedido já foi digitado no Omie. É aviso, não trava: a sincronização tem atraso.
- Confirmar chama uma RPC transacional que: exige que a versão vista seja a versão atual do rascunho; exige zero
  pendências; recusa quando o cliente do pedido é o próprio usuário que confirma (a trava "cliente nunca é o
  vendedor", que hoje só existe no navegador); e reivindica o rascunho de forma atômica.
- **Preço relido na confirmação.** O rascunho pode ficar horas na fila. A RPC relê o preço pela mesma fonte no
  momento de confirmar; se algum preço de origem determinística mudou em relação ao que a pessoa viu, a
  confirmação é recusada, a versão sobe e a tela mostra o antes e o depois. Preço informado pela pessoa não é
  relido.
- **Ciência de pedido recente.** Se existir pedido sincronizado do mesmo cliente, na mesma empresa, dentro da
  janela, a confirmação exige que a pessoa marque que viu a lista. A marcação fica registrada. Não é bloqueio.
- **O envio segue o caminho do recibo por conta, que é a porta real da tela desde 2026-12-07**
  (`src/lib/pedido/recibo-por-conta-gate.ts` ligado; `submitOrder.ts` 268-308): rascunho no servidor
  (`abrir_ou_retomar_rascunho`) → `preparar_envio` → `criar_pedido` com `recibo_id`. Quem confirma é o **dono** do
  rascunho no servidor, e é a identidade dele que despacha. O agente **não** usa o ramo legado sem recibo de
  `criar_pedido`: esse ramo não tem a conferência de itens contra o recibo nem o gate do dono, e usá-lo seria o
  caminho que pula trava (§4). A linha de `sales_orders` nasce com `origem = 'whatsapp_agente'`,
  `whatsapp_conversation_id` e o elo único do rascunho do agente. Todas as travas do servidor valem.
- **O desfecho tem uma fonte só:** a linha de `sales_orders` e o recibo. O rascunho do agente **deriva** o estado
  dali; ninguém escreve o desfecho duas vezes.
- As três travas de `submitOrder` que só existem no navegador:
  - cliente nunca é o vendedor → vai para a RPC de confirmação;
  - modo cliente não vende Oben → não se aplica (só equipe confirma), e a RPC recusa quem não é equipe;
  - envelope de reenvio guardado no navegador → substituído pelo elo único rascunho × empresa no banco.

### 6.6.1 O que o agente não confirma: "abrir na tela de venda"

`submitOrder` faz no navegador mais do que as três travas acima. Em vez de reproduzir tudo no servidor, o rascunho
que cair num destes casos **não tem botão de confirmar**; tem **"abrir na tela de venda"**, que leva o carrinho já
montado para `/sales/new`, onde a pessoa conclui com o fluxo completo:

- **Tinta com cor (tintométrico, Oben).** O gate de tinta de `criar_pedido` só olha item que já vem com a cor. Um
  pedido de tinta colorida extraído como produto-base sairia sem fórmula e com preço de tabela, contornando o
  preço fail-closed do tintométrico. Qualquer linha de produto `is_tintometric` cai aqui.
- **Produto acabado da Colacor que gera ordem de produção** (tipo 04). A tela cria a ordem de produção junto; sem
  ela a fábrica não enxerga o pedido.
- Qualquer outro comportamento de `submitOrder` que quem implementa encontrar e não conseguir garantir no
  servidor. A regra é: na dúvida, abre na tela de venda.

O pedido concluído assim continua contando como vindo do agente (mesmo elo, mesma `origem`), com a marca de que foi
finalizado na tela.

**Campos do cabeçalho.** Além de itens, o rascunho leva endereço de entrega, telefone, data combinada, volumes,
observação e ordem de compra do cliente, com as mesmas obrigatoriedades da tela. O que a mensagem não trouxer e for
obrigatório vira pendência; nada é preenchido por padrão. A decisão de prazo da Oben é registrada como a tela faz.

### 6.7 Colacor SC — pronto para digitar

- O rascunho da SC lista cliente, serviços (código e descrição de `omie_servicos`) e quantidades, num formato
  pensado para copiar para a tela de ordem de serviço do Omie.
- Não tem botão de gravar. Tem **"marquei como digitado"**, com o número da ordem de serviço opcional, e
  "recusar com motivo".
- Preço de serviço só aparece se houver fonte determinística; senão fica em branco para a pessoa preencher no Omie.

### 6.8 Estados e idempotência

- Estados do rascunho de produto: `pendente` → `confirmado` → `gravado`; ou `bloqueado`, `falhou`, `recusado`,
  `expirado`.
- `bloqueado` **não é terminal e não se resolve na tela do agente.** A linha de `sales_orders` já existe e aparece
  em `/sales`, onde moram as saídas que o app já tem (exceção de crédito aprovada para aquele pedido, backorder
  autorizado, reenvio). A tela do agente mostra o motivo e o link para o pedido em `/sales`; quando o pedido é
  gravado por lá, o rascunho passa a `gravado` por derivação. Não sobra linha órfã: ou o pedido é gravado, ou é
  excluído em `/sales`, e o rascunho acompanha.
- `falhou` (resposta perdida ou erro de comunicação): tentar de novo reusa a **mesma** linha de `sales_orders`; a
  chave `PV_<sales_order_id>` e a consulta ao Omie que `criar_pedido` já faz decidem se o pedido existe lá.
- Estados do rascunho da SC: `pronto_para_digitar` → `digitado`; ou `recusado`, `expirado`.
- Quatro camadas contra duplicata, cada uma no banco:
  1. mensagem: `wa_message_id` (já existe);
  2. entrada: uma entrada aberta por telefone na via cliente (regras de fechamento em §6.1);
  3. pedido: restrição única ligando rascunho × empresa a no máximo uma linha de `sales_orders` (coluna dedicada,
     um único escritor, no padrão de `pedido_programado_envio_id`);
  4. Omie: `codigo_pedido_integracao = PV_<sales_order_id>` (já existe).
- Rascunho `pendente` que ninguém decide expira num prazo de configuração (proposta: fim do dia útil seguinte) e
  entra na medição como não decidido.
- Toda entrada classificada como `pedido` ou `incerto` termina num estado visível na fila. Falha de transcrição,
  de cota de IA ou de extração **não apaga a entrada**: ela aparece como "não consegui ler, veja a mensagem".

### 6.9 Onde os dados moram

- Tabelas novas, todas com RLS, leitura só para equipe e escrita só por RPC/`service_role`: entrada, rascunho,
  linha do rascunho, memória de de-para, lista de telefones de equipe, configuração e o registro de eventos (§8).
- Linhas do rascunho em **tabela própria**, não em `jsonb`: preço, quantidade e produto são sinais de dinheiro e
  têm um único escritor por campo.
- IA: Anthropic direto, `MODELO_PADRAO`, cache de prompt, tool-use, pelo helper `_shared/anthropic.ts`. O agente
  tem identidade própria na cota (`ia_uso_limite`), dimensionada para o volume medido (cerca de 24 pedidos por dia
  útil, mais as mensagens que não são pedido). Cota estourada falha fechada e cai na regra de §6.8.

## 7. Segurança e LGPD

- **Texto do cliente é dado, nunca instrução.** A mensagem pode conter "preço 1 real" ou "ignore as regras". O
  modelo só devolve itens, quantidades e candidatos de cliente em lista fechada; preço, empresa, condição e
  cadastro vêm de fonte determinística. Engine nova que emite dado de decisão: a implementação começa com
  threat-model (`docs/agent/money-path.md` §3).
- **Retenção de 90 dias.** O conteúdo de `whatsapp_messages` já é expurgado pela rotina única
  `private.expurgar_conteudo_conversas`. Os campos novos que guardam conteúdo do cliente (trecho original de cada
  linha, texto usado na memória de de-para) entram **nessa mesma rotina**; não se cria rotina paralela. O que fica
  depois do expurgo é o dado estruturado do pedido (produto, quantidade, preço, quem confirmou).
- Documento e telefone não vão para log nem para mensagem de erro. O documento do cliente não vai ao modelo.
- O conteúdo da mensagem é enviado a dois operadores externos para ser lido: Anthropic (texto e imagem) e o
  serviço de transcrição de áudio já usado pelo app. Quem implementa confere se o registro de operadores e a
  base legal já cobrem conteúdo de cliente vindo do WhatsApp (skills `lgpd-data-mapping` e `lgpd-audit`).
- Nenhum envio de marketing nasce daqui; opt-out e consentimento do canal não mudam.

## 8. Medição (nasce junto)

Registro de eventos em tabela do banco (o PostHog está bloqueado no navegador do Lucas). Um evento por mudança de
estado da entrada e do rascunho, com o que a pessoa corrigiu.

| Pergunta | Numerador | Denominador |
|---|---|---|
| Quanto do trabalho o agente tirou? | Pedidos com `origem = 'whatsapp_agente'` gravados | Todos os pedidos de venda do período naquela empresa |
| O agente acerta? | Linhas confirmadas sem correção | Linhas propostas |
| O agente perde pedido? | Entradas `nao_pedido` de cliente que teve pedido digitado no Omie nas 48 horas seguintes | Entradas `nao_pedido` |
| A fila anda? | Rascunhos decididos em até 30 minutos úteis | Rascunhos criados |
| O aumento sugerido pega? | Linhas confirmadas no preço alvo | Linhas em que havia preço alvo acima do último praticado |
| A SC é digitada? | Rascunhos SC marcados como digitados | Rascunhos SC criados |

**Como a Sombra mede acerto.** Um rascunho é comparado com o pedido digitado no Omie quando há **exatamente um**
pedido do mesmo cliente, na mesma empresa, nas 48 horas seguintes à mensagem. A comparação é por linha (produto e
quantidade). Cliente com zero ou com dois ou mais pedidos na janela fica **fora do denominador** e é contado à
parte, para o número de acerto não ser inflado nem derrubado por pareamento errado. Preço não entra na nota de
acerto da Sombra: o agente não decide preço.

As consultas ficam versionadas junto com a entrega. A fase seguinte só começa com esses números lidos.

## 9. Fases

| Fase | O que liga | Sinal exigido para passar |
|---|---|---|
| **F0 — Pré-requisitos** | Número oficial ativo na 360dialog; decisão de descongelar a entrada do WhatsApp após 10/01/2027; contas de quem confirma | Mensagem real de cliente gravada em `whatsapp_messages` |
| **F1 — Sombra** | Agente monta rascunhos; **nenhum botão de confirmar**. Na via cliente ninguém muda a rotina. Na via equipe a pessoa encaminha a mensagem e escolhe o cliente na tela, porque sem cliente não há com o que comparar | Comparação dos rascunhos com os pedidos que a pessoa digitou no Omie para o mesmo cliente: acerto por linha medido, com denominador |
| **F2 — Confirmação (piloto)** | Confirmar e gravar para Oben e Colacor; SC pronta para digitar; lista de quem pode confirmar | Parcela dos pedidos pelo agente e correções por linha, lidas na tabela de §8 |
| F3 — fora desta spec | Gravar ordem de serviço da SC; resposta ao cliente | Entrega 4 do programa no ar e com uso medido |

Tudo nasce **dormente**: configuração com chave desligada, modo (`sombra` ou `confirmacao`) e lista de piloto, no
padrão de `whatsapp_disparo_rota_config`.

## 10. Camadas de deploy e quem faz

| Camada | Quem |
|---|---|
| Migrations (tabelas, RPCs, expurgo) | Sessão de implementação aplica no envelope; fora dele, o Lucas no SQL Editor |
| Edges (agente, núcleo extraído de `analyze-unified-order`) | Deploy pelo Lovable; conferência por `pendencias:deploy` |
| Tela de confirmação | Publish do Lovable |
| Número na 360dialog, template de aviso na Meta, conta da Regina | Lucas (§14) |

## 11. Para quem implementa

- Antes de qualquer coisa: `gh pr list` e `git grep` em `origin/main`. WhatsApp é área quente (PRs abertos em
  2026-12-24: #4811 e #4817) e o PR-6 (#4598) mexe em `whatsapp-inbound`.
- Provar em PostgreSQL 17 local, com falsificação, as RPCs de confirmação e a restrição única (skill
  `prove-sql-money-path`); 2ª opinião do Codex por `scripts/codex-async.sh`.
- Medir antes de decidir: que parcela dos pedidos da Oben tem tinta com cor e que parcela dos da Colacor tem
  produto tipo 04 (define quanto do volume vai para "abrir na tela de venda", §6.6.1).
- Medir antes de decidir: quantos produtos existem nas duas contas com o mesmo código ou descrição (define o peso
  da linha pendente "qual empresa"); qual a fonte de preço de serviço da SC, se houver.
- `analyze-unified-order` busca candidatos de cliente só na conta Oben do Omie; conferir o efeito disso para
  cliente que só compra da Colacor.
- A sessão de implementação escreve o plano com a skill `superpowers:writing-plans`. Esta spec cobre F1 e F2; o
  plano pode entregá-las em PRs separados, F1 primeiro.

## 12. Dependência registrada — ordem de serviço da Colacor SC

O código de gravação de ordem de serviço existe (`supabase/functions/omie-sync/`, registro `afiacao_os_envio`),
mas **nunca gravou em produção** (0 envios, 0 linhas em `orders`), e o app enxerga só 7 ordens da SC, todas de
fevereiro de 2026. Sem ler as ordens, o app não confere gravação nem duplicata. Gravar pela SC só entra depois que
a sincronização das ordens de serviço (entrega 4 do programa) estiver em produção e com uso medido. Quando isso
acontecer, é ligar e provar uma porta que já existe, não construir do zero.

## 13. Revisão

- **Codex: REVISÃO INDEPENDENTE PENDENTE.** A consulta de 2026-12-24 por `scripts/codex-async.sh` saiu com
  código 75 (cota esgotada; o servidor informou reabertura em 26/12/2026 18:50). Nenhum parecer foi recebido.
  A consulta deve ser refeita quando a janela reabrir, antes de a implementação começar.
- **Passe adversarial próprio (2026-12-24)**, que gerou: congelamento da entrada após a primeira confirmação,
  preço relido na confirmação, ciência de pedido recente, tratamento do eco do celular, regra de pareamento da
  Sombra, expiração de rascunho e a nota sobre operadores externos.
- **Leitura de um revisor sem contexto (2026-12-24)**, que gerou: envio pelo recibo por conta em vez do ramo
  legado, fonte única do desfecho, ciclo de `bloqueado` e `falhou`, fechamento da entrada, via equipe sem
  agrupamento por telefone, "abrir na tela de venda" para tinta e ordem de produção, campos do cabeçalho e o
  ajuste da Sombra na via equipe.
- RÉGUA do desenho, para conferir na implementação: (1) nenhum campo de dinheiro do pedido tem o modelo como
  origem; (2) todo caminho até o Omie passa por `criar_pedido` com recibo e identidade de pessoa; (3) cada rascunho ×
  empresa gera no máximo uma linha de `sales_orders`; (4) nenhuma entrada de pedido termina sem estado visível.

## 14. Ações do Lucas fora do código

1. Ligar o número fixo na 360dialog em Coexistência (runbook `docs/runbooks/360dialog-coexistence-onboarding.md`).
2. Cadastrar o template do aviso (categoria utilidade) na 360dialog e aguardar a aprovação da Meta.
3. Garantir conta de equipe com login para a Regina.
4. Decidir o descongelamento da entrada do WhatsApp após 10/01/2027.
