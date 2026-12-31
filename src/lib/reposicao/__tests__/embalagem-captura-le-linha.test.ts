// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { beforeAll, beforeEach, describe, expect, it } from 'vitest';

// Executa o `lerLinhaEdicao` REAL da edge (texto do script do navegador) sobre uma linha com a lista de produtos do
// portal. Incidente 2026-12-24: o innerText da linha trazia o catálogo inteiro, o corte de 600 letras engolia o item
// escolhido e a captura recusava 2 de 2 itens.
const fonte = readFileSync(resolve(process.cwd(), 'supabase/functions/sayerlack-captura-precos/index.ts'), 'utf8');

function lerLinha(sku: string): Promise<{ ok: boolean; texto_linha_raw: string; preco_venda_raw: string }> {
  const ini = fonte.indexOf('const lerLinhaEdicao = ');
  const fim = fonte.indexOf('}, skuEsperado);', ini) + '}, skuEsperado);'.length;
  if (ini < 0 || fim <= ini) throw new Error('lerLinhaEdicao não encontrado na edge');
  const trecho = fonte.slice(ini, fim).replace(/\\\\/g, '\\'); // o script vive num template literal
  const page = { evaluate: async (f: (s: string) => unknown, s: string) => f(s) };
  return new Function('page', 'sku', `${trecho}; return lerLinhaEdicao(sku);`)(page, sku);
}

const CATALOGO = Array.from({ length: 200 }, (_, i) => `DD.${1000 + i}GL`);

function montar(escolhido: string) {
  const opcoes = ['Selecione', ...CATALOGO, 'WP01.3900GL', 'WP01.3900QT']
    .map((c) => `<option${c === escolhido ? ' selected' : ''}>${c} - PRODUTO</option>`).join('');
  document.body.innerHTML = `<table id="datatable_itens">
    <thead><tr><th>Item</th><th>Preço Venda</th></tr></thead>
    <tbody><tr><td><select>${opcoes}</select><span>${escolhido} - PRODUTO</span></td><td><input value="566,07"></td></tr></tbody></table>`;
}

describe('captura Sayerlack: leitura da linha em edição', () => {
  beforeAll(() => {
    // jsdom não tem innerText; o do navegador traz as opções do <select>, como o textContent.
    Object.defineProperty(HTMLElement.prototype, 'innerText', { configurable: true, get() { return this.textContent; } });
  });
  beforeEach(() => montar('WP01.3900GL'));

  it('o item escolhido chega inteiro, com o preço da linha', async () => {
    const l = await lerLinha('WP01.3900GL');
    expect(l.texto_linha_raw).toContain('WP01.3900GL');
    expect(l.preco_venda_raw).toBe('566,07');
  });

  it('as opções NÃO escolhidas ficam de fora: outro item da lista nunca confere', async () => {
    const l = await lerLinha('WP01.3900GL');
    expect(l.texto_linha_raw).not.toContain('WP01.3900QT');
    expect(l.texto_linha_raw).not.toContain('DD.1000GL');
  });

  it('item trocado na linha aparece como o que está escolhido, não como o esperado', async () => {
    montar('WP01.3900QT');
    const l = await lerLinha('WP01.3900GL');
    expect(l.texto_linha_raw).toContain('WP01.3900QT');
    expect(l.texto_linha_raw).not.toContain('WP01.3900GL');
  });

  // Incidente 2026-12-24: "0,0000" passava como preço pronto e a leitura saía antes de o portal preencher a linha.
  it.each([['0,0000', false], ['0,00', false], ['', false], ['74,4348', true], ['1.306,49', true]])(
    'espera do preço: "%s" → pronto = %s', (valor, pronto) => {
      const ini = fonte.indexOf('function()', fonte.indexOf('// Espera o preço popular na linha'));
      const fim = fonte.indexOf('}, { timeout: budgetFor(', ini) + 1;
      if (ini < 0 || fim <= ini) throw new Error('espera do preço não encontrada na edge');
      document.querySelectorAll('td')[1].innerHTML = `<input type="hidden" value="99"><input value="${valor}">`;
      const espera = new Function(`return (${fonte.slice(ini, fim).replace(/\\\\/g, '\\')});`)() as () => boolean;
      expect(espera()).toBe(pronto);
    });
});
