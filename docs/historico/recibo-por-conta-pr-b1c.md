# Recibo por conta: PR-B1c do 2.2 (saídas terminais, chave cancelada no ATP, recomposição, avisos)

> É a última fatia de servidor antes do B4. A flag `private.recibo_por_conta_habilitado()` **continua desligada**, e
> o gate do front (`RECIBO_POR_CONTA_NO_FRONT`) também.
> Entregáveis: migration `20261206230000_recibo_b1c_saidas_terminais_recomposicao.sql`, edge `omie-vendas-sync`
> v1.75 e a prova `db/test-recibo-b1c.sh`.

## O que fecha (os critérios do B4 em `recibo-por-conta-pr-b1b.md` §"Fica para o B1c")

| Pendência | Fecho |
|---|---|
| `cancelado_no_erp` sem transição: o recibo ficava `despachada` para sempre | Virou **estado terminal** de `pedido_recibo_conta`. Ele só nasce sobre o FATO: precisa de uma linha em `pedido_recibo_cancelamento` com a mesma chave e o mesmo PID, e o guarda `B1C_CANCELADO` recusa qualquer outro writer, inclusive a service_role direta. Quem escreve: `registrar_cancelamento_observado`, no mesmo lock em que grava o fato, e `resolver_recibo`, quando acha o fato sem a transição. O terminal ocupa a conta, porque a chave é fixa por pedido: o caminho é um pedido novo. `confirmar_recibo` recusa com a própria marca, antes de olhar a leitura. |
| O rascunho ficava `aberto`, e portanto adotável pelo próximo `abrir_ou_retomar_rascunho`, quando uma conta era divergente ou cancelada | `private.recibo_encerrar_rascunho` é o texto único chamado por confirmar, registrar e resolver. O rascunho sai de `aberto` quando **toda** conta pretendida tem uma tentativa terminal que ocupa (confirmada, divergente ou cancelada). Fica `encerrado` se há documento vivo e `descartado` se tudo foi cancelado. Uma conta que ainda pode avançar mantém o rascunho aberto. |
| Divergente: a edição pelo app ficava barrada para sempre (`edicao_omie_respeita_recibo`) | A divergente deixou de barrar a posse da edição. Ela é terminal: nenhum writer do recibo mexe mais no PV, e a edição é a correção. A cancelada continua barrada, com a marca própria `EDICAO_RECIBO_CANCELADO`. |
| `atp_confirmar_pv` não lia `pedido_recibo_cancelamento` (P1-3 r1 e P1-b da revisão do B1a) | `B1C_CANCELAMENTO`: a chave `PV_<pedido>` vista cancelada recusa com `ATP_CONFIRMAR_PV_CHAVE_CANCELADA` (23514), também na aba **legada**, que não passa pelo `confirmar_recibo`. Antes de conferir, a função toma `KEY SHARE` nas tentativas da chave, depois dos advisories do ATP, na ordem global. Isso serializa a conferência com o registro do fato em voo. Só existe fato para chave com recibo, então o legado puro não muda. |
| Todas as reservas expiradas viravam só pendência (`todas_expiradas`) | `B1C_RECOMPOE`: sem reserva viva sob o lock e com o PV do Omie legível, a função reserva o que o **PV** compromete (a prova é o PV, não o carrinho). A reserva vai para o checkout da expirada mais recente, que entra no prefixo de locks. O carimbo a firma e a medição a confere com o tipo `recomposta`. Se a recomposição falha (por exemplo, no índice único do checkout), só ela é desfeita, e volta a ser `todas_expiradas` com o erro. Sem PV legível (envio normal), nada muda em relação ao B1b. `confirmar_recibo` põe o checkout da recomposição no pré-lock (`B1C_PRELOCK`) para pegar o checkout antes do SKU. |
| `aviso_previsao` no recibo | A edge devolve `aviso_previsao` quando o PV que **já existia** (duplicidade) tem outra previsão de entrega. Usa a mesma régua do legado (`compararPrevisaoEntregaPv`). O PV recém-criado não avisa, e a recuperação também não, porque não tem a data do envio. |
| Parcela efetiva × `condicoes` | `conferirParcelaRecibo` compara a parcela do PV validado (`cabecalho.codigo_parcela`) com a do recibo. `null`/`""` no recibo equivale a `999`, o padrão do envio. Chave ausente ou valor ilegível fica "não conferível", nunca igual nem divergente. O resultado só **avisa** (`aviso_parcela`), porque a revisão de crédito pode trocar a parcela de propósito e o veredito do recibo é sobre linhas e total. A conferência vai em `prova.parcela`. |
| Front: `cancelado_no_erp` sem fonte legível (fora do B3) | `estado.ts` lê o estado e mostra a situação `cancelada` ("faça um pedido novo"), que nunca conta como enviada. O comprovante escreve "CANCELADO no Omie". A trava do cupom já recusava tudo que não é `confirmada`. Tudo atrás do gate desligado. |

## Decisões

- **A chave cancelada recusa no ATP, mesmo com o PV existindo.** O "firma sempre" do B1b é sobre cobertura de
  estoque. Aqui o documento da chave está cancelado: gravar `enviado` seria fabricar venda viva. Se uma aba legada
  criou outro PV com a chave liberada, ele existe no Omie sem vínculo local. Erro visível > vínculo falso.
- **Avisos não mudam o veredito.** A parcela e a previsão são informação ao vendedor (eram P1 de aviso na revisão do
  B1a). Mudar o veredito exigiria congelar a data no recibo, que hoje não congela, e decidir a revisão de crédito.
- **Divergente/cancelada não desfazem a confirmada.** Um PV confirmado e cancelado depois no Omie continua
  `confirmada` no recibo, que registra o instante da confirmação. O cancelamento posterior é do sync de status.

## Prova

- PG17 `db/test-recibo-b1c.sh`: 34 asserts sobre o B1b REAL (pré-voo por md5 das 6 funções da prod, igual ao do repo).
  Os negativos casam SQLSTATE + marca. Há corridas reais: o registro do cancelamento em voo × a confirmação legada
  (A3), o advisory do checkout × a recomposição (R7) e o checkout→SKU × `confirmar_recibo` sem deadlock (R8).
- `--falsificar`: 22 sabotagens, uma camada por vez, todas vermelhas no assert declarado em `C` **e** `pt_BR.UTF-8`, com controle verde na mesma invocação. Na 1ª corrida, uma sabotagem abortou em vez de ficar vermelha: ela apagava a única ocorrência de `'descartado'`, que a postcondição exige como marca. Foi reescrita para trocar a condição.
- Regressão: `db/test-recibo-b1b.sh` 29/29 e `db/test-recibo-b1a.sh` 44/44.
- Deno: `recibo-pv_test.ts` 37 testes; 5 sabotagens da edge vermelhas com controle verde. A 6ª
  (`ausente_vira_999`) ficou **verde**: a camada `hasOwnProperty` era redundante (`undefined` já é ilegível) e saiu.

## Revisão independente (Caminho B; Codex sem cota até 10/12)

O revisor recebeu o código sem a minha conclusão e provou cenários num PG17 próprio. **Nenhum P0.** Corrigido no PR,
cada item com assert e sabotagem:
- **P1-1:** a recomposição firmava reserva para PV **cancelado**, porque a exclusão legada vincula PV cancelado. Agora
  ela exige o PV vivo (marca `N` explícita e etapa ≠ 80); marca ilegível não recompõe (R9). Vale também para o legado
  já no apply, com a flag desligada: é correção do ATP, como o ajuste do B1b. Está registrado no cabeçalho.
- **P1-2:** o `preparar_envio` mandava "enviar" sobre a tentativa cancelada, e o despacho morria em
  `REGISTRAR_DESPACHO_TERMINAL`. Agora ele decide `ja_cancelado`, e o front recusa com "faça um pedido novo" (P1).
- **P2-1:** recomposição dupla depois que a firmada foi liberada ou consumida. Agora é uma vez por pedido (R10).
- **P2-6:** os helpers só têm EXECUTE do dono, então a postcondição exige o mesmo dono das funções que os chamam.
  Na prod todas são do `postgres`.

Aceitos (P2, documentados):
- O checkout da recomposição compartilhado com outro carrinho superestima o `disponivel`. Perde recall, não fabrica.
- Divergente/confirmada cancelada depois deixa o rascunho `encerrado`.
- `resolver` com fato de outro PID devolve `cancelado_no_erp` com estado `despachada` (como no B1a; hoje sem chamador).
- Parcela string `"1"` × `"001"` gera aviso falso. É só aviso.
- Se o Omie reusar a chave de um PV cancelado, a recusa do ATP derruba o vínculo do PV novo, e o erro aparece.

## Deploy (depois do merge)

1. Migration via `db:aplicar` com recibo, e validação por psql-ro.
2. Edge `omie-vendas-sync` v1.75, decidida pelo `pendencias:deploy`. A edge **não** depende da migration (os avisos
   são só da edge), e a migration não depende da edge.
3. Publish: nada muda com o gate desligado. Ele vai junto com o B4.

**Feito em 2026-12-07** (PR #4535, merge `dd1b1e95`):
- **Migration:** `db:aplicar` gerou o **recibo #1810**, com sha256 `359fe6de…a6b9`. Antes de aplicar:
  - o pré-voo por psql-ro achou os 7 md5 da prod iguais aos do repo, 0 recibos e 0 cancelamentos;
  - o `--ensaio` rodou inteiro e fez ROLLBACK.
- **2ª testemunha (psql-ro, outra conexão):**
  - as 9 funções têm a marca B1C, são SECURITY DEFINER e pertencem ao `postgres`;
  - anon está fechado em todas, `authenticated` só no `preparar_envio`, e os helpers só têm EXECUTE do dono;
  - os 2 CHECKs estão no ar.
- **Edge `omie-vendas-sync` v1.75:** pacote `a8c3524df13b`, com a pré-condição de banco 🟢 e `origin/main@f0a11971c`.
  - Foi enviado pelo `send_message` às 09:31:45Z.
  - O agente conferiu 54/54 hashes e deployou (`source_sha256 f9e8ccae…f711`). Custo: 1,1 crédito. Resposta: "No files were edited."
  - A `disparar-pedidos-aprovados` (P2 não declarado) ficou fora da leva, de propósito.
  - `lovable-sensor-edicao.ts`, 5,4 min depois do envio: **SEM_EDICAO** (0 commits do bot).
  - O CONFERE do `pendencias:deploy` fica com o cron da sonda (`37 */2`), sem sonda humana.

## Fica para o B4

- O texto genérico da edge para recibo `cancelado_no_erp` no `conferirReciboParaEnvio` ("recibo cancelado_no_erp não
  despacha") está em `_shared/recibo-conta.ts`, compartilhado com outras edges. Fica, porque o front já mostra a
  mensagem certa pelo recibo relido.
- A reimpressão de um PV divergente corrigido pela edição continua travada (a trava lê o recibo de maior `seq`).
- A recomposição não cobre o caso em que o cron expira a reserva **entre** a 1ª leitura e o lock (B1b R13). Ele segue
  como `todas_expiradas`, porque o checkout não foi travado.
