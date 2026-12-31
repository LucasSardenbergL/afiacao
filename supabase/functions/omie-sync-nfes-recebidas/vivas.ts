// t4 das notas VIVAS a cada rodada (v1.13). Testado em vivas_test.ts.
//
// Nota viva = sem pedido no Omie, faturada há até VIVAS_DIAS e sem t4. O motor de compra a conta como "a caminho"
// (nota_a_caminho, migration 20261225220000). Depois da janela de 3 dias o recebimento só virava t4 na revisita
// diária: até lá a mercadoria contava em dobro (no físico E na nota) e o motor deixava de comprar. Medido em prod
// 2026-12-25: 39 de 56 notas sem pedido (180 dias) foram recebidas mais de 3 dias depois da emissão.
//
// Precisão > recall: só grava com cRecebido=S e dRec da MESMA chave, pelo compare-and-set de t4.ts; consulta que
// falha não escreve nada. O detalhe que a fase da sombra já leu nesta rodada é reaproveitado — repetir a consulta
// seria REDUNDANT na Omie.
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import type { NFeParaVinculo } from "./reconciliacao.ts";

/** O horizonte do motor (`p_data_ciclo - 30`): nota mais velha não conta como a caminho. */
export const VIVAS_DIAS = 30;
/** Teto de notas por rodada, as mais antigas primeiro. */
export const VIVAS_TETO = 20;

export interface NotaViva {
  nid_receb: number;
  nfe_chave_acesso: string;
}

export interface PortaVivas {
  /** LANÇA em erro: lista vazia tem de significar "não há nota viva". */
  listar(limite: number): Promise<NotaViva[]>;
  /** `ConsultarRecebimento`. LANÇA em falha e em faultstring. */
  consultar(nIdReceb: number): Promise<unknown>;
  preencherT4(
    chave: string, nIdReceb: number, t4Iso: string, agoraIso: string,
  ): Promise<{ preenchidas: number; nidDivergente: number }>;
}

export interface VivasSummary {
  listadas: number;
  /** Lidas pelo laço principal nesta rodada, que já grava o t4. */
  ja_no_run: number;
  reaproveitadas: number;
  consultadas: number;
  ainda_a_caminho: number;
  t4_preenchidos: number;
  puladas_por_tempo: number;
  erros: number;
}

export function novaVivasSummary(): VivasSummary {
  return {
    listadas: 0, ja_no_run: 0, reaproveitadas: 0, consultadas: 0,
    ainda_a_caminho: 0, t4_preenchidos: 0, puladas_por_tempo: 0, erros: 0,
  };
}

export async function atualizarVivas(
  porta: PortaVivas,
  jaNoRun: ReadonlySet<number>,
  detalhesLidos: ReadonlyMap<number, unknown>,
  mapear: (raw: unknown) => NFeParaVinculo,
  opcoes: { agoraIso: () => string; temTempo: () => boolean; log?: (msg: string) => void },
  out: VivasSummary,
): Promise<VivasSummary> {
  let lista: NotaViva[];
  try {
    lista = await porta.listar(VIVAS_TETO);
  } catch (err) {
    out.erros++;
    opcoes.log?.(`[vivas] listar erro: ${mensagemDeErro(err) ?? "erro sem mensagem"}`);
    return out;
  }
  const vistos = new Set<number>();
  const notas = lista.filter((n) => n.nid_receb > 0 && !vistos.has(n.nid_receb) && vistos.add(n.nid_receb));
  out.listadas = notas.length;
  for (let i = 0; i < notas.length; i++) {
    if (!opcoes.temTempo()) {
      out.puladas_por_tempo = notas.length - i;
      break;
    }
    const { nid_receb: nid, nfe_chave_acesso: chave } = notas[i];
    try {
      let detalhe = detalhesLidos.get(nid);
      if (detalhe !== undefined) out.reaproveitadas++;
      else if (jaNoRun.has(nid)) { out.ja_no_run++; continue; }
      else {
        detalhe = await porta.consultar(nid);
        out.consultadas++;
      }
      const m = mapear(detalhe);
      if (m.chave !== chave) {
        out.erros++;
        opcoes.log?.(`[vivas] nIdReceb=${nid}: chave do detalhe ≠ linha — pulada`);
        continue;
      }
      if (m.status === "CANCELADO" || !m.recebida || !m.data_recebimento_iso) { out.ainda_a_caminho++; continue; }
      out.t4_preenchidos += (await porta.preencherT4(chave, nid, m.data_recebimento_iso, opcoes.agoraIso())).preenchidas;
    } catch (err) {
      out.erros++;
      opcoes.log?.(`[vivas] nIdReceb=${nid} erro: ${mensagemDeErro(err) ?? "erro sem mensagem"}`);
    }
  }
  return out;
}
