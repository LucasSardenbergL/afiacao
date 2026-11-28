// Cobertura de folha POR SEMANA (engine v2.9).
//
// `ncg.fontes.folha = true` atesta a janela de 30 dias da NCG, não as 13 semanas. Na colacor_sc a folha
// cheia só existe no Omie para ~2 meses à frente; depois sobra 1 título por mês (contagens em prod, 28/11).
// As semanas seguintes saíam SEM a folha (saldos otimistas) com `fontes.folha = true`, e o `fin-funding`
// lia uma "sobra" que podia ser falsa. Ver docs/historico/ncg-folha-tributos-fonte-vazia.md.
//
// "Existe algum pagamento de folha no mês" NÃO serve: aquele 1 título mensal cobriria o horizonte inteiro.
// A regra mede o TAMANHO: folha do mês = Σ valor_documento dos títulos de pessoal do mapa (qualquer status
// — o já pago também saiu do caixa do mês) + ocorrências de recorrente de folha. Referência = mediana dos
// FOLHA_REF_MESES meses fechados antes do mês corrente (exige FOLHA_REF_MIN_MESES com folha > 0). O mês é
// coberto se a folha dele chega a FOLHA_FRACAO_MIN da referência. A cobertura vai, a partir do mês
// corrente, até o fim do último mês coberto EM SEQUÊNCIA; a semana é coberta se termina até lá.
// Em prod (28/11), meses fechados ficam em 0,72–1,26 da mediana; o mês parcial seguinte, 0,43.
//
//   - `fontes.folha !== true` → nada é coberto (null): a fonte da janela já não é atestada.
//   - Empresa fora da central de folha (zero MEDIDO, ver ./ncg-folha-tributos.ts) → todo o horizonte.
//   - Sem referência (histórico curto) → nada coberto: não há como dizer que o mês está completo.
//   - v2.10: título de pessoal com valor DESCONHECIDO (null) tira o mês da referência — a soma dele seria só um
//     piso e baixaria a régua (fail-open). No horizonte, o piso só pode descobrir o mês (conservador).
import { expandirRecorrenteDeno } from "./recorrente.ts";
import type { LinhaMapa, RecorrenteFolha } from "./ncg-folha-tributos.ts";

const FOLHA_REF_MESES = 6;
const FOLHA_REF_MIN_MESES = 3;
export const FOLHA_FRACAO_MIN = 0.6;

export type TituloFolhaCp = { valor_documento: number | null; categoria_codigo: string | null; data_vencimento: string | null };

const mesDe = (iso: string) => iso.slice(0, 7);
function somarMes(mes: string, n: number): string {
  const [a, m] = mes.split("-").map(Number);
  const idx = a * 12 + (m - 1) + n;
  return `${Math.floor(idx / 12)}-${String((idx % 12) + 1).padStart(2, "0")}`;
}
function ultimoDiaDoMes(mes: string): string {
  const [a, m] = mes.split("-").map(Number);
  return `${mes}-${String(new Date(Date.UTC(a, m, 0)).getUTCDate()).padStart(2, "0")}`;
}

export function folhaCobertaAte(entrada: {
  hoje: string;
  /** Último dia do horizonte (inclusive). */
  horizonteFim: string;
  fonteFolha: boolean;
  centralizadaFora: boolean;
  /** Os CPs da empresa (sem CANCELADO), de qualquer status. */
  cps: TituloFolhaCp[];
  mapa: LinhaMapa[];
  adiantamentoCodigos: string[];
  recorrentes: RecorrenteFolha[];
}): string | null {
  const { hoje, horizonteFim } = entrada;
  if (entrada.fonteFolha !== true) return null;
  if (entrada.centralizadaFora) return horizonteFim;

  const pessoal = new Set(entrada.mapa.filter((m) => m.fluxo_linha === "op_pessoal").map((m) => m.omie_codigo));
  const mesAtual = mesDe(hoje);
  const primeiroRef = somarMes(mesAtual, -FOLHA_REF_MESES);
  const porMes = new Map<string, number>();
  const somar = (mes: string, v: number) => porMes.set(mes, (porMes.get(mes) ?? 0) + v);
  const mesesComValorDesconhecido = new Set<string>();

  for (const c of entrada.cps) {
    const cod = c.categoria_codigo;
    if (!cod || !pessoal.has(cod) || entrada.adiantamentoCodigos.includes(cod) || c.data_vencimento == null) continue;
    const mes = mesDe(c.data_vencimento);
    if (c.valor_documento == null || !Number.isFinite(c.valor_documento)) {
      mesesComValorDesconhecido.add(mes);
      continue;
    }
    if (!(c.valor_documento > 0)) continue;
    if (mes >= primeiroRef) somar(mes, c.valor_documento);
  }
  for (const e of entrada.recorrentes) {
    if (!e.is_folha || e.tipo !== "saida" || !(e.valor > 0)) continue;
    for (const d of expandirRecorrenteDeno(e, `${primeiroRef}-01`, horizonteFim)) somar(mesDe(d), e.valor);
  }

  const ref: number[] = [];
  for (let i = FOLHA_REF_MESES; i >= 1; i--) {
    const mes = somarMes(mesAtual, -i);
    const v = porMes.get(mes) ?? 0;
    if (v > 0 && !mesesComValorDesconhecido.has(mes)) ref.push(v);
  }
  if (ref.length < FOLHA_REF_MIN_MESES) return null;
  ref.sort((a, b) => a - b);
  const meio = Math.floor(ref.length / 2);
  const mediana = ref.length % 2 === 1 ? ref[meio] : (ref[meio - 1] + ref[meio]) / 2;
  const minimo = FOLHA_FRACAO_MIN * mediana;

  let ultimoCoberto: string | null = null;
  for (let mes = mesAtual; `${mes}-01` <= horizonteFim; mes = somarMes(mes, 1)) {
    if ((porMes.get(mes) ?? 0) < minimo) break;
    ultimoCoberto = mes;
  }
  return ultimoCoberto == null ? null : ultimoDiaDoMes(ultimoCoberto);
}

/** A semana está coberta se termina até `ate`. `ate` null = nenhuma semana coberta. */
export function semanaFolhaCoberta(fim: string, ate: string | null): boolean {
  return ate != null && fim <= ate;
}

type SemanaCobertura = { inicio: string; folha_coberta?: boolean };

/** v2.10: o burn (dias de cobertura) sai SÓ das semanas cobertas; nenhuma coberta → todas (o motivo já avisa). */
export function semanasDoBurn<S extends SemanaCobertura>(semanas: S[]): S[] {
  const cobertas = semanas.filter((s) => s.folha_coberta === true);
  return cobertas.length > 0 ? cobertas : semanas;
}

/**
 * v2.10: as semanas da janela do `caixa_negativo` sem folha atestada. Só vale quando a projeção NÃO ficou
 * negativa ali: semana descoberta sai com saldo otimista, então "não fica negativo" nela não é prova.
 */
export function semanasDescobertasDaJanela<S extends SemanaCobertura>(semanas: S[], janela: number): S[] {
  return semanas.slice(0, janela).filter((s) => s.folha_coberta !== true);
}
