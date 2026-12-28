/**
 * Agenda do ciclo de compras para o cabeçalho de Gerir pedidos. Substitui o antigo "Janela de override até 09:30 /
 * Disparando em breve / Ciclo finalizado", que lia horários FIXOS de um cron de disparo das 10:00 removido em
 * 2026-10 (docs/agent/reposicao.md, "Janela do portal"). Tudo aqui é puro (recebe o "agora").
 *
 * O que é dado e o que é agenda:
 *  - "último cálculo" é DADO: `reposicao_motor_run.criado_em` (a RPC do motor carimba cada execução, cron ou botão).
 *  - "próxima rodada" é a AGENDA do cron (`gerar-pedidos-diario-oben` 15 9 UTC + `gerar-pedidos-intraday-oben`
 *    15 10,12,14,16,18,20 UTC = 06:15 · 07:15 · 09:15 · 11:15 · 13:15 · 15:15 · 17:15 em SP, todos os dias), CONFERIDA
 *    contra o dado: se a rodada prevista mais recente não carimbou o motor, a tela diz que ela não registrou
 *    (medido em prod, 16–21/12: rodadas somem — 19/12 sem 09:15 e 13:15, 21/12 sem 09:15).
 *  - "portal" é a regra da janela que o disparo aplica (`disparar-pedidos-aprovados/janela-portal.ts`): sábado 12:00
 *    até segunda 06:00. A cópia abaixo é provada igual à da edge por teste (ciclo-agenda.test.ts).
 */

/** Horários (SP) em que o cron chama o motor. Mudou o cron (cron.job), mude aqui. */
export const HORARIOS_MOTOR_SP: readonly (readonly [number, number])[] = [
  [6, 15], [7, 15], [9, 15], [11, 15], [13, 15], [15, 15], [17, 15],
];
/** A rodada leva segundos, mas o net.http_post pode atrasar: só cobra o carimbo 20 min depois do horário. */
const FOLGA_RODADA_MS = 20 * 60_000;

// Hora de SP pelo deslocamento FIXO -03:00 (sem horário de verão desde 2019) — mesmo padrão de importar-portal.ts.
const OFFSET_SP_MS = 3 * 3600_000;
const DIA_MS = 86_400_000;

function inicioDoDiaSp(agora: Date): number {
  const sp = new Date(agora.getTime() - OFFSET_SP_MS);
  return Date.UTC(sp.getUTCFullYear(), sp.getUTCMonth(), sp.getUTCDate()) + OFFSET_SP_MS;
}

/** Instantes (UTC real) das rodadas de ontem, hoje e amanhã, em ordem. */
function rodadasAoRedor(agora: Date): number[] {
  const hoje = inicioDoDiaSp(agora);
  const out: number[] = [];
  for (const dia of [-1, 0, 1]) {
    for (const [h, m] of HORARIOS_MOTOR_SP) out.push(hoje + dia * DIA_MS + (h * 60 + m) * 60_000);
  }
  return out;
}

/** Próxima rodada automática do motor (estritamente depois de `agora`). */
export function proximaRodadaMotor(agora: Date): Date {
  const t = agora.getTime();
  return new Date(rodadasAoRedor(agora).find((r) => r > t) as number);
}

/**
 * A rodada prevista mais recente (já vencida a folga) que NÃO carimbou o motor, ou `null` se carimbou.
 * `ultimoCalculo` = `reposicao_motor_run.criado_em` mais recente; `null` = nenhum cálculo registrado (aí a última
 * rodada prevista conta como não registrada — ausente não é "em dia").
 */
export function rodadaNaoRegistrada(agora: Date, ultimoCalculo: string | null): Date | null {
  const t = agora.getTime();
  const vencidas = rodadasAoRedor(agora).filter((r) => r + FOLGA_RODADA_MS <= t);
  const ultimaPrevista = vencidas[vencidas.length - 1];
  if (ultimaPrevista == null) return null;
  const calc = ultimoCalculo ? Date.parse(ultimoCalculo) : NaN;
  // Tolerância de 1 min ANTES do horário: o cron dispara no :15:00 e o carimbo nunca vem antes, mas relógios variam.
  if (Number.isFinite(calc) && calc >= ultimaPrevista - 60_000) return null;
  return new Date(ultimaPrevista);
}

const FMT_PORTAL = new Intl.DateTimeFormat('en-US', {
  timeZone: 'America/Sao_Paulo', weekday: 'short', hour: '2-digit', hourCycle: 'h23',
});

/** true ⇔ `agora` cai entre sábado 12:00 e segunda 06:00 (SP). CÓPIA de `portalSayerlackFechado` da edge. */
export function portalSayerlackFechado(agora: Date): boolean {
  const partes = FMT_PORTAL.formatToParts(agora);
  const dia = partes.find((p) => p.type === 'weekday')?.value;
  const hora = Number(partes.find((p) => p.type === 'hour')?.value);
  if (!dia || !Number.isFinite(hora)) return false; // sem leitura do relógio: não bloqueia (igual à edge)
  if (dia === 'Sun') return true;
  if (dia === 'Sat') return hora >= 12;
  if (dia === 'Mon') return hora < 6;
  return false;
}

/** Quando o portal reabre (segunda 06:00 SP) — só faz sentido com o portal fechado; aberto → `null`. */
export function reaberturaPortal(agora: Date): Date | null {
  if (!portalSayerlackFechado(agora)) return null;
  const hoje = inicioDoDiaSp(agora);
  for (let dia = 0; dia <= 3; dia++) {
    const alvo = hoje + dia * DIA_MS + 6 * 3600_000;
    if (alvo > agora.getTime() && !portalSayerlackFechado(new Date(alvo))) return new Date(alvo);
  }
  return null;
}

/**
 * true ⇔ o último cálculo rodou no fim de semana de compras (a mesma janela do portal), então o motor não sugeriu compra de
 * fornecedor nenhum (`reposicao_portal_fechado_para`, 20261227230000). Olha a hora do CÁLCULO, não a de agora: no sábado entre 12:00 e a
 * rodada seguinte as sugestões ainda estão lá, e na segunda elas só voltam quando o motor rodar de novo.
 */
export function comprasPausadas(ultimoCalculo: string | null): boolean {
  const calc = ultimoCalculo ? Date.parse(ultimoCalculo) : NaN;
  return Number.isFinite(calc) && portalSayerlackFechado(new Date(calc));
}

/**
 * true ⇔ o último cálculo rodou no sábado antes das 12:00: só a Sayerlack recebe sugestão, os outros fornecedores não atendem
 * no sábado (`reposicao_portal_fechado_para`, 20261228000000).
 */
export function soSayerlackNoCalculo(ultimoCalculo: string | null): boolean {
  const calc = ultimoCalculo ? Date.parse(ultimoCalculo) : NaN;
  return Number.isFinite(calc) && !comprasPausadas(ultimoCalculo)
    && FMT_PORTAL.formatToParts(new Date(calc)).find((p) => p.type === 'weekday')?.value === 'Sat';
}

/** true ⇔ `agora` é sábado antes das 12:00 (SP): só a Sayerlack atende. */
export function sabadoSoSayerlack(agora: Date): boolean {
  return soSayerlackNoCalculo(agora.toISOString());
}
