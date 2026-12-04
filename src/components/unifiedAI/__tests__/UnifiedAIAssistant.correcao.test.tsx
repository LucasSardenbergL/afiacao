// PR 3.2 do Novo Pedido: o vendedor corrige quantidade e produto NO PAINEL antes de adicionar.
// Monta o assistente inteiro (hook + painel) com a edge mockada: o que vale é o que chega ao
// `onItemsIdentified` (a porta do carrinho) e o que o sensor conta.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, within, act } from '@testing-library/react';

const toastMock = vi.hoisted(() => ({ success: vi.fn(), warning: vi.fn(), error: vi.fn(), info: vi.fn() }));
vi.mock('sonner', () => ({ toast: toastMock }));
const invokeMock = vi.hoisted(() => vi.fn());
vi.mock('@/lib/invoke-function', () => ({ invokeFunction: invokeMock }));
const trackMock = vi.hoisted(() => vi.fn());
vi.mock('@/lib/analytics', () => ({ track: trackMock }));

import { UnifiedAIAssistant } from '../../UnifiedAIAssistant';
import type { AIOrderResult, Product, RelatorioAdicaoIA, UnifiedAIAssistantProps, UserTool } from '../types';

const catalogo: Product[] = [
  { id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galao', valor_unitario: 100, estoque: 3, account: 'oben' },
  { id: 'lt', codigo: 'FO6269LT', descricao: 'Fundo 6269 Lata', valor_unitario: 400, estoque: 1, account: 'colacor' },
  { id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', valor_unitario: 9, estoque: null, account: 'oben' },
];
const PRECO: Record<string, number> = { gl: 111.5, lt: 444.25, dx: 9.9 };
const ferramentas: UserTool[] = [
  { id: 't1', tool_category_id: 'c', generated_name: 'Serra 300', custom_name: null, quantity: 1 },
];

const RESPOSTA = {
  products: [
    { product_id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galao', quantity: 1, quantidade_inferida: true, account: 'oben' },
  ],
  services: [
    { userToolId: 't1', omie_codigo_servico: 77, servico_descricao: 'Afiar serra', quantity: 1, quantidade_inferida: false },
  ],
  suggestions: [],
  message: 'ok',
};

const relatorioDe = (r: AIOrderResult): RelatorioAdicaoIA => ({
  itens: [
    ...r.products.map(p => ({ tipo: 'produto' as const, descricao: p.descricao, desfecho: 'adicionado' as const,
      quantidade: p.quantity, quantidadeInferida: p.quantidade_inferida !== false })),
    ...r.services.map(s => ({ tipo: 'servico' as const, descricao: s.servico_descricao, desfecho: 'adicionado' as const,
      quantidade: s.quantity, quantidadeInferida: s.quantidade_inferida !== false })),
  ],
  tintas: [],
});

function montar() {
  const aoSensor = vi.fn();
  const onItemsIdentified = vi.fn(relatorioDe);
  const props: UnifiedAIAssistantProps = {
    products: catalogo, userTools: ferramentas, onItemsIdentified, hasCustomerSelected: true,
    tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: id => PRECO[id] ?? null, aoSensor,
  };
  render(<UnifiedAIAssistant {...props} />);
  return { aoSensor, onItemsIdentified };
}

async function analisar() {
  fireEvent.change(screen.getByLabelText('Descreva os itens do pedido'), { target: { value: 'fundo 6269 e afiar a serra' } });
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Identificar itens/ })); });
}

const botaoAdicionar = () => screen.getByRole('button', { name: /Adicionar \d+ item\(ns\) ao Pedido/ });
const linhaProduto = () => screen.getAllByTestId('item-produto-ia')[0];

beforeEach(() => {
  vi.clearAllMocks();
  invokeMock.mockResolvedValue(structuredClone(RESPOSTA));
});

describe('correção no painel da IA (PR 3.2)', () => {
  it('editar a quantidade tira o selo e o carrinho recebe o valor editado', async () => {
    const { onItemsIdentified, aoSensor } = montar();
    await analisar();
    expect(within(linhaProduto()).getByTestId('selo-quantidade-inferida')).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Quantidade de Fundo 6269 Galao'), { target: { value: '6' } });
    expect(within(linhaProduto()).queryByTestId('selo-quantidade-inferida')).toBeNull();
    expect(trackMock).toHaveBeenCalledWith('novo_pedido.ia_quantidade_editada', { tipo: 'produto' });

    fireEvent.click(botaoAdicionar());
    const enviado = onItemsIdentified.mock.calls[0][0];
    expect(enviado.products).toEqual([expect.objectContaining({ product_id: 'gl', quantity: 6, quantidade_inferida: false })]);
    expect(aoSensor).toHaveBeenCalledWith('novo_pedido.ia_itens_adicionados',
      expect.objectContaining({ n: 2, qtd_inferida: 0, qtd_editadas: 1, produtos_trocados: 0 }));
  });

  it('quantidade vazia bloqueia o item: nada vai ao carrinho, nem como 1', async () => {
    const { onItemsIdentified } = montar();
    await analisar();
    fireEvent.change(screen.getByLabelText('Quantidade de Fundo 6269 Galao'), { target: { value: '' } });
    expect(within(linhaProduto()).getByTestId('bloqueio-item-ia').textContent).toContain('Informe a quantidade');
    expect((botaoAdicionar() as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(botaoAdicionar());
    expect(onItemsIdentified).not.toHaveBeenCalled();

    fireEvent.change(screen.getByLabelText('Quantidade de Fundo 6269 Galao'), { target: { value: '0' } });
    expect((botaoAdicionar() as HTMLButtonElement).disabled).toBe(true);
  });

  it('trocar o produto pela busca recalcula o preço exibido e o que vai ao carrinho', async () => {
    const { onItemsIdentified, aoSensor } = montar();
    await analisar();
    expect(within(linhaProduto()).getByText(/111,50/)).toBeTruthy();

    fireEvent.click(within(linhaProduto()).getByRole('button', { name: /Trocar produto/ }));
    fireEvent.change(screen.getByLabelText('Buscar produto no catálogo'), { target: { value: 'fundo lata' } });
    fireEvent.click(screen.getByRole('button', { name: 'Escolher Fundo 6269 Lata' }));

    expect(within(linhaProduto()).queryByText(/111,50/)).toBeNull();
    expect(within(linhaProduto()).getByText(/444,25/)).toBeTruthy();
    expect(within(linhaProduto()).getByText('Colacor')).toBeTruthy();
    expect(trackMock).toHaveBeenCalledWith('novo_pedido.ia_produto_trocado', { origem: 'busca' });

    fireEvent.click(botaoAdicionar());
    const enviado = onItemsIdentified.mock.calls[0][0];
    expect(enviado.products).toEqual([{
      product_id: 'lt', codigo: 'FO6269LT', descricao: 'Fundo 6269 Lata', quantity: 1,
      quantidade_inferida: true, account: 'colacor', notes: undefined,
    }]);
    expect(aoSensor).toHaveBeenCalledWith('novo_pedido.ia_itens_adicionados',
      expect.objectContaining({ produtos_trocados: 1 }));
  });

  it('remover o serviço tira o item: o carrinho e o anúncio contam só o que ficou', async () => {
    const { onItemsIdentified, aoSensor } = montar();
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: 'Remover serviço Serra 300' }));
    expect(screen.queryByTestId('item-servico-ia')).toBeNull();
    expect(aoSensor).toHaveBeenCalledWith('novo_pedido.ia_itens_descartados', { n: 1, via: 'remover_servico' });
    expect(botaoAdicionar().textContent).toContain('Adicionar 1 item(ns)');

    fireEvent.click(botaoAdicionar());
    expect(onItemsIdentified.mock.calls[0][0].services).toEqual([]);
    expect(aoSensor).toHaveBeenCalledWith('novo_pedido.ia_itens_adicionados', expect.objectContaining({ n: 1 }));
    expect(toastMock.warning).toHaveBeenCalledWith('Itens adicionados com ressalvas',
      { description: expect.stringContaining('1 adicionado(s)') });
  });

  it('Codex r5 #3: o catálogo muda depois do Revisar — a linha mostra o selo e o carrinho recebe a marca', async () => {
    invokeMock.mockResolvedValue({
      products: [], services: [], message: 'ok',
      suggestions: [{ type: 'product', product_id: 'dx', codigo: 'DX10', descricao: 'disco', quantity: 777, quantidade_inferida: false, reason: 'x', grupo: 'g1' }],
    });
    const onItemsIdentified = vi.fn(relatorioDe);
    const props = (products: Product[]): UnifiedAIAssistantProps => ({
      products, userTools: ferramentas, onItemsIdentified, hasCustomerSelected: true,
      tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: id => PRECO[id] ?? null, aoSensor: vi.fn(),
    });
    const { rerender } = render(<UnifiedAIAssistant {...props(catalogo)} />);
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: 'Revisar Disco de Corte' }));
    expect(screen.queryByTestId('selo-quantidade-inferida')).toBeNull();

    const novo = catalogo.map(p => (p.id === 'dx' ? { ...p, descricao: 'Disco de Corte 777' } : p));
    rerender(<UnifiedAIAssistant {...props(novo)} />);
    expect(screen.getByTestId('selo-quantidade-inferida')).toBeTruthy();
    fireEvent.click(botaoAdicionar());
    expect(onItemsIdentified.mock.calls[0][0].products.map((p: { quantidade_inferida?: boolean }) => p.quantidade_inferida)).toEqual([true]);
  });

  it('Codex r4 #4: Adicionar confere o selo pelo produto do catálogo ATUAL, não só pela marca da análise', async () => {
    invokeMock.mockResolvedValue({
      products: [], services: [], message: 'ok',
      suggestions: [
        // A análise viu outra descrição e marcou false; o catálogo da tela mostra "Fundo 6269 Galao".
        { type: 'product', product_id: 'gl', codigo: 'FO6269GL', descricao: 'fundo', quantity: 6269, quantidade_inferida: false, reason: 'x', grupo: 'g1' },
      ],
    });
    const { onItemsIdentified } = montar();
    await analisar();
    const linha = screen.getByRole('button', { name: 'Revisar Fundo 6269 Galao' }).parentElement!;
    // O cartão já mostra o selo, pelo produto que ele exibe.
    expect(within(linha.parentElement!).getByTestId('selo-quantidade-inferida')).toBeTruthy();
    fireEvent.click(within(linha).getByRole('button', { name: /Adicionar/ }));
    expect(onItemsIdentified.mock.calls[0][0].products.map((p: { quantidade_inferida?: boolean }) => p.quantidade_inferida)).toEqual([true]);
  });

  it('Codex r2 P1: adicionar uma alternativa tira as irmãs do MESMO grupo, e só elas', async () => {
    const motivo = '"fundo 6269" casa com 2 produtos e o pedido não diz a embalagem — escolha o certo';
    invokeMock.mockResolvedValue({
      products: [], services: [], message: 'ok',
      suggestions: [
        { type: 'product', product_id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galao', quantity: 2, quantidade_inferida: false, reason: motivo, grupo: 'g1' },
        { type: 'product', product_id: 'lt', codigo: 'FO6269LT', descricao: 'Fundo 6269 Lata', quantity: 2, quantidade_inferida: false, reason: motivo, grupo: 'g1' },
        { type: 'product', product_id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', reason: 'cliente costuma levar' },
      ],
    });
    const { onItemsIdentified } = montar();
    await analisar();
    const linha = screen.getByRole('button', { name: 'Revisar Fundo 6269 Galao' }).parentElement!;
    fireEvent.click(within(linha).getByRole('button', { name: /Adicionar/ }));

    expect(onItemsIdentified.mock.calls[0][0].products.map((p: { product_id: string }) => p.product_id)).toEqual(['gl']);
    expect(screen.queryByRole('button', { name: 'Revisar Fundo 6269 Lata' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Revisar Disco de Corte' })).toBeTruthy();
  });

  it('ambíguo: revisar um candidato o leva à lista, tira os irmãos e deixa trocar entre eles', async () => {
    const motivo = '"fundo 6269" casa com 2 produtos e o pedido não diz a embalagem — escolha o certo';
    invokeMock.mockResolvedValue({
      products: [], services: [], message: 'ok',
      suggestions: [
        { type: 'product', product_id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galao', quantity: 2, quantidade_inferida: false, reason: motivo, grupo: 'g1' },
        { type: 'product', product_id: 'lt', codigo: 'FO6269LT', descricao: 'Fundo 6269 Lata', quantity: 2, quantidade_inferida: false, reason: motivo, grupo: 'g1' },
        { type: 'product', product_id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', reason: 'cliente costuma levar' },
      ],
    });
    const { onItemsIdentified } = montar();
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: 'Revisar Fundo 6269 Galao' }));

    expect(screen.queryByRole('button', { name: 'Revisar Fundo 6269 Lata' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Revisar Disco de Corte' })).toBeTruthy();

    fireEvent.click(within(linhaProduto()).getByRole('button', { name: /Trocar produto/ }));
    fireEvent.click(within(linhaProduto()).getByRole('button', { name: 'Escolher Fundo 6269 Lata' }));
    expect(trackMock).toHaveBeenCalledWith('novo_pedido.ia_produto_trocado', { origem: 'candidato' });

    fireEvent.click(botaoAdicionar());
    expect(onItemsIdentified.mock.calls[0][0].products).toEqual([
      expect.objectContaining({ product_id: 'lt', quantity: 2, account: 'colacor' }),
    ]);
  });

  it('sugestão sem quantidade revisada fica bloqueada até o vendedor informar', async () => {
    invokeMock.mockResolvedValue({
      products: [], services: [], message: 'ok',
      suggestions: [{ type: 'product', product_id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', reason: 'r' }],
    });
    const { onItemsIdentified } = montar();
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: 'Revisar Disco de Corte' }));
    expect((botaoAdicionar() as HTMLButtonElement).disabled).toBe(true);
    fireEvent.change(screen.getByLabelText('Quantidade de Disco de Corte'), { target: { value: '3' } });
    fireEvent.click(botaoAdicionar());
    expect(onItemsIdentified.mock.calls[0][0].products).toEqual([
      expect.objectContaining({ product_id: 'dx', quantity: 3, quantidade_inferida: false }),
    ]);
  });
});

describe('guarda do hook (camada atrás do botão desabilitado)', () => {
  it('confirmItems com item sem quantidade não chama o carrinho e avisa', async () => {
    const { renderHook } = await import('@testing-library/react');
    const { useUnifiedAIAssistant } = await import('../useUnifiedAIAssistant');
    const onItemsIdentified = vi.fn(relatorioDe);
    const { result } = renderHook(() => useUnifiedAIAssistant({
      products: catalogo, userTools: ferramentas, onItemsIdentified, hasCustomerSelected: true,
      tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: id => PRECO[id] ?? null,
    }));
    act(() => result.current.setText('fundo'));
    await act(async () => { await result.current.analyze(); });
    act(() => result.current.editarQuantidadeProduto(0, ''));
    expect(result.current.bloqueados).toBe(1);
    act(() => result.current.confirmItems());
    expect(onItemsIdentified).not.toHaveBeenCalled();
    expect(toastMock.error).toHaveBeenCalledWith('Há itens incompletos', expect.anything());
  });
});
