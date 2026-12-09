# Recibo por conta: B8 do 2.2 (o conflito do envelope não leva mais a um 2º PV)

> A revisão integrada do estado final (Fable, 2026-12-09) achou um **P1** e um **P2** acoplados, com o recibo **ligado**
> em produção desde o B4b e **nunca usado** (0 rascunhos em 2026-12-08, `db/sensor-recibo-por-conta.sql` →
> `SEM_DADO_DE_USO`).
> Entregáveis:
> - migration `20261208230000_recibo_b8_conflito_sem_segundo_pv.sql`;
> - front `useUnifiedOrder` e `orderSubmission/{checkout-envelope,submitOrder,idempotency,recibo/*}`;
> - prova `db/test-recibo-b8.sh`.
>
> Sem edge.

## O que fecha

| Achado | Fecho |
|---|---|
| **P1** A saída do B5 (`resolver_antes` → `resolver_recibo`) era inalcançável quando o produto mudava. O hook barrava o `conflict` do envelope **antes** do `submitOrder` e mandava "limpar o cliente". Isso apagava o envelope e gerava checkoutId, rascunho e chave `PV_<id>` novos: o `IncluirPedido` criava o PV B com o A vivo. O mesmo valia para envelope perdido (outro aparelho, storage limpo). | **Front** (`passoDoEnvelope`): pelo recibo (gate ligado e staff), o `conflict` reusa o checkoutId do envelope em conflito, com a trava de preço do envio novo. O service só aceita `envelopeEmConflito` pelo recibo. Gate desligado, autoatendimento ou servidor devolvendo `legado` voltam ao aviso antigo, e nada sai. **Servidor** (`B8_PENDENTE`): `abrir_ou_retomar_rascunho` com chave NOVA devolve `indeterminado/pendente_anterior` (recibos + rascunhos) quando o mesmo vendedor+titular tem tentativa `despachada` ou `aberta` com despacho. |
| **UX do pendente** (decisão do founder, 2026-12-08: "conferir e parar 1x") | `abrirRascunhoConferindoPendentes` resolve cada tentativa pela edge (`resolver_recibo`, que nunca envia). Alguma não destrava → nada sai, com o motivo. Alguma estava no Omie (confirmada/divergente) → **para uma vez** dizendo qual PV; o 2º clique abre o pedido novo de propósito. Todas sem efeito → repete a abertura e segue. |
| **P2** O B5 quebrou "recibo `confirmada` ⇒ `sales_orders.items` = linhas do recibo". O `ensureSalesOrderRow` regravava o carrinho NOVO antes do `preparar_envio`; o resolver reconciliava a tentativa ANTIGA; a trava de reimpressão lê só o estado do recibo e liberava o cupom com os itens novos. Corrigir só o P1 ampliava o alcance. | **Front**: com o recibo, a linha que já existe recebe só os campos de fora do carrinho (`adiarCarrinho`). `items/subtotal/total` vão por `gravarCarrinhoDoEnvio` **depois** de `decisao = enviar` (tentativa nova; não no `reenviar_mesma`, não no `ja_enviado`, não na recusa). Falha na gravação vira recusa: a edge não é chamada. **Servidor** (`B8_ITENS_RECIBO`): gatilho `sales_orders_itens_respeitam_recibo` barra (23514) a troca de `items`/`subtotal` pelo papel do app (`authenticated`/`anon`) com tentativa despachada ou terminal. Cobre o bundle antigo (o SW só troca no clique) e a edição local. |
| **P3** `atp_confirmar_pv` com `search_path=public` sem `pg_temp` | `ALTER FUNCTION … SET search_path = public, pg_temp` (corpo intocado: md5 conferido na prova). |
| **P3** `sandbox_exec_*` com EXECUTE nas 8 funções do recibo | Laço de REVOKE por grantee `sandbox\_exec%` (o mesmo do B4a). A postcondição confere que a service_role e o authenticated do preparo ficaram. |

## Decisões

- **A trava do cupom NÃO compara `sales_orders.items` com `recibo.linhas`.** A edição de PV (`aplicar_edicao_pedido_omie`, também pela liberação de divergência) regrava `items` com o recibo `confirmada` e as linhas antigas, legitimamente. A comparação travaria a reimpressão depois de toda edição. O P2 é fechado na origem (quem escreve e quando).
- **O gatilho olha `current_user` no `WHEN`, não `auth.role()`.** Dentro de função SECURITY DEFINER o `current_user` é o dono, então a edição de PV, o `confirmar_recibo` e os RPCs passam. O JWT continua `authenticated` ali, por isso `auth.role()` barraria a edição de PV. Ficam de fora também a service_role (edges: backfill de cor, write-back) e o reenvio idêntico (jsonb é igualdade semântica). `total` fica fora de propósito: o `confirmar_recibo` grava o total do ERP.
- **Pendente é por vendedor+titular.** O pedido de outro vendedor para o mesmo cliente é pedido legítimo dele.
- **`aberta` sem despacho não prende** (nunca foi ao Omie); `aberta` com despacho (ex.: recusa definitiva fechada como `recusado`) prende até o resolver provar o sem efeito, que é imediato nesse caso (B6 P2-1).

## Provas

- `db/test-recibo-b8.sh`: setup do B6 (B1a→B6 reais), o B8 por cima, **34 asserts**. Verde em `LC_ALL=C` e em `HARNESS_LOCALE=pt_BR.UTF-8`. `--falsificar` nos dois: controle verde na mesma invocação e **15/15** sabotagens vermelhas no assert declarado (P1–P9 pendente, P9 = OS despachada não prende, I1–I10 itens, B0–B7 migration, S1–S3 P3).
- Regressões PG17: `test-recibo-b1a/b1b/b1c/b1d/b4a/b4b/b5/b6` e `test-pedido-recibo-conta` exit 0.
- Vitest: o simulador do `envio-por-recibo.test.ts` ganhou a linha de `sales_orders` existente, o gatilho emulado e o `pendente_anterior`, com 11 cenários B8 (incluindo o pendente misto: uma conta no Omie e outra sem efeito). Também `checkout-envelope.conflito-recibo.test.ts` (regra + fiação no hook). Sabotagem do front, uma camada por vez, com controle verde: **13/13** vermelhas (adiar o carrinho, gravar no reenvio, aviso com travada, envelope restaurado no legado, notas antes do preparo, entre outras).

## Revisão adversarial (Caminho B: Fable; cota do Codex só reabre em 10/12)

Corrigidos nesta PR:
- o aviso cita o PV que estava no Omie mesmo quando outra conta travou;
- o pendente vale só para PV, porque a edge não resolve OS e uma OS despachada prendia o cliente para sempre;
- o envelope é restaurado quando o servidor devolve `legado`;
- o UPDATE da linha inteira (notas, endereço, prazo) é adiado para depois do preparo, e não só `items/subtotal/total`.

Abertos, levados ao founder (não bloqueiam o fecho do P1/P2 no caminho comum):
- **Pedido anterior parcial com envelope perdido:** oben `confirmada` e colacor `aberta` sem despacho. O `B8_PENDENTE` não olha conta terminal em rascunho aberto. Com a chave nova, a oben sai de novo. Correção candidata: readotar a `chave_comando` do rascunho aberto.
- **Durabilidade do "parar 1x":** se a aba fecha depois que o resolver confirmou tudo, o próximo clique abre o pedido novo sem aviso. Corrigir exige ciência gravada no servidor.
- **Corrida** entre o abrir e o `registrar_despacho` de outra aba (janela de ms; o gatilho de itens ainda protege o cupom).
- P3: o ramo "aberta com despacho" provavelmente é morto; o I7 prova um stub DEFINER, não o escritor real; depois de uma recusa pelo recibo, o carrinho B vira `reuse` e pula a trava de preço nos cliques seguintes.

## Fica registrado (não feito aqui)

- **Reserva presa 240 min após a recusa definitiva** (`20261206200000_…b1b…sql:407-414`): encurtar o TTL ao fechar `recusado` mexe no `registrar_despacho`/`concluir_despacho` e no ATP. Fica para a fatia que medir reserva em uso real.
- **`B5_VALOR_ZERO` vale também para a OS** (`confirmar_recibo_na_versao` delega ao `confirmar_recibo`, `20261204141359:389`). Se o ERP tiver 0 real numa OS com recibo > 0, a OS fica `despachada` para sempre e a edge não resolve OS. É fail-closed: nunca confirma em falso, e o cupom fica travado. Confirmado por leitura; sem prova PG17 da OS aqui.
- **OS com despacho como pendente anterior:** a edge `resolver_recibo` não fala com o Omie de serviços. O `pendente_anterior` de uma OS recusa com o motivo da edge, e o vendedor confere no Omie. É o mesmo limite do B5.

## Desfecho do deploy

- **Migration aplicada em 2026-12-09** via `bun run db:aplicar` (ensaio com ROLLBACK verde antes). Tentativa **#1851** virou recibo, sha256 `1b796d06…eb06267`, commit `74ba80072`. 2ª testemunha por `psql-ro`:
  - `B8_PENDENTE` presente;
  - `search_path` `public, pg_temp` no abrir e no `atp_confirmar_pv`;
  - gatilho ligado e com `current_user`;
  - função do gatilho sem EXECUTE para authenticated/anon;
  - abrir sem anon;
  - 0 grants `sandbox_exec`.
- Sensor `db/sensor-recibo-por-conta.sql`: `SEM_DADO_DE_USO` (0 rascunhos). O recibo continua ligado e sem uso.
- CI: o gatilho em `sales_orders` puxava o B8 para a cadeia do corpo vivo (whatsapp-funil/proposta, melhorias-rpcs) sem o recibo B1a→B6. Entrou no `CV_FORA`, com o mesmo precedente do B1a.
- Publish do front: no ar em 2026-12-09 (monitor `--pr 4572` exit 0, ar `d45a5e33`).
- Os 3 achados abertos da revisão vão para o **B9** (decisão do founder, 2026-12-09).
