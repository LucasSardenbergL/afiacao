// Reconciliação de exclusões do CONTAS A PAGAR (irmã do C1→C3 do CR em cr-incremental.ts). Puro, sem IO: o
// teste roda o código real com dependências falsas (cp-reconciliacao_test.ts). SQL e prova PG17:
// supabase/migrations/20261129190000_fin_cp_reconciliacao_exclusoes.sql + db/test-fin-cp-reconciliacao.sh.
//
// Medido em 2026-11-29: o full de CP lista TUDO sem filtro e completa 6–12×/dia, mas o sync só faz upsert —
// 163 títulos abertos excluídos no Omie seguiam no espelho (colacor_sc: 66/170, ~40% do saldo aberto).
//
// Diferenças de propósito em relação ao CR:
// - "Visto" é updated_at >= início do ciclo full (o ciclo atravessa invocações pelo cursor de continuação),
//   não uma lista em memória. O SQL decide; aqui só passa o início.
// - Nunca DELETE: o título provado ausente vira CANCELADO atestado (`excluido_omie_em` + registro da linha).
// - Prova por FORNECEDOR inteiro primeiro (1 chamada cobre todas as parcelas dele — folha de um funcionário
//   tem ~50–66 títulos); só se a resposta não couber numa página cai para a janela de emissão do título.
// - Sem a reconfirmação C2b do CR: lá a varredura era do conjunto ABERTO (filtrado), aqui o próprio ciclo é a
//   listagem INTEIRA sem filtro — um título que o Omie ainda tem, com fornecedor/emissão mudados, aparece nela
//   e sai de candidato. Precisaria deslizar em 2 ciclos seguidos E ter a chave trocada no meio.
import { avaliarProvaCliente, embaralhar, janelaEmissao, PAGINA_PROVA, rpcAusente, type RespostaProva } from "./cr-incremental.ts";

/** Marcador `sync_state` (entity_type × account=empresa): início da página 1 do ciclo full de CP em andamento. */
export const MARCADOR_CP_FULL_INICIO = "fin_cp_full_inicio";
/** Teto de listagens-prova por run e empresa (acervo de 2026-11-29: 10/9/19 fornecedores). */
export const MAX_PROVAS_CP_POR_RUN = 10;
/** Budget que a coleta de provas deixa para fechar o run (próxima prova com resfriamento + RPC). */
export const RESERVA_FECHAMENTO_CP_MS = 25_000;

type RespostaRpc = { data: unknown; error: { code?: string; message?: string } | null };
type CandidatoCP = { codigo: number; fornecedor: number | null; emissao: string | null };
type Janela = { de: string; ate: string };

export type DepsReconciliacaoCP = {
  marcarAusentes(): Promise<RespostaRpc>;
  /** UMA chamada ao Omie (página 1) do fornecedor; janela null = todas as emissões. Lança em falha de transporte/forma. */
  listarProva(fornecedor: number, janela: Janela | null): Promise<RespostaProva>;
  marcarConfirmados(confirmados: Array<{ codigo: number; evidencia: Record<string, unknown> }>): Promise<RespostaRpc>;
  orcamentoRestanteMs(): number;
  agoraIso(): string;
  embaralhar?<T>(xs: T[]): T[];
};

function registro(v: unknown): Record<string, unknown> | null {
  return v !== null && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : null;
}

/** Candidato bem-formado do RPC, ou null (forma errada não vira campo — nem prova). */
function candidato(v: unknown): CandidatoCP | null {
  const r = registro(v);
  if (!r) return null;
  const codigo = Number(r.codigo);
  if (!Number.isSafeInteger(codigo) || codigo <= 0) return null;
  const f = r.fornecedor == null ? null : Number(r.fornecedor);
  return {
    codigo,
    fornecedor: f !== null && Number.isSafeInteger(f) && f > 0 ? f : null,
    emissao: typeof r.emissao === "string" && /^\d{4}-\d{2}-\d{2}$/.test(r.emissao) ? r.emissao : null,
  };
}

export async function executarReconciliacaoCP(inicioCiclo: string, deps: DepsReconciliacaoCP) {
  const marc = await deps.marcarAusentes();
  if (marc.error) {
    // Sem a migration 20261129190000 o sync segue como antes (só upsert) — sem reconciliação, sem erro.
    if (rpcAusente(marc.error, "fin_cp_marcar_ausentes")) return { reconciliacao: "indisponivel" as const, inicio_ciclo: inicioCiclo };
    throw new Error(`CP marcar_ausentes: ${marc.error.message ?? marc.error.code}`);
  }
  const m = registro(marc.data);
  if (!m || !Array.isArray(m.candidatos)) throw new Error("CP marcar_ausentes: retorno sem lista de candidatos");
  const brutos = m.candidatos as unknown[];
  const candidatos = (deps.embaralhar ?? embaralhar)(brutos.map(candidato));

  const provas = new Map<string, { resposta: RespostaProva; janela: Janela | null }>();
  const prova = async (fornecedor: number, janela: Janela | null) => {
    const chave = `${fornecedor}|${janela ? `${janela.de}|${janela.ate}` : "*"}`;
    const ja = provas.get(chave);
    if (ja) return ja;
    if (provas.size >= MAX_PROVAS_CP_POR_RUN || deps.orcamentoRestanteMs() < RESERVA_FECHAMENTO_CP_MS) return null;
    const p = { resposta: await deps.listarProva(fornecedor, janela), janela };
    provas.set(chave, p);
    return p;
  };
  const avaliar = (c: CandidatoCP & { fornecedor: number }, p: { resposta: RespostaProva; janela: Janela | null }) =>
    avaliarProvaCliente({
      codigo: c.codigo,
      cliente: c.fornecedor,
      janela: p.janela ?? { de: "", ate: "" },
      totalDePaginas: p.resposta.totalDePaginas,
      totalDeRegistros: p.resposta.totalDeRegistros,
      titulos: p.resposta.titulos,
    });

  const confirmados: Array<{ codigo: number; evidencia: Record<string, unknown> }> = [];
  let presentes = 0, inconclusivos = 0, adiados = 0;
  for (const c of candidatos) {
    if (!c || c.fornecedor === null) { inconclusivos++; continue; }
    const cf = c as CandidatoCP & { fornecedor: number };
    const inteira = await prova(cf.fornecedor, null);
    if (!inteira) { adiados++; continue; }
    let v = avaliar(cf, inteira);
    let janela: Janela | null = null;
    // Fornecedor com ≥ 100 títulos não cabe numa resposta: a janela de emissão do título recorta.
    if (v.tipo === "inconclusivo" && v.motivo === "multipagina_ou_contagem_divergente" && cf.emissao) {
      const p = await prova(cf.fornecedor, janelaEmissao(cf.emissao));
      if (!p) { adiados++; continue; }
      v = avaliar(cf, p);
      janela = p.janela;
    }
    if (v.tipo === "presente") presentes++;
    else if (v.tipo === "inconclusivo") inconclusivos++;
    else {
      const { cliente: _c, emissao_de: _d, emissao_ate: _a, ...resto } = v.evidencia;
      confirmados.push({
        codigo: cf.codigo,
        evidencia: {
          ...resto,
          fornecedor: cf.fornecedor,
          emissao_de: janela?.de ?? null,
          emissao_ate: janela?.ate ?? null,
          pagina_prova: PAGINA_PROVA,
          consultado_em: deps.agoraIso(),
        },
      });
    }
  }

  let marcados = 0, bloqueados = 0;
  if (confirmados.length > 0) {
    const r = await deps.marcarConfirmados(confirmados);
    if (r.error) throw new Error(`CP marcar_excluidos_confirmados: ${r.error.message ?? r.error.code}`);
    const d = registro(r.data);
    const n = Number(d?.marcados);
    const b = Number(d?.bloqueados_fechamento);
    if (!Number.isSafeInteger(n) || !Number.isSafeInteger(b)) throw new Error("CP marcar_excluidos_confirmados: retorno sem contagem");
    marcados = n;
    bloqueados = b;
  }

  return {
    reconciliacao: "ok" as const,
    inicio_ciclo: inicioCiclo,
    universo: m.universo,
    ausentes: m.ausentes,
    marcados_ausentes: m.marcados,
    limpos: m.limpos,
    candidatos: candidatos.length,
    provas: provas.size,
    presentes,
    inconclusivos,
    adiados,
    confirmados: confirmados.length,
    excluidos_marcados: marcados,
    bloqueados_fechamento: bloqueados,
  };
}
