// Textos da regra "depois de fechado, o resultado do mês só muda se alguém reabrir". Quem decide é o banco (migration
// 20261226200000); aqui a recusa e o recálculo pulado viram frase para quem está na tela.
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { parsePostgresFinanceiroError } from './error-handler';

const NOMES: Record<string, string> = { oben: 'Oben', colacor: 'Colacor', colacor_sc: 'Colacor SC' };
const nome = (co: string) => NOMES[co] ?? co;
const br = (iso: string) => iso.split('-').reverse().join('/');

function diaSeguinte(iso: string): string {
  const [a, m, d] = iso.split('-').map(Number);
  return new Date(Date.UTC(a, m - 1, d + 1)).toISOString().slice(0, 10);
}

type MesPulado = { company: string; ano: number; mes: number; travado_por: string | null };

/** Frase com os meses que o recálculo do DRE pulou por estarem fechados; null = recalculou tudo o que foi pedido. */
export function avisoMesesPulados(resposta: unknown): string | null {
  const pulados = (resposta as { meses_pulados?: MesPulado[] } | null | undefined)?.meses_pulados;
  if (!Array.isArray(pulados) || pulados.length === 0) return null;
  const porEmpresa = new Map<string, Set<string>>();
  for (const p of pulados) {
    const mes = `${String(p.mes).padStart(2, '0')}/${p.ano}`;
    // Pode travar um fechamento POSTERIOR: é esse que precisa ser reaberto, então a frase diz qual.
    const trava = p.travado_por ? p.travado_por.split('-').reverse().join('/') : mes;
    const meses = porEmpresa.get(p.company) ?? new Set<string>();
    meses.add(trava === mes ? mes : `${mes} (pelo fechamento de ${trava})`);
    porEmpresa.set(p.company, meses);
  }
  const lista = [...porEmpresa].map(([co, meses]) => `${nome(co)} ${[...meses].join(', ')}`).join('; ');
  return `Não recalculado, porque está fechado: ${lista}. Para recalcular, reabra o mês em Fechamento.`;
}

/** Recusa ao gravar evento recorrente/eventual que cai em mês fechado; null = o erro é outro. */
export function mensagemEventoEmMesFechado(
  err: unknown,
  tipo: 'recorrentes' | 'eventuais',
  acao: 'criar' | 'alterar' | 'remover',
): string | null {
  const e = parsePostgresFinanceiroError(err);
  if (e.kind !== 'period_locked') return null;
  const base = `${e.periodo} já está fechado para ${nome(e.empresa)}, e este evento mudaria esse mês.`;
  const reabrir = 'Para corrigir o passado, reabra o mês em Fechamento.';
  // Pode travar um fechamento POSTERIOR ao mês do evento: é esse que precisa ser reaberto.
  if (tipo === 'eventuais') return `${base} Para corrigir o passado, reabra ${br(e.lastClosed).slice(3)} em Fechamento.`;
  const fim = br(e.lastClosed);
  const inicio = br(diaSeguinte(e.lastClosed));
  if (acao === 'criar') return `${base} Cadastre com início a partir de ${inicio}. ${reabrir}`;
  if (acao === 'remover') return `${base} Em vez de remover, edite o evento e preencha o fim com ${fim}. ${reabrir}`;
  return `${base} Para mudar daqui em diante, preencha só o fim deste evento com ${fim} e crie outro com início em ${inicio}. ${reabrir}`;
}

/** Erro das ações de fechamento, sem o código interno na frente. */
export function mensagemDeFechamento(err: unknown): string {
  return (mensagemDeErro(err) ?? 'Erro desconhecido').replace(/^FECHAMENTO_SEM_DRE: o/, 'O').replace(/^FECHAMENTO_SO_REABRINDO: /, '');
}
