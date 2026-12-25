// O que `ConsultarPedCompra` por AFI-<id> prova. Sem I/O.
// ⚠️ ESPELHADO VERBATIM de ../sayerlack-encerrar-cancelado-portal/decisao.ts (cada edge é um bundle). Mudou um, mude o outro:
// `consulta-po_test.ts` compara os dois textos.

/** O que a consulta dirigida ao Omie (`ConsultarPedCompra` por `cCodIntPed`) provou. */
export type ConsultaPo =
  | { tipo: "existe"; id: string; numero: string }
  | { tipo: "ausente"; fault: string }
  | { tipo: "indeterminado"; detalhe: string };

/** Recorte de `RespostaOmie` (`_shared/omie-cliente.ts`) que a classificação usa. */
export interface RespostaConsulta {
  status: number;
  corpo: Record<string, unknown> | null;
  faultstring: string | null;
}

function escaparRegex(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/**
 * Formatos ESTRITOS, ancorados na mensagem INTEIRA (Codex 5.3 rodada 2, P1): o fault só prova ausência se for, de ponta
 * a ponta, "pedido (de compra) não cadastrado/encontrado (para o código de integração) [AFI-<id>]" ou "não existe
 * pedido (de compra) (cadastrado) com/para o código de integração [AFI-<id>]". "Pedido AFI-123: fornecedor não
 * cadastrado" e "Erro ao consultar pedido AFI-123: não existe conexão" NÃO casam; o código tem de ser o token inteiro.
 */
function formatosDeAusencia(codigo: string): RegExp[] {
  const c = `\\[?${escaparRegex(codigo)}\\]?(?![\\w-])`;
  const fim = "\\s*[!.]?\\s*$";
  const erro = "^(?:error:\\s*)?";
  return [
    new RegExp(`${erro}(?:o\\s+)?pedido(?:\\s+de\\s+compra)?\\s+n[aã]o\\s+(?:foi\\s+)?(?:cadastrad|encontrad)[oa](?:\\s+(?:para|com)\\s+o\\s+c[oó]digo\\s+de\\s+integra[cç][aã]o)?\\s*:?\\s*${c}${fim}`, "i"),
    new RegExp(`${erro}n[aã]o\\s+(?:existe|foi\\s+encontrado)\\s+(?:nenhum\\s+)?pedido(?:\\s+de\\s+compra)?(?:\\s+cadastrado)?\\s+(?:com|para)\\s+o\\s+c[oó]digo\\s+de\\s+integra[cç][aã]o\\s*:?\\s*${c}${fim}`, "i"),
  ];
}

/**
 * Só a resposta que AFIRMA a ausência DESTE pedido vira "ausente" (Codex desenho P1 #4): fault de negócio num corpo
 * JSON legível, negação colada a "pedido" E o próprio código de integração citado no fault — "Pedido de compra:
 * fornecedor não cadastrado" não cita o AFI-<id> e não prova nada. Sem amostra real do fault de compras no banco, a
 * exigência do código é o que impede uma mensagem genérica de virar prova; o fault cru vai para a trilha.
 * Qualquer outra coisa (rede, HTTP sem JSON, transitório, fault desconhecido) é INDETERMINADO: nada se encerra.
 */
export function classificarConsultaPo(
  resposta: RespostaConsulta | null,
  erro: string | null,
  codigoIntegracao: string,
): ConsultaPo {
  if (!resposta) return { tipo: "indeterminado", detalhe: erro ?? "sem resposta do Omie" };
  const fault = resposta.faultstring?.trim() ?? "";
  if (!fault) {
    const corpo = resposta.corpo;
    const cab = (corpo?.pedido_compra_cabecalho ?? corpo?.cabecalho ?? corpo?.cabecalho_consulta ?? corpo) as
      | Record<string, unknown>
      | null
      | undefined;
    const id = cab?.nCodPed ?? corpo?.nCodPed;
    if (resposta.status >= 200 && resposta.status < 300 && id != null && String(id).trim() !== "") {
      const numero = cab?.cNumero ?? corpo?.cNumero;
      return { tipo: "existe", id: String(id), numero: numero != null ? String(numero) : "" };
    }
    return { tipo: "indeterminado", detalhe: `resposta sem fault e sem nCodPed (HTTP ${resposta.status})` };
  }
  if (resposta.corpo === null) return { tipo: "indeterminado", detalhe: `fault sem corpo JSON: ${fault.slice(0, 200)}` };
  const normal = fault.replace(/\s+/g, " ");
  // O fault INTEIRO vai para a prova (a trilha tem de mostrar o que casou — Codex P2); só a apresentação trunca.
  if (formatosDeAusencia(codigoIntegracao).some((re) => re.test(normal))) return { tipo: "ausente", fault: fault.slice(0, 2000) };
  return { tipo: "indeterminado", detalhe: fault.slice(0, 2000) };
}
