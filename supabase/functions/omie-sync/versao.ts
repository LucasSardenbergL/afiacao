// Marcador de versão da edge `omie-sync`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: roteia por `action` e escreve dos dois lados — no Omie inclui/altera/EXCLUI
// ordem de serviço (`IncluirOS`/`AlterarOS`/`ExcluirOS`) e cadastra cliente (`IncluirCliente`); no
// nosso banco reescreve `orders`, `omie_ordens_servico`, `loyalty_points` e a carteira
// (`register_carteira_member`).
//
// Entrou na 12ª leva (2026-09-05) pelo critério "escrita money-path no NOSSO banco", e é a
// continuação direta da 11ª: ela também estava na CLASSE CEGA do Passo 3 do `/fecho` — fora do
// mapa de fingerprints E importando `_shared/`, logo invisível para as vias (a) e (b) do
// `edges-pendentes.sh`. A via (c) (grafo de imports, #2170) fechou a ENUMERAÇÃO; o `versao.ts` é o
// que dá SUPRESSÃO por evidência positiva servida.
//
// ⚠️ SONDAR O BUNDLE PRÉ-SENSOR (a triagem de `docs/agent/deploy.md` §"O CUSTO da sonda, edge a
// edge", que decide `--caro`): BARATA e INEQUÍVOCA. O corpo `{"probe":true}` não traz `action`, e o
// `switch` cai no `default:` com 400 `Ação não reconhecida` antes de tocar Omie ou banco — 400 e
// não 401, então o veredito não se confunde com `CRON_SECRET` errado.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("omie-sync");

// v1.1 (2026-10-01) — o dia de SP no vencimento das parcelas da OS (`./parcelas-os.ts`, classe ii do fuso,
// fase 3): o `getDate()` do servidor UTC fazia a OS criada das 21:00 às 23:59 BRT vencer tudo um dia
// adiante (a à vista, amanhã). Prazos e percentuais iguais; nenhuma pré-condição de banco.
// v1.3 (2026-10-12) — teto de relógio de 140s no fetch ao Omie (M-33 p3, `_shared/omie-chamada-relogio.ts`):
// falha de ESCRITA sai como OMIE_ESCRITA_INDETERMINADA (o Omie pode ter gravado). Nenhuma pré-condição de banco.
// v1.7 (2026-10-21) — `_shared/cnpj-alfanumerico.ts`: `documentoParaCadastro` só remove rótulo CPF/CNPJ explícito;
// letra fora dele recusa (antes "ABC12345678909" virava o CPF 12345678909 de outra pessoa — Codex ALTO, #3180).
// Vale no criar_cliente_afiacao E nos lookups que dão o cliente do pedido (buscar_cliente_por_documento, que
// agora falha 500 em vez de "não existe", e o autosserviço por profile.document — 0 profiles com letra).
// Alfabeto fechado antes de normalizar (dígito Unicode/símbolo/ß recusam). criar_cliente_afiacao confere o
// documento do cliente devolvido pelo lookup (OMIE_LOOKUP_DIVERGENTE → success:false, não reaproveita).
// Nenhuma pré-condição de banco, nenhuma ordem de deploy.
// v1.8 (2026-10-21) — buscar_cliente_por_documento confere o documento do registro devolvido (fora do try: 500
// OMIE_LOOKUP_DIVERGENTE, nunca código alheio nem "não existe"); helper em `_shared/lookup-documento.ts`.
// v1.9 (2026-10-27) — o documento DEVOLVIDO pelo Omie também passa pela gramática estrita (Codex retroativo do #3311).
// v1.10 (2026-10-27) — buscar_cliente_por_documento: só o EOF do Omie é "não existe"; 503/credencial/timeout falham 500.
/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.11 (2026-11-11) — criar_cliente_afiacao troca a razão com o CPF mascarado pela razão fiscal do mesmo documento
//   na Oben ou na Colacor, ou recusa (`_shared/razao-fiscal.ts`, migration 20261113090000).
// v1.12 (2026-11-11) — e-mail "Novo Pedido" (assunto e corpo) e `list_clientes` com o CPF de MEI mascarado na razão;
//   a consulta da razão fiscal do criar_cliente_afiacao retenta a recusa por concorrência (concorre com a da Colacor
//   na Oben). O lookup do criar_cliente_afiacao (o da conta e o da razão fiscal) passa a ser o ESTRITO de
//   `_shared/lookup-cliente-estrito.ts`: pagina, 2+ códigos = AMBIGUO, contagem contraditória = INDETERMINADO (MÉDIO 2
//   do Codex no #3803).
// v1.15 (2026-11-21) — sync_order IDEMPOTENTE por pedido: cCodIntOS determinístico do orderId (= checkoutId do
//   front), reserva em afiacao_os_envio (migration 20261121120002) ANTES do IncluirOS, e falha do IncluirOS consulta a
//   OS pela chave. OS que já existe com outro carrinho → success:false + conferencia (follow-up Codex do #4042).
// v1.16 (2026-11-22) — parcelas da OS rateadas em CENTAVOS com o saldo na última (`ratearTotalEmParcelas`): a última
//   era calculada em reais inteiros e R$ 100 em 3x ia como 33,33 + 33,33 + 34,00 = 100,66 (PR 2.1, rodada 3).
// v1.17 (2026-11-24) — a OS grava em `orders.delivery_option` a modalidade escolhida no Novo Pedido (`modalidade-os.ts`):
//   era 'retirada' fixo e nenhuma OS do app entrava no roteirizador. Grava também o endereço e o turno ESCOLHIDOS
//   (`orders.address`/`time_slot`). Front antigo (sem os campos) segue 'retirada' sem endereço (PR 2.3).
// v1.18 (2026-11-25) — reenvio que RECONCILIA a OS devolve `aviso_local` quando o endereço/turno deste envio difere do
//   gravado em `orders` (o upsert com ignoreDuplicates mantinha o da tentativa anterior em silêncio). Só AVISA, não
//   regrava (decisão do founder depois de 2 rodadas do Codex no #4174). Endereço/turno seguem FORA da assinatura (PR 2.5).
// v1.19 (2026-11-26) — onda D 4b-2: `sync_order` sem `staffContext.customerUserId` é recusado (400) antes de tocar a
//   Omie; o fallback para o id do chamador gravava a OS no nome do vendedor (o chamador é sempre staff/cron).
// v1.20 (2026-11-27, onda D 4b-3) — `sync_order` confere que o código Omie (colacor_sc) da OS é do titular
//   (`staffContext.customerUserId`) ANTES de tocar a Omie: dono no mapa fresco, ou, sem linha no mapa, o documento
//   da Omie casando com o do perfil (`vinculo-os.ts`). Senão 400 com `motivo`.
// v1.21 (2.2 PR-A2) — `sync_order` com `recibo_id`: OS do RECIBO por conta (`recibo-os.ts`); migrations 20261203230000 e 20261204141359 antes.
// v1.22 — RPCs do recibo com nome LITERAL no call-site (destrava o `pendencias:pacote`; sem mudança de comportamento). · v1.23 (2.2 A3) — exclusão da OS: lápide só com a PROVA de ausência (recibo e legado), local apagado em ordem; migration 20261204223000 antes.
// v1.24 (2.2 B2) — desconto da LINHA em orders.items e no AlterarOS (recusa > linha antes do Omie); sem migration. · v1.26 (2.2 B4a): `sync_order` sem `recibo_id` recusa (409) a OS nascida de rascunho (RPC `recibo_exigido`, fail-closed) — MIGRATION 20261207200000 ANTES desta edge. · v1.27 — LGPD, só log: payload de OS (observação livre) e resposta de ListarContasCorrentes (dados bancários) saem do log; ficam ids e contagens.
// v1.28: só anotações de tipo (erros do build-errors.log do Lovable). O JavaScript gerado do index.ts é idêntico ao da anterior.
export const VERSAO = "v1.28-so-tipos";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge cria, altera e EXCLUI ordem de serviço no Omie e cadastra cliente no ERP, além " +
  "de reescrever orders/omie_ordens_servico/loyalty_points e a carteira no nosso banco";
