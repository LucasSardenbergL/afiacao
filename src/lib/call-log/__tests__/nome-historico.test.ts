import { describe, it, expect } from 'vitest';
import {
  resolverNomeDaLinha, donosPorTelefone, telefonesParaResolver,
  type ContextoNomes, type ResolucaoTelefone,
} from '../nome-historico';

const ctx = (p: {
  nomes?: Record<string, string>;
  res?: Record<string, ResolucaoTelefone>;
  donos?: Record<string, string>;
} = {}): ContextoNomes => ({
  nomesPorCliente: new Map(Object.entries(p.nomes ?? {})),
  resolucaoPorTelefone: new Map(Object.entries(p.res ?? {})),
  donoPorTelefone: new Map(Object.entries(p.donos ?? {})),
});

const linha = (p: Partial<{ customer_user_id: string | null; phone_normalized: string | null; display_name: string | null }> = {}) => ({
  customer_user_id: null, phone_normalized: '37999878190', display_name: null, ...p,
});

describe('resolverNomeDaLinha — ordem de resolução (D3)', () => {
  it('1. dono gravado na linha → nome do perfil, mesmo com display_name congelado diferente', () => {
    const n = resolverNomeDaLinha(linha({ customer_user_id: 'c1', display_name: 'Velho' }), ctx({ nomes: { c1: 'Marcenaria Um' } }));
    expect(n).toMatchObject({ rotulo: 'Marcenaria Um', fonte: 'cliente', customerUserId: 'c1', semDono: false });
  });

  it('2. outra linha do MESMO número já associada → esse dono, e a linha segue "sem dono" (associável)', () => {
    const n = resolverNomeDaLinha(linha(), ctx({ nomes: { c1: 'Marcenaria Um' }, donos: { '37999878190': 'c1' } }));
    expect(n).toMatchObject({ rotulo: 'Marcenaria Um', fonte: 'cliente', customerUserId: 'c1', semDono: true });
  });

  it('3a. RPC com dono único e contato → "Contato · Empresa"', () => {
    const n = resolverNomeDaLinha(linha(), ctx({
      nomes: { c2: 'Móveis Dois' },
      res: { '37999878190': { estado: 'ok', customerUserId: 'c2', candidatos: 1, contatoNome: 'Ana' } },
    }));
    expect(n).toMatchObject({ rotulo: 'Ana · Móveis Dois', fonte: 'cliente', customerUserId: 'c2', paraDiscagem: 'Ana · Móveis Dois' });
  });

  it('3b. RPC com vários donos → ambíguo, sem escolher cliente', () => {
    const n = resolverNomeDaLinha(linha(), ctx({ res: { '37999878190': { estado: 'ok', customerUserId: null, candidatos: 3, contatoNome: null } } }));
    expect(n).toMatchObject({ rotulo: 'Cliente (3 cadastros)', fonte: 'ambiguo', customerUserId: null });
  });

  it('3c. RPC sem dono e sem nome congelado → "Desconhecido", religar sem nome', () => {
    const n = resolverNomeDaLinha(linha(), ctx({ res: { '37999878190': { estado: 'ok', customerUserId: null, candidatos: 0, contatoNome: null } } }));
    expect(n).toMatchObject({ rotulo: 'Desconhecido', fonte: 'desconhecido', paraDiscagem: '' });
  });

  it('3d. RPC sem dono mas com display_name do instante → usa o congelado', () => {
    const n = resolverNomeDaLinha(linha({ display_name: 'Fulano' }), ctx({ res: { '37999878190': { estado: 'ok', customerUserId: null, candidatos: 0, contatoNome: null } } }));
    expect(n).toMatchObject({ rotulo: 'Fulano', fonte: 'congelado' });
  });

  it('4. RPC falhou → "Não identificado", NUNCA "Desconhecido" (ausente ≠ negativo)', () => {
    const n = resolverNomeDaLinha(linha(), ctx({ res: { '37999878190': { estado: 'erro' } } }));
    expect(n.fonte).toBe('erro');
    expect(n.rotulo).toBe('Não identificado');
  });

  it('carregando → não afirma nada', () => {
    const n = resolverNomeDaLinha(linha(), ctx());
    expect(n).toMatchObject({ fonte: 'carregando', rotulo: 'Identificando…', paraDiscagem: '' });
  });

  it('linha antiga anonimizada pela retenção (sem display_name/phone_raw) ainda resolve por phone_normalized', () => {
    const n = resolverNomeDaLinha(linha({ display_name: null }), ctx({
      nomes: { c2: 'Móveis Dois' },
      res: { '37999878190': { estado: 'ok', customerUserId: 'c2', candidatos: 1, contatoNome: null } },
    }));
    expect(n.rotulo).toBe('Móveis Dois');
  });

  it('linha expurgada (sem número, sem nome, sem dono) → "Sem número registrado", nunca "Identificando…" eterno', () => {
    const n = resolverNomeDaLinha(linha({ phone_normalized: null }), ctx());
    expect(n).toMatchObject({ rotulo: 'Sem número registrado', fonte: 'desconhecido', paraDiscagem: '' });
  });

  it('linha expurgada COM dono gravado → nome do cliente', () => {
    const n = resolverNomeDaLinha(linha({ phone_normalized: null, customer_user_id: 'c1' }), ctx({ nomes: { c1: 'Marcenaria Um' } }));
    expect(n.rotulo).toBe('Marcenaria Um');
  });

  it('dono sem nome visível → "Cliente", e religar não manda "Cliente" como nome', () => {
    const n = resolverNomeDaLinha(linha({ customer_user_id: 'cX' }), ctx());
    expect(n).toMatchObject({ rotulo: 'Cliente', paraDiscagem: '' });
  });
});

describe('donosPorTelefone / telefonesParaResolver', () => {
  const rows = [
    linha({ phone_normalized: '1', customer_user_id: null }),
    linha({ phone_normalized: '1', customer_user_id: 'c1' }),
    linha({ phone_normalized: '2' }),
    linha({ phone_normalized: '2' }),
    linha({ phone_normalized: null }),
  ];
  it('mapeia número → dono a partir de qualquer linha associada', () => {
    expect([...donosPorTelefone(rows)]).toEqual([['1', 'c1']]);
  });
  it('só pede a RPC para números distintos sem dono conhecido', () => {
    expect(telefonesParaResolver(rows)).toEqual(['2']);
  });
});
