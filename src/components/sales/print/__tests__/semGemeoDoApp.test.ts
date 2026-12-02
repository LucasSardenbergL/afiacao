import { describe, expect, it } from 'vitest';
import { semLinhaDoAppComGemeo } from '../semGemeoDoApp';

describe('semLinhaDoAppComGemeo — o PV sai uma vez na folha (leva 11)', () => {
  it('tira a linha do app quando a gêmea importada está entre as linhas', () => {
    const linhas = [
      { id: 'app-101', gemeo_importado_id: 'imp-101' },
      { id: 'imp-101', gemeo_importado_id: null },
      { id: 'app-103', gemeo_importado_id: null },
    ];
    expect(semLinhaDoAppComGemeo(linhas).map((l) => l.id)).toEqual(['imp-101', 'app-103']);
  });

  it('mantém a linha do app quando a gêmea não está no recorte (apagada/cancelada/outro dia)', () => {
    const linhas = [{ id: 'app-102', gemeo_importado_id: 'imp-102' }];
    expect(semLinhaDoAppComGemeo(linhas).map((l) => l.id)).toEqual(['app-102']);
  });

  it('ausente (undefined) não esconde nada', () => {
    const linhas = [{ id: 'x' }, { id: 'y', gemeo_importado_id: undefined }];
    expect(semLinhaDoAppComGemeo(linhas)).toHaveLength(2);
  });
});
