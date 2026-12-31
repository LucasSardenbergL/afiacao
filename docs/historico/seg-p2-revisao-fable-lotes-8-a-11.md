# Correção dos P2 da revisão dos lotes 8 a 11 do scanner (2026-12-25)

A revisão por Fable dos lotes 8 a 11 (feita no lugar do Codex, por decisão do founder) não achou P0 nem P1, e deixou 8 pontos P2. Cinco são da mesma classe dos lotes — "funcionário comum, ou quem já saiu da equipe, alcança o que não devia" — e foram corrigidos aqui. Revisão independente: revisor adversarial em contexto separado (Caminho B); Codex fica para quando a cota voltar.

## Corrigido

| Ponto | Antes | Agora |
|---|---|---|
| PDFs de promoção e de aumento (buckets `promocoes` e `aumentos`) | Qualquer funcionário gravava, trocava ou apagava o arquivo do fornecedor | Só master. Leitura de equipe igual; quem grava de fato são as funções de servidor |
| Alerta de caixa (`fin_alertas`) | Qualquer funcionário reescrevia mensagem, severidade, valor, empresa e tipo direto na tabela | O usuário logado só altera as 5 colunas dos botões da tela: reconhecer, silenciar e encerrar. Os botões seguem disponíveis para a equipe |
| Tarefas, prospects de telefonia e gerações do farmer (7 tabelas) | Quem perdeu o papel de equipe seguia lendo as linhas de que era dono | "Só equipe lê", mesmo molde do lote 10 |
| 8 funções de servidor sem tela | Qualquer funcionário disparava por chamada direta | Humano só master; cron e service_role seguem passando |

As 7 tabelas: `tarefas`, `tarefa_eventos`, `tarefa_satisfacao_candidatos`, `tarefa_templates`, `telefonia_prospects`, `farmer_geracao_execucoes`, `farmer_geracao_vigente`. Em produção, 5 delas estão vazias e não há hoje ninguém sem papel com linha própria: o furo era latente.

As 8 funções: `email-crs-ajuste-lote` (e-mail ao fornecedor), `whatsapp-disparo-rota`, `whatsapp-status-pedido`, `omie-malha-sync`, `omie-nfe-reconcile`, `omie-pv-exclusao-reconciliar`, `picking-fila-omie`, `analytics-outbox-drain`. Nenhuma tela nem outra função as chama; os crons das 7 que têm cron usam o segredo de cron. `omie-malha-sync` não tem cron: é disparada à mão pelo SQL Editor, com o mesmo segredo.

Em `fin_alertas` nenhum humano usou os botões até hoje: os 353 alertas encerrados foram encerrados pela máquina.

## Limites conhecidos

- **O master também perde a edição direta de conteúdo em `fin_alertas`.** A trava é por coluna, não por papel; quem cria e resolve alerta é o motor (service_role) e as funções de banco, que não mudam.
- **`dismissed_by` e `acknowledged_by` não são carimbados pelo servidor.** Um funcionário pode gravar o nome de outro ali. Fica fora deste lote.
- **`whatsapp-disparo-rota` perde o "simular agora" para funcionário comum**, previsto no cabeçalho da função mas sem tela.
- **Escrita das tabelas de tarefa:** as policies de escrita já exigem master ou dono; a trava de leitura também corta o UPDATE de quem não é equipe. Não foi criada trava de escrita própria.

- **Visitante sem login nas 4 tabelas de tarefa** passa a receber erro de permissão em vez de lista vazia (a trava chama uma função que o visitante não executa). Continua fechado; é o mesmo comportamento das 10 tabelas do lote 10.
- **O gate das 8 funções vem antes da sonda de versão**, como nas 3 do lote 11: funcionário comum não sonda a versão. A sonda oficial usa o segredo de cron e não muda.

## Revisão independente

Revisor adversarial em contexto separado (Fable), com leitura de produção: nenhum P0, P1 ou P2. Dos P3, entraram o aperto das duas postcondições (papel `public` na trava; escrita de bucket sem `employee`) e as duas notas acima. Codex segue pendente.

## Fora deste lote (não são a mesma classe)

- `calculate-scores` aceita qualquer funcionário, mas tem botão na tela: pode ser desenho.
- Contagem e recarga do tintométrico feitas por funcionário entram no motor: pode ser desenho.
- A marca de origem da edição financeira é gravada na sessão do banco (`fin.origem` em `omie-financeiro`) e pode vazar no pool: é integridade de registro, não permissão.

## Prova

- **Banco:** `db/test-seg-p2-revisao-lotes-8-a-11.sh`, PG17, nos dois locales, 27 de 27. 72 casos por rodada: os furos aparecem no estado de produção (snapshot mais as policies vivas, em `db/fixtures/seg-p2-revisao-lotes-prod-antes.sql`), somem depois das migrations aplicadas duas vezes, 18 sabotagens derrubam só os casos de cada uma, com um clone sem sabotagem de controle, e 6 mutilações da migration são recusadas pela postcondição.
- **Funções de servidor:** as 8 entraram em `_shared/gate-master_test.ts`, que exercita o handler de cada uma (funcionário recebe 403 sem efeito; master, cron e service_role não param no gate).

## Camadas de entrega

| Camada | Estado |
|---|---|
| Migrations `20261225140000` e `20261225140100` | Aplicadas em produção em 25/12/2026 por `bun run db:aplicar`, com ensaio antes (recibos #2146 e #2148). Conferidas por `psql-ro` em outra conexão: trava de leitura nas 7 tabelas, `fin_alertas` com UPDATE só nas 5 colunas e service_role intacto, 6 policies de escrita dos buckets só com master e as 2 de leitura ainda com a equipe |
| 8 funções de servidor | PR #4836 mergeado em 25/12/2026 às 20:42Z. Publicadas pela sessão (60 arquivos conferidos por sha256 contra a main, sem edição do agente do Lovable) e em `CONFERE` no ledger: 7 pela sonda (`db/sonda-seg-p2-lotes-20261225.sql`, tentativa #2149) e `picking-fila-omie` pelo relé OPTIONS (`db/sonda-seg-p2-lotes-rele-20261225.sql`, #2150). `pendencias:deploy` saiu 0 |
| Publish | Não precisa: nenhuma tela mudou |
