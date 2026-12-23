# Autoaprovação de compras com teto: ensaio que só registra (2026-12-23)

Decisão do founder: antes de qualquer compra automática, registrar por cerca de 3 semanas o que a regra **aprovaria** com teto de R$ 3 mil e comparar com o que ele comprou. Sucede o [piloto encerrado](reposicao-auto-aprovacao-piloto.md), que nunca aprovou nada.

## Por que não bastava ligar a chave

Medido em produção em 2026-12-23. `reposicao_auto_aprovacao_ativa = true` hoje não faz nada: `reposicao_alerta_pedido_minimo_tick` retorna antes de ler a chave quando `reposicao_alerta_pedido_valor_minimo` é 0, e o cron de disparo foi removido.

Simulação da régua do piloto (sem teto) sobre 90 dias de pedidos Sayerlack da OBEN:

| Teto | Comprou | Adiou (grupo comprou em 7 dias) | Não comprou |
|---|---|---|---|
| R$ 2 mil | 47 · R$ 43 mil | 6 · R$ 6 mil | 0 |
| **R$ 3 mil** | **50 · R$ 49 mil** | **6 · R$ 6 mil** | **0** |
| R$ 5 mil | 55 · R$ 68 mil | 13 · R$ 36 mil | 1 · R$ 4 mil |
| sem teto | 64 · R$ 157 mil | 16 · R$ 61 mil | 9 · R$ 135 mil |

Limites da simulação: o teto saiu da mesma amostra, e ela só enxerga o último pedido de cada dia (os anteriores são apagados e recriados). É o que o ensaio corrige.

## O que existe

- `reposicao_auto_aprovacao_ensaio`: uma linha por grupo e ciclo, com número de avaliações, último motivo de recusa e a foto (itens, valor) da primeira vez que passaria.
- `reposicao_auto_aprovacao_ensaio_tick()`, cron `reposicao-auto-aprovacao-ensaio` (:20 e :50). Reusa `reposicao_pedido_auto_aprovavel` e as guardas do tick real. **Não escreve em pedido.** Configuração inválida lança erro, não devolve 0.
- `v_reposicao_auto_aprovacao_ensaio`: desfecho por SKU em 7 dias. `repetida` marca a necessidade que já estava numa aprovação simulada ainda sem compra.
- Desligar: `company_config.reposicao_auto_aprovacao_ensaio_ativo = 'false'`.

## Como decidir (fixado antes de haver dado)

A partir de 2027-01-13:

```sql
SELECT desfecho, count(*), round(sum(aprovaria_valor)) FROM v_reposicao_auto_aprovacao_ensaio
WHERE janela_fechada AND NOT repetida GROUP BY 1;
SELECT count(*) AS grupos_dia, sum(avaliacoes) AS avaliacoes FROM reposicao_auto_aprovacao_ensaio; -- denominador
```

- **Segue** para a versão que compra: ao menos 15 aprovações não repetidas com janela fechada e no máximo 5% do valor em `não comprou`.
- **Não segue:** acima de 5%, ou qualquer `não comprou` que o founder diga que seria compra errada.
- **Menos de 15:** faltou dado; prorroga. Zero avaliações é cron parado, não aprovação da regra.

A versão que compra é outro PR: precisa de disparador e de desacoplar a régua do alerta.

## Prova

`db/test-auto-aprovacao-ensaio.sh`: 32 casos (inclui hash de todos os pedidos antes e depois) e 15 sabotagens com vermelho só no alvo, em `C` e `pt_BR.UTF-8`, com o corpo de produção da régua.
