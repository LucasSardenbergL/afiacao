// Guard money-path imperativo em handleSave: um item de produto com valor_unitario <= 0
// NÃO pode persistir nem agendar o sync ao Omie. O input do card faz Number(value) || 0,
// então esvaziar o campo vira 0 silencioso (PV com valor zerado = prejuízo / pedido
// inválido). Botão desabilitado é só conveniência; o bloqueio real vive no handleSave.
import { describe, it, expect, vi, beforeEach, type Mock } from 'vitest';
import { renderHook, act, waitFor } from '@testing-library/react';

const navigateSpy = vi.fn();
// Posse durável (migration 20261127120100): as 3 RPCs da posse respondem por `posseMock` (padrão: PV livre);
// o resto vai ao mock de sempre (`mockedRpc`). Sem isto o estado viria "ilegível" e a tela travaria (fail-closed).
const { rpcInterno, posseMock, rpcComPosse } = vi.hoisted(() => {
  const rpcInterno = vi.fn();
  const posseMock = {
    estado: { data: { situacao: 'livre' }, error: null } as unknown,
    encerrar: { data: 'divergente', error: null } as unknown,
    resolver: { data: 'resolvida', error: null } as unknown,
    chamadas: [] as Array<{ nome: string; args: unknown }>,
  };
  const RESPOSTA: Record<string, keyof typeof posseMock> = {
    pedido_edicao_omie_estado: 'estado',
    pedido_edicao_omie_encerrar_envio: 'encerrar',
    pedido_edicao_omie_resolver: 'resolver',
  };
  const rpcComPosse = (nome: string, args?: unknown) => {
    const chave = RESPOSTA[nome];
    if (!chave) return rpcInterno(nome, args);
    posseMock.chamadas.push({ nome, args });
    return Promise.resolve(posseMock[chave]);
  };
  return { rpcInterno, posseMock, rpcComPosse };
});
const rotaEstado = vi.hoisted(() => ({ state: null as unknown }));
vi.mock('react-router-dom', () => ({
  useParams: () => ({ id: 'ord-1' }),
  useNavigate: () => navigateSpy,
  useLocation: () => ({ pathname: '/sales/edit/x', search: '', hash: '', state: rotaEstado.state, key: 'k' }),
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({}) }));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }));
// Sensor do bloqueio de desconto: mock PARCIAL — o resto do módulo de analytics segue o real.
vi.mock('@/lib/analytics', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/lib/analytics')>()),
  track: vi.fn(),
}));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: vi.fn(), functions: { invoke: vi.fn() }, rpc: rpcComPosse },
}));

import { supabase } from '@/integrations/supabase/client';
import { toast } from 'sonner';
import { track } from '@/lib/analytics';
import { useSalesOrderEdit } from '../useSalesOrderEdit';
import { comQueryClient } from '@/test/query-client';

const mockedFrom = vi.mocked(supabase.from);
const mockedInvoke = vi.mocked(supabase.functions.invoke);
// PR0.0-bis: loadOrder busca o omie_payload pelo canal staff SECDEF (fechado ao .select()).
// Mock "achatado" de propósito: `vi.mocked(supabase.rpc)` carrega a união de TODAS as RPCs do types.ts, e a cada
// RPC nova ela cresce até o TS2589 ("excessively deep") — medido quando o types.ts ganhou as RPCs do e-mail ao CRS.
const mockedRpc = rpcInterno as unknown as Mock<(...args: unknown[]) => unknown>;
const mockedTrack = vi.mocked(track);

/** Builder auto-retornante até `.range()` — o catálogo de edição agora é PAGINADO
 *  (select → eq → eq → or[exclusão] → order → order → range). Catálogo vazio basta:
 *  estes testes exercitam o guard de preço no save, não o catálogo. */
interface PgBuilder {
  select: () => PgBuilder; eq: () => PgBuilder; or: () => PgBuilder; order: () => PgBuilder;
  range: () => Promise<{ data: unknown[]; error: null }>;
}
function emptyProductsBuilder(): PgBuilder {
  const b = {} as PgBuilder;
  b.select = () => b; b.eq = () => b; b.or = () => b; b.order = () => b;
  b.range = () => Promise.resolve({ data: [], error: null });
  return b;
}

const salesOrderRow = {
  id: 'ord-1',
  customer_user_id: 'cust-1',
  items: [
    { omie_codigo_produto: 1, codigo: 'C1', descricao: 'Lixa Grão 120', unidade: 'UN', quantidade: 2, valor_unitario: 10, valor_total: 20 },
  ],
  subtotal: 20, total: 20, status: 'pendente', notes: null, account: 'oben',
  omie_pedido_id: 42, omie_numero_pedido: '1001', omie_payload: null, created_at: '2026-01-01',
};

const updateEqSpy = vi.fn().mockResolvedValue({ error: null });
const updateSpy = vi.fn().mockReturnValue({ eq: updateEqSpy });

function chainFor(table: string) {
  if (table === 'sales_orders') {
    return {
      select: vi.fn().mockReturnValue({
        eq: vi.fn().mockReturnValue({
          single: vi.fn().mockResolvedValue({ data: salesOrderRow, error: null }),
        }),
      }),
      update: updateSpy,
    };
  }
  if (table === 'profiles') {
    return {
      select: vi.fn().mockReturnValue({
        eq: vi.fn().mockReturnValue({
          single: vi.fn().mockResolvedValue({ data: { name: 'Cliente X' }, error: null }),
        }),
      }),
    };
  }
  // omie_products — catálogo paginado (builder auto-retornante até `.range()`)
  return emptyProductsBuilder();
}

beforeEach(() => {
  posseMock.estado = { data: { situacao: 'livre' }, error: null };
  posseMock.encerrar = { data: 'divergente', error: null };
  posseMock.resolver = { data: 'resolvida', error: null };
  posseMock.chamadas = [];
  vi.clearAllMocks();
  updateSpy.mockReturnValue({ eq: updateEqSpy });
  mockedInvoke.mockResolvedValue({ data: { formas: [] }, error: null } as never);
  mockedRpc.mockResolvedValue({ data: [{ id: 'ord-1', omie_payload: null, omie_response: null }], error: null } as never);
  mockedFrom.mockImplementation((table) => chainFor(table as string) as never);
});

async function renderLoaded() {
  const hook = renderHook(() => useSalesOrderEdit(), { wrapper: comQueryClient() });
  await waitFor(() => expect(hook.result.current.loading).toBe(false));
  await waitFor(() => expect(hook.result.current.order).toBeTruthy());
  return hook;
}

describe('useSalesOrderEdit — guard de preço ao salvar', () => {
  it('BLOQUEIA salvar quando um item fica com valor_unitario 0 (não persiste, não sincroniza)', async () => {
    const { result } = await renderLoaded();
    mockedInvoke.mockClear(); // descarta as chamadas do load (listar_formas)
    updateSpy.mockClear();

    act(() => {
      result.current.updateItem(0, 'valor_unitario', 0);
    });

    await act(async () => {
      await result.current.handleSave();
    });

    expect(toast.error).toHaveBeenCalled();
    expect(updateSpy).not.toHaveBeenCalled();
    expect(mockedInvoke).not.toHaveBeenCalledWith(
      'omie-vendas-sync',
      expect.objectContaining({ body: expect.objectContaining({ action: 'alterar_pedido' }) }),
    );
    expect(navigateSpy).not.toHaveBeenCalled();
  });

  it('BLOQUEIA salvar com valor_unitario negativo', async () => {
    const { result } = await renderLoaded();
    updateSpy.mockClear();

    act(() => {
      result.current.updateItem(0, 'valor_unitario', -5);
    });
    await act(async () => {
      await result.current.handleSave();
    });

    expect(toast.error).toHaveBeenCalled();
    expect(updateSpy).not.toHaveBeenCalled();
  });

  it('expõe os índices inválidos para a UI destacar e travar o botão', async () => {
    const { result } = await renderLoaded();
    expect(result.current.invalidPriceItemIndices).toEqual([]);

    act(() => {
      result.current.updateItem(0, 'valor_unitario', 0);
    });

    expect(result.current.invalidPriceItemIndices).toEqual([0]);
  });

  it('PERMITE salvar quando todos os preços são > 0 (caminho feliz não regride)', async () => {
    const { result } = await renderLoaded();
    mockedInvoke.mockClear();
    updateSpy.mockClear();
    // Fase 3: o edge é AGUARDADO e persiste no write-back — o front não faz
    // update local pré-invoke (o jsonb persistido é o BASELINE do gate tint).
    mockedInvoke.mockResolvedValue({ data: { success: true }, error: null } as never);

    await act(async () => {
      await result.current.handleSave();
    });

    expect(mockedInvoke).toHaveBeenCalledWith(
      'omie-vendas-sync',
      expect.objectContaining({ body: expect.objectContaining({ action: 'alterar_pedido' }) }),
    );
    expect(updateSpy).not.toHaveBeenCalled();
    await waitFor(() => expect(navigateSpy).toHaveBeenCalledWith('/sales'));
    expect(toast.error).not.toHaveBeenCalled();
  });

  it('Fase 3: bloqueio tint_preco do edge → NÃO persiste local, NÃO navega, avisa', async () => {
    const { result } = await renderLoaded();
    mockedInvoke.mockClear();
    updateSpy.mockClear();
    mockedInvoke.mockResolvedValue({
      data: { success: false, blocked: 'tint_preco', bloqueios: [{ cor_id: 'K1', motivo: 'preco_divergente' }] },
      error: null,
    } as never);

    await act(async () => {
      await result.current.handleSave();
    });

    expect(toast.error).toHaveBeenCalled();
    expect(updateSpy).not.toHaveBeenCalled();
    expect(navigateSpy).not.toHaveBeenCalled();
  });

  // ── Guard de desconto do Omie (edge): a edição exclui e reinclui os itens SEM o desconto ──
  // O `!success` genérico diria "Tente novamente" — o conselho errado: repetir bate no mesmo bloqueio.
  it('desconto_omie: NÃO persiste, NÃO navega, diz POR QUÊ (editar no Omie) e registra o sensor', async () => {
    const { result } = await renderLoaded();
    mockedInvoke.mockClear();
    updateSpy.mockClear();
    mockedInvoke.mockResolvedValue({
      data: {
        success: false, blocked: 'desconto_omie', contexto: 'edicao',
        itens: [{ indice: 0, codigo_produto: 1, motivo: 'desconto', valor: 4 }], capa: null,
      },
      error: null,
    } as never);

    await act(async () => {
      await result.current.handleSave();
    });

    expect(toast.error).toHaveBeenCalledWith(
      expect.stringContaining('tem desconto de item no Omie'),
      expect.objectContaining({ description: expect.stringContaining('direto no Omie') }),
    );
    expect(toast.error).not.toHaveBeenCalledWith(expect.stringContaining('Tente novamente'));
    expect(mockedTrack).toHaveBeenCalledWith(
      'pedido.edicao_bloqueada',
      expect.objectContaining({ motivo: 'desconto_omie', comprovado: true, itens: 1, empresa: 'oben' }),
    );
    expect(updateSpy).not.toHaveBeenCalled();
    expect(navigateSpy).not.toHaveBeenCalled();
    expect(result.current.saving).toBe(false);
  });

  it('desconto_omie só com ILEGÍVEL não afirma desconto — diz que não foi possível verificar', async () => {
    const { result } = await renderLoaded();
    mockedInvoke.mockClear();
    mockedInvoke.mockResolvedValue({
      data: {
        success: false, blocked: 'desconto_omie', contexto: 'edicao',
        itens: [{ indice: 0, codigo_produto: 1, motivo: 'ilegivel', valor: null }], capa: null,
      },
      error: null,
    } as never);

    await act(async () => {
      await result.current.handleSave();
    });

    expect(toast.error).toHaveBeenCalledWith(
      expect.stringContaining('verificar o desconto'),
      expect.objectContaining({ description: expect.stringContaining('direto no Omie') }),
    );
    expect(toast.error).not.toHaveBeenCalledWith(expect.stringContaining('tem desconto de item'), expect.anything());
    expect(mockedTrack).toHaveBeenCalledWith('pedido.edicao_bloqueada', expect.objectContaining({ comprovado: false }));
    expect(navigateSpy).not.toHaveBeenCalled();
  });
});
