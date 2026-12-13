// O que a EDIÇÃO de um pedido do app (`alterar_pedido`) pode mandar ao Omie, e quando ela é recusada.
// Puro (zero Deno/DB): provado por `deno test supabase/functions/omie-vendas-sync/edicao-omie_test.ts`.
//
// Por que existe (revisão Codex+Fable de 2026-11-25 da tela de edição em /sales; plano revisado pelo
// Codex em 2026-11-26):
//   • o AlterarPedidoVenda da edição mandava `etapa: "10"`, `data_previsao` = HOJE e um frete montado
//     do zero (modalidade "0", espécie "VOL") — salvar só uma observação podia REGREDIR a etapa no ERP,
//     trocar a previsão e apagar transportadora/volumes/valor do frete gravados no Omie;
//   • o recibo do app (`hash_payload` NULL) cujo espelho importado do MESMO `(account, omie_pedido_id)`
//     já está em separação/faturado seguia editável: a edge relê pelo id local e substitui os itens no
//     ERP. Medido em 2026-11-26 (psql-ro): 19 dos 25 recibos com PV estão `enviado` no app com o gêmeo
//     `faturado` (R$ 11.565,88), 2 deles com o PV reaproveitado no Omie para OUTRO cliente;
//   • os 25 recibos têm `customer_document` NULL, então a verificação de identidade da edição
//     (`deriveOmieAccountIdentity`) era pulada: nada impedia substituir os itens de um PV que hoje é
//     de outro cliente. A âncora que existe é o `codigo_cliente` que o PRÓPRIO app mandou ao criar o
//     PV (20 de 25 o têm no `omie_payload`; os 5 sem ele têm o gêmeo faturado).

import { centavosDaLinhaExata } from "../_shared/centavos-exato.ts";

/** Etapas do Omie em que o app ainda edita o pedido: 10 (pedido) e 20 (separar estoque). Restrição de
 *  PRODUTO assumida (o Omie aceita alterar em 50): em 50 o pedido já está em separação para faturar;
 *  60/70 faturado; 80 cancelado. Mesmo mapa de `_shared/omie-pedido.ts` (`omieEtapaToStatus`). */
const ETAPAS_EDITAVEIS: readonly string[] = ["10", "20"];

/** Status do ESPELHO importado (o que o sync gravou a partir da etapa) em que o app ainda edita. */
const STATUS_GEMEO_EDITAVEIS: readonly string[] = ["importado", "enviado"];

/** Status do PRÓPRIO pedido em que a edge recusa — a mesma lista do front (`BLOCKED_STATUSES` em
 *  `src/components/salesOrderEdit/types.ts`); a trava do React não protege uma tela antiga aberta. */
const STATUS_PEDIDO_NAO_EDITAVEIS: readonly string[] = ["cancelado", "entregue", "faturado", "importado"];

type BloqueioEdicao =
  | "conta_desconhecida"
  | "origem_omie"
  | "status_pedido"
  | "gemeo_omie"
  | "etapa_omie"
  | "leitura_omie_incompleta"
  | "cliente_omie"
  | "pedido_excluido"
  | "edicao_concorrente"
  | "versao_ausente"
  | "pv_mudou_no_omie";

export type VereditoEdicao =
  | { permitido: true }
  | { permitido: false; bloqueio: BloqueioEdicao; motivo: string };

/** O pedido local, ANTES de ler o Omie: conta conhecida, origem do app e status editável. */
export function vereditoPedidoLocalEdicao(input: {
  account: unknown;
  hashPayload: string | null;
  status: string | null;
  /** `deleted_at` preenchido. Opcional só para chamadas antigas; a edge sempre informa (#6). */
  excluido?: boolean;
}): VereditoEdicao {
  if (input.excluido === true) {
    return {
      permitido: false,
      bloqueio: "pedido_excluido",
      motivo: "o pedido foi excluído do app — nada foi alterado. Recarregue a lista de pedidos.",
    };
  }
  if (input.account !== "oben" && input.account !== "colacor") {
    return {
      permitido: false,
      bloqueio: "conta_desconhecida",
      motivo: `a conta do pedido é desconhecida (${String(input.account)}) — nada foi alterado.`,
    };
  }
  if (input.hashPayload !== null && input.hashPayload.startsWith("omie_")) {
    return {
      permitido: false,
      bloqueio: "origem_omie",
      motivo: "pedido importado do Omie: o app só espelha. Para alterar, altere no Omie.",
    };
  }
  if (!input.status || STATUS_PEDIDO_NAO_EDITAVEIS.includes(input.status)) {
    return {
      permitido: false,
      bloqueio: "status_pedido",
      motivo: `o pedido está com status "${input.status ?? "desconhecido"}" e não pode ser editado.`,
    };
  }
  return { permitido: true };
}

/** Espelho importado do mesmo PV, como lido de `sales_orders`. */
export interface GemeoLido {
  status: string | null;
}

/**
 * Recibo do app × espelho importado do mesmo PV. Sem gêmeo → permitido (o sync ainda não trouxe o PV;
 * a etapa e o cliente VIVOS ainda são conferidos no ConsultarPedido). O cliente NÃO se compara por
 * UUID aqui: o gêmeo pode estar sob o alias fiscal do mesmo cliente (Colacor SC × Oben) — quem prova
 * o cliente é o `codigo_cliente` vivo contra a âncora do recibo (`vereditoClienteEdicao`).
 */
export function vereditoGemeoEdicao(gemeo: GemeoLido | null): VereditoEdicao {
  if (!gemeo) return { permitido: true };
  if (!gemeo.status || !STATUS_GEMEO_EDITAVEIS.includes(gemeo.status)) {
    return {
      permitido: false,
      bloqueio: "gemeo_omie",
      motivo: `o pedido já avançou no Omie (status "${gemeo.status ?? "desconhecido"}") — altere direto no Omie.`,
    };
  }
  return { permitido: true };
}

/** `codigo_cliente` que o app mandou ao criar o PV (âncora do recibo), ou null se não houver. */
export function codigoClienteDoPayload(omiePayload: unknown): number | null {
  const cab = (omiePayload as { cabecalho?: { codigo_cliente?: unknown } } | null | undefined)?.cabecalho;
  const n = Number(cab?.codigo_cliente);
  return Number.isSafeInteger(n) && n > 0 ? n : null;
}

/**
 * O PV vivo ainda é do cliente para quem o app o criou? Sem âncora ou sem o cliente vivo, recusa:
 * a edição EXCLUI e reinclui todos os itens, e sem prova pode ser o pedido de outra pessoa
 * (PV reaproveitado no Omie — `docs/historico/gemeos-push-pull-contagem-unica.md`).
 */
export function vereditoClienteEdicao(input: {
  codigoClienteAncora: number | null;
  codigoClienteVivo: number | null;
  /** `false` quando o envio VINCULOU um PV já existente por duplicidade (`omie_response.reconciled`):
   *  desde o #4174 o `omie_payload` gravado é o PV consultado, então o cliente dele não prova nada sobre
   *  o cliente do pedido (Codex 2026-11-26). 0 recibos reconciliados na prod em 2026-11-26. */
  ancoraIndependente: boolean;
}): VereditoEdicao {
  if (!input.ancoraIndependente) {
    return {
      permitido: false,
      bloqueio: "cliente_omie",
      motivo: "este pedido foi vinculado a um PV que já existia no Omie (envio repetido) — não há registro independente do cliente. Confira e altere direto no Omie.",
    };
  }
  if (input.codigoClienteAncora === null || input.codigoClienteVivo === null) {
    return {
      permitido: false,
      bloqueio: "cliente_omie",
      motivo: input.codigoClienteAncora === null
        ? "não há registro do cliente para quem o app criou este pedido no Omie — não dá para provar que o PV ainda é dele. Altere direto no Omie."
        : "a leitura do pedido no Omie veio sem o cliente — nada foi alterado. Tente de novo; se repetir, altere no Omie.",
    };
  }
  if (input.codigoClienteAncora !== input.codigoClienteVivo) {
    return {
      permitido: false,
      bloqueio: "cliente_omie",
      motivo: "o número deste pedido no Omie está hoje com outro cliente (PV reaproveitado) — confira e altere direto no Omie.",
    };
  }
  return { permitido: true };
}

/** O que a edição precisa ler do ConsultarPedido para não fabricar cabeçalho, frete nem classificação. */
export interface CabecalhoLido {
  etapa: string | null;
  dataPrevisao: string | null;
  /** `infoCadastro.cancelado`/`faturado` como vieram: 'S', 'N' ou null (ausente/ilegível). */
  cancelado: string | null;
  faturado: string | null;
  frete: Record<string, unknown> | null;
  categoria: string | null;
  contaCorrente: number | null;
  codVend: number | null;
  /** `observacoes.obs_venda` VIVA do PV — o que a edição preserva quando a tela não manda observação. */
  observacaoViva?: string | null;
}

type ConsultaCrua = {
  pedido_venda_produto?: ConsultaCrua;
  cabecalho?: { etapa?: unknown; data_previsao?: unknown };
  frete?: unknown;
  infoCadastro?: { cancelado?: unknown; faturado?: unknown };
  informacoes_adicionais?: { codigo_categoria?: unknown; codigo_conta_corrente?: unknown; codVend?: unknown };
  observacoes?: { obs_venda?: unknown };
} | null | undefined;

function textoOuNull(v: unknown): string | null {
  if (typeof v === "number" && Number.isFinite(v)) return String(v);
  if (typeof v !== "string") return null;
  const t = v.trim();
  return t.length > 0 ? t : null;
}

function inteiroPositivoOuNull(v: unknown): number | null {
  const n = Number(v);
  return v != null && v !== "" && Number.isSafeInteger(n) && n > 0 ? n : null;
}

function marcaSN(v: unknown): string | null {
  return v === "S" || v === "N" ? v : null;
}

/** Lê etapa, previsão, frete, classificação e as marcas de cancelado/faturado. Mesmo drift de shape do
 *  `det`: aninhado em `pedido_venda_produto` ou no topo. Ausente fica `null` — nunca um default. */
/**
 * Prazo da edição: sem escolha do vendedor, a edge herda a condição VIVA do PV (`parcelaEfetiva`). Se a
 * leitura também não a trouxer, `parcelaEfetiva` cairia no default `999` e uma edição de observação
 * TROCARIA o prazo do pedido — recusa antes de mutar (Codex r4).
 */
export function vereditoParcelaEdicao(input: { informada: unknown; viva: unknown }): VereditoEdicao {
  const texto = (v: unknown) => (typeof v === "string" ? v.trim() : "");
  if (texto(input.informada) !== "" || texto(input.viva) !== "") return { permitido: true };
  return {
    permitido: false,
    bloqueio: "leitura_omie_incompleta",
    motivo: "a leitura do pedido no Omie veio sem a condição de pagamento e nenhuma foi escolhida — nada foi alterado. Escolha a condição ou tente de novo.",
  };
}

export function lerCabecalhoParaEdicao(consulta: ConsultaCrua): CabecalhoLido {
  const pv = consulta?.pedido_venda_produto ?? null;
  const cab = pv?.cabecalho ?? consulta?.cabecalho;
  const freteCru = pv?.frete ?? consulta?.frete;
  const info = pv?.infoCadastro ?? consulta?.infoCadastro;
  const adic = pv?.informacoes_adicionais ?? consulta?.informacoes_adicionais;
  const obsViva = pv?.observacoes?.obs_venda ?? consulta?.observacoes?.obs_venda;
  return {
    etapa: textoOuNull(cab?.etapa),
    dataPrevisao: textoOuNull(cab?.data_previsao),
    cancelado: marcaSN(info?.cancelado),
    faturado: marcaSN(info?.faturado),
    frete: freteCru && typeof freteCru === "object" && !Array.isArray(freteCru)
      ? { ...(freteCru as Record<string, unknown>) }
      : null,
    categoria: textoOuNull(adic?.codigo_categoria),
    contaCorrente: inteiroPositivoOuNull(adic?.codigo_conta_corrente),
    codVend: inteiroPositivoOuNull(adic?.codVend),
    observacaoViva: typeof obsViva === "string" && obsViva.trim() !== "" ? obsViva : null,
  };
}

/**
 * Pode editar pelo estado VIVO do Omie? Roda ANTES de qualquer mutação no ERP. Leitura incompleta
 * também recusa: sem etapa/previsão/frete o cabeçalho reenviado seria inventado, e sem a marca
 * EXPLÍCITA `cancelado = 'N'` não dá para descartar o cancelado congelado em etapa 10/20 (o Omie
 * congela o cancelado na etapa em que estava — `_shared/omie-pedido.ts` `canceladoNoOmie`).
 */
export function vereditoEtapaEdicao(lido: CabecalhoLido): VereditoEdicao {
  if (lido.cancelado === "S") {
    return { permitido: false, bloqueio: "etapa_omie", motivo: "o pedido está cancelado no Omie." };
  }
  if (lido.faturado === "S") {
    return { permitido: false, bloqueio: "etapa_omie", motivo: "o pedido já foi faturado no Omie." };
  }
  const falta = [
    lido.etapa === null ? "etapa" : null,
    lido.dataPrevisao === null ? "data de previsão" : null,
    lido.frete === null ? "frete" : null,
    lido.cancelado === null ? "situação de cancelamento" : null,
    lido.categoria === null ? "categoria" : null,
    lido.contaCorrente === null ? "conta corrente" : null,
  ].filter(Boolean);
  if (falta.length > 0) {
    return {
      permitido: false,
      bloqueio: "leitura_omie_incompleta",
      motivo: `a leitura do pedido no Omie veio sem ${falta.join(", ")} — nada foi alterado. Tente de novo; se repetir, altere no Omie.`,
    };
  }
  if (!ETAPAS_EDITAVEIS.includes(lido.etapa as string)) {
    return {
      permitido: false,
      bloqueio: "etapa_omie",
      motivo: `o pedido já está na etapa ${lido.etapa} no Omie (separação/faturamento) — altere direto no Omie.`,
    };
  }
  return { permitido: true };
}

/** Cabeçalho do AlterarPedidoVenda: etapa e previsão são as LIDAS (a edição não as muda); só a
 *  parcela é do vendedor. `codigo_cliente` vai junto só para o write-back local guardar a âncora
 *  (o payload regravado pela edição a perdia). Exige leitura aprovada por `vereditoEtapaEdicao`. */
export function cabecalhoDaEdicao(input: {
  codigoPedido: number;
  lido: CabecalhoLido;
  codigoParcela: string;
}): Record<string, unknown> {
  if (input.lido.etapa === null || input.lido.dataPrevisao === null) {
    throw new Error("cabecalhoDaEdicao: leitura sem etapa/previsão — vereditoEtapaEdicao deveria ter recusado");
  }
  return {
    codigo_pedido: input.codigoPedido,
    data_previsao: input.lido.dataPrevisao,
    etapa: input.lido.etapa,
    codigo_parcela: input.codigoParcela,
  };
}

/** Frete do AlterarPedidoVenda: o LIDO do Omie, intacto; o caller só sobrescreve volumes quando os
 *  manda (a tela de edição não manda). */
export function freteDaEdicao(input: {
  lido: CabecalhoLido;
  quantidadeVolumes?: unknown;
}): Record<string, unknown> {
  if (input.lido.frete === null) {
    throw new Error("freteDaEdicao: leitura sem frete — vereditoEtapaEdicao deveria ter recusado");
  }
  const frete = { ...input.lido.frete };
  const vol = Number(input.quantidadeVolumes);
  if (input.quantidadeVolumes != null && Number.isInteger(vol) && vol > 0) frete.quantidade_volumes = vol;
  return frete;
}

/** Classificação do AlterarPedidoVenda: a LIDA do Omie, sem default nenhum — uma reclassificação ou a
 *  remoção do vendedor feita no ERP não é desfeita por quem só trocou a observação. Categoria e conta
 *  corrente ausentes já recusaram em `vereditoEtapaEdicao`; vendedor ausente vai ausente (Codex
 *  2026-11-26: reenviar o `codVend` da criação restaurava um vendedor removido no Omie). */
export function informacoesAdicionaisDaEdicao(lido: CabecalhoLido): Record<string, unknown> {
  if (lido.categoria === null || lido.contaCorrente === null) {
    throw new Error("informacoesAdicionaisDaEdicao: leitura sem categoria/conta corrente — vereditoEtapaEdicao deveria ter recusado");
  }
  const out: Record<string, unknown> = {
    codigo_categoria: lido.categoria,
    codigo_conta_corrente: lido.contaCorrente,
  };
  if (lido.codVend !== null) out.codVend = lido.codVend;
  return out;
}

// ── Concorrência e desfecho da edição (revisão /sales, leva 1: #6, #7, #17, #30) ──────────────────────

/**
 * Versão da linha (`updated_at` visto ao abrir a tela) contra a qual a edição RESERVA o pedido antes de tocar o
 * Omie (#7). Ausente ou de tipo errado RECUSA (Codex 2026-11-26): emprestar a versão lida agora a uma aba antiga
 * deixaria a lista inteira dela desfazer a edição já concluída de outra pessoa. `null` explícito casa
 * `IS NULL` (no esquema atual `updated_at` é NOT NULL → 0 linhas → recusa na reserva).
 */
export type VersaoDaEdicao =
  | { ok: true; valor: string | null }
  | { ok: false; motivo: string };

export function versaoDaEdicao(input: { presente: boolean; informada: unknown }): VersaoDaEdicao {
  if (!input.presente) {
    return {
      ok: false,
      motivo: "esta tela é de uma versão antiga do app e não diz qual versão do pedido foi editada. " +
        "Atualize o app (recarregue a página) e edite de novo — nada foi alterado.",
    };
  }
  if (input.informada === null) return { ok: true, valor: null };
  if (typeof input.informada === "string" && input.informada.trim() !== "") return { ok: true, valor: input.informada };
  return { ok: false, motivo: "a versão do pedido enviada pela tela é ilegível — recarregue o pedido; nada foi alterado." };
}

const MOTIVO_EDICAO_CONCORRENTE =
  "o pedido mudou desde que esta tela foi aberta (outra edição, envio, exclusão ou mudança de status). " +
  "Nada foi alterado no Omie — recarregue o pedido para ver a versão atual.";

/**
 * Observação que o write-back grava (#17). Antes: `editObs || notasAtuais` — limpar o campo (`""`) trazia a
 * observação velha de volta. Chave ausente = não mexer; string vazia/só espaço = limpar (NULL); outro tipo =
 * não é observação, mantém a atual.
 */
export function notasDaEdicao(input: { presente: boolean; informada: unknown; atuais: string | null }): string | null {
  if (!input.presente || typeof input.informada !== "string") return input.atuais;
  return input.informada.trim() === "" ? null : input.informada;
}

/**
 * Corpo do 500 do handler. `precisa_recarregar` = a falha veio DEPOIS da reserva do pedido (a versão já mudou
 * e o Omie pode ter mudado): a tela não pode reenviar o mesmo formulário (#30).
 */
export function corpoDoErro(input: {
  mensagem: string;
  /** `fora` = não é `alterar_pedido`; `antes` = falhou antes da reserva (nada mudou: tentar de novo é seguro). */
  edicao: "fora" | "antes" | "depois";
}): Record<string, unknown> {
  if (input.edicao === "fora") return { error: input.mensagem };
  // `false` EXPLÍCITO antes da reserva: a tela só destrava com a prova. Sem a chave (edge antiga, resposta
  // perdida, corpo não-JSON) o resultado é indeterminado e a tela congela (Codex 2026-11-26).
  return { error: input.mensagem, precisa_recarregar: input.edicao === "depois" };
}

/**
 * `obs_venda` que a edição manda ao Omie — e que o `omie_payload` espelha (#17, Codex 2026-11-26). Uma só
 * normalização para as duas pontas, irmã de `notasDaEdicao`:
 * • texto → o texto; vazio/só espaço = limpeza explícita → volta o texto padrão da conta (mesmo default da
 *   criação; na Oben carrega o texto fiscal do recibo, que espaços em branco apagariam);
 * • chave ausente → preserva a observação VIVA do PV (o prefixo por cima apagaria uma nota comercial);
 *   sem leitura viva, o padrão da conta.
 */
export function observacaoParaOmie(input: {
  presente: boolean;
  informada: unknown;
  viva: string | null | undefined;
  /** `sales_orders.notes`: o que a main mandava. Vale quando a leitura do PV não trouxe a observação. */
  notaLocal: string | null | undefined;
  padraoDaConta: string;
}): string {
  if (input.presente && typeof input.informada === "string") {
    return input.informada.trim() === "" ? input.padraoDaConta : input.informada;
  }
  // Leitura sem `observacoes` é inconclusiva, não "PV sem nota": cair no padrão apagaria uma condição
  // comercial no ERP (Codex 2026-11-26). Antes do padrão, a nota que o app tem.
  const local = typeof input.notaLocal === "string" && input.notaLocal.trim() !== "" ? input.notaLocal : null;
  return input.viva ?? local ?? input.padraoDaConta;
}

// ── Posse DURÁVEL da edição (leva 1 PR 2, migration 20261127120100) ──────────────────────────────────────
// Uma tentativa por token no banco (`pedido_edicao_omie_tentativa`), no máximo uma viva por (conta, PV).
// A tela gera o token e o manda; com ele, depois de perder a resposta, ela pergunta ao banco o que houve
// (`pedido_edicao_omie_encerrar_envio`). Tela antiga (sem token) → a edge gera um: a posse vale igual,
// só a consulta posterior que não.

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type TokenDaEdicao = { ok: true; valor: string; daTela: boolean } | { ok: false; motivo: string };

/** Token da tentativa. Presente e malformado RECUSA (não troca por um gerado: a tela consultaria outro). */
export function tokenDaEdicao(input: { presente: boolean; informado: unknown; gerar: () => string }): TokenDaEdicao {
  if (!input.presente || input.informado === undefined || input.informado === null) {
    return { ok: true, valor: input.gerar(), daTela: false };
  }
  if (typeof input.informado !== "string" || !UUID_RE.test(input.informado)) {
    return { ok: false, motivo: "identificador do salvamento inválido — atualize o app (recarregue a página) e tente de novo." };
  }
  return { ok: true, valor: input.informado.toLowerCase(), daTela: true };
}

export const MOTIVO_EDICAO_EM_CURSO =
  "este pedido está sendo salvo agora em outra aba ou aparelho. Nada foi alterado no Omie por esta tela — " +
  "aguarde alguns minutos e recarregue o pedido.";

export const MOTIVO_EDICAO_DIVERGENTE =
  "a última edição deste pedido pode ter alterado o Omie sem o app conseguir confirmar como ele ficou. " +
  "Confira o pedido direto no Omie; um gestor libera a edição no app depois de conferir.";

export type RecusaDaPosse = { bloqueio: "edicao_concorrente" | "edicao_em_curso" | "edicao_divergente"; motivo: string };

/**
 * Desfecho de `pedido_edicao_omie_reivindicar`. `null` = reivindicado (segue). Toda recusa vem ANTES de
 * tocar o Omie. Resposta desconhecida LANÇA (fail-closed: nunca vira "reivindicado" por omissão).
 */
export function recusaDaReivindicacao(desfecho: unknown): RecusaDaPosse | null {
  switch (desfecho) {
    case "reivindicado": return null;
    case "pedido_alterado":
    case "excluido":
    case "ausente":
    case "sem_pv":
    case "token_encerrado":
      return { bloqueio: "edicao_concorrente", motivo: MOTIVO_EDICAO_CONCORRENTE };
    case "em_edicao": return { bloqueio: "edicao_em_curso", motivo: MOTIVO_EDICAO_EM_CURSO };
    case "divergente": return { bloqueio: "edicao_divergente", motivo: MOTIVO_EDICAO_DIVERGENTE };
    default:
      throw new Error(`Edição recusada: resposta inesperada ao reservar o pedido (${JSON.stringify(desfecho)}). Nada foi alterado no Omie.`);
  }
}

/** Desfecho de `pedido_edicao_omie_despachar` (a fronteira da 1ª mutação no Omie). `null` = despachado. */
export function recusaDoDespacho(desfecho: unknown): RecusaDaPosse | null {
  switch (desfecho) {
    case "despachado": return null;
    case "pedido_alterado":
    case "gemeo_alterado":
    case "excluido":
    case "ausente":
    case "perdeu_posse":
      return { bloqueio: "edicao_concorrente", motivo: MOTIVO_EDICAO_CONCORRENTE };
    default:
      throw new Error(`Edição recusada: resposta inesperada ao confirmar a reserva (${JSON.stringify(desfecho)}). Nada foi alterado no Omie.`);
  }
}

/** Desfechos de `sales_order_excluir_conferido` que dão mensagem própria (os demais: ver a edge). */
export function recusaDaExclusao(desfecho: unknown): string | null {
  switch (desfecho) {
    case "excluido":
    case "ausente":
      return null;
    case "edicao_em_curso":
      return "Exclusão recusada: este pedido está sendo salvo no Omie agora (edição em curso). Tente de novo em alguns minutos.";
    case "envio_em_curso":
      return "Exclusão recusada: o pedido está sendo enviado ao Omie agora. Tente de novo em alguns minutos.";
    case "nao_e_orcamento":
      return "Exclusão recusada: este registro não é mais um orçamento (virou pedido?). Recarregue a página.";
    case "pedido_alterado":
      return "Exclusão recusada: o pedido mudou (conta ou PV) depois da conferência. Recarregue a página.";
    case "gemeo_alterado":
      return "Exclusão recusada: o status do pedido no Omie mudou depois da conferência (o cancelamento não vale mais). Recarregue a página.";
    default:
      return `Exclusão recusada: resposta inesperada ao apagar o pedido (${String(desfecho)}).`;
  }
}

// ── Kill switch da edição (revisão final /sales, 2026-12-01: "kill switch AINDA ABERTO") ─────────────────
/** Chave de `company_config` que desliga a action `alterar_pedido` SEM deploy. `'true'` desliga; ausente ou
 *  `'false'` mantém ligada. Comando de ligar/desligar: `docs/historico/kill-switch-edicao-pedido-omie.md`. */
export const CHAVE_EDICAO_DESLIGADA = "edicao_pedido_omie_desligada";

export const MOTIVO_EDICAO_DESLIGADA =
  "A edição de pedidos no Omie está desligada temporariamente. Nada foi alterado; altere direto no Omie.";

/** Lê o resultado de `company_config` (`.maybeSingle()`) e diz se a edição é RECUSADA (motivo) ou segue (null).
 *  FAIL-CLOSED (decisão do founder, 2026-12-03): erro de leitura ou valor que não é `true`/`false` RECUSA —
 *  não há como provar que a chave está desligada, e a edição escreve no Omie sem desfazer. Aceita o valor
 *  JSON-quoted (`"true"`), como os outros leitores de `company_config`. */
export function recusaDaChaveDeEdicao(input: { erro: string | null; valor: unknown }): string | null {
  if (input.erro !== null) {
    return `${MOTIVO_EDICAO_DESLIGADA} (Não consegui ler a chave de liga/desliga: ${input.erro}.)`;
  }
  if (input.valor === null || input.valor === undefined) return null;
  if (typeof input.valor !== "string") {
    return `${MOTIVO_EDICAO_DESLIGADA} (Valor inesperado na chave ${CHAVE_EDICAO_DESLIGADA}.)`;
  }
  const v = input.valor.trim().replace(/^"(.*)"$/, "$1").trim().toLowerCase();
  if (v === "false") return null;
  if (v === "true") return MOTIVO_EDICAO_DESLIGADA;
  return `${MOTIVO_EDICAO_DESLIGADA} (Valor inesperado na chave ${CHAVE_EDICAO_DESLIGADA}: ${JSON.stringify(input.valor)}.)`;
}

// ── Leva 7 da revisão /sales (revisão final Fable, 2026-11-29) ─────────────────────────────────────────────

/**
 * P2-5: quantidade de cada item ANTES de reservar o pedido. A edição exclui TODOS os itens do PV e reinclui a lista
 * da tela: uma tela antiga com quantidade 0 ou negativa deixava o PV com itens a menos (o `IncluirItemPedido` falha
 * depois que as exclusões já passaram). Devolve a mensagem da recusa, ou `null` se toda quantidade é finita e > 0.
 */
export function recusaDaQuantidade(items: ReadonlyArray<{ quantidade?: unknown; descricao?: unknown }>): string | null {
  for (let i = 0; i < items.length; i++) {
    const q = items[i]?.quantidade;
    if (typeof q !== "number" || !Number.isFinite(q) || q <= 0) {
      const nome = typeof items[i]?.descricao === "string" && items[i].descricao ? ` (${String(items[i].descricao)})` : "";
      return `Edição recusada: o item ${i + 1}${nome} está com quantidade inválida (${JSON.stringify(q ?? null)}). ` +
        "Nada foi alterado no Omie — recarregue o pedido e informe uma quantidade maior que zero.";
    }
  }
  return null;
}

/**
 * P1-3: CFOP de cada item da reinclusão. A edição mandava o CFOP do 1º item (ou um "5102" inventado) para TODOS — um
 * PV com item em ST (5405) e outro sem saía com um CFOP só. Regra (nunca inventa, nunca omite — não há prova de que o
 * `IncluirItemPedido` aceita item sem CFOP, e o catálogo `omie_products` não traz CFOP: 0 de 8.107 em 2026-11-29):
 *   • SKU que já estava no PV leva o CFOP DELE (todos os itens daquele SKU com o mesmo CFOP);
 *   • SKU novo leva o CFOP ÚNICO do PV (todos os itens lidos com o mesmo) — o que já roda em prod no PV homogêneo;
 *   • SKU ambíguo (o mesmo SKU com CFOPs diferentes, ou um com e outro sem) ou SKU novo num PV misto/sem CFOP lido
 *     → RECUSA, antes da 1ª mutação (o chamador roda isto antes do despacho).
 *
 * N5 (revisão final, 2026-12-02) — herdar o CFOP do PV no SKU novo é o que o próprio Omie faz na Oben: das 3.970 NFs
 * de `venda_items_history` (2025-10-21 → 2026-12-02) NENHUMA mistura CFOPs; só aparecem 5102/6102 (+ 6108, 6202, 5101
 * raros), nunca ST (5405). O CFOP segue a OPERAÇÃO (interna × interestadual), não o produto. A Colacor não tem NF nessa
 * tabela — lá a herança fica sem prova; um PV dela com CFOPs mistos já recusa por `pv_misto`.
 * N5 FECHADO (2026-12-04, `scripts/omie-consultar-cfop-pedidos.ts`, ConsultarPedido só leitura): na Colacor a herança
 * CAI — dos 40 PVs faturados lidos, 4 misturam CFOPs por PRODUTO (5101 fabricação própria × 5102 revenda × 5405 ST), e
 * 16 são só 5405. Herdar o CFOP do PV daria 5102 a um produto em ST. Por isso `skuNovoHerdaCfopDoPv` é decisão do
 * CHAMADOR por conta (allowlist: só a Oben herda); sem herança, SKU novo RECUSA com `sku_novo_cfop_por_produto`.
 * N4 — a recusa devolve `diagnostico`: `pv_sem_cfop` separa "o Omie não informou CFOP nenhum" (se o `ConsultarPedido`
 * vier sem CFOP nos PVs criados pelo app, TODA edição cai aqui) de `pv_misto`/`sku_ambiguo`. A tela leva o diagnóstico
 * ao `track('pedido.edicao_bloqueada')` — é o sensor que diz se o N4 é real (0 edições até 2026-12-02).
 */
export type DiagnosticoCfop = "pv_sem_cfop" | "pv_misto" | "sku_ambiguo" | "sku_novo_cfop_por_produto";

export function planoCfopDaReinclusao(input: {
  det: ReadonlyArray<{ produto?: { codigo_produto?: unknown; cfop?: unknown }; imposto?: { cfop?: unknown } }>;
  itens: ReadonlyArray<{ omie_codigo_produto?: unknown; descricao?: unknown }>;
  /** N5: o SKU novo pode herdar o CFOP único do PV? Só onde o CFOP segue a OPERAÇÃO (Oben); onde segue o PRODUTO
   *  (Colacor: 5101/5102/5405 no mesmo PV) herdar inventaria o CFOP → false recusa todo SKU novo. */
  skuNovoHerdaCfopDoPv: boolean;
}): { ok: true; cfops: string[] } | { ok: false; motivo: string; diagnostico: DiagnosticoCfop } {
  const porSku = new Map<number, Set<string>>();
  const doPv = new Set<string>();
  for (const oi of input.det) {
    const bruto = oi?.produto?.cfop ?? oi?.imposto?.cfop;
    const cfop = typeof bruto === "string" || typeof bruto === "number" ? String(bruto).trim() : "";
    doPv.add(cfop);
    const sku = Number(oi?.produto?.codigo_produto);
    if (!Number.isInteger(sku) || sku <= 0) continue;
    const conjunto = porSku.get(sku) ?? new Set<string>();
    conjunto.add(cfop);
    porSku.set(sku, conjunto);
  }
  const unicoDoPv = doPv.size === 1 ? [...doPv][0] : "";
  // N4: o Omie leu itens e NENHUM trouxe CFOP — recusa com o motivo próprio (não é "CFOPs diferentes").
  const pvSemCfop = doPv.size === 1 && unicoDoPv === "";
  const recusaSemCfop = (i: number, nome: string) => ({
    ok: false as const,
    diagnostico: "pv_sem_cfop" as const,
    motivo: `o Omie não informou o CFOP dos itens deste pedido (item ${i + 1}${nome}) — o app não escolhe o CFOP. ` +
      "Nada foi alterado no Omie; altere este pedido direto no Omie.",
  });
  const cfops: string[] = [];
  for (let i = 0; i < input.itens.length; i++) {
    const sku = Number(input.itens[i]?.omie_codigo_produto);
    const nome = typeof input.itens[i]?.descricao === "string" && input.itens[i].descricao ? ` (${String(input.itens[i].descricao)})` : "";
    const doSku = porSku.get(sku);
    if (doSku) {
      const [unico] = [...doSku];
      if (doSku.size !== 1 || unico === "") {
        if (pvSemCfop) return recusaSemCfop(i, nome);
        return {
          ok: false,
          diagnostico: "sku_ambiguo",
          motivo: `o produto do item ${i + 1}${nome} aparece no pedido do Omie com CFOPs diferentes (ou sem CFOP) — o app não ` +
            "escolhe o CFOP. Nada foi alterado no Omie; altere este pedido direto no Omie.",
        };
      }
      cfops.push(unico);
      continue;
    }
    if (pvSemCfop) return recusaSemCfop(i, nome);
    if (!input.skuNovoHerdaCfopDoPv) {
      return {
        ok: false,
        diagnostico: "sku_novo_cfop_por_produto",
        motivo: `o item ${i + 1}${nome} é novo no pedido, e nesta empresa o CFOP depende do produto (fabricação própria, ` +
          "revenda ou ST) — o app não escolhe o CFOP do produto novo. Nada foi alterado no Omie; inclua este produto direto no Omie.",
      };
    }
    if (unicoDoPv === "") {
      return {
        ok: false,
        diagnostico: "pv_misto",
        motivo: `o item ${i + 1}${nome} é novo no pedido, e o pedido do Omie tem CFOPs diferentes entre os itens (ou não ` +
          "informa CFOP) — o app não escolhe o CFOP do produto novo. Nada foi alterado no Omie; inclua este produto direto no Omie.",
      };
    }
    cfops.push(unicoDoPv);
  }
  return { ok: true, cfops };
}

/**
 * P2-4: a chamada RECEBIDA com fault provou que o Omie RECUSOU (nada mudou)? Só fault de CLIENTE
 * (`SOAP-ENV:Client-NNNN`, a validação do Omie — o rate-limit já foi tratado antes como transitório) e só se nenhuma
 * tentativa anterior da MESMA chamada foi ambígua. Fault de servidor (`SOAP-ENV:Server…`, "Internal Server Error"),
 * faultcode ausente ou desconhecido → NÃO definitivo (o efeito pode ter ocorrido). Allowlist, nunca denylist.
 */
export function faultDefinitivoOmie(input: { faultcode: unknown; envioAnteriorAmbiguo: boolean }): boolean {
  if (input.envioAnteriorAmbiguo) return false;
  const codigo = typeof input.faultcode === "string" ? input.faultcode.trim() : "";
  return /^SOAP-ENV:Client-\d+$/.test(codigo);
}

/**
 * Corpo da resposta do Omie que não é objeto JSON (`null` literal, número, array) não prova nada — nem fim, nem
 * ausência, nem sucesso. Antes o `result.faultstring` lançava TypeError por acaso; agora lança de propósito, com
 * mensagem (Codex 2026-12-13, P1: sem isto o `null` atravessava o wrapper como "resposta válida vazia").
 */
export function exigirObjetoOmie(result: unknown, conta: string): asserts result is Record<string, unknown> {
  if (result === null || typeof result !== "object" || Array.isArray(result)) {
    throw new Error(`Erro Omie Vendas (${conta}): resposta sem objeto JSON (${result === null ? "null" : typeof result})`);
  }
}

/**
 * Fault MUDO do Omie: `faultcode` não-vazio sem `faultstring`. Devolve o faultcode, ou `null` quando não é esse caso
 * (sem faultcode, ou COM faultstring — essa segue o ramo textual do wrapper). O wrapper reconhecia fault só pela
 * `faultstring`: o mudo passava como resposta válida e nas listagens o array ausente/vazio virava "fim dos dados"
 * (produtos/estoque/tint/pedidos) e o lookup estrito lia ausência de cliente (Codex adversarial 2026-12-13, P1 ×3).
 * O código NUNCA passa pelos classificadores textuais (EOF/transitório/definitivo): sem o texto não há prova de fim,
 * de recusa nem de ausência de efeito — o wrapper lança Error comum (leitura) ou escrita indeterminada (Codex 2ª rodada).
 */
export function faultMudoOmie(result: { faultstring?: unknown; faultcode?: unknown }): string | null {
  if (result.faultstring) return null;
  const codigo = result.faultcode == null ? "" : String(result.faultcode).trim();
  return codigo ? codigo.slice(0, 100) : null;
}

/**
 * P2-4: o Omie RESPONDEU com recusa (faultstring não-transitória, ou `codigo_status` ≠ 0) e nenhuma tentativa
 * anterior da mesma chamada foi ambígua — a chamada não teve efeito. É o que separa "o Omie recusou o cabeçalho,
 * nada mudou" (libera a posse) de "não sei se gravou" (divergente). Mesma mensagem do `Error` de antes.
 */
export class FaultDefinitivoOmie extends Error {
  constructor(mensagem: string) {
    super(mensagem);
    this.name = "FaultDefinitivoOmie";
  }
}

/** Resposta de `pedido_edicao_omie_resolver_com_recibo`. Forma desconhecida LANÇA (nunca vira "resolvida"). */
export function desfechoDaLiberacao(resp: unknown): "resolvida" | "nada_a_resolver" {
  const r = (resp as { resultado?: unknown } | null)?.resultado;
  if (r === "resolvida" || r === "nada_a_resolver") return r;
  throw new Error(`Liberação recusada: resposta inesperada ao gravar o recibo (${JSON.stringify(resp ?? null)}).`);
}

/** Item como a conferência compara: SKU, quantidade e preço na 4ª casa. */
type ItemComparavel = { omie_codigo_produto?: unknown; quantidade?: unknown; valor_unitario?: unknown };
type ItemVivoComparavel = { produto?: { codigo_produto?: unknown; quantidade?: unknown; valor_unitario?: unknown } | null } | null | undefined;

let linhasIlegiveis = 0;
/**
 * Centavos EXATOS da linha como pedaço de chave de comparação. Ilegível (NaN: fora do inteiro seguro, ou operando que
 * não é número) vira um token ÚNICO, que não casa com nada — `"NaN" === "NaN"` faria duas linhas que ninguém sabe
 * valorar passarem por iguais (Codex, fatia dos escritores, P2).
 */
function centavosDaChave(quantidade: number, preco: number): string {
  const c = centavosDaLinhaExata(quantidade, preco);
  return Number.isFinite(c) ? String(c) : `ilegivel#${++linhasIlegiveis}`;
}

/** SKU, quantidade, preço na 4ª casa E os centavos exatos da linha: na 4ª casa, 1,0229 × 1,080262 (R$ 1,10) e
 *  1,0229 × 1,080263 (R$ 1,11) assinavam igual e a confirmação final aceitava o total errado (Codex, fatia dos
 *  escritores, P1). */
function assinatura(itens: ReadonlyArray<{ sku: unknown; quantidade: unknown; preco: unknown }>): string {
  return itens
    .map((i) => `${Number(i.sku)}:${Number(i.quantidade)}:${Number(i.preco).toFixed(4)}:${centavosDaChave(Number(i.quantidade), Number(i.preco))}`)
    .sort()
    .join("|");
}

/** Assinatura dos itens do APP (a tela ou o recibo local `sales_orders.items`). A MESMA régua da conferência final
 *  do `alterar_pedido` (antes um closure em index.ts) — uma só fonte para as duas pontas. */
export function assinaturaDosItensLocais(itens: ReadonlyArray<ItemComparavel>): string {
  return assinatura(itens.map((i) => ({ sku: i.omie_codigo_produto, quantidade: i.quantidade, preco: i.valor_unitario })));
}

/** Assinatura dos itens VIVOS do PV, como o ConsultarPedido os devolve (`det[].produto`). */
export function assinaturaDosItensVivos(det: ReadonlyArray<ItemVivoComparavel>): string {
  return assinatura(det.map((d) => {
    const prod = d?.produto ?? {};
    return { sku: prod.codigo_produto, quantidade: prod.quantidade, preco: prod.valor_unitario };
  }));
}

/** Número de verdade: `number` finito ou texto numérico. Booleano, null, "" e objeto NÃO são número — `Number(true)` = 1 e
 *  `Number(null)` = 0 fariam uma leitura ilegível parecer igual (Codex, desenho da leva 11). */
const finito = (v: unknown): boolean => typeof v === "number" ? Number.isFinite(v) : (typeof v === "string" && v.trim() !== "" && Number.isFinite(Number(v)));
const itemLegivel = (sku: unknown, quantidade: unknown, preco: unknown): boolean =>
  finito(sku) && Number(sku) > 0 && finito(quantidade) && Number(quantidade) > 0 && finito(preco) && Number(preco) >= 0;

/** Recibo local (`sales_orders.items`) legível: lista não vazia, todo item com SKU, quantidade positiva e preço. */
export function baselineLegivel(items: unknown): items is ItemComparavel[] {
  return Array.isArray(items) && items.length > 0 && items.every((i) => {
    const it = i as ItemComparavel | null;
    return it != null && typeof it === "object" && itemLegivel(it.omie_codigo_produto, it.quantidade, it.valor_unitario);
  });
}

/** Leitura do Omie legível: ≥ 1 item, todo item com SKU, quantidade positiva e preço (ver `finito`). */
export function itensVivosLegiveis(det: ReadonlyArray<ItemVivoComparavel>): boolean {
  return det.length > 0 && det.every((d) => {
    const prod = d?.produto;
    return prod != null && itemLegivel(prod.codigo_produto, prod.quantidade, prod.valor_unitario);
  });
}

/** Chave de comparação: SKU, quantidade, preço na 4ª casa E o valor da LINHA em centavos — a 4ª casa sozinha
 *  escondia centavos (1000 × 1,23456 = 1.234,56 × 1000 × 1,2346 = 1.234,60; Codex, diff da leva 11). */
function chaveDaLinha(sku: unknown, quantidade: unknown, preco: unknown): string {
  const q = Number(quantidade);
  const p = Number(preco);
  return `${Number(sku)}:${q}:${p.toFixed(4)}:${centavosDaChave(q, p)}`;
}

/** Os itens da tela são os do recibo (SKU, quantidade, preço, valor da linha — e a cor, QUANDO a tela a informa)? Então
 *  a edição é SÓ de cabeçalho e não exclui/reinclui nada no Omie: uma correção feita no Omie entre a leitura e a mutação
 *  não é apagada — a conferência final a acusa e a tentativa fica divergente (Codex, desenho da leva 11).
 *  Cor: a tela omite o nome quando o item não tem `tint_cor_id` (o recibo relido pode ter só o nome), então tela SEM cor
 *  não é troca de cor; tela COM cor diferente da do recibo é (Codex, diff da leva 11). */
export function itensIguaisAoRecibo(input: { tela: ReadonlyArray<ItemComparavel & { tint_cor_id?: unknown; tint_nome_cor?: unknown }>; recibo: unknown }): boolean {
  if (!baselineLegivel(input.recibo) || input.tela.length !== input.recibo.length) return false;
  const texto = (v: unknown) => (typeof v === "string" && v.trim() !== "" ? v.trim() : null);
  type Cor = { id: string | null; nome: string | null };
  const sobra = new Map<string, Cor[]>();
  for (const r of input.recibo as Array<ItemComparavel & { tint_cor_id?: unknown; tint_nome_cor?: unknown }>) {
    const k = chaveDaLinha(r.omie_codigo_produto, r.quantidade, r.valor_unitario);
    sobra.set(k, [...(sobra.get(k) ?? []), { id: texto(r.tint_cor_id), nome: texto(r.tint_nome_cor) }]);
  }
  for (const t of input.tela) {
    if (!itemLegivel(t.omie_codigo_produto, t.quantidade, t.valor_unitario)) return false;
    const k = chaveDaLinha(t.omie_codigo_produto, t.quantidade, t.valor_unitario);
    const candidatos = sobra.get(k);
    if (!candidatos || candidatos.length === 0) return false;
    const id = texto(t.tint_cor_id);
    const nome = texto(t.tint_nome_cor);
    // Tela sem cor casa com qualquer candidato; com cor, só com o de MESMA cor (id e nome que ela informar).
    const i = candidatos.findIndex((c) => (id === null || c.id === id) && (nome === null || c.nome === nome));
    if (i < 0) return false;
    candidatos.splice(i, 1);
  }
  return true;
}

/**
 * Leva 11 (revisão final Codex, P1): a edição EXCLUI os itens vivos do PV e REINCLUI os da tela. Se o PV mudou no
 * Omie depois que o app o gravou (financeiro corrigiu o preço, alguém trocou a quantidade), salvar só a observação
 * desfaria essa correção em silêncio. Antes da 1ª mutação, os itens VIVOS têm de ser os do recibo local (o baseline
 * que a tela abriu). Divergiu → recusa; o app não aprende o PV do Omie, então recarregar não resolve: altera-se no Omie.
 * Baseline ilegível também recusa — sem ele não há como provar que nada mudou (ausente ≠ igual).
 */
export function vereditoItensVivosEdicao(input: { baseline: unknown; vivos: ReadonlyArray<ItemVivoComparavel> }): VereditoEdicao {
  const base = input.baseline;
  if (!baselineLegivel(base)) {
    return {
      permitido: false,
      bloqueio: "pv_mudou_no_omie",
      motivo: "não consegui ler os itens que o app gravou para este pedido, então não dá para provar que o pedido no Omie " +
        "não mudou — nada foi alterado. Altere direto no Omie.",
    };
  }
  if (!itensVivosLegiveis(input.vivos)) {
    return {
      permitido: false,
      bloqueio: "pv_mudou_no_omie",
      motivo: "o Omie devolveu itens do pedido sem código, quantidade ou preço legível, então não dá para provar que o " +
        "pedido não mudou — nada foi alterado. Tente de novo; se persistir, altere direto no Omie.",
    };
  }
  const local = base.map((i) => chaveDaLinha(i.omie_codigo_produto, i.quantidade, i.valor_unitario)).sort().join("|");
  const vivo = input.vivos.map((d) => chaveDaLinha(d?.produto?.codigo_produto, d?.produto?.quantidade, d?.produto?.valor_unitario))
    .sort().join("|");
  if (local !== vivo) {
    return {
      permitido: false,
      bloqueio: "pv_mudou_no_omie",
      motivo: "o pedido mudou no Omie desde que o app o gravou (itens, quantidades ou preços) — salvar daqui desfaria " +
        "essa mudança. Nada foi alterado. Altere direto no Omie.",
    };
  }
  return { permitido: true };
}

/**
 * #4427 (latente #9 da revisão Codex da leva 11): a releitura FINAL da edição conferia itens e desconto, mas não o PRAZO.
 * Numa edição só de prazo, o app gravaria como confirmada a parcela PEDIDA mesmo que o Omie tivesse gravado (e devolvido)
 * outra — e o cupom e o /sales/print tiram o "Prazo" de `cabecalho.codigo_parcela`. Agora a parcela relida tem de ser a
 * enviada no `AlterarPedidoVenda`. Mesma régua do resto do fluxo (texto aparado, sem normalizar zeros: "001" ≠ "1" é
 * divergência, não igualdade presumida). Releitura SEM parcela legível também falha: ausente ≠ igual (a irmã
 * `cabecalhoDaReleitura` recusa o mesmo caso). O Omie já foi mutado, então quem chama LANÇA e a posse sai divergente.
 */
export type VereditoParcelaReleitura =
  | { confirmada: true }
  | { confirmada: false; ramo: "parcela_releitura_ausente" | "parcela_releitura_divergente"; motivo: string };

export function vereditoParcelaReleitura(input: { enviada: string; relida: unknown }): VereditoParcelaReleitura {
  const enviada = input.enviada.trim();
  const relida = typeof input.relida === "string" ? input.relida.trim() : "";
  if (relida === "") {
    return {
      confirmada: false,
      ramo: "parcela_releitura_ausente",
      motivo: "Pedido ALTERADO no Omie, mas a leitura de confirmação veio sem a condição de pagamento — não dá para provar " +
        `que o prazo ficou o enviado (${enviada}). O registro local NÃO foi gravado. Confira o pedido no Omie e NÃO re-salve sem recarregar.`,
    };
  }
  if (relida !== enviada) {
    return {
      confirmada: false,
      ramo: "parcela_releitura_divergente",
      motivo: `Pedido ALTERADO no Omie, mas a condição de pagamento gravada lá (${relida}) não é a enviada (${enviada}). ` +
        "O registro local NÃO foi gravado. Confira o prazo do pedido no Omie e NÃO re-salve sem recarregar.",
    };
  }
  return { confirmada: true };
}
