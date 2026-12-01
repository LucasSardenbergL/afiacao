import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { formatPrecoTabela, formatPrecoOuAusente } from '@/lib/format';

// Prod 2026-12-01: 675 SKUs ativos com `omie_products.valor_unitario = 0` (o sync grava `|| 0`), e o
// catálogo de vendas + 3 telas de tintométrico exibiam "R$ 0.00" como preço de tabela.
const norm = (s: string) => s.replace(/\s+/g, ' ');

describe('formatPrecoTabela — 0 de TABELA é ausência', () => {
  it.each([
    ['0 (tabela Omie zerada)', 0],
    ['negativo', -5],
    ['NaN', Number.NaN],
    ['Infinity', Number.POSITIVE_INFINITY],
    ['null', null],
    ['undefined', undefined],
  ])('%s → "Sob consulta"', (_r, v) => {
    expect(formatPrecoTabela(v as number | null | undefined)).toBe('Sob consulta');
  });

  it('preço positivo é formatado em BRL pt-BR (controle)', () => {
    expect(norm(formatPrecoTabela(12.5))).toBe('R$ 12,50');
    expect(norm(formatPrecoTabela(0.01))).toBe('R$ 0,01');
  });

  it('régua OPOSTA à do item de pedido: lá o 0 informado é fato (bonificação)', () => {
    expect(norm(formatPrecoOuAusente(0))).toBe('R$ 0,00');
    expect(formatPrecoTabela(0)).toBe('Sob consulta');
  });
});

describe('telas que exibem a tabela Omie usam formatPrecoTabela', () => {
  it.each([
    'src/pages/SalesProducts.tsx',
    'src/pages/TintMapping.tsx',
    'src/pages/TintCorantes.tsx',
    'src/components/tint/OmieBaseCombobox.tsx',
  ])('%s não formata valor_unitario cru', (arquivo) => {
    const fonte = readFileSync(resolve(process.cwd(), arquivo), 'utf8');
    expect(fonte).not.toMatch(/valor_unitario\.toFixed/);
    expect(fonte).toMatch(/formatPrecoTabela\(/);
  });
});
