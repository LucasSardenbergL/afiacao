# Recibo por conta — PR-B1b do 2.2: reserva de estoque e total do ERP

> Fatia do PR-B do 2.2 (B1 → B1a + B1b depois do Codex r1 do desenho). A flag `private.recibo_por_conta_habilitado()`
> **segue desligada**: quem liga é o B4, depois do **B1c** (novo, abaixo) e do B3.
> Migration `20261206200000_recibo_b1b_reserva_coberta_total_erp.sql` · edge `omie-vendas-sync` v1.74 · prova
> `db/test-recibo-b1b.sh`.

## O que mudou

| P0 (desenho do B1, Codex r1) | Fecho |
|---|---|
| **P0-3a** reserva `ativa` vencida carimbada com PID (a unidade pode ter ido a outro checkout); reserva criada pelo ajuste com `expira_em` passado; todas expiradas = PV sem reserva e sem aviso | `atp_confirmar_pv` (legado **e** recibo) **firma sempre** e **mede** a cobertura: vencida e criada/aumentada pelo ajuste contra `atp_disponivel` **excluindo o próprio checkout**, pela quantidade total. A falta vira `sem_cobertura` (retorno + `atp_decisoes`). Reserva criada pelo ajuste nasce vigente. "Todas expiradas" vira pendência. Auditoria em bloco próprio (contexto válido no CHECK, `checkout_id` não nulo). |
| **P0-3b** a reserva vence com o IncluirPedido em voo; devolução em `sem_efeito` | `registrar_despacho` estende só a reserva **vigente** do PV a 240 min (teto do `reservar_estoque`), com os advisories do ATP na ordem global. Nada é devolvido em `sem_efeito`. |
| **P0-3c** `sales_orders.total` fica o do carrinho na `despachada`; a edge zerava valor legível com linhas inconclusivas | `confirmar_recibo` grava o total do ERP também na `despachada`, só com valor > 0. A edge manda valor e linhas de forma independente, e sem `det[]` não manda valor. |
| **P1** aviso de estoque perdido no replay | `ja_resolvida` reconstitui o aviso do ledger `atp_decisoes` (escritor único), nunca da `prova` (que tem 2 escritores). |

## Lição: o D1 do desenho estava do avesso (Caminho B, revisor independente)

O desenho r1 mandava **expirar** a reserva vencida sem prova de saldo. O revisor mostrou que, quando
`atp_confirmar_pv` roda, **o PV já existe no Omie**: as unidades estão comprometidas. Expirar escondia demanda real
(o ATP voltava a prometer o que já foi vendido) — o mesmo "ausente ≠ zero" do money-path, do lado do estoque.
Firmar e deixar o disponível **negativo** é o honesto; a prevenção é antes (TTL no despacho, gate).

Duas armadilhas do `atp_disponivel` que o desenho errou e a prova pega:
- ele conta como firme **toda** ativa de pedido com PID — depois do write-back, a reserva vencida do próprio pedido
  desconta de si mesma. Prova = excluir o próprio checkout (R1: saldo exato = quantidade).
- ele usa `now()` (início da transação) e não `clock_timestamp()`.

Prod (psql-ro, 06/12): **2** reservas firmadas em toda a história, **1** depois de vencer, 0 em 30 dias — o impacto
no legado é mínimo em qualquer desenho.

## Revisão independente do código (Caminho B — Codex sem cota até 10/12)

Sem P0/P1. Três P2, consertados no próprio PR e provados (R13/R14 + sabotagens `linha_sem_lock`/`reconf_sem_aviso`):
- **P2-1** o cron de expiração não toma advisory: podia expirar a vencida entre a releitura e o carimbo → PV sem
  reserva **e sem sinal**. `atp_confirmar_pv` agora trava as LINHAS das ativas (`FOR UPDATE`, retry em deadlock que
  nunca derruba o write-back) antes da releitura.
- **P2-2** a reconfirmação de um recibo `despachada` (sem replay) não remedia reserva já firmada → aviso sumia.
  `confirmar_recibo` devolve a pendência do ledger (mesmo pedido, mesmo PID).
- **P2-3** a edge chamava "falha de medição" e "todas expiradas" de "falta de saldo" → textos por `tipo`.

Prova final: PG17 29 asserts, `--falsificar` 17/17 em `LC_ALL=C` e `pt_BR.UTF-8`.

## Fica para o B1c (critério do B4)

- saída do recibo `divergente` (edição barrada para sempre — trigger `RECIBO_TERMINAL`);
- transição de `cancelado_no_erp` que encerra o rascunho;
- `atp_confirmar_pv` lendo `pedido_recibo_cancelamento` (P1-3 r1 + P1-b da revisão do B1a);
- recompor reserva quando todas expiraram (hoje: só pendência);
- `aviso_previsao` no recibo; parcela efetiva × `condicoes` do recibo;
- o caminho legado não-reconciliado não mostra `sem_cobertura` ao vendedor (fica no ledger) — tela é do B3.
