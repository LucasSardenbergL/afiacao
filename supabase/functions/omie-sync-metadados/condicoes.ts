// Catálogo de condições de pagamento (`omie_condicao_pagamento_catalogo`) a partir do ListarParcelas.
// Testes: condicoes_test.ts. O I/O entra injetado pelo index.ts.
//
// Por quê: o catálogo foi carregado uma vez (2026-04-30) e parou. A aprovação de pedido de compra recusa
// condição fora do catálogo ou inativa, então ele parado recusa condição nova e aprova a que saiu do Omie.
//
// O ListarParcelas documenta só código, descrição e número de parcelas: condição que saiu de uso só
// aparece como AUSÊNCIA. Mesma regra de ausentes.ts: só inativa quem faltar em DUAS leituras completas
// de dias seguidos, abaixo do teto. Qualquer dúvida ⇒ não inativa nada.
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { avaliarPagina, proximoTotalPaginas } from "../_shared/omie-paginacao.ts";
import { abrirVarredura, type ConjuntoAnterior, MAX_IDADE_ANTERIOR_MS, MIN_IDADE_ANTERIOR_MS } from "./ausentes.ts";

/** Linha dedicada em `sync_state` (1 escritor: esta edge). */
export const ENTITY_CONDICOES = "condicoes_pagamento";
/** Máximo aceito pelo ListarParcelas (documentação do Omie). */
export const CONDICOES_POR_PAGINA = 50;
const MAX_PAGINAS = 40;

export interface CondicaoLocal {
  codigo: string;
  num_parcelas: number | null;
  ativo: boolean | null;
}
export interface CondicaoOmie {
  codigo: string;
  descricao: string;
  num_parcelas: number | null;
  ativo: boolean;
}
interface LeituraCondicoes {
  condicoes: CondicaoOmie[];
  /** null = a lista é completa; texto = por que não dá para confiar na ausência. */
  incompleta: string | null;
}
type PaginaOmie = Record<string, unknown>;

const texto = (v: unknown): string => (typeof v === "string" || typeof v === "number" ? String(v).trim() : "");

/** `null` quando falta código ou descrição: a linha não é gravada e a leitura deixa de ser completa. */
export function lerCondicao(raw: Record<string, unknown>): CondicaoOmie | null {
  // O código tem 3 caracteres; se vier como número, os zeros à esquerda voltam ("6" seria outra linha).
  const codigo = (texto(raw.nCodigo) || texto(raw.cCodigo)).replace(/^\d{1,2}$/, (d) => d.padStart(3, "0"));
  const descricao = texto(raw.cDescricao);
  if (!codigo || !descricao) return null;
  const n = Number(texto(raw.nParcelas) || NaN);
  return {
    codigo,
    descricao,
    num_parcelas: Number.isSafeInteger(n) && n > 0 ? n : null,
    // Fora da documentação, mas a omie-vendas-sync já o respeita quando vem.
    ativo: raw.cInativo !== "S",
  };
}

/** Lê todas as páginas. Página vazia antes do fim LANÇA; lista curta volta marcada como incompleta. */
async function lerCondicoesOmie(pagina: (n: number) => Promise<PaginaOmie>): Promise<LeituraCondicoes> {
  const porCodigo = new Map<string, CondicaoOmie>();
  let invalidas = 0;
  let declarado = 0;
  let total = 1;
  for (let n = 1; n <= total; n++) {
    const r = await pagina(n);
    total = proximoTotalPaginas(total, r.total_de_paginas as number | undefined, MAX_PAGINAS);
    const itens = Array.isArray(r.cadastros) ? r.cadastros as Array<Record<string, unknown>> : [];
    const veredicto = avaliarPagina(itens.length, n, total);
    if (veredicto === "anomalia") throw new Error(`página ${n}/${total} do ListarParcelas veio vazia antes do fim`);
    if (veredicto === "fim") break;
    const t = Number(r.total_de_registros);
    if (Number.isFinite(t)) declarado = Math.max(declarado, t);
    for (const raw of itens) {
      const c = lerCondicao(raw);
      if (c) porCodigo.set(c.codigo, c);
      else invalidas++;
    }
  }
  const condicoes = [...porCodigo.values()];
  let incompleta: string | null = null;
  if (condicoes.length === 0) incompleta = "ListarParcelas não devolveu condição nenhuma";
  else if (invalidas > 0) incompleta = `${invalidas} condição(ões) sem código ou descrição`;
  else if (declarado <= 0) incompleta = "total_de_registros ausente";
  else if (condicoes.length < declarado) incompleta = `${condicoes.length} condições lidas de ${declarado} declaradas`;
  return { condicoes, incompleta };
}

/** Acima disto a lista é suspeita e nada é inativado. */
export const limiteCondicoesAusentes = (ativas: number): number => Math.max(3, Math.ceil(ativas * 0.05));

function confirmadas(anterior: ConjuntoAnterior | null, agoraMs: number): Set<string> {
  if (!anterior || !Array.isArray(anterior.codigos) || typeof anterior.run_at !== "string") return new Set();
  const idade = agoraMs - Date.parse(anterior.run_at);
  if (!(idade >= MIN_IDADE_ANTERIOR_MS && idade <= MAX_IDADE_ANTERIOR_MS)) return new Set();
  return new Set(anterior.codigos.filter((c): c is string => typeof c === "string"));
}

interface PlanoCondicoes {
  gravar: CondicaoOmie[];
  ausentes: string[];
  inativar: string[];
  /** Ausentes que a próxima leitura pode confirmar; null = nenhum. */
  conjuntoNovo: string[] | null;
  erro: string | null;
}

function planejarCondicoes(args: {
  leitura: LeituraCondicoes;
  locais: readonly CondicaoLocal[];
  anterior: ConjuntoAnterior | null;
  agoraMs: number;
}): PlanoCondicoes {
  const { leitura, locais, anterior, agoraMs } = args;
  const parcelasLocais = new Map(locais.map((l) => [l.codigo, l.num_parcelas]));
  // Número de parcelas ilegível não apaga o que já se sabia.
  const gravar = leitura.condicoes.map((c) => ({
    ...c,
    num_parcelas: c.num_parcelas ?? parcelasLocais.get(c.codigo) ?? null,
  }));
  if (leitura.incompleta) return { gravar, ausentes: [], inativar: [], conjuntoNovo: null, erro: leitura.incompleta };

  const listadas = new Set(leitura.condicoes.map((c) => c.codigo));
  const ativas = locais.filter((l) => l.ativo === true);
  const ausentes = ativas.map((l) => l.codigo).filter((c) => !listadas.has(c)).sort();
  const limite = limiteCondicoesAusentes(ativas.length);
  if (ausentes.length > limite) {
    return {
      gravar,
      ausentes,
      inativar: [],
      conjuntoNovo: null,
      erro: `${ausentes.length} condições ausentes passa do teto de ${limite}: nada inativado`,
    };
  }
  const antes = confirmadas(anterior, agoraMs);
  return { gravar, ausentes, inativar: ausentes.filter((c) => antes.has(c)), conjuntoNovo: ausentes, erro: null };
}

export interface RegistroCondicoes {
  /** `error` é o status que a Sentinela acusa. */
  status: "running" | "complete" | "error";
  erro: string | null;
  gravadas: number;
  metadata: Record<string, unknown>;
}

export interface IoCondicoes {
  agora: () => number;
  pagina: (n: number) => Promise<PaginaOmie>;
  lerAnterior: () => Promise<ConjuntoAnterior | null>;
  lerLocais: () => Promise<CondicaoLocal[]>;
  gravar: (linhas: CondicaoOmie[], quando: string) => Promise<void>;
  /** Só inativa quem ainda está ativo e não foi tocado desde `antesDe`; devolve quem mudou de fato. */
  inativar: (codigos: string[], antesDe: string) => Promise<string[]>;
  registrar: (r: RegistroCondicoes) => Promise<void>;
}

/** Nunca lança: a falha volta no resultado e fica em `sync_state` como `error`. */
export async function sincronizarCondicoes(io: IoCondicoes): Promise<
  { status: "complete" | "error"; gravadas: number; ausentes: string[]; inativadas: string[]; erro: string | null }
> {
  let gravadas = 0;
  let inativadas: string[] = [];
  try {
    const inicio = new Date(io.agora()).toISOString();
    // Invalida o conjunto anterior ANTES de ler o Omie: execução morta no meio não confirma ausência.
    const anterior = await abrirVarredura({
      lerAnterior: io.lerAnterior,
      invalidar: () =>
        io.registrar({ status: "running", erro: null, gravadas: 0, metadata: { codigos: null, run_at: null } }),
    });
    const leitura = await lerCondicoesOmie(io.pagina);
    const plano = planejarCondicoes({ leitura, locais: await io.lerLocais(), anterior, agoraMs: io.agora() });
    if (plano.gravar.length > 0) await io.gravar(plano.gravar, new Date(io.agora()).toISOString());
    gravadas = plano.gravar.length;
    if (plano.inativar.length > 0) inativadas = await io.inativar(plano.inativar, inicio);
    const status = plano.erro ? "error" as const : "complete" as const;
    await io.registrar({
      status,
      erro: plano.erro,
      gravadas,
      metadata: {
        codigos: plano.conjuntoNovo,
        run_at: plano.conjuntoNovo ? new Date(io.agora()).toISOString() : null,
        ausentes: plano.ausentes,
        inativadas,
      },
    });
    return { status, gravadas, ausentes: plano.ausentes, inativadas, erro: plano.erro };
  } catch (e) {
    const erro = mensagemDeErro(e) ?? "erro sem mensagem utilizável";
    try {
      await io.registrar({ status: "error", erro, gravadas, metadata: { codigos: null, run_at: null, inativadas } });
    } catch (e2) {
      console.error("[condicoes] a falha não pôde ser registrada:", e2);
    }
    return { status: "error", gravadas, ausentes: [], inativadas, erro };
  }
}
