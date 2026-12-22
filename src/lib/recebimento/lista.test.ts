import { describe, it, expect } from 'vitest';
import { ordemPadrao, proximaAcao, idadeNaFila, filtroDeBusca, formatarDataEmissao, motivoEhAvisoReservado, paginaSeguinte, TAMANHO_PAGINA } from './lista';
import { STATUS_ABA_CONFERENCIA, STATUS_ABA_HISTORICO, STATUS_ABA_NFES } from './fila';

/** Spec 2026-12-13, Fase 0 · PR 0.4 — lista escalável do recebimento. */

describe('ordemPadrao — histórico mais recente primeiro, fila mais antiga primeiro', () => {
  it('aba Histórico → recentes (DESC): antes era ASC e o novo ficava no fim, além do teto', () => {
    expect(ordemPadrao(STATUS_ABA_HISTORICO)).toBe('recentes');
  });
  it('abas da fila → antigas (FIFO: a mais velha é a primeira a tratar)', () => {
    expect(ordemPadrao(STATUS_ABA_NFES)).toBe('antigas');
    expect(ordemPadrao(STATUS_ABA_CONFERENCIA)).toBe('antigas');
  });
  it('sem filtro (rota avulsa, tudo) → recentes; mistura de aberta e concluída → antigas', () => {
    expect(ordemPadrao(undefined)).toBe('recentes');
    expect(ordemPadrao([])).toBe('recentes');
    expect(ordemPadrao(['efetivado', 'pendente'])).toBe('antigas');
  });
});

describe('proximaAcao — o que fazer com a NF-e, em uma frase', () => {
  it.each([
    ['pendente', 'Conferir'],
    ['em_conferencia', 'Terminar conferência'],
    ['divergencia', 'Resolver divergência'],
    ['conferido', 'Efetivar'],
    ['falha_efetivacao', 'Reprocessar efetivação'],
    ['efetivacao_parcial', 'Reprocessar efetivação'],
  ])('%s → %s', (status, rotulo) => {
    expect(proximaAcao(status)).toBe(rotulo);
  });
  it('fechada ou fora da fila: nenhuma ação', () => {
    expect(proximaAcao('efetivado')).toBeNull();
    expect(proximaAcao('descartado')).toBeNull();
    expect(proximaAcao('status_desconhecido')).toBeNull();
  });
});

describe('idadeNaFila — dias desde a emissão, só para quem está na fila', () => {
  it('aberta com data → dias', () => {
    expect(idadeNaFila('pendente', '2026-12-10', '2026-12-13')).toBe(3);
    expect(idadeNaFila('falha_efetivacao', '2026-03-16', '2026-12-13')).toBe(272);
  });
  it('sem data → null (ausência, nunca 0 dias)', () => {
    expect(idadeNaFila('pendente', null, '2026-12-13')).toBeNull();
    expect(idadeNaFila('pendente', 'lixo', '2026-12-13')).toBeNull();
  });
  it('concluída → null: idade de fila não se aplica', () => {
    expect(idadeNaFila('efetivado', '2026-12-10', '2026-12-13')).toBeNull();
  });
});

describe('filtroDeBusca — nº, fornecedor, chave ou CNPJ, sem abrir injeção no .or()', () => {
  it('texto → ILIKE nas 4 colunas', () => {
    expect(filtroDeBusca('sayer')).toBe(
      'numero_nfe.ilike.%sayer%,razao_social_emitente.ilike.%sayer%,chave_acesso.ilike.%sayer%,cnpj_emitente.ilike.%sayer%',
    );
  });
  it('chave/CNPJ colados com pontuação ou espaço → só os dígitos', () => {
    expect(filtroDeBusca(' 12.345.678/0001-90 ')).toContain('cnpj_emitente.ilike.%12345678000190%');
    expect(filtroDeBusca('4226 1200 0000')).toContain('chave_acesso.ilike.%422612000000%');
  });
  it('vazio ou só metacaractere → null (sem filtro), nunca o match-all %%', () => {
    expect(filtroDeBusca('')).toBeNull();
    expect(filtroDeBusca('   ')).toBeNull();
    expect(filtroDeBusca('%,()*')).toBeNull();
  });
  it('tentativa de injetar cláusula é neutralizada', () => {
    const f = filtroDeBusca('x,id.gt.0') ?? '';
    expect(f.split(',')).toHaveLength(4);
    expect(f).not.toContain('id.gt.0,');
  });
});

describe('formatarDataEmissao — sem o fuso comer um dia', () => {
  it('data pura é formatada pelos próprios dígitos (new Date("2026-12-10") em SP vira 09/12)', () => {
    expect(formatarDataEmissao('2026-12-10')).toBe('10/12/2026');
    expect(formatarDataEmissao('2026-12-10T23:30:00-03:00')).toBe('10/12/2026');
  });
  it('ausente ou ilegível → "—"', () => {
    expect(formatarDataEmissao(null)).toBe('—');
    expect(formatarDataEmissao('ontem')).toBe('—');
  });
});

describe('paginaSeguinte — paginação por .range sem teto silencioso', () => {
  it('página cheia → pede a próxima; incompleta → acabou', () => {
    expect(paginaSeguinte(TAMANHO_PAGINA, 1)).toBe(1);
    expect(paginaSeguinte(TAMANHO_PAGINA, 3)).toBe(3);
    expect(paginaSeguinte(TAMANHO_PAGINA - 1, 3)).toBeUndefined();
    expect(paginaSeguinte(0, 1)).toBeUndefined();
  });
});

describe('motivoEhAvisoReservado (1.5-C2b-i P2.6)', () => {
  it('prefixo reservado, com ou sem a marca de recebida vista → aviso inteiro', () => {
    for (const m of [
      'concluir_recebimento: NÃO receba manualmente no Omie — o app pediu a conclusão desta NF; use "Já recebida no Omie?" para confirmar',
      'alterar_etapa: NÃO receba manualmente no Omie — o app está escrevendo esta NF; se parar, use Reprocessar',
      '[o Omie já mostrou esta NF recebida] alterar_recebimento: NÃO receba manualmente no Omie',
      'leitura_regressiva: o Omie já mostrou esta NF recebida antes e agora não mostra',
      'retomada_encerrada: o app NÃO escreve mais nesta NF',
      'ler_ledger: não consegui ler o histórico desta NF',
    ]) expect(motivoEhAvisoReservado(m)).toBe(true);
  });
  it('controle: motivo comum, nulo, ou prefixo no MEIO do texto → corta como sempre', () => {
    for (const m of [null, undefined, '', 'reconsulta: quantidade diverge', 'gate: status inválido', 'erro citando concluir_recebimento: no meio']) {
      expect(motivoEhAvisoReservado(m)).toBe(false);
    }
  });
});
