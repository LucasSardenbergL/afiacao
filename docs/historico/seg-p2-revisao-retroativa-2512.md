# Correção dos 3 P2 da revisão retroativa das correções de 25/12 (2026-12-26)

A revisão retroativa por Fable das correções de segurança de 25/12 não achou P0 nem P1 e deixou três P2. Os três foram corrigidos no PR #4858 e aplicados em produção em 26/12 por `bun run db:aplicar` (ensaio antes, uma aprovação do founder por migration), cada um validado depois por `psql-ro`. Revisão independente: revisor adversarial em contexto separado (Caminho B), sem P0/P1.

## Corrigido

| Ponto | Antes | Agora | Migration · recibo |
|---|---|---|---|
| Trava de mês fechado | INSERT em `fin_eventos_eventuais` e `fin_estoque_valor` passava em mês fechado (contorno do UPDATE/DELETE já travados) | INSERT também é barrado | `20261226030000` · #2166 |
| Autoria do cancelamento de pedido sugerido | `cancelado_por`/`cancelado_em` forjáveis por UPDATE direto e pelo parâmetro texto das RPCs | Gravados pelo banco (e-mail de quem está logado + relógio do servidor) na entrada em `cancelad*`; congelados fora dela | `20261226030100` · #2168 |
| Histórico reescrevível | Equipe alterava e apagava `ai_decision_audit_log`, `farmer_audit_log`, `order_price_history`; logado inseria em `margin_audit_log`; datas do cliente em `cockpit_audit_log` e em `pedidos_programados_envios`/`_itens` | Os três logs são só-inserção para a equipe; `margin_audit_log` só recebe escrita do servidor; `created_at`/`updated_at`/autor vêm do servidor | `20261226030200` · #2170 |

Escrita sem usuário (service_role, cron) continua isenta nas três, por decisão anterior.

Provas PG17 (migration real, `LC_ALL=C` e `pt_BR.UTF-8`, sabotagem uma camada por vez com controle na mesma rodada): `db/test-fin-period-lock-insert-eventual-estoque.sh` (20), `db/test-pedido-sugerido-carimbo-cancelamento.sh` (19), `db/test-seg-historico-so-insercao.sh` (30).

## Decidido de propósito

- `fin_eventos_recorrentes` e `fin_categoria_dre_mapping` seguem com INSERT livre em mês fechado. No recorrente, `inicio` é início de vigência, não data do fato. As duas ficam como pergunta de produto ao founder.
- Tirar o INSERT de logado em `margin_audit_log` foi aprovado pelo founder junto com a aplicação; só a edge `algorithm-a-audit` escreve lá.

## Segunda leva: os P2 que o revisor adversarial deixou no #4858

Duas migrations (PR #4868), aplicadas em produção em 26/12 por `bun run db:aplicar` com aprovação do founder por migration e conferidas depois por `psql-ro`.

| Ponto | Antes | Agora | Migration · recibo |
|---|---|---|---|
| Campos do cancelamento pós-disparo e justificativa | Graváveis por UPDATE direto da equipe; o gatilho de incidente prefere `cancelamento_pos_disparo_por` | Só na entrada em `cancelad*`; os pós-disparo, só pela porta de `corrigir_cancelamento_pos_disparo`, com autor e data do servidor | `20261226210000` · #2173 |
| Sair de cancelado e cancelar de novo | Trocava o carimbo original pelo de quem refez | Quem está logado não muda mais o status de um pedido cancelado, nem para outro `cancelad*` (`[CANCEL-SEM-VOLTA]`) | `20261226210000` · #2173 |
| Log apagado junto com o pai | `ON DELETE CASCADE` em `ai_decision_audit_log` e `order_price_history` | `ON DELETE SET NULL`: a linha do log fica, sem a referência | `20261226210100` · #2176 |

`RESTRICT` foi descartado: `ai-ops-agent` apaga `ai_decisions` pendentes e a tela apaga `user_tools`. Provas: `db/test-pedido-sugerido-cancelamento-sem-volta.sh` e `db/test-seg-log-sobrevive-ao-pai.sh`, nos dois locales.

## Pendências (não corrigidas)

1. **Portão pós-disparo contornável em dois passos, só pelo master** (por leitura das regras em produção em 27/12; caso não executado): quem tem `cap_compras_escrever`, que hoje exige o papel `master`, leva um pedido `disparado` a `pendente_aprovacao` por UPDATE direto e depois o cancela pela RPC normal, sem motivo nem evidência. O autor gravado é o verdadeiro. É anterior a esta leva. Não há caminho acidental pela tela: aprovar, dividir e remover itens recusam pedido já disparado, e as gravações diretas do app não mexem em `status`.
2. **Só o master pode apagar o pedido inteiro**: apesar do nome, `staff_pedido_compra_sugerido_delete` exige `cap_compras_escrever`. O registro anterior dizia "a equipe", e estava errado.
3. ~~Em `reposicao_cancelamento_pos_disparo_audit`, `executado_por` é texto do navegador.~~ Resolvida pela `20261226205000`: com usuário logado, o autor vem de `auth.users`.
4. A classe ampla das "125 tabelas" com histórico reescrevível pela equipe ficou fora do escopo.

Em 26/12 o Codex revisou estas correções e achou dois P1 novos nas RPCs de cancelamento, corrigidos na `20261226205000`: ver [codex-retroativo-6-migrations-2612.md](codex-retroativo-6-migrations-2612.md).

**Decisão em 27/12:** as pendências 1 e 2 ficam sem correção, porque há um único master em produção (medido) e ele já tem a porta com evidência. Rever antes de dar o papel `master`, ou `cap_compras_escrever`, a outra pessoa.

## Lições

- **Timestamp de migration é disputado até o push.** A main ganhou outra `20261226010000` enquanto a prova rodava; as três foram renumeradas para depois da última da main antes de abrir o PR.
- **A guarda de colisão enxerga o checkout principal, não o worktree.** Com o checkout principal defasado, ela deu RED "em voo" para uma função cuja migration anterior já estava mergeada e aplicada; rodada do worktree, 🟡. Os arquivos entraram por cópia com autorização explícita do founder.
- **Recriar função coberta por gate contrafactual exige atualizar a lista de sucessoras** (`scripts/relogio-nu-da-sessao-gate.test.ts`): só o CI acusou.
