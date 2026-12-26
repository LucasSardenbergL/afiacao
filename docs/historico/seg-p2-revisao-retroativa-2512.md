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

## Pendências (P2 do revisor adversarial, não corrigidos)

1. `cancelamento_pos_disparo_por`/`_em` e `justificativa_cancelamento` de `pedido_compra_sugerido` continuam forjáveis por UPDATE direto, e o gatilho de incidente prefere `cancelamento_pos_disparo_por` ao campo carimbado.
2. Sair de `cancelad*` e cancelar de novo troca o carimbo original pelo de quem refez. O autor novo é verdadeiro, mas o original some sem evento.
3. Os logs ainda somem por `ON DELETE CASCADE` quando a equipe apaga o pai (`ai_decisions`, `user_tools`).
4. A classe ampla das "125 tabelas" com histórico reescrevível pela equipe ficou fora do escopo.

Em 26/12 o Codex revisou estas correções e achou dois P1 novos nas RPCs de cancelamento, corrigidos na `20261226040000`: ver [codex-retroativo-6-migrations-2612.md](codex-retroativo-6-migrations-2612.md). As pendências 1 e 2 acima continuam abertas.

## Lições

- **Timestamp de migration é disputado até o push.** A main ganhou outra `20261226010000` enquanto a prova rodava; as três foram renumeradas para depois da última da main antes de abrir o PR.
- **A guarda de colisão enxerga o checkout principal, não o worktree.** Com o checkout principal defasado, ela deu RED "em voo" para uma função cuja migration anterior já estava mergeada e aplicada; rodada do worktree, 🟡. Os arquivos entraram por cópia com autorização explícita do founder.
- **Recriar função coberta por gate contrafactual exige atualizar a lista de sucessoras** (`scripts/relogio-nu-da-sessao-gate.test.ts`): só o CI acusou.
