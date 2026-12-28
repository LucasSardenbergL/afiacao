// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { beforeAll, beforeEach, describe, expect, it } from 'vitest';

// Executa o trecho REAL da edge que escolhe o item, contra uma lista que se comporta como o select2: só escolhe no
// mouseup. Incidente 2026-12-24: o click() do DOM não gera mouseup, a linha ficava em "Selecione" e nada era gravado.
const fonte = readFileSync(resolve(process.cwd(), 'supabase/functions/sayerlack-captura-precos/index.ts'), 'utf8');
const ini = fonte.indexOf('const escolha = await page.evaluate(');
const fim = fonte.indexOf("trace.push({ step: 'item_' + i + '_select2_escolha'", ini);

type Escolha = { achou: boolean; clicou?: boolean; n_opcoes: number };
let escolhido: string | null;
let teclas: string[];

function montar(opcoes: string[]) {
  document.body.innerHTML = `<ul>${opcoes.map((o) => `<li class="select2-results__option">${o}</li>`).join('')}</ul>`;
  document.querySelectorAll('li').forEach((li) =>
    li.addEventListener('mouseup', () => {
      escolhido = li.textContent;
    }),
  );
}

function escolher(sku: string, cliqueFalha = false): Promise<Escolha> {
  expect(ini).toBeGreaterThan(-1);
  expect(fim).toBeGreaterThan(ini);
  const page = {
    evaluate: async (fn: (a: string) => unknown, arg: string) => fn(arg),
    $: async (sel: string) => {
      const el = document.querySelector(sel);
      return el && {
        click: async () => {
          if (cliqueFalha) throw new Error('Node is covered');
          for (const t of ['mousedown', 'mouseup', 'click']) el.dispatchEvent(new MouseEvent(t, { bubbles: true }));
        },
      };
    },
    keyboard: { press: async (t: string) => void teclas.push(t) },
  };
  // O trecho vive num template literal da edge: a barra dupla do arquivo chega ao navegador como uma só.
  const trecho = fonte.slice(ini, fim).replace(/\\\\/g, '\\');
  const rodar = new Function('page', 'item', `return (async () => { ${trecho} return escolha; })();`);
  return rodar(page, { sku_portal: sku }) as Promise<Escolha>;
}

beforeAll(() => {
  Object.defineProperty(HTMLElement.prototype, 'innerText', {
    configurable: true,
    get(this: HTMLElement) {
      return this.textContent;
    },
  });
});

beforeEach(() => {
  escolhido = null;
  teclas = [];
});

describe('captura de preços: escolha do item na lista do portal', () => {
  it('a escolha chega ao portal, no código exato e não na primeira opção', async () => {
    montar(['WP01.3900QTX - PARECIDO', 'WP01.3900QT - CONCENTRADO BS 3900']);
    expect(await escolher('WP01.3900QT')).toMatchObject({ achou: true, clicou: true });
    expect(escolhido).toBe('WP01.3900QT - CONCENTRADO BS 3900');
  });

  it('sem o código exato, não escolhe nada', async () => {
    montar(['WP01.3900QTX - PARECIDO']);
    expect(await escolher('WP01.3900QT')).toMatchObject({ achou: false, n_opcoes: 1 });
    expect(escolhido).toBeNull();
  });

  it('clique que falha não vira item inexistente', async () => {
    montar(['WP01.3900QT - CONCENTRADO BS 3900']);
    expect(await escolher('WP01.3900QT', true)).toMatchObject({ achou: true, clicou: false });
    expect(teclas).toEqual(['Escape']);
  });
});
