// Vocabulário de `blocked` edge ↔ front (revisão final /sales, P1). A edge `alterar_pedido` ganhou
// `cfop_ambiguo` na leva 7 e o front não: a recusa caía em desfecho desconhecido ("recarregue e salve de
// novo") e o motivo nunca aparecia. Este teste lê a edge como TEXTO e exige que TODO `blocked` que o case
// `alterar_pedido` pode devolver esteja no vocabulário do front — o próximo valor novo fica vermelho aqui.
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { BLOQUEIOS_COM_MOTIVO, RECUSAS_ANTES_DO_OMIE } from '../recusasEdicao';

const dir = resolve(process.cwd(), 'supabase/functions/omie-vendas-sync');
const index = readFileSync(resolve(dir, 'index.ts'), 'utf8');
const edicaoOmie = readFileSync(resolve(dir, 'edicao-omie.ts'), 'utf8');

function blocoAlterarPedido(): string {
  const ini = index.indexOf('      case "alterar_pedido": {');
  if (ini < 0) throw new Error('VOCAB_SEM_CASE_ALTERAR_PEDIDO');
  const fim = index.indexOf('\n      case "', ini + 10);
  if (fim < 0) throw new Error('VOCAB_SEM_FIM_DO_CASE');
  return index.slice(ini, fim);
}

/** `bloqueio` que as funções de ./edicao-omie.ts podem devolver: o union `BloqueioEdicao` + literais. */
function bloqueiosDeEdicaoOmie(): Set<string> {
  const union = edicaoOmie.match(/type BloqueioEdicao =([^;]+);/);
  if (!union) throw new Error('VOCAB_SEM_UNION_BLOQUEIO_EDICAO');
  const s = new Set<string>([...union[1].matchAll(/"([a-z_]+)"/g)].map((m) => m[1]));
  // TODO `bloqueio:` do módulo (valor ou tipo, ex. `RecusaDaPosse`) é literal, união de literais ou o union acima.
  // Qualquer outra forma (ternário, constante, variável) falha alto — nunca passa verde com valor que não enxerga.
  for (const m of edicaoOmie.matchAll(/\bbloqueio: ([^;,}\n]+)/g)) {
    const expr = m[1].trim();
    if (expr === 'BloqueioEdicao') continue;
    if (!/^"[a-z_]+"( \| "[a-z_]+")*$/.test(expr)) throw new Error(`VOCAB_FORMA_DESCONHECIDA (edicao-omie.ts): bloqueio: ${expr}`);
    for (const l of expr.matchAll(/"([a-z_]+)"/g)) s.add(l[1]);
  }
  return s;
}

function vocabularioDaEdge(): Set<string> {
  const bloco = blocoAlterarPedido();
  const vocab = new Set<string>();
  let viaVeredito = false;
  for (const m of bloco.matchAll(/\bblocked: ([^,}]+)/g)) {
    const expr = m[1].trim();
    const literal = expr.match(/^"([a-z_]+)"$/);
    if (literal) vocab.add(literal[1]);
    else if (/^[A-Za-z]+\.bloqueio$/.test(expr)) viaVeredito = true;
    // Forma nova (variável solta, ternário…): o teste não sabe enumerá-la — falha alto, nunca passa calado.
    else throw new Error(`VOCAB_FORMA_DESCONHECIDA: blocked: ${expr}`);
  }
  if (viaVeredito) for (const b of bloqueiosDeEdicaoOmie()) vocab.add(b);
  return vocab;
}

describe('vocabulário de blocked — alterar_pedido (edge) × useSalesOrderEdit (front)', () => {
  it('controle: a extração acha os valores que já se sabe que a edge devolve', () => {
    const edge = vocabularioDaEdge();
    for (const v of ['credito', 'tint_preco', 'atp', 'desconto_omie', 'gemeo_omie', 'edicao_em_curso', 'versao_ausente']) {
      expect(edge.has(v), v).toBe(true);
    }
  });

  it('todo blocked da edge é recusa conhecida pelo front (nada cai em desfecho desconhecido)', () => {
    const desconhecidos = [...vocabularioDaEdge()].filter((v) => !RECUSAS_ANTES_DO_OMIE.includes(v)).sort();
    expect(desconhecidos).toEqual([]);
  });

  it('o front não guarda recusa que a edge não devolve mais (lista morta)', () => {
    const edge = vocabularioDaEdge();
    expect(RECUSAS_ANTES_DO_OMIE.filter((v) => !edge.has(v)).sort()).toEqual([]);
  });

  it('cfop_ambiguo é recusa com motivo (a tela mostra o texto da edge)', () => {
    expect(vocabularioDaEdge().has('cfop_ambiguo')).toBe(true);
    expect(BLOQUEIOS_COM_MOTIVO).toContain('cfop_ambiguo');
    expect(BLOQUEIOS_COM_MOTIVO.filter((v) => !RECUSAS_ANTES_DO_OMIE.includes(v))).toEqual([]);
  });
});
