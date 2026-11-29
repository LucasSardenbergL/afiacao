# Crédito-IA rodada 2 · PR 3 — a ficha numa passada e o lote que sobrevive ao 57014 (2026-11-29)

Contexto da rodada: `credito-rodada-2-2026-11.md`.

## A causa medida (psql-ro + EXPLAIN ANALYZE, 2026-11-29)

- `public.v_titulo_baixas` **não empurra o filtro**. A cada uso ela materializa o `fin_movimentacoes` inteiro (~120 mil linhas), em **~1,1 s**.
  - Medido no grupo do maior vigente: 893 linhas de baixa, 1,2 s.
- `public.credito_ficha` usava a view **2×** (parcelas pagas e recebidos sem baixa) e lia os pares do grupo 5×. Cada ficha custava ≈ 2,5 s.
- `credito_aprovar_proposta` recalcula a ficha. Com o `statement_timeout` de **8 s** do `authenticated`, cabiam ~3 aprovações por chamada. Daí os blocos de 3 do front.
- `WHEN OTHERS` não captura `query_canceled` (57014), a mesma lição da 5b. O timeout desfazia o lote inteiro.

## A decisão

- **A view não foi espelhada.** Empurrar o filtro exigiria copiar a lógica dela, que é compartilhada com DSO/DPO. Uma cópia sem paridade deriva no escuro (`money-path.md` §"Helper espelhado").
- **A ficha passa a ler o banco uma vez:**
  - os pares viram arrays, lidos 1×;
  - os títulos não cancelados do grupo e as baixas de título deles são lidos 1× (`MATERIALIZED`);
  - os 4 agregados saem desse conjunto, cada um com o predicado exato de antes;
  - a view passa a ser usada 1×. A pós-condição exige isso.
- **O lote ganhou o ramo `query_canceled`.** Quando o timeout corta, só o id em voo é desfeito, os já aprovados ficam, e a resposta traz `interrompido` e `pendentes` (na ordem de entrada).
- **O front** (`useAprovarLote`) passa a mandar blocos de 10 e reenvia os `pendentes` no fim da fila.
  - Um bloco que não decide nada sai como "não confirmado", senão um grupo travado giraria a fila para sempre.

## Prova

`db/test-credito-ficha-lote.sh` roda em PG17, na cadeia real de prod. A guarda G0 confere o md5 de prod nas 2 funções.

- **Diferencial ficha nova × antiga** (o corpo de prod renomeado é o oráculo):
  - 3 sementes × 120 grupos aleatórios, com alias, todos os status, NULLs, baixas de CP e de conta-corrente, baixa NULL e datas que cruzam a fronteira de 365 d;
  - 0 divergências;
  - a cobertura confirma que o sorteio passou pelos ramos que importam.
- **57014 real.** Outra sessão segura o grupo do meio e o `statement_timeout` é de 2 s. Resultado: 1 aprovada, `interrompido`, os pendentes na ordem certa, o id em voo intacto, e o reenvio aprova o resto.
- **17 asserts e 11 sabotagens** nos dois locales: 7 de semântica da ficha, 2 do lote e 2 da pós-condição.

## Deploy — ORDEM importa

1. **Migration** `20261129220000_credito_ficha_uma_passada_lote_57014.sql`, pelo founder no SQL Editor.
2. **Publish** do front, pelo founder no Lovable.
   - Publicar antes da migration manda blocos de 10 para o lote antigo, que estoura o timeout e **não aprova nenhum**. A resposta antiga não tem `pendentes`, então o front marca o bloco inteiro como não confirmado. Não há dano no dado, mas o founder vê falha.

Não há edge nesta entrega.
