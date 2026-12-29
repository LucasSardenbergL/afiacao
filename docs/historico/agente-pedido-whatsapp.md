# Agente de pedido por WhatsApp — diário de entregas

Programa: `docs/superpowers/specs/2026-12-24-agente-pedido-venda-whatsapp-design.md` (spec v6) e
`docs/superpowers/plans/2026-12-25-agente-pedido-whatsapp-f0-f1.md` (plano das fases F0 e F1). Uma entrada por
fatia, na ordem em que foram entregues.

## F0.1 — o expurgo passa a apagar o bruto do webhook pela data de recebimento (2026-12-25)

**O que mudou.** `private.expurgar_conteudo_conversas` apagava `whatsapp_webhook_events` só quando a marca de
processamento estava preenchida, e nenhum escritor a preenche para o WhatsApp (a edge `whatsapp-inbound` só
insere o payload). Agora o corte é `received_at < corte`, e mais nada mudou na função.
Migration `20261225175400_expurgo_bruto_whatsapp_por_recebimento.sql`; prova `db/test-expurgo-bruto-whatsapp.sh`
(20 asserts, cadastrada em `db/nucleo-ci.d/`).

**Evidência do defeito.** Produção, 2026-12-25 20:51 UTC, por `psql-ro`: 1 linha no bruto, recebida em
2026-05-30, sem marca, que o cron diário `lgpd-expurgo-conversas-diario` (04:40) nunca apagou. A prova
reproduz: contra o corpo anterior sobram `a,c,d` (a linha de 100 dias sem marca fica).

**Leitores do bruto conferidos** (`git grep` na main e `pg_proc.prosrc` em produção):

| Leitor | Lê linha com mais de 90 dias? |
|---|---|
| `private.expurgar_conteudo_conversas` | é o próprio expurgo |
| `public.whatsapp_inbound_reconciliar` | não mais: conta o bruto na janela fixa da troca de edge, e a reconciliação já foi marcada (`inbound_reconciliado_em` = 2026-12-21). Reexecutá-la mais de 90 dias depois da troca subcontaria `trafego_na_troca`, mas não há motivo para reexecutar |
| `whatsapp_inbound_itens(payload)` | função pura sobre o payload que recebe; não varre a tabela |
| gatilho `trg_whatsapp_webhook_events_paradas` | só no INSERT |
| `whatsapp_inbound_paradas.evento_id` | uuid solto, sem chave estrangeira (0 FKs de ou para o bruto em `pg_constraint` de produção, que é a evidência; o assert `E2` roda sobre um stub sem FK e só documenta a expectativa, não pegaria uma FK criada depois) |

Nenhuma tela, edge de leitura ou view consulta a tabela.

**Limite conhecido, não resolvido aqui: retenção legal não alcança o bruto.** A tabela tem só `id`, `payload`,
`received_at` e a marca; não há ligação com a conversa, e o expurgo nunca consultou `legal_hold` para ela. O
conteúdo de uma conversa em retenção legal continua preservado em `whatsapp_messages` (assert `E4`), mas a
cópia crua do payload sai em 90 dias. Fazer o bruto respeitar a retenção exigiria derivar o telefone do payload
e casar com `whatsapp_conversations.phone_key` pelas variantes, dentro da rotina diária. Em 2026-12-25 havia 0
conversas em retenção legal. Quem recriar a função na F1.1 decide se isso entra.

Na prática o efeito muda, não só o código: como ninguém marcava o processamento, o bruto nunca saía, e a cópia
crua de uma conversa em retenção legal ficava preservada por acidente. Agora sai em 90 dias. Para mensagem que a
edge recusa como ilegível (o caminho 422), o bruto é a única cópia.

**Achado vizinho, fora desta fatia.** `whatsapp_inbound_paradas` guarda o telefone (`chave`) e a `ocorrencia` de
quem mandou parar e não entra em nenhum expurgo. Não foi medido em produção nem decidido se é retenção devida
(prova de revogação de consentimento) ou sobra; fica para a F0.5 (LGPD: operadores e base legal).

**Revisão independente.** Fable no lugar do Codex, por decisão do founder em 2026-12-25: sem P0 nem P1. Os P2
(o `E2` sem dente, apply sem exigir o marcador da PÓS) foram tratados neste PR; dois predicados da PÓS são
redundantes com o md5 e ficaram, por não abortarem migration sã.

**Lições de método (o que a prova ensinou a montar).**

- A pós-condição de conteúdo (`prosrc` sem a condição antiga) aborta o apply da migration sabotada. Por isso a
  falsificação do comportamento (`F1`) aplica o corpo sabotado **por cima** da migration já aplicada; sabotar
  o arquivo prova outra camada (`F2`, a própria pós-condição). Uma sabotagem só, no arquivo, teria provado a
  pós-condição e deixado o assert de comportamento sem teste.
- "Exatamente um assert vermelho" não fecha quando a função devolve um contador do mesmo efeito: com a condição
  antiga de volta ficam vermelhos `E1` (o que sobrou) e `E5` (o contador). A prova exige os dois vermelhos pelo
  valor certo (`B=a,c,d`, `N=1`) e os outros três verdes na mesma base.

## F0.3 — cota de IA para chamador de sistema (2026-12-26)

**O que mudou.** `ia_consumir_cota` conta por usuário e recusa usuário nulo; o agente roda por cron e nasceria sem
ler nenhuma mensagem. Entraram a tabela `ia_uso_evento_sistema`, a RPC `ia_consumir_cota_sistema(chamador, funcao)`
e o módulo `_shared/ia-cota-sistema.ts` (`consumirCotaSistema`). O consumo é contado por função, somando todos os
chamadores; `chamador` é só rastro. Limites iniciais: `agente-pedido-extracao` 60 por hora e 400 por dia,
`agente-pedido-transcricao` 40 e 200, ajustáveis por `UPDATE` em `ia_uso_limite`. A cota por usuário não mudou.
Migration `20261226020000_ia_cota_chamador_de_sistema.sql`; prova `db/test-ia-cota-sistema.sh` (37 asserts).
Dormente: nada chama a RPC até a F1.6.

**Onde a entrega diverge do plano, e por quê.**

- **Módulo próprio, não `ia-cota.ts`.** Seis edges importam `ia-cota.ts`; editá-lo mudaria o fingerprint servido
  das seis e pediria seis deploys manuais sem mudança de comportamento. A F1.6 importa de
  `_shared/ia-cota-sistema.ts`.
- **O gate não aceita `consumirCotaSistema(` em qualquer edge.** A cota é uma só para todos: numa edge aberta a
  JWT, um customer sozinho a esgotaria pelos demais. Só conta com `authorizeCron(` na edge, com a recusa retornada
  (`if (!x.ok) return`), e sem `auth.getUser` ou `auth.getClaims`.
- **Purga na própria RPC.** O plano não previa limpeza e a tabela cresceria sem prazo. Cada consumo permitido
  apaga os eventos da função com mais de 7 dias (mesmo prazo da cota por usuário), sem cron novo.

**Revisão independente (Codex): sem P0, dois P1 corrigidos.** (1) O gate aceitava `authorizeCron` com o retorno
ignorado. (2) Com as janelas da hora e do dia cheias ao mesmo tempo, a função devolvia só a espera da hora: dizia 10
minutos quando a vaga abria em 23 h. Agora vale a maior (`C11`). **A cota por usuário (`ia_consumir_cota`) tem o
mesmo defeito**, de onde ele foi copiado: não vaza orçamento, mas a mensagem ao usuário promete cedo demais. Não foi
mexida aqui. P2 tratados: a PÓS confere as colunas da tabela, e a purga está documentada como oportunista. P2 não
tratado: recusar resposta contraditória (`permitido` com motivo de negação), que a RPC não produz.

**Lição de método.** Num Postgres local puro a função nova nasce aberta só a `PUBLIC`; em produção, os default
privileges do schema a abrem também a `anon` e `authenticated`. Sem reproduzi-los no stub, um `REVOKE` que
esquecesse `anon` passaria verde.

**Próxima fatia que não depende do número fixo:** F0.4 (tela de venda: condição de pagamento e celular), F0.5
(LGPD) ou F1.1 (tabelas do agente).

## F1.1 — tabelas, configuração dormente, cliente com origem e expurgo dos campos novos (2026-12-26)

**Estado.** Em produção desde 2026-12-27, com o OK do founder: `db:aplicar`, recibo 2180, sha256 `a5eba3f7…`, depois de
um ensaio com rollback. Validada por `psql-ro`: os três corpos pelo md5, 8 tabelas com RLS e uma policy de leitura cada,
configuração desligada em `sombra`, zero linhas e nenhum cron do agente. O expurgo diário das 04:40 segue ativo.

**O que mudou.** Oito tabelas `agente_pedido_*` (configuração e o histórico dela, telefones internos, entrada, destino
da mensagem, rascunho, linha e evento), todas com RLS, leitura só para a equipe e nenhuma escrita pelo app. A
configuração nasce com uma linha, desligada, em modo `sombra`. `whatsapp_cliente_do_telefone` devolve o mesmo cliente
de antes, lendo `private.whatsapp_cliente_do_telefone_com_origem`, que diz também se ele veio de titular único ou de
escolha da equipe. O expurgo de 90 dias passa a anular `linha.trecho_original` e `entrada.contato_nome`. Nada liga o
agente: nenhum cron, edge ou RPC nasce aqui. Migration `20261226233915_agente_pedido_fundacao.sql`; prova `db/test-agente-pedido-fundacao.sh`.

**Onde a entrega vai além do plano, e por quê.**

- **Retenção legal pela linha, não só pela conversa da entrada.** A entrada junta as mensagens do mesmo celular com e
  sem o 9, que são duas conversas. Olhar só `entrada.conversation_id` apagaria o trecho vindo da conversa irmã em
  `legal_hold`. Basta uma delas em retenção para preservar.
- **O `CHECK` do plano era cego a nulo.** `(rascunho_id IS NULL) = (pendencia IN (…))` dá nulo quando a pendência é
  nula, e `CHECK` nulo passa: entraria linha sem rascunho e sem pendência, invisível para a fila.
- **Linha não cai no rascunho de outra entrada** (chave composta `rascunho_id, entrada_id`); item só existe com
  rascunho e é do tipo da linha; no rascunho, quantidade nula é sempre a pendência `quantidade`, e só ela.
- **`ligado_em` é escrito só pelo gatilho**, com a hora da ativação, inclusive se a linha for apagada e recriada. O plano
  mandava o founder gravá-lo; um valor antigo faria a triagem ler o que chegou com o agente desligado.
- **A entrada guarda a data da escolha da equipe** (`cliente_escolhido_em`), que a fila mostra (spec §6.3).
- `nao_lida` exige motivo; apagar a configuração ligada entra no histórico como desligamento.
- **`service_role` só lê o destino da mensagem** (achado da revisão da F1.2): apagar um destino faria a triagem contar a
  mesma mensagem duas vezes. Quem escreve é a triagem, como dona da tabela.

**Decisão sobre o bruto do webhook** (deixada em aberto na F0.1): continua fora do `legal_hold`. A tabela não tem
ligação com a conversa, e derivá-la do payload dentro da rotina diária é outra mudança.

**Para a F1.2 e a F1.6.** O corpo que decide o cliente mora agora na função com origem: quem mudar a regra muda lá, e
os md5 fixados em migrations de WhatsApp anteriores (`a04f2692…`) deixam de valer para a função pública. Reaplicar esta
migration com o agente ligado aborta na pós-condição, sem efeito.

**Revisão independente (Codex).** Desenho reprovado na primeira passada (0 P0, 4 P1, 3 P2), tudo corrigido antes do PR:

- O evento exigia entrada, mas eco, telefone interno e abertura da fila não têm uma: agora aponta a mensagem.
- A chave da entrada seria a menor variante do 9. Na série 6 isso junta o celular de um cliente com o fixo de outro; a
  chave passa a sair de `private.whatsapp_linha_provada`.
- `ligado_em` retroativo e a data da escolha (os dois itens acima).
- O expurgo podia apagar conteúdo de uma conversa cuja retenção legal estava sendo ativada naquele instante. Agora ele
  trava as conversas antes de apagar, e a prova usa duas sessões (F9a).

O código também foi reprovado na primeira passada (4 P0, 8 P1, 3 P2). Corrigido:

- O expurgo só apaga a entrada cujas conversas conseguiu travar, sem esperar; a ocupada fica para a noite seguinte. Esperar
  podia travá-lo contra o registro de mensagens, e apagar além do que travou reabria a corrida (F9a, F9b).
- O evento tem um alvo só: com entrada e mensagem, apagar a mensagem levaria o histórico da entrada. O rascunho dele é da
  mesma entrada.
- A pós-condição compara a definição das restrições e das policies, não só o nome, e aborta se um papel inesperado escreve.
- A prova ganhou os casos que faltavam: data da escolha que não vale mais ou é de outra linha, gravação real pelo serviço,
  cada direção do `CHECK` do rascunho e o exit do `psql`.

Recusado, com motivo:

- Tirar a leitura dos papéis `sandbox_exec*`: em produção o default deles é só leitura, igual ao das demais tabelas do
  WhatsApp.
- Impor `telefone_chave` por gatilho: só a triagem escreve, e a F1.2 a prova (T6b, T6c).
- Índices parciais para o expurgo: roda uma vez por dia, e os candidatos agora são lidos uma vez só.

**Achado vizinho, fora deste PR.** A mesma corrida entre retenção legal e expurgo já existia para `whatsapp_messages`.
Corrigida depois, com a dos eventos do copiloto: [expurgo-corrida-retencao-legal.md](expurgo-corrida-retencao-legal.md).

**Anotado para a F1.2 e a F1.6** (Codex): índice parcial em `whatsapp_messages(created_at, id)` das entradas; unicidade
por telefone e dia da entrada `antiga`; criar o rascunho antes das linhas; primeira falha mantém `versao = 0`.

## F1.3 — o núcleo da extração sai da edge da tela e vira função compartilhada (2026-12-26)

**O que mudou.** O miolo da `analyze-unified-order` foi para `supabase/functions/_shared/extracao-pedido.ts`
(`extrairPedido(entrada, deps, politica)`), e nove módulos auxiliares para `_shared/extracao-pedido-*.ts`. A edge
ficou com CORS, autenticação, sonda, canária, montagem das imagens, histórico e tradução para `Response`. A
resposta da tela é a mesma de antes. `politica: "agente"` lança erro: é a F1.4.
[PR 4871](https://github.com/LucasSardenbergL/afiacao/pull/4871), `VERSAO` `v1.27-nucleo-compartilhado`.

**Prova.** `caracterizacao_test.ts` (92 casos: status, headers, corpo, HTTP em ordem, argumentos da IA, log) foi
commitada antes da extração. Depois só mudou nela o marcador `contrato` da canária (`v3` → `v4`), exigido pelo
`canaria:bump` porque as funções medidas mudaram de arquivo. Oito sabotagens ficaram vermelhas, com controle verde.

**Desvios do plano (valem para a F1.4).**

| Ponto | Como ficou, e por quê |
|---|---|
| Lugar da caracterização | arquivo próprio, não `index_test.ts`, que precisava trocar imports |
| `buscarClientesOmie` | devolve `{clientes, consultado, falhas}`: `consultado: null` é o que avisa que o Omie não respondeu. O agente passa `null` na dependência |
| `ItemHistorico` | união produto/serviço; `produto: null` é produto que saiu do cadastro |
| IA sem chamar a ferramenta | `ok: false` com status **200**, como já era. Erro inesperado LANÇA |
| `deps.iniciadoEm` (novo, opcional) | o orçamento de tempo conta desde a chegada da requisição |
| Sabotagem `\|\| 1` → `\|\| 2` do plano | inócua: a saneadora já preenche a quantidade antes. A que pega é na saneadora |

**O que a caracterização não viu e o Codex viu.** `db`, IA e credenciais do Omie têm de ser lidos sob demanda (os
`get` do handler): antecipar troca 400 e 429 por 500 quando a configuração falha. O relógio também tinha passado a
contar mais tarde, e histórico malformado derrubava o de serviços. Corrigido, com teste. Diferença aceita: o
cliente da IA agora é criado antes do cliente do banco, sem efeito em resposta nem em chamada externa.

**Duas armadilhas ao mover código para `_shared/`.** (1) `.from<T>("tabela")` fica invisível para os gates que casam
`.from("tabela")`: o tipo vai na leitura do resultado. (2) O `canaria:bump` resolve função por NOME, e a primeira em
ordem alfabética vence: um `texto` ou `falha` novo em `_shared/` sombreia o de outra edge e acusa a canária dela.

## F1.2 — a triagem das mensagens, em SQL e agendada no banco (2026-12-26)

**O que entrou.** `private.agente_pedido_triar()` dá destino a cada mensagem recebida (`eco`, `interno`, entrada
`antiga` ou entrada para leitura) e move a entrada pelos estados da tabela de transições do plano que são da triagem:
lease vencido, tentativas esgotadas, prazo de leitura, silêncio, agente desligado e expiração do rascunho. O cron
`agente-pedido-triagem` chama a função a cada minuto; é SQL local, sem edge e sem `net.http_post`.
Migration `20261226235900_agente_pedido_triagem.sql`; prova `db/test-agente-pedido-triagem.sh` (59 casos sob três fusos
de sessão, mais 28 sabotagens). Dormente: mensagem que chega com o agente desligado nunca recebe destino.

**Regras que o plano deixava em aberto, e como ficaram.**

- **O dia da entrada `antiga` é o de chegada, não o de origem.** Pelo horário de origem, meses de histórico trazidos na
  ativação virariam uma entrada por dia de histórico.
- **Leases antes das mensagens, prazo depois.** A mensagem que espera na mesma rodada do terceiro lease vencido reabre a
  entrada com três tentativas novas. O prazo roda por último, para a falha ficar à vista até a próxima mensagem.
- **Desistir encerra a rodada.** `rodada_desde` é anulada; com a data velha, a mensagem seguinte venceria na hora.
- **Reabrir não apaga `resultado` nem `motivo`.** Só uma leitura nova os troca (F1.6).
- **O rascunho expira mesmo com o agente desligado.** A tabela de transições não condiciona, e sem isso ele ficaria
  pendente para sempre.
- **1.000 mensagens por rodada**, na ordem de chegada. A transação segura as conversas que toca, e o webhook espera por
  elas; o histórico da ativação não pode travá-lo.

- **Religar não perde a mensagem do período ligado.** O plano fala em `config.ligado_em`, que muda ao religar. A
  consulta `private.agente_pedido_mensagem_pendente` usa `agente_pedido_config_historico`: destina o que chegou em
  qualquer intervalo ligado, mesmo que o agente já esteja desligado, e nada do que chegou desligado.
- **Entrada processada não fecha com mensagem dela por destinar** (fora do lote, ou confirmada durante a rodada).
- **Mensagem que chega durante a leitura põe `tentativas` em -1.** Se o lease vencer, a soma dá 0: ela não herda
  tentativas que não a incluíram. O plano não previa isso.
- **Conversa travada por outra sessão fica para o próximo minuto** (`SKIP LOCKED`), sem deadlock com a vinculação de
  cliente e sem gravar a escolha que está sendo trocada.

**Revisão independente (Codex, gpt-6.3-astra, max): reprovado, 1 P0, 9 P1 e 4 P2.** Corrigidos o P0 e os P1 2, 3, 5, 6
e 7, e os P2 11, 13 e 14 (o T15 agora conta o caso do lote e entra nas sabotagens). Cada correção tem caso e sabotagem,
sem nova rodada do Codex. Fora desta fatia ou recusados:

- 4 (F1.6): ver a nota abaixo. 8 (F1.1): `service_role` escreve direto em `agente_pedido_mensagem_destino`; corrigido lá.
- 3, em parte: mensagem cuja transação ainda não confirmou quando a entrada fecha abre outra. Fechar isso pede barreira
  no webhook; a janela é a duração da transação dele.
- 9 (isolar mensagem que quebre um CHECK futuro): recusado. Nenhuma mensagem de hoje quebra; pular calado seria pior que
  o cron falhar à vista.
- 10 (custo com histórico grande): adiado. O canal tem zero mensagens em produção; medir quando houver volume.
- 12 (relógio lido uma vez perto da meia-noite): recusado. A espera que o tornava relevante saiu com o `SKIP LOCKED`.

**Para as próximas fatias.**

- F1.6: antes de aceitar uma leitura, confira também `private.agente_pedido_mensagem_pendente` para a linha da entrada.
  `mensagens_seq` só conta mensagem já triada: a que chegou há segundos ainda não o mudou.
- F1.6: trave a configuração antes da entrada, se precisar das duas. `private.agente_pedido_desistir` já aplica a regra
  "falha depois de uma leitura boa mantém o resultado".
- F1.6: reação e aviso técnico chegam como `system` sem texto nem mídia e hoje abrem entrada como qualquer mensagem.

**A primeira aplicação falhou, e desfez tudo (2026-12-27).** A PÓS exigia que só o dono lesse a view das pendentes. Em
produção o `private` tem privilégio padrão de `SELECT` para o `claude_ro`, o papel de diagnóstico, e a prova local não o
reproduzia. A PÓS passou a aceitar só esse `SELECT`, sem repasse; outro papel ou escrita continua derrubando (caso A9), e a
base da prova nasce com o mesmo privilégio. Para as próximas: relação nova no `private` nasce legível pelo `claude_ro`.

## F1.8 — a fila, só leitura (2026-12-27)

`/vendas/pedidos-whatsapp` mostra o que o agente leu: a mensagem de um lado, o rascunho por empresa do outro. Não há botão
que leve ao Omie. Lê `public.agente_pedido_fila(p_dias)`, um jsonb só (o PostgREST cortaria em 1.000 linhas), e
`public.agente_pedido_fila_vista()` grava `fila_aberta` a cada abertura: é o sensor de uso.

- **Releitura que falhou não esconde pedido.** "Obrigado" vira `nao_pedido`; depois chega "manda 10 caixas" e a leitura
  falha. O veredito velho fica na linha, com `motivo`. A fila só descarta `nao_pedido` **sem** motivo.
- **Erro nunca é fila vazia.** Forma inesperada também é erro. Quem perde o papel com a tela aberta para de ver os dados.
- **O texto da mensagem sai inteiro, de propósito:** lê-lo é a razão da tela. Telefone sai com 4 dígitos, documento não sai,
  e a razão social perde o CPF que a de MEI carrega.
- **Sem item no menu.** Com o agente desligado a fila é vazia; o item entra quando ele ligar.

**Codex (1 rodada, high):** 3 P1, 6 P2, 3 P3. Não aplicados: censurar o texto da mensagem (acima); paginar mensagens (a
conversa fecha com 30 min de silêncio) e indexar `whatsapp_messages` (vazia hoje; a mesma view já roda todo minuto na triagem).

## F1.4 — a política `agente` no núcleo da extração (2026-12-27)

**O que entrou.** `extrairPedido(entrada, deps, "agente")` devolve `{classe, linhas}`, a interface do plano. Dentro do
núcleo, a política separa-se da `tela` no prompt (`montarSystemBlocksAgente`), na ferramenta (`TOOL_AGENTE`, sem
campo de preço, empresa, cliente nem sugestão) e na saída (`montarRespostaAgente`). Leituras, ranking, transcrição de
foto e chamada à IA são os mesmos. Nada a chama ainda: quem chama é a F1.6. `VERSAO` `v1.28-politica-agente`.

**Prova.** 41 testes novos, vistos falhando antes; 36 sabotagens vermelhas com controle verde. A caracterização da tela
passou sem edição, e o prompt da tela tem o SHA-256 medido na `main` pinado (`prompt_tela_continua_byte_a_byte`),
porque as regras de código e embalagem agora são um trecho compartilhado.

**O que o plano não dizia, e como ficou.**

| Ponto | Como ficou, e por quê |
|---|---|
| "Duas contas" | o par é a mesma **descrição**, não o mesmo código. Prod, 2026-12-27: 47 pares com código e descrição iguais, 15 com a mesma descrição e código diferente, 373 com o mesmo código em produtos diferentes |
| Nome do campo | a ferramenta traz `quantidade_explicita`; `quantidade_inferida` é a marca derivada. Só `quantidade_explicita: true` grava quantidade |
| Número do próprio produto | "lixa 120" lida como 120 unidades sai como sugestão, a regra da tela (#4413 P0-3) |
| Linhas que se contradizem | quantidade recusada ("não manda"), ou duas linhas do mesmo item vindas do mesmo trecho: nenhuma some, nenhuma tem quantidade firme |
| Uma ocorrência, duas linhas | cada trecho ocupa um lugar no texto do cliente; linha que não acha lugar livre disputa, e as duas ficam sem quantidade firme |
| Leitura incompleta | o contrato não tem campo para ela. Foto recusada, lista malformada, produto ou serviço que não existe, trecho ausente ou `pedido` sem linha rebaixam a classe para `incerto` |
| Falha ao ler `omie_servicos` | lança. Na tela segue como estava, com lista vazia |
| Embalagem não dita | quem devolve todas é a IA, por instrução; o núcleo não acrescenta irmãos, para não deixar toda linha pendente. A Sombra mede |

**Codex (gpt-6.3-astra, max): nenhum achado na tela; na política `agente`, 6 P0, 2 P1 e 1 P2, todos corrigidos com teste.**
Os que ensinam: o cliente que só manda o código deixa o modelo escolher entre dois produtos (entram os dois); `"1.000"` em
texto é mil para o cliente e 1 para o `Number`; candidato inválido que some faz sobrar um, e um só o banco dá por resolvido
(a linha sai sem candidato); a segunda leitura da foto pode perder o que a transcrição leu (menos linhas = `incerto`).

**Para a F1.6.**

- **A conferência de empresa por `codigo` (passo 5 de `agente_pedido_gravar_resultado`) erra nos dois sentidos.** Deixa
  passar os 15 pares de código diferente (que o núcleo já devolve com os dois candidatos) e manda para pendência os 373
  códigos que são produtos diferentes. Decidir antes de escrever a migration.
- `ClasseEntrada` e `LinhaExtraidaAgente` estão sem `export` (o knip recusa tipo sem consumidor): exporte ao usar, ou
  chegue a elas por `RespostaAgente`.
- Foto recusada pelo núcleo só aparece como `incerto`: `p_midia_parcial` não a enxerga.
- Com texto **e** foto, os candidatos saem só do texto ("segue o pedido" + foto da lista não traz candidato nenhum e as
  linhas ficam sem produto). É o comportamento da tela, herdado. Só foto funciona, porque transcreve antes.

**Codex, 2ª rodada (max).** Tela sem achado (70 combinações comparadas com a base). Agente: 5 P0 e 1 P1, dois deles
criados pelas correções da 1ª. Todos fechados com teste ("Codex F1.4 r2"):
- código sem nenhuma palavra do produto no trecho ("3 PRD701") traz também o mesmo código da outra empresa;
- candidato perdido, inclusive `null` na lista, esvazia só a saída, e a proteção "120 é o grão" continua valendo;
- recusa cujo identificador o cadastro não reconhece anula a quantidade de todas as linhas do tipo;
- na foto, trechos que se emendam contam como a mesma ocorrência, e cada item transcrito tem de reaparecer na análise.

O preço é mais `incerto` em foto e mais linha pendente em pedido só com código. A Sombra mede quanto.

**Codex, 3ª rodada (max), de fechamento.** Tela sem achado; os seis casos fechados; nenhum P0 ou P1. Três P2 de revisão
humana à toa, corrigidos com teste ("Codex F1.4 r3"): "4403" do nome não conta como código interno; "3 un" em comum não
junta dois produtos distintos da foto; "PRD701" na foto é o mesmo que "PRD00701". Esta última correção não voltou ao Codex.

## F1.9 — a medição da Sombra (2026-12-27)

`public.agente_pedido_sombra_linhas(p_de, p_ate)` compara, linha a linha, o que o agente leu com o que virou pedido no
Omie. O relatório semanal é `db/consultas/agente-pedido-sombra.sql`; a saúde da fila e da cota,
`db/consultas/agente-pedido-saude.sql`. Só leitura: o app não alcança, quem lê é o `psql-ro`.

**O que a produção ensinou e o plano não previa**

- A linha que o app grava ao enviar não tem `order_items`, e continua `enviado` quando a gêmea da sincronização é
  cancelada. Por isso a deduplicação vem **antes** do filtro de status, e fica a gêmea.
- Pedido cuja gêmea ainda não sincronizou não tem o que comparar: situação `pedido_sem_itens`, fora do denominador e
  contada no relatório (acréscimo ao plano; sem ela, o atraso da sincronização viraria erro do agente).
- 82 de 2.332 pares (pedido, produto) em 90 dias têm o produto em mais de um item: o casamento é um a um, por item, com
  a quantidade igual primeiro.
- A ambiguidade olha todas as entradas, não só as do período: cortar em `p_de` esconderia a vizinha da véspera.

**Limite conhecido, medido:** em 45 dias, 215 de 520 pedidos (41%) têm outro pedido do mesmo cliente, na mesma conta, a
até dois dias. Essas entradas saem como `varios_pedidos`, fora do acerto: a amostra de 300 linhas virá mais de quem
compra espaçado. O relatório mostra quantos pedidos e clientes ficaram de fora.

- O corte do período é três dias antes da última sincronização completa das duas contas (`fin_sync_log`), não de hoje.

**Revisão do Codex** (3 P1, 3 P2, 1 P3), tudo tratado. O principal: medir até "hoje − 3" contava como completo um pedido
que ainda não tinha chegado do Omie, e isso inflava o acerto. Um item ficou parcial de propósito: na disputa cruzada entre
linhas pendentes o casamento não é o máximo possível; o erro só rebaixa o acerto. A segunda rodada não foi pedida.

**Prova:** `db/test-agente-pedido-sombra.sh`, 37 casos sob três fusos, 33 sabotagens (3 no SQL do relatório), `C` e
`pt_BR.UTF-8`. Ela pegou dois erros meus: `LEAST` ignora nulo (sem sincronização o relatório media assim mesmo) e
`ORDER BY 2 COLLATE "C"` não é posição, é a constante 2.

## F1.5, METADE — a transcrição vira módulo compartilhado (2026-12-27)

**A F1.5 não está pronta.** Saiu só a transcrição. Falta `_shared/d360-midia.ts` (baixar a mídia da 360dialog), que
depende de um `media_id` real da F0.2 e o plano proíbe escrever de memória.

`_shared/transcricao-audio.ts` passa a ser a única chamada de transcrição à ElevenLabs, com `transcreverAudio(audio,
deps)`. A `elevenlabs-transcribe` (ditado por voz do app) chama o módulo e responde como antes.

**O que a F1.6 precisa saber**

- O módulo nunca lança: `vazio`, `recusado` (4xx) ou `transporte` (5xx, rede, prazo, resposta ilegível). O 429 é
  `recusado`, como o plano manda; quem quiser tentar de novo olha `status`.
- Não consome cota nem confere credencial. Isso é da edge, antes.
- Não informar `nome`: o arquivo vai como `audio`. Não registrar nem gravar `detalhe`.
- `transcricaoId` vem também em `vazio`, porque áudio sem fala também fica guardado lá.

**Como se provou que o ditado não mudou.** 40 casos fotografados contra a edge antiga e commitados antes da mudança,
sem edição depois: status, corpo, cabeçalhos, log, o que vai à ElevenLabs campo a campo, tetos e ordem das recusas.
A fotografia ensinou que áudio sem tipo já era recusado: o `FormData` o transforma em `application/octet-stream`.

**Diferenças conhecidas.** Campo `audio` mandado como texto, e não como arquivo, ia até a ElevenLabs e voltava com o erro
dela; agora para em 500 antes da chamada paga. Nenhuma tela faz isso. E `text` que não seja texto, contra o contrato da
ElevenLabs, era repassado; agora é resposta ilegível, 500.

**O que o Codex pegou:** a limpeza da chave comparava com o valor configurado, mas o cabeçalho sai aparado. Chave colada
com quebra de linha no fim escaparia no eco do erro. Corrigido com teste.

**Gate de IA paga.** Ele acha a edge pelo texto do `index.ts`; com a URL no módulo, a edge âncora sumiria da lista. O
detector ganhou `transcreverAudio(`.

**Apagar na ElevenLabs: decisão do founder, nada implementado.** Lido em 2026-12-27 na documentação oficial:

- existe `DELETE /v1/speech-to-text/transcripts/{transcription_id}`
  (<https://elevenlabs.io/docs/api-reference/speech-to-text/delete>);
- o `transcription_id` vem na resposta da própria transcrição, mas é opcional e pode vir nulo
  (<https://elevenlabs.io/docs/api-reference/speech-to-text/convert>);
- **não está escrito se o áudio sai junto.** A página de retenção zero fala em remover "audio and text", mas de gerações em
  geral, e avisa que registros de depuração e moderação podem ficar
  (<https://elevenlabs.io/docs/resources/zero-retention-mode>);
- não guardar nada (`enable_logging=false`) é só do plano Enterprise.

Recomendação: o agente apaga cada transcrição logo depois de gravar o texto, na F1.6. Transcrição sem id não dá para
apagar por aqui: contar, não calar.

## F1.6, METADE — reivindicar e gravar a leitura, em SQL (2026-12-27)

Migration `20261228010000_agente_pedido_processamento.sql`: as quatro RPCs que a edge vai chamar, só para `service_role`.
A edge e o cron ficam para depois da F0.2 (formato real da mídia): agendar antes chamaria uma URL que não existe.

**Quem decide a empresa é o banco.** O payload traz candidatos; `empresa` e `preco` são ignorados. Um candidato só da Oben
cujo código também está ativo na Colacor vira pendência `empresa` com os dois: em 2026-12-27 eram 420 códigos assim, e
aceitar o único candidato escolheria a empresa por omissão. Gêmeo inativo não conta.

**Decisões que o plano não fechava.** Serviço inexistente ou inativo é `sem_candidato`. `nao_pedido` com linha é `incerto`.
Motivo junto com classe é erro de quem chama (23514), e `midia_parcial` não vale como motivo de falha: a fila esconderia que
a releitura falhou.

**O que o Codex pegou:** mensagem que chegou e a triagem ainda não destinou não muda `mensagens_seq`, e a leitura velha era
gravada. A view `agente_pedido_mensagem_pendente` já avisava que a F1.6 tinha de consultá-la. Agora gravar devolve
`reprocessar`, e reivindicar não pega a entrada até a triagem passar. Também: `tentativas` ficava em -1 no descarte, lease
nulo passava, e a transcrição olhava o relógio antes da trava. Não procedeu em produção o `EXECUTE` automático dos
`sandbox_exec` (nenhuma função do agente o tem); mesmo assim a pós-condição agora exige a lista exata de quem executa.

**Ficou de fora, para antes da F1.10:**

- a Sombra (F1.9) tira da conta a entrada `nao_pedido` cuja releitura falhou depois (motivo preenchido). Corrigido em
  2026-12-29, na seção "F1.9, correção";
- aceito, sem correção: histórico atrasado que chega no meio de uma leitura também a descarta, embora a triagem o mande para
  outra entrada. Custa uma releitura; no último minuto do prazo de 2 horas, a entrada fecha como não lida, visível na fila.
  Evitar exigiria copiar aqui a regra de mensagem antiga da triagem;
- apagar a linha de configuração (só pelo SQL Editor) congela a triagem, lease vencido inclusive. Para desligar, `ativo = false`.

**Prova.** `db/test-agente-pedido-gravacao.sh`: 38 casos, duas sessões concorrentes e 31 sabotagens, em C e pt_BR.

## F1.9, correção — a releitura que falhou pesa no acerto (2026-12-29)

Migration `20261229140000_agente_pedido_sombra_releitura.sql`: uma condição em `agente_pedido_sombra_linhas`. A entrada lida
como `nao_pedido` que recebeu mensagem nova, e cuja releitura falhou, guarda o resultado antigo e ganha `motivo`. A medição a
tirava da conta; agora ela conta como não lida, e o que estava no pedido sai como `faltou`. No caso da prova, o relatório
dizia 90,9% onde o acerto era 83,3%.

- **Qualquer `motivo` conta como falha**, menos `agente_desligado`. `midia_parcial` com `nao_pedido` não existe: a gravação
  o converte em `incerto`.
- **O relatório pergunta à função o que ela contou**, em vez de repetir a regra. Assim a entrada não some nem conta em dobro,
  nem com a consulta nova sobre a função antiga (o intervalo entre o merge e o apply).
- **Como toda não lida, ela disputa o pedido com a vizinha do mesmo cliente:** as duas saem como `ambiguo`, fora do acerto.
- **Não muda:** entrada `pedido` ou `incerto` com releitura falha segue medida pelas linhas da última leitura boa. O item que
  veio nas mensagens não lidas já sai como `faltou`.

**Prova.** `db/test-agente-pedido-sombra.sh`: 43 casos em três fusos e 38 sabotagens, em C e pt_BR.

**Codex** (2 P1, 2 P2, 2 P3). Corrigidos: a consulta e a função em versões diferentes escondiam a entrada; a pós-condição
não via concessão a papel extra, e a sabotagem dela só exercitava a migration antiga; linha residual virava acerto; a trava
tinha janela com a função ausente.

**Ficou de fora, e foi corrigido na seção seguinte:** o corte do período aceitava qualquer `sync_pedidos` completo.

## F1.9, correção do corte do período (29/12/2026)

Só a consulta `db/consultas/agente-pedido-sombra.sql`, sem migration nem edge. O corte usava a data da última execução
"completa" de cada conta. Isso adiantava o período, e pedido que não chegou deixava de contar como `faltou`, em quatro casos:

1. Carga histórica com cursor (`use_cursor`), que não relê os pedidos recentes.
2. Chamada de pessoa sem cursor e com datas livres: grava "completa" e o log não guarda as datas. Só `triggered_by` a separa.
3. Pedido com desconto ou quantidade ilegível, que é pulado sem somar em `totalFailed`.
4. O buraco que some. A sincronização relê 5 dias: o pedido pulado sai da janela e os contadores voltam a zero. Exigir zero
   só na última execução adiaria o erro em 5 dias; o mesmo valia para `totalFailed` e para sincronização parada.

**Regra nova:** cada dia precisa de prova, duas execuções completas do cron entre um e cinco dias depois dele, sem
pular pedido, nas duas contas. O período para três dias antes do primeiro dia sem prova. Contador ausente não é zero.

**Medido** (`psql-ro`): de 13/06, começo útil do log, a 28/12, todo dia teve ao menos duas execuções completas e sem falha
nos cinco dias seguintes; de julho em diante, o pior teve 50. Os
contadores de ilegível só existem desde 28/11, então a regra inteira foi conferida nos últimos 30 dias: período até três
dias antes de hoje. `skippedNoClient` apareceu em toda
execução de setembro e outubro: exigir zero congelaria o relatório, então ele só avisa. `pedidosIdentidadeAmbigua` não esconde
pedido, que é gravado do mesmo jeito.

**Custo aceito:** buraco que ninguém conserta em 5 dias segura o período ali para sempre; carga posterior não o fecha. O
relatório mostra o primeiro dia sem prova por conta e quantas execuções pularam pedido. **Não detecta**, porque o log
não guarda: chamada manual com o segredo do cron e datas antigas; pedido novo sem item válido, ou sem código de cliente ou de
pedido, pulado sem contador; item acrescentado no Omie depois da importação e ainda não reconciliado. Fechar os três pede
mudança na edge `omie-vendas-sync` ou na reconciliação.

**Prova.** `db/test-agente-pedido-sombra.sh`: 45 controles e 51 sabotagens, em C e pt_BR.

**Codex** (2 P1, 2 P2, 2 P3). Corrigidos: uma resposta vazia do Omie, sozinha, provava o dia (agora são duas execuções boas; valer
a última da janela foi tentado e recusado, porque pedido já consertado seguraria o período para sempre); a prova não via buraco no começo da Sombra; a medição de 200 dias e os ids do log estavam descritos além do que são.
Declarados acima, por não estarem no log: o pedido pulado sem contador e o item acrescentado depois.

## Pedidos pulados sem rastro: a edge passa a contar (29/12/2026)

O `sync_pedidos` pulava pedido, ou parte dele, sem gravar número em `fin_sync_log.results`. Desde a `omie-vendas-sync` v1.83
saem quatro contadores, com até 20 ids cada:

- `pedidosSemCodigo`: sem código de cliente ou de pedido.
- `pedidosSemItem`: sem nenhum item com código de produto. A RPC `criar_pedidos_com_itens` já devolvia o número
  (`skipped_no_items`), que só ia ao console. A amostra traz candidatos: a RPC não diz quais pulou.
- `pedidosItemSemCodigo`: gravado sem um dos itens, porque o item veio sem código.
- `pedidosDivergentes`: já gravado, sem itens, que a RPC não completa porque total ou cliente diverge.

Resposta da RPC sem o número grava `null`, nunca zero. Nada muda no que é importado; sem migration.

O relatório da Sombra exige os quatro em zero para um dia ter prova. **Custo:** execução anterior ao deploy não tem os campos e
não prova, então a F1.10 só pode começar com a v1.83 no ar. Hoje isso não congela nada, porque o agente nunca foi ligado.

**Medido** (`psql-ro`): dos 32.996 pedidos importados do Omie, nenhum tem item sem código e nenhum está sem itens. Os que foram
pulados inteiros nunca foram contados: olhar `pedidosSemCodigo` e `pedidosSemItem` depois do deploy e antes de ligar. Se forem
rotina, a regra congela o período e precisa ser revista.

Continuam fora: chamada manual com o segredo do cron e datas antigas; item acrescentado depois da importação; e resposta do Omie
malformada (`pedido_venda_produto` que não é lista), lida como fim da paginação e nunca vista em produção.

**Prova.** `db/test-agente-pedido-sombra.sh`: 50 controles e 56 sabotagens, em C e pt_BR. `pedidos-pulados_test.ts` no Deno.

**Codex** (1 P1, 3 P2, 3 P3). Confirmou que o import não muda. Corrigidos: o divergente sem contador; o teste de ligação, que
aceitava pular a contagem com resposta nula; a linha do relatório, que chamava contador ausente de pedido pulado; e a descrição da
amostra e deste diário. Não mudou: a resposta malformada, declarada acima, e a contagem de um pedido repetido entre páginas, que só
pode sair a mais.
