// A CONDIÇÃO DE PAGAMENTO que o cupom imprime (/sales leva 10) — uma régua só para o /sales avulso e o /sales/print.
//
// Antes o cupom lia o prazo SÓ de `omie_payload.cabecalho.codigo_parcela`, e o pedido IMPORTADO do Omie nunca teve
// payload: em prod (2026-12-01) os 513 pedidos ativos de 30 dias saíam sem "Prazo" e sem "Vencimentos" — o mesmo papel
// de um pedido à vista. Agora o sync grava a condição em colunas dedicadas (`condicao_*`, escritor único), e a leitura
// do cupom (`staff_get_sales_order_impressao`) devolve, na linha do APP com gêmeo importado, a condição do GÊMEO.
//
// Ausente ≠ à vista — quatro estados, cada um com o seu papel:
//   • `codigo`        → o código do Omie (a descrição vem do mapa de formas da conta);
//   • `nao_informada` → LIDO, e o Omie não tem condição para o pedido (ou o pedido do app não a tem);
//   • `nao_lida`      → pedido importado cuja condição o sync AINDA não leu (pré-backfill, escritor que falhou):
//                       "não sei", nunca "não tem";
//   • `fora`          → sem condição por natureza (orçamento/rascunho/pendente do app): nada no papel, como sempre.

import { STATUS_NAO_VENDA } from '@/lib/farmer/universo-pedidos';

export type CondicaoDoCupom =
  | { tipo: 'codigo'; codigo: string; qtde: number | null }
  | { tipo: 'nao_informada' }
  | { tipo: 'nao_lida' }
  | { tipo: 'fora' };

/** O que `staff_get_sales_order_impressao` devolve da condição (já com a do gêmeo, quando houver). */
export interface CondicaoLida {
  condicao_parcela_codigo: string | null;
  condicao_qtde_parcelas: number | null;
  condicao_lida_em: string | null;
}

const texto = (v: unknown): string | null => (typeof v === 'string' && v.trim() !== '' ? v.trim() : null);

export function resolverCondicaoDoCupom(input: {
  /** Procedência Omie (hash_payload `omie_*`). `undefined` = não se leu a procedência: tratada como do app. */
  origemOmie: boolean | undefined;
  status: string | null | undefined;
  condicao: CondicaoLida;
  /** `omie_payload.cabecalho.codigo_parcela` — a condição que o APP enviou (pedido do app sem gêmeo lido). */
  codigoDoPayload: unknown;
}): CondicaoDoCupom {
  const { condicao } = input;
  if (condicao.condicao_lida_em !== null) {
    const codigo = texto(condicao.condicao_parcela_codigo);
    if (codigo === null) return { tipo: 'nao_informada' };
    const qtde = condicao.condicao_qtde_parcelas;
    return { tipo: 'codigo', codigo, qtde: typeof qtde === 'number' && Number.isInteger(qtde) ? qtde : null };
  }
  // Importado sem leitura: o payload dele é NULL por desenho — "não li", nunca "não tem".
  if (input.origemOmie === true) return { tipo: 'nao_lida' };
  const doPayload = texto(input.codigoDoPayload);
  if (doPayload !== null) return { tipo: 'codigo', codigo: doPayload, qtde: null };
  if (typeof input.status === 'string' && STATUS_NAO_VENDA.includes(input.status)) return { tipo: 'fora' };
  return { tipo: 'nao_informada' };
}

/** O código que o cupom usa (descrição + "Vencimentos"), ou `undefined`. */
export function codigoDaCondicao(c: CondicaoDoCupom | undefined): string | undefined {
  return c?.tipo === 'codigo' ? c.codigo : undefined;
}

/** O que vai no "Prazo" quando NÃO há código — nunca vazio (o vazio é o papel de um pedido à vista). */
export function prazoSemCodigo(c: CondicaoDoCupom | undefined): 'nao_informada' | 'nao_lida' | undefined {
  return c?.tipo === 'nao_informada' || c?.tipo === 'nao_lida' ? c.tipo : undefined;
}

/** A linha de `staff_get_sales_order_impressao` como `CondicaoLida` — tipo inesperado vira `null`, nunca um código. */
export function condicaoDaLinha(linha: { condicao_parcela_codigo?: unknown; condicao_qtde_parcelas?: unknown; condicao_lida_em?: unknown }): CondicaoLida {
  return {
    condicao_parcela_codigo: typeof linha.condicao_parcela_codigo === 'string' ? linha.condicao_parcela_codigo : null,
    condicao_qtde_parcelas: typeof linha.condicao_qtde_parcelas === 'number' ? linha.condicao_qtde_parcelas : null,
    condicao_lida_em: typeof linha.condicao_lida_em === 'string' ? linha.condicao_lida_em : null,
  };
}
