// De qual cliente é a conversa, quando o número está em mais de um cadastro. Quem decide é a vendedora; a regra
// (carteira, opt-out, corrida) mora no banco — `whatsapp_conversa_vincular`, migration 20261224120000. Aqui só se
// lê a lista e se traduz a recusa.

export interface CandidatoConversa {
  clienteId: string;
  atual: boolean;
  podeEscolher: boolean;
  nome: string | null; // null = cliente de outra carteira
  documento: string | null; // 'CNPJ final 0195'
  ultimaCompra: string | null; // 'dd/mm/aaaa'
}

interface LinhaCandidato {
  cliente_id: string; atual: boolean; pode_escolher: boolean; nome: string | null;
  documento_tipo: string | null; documento_final: string | null; ultima_compra: string | null;
}

export function lerCandidatos(linhas: LinhaCandidato[] | null): CandidatoConversa[] {
  // resposta sem lista não é "nenhum cadastro"
  if (!Array.isArray(linhas)) throw new Error('resposta sem a lista de cadastros');
  return linhas.map((l) => ({
    clienteId: l.cliente_id,
    atual: l.atual === true,
    podeEscolher: l.pode_escolher === true,
    nome: l.nome,
    documento: l.documento_tipo && l.documento_final ? `${l.documento_tipo} final ${l.documento_final}` : null,
    ultimaCompra: l.ultima_compra ? l.ultima_compra.slice(0, 10).split('-').reverse().join('/') : null,
  }));
}

export function mensagemDeErroVinculo(e: unknown): string {
  const codigo = (e as { code?: unknown } | null)?.code;
  const texto = (e as { message?: unknown } | null)?.message;
  switch (codigo) {
    case 'WV001': return 'Outra pessoa mudou o cliente desta conversa. Confira a lista atualizada e escolha de novo.';
    case 'WV002': return 'O cliente pediu para parar de receber mensagens. Esta conversa não pode trocar de cliente.';
    case 'WV003': return 'Este número não está mais no cadastro desse cliente. Corrija o cadastro e tente de novo.';
    case 'WV004': return 'Entrou um cadastro novo neste número. Confira a lista atualizada e escolha de novo.';
    case 'WV005': return 'Esta conversa é de um cliente de outra carteira. Peça à gestão para trocar.';
    case '42501': return 'Esse cliente está fora da sua carteira. Peça à gestão.';
    case 'P0002': return 'Esta conversa não existe mais. Recarregue a página.';
    default: return `Não consegui ligar o cliente: ${typeof texto === 'string' && texto ? texto : 'erro desconhecido'}`;
  }
}
