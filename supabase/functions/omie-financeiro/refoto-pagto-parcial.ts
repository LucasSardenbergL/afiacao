// Re-foto dirigida dos títulos PAGTO PARCIAL (v1.26) — docs/historico/pagto-parcial-pago-atestado-no-sync.md §P2-1.
//
// O pago atestado do sync (v1.24) e a A1 leem o aberto do Omie na foto mais recente de `fin_movimentacoes`
// e a recusam com mais de 7 dias SP (`foto_velha` → pago NULL, título fora da A1). O incremental de
// movimentos só grava `data_movimento` dos últimos 3 meses; um título cujo último pagamento é mais antigo
// nunca é relido e a foto vence (23 de 49 em 05/12/2026, todas do backfill de 27/11).
//
// Correção: quando um ciclo incremental do sync de movimentos FECHA, reler do Omie SÓ esses títulos com
// `ListarMovimentos` filtrado por `nCodTitulo`, e gravá-los pelo MESMO caminho do incremental (mesma linha,
// mesma chave, mesmo upsert). Nada de presumir que a foto velha "ainda vale": estorno de baixa antiga e
// alteração do documento aparecem porque a foto é lida de novo.
//
// v1.30 — PARA NO FIM DECLARADO, sem pedir a página vazia. Medido no Omie da oben em 02/12 (disparo
// controlado, read-only): com `nCodTitulo`, a p1 traz o título e a p2 as baixas, com `nPagina = nTotPaginas
// = 2` e Σ`nRegistros` = `nTotRegistros` nos títulos lidos; a p3 volta `nTotRegistros: 0` e TRAVA o método
// da conta por 20–30 s (recusa "Já existe uma requisição" a +20 s, aceita a +30 s). Até a v1.29 cada título
// terminava nessa vazia, e o seguinte (ou o 1º, depois da sonda vazia do incremental) caía na trava → 0
// relidos por passe. A declaração só vale com TODA a coerência (`lerTitulo`) — dúvida não grava.
//
// Fail-closed: qualquer dúvida (Omie sem resposta, filtro ignorado, contagem incoerente, paginação além do
// teto) NÃO grava o título — a foto segue velha e a regra de 7 dias o degrada para NULL, como antes. Nunca
// grava parcial: as páginas de um título são juntadas e gravadas de uma vez. Falha do Omie OU resposta
// vazia (que arma a trava) encerra o passe (o resto conta em `adiados`): insistir dentro da trégua renova a
// trava e escala para bloqueio. Nunca LANÇA: o passe é auxiliar; o desfecho vai contado para o `fin_sync_log`.

import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { zeroDeclarado } from "./omie-chamada.ts";

/**
 * Foto mais velha que isto (dias SP) é relida — a partir de 2 dias. < FOTO_MAX_DIAS (7) para sobrar ciclos de
 * folga. v1.30: era 2 (relia só a partir de 3 dias), e uma foto de D só voltava à fila em D+3 — já fora da
 * meta operacional de foto ≤ 2 dias (Codex P1). Com 1, a foto de D é relida em D+2.
 */
export const REFOTO_APOS_DIAS = 1;
/** Teto de páginas por título (medido: 2 — título na p1, baixas na p2). */
export const REFOTO_MAX_PAGINAS = 30;
/** Teto de títulos por passe (dimensionado com folga sobre os ~50 PAGTO PARCIAL de 12/2026). */
export const REFOTO_MAX_TITULOS = 60;

/** Movimento do ListarMovimentos (só o que o passe confere; o resto segue intacto para o gravador). */
export type MovimentoOmie = { detalhes?: { nCodTitulo?: unknown; nCodTitRepet?: unknown } | null };

/**
 * v1.33 — PARCELA IRMÃ. Medido no Omie da colacor em 03/12 (CR 4751581844, read-only): a parcela 1 de um
 * parcelamento usa o próprio código como `nCodTitRepet` do grupo, e o filtro `nCodTitulo` casa o GRUPO — a p1
 * trouxe também a parcela 002/002 (`nCodTitulo` 4751581845, `nCodTitRepet` 4751581844), contada no `nTotRegistros`.
 * Até a v1.32 isso era `filtro_ignorado` em todo passe e a foto do título vencia. Irmã = outro `nCodTitulo` com
 * `nCodTitRepet` IGUAL ao código pedido: entra na conferência da contagem, NUNCA nos movimentos gravados ou
 * confirmados. Qualquer outro título segue invalidando a leitura.
 * Só a RE-FOTO aceita irmã (`aceitarIrmas`). A confirmação de ausência segue estrita (Codex P0, 03/12): lá uma linha
 * de outro título é PROVA DE VIDA por empresa+chave, e descartá-la confirmaria ausência de baixa viva.
 * Código do título tem de ser inteiro POSITIVO declarado — null/""/lixo não é irmã (Codex P1: `Number("")` = 0).
 */
export function ehParcelaIrma(m: MovimentoOmie, codigo: number): boolean {
  const titulo = inteiroDeclarado(m?.detalhes?.nCodTitulo);
  const grupo = inteiroDeclarado(m?.detalhes?.nCodTitRepet);
  return titulo !== null && titulo > 0 && Number.isSafeInteger(titulo) && titulo !== codigo && grupo === codigo;
}

/** Uma página do ListarMovimentos: os movimentos e a declaração de paginação, crua (conferida aqui). */
export type PaginaRefoto<M> = {
  movimentos: M[];
  nPagina?: unknown;
  nTotPaginas?: unknown;
  nRegistros?: unknown;
  nTotRegistros?: unknown;
};

/** A página não começa: não cabe no budget (resfriamento pendente + o fetch inteiro). Não é falha do Omie. */
export const SEM_TEMPO = "sem_tempo" as const;

/** Desfecho da gravação de UM título: linhas gravadas e se a foto da ÓTICA do título (a que a A1 lê) renovou. */
type GravacaoRefoto = { linhas: number; fotoRenovada: boolean };

export type DepsRefoto<M extends MovimentoOmie> = {
  /**
   * Uma página do ListarMovimentos filtrada por título; null = Omie sem resposta após retries; SEM_TEMPO =
   * não começou porque não cabe no budget (conferido ANTES DE CADA PÁGINA, não só antes do título — Codex P1).
   */
  listarPagina: (codigo: number, pagina: number) => Promise<PaginaRefoto<M> | null | typeof SEM_TEMPO>;
  /** Grava os movimentos de UM título pelo caminho do incremental. */
  gravar: (codigo: number, movimentos: M[]) => Promise<GravacaoRefoto>;
  /** true = parar antes do próximo título (budget de tempo). */
  deveParar: () => boolean;
  log?: (msg: string) => void;
};

export type ResumoRefoto = {
  pedidos: number;
  relidos: number;
  linhas: number;
  sem_movimento: number;
  filtro_ignorado: number;
  contagem_divergente: number;
  /** Lido e gravado, mas sem linha da ótica do título com aberto legível: a foto da A1 NÃO renovou. */
  sem_foto_renovada: number;
  paginas_demais: number;
  falhas: number;
  adiados: number;
  /** O passe parou por recusa/vazia do Omie (trava da CONTA): quem chama não deve seguir com outra ótica. */
  interrompido: boolean;
};

function novoResumoRefoto(pedidos = 0): ResumoRefoto {
  return {
    pedidos, relidos: 0, linhas: 0, sem_movimento: 0, filtro_ignorado: 0, contagem_divergente: 0,
    sem_foto_renovada: 0, paginas_demais: 0, falhas: 0, adiados: 0, interrompido: false,
  };
}

type Motivo = "sem_movimento" | "filtro_ignorado" | "contagem_divergente" | "paginas_demais" | "falhas";
/**
 * `travou` = a leitura recebeu resposta VAZIA (o Omie trava o método) ou foi recusada: encerra o passe.
 * `parciais` (v1.32, Fable P1-a) = as linhas DO título já recebidas antes da recusa/incoerência. Servem SÓ como
 * prova de vida (limpar a marca de uma baixa que apareceu); nunca para gravar nem para confirmar ausência.
 */
export type Leitura<M> =
  /** `paginaDe[i]` = a página em que `movimentos[i]` veio (a âncora exige as baixas numa só resposta). */
  | { ok: true; movimentos: M[]; paginaDe: number[] }
  | { ok: false; motivo: Motivo; travou: boolean; parciais?: M[] }
  | { ok: false; motivo: typeof SEM_TEMPO; parciais?: M[] };

/** Inteiro ≥ 0 declarado pelo Omie (número ou string numérica); ausente/lixo = null (ausente não é zero). */
export function inteiroDeclarado(v: unknown): number | null {
  if (typeof v !== "number" && typeof v !== "string") return null;
  if (typeof v === "string" && v.trim() === "") return null;
  const n = Number(v);
  return Number.isInteger(n) && n >= 0 ? n : null;
}

/**
 * Todas as páginas de um título até o FIM DECLARADO (`nPagina = nTotPaginas`), sem pedir a vazia.
 * A declaração só é aceita se for coerente em TODAS as páginas: `nPagina` = a pedida, `nRegistros` = o
 * tamanho da página, `nTotPaginas`/`nTotRegistros` iguais entre páginas e Σ`nRegistros` = `nTotRegistros`
 * no fim. Qualquer divergência → `contagem_divergente`, nada gravado.
 * v1.32: também é a releitura que CONFIRMA uma ausência (confirmar-ausencia.ts) — a mesma régua estrita.
 */
export async function lerTitulo<M extends MovimentoOmie>(
  codigo: number,
  deps: Pick<DepsRefoto<M>, "listarPagina">,
  opcoes: { aceitarIrmas?: boolean } = {},
): Promise<Leitura<M>> {
  const irma = (m: M) => opcoes.aceitarIrmas === true && ehParcelaIrma(m, codigo);
  const irmasVistas = new Set<number>();
  const movimentos: M[] = [];
  const paginaDe: number[] = [];
  // Linhas recebidas até a falha (as da página incoerente também, MESMO de outro título): só prova de vida/veto —
  // a marca é por empresa+chave, então uma baixa vista em qualquer resposta está viva (Codex 10ª rodada).
  const parciais = (pagina: M[] = []): M[] => [...movimentos, ...pagina];
  const falha = (motivo: Motivo, travou: boolean, pagina?: M[]): Leitura<M> => ({ ok: false, motivo, travou, parciais: parciais(pagina) });
  let declarado: { paginas: number; registros: number } | null = null;
  let irmas = 0;
  for (let pagina = 1; pagina <= REFOTO_MAX_PAGINAS; pagina++) {
    let r: PaginaRefoto<M> | null | typeof SEM_TEMPO;
    try {
      r = await deps.listarPagina(codigo, pagina);
    } catch {
      // Resposta ilegível (ex.: `movimentos` não é lista): falha que encerra o passe, como a recusa — mas sem
      // perder a prova de vida das páginas anteriores (Codex 9ª rodada, P1). Quem chama não grava nem confirma.
      return falha("falhas", true);
    }
    if (r === SEM_TEMPO) return { ok: false, motivo: SEM_TEMPO, parciais: parciais() };
    if (r == null) return falha("falhas", true);
    if (r.movimentos.length === 0) {
      // Vazia arma a trava do Omie. Na p1 com zero EXPLÍCITO é título sem movimento; em qualquer outro
      // ponto é uma vazia dentro do intervalo declarado — incoerente.
      // Zero EXPLÍCITO em `nTotRegistros` é o que `respostaVazia` reconhece e arma o resfriamento (35 s): o
      // próximo título espera a trava passar (ou vira SEM_TEMPO) — o passe SEGUE. Vazia sem esse zero não
      // armou nada: o próximo bateria na trava → encerra.
      const zeroExplicito = zeroDeclarado(r.nTotRegistros);
      if (pagina === 1 && zeroExplicito) return falha("sem_movimento", false);
      return falha("contagem_divergente", !zeroExplicito);
    }
    const nPagina = inteiroDeclarado(r.nPagina);
    const nTotPaginas = inteiroDeclarado(r.nTotPaginas);
    const nRegistros = inteiroDeclarado(r.nRegistros);
    const nTotRegistros = inteiroDeclarado(r.nTotRegistros);
    if (nPagina !== pagina || nRegistros !== r.movimentos.length || nTotPaginas === null || nTotRegistros === null) {
      return falha("contagem_divergente", false, r.movimentos);
    }
    if (nTotPaginas > REFOTO_MAX_PAGINAS) return falha("paginas_demais", false, r.movimentos);
    if (declarado === null) declarado = { paginas: nTotPaginas, registros: nTotRegistros };
    if (declarado.paginas !== nTotPaginas || declarado.registros !== nTotRegistros || pagina > nTotPaginas) {
      return falha("contagem_divergente", false, r.movimentos);
    }
    // O Omie ignorando o filtro devolveria a base inteira: um único movimento de OUTRO título invalida
    // a leitura (gravar daria a foto de hoje a linhas que não foram pedidas — e é fail-closed não gravar).
    // v1.33: a parcela irmã do mesmo parcelamento (ehParcelaIrma) é esperada — conta, mas não entra.
    if (r.movimentos.some((m) => Number(m?.detalhes?.nCodTitulo) !== codigo && !irma(m))) {
      return falha("filtro_ignorado", false, r.movimentos);
    }
    for (const m of r.movimentos) {
      if (irma(m)) {
        // A mesma irmã duas vezes completaria a contagem no lugar de uma linha omitida (Codex P2): incoerente.
        const titulo = inteiroDeclarado(m?.detalhes?.nCodTitulo) as number;
        if (irmasVistas.has(titulo)) return falha("contagem_divergente", false, r.movimentos);
        irmasVistas.add(titulo);
        irmas++;
        continue;
      }
      movimentos.push(m);
      paginaDe.push(pagina);
    }
    if (pagina === declarado.paginas) {
      return movimentos.length + irmas === declarado.registros && movimentos.length > 0
        ? { ok: true, movimentos, paginaDe }
        : falha("contagem_divergente", false);
    }
  }
  return falha("paginas_demais", false);
}

/**
 * Relê e grava os títulos pedidos, em ordem, até `deveParar()`, a 1ª falha ou a 1ª vazia. Os que sobrarem contam em
 * `adiados` (o próximo ciclo os seleciona de novo — a seleção vem da foto no banco). Nunca lança.
 */
export async function refotografarPagtoParcial<M extends MovimentoOmie>(
  codigos: readonly number[],
  deps: DepsRefoto<M>,
): Promise<ResumoRefoto> {
  const lista = [...new Set(codigos)];
  const resumo = novoResumoRefoto(lista.length);
  const log = deps.log ?? (() => {});
  for (let i = 0; i < lista.length; i++) {
    const codigo = lista[i];
    if (i >= REFOTO_MAX_TITULOS || deps.deveParar()) {
      resumo.adiados = lista.length - i;
      break;
    }
    try {
      const leitura = await lerTitulo(codigo, deps, { aceitarIrmas: true });
      if (!leitura.ok) {
        if (leitura.motivo === SEM_TEMPO) {
          // Este título e os seguintes ficam para o próximo passe; nada foi gravado dele.
          resumo.adiados = lista.length - i;
          break;
        }
        resumo[leitura.motivo]++;
        log(`refoto ${codigo}: ${leitura.motivo} — foto mantida`);
        if (leitura.travou) {
          resumo.adiados = lista.length - i - 1;
          resumo.interrompido = true;
          break;
        }
        continue;
      }
      const g = await deps.gravar(codigo, leitura.movimentos);
      resumo.linhas += g.linhas;
      // `relidos` mede a ENTREGA (a foto que a A1 lê renovou), não "o Omie respondeu" (Codex P2).
      if (g.fotoRenovada) resumo.relidos++;
      else {
        resumo.sem_foto_renovada++;
        log(`refoto ${codigo}: gravado sem linha da ótica do título com aberto legível — foto da A1 NÃO renovada`);
      }
    } catch (e) {
      resumo.falhas++;
      resumo.interrompido = true;
      resumo.adiados = lista.length - i - 1;
      log(`refoto ${codigo}: erro — foto mantida, passe encerrado: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
      break;
    }
  }
  return resumo;
}

/**
 * Começa a fila num ponto dado pela `semente` (ALEATÓRIA no index.ts). Um título que encerra o passe (vazia
 * permanente: CR excluído no Omie que segue PAGTO PARCIAL no espelho) não pode ficar SEMPRE em 1º e bloquear
 * os seguintes (Codex P1). Semente por relógio tem aliasing com horários fixos de fechamento (Codex 2ª
 * rodada: 145 slots/dia × fila de 5) — por isso aleatória. A ordem relativa é mantida.
 */
export function rotacionar<T>(lista: readonly T[], semente: number): T[] {
  if (lista.length === 0) return [];
  const k = ((Math.trunc(semente) % lista.length) + lista.length) % lista.length;
  return [...lista.slice(k), ...lista.slice(0, k)];
}

/** Linha gravada, no que importa para saber se a foto da A1 renovou. */
export type LinhaFoto = { categoria_descricao: string; omie_codigo_lancamento: number | null; resumo_val_aberto: number | null };

const OTICA_DO_TITULO = { CR: "CONTA_A_RECEBER", CP: "CONTA_A_PAGAR" } as const;

/**
 * A gravação renovou a foto que a A1 lê? Exige ≥1 linha GRAVADA da ótica do título (CONTA_A_RECEBER /
 * CONTA_A_PAGAR — espelho do `fotosPorCodigo` de `_shared/pagto-parcial.ts`), do MESMO código, com aberto
 * numérico finito (o `fotoVigente` descarta o resto). Baixa bancária gravada sozinha não renova (Codex P2).
 */
export function renovouFotoDoTitulo(tipo: "CR" | "CP", codigo: number, gravadas: number, linhas: readonly LinhaFoto[]): boolean {
  if (!(gravadas > 0)) return false;
  return linhas.some((l) =>
    l.categoria_descricao === OTICA_DO_TITULO[tipo] && l.omie_codigo_lancamento === codigo &&
    typeof l.resumo_val_aberto === "number" && Number.isFinite(l.resumo_val_aberto)
  );
}
