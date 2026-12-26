import { describe, it, expect, vi } from 'vitest';
import { render } from '@testing-library/react';

// Evita carregar o grafo pesado de useUnifiedOrder (supabase/react-query/contexts):
// CartItemList só precisa de fmt/getToolName em runtime.
vi.mock('@/hooks/useUnifiedOrder', () => ({
  fmt: (v: number) => `R$ ${v}`,
  getToolName: () => 'Ferramenta',
}));
// Forma COMPLETA do UseQueryResult: o carrinho lê `status`/`fetchStatus` para separar
// "não há margem a sinalizar" de "não consegui ler o cockpit". Um mock só com `data`
// cairia num ramo por acidente — aqui o estado declarado é 'desabilitada' (pending+idle),
// que é o que este teste quer: cockpit indiferente ao guard de preço.
vi.mock('@/hooks/usePrecoCockpit', () => ({
  usePrecoCockpit: () => ({ data: undefined, status: 'pending', fetchStatus: 'idle' }),
  chaveCockpit: (e: string, c: number, t: string | null) => `${e}|${c}|${t ?? ''}`,
}));
// Defasagem 2b (T8) puxa useAuth/useQuery — mock vazio isola este teste do guard de preço.
vi.mock('@/hooks/useDefasagemCliente', () => ({
  useDefasagemCliente: () => ({ defasagemByKey: new Map(), isLoading: false }),
}));
// F2 (custo do prazo concedido) puxa useQuery via RPC — mock vazio (como flag off) isola este teste.
vi.mock('@/hooks/useCustoPrazoRegua', () => ({
  useCustoPrazoRegua: () => ({ prazoDias: null, custoCapitalAnual: null }),
}));
// Régua (PR3) puxa useAuth/useQuery — mock vazio (como flag off) isola este teste do guard de preço.
vi.mock('@/hooks/useReguaPreco', () => ({
  useReguaPreco: () => ({ reguaByKey: new Map(), isLoading: false }),
}));
vi.mock('@/hooks/useReguaPrecoLog', () => ({
  useReguaPrecoLog: () => ({ marcarExibido: vi.fn(), marcarAplicado: vi.fn() }),
}));

import { CartItemList } from '../CartItemList';
import type { ProductCartItem } from '@/hooks/unifiedOrder/types';

function prod(unit_price: number): ProductCartItem {
  return {
    type: 'product', account: 'oben', quantity: 1, unit_price,
    product: { id: 'p', omie_codigo_produto: 1, codigo: 'C', descricao: 'Lixa', unidade: 'UN' },
  } as unknown as ProductCartItem;
}

function makeProps(obenProductItems: ProductCartItem[]) {
  return {
    cart: { length: obenProductItems.length },
    obenProductItems,
    colacorProductItems: [] as ProductCartItem[],
    serviceItems: [],
    obenSubtotal: 0,
    colacorProdSubtotal: 0,
    serviceSubtotal: 0,
    totalEstimated: 0,
    deliveryOption: 'balcao' as const,
    selectedTimeSlot: '',
    onUpdateQuantity: vi.fn(),
    onUpdateProductPrice: vi.fn(),
    onRemoveFromCart: vi.fn(),
    getServicePrice: () => null,
    getCartIndex: () => 0,
    customerUserId: null,
    customerName: null,
  };
}

describe('CartItemList — destaque de preço ≤ 0', () => {
  it('produto com preço 0 → input de preço marcado aria-invalid', () => {
    const { container } = render(<CartItemList {...makeProps([prod(0)])} />);
    expect(container.querySelectorAll('[aria-invalid="true"]').length).toBe(1);
  });

  it('produto com preço positivo → nenhum input marcado inválido', () => {
    const { container } = render(<CartItemList {...makeProps([prod(10)])} />);
    expect(container.querySelectorAll('[aria-invalid="true"]').length).toBe(0);
  });
});

// Celular (2026-12-26): com os botões de 44px na mesma linha, o campo de preço encolhia a ~26px
// ("189." em vez de 189,50) e o total da linha saía do cartão, alargando a página.
describe('CartItemList — linha de preço no toque', () => {
  it('a linha quebra e o campo de preço tem largura mínima', () => {
    const { getByTestId } = render(<CartItemList {...makeProps([prod(1250.9)])} />);
    const linha = getByTestId('linha-preco');
    expect(linha.classList.contains('[@media(pointer:coarse)]:flex-wrap')).toBe(true);
    const preco = linha.querySelector('input[inputmode="decimal"][value="1250.9"]')!;
    expect(preco.classList.contains('[@media(pointer:coarse)]:min-w-[5.5rem]')).toBe(true);
  });
});
