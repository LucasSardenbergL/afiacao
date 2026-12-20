import { describe, it, expect } from 'vitest';
import {
  classificarPosicao,
  ehRuptura,
  consultaEstoque,
  lerFiltroEstoque,
  contagemOuNull,
  idadeDoSync,
} from '../estoque-ruptura';

describe('classificarPosicao — regra da Ruptura (spec 2026-12-13 A7)', () => {
  const ativo = (saldo: number | null) => classificarPosicao({ saldo, ativo: true, temCadastro: true });

  it('ativo com saldo 0 → ruptura; negativo → negativo (também ruptura)', () => {
    expect(ativo(0)).toBe('ruptura');
    expect(ativo(-2)).toBe('negativo');
    expect(ehRuptura(ativo(0))).toBe(true);
    expect(ehRuptura(ativo(-2))).toBe(true);
  });

  it('ativo com saldo positivo → ok (controle: não é ruptura)', () => {
    expect(ativo(3)).toBe('ok');
    expect(ehRuptura(ativo(3))).toBe(false);
  });

  it('saldo NULL → desconhecido, NUNCA ruptura (ausente ≠ zero)', () => {
    expect(ativo(null)).toBe('desconhecido');
    expect(ehRuptura(ativo(null))).toBe(false);
    expect(ativo(Number.NaN)).toBe('desconhecido');
  });

  it('inativo zerado NÃO é ruptura (o card antigo contava os 33 inativos de vendas)', () => {
    const s = classificarPosicao({ saldo: 0, ativo: false, temCadastro: true });
    expect(s).toBe('inativo');
    expect(ehRuptura(s)).toBe(false);
  });

  it('ativo null (flag ausente) não prova atividade → inativo', () => {
    expect(classificarPosicao({ saldo: 0, ativo: null, temCadastro: true })).toBe('inativo');
  });

  it('sem cadastro zerado NÃO é ruptura', () => {
    const s = classificarPosicao({ saldo: 0, ativo: undefined, temCadastro: false });
    expect(s).toBe('sem-cadastro');
    expect(ehRuptura(s)).toBe(false);
  });
});

describe('consultaEstoque — descrição da query server-side', () => {
  it('"todos" sem busca: sem inner (a posição sem cadastro continua na lista), sem filtro', () => {
    expect(consultaEstoque('todos', '')).toEqual({ produtoInner: false, saldo: null, ativo: null, buscaOr: null });
  });

  it('busca por código E descrição, pelo helper (metacaracteres do .or() saem)', () => {
    const c = consultaEstoque('todos', ' sel(ador), 5% ');
    expect(c.produtoInner).toBe(true);
    expect(c.buscaOr).toBe('codigo.ilike.%selador 5%,descricao.ilike.%selador 5%');
  });

  it('busca só de metacaracteres não vira match-all', () => {
    expect(consultaEstoque('todos', '*,()').buscaOr).toBeNull();
  });

  it('ruptura = saldo ≤ 0 E ativo=true (mesma regra do card)', () => {
    expect(consultaEstoque('ruptura', '')).toEqual({
      produtoInner: true,
      saldo: { op: 'lte', valor: 0 },
      ativo: true,
      buscaOr: null,
    });
  });

  it('desconhecido = saldo IS NULL (não eq 0)', () => {
    expect(consultaEstoque('desconhecido', '').saldo).toEqual({ op: 'is-null' });
  });

  it('zerado = eq 0; negativo = lt 0; inativo = ativo false com inner', () => {
    expect(consultaEstoque('zerado', '').saldo).toEqual({ op: 'eq', valor: 0 });
    expect(consultaEstoque('negativo', '').saldo).toEqual({ op: 'lt', valor: 0 });
    expect(consultaEstoque('inativo', '')).toMatchObject({ produtoInner: true, ativo: false, saldo: null });
  });

  it('filtro da URL fora do vocabulário cai em "todos"', () => {
    expect(lerFiltroEstoque('xyz')).toBe('todos');
    expect(lerFiltroEstoque(null)).toBe('todos');
    expect(lerFiltroEstoque('desconhecido')).toBe('desconhecido');
  });
});

describe('contagemOuNull — contagem ausente não vira 0', () => {
  it('null/undefined → null; número → número (inclusive 0 medido)', () => {
    expect(contagemOuNull(null)).toBeNull();
    expect(contagemOuNull(undefined)).toBeNull();
    expect(contagemOuNull(0)).toBe(0);
    expect(contagemOuNull(102)).toBe(102);
  });
});

describe('idadeDoSync', () => {
  const agora = Date.parse('2026-12-13T12:00:00Z');
  it('min / h / d, e null sem data', () => {
    expect(idadeDoSync('2026-12-13T11:55:00Z', agora)).toBe('há 5 min');
    expect(idadeDoSync('2026-12-13T09:00:00Z', agora)).toBe('há 3 h');
    expect(idadeDoSync('2026-12-01T12:00:00Z', agora)).toBe('há 12 d');
    expect(idadeDoSync(null, agora)).toBeNull();
    expect(idadeDoSync('lixo', agora)).toBeNull();
  });
});
