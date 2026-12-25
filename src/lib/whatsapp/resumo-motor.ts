// Lê o resumo que a edge whatsapp-disparo-rota grava em acoes_execucoes.detalhes (interface Resumo do index.ts dela).

/** Na ordem em que aparecem: [singular, plural]. */
const DECISOES: ReadonlyMap<string, readonly [string, string]> = new Map([
  ['incerto', ['sem confirmação', 'sem confirmação']],
  ['enviado_sem_orcamento', ['enviada sem orçamento', 'enviadas sem orçamento']],
  ['falhou', ['falhou', 'falharam']],
  ['enviado', ['enviada', 'enviadas']],
  ['simulado', ['simulada', 'simuladas']],
  ['travado', ['travada', 'travadas']],
  ['pulado', ['pulada', 'puladas']],
  ['adiado', ['adiada', 'adiadas']],
]);
const PEDEM_ATENCAO = ['incerto', 'enviado_sem_orcamento', 'falhou'];

const objeto = (v: unknown): Record<string, unknown> | null =>
  typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : null;

/** null = detalhe ilegível (a tela diz que não leu; nunca "nada enviado"). */
export function resumoDoMotor(detalhes: unknown): { texto: string; atencao: boolean } | null {
  const d = objeto(detalhes);
  const por = objeto(d?.por_decisao);
  if (!d || !por || typeof d.motivo !== 'string') return null;
  if (d.motivo === 'sem_rota_amanha') return { texto: 'sem rota no dia seguinte', atencao: false };

  const partes: string[] = [];
  if (typeof d.data_rota === 'string') partes.push(`rota ${d.data_rota.slice(8, 10)}/${d.data_rota.slice(5, 7)}`);
  if (d.motivo === 'fila_vazia') partes.push('fila vazia');
  else if (d.motivo === 'ninguem_no_piloto') {
    partes.push(`nenhum cliente liberado no piloto${typeof d.fila_rota === 'number' ? ` (${d.fila_rota} na fila)` : ''}`);
  }
  const contagens = Object.entries(por).filter((e): e is [string, number] => typeof e[1] === 'number' && e[1] > 0);
  const ordem = [...DECISOES.keys()];
  const posicao = (k: string) => (ordem.includes(k) ? ordem.indexOf(k) : -1); // desconhecida vem primeiro
  contagens.sort(([a], [b]) => posicao(a) - posicao(b));
  for (const [k, n] of contagens) {
    const rotulo = DECISOES.get(k);
    partes.push(`${n} ${rotulo ? rotulo[n === 1 ? 0 : 1] : k}`);
  }
  if (typeof d.parou_por === 'string') partes.push(`parou antes do fim (${d.parou_por})`);
  return {
    texto: partes.join(' · '),
    atencao: contagens.some(([k]) => PEDEM_ATENCAO.includes(k) || !DECISOES.has(k)),
  };
}
