import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { act, renderHook } from '@testing-library/react';
import { useHojeSP } from '../useHojeSP';

/**
 * Guard — aparelho suspenso com a tela aberta. O relógio anda e os timers não; a aba esteve sempre visível, então
 * `visibilitychange` não dispara. Com um timer único até a meia-noite, a tela acordava presa no dia anterior por horas.
 */
const TARDE = new Date('2026-12-21T21:00:00Z'); // 21/12 18:00 em SP
const MANHA = new Date('2026-12-22T11:00:00Z'); // 22/12 08:00 em SP

describe('useHojeSP', () => {
  beforeEach(() => { vi.useFakeTimers(); vi.setSystemTime(TARDE); });
  afterEach(() => { vi.useRealTimers(); });

  it('acorda no dia seguinte sem nenhum evento ⇒ percebe em até 1 minuto', () => {
    const { result } = renderHook(() => useHojeSP());
    expect(result.current).toBe('2026-12-21');
    vi.setSystemTime(MANHA); // o sono: o relógio pula, o timer continua com o tempo que faltava
    act(() => { vi.advanceTimersByTime(60_000); });
    expect(result.current).toBe('2026-12-22');
  });

  // Uma conferência só (o timer que não se reagenda) passaria no caso acima: aqui a virada vem DEPOIS de várias.
  it('segue conferindo a cada minuto: várias conferências sem virada, e a virada ainda é percebida', () => {
    let renders = 0;
    const { result } = renderHook(() => { renders += 1; return useHojeSP(); });
    for (let minuto = 1; minuto <= 5; minuto += 1) {
      act(() => { vi.advanceTimersByTime(60_000); });
      expect([minuto, result.current, vi.getTimerCount()]).toEqual([minuto, '2026-12-21', 1]);
    }
    expect(renders).toBe(1); // conferir sem virada não renderiza
    vi.setSystemTime(MANHA);
    act(() => { vi.advanceTimersByTime(59_999); });
    expect(result.current).toBe('2026-12-21');
    act(() => { vi.advanceTimersByTime(1); });
    expect(result.current).toBe('2026-12-22');
    vi.setSystemTime(new Date('2026-12-23T11:00:00Z')); // e segue depois da 1ª virada
    act(() => { vi.advanceTimersByTime(60_000); });
    expect(result.current).toBe('2026-12-23');
  });

  it.each(['focus', 'pageshow'])('%s ⇒ percebe na hora', (evento) => {
    const { result } = renderHook(() => useHojeSP());
    vi.setSystemTime(MANHA);
    act(() => { window.dispatchEvent(new Event(evento)); });
    expect(result.current).toBe('2026-12-22');
  });

  it('desmontado, não deixa timer', () => {
    const { unmount } = renderHook(() => useHojeSP());
    expect(vi.getTimerCount()).toBe(1);
    unmount();
    expect(vi.getTimerCount()).toBe(0);
  });
});
