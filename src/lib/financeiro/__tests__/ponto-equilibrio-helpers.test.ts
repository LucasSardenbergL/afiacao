import { describe, it, expect } from 'vitest';
import {
  pontoEquilibrio,
  somaCodigosPorPrefixo,
  despesasNoDRE,
  type MesDRE,
  type TipoCusto,
} from '../ponto-equilibrio-helpers';

// ── Fábrica de meses (DRY). Um mês uniforme: receita 100, CMV 60 (variável), aluguel 25 (fixo).
// Reconciliação bate: Σ(despesas)=85 = cmv(60)+op(25). ──────────────────────────────────────
function mesUniforme(ano: number, mes: number, over: Partial<MesDRE> = {}): MesDRE {
  return {
    ano,
    mes,
    receita_bruta: 100,
    deducoes_col: 0,
    despesas: { '2.01.01': 60, '2.04.01': 25 }, // Compras p/ Revenda, Aluguel
    linha_cmv: 60,
    linha_operacionais: 25,
    linha_administrativas: 0,
    linha_comerciais: 0,
    linha_financeiras: 0,
    ...over,
  };
}
const doze = (over?: (mes: number) => Partial<MesDRE>): MesDRE[] =>
  Array.from({ length: 12 }, (_, i) => mesUniforme(2025, i + 1, over?.(i + 1)));

const CLASS: Record<string, TipoCusto> = { '2.01.01': 'variavel', '2.04.01': 'fixo' };

describe('pontoEquilibrio — caminho feliz', () => {
  it('fixos 300 + MC% 40% → PE 750, margem de segurança 37,5%', () => {
    // receita TTM 1200, variáveis 720, fixos 300; MC% = 480/1200 = 0,40; PE = 300/0,40 = 750
    const r = pontoEquilibrio({ meses: doze(), classificacao: CLASS });
    expect(r.motivo).toBe('ok');
    expect(r.pe_receita).toBeCloseTo(750, 2);
    expect(r.mc_pct).toBeCloseTo(0.4, 4);
    expect(r.custos_fixos).toBeCloseTo(300, 2);
    expect(r.custos_variaveis).toBeCloseTo(720, 2);
    expect(r.margem_seguranca_pct).toBeCloseTo(0.375, 4);
    expect(r.cobertura_pct).toBeCloseTo(1, 4);
    expect(r.periodo_label).toBe('jan/2025–dez/2025');
  });
});

describe('pontoEquilibrio — nao_operacional (delta): exclui do PE, reporta, NÃO puxa inconclusivo', () => {
  // receita 100/mês; CMV 60 (variável), aluguel 15 (fixo), "Pagto Empréstimos" 25 (nao_operacional).
  // Linhas: cmv=60, op=40 (15+25 lumpados). Σdespesas=100 = 100 ✓.
  const mesNaoOp = (): Partial<MesDRE> => ({
    despesas: { '2.01.01': 60, '2.04.01': 15, '2.05.03': 25 },
    linha_cmv: 60,
    linha_operacionais: 40,
  });
  const CLASS_NAOOP: Record<string, TipoCusto> = {
    '2.01.01': 'variavel',
    '2.04.01': 'fixo',
    '2.05.03': 'nao_operacional',
  };

  it('o principal de empréstimo NÃO entra em custos_fixos; PE = 180/0,40 = 450', () => {
    const r = pontoEquilibrio({ meses: doze(mesNaoOp), classificacao: CLASS_NAOOP });
    expect(r.motivo).toBe('ok');
    expect(r.custos_fixos).toBeCloseTo(180, 2); // 15*12 — SEM os 300 de empréstimo
    expect(r.pe_receita).toBeCloseTo(450, 2);
  });

  it('reporta o excluído (disclosure E3): TTM 300, recente 25, share 25%', () => {
    const r = pontoEquilibrio({ meses: doze(mesNaoOp), classificacao: CLASS_NAOOP });
    expect(r.excluido_nao_operacional_ttm).toBeCloseTo(300, 2);
    expect(r.excluido_nao_operacional_recente).toBeCloseTo(25, 2);
    expect(r.nao_operacional_share_pct).toBeCloseTo(0.25, 4); // 300/1200 despesas
  });

  it('nao_operacional conta como classificado → cobertura 100%, não inconclusivo', () => {
    const r = pontoEquilibrio({ meses: doze(mesNaoOp), classificacao: CLASS_NAOOP });
    expect(r.cobertura_pct).toBeCloseTo(1, 4);
    expect(r.motivo).not.toBe('inconclusivo');
  });
});

describe('pontoEquilibrio — degradação honesta (motivo, sem número)', () => {
  it('sem meses → sem_dados', () => {
    const r = pontoEquilibrio({ meses: [], classificacao: CLASS });
    expect(r.motivo).toBe('sem_dados');
    expect(r.pe_receita).toBeNull();
  });

  it('receita TTM ≤ 0 → sem_receita', () => {
    const r = pontoEquilibrio({ meses: doze(() => ({ receita_bruta: 0 })), classificacao: CLASS });
    expect(r.motivo).toBe('sem_receita');
    expect(r.pe_receita).toBeNull();
  });

  it('variáveis ≥ receita (MC% ≤ 0) → mc_negativa (perde em cada real; PE não existe)', () => {
    // CMV 120 > receita 100. Σdespesas=120=cmv120. cobertura 100%.
    const mc = (): Partial<MesDRE> => ({ despesas: { '2.01.01': 120 }, linha_cmv: 120, linha_operacionais: 0 });
    const r = pontoEquilibrio({ meses: doze(mc), classificacao: { '2.01.01': 'variavel' } });
    expect(r.motivo).toBe('mc_negativa');
    expect(r.pe_receita).toBeNull();
  });

  it('código material não classificado → inconclusivo (NÃO vira fixo conservador)', () => {
    // 2.05.03=25 (29% das despesas) sem classificação → cobertura 71% < 95%.
    const inc = (): Partial<MesDRE> => ({
      despesas: { '2.01.01': 60, '2.05.03': 25 },
      linha_cmv: 60,
      linha_operacionais: 25,
    });
    const r = pontoEquilibrio({ meses: doze(inc), classificacao: { '2.01.01': 'variavel' } });
    expect(r.motivo).toBe('inconclusivo');
    expect(r.pe_receita).toBeNull();
  });

  it('cobertura OK (96,6%) mas código > 2% da RECEITA não classificado → inconclusivo (isola o gatilho por receita)', () => {
    // 2.05.03=3/mês: 3,4% das despesas (<5%, cobertura 96,6% ≥ 95%) MAS 3% da receita (>2%) → inconclusivo.
    const rec = (): Partial<MesDRE> => ({
      despesas: { '2.01.01': 60, '2.04.01': 25, '2.05.03': 3 },
      linha_cmv: 60,
      linha_operacionais: 28,
    });
    const r = pontoEquilibrio({ meses: doze(rec), classificacao: CLASS });
    expect(r.motivo).toBe('inconclusivo');
    expect(r.cobertura_pct!).toBeGreaterThan(0.95); // prova que NÃO foi a cobertura que disparou
  });

  it("código 'misto' material (>5% despesas) → custo_misto_material", () => {
    const mi = (): Partial<MesDRE> => ({
      despesas: { '2.01.01': 60, '2.01.02': 25 },
      linha_cmv: 60,
      linha_operacionais: 25,
    });
    const r = pontoEquilibrio({
      meses: doze(mi),
      classificacao: { '2.01.01': 'variavel', '2.01.02': 'misto' },
    });
    expect(r.motivo).toBe('custo_misto_material');
    expect(r.pe_receita).toBeNull();
  });

  it('Σdespesas ≠ linhas da DRE → snapshot_inconsistente (reconciliação fail-closed)', () => {
    // Σdespesas=85 mas linhas somam 110 (op=50). |85-110|/110 = 23% > 1%.
    const bad = (): Partial<MesDRE> => ({ linha_operacionais: 50 });
    const r = pontoEquilibrio({ meses: doze(bad), classificacao: CLASS });
    expect(r.motivo).toBe('snapshot_inconsistente');
    expect(r.pe_receita).toBeNull();
  });

  it('MC% mensal volátil (CV alto) → mc_instavel', () => {
    // Meses alternam CMV 40 / CMV 80 → MC% mensal 0,60 / 0,20 (CV 0,50 > 0,35). TTM MC% = 0,40.
    const vol = (mes: number): Partial<MesDRE> => {
      const cmv = mes % 2 === 0 ? 80 : 40;
      return { despesas: { '2.01.01': cmv, '2.04.01': 25 }, linha_cmv: cmv, linha_operacionais: 25 };
    };
    const r = pontoEquilibrio({ meses: doze(vol), classificacao: CLASS });
    expect(r.motivo).toBe('mc_instavel');
    expect(r.pe_receita).toBeNull();
  });

  it('coluna deducoes preenchida (double-count) → deducoes_coluna_inesperada (delta-E5)', () => {
    // deducoes_col 10/mês → 120/1200 = 10% > 1%. O design pressupõe imposto no BALDE, não na coluna.
    const r = pontoEquilibrio({ meses: doze(() => ({ deducoes_col: 10 })), classificacao: CLASS });
    expect(r.motivo).toBe('deducoes_coluna_inesperada');
    expect(r.pe_receita).toBeNull();
  });

  it('despesa negativa material (sinal) → valor_negativo_inesperado (delta-E7)', () => {
    // Devolução -10 no JSON faria custos_variaveis += (-10) INFLAR a margem. Degrada, não adivinha.
    const neg = (): Partial<MesDRE> => ({
      despesas: { '2.01.01': 60, '2.09.01': -10 },
      linha_cmv: 60,
      linha_operacionais: -10,
    });
    const r = pontoEquilibrio({
      meses: doze(neg),
      classificacao: { '2.01.01': 'variavel', '2.09.01': 'variavel' },
    });
    expect(r.motivo).toBe('valor_negativo_inesperado');
    expect(r.pe_receita).toBeNull();
  });
});

describe('pontoEquilibrio — F3 v2: rateio de custo fixo compartilhado', () => {
  // Base: doze() → receita TTM 1200, variáveis 720, fixos 300, MC% 40%.
  const RAT = (valor_mensal: number) => ({ valor_mensal, origem: 'colacor_sc', rotulo: 'folha' });

  it('rateio presente soma ao fixo: valor 10/mês → fixos 420, PE 1050, margem 12,5%, MC% inalterada', () => {
    const r = pontoEquilibrio({ meses: doze(), classificacao: CLASS, custoCompartilhado: RAT(10) });
    expect(r.motivo).toBe('ok');
    expect(r.custos_fixos).toBeCloseTo(420, 2); // 300 + 10*12
    expect(r.pe_receita).toBeCloseTo(1050, 2); // 420 / 0,40
    expect(r.margem_seguranca_pct).toBeCloseTo(0.125, 4); // (1200-1050)/1200
    expect(r.mc_pct).toBeCloseTo(0.4, 4); // folha é FIXO — MC% não muda
    expect(r.custo_compartilhado_ttm).toBeCloseTo(120, 2);
    expect(r.custo_compartilhado_mensal).toBeCloseTo(10, 2);
    expect(r.custo_compartilhado_origem).toBe('colacor_sc');
    expect(r.can_show_break_even).toBe(true);
  });

  it('exige && ausente → custo_compartilhado_pendente; vela pe/margem MAS preserva mc_pct/custos_fixos/receita', () => {
    const r = pontoEquilibrio({ meses: doze(), classificacao: CLASS, exigeCustoCompartilhado: true });
    expect(r.motivo).toBe('custo_compartilhado_pendente');
    expect(r.pe_receita).toBeNull();
    expect(r.margem_seguranca_pct).toBeNull();
    expect(r.can_show_break_even).toBe(false);
    expect(r.mc_pct).toBeCloseTo(0.4, 4); // contexto verdadeiro preservado
    expect(r.custos_fixos).toBeCloseTo(300, 2); // fixo conhecido, SEM folha
    expect(r.receita_bruta_ttm).toBeCloseTo(1200, 2);
  });

  it('exige && valor 0 confirmado → ok; PE idêntico ao sem-rateio (750); custo_compartilhado_ttm 0', () => {
    const r = pontoEquilibrio({
      meses: doze(),
      classificacao: CLASS,
      exigeCustoCompartilhado: true,
      custoCompartilhado: RAT(0),
    });
    expect(r.motivo).toBe('ok');
    expect(r.pe_receita).toBeCloseTo(750, 2);
    expect(r.custo_compartilhado_ttm).toBe(0);
  });

  it('!exige && ausente → inalterado (não degrada, não soma)', () => {
    const r = pontoEquilibrio({ meses: doze(), classificacao: CLASS });
    expect(r.motivo).toBe('ok');
    expect(r.custos_fixos).toBeCloseTo(300, 2);
    expect(r.custo_compartilhado_ttm).toBe(0);
    expect(r.can_show_break_even).toBe(true);
  });

  it('exige && folha no snapshot da própria empresa (material) → custo_compartilhado_possivel_duplicidade; não soma', () => {
    const r = pontoEquilibrio({
      meses: doze(),
      classificacao: CLASS,
      exigeCustoCompartilhado: true,
      custoCompartilhado: RAT(10),
      custoCompartilhadoNoSnapshotTtm: 100, // > 5% de despesasTTM (1020*0,05=51)
    });
    expect(r.motivo).toBe('custo_compartilhado_possivel_duplicidade');
    expect(r.pe_receita).toBeNull();
    expect(r.can_show_break_even).toBe(false);
  });

  it('precedência: classificação incompleta E rateio ausente → inconclusivo (não pendente) + latente=true', () => {
    // 2.05.03=25 não classificado (29% despesas) → inconclusivo dispara antes do pendente.
    const inc = (): Partial<MesDRE> => ({
      despesas: { '2.01.01': 60, '2.05.03': 25 },
      linha_cmv: 60,
      linha_operacionais: 25,
    });
    const r = pontoEquilibrio({
      meses: doze(inc),
      classificacao: { '2.01.01': 'variavel' },
      exigeCustoCompartilhado: true,
    });
    expect(r.motivo).toBe('inconclusivo');
    expect(r.custo_compartilhado_pendente_latente).toBe(true);
  });

  it('somaCodigosPorPrefixo soma só os códigos do prefixo', () => {
    const meses: MesDRE[] = [
      {
        ano: 2025,
        mes: 1,
        receita_bruta: 100,
        deducoes_col: 0,
        despesas: { '2.03.01': 10, '2.03.07': 2, '2.01.01': 60 },
        linha_cmv: 60,
        linha_operacionais: 12,
        linha_administrativas: 0,
        linha_comerciais: 0,
        linha_financeiras: 0,
      },
    ];
    expect(somaCodigosPorPrefixo(meses, ['2.03'])).toBeCloseTo(12, 2); // 10+2, ignora 2.01.01
  });
});

// ── DRE fase 2: universo do PE pela composição do PRÓPRIO snapshot ─────────────────────────────
// Mês fase 2: receita 100; CP = CMV 60 + aluguel 25 + ICMS 5 (ded_icms) + empréstimo 10 (fora_dre).
// O motor pôs ICMS nas deduções (deducoes_col=5) e o empréstimo fora: linhas cmv=60, op=25.
function mesFase2(mes: number, over: Partial<MesDRE> = {}): MesDRE {
  return mesUniforme(2026, mes, {
    deducoes_col: 5,
    despesas: { '2.01.01': 60, '2.04.01': 25, '2.06.01': 5, '2.05.03': 10 },
    composicao_despesas: {
      '2.01.01': { cmv: 60 },
      '2.04.01': { despesas_operacionais: 25 },
      '2.06.01': { ded_icms: 5 },
      '2.05.03': { fora_dre: 10 },
    },
    resultado_provisorio: false,
    ...over,
  });
}
const dozeFase2 = (over?: (mes: number) => Partial<MesDRE>) =>
  Array.from({ length: 12 }, (_, i) => mesFase2(i + 1, over?.(i + 1)));

describe('pontoEquilibrio — DRE fase 2 (composição do snapshot)', () => {
  it('imposto e fora_dre saem do universo; reconcilia; ICMS entra 1× via deducoes_col (sem gate 4)', () => {
    const r = pontoEquilibrio({ meses: dozeFase2(), classificacao: CLASS });
    expect(r.motivo).toBe('ok');
    // variáveis = deduções 60 + CMV 720 = 780; MC% = 420/1200 = 0,35; fixos 300 → PE 857,14
    expect(r.custos_variaveis).toBeCloseTo(780, 2);
    expect(r.mc_pct).toBeCloseTo(0.35, 4);
    expect(r.pe_receita).toBeCloseTo(300 / 0.35, 2);
    expect(r.excluido_deducoes_ttm).toBeCloseTo(60, 2);
    expect(r.excluido_fora_dre_ttm).toBeCloseTo(120, 2);
    expect(r.cobertura_pct).toBeCloseTo(1, 4); // 2.06.01/2.05.03 não precisam de classificação
  });

  it('o mesmo snapshot SEM composição (legado) cai no gate 4 — controle do caminho antigo', () => {
    const legado = dozeFase2(() => ({ composicao_despesas: null }));
    expect(pontoEquilibrio({ meses: legado, classificacao: CLASS }).motivo).not.toBe('ok');
  });

  it('mês com resultado provisório suspende o PE', () => {
    const r = pontoEquilibrio({ meses: dozeFase2((m) => (m === 12 ? { resultado_provisorio: true } : {})), classificacao: CLASS });
    expect(r.motivo).toBe('resultado_provisorio');
    expect(r.pe_receita).toBeNull();
  });

  it('composição que não fecha com o detalhamento ⇒ snapshot_inconsistente', () => {
    const torto = dozeFase2((m) => (m === 3 ? { composicao_despesas: { '2.01.01': { cmv: 60 }, '2.04.01': { despesas_operacionais: 25 }, '2.06.01': { ded_icms: 5 }, '2.05.03': { fora_dre: 9 } } } : {}));
    expect(pontoEquilibrio({ meses: torto, classificacao: CLASS }).motivo).toBe('snapshot_inconsistente');
  });

  it('composição sem uma chave do detalhamento ⇒ snapshot_inconsistente (código não some)', () => {
    const falta = dozeFase2((m) => (m === 5 ? { composicao_despesas: { '2.01.01': { cmv: 60 }, '2.04.01': { despesas_operacionais: 25 }, '2.06.01': { ded_icms: 5 } } } : {}));
    expect(pontoEquilibrio({ meses: falta, classificacao: CLASS }).motivo).toBe('snapshot_inconsistente');
  });

  it('erro de linha num mês não é compensado por outro mês (reconciliação por mês e por linha)', () => {
    // mês 2: 5 do aluguel declarados em cmv na composição; mês 4: o inverso. TTM fecha, mês não.
    const cruzado = dozeFase2((m): Partial<MesDRE> =>
      m === 2 ? { composicao_despesas: { '2.01.01': { cmv: 60 }, '2.04.01': { cmv: 5, despesas_operacionais: 20 }, '2.06.01': { ded_icms: 5 }, '2.05.03': { fora_dre: 10 } } }
      : m === 4 ? { composicao_despesas: { '2.01.01': { cmv: 55, despesas_operacionais: 5 }, '2.04.01': { despesas_operacionais: 25 }, '2.06.01': { ded_icms: 5 }, '2.05.03': { fora_dre: 10 } } }
      : {});
    expect(pontoEquilibrio({ meses: cruzado, classificacao: CLASS }).motivo).toBe('snapshot_inconsistente');
  });

  it('legado como o hook entrega (composição null, provisório null) segue no caminho antigo: PE 750', () => {
    const r = pontoEquilibrio({ meses: doze(() => ({ composicao_despesas: null, resultado_provisorio: null })), classificacao: CLASS });
    expect(r.motivo).toBe('ok');
    expect(r.pe_receita).toBeCloseTo(750, 2);
  });

  it('composição com chave a MAIS que o detalhamento ⇒ snapshot_inconsistente', () => {
    const sobra = dozeFase2((m) => (m === 6 ? { composicao_despesas: { '2.01.01': { cmv: 60 }, '2.04.01': { despesas_operacionais: 25 }, '2.06.01': { ded_icms: 5 }, '2.05.03': { fora_dre: 10 }, '2.07.01': { fora_dre: 40 } } } : {}));
    expect(pontoEquilibrio({ meses: sobra, classificacao: CLASS }).motivo).toBe('snapshot_inconsistente');
  });

  it('composição malformada (vazia) num mês que reconciliaria pelo caminho antigo ⇒ snapshot_inconsistente', () => {
    // mês 7 só tem CMV+aluguel (reconcilia com as linhas): sem o gate 0 ele passaria como legado.
    const vazio = dozeFase2((m) => (m === 7 ? { despesas: { '2.01.01': 60, '2.04.01': 25 }, composicao_despesas: {} } : {}));
    expect(pontoEquilibrio({ meses: vazio, classificacao: CLASS }).motivo).toBe('snapshot_inconsistente');
  });

  it('janela mista: gate 4 segue valendo nos meses legados', () => {
    const misto = [...dozeFase2().slice(0, 6), ...Array.from({ length: 6 }, (_, i) => mesUniforme(2026, i + 7, { deducoes_col: 5, despesas: { '2.01.01': 60, '2.04.01': 25 } }))];
    expect(pontoEquilibrio({ meses: misto, classificacao: CLASS }).motivo).toBe('deducoes_coluna_inesperada');
  });
});

describe('despesasNoDRE / somaCodigosPorPrefixo — fase 2 tira o fora_dre da família da folha', () => {
  it('2.03.76 (distribuição de lucros, fora_dre) não entra no sinal de folha; legado segue bruto', () => {
    const novo = mesUniforme(2026, 1, {
      despesas: { '2.03.01': 10, '2.03.76': 50 },
      composicao_despesas: { '2.03.01': { despesas_administrativas: 10 }, '2.03.76': { fora_dre: 50 } },
    });
    expect(despesasNoDRE(novo)).toEqual({ '2.03.01': 10 });
    expect(somaCodigosPorPrefixo([novo], ['2.03'])).toBe(10);
    const legado = mesUniforme(2025, 1, { despesas: { '2.03.01': 10, '2.03.76': 50 } });
    expect(somaCodigosPorPrefixo([legado], ['2.03'])).toBe(60);
  });
});

describe('v1.13 — nao_resultado (patrimonial) fora do PE e da folha', () => {
  it('o patrimonial sai do universo em balde PRÓPRIO (não como "outras despesas") e não mexe no PE', () => {
    const base = pontoEquilibrio({ meses: dozeFase2(), classificacao: CLASS });
    const comPatrimonial = dozeFase2(() => ({
      despesas: { '2.01.01': 60, '2.04.01': 25, '2.06.01': 5, '2.05.03': 10, '2.07.01': 7 },
      composicao_despesas: {
        '2.01.01': { cmv: 60 }, '2.04.01': { despesas_operacionais: 25 }, '2.06.01': { ded_icms: 5 },
        '2.05.03': { fora_dre: 10 }, '2.07.01': { nao_resultado: 7 },
      },
    }));
    const r = pontoEquilibrio({ meses: comPatrimonial, classificacao: CLASS });
    expect(r.motivo).toBe('ok');
    expect(r.excluido_nao_resultado_ttm).toBeCloseTo(84, 2);
    expect(r.excluido_outras_ttm).toBeCloseTo(base.excluido_outras_ttm, 2);
    expect(r.pe_receita).toBeCloseTo(base.pe_receita as number, 2);
  });
  it('distribuição (2.03.76) e INSS retido (2.03.06) em nao_resultado não entram na folha (Codex: R$ 900 viravam folha)', () => {
    const m = mesUniforme(2026, 1, {
      despesas: { '2.03.01': 10, '2.03.76': 900, '2.03.06': 3 },
      composicao_despesas: { '2.03.01': { despesas_administrativas: 10 }, '2.03.76': { nao_resultado: 900 }, '2.03.06': { nao_resultado: 3 } },
    });
    expect(despesasNoDRE(m)).toEqual({ '2.03.01': 10 });
    expect(somaCodigosPorPrefixo([m], ['2.03'])).toBe(10);
  });
});

describe('pontoEquilibrio — item 8: rateio por receita (ajuste líquido, mesma fonte da DRE gerencial)', () => {
  const AJ = (ttm: number) => ({ valor_mensal: 0, origem: 'colacor_sc', rotulo: 'folha', ajuste_liquido_ttm: ttm });

  it('soma o Σ ajuste do TTM ao fixo (não valor_mensal × meses)', () => {
    const r = pontoEquilibrio({ meses: doze(), classificacao: CLASS, custoCompartilhado: AJ(240), exigeCustoCompartilhado: true });
    expect(r.motivo).toBe('ok');
    expect(r.custos_fixos).toBeCloseTo(540, 2); // 300 + 240
    expect(r.custo_compartilhado_ttm).toBeCloseTo(240, 2);
    expect(r.custo_compartilhado_mensal).toBeCloseTo(20, 2);
  });

  it('folha própria no snapshot NÃO dispara duplicidade: o ajuste já a descontou', () => {
    const r = pontoEquilibrio({
      meses: doze(), classificacao: CLASS, custoCompartilhado: AJ(240), exigeCustoCompartilhado: true,
      custoCompartilhadoNoSnapshotTtm: 500, // > 5% das despesas: no modo valor fixo seria duplicidade
    });
    expect(r.motivo).toBe('ok');
  });

  it('o mesmo sinal de folha no snapshot SEGUE degradando no modo valor fixo (regressão do gate)', () => {
    const r = pontoEquilibrio({
      meses: doze(), classificacao: CLASS, custoCompartilhado: { valor_mensal: 10, origem: 'colacor_sc', rotulo: 'folha' },
      exigeCustoCompartilhado: true, custoCompartilhadoNoSnapshotTtm: 500,
    });
    expect(r.motivo).toBe('custo_compartilhado_possivel_duplicidade');
  });

  it('ajuste ausente (mês sem rateio) ⇒ pendente, nunca R$ 0 somado', () => {
    const r = pontoEquilibrio({ meses: doze(), classificacao: CLASS, custoCompartilhado: null, exigeCustoCompartilhado: true });
    expect(r.motivo).toBe('custo_compartilhado_pendente');
    expect(r.pe_receita).toBeNull();
  });

  it('ajuste NaN ⇒ inválido ⇒ pendente', () => {
    const r = pontoEquilibrio({ meses: doze(), classificacao: CLASS, custoCompartilhado: AJ(Number.NaN), exigeCustoCompartilhado: true });
    expect(r.motivo).toBe('custo_compartilhado_pendente');
  });
});

describe('pontoEquilibrio — EXTR classificado em cmv (achado do item 1)', () => {
  // O EXTR em cmv SUBTRAI da linha cmv (sinal por natureza) e entra em composicao_cmv.devolucoes_compra; a
  // composição de despesas só tem o lado CP. Com o CMV BRUTO (cmvBrutoDeCompras) a linha volta a fechar.
  // Medido em prod 2026-11-29: 0 de 117 meses de competência inconsistentes; sem o bruto seriam 15.
  it('mês com devolução via extrato em cmv fecha chave a chave pelo CMV bruto', async () => {
    const { cmvBrutoDeCompras } = await import('../ponto-equilibrio-helpers');
    const comp = { '2.01.01': { cmv: 60 }, '2.04.01': { despesas_operacionais: 25 } };
    const liquido = 60 - 28.9; // cmv do snapshot já líquido do EXTR de R$ 28,90
    const bruto = cmvBrutoDeCompras(liquido, { versao: 'cmv-v1', devolucoes_compra: 28.9 });
    const fecha = pontoEquilibrio({ meses: doze(() => ({ linha_cmv: bruto, composicao_despesas: comp })), classificacao: CLASS });
    expect(fecha.motivo).not.toBe('snapshot_inconsistente');
    const semBruto = pontoEquilibrio({ meses: doze(() => ({ linha_cmv: liquido, composicao_despesas: comp })), classificacao: CLASS });
    expect(semBruto.motivo).toBe('snapshot_inconsistente'); // controle: a classe existe e o bruto é o que a trata
  });
});
