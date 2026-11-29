# Crédito-IA rodada 2 (2026-11-29)

Programa: spec `docs/superpowers/specs/2026-11-20-credito-ia-design.md` · plano `docs/superpowers/plans/2026-11-20-credito-ia.md` · PRs 1–8, 5b e 6b em produção. A rodada 2 é o top-5 de um levantamento de 40 melhorias (Fable). O enforcement continua **dormente** atrás da flag do founder.

## PR 1 — os vigentes não vencem juntos (prazo 10/12)

### O problema medido (psql-ro, 2026-11-29)

- 514 vigentes, R$ 496.400. 511 têm `ficha_calculada_em` em 26/11 e 3 em 27/11.
- Só a aprovação do founder grava essa data. A redução 5b a **preserva** de propósito, para não "lavar" o `limite_desatualizado`.
- O laço da IA exclui o vigente íntegro (`credito_raizes_elegiveis`, `ELSE false`).
- Consequência: em 10/12, por volta das 10:45 UTC, os 511 viram 🟡 `limite_desatualizado` juntos no gate. Isso vale para o gate v1 do app e para a sombra.

### A decisão

A regra dos 14 d fica. O spec diz: "limite expira se a ficha ficar > 14 d **sem recálculo bem-sucedido**". Mudou só o que conta como recálculo bem-sucedido.

1. **Reconfirmação determinística**, sem LLM e sem founder:
   - Roda dentro do lote da redução (cron `credito-reducao-auto`). Esse lote já recalcula a ficha de todo vigente a cada ~1,7 h, num snapshot único e sob o lock do grupo.
   - Quando a redução não corta, a mesma ficha decide se o vigente se reconfirma. Para reconfirmar, todas as condições abaixo valem:
     - identidade íntegra;
     - nenhum aviso (sync defasado, piso indeterminado ou exposição indeterminada);
     - nenhum título cruzou 15 d de atraso depois da ficha aprovada;
     - o que o founder viu continua igual: `piso_estado`, `estado_historico`, `risco_forcado`, `evidencia_suficiente` e `situacao_cadastral`;
     - `n_titulos_vencidos_15d` não cresceu;
     - limite e prazo cabem nos tetos de hoje (teto ausente não reconfirma);
     - a origem é uma proposta **aprovada**. O vigente reduzido pela 5b fica fora, porque só o founder o lava.
   - Teto absoluto: 60 d desde a ficha aprovada.
2. **A trilha fica numa tabela lateral**, `credito_limite_reconfirmacao` (`raiz`, `versao`, `reconfirmada_em`, `ficha`, `origem`), com 1 writer.
   - O vigente (`credito_limite`) **não é tocado**. O writer único, o trigger de lastro, a versão e as reservas seguem como estavam.
3. **Frescura no gate**: `GREATEST(ficha_calculada_em, reconfirmada_em da MESMA versão)`.
   - Uma aprovação ou redução nova troca a versão, e a reconfirmação antiga deixa de valer sozinha.
4. **Escalonamento**: a reconfirmação começa quando a frescura passa de 7–10 d, conforme o hash da raiz.
   - A onda de 26/11 se espalha em 4 dias e não volta a sincronizar.
5. **A IA continua com o founder no circuito.** O vigente íntegro volta ao laço em dois casos:
   - não se reconfirmou até 12 d (sobram 2 d antes do 🟡);
   - a ficha aprovada passou de 40–49 d (hash), antes do teto de 60 d, em ~51 raízes/dia. A edge faz ~48/h.
   - A proposta vai para `/credito/limites` como as outras. Nada sobe sem o founder.

Opções descartadas:

- **IA reavalia todo vigente a cada ~10 d.** Faria do founder o gargalo do gate: ~511 aprovações a cada ciclo. Se ele não aprovasse, haveria 🟡 em massa.
- **Renovar `ficha_calculada_em` no vigente.** Escreveria no vigente fora do writer único e lavaria a base do E2 da redução.

### Prova

`db/test-credito-reconfirmacao.sh` roda em PG17 sobre a cadeia **real** de prod: base 7, sombra v2, PR 4 e 5b. A guarda G0 prova que os corpos do repo têm o md5 de prod.

- 51+ asserts e 18 sabotagens mordidas (S1–S16, mais P14/P15 da pós-condição), nos dois locales.
- A falsificação achou um buraco **do próprio harness**. Em prod, `anon`, `authenticated` e `service_role` têm USAGE no schema `private`, e o harness não espelhava isso. O teste de ACL passava pela camada do schema, não pela da função. Corrigido no harness.
- O ACL segue o padrão da 5b: `aclexplode` revoga de todo grantee, inclusive o `sandbox_exec_*` do builder Lovable. Só o `claude_ro` lê a trilha.

### 2ª opinião

O Codex está sem cota até 02/12 às 10:54. O servidor recusou e o token declara o plano "prolite".

- **Desenho**: RÉGUA escrita e conferida na sessão. Está no prompt em `side-session-notes/…/r2-pr1-desenho.md`.
- **Código**: Caminho B, ou seja, PG17 falsificável e auto-challenge. O PR fica em **DRAFT** até o Codex retroativo no diff, em 02/12.

### Deploy

Só **migration** `20261129200000_credito_reconfirmacao_vigente.sql`, aplicada pelo founder no SQL Editor. Não há edge nem Publish.

- A guarda aborta se algum dos 5 corpos de prod tiver mudado.
- A pós-condição aborta se o delta ou o ACL não ficarem como devem.
- Depois do apply, o próximo ciclo do lote (≤ 5 min) já começa a reconfirmar. Em ~2 h todos os vigentes foram vistos.
- Precisa estar aplicada **antes de 08/12**. Depois disso, a IA passa a reavaliar os não reconfirmados, e o custo em LLM é inútil.

Validação pós-apply (psql-ro):

```sql
-- por que cada vigente (não) se reconfirmou na última verificação
SELECT detalhes -> 'reconfirmacao' ->> 'reconfirmado' AS reconfirmado,
       detalhes -> 'reconfirmacao' ->> 'motivo' AS motivo, count(*)
  FROM public.credito_reducao_verificacao GROUP BY 1, 2 ORDER BY 3 DESC;
-- frescura efetiva: quantos vigentes viram 🟡 por desatualização em cada dia
SELECT (GREATEST(l.ficha_calculada_em, rc.reconfirmada_em) + interval '14 days')::date AS vence, count(*)
  FROM public.credito_limite l
  LEFT JOIN public.credito_limite_reconfirmacao rc ON rc.raiz = l.grupo_user_id AND rc.versao = l.versao
 GROUP BY 1 ORDER BY 1;
```
