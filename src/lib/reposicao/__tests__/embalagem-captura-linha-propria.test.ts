// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { beforeAll, describe, expect, it } from 'vitest';
import { situacaoDaRodada } from '../embalagem-captura-helpers';

// Executa o cancelamento REAL da edge (texto do script do navegador) sobre uma grade viva. Codex, 2026-12-27: com a grade
// [linha de uma pessoa, linha da captura] as duas eram apagadas, e a limpeza saía como comprovada.
const fonte = readFileSync(resolve(process.cwd(), 'supabase/functions/sayerlack-captura-precos/index.ts'), 'utf8');

function cancelar(skus: string[], alvo?: number): Promise<void> {
  const ini = fonte.indexOf('const removerUltimaLinha = ');
  const fim = fonte.indexOf('const runFlow = async', ini);
  if (ini < 0 || fim <= ini) throw new Error('cancelamento não encontrado na edge');
  const trecho = fonte.slice(ini, fim).replace(/\\\\/g, '\\');
  // O script do navegador recebe a lista como argumento do evaluate.
  const page = { evaluate: async (f: (...a: unknown[]) => unknown, ...a: unknown[]) => f(...a) };
  return new Function('page', 'sleep', 'trace', 't0', 'skus', 'alvo',
    `${trecho}; return exigirCancelamento(0, 'teste', skus, alvo);`)(page, async () => {}, [], 0, skus, alvo);
}

type Linha = { cod: string; edicao?: boolean; desc?: string };
function montar(linhas: Linha[]) {
  document.body.innerHTML = `<table id="datatable_itens"><thead><tr><th>Seq</th><th>Item</th><th>Qtd</th><th></th></tr></thead><tbody>${linhas.map((l) =>
    `<tr><td>10</td><td>${l.cod ? `${l.cod} - ${l.desc ?? 'PRODUTO'}` : 'Selecione'}</td><td><input value="1,00"></td><td>${l.edicao
      ? '<button class="btn-danger x"><i class="fa-times"></i></button>'
      : '<button class="lixo"><i class="fa-trash"></i></button>'}</td></tr>`).join('')}</tbody></table>`;
  document.querySelectorAll('button').forEach((b) => b.addEventListener('click', () => b.closest('tr')!.remove()));
}
const grade = () => Array.from(document.querySelectorAll('tbody tr td:nth-child(2)')).map((t) => (t.textContent ?? '').split(' ')[0]);

describe('captura Sayerlack: só apaga a linha que é dela', () => {
  beforeAll(() => {
    Object.defineProperty(HTMLElement.prototype, 'innerText', { configurable: true, get() { return this.textContent; } });
    Object.defineProperty(HTMLElement.prototype, 'offsetParent', { configurable: true, get() { return document.body; } });
  });

  it('linha própria gravada sai, e a grade fica vazia', async () => {
    montar([{ cod: 'WP01.3900GL' }]);
    await cancelar(['WP01.3900GL']);
    expect(grade()).toEqual([]);
  });
  it('linha própria ainda em edição, sem código, sai', async () => {
    montar([{ cod: '', edicao: true }]);
    await cancelar([]);
    expect(grade()).toEqual([]);
  });
  it('linha vazia gravada sai', async () => {
    montar([{ cod: '' }]);
    await cancelar([]);
    expect(grade()).toEqual([]);
  });
  it('[pessoa, captura]: sai só a da captura, e a rodada para', async () => {
    montar([{ cod: 'DD.1000GL' }, { cod: 'WP01.3900GL' }]);
    await expect(cancelar(['WP01.3900GL'])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toEqual(['DD.1000GL']);
  });
  it('[captura, pessoa]: nada é apagado', async () => {
    montar([{ cod: 'WP01.3900GL' }, { cod: 'DD.1000GL' }]);
    await expect(cancelar(['WP01.3900GL'])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toEqual(['WP01.3900GL', 'DD.1000GL']);
  });
  it('uma linha só, de outra pessoa: nada é apagado', async () => {
    montar([{ cod: 'DD.1000GL' }]);
    await expect(cancelar([])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    await expect(cancelar(['WP01.3900GL'])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toEqual(['DD.1000GL']);
  });
  it('a linha some depois da edição e outra pessoa grava o mesmo código em outra Seq: não é a nossa', async () => {
    montar([{ cod: 'WP01.3900GL', edicao: true }]);
    document.querySelector('button')!.addEventListener('click', () => {
      montar([{ cod: 'WP01.3900GL' }]);
      document.querySelector('tbody td')!.textContent = '20';
    });
    await expect(cancelar(['WP01.3900GL'])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toEqual(['WP01.3900GL']);
  });
  it('a mesma linha, saindo da edição e indo à lixeira, sai', async () => {
    montar([{ cod: 'WP01.3900GL', edicao: true }]);
    document.querySelector('button')!.addEventListener('click', () => montar([{ cod: 'WP01.3900GL' }]));
    await cancelar(['WP01.3900GL']);
    expect(grade()).toEqual([]);
  });
  it('código parecido não é o nosso', async () => {
    montar([{ cod: 'WP01.3900GLX' }]);
    await expect(cancelar(['WP01.3900GL'])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toEqual(['WP01.3900GLX']);
  });
  it('duas linhas com o mesmo código: não dá para saber qual é a nossa, nada é apagado', async () => {
    montar([{ cod: 'WP01.3900GL' }, { cod: 'WP01.3900GL' }]);
    await expect(cancelar(['WP01.3900GL'])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toHaveLength(2);
  });
  it('a descrição de outro produto cita o nosso código: não é nossa', async () => {
    montar([{ cod: 'DD.1000GL', desc: 'REF WP01.3900GL' }]);
    await expect(cancelar(['WP01.3900GL'])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toEqual(['DD.1000GL']);
  });
  it('código só de números não é linha vazia', async () => {
    montar([{ cod: '12345' }]);
    await expect(cancelar([])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toEqual(['12345']);
  });
  it('sem a coluna Item ninguém é dono: nada é apagado', async () => {
    montar([{ cod: 'WP01.3900GL' }]);
    document.querySelectorAll('th')[1].textContent = 'Produto';
    await expect(cancelar(['WP01.3900GL'])).rejects.toMatchObject({ code: 'RASCUNHO_SUJO_HUMANO' });
    expect(grade()).toEqual(['WP01.3900GL']);
  });
});

describe('situação da rodada: o que ficou no portal', () => {
  const base = { transporteFalhou: false, httpStatus: 200, success: false as boolean | null, erroTipo: 'EXCEPTION' as string | null,
    mexeuNoRascunho: false as boolean | null, linhasFinais: -1 as number | null, temNaoLidos: true, persistenciaRecusada: false };
  it.each([
    ['queda no login, antes de abrir linha', {}, 'queda_limpa'],
    ['queda com a grade comprovadamente vazia', { mexeuNoRascunho: true, linhasFinais: 0 }, 'queda_limpa'],
    ['queda com linha sobrando', { mexeuNoRascunho: true, linhasFinais: 1 }, 'recusa'],
    ['queda depois de abrir linha, e a tabela sumiu', { mexeuNoRascunho: true, linhasFinais: -1 }, 'recusa'],
    ['queda sem dizer se mexeu', { mexeuNoRascunho: null, linhasFinais: null }, 'recusa'],
    ['senha recusada', { erroTipo: 'LOGIN_FAILED', mexeuNoRascunho: null, linhasFinais: null }, 'recusa'],
    ['rascunho de alguém', { erroTipo: 'RASCUNHO_SUJO_HUMANO', mexeuNoRascunho: false }, 'recusa'],
    ['erro desconhecido', { erroTipo: 'NOVO' }, 'recusa'],
    ['recusa explícita com HTTP ruim', { httpStatus: 500, erroTipo: 'LOGIN_FAILED' }, 'recusa'],
    ['transporte caiu', { transporteFalhou: true, success: null }, 'incerta'],
    ['200 sem corpo legível', { success: null }, 'incerta'],
    ['navegador lotado', { success: null, httpStatus: 429 }, 'queda_limpa'],
    ['tempo acabou, sem preço nenhum', { success: true, erroTipo: null, mexeuNoRascunho: true, linhasFinais: 0 }, 'queda_limpa'],
    ['tudo lido', { success: true, erroTipo: null, mexeuNoRascunho: true, linhasFinais: 0, temNaoLidos: false }, null],
    ['leitura sem prova de limpeza', { success: true, mexeuNoRascunho: true, linhasFinais: 0, persistenciaRecusada: true }, 'recusa'],
  ] as const)('%s', (_n, muda, esperado) => {
    expect(situacaoDaRodada({ ...base, ...muda })).toBe(esperado);
  });
});
