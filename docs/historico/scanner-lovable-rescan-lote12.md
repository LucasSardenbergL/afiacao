# Rescan do scanner Lovable Security — lote 12 (2027-01-01)

Continuação do [lote 11](scanner-lovable-rescan-lote11.md). Scan de 2027-01-01: **13 achados**. Cada um foi conferido em produção (só leitura) antes de qualquer código: 7 a corrigir, 5 a aceitar no painel, 1 adiado (telefonia).

## Corrigido

| # | Achado | Onde | O que mudou |
|---|---|---|---|
| F1 | Template de WhatsApp reservável com origem que não é a dele | `whatsapp_template_reservar` | Lista **fechada** de pares: `colacor_proposta_recompra` com `proposta`, `colacor_status_pedido` com `status_pedido`. Qualquer outro par recusa com `vaga_recusada:origem_incompativel` (WT431, 409 na edge), sem gastar teto nem deixar reserva |
| F2 | Funcionário com acesso ao financeiro mexia no saldo de referência e na conferência do extrato | `banco_conta_registrar_ancora`, `banco_extrato_marcar_conferido`, `banco_conciliacao_classificar` | As duas primeiras exigem master (42501) antes de qualquer consulta; a terceira perdeu o EXECUTE de `authenticated` e só o serviço a chama. A tela esconde as duas ações para quem não é master |
| F3 | Auditoria de tarefa gravava evento sem ter mudado a tarefa | `auditar_tarefa` | Sem linha afetada, recusa com P0002 e não grava o evento. A tela avisa "Esta prova já foi auditada" e recarrega a lista |
| F4 | Registro de execução com datas e desfecho escolhidos pelo navegador | `private.carimba_autoria` (ramo `acoes_execucoes`) | Início e fim são do relógio do servidor, o autor e a ação não mudam depois de gravados, e a linha que já terminou não muda mais (42501) |
| F5 | Extração de pedido programado repetível e gravada em duas escritas | edge `pedido-programado-extrair` + 3 RPCs novas | Só roda em `extraindo` ou `erro_extracao` (409 no resto); reserva a tentativa antes de gastar IA, e uma tentativa viva (menos de 5 minutos) recusa a segunda chamada; itens e cabeçalho entram numa transação que reconfere a tentativa e recusa pedido com item já enviado; o erro só é gravado pela tentativa vigente |

Decisões: financeiro **só master** (founder); lista fechada no F1 (Codex).

### Desvio do desenho no F4

O pedido original era obrigar toda linha a nascer `executando`. Quatro RPCs gravam a linha já terminada com o usuário logado (`sayerlack_aceitar_portal`, `radar_email_semanal_definir`, `radar_email_semanal_cron` e o ciclo de oportunidade no clique manual) e quebrariam. Por isso a linha pode nascer terminada, mas com as datas do servidor. Efeito visível: no clique manual do ciclo de oportunidade, o início registrado passa a ser o instante da gravação, não o início medido pela função.

### Varredura pedida no F2 (nada alterado — para decisão do founder)

Nenhuma outra RPC de escrita usa só `fin_user_can_access`. O que continua aberto além de master:

- **Qualquer funcionário escreve** (policy): `fin_eventos_eventuais` e `fin_eventos_recorrentes` (tudo), `fin_ic_matches` (edição), `fin_alertas` (dispensar e reconhecer).
- **Qualquer usuário logado, inclusive cliente, executa:** `fin_sync_watchdog_check()` e `reposicao_param_limbo_watchdog()` — `SECURITY DEFINER` sem conferência de papel.
- **A conferir:** `fin_period_overrides` (edita quem abriu), `fin_refresh_analise_dimensoes()` e cerca de 35 tabelas `fin_*` com permissão de escrita concedida a `authenticated` e `anon`, barradas só por RLS.

## Segunda opinião (Codex, sobre o diff final)

Sem P0. Incorporado: prazo da tentativa viva e recusa de pedido com item já enviado (F5), conferência prévia dos corpos na migration do F5, e cinco asserts que passariam com a correção removida (controle do bloco da lista fechada, ordem do gate na conferência, ação congelada no fechamento, `falhar` em pedido cancelado, execução real da classificação pelo serviço).

Não incorporado, com motivo:

- **F4, exigir `executando` na policy de INSERT:** não fecha nada. O desfecho é informado pelo navegador também no fechamento; quem quisesse forjar um "sucesso" faria em dois passos. O que o lote garante é o que o banco pode garantir: datas, autor e imutabilidade depois do fim.
- **F1, conferir o par antes do INSERT da reserva:** a ordem é a do corpo em produção, e a recusa desfaz a reserva (provado em L7). Mexer na ordem seria reescrever a função de envio além da condição.
- **F5, expiração automática do pedido preso em `extraindo`:** o prazo de 5 minutos já devolve o pedido à fila de quem tentar de novo; recuperação automática é produto, não segurança.

Consequência na suíte do WhatsApp: as sabotagens SB15 e SB50 (gate da consulta final para `manual`/`rota`) saíram, porque o ramo ficou inalcançável com a lista fechada. Na rodada `C` a SB15 ainda apareceu vermelha, mas por um assert de virada do dia (D4.W20b) que nada tem com ela; na `pt_BR` ficou verde, que é o resultado verdadeiro.

## Provas

PG17 descartável, nos dois locales (`C` e `pt_BR.UTF-8`), cada sabotagem com controle verde na mesma invocação:

- `db/test-whatsapp-disparo-rota.sh` — F1: bloco `check_lista_fechada` (L1 a L9), A0j a A0m, 3 sabotagens novas; os casos que usavam um terceiro template foram convertidos para os dois pares válidos sem perder a cobertura de limite, virada do dia e consentimento.
- `db/test-banco-conciliacao-f2.sh` — F2: seção "lote 12", 8 sabotagens novas.
- `db/test-seg-lote12-execucoes-tarefas.sh` — F3 e F4: 29 asserts, 10 sabotagens.
- `db/test-seg-lote12-pedido-programado.sh` — F5: 34 asserts, 12 sabotagens.

## Sem mudança (aceitos no painel)

- **Pedidos removidos legíveis pela equipe** (2 caminhos) e **contas bancárias inativas legíveis** (5): mesma classe aceita nos lotes [10](scanner-lovable-rescan-lote10.md) e [11](scanner-lovable-rescan-lote11.md).
- **Endereço próprio antes da aprovação** (`addresses`): o cadastro grava o endereço no primeiro acesso (`src/pages/Auth.tsx`).
- **Cobertura de carteira para qualquer funcionário:** decisão do founder no lote 10.

Adiado: 4 caminhos de `call_log`, para quando a telefonia voltar. `rag-reindex` **não** foi aceito: falta medir o volume de `standard_processes` e `kb_documents` e o custo de embeddings.

## Painel (2027-01-01)

Lido e marcado pelo navegador, sem passar pelo agente do Lovable. Aceitos com motivo escrito, 4 entradas (9 caminhos): endereço antes da aprovação, pedidos removidos (2), contas bancárias inativas (5) e cobertura de carteira. O painel foi de 13 para 9: os 6 deste lote (saem no scan seguinte ao deploy), `rag-reindex` e os 2 da telefonia.

## Produção

PR #4959. Pré-voo de colisão: `whatsapp_template_reservar` acusou vermelho por um rascunho de 11–12/12/2026 parado em duas worktrees (`20261211150000_whatsapp_disparo_rota.sql`, que virou a `20261213120000` já commitada) — não é concorrência viva. Desfecho:

- **Migrations (2027-01-02, `db:aplicar`, recibos #2347 a #2350):** as quatro ensaiadas e aplicadas em ordem. Conferidas depois por `psql-ro`, em outra conexão: o md5 de cada corpo bate com o provado, `whatsapp_template_reservar`, `banco_conciliacao_classificar` e as três `pedido_programado_extracao_*` só executam como `service_role`, `private.carimba_autoria()` não é executável por ninguém de fora, e `pedidos_programados` tem `extracao_tentativa` e `extracao_reservada_em`.
- **Merge:** `ab6c76f42`. O merge automático não armou porque o PR nasceu em rascunho; foi habilitado à mão com o mesmo `gh pr merge --auto --squash` do workflow.
- **Edge `pedido-programado-extrair` v1.3:** publicada pelo chat do Lovable com o pacote `2fb97cd7a30a` (7/7 hashes conferidos pelo agente, `OPTIONS` 200). Sensor de edição: `SEM_EDICAO`. O ledger ainda mostra v1.2 até a primeira sonda pós-deploy, que exige escrita e ficou para aprovação do founder.
- **Front:** o vigia ainda servia `d86217ee2` no fecho deste registro; o Publish do `ab6c76f42` é dele.
- **Novo scan:** a rodar depois do Publish; os 6 achados deste lote devem sair.
