import { describe, it, expect, vi } from 'vitest';
import { render, screen, renderHook } from '@testing-library/react';

const auth: { isMaster?: boolean; isEmployee?: boolean; isStaff?: boolean } = {};
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));

import { AvisoSoMaster } from '../AvisoSoMaster';
import { MOTIVO_SO_MASTER, usePodeEscreverCompras } from '../escrita-compras';

describe('usePodeEscreverCompras — escrita em compras é só do master', () => {
  it('master escreve', () => {
    Object.assign(auth, { isMaster: true, isEmployee: false, isStaff: true });
    expect(renderHook(() => usePodeEscreverCompras()).result.current).toBe(true);
  });
  it('funcionário (staff, não master) NÃO escreve', () => {
    Object.assign(auth, { isMaster: false, isEmployee: true, isStaff: true });
    expect(renderHook(() => usePodeEscreverCompras()).result.current).toBe(false);
  });
  it('role ilegível/carregando (isMaster ausente) NÃO escreve — fail-closed', () => {
    Object.assign(auth, { isMaster: undefined, isEmployee: undefined, isStaff: undefined });
    expect(renderHook(() => usePodeEscreverCompras()).result.current).toBe(false);
  });
});

describe('AvisoSoMaster', () => {
  it('mostra a frase curta, visível (não em title)', () => {
    render(<AvisoSoMaster />);
    expect(MOTIVO_SO_MASTER).toBe('Só o master aprova e dispara compras');
    expect(screen.getByTestId('aviso-so-master').textContent).toContain('Só o master aprova e dispara compras.');
  });
});
