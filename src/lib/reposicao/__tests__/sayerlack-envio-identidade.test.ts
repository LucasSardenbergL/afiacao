// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { beforeAll, describe, expect, it } from 'vitest';

// Executa os trechos REAIS da edge de envio (texto do script do navegador): a escolha da opção e a última conferência da
// grade antes de efetivar. Codex, 2026-12-27: o código aparecia na descrição de outro produto e passava nas duas.
const fonte = readFileSync(resolve(process.cwd(), 'supabase/functions/enviar-pedido-portal-sayerlack/index.ts'), 'utf8');
function trecho(de: string, ate: string): string {
  const i = fonte.indexOf(de);
  const f = fonte.indexOf(ate, i);
  if (i < 0 || f <= i) throw new Error(`trecho não encontrado na edge: ${de}`);
  return fonte.slice(i, f).replace(/\\\\/g, '\\');
}
const page = { evaluate: async (f: (...a: unknown[]) => unknown, ...a: unknown[]) => f(...a) };
type Item = { sku_portal: string };
type Recusa = { data: { erroTipo: string; success: boolean } } | undefined;

function conferir(items: Item[]): Promise<Recusa> {
  const corpo = trecho('const skusConhecidos = items.map', '// === Condição de pagamento que o PORTAL aplicou');
  return new Function('page', 'items', 'trace', 't0', `return (async () => { ${corpo} })()`)(page, items, [], 0);
}
function escolher(cod: string): Promise<{ achou: boolean }> {
  const corpo = trecho('const escolhaSku = await page.evaluate', "trace.push({ step: 'item_' + i + '_select2_escolha'");
  return new Function('page', 'item', `return (async () => { ${corpo} return escolhaSku; })()`)(page, { sku_portal: cod });
}
function grade(itens: string[], coluna = 'Item') {
  document.body.innerHTML = `<table id="datatable_itens"><thead><tr><th>Seq</th><th>${coluna}</th><th>Qtd UN</th></tr></thead><tbody>${
    itens.map((t) => `<tr><td>10</td><td>${t}</td><td>5</td></tr>`).join('')}</tbody></table>`;
}
function opcoes(textos: string[]) {
  document.body.innerHTML = textos.map((t) => `<li class="select2-results__option">${t}</li>`).join('');
}
const alvo = () => document.querySelector('[data-envio-alvo]')?.textContent ?? null;

describe('envio Sayerlack: o item certo, ou nada', () => {
  beforeAll(() => {
    Object.defineProperty(HTMLElement.prototype, 'innerText', { configurable: true, get() { return this.textContent; } });
  });

  it('escolhe a opção que começa pelo código, mesmo não sendo a primeira', async () => {
    opcoes(['WP06.3900QTX - REF WP06.3900QT', 'WP06.3900QT - CONCENTRADO']);
    expect((await escolher('WP06.3900QT')).achou).toBe(true);
    expect(alvo()).toBe('WP06.3900QT - CONCENTRADO');
  });
  it('código só na descrição de outro produto: não escolhe', async () => {
    opcoes(['WP06.3900QTX - REF WP06.3900QT']);
    expect((await escolher('WP06.3900QT')).achou).toBe(false);
    expect(alvo()).toBeNull();
  });
  it('grade igual ao aprovado segue', async () => {
    grade(['WP06.3900QT - CONCENTRADO', 'DD.1000GL - DILUENTE']);
    expect(await conferir([{ sku_portal: 'WP06.3900QT' }, { sku_portal: 'DD.1000GL' }])).toBeUndefined();
  });
  it.each<[string, () => void]>([
    ['código só na descrição', () => grade(['WP06.3900QTX - REF WP06.3900QT'])],
    ['grade vazia', () => grade([])],
    ['grade ausente', () => { document.body.innerHTML = ''; }],
    ['coluna do item sumiu', () => grade(['WP06.3900QT - CONCENTRADO'], 'Produto')],
  ])('%s: não efetiva', async (_nome, monta) => {
    monta();
    expect((await conferir([{ sku_portal: 'WP06.3900QT' }]))?.data).toMatchObject({ success: false, erroTipo: 'GRADE_ITEM_TROCADO' });
  });
  it('código repetido no pedido exige a mesma repetição na grade', async () => {
    const pedido = [{ sku_portal: 'WP06.3900QT' }, { sku_portal: 'WP06.3900QT' }];
    grade(['WP06.3900QT - CONCENTRADO', 'DD.1000GL - DILUENTE']);
    expect((await conferir(pedido))?.data.erroTipo).toBe('GRADE_ITEM_TROCADO');
    grade(['WP06.3900QT - CONCENTRADO', 'WP06.3900QT - CONCENTRADO']);
    expect(await conferir(pedido)).toBeUndefined();
  });
  it('linha a mais: não efetiva', async () => {
    grade(['WP06.3900QT - CONCENTRADO', 'DD.1000GL - DILUENTE']);
    expect((await conferir([{ sku_portal: 'WP06.3900QT' }]))?.data.erroTipo).toBe('GRADE_COM_LINHA_A_MAIS');
  });
});
