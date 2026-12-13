import { describe, expect, it, vi } from 'vitest';
import { comandosLigar, discaveisDaCarteira } from '../comandos-ligar';

describe('discaveisDaCarteira (E4: Cmd-K só oferece o que dá para discar)', () => {
  it('fica só quem tem telefone visível e discável; número sai normalizado', () => {
    const r = discaveisDaCarteira([
      { user_id: 'c1', name: 'Marcenaria Silva', phone: '(37) 99999-1234' },
      { user_id: 'c2', name: 'Sem telefone', phone: null }, // null = fora da carteira/cobertura (view mascarada)
      { user_id: 'c3', name: 'Placeholder', phone: '99' },
      { user_id: 'c4', name: 'Sem DDD', phone: '3221-4455' },
    ]);
    expect(r).toEqual([
      { customerUserId: 'c1', nome: 'Marcenaria Silva', numero: '37999991234' },
      { customerUserId: 'c4', nome: 'Sem DDD', numero: '3732214455' },
    ]);
  });
});

describe('comandosLigar', () => {
  it('um comando por cliente, rótulo só com o NOME (telefone fora do texto da paleta)', () => {
    const cmds = comandosLigar([{ customerUserId: 'c1', nome: 'Marcenaria Silva', numero: '37999991234' }], vi.fn());
    expect(cmds).toHaveLength(1);
    expect(cmds[0].label).toBe('Ligar para Marcenaria Silva');
    expect(cmds[0].id).toBe('telefonia.ligar.c1');
    expect(JSON.stringify({ l: cmds[0].label, k: cmds[0].keywords, h: cmds[0].hint })).not.toContain('9999');
  });

  it('perform PREENCHE o discador (não disca) e fecha a paleta', () => {
    const onEscolher = vi.fn();
    const close = vi.fn();
    const alvo = { customerUserId: 'c1', nome: 'Marcenaria Silva', numero: '37999991234' };
    comandosLigar([alvo], onEscolher)[0].perform(close);
    expect(onEscolher).toHaveBeenCalledWith(alvo);
    expect(close).toHaveBeenCalled();
  });
});
