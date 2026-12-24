import { ESPERAR_LOADER_SUMIR } from "./sayerlack-portal-loader.ts";

// `assert`/`assertEquals` locais: `test:edges` roda com `--no-remote`.
function assert(cond: unknown, msg: string): asserts cond {
  if (!cond) throw new Error(msg);
}
function assertEquals(atual: unknown, esperado: unknown): void {
  const a = JSON.stringify(atual), b = JSON.stringify(esperado);
  if (a !== b) throw new Error(`esperado ${b}, veio ${a}`);
}

type Passo = { step: string; sumiu: boolean };
type Predicado = () => boolean;

/** Executa o trecho REAL com um `page` falso; `estilo(n)` é o loader na n-ésima checagem (null = não existe). */
async function rodar(estilo: (n: number) => Record<string, unknown> | null) {
  const trace: Passo[] = [];
  let checagens = 0;
  const page = {
    waitForFunction: (fn: Predicado, _o: unknown) => {
      const g = globalThis as unknown as Record<string, unknown>;
      const antes = { document: g.document, window: g.window };
      try {
        for (let n = 0; n < 5; n++) {
          checagens++;
          const e = estilo(n);
          g.document = { querySelector: () => e && { getBoundingClientRect: () => ({ width: e.width ?? 800, height: 600 }) } };
          g.window = { getComputedStyle: () => ({ display: "block", visibility: "visible", pointerEvents: "auto", opacity: "1", ...e }) };
          if (fn()) return Promise.resolve();
        }
        return Promise.reject(new Error("Waiting failed: 15000ms exceeded"));
      } finally {
        g.document = antes.document;
        g.window = antes.window;
      }
    },
  };
  const f = new Function("page", "trace", "t0", "budgetFor", `return (async () => { ${ESPERAR_LOADER_SUMIR}; await esperarLoaderSumir('user'); })();`);
  await f(page, trace, Date.now(), (_l: string, ms: number) => ms);
  return { passo: trace[0], checagens };
}

Deno.test("loader cobrindo a tela: espera até ele sair, e só então libera", async () => {
  const r = await rodar((n) => (n < 3 ? {} : { display: "none" }));
  assertEquals([r.passo.step, r.passo.sumiu, r.checagens], ["loader_user", true, 4]);
});

Deno.test("sem loader na tela: libera na 1ª checagem", async () => {
  const r = await rodar(() => null);
  assertEquals([r.passo.sumiu, r.checagens], [true, 1]);
});

Deno.test("loader que nunca sai: não trava nem levanta, e o trace registra sumiu=false", async () => {
  const r = await rodar(() => ({}));
  assertEquals([r.passo.sumiu, r.checagens], [false, 5]);
});

for (const edge of ["enviar-pedido-portal-sayerlack", "sayerlack-captura-precos"]) {
  Deno.test(`${edge}: espera o loader imediatamente antes de cada clique real do login e do Novo Pedido`, async () => {
    const fonte = await Deno.readTextFile(new URL(`../${edge}/index.ts`, import.meta.url));
    for (
      const [etapa, clique] of [
        ["user", "await fillInput('#user', user);"],
        ["password", "await fillInput('#password', pass);"],
        ["novo_pedido", "await page.click('#btnNovoPedido');"],
      ]
    ) {
      const linhas = fonte.split("\n").map((l) => l.trim());
      const i = linhas.indexOf(clique);
      assert(i > 0, `clique ausente: ${clique}`);
      assertEquals(linhas[i - 1], `await esperarLoaderSumir('${etapa}');`);
    }
    assert(fonte.indexOf("${ESPERAR_LOADER_SUMIR.trim()}") < fonte.indexOf("await esperarLoaderSumir('user')"), "helper declarado depois do uso");
  });
}
