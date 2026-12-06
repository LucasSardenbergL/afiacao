import { describe, it, expect } from 'vitest';
import { AUTHZ_TABELAS_FECHADAS, type TabelaFechada } from './authz-tabelas-fechadas';
import {
  auditGrantsTabelas,
  compararGrantsProd,
  TABELA_AUSENTE,
  type GrantFinding,
  type MedicaoProd,
} from './lib/authz-grants';

describe('AUTHZ_TABELAS_FECHADAS — sanidade do contrato', () => {
  // Lista EXAUSTIVA de propósito: a allowlist é curada, então crescer é decisão, não acidente.
  // Adicionar tabela aqui sem medir prod é o modo de falha que o §5.2 do design descreve.
  it('tem as tabelas money-path fechadas por privilégio + o ledger de atestação de deploy', () => {
    // `deploy_atestacoes` (2026-09-05): não é money-path — é o instrumento que DECIDE deploy de
    // edge (`bun run pendencias:deploy`). Entrou DEPOIS do apply em prod, de propósito: registrada
    // antes (#2199), o audit de prod crashava em `relation does not exist` e o carimbo não podia
    // ser gravado — o CI ficou vermelho em CARIMBO_CONTRATO_MUDOU sem remédio possível por PR.
    // As 4 do catálogo tintométrico (PR #2941, 2026-10-11) entraram pelo mesmo caminho: depois do
    // apply (recibo #344 do db:aplicar) e da 2ª testemunha por psql-ro, com o carimbo regravado.
    // As 2 da margem (FU4-F, #3072/#3084, 2026-10-18) idem: recibos #505 e #506, fechadas por coluna.
    // As 7 do giro de corante (#3387, 2026-10-28) idem: recibo #746, 2ª testemunha por psql-ro.
    // As 9 do estimador WP do giro de corante (#4492, 2026-12-05) idem: recibo #1771, 2ª testemunha por psql-ro.
    // A dose máxima da corretiva do estimador (#4507, 2026-12-06) idem: recibo #1796, 2ª testemunha por psql-ro.
    expect(Object.keys(AUTHZ_TABELAS_FECHADAS).sort()).toEqual([
      'public.deploy_atestacoes',
      'public.farmer_client_scores',
      'public.farmer_tactical_plans',
      'public.omie_products',
      'public.product_costs',
      'public.sales_orders',
      'public.tint_canister_conversao',
      'public.tint_canister_conversao_ponto',
      'public.tint_consumo_corante',
      'public.tint_consumo_dose_maxima',
      'public.tint_consumo_extracao_lotes',
      'public.tint_consumo_extracoes',
      'public.tint_consumo_planos',
      'public.tint_consumo_preparacao',
      'public.tint_consumo_runs_aplicados',
      'public.tint_contagem',
      'public.tint_contagem_canister',
      'public.tint_contagem_entrada_vista',
      'public.tint_contagem_item',
      'public.tint_corantes',
      'public.tint_estoque_deposito',
      'public.tint_estoque_origem',
      'public.tint_formula_itens',
      'public.tint_formulas',
      'public.tint_recarga',
      'public.tint_staging_preparacao_manifestos',
      'public.tint_subcolecoes',
    ]);
  });

  it('toda entrada tem permitido para anon e authenticated e um motivo não-vazio', () => {
    for (const [chave, e] of Object.entries(AUTHZ_TABELAS_FECHADAS) as [string, TabelaFechada][]) {
      expect(Array.isArray(e.permitido.anon), chave).toBe(true);
      expect(Array.isArray(e.permitido.authenticated), chave).toBe(true);
      expect(e.motivo.length, chave).toBeGreaterThan(10);
    }
  });

  it('chave está em minúsculo e no formato schema.name', () => {
    for (const chave of Object.keys(AUTHZ_TABELAS_FECHADAS)) {
      expect(chave).toBe(chave.toLowerCase());
      expect(chave.split('.')).toHaveLength(2);
    }
  });

  it('o SELECT por coluna de sales_orders nunca contém o que o fecho fechou (omie_payload/omie_response)', () => {
    const select = AUTHZ_TABELAS_FECHADAS['public.sales_orders'].colunasPermitidas?.authenticated?.SELECT ?? [];
    expect(select.length).toBeGreaterThan(0);
    expect(select).not.toContain('omie_payload');
    expect(select).not.toContain('omie_response');
    expect(AUTHZ_TABELAS_FECHADAS['public.sales_orders'].colunasPermitidas?.anon).toBeUndefined();
  });

  it('em tint_corantes o UPDATE por coluna é SÓ o remapeamento do TintMapping — nunca o volume', () => {
    // volume_total_ml entra no custo por ml do corante (v_calc) e o piso do gate é LEAST(v_calc, …):
    // deixá-lo atualizável reabre o P1-a do challenge Codex do #2941.
    const e = AUTHZ_TABELAS_FECHADAS['public.tint_corantes'];
    expect(e.colunasPermitidas?.authenticated?.UPDATE).toEqual(['omie_product_id']);
    expect(e.colunasPermitidas?.authenticated?.INSERT).toBeUndefined();
    expect(e.colunasPermitidas?.anon).toBeUndefined();
    expect(e.permitido).toEqual({ anon: [], authenticated: ['SELECT'] });
  });
});

// ══════════════════════════════════════════════════════════════════════════════════════════
// Gate estático (Parte C). Os testes casam o CÓDIGO ASCII, nunca a mensagem em português —
// lição do #1483 (grep -qi sobre string acentuada falsifica por acidente de locale).
// Metade dos cenários são casos que DEVEM passar batido: um gate que grita demais é abandonado
// tão rápido quanto um que nunca grita.
// ══════════════════════════════════════════════════════════════════════════════════════════

const ANCORA = '20260725130000_fecha_product_costs.sql';

const AL: Record<string, TabelaFechada> = {
  'public.product_costs': {
    fechadaPor: ANCORA,
    permitido: { anon: [], authenticated: ['SELECT'] },
    motivo: 'custo unitário — fixture',
  },
};
const AL_PENDENTE: Record<string, TabelaFechada> = {
  'public.product_costs': {
    fechadaPor: null,
    permitido: { anon: [], authenticated: ['SELECT'] },
    motivo: 'custo unitário — fixture pendente',
  },
};

const mig = (file: string, sql: string) => ({ file, sql });
const codigos = (f: GrantFinding[]) => f.map((x) => x.codigo).sort();
/** existingFiles inclui a âncora + os arquivos passados (salvo no teste de ANCORA_AUSENTE) */
const files = (...fs: string[]) => new Set([ANCORA, ...fs]);

describe('auditGrantsTabelas — gate estático de reabertura', () => {
  it('1. GRANT INSERT a authenticated pós-âncora → REABERTURA', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_reabre.sql', 'GRANT INSERT ON TABLE public.product_costs TO authenticated;')],
      AL,
      files('20260801000000_reabre.sql'),
    );
    expect(f).toHaveLength(1);
    expect(f[0].codigo).toBe('REABERTURA');
    expect(f[0].level).toBe('error');
  });

  it('2. GRANT INSERT idêntico ANTES da âncora → silêncio (o fecho veio depois e venceu)', () => {
    const f = auditGrantsTabelas(
      [mig('20260101000000_antigo.sql', 'GRANT INSERT ON TABLE public.product_costs TO authenticated;')],
      AL,
      files('20260101000000_antigo.sql'),
    );
    expect(f).toHaveLength(0);
  });

  it('3. GRANT ALL a service_role pós-âncora → silêncio (é o writer)', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_svc.sql', 'GRANT ALL ON TABLE public.product_costs TO service_role;')],
      AL,
      files('20260801000000_svc.sql'),
    );
    expect(f).toHaveLength(0);
  });

  it('4. GRANT SELECT a authenticated pós-âncora → silêncio (dentro do permitido)', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_sel.sql', 'GRANT SELECT ON TABLE public.product_costs TO authenticated;')],
      AL,
      files('20260801000000_sel.sql'),
    );
    expect(f).toHaveLength(0);
  });

  it('5. CREATE TABLE da tabela pós-âncora → RECRIACAO', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_recria.sql', 'CREATE TABLE public.product_costs (id int primary key);')],
      AL,
      files('20260801000000_recria.sql'),
    );
    expect(codigos(f)).toContain('RECRIACAO');
  });

  it('6. DISABLE ROW LEVEL SECURITY pós-âncora → RLS_OFF', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_rls.sql', 'ALTER TABLE public.product_costs DISABLE ROW LEVEL SECURITY;')],
      AL,
      files('20260801000000_rls.sql'),
    );
    expect(codigos(f)).toContain('RLS_OFF');
  });

  it('7. âncora aponta arquivo inexistente → ANCORA_AUSENTE', () => {
    const f = auditGrantsTabelas([], AL, new Set());
    expect(f).toHaveLength(1);
    expect(f[0].codigo).toBe('ANCORA_AUSENTE');
    expect(f[0].level).toBe('error');
  });

  it('8. fechadaPor=null sem REVOKE no repo → FECHO_PENDENTE (warn)', () => {
    const f = auditGrantsTabelas([mig('20260101_x.sql', 'SELECT 1;')], AL_PENDENTE, new Set(['20260101_x.sql']));
    expect(f).toHaveLength(1);
    expect(f[0].codigo).toBe('FECHO_PENDENTE');
    expect(f[0].level).toBe('warn');
  });

  it('9. GRANT da tabela DENTRO de comentário → silêncio (stripNoise)', () => {
    const f = auditGrantsTabelas(
      [
        mig(
          '20260801000000_comentado.sql',
          '-- GRANT INSERT ON TABLE public.product_costs TO authenticated;\nSELECT 1;',
        ),
      ],
      AL,
      files('20260801000000_comentado.sql'),
    );
    expect(f).toHaveLength(0);
  });

  it('10. fechadaPor=null MAS REVOKE ... FROM authenticated no repo → ANCORA_NAO_DECLARADA', () => {
    const f = auditGrantsTabelas(
      [mig('20260725130000_fecha.sql', 'REVOKE ALL ON TABLE public.product_costs FROM authenticated;')],
      AL_PENDENTE,
      new Set(['20260725130000_fecha.sql']),
    );
    expect(f).toHaveLength(1);
    expect(f[0].codigo).toBe('ANCORA_NAO_DECLARADA');
    expect(f[0].level).toBe('error');
  });

  it('11. GRANT ALL TABLES IN SCHEMA public a authenticated pós-âncora → REABERTURA', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_massa.sql', 'GRANT INSERT ON ALL TABLES IN SCHEMA public TO authenticated;')],
      AL,
      files('20260801000000_massa.sql'),
    );
    expect(codigos(f)).toContain('REABERTURA');
  });

  it('12. GRANT em forma não-parseável mencionando a tabela → GRANT_NAO_PARSEAVEL (fail-closed)', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_estranho.sql', 'GRANT INSERT ON public.product_costs;')],
      AL,
      files('20260801000000_estranho.sql'),
    );
    expect(codigos(f)).toContain('GRANT_NAO_PARSEAVEL');
  });

  it('13. função com ; no corpo + GRANT limpo na mesma migration → não confunde', () => {
    const sql = `CREATE FUNCTION public.f() RETURNS int LANGUAGE plpgsql AS $$ BEGIN PERFORM 1; RETURN 2; END; $$;
GRANT SELECT ON TABLE public.product_costs TO authenticated;`;
    const f = auditGrantsTabelas([mig('20260801000000_mista.sql', sql)], AL, files('20260801000000_mista.sql'));
    expect(f).toHaveLength(0);
  });

  it('14. não vaza para tabela homônima em outro schema', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_outra.sql', 'GRANT INSERT ON TABLE outros.product_costs TO authenticated;')],
      AL,
      files('20260801000000_outra.sql'),
    );
    expect(f).toHaveLength(0);
  });

  // 15/16: o RECRIACAO julga o ALVO do CREATE TABLE, não a menção no statement. Tabela nova com FK
  // para a protegida é o caso mais comum de todos e não recria nada — foi o falso positivo que a
  // entrada de sales_orders destampou (2 migrations do ATP, agosto/2026, ambas só com REFERENCES).
  it('15. CREATE TABLE de OUTRA tabela com FK para a protegida → silêncio (não recria nada)', () => {
    const f = auditGrantsTabelas(
      [
        mig(
          '20260801000000_fk.sql',
          'CREATE TABLE IF NOT EXISTS public.estoque_reservas (\n' +
            '  id uuid PRIMARY KEY,\n' +
            '  custo_id uuid REFERENCES public.product_costs(id) ON DELETE SET NULL\n' +
            ');',
        ),
      ],
      AL,
      files('20260801000000_fk.sql'),
    );
    expect(f).toHaveLength(0);
  });

  it('16. CREATE TABLE da protegida com identificador entre aspas → RECRIACAO (segue pegando)', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_aspas.sql', 'CREATE TABLE IF NOT EXISTS "public"."product_costs" (id int);')],
      AL,
      files('20260801000000_aspas.sql'),
    );
    expect(codigos(f)).toContain('RECRIACAO');
  });
});

describe('compararGrantsProd — audit de prod (puro)', () => {
  it('1. estado fechado (só SELECT p/ authenticated) → limpo', () => {
    const m: MedicaoProd = { 'public.product_costs': { anon: [], authenticated: ['SELECT'] } };
    expect(compararGrantsProd(m, AL)).toHaveLength(0);
  });

  it('2. authenticated ainda com INSERT+UPDATE+DELETE → NAO_APLICADA', () => {
    const m: MedicaoProd = {
      'public.product_costs': { anon: [], authenticated: ['SELECT', 'INSERT', 'UPDATE', 'DELETE'] },
    };
    const f = compararGrantsProd(m, AL);
    expect(f.some((x) => x.codigo === 'NAO_APLICADA')).toBe(true);
    expect(f.every((x) => x.level === 'error')).toBe(true);
  });

  it('3. grant parcial à mão (só INSERT) → DRIFT_PROD, não NAO_APLICADA', () => {
    const m: MedicaoProd = { 'public.product_costs': { anon: [], authenticated: ['SELECT', 'INSERT'] } };
    const f = compararGrantsProd(m, AL);
    expect(codigos(f)).toEqual(['DRIFT_PROD']);
  });

  it('4. anon com SELECT (fora do permitido []) → achado na tabela certa', () => {
    const m: MedicaoProd = { 'public.product_costs': { anon: ['SELECT'], authenticated: ['SELECT'] } };
    const f = compararGrantsProd(m, AL);
    expect(f).toHaveLength(1);
    expect(f[0].tabela).toBe('public.product_costs');
    expect(f[0].file).toBe('(prod)');
  });

  it('5. fechadaPor=null → FECHO_PENDENTE (warn), sem comparar prod', () => {
    const m: MedicaoProd = { 'public.product_costs': { anon: ['INSERT'], authenticated: ['INSERT'] } };
    const f = compararGrantsProd(m, AL_PENDENTE);
    expect(f).toHaveLength(1);
    expect(f[0].codigo).toBe('FECHO_PENDENTE');
    expect(f[0].level).toBe('warn');
  });

  it('6. tabela ausente da medição → limpo (zero privilégio é o estado mais fechado)', () => {
    // Só entra no mapa o privilégio PRESENTE; tabela sem nenhum privilégio simplesmente não
    // aparece. Tabela INEXISTENTE em prod NÃO chega aqui como chave ausente: o auditor a marca com
    // a sentinela TABELA_AUSENTE (teste 8) — até 2026-09-05 has_table_privilege derrubava o psql
    // e o executável saía 2 antes de comparar (crash, não achado).
    expect(compararGrantsProd({}, AL)).toHaveLength(0);
  });

  it('7. anon com o DML completo (default aberto do Supabase) → NAO_APLICADA', () => {
    const m: MedicaoProd = {
      'public.product_costs': { anon: ['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE'] },
    };
    const f = compararGrantsProd(m, AL);
    expect(codigos(f)).toEqual(['NAO_APLICADA']);
  });

  it('8. tabela que NÃO existe em prod (sentinela TABELA_AUSENTE) → TABELA_NAO_APLICADA (error), nunca limpo', () => {
    // O objeto ausente é a assinatura da armadilha-mãe: a migration que CRIA (e fecha) a tabela
    // mergeou e nunca foi colada no SQL Editor. Até 2026-09-05 o auditor nem chegava aqui —
    // has_table_privilege derrubava o psql e o executável saía 2 (crash) — e exit 2 não grava
    // carimbo: a dívida ficava INVISÍVEL em vez de datada. Ausência do objeto é ACHADO NOMEADO.
    const m: MedicaoProd = { 'public.product_costs': TABELA_AUSENTE };
    const f = compararGrantsProd(m, AL);
    expect(codigos(f)).toEqual(['TABELA_NAO_APLICADA']);
    expect(f[0].level).toBe('error');
    expect(f[0].tabela).toBe('public.product_costs');
    expect(f[0].file).toBe('(prod)');
    expect(f[0].msg).toContain(ANCORA); // nomeia a migration a colar, não só "não existe"
  });

  it('9. ausente E fechadaPor=null → TABELA_NAO_APLICADA vence o FECHO_PENDENTE (prod não tem o objeto)', () => {
    // FECHO_PENDENTE diz "prod NÃO foi comparada ao contrato" — mas o contrato afirma, no mínimo,
    // que a tabela EXISTE. Sem o objeto não há o que deixar de comparar: vale o achado mais forte.
    const f = compararGrantsProd({ 'public.product_costs': TABELA_AUSENTE }, AL_PENDENTE);
    expect(codigos(f)).toEqual(['TABELA_NAO_APLICADA']);
    expect(f[0].level).toBe('error');
  });

  it('10. a sentinela é distinta de "sem privilégio": {} segue limpo, TABELA_AUSENTE acusa', () => {
    // Dente da representação: se a sentinela colapsasse em "nenhum privilégio" (o `?? {}` de
    // antes), a tabela inexistente viraria o estado MAIS FECHADO possível — verde por cegueira.
    expect(compararGrantsProd({ 'public.product_costs': {} }, AL)).toHaveLength(0);
    expect(codigos(compararGrantsProd({ 'public.product_costs': TABELA_AUSENTE }, AL))).toEqual([
      'TABELA_NAO_APLICADA',
    ]);
  });
});

// A tabela fechada POR COLUNA (o modelo de sales_orders): SELECT de tabela fora do permitido, e um
// contrato de coluna. O GRANT por coluna dentro dele é legítimo (é como a 20261001100000 abriu as 2
// colunas do canal); fora dele, ou numa tabela sem contrato de coluna, segue sendo reabertura.
const ANCORA_COL = '20260724120000_fecha_pedidos.sql';
const AL_COL: Record<string, TabelaFechada> = {
  'public.pedidos': {
    fechadaPor: ANCORA_COL,
    permitido: { anon: [], authenticated: ['INSERT'] },
    colunasPermitidas: { authenticated: { SELECT: ['id', 'total', 'canal_id'] } },
    motivo: 'pedido — fixture fechada por coluna',
  },
};
const auditaCol = (sql: string) =>
  auditGrantsTabelas(
    [mig('20261001000000_coluna.sql', sql)],
    AL_COL,
    new Set([ANCORA_COL, '20261001000000_coluna.sql']),
  );

describe('auditGrantsTabelas — GRANT por COLUNA', () => {
  it('1. GRANT SELECT de colunas DENTRO do contrato → silêncio (a vírgula da lista não quebra o parser)', () => {
    expect(auditaCol('GRANT SELECT (canal_id, total) ON public.pedidos TO authenticated;')).toHaveLength(0);
  });

  it('2. uma coluna FORA do contrato na lista → REABERTURA, nomeando a coluna', () => {
    const f = auditaCol('GRANT SELECT (canal_id, payload_bruto) ON public.pedidos TO authenticated;');
    expect(codigos(f)).toEqual(['REABERTURA']);
    expect(f[0].msg).toContain('payload_bruto');
  });

  it('3. SELECT de TABELA na tabela fechada por coluna → REABERTURA (é o vetor que o contrato fecha)', () => {
    expect(codigos(auditaCol('GRANT SELECT ON public.pedidos TO authenticated;'))).toEqual(['REABERTURA']);
  });

  it('4. GRANT por coluna numa tabela SEM contrato de coluna → REABERTURA (o estrito de antes)', () => {
    const f = auditGrantsTabelas(
      [mig('20260801000000_coluna.sql', 'GRANT SELECT (id, custo) ON public.product_costs TO anon;')],
      AL,
      files('20260801000000_coluna.sql'),
    );
    expect(codigos(f)).toEqual(['REABERTURA']);
  });

  it('5. coluna do contrato a OUTRO papel → REABERTURA (o contrato é por papel)', () => {
    expect(codigos(auditaCol('GRANT SELECT (total) ON public.pedidos TO anon;'))).toEqual(['REABERTURA']);
  });

  it('6. privilégio de coluna e de tabela na MESMA lista: o de tabela permitido não esconde o resto', () => {
    expect(auditaCol('GRANT INSERT, SELECT (id) ON public.pedidos TO authenticated;')).toHaveLength(0);
    const f = auditaCol('GRANT INSERT, UPDATE (total) ON public.pedidos TO authenticated;');
    expect(codigos(f)).toEqual(['REABERTURA']);
    expect(f[0].msg).toContain('UPDATE (total)');
  });
});
