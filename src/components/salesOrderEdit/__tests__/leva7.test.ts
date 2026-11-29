// Leva 7 da revisão /sales (revisão final Fable, 2026-11-29) — o desfecho `recusada` (P2-4): o Omie RESPONDEU
// recusando a 1ª mutação da edição, nada mudou no ERP. A tela que perdeu a resposta pergunta ao banco pelo token
// e tem de ler isso como "não alterado" (recarregar é seguro), não como divergência que só um master tira.
import { describe, it, expect } from 'vitest';
import { desfechoDoEnvioPeloBanco } from '../envioEdicao';

describe('desfechoDoEnvioPeloBanco — leva 7', () => {
  it('recusada (fault definitivo do Omie) = nao_alterado', () => {
    expect(desfechoDoEnvioPeloBanco({ data: 'recusada', error: null })).toBe('nao_alterado');
  });
  it('controle: divergente e forma desconhecida seguem divergentes (fail-closed)', () => {
    expect(desfechoDoEnvioPeloBanco({ data: 'divergente', error: null })).toBe('divergente');
    expect(desfechoDoEnvioPeloBanco({ data: 'recusado', error: null })).toBe('divergente');
    expect(desfechoDoEnvioPeloBanco({ data: 'recusada', error: { message: 'x' } })).toBe('divergente');
  });
});
