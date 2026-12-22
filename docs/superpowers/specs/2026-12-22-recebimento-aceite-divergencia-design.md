# Recebimento — aceite de divergência com registro (correção antes do D)

> Desenho v1, 2026-12-22. Money-path. Base: `omie-nfe-recebimento` v2.5 e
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

## 2. Decisões do Lucas (2026-12-22)

- Aceitar a divergência com registro.
- Aceite por **botão no app, só para `master`** (hoje há 1 usuário master). A tela mostra pedido × recebido por
  item, ele justifica e confirma; o app relê o Omie na hora e só aceita os números que ele viu.
- 2ª opinião do Fable no lugar do Codex. O Codex fica pendente, a fazer antes de ligar a escrita.

## 3. Estado terminal

`status = 'efetivado'` + uma linha em `nfe_divergencia_aceita`. Não crio status novo: a NF **está** recebida no
Omie, e um status desconhecido cairia fora de lista, fila, KPI, reconcile e corante, que casam por texto. O que
distingue o aceite de uma confirmação que bateu é a linha do aceite, nunca o status.

- Flags `alterar_/etapa_/concluir_recebimento_ok` **não mudam**: o app não fez esses passos.
- Nenhuma linha `reconciliado` com `sucesso=true` é gravada, nem no aceite nem em consulta posterior.
- `efetivacao_erro` volta a NULL, como em toda NF efetivada.
- `retomada_encerrada` permanece: RCB21 (e RCB16, pelo status) seguem recusando qualquer escrita.

## 4. Banco

Arquivo `db/2026-12-22-recebimento-aceite-divergencia.sql`, idempotente, transacional, com PRÉ (md5 das funções
recriadas) e PÓS.

### 4.1 Tabela `nfe_divergencia_aceita`

`nfe_recebimento_id` uuid PK/FK (RESTRICT: aceite não some em cascata) · `aceito_por` uuid NOT NULL ·
`aceito_em` timestamptz do banco · `justificativa` text CHECK ≥ 15 · `execucao_id` · `epoca` · `intencao_id` (a
intenção de referência) · `impressao` text · `itens` jsonb · `versao` text. Uma por NF, imutável (UPDATE, DELETE e
TRUNCATE recusados por trigger).

`itens` é um array por sequência, união do pedido com o ativo no Omie:
`{nSequencia, pedido: {...}|null, recebido: {...}|null, diferencas: [texto]}`. Item só de um lado tem o outro
lado `null`, nunca zero. O `pedido` vem **do banco** (itens da intenção), não da edge.

RLS ligada; SELECT para `authenticated` com a mesma regra de armazém do ledger (1.7). Escrita só pela RPC. REVOKE
nomeado de `anon`, `authenticated`, `service_role`, `sandbox_exec*`; `claude_ro` só SELECT.

### 4.2 RPC `aceitar_divergencia_recebimento_nfe`

SECURITY DEFINER, EXECUTE só `service_role`. Numa transação, com a NF em `FOR UPDATE`:

1. argumentos e justificativa ≥ 15 caracteres (22023);
2. posse: lock **e** época, dentro de 7 min; senão NULL;
3. `p_executado_por` tem papel `master` no banco (RCB25) — além do gate da edge;
4. status `efetivacao_parcial` ou `falha_efetivacao` (RCB26);
5. existe `retomada_encerrada` (RCB27) — sem encerramento do dono, nada muda em relação a hoje;
6. existe `omie_recebida_vista` **desta** execução e época (RCB28) — o Omie foi lido como recebido nesta chamada;
7. intenção de referência = Concluir mais recente, senão Alterar mais recente, com itens (RCB29);
8. itens do Omie: array não vazio, sequência inteira única, produto e quantidade recebida numéricos e finitos
   (RCB29). Quantidade ausente num item ativo é leitura inconclusiva: recusa;
9. o banco compara e exige ≥ 1 diferença (RCB30): sem diferença, o caminho é a reconciliação normal;
10. grava o aceite, a linha `divergencia_aceita` no ledger e o `efetivado`.

### 4.3 Funções recriadas

- `nfe_efetivacao_guarda_insert`: `divergencia_aceita` só pela RPC do dono (RCB05).
- `nfe_efetivacao_guarda_intencao`: `divergencia_aceita` entra em `c_imutaveis`.
- `ler_estado_efetivacao_nfe`: `divergencia_aceita` entra no conjunto.

### 4.4 Fechar a forja

`REVOKE INSERT ON nfe_efetivacao_tentativas FROM sandbox_exec, sandbox_exec_fzvklzpomgnyikkfkzai` (se existirem).
SELECT fica. A PÓS confere por `has_table_privilege`.

## 5. Edge `omie-nfe-recebimento`

- `acao: "aceitar_divergencia"` com `justificativa` e `impressao`. Papel ≠ master → 403 antes de lock e Omie.
- Na bifurcação `recebida`, com `encerrada`, confronto não confirmado e leitura **conclusiva**:
  - `reconciliar`/`efetivar`: tudo como hoje, e a resposta ganha
    `aceite: {impressao, itens}` para a tela mostrar;
  - `aceitar_divergencia`: `impressao` igual → RPC; diferente → `modo: "divergencia_mudou"` com os números novos e
    nada gravado além da consulta.
- Leitura conclusiva = identidade ok, `cRecebido=S`, `cCancelada="N"`, conjunto ativo íntegro, quantidade e
  produto presentes em todo item ativo. Identidade contraditória no histórico → sem aceite.
- `aceitar_divergencia` com o Omie não recebido, cancelado ou sem encerramento → recusa, sem mudar status.
- Se o confronto passou a bater (corrigiram no Omie), segue a reconciliação normal.
- `impressao` = SHA-256 do conjunto ativo canônico (sequência, produto, quantidade recebida, unidade e quantidade
  da NF, local), ordenado por sequência.
- **NF já aceita consultada de novo** (hoje cairia em `pos_efetivacao`): impressão igual à aceita → sucesso
  `modo: "divergencia_aceita"`, sem linha `reconciliado`; diferente → `pos_efetivacao`, status preservado. Isto
  também torna idempotente o aceite cuja resposta se perdeu.

## 6. Tela

- `Já recebida no Omie?` e `Reprocessar` caem no mesmo ramo. Resposta com `aceite`: master vê o diálogo (tabela
  pedido × recebido × diferença, justificativa, confirmar); os demais veem que o responsável precisa aceitar.
- Lista: badge **"Efetivado com divergência"** para NF com aceite; `null` aparece como "não consta".
- Sensor: `recebimento.aceitar_divergencia` com o resultado, sem justificativa nem valores.

## 7. Quem mais lê

| Leitor | Efeito | Ação |
|---|---|---|
| `recebimento-funil.sql` | um passo do app aceito antes da rejeição (`sucesso=true`) faria a NF contar como "efetivada pelo app"; sem ele, como "fora do app" | coluna própria e exclusão das duas atuais |
| KPI "efetivadas hoje" | conta; está recebida | nenhuma |
| fila/lista | sai da fila aberta | badge |
| `omie-nfe-reconcile` | só toca `pendente` | nenhuma |
| `tint_entrada_wp_nfs` (corante) | usa a contagem física × NF, não o recebido no Omie | **em aberto para a revisão**: manter ou tratar o item divergente como desconhecido |
| estoque e custo | vêm do Omie, não deste status | nenhuma |

## 8. Prova

PG17 com falsificação em `C` e `pt_BR.UTF-8`: cada recusa pela SQLSTATE, com controle verde; login real de
`sandbox_exec*`; sabotagem de cada trava. Deno: aceite, impressão mudada, não recebida, sem encerramento, item
ausente, quantidade ausente, resposta perdida, consulta posterior. Vitest: diálogo por papel e badge.

## 9. Ordem de deploy

Migration → edge → tela. A v2.5 só recusaria a operação nova numa NF aceita, e só a edge nova aceita.
Nada disso roda sem autorização do Lucas, etapa por etapa.

## 10. Fora de escopo

INSERT de `sandbox_exec*` em `nfe_recebimentos` e o default ACL de `public`; as P2 menores do C2b-i; status
durável e `resolver_confirmacao_nfe` (C2b-ii).
