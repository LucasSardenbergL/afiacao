import { describe, it, expect, vi, beforeEach } from 'vitest';

vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
vi.mock('@/lib/logger', () => ({ logger: { warn: vi.fn() } }));
vi.mock('sonner', () => ({ toast: { warning: vi.fn() } }));

import { track } from '@/lib/analytics';
import { toast } from 'sonner';
import { descartarContagemLegada, lerDescartesConfirmUnitLegado, KIND_CONFIRM_UNIT_LEGADO } from '../offline-legado-confirm-unit';

beforeEach(() => {
  localStorage.clear();
  vi.mocked(track).mockClear();
  vi.mocked(toast.warning).mockClear();
});

describe('contagem absoluta antiga na fila (1.2): descarte COM evidência, nunca reenvio', () => {
  it('é o kind do front antigo', () => {
    expect(KIND_CONFIRM_UNIT_LEGADO).toBe('recebimento.confirm-unit');
  });

  it('registra o payload congelado, rastreia, avisa para recontar e sai da fila (true)', async () => {
    const payload = { nfeId: 'nfe-1', itemId: 'item-1', newConferida: 1, loteNumero: 'L1' };
    await expect(descartarContagemLegada(payload)).resolves.toBe(true);
    const registros = lerDescartesConfirmUnitLegado();
    expect(registros).toHaveLength(1);
    expect(registros[0].payload).toEqual(payload);
    expect(track).toHaveBeenCalledWith('recebimento.contagem_legada_descartada', { registrado_local: true });
    expect(toast.warning).toHaveBeenCalledWith(expect.stringContaining('reconte'), expect.anything());
  });

  it('três pendências do mesmo item com o mesmo N: três registros (nada é fundido nem adivinhado)', async () => {
    const payload = { nfeId: 'nfe-1', itemId: 'item-1', newConferida: 1 };
    for (let i = 0; i < 3; i++) await descartarContagemLegada(payload);
    expect(lerDescartesConfirmUnitLegado()).toHaveLength(3);
  });

  it('sem como registrar a evidência (armazenamento cheio): LANÇA e fica na fila', async () => {
    const set = vi.spyOn(localStorage, 'setItem').mockImplementation(() => {
      throw new DOMException('cheio', 'QuotaExceededError');
    });
    try {
      await expect(descartarContagemLegada({ id: 'x' })).rejects.toThrow(/fica na fila/);
    } finally {
      set.mockRestore();
    }
  });
});
