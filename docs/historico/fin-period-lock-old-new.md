# Trava de mês fechado conferia só a linha nova (issue #4806)

**PR #4830 · migration `20261225130000_fin_period_lock_confere_old_e_new.sql` · aplicada em produção em 25/12/2026 (recibo #2143).**

## O furo

`public.fin_period_lock_trigger()` recusa escrita em mês fechado. No UPDATE ela só olhava a linha nova: mudar a data ou a empresa tirava a linha do mês fechado sem a trava disparar. Achado na revisão do lote 9 do scanner (#4799), lido do corpo da função.

Reproduzido em execução no PG17 com o corpo de produção: 12 casos passavam indevidamente (mover de fechado para aberto, trocar de empresa, zerar a data ou a empresa).

## A correção

No UPDATE a função confere a linha antiga e a nova, cada uma contra o fechamento da sua empresa e com o seu próprio override. O override do mês de origem não libera o de destino. INSERT, DELETE, bypass (`service_role`, `fin.bypass_lock`), mensagem e SQLSTATE não mudaram.

Impacto no dia do apply: nenhum, `fin_fechamentos` tinha 0 linhas.

## Prova e revisão

- `db/test-fin-period-lock-old-new.sh`: 35 casos por rodada, corpo de produção antes, migration 2 vezes, PRE anti-deriva e 7 sabotagens; cada rodada exige o conjunto exato de casos vermelhos.
- Validação por `psql-ro` depois do apply: md5 `eabcff0d2add45c8a6157f00f81c8292`, SECURITY DEFINER, ACL igual, 8 gatilhos ligados.
- Revisão: Caminho B (revisor adversarial em contexto separado), sem P0/P1. **Codex PENDENTE**: a cota só reabria em 26/12/2026 às 18:50 (-03).

## Lição

Trigger de UPDATE que decide por um campo que o próprio UPDATE pode mudar tem de olhar as duas versões da linha. Conferir só `NEW` deixa a linha sair da regra; conferir só `OLD` deixa ela entrar.

## Não feito

- No UPDATE de usuário logado a conferência roda duas vezes mesmo quando data e empresa não mudaram (custo pequeno; os syncs passam pelo bypass antes).
- Numa mudança de mês fechado para mês fechado, a mensagem cita o mês de origem.
