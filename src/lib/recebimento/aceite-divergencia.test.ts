import { describe, it, expect } from 'vitest';
import { diferencasDoItem, lerPropostaAceite } from './aceite-divergencia';
import { interpretarRespostaEfetivacao } from './efetivacao-resposta';

const pedido = { nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: 'UN', conversao_status: 'conhecida', unidade_nfe: 'L', quantidade_nfe: 54, codigo_local_estoque: 12 };
const lido = { nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 2, cUnidadeEstoque: 'UN', cUnidadeNfe: 'L', nQtdeNFe: 54, codigoLocalEstoque: 12, cIgnorarItem: 'N', cNaoGerarMovEstoque: 'N' };
const proposta = (item: Record<string, unknown> = {}) => ({ impressao: 'a'.repeat(64), impressao_versao: 1, concluir_sem_desfecho: true, itens: [{ nSequencia: 1, pedido, lido, ...item }] });
const difs = (item: Record<string, unknown>) => diferencasDoItem(lerPropostaAceite(proposta(item))!.itens[0]);

describe('lerPropostaAceite — inteira ou nada', () => {
  it('lê a proposta da edge', () => {
    const p = lerPropostaAceite(proposta())!;
    expect(p.concluirSemDesfecho).toBe(true);
    expect([p.itens[0].pedido?.quantidade, p.itens[0].recebido?.quantidade]).toEqual([3, 2]);
  });
  it.each([
    ['ausente', undefined], ['sem itens', { ...proposta(), itens: [] }], ['impressão malformada', { ...proposta(), impressao: 'x' }],
    ['sem o aviso de desfecho', { ...proposta(), concluir_sem_desfecho: undefined }],
    ['quantidade nula', proposta({ lido: { ...lido, nQtdeRecebida: null } })], ['quantidade texto', proposta({ lido: { ...lido, nQtdeRecebida: '2' } })],
    ['movimento desconhecido', proposta({ lido: { ...lido, cNaoGerarMovEstoque: null } })], ['lado faltando sem dizer null', proposta({ lido: undefined })],
    ['os dois lados nulos', proposta({ pedido: null, lido: null })],
  ])('%s → sem proposta', (_n, v) => { expect(lerPropostaAceite(v)).toBeNull(); });
});

describe('diferencasDoItem', () => {
  it('igual, só com caixa diferente na unidade → nada', () => { expect(difs({ lido: { ...lido, nQtdeRecebida: 3, cUnidadeEstoque: 'un' } })).toEqual([]); });
  it('quantidade', () => { expect(difs({})).toEqual(['quantidade recebida']); });
  it('não consta no Omie, sem virar zero', () => { expect(difs({ lido: null })).toEqual(['não consta no Omie']); });
  it('item a mais que não movimentou estoque', () => {
    expect(difs({ pedido: null, lido: { ...lido, cNaoGerarMovEstoque: 'S' } })).toEqual(['não estava no pedido do app', 'NÃO movimentou estoque no Omie']);
  });
  it('local e quantidade da nota', () => {
    expect(difs({ lido: { ...lido, nQtdeRecebida: 3, codigoLocalEstoque: 13, nQtdeNFe: 50 } })).toEqual(['na nota: 50 L em vez de 54 L', 'local de estoque 13 em vez de 12']);
  });
});

describe('interpretarRespostaEfetivacao — aceite', () => {
  const http = (corpo: unknown) => ({ data: null, error: { message: 'non-2xx', context: new Response(JSON.stringify(corpo), { status: 502 }) } });
  it('a proposta chega pelo corpo do ≠2xx', async () => {
    const v = await interpretarRespostaEfetivacao(http({ success: false, modo: 'efetivacao_parcial', divergencias: ['seq 1'], aceite: proposta() }));
    expect(v.tipo === 'parcial' && v.aceite?.impressao).toBe('a'.repeat(64));
  });
  it('números novos chegam na recusa', async () => {
    const v = await interpretarRespostaEfetivacao(http({ success: false, modo: 'divergencia_mudou', erro: 'mudou', aceite: proposta() }));
    expect(v).toMatchObject({ tipo: 'falha', modo: 'divergencia_mudou', mensagem: 'mudou', aceite: { itens: [{ sequencia: 1 }] } });
  });
  it('proposta malformada não aparece', async () => {
    const v = await interpretarRespostaEfetivacao(http({ success: false, modo: 'efetivacao_parcial', erro: 'x', aceite: { impressao: 'x' } }));
    expect('aceite' in v).toBe(false);
  });
  it('aceite confirmado é sucesso; dentro de um ≠2xx, não', async () => {
    const corpo = { success: true, modo: 'divergencia_aceita' };
    expect((await interpretarRespostaEfetivacao({ data: corpo, error: null })).tipo).toBe('sucesso');
    expect((await interpretarRespostaEfetivacao(http(corpo))).tipo).toBe('falha');
  });
});
