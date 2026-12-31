import { describe, expect, it } from 'vitest';
import { passaNoFiltro, situacaoEntrada, textoMensagem, textoMotivo, textoPendencia, textoQuantidade } from './rotulos';
import { lerFila, type EntradaFila, type MensagemFila } from './tipos';

const e = (p: Partial<EntradaFila>): EntradaFila => ({
  id: 'e', estado: 'processada', resultado: 'pedido', motivo: null, primeira_mensagem_em: '', ultima_mensagem_em: '', telefone_final: '0001',
  contato_nome: null, cliente: null, mensagens: [], rascunhos: [], sem_empresa: [], ...p,
});
const m = (p: Partial<MensagemFila>): MensagemFila => ({ id: 'm', type: 'text', body: null, transcript: null, tem_midia: false, em: '', ...p });

describe('rótulos da fila', () => {
  it('situação de cada resultado', () => {
    expect(situacaoEntrada(e({})).texto).toBe('Pedido');
    expect(situacaoEntrada(e({ resultado: 'incerto', motivo: 'midia_parcial' }))).toEqual({
      texto: 'Veja esta mensagem', tom: 'warning', detalhe: 'uma parte da mensagem é um arquivo que o agente não lê',
    });
    expect(situacaoEntrada(e({ resultado: 'nao_lida', motivo: 'cota_negada' })).tom).toBe('error');
    expect(situacaoEntrada(e({ estado: 'coletando', resultado: null })).texto).toBe('Aguardando leitura');
  });
  it('pedido cuja releitura falhou não passa por pedido em dia', () => {
    const x = e({ motivo: 'tentativas_esgotadas' });
    expect(situacaoEntrada(x).texto).toBe('Pedido, mas a última mensagem não foi lida');
    expect(passaNoFiltro(x, 'nao_lidas')).toBe(true);
    for (const resultado of ['incerto', 'nao_pedido'] as const) {
      const y = e({ resultado, motivo: 'modelo_falhou' });
      expect(situacaoEntrada(y).texto).toBe('A última mensagem não foi lida');
      expect(passaNoFiltro(y, 'nao_lidas')).toBe(true);
    }
    expect(passaNoFiltro(e({ resultado: 'incerto', motivo: 'midia_parcial' }), 'nao_lidas')).toBe(false);
  });
  it('todo motivo do banco tem texto; o desconhecido não vaza o código', () => {
    for (const c of ['cota_negada', 'transcricao_vazia', 'transcricao_falhou', 'midia_nao_suportada', 'midia_nao_baixada', 'midia_parcial',
      'modelo_falhou', 'saida_invalida', 'tentativas_esgotadas', 'sem_leitura_no_prazo', 'agente_desligado']) {
      expect(textoMotivo(c)).not.toBe('motivo não identificado');
    }
    expect(textoMotivo('novo_codigo')).toBe('motivo não identificado');
  });
  it('quantidade: a dita, a sugerida e nenhuma', () => {
    expect(textoQuantidade({ quantidade: 1234.5, quantidade_sugerida: null })).toBe('1.234,5');
    expect(textoQuantidade({ quantidade: 0.0004, quantidade_sugerida: null })).toBe('0,0004');
    expect(textoQuantidade({ quantidade: 0, quantidade_sugerida: null })).toBe('quantidade ilegível, veja a mensagem');
    expect(textoQuantidade({ quantidade: null, quantidade_sugerida: null })).toBe('sem quantidade');
  });
  it('pendência sem candidatos nas duas contas não inventa a segunda', () => {
    const l = { id: 'l', trecho: null, quantidade: null, quantidade_sugerida: null, candidatos: [{ empresa: 'oben', codigo: 'P', descricao: null }] };
    expect(textoPendencia({ ...l, pendencia: 'empresa' })).toBe('falta decidir a empresa');
    expect(textoPendencia({ ...l, pendencia: 'sem_candidato' })).toBe('não achei no cadastro');
  });
  it('mensagem de mídia diz o que é', () => {
    expect(textoMensagem(m({ type: 'audio', transcript: 'manda 5' }))).toBe('Áudio: manda 5');
    expect(textoMensagem(m({ type: 'audio' }))).toBe('Áudio sem transcrição');
    expect(textoMensagem(m({ type: 'system', body: 'tabela.pdf' }))).toBe('Arquivo: tabela.pdf');
    expect(textoMensagem(m({ body: '  ' }))).toBe('Mensagem sem texto');
  });
  it('o erro de forma diz o campo, não o conteúdo', () => {
    expect(() => lerFila({ config: { ativo: 'texto do cliente', modo: 'sombra' } })).toThrow('Resposta inesperada da fila (config.ativo)');
  });
});
