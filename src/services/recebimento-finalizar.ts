import { supabase } from '@/integrations/supabase/client';
import { mensagemDeErro } from '@/lib/erro-mensagem';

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
  '42501': 'só a equipe interna pode finalizar a conferência',
  P0002: 'NF-e não encontrada',
};

export async function finalizarConferencia(nfeId: string, cliente: typeof supabase = supabase): Promise<DesfechoConferencia> {
  const { data, error } = await cliente.rpc('finalizar_conferencia', { p_nfe_id: nfeId });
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
