# Recibo por conta: B7 do 2.2 (os P3 da revisão adversarial do B6)

> A revisão adversarial do B6 (Fable, 2026-12-08) não achou P0 nem P1, só três **P3**: um texto de fault transitório do
> Omie que podia ser lido como recusa definitiva e duas lacunas de prova. O recibo por conta está LIGADO em produção.
> Entregáveis:
> - edge `omie-vendas-sync` v1.79-recibo-b7-cota;
> - Z4 e a sabotagem `zero_maior_igual` em `db/test-recibo-b6.sh`;
> - um assert textual da cola em `src/__tests__/edge-money-path-invariants.test.ts`.
>
> Não há migration, não há Publish e o front não muda.

## O que fecha

| Achado | Fecho |
|---|---|
| **P3-a** A denylist `TEXTO_TRANSITORIO` do `ehRecusaDefinitivaOmie` não cobria o vocabulário de cota do Omie. Uma fault `Client-N` com "Consumo redundante", "Já existe uma requisição desse método" ou "API bloqueada por consumo indevido", sem "Aguarde", virava `recusado`, e a espera de 10 min do resolver sumia. | O regex ganhou `redundan`, `j[aá]\s+existe\s+uma\s+requisi`, `consumo\s+indevido`, `api\s+bloquead`, `bloquead[ao]\s+por\s+consumo`, `rate\s*-?\s*limit` e `too\s+many\s+requests`. É o mesmo vocabulário de `_shared/omie-cota.ts`. **De fora, de propósito:** `bloquead` solto, porque "Cliente bloqueado" é recusa de negócio definitiva (o P2-1 do B5), e `duplicad`, porque "pedido duplicado" é duplicidade. Na dúvida, transporte: errar para transporte só atrasa o vendedor 10 min, e errar para recusa pode gerar um 2º PV. |
| **P3-b** Faltava prova PG17 do desconto de 100%. | **Z4:** um recibo com a linha `2 × 10,00 − 20,00` (`total_enviado` 0) e valor lido 0 chega a `confirmada`. O `valor_observado` fica 0.00, sem `valor_zero_descartado`, e o total local de 30.00 vira 0.00. **Sabotagem `zero_maior_igual`:** `> 0` → `>= 0` no `B5_VALOR_ZERO` deixa o Z4 vermelho. |
| **P3-c** A cola `ehRecusaDefinitiva: ehRecusaDefinitivaOmie` no `depsReciboPv` do index.ts não tinha teste: trocar por `() => true` não deixava nada vermelho. | Um vitest textual sobre o código sem comentários. Ele exige a ligação exata, uma ocorrência só no index, o import do `./recibo-pv.ts` e que ninguém redeclare o nome. A Deno não importa o index.ts, porque ele sobe o serve. |

## Lições

- **Desconto ≤ q×u SEM arredondar:** a gramática compara o desconto com `q × u` cru. `2 × 10,0026 = 20,0052` recusa um desconto de 20,01, mesmo com a linha arredondada dando 20,01. Para montar um recibo de total 0, use unitário com 2 casas.
- **A falsificação achou uma alternativa redundante nos casos:** sem `api\s+bloquead`, a suíte ficava verde, porque "API bloqueada por consumo indevido" também casa `consumo\s+indevido`. Foi preciso um caso que SÓ ela cubra ("API bloqueada").
- **Sentinela do stripper (`limpeza-fonte.test.ts`):** o `versao.ts` está no limite de 10% de código. Uma linha nova de comentário o reprova; anexe a nota da versão à linha do changelog.
