# Agente de pedido de venda por WhatsApp — Oben, Colacor e Colacor SC (design)

> Desenho v6, 2026-12-25 (cinco pareceres independentes do Fable: v1 e v2 reprovadas, v3 aprovada com ressalvas, v4 reprovada só no texto do piloto, v5 aprovada com ressalvas; §13). **Na v4 o piloto finaliza todo pedido na tela de venda; a confirmação direta de §6.6 fica adiada.** **Money-path.** Só desenho: nenhuma linha de código de produto nasce deste documento.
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

**Ressalva da v4 em diante.** O piloto (F2a, decisão 8) **usa** a tela de venda para finalizar. O que continua
valendo deste parágrafo é "nunca digitar": a pessoa chega à tela com cliente, itens e quantidades prontos. Se a
tela se mostrar o gargalo, é isso que a F2a mede e é o que justificaria a F2b.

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
8. **O piloto finaliza todo pedido na tela de venda** (2026-12-25, depois da segunda opinião do Fable). O
   rascunho do agente abre `/sales/new` com o carrinho montado e a pessoa conclui por lá, com o preço, as travas
   e o recibo que a tela já tem. O botão "confirmar" direto na tela do agente (§6.6) **não é construído agora**:
   vira a fase F2b, só se a fricção medida na F2a justificar (§9).
9. Fora desta entrega, em sessões próprias: baixas/conciliação financeira; reposição dos 11 fornecedores; pontos
   cegos de sincronização (entrega 4 do programa, que inclui as ordens de serviço da SC).

## 3. Suposições minhas (não foram decididas; derrubar antes de implementar)

- **S1 — Quantas pessoas digitam hoje** não foi informado. O desenho não depende disso.
- **S2 — Conta da Regina.** Se ela ainda não tiver conta de equipe com login, criar é pré-requisito da F2.
- **S3 — O agente não conversa com o cliente.** Nenhuma resposta automática sai para o cliente nesta entrega; a
  conversa continua sendo da pessoa, no celular (modo Coexistência).

## 4. Objetivos, não-objetivos e o que seria fracasso

> **Na F2a**, onde este capítulo diz "confirmar um rascunho grava o pedido no Omie", leia "abrir o rascunho na
> tela de venda e finalizar por lá". Os objetivos e os fracassos são os mesmos.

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
- **Eco do celular.** Em Coexistência, o que a pessoa responde pelo celular também chega ao webhook. O parser de
  hoje só lê `value.messages` e não compara o remetente com o número da conta
  (`whatsapp-inbound/index.ts:92`). Regra: mensagem cujo remetente é o próprio número da conta nunca abre entrada
  nem vira item. **Como o eco, o histórico e a mídia chegam não foi verificado**; provar com mensagem real é
  pré-requisito da F1 (§9).
- **Mensagem velha.** Reentrega após queda e o histórico trazido na ativação da Coexistência viriam como pedidos
  que já foram digitados. Mensagem cujo horário de origem é mais velho que um limite de configuração no momento
  da ingestão **não abre rascunho confirmável**; entra na fila como "mensagem antiga, veja".
- **Telefones de quem confirma** (Lucas, Regina) ficam fora da via cliente: a resposta deles ao aviso não pode
  abrir entrada com alguém da equipe como cliente.
- **Mídia que o agente não lê** (PDF, vídeo e os demais tipos, que hoje viram `system`) cai em "não consegui ler,
  veja a mensagem", nunca em `nao_pedido`.
- **O que acorda o agente.** `whatsapp-inbound` não muda, então a spec nomeia o gatilho: um cron dedicado varre
  as mensagens de entrada ainda sem entrada. E nasce com sentinela: **mensagem de entrada sem entrada há mais de
  N minutos** aparece na própria fila e no Sentinela. Sem isso, cron morto deixaria pedidos invisíveis.

### 6.2 É pedido?

O agente classifica cada entrada em `pedido`, `nao_pedido` ou `incerto`. Aqui o erro barato é o falso pedido (vira
um rascunho que a pessoa descarta) e o erro caro é o pedido perdido. Por isso `incerto` **entra na fila** como
"veja esta mensagem", e `nao_pedido` fica registrado e consultável. Como um texto pode induzir o modelo a
responder `nao_pedido` e esconder o pedido, todo `nao_pedido` de telefone de cliente conhecido aparece num resumo
diário na fila. Esta é a única etapa em que o agente pende
para o lado de agir; ela não escreve nada fora do app.

### 6.3 Cliente

- Via cliente: `whatsapp_cliente_do_telefone`. Até a v3 esta spec dizia que ela só devolve cliente com titular
  único; **deixou de ser verdade em 24/12** (`20261224140000_whatsapp_escolha_e_aceite_na_linha.sql:76-110`, que
  entrou na `main` depois da base desta spec): sem titular único, ela devolve o cliente que a equipe **escolheu**
  para aquela linha, enquanto a escolha valer. Telefone compartilhado é comum (19% dos clientes,
  `docs/agent/telefonia.md`), e ali quem pediu pode ser outro. Regras:
  - o rascunho mostra a **origem** do cliente: "titular único" ou "escolha da equipe em <data>";
  - na origem "escolha da equipe", o cliente vem preenchido mas **exige confirmação explícita** antes de liberar
    "abrir na tela de venda";
  - telefone desconhecido, ou compartilhado sem escolha vigente: cliente **vazio**, a pessoa escolhe.
  O agente nunca escolhe entre candidatos.
  - A função devolve só o identificador do cliente; mostrar a origem exige **leitura nova**.
  - **Titular único também pode estar errado:** o titular vem de `profiles.phone`. Um comprador ou contador que
    atende duas empresas e está cadastrado em uma só vira o cliente errado sem pedido de confirmação. A fila
    mostra o **nome do contato no WhatsApp** ao lado do nome do cadastro, para a diferença saltar aos olhos.
- **Mensagem sem horário é tratada como antiga.** `wa_timestamp` é gravado mas pode ser nulo
  (`20261224140000:443-445`; `whatsapp-inbound/index.ts:153,201`); a regra de mensagem velha de §6.1 não pode
  deixá-la passar.
- O cliente no app é um `user_id` canônico. O cadastro do cliente em cada empresa **não** é decidido pelo agente:
  `criar_pedido` já deriva a identidade Omie pelo documento na conta do pedido e recusa quando é ausente, ambígua
  ou divergente. Cliente sem cadastro naquela empresa aparece no rascunho como pendência "sem cadastro nesta
  empresa", para a pessoa resolver fora do agente.
- Os usuários `@placeholder.local` sem `profiles` são aliases fiscais legítimos. O agente não cria, não funde e
  não apaga cadastro.

### 6.4 Itens e separação por empresa

> **O que do núcleo `analyze-unified-order` o agente reaproveita, e o que não.** Conferido no código: o núcleo
> faz o **oposto** desta seção em dois pontos. O prompt manda devolver um só quando o código existe nas duas
> contas, porque "o sistema escolhe a empresa pelo estoque" (`prompt-sistema.ts:111`; troca em
> `index.ts:1207-1240`, `escolha-conta.ts`), e item não casado sai com `account: 'oben'` e `quantity: 1` por
> padrão (`index.ts:1195-1197`). O histórico do cliente que ele usa lê `orders`/`order_items`
> (`index.ts:612-622`), que estão vazias.
> - **Reaproveita:** catálogo ativo, ranking de candidatos, leitura de imagem, `omie_servicos`, o formato de saída.
> - **Não reaproveita:** a escolha de conta por estoque e os dois padrões. No agente, produto nas duas contas é
>   linha **pendente**; quantidade ausente fica **nula**, nunca 1; o histórico vem de `sales_orders.items`.
> - **O comportamento da edge da tela não muda; o arquivo muda** (a v5 dizia que a edge não mudava). O núcleo está
>   dentro do handler, que exige JWT de usuário (`index.ts:305-1589`). Sem duplicar, o caminho é refatorar o
>   handler numa função parametrizada: teste de caracterização **antes** da extração, depois bump de `VERSAO`,
>   fingerprint e deploy. É caminho crítico da **F1**. O formato de saída ganha quantidade nula e candidatos nas
>   duas contas, que hoje não tem.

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

> **Na F2a** preço, condição, vendedor, crédito e estoque são os da tela de venda, sem ramo novo. As linhas
> desta seção que falam em "forçado pela edge" e em recusar condição "999" são da **F2b**. Na F2a, condição
> vazia segue o que `/sales/new` já faz hoje (**não verificado** se a tela a exige; conferir na F0, porque sem
> exigência ela vira "999" na edge).

O agente não calcula nem inventa nenhum destes. Regra geral: **ausente fica ausente e bloqueia a confirmação**.

| Dado | De onde vem | Se faltar |
|---|---|---|
| Preço unitário | **Fonte única: `precoPartida` da tela de venda** (§6.5.1) | Linha pendente; a pessoa digita o preço e isso fica registrado como preço informado por ela |
| Preço escrito pelo cliente na mensagem | Só exibido ao lado, como "cliente mencionou" | Nunca vira preço do rascunho |
| Condição de pagamento | Sugestão pela última condição do cliente naquela empresa (`sales_orders.condicao_parcela_codigo`) | Pendente. Ver "999" abaixo |
| Vendedor | **O que `criar_pedido` vai usar: o do cadastro do cliente naquela conta** (`omie-vendas-sync/index.ts:3680`). A pessoa não escolhe: o código enviado no corpo é ignorado pela edge | Cadastro sem vendedor é pendência, resolvida no cadastro; senão o pedido sairia sem vendedor (`index.ts:2535-2537`) |
| Endereço de entrega | Só do cadastro do cliente | Pendente. Endereço escrito na mensagem aparece como "cliente mencionou" |
| Crédito, estoque (ATP), tintométrico, item ativo, preço > 0 | As travas de `criar_pedido`, na ordem em que já rodam. **O ATP da Oben em modo de bloqueio, forçado pela edge** (§6.6, item 3) | O bloqueio aparece no rascunho com o motivo; não existe botão de contornar. Falta de estoque só passa com backorder autorizado pela pessoa, com motivo |

**Condição "999".** Hoje a condição chega à edge pelo corpo da chamada e, vazia, vira `"999"`
(`parcelaEfetiva`, `omie-vendas-sync/revisao-credito.ts:41-50`); a conferência contra o recibo só avisa, depois do
envio. Portanto dizer "o agente exige condição explícita" não basta. A garantia tem de estar na edge (§6.6): para
linha com o elo do agente, condição vazia **recusa**.

**Padrões herdados da tela, que ninguém vê e continuam iguais:** data de previsão igual a hoje, transportadora
(primeiro a do cadastro do cliente, depois a padrão, `index.ts:2545+`), categoria e conta corrente
(`index.ts:2525`, `2547-2550`). É paridade com `/sales/new`, registrada aqui
para não ser surpresa.

### 6.5.1 Inteligência de preço

> **Na F2a** o preço nasce na tela de venda. A extração de `precoPartida` para o servidor, o teste de paridade
> e "a pessoa escolhe qual vale e a escolha fica registrada" são da **F2b**: uma escolha feita na fila não viaja
> para a tela. A fila mostra só **prévia** (último praticado e, se houver, o alvo de repasse), rotulada assim.

Decisão do Lucas: o rascunho traz o que o app já sabe sobre preço, sem regra nova. A v1 desta spec citava duas
fontes diferentes; o parecer mostrou que elas divergem em janela, ordenação e tier. Fica **uma**.

**Preço proposto: `precoPartida`, o decisor único da tela de venda**
(`src/lib/pricing/precoPartida.ts`, chamado por `precoDeNascimento` em `src/hooks/useUnifiedOrder.ts:311-320`;
`nascimento-item.ts` e `precos-praticados.ts` só o descrevem):

1. último preço praticado com aquele cliente nos últimos **180 dias**;
2. senão, tabela × multiplicador do tier do cliente;
3. senão, tabela.

Três detalhes do código que a extração tem de copiar, e o teste de paridade tem de cobrir:

- a janela de 180 dias **não está na RPC**, está no TypeScript; a RPC `get_ultimos_precos_cliente` devolve
  praticado de qualquer idade (`20261001014210_universo_pedidos_preco.sql:284-294`);
- praticado **sem data não é derrubado** pela janela (`precoPartida.ts:51-58`);
- o último recurso é o `valor_unitario` do produto.

`get_ultimos_precos_cliente` exige usuário de equipe por `auth.uid()` (`20261001014210:280-282`), então o cron
do agente não consegue chamá-la. A implementação cria uma **leitura própria para o servidor, com a mesma
consulta**. Ela não canonicaliza os dois cadastros do cliente do grupo, e a RPC do repasse canonicaliza
(`20261020233000:700-709`); a diferença é mantida, por paridade com a tela, e fica registrada.

- Essa lógica é extraída para o servidor, vigiada por teste de paridade com a tela (padrão
  `whatsapp-nucleo.parity.test.ts`). `get_whatsapp_proposta_cotacao` **não** é usada: ela aceita praticado de
  qualquer idade e ignora o tier.
- **Paridade com a trava da tela** (`bloqueioDePrecoNoFechamento`, `precos-praticados.ts:88-127`). A v2 dizia que
  todo preço de tabela exige um clique por linha; isso não existe na tela e seria regra nova, contra a decisão 6.
  O que a tela faz, e o agente repete:
  - a **leitura** do praticado falhou → a linha fica "sem leitura" e **pendente**, até a leitura voltar ou a
    pessoa aceitar o preço de tabela (equivalente de `:101-106`);
  - a leitura deu certo e o cliente não tem praticado daquele produto → vale a tabela, mostrada com a origem
    ("tabela" ou "tabela × tier"), **sem clique extra**.
- Sem leitura fica "sem leitura", nunca R$ 0,00.

**Aumento sugerido (preço alvo de repasse): informação adicional, com três limites reais**

A tela de venda **não** propõe preço alvo de repasse; hoje só a ficha de ligação o mostra
(`SecaoPreco.tsx`, RPC `venda_preco_alvo_comprador`). Para o rascunho mostrar:

- **Só Oben.** A RPC é fixa em `empresa = 'oben'` (`20261020233000_venda_cliente_repasse.sql:730`). Na Colacor
  não existe aumento sugerido até que exista repasse aprovado para ela, o que está fora desta entrega.
- **Só com repasse aprovado pelo founder e vigente.** O agente não inventa percentual.
- **Quem lê.** A RPC atual exige usuário de equipe com acesso à carteira daquele comprador; chamada pelo servidor
  falha, e a Regina pode ser recusada como "fora da carteira". A implementação cria uma RPC de leitura própria
  para a fila do agente, com o mesmo contrato **sem custo**, restrita a quem pode confirmar.

Na linha com alvo vigente acima do preço proposto, a tela mostra os dois e destaca a diferença; a pessoa escolhe
qual vale e a escolha fica registrada. Essa comparação é da tela do agente: a RPC atual só devolve linha quando
o "último preço" **dela** é menor que o alvo (`:734`), então a leitura própria tem de devolver o alvo vigente
sempre, e a tela compara com o preço proposto. A **faixa de margem** tem quatro valores (`:741-744`): saudável,
apertada, crítica e **neutra, quando o custo não está fresco**; a neutra aparece como "sem leitura de margem",
nunca como saudável. É a do alvo e só aparece nessas linhas. O "último preço" que vem junto do alvo tem definição própria (`_venda_repasse_base`) e
aparece com rótulo próprio, para não ser confundido com o praticado de 180 dias. Quem confirma nunca vê custo.

### 6.6 Confirmação

> **Lido na v4.** A tela, a fila, o lado a lado e o aviso D0–D+2 descritos aqui valem desde a F2a. **Tudo o que
> trata do botão "confirmar" que grava direto no Omie — RPC em rodadas, edge ignorando o corpo, ATP forçado,
> volumes no recibo, marca `confirmado_no_agente` — é a F2b, adiada** (decisão 8). Na F2a a única ação que leva
> ao Omie é "abrir na tela de venda" (§6.6.1). O texto da F2b fica registrado como ponto de partida, com os
> problemas em aberto listados em §6.6.2; ele **não** está pronto para implementar.

- Tela nova, fora das rotas congeladas (`/whatsapp`, `/rota`): proposta `/vendas/pedidos-whatsapp`. Só equipe.
  Tem de funcionar bem no celular: é por onde a Regina vai abrir o link do aviso.
- Mostra, lado a lado, **o que o cliente mandou** (texto, transcrição do áudio, imagem) e **os rascunhos, um por
  empresa**. Cada rascunho mostra cliente, itens, quantidades, preços com a origem de cada um, condição, vendedor,
  endereço, total e pendências.
- Ações por rascunho: **confirmar**, **corrigir** e **recusar com motivo**. Trocar cliente ou empresa de uma linha
  rederiva preço, vendedor e condição e sobe a versão.
- A tela mostra os pedidos do mesmo cliente naquela empresa de **D0 a D+2 em dias civis**. O pedido sincronizado
  do Omie só tem data, sem hora (`index.ts:1603-1614`), então não dá para saber se foi digitado antes ou depois
  da mensagem no mesmo dia; por isso é aviso com ciência marcada, não trava.

**Dois objetos diferentes, que a v1 chamava pelo mesmo nome**

- **Rascunho do agente:** montado pelo servidor, sem dono, nas tabelas do agente.
- **`pedido_rascunho` do recibo por conta:** o objeto que a tela de venda usa desde 2026-12-07. Tem dono
  (`auth.uid()`), exige `cap_pedido_escrever` e não tem ramo de servidor
  (`20261211090000_recibo_b12_nao_visto_sem_janela.sql:67,80-82`). A edge recusa recibo cujo dono não é o usuário
  da chamada (`index.ts:3401-3403`).

Logo, o `pedido_rascunho` **nasce na confirmação, sob a identidade de quem confirma**. Um por rascunho do agente ×
empresa, com chave determinística.

**O que a pessoa confirma é o que vai ao Omie — garantido no servidor, não no navegador**

1. **Confirmação sob o JWT de quem confirma, em rodadas.** A v2 dizia "uma RPC, numa transação"; não fecha com
   o recibo, que responde por **decisão**, não por exceção, e grava o aviso antes de devolver.
   - **Rodada 1 — validar e abrir o envelope.** A RPC:
     - exige versão vista = versão atual e zero pendências;
     - recusa se chegou mensagem nova **na mesma entrada ainda aberta** (o cliente mandou "são 20, não 10" e a
       versão vai subir). Mensagem posterior que caiu noutra entrada, ou em entrada já congelada, **não recusa**:
       aparece ao lado do rascunho e exige ciência marcada de quem confirma, registrada. (A v2 recusava sempre, o
       que travava para sempre o rascunho da Colacor depois de confirmada a Oben e de um "obrigado" do cliente.)
     - recusa quando o cliente do pedido é o próprio usuário que confirma;
     - relê o preço por `precoPartida`; preço de fonte determinística que mudou, ou alvo de repasse revogado ou
       vencido desde a tela, recusa, sobe a versão e mostra antes e depois;
     - chama `abrir_ou_retomar_rascunho` com a chave determinística.
     Se a resposta for `indeterminado`, a RPC **retorna e commita, não lança**: o aviso que o recibo gravou em
     `pedido_recibo_ciencia` tem de sobreviver, senão `ciente_do_anterior` atualiza zero linhas e o segundo clique
     nunca destrava (`20261211090000:161-166`, `214-217`; `20261209120000_recibo_b9_pedido_anterior_ciencia.sql:313-316`).
     A tela então resolve — `resolver_recibo` é ação da **edge**, com consulta ao Omie (`index.ts:3357-3364`), não
     cabe em transação SQL — ou mostra o aviso, chama `ciente_do_anterior` com a mesma chave, e repete a rodada.
   - **Rodada 2 — só com o envelope aberto.** A RPC insere a linha de `sales_orders` com itens, preços, documento
     e a marca `confirmado_no_agente`, **lidos das tabelas do agente**, e chama `preparar_envio` com linhas e
     condições lidas do rascunho do agente. A ordem é obrigatória: `preparar_envio` exige
     `sales_orders.checkout_id` = id do `pedido_rascunho` (`20261208120000_recibo_b5_saida_do_beco.sql:210-213`).
     Qualquer decisão de `preparar_envio` diferente de `enviar` ou `reenviar_mesma` (`sem_vinculo_cliente`,
     `conflito_cliente`, `resolver_antes`, `ja_enviado`; `:173,178,247-254`) **aborta a inserção com exceção** e
     vira pendência visível.
   - A implementação entrega a **tabela decisão → ação** das duas RPCs do recibo antes do código.
   - **A chave determinística** não pode ter formato de uuid (cairia no ramo legado, `20261211090000:109-113`),
     tem de 8 a 120 caracteres e é única **por vendedor** (`20261203230000_pedido_recibo_por_conta.sql:218-219`);
     proposta: `agente:<id do rascunho>:<empresa>`. Como é por vendedor, duas pessoas abrem envelopes distintos
     para o mesmo rascunho; quem impede o segundo pedido é o índice único do elo em `sales_orders` (§6.8).
   - A linha tem de gravar `sales_orders.items` no formato que a tela grava (`itemsPayload`,
     `submitOrder.ts:326-346`): o claim conferido e o ATP leem a linha.
2. **O navegador chama `criar_pedido` com `sales_order_id`, `recibo_id` e, só quando a pessoa autorizar na tela do
   agente, `atp_backorder` (decisão humana, com motivo).** Nenhum outro campo de pedido sai dele.
3. **A edge, para linha com a marca `confirmado_no_agente`:**
   - lê itens, condição, observação, volumes e ordem de compra do recibo e da linha e **ignora os do corpo**;
   - recusa condição vazia;
   - **força o ATP em modo de bloqueio, independente do corpo.** Hoje o bloqueio só vale se o corpo trouxer
     `atp_capaz: true`; sem a flag a edge roda em modo consultivo — registra, reserva e **não bloqueia**
     (`index.ts:3557-3569`; a tela manda a flag em `submitOrder.ts:447`). Seguir a v2 ao pé da letra criaria
     pedido Oben sem trava de estoque, sem erro e sem teste vermelho. Teste de falsificação obrigatório: chamada
     sem a flag, para linha do agente sem estoque, **tem de bloquear**.

**Onde moram volumes, ordem de compra e observação.** Hoje `quantidade_volumes`, `ordem_compra`,
`dados_adicionais_nf` e `numero_pedido_cliente` vivem **só no corpo** da chamada (`submitOrder.ts:443-444`;
`index.ts:3377`, `3685-3686`); não existem no recibo nem na linha. Para linha do agente passam a ser chaves de
`pedido_recibo_conta.condicoes` (jsonb, ao lado de `codigo_parcela`), o que os põe na `marca` e os congela com o
recibo; a edge lê de lá. A ordem de compra vai para **cada item** do pedido no Omie, não para o cabeçalho
(`index.ts:2515-2516`).

**Pontos em que a edge hoje consome o corpo e que mudam para linha do agente** (lista de trabalho, não exaustiva):
`items` obrigatório (`index.ts:3379`); `itensConferemComRecibo(items, …)` (`:3438`); `assertOmieItemPricesValid` e
`assertOmieItemsAtivos` (`:3443-3444`); `mesmosItensDeEnvio` (`:3482`); `parcelaEfetiva(codigo_parcela)` e
`registrarRevisao` (`:3510-3517`), de onde sai a parcela que vai ao Omie (`:3683`).

**Fechar o ramo antigo.** `criar_pedido` aceita chamada de servidor e, sem `recibo_id`, só recusa quando
`recibo_exigido` é verdadeiro. O precedente `pedido-programado-enviar` envia exatamente assim, sem recibo, sem
vendedor e com condição opcional (`pedido-programado-enviar/index.ts:346-365`). Para o agente:

- `recibo_exigido` já é verdadeiro, por construção, para toda linha cujo `checkout_id` é um `pedido_rascunho`
  (`20261207200000_recibo_b4a_ocupante_terminal_checkout_legado.sql:341-346`), que é o caso da linha do agente;
  estendê-lo pela marca do agente é **defesa extra**, não a única;
- a edge recusa `criar_pedido` de linha do agente quando quem chama não é uma pessoa;
- com a flag do recibo por conta desligada, `preparar_envio` lança 55000 (`20261208120000:139-141`): o agente
  **falha fechado**. "Abrir na tela de venda" cairia no caminho legado com a referência do agente; a edge recusa
  esse caso também, em vez de enviar sem recibo.

Isso se prova com falsificação (PG17 e teste da edge), não com disciplina.

**Guardas do recibo que a tela do agente tem de implementar.** Abrir um envelope novo para o mesmo vendedor e
cliente devolve "indeterminado" quando há tentativa anterior despachada, ou pedido anterior no Omie ainda não
visto (`20261211090000:149-231`). É o caso normal do agente: Oben e Colacor da mesma entrada confirmadas em
sequência, ou cliente recorrente. A tela precisa das chamadas `recibo_visto`, `recibo_pendente_mostrado`,
`ciente_do_anterior` e `resolver_recibo`, senão a segunda confirmação trava.

- **Um envelope por rascunho × empresa, com um clique a mais assumido.** A tela de venda usa um `pedido_rascunho`
  por checkout com as contas pretendidas (`submitOrder.ts:287-308`). O agente não pode: o envelope tem dono, e
  Oben e Colacor da mesma entrada podem ser confirmadas por pessoas diferentes, em horas diferentes. O custo é
  que a segunda confirmação recebe o aviso de "pedido anterior no Omie" causado pela primeira; é esperado.
- **As guardas são por vendedor + titular** (`20261211090000:155,194`). Com duas pessoas confirmando, o pendente
  de uma **não** para a outra. Entre pessoas, a defesa é o índice único do elo (mesmo rascunho) e o aviso
  D0–D+2 (pedidos diferentes do mesmo cliente), que por isso inclui linhas locais ainda sem `omie_pedido_id`.
- **Duas permissões.** `abrir_ou_retomar_rascunho`, `preparar_envio`, `recibo_visto` e `ciente_do_anterior`
  exigem `cap_pedido_escrever`; a lista de quem pode confirmar no agente é um segundo portão. A pessoa precisa
  dos dois, e a F0 confere que a conta da Regina os tem.

`preparar_envio` também exige o
vínculo do cliente em `omie_customer_account_map` (`20261208120000:168-174`), que é fonte diferente da derivação
por documento; cliente sem esse vínculo é a pendência "sem cadastro nesta empresa".

**O desfecho tem uma fonte só:** a linha de `sales_orders` e o recibo. O rascunho do agente **deriva** o estado
dali.

As três travas de `submitOrder` que só existem no navegador:
- cliente nunca é o vendedor → RPC de confirmação;
- modo cliente não vende Oben → não se aplica (só equipe confirma), e a RPC recusa quem não é equipe;
- envelope de reenvio guardado no navegador → substituído pelo recibo e pelo elo único no banco.

### 6.6.1 "Abrir na tela de venda" — o caminho do piloto (F2a)

**Na F2a todo rascunho de produto usa este caminho**, não só os casos listados abaixo. Motivo: é a única porta
que existe e já roda, com o motor de preço nativo (`precoDeNascimento`, sem cópia no servidor nem teste de
paridade), as travas de crédito e estoque como estão, e o recibo por conta estreando pelo fluxo para o qual foi
desenhado. O que o agente tira da pessoa na F2a é ler a mensagem, achar o cliente, casar os produtos, separar por
empresa e montar o carrinho; o que fica com ela é conferir e finalizar na tela que já conhece.

O que a F2a precisa, e não mais que isto:

- **Carrinho montado.** O rascunho × empresa abre `/sales/new` com cliente, itens e quantidades preenchidos. O
  preço **nasce na tela**, pelo motor dela; o preço mostrado na fila do agente é só prévia e pode diferir (a
  fila diz isso). Data combinada, observação e ordem de compra que o cliente mencionou chegam como sugestão a
  aceitar, não preenchidas.
- **Uma ida à tela por entrada, com Oben e Colacor juntas** (escolha desta sessão; a v4 dizia "uma empresa por
  vez", o que não bate com a tela). `/sales/new` usa um só checkout para as duas contas
  (`useUnifiedOrder.ts:1138`) e `submitOrder` grava uma linha para `oben` (`submitOrder.ts:368`) e outra para
  `colacor` (`:562`). Cada linha leva a marca do rascunho da **sua** conta. O ramo `afiacao` da tela (`:876`)
  não recebe nada do agente: serviço da SC segue "pronto para digitar" (§6.7), e a tela aberta pelo agente não
  oferece incluir serviço.
- **Só com carrinho vazio.** O precedente é "repetir pedido" (`?repeat=<sales_order_id>`,
  `src/pages/UnifiedOrder.tsx:227-294`): vários itens, guarda de cliente trocado, guarda de conta e fila de tinta.
  Ele **soma** ao carrinho que já estiver na tela (`:281-284`), e a tela restaura rascunho local (`:319+`). O
  rascunho do agente só é aplicado com carrinho vazio; havendo carrinho ou rascunho local, a tela pergunta e
  nunca soma.
- **Pendências.** A tela abre com as linhas resolvidas e lista as pendentes ao lado, para a pessoa incluir à mão.
  Quantidade nula nunca vira 1 no carrinho: a linha entra na lista de pendentes.
- **Evento `aberto_na_tela`.** Abrir grava, por RPC, quem abriu, quando e em que aparelho. Serve à medição (§8)
  e ao aviso "aberto por <pessoa> há N minutos" para a segunda pessoa.
- **A marca `finalizado_na_tela`** e o índice único, descritos abaixo.
- **A marca viaja no envelope, e não depende do insert.** A v4 dizia "a marca nasce no insert"; há um caminho em
  que o insert não acontece. Com o recibo por conta, um envelope pendente do mesmo cliente naquele navegador é
  **reusado** mesmo com carrinho diferente (`useUnifiedOrder.ts:1150-1153`), a metadata dele é congelada na
  criação (`:1179-1204`), e se a linha `(checkout, conta)` já existe `ensureSalesOrderRow` faz UPDATE por lista
  de colunas em vez de inserir (`idempotency.ts:123-158`). O pedido iria ao Omie **sem a marca** e o rascunho
  ficaria aberto para ser finalizado de novo. Regra (escolha desta sessão, a mais simples das duas possíveis):
  **se já existe envelope pendente ou linha sem a marca para aquele cliente, a tela recusa abrir o rascunho do
  agente** e diz qual pedido resolver antes. A referência ao rascunho é congelada no envelope como os campos de
  origem já são (`origem.ts:21-33`).
- **A marca carrega a versão do rascunho.** Mensagem nova do cliente entre abrir e enviar ("troca a 80 pela
  100") reprocessa a entrada (§6.1); o trigger recusa a linha cuja versão não é a vigente, com "chegou mensagem
  nova, reabra". **Na F2a, "confirmado" (gatilho do congelamento de §6.1) = linha de `sales_orders` com a marca
  gravada.**
- **Rascunho abandonado.** Abrir e não finalizar não prende o rascunho. Linha criada e nunca enviada aparece na
  fila como "aberto na tela, não enviado", com quem abriu.
- **O índice único NÃO é parcial em `deleted_at`** (a v4 errava). `deleted_at` é a marca de exclusão **em
  curso**: o navegador a grava antes de chamar a edge (`src/components/salesOrders/soft-delete.ts:17-34`), a
  edge pode recusar justamente porque achou o pedido no Omie e o navegador desfaz a marca
  (`omie-vendas-sync/index.ts:4852-4859`). Com índice parcial, nesse intervalo outra pessoa finalizaria o mesmo
  rascunho: dois pedidos no Omie. Exclusão concluída **apaga a linha** (`sales_order_excluir_conferido`), e só
  então o rascunho é liberado. Linha com `deleted_at` preenchido continua ocupando o rascunho e aparece como
  "exclusão em curso".
- **A marca é imutável:** coluna fora do grant de UPDATE, como a da F2b. (Não verificado: se o INSERT de
  `authenticated` em `sales_orders` é por coluna e a coluna nova precisa de grant.)
- **Reenvio só do aparelho que enviou.** Na F2a o reenvio depende do envelope guardado no navegador. Se a Regina
  enviou do celular e falhou, o Lucas não reenvia do computador: ele vê na fila "envio pendente de <pessoa>" e a
  saída é ela reenviar, ou a exclusão do pedido em `/sales`, que confere no Omie antes de apagar.
- **Erro de duplicata legível.** Hoje, se o insert bater no índice único da marca, `ensureSalesOrderRow` procura
  por (checkout, conta), não acha e lança "a linha conflitante sumiu" (`idempotency.ts:164-173`). A mudança trata
  a constraint da marca pelo nome e diz "este pedido do WhatsApp já foi aberto por <pessoa>".
- **Celular.** A Regina abre o aviso no celular. **Não verificado:** como `/sales/new` se comporta em tela
  pequena. É item da F0: testar a finalização de um pedido real pelo celular antes de ligar a F2a; se não servir,
  o aviso leva à fila e a finalização fica para o computador.

**Fechamentos da v6** (revisão da v5; onde um item abaixo contradiz um bullet acima, vale o de baixo):

1. **Onde a referência mora antes do envio.** O envelope só nasce no clique de enviar
   (`useUnifiedOrder.ts:1179-1197`); até lá a referência (rascunho × conta + versão) vive no estado da tela. O
   rascunho local da tela não tem campo para ela (`UnifiedOrder.tsx:319-345` guarda carrinho, cliente,
   observação, ordem de compra e parcelas). Uma recarga da aba no celular seguida de "restaurar rascunho" mandaria
   o pedido ao Omie **sem a marca**, e a segunda pessoa finalizaria o mesmo rascunho. Regra: a referência **faz
   parte do estado do carrinho**, é gravada no rascunho local e restaurada com ele; só cai quando o carrinho é
   esvaziado ou o cliente trocado, e a tela avisa. A checagem de envelope pendente é repetida **no envio**
   (`useUnifiedOrder.ts:1145-1153`), não só ao abrir: se o envelope reusado tem referência diferente da que está
   na tela, o envio é barrado.
2. **"Salvar como orçamento" fica desabilitado na tela aberta pelo agente** (escolha desta sessão para o piloto).
   Orçamento é uma porta até o Omie sem envelope e sem marca: `submitQuote` insere direto em `sales_orders` com
   `status='orcamento'` (`submitQuote.ts:81-88`) e `SalesQuotes` converte chamando `criar_pedido` sem recibo
   (`SalesQuotes.tsx:166`). A alternativa, gravar a marca também no orçamento e herdá-la na conversão, fica para
   depois do piloto.
3. **"Linha sem a marca" tem definição:** linha de `sales_orders` daquele cliente com `omie_pedido_id IS NULL` e
   status de rascunho ou orçamento. Lida ao pé da letra, a frase da v5 pegava todo o histórico do cliente.
4. **Retomar não é recusar.** Envelope cuja referência é **este mesmo** rascunho não recusa abrir: retoma (é o
   caso do sucesso parcial). Só envelope de **outro** pedido recusa.
5. **"Chegou mensagem nova, reabra" não pode virar beco sem saída.** O envelope é comprometido e persistido antes
   do envio (`useUnifiedOrder.ts:1192-1209`) e só o sucesso total o remove (`:1309`). Se o trigger recusa a
   versão, sobraria um envelope com a versão velha e nenhuma linha; reenviar seria recusado de novo e reabrir
   cairia na recusa por envelope pendente. Regra: recusa por versão, **sem linha criada** para aquele envelope,
   **descarta o envelope** (nada foi despachado) e reaplica a versão vigente ao carrinho. O envelope congela o
   id do rascunho; a versão é a das linhas carregadas no carrinho. (Não verificado: o que
   `abrir_ou_retomar_rascunho` faz com o `pedido_rascunho` já aberto nesse descarte, `submitOrder.ts:292`;
   conferir com teste.)
6. **Corrida entre o trigger de versão e o reprocessamento.** Sem lock, o trigger lê a versão v, o cron sobe para
   v+1 e o insert commita com v: a correção do cliente some e o pedido sai errado. O trigger da marca faz
   `SELECT … FOR UPDATE` na entrada; o reprocessamento toma o mesmo lock e reconfere "sem linha marcada" antes de
   subir a versão. É a mesma exigência que §6.6.2 item 1 faz para a F2b.
7. **O estado é por rascunho × conta, não por entrada.** `submitOrder` retorna na falha do insert da Oben antes de
   tentar a Colacor (`submitOrder.ts:387-395`). Se a Regina já gravou a Oben e o Lucas abre a entrada, o insert da
   Oben bateria no índice único e a Colacor nunca sairia. Abrir aplica ao carrinho **só os rascunhos × conta ainda
   sem linha marcada**.
8. **`deleted_at` tem dois sentidos** (a v5 só conhecia um):
   - **em curso:** existe linha em `sales_orders_exclusao_marca` sem desfecho; o servidor desfaz a marca que
     ficou para trás depois de 2 horas (`20261127214433_order_feed_origem_fim_busca_exclusao.sql:19-25`);
   - **baixa permanente:** o cron `omie-pv-exclusao-reconciliar` grava `deleted_at` quando o pedido foi excluído
     direto no Omie, e essa marca nunca é desfeita nem a linha apagada. É estado terminal `excluido_no_omie`: o
     rascunho **não reabre** e **sai do numerador** de §8.
   O índice segue não parcial nos dois casos.
9. **O trigger da marca confere quem insere** contra a lista de quem pode abrir; sem isso a lista seria portão só
   de tela.
10. **Pendência na F2a se resolve na fila**, não na tela: é a escolha na fila que alimenta a memória de de-para e
    a métrica de acerto. A tela abre com o que estiver resolvido; o que a pessoa incluir à mão na tela conta como
    linha acrescentada. "Corrigir" na fila da F2a muda cliente, produto, empresa e quantidade; não rederiva
    preço, vendedor nem condição, que nascem na tela.
11. **Condição de pagamento.** `submitOrder` manda `codigo_parcela … || null` (`submitOrder.ts:421,604`) e não
    achamos exigência na tela. Fica decidido já: **se a tela não exige condição, a F2a não liga** até exigir,
    porque vazia vira "999" na edge.

O que a F2a **não** constrói: RPC de confirmação, ramo novo em `criar_pedido`, ATP forçado, chaves novas em
`condicoes`, extração de `precoPartida` para o servidor (a prévia de preço da fila pode usar a leitura simples do
último praticado, rotulada como prévia), leitura própria do preço alvo de repasse (a tela de venda não o mostra
hoje; ver §6.5.1 — na F2a ele aparece **só na fila**, como informação, se a leitura própria for barata; senão
fica para a F2b).

Os casos que **mesmo na F2b** continuam por este caminho:

`submitOrder` faz no navegador mais do que as três travas listadas ao fim de §6.6. Em vez de reproduzir tudo no servidor, o rascunho
que cair num destes casos **não tem botão de confirmar**; tem **"abrir na tela de venda"**, que leva o carrinho já
montado para `/sales/new`, onde a pessoa conclui com o fluxo completo:

- **Tinta (tintométrico, Oben).** A cor, a fórmula e o preço da tinta nascem no fluxo da tela; o agente não os
  reproduz. Qualquer linha de produto `is_tintometric` cai aqui. (O gate de `criar_pedido` também olha base
  tintométrica sem marcador, `index.ts:2777-2797`; a decisão não depende de contorná-lo.)
- **Produto acabado da Colacor que gera ordem de produção** (tipo 04). A tela cria a ordem de produção junto; sem
  ela a fábrica não enxerga o pedido.
- Qualquer outro comportamento de `submitOrder` que quem implementa encontrar e não conseguir garantir no
  servidor. A regra é: na dúvida, abre na tela de venda.

O pedido concluído assim continua contando como vindo do agente. **São duas marcas distintas**, cada uma com um
escritor só (a v2 usava um elo único, e a regra "edge ignora o corpo" tiraria da tela de venda os volumes, a ordem
de compra e os campos de tinta que os gates leem do corpo, `index.ts:3542-3549`):

- **`confirmado_no_agente`** (só F2b) — gravada só pela RPC de confirmação, **com trigger que recusa a marca
  vinda de qualquer outro escritor** e a coluna fora do grant de UPDATE: hoje o navegador insere em
  `sales_orders` direto e o UPDATE é por lista de colunas (`20260724120000_authz_sales_orders_split_escrita_fu4.sql:147+`). É a única que faz a edge ignorar o corpo e
  forçar as travas (§6.6, item 3).
- **`finalizado_na_tela`** — a referência ao rascunho do agente, gravada pelo insert da própria tela de venda
  (`ensureSalesOrderRow`, `src/services/orderSubmission/idempotency.ts:160-162`, mudança em `submitOrder`) e
  **validada por trigger**: o rascunho existe, é da mesma empresa e do mesmo cliente. O pedido segue o fluxo
  normal da tela, com o corpo valendo.

O índice único cobre as duas: no máximo uma linha de `sales_orders` por rascunho × empresa, de modo que
"confirmar" e "abrir na tela" nunca geram dois pedidos.

**Campos do cabeçalho.** Endereço, telefone, data combinada, volumes, observação e ordem de compra seguem as
mesmas obrigatoriedades da tela. **Nenhum deles vai ao pedido direto do modelo:** endereço vem do cadastro; data
combinada, observação e ordem de compra extraídas da mensagem aparecem como "cliente mencionou" e só entram no
pedido quando a pessoa as aceita (a data vira previsão de entrega e a observação e a ordem de compra vão para a
nota fiscal). A decisão de prazo da Oben é registrada como a tela faz.

### 6.6.2 Problemas em aberto da confirmação direta (F2b)

Achados da segunda opinião sobre a v3, conferidos no código. Nenhum bloqueia a F2a; todos têm de estar
resolvidos no desenho antes de a F2b começar.

1. **Versão não vista.** As validações (versão, pendências, mensagem nova, preço) estão só na rodada 1; se a
   rodada 1 devolve `indeterminado`, o cron pode reprocessar a entrada antes da rodada 2, que gravaria uma versão
   que ninguém viu. O recibo não protege: trava só vendedor + titular e o envelope
   (`20261211090000:91`; `20261208120000:158`). A rodada 2 tem de repetir todas as validações sob
   `SELECT … FOR UPDATE` do rascunho e da entrada, e o cron tem de tomar o mesmo lock.
2. **"Excluir e confirmar de novo" é beco sem saída.** Com chave fixa, `abrir_ou_retomar_rascunho` devolve o
   mesmo envelope (`20261211090000:115-135`) e `preparar_envio` responde `vinculo_mudou` para a linha nova, sem
   filtro de estado (`20261208120000:235-239`). A chave precisa de geração: `agente:<rascunho>:<empresa>:<n>`.
3. **Confirmado e não enviado.** A rodada 2 commita a linha e o recibo `aberta`; quem envia é o navegador. Aba
   fechada entre os dois deixa um pedido que parece feito e não está no Omie, e recibo `aberta` não gera aviso
   (`20261211090000:145-157`). Falta o estado derivado "confirmado sem despacho há mais de N minutos", na fila e
   no Sentinela.
4. **Duplicata com duas pessoas.** Depois de 10 minutos o banco deixa excluir um envio sem conclusão, mesmo que
   o Omie tenha criado o pedido num timeout; a reconfirmação pelo outro usa outra chave `PV_<id>` e o Omie
   aceita. Ou o ramo de `resolver_recibo` para master (só consulta) vira pré-requisito, ou a F2b nasce com um
   confirmador só.
5. **Preço relido no banco.** `precoPartida` é TypeScript; uma RPC SQL não o chama. A linha do rascunho guardaria
   o preço e os insumos da decisão (fonte, data do praticado, tabela, tier, multiplicador), e a RPC só confere
   se algum insumo mudou, devolvendo ao motor TS, que continua único decisor. Falha de leitura do **tier** tem de
   virar "sem leitura", não "tabela" (hoje cai calada em tabela, `useUnifiedOrder.ts:300-302`), e o "hoje" da
   janela de 180 dias é fixado em São Paulo.
6. **Alternativa de diff menor na edge.** Em vez de "ignorar o corpo e reler", a tela do agente monta o corpo a
   partir do recibo e a edge **confere**: parcela do corpo = `condicoes.codigo_parcela` não vazia, e `atp_capaz`
   obrigatório para a marca. Mesma garantia, menos ramos. Avaliar antes de escolher.
7. Miúdos: `ja_enviado` com a mesma marca é "concluído", não exceção; `ciente_do_anterior` só limpa o motivo
   `anterior_no_omie` (o `pendente_anterior` grava `pendente_em`, `20261211090000:161-166`), então a tabela
   decisão → ação separa os dois; a previsão de entrega sai da **linha** (`index.ts:3690`), fora do recibo, e a
   pessoa ainda pode alterá-la pelo navegador entre confirmar e enviar; chamar `recibo_visto` ao mostrar o
   sucesso encerra o envelope de conta única e poupa o aviso na segunda confirmação
   (`20261206230000_recibo_b1c_saidas_terminais_recomposicao.sql:197-207`).

Correção de citação da v3: `dados_adicionais_nf` e `numero_pedido_cliente` não são enviados pela tela
(`submitOrder.ts:443-444` só tem volumes e ordem de compra), e a observação vai para `obs_venda`
(`index.ts:2573`), não para a nota fiscal. "Data de previsão igual a hoje" (§6.5) e "a data combinada vira
previsão de entrega" (§6.6.1) são dois campos diferentes (`data_previsao` e `frete.previsao_entrega`).

### 6.7 Colacor SC — pronto para digitar

- O rascunho da SC lista cliente, serviços (código e descrição de `omie_servicos`) e quantidades, num formato
  pensado para copiar para a tela de ordem de serviço do Omie.
- Não tem botão de gravar. Tem **"marquei como digitado"**, com o número da ordem de serviço opcional, e
  "recusar com motivo".
- Preço de serviço só aparece se houver fonte determinística; senão fica em branco para a pessoa preencher no Omie.

### 6.8 Estados e idempotência

> **Na F2a** os estados do rascunho de produto são: `pendente` → `aberto_na_tela` → `gravado` (linha com a marca
> e `omie_pedido_id`); ou `enviando` (linha com a marca, sem pedido no Omie ainda), `exclusão em curso`,
> `recusado`, `expirado`. `confirmado`, `bloqueado` e `falhou` resolvidos "na tela do agente por quem confirmou"
> e "reenvio usa o recibo congelado" são da **F2b**. Bloqueio de crédito ou estoque na F2a aparece e se resolve
> na tela de venda, como hoje.
>
> **Como derivar (v6).** `enviando`, "aberto na tela, não enviado", "envio pendente de <pessoa>" e bloqueio por
> crédito ou estoque são todos "linha com a marca e `omie_pedido_id` nulo"; o que os separa é o **recibo**: sem
> tentativa despachada / despachada sem conclusão / recusada com motivo. Estados a acrescentar: `bloqueado na
> tela (motivo)`, `excluido_no_omie` (§6.6.1, item 8) e `cancelado no Omie` (a linha gêmea da sincronização vira
> cancelada enquanto a marcada segue gravada; o estado do rascunho lê o par). Rascunho com linha marcada **não
> expira nem pode ser recusado**. Rascunho liberado por exclusão concluída volta a `pendente`, na versão vigente.

- Estados do rascunho de produto: `pendente` → `confirmado` → `gravado`; ou `bloqueado`, `falhou`, `recusado`,
  `expirado`.
- **`bloqueado` e `falhou` se resolvem na tela do agente, por quem confirmou.** A v1 mandava resolver em `/sales`;
  o parecer mostrou que `/sales` não reenvia pedido, e que pedido nascido de recibo só sai pelo dono
  (`recibo-conta.ts:353`; `index.ts:3401`). Regras:
  - reenviar depois de exceção de crédito aprovada, de backorder autorizado ou de falha de comunicação é ação da
    tela do agente, **restrita a quem confirmou**;
  - a tela mostra de quem é o envio pendente;
  - **reenvio usa o recibo congelado**: o preço é o que a pessoa viu ao confirmar, mesmo dias depois. A releitura
    de preço de §6.6 vale só para o momento da confirmação. Se o preço não serve mais, a saída é excluir o
    pedido e confirmar de novo, não reenviar;
  - **só o dono resolve.** `resolver_recibo` recusa quem não é o dono (`recibo-pv.ts:730-731`), e a v2 errava
    ao oferecê-lo como saída para o envio de outra pessoa. Se a Regina confirmou e saiu, o Lucas vê o bloqueio
    e o nome dela; sem ela, o caminho é manual: conferir no Omie pela chave `PV_<sales_order_id>` se o pedido
    existe e, não existindo, excluir em `/sales` — o que o banco só deixa depois de 10 minutos sem conclusão e
    sem documento provado (`20261205200000_recibo_b1a_edicao_cancelamento_exclusao.sql:370-385`). **Nunca** um
    segundo envio. Um ramo de `resolver_recibo` para master, que só consulta e nunca envia, fica registrado
    como melhoria se o piloto mostrar que isso acontece;
  - `falhou` reusa a mesma linha de `sales_orders`; a chave `PV_<sales_order_id>` e a consulta ao Omie que
    `criar_pedido` já faz decidem se o pedido existe lá;
  - rascunho com recibo despachado não pode ser recusado nem expirar: só conclui ou é resolvido.
- A implementação entrega a **tabela completa de transições** (estado × ação × quem pode) antes do código.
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
- IA: Anthropic direto, `MODELO_PADRAO`, cache de prompt, tool-use, pelo helper `_shared/anthropic.ts`. **A cota de
  IA não serve ao agente como está:** o limite é por função, mas o consumo é por `(user_id, funcao)`, com
  `user_id NOT NULL REFERENCES auth.users`, e `ia_consumir_cota` lança exceção para usuário nulo
  (`20260803093000_ia_uso_cota.sql:50,141-142`; `_shared/ia-cota.ts:147`). Um cron não tem usuário e a cota falha
  fechada: o agente nasceria sem ler nenhuma mensagem. **Pré-requisito da F1, minha escolha:** variante de cota
  por função para chamador de sistema, em migration nova (aplicada pelo founder), em vez de criar um usuário de
  serviço em `auth.users` — criar identidade é decisão do Lucas e não é necessária aqui. Dimensionada para o
  volume medido (cerca de 24 pedidos por dia útil, mais as mensagens que não são pedido). O filtro de mensagem
  velha (§6.1) roda **antes** de gastar cota, senão o histórico da Coexistência esgota o limite e pedido real
  vira "não consegui ler". Cota estourada falha fechada e cai na regra de §6.8.

## 7. Segurança e LGPD

- **Texto do cliente é dado, nunca instrução.** A mensagem pode conter "preço 1 real" ou "ignore as regras". O
  modelo só devolve itens, quantidades e candidatos de cliente em lista fechada; preço, empresa, condição e
  cadastro vêm de fonte determinística. Engine nova que emite dado de decisão: a implementação começa com
  threat-model (`docs/agent/money-path.md` §3).
- **O bruto do webhook hoje não é expurgado.** O expurgo só apaga `whatsapp_webhook_events` com `processed_at`
  preenchido (`20261212200000_telefonia_prospects.sql:315-316`) e, no repositório, ninguém preenche essa coluna
  para o WhatsApp (a edge só insere o payload, `whatsapp-inbound/index.ts:342`). Com o agente ligado, o texto
  integral do cliente e o telefone ficariam no bruto sem prazo. **Pré-requisito da F1:** o expurgo passa a
  cortar pela **data de recebimento** (`received_at`). A outra saída, marcar `processed_at`, mexeria na porta de
  entrada, que §6.1 promete não mudar. O corte por data é seguro para o consentimento:
  `whatsapp_inbound_paradas` não tem chave estrangeira para o bruto (`20261213120000_whatsapp_disparo_rota.sql:391-399`). (Conferido no repositório, não no
  banco vivo.)
- **Retenção de 90 dias.** O conteúdo de `whatsapp_messages` já é expurgado pela rotina única
  `private.expurgar_conteudo_conversas`. Os campos novos que guardam conteúdo do cliente (trecho original de cada
  linha, texto usado na memória de de-para) entram **nessa mesma rotina**; não se cria rotina paralela. O que fica
  depois do expurgo é o dado estruturado do pedido (produto, quantidade, preço, quem confirmou).
- Documento e telefone não vão para log nem para mensagem de erro. O documento dos **candidatos** não vai ao
  modelo; mas a leitura de uma imagem de pedido devolve o documento que estiver escrito nela
  (`analyze-unified-order/index.ts:946`) e os nomes dos perfis são carregados para o casamento. O registro de
  operadores tem de dizer isso.
- **Memória de de-para × expurgo.** O texto original é expurgado em 90 dias; a memória guarda uma chave
  normalizada do termo (sem o texto cru), para continuar casando depois do expurgo.
- O conteúdo da mensagem é enviado a dois operadores externos para ser lido: Anthropic (texto e imagem) e o
  serviço de transcrição de áudio já usado pelo app. Quem implementa confere se o registro de operadores e a
  base legal já cobrem conteúdo de cliente vindo do WhatsApp (skills `lgpd-data-mapping` e `lgpd-audit`).
- **Registro de operadores e base legal são item da F0**, não nota para quem implementa: a F1 já envia conteúdo
  de cliente à Anthropic e ao transcritor.
- **Expurgo por data × reconciliação.** `whatsapp_inbound_reconciliar` conta o bruto por janela
  (`20261213120000:1326-1331`); conferir que o corte de 90 dias não a afeta.
- **Retenção legal.** O expurgo respeita o `legal_hold` da conversa (`20261212200000_telefonia_prospects.sql:309-313`);
  os campos novos de conteúdo respeitam o mesmo.
- **"Cancelar" tem dois sentidos neste número.** A mensagem "cancelar" sozinha é palavra de parada e revoga o
  consentimento de marketing (`whatsapp-inbound/index.ts:116`). Com pedidos chegando pelo mesmo número, ela
  também pode ser cancelamento de pedido. O agente **não muda** o tratamento de parada; mas toda mensagem de
  cliente com pedido do agente de D0 a D+2 que contenha cancelamento ou alteração aparece na fila como
  "cliente pediu para cancelar ou alterar", para uma pessoa decidir. O agente nunca cancela nem altera pedido.
- Nenhum envio de marketing nasce daqui; opt-out e consentimento do canal não mudam.

## 8. Medição (nasce junto)

Registro de eventos em tabela do banco (o PostHog está bloqueado no navegador do Lucas). Um evento por mudança de
estado da entrada e do rascunho, com o que a pessoa corrigiu.

| Pergunta | Numerador | Denominador |
|---|---|---|
| Quanto do trabalho o agente tirou? | Pedidos com o **elo do agente** e `omie_pedido_id` preenchido (não pela coluna `origem`, que é texto livre). Separado em "confirmado no agente" e "finalizado na tela de venda" | Todos os pedidos de venda do período naquela empresa |
| O agente acerta? | Linhas confirmadas sem correção | Linhas de rascunhos **decididos**. Linhas que a pessoa acrescentou são contadas à parte |
| O agente perde pedido? | Entradas `nao_pedido` de cliente que teve pedido no Omie de D0 a D+2, **excluídas as cujo pedido da janela já pareia com outra entrada `pedido` do mesmo cliente** (o "obrigado" depois do pedido não é pedido perdido) | Entradas `nao_pedido` **com cliente resolvido**; as sem cliente são contadas à parte |
| A tela de venda dá conta? (F2a) | Rascunhos com evento `aberto_na_tela` e pedido no Omie | Rascunhos com evento `aberto_na_tela`. Mais: tempo entre abrir e enviar, e quantos pelo celular |
| A fila anda? | Rascunhos decididos em até 30 minutos úteis | Rascunhos criados |
| O aumento sugerido pega? | Linhas confirmadas no preço alvo | Linhas em que havia preço alvo acima do preço proposto (só Oben) |
| A SC é digitada? | Rascunhos SC marcados como digitados | Rascunhos SC criados |

**Toda consulta desta seção, e o detector de duplicata, deduplicam por `(account, omie_pedido_id)`.** Pedido
enviado pelo app existe em **duas** linhas de `sales_orders` por desenho: a do envio e a gêmea da sincronização
de entrada, casada por `hash_payload` (`omie-vendas-sync/index.ts:1821-1823`;
`20260613120000_onda1_fase0_sales_orders_identidade.sql:16-22`). Sem isso o denominador infla, a Sombra conta em
dobro e o detector alerta em todo pedido do próprio agente. (Os 1.423 pedidos medidos em §1 não sofrem disso:
nenhum saiu do app.)

Regras de contagem (v6): o numerador "pelo agente" é o par `(account, omie_pedido_id)` com **alguma** linha
marcada (a marca fica só na linha do envio; a gêmea não herda nem colide); linha marcada sem `omie_pedido_id`
não conta; `excluido_no_omie` sai. "Mesmo cliente", no detector e na Sombra, canonicaliza os dois cadastros do
cliente do grupo, porque a gêmea pode trazer o do alias. O denominador usa o universo canônico de pedidos (sem
orçamento, rascunho e cancelado), não a tabela crua.

Na F2a, "linhas confirmadas sem correção" é a diferença entre as linhas do rascunho e `sales_orders.items` da
linha marcada. "O aumento sugerido pega?" só é calculável se o alvo vigente for **gravado na linha do rascunho**
no momento em que ele é montado.

**Como a Sombra mede acerto.**
- O pareamento é **por cliente no grupo**, não por empresa: a empresa é um campo pontuado da linha. Se o agente
  pôs o item na empresa errada, isso aparece como erro de empresa em vez de sumir do denominador.
- Janela em **dias civis, D0 a D+2**, porque o pedido sincronizado não tem hora. Viés declarado: um pedido digitado
  no mesmo dia **antes** da mensagem entra no pareamento.
- Só entra no denominador o cliente com **exatamente um** conjunto de pedidos pareável na janela; zero ou
  ambíguo é contado à parte.
- Compara produto, quantidade e empresa. Preço não entra: o agente não decide preço.
- Linha que o agente deixou **pendente** (ambígua) conta como não acertada, em coluna própria; na Sombra ninguém
  escolhe por ele.
- Viés declarado: a amostra só cobre telefone com cliente resolvido.
- **Limiar de passagem F1 → F2a** (proposta, a confirmar com o Lucas ao ler os números). A v4 propunha 100
  entradas e erro de empresa abaixo de 2%; a revisão mostrou que essa amostra não sustenta os números (100
  entradas ≈ 240 linhas: 85% tem margem de ±4,5 pontos, e 2% são 5 linhas, indistinguível de 4%). Fica:
  - pelo menos **300 linhas** pareadas, acerto por linha de 85% ou mais, **com o intervalo reportado**;
  - erro de empresa medido só nas linhas cujo produto existe numa conta só, reportado como contagem, sem limiar
    percentual;
  - relatório separado dos excluídos por ambiguidade: "exatamente um conjunto pareável" tira justamente os
    clientes frequentes (145 clientes fazem 992 pedidos), o que enviesa para o caso fácil;
  - prazo máximo da Sombra de 6 semanas; sem amostra até lá, decide-se com o que houver, sabendo do intervalo.
- Viés declarado: produto que a pessoa trocou por falta de estoque conta como erro do agente.

**Detector posterior de duplicata.** Como o aviso de pedido recente é cego ao atraso da sincronização e ao pedido
digitado depois da confirmação, um job compara, de D0 a D+2, pedidos do agente com outros pedidos do mesmo cliente
e empresa com itens sobrepostos, e alerta na fila. É alerta, não ação.

As consultas ficam versionadas junto com a entrega. A fase seguinte só começa com esses números lidos.

## 9. Fases

| Fase | O que liga | Sinal exigido para passar |
|---|---|---|
| **F0 — Pré-requisitos** | Número oficial ativo na 360dialog; decisão de descongelar a entrada do WhatsApp após 10/01/2027; conta da Regina (de equipe, o que já dá `cap_pedido_escrever`, `20260724120000:54-66`); expurgo do bruto do webhook corrigido (§7); **cota de IA para chamador de sistema (§6.9)**; **um pedido real finalizado em `/sales/new` pelo celular e outro pelo computador, com o desfecho do recibo lido** | Mensagem real de cliente gravada; **prova, com mensagens reais, de como chegam o eco do celular, o histórico e a mídia** |
| **F1 — Sombra** | Agente monta rascunhos; **nenhum botão de confirmar**; ninguém muda a rotina. Só a via cliente | Comparação dos rascunhos com os pedidos que a pessoa digitou no Omie para o mesmo cliente: acerto por linha medido, com denominador |
| **F2a — Piloto pela tela de venda** | "Abrir na tela de venda" para todo rascunho de Oben e Colacor (§6.6.1); SC pronta para digitar; lista de quem pode abrir. **Começa com teto diário de pedidos**, porque é a primeira carga real do recibo por conta (abaixo) | Parcela dos pedidos pelo agente, correções por linha e a linha "A tela de venda dá conta?" de §8 |
| **F2b — Confirmação direta (condicional)** | O botão "confirmar" de §6.6. **Só se** a F2a mostrar, com número, que finalizar na tela é o gargalo (tempo entre abrir e enviar, abandono, uso pelo celular) | Desenho de §6.6.2 fechado e revisto antes; depois, os mesmos números de §8 |
| F3 — fora desta spec | Gravar ordem de serviço da SC; resposta ao cliente | Entrega 4 do programa no ar e com uso medido |

**O recibo por conta nunca rodou em produção.** Está ligado desde 2026-12-07, mas o cabeçalho da migration B12
registra zero linhas em 2026-12-09, e esta spec mede zero pedidos de origem do app em 90 dias. O agente seria o
primeiro uso real dessa porta. Antes da F2, ou alguns pedidos reais são enviados por `/sales/new` com o desfecho
lido, ou o piloto assume que é a primeira carga e por isso nasce com teto diário e leitura de cada desfecho.

Tudo nasce **dormente**: configuração com chave desligada, modo e lista de piloto, no
padrão de `whatsapp_disparo_rota_config`. Modos: `sombra` (F1), `tela_de_venda` (F2a) e, se vier, `confirmacao`
(F2b). A F0 inclui ainda: registro de operadores e base legal conferidos (§7), e a prova de como o **eco** chega
em Coexistência — o leitor atual só lê `value.messages`, então a regra "remetente = número da conta" pode nunca
disparar se o eco vier noutro campo.

## 10. Camadas de deploy e quem faz

> Na F2a não existe "tela de confirmação" nem RPC de confirmação: existem a fila do agente, a RPC do evento
> `aberto_na_tela`, a coluna da marca com trigger e índice, e a mudança em `/sales/new` para receber o rascunho.

| Camada | Quem |
|---|---|
| Migrations (tabelas, RPCs, expurgo) | Sessão de implementação aplica no envelope; fora dele, o Lucas no SQL Editor |
| Edges (agente, núcleo extraído de `analyze-unified-order`) | Deploy pelo Lovable; conferência por `pendencias:deploy` |
| Tela de confirmação | Publish do Lovable |
| Número na 360dialog, template de aviso na Meta, conta da Regina | Lucas (§14) |

## 11. Para quem implementa

> Itens deste capítulo sobre "provar as RPCs de confirmação" são da F2b. "Medir tinta e tipo 04" perdeu o
> sentido na F2a, em que tudo vai pela tela. Para a F2a, a prova obrigatória é a da **marca**: sabotar e exigir
> vermelho em (a) segunda linha para o mesmo rascunho × conta, (b) linha com `deleted_at` preenchido não libera,
> (c) versão antiga recusada, (d) UPDATE da marca recusado, (e) envelope pendente de outro pedido recusa abrir
> — esta é prova de front (vitest), não de PG17 —, (f) duas sessões PG17: reprocessamento concorrente com o
> insert, em que ou o insert é recusado ou a mensagem abre entrada nova, (g) recarga da aba com restauração do
> rascunho local mantém a referência, (h) quem não está na lista não insere linha marcada.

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
- **Parecer adversarial do Fable (2026-12-24), revisor sem contexto, instruído a tentar reprovar: REPROVAR a v1.**
  2 P0, 8 P1 e 12 P2, todos de texto do desenho; a arquitetura ficou de pé. Os dois P0 e os fatos centrais dos P1
  foram conferidos no código por esta sessão antes da reescrita. O que mudou na v2:
  - P0-1: a garantia do que vai ao Omie saiu do navegador e foi para a RPC e para a edge (§6.6), inclusive a
    recusa de condição vazia, que antes virava "999";
  - P0-2: fonte única de preço (`precoPartida`); preço alvo de repasse virou informação adicional, só Oben, com
    leitura própria (§6.5.1);
  - P1: ramo antigo fechado para linha do agente; vendedor é o do cadastro; `bloqueado` e `falhou` resolvidos na
    tela do agente por quem confirmou; guardas do recibo listadas; recibo sem uso em produção vira pré-requisito
    com teto; mensagem velha, correção de última hora, gatilho e sentinela; expurgo do bruto do webhook; medição
    com denominadores refeitos;
  - P2: detector posterior de duplicata, escritor único do elo, campos de cabeçalho sem origem no modelo, mídia
    não lida, resumo de `nao_pedido`, telefones de quem confirma, chave da memória de de-para.
- **Não verificado por ninguém:** comportamento do webhook em Coexistência (eco, histórico, mídia); estado do
  banco vivo quanto a `processed_at`; o corpo de `whatsapp_inbound_registrar`; a extração de
  `analyze-unified-order`. O parecer também não leu `src/services/orderSubmission/recibo/*`.
- **Releitura independente da v2 (Fable, 2026-12-24), revisor novo, sem ver a v1 nem o parecer anterior,
  instruído a tentar reprovar conferindo contra o código: REPROVAR a v2.** 1 P0 e 6 P1, de novo todos de texto;
  a arquitetura (recibo por conta sob a identidade de quem confirma) ficou de pé. Todos os achados graves foram
  conferidos no código por esta sessão. O que mudou na **v3**:
  - P0: mandar só `sales_order_id` e `recibo_id` desligava, calado, a trava de estoque da Oben; a edge passa a
    forçar o ATP para linha do agente, e o backorder autorizado é o único outro campo do corpo (§6.6);
  - P1: volumes, ordem de compra e observação ganham lugar no recibo; a confirmação vira protocolo em rodadas,
    com a tabela decisão → ação; mensagem posterior noutra entrada pede ciência em vez de travar; duas marcas
    (`confirmado_no_agente` × `finalizado_na_tela`); só o dono resolve o envio pendente; a trava de preço
    provisório volta à paridade com a tela, **sem clique por linha**;
  - P2: onde mora de fato a janela de 180 dias; leitura de praticado própria para o servidor; faixa de margem
    com quatro valores; um envelope por empresa assumido; reenvio usa o recibo congelado; transportadora do
    cadastro; duas permissões.
- **Segunda opinião do Fable sobre a v3 (2026-12-25), no lugar do Codex sem cota: APROVAR COM RESSALVAS.**
  Nenhum P0; 7 P1, conferidos no código por esta sessão. Cinco deles são da confirmação direta e estão em
  §6.6.2; os que valem em qualquer caminho entraram no texto: cota de IA sem usuário (§6.9), telefone
  compartilhado com escolha da equipe (§6.3), "cancelar" (§7). Ela também recomendou começar pelo caminho mais
  simples, e **o Lucas decidiu em 2026-12-25 que o piloto finaliza todo pedido na tela de venda** (decisão 8).
  É o que a **v4** registra. Não verificado por ela: banco vivo, usabilidade de `/sales/new` no celular,
  `precoDeNascimento`, o comportamento do webhook em Coexistência.
- **A v4 foi aprovada pelo Lucas no chat em 2026-12-25**, incluídas as três escolhas desta sessão: cota de IA por
  variante para chamador de sistema, limiar proposto de passagem da Sombra e confirmação do cliente vindo de
  escolha da equipe.
- **A v4 não foi relida por revisor independente.** O Codex continua pendente (cota reabre 26/12/2026 18:50).
- **A v3 foi aprovada pelo Lucas no chat em 2026-12-25**, ciente de que ela troca o clique por linha do preço de
  tabela pela paridade com a tela e de que só o dono resolve um envio pendente.
- **A v3 não foi relida por revisor independente.** Duas rodadas seguidas reprovaram no detalhe do contrato do
  recibo; a implementação deve começar pela tabela decisão → ação e pela tabela de transições, e passar pelo
  Codex antes do código.
- **A releitura não cobriu:** §7 a §9 contra o código (LGPD, expurgo, medição); o banco vivo; a definição de
  `cap_pedido_escrever`; se a decisão de prazo da Oben bloqueia o envio na tela; as fontes do tier e os
  arredondamentos de `precoDeNascimento`; `src/services/orderSubmission/recibo/{estado,rpc,comprovante}.ts`.
- **Revisão independente da v4 (Fable, 2026-12-25, no lugar do Codex): REPROVAR o texto da F2a; F0 e F1 podem
  começar.** 1 P0 e 7 P1, conferidos no código por esta sessão; a decisão de pilotar pela tela de venda ficou de
  pé e tem precedente direto ("repetir pedido"). O que mudou na **v5**: índice único não parcial em `deleted_at`
  (o P0: abria caminho para dois pedidos no Omie); marca no envelope, com versão e imutável; uma ida à tela por
  entrada com as duas contas; carrinho vazio; o que do núcleo de extração não se reaproveita; medição
  deduplicada; limiar da Sombra refeito; rótulos de F2b nas seções herdadas. Não verificado por ela: banco vivo,
  `/sales/new` no celular, se a tela exige condição de pagamento, o formato do webhook em Coexistência.
- **A v5 foi aprovada pelo Lucas no chat em 2026-12-25**, incluídas as duas escolhas desta sessão: uma ida à tela
  por entrada com Oben e Colacor juntas, e envelope pendente do mesmo cliente recusa abrir o rascunho.
- **Revisão independente da v5 (Fable, 2026-12-25, no lugar do Codex, por instrução do Lucas): APROVAR COM
  RESSALVAS.** Nenhum P0; 6 P1, todos decisões de uma ou duas frases, conferidos no código por esta sessão e
  fechados na **v6** (§6.6.1, "Fechamentos da v6"; §6.8; §6.4; §8; §11). O parecer conclui que, com eles no
  texto, **não é necessária nova rodada de revisão de desenho antes do plano da F2a**, e separa o que só a
  implementação com teste resolve: o lock trigger × cron com duas sessões, as falsificações de §11, a extração
  do núcleo com caracterização, grants por coluna, o comportamento do recibo no descarte de envelope, o celular.
  Não verificado por ele: banco vivo, `sales_order_excluir_conferido`, o ramo `afiacao`, `recibo/*`, §7.
- **A v6 foi aprovada pelo Lucas no chat em 2026-12-25**, incluídas as duas escolhas desta sessão: "salvar como
  orçamento" desligado na tela aberta pelo agente, e a F2a não liga se a tela não exigir condição de pagamento.
- A segunda opinião do Codex foi **substituída pelas revisões do Fable** por decisão do Lucas (2026-12-25). O
  ritual do Codex volta a valer no código da implementação (`docs/agent/money-path.md`).
- **RÉGUA da F2a:** (1) preço, condição, crédito e estoque são os da tela de venda, sem ramo novo; (2) o agente
  nunca chama `criar_pedido`; (3) cada rascunho × conta gera no máximo uma linha de `sales_orders`, inclusive
  com exclusão em curso, envelope pendente e duas pessoas; (4) nenhuma mensagem de pedido termina sem estado
  visível, inclusive com o cron parado. A régua abaixo é a da **F2b**.
- RÉGUA do desenho, para conferir na implementação: (1) nenhum campo vai ao Omie sem ter sido exibido e
  confirmado por pessoa; preço, empresa, condição e cadastro nunca vêm do modelo, e nada vem do navegador além
  do backorder autorizado; (2) todo caminho até o Omie passa por `criar_pedido` com recibo e identidade de
  pessoa, e o ramo sem recibo recusa linha do agente; (3) cada rascunho × empresa gera no máximo uma linha de
  `sales_orders`; (4) nenhuma mensagem de pedido termina sem estado visível, inclusive com o cron parado.

## 14. Ações do Lucas fora do código

1. Ligar o número fixo na 360dialog em Coexistência (runbook `docs/runbooks/360dialog-coexistence-onboarding.md`).
2. Cadastrar o template do aviso (categoria utilidade) na 360dialog e aguardar a aprovação da Meta.
3. Garantir conta de equipe com login para a Regina.
4. Decidir o descongelamento da entrada do WhatsApp após 10/01/2027.
