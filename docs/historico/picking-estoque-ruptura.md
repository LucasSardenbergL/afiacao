# Picking Fase 0 · PR 0.3 — aba Estoque no servidor e KPI "Ruptura" (2026-12-13)

Spec `docs/superpowers/specs/2026-12-13-picking-estoque-estado-da-arte-design.md` (A6, A7).

## O que estava errado
- **Aba Estoque**: trazia 500 posições (`ORDER BY saldo LIMIT 500`) e filtrava no navegador, só por
  `omie_codigo_produto`. SKU fora do recorte → "Nenhum SKU encontrado" (falso "não existe"). É a
  armadilha "corte por ranking: o teto é o EIXO" — aumentar o LIMIT não corrigia.
- **KPI "SKUs Críticos"**: `saldo <= 0` cru na conta `vendas`. Pré-voo psql-ro (2026-12-13):
  **138 = 102 ativos + 33 inativos + 3 sem cadastro**; saldo NULL = 0 linhas hoje.

## O que mudou (sem migration, sem edge — só Publish)
- Busca **no servidor** por `omie_products.codigo` **e** `descricao` (embed pela FK
  `inventory_position_product_id_fkey`, `.or(ilikeOr(...), { referencedTable })`), paginação
  `useInfiniteQuery` + `.range()` com ordem estável `(saldo NULLS FIRST, id)`, filtros em
  `useUrlState` (`eq_busca`, `eq_filtro`): ruptura · zerado · negativo · desconhecido · inativo.
- Coluna "Atualizado" = idade do `synced_at`. ⚠️ Para saldo **zerado**, o `synced_at` é o instante
  em que o zero foi **confirmado** (zeramento, `sync.md`) — não é regravado a cada coleta (medido:
  os 137 zeros de `vendas` têm synced_at entre 2026-10-06 e 2026-12-11; os positivos, todos de hoje).
  "Zero antigo" não é "dado velho".
- **"Ruptura"** = SKU **ativo** (`omie_products.ativo = true`) com saldo conhecido ≤ 0. Saldo NULL
  fica fora e aparece à parte ("+N com saldo desconhecido"). Regra única em
  `src/lib/picking/estoque-ruptura.ts` (`classificarPosicao`), usada pelo card e pelas linhas.
- O motor de reposição não expõe ponto de pedido/cobertura por SKU legível por staff nas duas
  empresas (`_reposicao_ruptura_saldo_oben` é interno e só Oben) → regra de saldo, como o plano previa.

## Limite conhecido
`inventory_position` não tem linha para SKU vendido cujo zero nunca foi confirmado (reposicao.md,
sensor de ruptura). A Ruptura daqui é "posições conhecidas", não o universo vendável.
