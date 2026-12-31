// @vitest-environment jsdom
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import postcss, { type AtRule, type Declaration } from "postcss";
import tailwindcss from "tailwindcss";
import loadConfig from "tailwindcss/loadConfig";
import { beforeAll, describe, expect, it } from "vitest";

/**
 * O iPhone amplia a página ao focar um campo com fonte COMPUTADA < 16px — e a deixa ampliada,
 * cortada dos dois lados (achado A6, pedido real de 2026-12-26 em /sales/new).
 *
 * A regra anti-zoom existia, mas perdia para `text-sm`/`text-xs` do próprio campo: ler a regra no
 * arquivo não prova nada, quem manda é a CASCATA. Por isso o teste compila o CSS de verdade e
 * resolve qual `font-size` vence em cada campo.
 */
const raiz = resolve(__dirname, "../../../..");
let css: postcss.Root;

beforeAll(async () => {
  const fonte = readFileSync(resolve(raiz, "src/index.css"), "utf8");
  const config = loadConfig(resolve(raiz, "tailwind.config.ts"));
  const classes = "text-2xs text-xs text-sm text-base text-lg text-xl text-2xl text-[10px] md:text-sm";
  const r = await postcss([
    tailwindcss({ ...config, content: [{ raw: `<input class="${classes}">`, extension: "html" }] }),
  ]).process(fonte, { from: undefined });
  css = r.root as postcss.Root;
}, 30_000);

/** Só o que esta cascata usa: importância > especificidade (elemento < classe) > ordem. */
function fonteVencedora(tag: string, classe: string, ponteiro: "coarse" | "fine"): string | null {
  const el = document.createElement(tag);
  el.className = classe;
  let vence: { decl: Declaration; peso: number } | null = null;
  css.walkDecls("font-size", (decl) => {
    const regra = decl.parent;
    if (regra?.type !== "rule") return;
    for (let p = regra.parent as postcss.Container | undefined; p && p.type !== "root"; p = p.parent as postcss.Container | undefined) {
      if (p.type !== "atrule" || (p as AtRule).name !== "media") continue;
      const q = (p as AtRule).params.replace(/\s/g, "");
      if (q.includes("pointer:coarse") && ponteiro !== "coarse") return;
      if (/print|prefers-|max-width/.test(q)) return;
    }
    for (const sel of (regra as postcss.Rule).selectors) {
      if (sel.includes("::")) continue;
      let casa = false;
      try { casa = el.matches(sel); } catch { continue; }
      if (!casa) continue;
      const peso = (decl.important ? 100 : 0) + (sel.includes(".") ? 10 : 0);
      if (!vence || peso >= vence.peso) vence = { decl, peso };
    }
  });
  return (vence as { decl: Declaration } | null)?.decl.value ?? null;
}

const PEQUENAS = ["text-2xs", "text-xs", "text-sm", "text-base md:text-sm", "text-[10px]"];

describe("anti-zoom do iPhone: campo com ≥16px no toque", () => {
  for (const tag of ["input", "textarea", "select"]) {
    it.each(PEQUENAS)(`<${tag} class="%s"> fica com 16px no ponteiro grosso`, (classe) => {
      expect(fonteVencedora(tag, classe, "coarse")).toBe("16px");
    });
  }

  it("com mouse a classe do campo continua mandando (densidade do desktop intacta)", () => {
    expect(fonteVencedora("input", "text-sm", "fine")).toBe("0.8125rem");
    expect(fonteVencedora("textarea", "text-xs", "fine")).toBe("0.75rem");
  });

  it("não encolhe campo que já pede mais de 16px", () => {
    expect(fonteVencedora("input", "text-2xl", "coarse")).toBe("1.25rem");
  });

  it("não mexe em botão nem texto", () => {
    expect(fonteVencedora("button", "text-xs", "coarse")).toBe("0.75rem");
  });
});
