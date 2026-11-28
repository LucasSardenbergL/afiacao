import { describe, it, expect } from 'vitest';
import {
  codigoClienteIdentifica, decidirRestore, rascunhoIdentificaCliente, resolverRestorePendente, type IdentidadeRascunho,
} from '../restore-rascunho';

const A = '11111111-1111-4111-8111-111111111111';
const B = '22222222-2222-4222-8222-222222222222';
const c = (codigo: number | null, userId: string | null = null): IdentidadeRascunho => ({ codigo, userId });

// Follow-up Codex P1 do #4068: rascunho de A restaurado sem cliente na tela não pode ir no pedido de B.
describe('decidirRestore — regra de sempre (rascunho sem titular)', () => {
  it('rascunho de A sem cliente na tela: ESPERA o cliente (não aplica o carrinho já)', () => {
    expect(decidirRestore(c(101), null)).toBe('esperarCliente');
  });
  it('rascunho de A com A na tela: aplica', () => {
    expect(decidirRestore(c(101), c(101))).toBe('aplicar');
  });
  it('rascunho de A com B na tela: recusa', () => {
    expect(decidirRestore(c(101), c(202))).toBe('recusar');
  });
  it('rascunho sem cliente: aplica como sempre (não há dono a esperar)', () => {
    expect(decidirRestore(c(null), null)).toBe('aplicar');
    expect(decidirRestore(c(null), c(202))).toBe('aplicar');
  });
  it('código 0 não identifica ninguém: não espera, mas o guard de códigos diferentes segue', () => {
    expect(decidirRestore(c(0), null)).toBe('aplicar');
    expect(decidirRestore(c(0), c(202))).toBe('recusar');
  });
  it('rascunho ANTIGO (sem titular) de 173 contra 0 na tela segue recusado — fail-closed', () => {
    expect(decidirRestore(c(173), c(0, A))).toBe('recusar');
  });
});

// Follow-up Codex do #4271: mesmo titular, 173 no rascunho e 0 na tela (aberto pelo 360).
describe('decidirRestore — por titular', () => {
  it('MESMO titular, 173 × 0: aplica', () => {
    expect(decidirRestore(c(173, A), c(0, A))).toBe('aplicar');
    expect(decidirRestore(c(0, A), c(173, A))).toBe('aplicar');
  });
  it('titulares diferentes: recusa — mesmo com o código igual', () => {
    expect(decidirRestore(c(173, A), c(173, B))).toBe('recusar');
    expect(decidirRestore(c(0, A), c(0, B))).toBe('recusar');
  });
  it('titular da tela ainda resolvendo e código 0: ESPERA (não recusa nem aplica no escuro)', () => {
    expect(decidirRestore(c(173, A), c(0, null))).toBe('esperarCliente');
  });
  it('titular da tela resolvendo mas dois códigos Omie REAIS diferentes: recusa', () => {
    expect(decidirRestore(c(173, A), c(202, null))).toBe('recusar');
  });
  it('MESMO titular com dois códigos Omie REAIS diferentes: recusa (dois cadastros — precisão > recall)', () => {
    expect(decidirRestore(c(173, A), c(202, A))).toBe('recusar');
  });
  it('rascunho {0, A} contra {173, titular resolvendo}: espera (não recusa o próprio dono)', () => {
    expect(decidirRestore(c(0, A), c(173, null))).toBe('esperarCliente');
  });
  it('rascunho só com titular (código 0) e tela vazia: espera o dono', () => {
    expect(decidirRestore(c(0, A), null)).toBe('esperarCliente');
  });
});

describe('resolverRestorePendente', () => {
  it('sem cliente selecionado: continua esperando', () => {
    expect(resolverRestorePendente(c(101), null)).toBe('esperar');
  });
  it('selecionou o cliente DO rascunho: aplica', () => {
    expect(resolverRestorePendente(c(101), c(101))).toBe('aplicar');
  });
  it('selecionou OUTRO cliente: descarta (o carrinho de A não entra no pedido de B)', () => {
    expect(resolverRestorePendente(c(101), c(202))).toBe('descartar');
  });
  it('mesmo titular com 0 na tela: aplica', () => {
    expect(resolverRestorePendente(c(173, A), c(0, A))).toBe('aplicar');
  });
  it('outro titular: descarta, mesmo com código igual', () => {
    expect(resolverRestorePendente(c(173, A), c(173, B))).toBe('descartar');
  });
  it('titular da seleção ainda chegando com código 0: espera', () => {
    expect(resolverRestorePendente(c(173, A), c(0, null))).toBe('esperar');
  });
  it('titular chegando mas código real diferente: descarta (outro cadastro)', () => {
    expect(resolverRestorePendente(c(173, A), c(202, null))).toBe('descartar');
  });
  it('mesmo titular com dois códigos REAIS diferentes: descarta', () => {
    expect(resolverRestorePendente(c(173, A), c(202, A))).toBe('descartar');
  });
  it('pendência {0, A} e seleção {173, titular chegando}: espera, sem toast de "outro cliente"', () => {
    expect(resolverRestorePendente(c(0, A), c(173, null))).toBe('esperar');
  });
  it('rascunho antigo (sem titular): só o código decide', () => {
    expect(resolverRestorePendente(c(173), c(173, B))).toBe('aplicar');
    expect(resolverRestorePendente(c(173), c(0, A))).toBe('descartar');
  });
});

describe('identificação', () => {
  it('só código positivo e finito identifica', () => {
    expect(codigoClienteIdentifica(101)).toBe(true);
    expect(codigoClienteIdentifica(0)).toBe(false);
    expect(codigoClienteIdentifica(-3)).toBe(false);
    expect(codigoClienteIdentifica(Number.NaN)).toBe(false);
    expect(codigoClienteIdentifica(null)).toBe(false);
    expect(codigoClienteIdentifica(undefined)).toBe(false);
  });
  it('rascunho identifica por código real OU por titular; string vazia não é titular', () => {
    expect(rascunhoIdentificaCliente(c(173))).toBe(true);
    expect(rascunhoIdentificaCliente(c(0, A))).toBe(true);
    expect(rascunhoIdentificaCliente(c(0, ''))).toBe(false);
    expect(rascunhoIdentificaCliente(c(null))).toBe(false);
  });
});
