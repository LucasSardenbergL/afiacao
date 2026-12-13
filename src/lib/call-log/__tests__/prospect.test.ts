import { describe, it, expect } from 'vitest';
import {
  resolverNomeDaLinha, telefonesParaResolver, podeCadastrarProspect, contarCandidatasProspect,
  type ContextoNomes, type ProspectNome,
} from '../nome-historico';

const ctx = (prospects: Record<string, ProspectNome | null> = {}, donos: Record<string, string> = {}): ContextoNomes => ({
  nomesPorCliente: new Map([['c1', 'Marcenaria Um']]),
  resolucaoPorTelefone: new Map(),
  donoPorTelefone: new Map(Object.entries(donos)),
  prospectsPorId: new Map(Object.entries(prospects)),
});

const linha = (p: Partial<{ customer_user_id: string | null; phone_normalized: string | null; display_name: string | null; prospect_id: string | null }> = {}) => ({
  customer_user_id: null, phone_normalized: '37999878190', display_name: null, prospect_id: null, ...p,
});

describe('nome da linha com prospect (Fase 3.5)', () => {
  it('prospect_id da própria linha → "Nome · Empresa", fonte prospect, segue associável', () => {
    const n = resolverNomeDaLinha(linha({ prospect_id: 'p1' }), ctx({ p1: { nome: 'João', empresa: 'ACME' } }));
    expect(n).toMatchObject({ rotulo: 'João · ACME', fonte: 'prospect', customerUserId: null, paraDiscagem: 'João · ACME', semDono: true });
  });

  it('sem empresa → só o nome', () => {
    expect(resolverNomeDaLinha(linha({ prospect_id: 'p1' }), ctx({ p1: { nome: 'João', empresa: null } })).rotulo).toBe('João');
  });

  it('anonimizado pela retenção → "Prospect (anonimizado)", sem nome para discagem', () => {
    const n = resolverNomeDaLinha(linha({ prospect_id: 'p1' }), ctx({ p1: null }));
    expect(n).toMatchObject({ rotulo: 'Prospect (anonimizado)', fonte: 'prospect', paraDiscagem: '' });
  });

  it('ainda não carregado → "Prospect" (nunca "Desconhecido")', () => {
    expect(resolverNomeDaLinha(linha({ prospect_id: 'p9' }), ctx()).rotulo).toBe('Prospect');
  });

  it('cliente gravado vence o prospect (prospect que virou cliente)', () => {
    const n = resolverNomeDaLinha(linha({ prospect_id: 'p1', customer_user_id: 'c1' }), ctx({ p1: { nome: 'João', empresa: null } }));
    expect(n).toMatchObject({ fonte: 'cliente', rotulo: 'Marcenaria Um' });
  });

  it('o prospect NÃO se espalha para outra linha do mesmo número (só o vínculo da própria linha)', () => {
    const n = resolverNomeDaLinha(linha(), ctx({ p1: { nome: 'João', empresa: null } }));
    expect(n.fonte).not.toBe('prospect');
  });

  it('linha com prospect não gasta chamada ao resolver', () => {
    expect(telefonesParaResolver([linha({ prospect_id: 'p1' })])).toEqual([]);
    expect(telefonesParaResolver([linha()])).toEqual(['37999878190']);
  });
});

describe('podeCadastrarProspect — só quando a RPC respondeu ninguém', () => {
  it.each(['desconhecido', 'congelado'] as const)('fonte %s com número → oferece', (fonte) => {
    expect(podeCadastrarProspect(linha(), { fonte })).toBe(true);
  });
  it.each(['ambiguo', 'erro', 'carregando', 'cliente', 'prospect'] as const)('fonte %s → não oferece', (fonte) => {
    expect(podeCadastrarProspect(linha(), { fonte })).toBe(false);
  });
  it('linha expurgada (sem número) → não oferece', () => {
    expect(podeCadastrarProspect(linha({ phone_normalized: null }), { fonte: 'desconhecido' })).toBe(false);
  });
  it('já tem prospect ou cliente → não oferece', () => {
    expect(podeCadastrarProspect(linha({ prospect_id: 'p1' }), { fonte: 'desconhecido' })).toBe(false);
    expect(podeCadastrarProspect(linha({ customer_user_id: 'c1' }), { fonte: 'desconhecido' })).toBe(false);
  });
});

describe('contarCandidatasProspect — denominador do sensor', () => {
  it('conta só linhas próprias, com número, sem cliente nem prospect', () => {
    const rows = [
      { ...linha(), farmer_id: 'u1' },
      { ...linha({ phone_normalized: null }), farmer_id: 'u1' },
      { ...linha({ prospect_id: 'p1' }), farmer_id: 'u1' },
      { ...linha({ customer_user_id: 'c1' }), farmer_id: 'u1' },
      { ...linha(), farmer_id: 'outra' },
    ];
    expect(contarCandidatasProspect(rows, 'u1')).toBe(1);
  });
});
