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

- **UX (founder, 2026-12-09): "parar 1x" durável.** A ciência é **por envelope e explícita**. O aviso grava a chave do envelope que o viu (`avisado_chave`). A ciência vem só pela RPC `ciente_do_anterior`, que o front novo manda no clique seguinte **da aba que mostrou o aviso** (memória da aba, de propósito fora do disco). Ela tira só o que foi avisado a esse envelope (`ciente_chave`), e só a chave do **último** aviso vale (A5/A6). O `abrir` nunca infere a ciência da repetição da chamada (revisão Fable, abaixo). Aba nova, recarga, resposta perdida e bundle antigo veem o aviso de novo: é fail-closed, e o bundle antigo para até atualizar.
- **O pedido anterior completo, cujo sucesso o vendedor viu, não para** (P7b do B8 mantido, A9). O B9 para só no que o vendedor provavelmente não viu: o pedido pela metade e o desfecho que chegou fora da aba.
- **Só PV**, como o `B8_PENDENTE`.
- **`pedido_recibo_ciencia`**: RLS ligada e sem policy. Só a função DEFINER escreve. A `service_role` só lê (sensor). O `sandbox_exec*` não toca, porque o default ACL da prod dá ALL a ele em tabela nova e a migration revoga.
- **Achado 3, por que não muda código.** O `registrar_despacho` não pega o advisory do vendedor+titular de propósito ("o despacho segue livre enquanto uma confirmação espera o ATP"). Pegar o advisory ali só **ordenaria** as duas transações: um rascunho criado um instante antes do despacho continua válido e envia depois. Fechar a corrida exigiria que o despacho recusasse com outra tentativa do mesmo vendedor+titular em voo. Isso recusa pedidos simultâneos legítimos e exige mudar a edge. O cenário pede dois envelopes do mesmo vendedor para o mesmo cliente enviados no mesmo instante. Com a aba 1 viva, o vendedor vê o desfecho dela, e é o mesmo caso aceito de "outro envelope = outro pedido". O gatilho `sales_orders_itens_respeitam_recibo` segue protegendo o cupom.

## Revisão adversarial (Caminho B: Fable; cota do Codex só reabre em 10/12)

Corrigido nesta PR:
- **P1-a:** a 1ª versão inferia a ciência da repetição da chamada com a mesma chave. O bundle B8 (no ar) mostra "decisão indeterminado" sem o PV, e o 2º clique, a reação natural a um erro genérico, passava: 2º PV. Virou ciência explícita.
- **P2-a:** pela mesma raiz, a resposta do aviso perdida no transporte virava ciência. Agora o aviso não mostrado não fica na memória da aba, e o aviso volta.
- **P2-b:** o `ON CONFLICT` do `pendente_anterior` não executava na prova. Entrou o C1b (2º clique com a tentativa ainda despachada).
- **P3:**
  - dono×RLS da tabela na postcondição (B10);
  - anterior divergente (A11);
  - conjunto heterogêneo de avisos (A10);
  - negativos da ciência (N1–N3).

Fica como está:
- **Pingue-pongue entre duas abas** (K2 avisa, K3 avisa, K2 volta). Só há laço com alternância estrita: um 2º clique seguido na mesma aba sai.
- **Aviso espúrio uma vez.** A aba 1 com envio em voo e a aba 2 abrindo pedido novo do mesmo cliente marcam `pendente_em`. Depois que a aba 1 mostra o sucesso, o próximo envelope novo ainda para uma vez. Custa um clique.
- **Sem cenário de OS na prova** (só PV é decisão fixa, herdada do B8). O vitest reimplementa o servidor no simulador: prova a leitura do front, não o contrato SQL (o contrato é a prova PG17).

## Ordem do deploy

**Publish do front ANTES da migration.** O front novo contra o servidor B8 é inofensivo: o `anterior_no_omie` nunca vem, e a `ciente_do_anterior` nunca é chamada. A migration com o bundle B8 ainda aberto deixa a aba antiga parada naquele cliente até atualizar. É fail-closed, sem 2º PV.

## Provas

- `db/test-recibo-b9.sh`: setup do B8 (B1a→B6 reais), o **B8 real** por cima (B0: md5 do `abrir` = `2bf5f083…`, o lido na prod por `psql-ro`) e o B9 sabotável. **41 asserts**: B0–B10 migration, A0–A11 achado 1, N1–N3 ciência, C1–C4b achado 2, D1–D3 P3, R1–R3 acesso à ciência. `--falsificar` com controle verde na mesma invocação e 19 sabotagens vermelhas no assert declarado, em `LC_ALL=C` e em `HARNESS_LOCALE=pt_BR.UTF-8`.
- Regressões PG17: `test-recibo-b1a/b1b/b1c/b1d/b4a/b4b/b5/b6/b8`, `test-pedido-recibo-conta`, e as do corpo vivo que o B8 tocou (`whatsapp-funil`, `whatsapp-proposta`, `melhorias-rpcs`).
- Vitest `envio-por-recibo.test.ts`: o simulador emula o `B9_ANTERIOR` (ciência por chave). Os cenários cobrem o achado 2 em outro envelope, o achado 1 com o que faltou e o aviso que não vale para outro envelope. O teste do B8 "estava no Omie" agora também prova o 2º clique. Sabotagem do front, uma camada por vez, com controle verde: **7/7** vermelhas (ciência sem a memória da aba, memória nunca marcada, falha da ciência ignorada, sem repetir a abertura, rpc cega ao `anterior_no_omie`, aviso sem o que faltou, aviso sem o PV).

## Fica registrado (não feito aqui)

- **Desfecho que chegou fora da aba SEM passar por `pendente_anterior`.** A aba fecha no meio do envio, e a edge confirma sozinha em segundos. Se o vendedor abre o envelope novo **depois** da confirmação, nada para (é o P7b). Fechar isso exige que o front grave "vi o sucesso" no servidor depois do envio, e que o `B9_ANTERIOR` passe a olhar toda tentativa terminal sem esse visto. É um passo de UX (para mais vezes com o bundle antigo) e fica para quando houver uso medido.

## Desfecho (2026-12-09)

- **PR #4573** mergeado (squash `388fd37f`).
- **Revisão final:** Fable em 2 passadas, que substituíram o Codex por decisão do founder. A 1ª deu "NÃO DEPLOYAR": a postcondição `ESCRITOR` abortaria na prod por causa do overload DEFINER de 9 args de `aplicar_edicao_pedido_omie`, executável só pela `service_role`. Corrigido, com o stub espelhando os 3 overloads. A 2ª deu "PODE DEPLOYAR" e rodou as condições contra a prod em leitura.
- **Ensaio** `db:aplicar --ensaio` na prod: exit 0, com rollback.
- **Migration** aplicada via `db:aplicar`: tentativa/recibo **#1853**, sha256 `67634e61…`. A 2ª testemunha por psql-ro confirmou:
  - o `abrir` com a marca B9_ANTERIOR;
  - `pedido_recibo_ciencia` com RLS e sem SELECT de `authenticated`;
  - `ciente_do_anterior` executável por `authenticated` e não por `anon`.
- **A ordem real foi a migration ANTES do Publish.** O vigia retém o Publish até a migration ter recibo, e na hora a prod tinha 0 linhas em `pedido_rascunho`/`pedido_recibo_conta`. O risco do bundle B8 contra o servidor B9 é um erro genérico fail-closed, nunca um 2º PV.
- **Publish do front:** no ar (`lovable-publish.sh --esperar` → `NO_AR=388fd37f`). Isso é disponibilidade, não adoção: o SW só troca quando o vendedor clica.
- **P3 que ficaram:**
  - a mensagem do ramo "travadas", que diz "envie de novo" e o reenvio para de novo;
  - o aviso extra em pedido misto PV+OS enquanto a OS processa;
  - o `sandbox_exec_fzvk…` com EXECUTE em `reconciliar_pedidos_omie`, fora do escopo do B9.
