import { describe, it, expect, vi, beforeEach } from 'vitest';

// Fake da RPC que REGISTRA a chamada: o contrato é o NOME da RPC e do argumento (a migration
// `finalizar_conferencia(p_nfe_id uuid)`), e o desfecho vem do banco, nunca da tela.
const chamadas: { fn: string; args: unknown }[] = [];
let resposta: { data: unknown; error: { code?: string; message: string } | null } = { data: 'conferido', error: null };

const fila: { kind: string; variables: unknown; userId?: string }[] = [];
vi.mock('@/lib/offline-queue', () => ({
  // Só a leitura de QUALQUER dono existe no fake: se o serviço voltar a filtrar por dono, o import quebra.
  getQueuedByKindDeQualquerDono: (kind: string) => fila.filter((m) => m.kind === kind),
}));

vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    rpc: (fn: string, args: unknown) => {
      chamadas.push({ fn, args });
      return Promise.resolve(resposta);
    },
  },
}));

import { finalizarConferencia, pendenciasOfflineDaNf } from '../recebimento-finalizar';

beforeEach(() => {
  chamadas.length = 0;
  fila.length = 0;
  resposta = { data: 'conferido', error: null };
});

describe('finalizarConferencia', () => {
  it('chama a RPC com o id da NF e o desfecho que a TELA mostrou, e devolve o desfecho do banco', async () => {
    resposta = { data: 'divergencia', error: null };
    await expect(finalizarConferencia('nfe-1', 'divergencia')).resolves.toBe('divergencia');
    expect(chamadas).toStrictEqual([{ fn: 'finalizar_conferencia', args: { p_nfe_id: 'nfe-1', p_desfecho_esperado: 'divergencia' } }]);
  });

  it('a conferência mudou no banco (REC24): recusa, nunca segue para a efetivação', async () => {
    resposta = { data: null, error: { code: 'REC24', message: 'a conferencia mudou' } };
    await expect(finalizarConferencia('nfe-1', 'divergencia')).rejects.toThrow('a conferência mudou desde que a tela foi carregada');
  });

  it('lock_timeout (55P03) vira frase, não erro cru', async () => {
    resposta = { data: null, error: { code: '55P03', message: 'canceling statement due to lock timeout' } };
    await expect(finalizarConferencia('nfe-1', 'conferido')).rejects.toThrow('outra operação está mexendo nesta NF agora');
  });

  it('conferência incompleta (REC23) vira frase para o conferente, com o texto do banco', async () => {
    resposta = { data: null, error: { code: 'REC23', message: 'conferencia nao finalizada: incompleta: 1 de 2 itens' } };
    await expect(finalizarConferencia('nfe-1', 'conferido')).rejects.toThrow(
      'a conferência ainda não está completa (conferencia nao finalizada: incompleta: 1 de 2 itens)',
    );
  });

  it('efetivação em andamento (REC21) é dita como tal', async () => {
    resposta = { data: null, error: { code: 'REC21', message: 'efetivacao em andamento' } };
    await expect(finalizarConferencia('nfe-1', 'conferido')).rejects.toThrow('há uma efetivação em andamento nesta NF');
  });

  it('resposta fora do contrato NÃO é sucesso (ausente ≠ conferido)', async () => {
    resposta = { data: null, error: null };
    await expect(finalizarConferencia('nfe-1', 'conferido')).rejects.toThrow('resposta inesperada ao finalizar: null');
  });
});

describe('pendenciasOfflineDaNf', () => {
  it('conta contagem e divergência DESTA NF de QUALQUER conferente (CT-e e outra NF não contam)', () => {
    fila.push(
      { kind: 'recebimento.confirm-unit', variables: { nfeId: 'nfe-1' }, userId: 'a' },
      { kind: 'recebimento.report-divergencia', variables: { nfeId: 'nfe-1' }, userId: 'b' },
      { kind: 'recebimento.confirm-unit', variables: { nfeId: 'nfe-2' }, userId: 'a' },
      { kind: 'recebimento.add-cte', variables: { nfeId: 'nfe-1' }, userId: 'a' },
    );
    expect(pendenciasOfflineDaNf('nfe-1')).toBe(2);
    expect(pendenciasOfflineDaNf('nfe-3')).toBe(0);
  });
});
