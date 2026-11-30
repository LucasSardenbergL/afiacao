# Crédito-IA rodada 2 · PR 2 — a sombra reavalia quando o limite muda (2026-11-29)

Contexto da rodada: `credito-rodada-2-2026-11.md`.

## O problema (psql-ro, 2026-11-29)

O lote da sombra só re-observa um PV quando muda a versão do **conteúdo** (`private.credito_sombra_versao`, que é o md5 de devedor + total + itens). A versão do limite não entra nessa conta.

Os PVs avaliados em 26/11 como `sem_limite` ou `piso_vencido_60d` ficaram parados depois que o founder aprovou os 514 limites. Dos 69 `sem_limite`, 57 já têm limite. A concordância da sombra está sendo medida contra um gate que não existe mais.

## A decisão

**Não** pus a versão do limite no md5. Esse md5 também casa a reserva da sombra com a versão corrente do PV: sem reserva da versão corrente, o PV fica indeterminado. Com o limite no md5, cada aprovação ou redução deixaria indeterminados os outros PVs do grupo até o próximo lote.

Em vez disso, o candidato do lote passa a entrar também neste caso:

- a última observação do PV é uma **decisão** com o mesmo conteúdo;
- o limite do grupo dessa decisão está hoje em outra versão (o que inclui "não havia limite" e agora "há").

O alcance é só PV do Omie, **não faturado** e sem reserva transferida ou liberada. Reavaliar um faturado cuja reserva já virou título criaria uma reserva nova e contaria a exposição em dobro.

A decisão nova grava a versão `omie:N+1`, então o PV sai da lista sozinho. O teto de 3 erros por conteúdo continua valendo.

## Alcance medido

No 1º lote depois do apply entram **93 PVs abertos** (cabem no `p_max` de 100):

- 40 `sem_limite` (R$ 33 mil);
- 53 `piso_vencido_60d` (R$ 47 mil).

Os 16 `sem_limite` já faturados ficam fora, por desenho.

## Prova

`db/test-credito-sombra-limite.sh` roda em PG17 sobre base 7 + sombra v2 + saúde, com as migrations reais. A guarda G0 confere o md5 de prod.

- 20 asserts e 6 sabotagens, nos dois locales.
- O que os asserts cobrem:
  - limite novo reavalia;
  - mudança de versão reavalia;
  - o lote seguinte não reavalia de novo;
  - faturado fica fora;
  - reserva transferida fica fora;
  - tentativa como última observação fica fora;
  - regressão do ramo de conteúdo;
  - ACL.

## Deploy

| Camada | Quem |
|---|---|
| Só migration `20261129210000_credito_sombra_reavalia_limite.sql` | founder, no SQL Editor |
| Edge | não há |
| Publish | não há |

Não depende do PR 1.
