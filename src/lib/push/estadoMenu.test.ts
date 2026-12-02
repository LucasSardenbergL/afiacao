import { describe, expect, it } from 'vitest';
import { descreverPushNoMenu } from './estadoMenu';

describe('descreverPushNoMenu', () => {
  it('só o estado "pronto" deixa ativar pelo clique', () => {
    expect(descreverPushNoMenu('pronto')).toEqual({ rotulo: 'Ativar notificações', detalhe: null, podeAtivar: true });
    for (const s of ['ativo', 'negado', 'ios_precisa_instalar', 'unsupported', 'carregando'] as const) {
      expect(descreverPushNoMenu(s).podeAtivar).toBe(false);
    }
  });
  it('bloqueado e iPhone sem instalar explicam o que fazer (o card de /meu-dia simplesmente sumia)', () => {
    expect(descreverPushNoMenu('negado').detalhe).toContain('configurações do site');
    expect(descreverPushNoMenu('ios_precisa_instalar').detalhe).toContain('Tela de Início');
  });
  it('ativo diz que vale para este aparelho', () => {
    expect(descreverPushNoMenu('ativo')).toEqual({ rotulo: 'Notificações ativas', detalhe: 'neste aparelho', podeAtivar: false });
  });
});
