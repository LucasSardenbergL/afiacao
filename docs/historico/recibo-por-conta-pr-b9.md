# Recibo por conta: B9 do 2.2 (os 3 achados que a revisão do B8 deixou abertos)

> O recibo está **ligado** em produção e **sem uso** (`db/sensor-recibo-por-conta.sql` → `SEM_DADO_DE_USO`, 0 rascunhos
> em 2026-12-09).
> Entregáveis:
> - migration `20261209120000_recibo_b9_pedido_anterior_ciencia.sql`;
> - front `orderSubmission/recibo/{rpc,fluxo}.ts`;
> - prova `db/test-recibo-b9.sh`.
>
> Sem edge.

## O que fecha

| Achado | Fecho |
|---|---|
| **1 (P1) Pedido anterior pela metade com o envelope perdido.** Oben `confirmada` e colacor `aberta` sem despacho no mesmo rascunho. Com a chave nova, o `B8_PENDENTE` não via nada e a oben saía de novo (2º PV). | **`B9_ANTERIOR`** em `abrir_ou_retomar_rascunho`: o envelope novo de um vendedor+titular com rascunho **aberto** que tem conta no Omie (`confirmada`/`divergente`) recebe `indeterminado/anterior_no_omie`. A resposta traz o que está no Omie (conta, PV) e o que ficou faltando. O vendedor vê: "O pedido anterior deste cliente já estava no Omie: Oben (PV X). Ele ficou pela metade: Colacor não foi. Nada foi enviado agora. Confira no Omie; se este é OUTRO pedido, envie de novo." |
| **2 Durabilidade do "parar 1x".** A parada do B8 vivia só na aba. Se ela fechava depois que o resolver confirmou tudo, o clique seguinte abria o pedido novo sem o aviso. | A tentativa que o servidor devolveu como `pendente_anterior` fica registrada em `pedido_recibo_ciencia.pendente_em`. Quando ela se resolve no Omie, entra no mesmo `anterior_no_omie`, em **qualquer** envelope. O front, depois de conferir os pendentes, sempre repete a abertura, e quem decide é o servidor. |
| **3 (P2) Corrida** entre o `abrir` (chave nova) e o `registrar_despacho` de outra aba. | **Sem mudança de código** (decisão abaixo). |
| P3: ramo "aberta com despacho" do `B8_PENDENTE` | **Removido.** É inalcançável: o `registrar_despacho` vira `despachada` na mesma transação em que grava o despacho, e a guarda `RECIBO_TRANSICAO` não deixa voltar a `aberta`. A prova executa as duas pontas (D1, D2). |
| P3: o I7 do B8 provava um stub DEFINER | Os escritores reais de `sales_orders.items` na prod (`aplicar_edicao_pedido_omie`, `reconciliar_pedidos_omie`, lidos por `psql-ro`) são **INVOKER** e só a `service_role` os executa. O I6 do B8 já prova que a `service_role` passa. A postcondição do B9 passa a conferir a premissa: os dois existem, nenhum é DEFINER e nenhum é executável pelo app (B6–B8 da prova). |
| P3: depois de uma recusa pelo recibo, o carrinho B vira `reuse` e pula a trava de preço | **Sem mudança.** O fingerprint inclui `unit_price`: o `reuse` reenvia exatamente os preços que a trava aprovou no clique anterior (no `new` ou no conflito do B8). É o mesmo caminho do `new → recusa → reuse` que existe desde o #4413, com o congelamento de propósito do P0-5. Rodar a trava no `reuse` travaria o reenvio de uma tentativa despachada, que tem de sair idêntica. |

## Decisões

- **UX (founder, 2026-12-09): "parar 1x" durável.** A ciência é **por envelope**. O aviso grava a chave do envelope que o viu (`avisado_chave`), e a volta da **mesma** chave (o 2º clique) é a ciência (`ciente_chave`). Outro envelope vê o aviso de novo, e só a chave do **último** aviso vale (A5/A6). Funciona com o bundle antigo, que só repete a chamada (o aviso aparece como "decisão indeterminado", e o 2º clique segue).
- **O pedido anterior completo, cujo sucesso o vendedor viu, não para** (P7b do B8 mantido, A9). O B9 para só no que o vendedor provavelmente não viu: o pedido pela metade e o desfecho que chegou fora da aba.
- **Só PV**, como o `B8_PENDENTE`.
- **`pedido_recibo_ciencia`**: RLS ligada e sem policy. Só a função DEFINER escreve. A `service_role` só lê (sensor). O `sandbox_exec*` não toca, porque o default ACL da prod dá ALL a ele em tabela nova e a migration revoga.
- **Achado 3, por que não muda código.** O `registrar_despacho` não pega o advisory do vendedor+titular de propósito ("o despacho segue livre enquanto uma confirmação espera o ATP"). Pegar o advisory ali só **ordenaria** as duas transações: um rascunho criado um instante antes do despacho continua válido e envia depois. Fechar a corrida exigiria que o despacho recusasse com outra tentativa do mesmo vendedor+titular em voo. Isso recusa pedidos simultâneos legítimos e exige mudar a edge. O cenário pede dois envelopes do mesmo vendedor para o mesmo cliente enviados no mesmo instante. Com a aba 1 viva, o vendedor vê o desfecho dela, e é o mesmo caso aceito de "outro envelope = outro pedido". O gatilho `sales_orders_itens_respeitam_recibo` segue protegendo o cupom.

## Provas

- `db/test-recibo-b9.sh`: setup do B8 (B1a→B6 reais), o **B8 real** por cima (B0: md5 do `abrir` = `2bf5f083…`, o lido na prod por `psql-ro`) e o B9 sabotável. **31 asserts**: B0–B8 migration, A0–A9 achado 1, C1–C4b achado 2, D1–D3 P3, R1–R3 acesso à ciência. `--falsificar` com controle verde na mesma invocação e 15 sabotagens vermelhas no assert declarado, em `LC_ALL=C` e em `HARNESS_LOCALE=pt_BR.UTF-8`.
- Regressões PG17: `test-recibo-b1a/b1b/b1c/b1d/b4a/b4b/b5/b6/b8`, `test-pedido-recibo-conta`, e as do corpo vivo que o B8 tocou (`whatsapp-funil`, `whatsapp-proposta`, `melhorias-rpcs`).
- Vitest `envio-por-recibo.test.ts`: o simulador emula o `B9_ANTERIOR` (ciência por chave). Os cenários cobrem o achado 2 em outro envelope, o achado 1 com o que faltou e o aviso que não vale para outro envelope. O teste do B8 "estava no Omie" agora também prova o 2º clique. Sabotagem do front, uma camada por vez, com controle verde: **4/4** vermelhas (sem repetir a abertura, rpc cega ao `anterior_no_omie`, aviso sem o que faltou, aviso sem o PV).

## Fica registrado (não feito aqui)

- **Desfecho que chegou fora da aba SEM passar por `pendente_anterior`.** A aba fecha no meio do envio, e a edge confirma sozinha em segundos. Se o vendedor abre o envelope novo **depois** da confirmação, nada para (é o P7b). Fechar isso exige que o front grave "vi o sucesso" no servidor depois do envio, e que o `B9_ANTERIOR` passe a olhar toda tentativa terminal sem esse visto. É um passo de UX (para mais vezes com o bundle antigo) e fica para quando houver uso medido.
