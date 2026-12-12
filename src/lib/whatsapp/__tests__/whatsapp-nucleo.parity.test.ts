import { describe, it, expect } from 'vitest';
import { readFileSync, readdirSync } from 'node:fs';
import { resolve, basename } from 'node:path';

// Paridade do núcleo do Canal WhatsApp: a edge `whatsapp-disparo-rota` (PR-6) roda a MESMA fila, cesta,
// cotação e travas da tela /rota/propostas. Deno não importa de `src/` e o empacotador do Lovable só sobe
// a pasta da função + `_shared/` (#3157), por isso a edge usa cópias `_shared/wa-*.ts`. Este teste exige
// que cada cópia seja a fonte BYTE A BYTE, salvo duas coisas: a 1ª linha `// ESPELHO …` e os
// especificadores de import (`'./route-city'` / `'@/lib/time/sp-day'` na fonte viram `'./wa-route-city.ts'`
// / `'./wa-sp-day.ts'` na cópia). Divergiu? Edite a FONTE e recopie — nunca a cópia.

const RAIZ = resolve(__dirname, '../../../..');
const SHARED = 'supabase/functions/_shared';

const FONTES = [
  ...['route-city', 'route-schedule', 'contact-list', 'disparo', 'cesta-recompra', 'cesta-ativos', 'cross-sell',
    'proposta-preview-core', 'proposta-format', 'template-payload', 'proposta-cotacao', 'fila-rota', 'inbound']
    .map((b) => `src/lib/whatsapp/${b}.ts`),
  'src/lib/route/route-outcome.ts',
  'src/lib/time/sp-day.ts',
  'src/lib/pricing/mergeCustomerPrices.ts',
];

const ESPECIFICADOR = /(\bfrom\s*|\bimport\s*\(?\s*)(['"])([^'"]+)\2/g;
const nomeDoModulo = (spec: string) => basename(spec).replace(/\.ts$/, '').replace(/^wa-/, '');

/** Troca cada especificador pelo nome do módulo — o resto do texto tem de ser idêntico. */
function normalizar(texto: string): string {
  return texto.replace(ESPECIFICADOR, (_m, pre: string) => `${pre}'<MOD>'`)
    .concat('\n', [...texto.matchAll(ESPECIFICADOR)].map((m) => nomeDoModulo(m[3])).join(','));
}

const ler = (rel: string) => readFileSync(resolve(RAIZ, rel), 'utf8');
const copiaDe = (fonte: string) => `${SHARED}/wa-${basename(fonte)}`;

describe('núcleo WhatsApp: _shared/wa-*.ts = src/lib (salvo imports)', () => {
  it.each(FONTES)('%s', (fonte) => {
    const copia = ler(copiaDe(fonte));
    const [cabecalho, ...resto] = copia.split('\n');
    expect(cabecalho.startsWith(`// ESPELHO de ${fonte} `)).toBe(true);
    expect(normalizar(resto.join('\n'))).toBe(normalizar(ler(fonte)));
  });

  it('a cópia só importa outras cópias do conjunto, com extensão .ts (o bundle da edge precisa disso)', () => {
    const permitidos = new Set(FONTES.map((f) => `./wa-${basename(f)}`));
    for (const fonte of FONTES) {
      for (const m of ler(copiaDe(fonte)).matchAll(ESPECIFICADOR)) {
        expect(permitidos.has(m[3]), `${copiaDe(fonte)} importa ${m[3]}`).toBe(true);
      }
    }
  });

  it('não há cópia órfã em _shared/wa-*.ts (toda cópia tem fonte listada)', () => {
    const esperadas = new Set(FONTES.map((f) => `wa-${basename(f)}`));
    const existentes = readdirSync(resolve(RAIZ, SHARED)).filter((n) => /^wa-.*\.ts$/.test(n) && !n.endsWith('_test.ts'));
    expect(existentes.sort()).toEqual([...esperadas].sort());
  });

  it('FALSIFICAÇÃO: uma mudança de 1 caractere fora dos imports é pega', () => {
    const fonte = ler('src/lib/whatsapp/proposta-cotacao.ts');
    const sabotada = fonte.replace('row.estoque < qtd', 'row.estoque <= qtd');
    expect(sabotada).not.toBe(fonte);
    expect(normalizar(sabotada)).not.toBe(normalizar(fonte));
  });
});
