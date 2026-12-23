# Autoaprovação de compras com teto: ensaio que só registra (2026-12-23)

> **Não aplicado.** Pronto e provado; aplicar na 2ª quinzena de janeiro de 2027, com a compra de volta ao ritmo normal. O founder segurou a reposição antes do recesso (18/12 a 03/01): em dezembro nenhum pedido Sayerlack que passaria na regra coube em R$ 3 mil. Medir nesse período não diria nada sobre a regra.

Decisão do founder: antes de qualquer compra automática, registrar o que a regra **aprovaria** com teto de R$ 3 mil e comparar com o que ele comprou. Sucede o [piloto encerrado](reposicao-auto-aprovacao-piloto.md), que nunca aprovou nada.

## Por que não bastava ligar a chave

Medido em produção em 2026-12-23. `reposicao_auto_aprovacao_ativa = true` hoje não faz nada: `reposicao_alerta_pedido_minimo_tick` retorna antes de ler a chave quando `reposicao_alerta_pedido_valor_minimo` é 0, e o cron de disparo foi removido.

Simulação da régua do piloto (sem teto) sobre 90 dias de pedidos Sayerlack da OBEN:

| Teto | Comprou | Adiou (grupo comprou em 7 dias) | Não comprou |
|---|---|---|---|
| R$ 2 mil | 47 · R$ 43 mil | 6 · R$ 6 mil | 0 |
| **R$ 3 mil** | **50 · R$ 49 mil** | **6 · R$ 6 mil** | **0** |
| R$ 5 mil | 55 · R$ 68 mil | 13 · R$ 36 mil | 1 · R$ 4 mil |
| sem teto | 64 · R$ 157 mil | 16 · R$ 61 mil | 9 · R$ 135 mil |

**Não use esta tabela como critério:** ela conta o grupo como comprado sem olhar SKU, quantidade nem compra feita no portal; a view é mais rígida. Além disso, o teto saiu da mesma amostra, 90 dias somados esconderam a mudança de outubro para dezembro (pedido mediano de R$ 3,8 mil para R$ 25,6 mil), e ela só enxerga o último pedido de cada dia (os anteriores são apagados e recriados). É o que o ensaio corrige.

## O que existe

- `reposicao_auto_aprovacao_ensaio`: denominador. Uma linha por grupo e ciclo: avaliações, quantas aprovaria, último motivo de recusa, menor e maior valor.
- `reposicao_auto_aprovacao_ensaio_item`: o que a regra aprovaria, por SKU, **em qualquer valor**; `dentro_do_teto` separa os dois ensaios. Um SKU só entra de novo quando a compra real cobre a quantidade da foto ou depois de 7 dias.
- `reposicao_auto_aprovacao_ensaio_tick()`, cron `reposicao-auto-aprovacao-ensaio` (:20 e :50). Reusa `reposicao_pedido_auto_aprovavel` e as guardas do tick real. **Não escreve em pedido** e solta na hora a trava que a régua pega. Configuração inválida lança erro, não devolve 0.
- `v_reposicao_auto_aprovacao_ensaio`: por item, quantidade comprada em 7 dias. Compra importada do portal fica à parte (`conferir: comprado no portal`): o `aprovado_em` dela é a hora da importação, então pode ser anterior à aprovação simulada e esconder uma compra em dobro.
- Desligar: `company_config.reposicao_auto_aprovacao_ensaio_ativo = 'false'`.

## Como decidir (fixado antes de haver dado)

Sem data marcada: decide quando houver **15 aprovações dentro do teto com janela fechada**.

```sql
SELECT count(DISTINCT (pedido_id, aprovaria_em)) AS aprovacoes, round(sum(valor)) AS valor,
       round(100 * sum(valor_nao_comprado) / NULLIF(sum(valor - valor_conferir_portal), 0), 1) AS pct_nao_comprado,
       round(sum(valor_conferir_portal)) AS conferir_portal
  FROM v_reposicao_auto_aprovacao_ensaio WHERE janela_fechada AND dentro_do_teto;
SELECT count(*) AS grupos_dia, sum(avaliacoes) AS avaliacoes, sum(aprovaria) AS aprovaria FROM reposicao_auto_aprovacao_ensaio; -- denominador
```

- **Segue** para a versão que compra: 15 ou mais aprovações, `pct_nao_comprado` de até 5% (inclui a parte não comprada de quem comprou em parte) e `conferir_portal` revisto com o founder.
- **Não segue:** acima de 5%, ou qualquer item não comprado que o founder diga que seria compra errada.
- **Menos de 15:** faltou dado. Zero avaliações é cron parado, não aprovação da regra.
- **Outro teto:** filtrar por `pedido_valor` dá uma estimativa; a separação dos dois ensaios usa o teto vigente. Mudar o teto recomeça a contagem.

A versão que compra é outro PR: precisa de disparador e de desacoplar a régua do alerta.

## Retomar em janeiro

Branch `claude/autoaprovacao-ensaio-teto`, sem PR. Nesta ordem: merge da `origin/main`; conferir se a régua viva ainda é a de `db/fixtures/auto-aprovavel-prod.sql`; rodar a prova; `bun run authz:carimbo:gravar`; abrir o PR; `db:aplicar --ensaio` e aplicar; conferir por `psql-ro` a primeira linha registrada.

## Prova

`db/test-auto-aprovacao-ensaio.sh`: 42 casos (inclui hash de todos os pedidos antes e depois e duas sessões simultâneas) e 24 sabotagens com vermelho só no alvo, em `C` e `pt_BR.UTF-8`, com o corpo de produção da régua.

A revisão independente da 1ª versão não achou caminho que altere pedido, mas achou medição otimista: só a 1ª aprovação do dia, quantidade ignorada, portal contado como acerto e compra parcial fora do critério. Tudo corrigido aqui.
