/**
 * @vitest-environment jsdom
 *
 * Exceção ao particionamento por extensão (`projects` em vitest.config.ts): este é um
 * `.ts` — logo, no ambiente `node` por padrão — mas toca DOM. O docblock sobrepõe o
 * project e é local ao arquivo, então não vira ímã de conflito entre worktrees.
 */
import { describe, it, expect, beforeEach, vi } from 'vitest';

// track() chama analytics/posthog — neutraliza no teste.
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));

import { getQueuedByKind, getQueuedByKindDeQualquerDono } from '../offline-queue';

const STORAGE_KEY = 'offline_queue_v2';

beforeEach(() => localStorage.clear());

describe('getQueuedByKind', () => {
  it('retorna [] quando a fila está vazia', () => {
    expect(getQueuedByKind('picking.confirm-item', 'user-a')).toEqual([]);
  });

  it('filtra por kind', () => {
    localStorage.setItem(STORAGE_KEY, JSON.stringify([
      { id: '1', kind: 'picking.confirm-item', variables: { a: 1 }, enqueuedAt: 'x', attempts: 0, userId: 'user-a' },
      { id: '2', kind: 'recebimento.confirm-unit', variables: { b: 2 }, enqueuedAt: 'x', attempts: 0, userId: 'user-a' },
      { id: '3', kind: 'picking.confirm-item', variables: { a: 3 }, enqueuedAt: 'x', attempts: 0, userId: 'user-a' },
    ]));
    const r = getQueuedByKind<{ a: number }>('picking.confirm-item', 'user-a');
    expect(r).toHaveLength(2);
    expect(r.map((q) => q.variables.a)).toEqual([1, 3]);
  });

  it('tolera localStorage corrompido', () => {
    localStorage.setItem(STORAGE_KEY, '{nope');
    expect(getQueuedByKind('picking.confirm-item', 'user-a')).toEqual([]);
  });
});

describe('getQueuedByKindDeQualquerDono', () => {
  it('vê o kind de TODO dono, inclusive sem dono (guarda antes de passo irreversível)', () => {
    localStorage.setItem(STORAGE_KEY, JSON.stringify([
      { id: '1', kind: 'recebimento.confirm-unit', variables: {}, enqueuedAt: 'x', attempts: 0, userId: 'user-a' },
      { id: '2', kind: 'recebimento.confirm-unit', variables: {}, enqueuedAt: 'x', attempts: 0, userId: 'user-b' },
      { id: '3', kind: 'recebimento.confirm-unit', variables: {}, enqueuedAt: 'x', attempts: 0 },
      { id: '4', kind: 'picking.confirm-item', variables: {}, enqueuedAt: 'x', attempts: 0, userId: 'user-a' },
    ]));
    expect(getQueuedByKindDeQualquerDono('recebimento.confirm-unit').map((q) => q.id)).toEqual(['1', '2', '3']);
    // Contraste: a leitura por dono enxerga só o item de user-a.
    expect(getQueuedByKind('recebimento.confirm-unit', 'user-a').map((q) => q.id)).toEqual(['1']);
  });

  it('inclui a fila LEGADA v1 (sem dono), que ainda vai chegar ao banco', () => {
    localStorage.setItem('offline_queue_v1', JSON.stringify([
      { id: 'v1', kind: 'recebimento.confirm-unit', variables: {}, enqueuedAt: 'x', attempts: 0 },
    ]));
    expect(getQueuedByKindDeQualquerDono('recebimento.confirm-unit').map((q) => q.id)).toEqual(['v1']);
  });
});
