# Recibo por conta: B10 do 2.2 (pedido confirmado e não visto não duplica o PV)

> O recibo está **ligado** em produção e **sem uso** (`db/sensor-recibo-por-conta.sql` → `SEM_DADO_DE_USO`, 0 rascunhos
> em 2026-12-09).
> Entregáveis:
> - migration `20261209180000_recibo_b10_visto_sem_segundo_pv.sql`;
> - front `orderSubmission/recibo/{rpc,fluxo}.ts`, `submitOrder.ts`, `useUnifiedOrder.ts`;
> - prova `db/test-recibo-b10.sh`.
>
> Sem edge.

## O que fecha

| Achado | Fecho |
|---|---|
| **Classe P1, o residual do B9** (A9 de `db/test-recibo-b9.sh`). A resposta da edge se perde, a releitura vê `despachada` e a tela mostra "pendente ERP". Segundos depois a edge confirma (recibo `confirmada`, rascunho `encerrado`). O vendedor limpa, troca ou descarta o envelope e refaz: com a chave nova, o `B8_PENDENTE` não vê nada e o `B9_ANTERIOR` não casa. Saía um 2º PV sem aviso. | **Front:** `concluirContaPorRecibo` junta as contas `confirmada`/`divergente` em `recibosParaVisto` e o hook grava o visto **depois** de mostrar o resultado (2s após o modal e o aviso; revisão A1) (`recibo_visto`: só o vendedor dono, idempotente, `pedido_recibo_ciencia.visto_em/visto_por`). A conta que fica `pendente` não grava. **Servidor (`B10_NAO_VISTO`):** o `B9_ANTERIOR` passa a incluir a tentativa PV terminal sem visto e sem ciência de pedido encerrado há menos de 24h. É o mesmo aviso e a mesma ciência do B9. |
| P3 **Aviso incompleto** | `B10_AVISO_COMPLETO`: o aviso cita todas as tentativas PV no Omie dos rascunhos candidatos. Exemplo: oben confirmada e vista + colacor que foi pendente; antes só a colacor aparecia. A ciência de outro envelope não é reescrita (`ON CONFLICT … WHERE ciente_em IS NULL`). Sem isso, o aviso violaria `ciente_chave = avisado_chave` (A2). |
| P3 **Ciência assimétrica** | A recusa com `anterior: 'no_erp'` (`ja_enviado_diverge`, `contas_mudaram` com PV) leva o passo `recibo_anterior_no_omie`. O hook o mostra no toast fixo do B9, tanto no erro quanto no sucesso parcial. Sem gravar `pendente_em` (seria mexer no `preparar_envio`): o envelope novo depois da recusa já cai no `B10_NAO_VISTO`, porque a recusa não grava visto. |
| P3 **Ramo sem prova** (toast fixo) | `aviso-anterior-no-omie.test.ts`: helper + fiação no hook, com sabotagem. |
| P3 **Reserva presa 240 min após `recusado`** | `B10_TTL_RECUSADO` no `concluir_despacho`: a recusa definitiva devolve a reserva à janela comum de 30 min (o default do `reservar_estoque`). Só quando nenhum despacho do pedido segue em voo ou criou documento, e só encurta. Locks na ordem global, como o `registrar_despacho`. |
| P3 **`B5_VALOR_ZERO` na OS** | **Decidido não mudar.** Um 0 lido do ERP para recibo > 0 é indistinguível de leitura quebrada, mesmo com as linhas do ERP a 0 (ausente ≠ zero). A OS fica `despachada` com o `erp_id`: o cupom não sai, nunca confirma em falso, e ela **não prende** pedido novo (B8/B9/B10 são só PV). A leitura seguinte com o valor real confirma. Provado em Z1–Z3. |
| P3 **Corrida claim × items** (PLAUSÍVEL → confirmada) | O `CONFIRMAR_RECIBO_PEDIDO_ALTERADO` **não** cobre a janela. Ele compara com a versão lida no `iniciar_leitura`, que vem depois do `IncluirPedido`. A prova R0 executa a corrida sem o B10: confirmada com o carrinho errado. `B10_CLAIM` no gatilho barra quando há claim recente (10 min) sobre tentativa `aberta` nascida antes dele. A tentativa preparada depois do claim não é presa (C3). |

## Decisões

- **Janela de 24h, com âncora em `pedido_rascunho.encerrado_em`.** O `recibo_encerrar_rascunho` o grava no instante em que a última conta virou terminal. O rascunho aberto já é o achado 1 do B9, sem janela. Por bundle:
  - **B10:** grava o visto, e o pedido seguinte ao mesmo cliente não para.
  - **B9** (no ar até o SW trocar): não grava o visto. O pedido seguinte ao mesmo cliente nas 24h para uma vez com o PV, e o 2º clique manda a ciência (o clique a mais que o founder aceitou).
  - **B8 ou anterior:** não entende `anterior_no_omie` e mostra erro genérico fail-closed até atualizar, no máximo 24h por cliente. Nunca há 2º PV.
- **O visto só vale para tentativa terminal.** O de uma `despachada` devolve `false` e não grava nada (V5c). O visto é do vendedor dono (V5). O 2º visto não reescreve a hora (V4).
- **O visto não tira o pedido pela metade nem o `pendente_em`** (N1). As regras do B9 seguem como estão: o visto fecha só o caso novo.
- **A falha do visto não muda o envio.** O custo é o clique a mais, nunca um 2º PV.

## Provas

- `db/test-recibo-b10.sh`: setup do B9 (B1a→B6 reais), o B8 e o B9 **reais** por cima e o B10 sabotável. O B0 confere que o md5 das 5 funções da base é o lido na prod por `psql-ro` em 2026-12-09:
  - `abrir` `730977ab…`;
  - `concluir_despacho` `4fcd6f42…`;
  - gatilho `fe402c07…`;
  - `registrar_despacho` `c204bc2e…`;
  - `confirmar_recibo` `aeb3c0d7…`.

  São **43 asserts**: R0–R1 (antes do B10), B1–B8, V1–V8, A1–A2, T1–T6, C1–C3, Z1–Z3, N1–N2. `--falsificar` em `LC_ALL=C` e em `HARNESS_LOCALE=pt_BR.UTF-8`, com controle verde na mesma invocação e 21 sabotagens vermelhas no assert declarado.
- Front: vitest `envio-por-recibo.test.ts` (bloco B10: visto em confirmada/divergente, nenhum visto no pendente, falha do visto, aviso do não visto + ciência, passo do aviso fixo na recusa) e `aviso-anterior-no-omie.test.ts`. A sabotagem foi feita uma camada por vez, com controle verde: **13/13** vermelhas no teste declarado (script em `side-session-notes/…/2.2-B10-falsificar-front.sh`).

## Revisão adversarial (Caminho B, Fable — cota Codex fechada até 10/12)

Veredito: pode deployar. Achados e destino:

- **A1 (corrigido):** o visto era gravado pelo serviço antes da tela mostrar a conta. Se a aba fechasse nesse meio, ficava "visto" sem o vendedor ter visto. Agora o hook grava 2s depois do modal/aviso (`gravarVistosDepoisDeMostrar`); falha do visto não quebra a tela e só deixa o aviso do B10 voltar (fail-safe).
- **A2 (corrigido):** encurtar a reserva após `recusado` ignorava um despacho anterior `erro_transporte` do mesmo pedido (o PV pode ter nascido tarde) → risco de vender o mesmo estoque duas vezes. O `NOT EXISTS` do `B10_TTL_RECUSADO` inclui `erro_transporte` de tentativa ainda não `sem_efeito`; assert T6 + sabotagem `ttl_ignora_transporte`.
- **A3 (corrigido):** o `toast.dismiss` do sucesso apagava o aviso fixo recém-mostrado (mesmo id). O dismiss agora só roda quando não há aviso.
- **A4 (aceito, documentado):** o `B10_CLAIM` pode barrar por até 10 min uma troca de items legítima num reenvio com a mesma marca. É o lado seguro (erro explícito 23514, a janela expira sozinha).
- **A5 (aceito, a medir):** bundle B8 ou anterior (SW sem atualizar) recebe o aviso do `B10_NAO_VISTO` sem ter como gravar o visto, então vê o aviso mais vezes em 24h. É ruído, não PV duplicado; some com a adoção do bundle novo.
- **A6:** residuais por desenho (janela de 24h, visto não grava na conta `pendente`).


## Deploy

- **Migration (2026-12-09, OK do founder):** `db:aplicar --ensaio` rc=0 (rollback) → `db:aplicar` rc=0, tentativa **#1855**, sha256 `28cad061…`. 2ª testemunha via psql-ro, rc=0: marcas `B10_NAO_VISTO`/`B10_AVISO_COMPLETO`/`B10_TTL_RECUSADO` (com o A2)/`B10_CLAIM` no ar; `recibo_visto` SECURITY DEFINER, executável por authenticated e fechada ao anon; `concluir_despacho` fechada ao authenticated; colunas `visto_em`/`visto_por` + CHECK presentes.
- **Publish:** pendente (OK separado do founder). Até lá o bundle antigo não grava o visto e recebe o aviso do `B10_NAO_VISTO` (fail-safe).
