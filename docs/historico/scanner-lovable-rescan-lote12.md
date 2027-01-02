# Rescan do scanner Lovable Security — lote 12 (2027-01-01)

Continuação do [lote 11](scanner-lovable-rescan-lote11.md). Scan de 2027-01-01: **13 achados**. Cada um foi conferido em produção (só leitura) antes de qualquer código: 7 a corrigir, 5 a aceitar no painel, 1 adiado (telefonia).

## Corrigido

| # | Achado | Onde | O que mudou |
|---|---|---|---|
| F1 | Template de WhatsApp reservável com origem que não é a dele | `whatsapp_template_reservar` | Lista **fechada** de pares: `colacor_proposta_recompra` com `proposta`, `colacor_status_pedido` com `status_pedido`. Qualquer outro par recusa com `vaga_recusada:origem_incompativel` (WT431, 409 na edge), sem gastar teto nem deixar reserva |
| F2 | Funcionário com acesso ao financeiro mexia no saldo de referência e na conferência do extrato | `banco_conta_registrar_ancora`, `banco_extrato_marcar_conferido`, `banco_conciliacao_classificar` | As duas primeiras exigem master (42501) antes de qualquer consulta; a terceira perdeu o EXECUTE de `authenticated` e só o serviço a chama. A tela esconde as duas ações para quem não é master |
| F3 | Auditoria de tarefa gravava evento sem ter mudado a tarefa | `auditar_tarefa` | Sem linha afetada, recusa com P0002 e não grava o evento. A tela avisa "Esta prova já foi auditada" e recarrega a lista |
| F4 | Registro de execução com datas e desfecho escolhidos pelo navegador | `private.carimba_autoria` (ramo `acoes_execucoes`) | Início e fim são do relógio do servidor, o autor e a ação não mudam depois de gravados, e a linha que já terminou não muda mais (42501) |
| F5 | Extração de pedido programado repetível e gravada em duas escritas | edge `pedido-programado-extrair` + 3 RPCs novas | Só roda em `extraindo` ou `erro_extracao` (409 no resto); reserva a tentativa antes de gastar IA; itens e cabeçalho entram numa transação que reconfere a tentativa; o erro só é gravado pela tentativa vigente |

Decisões: financeiro **só master** (founder); lista fechada no F1 (Codex).

### Desvio do desenho no F4

O pedido original era obrigar toda linha a nascer `executando`. Quatro RPCs gravam a linha já terminada com o usuário logado (`sayerlack_aceitar_portal`, `radar_email_semanal_definir`, `radar_email_semanal_cron` e o ciclo de oportunidade no clique manual) e quebrariam. Por isso a linha pode nascer terminada, mas com as datas do servidor. Efeito visível: no clique manual do ciclo de oportunidade, o início registrado passa a ser o instante da gravação, não o início medido pela função.

### Varredura pedida no F2 (nada alterado — para decisão do founder)

Nenhuma outra RPC de escrita usa só `fin_user_can_access`. O que continua aberto além de master:

- **Qualquer funcionário escreve** (policy): `fin_eventos_eventuais` e `fin_eventos_recorrentes` (tudo), `fin_ic_matches` (edição), `fin_alertas` (dispensar e reconhecer).
- **Qualquer usuário logado, inclusive cliente, executa:** `fin_sync_watchdog_check()` e `reposicao_param_limbo_watchdog()` — `SECURITY DEFINER` sem conferência de papel.
- **A conferir:** `fin_period_overrides` (edita quem abriu), `fin_refresh_analise_dimensoes()` e cerca de 35 tabelas `fin_*` com permissão de escrita concedida a `authenticated` e `anon`, barradas só por RLS.

## Provas

PG17 descartável, nos dois locales (`C` e `pt_BR.UTF-8`), cada sabotagem com controle verde na mesma invocação:

- `db/test-whatsapp-disparo-rota.sh` — F1: bloco `check_lista_fechada` (L1 a L9), A0j a A0m, 3 sabotagens novas; os casos que usavam um terceiro template foram convertidos para os dois pares válidos sem perder a cobertura de limite, virada do dia e consentimento.
- `db/test-banco-conciliacao-f2.sh` — F2: seção "lote 12", 7 sabotagens novas.
- `db/test-seg-lote12-execucoes-tarefas.sh` — F3 e F4: 28 asserts, 9 sabotagens.
- `db/test-seg-lote12-pedido-programado.sh` — F5: 27 asserts, 9 sabotagens.

## Sem mudança (aceitos no painel)

- **Pedidos removidos legíveis pela equipe** (2 caminhos) e **contas bancárias inativas legíveis** (5): mesma classe aceita nos lotes [10](scanner-lovable-rescan-lote10.md) e [11](scanner-lovable-rescan-lote11.md).
- **Endereço próprio antes da aprovação** (`addresses`): o cadastro grava o endereço no primeiro acesso (`src/pages/Auth.tsx`).
- **Cobertura de carteira para qualquer funcionário:** decisão do founder no lote 10.

Adiado: 4 caminhos de `call_log`, para quando a telefonia voltar. `rag-reindex` **não** foi aceito: falta medir o volume de `standard_processes` e `kb_documents` e o custo de embeddings.

## Produção

A preencher no fecho da entrega.
