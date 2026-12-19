import { describe, it, expect, vi, beforeEach } from 'vitest';

// Fake da RPC que REGISTRA a chamada: o contrato é o NOME da RPC e do argumento (a migration
// `finalizar_conferencia(p_nfe_id uuid)`), e o desfecho vem do banco, nunca da tela.
const chamadas: { fn: string; args: unknown }[] = [];
let resposta: { data: unknown; error: { code?: string; message: string } | null } = { data: 'conferido', error: null };

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    rpc: (fn: string, args: unknown) => {
      chamadas.push({ fn, args });
      return Promise.resolve(resposta);
    },
  },
}));

import { finalizarConferencia } from '../recebimento-finalizar';

beforeEach(() => {
  chamadas.length = 0;
  resposta = { data: 'conferido', error: null };
});

describe('finalizarConferencia', () => {
  it('chama a RPC do banco com o id da NF e devolve o desfecho DELE', async () => {
    resposta = { data: 'divergencia', error: null };
    await expect(finalizarConferencia('nfe-1')).resolves.toBe('divergencia');
    expect(chamadas).toStrictEqual([{ fn: 'finalizar_conferencia', args: { p_nfe_id: 'nfe-1' } }]);
  });

  it('conferência incompleta (REC23) vira frase para o conferente, com o texto do banco', async () => {
    resposta = { data: null, error: { code: 'REC23', message: 'conferencia nao finalizada: incompleta: 1 de 2 itens' } };
    await expect(finalizarConferencia('nfe-1')).rejects.toThrow(
      'a conferência ainda não está completa (conferencia nao finalizada: incompleta: 1 de 2 itens)',
    );
  });

  it('efetivação em andamento (REC21) é dita como tal', async () => {
    resposta = { data: null, error: { code: 'REC21', message: 'efetivacao em andamento' } };
    await expect(finalizarConferencia('nfe-1')).rejects.toThrow('há uma efetivação em andamento nesta NF');
  });

  it('resposta fora do contrato NÃO é sucesso (ausente ≠ conferido)', async () => {
    resposta = { data: null, error: null };
    await expect(finalizarConferencia('nfe-1')).rejects.toThrow('resposta inesperada ao finalizar: null');
  });
});
