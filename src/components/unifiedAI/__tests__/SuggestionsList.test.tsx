import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { SuggestionsList } from '../SuggestionsList';
import { type AISuggestion, type Product } from '../types';
import { fmt } from '../helpers';

// O `fmt` (toLocaleString pt-BR) põe um espaço NÃO-SEPARÁVEL depois de "R$", e o getByText compara com o
// texto NORMALIZADO (espaços em sequência, NBSP incluso, viram 1 espaço). Comparar com o `fmt` cru nunca
// casa — e aí todo `queryByText(...).toBeNull()` passaria por CEGUEIRA. Normaliza do mesmo jeito.
const txt = (v: number) => `${fmt(v)}/un`.replace(/\s+/g, ' ');

const catalog: Product[] = [
  { id: 'p1', codigo: 'C1', descricao: 'Disco', valor_unitario: 25, estoque: 5, account: 'oben' },
];

const suggestions: AISuggestion[] = [
  { type: 'product', product_id: 'p1', descricao: 'Disco', reason: 'Comprado com frequência', quantity: 1, account: 'oben' },
];

// Nascimento (getProductPrice) ≠ tabela (25): discrimina "preço que o carrinho grava" de "tabela".
const precoNascimentoPorId = (id: string): number | null => (id === 'p1' ? 18.5 : null);

describe('SuggestionsList', () => {
  it('mostra contagem, motivo e o item', () => {
    render(
      <SuggestionsList
        suggestions={suggestions}
        catalog={catalog}
        userTools={[]}
        hasCustomerSelected
        onAccept={() => {}}
        precoNascimentoPorId={precoNascimentoPorId}
      />,
    );
    expect(screen.getByText('Sugestões (1)')).toBeTruthy();
    expect(screen.getByText('💡 Comprado com frequência')).toBeTruthy();
    // Todo produto lido pela IA passa por aqui (#4413 PR 3), inclusive o certo: a lista pede conferência,
    // não diz que a busca falhou.
    expect(screen.getByText(/Confira produto e quantidade antes de adicionar/)).toBeTruthy();
    expect(screen.queryByText(/Não encontrei correspondência exata/)).toBeNull();
    expect(screen.getByText('Disco')).toBeTruthy();
  });

  it('esconde o botão Adicionar quando não há cliente selecionado', () => {
    render(
      <SuggestionsList
        suggestions={suggestions}
        catalog={catalog}
        userTools={[]}
        hasCustomerSelected={false}
        onAccept={() => {}}
        precoNascimentoPorId={precoNascimentoPorId}
      />,
    );
    expect(screen.queryByRole('button', { name: /Adicionar/ })).toBeNull();
  });

  it('dispara onAccept com a sugestão quando há cliente', () => {
    const onAccept = vi.fn();
    render(
      <SuggestionsList
        suggestions={suggestions}
        catalog={catalog}
        userTools={[]}
        hasCustomerSelected
        onAccept={onAccept}
        precoNascimentoPorId={precoNascimentoPorId}
      />,
    );
    fireEvent.click(screen.getByRole('button', { name: /Adicionar/ }));
    expect(onAccept).toHaveBeenCalledWith(suggestions[0]);
  });

  it('exibe o preço de NASCIMENTO — não a tabela nem um unit_price da edge velha nem o selo "Preço cliente"', () => {
    const daEdgeVelha = [{ ...suggestions[0], unit_price: 999 }] as unknown as AISuggestion[];
    render(
      <SuggestionsList
        suggestions={daEdgeVelha}
        catalog={catalog}
        userTools={[]}
        hasCustomerSelected
        onAccept={() => {}}
        precoNascimentoPorId={precoNascimentoPorId}
      />,
    );
    expect(screen.getByText(txt(18.5))).toBeTruthy();
    expect(screen.queryByText(txt(25))).toBeNull();
    expect(screen.queryByText(txt(999))).toBeNull();
    expect(screen.queryByText('Preço cliente')).toBeNull();
  });

  it('preço de partida não firme: Adicionar BLOQUEADO e sem número (mesmo gate do ADD da lista)', () => {
    const onAccept = vi.fn();
    render(
      <SuggestionsList
        suggestions={suggestions}
        catalog={catalog}
        userTools={[]}
        hasCustomerSelected
        onAccept={onAccept}
        precoNascimentoPorId={precoNascimentoPorId}
        precoLoading
      />,
    );
    const btn = screen.getByRole('button', { name: /Adicionar/ }) as HTMLButtonElement;
    expect(btn.disabled).toBe(true);
    fireEvent.click(btn);
    expect(onAccept).not.toHaveBeenCalled();
    expect(screen.queryByText(/\/un/)).toBeNull();
  });
});

describe('Revisão do Codex na Frente 3 — o cartão diz o que entra', () => {
  it('o selo da conta é o do PRODUTO (Colacor), mesmo com a sugestão sem `account`', () => {
    const colacor: Product[] = [{ id: 'p2', codigo: 'C2', descricao: 'Lixa', valor_unitario: 3, estoque: 5, account: 'colacor' }];
    render(
      <SuggestionsList
        suggestions={[{ type: 'product', product_id: 'p2', descricao: 'Lixa', reason: 'r', quantity: 1 }]}
        catalog={colacor}
        userTools={[]}
        hasCustomerSelected
        onAccept={() => {}}
        precoNascimentoPorId={() => 3}
      />,
    );
    expect(screen.getByText('Colacor')).toBeTruthy();
    expect(screen.queryByText('Oben')).toBeNull();
  });

  it('a sugestão de SERVIÇO mostra a quantidade antes do aceite', () => {
    render(
      <SuggestionsList
        suggestions={[{ type: 'service', descricao: 'Afiar', reason: 'r', quantity: 5, quantidade_inferida: false, userToolId: 't1', omie_codigo_servico: 1, servico_descricao: 'Afiação' }]}
        catalog={catalog}
        userTools={[]}
        hasCustomerSelected
        onAccept={() => {}}
        precoNascimentoPorId={precoNascimentoPorId}
      />,
    );
    expect(screen.getByText('Qtd 5')).toBeTruthy();
  });
});
