// Qual membro de um grupo de embalagem trava a compra por número velho — espelho do voto
// `grupo_retrato_fora_do_sync` do motor (gerar_pedidos_sugeridos_ciclo, migration 20261222120000).
// Só explica e aponta: quem decide a compra é o motor. O pedido do app a caminho NÃO é lido aqui, por isso
// o inativo zerado com retrato antigo vira um motivo próprio ("só trava com pedido a caminho").

const LIMIAR_MS = 24 * 3_600_000;

export type MotivoRetrato = 'retrato_antigo' | 'retrato_antigo_zerado' | 'posicao_congelada';

export interface LeituraMembro {
  /** sku_status_omie.ativo_no_omie; ausente (null) conta como ativo, como no motor. */
  ativoNoOmie: boolean | null;
  estoque: { fisico: number | null; pendente: number | null; sincronizadoEm: string | null } | null;
  /** inventory_position mais recente do SKU. */
  posicao: { saldo: number | null; sincronizadoEm: string | null } | null;
}

export interface DiagnosticoMembro {
  motivo: MotivoRetrato | null;
  /** Data do número velho; null = o número não tem data. */
  desde: string | null;
  /** O que o motor soma ao grupo por este membro (sem pedido do app a caminho); null = nada lido. */
  somaNoGrupo: number | null;
}

/** null quando falta uma das datas: sem data não se afirma que é velho. */
function atrasado(em: string | null, ref: string | null): boolean | null {
  if (em == null || ref == null) return null;
  return Date.parse(em) < Date.parse(ref) - LIMIAR_MS;
}

export function diagnosticarMembro(m: LeituraMembro, refSync: string | null): DiagnosticoMembro {
  const fisico = m.estoque?.fisico ?? 0;
  const saldo = m.posicao?.saldo ?? 0;
  const soma = Math.max(saldo, fisico) + (m.estoque?.pendente ?? 0);
  const somaNoGrupo = m.estoque == null && m.posicao == null ? null : soma;
  const inativo = m.ativoNoOmie === false;

  if (atrasado(m.estoque?.sincronizadoEm ?? null, refSync) === true) {
    const motivo = inativo && soma === 0 ? 'retrato_antigo_zerado' : 'retrato_antigo';
    return { motivo, desde: m.estoque?.sincronizadoEm ?? null, somaNoGrupo };
  }
  if (inativo && m.posicao != null && saldo > Math.max(fisico, 0)) {
    const em = m.posicao.sincronizadoEm;
    if (em == null || atrasado(em, refSync) === true) {
      return { motivo: 'posicao_congelada', desde: em, somaNoGrupo };
    }
  }
  return { motivo: null, desde: null, somaNoGrupo };
}

function dia(iso: string | null): string {
  if (iso == null) return 'sem data';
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
