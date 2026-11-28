import { describe, expect, it } from 'vitest';
import { lerCmvGerencial } from '@/lib/financeiro/cmv-gerencial';

const base = { versao: 'cmv-gerencial-v1', aplica: true, data_cmc: '2026-09-15' };

describe('lerCmvGerencial — ausente ≠ zero', () => {
  it('mês medido devolve valor, lucro bruto e cobertura', () => {
    const r = lerCmvGerencial({ ...base, valor: 184013.87, motivo: null, cobertura: 1, margem_itens: 0.4994 });
    expect(r).toMatchObject({ estado: 'valor', valor: 184013.87, margem: 0.4994, cobertura: 1 });
    expect(r.texto).toBe('Qtd faturada × CMC de 2026-09-15 — 100,0% da venda com CMC');
  });

  it('snapshot anterior à v1.19 (sem o campo) é "não calculado", nunca R$ 0', () => {
    expect(lerCmvGerencial(undefined)).toMatchObject({ estado: 'nao_calculado', valor: null });
    expect(lerCmvGerencial({ versao: 'outra', valor: 10 })).toMatchObject({ estado: 'nao_calculado', valor: null });
  });

  it('sem snapshot de CMC ⇒ indisponível com motivo', () => {
    expect(lerCmvGerencial({ ...base, valor: null, motivo: 'sem_snapshot_cmc', cobertura: 0 }))
      .toMatchObject({ estado: 'indisponivel', valor: null, texto: 'Sem snapshot de CMC do mês' });
  });

  it('cobertura insuficiente cita o percentual', () => {
    expect(lerCmvGerencial({ ...base, valor: null, motivo: 'cobertura_insuficiente', cobertura: 0.9254 }).texto)
      .toBe('Só 92,5% da venda com CMC (mínimo 95%)');
  });

  it('falha de leitura e venda sem preço ⇒ "—" com motivo', () => {
    expect(lerCmvGerencial({ ...base, valor: null, motivo: 'falha_leitura', erro: 'PGRST202' }))
      .toMatchObject({ estado: 'indisponivel', valor: null, texto: 'Leitura falhou no cálculo — recalcule a DRE' });
    expect(lerCmvGerencial({ ...base, valor: null, motivo: 'sem_venda_valorada' }).texto).toBe('Itens do mês sem preço de venda');
  });

  it('colacor_sc: não se aplica', () => {
    expect(lerCmvGerencial({ versao: 'cmv-gerencial-v1', aplica: false, valor: null, motivo: 'nao_se_aplica' }))
      .toMatchObject({ estado: 'nao_se_aplica', valor: null });
  });

  it('valor 0 medido é fato (não vira "—")', () => {
    expect(lerCmvGerencial({ ...base, valor: 0, motivo: null, cobertura: 1, margem_itens: 1 }))
      .toMatchObject({ estado: 'valor', valor: 0 });
  });
});
