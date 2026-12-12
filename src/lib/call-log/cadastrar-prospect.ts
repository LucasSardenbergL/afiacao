// src/lib/call-log/cadastrar-prospect.ts
import { supabase } from '@/integrations/supabase/client';
import { mensagemDeErro } from '@/lib/erro-mensagem';

export type ResultadoCadastrarProspect =
  | { ok: true; prospectId: string; novo: boolean; linhas: number }
  | { ok: false; codigo: string; mensagem: string };

/**
 * Mensagem por SQLSTATE da RPC (supabase/migrations/20261212200000_telefonia_prospects.sql). Casar a MARCA
 * do ramo: um erro desconhecido cai na mensagem do servidor, nunca num "ok".
 */
const MENSAGENS: Record<string, string> = {
  TP001: 'Ligação não encontrada entre as suas.',
  TP002: 'Esta ligação já está associada a um cliente.',
  TP003: 'Esta ligação não tem mais o número (anonimizada após 90 dias).',
  TP004: 'Número inválido ou de preenchimento: não dá para cadastrar.',
  TP005: 'Este número já consta no cadastro de cliente. Use "associar".',
  TP006: 'Informe o nome (2 a 120 caracteres); empresa até 160.',
  TP007: 'A ligação não ficou vinculada. Nada foi gravado; tente de novo.',
  '42501': 'Sem permissão para cadastrar prospect.',
};

function mensagemDoCodigo(codigo: string, fallback: string): string {
  return MENSAGENS[codigo] ?? fallback;
}

/**
 * "Cadastrar prospect" a partir de uma ligação do histórico (Fase 3.5). Tudo acontece na RPC, numa transação:
 * o servidor lê o telefone da LIGAÇÃO (nunca do front), confere dona/cliente/número, recusa número que o
 * `resolver_cliente_por_telefone` conhece, grava (ou reusa e corrige) o prospect da vendedora e vincula as
 * ligações dela daquele número sem cliente nem prospect. Sem vínculo da linha escolhida a RPC lança e nada
 * fica gravado. A identidade é o JWT real (`auth.uid()`): quem chama já esconde a ação na lente.
 */
export async function cadastrarProspectDaLigacao(args: {
  callId: string;
  nome: string;
  empresa: string | null;
}): Promise<ResultadoCadastrarProspect> {
  try {
    const { data, error } = await supabase.rpc('telefonia_cadastrar_prospect', {
      p_call_id: args.callId,
      p_nome: args.nome.trim(),
      ...(args.empresa?.trim() ? { p_empresa: args.empresa.trim() } : {}),
    }).range(0, 0); // a RPC devolve exatamente 1 linha (RETURN QUERY SELECT único): o range só fixa isso
    if (error) {
      const codigo = error.code ?? 'erro';
      return { ok: false, codigo, mensagem: mensagemDoCodigo(codigo, error.message) };
    }
    const linha = Array.isArray(data) ? data[0] : undefined;
    if (!linha?.prospect_id) {
      // Resposta sem a linha de retorno: não há prova de que gravou — nunca vira sucesso.
      return { ok: false, codigo: 'sem_retorno', mensagem: 'O servidor não confirmou o cadastro.' };
    }
    return { ok: true, prospectId: linha.prospect_id, novo: linha.novo, linhas: linha.linhas };
  } catch (e) {
    return { ok: false, codigo: 'excecao', mensagem: mensagemDeErro(e) ?? 'erro inesperado' };
  }
}
