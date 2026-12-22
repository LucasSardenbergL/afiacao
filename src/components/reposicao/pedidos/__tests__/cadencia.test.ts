import { describe, it, expect } from 'vitest';
import {
  afetadaPorEventoDePedido,
  intervaloDeContingencia,
  INTERVALO_COM_REALTIME_MS,
} from '../cadencia';
import { CHAVE_PAINEL_PORTAL } from '../importar-portal';

describe('cadencia — o que um evento de pedido recarrega', () => {
  it('recarrega lista do dia, atenção, painel do portal, prévias, candidatos, motor e suprimidos', () => {
    for (const k of [
      ['pedidos-ciclo', '2026-12-21'],
      ['pedidos-ciclo', 'atencao', 'OBEN'],
      [...CHAVE_PAINEL_PORTAL],
      ['pedidos-ciclo', 'itens-preview', 42],
      ['pedidos-ciclo', 'pos-candidatos', 'OBEN', 'u1'],
      ['pedidos-ciclo', 'motor-run', 'OBEN'],
      ['pedidos-ciclo', 'estoque-nao-confirmado-log', 'OBEN'],
    ]) {
      expect(afetadaPorEventoDePedido(k)).toBe(true);
    }
  });

  it('NÃO recarrega o marcador do sync de POs nem a fila de PO a baixar (não leem pedido)', () => {
    expect(afetadaPorEventoDePedido(['pedidos-ciclo', 'pos-marcador', 'OBEN', 'u1'])).toBe(false);
    expect(afetadaPorEventoDePedido(['pedidos-ciclo', 'po-a-baixar', 'OBEN', 'u1'])).toBe(false);
  });

  it('chave fora do prefixo não é dela; chave NOVA sob o prefixo entra por padrão', () => {
    expect(afetadaPorEventoDePedido(['pedido-itens', 1])).toBe(false);
    expect(afetadaPorEventoDePedido(['estoque-frescor', 'OBEN'])).toBe(false);
    expect(afetadaPorEventoDePedido(['pedidos-ciclo', 'chave-que-ainda-nao-existe'])).toBe(true);
  });
});

describe('cadencia — polling de contingência', () => {
  it('Realtime de pé: espaça para 5 min', () => {
    expect(intervaloDeContingencia(true, 30_000)).toBe(INTERVALO_COM_REALTIME_MS);
    expect(INTERVALO_COM_REALTIME_MS).toBe(300_000);
  });
  it('Realtime caído ou conectando: a cadência curta de antes', () => {
    expect(intervaloDeContingencia(false, 30_000)).toBe(30_000);
    expect(intervaloDeContingencia(false, 60_000)).toBe(60_000);
  });
  it('nunca encurta um intervalo que já era maior que a contingência', () => {
    expect(intervaloDeContingencia(true, 10 * 60_000)).toBe(10 * 60_000);
  });
});
