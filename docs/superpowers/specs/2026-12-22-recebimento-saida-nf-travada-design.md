# Recebimento — saída para a NF travada depois do Concluir

**Data:** 2026-12-22 · **Estado:** implementado, em PR draft; nada em produção · **Pré-requisito do PR D** (ligar `ARMAZENS_COM_ESCRITA`)
**Origem:** diário do 1.5-C2b-ii, seção "Antes de ligar a escrita". O Lucas autorizou desenhar em 2026-12-22.

## 1. Problema

Depois que o app pede o Concluir, três situações deixam a NF sem saída. Em todas, "Já recebida no Omie?" devolve sempre o mesmo.

| # | Situação | Por que trava |
|---|---|---|
| 1 | NF cancelada no Omie | `decidirAcaoRecebimento` decide `cancelada` antes de tudo e a edge recusa; o cron para |
| 2 | O Omie mostra a NF recebida, mas a leitura dos itens nunca vem completa | a régua diz `inconclusiva`; a edge não monta a oferta de aceite, e o banco também recusaria (RCB29) |
| 3 | Há diferença provada e, na mesma NF, um campo ausente | o banco diz `divergente`; o aceite é recusado pelo campo ausente, na edge e no banco |

**Hoje não há nenhuma NF nessa situação**: a escrita está desligada e `nfe_confirmacao` tem 0 linhas. É prevenção.
O caso 1 é alcançável: `ConsultarRecebimento` já devolveu `cCancelada = S` em duas NFs reais, na importação por chave
(`omie-nfe-recebimento-sync/chave.ts`; baixa em `db/2026-10-21-nfe-canceladas-descartadas.sql`).

## 2. Decisão central: uma tela, dois resultados

A ideia inicial era um encerramento único que "não conta como recebida". Ela está **errada para o corante, nos três casos**.
Nos casos 2 e 3 o Omie mostra `cRecebido = S`. No caso 1, a NF só chega aqui depois de `conferido`, e isso exige contagem
física igual à esperada (`nfe_conferencia_desfecho`): a mercadoria esteve na loja. Marcar só `descartado` tira a NF de
`tint_entrada_wp_nfs`, que passaria a contar **zero** litros onde a verdade é "quantidade desconhecida". Ausente não é zero.

| Saída | Casos | Estado final | Corante |
|---|---|---|---|
| **A. Encerrar NF cancelada** | 1 | `descartado` com `cancelada_encerrada_em` | quantidade **desconhecida** |
| **B. Aceitar com leitura incompleta** | 2 e 3 | `efetivado` com `divergencia_aceita_em` | quantidade **desconhecida** |

As duas são do `master`, com justificativa de 15 caracteres ou mais, a posse do lock e da época, e registro no ledger. O
gestor não escolhe a saída: a leitura do Omie feita **naquela chamada** decide qual é oferecida. Nenhum status novo.

`descartado` já é o estado das NFs canceladas no Omie (`db/2026-10-21-nfe-canceladas-descartadas.sql`) e já é recusado
pelo lock e pela reserva. As quatro descartadas de hoje não têm a marca nova e seguem fora do corante. `efetivado` com aceite já é tratado por tela, corante e guarda REC25.

## 3. Saída A — `encerrar_nfe_cancelada_omie`

RPC nova, `SECURITY DEFINER`, só `service_role`. Recebe NF, lock, época, execução, tentativa, justificativa, autor e versão.

Exige, nesta ordem, com a linha trancada:
1. posse (lock e época, menos de 7 min); perdida → `NULL`, como no aceite;
2. `user_roles.role = 'master'` para o autor, conferido no banco;
3. status `conferido`, `falha_efetivacao` ou `efetivacao_parcial`, sem aceite anterior;
4. nenhuma intenção com menos de 30 min;
5. evidência `omie_cancelada_vista` gravada **por esta execução e época**, com chave e `nIdReceb` iguais aos da NF;
6. **persistência:** outra execução já tinha visto a NF cancelada 60 min ou mais antes, sem leitura "não cancelada" no
   intervalo. `descartado` não volta pelo app, então uma leitura só não basta. O cron já passa pelo ramo e gera a primeira.

Efeito, em uma transação:
- NF: `status = 'descartado'`, `cancelada_encerrada_em` (coluna nova, só a RPC grava), `efetivado_at` e
  `confirmacao_intencao_id` nulos, motivo acrescentado em `observacoes`;
- `nfe_confirmacao` aberta: `estado = 'encerrada'`, `resolvida_em`, e `despacho`, `request_id`, `despachado_em` e
  `consumido_em` nulos (a tabela tem CHECK entre eles);
- ledger: `encerrada_cancelada`, com autor, justificativa e o rastro de recebimento (leitura `cRecebido = S`, recebida vista
  antes ou Concluir com sucesso). O diálogo mostra esse rastro: o estoque do Omie pode ter subido e precisa ser conferido lá.

**Corante:** `tint_entrada_wp_nfs` passa a incluir `descartado` com `cancelada_encerrada_em`, com `ml` nulo e motivo
`nf_cancelada_apos_conferida`, antes dos outros motivos.

**Edge:** grava `omie_cancelada_vista` quando lê `cCancelada = S` com identidade conferida, no clique e no cron. NF já
encerrada responde "já encerrada" pelo status, porque a reserva devolve nulo e pareceria "outra execução em andamento".

**Desfazer:** não há botão. É SQL pelo envelope, com o caso na mão.

**Fora da saída A:** NF já `efetivado` que é cancelada depois. O estoque dela já foi contado, e desfazer isso é outra decisão.

## 4. Saída B — aceite com leitura incompleta

Estende o aceite (#4744); não cria um segundo caminho.

- **Evidência.** Com `cRecebido = S`, `cCancelada = N` e itens incompletos, a edge grava `omie_recebida_vista` com
  `leitura_incompleta: true` e a impressão da leitura **com os ausentes explícitos** (`IMPRESSAO_VERSAO = 2`). Hoje a
  leitura incompleta não tem impressão.
- **Persistência.** Só vale se outra execução gravou `leitura_incompleta: true` **60 min ou mais antes**, sem leitura
  completa no intervalo. A linha antiga sem impressão não serve: ela também nasce com `cCancelada` ausente ou `S`. O caso 3
  pode pedir dois cliques, porque o cron para na primeira divergência; a tela diz a partir de que hora dá para aceitar.
- **Ciência.** Parâmetro `p_ciente_incompleta`. Sem ele, a recusa RCB29 de hoje continua igual.
- **Registro.** `nfe_divergencia_aceita` ganha `leitura_incompleta boolean NOT NULL DEFAULT false`. `itens` guarda pedido
  × lido, com o ausente como `null`. Se a lista veio quebrada (`integro = false`, em que a régua devolve `itens = []`),
  grava o pedido com `lido: null`. Nunca preenche o que faltou com o valor do pedido.
- **Leitura completa** continua no caminho atual, inclusive o RCB33 quando não há diferença.
- **Repetição.** `mesmaLeitura` compara pela impressão gravada quando o aceite foi incompleto. Sem isso, repetir o clique
  depois de uma resposta perdida diria "aceite desatualizado" para sempre.

- **Edge.** A oferta nasce em `montarOferta`, `processarAceite` e `julgarNoBanco`; as três mudam, não só a RPC.

**Compatibilidade.** A RPC nova tem 12 parâmetros, o 12º **sem DEFAULT**: com DEFAULT, as duas versões casariam com a
chamada de 11 chaves e o PostgREST responderia PGRST203. A de 11 vira um invólucro que chama a nova com `false`, para a edge no
ar continuar funcionando entre a migration e o deploy. Removê-la fica para depois da sonda.

**Ledger (A e B).** `omie_cancelada_vista` e `encerrada_cancelada` ficam **fora** do filtro de `ler_estado_efetivacao_nfe`:
`historico.ts` lança em operação desconhecida, e a v2.7 recusaria toda NF com essas linhas. As RPCs leem a evidência direto.
As duas entram na lista de imutáveis, e `encerrada_cancelada` só pode ser gravada pela RPC (RCB05).

## 5. Tela

No mesmo lugar do aceite atual, só para master, um diálogo com texto por saída:

- **A:** "O Omie mostra esta NF **cancelada**. Encerrar tira a NF do recebimento e não tem volta pelo app. Confira
  no Omie se o estoque dela foi estornado. Se a mercadoria ficou na loja, ela precisa entrar pela NF que substituiu esta."
- **B:** "O Omie mostra esta NF **recebida**, mas não informou: [campos por item]. Confira no Omie antes. A NF fica como
  recebida, com quantidade desconhecida." Mostra também as diferenças provadas, se houver.

O selo da B é "Efetivado sem conferência completa", distinto de "com divergência". Pede o Publish.

## 6. O que continua travado, de propósito

- **A consulta ao Omie falha sempre.** Sem leitura não há prova de recebida nem de cancelada. O cron para e avisa.
- **`cRecebido = S` sem `cCancelada`.** Não dá para saber se está cancelada.
- **NF sem intenção legível** no histórico (`fluxo.ts`, ramo de intenção ilegível).
- **Histórico com outra conta, chave ou recebimento** (RCB29).

Nesses quatro, atestar à mão seria trocar prova por palavra. Se acontecer de verdade, decide-se com o caso real na mão.

## 7. Prova exigida

PG17 em `LC_ALL=C` e `pt_BR.UTF-8`, com falsificação (uma sabotagem por vez, controle verde na mesma invocação):

- A sem evidência, com evidência de outra execução, outra época ou outra chave → recusa; não-master → recusa; intenção
  de 29 min → recusa; NF armada → `descartado` e confirmação `encerrada`; reserva posterior → nenhuma linha.
- B sem ciência → RCB29; primeira leitura incompleta → recusa; segunda da mesma execução → recusa; 59 min → recusa e
  60 min → aceita; leitura completa com ciência → caminho atual.
- A com uma leitura só, ou com 59 min → recusa; leitura "não cancelada" no meio → recusa.
- Corante: A e B dão `ml` nulo com motivo; as quatro descartadas de hoje continuam fora.
- Aceite com 11 chaves **pelo PostgREST** funciona igual a hoje, com as duas versões no banco.
- `ler_estado_efetivacao_nfe` com as linhas novas no ledger devolve o mesmo que sem elas.
- Edge: `omie_cancelada_vista` só com identidade conferida; repetição do aceite B idempotente.
- ACL: só `service_role` executa; `PUBLIC`, `anon` e `authenticated` não.

## 8. Entrega

Um PR: migration (antes do merge) → edge v2.8 → sonda → Publish. A escrita no Omie continua desligada.
Rollback: a edge volta para a v2.7, que usa a RPC de 11 parâmetros. NFs já encerradas ou aceitas ficam como
estão. Na v2.7, reconsultar uma aceita pela saída B responde "aceite desatualizado", sem alterar nada.

## 9. Decisões do Lucas

1. **Espera de 60 min com duas leituras** antes de encerrar ou aceitar. Protege contra um soluço do Omie; o custo é a NF
   ficar mais uma hora na tela.
2. **NF cancelada depois de conferida deixa o corante "desconhecido"** enquanto ela estiver na janela da conta, mesmo que a
   mercadoria tenha voltado para o fornecedor.

## 10. O que a implementação definiu além do texto acima

- **Duas migrations, nesta ordem:** `db/2026-12-24-tint-corante-nf-cancelada-encerrada.sql` e depois
  `db/2026-12-24-recebimento-saida-nf-travada.sql`. A segunda recusa rodar sem a primeira: nunca existe NF encerrada
  que o corante ainda conte.
- **Os 60 minutos saem de uma função só,** `nfe_leitura_omie_desde(nf, 'cancelada' | 'incompleta')`: desde quando o Omie
  mostra aquilo sem leitura bem-sucedida diferente no meio. As duas RPCs decidem por ela (RCB34) e a tela só exibe o horário.
- **Toda leitura bem-sucedida deixa rastro,** inclusive no cron, que passou a gravar `consultar` e
  `omie_cancelada_vista`. Se o rastro não grava, o cron fecha como `sem_verificacao`: a sequência não fica com buraco.
- **O diagnóstico também interrompe** a contagem: ele não guarda o que leu. Só atrasa, nunca libera antes da hora.
- **Recebida e cancelada na mesma resposta** não é leitura diferente: a edge grava a recebida antes da cancelada, e a
  contagem da cancelada aceita essa ordem quando a evidência diz `recebido: "S"`.
- **O horário na tela é só aviso:** não trava o botão, porque o relógio do aparelho pode estar errado. O banco decide.
- **A contagem confia no `service_role`:** ele pode datar ou apagar linhas de leitura. Nenhuma edge nem função faz isso.
- **Leitura incompleta que muda de números** continua contando como a mesma situação; aceita-se sempre a leitura do clique.
- **Limites aceitos da contagem:** ela só vê as leituras desta edge (os syncs leem o Omie sem passar por este ledger); e, no
  clique, uma leitura diferente cujo rastro o banco não gravou não interrompe (exige banco e Omie falhando juntos).
- **Ordem do Publish:** depois das migrations. A lista lê `nfe_divergencia_aceita.leitura_incompleta`; sem a coluna, ela não abre.
- **Resposta recusada pelo Omie não é leitura incompleta:** item faltando ali é defeito da resposta.
- **A impressão da leitura incompleta é outra versão (2)** e nunca se compara com a da completa.
- **Não provado:** a resolução do PostgREST entre as duas assinaturas do aceite (11 e 12 parâmetros) foi conferida pela
  aridade e por chamada nomeada em SQL, sem PostgREST real.
  Também não: o que o Omie real devolve para uma NF cancelada (se vem sem chave ou com erro, ela segue travada, §6).
