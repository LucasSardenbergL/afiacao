# PR-6 Canal WhatsApp — Motor de disparo por rota (design)

> Fatia 6/6 do programa Canal WhatsApp (`docs/historico/programa-canal-whatsapp.md`). Retoma o blueprint
> `docs/superpowers/plans/2026-05-31-whatsapp-pr2b-send-blueprint.md` (maio) **atualizado** pelo PR-4
> (`2026-07-13-whatsapp-pr4-proposta-1-toque-design.md`): o caminho de envio já existe e é reaproveitado
> inteiro. Estado medido em prod (psql-ro, 2026-12-11): os 2 templates estão `ativo=false`, há 0 envios,
> 0 conversas e `route_contact_log` está vazio. O número (37) 3222-1035 ainda não está ativo na 360dialog.

## Objetivo

Na véspera da rota, o motor escolhe sozinho quem recebe a proposta de recompra (`colacor_proposta_recompra`)
e a envia **pelo mesmo caminho do 1-toque**: recotação pela RPC `get_whatsapp_proposta_cotacao`, travas
puras de `avaliarCotacaoProposta`, envio pela edge `whatsapp-send-template` e orçamento com o elo. Nasce
**dormente e fail-closed**: chave desligada, template inativo ou secret ausente ⇒ nada sai e o ledger
registra o porquê, linha por linha.

## Fluxo da edge `whatsapp-disparo-rota` (cron 09:00 e 12:00 BRT, ou staff "rodar agora")

```
hoje (SP) → resolvePrepForWorkday → sem rota amanhã? → fim (motivo no registro de execução)
  → candidatos das cidades (city_norm) + métricas + sinais de ligação → buildContactList → whatsappQueue
     (a MESMA fila de /rota/propostas: a vendedora fica com a callQueue, o motor com o resto)
  → piloto: modo_geral OU cliente ∈ piloto_clientes (fora do piloto não é avaliado)
  → RPC whatsapp_disparo_rota_elegibilidade: comprou_recente · proposta_recente · opt_out · janela_aberta
  → por cliente, na ordem da fila (selectDisparoBatch: janela disparo_inicio–corte):
       cesta (mesma composição do usePropostaPreview) → cotação RPC → conversa de outro cliente? → travas
       travada → ledger 'travado' (motivos)        · envio bloqueado → ledger 'simulado' (motivos do bloqueio)
       senão → RPC whatsapp_disparo_rota_reservar (vaga atômica) → edge whatsapp-send-template
              → orçamento sales_orders 'orcamento' + elo → ledger 'enviado' | 'falhou' | 'incerto' | 'pulado'
```

## Decisões (e por quê)

1. **Núcleo puro espelhado, não reescrito.** Deno não importa de `src/` e o empacotador do Lovable só sobe a
   pasta da função + `_shared/`. Os módulos puros que a tela usa (`route-city`, `route-schedule`,
   `contact-list`, `disparo`, `route-outcome`, `sp-day`, `cesta-recompra`, `cesta-ativos`, `cross-sell`,
   `proposta-preview-core`, `proposta-format`, `template-payload`, `proposta-cotacao`,
   `mergeCustomerPrices`, `fila-rota`) ganham cópia `_shared/wa-*.ts` **idêntica byte a byte**, salvo os
   especificadores de import. Quem vigia é o `whatsapp-nucleo.parity.test.ts`. A composição de candidatos
   que morava no `useRouteContactList` foi extraída para `src/lib/whatsapp/fila-rota.ts` e o hook passou a
   usá-la: tela e motor montam a fila com o MESMO código.
2. **Mesma `dedupe_key` do 1-toque** (`proposta:{cliente}:{data_rota}`): motor e vendedora nunca mandam a
   proposta duas vezes para o mesmo cliente e a mesma rota. A edge de envio devolve 409, e o orçamento
   tem o índice único `whatsapp_proposta_dedupe` (PR-4).
3. **O banco é o portão do envio.** `whatsapp_disparo_rota_reservar` (SECURITY DEFINER, só para
   `service_role`) roda sob `pg_advisory_xact_lock` e só reserva quando:
   - a chave `envio_ativo` está ligada e o template está ativo;
   - o cliente está no piloto (ou `modo_geral`);
   - o tier Meta (`route_disparo_config.meta_tier_cap`, contando destinatários únicos em 24h de QUALQUER
     template, mais as reservas em voo) e o teto do piloto (`piloto_max_dia`, por dia de SP) têm folga.

   Mesmo uma edge com bug não envia com a chave desligada. Duas execuções concorrentes serializam na trava.
4. **Elegibilidade em SQL provável** (`whatsapp_disparo_rota_elegibilidade`):
   - supressão de compra: venda do **universo canônico** (`status NOT IN (cancelado, rascunho, pendente,
     orcamento) AND deleted_at IS NULL`) com data `COALESCE(order_date_kpi, created_at em SP)` dentro de
     `supressao_compra_dias`;
   - cadência: qualquer tentativa de proposta (`dedupe_key 'proposta:{cliente}:%'`, manual ou motor, menos
     a recusa PROVADA `failed`+`retry_seguro`) ou reserva no ledger dentro de `cadencia_proposta_dias`;
   - opt-out: conversa do cliente com `opt_out` (a edge de envio ainda confere todas as variantes do
     telefone);
   - janela aberta: conversa com inbound nas últimas 24h fica com o humano.
5. **Ausente ≠ zero, como no PR-4**: linha sem preço, estoque, unidade ou quantidade válida trava a proposta
   inteira (`avaliarCotacaoProposta`, o mesmo código). Toda leitura que falha LANÇA (`exigirLeitura`), e
   nenhuma falha vira "fila vazia" ou "não comprou".
6. **Simulação é o sensor.** Dormente, o motor computa tudo e grava `simulado` com o render e o total. Assim
   o founder mede, antes de ligar, quantas propostas sairiam e quantas travariam (query no PR).
   O template inativo é um **bloqueio de envio**, não uma trava de conteúdo: a simulação avalia a cesta
   como se o template estivesse ativo e registra `template_inativo` como motivo do bloqueio.
7. **Só véspera de rota real.** Dia sem rota amanhã (só diárias) não dispara: a diária não garante
   entrega no sábado e prometer prazo sem rota é fabricar. Em véspera de rota as cidades diárias entram,
   como na tela.
8. **Erro incerto para a execução.** `send_incerto` (rede, 5xx), teto diário (429), template inativo
   (409) ou falha de reserva encerram o laço: 360dialog instável não vira cascata. `duplicate`
   (a vendedora já mandou) e `opt_out` pulam só o cliente. O orçamento é gravado com `created_by` = dona da
   carteira (`farmer_id`), e a falha pós-envio fica visível no ledger (o cliente JÁ recebeu).
9. **Orçamento de tempo:** 110 s de laço por execução. O que sobra fica `adiado` e a execução das 12:00
   retoma (cadência e dedupe impedem repetir quem já recebeu).

## O que NÃO entra

UI de configuração (o piloto liga por SQL no Editor, e só o master/founder escreve) · `route_contact_log`
(1 writer: o ledger novo é o registro do motor) · correção do `matchCustomer` da edge de envio (lê só a 1ª
página de `profiles`, achado registrado como follow-up) · cross-sell com preço · status transacional (PR-5).

## Validação

- PG17 (`db/test-whatsapp-disparo-rota.sh`), com falsificação. Portão desligado ⇒ `bloqueado`. Cliente fora do
  piloto ⇒ recusa. Os caps Meta e piloto mordem. Concorrência sem estouro. Supressão pelo universo canônico
  (orçamento e cancelado não suprimem). Cadência conta `queued` e `incerto` e ignora a recusa provada. RLS e
  ACL (anon e authenticated 42501).
- vitest: paridade do espelho, `fila-rota` (o hook continua igual) e o plano da edge (Deno test).
- Codex adversarial no diff antes do PR.
