# Recebimento 1.5-C1 — leitura decisória no primário (PR C, fatia 1)

**Data:** 2026-12-20 · **Edge:** `omie-nfe-recebimento` `v2.3-leitura-primario` · **Migration manual (db:aplicar) · sem Publish.**
**Contexto:** 3º dos PRs antes de ligar a escrita no Omie para o armazém OB (A = 1.3; B = edge defensiva, #4689; **C1 = este**; C2 = coordenação; D = `ARMAZENS_COM_ESCRITA=['OB']`). A escrita continua DESLIGADA.

## Fatiamento (founder, 2026-12-20)

- **C1 sem época.** O gate de armazém foi adiado para o D.
- **O índice único armazém + recebimento Omie saiu do C1.** O Codex mostrou, na 4ª rodada, que o import (`importar_nfe_recebimento`) classificaria a duplicata como infra, sem registro durável. Prod 2026-12-20: 118 NFs e 0 duplicatas. Vai para o C2.
- **Ficam no C2:** medição do `ConsultarProduto`, trégua coordenada no banco, status durável + cron, época do Concluir (com as proteções da 1ª rodada do desenho) e conversão estável antes da intenção. A branch `claude/recebimento-ligar-escrita-c-4b4c9e`, de outra sessão, e o parecer do Codex sobre ela são referência para o C2.

## O que muda

- **RPC `ler_estado_efetivacao_nfe(p_nfe_id, p_lock_ts, p_execucao_id)`** (`db/2026-12-20-recebimento-1-5-c1-leitura-primario.sql`):
  - entrega a NF e o histórico de escrita, evidência e pendência numa só consulta ao **primário** (RPC = POST);
  - responde só ao **dono do lock** (`RCB01`) e com a **testemunha do B**, a `consulta_pendente` desta execução, desta NF e desta operação (`RCB02`);
  - tira do conjunto e do teto os pares pendente+resolvida da **mesma** execução. Pendência alheia, pendência sem execução legível, resolução órfã e a evidência da execução pareada **ficam** (a exclusão usa `NOT EXISTS`, não `NOT IN`, que engoliria `NULL`);
  - com 1.000 linhas ou mais no conjunto, aborta com `RCB03` (fail-closed);
  - grants por **ALLOWLIST** sobre a ACL viva: o default ACL do `public` dá EXECUTE a anon, authenticated, service_role e sandbox_exec_* em toda função nova. Só sobram o dono e o `service_role`.
- **Edge:**
  - o GET inicial (réplica) só serve para falhar cedo. **Toda decisão** (status, flags, motivo, marca de recebida) usa a NF da RPC, lida depois da pendência e **antes** da 1ª `ConsultarRecebimento`;
  - se a NF da RPC tiver outro recebimento, outra chave ou outro armazém que a do GET, a edge recusa sem consultar;
  - o UPDATE das tentativas devolve o `efetivacao_erro` (RETURNING, no primário, sob o lock). Quando a RPC falha, é **só** ele que decide se o motivo "receba no Omie" ficou obsoleto (Codex 3ª rodada: com o GET atrasado, a troca apagava a marca durável);
  - **gravador único de orientação** (`gravarOrientacao`): compare-and-update pelo lock **e** pelo motivo observado. Se outro escritor mudou o motivo, o dele vence;
  - precedência global das orientações: recebida-troca > leitura regressiva/pendência alheia > leitura incompleta. Uma orientação nunca rebaixa outra mais forte;
  - até 2 tentativas por chamada;
  - **orientação conservadora ANTES das saídas antecipadas:** com pendência alheia ou evidência anterior de recebida, o motivo "receba no Omie" é trocado antes do REDUNDANT e das recusas por classificação (Codex 2ª rodada, bloqueio 4);
  - o `count` do PostgREST deixou de entrar na leitura: `validarEstado` valida o jsonb da RPC de forma estrita (residual 3 do B).

## Ordem de deploy (obrigatória)

1. **Migration primeiro, ANTES do merge.** Sem ela, toda execução da v2.3 recusa em `ler_ledger`: falha fechada, mas a edge fica inútil. E o vigia do Lovable deploya a edge sozinho logo depois do merge (alerta da sessão Estoque/Recebimentos, 2026-12-20), então "aplicar depois do merge" deixaria uma janela de recusas em prod. Como a migration é aditiva (função nova, sem chamador), ela vai primeiro pelo envelope `db:aplicar`.
2. Depois a edge.
3. O rollback para a v2.2 é transparente: o B não usa a RPC, e as linhas do ledger são as mesmas.

## Provas

- **PG17** (`db/test-recebimento-1-5-c1-leitura-primario.sh`):
  - 21 asserts: posse, testemunha (execução, operação, NF), conjunto exato e ordenado, teto que não conta pares, allowlist com o default ACL da prod e `service_role` executando de verdade, e PRE;
  - `--falsificar`: 16 sabotagens, cada uma vermelha no assert-alvo, com a suíte tendo terminado (vermelho por infra não conta).
- **Deno:** 195 testes. Os novos do C1 cobrem GET atrasado, troca pelo RETURNING, marca preservada, CAS, NF trocada, pendência alheia com REDUNDANT, precedência, par não-UUID aberto, recusa e parada sem rebaixar a orientação e com CAS, e conclusão pedida com REDUNDANT. A falsificação da edge tem 18 sabotagens, uma camada por vez, com controle verde na mesma invocação. Uma delas ficou verde de início: a edge e a RPC pareavam a pendência sem UUID, duas camadas redundantes. A camada da edge saiu, e o pareamento ficou só na RPC.
- **Codex:** 4 rodadas de desenho (a 4ª aprovou A1–A3; o P1 do A4 virou decisão do founder). Revisão de código em 3 rodadas:
  - 1ª, REPROVADO: pendência sem UUID fechada por resolução órfã; a recusa contornava CAS e precedência; Concluir pedido com REDUNDANT deixava "receba no Omie". Os três vinham do B.
  - 2ª, REPROVADO: um UUID inválido ou com espaço ainda pareava; a parada contornava CAS e precedência.
  - 3ª, **APROVADO**.

## Residuais declarados

- **Contador de tentativas regressivo (Codex código P2.4):** `tentativa` sai do GET, que pode vir da réplica atrasada. O incremento atômico no primário pede mudança na RPC de tentativa, e fica para o C2. Hoje só afeta o número exibido e o prazo desde a entrada, nunca a decisão de escrever.

- **Residual 2 do B:** duas falhas seguidas do UPDATE da orientação deixam o aviso antigo (`ledger_incompleto`).
- **NF gêmea:** o mesmo recebimento Omie em duas NFs do mesmo armazém ainda teria locks independentes. Prod sem caso; vai para o C2, com o import tratando a duplicata como falha legível.
