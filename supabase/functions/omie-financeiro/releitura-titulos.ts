// v1.35 — RELEITURA DIRIGIDA, SÓ LEITURA (action `reler_titulos`).
//
// Por que existe: entre 30/11 e 02/12 a v1 da ausência removeu do espelho linhas que a varredura paginada não
// viu, sem reler o título (127 das 140 marcas eram falsas). As removidas foram arquivadas em
// `fin_movimentacoes_ausentes`; 19 delas são baixas com id (chave = -nCodBaixa) que NUNCA foram relidas. Esta
// action relê, por `nCodTitulo`, os títulos pedidos e diz, para cada chave arquivada, se a baixa está VIVA no
// Omie, AUSENTE CONFIRMADA ou INCONCLUSIVA, com as linhas cruas como evidência. Não grava nada: nem espelho, nem
// marca, nem log de sync. Restaurar é escrita money-path e decisão do founder, fora daqui.
//
// A RÉGUA NÃO É NOVA: é a própria `confirmarAusencias` de produção (confirmar-ausencia.ts — duas leituras estáveis,
// chaves únicas, âncora de valor no centavo, ótica bancária da candidata, hash nunca confirma, zero na p1 não
// confirma). Revisão Codex de 04/12 (P0): uma régua paralela aqui declarava "apagada" com página repetida, com a
// irmã fechando a contagem, com zero de página contraditória e com a prova de vida vinda na consulta de OUTRO
// título — tudo que as rodadas da confirmação já fecharam. Aqui só muda o efeito: `limparMarcas` não toca o
// banco (no-op).
//
// Veredito por item (precisão > recall; o pior erro é um falso "ausente"):
//  - viva: qualquer linha recebida no PASSE INTEIRO (qualquer título, qualquer leitura,
//    mesmo incoerente) tem a chave — a chave é por empresa+id;
//  - ausente_confirmada: só a chave que a confirmação devolveu em `confirmadas` e que nenhuma linha do passe tem;
//  - inconclusiva: todo o resto (com o desfecho das leituras do título como evidência).
import { type Candidata, confirmarAusencias, idFrouxo, type ResumoConfirmacao } from "./confirmar-ausencia.ts";
import { type Leitura, type MovimentoOmie } from "./refoto-pagto-parcial.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";

/** Teto de títulos distintos e de itens por chamada (cada título = 2 leituras completas no Omie). */
export const RELEITURA_MAX_TITULOS = 20;
export const RELEITURA_MAX_ITENS = 40;

/** `grupo` = `categoria_descricao` da linha arquivada (a ótica bancária: CONTA_CORRENTE_REC | CONTA_CORRENTE_PAG). */
export type ItemReleitura = { titulo: number; chave: string; grupo: string };

const INT8_MIN = -(2n ** 63n);
const INT8_MAX = 2n ** 63n - 1n;

function tituloValido(v: unknown): number | null {
  // SÓ TEXTO de dígitos: um número JSON já chega arredondado pelo `req.json()` ("12345678901.0000001" vira
  // 12345678901 antes de nós — Codex 3ª rodada, P2), e "9007199254740990.5" em texto é recusado pela regex.
  const texto = typeof v === "string" ? v.trim() : "";
  if (!/^[1-9][0-9]{0,14}$/.test(texto)) return null;
  const n = Number(texto);
  return Number.isSafeInteger(n) ? n : null;
}

function chaveValida(v: unknown): string | null {
  const texto = typeof v === "string" ? v.trim() : "";
  if (!/^-?[1-9][0-9]{0,18}$/.test(texto)) return null;
  const b = BigInt(texto);
  return b >= INT8_MIN && b <= INT8_MAX ? texto : null; // omie_ncodmov é bigint
}

/** Valida `itens` do corpo. Lista acima do teto é RECUSADA (400), nunca cortada em silêncio. */
export function validarPedidoReleitura(bruto: unknown): { ok: true; itens: ItemReleitura[] } | { ok: false; erro: string } {
  if (!Array.isArray(bruto) || bruto.length === 0) return { ok: false, erro: "itens: lista não vazia de {titulo, chave, grupo}" };
  if (bruto.length > RELEITURA_MAX_ITENS) return { ok: false, erro: `no máximo ${RELEITURA_MAX_ITENS} itens por chamada (veio ${bruto.length})` };
  const itens: ItemReleitura[] = [];
  const vinculo = new Map<string, string>();
  for (const [i, b] of bruto.entries()) {
    const titulo = tituloValido(b?.titulo);
    if (titulo === null) return { ok: false, erro: `itens[${i}].titulo: inteiro positivo` };
    const chave = chaveValida(b?.chave);
    if (chave === null) return { ok: false, erro: `itens[${i}].chave: bigint em texto (omie_ncodmov)` };
    const grupo = typeof b?.grupo === "string" ? b.grupo.trim() : "";
    if (grupo === "") return { ok: false, erro: `itens[${i}].grupo: categoria_descricao da linha arquivada` };
    // Só a tripla IDÊNTICA é deduplicada. A mesma chave com outro título/grupo é pedido contraditório: descartar a 2ª
    // pulava a leitura do título onde a baixa vive e a 1ª saía "ausente" (Codex 2ª rodada, P0) ⇒ 400.
    const id = `${titulo}|${grupo}`;
    const anterior = vinculo.get(chave);
    if (anterior === id) continue;
    if (anterior !== undefined) return { ok: false, erro: `itens[${i}].chave ${chave}: vinculada a dois títulos/grupos` };
    vinculo.set(chave, id);
    itens.push({ titulo, chave, grupo });
  }
  const titulos = new Set(itens.map((x) => x.titulo));
  if (titulos.size > RELEITURA_MAX_TITULOS) {
    return { ok: false, erro: `no máximo ${RELEITURA_MAX_TITULOS} títulos distintos por chamada (veio ${titulos.size})` };
  }
  return { ok: true, itens };
}

/** Uma leitura de título feita pela confirmação: o desfecho e TODAS as linhas recebidas (evidência crua). */
type LeituraVista<M> = {
  titulo: number;
  desfecho: string;
  linhas: Array<{ chaves: string[] | null; erro_chave?: string | null; movimento: M }>;
};

type Veredito = "viva" | "ausente_confirmada" | "inconclusiva";

type VereditoItem = { titulo: number; chave: string; veredito: Veredito; motivo: string };

export type DepsReleitura<M extends MovimentoOmie> = {
  /** A leitura estrita de UM título (`lerTitulo` sobre `listarPaginaPorTitulo`). */
  lerTitulo: (codigo: number) => Promise<Leitura<M>>;
  /** Chaves do espelho para o movimento (chavesDoMovimentoOmie); lança se o nCodBaixa vier inválido. */
  chavesDe: (m: M) => string[];
  semDatasDe: (m: M) => string;
  duvida: (m: M) => string | null;
  deveParar: () => boolean;
  log?: (msg: string) => void;
};

export type SaidaReleitura<M> = {
  itens: VereditoItem[];
  leituras: LeituraVista<M>[];
  /** O resumo da confirmação de produção, sem retoque (titulos_instaveis, titulos_duvidosos, interrompido…). */
  confirmacao: ResumoConfirmacao;
};

function chavesSeguras<M>(chavesDe: (m: M) => string[], m: M): { chaves: string[] | null; erro_chave?: string | null } {
  try {
    return { chaves: chavesDe(m) };
  } catch (e) {
    return { chaves: null, erro_chave: mensagemDeErro(e) };
  }
}

/** Relê pela régua da confirmação, sem efeito. Nunca lança (a confirmação também não). */
export async function relerTitulos<M extends MovimentoOmie>(
  itens: readonly ItemReleitura[],
  deps: DepsReleitura<M>,
): Promise<SaidaReleitura<M>> {
  const leituras: LeituraVista<M>[] = [];
  // `marcada: true`: a confirmação trata todas como já marcadas (fila e limpeza). `limparMarcas` aqui é no-op — a
  // viva que ela provar saiu de uma linha já capturada em `leituras`, então o índice abaixo já a tem (falsificado
  // em 04/12: um ramo próprio para as vivas da confirmação ficava verde sabotado — era redundante).
  const candidatas: Candidata[] = itens.map((it) => ({ chave: it.chave, titulo: it.titulo, marcada: true, grupo: it.grupo }));
  const confirmacao = await confirmarAusencias<M>(candidatas, {
    lerTitulo: async (codigo) => {
      const leitura = await deps.lerTitulo(codigo);
      // Todas as linhas recebidas, inclusive as `parciais` de uma leitura que falhou (prova de vida).
      const recebidas = leitura.ok ? leitura.movimentos : leitura.parciais ?? [];
      leituras.push({
        titulo: codigo,
        desfecho: leitura.ok ? "completa" : leitura.motivo,
        linhas: recebidas.map((m) => ({ ...chavesSeguras(deps.chavesDe, m), movimento: m })),
      });
      return leitura;
    },
    chavesDe: deps.chavesDe,
    semDatasDe: deps.semDatasDe,
    duvida: deps.duvida,
    limparMarcas: (chaves) => Promise.resolve(chaves.length),
    deveParar: deps.deveParar,
    log: deps.log,
  }, { maxTitulos: RELEITURA_MAX_TITULOS, semente: 0 });

  // Índice de vida do PASSE INTEIRO (Codex P0-1): a linha pode ter vindo na consulta de outro título.
  const vistaEm = new Map<string, number>();
  for (const l of leituras) {
    for (const linha of l.linhas) {
      // O id FROUXO ("77.0", texto) também prova vida, como na confirmação (Codex 2ª rodada, P1): só veta, nunca confirma.
      const frouxo = idFrouxo(linha.movimento);
      for (const c of [...(linha.chaves ?? []), ...(frouxo ? [frouxo] : [])]) if (!vistaEm.has(c)) vistaEm.set(c, l.titulo);
    }
  }
  const confirmadas = new Set(confirmacao.confirmadas);
  // AUSÊNCIA SÓ EM PEDIDO DE UM TÍTULO (Codex 3ª–6ª rodadas). Cada rodada achou um jeito de o veto CRUZADO entre títulos
  // falhar (título não lido por budget, 2ª leitura parcial, título duvidoso, ótica errada em outro título que só conta
  // em `nao_conferidas`). Remendar não convergia; a saída estrutural é não depender dele: com um título só, o veredito
  // é o da régua de produção sobre o PRÓPRIO título. Pedido de vários títulos serve à 1ª passada (viva | inconclusiva).
  // E, no pedido de um título, toda linha recebida com `nCodTitulo` INTEIRO ESTRITO igual ao pedido: o filtro do
  // `lerTitulo` usa `Number()`, que leva "10.0000000000000001" a 10 (Codex 6ª rodada, P0) — aqui não confiamos nele.
  // Checagens de interrompido/duvidoso/instável/zerado/ótica/2 completas foram falsificadas em 04/12 e ficavam verdes
  // sabotadas: com um título só, a própria confirmação já não põe a chave em `confirmadas` nesses casos.
  const titulosDoPedido = new Set(itens.map((it) => it.titulo));
  const unico = titulosDoPedido.size === 1 ? [...titulosDoPedido][0] : null;
  const identidadeEstrita = leituras.every((l) =>
    l.linhas.every((x) => {
      const t = (x.movimento?.detalhes as { nCodTitulo?: unknown } | null | undefined)?.nCodTitulo;
      return (typeof t === "number" && Number.isSafeInteger(t) && t === l.titulo) ||
        (typeof t === "string" && /^[1-9][0-9]*$/.test(t) && Number(t) === l.titulo);
    })
  );
  const motivoBloqueio = unico === null
    ? "pedido de vários títulos (ausência só em pedido de um título)"
    : !identidadeEstrita
    ? "linha com nCodTitulo não estrito"
    : null;
  const vereditos = itens.map((it): VereditoItem => {
    const base = { titulo: it.titulo, chave: it.chave };
    const desfechosDe = (t: number) => {
      const d = leituras.filter((l) => l.titulo === t).map((l) => l.desfecho);
      return d.length > 0 ? d.join("+") : "nao_lido";
    };
    const evid = desfechosDe(it.titulo);
    const onde = vistaEm.get(it.chave);
    if (onde !== undefined) {
      // O desfecho citado é o do título que TROUXE a linha (Codex 2ª rodada, P2).
      return { ...base, veredito: "viva", motivo: `linha com a chave na leitura do título ${onde} (${desfechosDe(onde)})` };
    }
    if (confirmadas.has(it.chave)) {
      return motivoBloqueio === null
        ? { ...base, veredito: "ausente_confirmada", motivo: `confirmacao (${evid})` }
        : { ...base, veredito: "inconclusiva", motivo: `ausencia_nao_firmada: ${motivoBloqueio} (confirmacao ${evid})` };
    }
    return { ...base, veredito: "inconclusiva", motivo: evid };
  });
  return { itens: vereditos, leituras, confirmacao };
}
