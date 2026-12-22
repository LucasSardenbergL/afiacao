# Recebimento — aceite de divergência com registro (correção antes do D)

> Desenho v2, 2026-12-22 (v1 revisada pelo Fable: APROVADO COM RESSALVAS, sem P0; §11). Money-path. Base: `omie-nfe-recebimento` v2.5 e
> `db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql`, ambos em produção.
> `ARMAZENS_COM_ESCRITA` continua VAZIA: nada aqui liga a escrita no Omie.

## 1. Problemas

**P1 — NF sem estado terminal.** O Omie rejeita o Alterar; o dono encerra a retomada; alguém recebe a NF direto
no Omie com quantidade diferente da intenção rejeitada. O confronto falha e a NF fica em `efetivacao_parcial`.
O app não escreve (RCB21), a RPC não encerra de novo (RCB09) e nenhuma consulta futura muda isso.

**P2 — ledger forjável.** `sandbox_exec` e `sandbox_exec_fzvklzpomgnyikkfkzai` têm INSERT em
`nfe_efetivacao_tentativas`. Provado no PG17 (2026-12-22, `C` e `pt_BR.UTF-8`, 57/57, login real do papel):
gravam `reconciliado`, `omie_recebida_vista`, Concluir com sucesso, `alterar_recebimento` (resultado) e
`consulta_resolvida` sobre pendência real (a pendência some da leitura da edge), com autor e data falsos.
`REVOKE INSERT` barra as cinco operações (42501) e preserva a leitura do papel e a escrita do `service_role`.

**P1b — a mesma falta de saída sem encerramento.** O app conclui, o Omie mostra a NF recebida e divergente, e ninguém
encerrou antes. Reproduzido no PG17 (2026-12-22, `C` e `pt_BR.UTF-8`, 6/6): sem recebida vista o encerramento passa
(controle); depois que a edge grava `omie_recebida_vista`, ele é recusado com RCB09, pelo ramo da recebida vista. O
teste do aceite tem de incluir este cenário.

## 2. Decisões do Lucas (2026-12-22)

- Aceitar a divergência com registro.
- Aceite por **botão no app, só para `master`** (hoje há 1 usuário master). A tela mostra pedido × recebido por
  item, ele justifica e confirma; o app relê o Omie na hora e só aceita os números que ele viu.
- O aceite vale **sem encerramento prévio** quando o app concluiu a NF e o Omie a mostra recebida com quantidade ou
  local diferente, com as mesmas travas (resposta dada na sessão do 1.5-C2 e repassada por ela).
- Vale **também** quando o Omie rejeitou o pedido, sem Concluir, e a NF foi recebida lá antes do encerramento
  (respondido nesta sessão, com as mesmas travas).
- 2ª opinião do Fable no lugar do Codex. O Codex fica pendente, a fazer antes de ligar a escrita.

## 3. Estado terminal

`status = 'efetivado'` + uma linha em `nfe_divergencia_aceita`. Não crio status novo: a NF **está** recebida no
Omie, e um status desconhecido cairia fora de lista, fila, KPI, reconcile e corante, que casam por texto. O que
distingue o aceite de uma confirmação que bateu é a linha do aceite, nunca o status.

- **Marcador na própria NF:** coluna nova `nfe_recebimentos.divergencia_aceita_em timestamptz`, gravada só pela RPC.
  O sinal viaja na linha: quem não faz o join, ou tem o SELECT do aceite negado, ainda distingue (P1-4). Entra na
  guarda REC25 (`authenticated` não a muda) e `service_role` também não a grava.
- `efetivado_at` = `divergencia_aceita_em` = `aceito_em`, o mesmo relógio do banco (P1-1: KPI e corante dependem dele).
- O banco recusa `reconciliado` com `sucesso=true` em NF aceita (RCB33): a regra não depende só da edge.
- Flags `alterar_/etapa_/concluir_recebimento_ok` **não mudam**: o app não fez esses passos.
- Nenhuma linha `reconciliado` com `sucesso=true` é gravada, nem no aceite nem em consulta posterior.
- `efetivacao_erro` volta a NULL, como em toda NF efetivada.
- A escrita não reabre: `retomada_encerrada`, se existe, permanece (RCB21), e o status recusa por RCB16. Como o aceite
  pode vir sem encerramento, a guarda da NF também recusa que `service_role` tire a NF aceita de `efetivado`.

## 4. Banco

Arquivo `db/2026-12-22-recebimento-aceite-divergencia.sql`, idempotente, transacional, com PRÉ (md5 das funções
recriadas) e PÓS.

### 4.1 Tabela `nfe_divergencia_aceita`

`nfe_recebimento_id` uuid PK/FK (RESTRICT: aceite não some em cascata) · `aceito_por` uuid NOT NULL ·
`aceito_em` timestamptz do banco · `justificativa` text CHECK ≥ 15 · `execucao_id` · `epoca` · `intencao_id` (a
intenção de referência) · `evidencia_id` (a linha `omie_recebida_vista` usada) · `impressao` text ·
`impressao_versao` int · `itens` jsonb · `concluir_sem_desfecho` boolean · `versao` text. `aceito_por` sem FK em
cascata. Uma por NF, imutável (UPDATE, DELETE e
TRUNCATE recusados por trigger).

`itens` é um array por sequência, união do pedido com o ativo no Omie:
`{nSequencia, pedido: {...}|null, recebido: {...}|null, diferencas: [texto]}`. Item só de um lado tem o outro
lado `null`, nunca zero. O `pedido` vem **do banco** (itens da intenção), não da edge.

RLS ligada, com a regra de armazém do ledger (1.7). ACL por allowlist (`aclexplode`), não por lista de papéis:
`authenticated`, `service_role` e `claude_ro` só SELECT (GRANT explícito); ninguém mais tem nada. A PÓS prova os dois
lados: o SELECT de `authenticated` existe e a escrita não. O INSERT acontece com a linha da NF já
travada (`FOR UPDATE`).

### 4.2 RPC `aceitar_divergencia_recebimento_nfe`

SECURITY DEFINER, EXECUTE só `service_role`. Numa transação, com a NF em `FOR UPDATE`:

1. argumentos e justificativa ≥ 15 caracteres (22023);
2. posse: lock **e** época, dentro de 7 min; senão NULL;
3. `p_executado_por` tem papel `master` no banco (RCB25) — além do gate da edge;
4. status `efetivacao_parcial` ou `falha_efetivacao` (RCB26);
5. existe intenção de escrita do app nesta NF (RCB27), encerrada ou não. Sem intenção não há pedido a confrontar:
   segue a reconciliação de hoje. Sem encerramento, a última intenção tem de ter ≥ 30 min, a mesma espera do
   encerramento (RCB27). Envio em andamento: quem envia segura o lock, e o aceite exige o próprio lock e época; a
   espera cobre a execução que morreu depois de enviar;
6. existe `omie_recebida_vista` **desta** execução e época com `detalhe.impressao = p_impressao` (RCB28): amarra a
   evidência aos números aceitos. A edge grava a impressão nessa linha (`null` se a leitura não é conclusiva);
7. intenção de referência = Concluir mais recente, senão Alterar mais recente, com itens (RCB29);
8. itens do Omie: array não vazio, chaves em conjunto fechado (§5), sequência inteira única, todo campo presente e
   finito (RCB29). Campo ausente num item ativo é leitura inconclusiva: recusa;
9. o banco calcula e grava as diferenças pela **régua única** (§4.5). Qualquer motivo de inconclusão → recusa
   (RCB29), mesmo com diferença provada. Nenhuma diferença → recusa (RCB33): o caminho é a reconciliação. Teste de paridade: toda divergência conclusiva da edge dá ≥ 1 diferença aqui (P1-2);
   calcula também `concluir_sem_desfecho` (Concluir pedido sem decisão `nao_enviado` — P1-5);
10. grava o aceite, a linha `divergencia_aceita` no ledger e o `efetivado`.

### 4.3 Funções recriadas

- `nfe_efetivacao_guarda_insert`: `divergencia_aceita` só pela RPC do dono (RCB05).
- `nfe_efetivacao_guarda_intencao`: `divergencia_aceita` entra em `c_imutaveis`.
- `ler_estado_efetivacao_nfe`: `divergencia_aceita` entra no conjunto.
- `nfe_conferencia_guarda_nf`: `divergencia_aceita_em` só muda por função do dono (REC25), para `authenticated` e
  `service_role`. Não uso `nfe_efetivacao_controle_guarda`, que o C2b-ii recria.

**PRÉ por md5, em toda função recriada:** aborta se o corpo vivo não for o predecessor revisado nem o desta migration.
Sem isso, reaplicar esta depois da do C2b-ii apagaria o que ela acrescenta em `ler_estado_efetivacao_nfe`.

### 4.4 Fechar a forja

Arquivo próprio, aplicável sozinho e **antes** do aceite: `db/2026-12-22-recebimento-ledger-sem-insert-sandbox.sql`,
provado por `db/test-recebimento-ledger-sem-insert-sandbox.sh`.

### 4.5 Régua única (compartilhada com o resolver do C2b-ii)

`nfe_confrontar_itens_recebimento(p_pedido jsonb, p_lido jsonb) RETURNS jsonb`, IMMUTABLE, sem EXECUTE para papel do
app. Devolve, em separado, `diferencas` e `inconclusivos`, além de `integro` e `itens` (pedido × lido por sequência).
A tabela de casos é a da §5 do desenho v3 do C2b-ii: conjunto não íntegro não prova diferença; tolerância 1e-9;
unidade por `upper(btrim())`; `cNaoGerarMovEstoque='S'` é diferença. Acréscimos: unidade em branco vale como ausente;
pedido malformado lança (a intenção é imutável e já validada). A edge v2.5 conta campo ausente como divergência; aqui
ele é inconclusão, e é a régua do banco que decide o aceite.

## 5. Edge `omie-nfe-recebimento`

- `acao: "aceitar_divergencia"` com `justificativa` e `impressao`. Papel ≠ master → 403 antes de lock e Omie.
- Na bifurcação `recebida`, com intenção no histórico (passo 5 da §4.2), confronto não confirmado e leitura **conclusiva**:
  - `reconciliar`/`efetivar`: tudo como hoje, e a resposta ganha
    `aceite: {impressao, itens}` para a tela mostrar;
  - `aceitar_divergencia`: `impressao` igual → RPC; diferente → `modo: "divergencia_mudou"` com os números novos e
    nada gravado além da consulta.
- Leitura conclusiva = identidade ok, `cRecebido=S`, `cCancelada="N"`, conjunto ativo íntegro, quantidade e
  produto presentes em todo item ativo. Identidade contraditória no histórico → sem aceite.
- `aceitar_divergencia` com o Omie não recebido ou cancelado, ou fora do passo 5 da §4.2 → recusa, sem mudar status.
- Se o confronto passou a bater (corrigiram no Omie), segue a reconciliação normal.
- **Um só conjunto de campos** para impressão, `recebido` e diferenças, o mesmo de `confrontarComPretendidos`:
  sequência, produto, quantidade recebida, unidade de estoque, unidade e quantidade da NF, local e
  `cNaoGerarMovEstoque`. A tela mostra em destaque o item que não movimentou estoque.
- `impressao` = SHA-256 desse conjunto canônico, por sequência, com `impressao_versao`.
- **NF já aceita consultada de novo** (hoje cairia em `pos_efetivacao`): compara o `recebido` gravado, não o hash.
  Igual → sucesso `modo: "divergencia_aceita"`, sem linha `reconciliado` (é o que torna idempotente o aceite cuja
  resposta se perdeu). Diferente, inclusive se passou a bater com o pedido → `aceite_desatualizado`, com mensagem
  própria e status preservado. Não há segundo aceite.
- **Trégua de 61 s:** a releitura usa o mesmo parâmetro da consulta que abriu o diálogo e pode esperar até ~60 s.
  `throttle` não fecha o diálogo nem perde a justificativa.

## 6. Tela

**Ordem de deploy:** a lista lê `nfe_recebimentos.divergencia_aceita_em`. Publish antes da migration quebra a lista (42703).

- `Já recebida no Omie?` e `Reprocessar` caem no mesmo ramo. Resposta com `aceite`: master vê o diálogo (tabela
  pedido × recebido × diferença, justificativa, confirmar); os demais veem que o responsável precisa aceitar.
- Lista: badge **"Efetivado com divergência"** para NF com aceite; `null` aparece como "não consta".
- `concluir_sem_desfecho` → aviso próprio no diálogo: o app pediu a conclusão e não teve resposta; confira no Omie se
  há **uma só** entrada. O badge e o funil distinguem o caso.
- O diálogo usa o papel real de `useAuth()`, não o da lente "Ver como". `RecebimentoConferencia.tsx`
  não exibe status da NF: não recebe badge.
- O `aceite` da 1ª chamada vem em corpo ≠2xx: `VereditoEfetivacao` passa a carregá-lo, com teste por esse caminho.
- Sensor: `recebimento.aceitar_divergencia` com o resultado, sem justificativa nem valores.

## 7. Quem mais lê

| Leitor | Efeito | Ação |
|---|---|---|
| `recebimento-funil.sql` | um passo do app aceito antes da rejeição (`sucesso=true`) faria a NF contar como "efetivada pelo app"; sem ele, como "fora do app" | coluna própria e exclusão das duas atuais |
| KPI "efetivadas hoje" | conta; está recebida | nenhuma |
| fila/lista | sai da fila aberta | badge |
| `omie-nfe-reconcile` | só toca `pendente` | nenhuma |
| `tint_entrada_wp_nfs` (corante) | creditaria os litros da NF como se nada divergisse | itens da NF aceita viram desconhecidos (`nf_aceita_com_divergencia`), lidos de `divergencia_aceita_em`. Arquivo próprio; **pré-requisito de ligar a escrita** |
| estoque e custo | vêm do Omie, não deste status | nenhuma |

**Corante: o que "desconhecido" causa** (Fable, 2026-12-22; provado em `db/test-tint-estoque-wp-estimador.sh`, cenários
NA e NB). É o comportamento de hoje das NFs divergentes, herdado pela aceita:

- O WP da nota fica `desconhecido` até sair do livro: cerca de 60 dias da emissão, com uma contagem feita 30 dias ou mais
  depois dela. Recontar logo não libera. O aceite é por NF: todos os WPs da nota ficam assim, mesmo sem divergência neles.
- A nota sem litros não fecha o pedido, que volta ao a caminho por até 30 dias do envio. Com a política WP ligada, o físico
  do Omie (que já inclui a lata) somaria com o pedido e o app **compraria a menos**.
- Hoje não pesa: política WP ligada em 0 de 14, nenhum aceite. **Resolver antes de ligar a política WP** junto com a escrita.

## 8. Prova

PG17 com falsificação em `C` e `pt_BR.UTF-8`: cada recusa pela SQLSTATE, com controle verde; login real de
`sandbox_exec*`; sabotagem de cada trava. Deno: aceite, impressão mudada, não recebida, sem encerramento, item
ausente, quantidade ausente, resposta perdida, consulta posterior, trégua. Vitest: diálogo por papel e badge.
**O estado é inalcançável em produção hoje** (escrita desligada, 0 intenções): não haverá sonda do aceite. A 1ª
execução real é item da ligação da escrita.

## 9. Ordem de deploy

Ledger sem INSERT → migration do aceite → edge → tela. Não voltar a edge para a v2.5 depois do 1º aceite. A v2.5 só recusaria a operação nova numa NF aceita, e só a edge nova aceita.
Nada disso roda sem autorização do Lucas, etapa por etapa.

## 10. Fora de escopo

INSERT de `sandbox_exec*` em `nfe_recebimentos` e o default ACL de `public`; as P2 menores do C2b-i; status
durável e `resolver_confirmacao_nfe` (C2b-ii).

Continuam presos, por desenho: leitura do Omie incompleta de forma persistente; `cRecebido=S` sem `cCancelada`; NF
cancelada no Omie depois de encerrada; histórico com identidade contraditória.

## 11. Revisões

- **Fable, desenho v1 (2026-12-22): APROVADO COM RESSALVAS, sem P0.** P1-1 `efetivado_at`; P1-2 campos do confronto;
  P1-3 ordem inversa; P1-4 marcador na linha; P1-5 Concluir sem desfecho. Incorporadas acima; a P1-3, pelas
  duas decisões do Lucas (§2). Das P2, entraram evidência amarrada, trégua, versão da impressão, ACL por allowlist e rollback.
- **Codex: pendente**, a fazer antes de ligar a escrita.

## 2ª opinião do código (Fable, 2026-12-22): aprovado com ressalvas, nenhum P0

- **Corrigido:** borda da tolerância (a régua SQL passou a usar a aritmética da edge); NF aceita não volta à
  orientação de retomada; justificativa contada por caractere e zerada quando os números mudam; funil com a NF
  aceita fora das duas colunas de efetivadas; dono da RPC conferido na PÓS; sabotagens que faltavam.
- **Ordem de deploy (P1):** o PR fica em draft até a migration do aceite estar aplicada e conferida.
- **Aceito como está:** o banco confere a impressão contra a evidência, mas não recalcula o hash de `p_lido`
  (só o `service_role` chama a RPC); a impressão cobre o lado do Omie, não o pedido de referência, porque
  trocá-lo com a NF recebida exigiria reabri-la no Omie e enviar uma intenção nova.
- **Sem cobertura:** ramo INSERT da marca e caminho `authenticated` da guarda da NF. O funil não distingue o
  aceite com Concluir sem desfecho (fica em `nfe_divergencia_aceita`).
- **Codex:** pendente, antes de ligar a escrita.
