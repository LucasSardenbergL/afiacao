// Revisão do Codex, r3: com a conta a confirmar, a empresa ATUAL também é uma opção.
import { describe, it, expect } from 'vitest';
import { render, screen } from '@testing-library/react';
import { TrocarProdutoIA } from '../TrocarProdutoIA';
import type { Product } from '../types';

const oben = { id: 'o', codigo: 'PRD1', descricao: 'Thinner 4403 LT', valor_unitario: 12, estoque: 10, account: 'oben' } as Product;
const colacor = { ...oben, id: 'c', estoque: 0, account: 'colacor' } as Product;

describe('TrocarProdutoIA — confirmar a conta', () => {
  it('incluirAtual: as duas empresas são escolhíveis', () => {
    render(<TrocarProdutoIA atualId="o" candidatos={['o', 'c']} catalog={[oben, colacor]} onEscolher={() => {}} precoNascimentoPorId={() => 10} incluirAtual />);
    expect(screen.getAllByRole('button', { name: /Escolher/ })).toHaveLength(2);
  });

  it('controle: sem incluirAtual, a atual não aparece', () => {
    render(<TrocarProdutoIA atualId="o" candidatos={['o', 'c']} catalog={[oben, colacor]} onEscolher={() => {}} precoNascimentoPorId={() => 10} />);
    expect(screen.getAllByRole('button', { name: /Escolher/ })).toHaveLength(1);
  });
});
