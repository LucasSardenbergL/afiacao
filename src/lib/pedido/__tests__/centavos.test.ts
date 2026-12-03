import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
// O dono do total da linha mora no edge (Deno não importa de src/) e o front precisa dele no carrinho offline.
// Duas paridades, porque nenhuma cobre a outra: TEXTO (o bloco MIRROR é idêntico — pega a edição de um lado só) e
// COMPORTAMENTO (a mesma grade dá o mesmo byte nos dois — pega a cópia que compila igual e diverge por import/escopo).
import {
  centavosDaLinhaExata as linhaDoEdge,
  centavosDoValor as valorDoEdge,
  somaDasLinhasEmCentavos as somaDoEdge,
} from '../../../../supabase/functions/_shared/centavos-exato';
import { centavosDaLinhaExata, centavosDoValor, somaDasLinhasEmCentavos } from '../centavos';

const RAIZ = resolve(__dirname, '../../../..');
const BLOCO = /\/\/ MIRROR-START centavos-exato\n([\s\S]*?)\/\/ MIRROR-END centavos-exato/;

function bloco(caminho: string): string {
  const m = readFileSync(resolve(RAIZ, caminho), 'utf8').match(BLOCO);
  if (!m) throw new Error(`bloco MIRROR centavos-exato ausente em ${caminho}`);
  return m[1].replace(/\r\n/g, '\n').trim();
}

// Gerador determinístico (LCG): a grade é a mesma em toda execução, e um vermelho reproduz.
function* grade(n: number): Generator<[number, number, number]> {
  let s = 20261202;
  const proximo = () => (s = (Math.imul(s, 1103515245) + 12345) >>> 0) / 2 ** 32;
  const comCasas = (max: number, casas: number) => Number((proximo() * max).toFixed(casas));
  for (let i = 0; i < n; i += 1) {
    const q = comCasas(1000, Math.floor(proximo() * 8));
    const v = comCasas(500, Math.floor(proximo() * 7));
    const d = proximo() < 0.3 ? comCasas(50, Math.floor(proximo() * 4)) : 0;
    yield [q, v, d];
  }
}

describe('espelho do dono do total da linha (src/lib/pedido/centavos × _shared/centavos)', () => {
  it('o bloco MIRROR centavos-exato é idêntico nos dois arquivos', () => {
    const doEdge = bloco('supabase/functions/_shared/centavos-exato.ts');
    expect(doEdge.length).toBeGreaterThan(1500); // o bloco existe de verdade, não um par de marcadores vazio
    expect(bloco('src/lib/pedido/centavos.ts')).toBe(doEdge);
  });

  it('linha: o mesmo byte nos dois em 5.000 triplas com 0–7 casas, e a grade exercita meio centavo', () => {
    let meioCentavo = 0;
    for (const [q, v, d] of grade(5000)) {
      expect(centavosDaLinhaExata(q, v, d), `${q} × ${v} − ${d}`).toBe(linhaDoEdge(q, v, d));
      if (Math.abs(q * v - d) > 0 && centavosDaLinhaExata(q, v, d) !== Math.round((q * v - d) * 100)) meioCentavo += 1;
    }
    // Controle: se a grade nunca separasse o exato do float ingênuo, a igualdade acima não provaria nada sobre a regra.
    expect(meioCentavo).toBeGreaterThan(0);
  });

  it('valor e soma: o mesmo byte nos dois, inclusive NaN para ausente', () => {
    for (const x of [1.005, -1.005, 30.22, 0, -0, 1e21, Number.NaN, Number.POSITIVE_INFINITY, 0.1 + 0.2]) {
      expect(Object.is(centavosDoValor(x), valorDoEdge(x)), `valor ${x}`).toBe(true);
    }
    const linhas: Array<readonly [number, number, number]> = [...grade(50)];
    expect(somaDasLinhasEmCentavos(linhas, (l) => l)).toBe(somaDoEdge(linhas, (l) => l));
    const comIlegivel = [...linhas, [Number.NaN, 1, 0] as const];
    expect(somaDasLinhasEmCentavos(comIlegivel, (l) => l)).toBeNaN();
    expect(somaDoEdge(comIlegivel, (l) => l)).toBeNaN();
  });

  it('a grade-contrato db/fixtures/centavos-grade.tsv: front e edge reproduzem a coluna de centavos que o SQL confere', () => {
    // Transitividade da paridade TS↔SQL: db/test-centavos-paridade.sh prova SQL(grade) = coluna 4 no PG17; aqui,
    // TS(grade) = coluna 4. Os operandos estão no texto de String(x), e Number(texto) devolve o mesmo double.
    const linhas = readFileSync(resolve(RAIZ, 'db/fixtures/centavos-grade.tsv'), 'utf8').trim().split('\n');
    expect(linhas.length).toBeGreaterThan(6800);
    for (const linha of linhas) {
      const [q, v, d, c] = linha.split('\t');
      const triplo = [Number(q), Number(v), Number(d)] as const;
      expect(String(triplo[0]) + String(triplo[1]) + String(triplo[2]), linha).toBe(q + v + d);
      expect(centavosDaLinhaExata(...triplo), linha).toBe(Number(c));
      expect(linhaDoEdge(...triplo), linha).toBe(Number(c));
    }
  });

  it('a grade commitada é a que o gerador produz hoje (regenerar sem mudar o helper não muda o arquivo)', async () => {
    const { gerarGrade } = await import('../../../../scripts/gerar-grade-centavos');
    expect(gerarGrade()).toBe(readFileSync(resolve(RAIZ, 'db/fixtures/centavos-grade.tsv'), 'utf8'));
  });

  it('os P0 do Codex dão no front o número do round(numeric,2) do Postgres', () => {
    expect(centavosDaLinhaExata(1.0229, 1.080262)).toBe(110);
    expect(centavosDaLinhaExata(1.5, 2.01)).toBe(302);
    expect(centavosDaLinhaExata(3, 10.075)).toBe(3023);
    expect(centavosDaLinhaExata(1.003, 1.6999)).toBe(170);
    expect(centavosDaLinhaExata(1, 0.005, 0.01)).toBe(-1);
    expect(somaDasLinhasEmCentavos([[2, 10.0026], [1, 9.9974]] as const, (l) => l)).toBe(3001);
  });
});
