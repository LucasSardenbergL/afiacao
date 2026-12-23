// Qual membro de um grupo de embalagem trava a compra por número velho — espelho do voto
// `grupo_retrato_fora_do_sync` do motor (gerar_pedidos_sugeridos_ciclo, migration 20261223210000).
// Só explica e aponta: quem decide a compra é o motor. O pedido do app a caminho NÃO é lido aqui, por isso
// o inativo zerado com retrato antigo vira um motivo próprio ("só trava com pedido a caminho").

const LIMIAR_MS = 24 * 3_600_000;
const FOLGA_FUTURO_MS = 3_600_000;

type MotivoRetrato = 'retrato_antigo' | 'retrato_antigo_zerado' | 'posicao_congelada';

export interface LeituraMembro {
  /** sku_status_omie.ativo_no_omie; ausente (null) conta como ativo, como no motor. */
  ativoNoOmie: boolean | null;
  estoque: { fisico: number | null; pendente: number | null; sincronizadoEm: string | null } | null;
  /** inventory_position mais recente do SKU. */
  posicao: { saldo: number | null; sincronizadoEm: string | null } | null;
}

export interface DiagnosticoMembro {
  motivo: MotivoRetrato | null;
  /** Data do número velho; null = o número não tem data, ou tem data no futuro. */
  desde: string | null;
  /** O que o motor soma ao grupo por este membro (sem pedido do app a caminho); null = nada lido. */
  somaNoGrupo: number | null;
}

/**
 * Igual ao motor: data no futuro em minoria das linhas recentes é linha isolada, e a referência para em agora. Em maioria
 * é o relógio (do sync, ou o deste navegador, atrasado): vale a própria data, porque o desvio é o mesmo para todas.
 */
export function referenciaDoSync(
  ultimaSync: string | null, agoraMs: number, linhas: { futuras: number; recentes: number },
): string | null {
  if (ultimaSync == null || Date.parse(ultimaSync) <= agoraMs) return ultimaSync;
  return 2 * linhas.futuras <= linhas.recentes ? new Date(agoraMs).toISOString() : ultimaSync;
}

/** Sem referência nada é velho; número sem data é de época desconhecida e vale como o mais velho (igual ao motor). */
function atrasado(em: string | null, ref: string | null): boolean {
  if (ref == null) return false;
  if (em == null) return true;
  return Date.parse(em) < Date.parse(ref) - LIMIAR_MS;
}

/** Data além da referência e de agora (com 1 h de folga) não diz quando o número foi lido: vale como sem data, igual ao motor. */
function dataPossivel(em: string | null, ref: string | null, agoraMs: number): string | null {
  if (em == null) return null;
  const teto = Math.max(ref == null ? agoraMs : Date.parse(ref), agoraMs) + FOLGA_FUTURO_MS;
  return Date.parse(em) <= teto ? em : null;
}

export function diagnosticarMembro(m: LeituraMembro, refSync: string | null, agoraMs: number): DiagnosticoMembro {
  const fisico = m.estoque?.fisico ?? 0;
  const saldo = m.posicao?.saldo ?? 0;
  const soma = Math.max(saldo, fisico) + (m.estoque?.pendente ?? 0);
  const somaNoGrupo = m.estoque == null && m.posicao == null ? null : soma;
  const inativo = m.ativoNoOmie === false;

  const estoqueEm = dataPossivel(m.estoque?.sincronizadoEm ?? null, refSync, agoraMs);
  if (m.estoque != null && atrasado(estoqueEm, refSync)) {
    const motivo = inativo && soma === 0 ? 'retrato_antigo_zerado' : 'retrato_antigo';
    return { motivo, desde: estoqueEm, somaNoGrupo };
  }
  if (inativo && m.posicao != null && saldo > Math.max(fisico, 0)) {
    const em = dataPossivel(m.posicao.sincronizadoEm, refSync, agoraMs);
    if (atrasado(em, refSync)) {
      return { motivo: 'posicao_congelada', desde: em, somaNoGrupo };
    }
  }
  return { motivo: null, desde: null, somaNoGrupo };
}

/** O que decide se tirar o membro do grupo é seguro. null = não lido, e não lido não libera. */
export interface SituacaoCadastro {
  ehBase: boolean;
  ativoNoOmie: boolean | null;
  catalogoAtivo: boolean | null;
  habilitadoReposicao: boolean;
}

/**
 * Por que este membro NÃO pode sair do grupo; null = pode.
 * O motor só impede o galão de comprar por conta própria enquanto ele é membro ATIVO do grupo ([P1-c]): fora dele,
 * um galão vivo e habilitado vira âncora e compra ALÉM do quartinho, sem a conversão. Por isso só sai quem está
 * inativo nas duas fontes e fora da reposição automática.
 */
export function impedimentoDesativar(c: SituacaoCadastro): string | null {
  if (c.ehBase) return 'Embalagem base do grupo: corrija o cadastro ou a quantidade no Omie.';
  if (c.ativoNoOmie !== false || c.catalogoAtivo !== false) {
    return 'Ainda ativa no Omie: corrija lá a quantidade ou, se ela não é mais usada, inative o produto. Depois sincronize.';
  }
  if (c.habilitadoReposicao) return 'Ainda habilitada na reposição automática: desabilite-a nos parâmetros antes de tirar do grupo.';
  return null;
}

function dia(iso: string | null): string {
  if (iso == null) return '(data ausente ou no futuro)';
  return `desde ${new Date(iso).toLocaleDateString('pt-BR', { timeZone: 'America/Sao_Paulo' })}`;
}

export function descreverMotivo(d: DiagnosticoMembro): string | null {
  switch (d.motivo) {
    case 'retrato_antigo': return `estoque sem atualização ${dia(d.desde)}`;
    case 'retrato_antigo_zerado': return `estoque zerado, sem atualização ${dia(d.desde)} (só trava com pedido a caminho)`;
    case 'posicao_congelada': return `posição de estoque parada ${dia(d.desde)}`;
    default: return null;
  }
}
