import { describe, it, expect } from 'vitest';
import { contarPorConta, montarInterrompidas, rotuloEstava, tinhaPecaNoVolume, type LinhaInterrompida } from '../interrompidas';

const linha = (id: string, account: 'oben' | 'colacor' = 'oben'): LinhaInterrompida => ({
  id, account, numero_pedido: id, omie_codigo_pedido: 1, cliente_nome: null, operador_id: null, operador_nome: null,
});

describe('montarInterrompidas', () => {
  it('usa o evento MAIS RECENTE da tarefa (quando + estava) e ordena do mais recente', () => {
    const r = montarInterrompidas(
      [linha('a'), linha('b')],
      [
        { tarefa_id: 'a', criado_em: '2026-12-14T10:00:00Z', de_status: 'aguardando' },
        { tarefa_id: 'a', criado_em: '2026-12-14T12:00:00Z', de_status: 'em_separacao' },
        { tarefa_id: 'b', criado_em: '2026-12-14T11:00:00Z', de_status: 'aguardando' },
      ],
    );
    expect(r.map((t) => [t.id, t.interrompida_em, t.estava])).toEqual([
      ['a', '2026-12-14T12:00:00Z', 'em_separacao'],
      ['b', '2026-12-14T11:00:00Z', 'aguardando'],
    ]);
  });

  it('sem evento: quando/estava = null (nunca inventa data) e vai para o fim', () => {
    const r = montarInterrompidas([linha('z'), linha('a')], [{ tarefa_id: 'z', criado_em: '2026-12-14T09:00:00Z', de_status: null }]);
    expect(r.map((t) => t.id)).toEqual(['z', 'a']);
    expect(r[1].interrompida_em).toBeNull();
    expect(r[1].estava).toBeNull();
    expect(rotuloEstava(r[1].estava)).toBe('—');
  });
});

describe('contarPorConta / tinhaPecaNoVolume', () => {
  it('conta as duas contas, mesmo vazias', () => {
    expect(contarPorConta([])).toEqual({ oben: 0, colacor: 0 });
    expect(contarPorConta([linha('a'), linha('b', 'colacor'), linha('c')])).toEqual({ oben: 2, colacor: 1 });
  });

  it('só "em_separacao" sinaliza peça no volume', () => {
    expect(tinhaPecaNoVolume({ estava: 'em_separacao' })).toBe(true);
    expect(tinhaPecaNoVolume({ estava: 'aguardando' })).toBe(false);
    expect(tinhaPecaNoVolume({ estava: null })).toBe(false);
  });
});
