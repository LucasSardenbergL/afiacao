# Mês fechado: o resultado só muda se alguém reabrir (2026-12-26)

**Decisão do founder:** depois de fechado, o resultado do mês só muda se alguém reabrir o mês. Migration `20261226200000`, edge
`omie-financeiro` v1.36. Em produção `fin_fechamentos` tinha 0 linhas: a brecha era latente, fechada antes do primeiro fechamento.

## O que estava aberto

- `calcularDRE` regravava `fin_dre_snapshots` sem consultar o fechamento, e a trava geral isenta `service_role`, que é quem grava. O
  fechamento guarda só o **id** do snapshot — a mesma linha, sobrescrita. O recálculo diário mudaria qualquer mês fechado.
- **Reabrir um mês do meio não destravava nada:** a trava olhava só o último mês fechado da empresa.
- **Mês reaberto ficava sem botão** para revisar e fechar de novo, e refechar herdaria `aprovado_em` da rodada anterior (travaria sem
  aprovação e pularia o gate do mapeamento).
- A trava do evento recorrente olhava só `inicio`: barrava até encerrar o evento, e o INSERT era livre.

## Como ficou

- **Uma definição:** `fin_mes_travado_por(empresa, ano, mes)` — o próprio mês fechado **e aprovado**; senão, aberto se foi reaberto;
  senão, o último fechado depois dele. Leem dela a trava geral, a do DRE, a do recorrente e a edge.
- **DRE:** gatilho sem isenção de servidor, sem bypass e **sem override** — o override de emergência continua valendo para lançamento,
  mas não muda o resultado: para isso, reabra. Trava consultiva por empresa (exclusiva em quem fecha, compartilhada em quem recalcula)
  resolve a corrida. A edge pula o mês e devolve `meses_pulados`; não derruba o lote.
- **Aprovar exige o DRE nos dois regimes.** Depois de travado, o que falta não entra mais; ausente não é zero.
- **Só sai de "fechado e aprovado" reabrindo**, com `reaberto_em` novo. Outro status, outro mês, apagar a aprovação ou a linha são
  recusados (`FECHAMENTO_SO_REABRINDO`), inclusive para o servidor: destravariam o mês sem ninguém ter reaberto. Achado da revisão independente.
- **Mapeamento de categoria é livre** e vale para os meses abertos.
- **Recorrente:** compara as OCORRÊNCIAS antes × depois (mesma regra de dia de `fin-cashflow-engine/recorrente.ts` — mudou lá, mude em
  `fin_recorrente_ocorrencias`). Trocar o valor: encerrar no último mês fechado, criar outro no primeiro aberto.

- **A marca de reabertura destrava, então só entra reabrindo** (`FECHAMENTO_FORA_DE_ORDEM`): fechamento não nasce aprovado nem
  reaberto, não muda de mês, tem uma aprovação por mês, e aprovação que chega atrasada (depois de alguém reabrir) é recusada.
- **Recorrente e DRE não têm override, bypass nem isenção do servidor.** O override de emergência segue valendo para lançamentos.
  (Estes dois itens vieram do Codex; a revisão anterior, por Fable, não os viu.)

## Em aberto (pergunta ao founder)

Aprovar um mês trava os anteriores mesmo que lhes falte DRE. Em 2026-12-26 o regime de caixa não existia para 2023–2025 e faltava em
parte de 2026. O que falta continua ausente (nunca zero) até alguém reabrir o mês que trava.

## O que ainda lê o mapeamento AO VIVO para mês fechado

O detalhe por categoria do Orçamento (`drillLinha`) e a nota de `fin_calcular_confiabilidade`. Nenhum altera o resultado: o detalhe
soma as categorias de hoje contra o DRE congelado e mostra a diferença como resíduo.

Migration futura que regrave `fin_dre_snapshots` em massa será recusada nos meses fechados. É o desejado.
Prova: `db/test-fin-mes-fechado-resultado.sh`.

## A trava nasce dormente

Em 2026-12-26 ninguém conseguia fechar mês pela tela: `fin_fechamentos` não tinha policy de INSERT e `fin_permissoes` estava vazia
(0 fechamentos em produção). A regra só passa a proteger quando alguém puder fechar; quem pode é decisão do founder.

## Quem fecha: só o master (founder, 2026-12-27)

A migration `20261227190000_fin_fechamento_so_master.sql` dá ao master o ciclo inteiro (iniciar, revisar, fechar, aprovar, reabrir) e a mais
ninguém. Reabrir entra porque destrava o resultado. As marcas `pode_fechar_mes`, `pode_aprovar_fechamento` e `pode_reabrir_fechamento` de
`fin_permissoes` deixam de dar acesso; a tabela estava vazia. O histórico da tela (`fin_fechamento_log`) também não tinha policy de INSERT e o
serviço ignorava o erro: a ação passaria e o registro sumiria calado. Prova: `db/test-fin-fechamento-so-master.sh`.
