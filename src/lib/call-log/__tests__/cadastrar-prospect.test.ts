import { describe, it, expect, vi, beforeEach } from 'vitest';

const { estado } = vi.hoisted(() => ({
  estado: { resposta: { data: null, error: null } as unknown, lancar: false, chamadas: [] as [string, unknown][] },
}));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    rpc: (fn: string, args: unknown) => {
      if (estado.lancar) throw new Error('rede');
      estado.chamadas.push([fn, args]);
      return { range: (de: number, ate: number) => { estado.chamadas.push(['range', [de, ate]]); return Promise.resolve(estado.resposta); } };
    },
  },
}));

import { cadastrarProspectDaLigacao } from '../cadastrar-prospect';

beforeEach(() => {
  estado.resposta = { data: [{ prospect_id: 'p1', novo: true, linhas: 2 }], error: null };
  estado.lancar = false;
  estado.chamadas = [];
});

describe('cadastrarProspectDaLigacao (3.5)', () => {
  it('manda só id da ligação, nome e empresa (o telefone é lido no servidor)', async () => {
    expect(await cadastrarProspectDaLigacao({ callId: 'r1', nome: ' João ', empresa: ' ACME ' }))
      .toEqual({ ok: true, prospectId: 'p1', novo: true, linhas: 2 });
    expect(estado.chamadas).toEqual([
      ['telefonia_cadastrar_prospect', { p_call_id: 'r1', p_nome: 'João', p_empresa: 'ACME' }],
      ['range', [0, 0]],
    ]);
  });

  it('empresa vazia não vai (o servidor grava null)', async () => {
    await cadastrarProspectDaLigacao({ callId: 'r1', nome: 'João', empresa: '  ' });
    expect(estado.chamadas[0][1]).toEqual({ p_call_id: 'r1', p_nome: 'João' });
  });

  it('número de cliente (TP005) → mensagem que manda associar', async () => {
    estado.resposta = { data: null, error: { code: 'TP005', message: 'NUMERO_DE_CLIENTE' } };
    const r = await cadastrarProspectDaLigacao({ callId: 'r1', nome: 'João', empresa: null });
    expect(r).toMatchObject({ ok: false, codigo: 'TP005' });
    expect(r.ok === false && r.mensagem).toContain('associar');
  });

  it('código desconhecido → mensagem do servidor, nunca sucesso', async () => {
    estado.resposta = { data: null, error: { code: 'XX000', message: 'boom' } };
    expect(await cadastrarProspectDaLigacao({ callId: 'r1', nome: 'João', empresa: null }))
      .toEqual({ ok: false, codigo: 'XX000', mensagem: 'boom' });
  });

  it('resposta vazia (sem a linha de retorno) é falha: não há prova de gravação', async () => {
    estado.resposta = { data: [], error: null };
    expect(await cadastrarProspectDaLigacao({ callId: 'r1', nome: 'João', empresa: null }))
      .toMatchObject({ ok: false, codigo: 'sem_retorno' });
  });

  it('exceção vira ok:false', async () => {
    estado.lancar = true;
    expect(await cadastrarProspectDaLigacao({ callId: 'r1', nome: 'João', empresa: null }))
      .toMatchObject({ ok: false, codigo: 'excecao' });
  });
});
