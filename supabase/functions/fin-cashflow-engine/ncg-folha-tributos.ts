// PCO da NCG: de onde vêm folha e tributos (engine v2.7).
//
// Fonte = o mapa CURADO por empresa + código Omie `fin_categoria_fluxo_mapping` (o mesmo do DFC realizado).
// Antes (até a v2.6) tributos eram `categoria_codigo LIKE '3.99%'` e folha era `fin_config_cashflow.folha_categorias_codigos`
// + recorrente `is_folha`: nenhum dos três casa no plano Omie do grupo → a composição saía 0 afirmado (v2.5)
// e depois "não medida" (v2.6). Ver docs/historico/ncg-folha-tributos-fonte-vazia.md.
//
// Regras (decisões do founder em 26/11 + evidência de prod, só contagens):
//   - Tributos a pagar = títulos ABERTOS de `op_impostos` + `op_impostos_lucro` (IRPJ/CSLL), sem janela — o
//     mesmo estoque que `cp_fornecedor` já usa. `op_impostos_parcelamento` NÃO entra: é passivo financeiro.
//   - v2.11 (decisão de 28/11): o parcelamento SAI da NCG — dívida fiscal renegociada, com vencimentos de anos,
//     não é passivo do ciclo operacional; dentro do PCO ele fazia dívida parecer prazo de fornecedor e baixava
//     a NCG (na oben, ~27% do total). Vai para `parcelamento_tributario`, fora do PCO, e continua visível no
//     snapshot (`passivo_parcelamento_tributario`) e no endividamento. O total da NCG SOBE por ele.
//   - Folha 30d = títulos ABERTOS de `op_pessoal` com vencimento em [hoje − 30, hoje + 30]: o que vence nos
//     próximos 30 dias MAIS o atrasado de até 30 dias. Limite inferior: na colacor_sc, 393 títulos de folha pagos
//     em 18 meses, NENHUM pago com mais de 19 dias de atraso (0 com > 30). Título de folha vencido há mais de 30
//     dias não tem precedente de pagamento — não é reserva de caixa para os próximos 30 dias: fica em
//     `cp_fornecedor` (o total da NCG não muda) e vira motivo de confiança com a contagem.
//   - Recorrente de folha (`fin_eventos_recorrentes.is_folha`) só conta com OCORRÊNCIA em [hoje, hoje + 30] pela
//     mesma expansão da projeção semanal (./recorrente.ts: dia do mês, início, fim — achados Codex v2.6 e v2.7).
//     ERP vence: folha = max(CP na janela, recorrente).
//   - Folha é CENTRALIZADA na colacor_sc: nas outras empresas, sem título na janela, folha é ZERO MEDIDO (desde
//     que o mapa tenha códigos de pessoal para a empresa). Na colacor_sc, sem título nem recorrente = fonte vazia.
//   - Tributos: medido só com ≥ 1 título ABERTO classificado (histórico pago não atesta — achado Codex v2.6).
//   - Mapa INCOMPLETO não atesta (achado Codex v2.7): o mapa foi semeado com os códigos que já tiveram caixa, e o
//     plano tem códigos de pessoal/impostos fora dele (26/11: 22–28 por empresa em 2.03/2.04/2.06, nenhum com
//     título aberto). Título aberto com código AUSENTE do mapa da empresa nessas famílias torna a parcela
//     correspondente não medida (2.03 → folha; 2.04/2.06 → tributos). A família só ACUSA lacuna, nunca classifica.
//   - Folha aberta SEM vencimento: posição na janela desconhecida → folha não medida (achado Codex v2.7).
//   - Cada título cai em UM balde (adiantamento > tributo > folha na janela > fornecedor). Como o mapa é
//     UNIQUE(company, omie_codigo), um código não pode ser folha e tributo ao mesmo tempo.
//   - INSS/IRRF retidos não duplicam o salário: cada título de CP é um desembolso distinto (a guia é paga à
//     parte do líquido). Medido em 26/11: na colacor_sc, 0 título aberto de INSS/IRRF.
import { somarDias } from "../_shared/hoje-sp.ts";
import { expandirRecorrenteDeno } from "./recorrente.ts";

/** Empresa que paga a folha do grupo (decisão do founder, 26/11). */
const EMPRESA_FOLHA_CENTRAL = "colacor_sc";
/** Horizonte da reserva de folha (dias à frente). */
const FOLHA_JANELA_DIAS = 30;
/** Atraso máximo de um título de folha que ainda conta como reserva (ver o cabeçalho). */
const FOLHA_ATRASO_MAX_DIAS = 30;

const LINHAS_FOLHA = ["op_pessoal"] as const;
const LINHAS_TRIBUTO = ["op_impostos", "op_impostos_lucro"] as const;
const LINHAS_PARCELAMENTO = ["op_impostos_parcelamento"] as const;
/** Famílias do plano Omie do grupo onde vivem folha e tributos — só para ACUSAR código fora do mapa. */
const FAMILIAS_FOLHA = ["2.03."];
const FAMILIAS_TRIBUTO = ["2.04.", "2.06."];

export type LinhaMapa = { omie_codigo: string; fluxo_linha: string };
export type TituloCp = {
  saldo: number;
  status_titulo: string;
  categoria_codigo: string | null;
  data_vencimento: string | null;
};
export type RecorrenteFolha = { valor: number; tipo: string; is_folha: boolean; dia_do_mes: number; inicio: string; fim: string | null };

export type PcoNcg = {
  cp_fornecedor: number;
  folha_30d: number;
  tributos_a_pagar: number;
  /** v2.11: parcelamento de impostos (aberto), FORA do PCO e da NCG. `ate_12m` = saldo vencido ou vencendo em 12 meses. */
  /**
   * `medido` = o mapa da empresa TEM a linha de parcelamento e nenhum código de impostos ficou fora dele. Sem isso
   * um parcelamento com código não mapeado fica no PCO (cp_fornecedor) e o 0 aqui seria fabricado.
   */
  parcelamento_tributario: { saldo: number; titulos: number; vencidos: number; ate_12m: number; medido: boolean };
  fontes: { folha: boolean; tributos: boolean };
  /** Títulos de folha abertos FORA da janela que ficaram em cp_fornecedor (contagem). */
  folha_fora_da_janela: { vencidos_alem_do_limite: number; a_vencer_depois: number; sem_vencimento: number };
  /** Títulos abertos com código das famílias de folha/tributos AUSENTE do mapa da empresa (contagem). */
  fora_do_mapa: { folha: number; tributos: number; folha_fora_da_janela: number };
  /** Empresa fora da central de folha com mapa de pessoal: folha é zero MEDIDO em todo o horizonte. */
  folha_centralizada_fora: boolean;
  /** Último dia da janela da folha (hoje + 30): a A1 diz se a cobertura por semana chega até ele. */
  fim_janela_folha: string;
  motivos: string[];
};

export function classificarPcoNcg(entrada: {
  company: string;
  hoje: string;
  cps: TituloCp[];
  /** O mapa INTEIRO da empresa (todas as linhas de fluxo): ausência de código é sinal de mapa incompleto. */
  mapa: LinhaMapa[];
  adiantamentoCodigos: string[];
  recorrentes: RecorrenteFolha[];
  aberto: (status: string) => boolean;
}): PcoNcg {
  const { company, hoje, cps, adiantamentoCodigos, aberto } = entrada;
  const linhaDe = new Map<string, string>();
  for (const m of entrada.mapa) linhaDe.set(m.omie_codigo, m.fluxo_linha);
  const ehFolha = (linha: string | undefined) => linha != null && (LINHAS_FOLHA as readonly string[]).includes(linha);
  const ehTributo = (linha: string | undefined) => linha != null && (LINHAS_TRIBUTO as readonly string[]).includes(linha);
  const ehParcelamento = (linha: string | undefined) => linha != null && (LINHAS_PARCELAMENTO as readonly string[]).includes(linha);
  const fim12m = somarDias(hoje, 365);
  const parcelamento = { saldo: 0, titulos: 0, vencidos: 0, ate_12m: 0 };

  const inicioJanela = somarDias(hoje, -FOLHA_ATRASO_MAX_DIAS);
  const fimJanela = somarDias(hoje, FOLHA_JANELA_DIAS);

  let cp_fornecedor = 0;
  let folhaCp = 0;
  let tributos_a_pagar = 0;
  let titulosTributo = 0;
  let titulosFolha = 0;
  const fora = { vencidos_alem_do_limite: 0, a_vencer_depois: 0, sem_vencimento: 0 };
  const foraDoMapa = { folha: 0, tributos: 0, folha_fora_da_janela: 0 };

  for (const c of cps) {
    if (!aberto(c.status_titulo) || !(c.saldo > 0)) continue;
    const cod = c.categoria_codigo;
    if (cod && adiantamentoCodigos.includes(cod)) continue; // ACO (ou fora), nunca PCO — como na v2.6
    const linha = cod ? linhaDe.get(cod) : undefined;
    if (cod && linha === undefined) {
      // v2.10: só derruba a fonte o código de pessoal que pode cair NA janela (ou sem vencimento). Fora dela o
      // título segue no PCO e a cobertura por semana não o conta (o mês fica menor: conservador).
      const v = c.data_vencimento;
      if (FAMILIAS_FOLHA.some((f) => cod.startsWith(f))) {
        if (v == null || (v >= inicioJanela && v <= fimJanela)) foraDoMapa.folha++;
        else foraDoMapa.folha_fora_da_janela++;
      }
      else if (FAMILIAS_TRIBUTO.some((f) => cod.startsWith(f))) foraDoMapa.tributos++;
    }
    if (ehParcelamento(linha)) {
      parcelamento.saldo += c.saldo;
      parcelamento.titulos++;
      if (c.data_vencimento != null && c.data_vencimento < hoje) parcelamento.vencidos++;
      if (c.data_vencimento == null || c.data_vencimento <= fim12m) parcelamento.ate_12m += c.saldo;
      continue;
    }
    if (ehTributo(linha)) {
      tributos_a_pagar += c.saldo;
      titulosTributo++;
      continue;
    }
    if (ehFolha(linha)) {
      const v = c.data_vencimento;
      if (v != null && v >= inicioJanela && v <= fimJanela) {
        folhaCp += c.saldo;
        titulosFolha++;
        continue;
      }
      if (v == null) fora.sem_vencimento++;
      else if (v < inicioJanela) fora.vencidos_alem_do_limite++;
      else fora.a_vencer_depois++;
    }
    cp_fornecedor += c.saldo;
  }

  const folhaRecorrente = entrada.recorrentes
    .filter((e) => e.is_folha && e.tipo === "saida" && expandirRecorrenteDeno(e, hoje, fimJanela).length > 0)
    .reduce((s, e) => s + e.valor, 0);
  // ERP vence: com CP de folha na janela, o recorrente só completa (max); os CPs já saíram de cp_fornecedor.
  const folha_30d = folhaCp > 0 ? Math.max(folhaCp, folhaRecorrente) : folhaRecorrente;

  const mapaTemFolha = entrada.mapa.some((m) => ehFolha(m.fluxo_linha));
  const folhaCentralizadaFora = company !== EMPRESA_FOLHA_CENTRAL && mapaTemFolha;
  const fontes = {
    folha: (titulosFolha > 0 || folhaRecorrente > 0 || folhaCentralizadaFora) && foraDoMapa.folha === 0 && fora.sem_vencimento === 0,
    tributos: titulosTributo > 0 && foraDoMapa.tributos === 0,
  };

  const motivos: string[] = [];
  if (fora.vencidos_alem_do_limite > 0) {
    motivos.push(
      `${fora.vencidos_alem_do_limite} título(s) de folha vencido(s) há mais de ${FOLHA_ATRASO_MAX_DIAS} dias ficam em CP fornecedor, fora da reserva de folha.`,
    );
  }
  if (foraDoMapa.folha > 0) {
    motivos.push(`${foraDoMapa.folha} título(s) aberto(s) com código de pessoal fora do mapa de fluxo: a folha não é medida até o mapa cobrir o código.`);
  }
  if (foraDoMapa.folha_fora_da_janela > 0) {
    motivos.push(`${foraDoMapa.folha_fora_da_janela} título(s) aberto(s) com código de pessoal fora do mapa de fluxo e fora da janela de 30 dias: a cobertura de folha por semana não os conta.`);
  }
  if (foraDoMapa.tributos > 0) {
    motivos.push(`${foraDoMapa.tributos} título(s) aberto(s) com código de impostos fora do mapa de fluxo: os tributos não são medidos até o mapa cobrir o código.`);
  }
  if (fora.sem_vencimento > 0) {
    motivos.push(`${fora.sem_vencimento} título(s) de folha sem vencimento: a folha não é medida.`);
  }
  if (!fontes.folha && foraDoMapa.folha === 0 && fora.sem_vencimento === 0) {
    motivos.push("Folha dos próximos 30 dias sem fonte (nenhum título de pessoal na janela nem recorrente): o saldo de tesouraria não desconta folha.");
  }
  if (!fontes.tributos && foraDoMapa.tributos === 0) {
    motivos.push("Tributos a pagar sem fonte (nenhum título aberto de impostos no mapa da empresa).");
  }

  return {
    cp_fornecedor, folha_30d, tributos_a_pagar,
    parcelamento_tributario: { ...parcelamento, medido: entrada.mapa.some((m) => ehParcelamento(m.fluxo_linha)) && foraDoMapa.tributos === 0 },
    fontes, folha_fora_da_janela: fora, fora_do_mapa: foraDoMapa, fim_janela_folha: fimJanela,
    folha_centralizada_fora: folhaCentralizadaFora, motivos,
  };
}
