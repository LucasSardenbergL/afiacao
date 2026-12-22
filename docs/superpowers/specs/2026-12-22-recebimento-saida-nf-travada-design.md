# Recebimento — saída para a NF travada depois do Concluir

**Data:** 2026-12-22 · **Estado:** desenho, nada implementado · **Pré-requisito do PR D** (ligar `ARMAZENS_COM_ESCRITA`)
**Origem:** diário do 1.5-C2b-ii, seção "Antes de ligar a escrita". O Lucas autorizou desenhar em 2026-12-22.

## 1. Problema

Depois que o app pede o Concluir, três situações deixam a NF sem saída. Em todas, "Já recebida no Omie?" devolve sempre o mesmo.

| # | Situação | Por que trava |
|---|---|---|
| 1 | NF cancelada no Omie | `decidirAcaoRecebimento` decide `cancelada` antes de tudo e a edge recusa; o cron para |
| 2 | O Omie mostra a NF recebida, mas a leitura dos itens nunca vem completa | a régua diz `inconclusiva`; o aceite recusa (RCB29) |
| 3 | Há diferença provada e, na mesma NF, um campo ausente | o banco diz `divergente`; o aceite recusa pelo campo ausente (RCB29) |

**Hoje não há nenhuma NF nessa situação**: a escrita está desligada e `nfe_confirmacao` tem 0 linhas. É prevenção.

## 2. Decisão central: uma tela, dois resultados

A ideia inicial era um encerramento único que "não conta como recebida". Ela está **errada nos casos 2 e 3**. Neles o Omie
mostra `cRecebido = S`: a mercadoria e o estoque existem. Marcar `descartado` tira a NF do corante
(`tint_entrada_wp_nfs` filtra `status <> 'descartado'`), e o consumo passaria a contar **zero** litros onde a verdade é
"quantidade desconhecida". Ausente não é zero.

| Saída | Casos | Estado final | Corante |
|---|---|---|---|
| **A. Encerrar NF cancelada** | 1 | `descartado` | fora da conta (regra atual das canceladas) |
| **B. Aceitar com leitura incompleta** | 2 e 3 | `efetivado` com `divergencia_aceita_em` | quantidade **desconhecida** |

As duas são do `master`, com justificativa de 15 caracteres ou mais, a posse do lock e da época, e registro no ledger. O
gestor não escolhe a saída: a leitura do Omie feita **naquela chamada** decide qual é oferecida. Nenhum status novo.

`descartado` já é o estado das NFs canceladas no Omie (`db/2026-10-21-nfe-canceladas-descartadas.sql`) e já é recusado
pelo lock e pela reserva. `efetivado` com aceite já é tratado por tela, corante e guarda REC25.

## 3. Saída A — `encerrar_nfe_cancelada_omie`

RPC nova, `SECURITY DEFINER`, só `service_role`. Recebe NF, lock, época, execução, tentativa, justificativa, autor e versão.

Exige, nesta ordem, com a linha trancada:
1. posse (lock e época, menos de 7 min); perdida → `NULL`, como no aceite;
2. `user_roles.role = 'master'` para o autor, conferido no banco;
3. status `conferido`, `falha_efetivacao` ou `efetivacao_parcial`, sem aceite anterior;
4. nenhuma intenção com menos de 30 min;
5. evidência `omie_cancelada_vista` gravada **por esta execução e época**, com chave e `nIdReceb` iguais aos da NF.

Efeito, em uma transação: `status = 'descartado'`, `efetivado_at` nulo, `confirmacao_intencao_id` nulo,
`nfe_confirmacao.estado = 'encerrada'` se houver linha aberta, motivo em `observacoes` (acrescenta, não sobrescreve) e
linha `encerrada_cancelada` no ledger com autor, justificativa e se o Omie já tinha mostrado a NF recebida antes.

A edge passa a gravar `omie_cancelada_vista` quando lê `cCancelada = S` com identidade conferida. Hoje ela só recusa.

**Fora da saída A:** NF já `efetivado` que é cancelada depois. O estoque dela já foi contado, e desfazer isso é outra decisão.

## 4. Saída B — aceite com leitura incompleta

Estende o aceite (#4744); não cria um segundo caminho.

- **Evidência.** Com `cRecebido = S`, `cCancelada = N` e itens incompletos, a edge grava `omie_recebida_vista` com
  `leitura_incompleta: true` e a impressão da leitura **com os ausentes explícitos** (`IMPRESSAO_VERSAO = 2`). Hoje a
  leitura incompleta não tem impressão.
- **Persistência.** Só vale se outra execução já tinha visto a NF recebida e incompleta **60 min ou mais antes**. Um
  soluço do Omie não vira aceite.
- **Ciência.** Parâmetro `p_ciente_incompleta`. Sem ele, a recusa RCB29 de hoje continua igual.
- **Registro.** `nfe_divergencia_aceita` ganha `leitura_incompleta boolean NOT NULL DEFAULT false`. `itens` guarda pedido
  × lido, com o ausente como `null`. Se a lista veio quebrada (`integro = false`, em que a régua devolve `itens = []`),
  grava o pedido com `lido: null`. Nunca preenche o que faltou com o valor do pedido.
- **Leitura completa** continua no caminho atual, inclusive o RCB33 quando não há diferença.
- **Repetição.** `mesmaLeitura` compara pela impressão gravada quando o aceite foi incompleto. Sem isso, repetir o clique
  depois de uma resposta perdida diria "aceite desatualizado" para sempre.

**Compatibilidade.** A RPC nova tem 12 parâmetros. A de 11 vira um invólucro que chama a nova com `false`, para a edge no
ar continuar funcionando entre a migration e o deploy. Removê-la fica para depois da sonda.

## 5. Tela

No mesmo lugar do aceite atual, só para master, um diálogo com texto por saída:

- **A:** "O Omie mostra esta NF **cancelada**. Encerrar tira a NF do recebimento, e ela não entra na conta do corante. Se a
  mercadoria ficou na loja, ela precisa entrar pela NF que substituiu esta."
- **B:** "O Omie mostra esta NF **recebida**, mas não informou: [campos por item]. Confira no Omie antes. A NF fica como
  recebida, com quantidade desconhecida." Mostra também as diferenças provadas, se houver.

O selo da B é "Efetivado sem conferência completa", distinto de "com divergência". Pede o Publish.

## 6. O que continua travado, de propósito

- **A consulta ao Omie falha sempre.** Sem leitura não há prova de recebida nem de cancelada. O cron para e avisa.
- **`cRecebido = S` sem `cCancelada`.** Não dá para saber se está cancelada.
- **Histórico com outra conta, chave ou recebimento** (RCB29).

Nesses três, atestar à mão seria trocar prova por palavra. Se acontecer de verdade, decide-se com o caso real na mão.

## 7. Prova exigida

PG17 em `LC_ALL=C` e `pt_BR.UTF-8`, com falsificação (uma sabotagem por vez, controle verde na mesma invocação):

- A sem evidência, com evidência de outra execução, outra época ou outra chave → recusa; não-master → recusa; intenção
  de 29 min → recusa; NF armada → `descartado` e confirmação `encerrada`; reserva posterior → nenhuma linha.
- B sem ciência → RCB29; primeira leitura incompleta → recusa; segunda da mesma execução → recusa; 59 min → recusa e
  60 min → aceita; leitura completa com ciência → caminho atual.
- Corante: B dá `ml` nulo com motivo; A não aparece.
- Assinatura de 11 parâmetros idêntica à de hoje.
- Edge: `omie_cancelada_vista` só com identidade conferida; repetição do aceite B idempotente.
- ACL: só `service_role` executa; `PUBLIC`, `anon` e `authenticated` não.

## 8. Entrega

Um PR: migration (antes do merge) → edge v2.8 → sonda → Publish. A escrita no Omie continua desligada.
Rollback: a edge volta para a v2.7, que usa a RPC de 11 parâmetros. NFs já encerradas ou aceitas ficam como estão.

## 9. Decisões do Lucas

1. **NF cancelada com mercadoria já contada na loja:** a proposta é encerrar com o aviso e deixar a entrada pela NF
   substituta. Até ela chegar, o corante não enxerga essa mercadoria.
2. **Espera de 60 min** antes do aceite incompleto.
