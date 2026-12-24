import { describe, expect, it } from 'vitest';
import { resumoDoMotor } from '../resumo-motor';

describe('resumoDoMotor — o que a última execução do motor de rota fez', () => {
  it('ninguém no piloto (o estado de hoje em produção)', () => {
    expect(resumoDoMotor({ motivo: 'ninguem_no_piloto', data_rota: '2026-12-25', fila_rota: 54, por_decisao: {}, parou_por: null }))
      .toEqual({ texto: 'rota 25/12 · nenhum cliente liberado no piloto (54 na fila)', atencao: false });
  });

  it('conta cada desfecho em português, na ordem do que mais importa', () => {
    expect(resumoDoMotor({ motivo: 'ok', data_rota: '2026-12-22', fila_rota: 9, por_decisao: { pulado: 4, enviado: 3, travado: 2 }, parou_por: null }))
      .toEqual({ texto: 'rota 22/12 · 3 enviadas · 2 travadas · 4 puladas', atencao: false });
  });

  it.each([
    [{ incerto: 1 }, null, '1 sem confirmação'],
    [{ enviado_sem_orcamento: 1 }, null, '1 enviada sem orçamento'],
    [{ falhou: 3 }, 'envio_falhou', 'parou antes do fim (envio_falhou)'],
  ])('%j / parou_por %s ⇒ pede atenção', (por_decisao, parou_por, trecho) => {
    const r = resumoDoMotor({ motivo: 'ok', data_rota: '2026-12-22', fila_rota: 9, por_decisao, parou_por });
    expect(r?.texto).toContain(trecho);
    expect(r?.atencao).toBe(true);
  });

  it('decisão que a tela não conhece aparece com o código, nunca some', () => {
    expect(resumoDoMotor({ motivo: 'ok', data_rota: null, por_decisao: { nova: 2 }, parou_por: null })?.texto).toContain('2 nova');
  });

  it('sem rota ⇒ diz isso; detalhe ilegível ⇒ null, nunca "nada enviado"', () => {
    expect(resumoDoMotor({ motivo: 'sem_rota_amanha', data_rota: null, por_decisao: {}, parou_por: null })?.texto).toBe('sem rota no dia seguinte');
    for (const d of [null, 'x', [], {}, { motivo: 'ok' }]) expect(resumoDoMotor(d)).toBeNull();
  });
});
