import { describe, expect, it } from 'vitest';
import {
  chaveTelefone, formatarTelefone, mensagemDeErroConsentimento, montarEvidencia, referenciaSuficiente,
} from '../consentimento-whatsapp';
import { aceitoEmIso } from '../ConsentimentoWhatsappCard';

// Espelho de private.whatsapp_consentimento_chave: os MESMOS casos de db/test-whatsapp-consentimento-unico.sh.
describe('chaveTelefone (espelho da chave do banco)', () => {
  it.each([
    ['+55 (37) 99999-1234', '37999991234'],
    ['(37) 99999-1234', '37999991234'],
    ['5537999991234', '37999991234'],
    ['005537999991234', '37999991234'],
    ['037 99999-1234', '37999991234'],
    ['(037) 99999-1234', '37999991234'],
    ['0 37 99999-1234', '37999991234'],
    ['019 3234-5678', '1932345678'], // tronco + DDD 19, nunca DDD '01' + 9
    ['037999991234', '37999991234'], // zero de tronco sem DDI sai
    ['(11) 3234-5678', '1132345678'],
    ['(37) 9999-1234', '3799991234'],
    ['(55) 3222-1234', '5532221234'],
    ['37 99999.1234', '37999991234'],
    ['tel:+5537999991234', '37999991234'],
  ])('%s → %s', (entrada, chave) => {
    expect(chaveTelefone(entrada)).toBe(chave);
  });

  it.each([
    '0037999991234', // DDI explícito que não é 55
    '+55 (01) 93234-5678', // zero depois do DDI não desloca o número para (19) 3234-5678
    '(04) 93234-5678', // zero DENTRO do DDD não é tronco: viraria o fixo (49) 3234-5678
    '04 93234-5678',
    '(01) 3234-5678',
    '+55 (04) 93234-5678',
    '5501932345678',
    '+55 (05) 93234-5678',
    '0055 01 93234-5678',
    '+33 9 87 65 43 21', // estrangeiro nunca vira DDD 33
    'tel:+33987654321', // '+' depois de prefixo continua sendo DDI
    '(+33) 9 87 65 43 21', // '+' dentro do parêntese continua sendo DDI
    '37 +5537999991234', // dígito antes do '+' é ambíguo
    '+55 +33 9 87 65 43 21', // dois '+' é ambíguo
    '(55) 3298-7654 ramal 321', // ramal não vira outro número
    '(55) 3199-8877 (204)', // ramal entre parênteses
    '(37) 9999-1234 2', // dígito solto no fim
    '(+55) 37 99999-1234', // formato fora do padrão: recusa em vez de adivinhar
    '(37) 89999-1234', // 11 dígitos sem o 9
    '(05) 99999-1234', // zero de tronco não inventa DDD
    '(59) 9999-1234', // DDD inexistente
    '1234',
    '',
  ])('%s → null', (entrada) => {
    expect(chaveTelefone(entrada)).toBeNull();
  });

  it('não inventa a variante do 9: fixo e celular são chaves distintas', () => {
    expect(chaveTelefone('(11) 3234-5678')).not.toBe(chaveTelefone('(11) 93234-5678'));
    expect(chaveTelefone('(11) 6123-4567')).not.toBe(chaveTelefone('(11) 96123-4567'));
  });
});

describe('formatação e evidência', () => {
  it('formata E.164 gravado pelo banco', () => {
    expect(formatarTelefone('+5537999991234')).toBe('(37) 99999-1234');
    expect(formatarTelefone('+551132345678')).toBe('(11) 3234-5678');
  });
  it('evidência = canal + referência, com o mínimo do banco', () => {
    expect(montarEvidencia(' Ficha assinada ', ' nº 12 ')).toBe('Ficha assinada — nº 12');
    expect(referenciaSuficiente('nº 1')).toBe(false);
    expect(referenciaSuficiente('ficha 12')).toBe(true);
  });
  it('traduz a SQLSTATE do conflito de telefone', () => {
    expect(mensagemDeErroConsentimento('23505')).toMatch(/já tem consentimento vigente/);
    expect(mensagemDeErroConsentimento('42501')).toMatch(/Sem permissão/);
  });
});

describe('aceitoEmIso (instante comprovado no horário de Brasília, nunca inventado)', () => {
  const agora = new Date(Date.UTC(2026, 11, 12, 18, 30)); // 15:30 em Brasília
  it('lê a data e hora no fuso de Brasília, independente do navegador', () => {
    expect(aceitoEmIso('2026-12-12T09:00', agora)).toBe('2026-12-12T12:00:00.000Z');
    expect(aceitoEmIso('2026-12-01T18:45', agora)).toBe('2026-12-01T21:45:00.000Z');
  });
  it('só a data (sem hora), futuro, data impossível ou malformado ⇒ null', () => {
    expect(aceitoEmIso('2026-12-12', agora)).toBeNull();
    expect(aceitoEmIso('2026-12-12T16:00', agora)).toBeNull();
    expect(aceitoEmIso('2026-02-30T10:00', agora)).toBeNull();
    expect(aceitoEmIso('12/12/2026 09:00', agora)).toBeNull();
  });
});
