export interface CheckoutEnvelope {
  checkoutId: string; fingerprint: string; committed: boolean;
  // Metadata da ponte CONGELADA na criação (Fase 1): nunca lida ao vivo no submit.
  customerUserId?: string | null; origem?: string | null; atendimentoId?: string | null;
  /** A1 (rodada 2): OS de Afiação já confirmada NESTE envelope. A fp só cobre PRODUTO, então o
   *  reenvio (falha parcial, "Tentar novamente" do ATP, backorder) reusaria o envelope e
   *  recriaria a OS — o Omie não deduplica. Presente = pular o bloco Afiação. */
  afiacaoOs?: MarcaOsAfiacao | null;
  /** Follow-up Codex do #4042: a edge da OS foi chamada neste envelope sem confirmação chegar
   *  (a OS pode existir no Omie). Limpa quando a marca `afiacaoOs` é gravada. */
  afiacaoPendente?: boolean;
}

/** O que foi confirmado da OS de Afiação: quais ferramentas/serviços (assinatura) e o nº da OS. */
export interface MarcaOsAfiacao {
  assinatura: string;
  numero: string | null;
  /** Follow-up do #4068: observação (`cObsOS`, com o horário da coleta) que FOI na OS confirmada.
   *  Fora da assinatura de propósito (mudá-la não justifica 2ª OS) — serve só para AVISAR que a OS
   *  ficou com a antiga. `null`/ausente = desconhecida (OS reconciliada, marca antiga) → não avisa. */
  observacao?: string | null;
}

/**
 * Aviso do atalho "OS já enviada" quando a observação/horário do carrinho mudou depois da OS existir:
 * o reenvio NÃO a atualiza (a assinatura idempotente não inclui `notes` — de propósito, para não
 * duplicar a OS), e o "já enviada" seco fazia a vendedora achar que o horário novo tinha ido.
 * `null` = nada a avisar (igual, ou a observação da OS é desconhecida). Vai como AVISO não-bloqueante,
 * nunca dentro de `results` (Codex P2: `results` vira o "Nº" do cupom e a linha do WhatsApp).
 */
export function avisoOsAfiacaoDesatualizada(marca: MarcaOsAfiacao, observacaoAtual: string): string | null {
  if (typeof marca.observacao !== 'string' || marca.observacao === observacaoAtual) return null;
  const os = marca.numero ? `A OS ${marca.numero}` : 'A OS de Afiação';
  return `${os} já estava no Omie e NÃO foi atualizada: o horário/observação novos não foram para ela. Ajuste direto no Omie.`;
}

/** Assinatura estável (ordem-independente) da OS de afiação: ferramenta + serviço + quantidade por
 *  item, mais forma de pagamento e entrega (vão na OS — trocar depois deixaria o comprovante
 *  diferente do Omie; Codex P1). Observação/foto não entram: mudá-las não justifica uma 2ª OS. */
export function assinaturaServicosAfiacao(
  itens: ReadonlyArray<{ userToolId: string; codigoServico: number | string | null | undefined; quantity: number; preco?: number | null }>,
  condicoes: { pagamento: string | null | undefined; entrega: string | null | undefined },
): string {
  // Preço em centavos (Codex P1 do follow-up): o atalho "já enviada" pulava a edge mesmo com o preço
  // da afiação alterado — o comprovante sairia com um valor que a OS do Omie não tem. Marca antiga
  // (sem preço) deixa de casar → afiacao_divergente: fail-closed, o vendedor confere no Omie.
  const preco = (p: number | null | undefined) => (p === null || p === undefined || !Number.isFinite(p) ? '-' : String(Math.round(p * 100)));
  const linhas = itens.map(i => `${i.userToolId}:${i.codigoServico ?? '-'}:${i.quantity}:${preco(i.preco)}`).sort().join('|');
  return `${linhas}#pg=${condicoes.pagamento ?? '-'}#ent=${condicoes.entrega ?? '-'}`;
}
export type CheckoutDecision = 'reuse' | 'new' | 'conflict';

/** Impressão digital estável do pedido de PRODUTO (cliente + itens oben/colacor). Ordem-independente.
 *  unit_price é normalizado com toFixed(2) para evitar falso conflito por ruído de representação float
 *  (ex.: 30.5 vs 30.500000001). Mudança REAL de preço em centavos ainda muda a fp. */
export function computeCheckoutFingerprint(
  customerKey: string,
  items: ReadonlyArray<{ account: string; omie_codigo_produto: number | string; quantity: number; unit_price: number }>,
): string {
  const sig = items.map(i => `${i.account}:${i.omie_codigo_produto}:${i.quantity}:${i.unit_price.toFixed(2)}`).sort().join('|');
  return `${customerKey}#${sig}`;
}

/**
 * Decide o que fazer com o envelope persistido dada a impressão digital atual:
 *  - sem envelope                       → 'new'
 *  - mesma fp                           → 'reuse'    (retry do MESMO pedido — com ou sem commit)
 *  - fp diferente E ainda não committed → 'new'      (mudou o pedido antes de qualquer envio)
 *  - fp diferente E já committed        → 'conflict' (há um envio pendente de OUTRO carrinho;
 *                                                      não criar em silêncio → avisar)
 */
export function decideCheckoutEnvelope(stored: CheckoutEnvelope | null, fingerprint: string): CheckoutDecision {
  if (!stored) return 'new';
  if (stored.fingerprint === fingerprint) return 'reuse';
  if (stored.committed) return 'conflict';
  return 'new';
}

/**
 * 2.2 · B8 (P1, revisão integrada Fable): o que o envio faz com a decisão do envelope.
 *  - `conflict` FORA do recibo (gate desligado, autoatendimento) → `barrar`: o aviso antigo; sem o recibo, nada no
 *    servidor resolve a tentativa anterior e reusar o checkoutId com outro carrinho não tem quem decida.
 *  - `conflict` PELO recibo → `reusar_em_conflito`: o MESMO checkoutId (o mesmo rascunho, a mesma chave PV_<id>) com o
 *    carrinho novo. Quem decide é o `preparar_envio` (resolver_antes → resolver_recibo pela edge → sem efeito provado
 *    envia o novo; documento no Omie recusa com "já está no Omie"). Barrar aqui era o beco: a única saída oferecida
 *    ("limpe o cliente") apagava o envelope e abria outro rascunho, com outra chave — o 2º PV com o 1º vivo.
 */
export type PassoDoEnvelope = 'barrar' | 'novo' | 'reusar' | 'reusar_em_conflito';
export function passoDoEnvelope(decision: CheckoutDecision, viaRecibo: boolean): PassoDoEnvelope {
  if (decision === 'new') return 'novo';
  if (decision === 'reuse') return 'reusar';
  return viaRecibo ? 'reusar_em_conflito' : 'barrar';
}

/** Identidade do cliente no momento do envio — o que entra na chave do fingerprint. */
export interface IdentidadeClienteCheckout {
  /** Usuário local CONFIRMADO do cliente (8.2: o staff só envia com ele). */
  customerUserId: string | null | undefined;
  /** Vínculo vindo da linha da busca (mapa em lote) — pode faltar numa seleção e vir na outra. */
  localUserId: string | null | undefined;
  /** Código Omie (Oben) do cliente selecionado; 0 = não identifica ninguém. */
  codigoCliente: number | null | undefined;
}

const textoOuNulo = (v: string | null | undefined): string | null => (typeof v === 'string' && v.trim() ? v.trim() : null);
const codigoOuNulo = (c: number | null | undefined): string | null =>
  (typeof c === 'number' && Number.isSafeInteger(c) && c > 0 ? String(c) : null);

/**
 * Chaves do cliente no fingerprint (Codex r5 do #4236, defeito 2). A chave antiga era
 * `local_user_id || codigo_cliente`: na 1ª seleção o mapa em lote podia não trazer o vínculo (o id
 * vinha depois, por mapa/documento → chave = código); numa nova seleção o mapa trazia → chave = UUID.
 * Mesmo cliente, mesmos itens → `conflict`, cuja saída (limpar o cliente) perde a proteção do 2º PV.
 *
 *  - `canonica`: a do envelope NOVO — o usuário CONFIRMADO (estável entre seleções); sem ele, a regra
 *    antiga (autoatendimento/legado).
 *  - `aliases`: as outras formas com que um envelope JÁ persistido pode ter sido gravado para ESTE
 *    cliente — o código Oben (> 0) e o `local_user_id` só quando ele É o confirmado (um vínculo
 *    divergente do confirmado não é prova de ser o mesmo cliente → não vira alias).
 * UUID e inteiro positivo não colidem entre si; código 0 nunca entra (não identifica ninguém).
 */
export function chavesClienteCheckout(id: IdentidadeClienteCheckout): { canonica: string; aliases: string[] } {
  const confirmado = textoOuNulo(id.customerUserId);
  const vinculo = textoOuNulo(id.localUserId);
  const codigo = codigoOuNulo(id.codigoCliente);
  const canonica = confirmado ?? vinculo ?? codigo ?? '';
  const aliases = [vinculo === confirmado ? vinculo : null, codigo].filter(
    (k): k is string => k !== null && k !== canonica,
  );
  return { canonica, aliases: [...new Set(aliases)] };
}

/** A parte dos ITENS da fp (`<chave>#<itens>`): chave é UUID ou inteiro, nunca contém `#`. */
const itensDaFingerprint = (fp: string): string | null => {
  const i = fp.indexOf('#');
  return i < 0 ? null : fp.slice(i + 1);
};

/**
 * Decide o envelope pelo cliente (chave estável + formato antigo). Devolve a decisão e a fp a gravar
 * num envelope NOVO (sempre a canônica). Ordem, toda fail-closed (na dúvida cai na regra de sempre:
 * `conflict` se committed — nunca reusa o checkoutId de outro cliente):
 *  1. o envelope congelou OUTRO usuário (`customerUserId` da criação ≠ o confirmado agora) → nunca
 *     reusa, nem por fp igual (Codex r1 do #4271: a chave antiga e o titular eram campos distintos);
 *  2. mesma fp canônica → reuse;
 *  3. o envelope congelou ESTE usuário e os itens batem → reuse, qualquer que seja a chave antiga (o
 *     código Oben pode faltar na seleção de agora — cliente reaberto pelo 360, PV só da Colacor);
 *  4. envelope sem usuário congelado (legado) → reuse só por alias (código Oben > 0 / vínculo igual).
 */
export function decidirEnvelopeDoCliente(
  stored: CheckoutEnvelope | null,
  id: IdentidadeClienteCheckout,
  items: Parameters<typeof computeCheckoutFingerprint>[1],
): { decision: CheckoutDecision; fingerprint: string } {
  const { canonica, aliases } = chavesClienteCheckout(id);
  const fingerprint = computeCheckoutFingerprint(canonica, items);
  if (!stored) return { decision: 'new', fingerprint };
  const semReuso: CheckoutDecision = stored.committed ? 'conflict' : 'new';
  const congelado = textoOuNulo(stored.customerUserId ?? null);
  const atual = textoOuNulo(id.customerUserId);
  if (congelado !== null && congelado !== atual) return { decision: semReuso, fingerprint };
  if (stored.fingerprint === fingerprint) return { decision: 'reuse', fingerprint };
  if (congelado !== null) {
    const mesmosItens = itensDaFingerprint(stored.fingerprint) === itensDaFingerprint(fingerprint);
    return { decision: mesmosItens ? 'reuse' : semReuso, fingerprint };
  }
  if (aliases.some(k => computeCheckoutFingerprint(k, items) === stored.fingerprint)) {
    return { decision: 'reuse', fingerprint };
  }
  return { decision: semReuso, fingerprint };
}

/**
 * Ciclo de vida ÚNICO envelope × rascunho (follow-up Codex do #4042). O envelope só existe enquanto
 * há um envio amarrado (o sucesso TOTAL o zera); se ele sobrevive ao descarte do rascunho, o
 * próximo pedido IDÊNTICO sai como 'reuse' ("já enviado") e não é criado. Então o descarte com
 * envelope presente pede confirmação e zera os dois; sem envelope, descarta direto.
 */
/** Item do carrinho como a fingerprint o enxerga (estrutural — o service não importa tipos do hook). */
export type ItemCarrinhoParaFingerprint = {
  type: string;
  account?: string;
  quantity?: number;
  unit_price?: number;
  product?: { omie_codigo_produto?: number | string | null };
};

/** A MESMA montagem dos itens da fp no envio e na trava de reprecificação (P0-5 do #4271): só produto
 *  Oben/Colacor entra. A fp é ordem-independente (computeCheckoutFingerprint ordena). */
export function itensDaFingerprintDoCarrinho(
  cart: ReadonlyArray<ItemCarrinhoParaFingerprint>,
): Array<{ account: string; omie_codigo_produto: number | string; quantity: number; unit_price: number }> {
  return cart
    .filter(c => c.type === 'product' && (c.account === 'oben' || c.account === 'colacor'))
    .map(c => ({
      account: c.account as string,
      omie_codigo_produto: c.product?.omie_codigo_produto as number | string,
      quantity: c.quantity as number,
      unit_price: c.unit_price as number,
    }));
}

/**
 * P0-5 (follow-up Codex do #4271): o carrinho na tela É o envio pendente — o envelope está comprometido
 * e os itens (produto, quantidade, preço) batem com os que foram enviados. Então nada automático pode
 * mexer no preço: a reprecificação mudaria a fp, o reenvio viraria `conflict` e a saída oferecida
 * (limpar o cliente) apagaria o envelope → 2º PV. Compara só os ITENS, não a chave do cliente: durante
 * a (re)seleção o usuário fica nulo por um instante e o preço de tabela já chega — a trava não pode
 * piscar ali. Carrinho vazio nunca é envio pendente.
 */
export function carrinhoEhEnvioPendente(
  stored: CheckoutEnvelope | null,
  items: Parameters<typeof computeCheckoutFingerprint>[1],
): boolean {
  if (!stored?.committed || items.length === 0) return false;
  const doEnvelope = itensDaFingerprint(stored.fingerprint);
  return doEnvelope !== null && doEnvelope === itensDaFingerprint(computeCheckoutFingerprint('', items));
}

// ── Disco (localStorage) ── extraído do hook para ser testável com `setItem` falhando (P0-7 do #4271).
// Envelope por TITULAR (r3 do Codex no #4271 + P0-6 multi-aba): o disco guarda uma LISTA de envelopes
// (um por envio pendente), não uma vaga única. Antes, selecionar B com o envelope de A na vaga e sair
// por "Trocar e limpar"/"Descartar mesmo assim" apagava a proteção de A; e uma 2ª aba, com o envelope
// lido só na montagem, decidia `new` (2º PV) ou apagava o envelope da 1ª. Agora cada decisão relê o
// disco, escolhe o envelope DO cliente e cada remoção tira só o próprio checkoutId.
/** Chave da vaga única (formato antigo). Continua LIDA (envelopes gravados antes do Publish, abas no
 *  build anterior — o SW só troca quando o cliente clica) e espelhada com o último envelope gravado
 *  (rollback do front não perde a proteção). Nunca é a fonte única. */
export const CHECKOUT_ENV_KEY = 'unified_order_checkout_env';
export const CHECKOUT_ENVS_KEY = 'unified_order_checkout_envs';

const ehEnvelope = (v: unknown): v is CheckoutEnvelope =>
  !!v && typeof v === 'object'
  && typeof (v as CheckoutEnvelope).checkoutId === 'string' && (v as CheckoutEnvelope).checkoutId !== ''
  && typeof (v as CheckoutEnvelope).fingerprint === 'string';

const lerJson = (chave: string): unknown => {
  const r = localStorage.getItem(chave);
  return r ? JSON.parse(r) : null;
};

/** Todos os envelopes no disco (lista v2 + a vaga antiga, sem repetir checkoutId). Ilegível = vazio. */
export function lerEnvelopesDoDisco(): CheckoutEnvelope[] {
  if (typeof localStorage === 'undefined') return [];
  const lista: CheckoutEnvelope[] = [];
  try {
    const v2 = lerJson(CHECKOUT_ENVS_KEY);
    if (Array.isArray(v2)) lista.push(...v2.filter(ehEnvelope));
  } catch { /* lista corrompida: a vaga antiga ainda pode proteger */ }
  try {
    const antigo = lerJson(CHECKOUT_ENV_KEY);
    if (ehEnvelope(antigo) && !lista.some(e => e.checkoutId === antigo.checkoutId)) lista.push(antigo);
  } catch { /* idem */ }
  return lista;
}

const lerListaV2 = (): CheckoutEnvelope[] => {
  try { const v = lerJson(CHECKOUT_ENVS_KEY); return Array.isArray(v) ? v.filter(ehEnvelope) : []; } catch { return []; }
};

/** Grava (insere ou substitui pelo checkoutId) UM envelope, sem tocar nos dos outros clientes/abas.
 *  true = a lista v2 foi gravada (ou não há storage). false = o navegador recusou (cota cheia, dados do
 *  site bloqueados): o envelope NÃO protege nada. O espelho na vaga antiga é melhor-esforço. */
export function gravarEnvelopeNoDisco(e: CheckoutEnvelope): boolean {
  if (typeof localStorage === 'undefined') return true;
  try {
    // A base inclui a VAGA ANTIGA (revisão adversarial, P0): o espelho abaixo a sobrescreve — um envelope
    // que só existia lá (gravado antes do Publish / por aba no build velho) é migrado para a lista, não perdido.
    const lista = lerEnvelopesDoDisco().filter(x => x.checkoutId !== e.checkoutId);
    localStorage.setItem(CHECKOUT_ENVS_KEY, JSON.stringify([...lista, e]));
  } catch {
    return false; // quota / bloqueado
  }
  try { localStorage.setItem(CHECKOUT_ENV_KEY, JSON.stringify(e)); } catch { /* espelho: melhor-esforço */ }
  return true;
}

/** Remove SÓ o envelope deste checkoutId (lista e, se for ele, a vaga antiga). Os de outros clientes e
 *  de outras abas ficam. */
export function removerEnvelopeDoDisco(checkoutId: string): void {
  if (typeof localStorage === 'undefined') return;
  let resto: CheckoutEnvelope[] = [];
  try {
    const lista = lerListaV2();
    resto = lista.filter(x => x.checkoutId !== checkoutId);
    if (resto.length !== lista.length) {
      if (resto.length) localStorage.setItem(CHECKOUT_ENVS_KEY, JSON.stringify(resto));
      else localStorage.removeItem(CHECKOUT_ENVS_KEY);
    }
  } catch { /* bloqueado: nada a remover que alguém leia */ }
  try {
    const antigo = lerJson(CHECKOUT_ENV_KEY);
    if (!ehEnvelope(antigo) || antigo.checkoutId === checkoutId) {
      // Re-espelha um comprometido que sobrou (rollback/build velho continua vendo um envio pendente).
      const proximo = [...resto].reverse().find(x => x.committed);
      if (proximo) localStorage.setItem(CHECKOUT_ENV_KEY, JSON.stringify(proximo));
      else localStorage.removeItem(CHECKOUT_ENV_KEY);
    }
  } catch { /* idem */ }
}

/** O disco JÁ guarda este envio comprometido (mesmo checkoutId): um reenvio sai protegido mesmo que a
 *  regravação (fp migrada para a chave canônica) falhe — o checkoutId é o que dá a idempotência. */
export function envioJaProtegidoNoDisco(checkoutId: string): boolean {
  return lerEnvelopesDoDisco().some(e => e.committed && e.checkoutId === checkoutId);
}

/** A chave de cliente da fp (`<chave>#<itens>`). */
const chaveDaFingerprint = (fp: string): string => {
  const i = fp.indexOf('#');
  return i < 0 ? fp : fp.slice(0, i);
};

/**
 * O envelope é DESTE cliente? O titular congelado na criação decide quando existe (o de outro usuário
 * nunca é deste, nem com a mesma chave antiga — Codex r1 do #4271); sem titular congelado (legado), a
 * chave da fp tem de ser a canônica ou um alias do cliente. Sem nenhuma identidade, nada é dele.
 */
function envelopePertenceAoCliente(e: CheckoutEnvelope, id: IdentidadeClienteCheckout): boolean {
  const congelado = textoOuNulo(e.customerUserId ?? null);
  if (congelado !== null) return congelado === textoOuNulo(id.customerUserId);
  const { canonica, aliases } = chavesClienteCheckout(id);
  const chave = chaveDaFingerprint(e.fingerprint);
  return chave !== '' && (chave === canonica || aliases.includes(chave));
}

/** O envelope do cliente na lista: o comprometido primeiro (é o que protege o envio pendente). */
export function envelopeDoCliente(
  lista: ReadonlyArray<CheckoutEnvelope>,
  id: IdentidadeClienteCheckout,
): CheckoutEnvelope | null {
  const dele = lista.filter(e => envelopePertenceAoCliente(e, id));
  return dele.find(e => e.committed) ?? dele[0] ?? null;
}

/**
 * O envelope do cliente DO RASCUNHO (o diálogo de restaurar abre antes de haver cliente na tela).
 * Com titular, só ele decide. Rascunho antigo, sem titular: pelo código Oben (envelope legado) e, por
 * fim, pelos ITENS — o rascunho é gravado com o carrinho EXATO do envio (aoComprometer).
 */
export function envelopeDoRascunho(
  lista: ReadonlyArray<CheckoutEnvelope>,
  r: { codigo: number | null; userId: string | null; cart: ReadonlyArray<ItemCarrinhoParaFingerprint> },
): CheckoutEnvelope | null {
  const titular = textoOuNulo(r.userId);
  if (titular) return envelopeDoCliente(lista, { customerUserId: titular, localUserId: null, codigoCliente: r.codigo });
  const porCodigo = envelopeDoCliente(lista, { customerUserId: null, localUserId: null, codigoCliente: r.codigo });
  if (porCodigo) return porCodigo;
  const itens = itensDaFingerprintDoCarrinho(r.cart);
  return lista.find(e => carrinhoEhEnvioPendente(e, itens)) ?? null;
}

/**
 * A decisão do envio sobre a LISTA do disco. Só os envelopes DESTE cliente contam — o envio pendente de
 * outro cliente não vira mais `conflict` aqui (era a vaga única que obrigava a "limpar o cliente" e
 * apagar a proteção dele). Entre os do cliente: algum casa o carrinho → `reuse` (com ESSE envelope, o
 * checkoutId dele dá a idempotência — inclusive o de OUTRA aba); senão, algum comprometido → `conflict`.
 */
export function decidirEnvelopeNaLista(
  lista: ReadonlyArray<CheckoutEnvelope>,
  id: IdentidadeClienteCheckout,
  items: Parameters<typeof computeCheckoutFingerprint>[1],
): { decision: CheckoutDecision; fingerprint: string; envelope: CheckoutEnvelope | null } {
  const dele = lista.filter(e => envelopePertenceAoCliente(e, id));
  let conflito: CheckoutEnvelope | null = null;
  let fingerprint = decidirEnvelopeDoCliente(null, id, items).fingerprint;
  for (const e of dele) {
    const d = decidirEnvelopeDoCliente(e, id, items);
    fingerprint = d.fingerprint;
    if (d.decision === 'reuse') return { decision: 'reuse', fingerprint, envelope: e };
    if (d.decision === 'conflict' && !conflito) conflito = e;
  }
  return conflito ? { decision: 'conflict', fingerprint, envelope: conflito } : { decision: 'new', fingerprint, envelope: null };
}

export type DescarteRascunho = 'descartar' | 'confirmar';
export function decidirDescarteRascunho(stored: CheckoutEnvelope | null): DescarteRascunho {
  return stored ? 'confirmar' : 'descartar';
}

/**
 * No CLIQUE de "Descartar" (revisão adversarial do #4324, P1-B): o diálogo decidiu o modo no render,
 * mas outra aba pode ter comprometido um envio deste rascunho depois. `storedNoClique` é o envelope
 * relido do disco AGORA; `confirmado` diz se a vendedora já viu e aceitou o "Descartar mesmo assim".
 * Envelope comprometido sem confirmação → não descarta nada: pede a confirmação (2º clique).
 */
export type CliqueDescarte = 'descartar' | 'pedirConfirmacao';
export function decidirCliqueDescarte(storedNoClique: CheckoutEnvelope | null, confirmado: boolean): CliqueDescarte {
  return decidirDescarteRascunho(storedNoClique) === 'confirmar' && !confirmado ? 'pedirConfirmacao' : 'descartar';
}
