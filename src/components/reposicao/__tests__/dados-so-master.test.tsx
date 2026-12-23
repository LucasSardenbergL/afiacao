import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { ReactNode } from 'react';
import { act, render, renderHook, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';

// UPDATE barrado por RLS devolve `error: null` com 0 linhas. O banco simulado faz exatamente isso para todos, então
// o que separa master de funcionário aqui é só a trava da tela.
const auth = vi.hoisted(() => ({ isMaster: false }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ ...auth, user: { email: 'x@y.z' } }) }));
const gravacoes = vi.hoisted(() => [] as string[]);
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    from: (t: string) => {
      const q: Record<string, unknown> = {};
      for (const m of ['select', 'eq', 'in', 'gte', 'lte', 'like', 'not', 'is', 'order', 'limit', 'range', 'or', 'neq']) q[m] = () => q;
      for (const m of ['update', 'insert', 'upsert', 'delete']) q[m] = () => { gravacoes.push(`${m} ${t}`); return q; };
      q.then = (ok: (v: unknown) => void) => ok({ data: [{ id: 1 }], error: null, count: 0 });
      return q;
    },
    rpc: (fn: string) => { gravacoes.push(`rpc ${fn}`); return Promise.resolve({ data: null, error: null }); },
  },
}));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
const toast = vi.hoisted(() => ({ success: vi.fn(), error: vi.fn(), warning: vi.fn() }));
vi.mock('sonner', () => ({ toast }));

import { useReativarMembro } from '../embalagem/useMembrosRetrato';
import { AvisoDadosSoMaster } from '../AvisoSoMaster';
import { exigirEscritaCompras, MOTIVO_DADOS_SO_MASTER } from '../escrita-compras';

const wrapper = ({ children }: { children: ReactNode }) => (
  <QueryClientProvider client={new QueryClient({ defaultOptions: { mutations: { retry: false } } })}>{children}</QueryClientProvider>
);

beforeEach(() => { gravacoes.length = 0; vi.clearAllMocks(); });

describe('dados do motor de compras: só o master grava', () => {
  it('funcionário: não chama o banco e a tela diz por quê, em vez de anunciar sucesso', async () => {
    auth.isMaster = false;
    const { result } = renderHook(() => useReativarMembro(), { wrapper });
    act(() => result.current.mutate({ id: 1 }));
    await waitFor(() => expect(result.current.isError).toBe(true));
    expect(result.current.error?.message).toBe(MOTIVO_DADOS_SO_MASTER);
    expect(gravacoes).toEqual([]);
    expect(toast.success).not.toHaveBeenCalled();
  });

  it('master: grava', async () => {
    auth.isMaster = true;
    const { result } = renderHook(() => useReativarMembro(), { wrapper });
    act(() => result.current.mutate({ id: 1 }));
    await waitFor(() => expect(result.current.isSuccess).toBe(true));
    expect(gravacoes).toEqual(['update sku_embalagem_equivalencia']);
  });

  it('o aviso aparece para o funcionário e some para o master', () => {
    auth.isMaster = false;
    const { rerender } = render(<AvisoDadosSoMaster />);
    expect(screen.getByTestId('aviso-so-master')).toHaveTextContent(MOTIVO_DADOS_SO_MASTER);
    auth.isMaster = true;
    rerender(<AvisoDadosSoMaster />);
    expect(screen.queryByTestId('aviso-so-master')).toBeNull();
  });

  it('exigirEscritaCompras: marca da recusa', () => {
    expect(() => exigirEscritaCompras(false)).toThrow(MOTIVO_DADOS_SO_MASTER);
    expect(() => exigirEscritaCompras(true)).not.toThrow();
  });
});

// Toda gravação nestas tabelas (direta ou pelas RPCs de compras) passa pela trava, NA MESMA mutação: é o que impede o
// "salvo" mentiroso de voltar. Por arquivo não bastaria — um hook com 4 mutações passaria com a trava numa só.
describe('nenhuma tela grava nesses dados sem a trava', () => {
  const fontes = import.meta.glob(['/src/**/*.{ts,tsx}', '!/src/**/*.test.*', '!/src/integrations/**'], { query: '?raw', import: 'default', eager: true }) as Record<string, string>;
  const TABELAS = 'empresa_configuracao_custos|fornecedor_(?:cadeia_logistica|calendario_operacao|condicao_pagamento_padrao|grupo_producao|habilitado_reposicao|promocao)|familia_nao_comprada|sku_(?:embalagem_equivalencia|estoque_atual|fornecedor_externo|grupo_producao|leadtime_history|parametros|preco_fornecedor_capturado|status_omie|substituicao)|purchase_orders_tracking|sugestao_negociacao_paralela';
  const RPCS = 'consolidar_demanda_sku|converter_sugestao_em_campanha_flat|promover_candidato_primeira_compra|reposicao_sincronizar_embalagem_wp';
  const GRAVA = new RegExp(`['"](?:${TABELAS})['"][^)]*\\)\\s*\\.(?:insert|update|upsert|delete)\\(|['"](?:${RPCS})['"]`, 'g');
  const INICIO = /mutationFn:|const handle\w+ = async/g;
  // api.ts é função pura chamada por duas mutações que já exigem; useDetalhesModal trava pela remoção do item, no servidor.
  const PELO_CHAMADOR = ['/src/components/reposicao/alertas/api.ts', '/src/components/reposicao/pedidos/useDetalhesModal.ts'];

  const semTrava = (s: string) =>
    [...s.matchAll(GRAVA)].filter((m) => {
      const antes = s.slice(0, m.index);
      const inicio = [...antes.matchAll(INICIO)].at(-1)?.index ?? 0;
      return !antes.slice(inicio).includes('exigirEscritaCompras(');
    }).map((m) => m[0]);
  const gravam = Object.entries(fontes).filter(([, s]) => s.match(GRAVA));

  it('acha as telas que gravam (senão a regra passa sem olhar nada)', () => {
    expect(gravam.length).toBeGreaterThanOrEqual(11);
  });
  it('cada gravação vem depois de exigirEscritaCompras na mesma mutação', () => {
    expect(gravam.filter(([p]) => !PELO_CHAMADOR.includes(p)).flatMap(([p, s]) => semTrava(s).map((g) => `${p}: ${g}`))).toEqual([]);
  });
  it('tirar a trava de UMA mutação de um hook com várias é acusado', () => {
    const s = fontes['/src/components/reposicao/baixoGiro/useBaixoGiro.ts'];
    expect(semTrava(s)).toEqual([]);
    expect(semTrava(s.replace('exigirEscritaCompras(podeEscrever);', '')).length).toBeGreaterThan(0);
  });
});
