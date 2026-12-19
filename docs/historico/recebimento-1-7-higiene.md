# Recebimento 1.7: higiene (D16/R5.4, R13.4, R13.6)

> Plano: [`plans/2026-12-13-recebimento-estado-da-arte.md`](../superpowers/plans/2026-12-13-recebimento-estado-da-arte.md), Fase 1, PR 1.7.
> Migration: `db/2026-12-19-recebimento-1-7-rls-armazem.sql` · prova: `db/test-recebimento-1-7-rls-armazem.sh`.

## O que mudou

### 1. D16 / R5.4: rateio de departamento `qtd × valor total`

**Já estava resolvido. Nada mudou neste PR.** O cálculo vivia no passo 3 da `process-nfe`
(`AlterarRecebimento` + `ListarDepartamentos`). O PR 1.4 (#4681, "efetivação única") removeu o caminho
inteiro de escrita da `process-nfe`, e o rateio saiu junto (desvio 5 do histórico do 1.4).

Conferido em 2026-12-19: não há `vDepartamento`, `pDepartamento` nem `ListarDepartamentos` em
`supabase/functions/` nem em `src/`. A única ocorrência é uma fixture de `ConsultarRecebimento` (a
resposta do Omie) em `efetivacao-helpers.test.ts`. A edge `omie-nfe-recebimento` não manda
departamento ao Omie.

### 2. R13.4: RLS por armazém do staff

Antes, qualquer staff (master ou employee) lia e escrevia NF, itens e lotes de **qualquer** armazém.
Também **não existia vínculo staff↔armazém** em lugar nenhum do banco. Na prod de 2026-12-19 havia
1 master, 1 employee e 2 armazéns ativos (CC, OB).

- **`recebimento_staff_armazens(user_id, warehouse_id)`**: o vínculo.
  - RLS ligada, `REVOKE` de `PUBLIC`/`anon`/`authenticated` e depois `GRANT SELECT, INSERT, DELETE` a `authenticated`.
  - Cada um vê o próprio vínculo. Só master concede ou revoga, e ninguém faz UPDATE.
- **Helpers `SECURITY DEFINER`**: `recebimento_pode_armazem(warehouse)`, `recebimento_pode_nfe(nf)` e `recebimento_pode_item(item)`.
  - Master sempre passa. Employee passa só com vínculo. O resto, incluindo quem chama sem identidade, recebe `false`.
  - `EXECUTE` fechado a `anon` (a prod dá `EXECUTE` a `anon` por default privileges, e o PÓS confere).
- **Policies por armazém** (`receb_armazem_*`, 10 no total) em `nfe_recebimentos`, `nfe_recebimento_itens` e `nfe_lotes_escaneados`.
  - Valem para SELECT, INSERT, UPDATE (`USING` + `WITH CHECK`) e DELETE, nas tabelas onde a prod já tinha cada operação.
  - O `service_role` (edges, sync, reconcile) segue sem RLS.
  - Nenhuma edge lê essas tabelas com o JWT do usuário: a `omie-nfe-recebimento` usa o client anon só para `getClaims`.
- **`finalizar_conferencia`** ganhou o mesmo gate na fronteira (`SECURITY DEFINER` bypassa RLS): sem vínculo com o armazém da NF, recusa com 42501.
  - O corpo é o `pg_get_functiondef` da prod (md5 `3382f9a8…`, igual ao do 1.3) mais 4 linhas.
  - O `REPLACE` preserva o ACL.
- **Semente**: o employee que existia ganhou vínculo com todo armazém **ativo**. O acesso de hoje se preserva.
  - Employee **novo** nasce sem armazém (fail-closed) até um master conceder.
  - Por enquanto a concessão é por SQL (`INSERT INTO recebimento_staff_armazens`). Não há tela.

**Desvios do briefing (challenge do Codex):**

1. **O cabeçalho entrou.** O spec R13.4 falava só de itens e lotes. Com o cabeçalho visível e os
   itens invisíveis, `itens-da-nf.ts` lê a NF sem itens como "itens não carregados" (ou "recebida
   fora do app", se efetivada). Escopo coerente = NF + filhos. Os KPIs do employee passam a contar só
   os armazéns dele, que é a semântica certa, porque o painel já é por armazém na URL. Os do master
   não mudam.
2. **Eventos (1.2): a tabela ainda não existe.** Quando `nfe_conferencia_eventos` nascer, a policy
   dela usa `recebimento_pode_nfe(nfe_recebimento_id)`. É o contrato do helper.
3. **Recusa por RLS = UPDATE de 0 linhas, sem erro.** O `reportDivergencia` só olhava `error` e
   diria "divergência registrada" sobre uma recusa. Agora exige exatamente 1 linha no item (preso à NF)
   e 1 na NF.

### 3. R13.6: escrita gateada na lente "Ver como"

O write-guard do client já barrava `from().insert/update/delete`, `.rpc()` (por padrão) e
`functions.invoke` na lente. O furo era a **fila offline** (`useOfflineMutation`):

1. Offline, o hook enfileira **sem tentar a mutação**, e o guard nunca é chamado.
2. O item fica com o dono = a identidade REAL (o master).
3. No flush, depois de sair da lente, a fila envia com a sessão do master o que foi feito "vendo como".

O gate agora está na fonte: `enfileirar` lança `LensReadOnlyError` com a lente ligada. Vale para
toda fila (recebimento, picking). O recebimento não tem `fetch` direto nem cliente sem guard.

## Prova

**SQL (PG17, `db/test-recebimento-1-7-rls-armazem.sh`):**

- O harness aplica o 1.3 REAL (pré-requisito) e o 1.7 REAL 2×. Policies com os **nomes da prod** e default privileges do Supabase.
- 40 asserts sob `SET ROLE authenticated` + `request.jwt.claim.sub`, em 6 grupos:
  - A: idempotência e semente;
  - R: leitura por papel, incluindo embed NF→itens, anon e service_role;
  - W: escrita fora/dentro do armazém;
  - F: `finalizar_conferencia`;
  - V: o vínculo e o helper;
  - P: o PRE.
- `--falsificar`: controle verde e **22 sabotagens vermelhas**, cada uma pelo resultado errado esperado.
- Rodou em `LC_ALL=C` e em `LC_ALL=pt_BR.UTF-8`.

Lição medida: **UPDATE/DELETE com `WHERE` também passam pela policy de SELECT.** Abrir só a policy de
UPDATE ou DELETE segue verde (a SELECT segura). As sabotagens de escrita abrem a SELECT junto, para
isolar a camada que está sendo provada.

**Front (vitest):**

- `useOfflineMutation`: com a lente ligada, nunca enfileira, tanto offline quanto com falha de rede.
- `reportDivergencia`: 0 linhas no item ou na NF lança.
- Sabotar o gate e a cardinalidade deixa os 4 testes novos vermelhos.

## Fora do escopo (follow-ups)

- **Divergência transacional**: os dois UPDATEs do `reportDivergencia` ainda são separados. Uma RPC única fecharia isso (Codex P0).
- **Fila offline × recusa permanente**: um item enfileirado que perde a autorização (vínculo revogado)
  fica retido com `attempts++`. Falta distinguir recusa permanente de falha transitória e dar
  resolução operacional (Codex P1). Hoje nenhum item cai nisso, porque a semente preserva todo acesso.
- **A edge `omie-nfe-recebimento` não confere o armazém de quem chama** (lê com `service_role`). É
  território da sessão de ligar a escrita no Omie. A escrita só vale para os armazéns em `ARMAZENS_COM_ESCRITA`.
- **Tela de concessão** do vínculo (hoje é por SQL).
- `raio_x_estoque_fatos` (INVOKER, reposição) lê NF e itens. Sob a RLS nova, um employee sem vínculo vê o raio-X parcial.
