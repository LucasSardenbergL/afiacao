import { describe, it, expect } from 'vitest';
import { fmt, getToolName, formatDuration, resumoRelatorio, limparMensagemIA } from '../helpers';
import { type UserTool } from '../types';

const baseTool: UserTool = {
  id: 't1',
  tool_category_id: 'c1',
  generated_name: null,
  custom_name: null,
  quantity: null,
  tool_categories: null,
};

describe('fmt', () => {
  it('formata como moeda BRL', () => {
    const s = fmt(10);
    expect(s).toContain('R$');
    expect(s).toContain('10,00');
  });
});

describe('getToolName', () => {
  it('prioriza generated_name', () => {
    expect(getToolName({ ...baseTool, generated_name: 'Gerado', custom_name: 'Custom' })).toBe('Gerado');
  });
  it('cai para custom_name', () => {
    expect(getToolName({ ...baseTool, custom_name: 'Custom' })).toBe('Custom');
  });
  it('cai para tool_categories.name', () => {
    expect(getToolName({ ...baseTool, tool_categories: { name: 'Serra' } })).toBe('Serra');
  });
  it('fallback Ferramenta', () => {
    expect(getToolName(baseTool)).toBe('Ferramenta');
  });
});

describe('formatDuration', () => {
  it('formata mm:ss com padding', () => {
    expect(formatDuration(0)).toBe('0:00');
    expect(formatDuration(9)).toBe('0:09');
    expect(formatDuration(65)).toBe('1:05');
    expect(formatDuration(125)).toBe('2:05');
  });
});

describe('resumoRelatorio (PR 3.1)', () => {
  const zero = { entrou: 0, adicionado: 0, somado: 0, cor: 0, descartado: 0, inferidas: 0 };
  it('diz o que NÃO entrou, não só "N adicionados"', () => {
    expect(resumoRelatorio({ ...zero, entrou: 2, adicionado: 2, descartado: 1 }))
      .toBe('2 adicionado(s) · 1 não entrou(aram)');
  });
  it('avisa a quantidade inferida', () => {
    expect(resumoRelatorio({ ...zero, entrou: 1, adicionado: 1, inferidas: 1 }))
      .toBe('1 adicionado(s) — 1 com quantidade inferida, confira');
  });
  it('nada entrou', () => {
    expect(resumoRelatorio(zero)).toBe('nenhum item');
  });
});

describe('limparMensagemIA', () => {
  it('tira os ** do negrito e troca o \\n escrito por quebra de linha', () => {
    expect(limparMensagemIA('Cliente **Lohan Móveis** identificado.\\n\\nItem: **Almasuper**'))
      .toBe('Cliente Lohan Móveis identificado.\n\nItem: Almasuper');
  });
  it('mantém quebra de linha real e junta 3 ou mais numa linha em branco só', () => {
    expect(limparMensagemIA('a\r\nb\\n\\n\\nc')).toBe('a\nb\n\nc');
  });
  it('não toca em asterisco que não é negrito (medida, multiplicação, ** sem par)', () => {
    expect(limparMensagemIA('disco 10*20*3 e 5 ** 2')).toBe('disco 10*20*3 e 5 ** 2');
    expect(limparMensagemIA('2 ** 3 ** 4')).toBe('2 ** 3 ** 4');
  });
});
