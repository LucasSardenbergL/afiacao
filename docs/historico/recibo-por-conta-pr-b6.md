# Recibo por conta: B6 do 2.2 (os P2/P3 da revisão adversarial do B5)

> A revisão adversarial do B5 (Fable, 2026-12-08, sem Codex por falta de cota) não achou P0 nem P1. Achou dois **P2**
> de disponibilidade (o vendedor preso esperando sem motivo) e alguns **P3**. Exposição medida no início do B6
> (`db/sensor-recibo-por-conta.sql`, psql-ro): flag ligada, 0 rascunhos, 0 tentativas, 0 despachos.
> Entregáveis:
> - migration `20261208200000_recibo_b6_despacho_orfao.sql`, que troca só o `resolver_recibo`;
> - edge `omie-vendas-sync` v1.78-recibo-b6-recusa;
> - prova `db/test-recibo-b6.sh`;
> - testes Deno em `recibo-pv_test.ts` e `recibo-pv-resolver_test.ts`.
>
> O front não muda.

## O que fecha

| Achado | Fecho |
|---|---|
| **P2-1** A recusa definitiva do Omie (produto inativo, cliente bloqueado) fechava o despacho como `erro_transporte`. O `B5_EOF_RECENTE` então devolvia `aguardar_omie` por 10 min, com a mensagem falsa de "demora do Omie". | **Edge:** a dep nova `ehRecusaDefinitiva` (`ehRecusaDefinitivaOmie`, pela CLASSE `FaultDefinitivoOmie`) fecha como `recusado`, que o resolver já não segura. Só o `callOmieVendasApi` lança essa classe: fault `SOAP-ENV:Client-N` de resposta RECEBIDA, sem tentativa anterior ambígua. Timeout, rede, 5xx, `codigo_status ≠ 0`, OMIE_TRANSIENT e a escrita indeterminada seguem `erro_transporte`. A duplicidade é testada ANTES, porque "Pedido já cadastrado" também chega como Client-N. |
| **P2-2** Despacho órfão: a edge morria entre o `registrar_despacho` e o `concluir_despacho`, ou o concluir falhava e só gerava log. O resolver respondia `despacho_em_voo` **para sempre**. | **Banco:** `B6_DESPACHO_ORFAO`. O despacho aberto conta como em voo só por 10 min desde o `despachado_em`. Depois, ele entra na régua do EOF: `aguardar_omie` até `despachado_em + 20 min`, que são os 10 min de espera contados do fim mais tardio possível do HTTP (a edge vive no máximo ~400s). Só então vale `sem_efeito`, e só com EOF; a consulta inconclusiva segue `consultar`. |
| **P3-1** PV com desconto de 100% nunca confirmava: a edge descartava o total 0 sem olhar o recibo. | `leituraSemTotalZero(l, recibo.total_enviado)` mantém o 0 só com o total enviado legível e igual a 0. Total ilegível descarta (inconclusiva). É a régua do banco (`B5_VALOR_ZERO`). |
| **P3-2** A cola da edge não tinha teste: o gate do dono do `resolver_recibo` e a classificação do `consultarPorChave`. Faltava também uma sabotagem própria para o W2 (o PID como evidência de envio). | A cola saiu do `index.ts` para `acaoResolverRecibo` e `consultaPorChaveClassificada` em `recibo-pv.ts`, agora com testes Deno: outro vendedor, sem usuário, recibo sem `vendedor_id`, conta do recibo; EOF, fault do pedido, timeout, `{}`, `codigo_status ≠ 0`, HTTP e fault de outra entidade. A prova B6 ganhou a sabotagem `legado_sem_pid:W2`. |

## Só registrado (P3-3, PLAUSÍVEL, sem correção)

Uma conta retirada e resolvida como `sem_efeito` deixa a linha da `sales_orders` dela sem PID. Se ela teve despacho,
a reserva fica estendida até 240 min e só sai por expiração. Não vira dinheiro errado: o estoque fica preso por algumas
horas, sem PV. Se o sensor mostrar volume, isso vira uma fatia própria (liberar a reserva no `sem_efeito`).

## Decisões

- **Janela do órfão em 20 min, não 10.** A exclusão da OS (20261204223000) solta o órfão com 10 min. Aqui o órfão
  libera conteúdo (a conta pode sair do pedido), então ele ganha a mesma espera do `erro_transporte`, contada do fim
  mais tardio do HTTP. É precisão antes de recall: o vendedor espera até 20 min, uma vez, em vez de ficar preso para
  sempre.
- **Recusa pela classe, nunca pela mensagem.** Um `Error` comum com "Client-103" no texto (escrita ambígua,
  transitório) não é recusa. Se um transitório virasse `recusado`, o resolver soltaria a conta sem esperar o PV tardio.
- **A edge não depende da migration:** o `concluir_despacho` já aceitava `recusado` (o reenvio do rate-limit usa).

## Provas

- `db/test-recibo-b6.sh`: B1a até o B5 REAIS na base; o B6 aplica por cima. Todas as seções do B5 rodam como
  regressão: as sabotagens do B5 miram a cópia dele aplicada na base, e as do resolver miram o B6. O `--falsificar`
  roda em `LC_ALL=C` e em `pt_BR.UTF-8`, com controle verde na mesma invocação.
- A falsificação dos testes Deno sabota `recibo-pv.ts` uma camada por vez. Todas as sabotagens ficam vermelhas no
  teste declarado: recusa sempre, recusa nunca, recusa antes da duplicidade, zero sempre descartado, zero nunca
  descartado, gate sem dono, conta do corpo, erro da consulta lido como ausente.

## Revisão independente (Caminho B: Fable, 2026-12-08; o Codex estava sem cota até 10/12)

Sem P0 e sem P1 confirmado. A equivalência da cola extraída, a janela do órfão (o HTTP morre em ≤ ~140s após o
`despachado_em`, então a margem é maior que a do B5), o `leituraSemTotalZero` e a migration foram CONFERIDOS, e o
md5, o ACL e as 0 linhas de despacho foram lidos na prod.

| Achado | Desfecho |
|---|---|
| **P1 PLAUSÍVEL**: a denylist de transitório do `callOmieVendasApi` é por substring com caixa. Uma fault `Client-N` com texto transitório fora dela ("TIMEOUT", "tempo limite", "tente novamente") viraria `recusado` e liberaria sem a espera. | Fechado no caminho do recibo, sem mexer no `callOmieVendasApi` (que a edição também usa): `ehRecusaDefinitivaOmie` exige a classe E texto sem cara de transitório (`TEXTO_TRANSITORIO`, sem caixa e com acento). A sabotagem `guarda_texto_transitorio` fica vermelha. |
| P3: o órfão ouvia "aguarde 1 minuto" por 10 min | A mensagem do em-voo passou a "aguarde alguns minutos". |
| P3: o log prometia o tratamento do órfão sem dizer que ele depende da migration | O log agora cita a migration do B6. |
| P3: O1/O2/O4 não provavam a fronteira (o limite podia andar entre 11 e 21 min sem ninguém ver) | Entraram O4b (9,5 min), O8 (10,5 min) e O7 (19 min), com as sabotagens `horizonte_15`, `voo_janela_11` e `voo_janela_9`. |
| P3: o laço do `callOmieVendasApi`, que decide a classe, segue inline e sem teste; `lancaCom(…, "")` não casa a marca do ramo; a reaplicação pela marca reverteria um B7 que a mantivesse; `SET LOCAL` depende do `-1` | Só registrado. O dente desses testes está no assert de desfecho. A marca segue o padrão do repo, e o `db:aplicar` roda em transação. |

## Feito (2026-12-08)

- **Migration:** `db:aplicar` tentativa **#1836**, com recibo, depois do OK do founder. O pré-voo (md5 do B5 na prod) e o ensaio deram 🟢. A 2ª testemunha por psql-ro conferiu a marca `B6_DESPACHO_ORFAO`, SECURITY DEFINER e o ACL (anon e authenticated fechados, service_role aberto).
- **Merge:** #4557 → `b36331f90`.
- **Edge:** `omie-vendas-sync` **v1.78-recibo-b6-recusa**, pelo `send_message`. Os 54 hashes bateram com `b36331f90`, e a resposta fechou com "No files were edited.". A sonda do cron atestou a v1.78 às 20:37 UTC, com `fonte` igual ao esperado pela main (`fc243349…`). O `pendencias:deploy` saiu com exit 0 e sem a edge na lista de pendências.
- **Sensor de edição:** **SEM_EDICAO**, sem commit do bot desde o envio.
- **Publish:** não se aplica, porque o front não mudou.
- **Uso:** os consertos só se provam quando um despacho real cair em recusa definitiva, ficar órfão ou fechar com total 0. Hoje a prod tem 0 despachos.
