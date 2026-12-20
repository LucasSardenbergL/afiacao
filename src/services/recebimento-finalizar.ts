import { supabase } from '@/integrations/supabase/client';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { getQueuedByKindDeQualquerDono } from '@/lib/offline-queue';
import { KIND_CONTAGEM_EVENTO } from '@/services/recebimento-contagem';

/**
 * Recebimento 1.3 + P0.1 — fim da conferência pela RPC `finalizar_conferencia`
 * (db/2026-12-19-recebimento-1-3-conferencia-congelada.sql).
 *
 * O BANCO decide o desfecho (todo item conferido com contada = esperada → `conferido`; algum em
 * divergência → `divergencia`), trava a NF e grava a trilha. Antes, a tela gravava o status que ELA
 * calculava, sobre um cache que podia estar atrás do servidor. Depois de finalizada, itens, lotes e
 * status ficam congelados no banco para qualquer escritor (inclusive a fila offline).
 */
export type DesfechoConferencia = 'conferido' | 'divergencia';

/** SQLSTATE da migration → frase para o conferente. O texto do banco fica no fim, para o suporte. */
const MOTIVO_POR_CODIGO: Record<string, string> = {
  REC20: 'a NF não está mais em conferência',
  REC21: 'há uma efetivação em andamento nesta NF — aguarde ela terminar',
  REC23: 'a conferência ainda não está completa',
  REC24: 'a conferência mudou desde que a tela foi carregada — revise e finalize de novo',
  '55P03': 'outra operação está mexendo nesta NF agora — tente de novo em instantes',
  '42501': 'você não tem permissão para finalizar esta conferência (equipe interna com vínculo ao armazém da NF)',
  P0002: 'NF-e não encontrada',
};

/**
 * `desfechoEsperado`: o que a TELA mostrou ao conferente. Se o banco chegou a outro desfecho, a RPC
 * recusa com REC24 — a ação apresentada como divergência nunca vira efetivação, nem o contrário.
 */
export async function finalizarConferencia(
  nfeId: string,
  desfechoEsperado: DesfechoConferencia,
  cliente: typeof supabase = supabase,
): Promise<DesfechoConferencia> {
  const { data, error } = await cliente.rpc('finalizar_conferencia', { p_nfe_id: nfeId, p_desfecho_esperado: desfechoEsperado });
  if (error) {
    const motivo = MOTIVO_POR_CODIGO[error.code ?? ''];
    const detalhe = mensagemDeErro(error) ?? 'erro sem mensagem';
    throw new Error(motivo ? `${motivo} (${detalhe})` : detalhe);
  }
  if (data !== 'conferido' && data !== 'divergencia') {
    // Resposta fora do contrato não é sucesso (ausente ≠ conferido).
    throw new Error(`resposta inesperada ao finalizar: ${JSON.stringify(data)}`);
  }
  return data;
}

/** Kinds da fila offline que mudam a conferência (o CT-e não é congelado). */
// O legado `recebimento.confirm-unit` segue contado até o flush descartá-lo (1.2): finalizar antes
// esconderia do conferente que há contagem antiga a refazer.
const KINDS_DA_CONFERENCIA = [KIND_CONTAGEM_EVENTO, 'recebimento.confirm-unit', 'recebimento.report-divergencia'] as const;

/**
 * Quantas leituras DESTA NF ainda esperam na fila offline DESTE aparelho, de QUALQUER conferente
 * (Codex 1.3 re-verificação P1: A enfileira, B finaliza no mesmo coletor). Finalizar com elas
 * pendentes congelaria a NF e elas seriam recusadas para sempre no flush (REC20). Não depende de
 * saber quem é o usuário: sem `getUser`, não há leitura que falhe e devolva zero. A fila de OUTRO
 * aparelho chega depois e é recusada pelo banco, sem gravar nada.
 */
export function pendenciasOfflineDaNf(nfeId: string): number {
  return KINDS_DA_CONFERENCIA.reduce(
    (n, kind) =>
      n + getQueuedByKindDeQualquerDono<{ nfeId?: unknown }>(kind).filter((m) => m.variables?.nfeId === nfeId).length,
    0,
  );
}
