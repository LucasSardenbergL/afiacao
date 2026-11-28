// Volta da edição para a lista /sales COM o recorte de onde se saiu (busca, aba, status, período,
// cliente) — antes o salvar levava sempre a `/sales` crua e o vendedor perdia o filtro (revisão /sales #49).

const LISTA = '/sales';

/** Estado de navegação que a lista manda ao abrir a edição: de onde ela veio. */
export interface EstadoDaEdicao {
  voltarPara: string;
}

/** O estado a levar para `/sales/edit/:id` a partir da URL atual da lista. */
export function estadoDaEdicao(pathname: string, search: string): EstadoDaEdicao {
  return { voltarPara: `${pathname}${search}` };
}

/**
 * Para onde o editor volta: o `voltarPara` do estado de navegação quando ele é a LISTA (`/sales` ou
 * `/sales?…`); qualquer outra coisa — ausente, outra rota, URL externa, `//host` — cai em `/sales`.
 * O estado vem do histórico do navegador: não se confia nele para mandar a outro lugar.
 */
export function destinoDaVolta(estado: unknown): string {
  const v = estado && typeof estado === 'object' ? (estado as { voltarPara?: unknown }).voltarPara : undefined;
  if (typeof v !== 'string') return LISTA;
  if (v === LISTA) return v;
  if (v.startsWith(`${LISTA}?`) && !/[\s\\]/.test(v)) return v;
  return LISTA;
}
