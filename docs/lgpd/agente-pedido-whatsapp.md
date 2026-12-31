# LGPD — agente de pedido por WhatsApp: operadores, base legal e retenção

Tarefa F0.5 do plano `docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md`. Autoridade: §7 da spec
`docs/superpowers/specs/2026-12-24-agente-pedido-venda-whatsapp-design.md`. Levantado em **2026-12-26**.

**Situação em 2026-12-27: operadores e base legal confirmados pelo founder, e treino da ElevenLabs desligado na conta
que o app usa (§8). Por este documento, a confirmação que a F1.10 (ligar a Sombra) exige está dada; as lacunas da §7
marcadas para antes dela seguem abertas.**

- A base legal foi **proposta** aqui e aprovada pelo founder, sem parecer jurídico registrado. Este documento não
  é parecer jurídico.
- **[código]** = conferido no repositório, com arquivo e linha. **[banco]** = conferido em produção por `psql-ro`,
  só contagem ou estrutura. **[desenho]** = está na spec ou no plano e **ainda não existe**.
- Termo de fornecedor só entra com a página oficial e a data da consulta (§5). O que não foi achado é lacuna.
- Os artigos da LGPD e as resoluções da ANPD vêm da referência da skill `lgpd-audit`; não foram relidos no
  texto oficial nesta tarefa.

## 1. Em uma página

1. O agente manda o que o cliente escreveu, falou ou fotografou a **duas empresas de fora**: Anthropic (texto e
   imagem) e ElevenLabs (áudio).
2. **O ponto que mais pesa é a ElevenLabs.** Fora do plano Enterprise, ela usa o conteúdo enviado para melhorar os
   modelos dela, a menos que a conta desligue isso, e não publica prazo para apagar a transcrição. O app **já**
   manda áudio a ela hoje; o agente aumenta o volume e inclui a voz do cliente no WhatsApp.
3. A Anthropic não treina com dado da API por padrão e apaga em até 30 dias, com exceções.
4. Do nosso lado, o conteúdo sai em 90 dias. **Telefone e nome do contato não têm prazo nenhum.**
5. Hoje não há dado de cliente neste caminho: zero conversas, zero mensagens e zero eventos brutos [banco].

## 2. Mapa do tratamento (`lgpd-data-mapping`)

| Campo | Valor |
|---|---|
| Atividade | Ler pedido recebido por WhatsApp e montar rascunho por empresa do grupo |
| Finalidade | Transcrever, interpretar e conferir pedido de venda. Na Sombra: também medir o acerto do agente |
| Controlador | A empresa do grupo que recebe o pedido (Oben, Colacor, Colacor SC). Quem responde pelo número comum às três não está registrado: lacuna L7 |
| Titulares | Cliente pessoa física ou MEI; funcionário que compra em nome do cliente; **terceiro** citado ou fotografado; equipe (telefones internos) |
| Dados | Telefone, nome no WhatsApp, texto, voz, imagem, itens pedidos; histórico de compras |
| Dado sensível | Nenhum é pedido. Pode chegar sem querer, porque mensagem e foto são livres (L8) |
| Menores | Não é público do canal; nada verifica |
| Origem | O próprio titular, ou quem manda a mensagem por ele |
| Decisão automatizada | O agente não envia pedido, preço nem resposta ao cliente. Na Sombra, só leitura [desenho] |

### 2.1 O caminho do dado

| Passo | O que acontece | Estado |
|---|---|---|
| Entrada | Meta e 360dialog entregam o webhook; o payload inteiro é gravado (`supabase/functions/whatsapp-inbound/index.ts:342`) | [código] |
| Registro | Telefone, nome, texto e id da mídia vão para a conversa e a mensagem (`supabase/functions/whatsapp-inbound/index.ts:282-286`) | [código] |
| Mídia | Baixar áudio e imagem da 360dialog, só em memória; o binário não é gravado | [desenho] F1.5 |
| Áudio | O arquivo vai à ElevenLabs e volta como texto, gravado em `whatsapp_messages.transcript` | [desenho] para o WhatsApp. A chamada já existe para outros áudios do app (`supabase/functions/_shared/transcricao-audio.ts`) [código] |
| Leitura | Texto e imagem vão à Anthropic; voltam itens, quantidades e o trecho de origem | [desenho] F1.3 a F1.6. O núcleo já existe na tela de venda (`supabase/functions/analyze-unified-order/index.ts:962-996`) [código] |
| Fila | A equipe vê a mensagem e o rascunho | [desenho] F1.8 |

## 3. Operadores e o que vai a cada um

### 3.1 Os dois que o agente acrescenta

| Operador | Recebe | Não recebe |
|---|---|---|
| **Anthropic** | Texto da mensagem; transcrição do áudio; até 5 imagens, **com tudo o que estiver nelas** (documento, endereço, assinatura, dado de terceiro); catálogo e serviços; histórico de compras do cliente (produto, código, quantidade) | Telefone, nome do cadastro e documento do cadastro, como campo. Se estiverem escritos na mensagem ou na foto, vão junto |
| **ElevenLabs** | O arquivo de áudio inteiro (a voz de quem fala e o que é dito); idioma e modelo | Telefone, nome e id do cliente, como campo |

O ditado do app repassa também o nome original do arquivo de áudio (`supabase/functions/elevenlabs-transcribe/index.ts`)
[código]. O módulo da F1.5 só manda nome se quem chama informar; sem isso vai o nome fixo `audio`, e é assim que o agente
deve chamar.

### 3.2 Correção à spec: nomes de perfis e documento

A spec (§7) pede registrar que "os nomes dos perfis são carregados para o casamento". Conferido:

- **Na tela de venda, sim** [código]. Com a busca de cliente ligada, o servidor carrega `user_id`, nome e documento
  de todos os perfis (`supabase/functions/analyze-unified-order/transcricao.ts:302-305`). Vão à Anthropic só os
  **candidatos**: nome, código, cidade e estado. O documento deles não vai
  (`supabase/functions/analyze-unified-order/index.ts:741-745`).
- **No agente, não** [desenho]. O plano da F1.4 fixa a busca de cliente sempre desligada, e o código só carrega
  perfis quando ela está ligada (`supabase/functions/analyze-unified-order/index.ts:550`). O cliente vem do
  telefone, dentro do banco. O campo de documento na resposta também só existe com a busca ligada
  (`supabase/functions/analyze-unified-order/index.ts:939-946`).
- **Continua valendo:** documento escrito numa foto vai à Anthropic, porque a foto vai inteira. Pode também voltar
  dentro do trecho de origem do item, que é apagado em 90 dias.

Se a F1.4 mudar e ligar a busca de cliente, este documento precisa ser revisto **antes** do deploy.

### 3.3 Os que já estavam no caminho

| Fornecedor | Papel no fluxo | O que se sabe |
|---|---|---|
| Meta (WhatsApp Cloud API) | Transporta mensagem e mídia | Atua como processadora; mensagens por até 30 dias [M1][M2] |
| 360dialog | Liga o número à Meta e entrega o webhook | Oferece contrato de tratamento de dados em PDF, que **não foi lido**. Papel, prazo e suboperadores: não achados (L6) |
| Supabase, por Lovable Cloud | Banco e funções onde tudo é guardado | Termos **não consultados** nesta tarefa (L6) |

## 4. Retenção

### 4.1 Do nosso lado

| Dado | Prazo | Estado |
|---|---|---|
| Texto, transcrição e id da mídia | 90 dias, por `private.expurgar_conteudo_conversas` (`supabase/migrations/20261225175400_expurgo_bruto_whatsapp_por_recebimento.sql:81-86`) | [código]; função em produção com o corpo da F0.1 e cron diário ativo às 04:40 [banco] |
| Payload bruto do webhook | 90 dias pela data de recebimento (`supabase/migrations/20261225175400_expurgo_bruto_whatsapp_por_recebimento.sql:89-90`) | [código] [banco] |
| Trecho original da linha e nome do contato na entrada | 90 dias, na mesma rotina | [desenho] F1.1, ainda não aplicada |
| **Telefone e nome em `whatsapp_conversations`** | **Sem prazo** (`supabase/migrations/20260528140000_whatsapp_fundacao.sql:15-28`) | [código] L3 |
| Telefone na entrada do agente | Sem prazo | [desenho] F1.1, L3 |
| Pedido de parada (`whatsapp_inbound_paradas`) | Sem prazo (`supabase/migrations/20261213120000_whatsapp_disparo_rota.sql:391-399`) | [código] L4 |
| Dado estruturado do pedido (produto, quantidade, quem confirmou) | Fica | [desenho] |

**Retenção legal.** Conversa em `legal_hold` preserva as mensagens, mas **não** o payload bruto, que sai em 90 dias:
ele não tem ligação com a conversa. O caso que perde conteúdo é a mensagem recusada como ilegível, cuja única cópia
é o bruto (L5). Em 2026-12-26 há 0 conversas, logo 0 em retenção [banco].

### 4.2 Nos fornecedores

| | Anthropic (API) | ElevenLabs (fora do Enterprise) |
|---|---|---|
| Guarda por | Até 30 dias [A1] | **Sem prazo publicado.** Diz que pode, sem obrigação, apagar após 180 dias de inatividade [E1] |
| Exceções | Conteúdo sinalizado por violar a política: até 2 anos, e a pontuação até 7; obrigação legal [A1] | Obrigação legal e outras do contrato [E1] |
| Treina com o conteúdo | Não, por padrão [A2][A3] | **Sim, a menos que a conta desligue.** Só o Enterprise é excluído por padrão [E2] |
| Como evitar que guarde | Acordo de retenção zero, com o comercial [A4] | Modo de retenção zero, **só no Enterprise** [E3][E4]. Fora dele, dá para apagar cada transcrição pela API [E5] |
| Onde processa | Em qualquer região, por padrão; dá para fixar nos EUA. Armazena nos EUA. Não achei opção Brasil [A5] | EUA por padrão; outras regiões só no Enterprise [E6] |
| Papel e contrato | Operadora; o contrato de dados já faz parte dos termos comerciais [A3][A6] | Operadora, pelo contrato de dados [E1] |
| Transferência do Brasil | O contrato traz cláusulas da UE, do Reino Unido e da Suíça. **Brasil e LGPD: não achei** [A6] | O contrato cita a LGPD e as cláusulas-padrão brasileiras [E1] |
| Aviso de incidente | Até 48 horas [A6] | "Sem demora", sem número [E1] |

Nosso código não fixa a região na Anthropic nem pede retenção zero à ElevenLabs: não há `inference_geo` nem
`enable_logging` em `supabase/`, `src/` ou `docs/` [código]. O repositório não diz qual é o plano da conta na
ElevenLabs nem como está a chave de treino. Visto na conta do founder em 2026-12-27: plano **Free**, com o treino
ligado até ser desligado nesse dia (§8).

## 5. Fontes oficiais, consultadas em 2026-12-26

| Ref. | Página | Data mostrada |
|---|---|---|
| A1 | <https://privacy.claude.com/en/articles/7996866-how-long-do-you-store-my-organization-s-data> | 2026-07-01 |
| A2 | <https://privacy.claude.com/en/articles/7996868-is-my-data-used-for-model-training> | 2026-08-18 |
| A3 | <https://www.anthropic.com/legal/commercial-terms> | 2025-06-17 |
| A4 | <https://platform.claude.com/docs/en/build-with-claude/zero-data-retention> | sem data |
| A5 | <https://platform.claude.com/docs/en/build-with-claude/data-residency> | sem data |
| A6 | <https://www.anthropic.com/legal/data-processing-addendum> | 2025-02-24 |
| E1 | <https://elevenlabs.io/dpa> (§8.1, §9.2.2, §9.3, §11.5) | 2026-12-08 |
| E2 | <https://elevenlabs.io/docs/help-center/legal/is-my-data-used-to-improve-eleven-labs-ai-models> | sem data |
| E3 | <https://elevenlabs.io/docs/eleven-api/resources/zero-retention-mode> | sem data |
| E4 | <https://elevenlabs.io/docs/api-reference/speech-to-text/convert> | sem data |
| E5 | <https://elevenlabs.io/docs/api-reference/speech-to-text/delete> | sem data |
| E6 | <https://elevenlabs.io/docs/overview/administration/data-residency> | sem data |
| M1 | <https://www.whatsapp.com/legal/business-data-processing-terms> | 2025-08-22 |
| M2 | <https://developers.facebook.com/documentation/business-messaging/whatsapp/data-privacy-and-security> | sem data |

Suboperadores publicados: Anthropic em <https://trust.anthropic.com/subprocessors>; ElevenLabs em
<https://compliance.elevenlabs.io/subprocessors>. Qual deles trata a transcrição de áudio: não achei.
Termos mudam: reler antes da F1.10 se passar de 90 dias, ou se mudar o modelo, o plano ou o fornecedor.

## 6. Base legal proposta (aprovada pelo founder em 2026-12-26)

| Situação | Proposta | Porquê |
|---|---|---|
| Cliente pessoa física ou MEI que manda o pedido | **Execução de contrato** e o que vem antes dele, a pedido do titular (art. 7º, V) | A pessoa escreve para comprar; ler a mensagem é o que ela pediu |
| Funcionário que compra em nome de uma empresa | **Legítimo interesse** (art. 7º, IX, e art. 10) | O contrato é com a empresa, não com ele; ele espera que o pedido seja lido |
| Terceiro citado ou fotografado; mensagem que não é pedido | **Legítimo interesse** | Não dá para saber sem ler. Compensa-se com pouco uso e prazo curto |
| Medir o acerto do agente na Sombra | **Legítimo interesse** | O cliente não pediu a medição; ela serve ao controlador |
| Guardar o pedido de parada | **Obrigação legal** (art. 7º, II) ou legítimo interesse: escolha jurídica | Prova de que a oposição foi atendida |

**Não proponho consentimento.** Ele teria de ser colhido antes da primeira mensagem e poderia ser retirado a qualquer
momento. O aceite de ofertas que o canal já tem é de marketing e não serve para isto.

**Teste do legítimo interesse, em resumo.** Finalidade: atender o pedido e medir o erro antes de confiar no agente.
Necessidade: não achei meio de ler áudio e foto sem um serviço que os leia; só os dois operadores recebem.
Expectativa: quem manda pedido a um número comercial espera leitura, mas **não necessariamente** por uma IA de fora
nem o uso da voz para treinar modelo. Salvaguardas: 90 dias, acesso só da equipe, nada enviado ao Omie na Sombra.
**O teste só fecha com o treino da ElevenLabs desligado (L1).** Treinar modelo de terceiro não é finalidade nossa, e
nenhuma linha da tabela a cobre.

## 7. Auditoria e lacunas (`lgpd-audit`)

Cenário: híbrido, base em produção com funcionalidade nova. Prioridade sugerida, decisão do founder.

| # | Lacuna | Norma | O que fecha | Quando |
|---|---|---|---|---|
| **L1** | Treino da ElevenLabs com a voz do cliente. Estava **ligado**; desligado em 2026-12-27. O que foi enviado antes pode ter sido usado | arts. 6º, I e III, e 39 | **Fechada em 2026-12-27**: desligado, e provado que é a conta do app (§8). Reabre se a chave do app trocar de conta | Fechada |
| **L2** | Transcrição sem prazo de saída na ElevenLabs: o nosso "90 dias" não alcança a cópia deles | arts. 15 e 16 | Apagar pela API logo após a leitura, ou contratar o Enterprise. Conferido em 2026-12-27: a exclusão existe e pede o `transcription_id`, que a leitura devolve (pode vir nulo) [E4][E5]. **A documentação não diz se o áudio sai junto**: perguntar ao suporte. O módulo da F1.5 já devolve o id; ninguém apaga ainda | Decidir antes da F1.10 |
| **L3** | Telefone e nome da conversa sem prazo. Depois do expurgo, a entrada do agente ainda chega ao nome por ela | arts. 6º, III, 15 e 16 | O founder define o prazo; uma fatia própria aplica nas conversas e na entrada | Não impede a Sombra |
| **L4** | Pedido de parada sem prazo nem justificativa escrita | arts. 15, 16 e 18, § 2º | Proposta: guardar enquanto o canal existir, como prova da oposição, e escrever isso | Não impede a Sombra |
| **L5** | Retenção legal não alcança o bruto | art. 7º, VI | Aceitar por escrito, ou copiar o conteúdo antes do expurgo quando houver retenção | Não impede; 0 casos |
| **L6** | Contrato de dados da 360dialog não lido; termos de Supabase e Lovable não consultados | arts. 37 e 39 | Ler os três contratos e completar a §3.3 | Recomendo antes da F1.10 |
| **L7** | Não há registro de operadores, encarregado nem aviso de privacidade no repositório, e o founder confirmou que não mantém nenhum fora dele | arts. 9º, 37 e 41 | Escrever ao menos o aviso: quem lê a mensagem, para quê, por quanto tempo e com quem falar. E dizer qual empresa responde pelo número | Aviso: recomendo antes da F1.10 |
| **L8** | Dado sensível ou de terceiro pode chegar em foto ou áudio | arts. 6º, III, e 11 | Não há filtro possível antes da leitura. Reduz-se com prazo curto e sem copiar para log | Aceitar por escrito |
| **L9** | Transferência ao exterior: o contrato da Anthropic não traz cláusulas brasileiras | arts. 33 a 36; Res. ANPD 19/2024 | Pergunta para o jurídico: qual mecanismo vale para a Anthropic | Recomendo antes da F1.10 |
| **L10** | Pedido do titular (ver, corrigir, apagar) sem caminho escrito para o WhatsApp | arts. 18 e 19 | Um canal e um passo a passo, que podem ser manuais | Não impede a Sombra |
| **L11** | Telefones e nomes de equipe na lista interna sem regra de saída | art. 15 | Apagar a linha quando a pessoa sai | F1.1 em diante |

**Relatório de impacto (art. 38).** Não concluo que seja obrigatório: o volume medido na spec é de cerca de 24
pedidos por dia útil e nenhuma decisão sobre a pessoa é automática. Pesa a favor de fazê-lo o uso de IA com voz e
imagem. Pergunta para o jurídico; reavaliar na F2, quando o agente deixar de só ler.

**Achados no código, mantidos na F1.5.** A edge do ditado escreve no log o nome do arquivo de áudio e o corpo do erro
devolvido pela ElevenLabs (`supabase/functions/elevenlabs-transcribe/index.ts`). O módulo da F1.5 não escreve log
nenhum, mas devolve esse corpo em `detalhe`, sem a chave, porque a edge ainda o registra. A F1.6 não deve registrar nem
gravar `detalhe`.

## 8. Confirmação do founder

Respondido pelo founder no chat da sessão da F0.5.

| Pergunta | Resposta | Data |
|---|---|---|
| Aprova Anthropic e ElevenLabs como operadores deste fluxo? | **Sim, as duas** | 2026-12-26 |
| Aprova a base legal proposta na §6? | **Sim** | 2026-12-26 |
| O treino da ElevenLabs está desligado na conta? | **Sim, desde 2026-12-27.** Estava ligado; desligado com autorização do founder e conferido depois de recarregar a página | 2026-12-27 |
| Mantém registro de operadores, contrato ou aviso de privacidade fora do repositório? | **Não** | 2026-12-26 |

**A F1.10 confere esta tabela.** O treino foi desligado na conta em que o founder entrou, em *Termos e privacidade* →
*Uso de dados* → *Melhore os modelos para todos*. **Prova de que é a conta do app:** em 2026-12-27 o founder gravou um
áudio de teste no app, e às 16:53 o registro de solicitações dessa conta mostrou um `POST /v1/speech-to-text`, status
200, modelo `scribe_v2`, feito com a única chave de API que ela lista. Antes do teste, o uso dos últimos 7 dias estava
vazio. Se a chave do app trocar de conta, conferir o treino de novo na conta nova.
