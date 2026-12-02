// PR 3.3 do Novo Pedido: IA rápida e barata, do lado do front.
// (1) O payload da análise NÃO carrega o catálogo (a edge busca no servidor).
// (2) Cancelar aborta o fetch e a resposta que chega DEPOIS não aplica nada — nem itens, nem erro.
// (3) Uma análise nova invalida a resposta atrasada da anterior (token por análise, lição 8.1/8.2).
// (4) Latência e cancelamento são medidos (`track`), para o 3.3 provar com número.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, act } from '@testing-library/react';

const toastMock = vi.hoisted(() => ({ success: vi.fn(), warning: vi.fn(), error: vi.fn(), info: vi.fn() }));
vi.mock('sonner', () => ({ toast: toastMock }));
const invokeMock = vi.hoisted(() => vi.fn());
vi.mock('@/lib/invoke-function', () => ({ invokeFunction: invokeMock }));
const trackMock = vi.hoisted(() => vi.fn());
vi.mock('@/lib/analytics', () => ({ track: trackMock }));

import { UnifiedAIAssistant } from '../../UnifiedAIAssistant';
import type { Product, UnifiedAIAssistantProps } from '../types';

const catalogo: Product[] = [
  { id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galao', valor_unitario: 100, estoque: 3, account: 'oben' },
  { id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', valor_unitario: 9, estoque: null, account: 'oben' },
];

const RESPOSTA = {
  products: [{ product_id: 'gl', codigo: 'FO6269GL', descricao: 'Fundo 6269 Galao', quantity: 2, quantidade_inferida: false, account: 'oben' }],
  services: [], suggestions: [], message: 'Identifiquei o fundo',
};

/** Promessa controlada: a resposta da edge chega QUANDO o teste mandar. */
function adiada<T>() {
  let resolver!: (v: T) => void;
  let rejeitar!: (e: unknown) => void;
  const promessa = new Promise<T>((res, rej) => { resolver = res; rejeitar = rej; });
  return { promessa, resolver, rejeitar };
}

function montar() {
  const onItemsIdentified = vi.fn(() => ({ itens: [], tintas: [] }));
  const props: UnifiedAIAssistantProps = {
    products: catalogo, userTools: [], onItemsIdentified, hasCustomerSelected: true,
    precoNascimentoPorId: () => null, aoSensor: vi.fn(),
  };
  const { unmount } = render(<UnifiedAIAssistant {...props} />);
  return { onItemsIdentified, unmount };
}

async function analisar(texto = 'fundo 6269') {
  fireEvent.change(screen.getByLabelText(/Descreva (o cliente e )?os itens do pedido/), { target: { value: texto } });
  await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Identificar (cliente e )?itens/ })); });
}

const eventos = (nome: string) => trackMock.mock.calls.filter(([e]) => e === nome);

beforeEach(() => {
  vi.clearAllMocks();
});

describe('PR 3.3 — payload sem catálogo', () => {
  it('a análise NÃO manda products (nem o catálogo inteiro, nem parte)', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA));
    montar();
    await analisar();
    expect(invokeMock).toHaveBeenCalledTimes(1);
    const [nome, corpo, opcoes] = invokeMock.mock.calls[0];
    expect(nome).toBe('analyze-unified-order');
    expect(corpo).not.toHaveProperty('products');
    // Controle: o corpo é o da análise (texto e ferramentas continuam indo).
    expect(corpo).toMatchObject({ text: 'fundo 6269', searchCustomer: false });
    expect(JSON.stringify(corpo)).not.toContain('Disco de Corte');
    expect(opcoes?.signal).toBeInstanceOf(AbortSignal);
  });

  it('mede a duração da análise concluída', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA));
    montar();
    await analisar();
    const [[, props]] = eventos('novo_pedido.ia_analise_concluida');
    expect(props).toMatchObject({ desfecho: 'itens', com_texto: true, imagens: 0 });
    expect(typeof props.duracao_ms).toBe('number');
  });
});

describe('PR 3.3 — Cancelar', () => {
  it('cancelar aborta o fetch e a resposta que chega DEPOIS não aplica nada', async () => {
    const edge = adiada<typeof RESPOSTA>();
    invokeMock.mockReturnValue(edge.promessa);
    montar();
    await analisar();
    const sinal: AbortSignal = invokeMock.mock.calls[0][2].signal;
    expect(sinal.aborted).toBe(false);

    fireEvent.click(screen.getByRole('button', { name: 'Cancelar análise' }));
    expect(sinal.aborted).toBe(true);
    expect(screen.queryByText('Analisando…')).toBeNull();
    expect(eventos('novo_pedido.ia_analise_cancelada')).toHaveLength(1);

    // A resposta atrasada chega: nada do resultado aparece, nada é medido como concluído.
    await act(async () => { edge.resolver(structuredClone(RESPOSTA)); await edge.promessa; });
    expect(screen.queryByText('Identifiquei o fundo')).toBeNull();
    expect(screen.queryAllByTestId('item-produto-ia')).toHaveLength(0);
    expect(eventos('novo_pedido.ia_analise_concluida')).toHaveLength(0);
    // O texto do vendedor fica para ele tentar de novo.
    expect((screen.getByLabelText('Descreva os itens do pedido') as HTMLTextAreaElement).value).toBe('fundo 6269');
  });

  it('o erro do abort (depois do cancelar) não vira "análise indisponível"', async () => {
    const edge = adiada<typeof RESPOSTA>();
    invokeMock.mockReturnValue(edge.promessa);
    montar();
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar análise' }));
    await act(async () => { edge.rejeitar(new DOMException('aborted', 'AbortError')); await edge.promessa.catch(() => {}); });
    expect(toastMock.success).not.toHaveBeenCalled();
    expect(screen.queryByText(/indisponível/)).toBeNull();
    expect(toastMock.info).toHaveBeenCalledWith('Análise cancelada', expect.anything());
  });

  it('a resposta atrasada da análise ANTERIOR não sobrescreve a nova', async () => {
    const primeira = adiada<typeof RESPOSTA>();
    const segunda = adiada<typeof RESPOSTA>();
    invokeMock.mockReturnValueOnce(primeira.promessa).mockReturnValueOnce(segunda.promessa);
    montar();
    await analisar('fundo 6269');
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar análise' }));
    await analisar('disco de corte');

    await act(async () => {
      segunda.resolver({ ...structuredClone(RESPOSTA), message: 'Resultado da SEGUNDA' });
      await segunda.promessa;
    });
    await act(async () => {
      primeira.resolver({ ...structuredClone(RESPOSTA), message: 'Resultado da PRIMEIRA' });
      await primeira.promessa;
    });
    expect(screen.getByText('Resultado da SEGUNDA')).toBeTruthy();
    expect(screen.queryByText('Resultado da PRIMEIRA')).toBeNull();
    expect(eventos('novo_pedido.ia_analise_concluida')).toHaveLength(1);
  });

  it('desmontar com a análise em voo aborta e o erro do abort não vira "indisponível" nem medição', async () => {
    const edge = adiada<typeof RESPOSTA>();
    invokeMock.mockReturnValue(edge.promessa);
    const { unmount } = montar();
    await analisar();
    const sinal: AbortSignal = invokeMock.mock.calls[0][2].signal;
    unmount();
    expect(sinal.aborted).toBe(true);
    await act(async () => { edge.rejeitar(new DOMException('aborted', 'AbortError')); await edge.promessa.catch(() => {}); });
    expect(toastMock.success).not.toHaveBeenCalled();
    expect(eventos('novo_pedido.ia_analise_concluida')).toHaveLength(0);
  });
});

describe('Revisão do Codex na Frente 3 — trocar o cliente com a análise em voo', () => {
  it('a resposta pedida para A NÃO aplica nada depois que a tela passou para B', async () => {
    const voo = adiada<typeof RESPOSTA>();
    invokeMock.mockReturnValue(voo.promessa);
    const onItemsIdentified = vi.fn(() => ({ itens: [], tintas: [] }));
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, hasCustomerSelected: true,
      precoNascimentoPorId: () => null, aoSensor: vi.fn(), customerUserId: 'cliente-a',
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    const [, , opcoes] = invokeMock.mock.calls[0];
    rerender(<UnifiedAIAssistant {...base} customerUserId="cliente-b" />);
    expect((opcoes.signal as AbortSignal).aborted).toBe(true);
    expect(eventos('novo_pedido.ia_analise_cancelada')).toHaveLength(1);
    await act(async () => { voo.resolver(structuredClone(RESPOSTA)); });
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
    expect(eventos('novo_pedido.ia_analise_concluida')).toHaveLength(0);
  });

  it('controle: re-render com o MESMO cliente não cancela, e a resposta aplica', async () => {
    const voo = adiada<typeof RESPOSTA>();
    invokeMock.mockReturnValue(voo.promessa);
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified: vi.fn(() => ({ itens: [], tintas: [] })),
      hasCustomerSelected: true, precoNascimentoPorId: () => null, aoSensor: vi.fn(), customerUserId: 'cliente-a',
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    rerender(<UnifiedAIAssistant {...base} />);
    await act(async () => { voo.resolver(structuredClone(RESPOSTA)); });
    expect(eventos('novo_pedido.ia_analise_cancelada')).toHaveLength(0);
    expect(screen.getAllByText('Fundo 6269 Galao').length).toBeGreaterThan(0);
  });
});

describe('Revisão do Codex, r2 — o resultado JÁ NA TELA também é do cliente da análise', () => {
  const props = (extra: Partial<UnifiedAIAssistantProps>): UnifiedAIAssistantProps => ({
    products: catalogo, userTools: [], onItemsIdentified: vi.fn(() => ({ itens: [], tintas: [] })),
    hasCustomerSelected: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(), customerUserId: 'cliente-a', ...extra,
  });

  it('trocar o cliente com os itens de A na tela descarta-os (não vão ao pedido de B)', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA));
    const { rerender } = render(<UnifiedAIAssistant {...props({})} />);
    await analisar();
    expect(screen.getAllByText('Fundo 6269 Galao').length).toBeGreaterThan(0);
    rerender(<UnifiedAIAssistant {...props({ customerUserId: 'cliente-b' })} />);
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
    expect(screen.queryByText(/Adicionar \d+ item\(ns\) ao Pedido/)).toBeNull();
  });

  it('selecionar B manualmente com a análise de A em voo (id ainda null) cancela', async () => {
    const voo = adiada<typeof RESPOSTA>();
    invokeMock.mockReturnValue(voo.promessa);
    const { rerender } = render(<UnifiedAIAssistant {...props({ hasCustomerSelected: false, customerUserId: undefined })} />);
    await analisar();
    rerender(<UnifiedAIAssistant {...props({ hasCustomerSelected: true, customerUserId: undefined })} />);
    await act(async () => { voo.resolver(structuredClone(RESPOSTA)); });
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
  });

  it('controle: "Selecionar" o cliente que a IA achou PRESERVA os itens', async () => {
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA),
      customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: 'cliente-a' },
    });
    const onCustomerIdentified = vi.fn();
    const { rerender } = render(<UnifiedAIAssistant {...props({ hasCustomerSelected: false, customerUserId: undefined, onCustomerIdentified })} />);
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: /Selecionar/ }));
    expect(onCustomerIdentified).toHaveBeenCalledTimes(1);
    rerender(<UnifiedAIAssistant {...props({ hasCustomerSelected: true, customerUserId: undefined, onCustomerIdentified })} />);
    rerender(<UnifiedAIAssistant {...props({ hasCustomerSelected: true, customerUserId: 'cliente-a', onCustomerIdentified })} />);
    expect(screen.getAllByText('Fundo 6269 Galao').length).toBeGreaterThan(0);
    // E depois disso, uma troca MANUAL volta a descartar (a marca não fica presa).
    rerender(<UnifiedAIAssistant {...props({ hasCustomerSelected: true, customerUserId: 'cliente-b', onCustomerIdentified })} />);
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
  });

  it('adicionar os identificados MANTÉM as sugestões pendentes', async () => {
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA),
      suggestions: [{ type: 'product', product_id: 'dx', descricao: 'Disco de Corte', reason: 'outra embalagem', quantity: 1, grupo: 'g1' }],
    });
    const onItemsIdentified = vi.fn(() => ({ itens: [{ tipo: 'produto' as const, descricao: 'Fundo', desfecho: 'adicionado' as const, quantidade: 2, quantidadeInferida: false }], tintas: [] }));
    render(<UnifiedAIAssistant {...props({ onItemsIdentified })} />);
    await analisar();
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
    expect(screen.getByText('💡 outra embalagem')).toBeTruthy();
  });
});

describe('Revisão do Codex, r3', () => {
  const props = (extra: Partial<UnifiedAIAssistantProps>): UnifiedAIAssistantProps => ({
    products: catalogo, userTools: [], onItemsIdentified: vi.fn(() => ({ itens: [], tintas: [] })),
    hasCustomerSelected: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(), customerUserId: 'cliente-a', ...extra,
  });
  const comClienteSemId = {
    ...RESPOSTA,
    customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: null },
  };

  it('Selecionar A (sem id) → tirar A → escolher B à mão: os itens de A NÃO ficam para B', async () => {
    invokeMock.mockResolvedValue(structuredClone(comClienteSemId));
    const onCustomerIdentified = vi.fn();
    const base = { onCustomerIdentified };
    const { rerender } = render(<UnifiedAIAssistant {...props({ ...base, hasCustomerSelected: false, customerUserId: undefined })} />);
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: /Selecionar/ }));
    rerender(<UnifiedAIAssistant {...props({ ...base, hasCustomerSelected: true, customerUserId: undefined })} />);
    rerender(<UnifiedAIAssistant {...props({ ...base, hasCustomerSelected: false, customerUserId: undefined })} />);
    rerender(<UnifiedAIAssistant {...props({ ...base, hasCustomerSelected: true, customerUserId: undefined })} />);
    rerender(<UnifiedAIAssistant {...props({ ...base, hasCustomerSelected: true, customerUserId: 'id-b' })} />);
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
  });

  it('r4: Selecionar A SEM id e a pré-seleção de B chega — os itens de A não ficam para B', async () => {
    invokeMock.mockResolvedValue(structuredClone(comClienteSemId));
    const onCustomerIdentified = vi.fn();
    const { rerender } = render(<UnifiedAIAssistant {...props({ onCustomerIdentified, hasCustomerSelected: false, customerUserId: undefined })} />);
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: /Selecionar/ }));
    rerender(<UnifiedAIAssistant {...props({ onCustomerIdentified, hasCustomerSelected: true, customerUserId: undefined })} />);
    // Sem id conhecido não há marca: o painel sai JÁ na seleção, não espera o id que pode ser de B.
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
    rerender(<UnifiedAIAssistant {...props({ onCustomerIdentified, hasCustomerSelected: true, customerUserId: 'id-b' })} />);
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
  });

  it('Selecionar A (com id) e TIRAR o cliente antes do id resolver descarta o painel', async () => {
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA),
      customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: 'cliente-a' },
    });
    const onCustomerIdentified = vi.fn();
    const { rerender } = render(<UnifiedAIAssistant {...props({ onCustomerIdentified, hasCustomerSelected: false, customerUserId: undefined })} />);
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: /Selecionar/ }));
    rerender(<UnifiedAIAssistant {...props({ onCustomerIdentified, hasCustomerSelected: true, customerUserId: undefined })} />);
    expect(screen.getAllByText('Fundo 6269 Galao').length).toBeGreaterThan(0);
    rerender(<UnifiedAIAssistant {...props({ onCustomerIdentified, hasCustomerSelected: false, customerUserId: undefined })} />);
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
  });

  it('trocar de cliente apaga o comprovante da adição anterior', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA));
    const onItemsIdentified = vi.fn(() => ({ itens: [{ tipo: 'produto' as const, descricao: 'Fundo', desfecho: 'adicionado' as const, quantidade: 2, quantidadeInferida: false }], tintas: [] }));
    const { rerender } = render(<UnifiedAIAssistant {...props({ onItemsIdentified })} />);
    await analisar();
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(screen.getAllByText(/Resultado:/).length).toBeGreaterThan(0);
    rerender(<UnifiedAIAssistant {...props({ onItemsIdentified, customerUserId: 'cliente-b' })} />);
    expect(screen.queryByText(/Resultado:/)).toBeNull();
  });
});

describe('Revisão do Codex, r5', () => {
  it('Selecionar A e o id ainda não resolveu: Adicionar NÃO entrega os itens (pode ser B na tela)', async () => {
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA),
      customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: 'cliente-a' },
    });
    const onItemsIdentified = vi.fn(() => ({ itens: [{ tipo: 'produto' as const, descricao: 'Fundo', desfecho: 'adicionado' as const, quantidade: 2, quantidadeInferida: false }], tintas: [] }));
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, onCustomerIdentified: vi.fn(),
      precoNascimentoPorId: () => 100, aoSensor: vi.fn(), hasCustomerSelected: false,
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    fireEvent.click(screen.getByRole('button', { name: /Selecionar/ }));
    rerender(<UnifiedAIAssistant {...base} hasCustomerSelected />);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
    // Controle: com o id de A resolvido, a adição passa.
    rerender(<UnifiedAIAssistant {...base} hasCustomerSelected customerUserId="cliente-a" />);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
  });
});
