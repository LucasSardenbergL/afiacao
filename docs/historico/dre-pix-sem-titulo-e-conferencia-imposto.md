# DRE: Pix sem título fora da receita e imposto conferido pelo período da guia (v1.38, 2026-12-29)

## O que aconteceu

A pergunta era por que o imposto pago aparece abaixo do esperado nos DREs de 2026. Três causas:

1. **Período errado na conferência.** IRPJ e CSLL se pagam por trimestre, e a guia de janeiro paga o 4º
   trimestre. A conferência comparava cada mês com 1/3 do trimestre corrente: +268% em janeiro, −93% nos
   meses sem guia. Refeita pelo período da guia, a Oben fica a 7% (4T25) e 10% (1T26) do teórico.
2. **Silêncio quando nada foi lançado.** O delta só saía com valor lançado > 0. O 2º e o 3º trimestres de
   2026 não têm guia no Omie e nada avisava.
3. **Receita que não é da empresa.** A conta Omie.CASH da colacor_sc recebe Pix de vendas da oben e da
   colacor (confirmado pelo founder). Sem título na SC, entravam pela Onda B (v1.18) como `1.01.*`:
   R$ 220.690,87 de set a dez/2026, que já contam na empresa dona da venda. A `dobra` não pega porque só
   procura título na própria empresa.

## O que mudou

- `extrato-dre.ts`: destino `receita_sem_titulo`. Entrada (EXTR) mapeada para `receita_bruta` não entra no
  resultado de nenhuma empresa. Fica em `detalhamento.extrato.receita_sem_titulo` e no motivo de confiança.
- `conferencia-imposto.ts`: compara o acumulado do trimestre com o IRPJ+CSLL do trimestre anterior; no
  Simples, o DAS do mês com a receita do mês anterior. No caixa aceita as três quotas. Contrato
  `detalhamento.conferencia_imposto`; `delta_imposto_pct` passa a sair NULL. É só aviso:
  falha de leitura, RBT12 incompleto ou troca de regime na base viram `sem_base` e não impedem gravar a DRE.

## Por que tirar todas, e não só as que casam

Dos R$ 233,6 mil em Pix de venda, uns R$ 135 mil casam em valor e data com recebimentos das outras duas
empresas. O resto não tem par e o Omie não informa o pagador. Casar por valor deixaria receita ambígua no
resultado, e venda de verdade nasce de título. Fora da SC, a regra alcança R$ 14,2 mil desde 2024 e nada
em 2026.

## O que fica de fora

- PIS e COFINS seguem sem conferência. A CSLL mensal de ~R$ 545 da Oben parece parcelamento, mas conta como CSLL.
- As saídas da conta Omie.CASH em "Tarifas Bancárias"/"Despesas Bancárias" podem ser repasses. Só as de
  R$ 1.000 ou mais ficam fora do resultado (teto da v1.18).
- O RBT12 e a base das guias leem os snapshots de competência. **Recalcular em ordem cronológica**: competência
  de set/2026 em diante primeiro, depois o caixa. Fora de ordem, a base ainda carrega a receita antiga.
- A conferência é referência gerencial. O valor devido quem confirma é o contador.

## Revisão do Codex (gpt-6.3-astra, max)

Reprovou a primeira versão com 13 achados. Corrigidos: falha da conferência impedia gravar a DRE (P1); RBT12
parcial; troca de regime; falha ao ler a configuração tributária virava presunção padrão; teórico do mês
usava a receita antiga do próprio snapshot; limite de 25% em ponto flutuante; imposto lançado sem receita;
NaN no contrato; delta antigo com outro sentido; montagem sem teste. Não alterados: a ordem do recálculo
(operacional, acima), a coincidência com título da própria empresa (segue em `dobra`, visível no resumo) e
a presunção padrão quando a configuração existe sem percentuais (comportamento anterior, documentado).

A segunda rodada aprovou a exclusão dos Pix e apontou sete pontos na conferência. Corrigidos: leitura auxiliar
que rejeita ou vem malformada; competência agora roda antes do caixa; RBT12 completo também no teórico do mês;
soma em centavos na faixa do Simples; estorno maior que o lançado. Aceitos: o `imposto_teorico` mensal do
presumido divide o trimestre inteiro e só converge numa segunda passagem quando um mês POSTERIOR do mesmo
trimestre muda (informativo, não entra no aviso); meio centavo na fórmula do esperado. A versão com essas
últimas correções não voltou ao Codex.
