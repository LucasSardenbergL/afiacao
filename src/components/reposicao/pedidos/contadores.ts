import { vereditoPainel, type PainelPortal } from './importar-portal';

/**
 * Contadores do cabeçalho de Gerir pedidos (revisão Codex 2026-12-19, item "contadores unificados"). Antes: o botão
 * "N precisa de atenção" contava SÓ a fila de atenção e, com ela vazia, dizia "Tudo em dia" mesmo com pendência do
 * portal Sayerlack na tela logo abaixo. Agora: um contador por categoria, cada um com atalho, e "Tudo em dia" SÓ com
 * as três leituras feitas e zeradas.
 *
 * Contagem única: o mesmo pedido entra numa categoria só, na ordem travados → portal → pedido de compra sumido.
 *  - portal = `pendentesUnicos` (protocolos distintos, calculado no banco sobre TODAS as linhas) menos os protocolos
 *    cujo pedido já está em "travados". O desconto só enxerga as linhas que a RPC devolve (50 por lista): com lista
 *    cortada pode contar a mais, nunca a menos — o lado seguro para um alarme.
 *  - pedido de compra sumido = candidatos cujo pedido não está nas duas anteriores.
 */
export type Leitura<T> =
  | { estado: 'carregando' }
  | { estado: 'sem_leitura' }
  /** O servidor negou (sem permissão): a categoria não existe para este usuário — nem conta, nem bloqueia. */
  | { estado: 'negado' }
  | { estado: 'ok'; valor: T };

export type ChaveContador = 'travados' | 'portal' | 'po_sumido' | 'abaixo_minimo';
export interface Contador {
  chave: ChaveContador;
  /** `null` = sem número (sem leitura / sem prova). */
  n: number | null;
  rotulo: string;
  tom: 'erro' | 'aviso' | 'neutro';
}

export interface EntradaContadores {
  /** ids dos pedidos da fila de atenção VERMELHA (exige ação). */
  travados: Leitura<number[]>;
  /** ids dos barrados pelo mínimo — mesma leitura da fila de atenção; benigno, não bloqueia o "Tudo em dia". */
  abaixoMinimo: number[];
  portal: Leitura<PainelPortal>;
  /** pedido_id dos candidatos a pedido de compra sumido no Omie. */
  poSumido: Leitura<number[]>;
}

const plural = (n: number, s: string, p: string) => (n === 1 ? s : p);

/** Pedidos (com protocolo) que o painel do portal mostra, para descontar sobreposição. */
function linhasDoPortal(p: PainelPortal): { protocolo: string; pedidoId: number }[] {
  return [...p.semPo, ...p.alterado, ...p.canceladoComPo, ...p.canceladoSemPo]
    .map((l) => ({ protocolo: l.protocolo, pedidoId: l.pedidoId }));
}

export function montarContadores(e: EntradaContadores): { contadores: Contador[]; tudoEmDia: boolean } {
  const contadores: Contador[] = [];
  const idsTravados = new Set(e.travados.estado === 'ok' ? e.travados.valor : []);

  // 1. travados (fila de atenção)
  let travadosZerado = false;
  if (e.travados.estado === 'sem_leitura') {
    contadores.push({ chave: 'travados', n: null, rotulo: 'Fila de atenção sem leitura', tom: 'aviso' });
  } else if (e.travados.estado === 'ok') {
    const n = idsTravados.size;
    if (n > 0) contadores.push({ chave: 'travados', n, rotulo: `${n} ${plural(n, 'pedido travado', 'pedidos travados')}`, tom: 'erro' });
    else travadosZerado = true;
  }

  // 2. portal Sayerlack
  let portalZerado = false;
  const idsPortal = new Set<number>();
  if (e.portal.estado === 'sem_leitura') {
    contadores.push({ chave: 'portal', n: null, rotulo: 'Portal sem leitura', tom: 'aviso' });
  } else if (e.portal.estado === 'ok') {
    const p = e.portal.valor;
    const linhas = linhasDoPortal(p);
    linhas.forEach((l) => idsPortal.add(l.pedidoId));
    const protocolosJaContados = new Set(linhas.filter((l) => idsTravados.has(l.pedidoId)).map((l) => l.protocolo));
    const n = Math.max(0, p.pendentesUnicos - protocolosJaContados.size);
    const veredito = vereditoPainel(p);
    const ef = p.rodada.efetiva; const ul = p.rodada.ultima;
    const ultimaFalhou = !!ul && ul.status === 'erro' && (!ef || Date.parse(ul.em) > Date.parse(ef.em));
    const grave = p.totalCanceladoComPo + p.totalAlterado + p.totalPendencias > 0 || ultimaFalhou;
    if (n > 0) {
      contadores.push({ chave: 'portal', n, rotulo: `${n} ${plural(n, 'pendência', 'pendências')} do portal`, tom: grave ? 'erro' : 'aviso' });
    } else if (ultimaFalhou) {
      contadores.push({ chave: 'portal', n: null, rotulo: 'Varredura do portal falhou', tom: 'erro' });
    } else if (veredito.tom === 'sem_prova') {
      contadores.push({ chave: 'portal', n: null, rotulo: 'Portal sem prova de leitura', tom: 'aviso' });
    } else if (veredito.tom === 'atencao') {
      // Só espera (carência/adiado/aguardando o disparo): não é erro ainda, mas também não é "nada pendente".
      contadores.push({ chave: 'portal', n: null, rotulo: 'Portal: pedido em espera', tom: 'neutro' });
    } else {
      portalZerado = true;
    }
  }

  // 3. pedido de compra sumido no Omie
  let poZerado = false;
  if (e.poSumido.estado === 'sem_leitura') {
    contadores.push({ chave: 'po_sumido', n: null, rotulo: 'Pedido de compra sumido: sem leitura', tom: 'aviso' });
  } else if (e.poSumido.estado === 'negado') {
    poZerado = true;
  } else if (e.poSumido.estado === 'ok') {
    const n = new Set(e.poSumido.valor.filter((id) => !idsTravados.has(id) && !idsPortal.has(id))).size;
    if (n > 0) contadores.push({ chave: 'po_sumido', n, rotulo: `${n} ${plural(n, 'pedido de compra sumido', 'pedidos de compra sumidos')} do Omie`, tom: 'aviso' });
    else poZerado = true;
  }

  // 4. barrados pelo mínimo (benigno: o motor re-sugere sozinho) — informa, não alarma.
  if (e.travados.estado === 'ok' && e.abaixoMinimo.length > 0) {
    const n = e.abaixoMinimo.length;
    contadores.push({ chave: 'abaixo_minimo', n, rotulo: `${n} abaixo do mínimo`, tom: 'neutro' });
  }

  return { contadores, tudoEmDia: travadosZerado && portalZerado && poZerado };
}
