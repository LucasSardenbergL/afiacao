import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import {
  embalagensInativasQueCompensam,
  textoAvisoEmbalagem,
  type PrecoEmbalagemDoRun,
} from '../embalagem-captura-helpers';

const qt = (o: Partial<PrecoEmbalagemDoRun> = {}): PrecoEmbalagemDoRun => ({
  grupo_id: 'g06', sku_codigo_omie: '1', sku_portal: 'WP06.3900QT', fator_para_base: 1, preco: 100, ativo_no_omie: true, ...o,
});
const gl = (o: Partial<PrecoEmbalagemDoRun> = {}): PrecoEmbalagemDoRun => ({
  grupo_id: 'g06', sku_codigo_omie: '2', sku_portal: 'WP06.3900GL', fator_para_base: 4, preco: 380, ativo_no_omie: false, ...o,
});

describe('embalagem inativa que voltou a compensar', () => {
  it('avisa quando o galão reaparece mais barato que os 4 quartos', () => {
    expect(embalagensInativasQueCompensam([qt(), gl()])).toEqual([
      { sku_codigo_omie: '2', sku_portal: 'WP06.3900GL', preco: 380, comprada_hoje: 'WP06.3900QT', custo_equivalente: 400, economia: 20 },
    ]);
  });

  it.each([
    ['mais caro', [qt(), gl({ preco: 420 })]],
    ['empate', [qt(), gl({ preco: 400 })]],
    ['não apareceu no portal', [qt()]],
    ['quarto sem preço neste run', [gl()]],
    ['quarto com preço ausente', [qt({ preco: null }), gl()]],
    ['galão já ativo: o motor decide sozinho', [qt(), gl({ ativo_no_omie: true })]],
    ['status do galão desconhecido', [qt(), gl({ ativo_no_omie: null })]],
    ['status do quarto desconhecido', [qt({ ativo_no_omie: null }), gl()]],
    ['fator ausente', [qt(), gl({ fator_para_base: null })]],
    ['quarto de outro grupo', [qt({ grupo_id: 'g07' }), gl()]],
  ])('não avisa: %s', (_caso, precos) => {
    expect(embalagensInativasQueCompensam(precos)).toEqual([]);
  });

  it('o texto traz preço, comparação e o que fazer', () => {
    const { titulo, mensagem } = textoAvisoEmbalagem(embalagensInativasQueCompensam([qt({ preco: 1000 }), gl({ preco: 3950.5 })]));
    expect(titulo).toBe('WP06.3900GL voltou a compensar no portal Sayerlack');
    expect(mensagem).toContain('WP06.3900GL: R$ 3.950,50. A mesma quantidade em WP06.3900QT sai por R$ 4.000,00 (economia de R$ 49,50).');
    expect(mensagem).toContain('reative o item no Omie');
  });

  it('a edge só avisa depois de gravar preço, e a falha do aviso não reprova a captura', () => {
    const edge = readFileSync(resolve(process.cwd(), 'supabase/functions/sayerlack-captura-precos/index.ts'), 'utf8');
    const bloco = edge.split('if (precosGravados > 0 && modo !== "sem_preco") {')[1]?.split('// Observabilidade de falha')[0] ?? '';
    expect(bloco).toContain('await avisarEmbalagemQueCompensa(');
    expect(bloco).toContain('aviso de embalagem falhou');
    expect(bloco).not.toContain('status: "falha"');
  });
});
