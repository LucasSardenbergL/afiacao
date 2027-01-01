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

// Outra conversa do mesmo celular (com ou sem o 9) que não tem o mesmo cliente desta: o envio automático barra as duas.
export type SituacaoOutraConversa = 'corrigir' | 'gestao' | 'outro_numero' | 'parou';
export interface OutraConversa { conversaId: string; situacao: SituacaoOutraConversa }

export function lerOutrasConversas(linhas: { conversa_id: string; situacao: string }[] | null): OutraConversa[] {
  // resposta sem lista não é "nenhuma outra conversa"
  if (!Array.isArray(linhas)) throw new Error('resposta sem a lista de conversas');
  return linhas.map((l) => {
    if (l.situacao !== 'corrigir' && l.situacao !== 'gestao' && l.situacao !== 'outro_numero' && l.situacao !== 'parou') {
      throw new Error('situação desconhecida da outra conversa');
    }
    return { conversaId: l.conversa_id, situacao: l.situacao };
  });
}

/** `soLeitura`: na lente "Ver como" a carteira conferida é a de quem olha, não a da pessoa vista: sem instrução. */
export function textoOutraConversa(s: SituacaoOutraConversa, soLeitura: boolean): string {
  const base = 'Este celular tem outra conversa sem o mesmo cliente, e o envio automático fica parado.';
  if (soLeitura && (s === 'corrigir' || s === 'gestao')) return base;
  switch (s) {
    case 'corrigir': return `${base} Abra a outra conversa e escolha o mesmo cliente nela, ou corrija o desta.`;
    case 'gestao': return `${base} Há cliente de outra carteira: peça à gestão para acertar.`;
    case 'outro_numero': return 'Um número parecido com este (com ou sem o 9) tem outra conversa e pode ser outro telefone. O envio automático fica parado: peça à gestão para conferir os telefones do cadastro.';
    case 'parou': return 'Na outra conversa deste celular, a pessoa pediu para parar. O envio automático não sai para este número.';
  }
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
