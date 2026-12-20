/**
 * Fronteira HTTP do flush offline: o JWT que ASSINA cada requisição é o do DONO do item.
 *
 * Conferir a sessão antes do handler não basta — o SDK relê a sessão do aparelho a cada
 * requisição (Codex reproduziu A/B/B na contagem antiga, de três requisições). Desde o 1.2 a contagem
 * é UM evento pela RPC `registrar_contagem`; a fronteira segue a mesma. Aqui o SDK é o REAL
 * (`@supabase/supabase-js` + postgrest), com o `fetch` interceptado; só a leitura da sessão
 * (`credencialDaSessao`) é controlada pelo teste.
 */
import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { ReactNode } from 'react';
import { renderHook, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// ANTES de qualquer import: o SDK captura o `fetch` global ao criar o cliente (inclusive o
// singleton, criado no import). Nada deste arquivo pode sair para a rede de verdade.
const { fetchMock } = vi.hoisted(() => {
  const fetchMock = vi.fn(
    // A RPC devolve o contrato completo (resposta fora dele LANÇA no serviço e o item fica na fila).
    async (url: RequestInfo | URL, _init?: RequestInit) =>
      new Response(
        String(url).includes('/rest/v1/rpc/registrar_contagem')
          ? '{"resultado":"registrado","event_id":"33333333-3333-4333-8333-333333333333","quantidade_conferida":1,"status_item":"em_conferencia","status_nf":"em_conferencia"}'
          : '[]',
        { status: 200, headers: { 'content-type': 'application/json' } },
      ),
  );
  globalThis.fetch = fetchMock as unknown as typeof fetch;
  return { fetchMock };
});

vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
vi.mock('@/lib/offline-cliente-do-dono', async (original) => ({
  ...(await original<typeof import('@/lib/offline-cliente-do-dono')>()),
  credencialDaSessao: vi.fn(),
}));

import { credencialDaSessao, subDoJwt } from '@/lib/offline-cliente-do-dono';
import { enqueue, getOfflineQueueDepth } from '@/lib/offline-queue';
import { registerAllOfflineHandlers } from '@/lib/offline-handlers';
import { useOfflineFlush, __clearHandlersForTest } from '@/hooks/useOfflineFlush';
import { registrarContagem, KIND_CONTAGEM_EVENTO, type ContagemEventoVars } from '@/services/recebimento-contagem';

const A = '11111111-1111-4111-8111-111111111111';
const B = '22222222-2222-4222-8222-222222222222';

function b64url(obj: unknown): string {
  return btoa(JSON.stringify(obj)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
function jwt(sub: string): string {
  return `${b64url({ alg: 'HS256', typ: 'JWT' })}.${b64url({ sub, role: 'authenticated', exp: 4102444800 })}.assinatura`;
}

const vars: ContagemEventoVars = {
  eventId: '33333333-3333-4333-8333-333333333333',
  nfeId: 'nfe-1',
  itemId: 'item-1',
  quantidade: 1,
  embalagens: null,
  unidadesPorEmbalagem: null,
  lote: 'L1',
  fabricacao: null,
  validade: '2027-01-01',
  metodo: 'manual',
  contadoEm: '2026-12-20T10:00:00.000Z',
};

/** `sub` do Authorization de cada requisição REST interceptada. */
function subsDasRequisicoesRest(): (string | null)[] {
  return fetchMock.mock.calls
    .filter(([url]) => String(url).includes('/rest/v1/'))
    .map(([, init]) => {
      const h = new Headers((init as RequestInit | undefined)?.headers);
      const auth = h.get('Authorization') ?? '';
      return subDoJwt(auth.replace(/^Bearer\s+/i, ''));
    });
}

const credencial = vi.mocked(credencialDaSessao);
let queryClient: QueryClient;
const wrapper = ({ children }: { children: ReactNode }) => (
  <QueryClientProvider client={queryClient}>{children}</QueryClientProvider>
);

beforeEach(() => {
  localStorage.clear();
  __clearHandlersForTest();
  fetchMock.mockClear();
  credencial.mockReset();
  queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  Object.defineProperty(navigator, 'onLine', { value: true, configurable: true });
});

describe('flush offline assina com o token do DONO', () => {
  it('controle: o singleton (sessão do aparelho) NÃO assina como A — o detector distingue', async () => {
    await registrarContagem(vars);
    const subs = subsDasRequisicoesRest();
    expect(subs).toHaveLength(1);
    expect(subs.every((s) => s === A)).toBe(false);
  });

  it('a requisição do evento sai com o JWT de A, mesmo com B logado depois da checagem', async () => {
    // 1ª leitura (a do item de A): A. Depois disso o aparelho "vira" B — as requisições do
    // handler NÃO podem reler a sessão.
    credencial
      .mockResolvedValueOnce({ userId: A, accessToken: jwt(A) })
      .mockResolvedValue({ userId: B, accessToken: jwt(B) });
    registerAllOfflineHandlers();
    await enqueue(KIND_CONTAGEM_EVENTO, vars, A);

    renderHook(() => useOfflineFlush(), { wrapper });

    await waitFor(async () => expect(await getOfflineQueueDepth()).toBe(0));
    expect(subsDasRequisicoesRest()).toEqual([A]);
  });

  it('item de A com B logado: nenhuma requisição sai', async () => {
    credencial.mockResolvedValue({ userId: B, accessToken: jwt(B) });
    registerAllOfflineHandlers();
    await enqueue(KIND_CONTAGEM_EVENTO, vars, A);

    renderHook(() => useOfflineFlush(), { wrapper });

    await waitFor(() => expect(credencial).toHaveBeenCalled());
    await new Promise((r) => setTimeout(r, 50));
    expect(subsDasRequisicoesRest()).toEqual([]);
    expect(await getOfflineQueueDepth()).toBe(1);
  });
});

describe('subDoJwt', () => {
  it('lê o sub do payload; token malformado → null', () => {
    expect(subDoJwt(jwt(A))).toBe(A);
    expect(subDoJwt('nao-e-jwt')).toBeNull();
    expect(subDoJwt('a.%%%.c')).toBeNull();
    expect(subDoJwt(`${b64url({})}.${b64url({ role: 'anon' })}.x`)).toBeNull();
  });
});
