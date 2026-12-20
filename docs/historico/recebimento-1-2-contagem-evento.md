# Recebimento 1.2: contagem como evento (R0.6, R0.7, D3)

> Plano: [`plans/2026-12-13-recebimento-estado-da-arte.md`](../superpowers/plans/2026-12-13-recebimento-estado-da-arte.md), Fase 1, PR 1.2.
> Migration: `db/2026-12-20-recebimento-1-2-contagem-evento.sql` · prova: `db/test-recebimento-1-2-contagem-evento.sh` (PG17).

## O problema

A conferência gravava a contagem com `UPDATE nfe_recebimento_itens SET quantidade_conferida = n+1` direto
do front: um toque = +1, sem identidade. Isso trazia três problemas:

- **Replay da fila offline:** reenviar o mesmo toque somava de novo.
- **Duas sessões no mesmo item:** a última escrita apagava a outra.
- **Sem rastro:** não ficava registrado quem contou quanto, nem de qual lote.

## O desenho (coluna materializada, edge intocada)

`quantidade_conferida` continua sendo **o** número lido pela finalização (`finalizar_conferencia`), pelo
congelamento (`nfe_conferencia_desfecho`) e pela edge `omie-nfe-recebimento`. A diferença é que agora ele
**é** `SUM(eventos)`, imposto nos dois sentidos. Por isso **a edge não muda**: nenhum deploy de edge
nem sonda.

- **`nfe_conferencia_eventos`:**
  - Imutável. UPDATE, DELETE e TRUNCATE são recusados por trigger com `REC28`.
  - Chave primária: `event_id`, um uuid gerado no **toque**, no cliente.
  - Colunas: item, NF, quantidade (≠0; o estorno é negativo), embalagens × unidades por embalagem, lote e
    datas opcionais, método (manual/ocr/scanner), conferente, `contado_em` e `registrado_em`.
  - As FKs são `RESTRICT`.
  - Segurança: RLS por armazém (`recebimento_pode_nfe`). O cliente só tem SELECT; nenhuma role tem
    INSERT direto, nem `service_role`.
- **Trigger `AFTER INSERT`:** materializa a soma e o `status_item`, venha a escrita de onde vier.
  - `conferido` só quando o total é igual ao esperado.
  - Excesso fica em `em_conferencia`.
  - Total 0 depois de eventos fica em `em_conferencia`, nunca `pendente`, por causa do estimador de WP.
  - Uma divergência já registrada é preservada.
- **Trigger `BEFORE` no item:**
  - O cliente nunca escreve a coluna.
  - O cliente só move `status_item` para `divergencia`.
  - O dono só grava a coluna se o valor for igual a `SUM`.
- **RPC `registrar_contagem`** (`SECURITY DEFINER`):
  - Exige staff e `recebimento_pode_nfe`.
  - É idempotente: o replay de um `event_id` existente devolve `repetido`, inclusive com a NF congelada.
  - Trava ITEM e depois NF, e relê a autorização e o evento depois de travar.
  - Recusa replay com outro conteúdo ou outro conferente (`REC29`).
  - Recusa estorno que deixaria o saldo de um lote negativo (`REC30`).
  - Recusa NF congelada (`REC20`) e lock de efetivação vivo (`REC21`).
- **Lote:** viaja no evento. A view `nfe_conferencia_lotes` (`security_invoker=on`) agrega o saldo por
  lote. `nfe_lotes_escaneados` passa a recusar escrita de cliente.
- **Front:**
  - Tela "recebi N" por unidade ou por embalagem (3 × 12 = 36).
  - Estorno "Contei a mais?", só online.
  - O `eventId` nasce no toque e fica congelado nas variáveis da fila (kind
    `recebimento.contagem-evento`). O retry reenvia o mesmo id.
  - O contador mostra só o total que o banco devolveu.
- **Legado:** itens que ainda estejam na fila com o kind `recebimento.confirm-unit` são **descartados com
  evidência**: registro local, `track('recebimento.contagem_legada_descartada')` e um toast pedindo
  "reconte". Não há tradução para evento: um id determinístico fabricaria contagem em replay. É o mesmo
  precedente do picking v1.

## Prova

- **PG17, 77 asserts verdes em `C` e em `pt_BR.UTF-8`:**
  - concorrência com 2 sessões e espera provada;
  - replay duplicado mantém a soma;
  - congelada recusa evento novo;
  - finalização, congelamento e ledger veem o mesmo número que a `SUM`;
  - RLS sob `SET ROLE authenticated`;
  - PRE e PÓS da migration.
- **`--falsificar`:** 19 sabotagens ficam vermelhas, com o controle verde na mesma invocação. Por
  exemplo, remover a PK reprova o replay, tirar a releitura após a trava reprova a corrida, e uma policy
  aberta reprova o RLS. Duas sabotagens são redundantes por construção e ficaram documentadas no script:
  a guarda de congelamento no evento e a da RPC, porque a `guarda_item` do 1.3 já recusa o UPDATE da
  materialização com `REC20`.
- **Front:** os testes da tela (embalagem, `eventId` distinto por toque, offline não avança o contador)
  ficam vermelhos se o `eventId` for fixo ou se a quantidade enviada for 1.
- **Codex:** o desafio do desenho reprovou com 4 P0, todos incorporados. A revisão do código está
  registrada no PR.

## Prod no dia (psql-ro, 2026-12-20)

529 itens, **nenhum** com `quantidade_conferida ≠ 0`, e `nfe_lotes_escaneados` vazia. Por isso não há
backfill: o PRE exige esse estado sob `LOCK`.

## Pendências (fora do escopo)

- A divergência ainda é UPDATE direto do front (permitido pela guarda). Uma RPC transacional fica para
  depois.
- A fila offline ainda não tem uma saída de revisão para recusas permanentes (`REC20`/`REC29`/`REC30`).
