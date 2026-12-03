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
    tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: () => null, aoSensor: vi.fn(),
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
      tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: () => null, aoSensor: vi.fn(), customerUserId: 'cliente-a',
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
      hasCustomerSelected: true, tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: () => null, aoSensor: vi.fn(), customerUserId: 'cliente-a',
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
    hasCustomerSelected: true, tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(), customerUserId: 'cliente-a', ...extra,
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
    hasCustomerSelected: true, tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(), customerUserId: 'cliente-a', ...extra,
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
      tokenDaSelecao: () => 0, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(), hasCustomerSelected: false,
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

describe('#4413 P0-8 — o resultado vale para UMA seleção de cliente (token)', () => {
  const RESULTADO_ADD = { itens: [{ tipo: 'produto' as const, descricao: 'Fundo', desfecho: 'adicionado' as const, quantidade: 2, quantidadeInferida: false }], tintas: [] };

  it('A (sem id) na tela, a pré-seleção de B começa com o par (true, null) igual: Adicionar NÃO entrega a B', async () => {
    let token = 1;
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA));
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: null,
      tokenDaSelecao: () => token, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    token = 2; // a seleção de B começou: o token muda no INÍCIO, o par (true, null) não
    rerender(<UnifiedAIAssistant {...base} />);
    expect(screen.getAllByText('Fundo 6269 Galao').length).toBeGreaterThan(0); // o efeito antigo não vê a troca
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
    expect(screen.queryByText('Fundo 6269 Galao')).toBeNull();
    expect(screen.getAllByText(/O cliente mudou/).length).toBeGreaterThan(0);
  });

  it('controle: sem troca (token igual), Adicionar entrega', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA));
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    render(<UnifiedAIAssistant products={catalogo} userTools={[]} onItemsIdentified={onItemsIdentified}
      hasCustomerSelected customerUserId={null} tokenDaSelecao={() => 7} catalogosCompletos precoNascimentoPorId={() => 100} aoSensor={vi.fn()} />);
    await analisar();
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
  });

  it('"Selecionar" da IA adota o token que ELA abriu; uma troca depois disso descarta', async () => {
    let token = 1;
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA),
      customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: 'cliente-a' },
    });
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const onCustomerIdentified = vi.fn(async () => { token = 2; return 2; });
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, onCustomerIdentified, hasCustomerSelected: false,
      tokenDaSelecao: () => token, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Selecionar/ })); });
    rerender(<UnifiedAIAssistant {...base} hasCustomerSelected customerUserId="cliente-a" />);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
  });

  it('"Selecionar" da IA e OUTRA seleção começa antes de a dela terminar: o token não é adotado', async () => {
    let token = 1;
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA),
      customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: 'cliente-a' },
    });
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    // A seleção da IA abriu o token 2, mas a do B (3) começou antes de ela resolver.
    const onCustomerIdentified = vi.fn(async () => { token = 3; return 2; });
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, onCustomerIdentified, hasCustomerSelected: false,
      tokenDaSelecao: () => token, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Selecionar/ })); });
    rerender(<UnifiedAIAssistant {...base} hasCustomerSelected customerUserId="cliente-a" />);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
  });
});

describe('#4413 P0-4 — sugestão sem SKU abre a busca, não adiciona por texto', () => {
  it('sem produto do catálogo: sem "Adicionar"; "Escolher produto" leva à lista editável e nada vai ao carrinho', async () => {
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA), products: [],
      suggestions: [{ type: 'product', product_id: '', codigo: 'FO6269', descricao: 'Fundo 6269', reason: 'qual embalagem?', quantity: 2 }],
    });
    const onItemsIdentified = vi.fn(() => ({ itens: [], tintas: [] }));
    render(<UnifiedAIAssistant products={catalogo} userTools={[]} onItemsIdentified={onItemsIdentified}
      hasCustomerSelected customerUserId="c" tokenDaSelecao={() => 1} catalogosCompletos precoNascimentoPorId={() => 100} aoSensor={vi.fn()} />);
    await analisar();
    expect(screen.queryByRole('button', { name: /^Adicionar$/ })).toBeNull();
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Escolher produto para/ })); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
    expect(screen.getAllByTestId('bloqueio-item-ia').length).toBe(1);
  });
});

describe('#4413 P0-2 — editar a quantidade pede a conta (tela)', () => {
  it('par Oben/Colacor: a edição trava em "Confira a conta"; escolher a Colacor entrega o SKU da Colacor', async () => {
    const par: Product[] = [
      { id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', valor_unitario: 90, estoque: 2, account: 'oben' },
      { id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', valor_unitario: 95, estoque: 50, account: 'colacor' },
    ];
    invokeMock.mockResolvedValue({
      products: [{ product_id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', quantity: 2, quantidade_inferida: false, account: 'oben' }],
      services: [], suggestions: [], message: 'ok',
    });
    const onItemsIdentified = vi.fn(() => ({ itens: [{ tipo: 'produto' as const, descricao: 'Thinner', desfecho: 'adicionado' as const, quantidade: 10, quantidadeInferida: false }], tintas: [] }));
    render(<UnifiedAIAssistant products={par} userTools={[]} onItemsIdentified={onItemsIdentified}
      hasCustomerSelected customerUserId="c" tokenDaSelecao={() => 1} catalogosCompletos precoNascimentoPorId={() => 100} aoSensor={vi.fn()} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de THINNER/), { target: { value: '10' } });
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Confira a conta/);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: /Usar a conta Colacor/ }));
    expect(screen.queryByTestId('bloqueio-item-ia')).toBeNull();
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
    const enviado = (onItemsIdentified.mock.calls[0] as unknown as [{ products: Array<{ product_id: string; quantity: number }> }])[0];
    expect(enviado.products.map(p => [p.product_id, p.quantity])).toEqual([['th-colacor', 10]]);
  });
});

describe('#4413 P0-8 — camadas do token (falsificação)', () => {
  const RESULTADO_ADD = { itens: [{ tipo: 'produto' as const, descricao: 'Fundo', desfecho: 'adicionado' as const, quantidade: 2, quantidadeInferida: false }], tintas: [] };

  it('a seleção feita ANTES de analisar vale: o token é lido no início da análise', async () => {
    let token = 1;
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA));
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: 'cliente-a',
      tokenDaSelecao: () => token, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    token = 2; // o vendedor trocou de cliente ANTES de analisar
    rerender(<UnifiedAIAssistant {...base} customerUserId="cliente-b" />);
    await analisar();
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
  });

  it('aceitar uma SUGESTÃO depois da troca de cliente também descarta', async () => {
    let token = 1;
    invokeMock.mockResolvedValue({
      products: [], services: [], message: 'ok',
      suggestions: [{ type: 'product', product_id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', quantity: 3, quantidade_inferida: false, reason: 'habitual' }],
    });
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: null,
      tokenDaSelecao: () => token, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    token = 2;
    rerender(<UnifiedAIAssistant {...base} />);
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /^Adicionar$/ })); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
    expect(screen.getAllByText(/O cliente mudou/).length).toBeGreaterThan(0);
  });

  it('com o "Selecionar" da IA ainda resolvendo, o Adicionar ESPERA (não descarta) e entrega depois', async () => {
    let token = 1;
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA),
      customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: 'cliente-a' },
    });
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const selecao = adiada<number>();
    const onCustomerIdentified = vi.fn(() => { token = 2; return selecao.promessa; });
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, onCustomerIdentified, hasCustomerSelected: false,
      tokenDaSelecao: () => token, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Selecionar/ })); });
    rerender(<UnifiedAIAssistant {...base} hasCustomerSelected customerUserId="cliente-a" />);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
    await act(async () => { selecao.resolver(2); await selecao.promessa; });
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
  });
});

describe('#4413 Codex r1 do PR 2', () => {
  const RESULTADO_ADD = { itens: [{ tipo: 'produto' as const, descricao: 'X', desfecho: 'adicionado' as const, quantidade: 1, quantidadeInferida: false }], tintas: [] };

  it('o par da outra conta chega DEPOIS da edição: a linha espera o catálogo e depois pede a conta', async () => {
    const oben: Product = { id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', valor_unitario: 90, estoque: 2, account: 'oben' };
    const colacor: Product = { id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', valor_unitario: 95, estoque: 50, account: 'colacor' };
    invokeMock.mockResolvedValue({
      products: [{ product_id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', quantity: 2, quantidade_inferida: false, account: 'oben' }],
      services: [], suggestions: [], message: 'ok',
    });
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: [oben], userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: 'c',
      tokenDaSelecao: () => 1, catalogosCompletos: false, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de THINNER/), { target: { value: '10' } });
    // A Colacor ainda carregando: sem o par à vista, a ausência não é prova — a linha espera.
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Aguarde o catálogo das duas contas/);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
    rerender(<UnifiedAIAssistant {...base} products={[oben, colacor]} catalogosCompletos />);
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Confira a conta/);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
  });

  it('"Selecionar" de A pendente e uma análise NOVA começa: o token de A não autoriza a análise nova', async () => {
    let token = 1;
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const selecao = adiada<number>();
    // A busca do Omie de A ainda não carimbou o token quando a análise nova começa.
    const onCustomerIdentified = vi.fn(() => selecao.promessa);
    invokeMock.mockResolvedValueOnce({
      ...structuredClone(RESPOSTA),
      customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: 'cliente-a' },
    });
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified, onCustomerIdentified, hasCustomerSelected: false,
      tokenDaSelecao: () => token, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Selecionar/ })); });
    invokeMock.mockResolvedValueOnce({
      products: [{ product_id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', quantity: 3, quantidade_inferida: false, account: 'oben' }],
      services: [], suggestions: [], message: 'ok',
    });
    await analisar('disco para o cliente B');
    token = 2;
    await act(async () => { selecao.resolver(2); await selecao.promessa; });
    rerender(<UnifiedAIAssistant {...base} hasCustomerSelected customerUserId="cliente-a" />);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
  });
});

describe('#4413 Codex r2 do PR 2 — a conta com um catálogo ainda carregando ou em erro', () => {
  const RESULTADO_ADD = { itens: [{ tipo: 'produto' as const, descricao: 'X', desfecho: 'adicionado' as const, quantidade: 10, quantidadeInferida: false }], tintas: [] };
  const oben: Product = { id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', valor_unitario: 90, estoque: 2, account: 'oben' };
  const colacor: Product = { id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', valor_unitario: 95, estoque: 50, account: 'colacor' };
  const RESPOSTA_TH = {
    products: [{ product_id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', quantity: 2, quantidade_inferida: false, account: 'oben' }],
    services: [], suggestions: [], message: 'ok',
  };

  it('a Colacor em erro: a quantidade editada NÃO vai ao carrinho na conta antiga', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA_TH));
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    render(<UnifiedAIAssistant products={[oben]} userTools={[]} onItemsIdentified={onItemsIdentified}
      hasCustomerSelected customerUserId="c" tokenDaSelecao={() => 1} catalogosCompletos={false}
      precoNascimentoPorId={() => 100} aoSensor={vi.fn()} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de THINNER/), { target: { value: '10' } });
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Aguarde o catálogo das duas contas/);
  });

  it('a Colacor chega sem mudar o catálogo da tela (sem par): a espera sai pelo estado dos catálogos', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA_TH));
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: [oben], userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: 'c',
      tokenDaSelecao: () => 1, catalogosCompletos: false, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de THINNER/), { target: { value: '10' } });
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Aguarde o catálogo/);
    rerender(<UnifiedAIAssistant {...base} catalogosCompletos />); // MESMO array de produtos
    expect(screen.queryByTestId('bloqueio-item-ia')).toBeNull();
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
  });

  it('controle: as duas contas carregadas e SEM par, a edição passa', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA_TH));
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    render(<UnifiedAIAssistant products={[oben]} userTools={[]} onItemsIdentified={onItemsIdentified}
      hasCustomerSelected customerUserId="c" tokenDaSelecao={() => 1} catalogosCompletos
      precoNascimentoPorId={() => 100} aoSensor={vi.fn()} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de THINNER/), { target: { value: '10' } });
    expect(screen.queryByTestId('bloqueio-item-ia')).toBeNull();
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).toHaveBeenCalledTimes(1);
  });

  it('trocar o SKU com a Colacor carregando não libera: quando ela chega, a conta é perguntada', async () => {
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA_TH),
      products: [{ ...RESPOSTA_TH.products[0], product_id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte' }],
    });
    const disco: Product = { id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', valor_unitario: 10, estoque: 5, account: 'oben' };
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: [disco, oben], userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: 'c',
      tokenDaSelecao: () => 1, catalogosCompletos: false, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de Disco de Corte/), { target: { value: '10' } });
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Aguarde o catálogo/);
    fireEvent.click(screen.getByRole('button', { name: /Trocar produto/ }));
    fireEvent.change(screen.getByLabelText(/Buscar produto no catálogo/), { target: { value: 'thinner' } });
    fireEvent.click(screen.getByRole('button', { name: /Escolher THINNER DR\.4403LT/ }));
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Aguarde o catálogo/);
    rerender(<UnifiedAIAssistant {...base} products={[disco, oben, colacor]} catalogosCompletos />);
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Confira a conta/);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
  });
});

describe('#4413 Codex r3 do PR 2', () => {
  const RESULTADO_ADD = { itens: [{ tipo: 'produto' as const, descricao: 'X', desfecho: 'adicionado' as const, quantidade: 10, quantidadeInferida: false }], tintas: [] };
  const oben: Product = { id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', valor_unitario: 90, estoque: 2, account: 'oben' };
  const colacor: Product = { id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', valor_unitario: 95, estoque: 50, account: 'colacor' };

  it('quantidade editada ANTES de escolher o SKU, com a Colacor carregando: a escolha espera e depois pergunta a conta', async () => {
    invokeMock.mockResolvedValue({
      products: [], services: [], message: 'ok',
      suggestions: [{ type: 'product', codigo: 'DR4403', descricao: 'thinner 4403', quantity: 2, quantidade_inferida: false, reason: 'SKU não identificado' }],
    });
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: [oben], userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: 'c',
      tokenDaSelecao: () => 1, catalogosCompletos: false, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar('thinner');
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Escolher produto para/ })); });
    fireEvent.change(screen.getByLabelText(/Quantidade de/), { target: { value: '10' } });
    fireEvent.change(screen.getByLabelText(/Buscar produto no catálogo/), { target: { value: 'thinner' } });
    fireEvent.click(screen.getByRole('button', { name: /Escolher THINNER DR\.4403LT/ }));
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Aguarde o catálogo/);
    rerender(<UnifiedAIAssistant {...base} products={[oben, colacor]} catalogosCompletos />);
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Confira a conta/);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
  });

  it('revisar uma sugestão não some com o irmão de mesmo motivo que está FORA do catálogo carregado', async () => {
    invokeMock.mockResolvedValue({
      products: [], services: [], message: 'ok',
      suggestions: [
        { type: 'product', product_id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', quantity: 2, quantidade_inferida: false, reason: 'r' },
        { type: 'product', product_id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', quantity: 5, quantidade_inferida: false, reason: 'r' },
      ],
    });
    render(<UnifiedAIAssistant products={[oben]} userTools={[]} onItemsIdentified={vi.fn(() => RESULTADO_ADD)}
      hasCustomerSelected customerUserId="c" tokenDaSelecao={() => 1} catalogosCompletos={false}
      precoNascimentoPorId={() => 100} aoSensor={vi.fn()} />);
    await analisar('thinner');
    expect(screen.getByRole('button', { name: /Escolher produto para Thinner DR 4403LT/ })).toBeTruthy();
    // Revisar a da Oben (no catálogo): a da Colacor não vira candidato (fora do catálogo) e FICA nas sugestões.
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Revisar THINNER DR\.4403LT/ })); });
    expect(screen.getByRole('button', { name: /Escolher produto para Thinner DR 4403LT/ })).toBeTruthy();
  });
});

describe('#4413 Codex r4 do PR 2', () => {
  const RESULTADO_ADD = { itens: [{ tipo: 'produto' as const, descricao: 'X', desfecho: 'adicionado' as const, quantidade: 10, quantidadeInferida: false }], tintas: [] };
  const oben: Product = { id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', valor_unitario: 90, estoque: 2, account: 'oben' };
  const colacor: Product = { id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', valor_unitario: 95, estoque: 50, account: 'colacor' };
  const disco: Product = { id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', valor_unitario: 10, estoque: 5, account: 'oben' };

  it('o vendedor trocou de cliente depois da análise: o "Selecionar" do cliente da análise não seleciona e descarta', async () => {
    let token = 1;
    invokeMock.mockResolvedValue({
      ...structuredClone(RESPOSTA),
      customer: { nome_fantasia: 'Cliente A', razao_social: 'Cliente A', cnpj_cpf: '', cidade: '', codigo_cliente: 1, confidence: 'high', user_id: 'cliente-a' },
    });
    const onCustomerIdentified = vi.fn(() => 3);
    const base: UnifiedAIAssistantProps = {
      products: catalogo, userTools: [], onItemsIdentified: vi.fn(() => RESULTADO_ADD), onCustomerIdentified,
      hasCustomerSelected: false, tokenDaSelecao: () => token, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar();
    token = 2; // B selecionado à mão, fora da carteira: `revelar_cliente` ainda aguarda (nada na tela mudou)
    rerender(<UnifiedAIAssistant {...base} />);
    await act(async () => { fireEvent.click(screen.getByRole('button', { name: /Selecionar/ })); });
    expect(onCustomerIdentified).not.toHaveBeenCalled();
    expect(screen.getAllByText(/O cliente mudou/).length).toBeGreaterThan(0);
  });

  it('trocar o SKU esperando o catálogo não confirma: o par que chega numa 2ª atualização ainda é perguntado', async () => {
    invokeMock.mockResolvedValue({
      products: [{ product_id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', quantity: 2, quantidade_inferida: false, account: 'oben' }],
      services: [], suggestions: [], message: 'ok',
    });
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: [disco, oben], userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: 'c',
      tokenDaSelecao: () => 1, catalogosCompletos: false, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de Disco de Corte/), { target: { value: '10' } });
    fireEvent.click(screen.getByRole('button', { name: /Trocar produto/ }));
    fireEvent.change(screen.getByLabelText(/Buscar produto no catálogo/), { target: { value: 'thinner' } });
    fireEvent.click(screen.getByRole('button', { name: /Escolher THINNER DR\.4403LT/ }));
    // 1ª carga completa SEM o par: a espera sai.
    rerender(<UnifiedAIAssistant {...base} products={[disco, oben]} catalogosCompletos />);
    expect(screen.queryByTestId('bloqueio-item-ia')).toBeNull();
    // A atualização seguinte publica o par: a conta é perguntada.
    rerender(<UnifiedAIAssistant {...base} products={[disco, oben, colacor]} catalogosCompletos />);
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Confira a conta/);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
  });

  it('com o preço carregando, os botões de conta não aceitam a escolha', async () => {
    invokeMock.mockResolvedValue({
      products: [{ product_id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', quantity: 2, quantidade_inferida: false, account: 'oben' }],
      services: [], suggestions: [], message: 'ok',
    });
    render(<UnifiedAIAssistant products={[oben, colacor]} userTools={[]} onItemsIdentified={vi.fn(() => RESULTADO_ADD)}
      hasCustomerSelected customerUserId="c" tokenDaSelecao={() => 1} catalogosCompletos precoLoading
      precoNascimentoPorId={() => 100} aoSensor={vi.fn()} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de THINNER/), { target: { value: '10' } });
    const botao = screen.getByRole('button', { name: /Usar a conta Colacor/ }) as HTMLButtonElement;
    expect(botao.disabled).toBe(true);
  });
});

describe('#4413 Codex r5 do PR 2 — a escolha da conta vale para os preços vistos', () => {
  const RESULTADO_ADD = { itens: [{ tipo: 'produto' as const, descricao: 'X', desfecho: 'adicionado' as const, quantidade: 10, quantidadeInferida: false }], tintas: [] };
  const oben: Product = { id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', valor_unitario: 90, estoque: 2, account: 'oben' };
  const colacor: Product = { id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', valor_unitario: 95, estoque: 50, account: 'colacor' };
  const RESPOSTA_TH = {
    products: [{ product_id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', quantity: 2, quantidade_inferida: false, account: 'oben' }],
    services: [], suggestions: [], message: 'ok',
  };

  it('os preços mudam depois da escolha (o cliente foi selecionado): a conta volta a ser perguntada', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA_TH));
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const a100 = () => 100;
    const base: UnifiedAIAssistantProps = {
      products: [oben, colacor], userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: 'c',
      tokenDaSelecao: () => 1, catalogosCompletos: true, precoNascimentoPorId: a100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de THINNER/), { target: { value: '10' } });
    fireEvent.click(screen.getByRole('button', { name: /Usar a conta Colacor/ }));
    expect(screen.queryByTestId('bloqueio-item-ia')).toBeNull();
    // Mesmos preços (outra função, mesmos valores): a escolha continua valendo.
    rerender(<UnifiedAIAssistant {...base} precoNascimentoPorId={() => 100} />);
    expect(screen.queryByTestId('bloqueio-item-ia')).toBeNull();
    rerender(<UnifiedAIAssistant {...base} precoNascimentoPorId={(id) => (id === 'th-colacor' ? 150 : 50)} />);
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Confira a conta/);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
  });

  it('"Trocar produto" pela busca com o preço carregando não confirma a conta', async () => {
    invokeMock.mockResolvedValue(structuredClone(RESPOSTA_TH));
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    render(<UnifiedAIAssistant products={[oben, colacor]} userTools={[]} onItemsIdentified={onItemsIdentified}
      hasCustomerSelected customerUserId="c" tokenDaSelecao={() => 1} catalogosCompletos precoLoading
      precoNascimentoPorId={() => 100} aoSensor={vi.fn()} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de THINNER/), { target: { value: '10' } });
    fireEvent.click(screen.getByRole('button', { name: /Trocar produto/ }));
    fireEvent.change(screen.getByLabelText(/Buscar produto no catálogo/), { target: { value: 'thinner' } });
    fireEvent.click(screen.getByRole('button', { name: /Escolher Thinner DR 4403LT/ }));
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Confira a conta/);
  });
});

describe('#4413 Codex r6 do PR 2', () => {
  it('trocar para um SKU ainda sem par não confirma: o par que chega antes do Adicionar é perguntado', async () => {
    const RESULTADO_ADD = { itens: [{ tipo: 'produto' as const, descricao: 'X', desfecho: 'adicionado' as const, quantidade: 10, quantidadeInferida: false }], tintas: [] };
    const oben: Product = { id: 'th-oben', codigo: 'DR.4403LT', descricao: 'THINNER DR.4403LT', valor_unitario: 90, estoque: 2, account: 'oben' };
    const colacor: Product = { id: 'th-colacor', codigo: 'DR4403LT', descricao: 'Thinner DR 4403LT', valor_unitario: 95, estoque: 50, account: 'colacor' };
    const disco: Product = { id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', valor_unitario: 10, estoque: 5, account: 'oben' };
    invokeMock.mockResolvedValue({
      products: [{ product_id: 'dx', codigo: 'DX10', descricao: 'Disco de Corte', quantity: 2, quantidade_inferida: false, account: 'oben' }],
      services: [], suggestions: [], message: 'ok',
    });
    const onItemsIdentified = vi.fn(() => RESULTADO_ADD);
    const base: UnifiedAIAssistantProps = {
      products: [disco, oben], userTools: [], onItemsIdentified, hasCustomerSelected: true, customerUserId: 'c',
      tokenDaSelecao: () => 1, catalogosCompletos: true, precoNascimentoPorId: () => 100, aoSensor: vi.fn(),
    };
    const { rerender } = render(<UnifiedAIAssistant {...base} />);
    await analisar('thinner');
    fireEvent.change(screen.getByLabelText(/Quantidade de Disco de Corte/), { target: { value: '10' } });
    fireEvent.click(screen.getByRole('button', { name: /Trocar produto/ }));
    fireEvent.change(screen.getByLabelText(/Buscar produto no catálogo/), { target: { value: 'thinner' } });
    fireEvent.click(screen.getByRole('button', { name: /Escolher THINNER DR\.4403LT/ }));
    expect(screen.queryByTestId('bloqueio-item-ia')).toBeNull(); // sem par agora
    rerender(<UnifiedAIAssistant {...base} products={[disco, oben, colacor]} />);
    expect(screen.getByTestId('bloqueio-item-ia').textContent).toMatch(/Confira a conta/);
    await act(async () => { fireEvent.click(screen.getByText(/Adicionar 1 item\(ns\) ao Pedido/)); });
    expect(onItemsIdentified).not.toHaveBeenCalled();
  });
});

