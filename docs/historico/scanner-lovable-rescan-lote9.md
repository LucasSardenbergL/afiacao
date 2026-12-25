# Rescan do scanner Lovable Security — lote 9 (2026-12-23)

Continuação do [lote 8](scanner-lovable-rescan-lote8.md). O painel caiu de 21 para **17 achados** (1 crítico, 16 avisos). De novo só com os títulos dos prints: a atribuição título → código é nossa. Triagem por dois agentes de leitura, e os fatos que mudaram permissão foram reconferidos na PROD via `psql-ro`.

## Decisões do founder (2026-12-23)

1. **Relatório mensal:** só o master envia. Funcionário segue vendo a prévia.
2. **`nvoip-calls`:** desligada. Nenhuma tela a usava; a telefonia do app é o WebRTC.
3. **Modelos de WhatsApp:** ficam como estão, sem restrição por carteira (teto de 200/dia, opt-out e catálogo só do master).
4. **Reconstruir carteira:** humano, só master. O cron da madrugada não muda.

## Os 17 achados

| Título no painel | Veredito | O que foi feito |
|---|---|---|
| Any signed-in user can falsify customer call history | **Real, o mais sério** | Escrever exige ser da equipe, em 10 tabelas (abaixo) |
| Any workspace member can save finance snapshots | **Real** | `fin-cashflow-engine`: `save_snapshot` humano só master; `horizon_weeks` de 1 a 52 |
| Any workspace member can send monthly reports to every customer | **Real** | Gate de master no envio (decisão 1) |
| Any workspace member can attribute a knowledge document to a coworker | **Real**, baixo | `created_by` = quem grava, em `kb_documents` e nas 2 irmãs |
| A removed employee can change the name others see | **Real**, estreito | `private.perfil_proprio_editavel()` na policy de `profiles` |
| Others can send messages or use service credits (3 caminhos em `nvoip-calls`) | Desenho (lotes 3 e 5), hoje sem uso | Edge responde 410 (decisão 2) |
| Any employee can change customer ownership | Só antecipava o cálculo do cron | Gate de master em `carteira-rebuild` (decisão 4) |
| Any signed-in employee can see the Caça prospect list (Crítico) | **Já corrigido** no lote 8, conferido vivo | Nada. Um employee ainda reconstrói parte da lista por vendas e contas a receber, que são da equipe |
| Any workspace member can send templates to any customer | **Desenho** (decisão 3) | Nada |
| Any workspace member can message any customer | **Desenho**: caixa compartilhada, só com a janela de 24 h aberta | Nada |
| Staff can retrieve another customer's private tool report | **Desenho**: a RLS já dá a mesma leitura à equipe | Nada |
| Staff can analyze any customer's private process | **Desenho** (lote 8) | Nada |
| Anyone with the link can keep opening product safety sheets | **Desenho** (lote 8) | Nada |
| Staff can choose any Omie receipt to import | **Desenho**: é o botão "Importar NF-e", e o conteúdo vem do Omie | Nada |
| A master user can upload files into another company's folder | **Desenho**: não há segregação por empresa | Nada |
| Staff can see internal database object names (2) | **Não identificado** qual código o painel cita | Nada além do `_tint_preflight`. Candidatos: `jobname` em `get_carteira_saude`, `fin_audit_log.table_name`, `nfe_importacao_falhas.sqlstate` |

## A raiz que o painel não listou

- **"A linha é minha" não é papel.** A policy de escrita conferia só `farmer_id = auth.uid()`. São 16 mil contas de cliente com cadastro aberto, e qualquer uma podia gravar ligação sobre outro cliente, que a equipe veria no histórico. O painel citou uma tabela; a varredura das policies vivas achou sete, e a revisão independente achou a oitava (`route_queue_snapshot`), que a varredura descartava por a expressão também citar `master`. Refeita sem esse filtro, são dez: `call_log`, `farmer_calls`, `farmer_mixgap_feedback`, `farmer_copilot_sessions`, `farmer_recommendations`, `farmer_bundle_recommendations`, `route_visits`, `route_queue_snapshot`, `carteira_coverage` e `farmer_client_scores` (esta já fechada pelo GRANT). O teste agora falha se sobrar tabela com essa forma fora de uma lista explícita. O conserto é uma policy **restritiva** por comando, que se soma às existentes sem reescrever o recorte de carteira.
- **`public.set_config` executável por qualquer conta logada.** É SECURITY DEFINER e aceita `fin.%`, inclusive `fin.bypass_lock`, que desliga a trava de período do financeiro, e `fin.origem`, que vai para a auditoria. O único chamador é a edge `omie-financeiro`, com service_role. Não foi testado se o valor sobreviveria entre duas requisições na mesma conexão; a permissão saiu de qualquer forma.
- **WITH CHECK só vê a linha nova.** `is_employee = false` no WITH CHECK deixava passar quem mandasse `is_employee: false` no mesmo PATCH. O helper é STABLE e SECURITY DEFINER: lê o snapshot do início do comando, ou seja, a linha antiga, e recusa com 42501 em vez de zero linhas em silêncio.

## Prova

- **Banco:** `db/test-seg-lote9.sh`. ANTES reproduz os furos; depois, 123 asserts com o controle de cada papel e 14 sabotagens, em `LC_ALL=C` e `pt_BR.UTF-8`.
- **Edges:** `_shared/gate-master_test.ts` (employee → 403 com zero efeito; prévia e projeção seguem abertas) e `nvoip-calls/desligada_test.ts`.

## Revisão

**REVISÃO INDEPENDENTE (Codex) PENDENTE:** a cota reabre em 2026-12-26 18:50. No lugar dela rodou o Caminho B, um revisor adversarial em contexto separado: nenhum P0/P1. Entraram o P2 (`route_queue_snapshot`), o assert de tabela esquecida e o corpo `null` no `monthly-report`. Ficaram fora, por não serem deste lote:

**Revisão por Fable no lugar do Codex (2026-12-25, decisão do founder):** revisor adversarial em contexto separado, conferindo em produção. Nenhum P0/P1. P2 e P3 em [scanner-lovable-revisao-fable-lotes-8-a-11.md](scanner-lovable-revisao-fable-lotes-8-a-11.md).

- **Trava de período só olha a data nova:** quem pode editar `fin_orcamento` ou `fin_eventos_*` tira uma linha de mês fechado mudando a data para um mês aberto. Preexistente.
- **Arquivo da base de conhecimento** pode ser subido na pasta de um colega; o `created_by` fica correto.

## Produção (24/12/2026)

- **Merge:** #4799, `5790d03d7`.
- **Banco:** `20261223230000` ensaiada e aplicada pelo envelope (tentativa #2092). Conferida por `psql-ro`: 30 policies restritivas em 10 tabelas, `set_config` negado a `anon` e `authenticated` e mantido no `service_role`, `_tint_preflight` negado, autoria nas 6 policies da base de conhecimento, zero cron com falha nos 30 min em volta.
- **Frontend:** no ar pelos bytes (`AdminMonthlyReports-CXNLjtNG.js`), com controle negativo.
- **Edges:** as 4 publicadas pelo chat do Lovable às 13:32Z, com os 47 hashes conferidos pelo agente. O commit `322d97bb8` que saiu junto só regenera `types.ts`.
- **Prova das edges:** `db/sonda-seg-lote9-20261224.sql` (tentativa #2093, request_ids 47299-47301) deu `DEPLOY CONFIRMADO`, versão e `fonte` iguais aos da main, para `carteira-rebuild` v1.1, `fin-cashflow-engine` v2.14 e `nvoip-calls` v2.0-desligada. A `monthly-report` v1.2 foi atestada pelo relé do cron, sem POST. As 4 em `confere` no `pendencias:deploy` às 17:36Z.

## Depois do deploy

Com o `v2.0-desligada` provado no ar, a `nvoip-calls` já pode receber o marcador `// EDGE-APOSENTADA:`. Antes, ele calaria o deploy que instala o desligamento.
