// Celular (2026-12-26): sem altura máxima, a janela "envio bloqueado por crédito" passava da tela
// (909px em 837px) e não rolava — título e botões das pontas ficavam inalcançáveis.
// O resumo pós-envio (outro módulo) tem o mesmo teste em OrderSuccessDialog.pendencia.test.tsx.
import { describe, it, expect, vi } from 'vitest';
import { render, screen } from '@testing-library/react';

vi.mock('@/hooks/useDisplayAccess', () => ({
  useDisplayAccess: () => ({ displayIsMaster: true, displayIsGestorComercial: false }),
}));
vi.mock('@/hooks/useExcecaoCredito', () => ({
  useBloqueioCreditoLog: () => ({ data: null, isPending: false }),
  useExcecaoCreditoVigente: () => ({ data: null }),
  useAprovadoresCredito: () => ({ data: [] }),
  useAprovarExcecaoCredito: () => ({ aprovar: vi.fn(), salvando: false }),
  excecaoAindaVale: () => false,
  paresDoDetalheLog: () => [],
}));
vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));

import { AtpBackorderDialog } from '../AtpBackorderDialog';
import { ExcecaoCreditoDialog } from '../ExcecaoCreditoDialog';

const janelas = {
  'exceção de crédito': (
    <ExcecaoCreditoDialog open onOpenChange={vi.fn()} salesOrderId="so1"
      bloqueio={{ account: 'oben', omieCodigoCliente: 1, nomeCliente: 'Cliente', vencido: 10, titulos: 1 }} />
  ),
  'sem estoque': (
    <AtpBackorderDialog bloqueio={{ tipo: 'verificacao_indisponivel', salesOrderId: 'so1', recusas: [] } as never}
      descricaoPorSku={new Map()} enviando={false} onAutorizar={vi.fn()} onTentarNovamente={vi.fn()} onFechar={vi.fn()} />
  ),
};

describe('janelas do pedido cabem na tela do celular e rolam', () => {
  it.each(Object.entries(janelas))('%s', (_nome, janela) => {
    render(janela);
    const c = screen.getByRole('dialog').classList;
    expect(c.contains('max-h-[90dvh]')).toBe(true);
    expect(c.contains('overflow-y-auto')).toBe(true);
  });
});

describe('alvo de 44px não invade o texto vizinho', () => {
  it('o X da janela sobe para o canto no toque (antes cobria a descrição)', () => {
    render(janelas['sem estoque']);
    const c = screen.getByRole('button', { name: 'Close' }).classList;
    expect(c.contains('[@media(pointer:coarse)]:right-1')).toBe(true);
    expect(c.contains('[@media(pointer:coarse)]:top-1')).toBe(true);
  });
});
