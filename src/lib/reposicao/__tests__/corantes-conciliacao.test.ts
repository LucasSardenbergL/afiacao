import { describe, it, expect } from 'vitest';
import {
  fmtLitros,
  paraAgregados,
  paraPares,
  porqueSemDesvio,
  textoAgregado,
  ultimoAgregado,
  ultimoParPorWp,
} from '../corantes-conciliacao';

/**
 * Borda do sensor contado × estimado (Fase 2, PR 4). Guards: vocabulário fechado; par MEDIDO sem desvio é falha de
 * leitura (nunca vira 0); par sem desvio mostra o porquê; corte do PostgREST não vira lista "completa".
 */
const par = (p: Record<string, unknown> = {}) => ({
  contagem_id: 'k2', contado_em: '2026-12-01T13:00:00+00:00', tint_corante_id: 'c1', wp_codigo: 'WP07',
  contagem_anterior_id: 'k1', contagem_anterior_em: '2026-11-17T13:00:00+00:00', estado: 'coerente', lado: null,
  motivos: [], desvio_ml: 0, tolerancia_ml: 100, retirada_implicita_ml: 550, dosado_ml: 550, lacuna_horas: 0, ...p,
});
const agregado = (p: Record<string, unknown> = {}) => ({
  contagem_id: 'k2', contado_em: '2026-12-01T13:00:00+00:00', veredito: 'passa', motivo: 'razao_na_faixa',
  wp_exige_conciliacao: 0, declarados_nao_medidos: [], wp_com_retirada: 6, razao: 0.98, ...p,
});

describe('paraPares', () => {
  it('lê numeric em texto e preserva null', () => {
    const [p] = paraPares([par({ desvio_ml: '-12.5', estado: 'coerente' })]);
    expect(p.desvioMl).toBe(-12.5);
    const [q] = paraPares([par({ estado: 'primeira_contagem', desvio_ml: null, tolerancia_ml: null, retirada_implicita_ml: null })]);
    expect(q.desvioMl).toBeNull();
  });

  it('estado fora do vocabulário LANÇA', () => {
    expect(() => paraPares([par({ estado: 'ok' })])).toThrow(/estado desconhecido \(ok\)/);
  });

  it('par medido sem desvio LANÇA (ausente nunca vira 0)', () => {
    expect(() => paraPares([par({ estado: 'coerente', desvio_ml: null })])).toThrow(/par coerente sem desvio/);
    expect(() =>
      paraPares([par({ estado: 'exige_conciliacao', lado: 'deriva_negativa', tolerancia_ml: null })]),
    ).toThrow(/par exige_conciliacao sem desvio/);
  });

  it('lado só com exige_conciliacao', () => {
    expect(() => paraPares([par({ estado: 'exige_conciliacao', lado: null, desvio_ml: 900 })])).toThrow(/lado incoerente/);
    expect(() => paraPares([par({ estado: 'coerente', lado: 'deriva_positiva' })])).toThrow(/lado incoerente/);
  });

  it('número lixo LANÇA', () => {
    expect(() => paraPares([par({ desvio_ml: 'abc' })])).toThrow(/desvio_ml não numérico/);
  });

});


describe('paraAgregados', () => {
  it('veredito e motivo fora do vocabulário LANÇAM', () => {
    expect(() => paraAgregados([agregado({ veredito: 'ok' })])).toThrow(/veredito desconhecido/);
    expect(() => paraAgregados([agregado({ motivo: 'novo' })])).toThrow(/motivo desconhecido/);
  });

  it('passa sem razão LANÇA (o contraexemplo do Codex: "Passa" com "Dosado ÷ retirado = —")', () => {
    expect(() => paraAgregados([agregado({ razao: null })])).toThrow(/veredito passa incoerente com o motivo razao_na_faixa/);
  });

  it('motivo de outro veredito LANÇA', () => {
    expect(() => paraAgregados([agregado({ veredito: 'reprova', motivo: 'razao_na_faixa' })])).toThrow(/incoerente/);
    expect(() => paraAgregados([agregado({ veredito: 'passa', motivo: 'poucos_wp_com_retirada', razao: null })])).toThrow(
      /incoerente/,
    );
  });

  it('declarado não medido sem a lista, ou exige sem WP, LANÇA', () => {
    expect(() =>
      paraAgregados([agregado({ veredito: 'nao_medido', motivo: 'wp_declarado_nao_medido', declarados_nao_medidos: [] })]),
    ).toThrow(/incoerente/);
    expect(() =>
      paraAgregados([agregado({ veredito: 'reprova', motivo: 'wp_exige_conciliacao', wp_exige_conciliacao: 0 })]),
    ).toThrow(/incoerente/);
  });
});

describe('seleção do mais recente', () => {
  it('um par por WP, o da contagem mais recente (a última na ordem do banco)', () => {
    const pares = paraPares([
      par({ contagem_id: 'b', contado_em: '2026-12-01T10:00:00-03:00' }),
      par({ contagem_id: 'c', tint_corante_id: 'c2', wp_codigo: 'WP08' }),
      par({ contagem_id: 'a', contado_em: '2026-12-03T10:00:00-03:00' }),
    ]);
    const m = ultimoParPorWp(pares);
    expect(m.get('c1')?.contagemId).toBe('a');
    expect(m.get('c2')?.contagemId).toBe('c');
  });

  it('agregado: o mais recente, ou null sem contagem', () => {
    expect(ultimoAgregado([])).toBeNull();
    const a = paraAgregados([agregado({ contagem_id: 'x', contado_em: '2026-11-01T10:00:00Z' }), agregado({ contagem_id: 'y' })]);
    expect(ultimoAgregado(a)?.contagemId).toBe('y');
  });

  it('empate no instante (até no microssegundo, que o Date perde): vale a ordem do banco, não a 1ª linha', () => {
    const a = paraAgregados([
      agregado({ contagem_id: 'A', contado_em: '2026-12-01T13:00:00.000001+00:00' }),
      agregado({
        contagem_id: 'B', contado_em: '2026-12-01T13:00:00.000002+00:00', veredito: 'reprova', motivo: 'razao_fora_da_faixa',
        razao: 0.7,
      }),
    ]);
    expect(ultimoAgregado(a)?.veredito).toBe('reprova');
    const p = paraPares([par({ contagem_id: 'A' }), par({ contagem_id: 'B', estado: 'exige_conciliacao', lado: 'deriva_negativa' })]);
    expect(ultimoParPorWp(p).get('c1')?.contagemId).toBe('B');
  });
});

describe('textos', () => {
  it('fmtLitros: null → —, sinal só quando pedido e positivo', () => {
    expect(fmtLitros(null, true)).toBe('—');
    expect(fmtLitros(3550, true)).toBe('+3,55 L');
    expect(fmtLitros(-900, true)).toBe('-0,90 L');
    expect(fmtLitros(0, true)).toBe('0,00 L');
  });

  it('porqueSemDesvio traduz os motivos e ignora o lado', () => {
    const [p] = paraPares([
      par({ estado: 'nao_medido', motivos: ['cobertura_incompleta', 'motivo_novo'], desvio_ml: null, tolerancia_ml: null }),
    ]);
    expect(porqueSemDesvio(p)).toBe('a máquina não enviou as dosagens de todo o intervalo; reavalia quando chegarem; motivo_novo');
  });

  it('porqueSemDesvio traduz a dose redatada na borda (20261206220000)', () => {
    const [p] = paraPares([
      par({ estado: 'desconhecido', motivos: ['dose_redatada_na_borda'], dosado_ml: null, desvio_ml: null, tolerancia_ml: null }),
    ]);
    expect(porqueSemDesvio(p)).toBe(
      'a máquina mudou a data de uma dosagem para perto de uma contagem; não dá para saber de qual intervalo ela é',
    );
  });

  it('textoAgregado por motivo', () => {
    const [nm] = paraAgregados([agregado({ veredito: 'nao_medido', motivo: 'wp_declarado_nao_medido', declarados_nao_medidos: ['WP01', 'WP69'] })]);
    expect(textoAgregado(nm)).toBe('Ainda sem par medido em: WP01, WP69.');
    const [r] = paraAgregados([agregado({ veredito: 'reprova', motivo: 'razao_fora_da_faixa', razao: 0.75 })]);
    expect(textoAgregado(r)).toBe('Dosado ÷ retirado = 0,75 (faixa 0,90 a 1,10).');
  });

  // O banco arredonda a razão a 4 casas e decide a faixa no valor exato (S19: 0,89996 → 0,9000, reprova). O texto nunca
  // pode mostrar um número dentro da faixa com o veredito fora.
  it('textoAgregado na borda da faixa não contradiz o veredito', () => {
    const texto = (veredito: string, motivo: string, razao: number) =>
      textoAgregado(paraAgregados([agregado({ veredito, motivo, razao })])[0]);
    expect(texto('reprova', 'razao_fora_da_faixa', 0.9)).toBe('Dosado ÷ retirado logo abaixo de 0,90 (faixa 0,90 a 1,10).');
    expect(texto('reprova', 'razao_fora_da_faixa', 1.1)).toBe('Dosado ÷ retirado logo acima de 1,10 (faixa 0,90 a 1,10).');
    expect(texto('passa', 'razao_na_faixa', 0.9)).toBe('Dosado ÷ retirado = 0,90 (faixa 0,90 a 1,10).');
    expect(texto('passa', 'razao_na_faixa', 1.1)).toBe('Dosado ÷ retirado = 1,10 (faixa 0,90 a 1,10).');
    // 4 casas: o que o banco devolve aparece inteiro (antes: 0,8999 virava 0,9 ao lado de "Reprova")
    expect(texto('reprova', 'razao_fora_da_faixa', 0.8999)).toBe('Dosado ÷ retirado = 0,8999 (faixa 0,90 a 1,10).');
    expect(texto('reprova', 'razao_fora_da_faixa', 1.15)).toBe('Dosado ÷ retirado = 1,15 (faixa 0,90 a 1,10).');
    expect(texto('passa', 'razao_na_faixa', 1)).toBe('Dosado ÷ retirado = 1,00 (faixa 0,90 a 1,10).');
  });
});
