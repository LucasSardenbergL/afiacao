# Recebimento Fase 1 · PR 1.1 — conversão de unidade versionada (SKU × fornecedor)

**Data:** 2026-12-14 · **Migration:** `db/2026-12-14-recebimento-conversao-versionada.sql` (manual, `db:aplicar`) · **Edge:** `omie-nfe-recebimento-sync` `v1.8-evidencia-conversao` · **Publish:** tela de conferência · money-path/estoque.

## Por que

O importador gravava `quantidade_esperada = smartRound(qtd da NF)`. Uma NF Sayerlack de 54 L virava "54 a conferir", quando são 3 baldes de 18 L. O plano exige o 1.1 antes do 1.4 e do 1.5 porque, sem conversão segura, a trava de lote é a única coisa entre o app e uma multiplicação de estoque no Omie (18×).

## O que mudou

- **Catálogo `produto_conversao_fornecedor`**:
  - chave: `(conta OB/CC, produto_omie_id, fornecedor_cnpj, unidade_nfe)`, com `fator` = unidade da NF por 1 unidade de estoque;
  - versionado por `vigente_desde` + `publicado_em`; uma linha `suspensa` revoga a regra sem precisar saber o fator certo;
  - append-only: UPDATE, DELETE e TRUNCATE dão `REC10`;
  - RLS: staff lê; só `service_role` e a migration gravam.
- **Resolvedor `recebimento_resolver_conversao`** (STABLE), chamado pela RPC `importar_nfe_recebimento`, que é a única porta de itens. A RPC passa a **ignorar** `unidade_estoque`/`quantidade_convertida`/`quantidade_esperada` do payload.
- **Itens:** `quantidade_esperada` aceita NULL. Colunas novas `conversao_status`, `conversao_id` e `conversao_evidencia` (o que o Omie disse, o motivo, a regra e a tolerância). Uma CHECK amarra: esperada só existe em `conhecida`/`mesma_unidade`.
- **Guarda na fronteira de escrita:** contar ou conferir item sem esperada dá `REC11`; reescrever a decisão depois do import dá `REC12`. Itens legados (status NULL) seguem como antes.
- **Edge:** cada item leva `evidencia_omie` crua (unidade da NF, `itensAjustes.cUnidade`/`nQtdeRecebida`, fator e flags), sem default "UN". A ordem de deploy é indiferente: cada lado ignora o que o outro ainda não conhece.
- **Tela:** item sem esperada mostra "—" e um badge (desconhecida / divergente do Omie / não fecha em unidades / não movimenta). Ele não é contável nem entra no progresso, e por isso a NF não finaliza como "tudo conferido".

## A regra — e por que o histórico não basta (Codex challenge, 2026-12-14: 4 P0, 7 P1)

A v1 do desenho semeava o fator modal do histórico e o aplicava sozinho. O challenge reprovou: `sku_leadtime_history` **agrega por (pedido, SKU)**. Duas embalagens no mesmo pedido (18 L + 3,6 L → 2 UN) produzem um fator 10,8 "100% consistente"; o caso real 36 L → 17 UN produz 2,117647, e 36/2,117647 passa até na tolerância de inteiro. Por isso:

| Estado | Quando |
|---|---|
| `conhecida` | regra vigente **e** o pré-preenchimento do Omie no mesmo recebimento concordam (unidade, quantidade, fator se vier), resultado inteiro em unidade contável |
| `mesma_unidade` | sem regra, NF e estoque na mesma unidade **explícita no Omie**, contável, Omie com a mesma quantidade |
| `divergente` | regra × Omie se contradizem (fica gravado o quê) |
| `fracionada` | conversão válida, resultado não inteiro |
| `nao_movimenta` | `cIgnorarItem`/`cNaoGerarMovEstoque` = S |
| `desconhecida` | todo o resto: sem evidência do Omie (edge antiga, webhook), sem regra (o número do Omie fica só como sugestão na evidência), cache, unidade não informada, unidade não contável (L→L: litro não é objeto escaneável) |

- **Tolerância:** `1e-6 × qtd_nf`. É o erro demonstrável do fator de 6 casas do Omie (0,055556 = 1/18); 54 L → 3,000024 passa, 3 × 2,99 não.
- **Unidades contáveis:** UN, UNID, PC, PCA, PCT, CX, CJ, KIT, PAR, JG. LT e GL ficam fora porque são ambíguas.

## Semente (medida por psql-ro em 2026-12-14)

São 100 regras Sayerlack L→UN. Critérios:

- fator numa embalagem medida (18 / 3,6 / 0,9 / 0,81 / 5 / 3,24 / 20);
- unidade de estoque contável no cadastro;
- n ≥ 3 recebimentos em ≥ 2 datas;
- 100% das amostras reproduzindo a quantidade do Omie;
- `vigente_desde` = 1ª emissão da amostra.

Elas cobrem **1.714 dos 4.855 pares** do histórico e reproduzem **1.714/1.714**. Essa reprodução é *in-sample*: mede coerência, não precisão futura, e é por isso que em runtime a regra só vale com o Omie concordando. O "reproduz os 3.676 pares" do plano não se sustenta como prova, pelo P0.1 acima. O resto do histórico fica `desconhecida` até ter evidência (próximo passo natural: promover candidatos com validação humana).

## Prova

- `db/test-recebimento-conversao-versionada.sh`: PG17 com a RPC real de 2026-10-18 (md5 = o da prod), o arquivo aplicado 2× (idempotente), **42 asserts**.
- `--falsificar`: controle verde e **10/10 sabotagens vermelhas**, cada uma no assert certo:
  - fator ausente vira 1;
  - sem concordância com o Omie;
  - tolerância larga;
  - regra sozinha autoriza;
  - litro contável;
  - vigência e suspensão ignoradas;
  - catálogo mutável;
  - guarda e imutabilidade removidas.
- `db:aplicar --ensaio` contra a prod: rodou inteiro (PRE, PÓS, semente 100) e fez ROLLBACK.

## Limites conhecidos (não resolvidos aqui)

- **P1.1 do Codex — o primeiro writer vence:** NF importada sem evidência (webhook) fica `desconhecida` para sempre, porque o cron não reconsulta NF já importada. Desde out/2026, 100% das importações vêm do sync, que traz a evidência. O enriquecimento restrito a NF intocada fica para depois.
- **Efetivação inalterada:** `detectarConversao` (edge `omie-nfe-recebimento`) continua recusando qualquer item com `quantidade_convertida` preenchida. O 1.1 não abre escrita no Omie; o 1.4 trata.
- A aba Manual (`process-nfe`) segue sem passar por aqui (1.4).
