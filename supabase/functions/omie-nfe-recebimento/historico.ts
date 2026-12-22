/**
 * Leitura DECISÓRIA da NF + histórico pela RPC `ler_estado_efetivacao_nfe` (1.5-C1,
 * db/2026-12-20-recebimento-1-5-c1-leitura-primario.sql): uma consulta ao PRIMÁRIO, só para o dono do lock e
 * com a pendência desta execução gravada. Substitui o GET + `count` do PostgREST (residual 3 do B: réplica
 * atrasada e contagem dependente do servidor).
 * A resposta só vale se provar que está completa e na forma do contrato: `total` inteiro igual ao número de
 * linhas, abaixo do teto, ids presentes e distintos, operação e fase conhecidas, NF com os campos tipados.
 * Qualquer outra coisa LANÇA: o fluxo recusa, nunca decide sobre estado parcial ou malformado.
 * Teto: a RPC não conta os pares pendente+resolvida já fechados; atingi-lo exige ~500 escritas/evidências
 * reais (prod 2026-12-20: até 3 linhas por NF). Atingido = recusa (fail-closed), nos dois lados.
 */
const HISTORICO_TETO = 1000;

/**
 * As operações que a RPC devolve — as MESMAS do filtro dela (escrita, evidência, pendência e, desde o
 * 1.5-C2b-i, `retomada_encerrada`: a saída manual do dono, que a edge precisa ver para parar de escrever e
 * voltar a responder `aberta_no_omie`). Operação fora daqui = resposta fora do contrato (recusa).
 */
const OPERACOES_ESTADO = [
  "alterar_recebimento", "alterar_etapa", "concluir_recebimento", "reconciliado", "omie_recebida_vista",
  "consulta_pendente", "consulta_resolvida", "retomada_encerrada", "divergencia_aceita",
] as const;

export interface RespostaEstado {
  data: unknown;
  error: { message: string } | null;
}

export interface NfeEstado {
  id: string;
  numero_nfe: string | null;
  status: string | null;
  omie_id_receb: number | null;
  chave_acesso: string | null;
  efetivacao_tentativas: number | null;
  alterar_recebimento_ok: boolean | null;
  alterar_etapa_ok: boolean | null;
  concluir_recebimento_ok: boolean | null;
  efetivacao_erro: string | null;
  armazem: string | null;
  confirmacao_intencao_id: string | null;
}

export interface LinhaEstado {
  id: string;
  operacao: string;
  fase: "intencao" | "resultado";
  sucesso: boolean | null;
  detalhe: unknown;
  created_at: string;
}

function obj(v: unknown): Record<string, unknown> | null {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : null;
}
const txtOuNulo = (v: unknown) => v === null || typeof v === "string";
const boolOuNulo = (v: unknown) => v === null || typeof v === "boolean";
const intOuNulo = (v: unknown) => v === null || Number.isSafeInteger(v);

export function validarEstado(r: RespostaEstado, nfeId: string, teto = HISTORICO_TETO): { nfe: NfeEstado; historico: LinhaEstado[] } {
  if (r.error) throw new Error(`ler_estado_efetivacao_nfe: ${r.error.message}`);
  const d = obj(r.data);
  if (!d) throw new Error("ler_estado_efetivacao_nfe: resposta sem objeto");
  const n = obj(d.nfe);
  if (!n) throw new Error("ler_estado_efetivacao_nfe: resposta sem NF");
  if (n.id !== nfeId) throw new Error("ler_estado_efetivacao_nfe: a NF devolvida não é a do pedido");
  for (const c of ["numero_nfe", "status", "chave_acesso", "efetivacao_erro", "armazem", "confirmacao_intencao_id"]) {
    if (!(c in n) || !txtOuNulo(n[c])) throw new Error(`ler_estado_efetivacao_nfe: NF com ${c} fora do contrato`);
  }
  for (const c of ["alterar_recebimento_ok", "alterar_etapa_ok", "concluir_recebimento_ok"]) {
    if (!(c in n) || !boolOuNulo(n[c])) throw new Error(`ler_estado_efetivacao_nfe: NF com ${c} fora do contrato`);
  }
  for (const c of ["omie_id_receb", "efetivacao_tentativas"]) {
    if (!(c in n) || !intOuNulo(n[c])) throw new Error(`ler_estado_efetivacao_nfe: NF com ${c} fora do contrato`);
  }
  if (!Array.isArray(d.historico)) throw new Error("ler_estado_efetivacao_nfe: resposta sem linhas");
  const hist = d.historico as unknown[];
  if (hist.length >= teto) throw new Error("ler_estado_efetivacao_nfe: histórico acima do teto");
  if (!Number.isSafeInteger(d.total)) throw new Error("ler_estado_efetivacao_nfe: total ausente — completude não provada");
  if (d.total !== hist.length) throw new Error(`ler_estado_efetivacao_nfe: ${hist.length} de ${d.total} linhas — histórico incompleto`);
  const ids = new Set<string>();
  for (const bruta of hist) {
    const l = obj(bruta);
    if (!l || typeof l.id !== "string" || l.id === "") throw new Error("ler_estado_efetivacao_nfe: linha sem id");
    if (ids.has(l.id)) throw new Error("ler_estado_efetivacao_nfe: id repetido na resposta");
    ids.add(l.id);
    if (!(OPERACOES_ESTADO as readonly unknown[]).includes(l.operacao)) throw new Error("ler_estado_efetivacao_nfe: linha com operação fora do contrato");
    if (l.fase !== "intencao" && l.fase !== "resultado") throw new Error("ler_estado_efetivacao_nfe: linha com fase fora do contrato");
    if (!boolOuNulo(l.sucesso)) throw new Error("ler_estado_efetivacao_nfe: linha com sucesso fora do contrato");
    if (typeof l.created_at !== "string") throw new Error("ler_estado_efetivacao_nfe: linha sem created_at");
  }
  return { nfe: n as unknown as NfeEstado, historico: hist as LinhaEstado[] };
}
