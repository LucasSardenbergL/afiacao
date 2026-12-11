// Badge Prime na fila da vendedora (spec 2026-07-09 §7 Telas: "Vendedora (Meu Dia): badge Prime +
// franquia restante — gatilho de ligação"). Puro: recebe linhas de `v_prime_extrato_mensal` e devolve,
// por cliente, o que o badge pode afirmar SEM fabricar número.
//
// Honestidade (spec §7 "Honestidade embutida"): mês sem registro é "sem uso registrado", nunca
// "franquia cheia" — a v1 registra o uso à mão, então zero registro ≠ zero uso medido. A view devolve
// `dentes_restantes = franquia` nesse caso; aqui ele vira `null`.

// Mora no módulo da FILA (dono da superfície), não no `prime`: a fila lê a view do Prime pelo banco,
// sem importar código do outro módulo de negócio (gate de fronteiras F2).

export type BadgePrime =
  | { tipo: 'sem_uso_registrado'; franquia: number }
  | { tipo: 'restam'; restantes: number; franquia: number }
  | { tipo: 'esgotada'; excedentes: number; franquia: number }
  /** Mais de uma assinatura ativa no mês para o mesmo cliente: não escolho uma, digo só "Prime". */
  | { tipo: 'ambigua' };

/** Recorte de uma linha de `v_prime_extrato_mensal`. */
export interface LinhaBadgePrime {
  customer_user_id: string;
  status: string;
  competencia: string;
  franquia_total: number;
  dentes_restantes: number;
  dentes_excedentes: number;
  n_registros: number;
}

function badgeDaLinha(l: LinhaBadgePrime): BadgePrime {
  if (l.n_registros === 0) return { tipo: 'sem_uso_registrado', franquia: l.franquia_total };
  if (l.dentes_restantes > 0) return { tipo: 'restam', restantes: l.dentes_restantes, franquia: l.franquia_total };
  return { tipo: 'esgotada', excedentes: l.dentes_excedentes, franquia: l.franquia_total };
}

/**
 * Só assinatura `ativa` na competência `mes` (YYYY-MM-01, fuso SP) gera badge. Suspensa/cancelada não
 * aparece: a franquia está congelada (regra de banco) e o badge viraria convite a prometer o que não vale.
 */
export function badgesPrimeDaCarteira(linhas: readonly LinhaBadgePrime[], mes: string): Map<string, BadgePrime> {
  const porCliente = new Map<string, LinhaBadgePrime[]>();
  for (const l of linhas) {
    if (l.status !== 'ativa' || l.competencia !== mes) continue;
    const lista = porCliente.get(l.customer_user_id) ?? [];
    lista.push(l);
    porCliente.set(l.customer_user_id, lista);
  }
  const saida = new Map<string, BadgePrime>();
  for (const [cliente, lista] of porCliente) {
    saida.set(cliente, lista.length === 1 ? badgeDaLinha(lista[0]) : { tipo: 'ambigua' });
  }
  return saida;
}

const fmt = (n: number) => Math.round(n).toLocaleString('pt-BR');

/** Texto curto do badge (cabe na linha de badges da fila). */
export function rotuloBadgePrime(b: BadgePrime): string {
  switch (b.tipo) {
    case 'sem_uso_registrado':
      return 'Prime · sem uso registrado no mês';
    case 'restam':
      return `Prime · restam ${fmt(b.restantes)} de ${fmt(b.franquia)} dentes`;
    case 'esgotada':
      return b.excedentes > 0 ? `Prime · franquia esgotada (+${fmt(b.excedentes)} dentes)` : 'Prime · franquia esgotada';
    case 'ambigua':
      return 'Prime';
  }
}
