import type { EntradaFila, LinhaRascunhoFila, LinhaSemEmpresaFila, MensagemFila } from './tipos';

export type FiltroFila = 'todos' | 'rascunho' | 'veja' | 'nao_lidas';

export const FILTROS: { valor: FiltroFila; rotulo: string }[] = [
  { valor: 'todos', rotulo: 'Todos' },
  { valor: 'rascunho', rotulo: 'Com rascunho' },
  { valor: 'veja', rotulo: 'Veja' },
  { valor: 'nao_lidas', rotulo: 'Não lidas' },
];

const EMPRESAS: Record<string, string> = { oben: 'Oben', colacor: 'Colacor', colacor_sc: 'Colacor SC' };
export const nomeEmpresa = (e: string) => EMPRESAS[e] ?? e;
/** A SC é digitada à mão no Omie dela: o rascunho sai pronto para copiar. */
export const tituloRascunho = (e: string) => (e === 'colacor_sc' ? 'Colacor SC — pronto para digitar' : nomeEmpresa(e));

const MOTIVOS: Record<string, string> = {
  cota_negada: 'o limite de uso da IA foi atingido',
  transcricao_vazia: 'o áudio não tinha fala que desse para entender',
  transcricao_falhou: 'a transcrição do áudio falhou',
  midia_nao_suportada: 'o cliente mandou um arquivo que o agente não lê',
  midia_nao_baixada: 'não foi possível baixar o áudio ou a imagem',
  midia_parcial: 'uma parte da mensagem é um arquivo que o agente não lê',
  modelo_falhou: 'a IA não respondeu',
  saida_invalida: 'a IA respondeu de um jeito que não dá para usar',
  tentativas_esgotadas: 'a leitura falhou três vezes',
  sem_leitura_no_prazo: 'a leitura não saiu no prazo',
  agente_desligado: 'o agente foi desligado',
};
export const textoMotivo = (m: string | null) => (m ? (MOTIVOS[m] ?? 'motivo não identificado') : null);

export type Tom = 'success' | 'warning' | 'error' | 'info';
export const TOM_CLASSE: Record<Tom, string> = {
  success: 'text-status-success',
  warning: 'text-status-warning',
  error: 'text-status-error',
  info: 'text-status-info',
};

/** Entrada já lida cuja última mensagem ficou sem leitura: o resultado é o de antes dela. `midia_parcial` é de leitura feita. */
const releituraFalhou = (e: EntradaFila) => !!e.motivo && e.motivo !== 'midia_parcial' && !!e.resultado && e.resultado !== 'nao_lida';

/** O que a equipe lê no topo do cartão. */
export function situacaoEntrada(e: EntradaFila): { texto: string; tom: Tom; detalhe: string | null } {
  if (e.estado === 'coletando' || e.estado === 'processando') {
    return { texto: 'Aguardando leitura', tom: 'info', detalhe: e.resultado ? 'chegou mensagem nova; abaixo, a leitura anterior' : null };
  }
  const motivo = textoMotivo(e.motivo);
  if (e.resultado === 'nao_lida') return { texto: 'Não consegui ler, veja a mensagem', tom: 'error', detalhe: motivo };
  if (releituraFalhou(e)) {
    return { texto: `${e.resultado === 'pedido' ? 'Pedido, mas a' : 'A'} última mensagem não foi lida`, tom: 'warning', detalhe: motivo };
  }
  if (e.resultado === 'pedido') return { texto: 'Pedido', tom: motivo ? 'warning' : 'success', detalhe: motivo };
  return { texto: 'Veja esta mensagem', tom: 'warning', detalhe: motivo };
}

export function passaNoFiltro(e: EntradaFila, filtro: FiltroFila): boolean {
  switch (filtro) {
    case 'rascunho':
      return e.rascunhos.some((r) => r.estado === 'pendente');
    case 'veja':
      return e.resultado === 'incerto';
    case 'nao_lidas':
      return e.resultado === 'nao_lida' || e.estado === 'coletando' || e.estado === 'processando' || releituraFalhou(e);
    default:
      return true;
  }
}

const numero = new Intl.NumberFormat('pt-BR', { maximumFractionDigits: 10 });
/** Quantidade não dita é "sem quantidade": nunca 0 nem 1. O palpite do modelo aparece como palpite. */
export function textoQuantidade(l: Pick<LinhaRascunhoFila, 'quantidade' | 'quantidade_sugerida'>): string {
  if (l.quantidade !== null) {
    const texto = numero.format(l.quantidade);
    return texto === '0' ? 'quantidade ilegível, veja a mensagem' : texto;
  }
  return l.quantidade_sugerida !== null ? `sem quantidade (seria ${numero.format(l.quantidade_sugerida)}?)` : 'sem quantidade';
}

export function textoPendencia(l: LinhaSemEmpresaFila): string {
  if (l.pendencia === 'empresa') {
    const contas = [...new Set(l.candidatos.map((c) => nomeEmpresa(c.empresa)))].sort((a, b) => b.localeCompare(a, 'pt-BR'));
    return contas.length > 1 ? `existe na ${contas.join(' e na ')}` : 'falta decidir a empresa';
  }
  if (l.pendencia === 'produto') return 'mais de um produto possível';
  return 'não achei no cadastro';
}

export function textoMensagem(m: MensagemFila): string {
  const texto = m.transcript?.trim() || m.body?.trim();
  const midia = m.type === 'audio' ? 'Áudio' : m.type === 'image' ? 'Imagem' : m.type === 'text' ? null : 'Arquivo';
  if (midia) return texto ? `${midia}: ${texto}` : m.type === 'audio' ? 'Áudio sem transcrição' : `${midia} sem texto`;
  return texto || 'Mensagem sem texto';
}

export function nomeEntrada(e: EntradaFila): string {
  return e.cliente?.nome || e.contato_nome || `Telefone final ${e.telefone_final}`;
}

/** Hora de São Paulo, de qualquer aparelho. */
export const dataHora = (iso: string) =>
  new Date(iso).toLocaleString('pt-BR', { timeZone: 'America/Sao_Paulo', day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' });

export const plural = (n: number, um: string, muitos: string) => `${n} ${n === 1 ? um : muitos}`;
