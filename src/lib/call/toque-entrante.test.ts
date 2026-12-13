/**
 * F1 + C11 (plano 2026-12-12-telefonia-fase-4-robustez, PR 4.3): a entrante toca e avisa o sistema,
 * em UMA aba só, nunca sob a lente, e para quando a chamada sai do slot.
 */
import { describe, it, expect, vi } from 'vitest';
import { ControleToque, type DepsToque } from './toque-entrante';

function deps(over: Partial<DepsToque> = {}) {
  const notificacao = { fechar: vi.fn() };
  const d = {
    som: { tocar: vi.fn(async () => true), parar: vi.fn() },
    trava: { tentar: vi.fn(async () => true), soltar: vi.fn() },
    notificar: vi.fn(() => notificacao),
    lenteAtiva: vi.fn(() => false),
    abaVisivel: vi.fn(() => false),
    ...over,
  } satisfies DepsToque;
  return { d, notificacao };
}

const entrante = { sipCallId: 'sip-1', rotulo: '(37) 99999-8888' };

describe('ControleToque', () => {
  it('toca e notifica quando a aba ganha a trava', async () => {
    const { d } = deps();
    const c = new ControleToque(d);
    await c.iniciar(entrante);
    expect(d.som.tocar).toHaveBeenCalledTimes(1);
    expect(d.notificar).toHaveBeenCalledWith('Chamada entrando', '(37) 99999-8888');
  });

  it('C11: outra aba já tem a trava → esta não toca nem notifica', async () => {
    const { d } = deps({ trava: { tentar: vi.fn(async () => false), soltar: vi.fn() } });
    await new ControleToque(d).iniciar(entrante);
    expect(d.som.tocar).not.toHaveBeenCalled();
    expect(d.notificar).not.toHaveBeenCalled();
  });

  it('lente "Ver como": nem toca, nem notifica, nem pede a trava', async () => {
    const { d } = deps({ lenteAtiva: vi.fn(() => true) });
    await new ControleToque(d).iniciar(entrante);
    expect(d.trava.tentar).not.toHaveBeenCalled();
    expect(d.som.tocar).not.toHaveBeenCalled();
    expect(d.notificar).not.toHaveBeenCalled();
  });

  it('aba visível: toca, mas não manda notificação do sistema (o modal já está na cara)', async () => {
    const { d } = deps({ abaVisivel: vi.fn(() => true) });
    await new ControleToque(d).iniciar(entrante);
    expect(d.som.tocar).toHaveBeenCalled();
    expect(d.notificar).not.toHaveBeenCalled();
  });

  it('parar: silencia, fecha a notificação e solta a trava', async () => {
    const { d, notificacao } = deps();
    const c = new ControleToque(d);
    await c.iniciar(entrante);
    c.parar();
    expect(d.som.parar).toHaveBeenCalled();
    expect(notificacao.fechar).toHaveBeenCalled();
    expect(d.trava.soltar).toHaveBeenCalled();
  });

  it('parar ANTES da trava chegar: não toca depois e devolve a trava', async () => {
    let liberar: (v: boolean) => void = () => {};
    const { d } = deps({ trava: { tentar: vi.fn(() => new Promise<boolean>((r) => { liberar = r; })), soltar: vi.fn() } });
    const c = new ControleToque(d);
    const inicio = c.iniciar(entrante);
    c.parar();
    liberar(true);
    await inicio;
    expect(d.som.tocar).not.toHaveBeenCalled();
    expect(d.notificar).not.toHaveBeenCalled();
    expect(d.trava.soltar).toHaveBeenCalled();
  });

  it('autoplay bloqueado: o som recusa e nada quebra (notificação ainda sai)', async () => {
    const { d } = deps({ som: { tocar: vi.fn(async () => false), parar: vi.fn() } });
    const c = new ControleToque(d);
    await expect(c.iniciar(entrante)).resolves.toBeUndefined();
    expect(d.notificar).toHaveBeenCalled();
  });

  it('a mesma entrante não toca duas vezes (re-render)', async () => {
    const { d } = deps();
    const c = new ControleToque(d);
    await c.iniciar(entrante);
    await c.iniciar(entrante);
    expect(d.som.tocar).toHaveBeenCalledTimes(1);
  });

  it('entrante nova substitui a velha: para a velha antes de tocar a nova', async () => {
    const { d } = deps();
    const c = new ControleToque(d);
    await c.iniciar(entrante);
    await c.iniciar({ sipCallId: 'sip-2', rotulo: 'Fulano' });
    expect(d.som.parar).toHaveBeenCalledTimes(1);
    expect(d.som.tocar).toHaveBeenCalledTimes(2);
  });
});
