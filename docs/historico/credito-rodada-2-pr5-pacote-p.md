# Crédito-IA rodada 2 · PR 5 — pacote P de calibração e UX (2026-11-29)

Contexto: `credito-rodada-2-2026-11.md`. Este PR fica **empilhado no PR 3**: a ficha que ele altera é a do PR 3, e a guarda exige que o PR 3 esteja aplicado.

## O que foi medido na 1ª leva (psql-ro, 2026-11-29)

- **16 grupos têm risco BAIXO e limite 0.**
  - 12 deles com teto 0: a compra média fica entre R$ 15,84 e R$ 33,17, e `floor(3 × cm / 100) × 100` dá 0.
  - 4 com teto R$ 100: a IA propôs entre R$ 70 e R$ 85, e o degrau de R$ 100 (trava da **edge**) arredondou para 0.
- **`maior_prazo_honrado_dias` ≤ 0** aparece 20 vezes negativo e 121 vezes zero. É venda à vista ou antecipada, então não prova prazo nenhum. Hoje esses casos caíam no degrau 7.
- **`/credito/limites` não mostrava as reduções automáticas.** A RPC da fila recusava o status `aplicada_auto_reducao`. A trilha da redução também tem outra forma (`{regra, antes:{…}, depois:{…}}`) e virava `[object Object]` na tela.
- **Dias aparecem como `5.6 d`**, com ponto decimal.
- **6 das 9 pendentes estão presas pela guarda `ficha_superada`.** A reavaliação só vem depois de 7 dias.

## O que mudou

| Camada | Mudança |
|---|---|
| `credito_ficha` (sobre o PR 3) | Honrado ≤ 0 passa a ser **ausente** e segue a regra do ausente (degrau 28). Teto 0 com evidência suficiente, cadastro não irregular e piso livre passa a **R$ 100** (um degrau). O piso de inadimplência e o risco forçado continuam valendo por cima. |
| `credito_fila_propostas` | Aceita `aplicada_auto_reducao`. |
| `credito_reavaliar_grupo(raiz)` (nova) | Só o aprovador usa. Recoloca a raiz no laço da IA: zera a data da última proposta, o backoff e as tentativas. Não toca reivindicação viva da edge. Não grava limite nem proposta. |
| Front `/credito/limites` | Aba "Reduções automáticas" com o motivo do corte. Travas em português (`degrau de R$ 100: R$ 85 → R$ 0`, aceitando as duas formas). Dias em pt-BR (`5,6 d`). Botão **"Reavaliar este grupo"** quando a aprovação falha por `ficha_superada`. |

**Decisão do founder antes do merge:** o teto mínimo de R$ 100 é **mais generoso que a regra de 3× a compra média**. Por exemplo, compra média de R$ 16 dá teto R$ 100. O PR implementa essa regra porque foi o que a rodada pediu, mas ela está marcada no PR.

O caso da IA propor R$ 70–85 é trava da edge (`aplicarTravas`) e ficou **fora deste PR**. A pergunta para o founder: arredondar para cima até o teto?

## Prova

`db/test-credito-pacote-p.sh`, em PG17, com o PR 3 aplicado e o pacote P por cima.

O diferencial compara a ficha nova com a do PR 3 em 3 sementes × 150 grupos aleatórios. A diferença só pode aparecer nas 3 chaves do pacote, e cada uma pelo motivo certo:

- honrado ≤ 0 vira NULL;
- o teto de prazo cai para 28 só nesse caso;
- o teto de limite vai de 0 para 100 só com evidência, cadastro não irregular, piso livre e com histórico;
- nenhum teto 0 elegível ficou de fora.

A cobertura exige que o sorteio exercite o honrado ≤ 0, o teto mínimo e um teto 0 **sem** evidência.

Também estão cobertos a fila, a RPC (gate, reivindicação viva, raiz sem avaliação, anon) e a falsificação por camada.

**Achado na prova:** o harness do PR 3 não semeava `sync_state`. Nenhuma ficha tinha evidência suficiente, então o diferencial era cego ao ramo dos tetos. Isso foi corrigido no PR 3, que agora cobre evidência e sync defasado.

## Deploy — ordem

1. A migration do **PR 3** (`20261129220000`).
2. A migration **deste** PR (`20261129230000`). A guarda aborta se o PR 3 não estiver aplicado.
3. **Publish**.

Quem aplica as 3 camadas é o founder. Não há edge.

## Seguimento (2026-12-01) — piso de um degrau na edge

Decidido (memo crédito×Omie, §Decisão 2): `aplicarTravas` em `credito-ia-avaliar/politica.ts` sobe proposta pós-teto em **[R$ 50, R$ 100)** para **R$ 100** quando o teto determinístico ≥ 100, com a trava `piso_degrau_100` registrada (tela: "piso de R$ 100"). < 50 continua 0; ≥ 100 segue o `floor`; prazo 0 ainda zera depois. Edge `v1.2-piso-degrau-100`. Falsificado em cópia com controle verde: tirar o piso, tirar o gate de teto, baixar a borda para 40 e `< 100`→`<= 100` ficam todos vermelhos.
