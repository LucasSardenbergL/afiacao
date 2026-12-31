# Histórico que quem estava logado conseguia reescrever: segundo cancelamento e data de criação

**PR #4831 · migration `20261225131000_historico_forjavel_cancelamento_e_created_at.sql` · aplicada em produção em 25/12/2026 (recibo #2141).**

Fecha três avisos do scanner de segurança do Lovable que tinham ficado esperando revisão: `f579f2dc3481a0ca`, `ea4ada55237374db_20656882` e `ea4ada55237374db_6718a205`.

## Os furos

1. **Cancelar de novo reescrevia o primeiro cancelamento.** O UPDATE de `public.cancelar_pedido_sugerido` não excluía `status = 'cancelado_humano'`. Um segundo cancelamento devolvia `ok` e trocava autor, data e motivo.
2. **A data de criação vinha do cliente.** `private.carimba_autoria()` prendia o autor, mas não o `created_at`. Quem escrevia logado mandava a data que quisesse, no INSERT e no UPDATE.

Os dois foram reproduzidos em execução no PG17 com os corpos de produção (10 de 24 casos).

## A correção

1. O segundo cancelamento não grava nada e devolve `pedido já estava cancelado por <quem> em <quando> — nada foi alterado`, com a data no fuso de São Paulo. O guard continua preso ao `WHERE` do próprio UPDATE.
2. Com usuário logado, o INSERT recebe `now()` e o UPDATE mantém o valor antigo, em `cliente_grupos`, `cliente_grupo_membros`, `pedidos_programados` e `carteira_coverage`. As duas últimas não estavam nos avisos: é o mesmo furo na mesma função, e nenhuma tela escreve essa coluna. Escrita sem usuário (service_role, cron) ficou como estava.

## Prova e revisão

- `db/test-historico-forjavel-cancelamento-created-at.sh`: 24 casos por rodada, corpos de produção antes, migration 2 vezes, 2 recusas da PRE, 3 da PÓS e 7 sabotagens.
- Validação por `psql-ro` depois do apply: md5 `6d4ef95b20095a5571a07ee751932d64` (cancelar) e `54330e8483cc284998678de072b66ee1` (carimba), ACLs iguais, 5 gatilhos ligados, 71 pedidos em `cancelado_humano` antes e depois.
- Revisão: Caminho B (revisor adversarial em contexto separado), sem P0/P1. Ele provou a corrida em duas sessões: a segunda espera o lock e recebe "já estava cancelado". **Codex PENDENTE**: a cota só reabria em 26/12/2026 às 18:50 (-03).

## Limites que ficaram abertos

- **UPDATE direto na tabela.** A trava do cancelamento é da RPC. Quem tem `cap_compras_escrever` ainda consegue editar `pedido_compra_sugerido` direto e trocar `cancelado_por` e `cancelado_em`. Fechar isso pede um trigger na tabela.
- **Outros estados finais.** Pedido em `cancelado`, `expirado_sem_aprovacao` ou `split_em_filhos` continua aceitando o cancelamento humano pela RPC. Já era assim, e a tela não chega lá.
- **INSERT de `carteira_coverage`.** O trigger dela só roda no UPDATE, então o `created_at` da criação ainda vem do cliente.
- **Corrida em duas sessões** com o corpo novo não está versionada; `db/test-cancelar-pedido-guard-atomico.sh` carrega a migration antiga.

## Sobra achada no scan seguinte: data de atualização na criação

O scan de 25/12/2026 às 21:20Z manteve o aviso `ea4ada55237374db_6718a205`, agora sobre `updated_at`: quem criava logado um grupo de clientes mandava a data de atualização que quisesse. Os gatilhos de `updated_at` de `cliente_grupos` e de `pedidos_programados` só rodam no UPDATE, e a correção acima só prendia `created_at`.

- **Correção** (`20261225230000_seg_updated_at_forjavel_na_criacao.sql`): nas duas tabelas presas que têm a coluna, toda escrita logada recebe `updated_at = now()`. No UPDATE isso repete o que os gatilhos antigos já faziam. Escrita do servidor não muda. As outras três tabelas com o gatilho não têm `updated_at`.
- **Prova** (`db/test-seg-updated-at-forjavel-na-criacao.sh`): 16 casos por rodada, partindo do corpo de produção; migration 2 vezes; uma rodada sem os gatilhos antigos; 5 recusas da PRE e da PÓS; 8 sabotagens. A S6 (prender só na criação, com os gatilhos antigos ligados) não derruba nenhum caso: no UPDATE a linha nova é segunda camada.
- **Não muda:** o INSERT de `carteira_coverage` segue no limite acima.
- **Revisão:** Caminho B (revisor adversarial em contexto separado, com leitura de produção), sem P0/P1. Conferiu que nenhum escritor logado manda `updated_at` e que as edges dessas tabelas usam service_role. Ficaram de fora, por serem outra classe ou limite já registrado: `iniciado_em` e `finalizado_em` de `acoes_execucoes` (aceito no lote 11) e o INSERT de `carteira_coverage`. **Codex PENDENTE**, junto com o da correção acima.
- **Aplicada em produção** em 25/12/2026 por `bun run db:aplicar`, com ensaio antes (recibo #2154). Validação por `psql-ro` em outra conexão: md5 `caf9ff019bdd0466111e2c6900237e61`, SECURITY DEFINER, `search_path` vazio, ACL só do dono, 5 gatilhos ligados.
