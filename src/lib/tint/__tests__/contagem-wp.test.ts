import { describe, expect, it } from 'vitest';
import {
  clientUuidDepois,
  conversaoVigente,
  enviarRegistro,
  gerarClientUuid,
  interpretarErroRpc,
  isoComOffset,
  montarContagem,
  montarRecarga,
  rascunhoVazio,
  MSG_SEM_TABELA,
  type ContextoContagem,
  type ConversaoCanister,
  type RascunhoWp,
} from '@/lib/tint/contagem-wp';

const WP01 = '11111111-1111-4111-8111-111111111111';
const WP02 = '22222222-2222-4222-8222-222222222222';
const UUID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const M01 = { account: 'oben', store_code: 'M01' };
const AGORA = new Date('2026-12-05T14:00:00.000Z');

const tabelaModelo: ConversaoCanister = {
  id: 7,
  modo: 'altura',
  account: 'oben',
  store_code: 'M01',
  tint_corante_id: null,
  versao: 1,
  vigente_desde: '2026-12-01T00:00:00Z',
  pontos: [
    { altura_mm: 120, ml: 1500 },
    { altura_mm: 10, ml: 0 },
    { altura_mm: 60, ml: 700 },
  ],
};

function ctx(parcial: Partial<ContextoContagem> = {}): ContextoContagem {
  return {
    catalogo: [
      { tint_corante_id: WP01, wp_codigo: 'WP01', capacidade_canister_ml: 2300 },
      { tint_corante_id: WP02, wp_codigo: 'WP02', capacidade_canister_ml: null },
    ],
    maquinas: [M01],
    conversoes: [tabelaModelo],
    aCaminho: new Map([
      [WP01, { aCaminhoMl: 0, vencidoMl: 0 }],
      [WP02, { aCaminhoMl: 1620, vencidoMl: 0 }],
    ]),
    ...parcial,
  };
}

function preenchido(p: Partial<RascunhoWp> = {}): RascunhoWp {
  return { ...rascunhoVazio(), latasQt: 2, latasGl: 1, sobraQuartos: 3, leituras: { 'oben/M01': 60 }, ...p };
}

const so = (r: RascunhoWp, id = WP01) => new Map([[id, r]]);

describe('montarContagem — payload exatamente no contrato da RPC', () => {
  it('mapeia o rascunho no payload, com o client_uuid recebido e contado_em com offset', () => {
    const m = montarContagem(so(preenchido()), ctx(), UUID, AGORA);
    expect(m.ok).toBe(true);
    if (!m.ok) return;
    expect(m.payload).toEqual({
      client_uuid: UUID,
      empresa: 'OBEN',
      contado_em: isoComOffset(AGORA),
      itens: [
        {
          tint_corante_id: WP01,
          latas_qt: 2,
          latas_gl: 1,
          sobra_quartos: 3,
          chegou_qt: 0,
          chegou_gl: 0,
          canisters: [{ account: 'oben', store_code: 'M01', altura_mm: 60 }],
        },
      ],
    });
  });

  it('contagem parcial: só os WP escolhidos entram', () => {
    const m = montarContagem(so(preenchido({ chegouQt: 1, chegouGl: 0 }), WP02), ctx(), UUID, AGORA);
    expect(m.ok && m.payload.itens.map((i) => i.tint_corante_id)).toEqual([WP02]);
  });

  it('nenhum WP escolhido: recusa', () => {
    const m = montarContagem(new Map(), ctx(), UUID, AGORA);
    expect(m.ok).toBe(false);
  });

  it('campo não preenchido é ERRO, nunca 0 (ausente ≠ zero)', () => {
    for (const campo of ['latasQt', 'latasGl', 'sobraQuartos'] as const) {
      const m = montarContagem(so(preenchido({ [campo]: null })), ctx(), UUID, AGORA);
      expect(m.ok).toBe(false);
      if (!m.ok) expect(m.erros.map((e) => e.campo)).toContain(campo);
    }
  });

  it('recusa NaN, Infinity, negativo, fracionário e sobra acima de ¾', () => {
    const ruins: Partial<RascunhoWp>[] = [
      { latasQt: Number.NaN },
      { latasGl: Number.POSITIVE_INFINITY },
      { latasQt: -1 },
      { latasGl: 1.5 },
      { sobraQuartos: 4 },
    ];
    for (const p of ruins) expect(montarContagem(so(preenchido(p)), ctx(), UUID, AGORA).ok).toBe(false);
  });
});

describe('canister: sem tabela não conta, fora da faixa recusa', () => {
  it('sem tabela de conversão: o WP NÃO é contado (nunca supor canister vazio)', () => {
    const m = montarContagem(so(preenchido()), ctx({ conversoes: [] }), UUID, AGORA);
    expect(m.ok).toBe(false);
    if (!m.ok) expect(m.erros[0].mensagem).toContain(MSG_SEM_TABELA);
  });

  it('tabela com ml decrescente é inválida (a RPC daria TC002)', () => {
    const torta = { ...tabelaModelo, pontos: [{ altura_mm: 10, ml: 500 }, { altura_mm: 60, ml: 100 }] };
    expect(montarContagem(so(preenchido()), ctx({ conversoes: [torta] }), UUID, AGORA).ok).toBe(false);
  });

  it('leitura fora da faixa medida é recusada (nunca extrapolada); as bordas valem', () => {
    expect(montarContagem(so(preenchido({ leituras: { 'oben/M01': 9 } })), ctx(), UUID, AGORA).ok).toBe(false);
    expect(montarContagem(so(preenchido({ leituras: { 'oben/M01': 121 } })), ctx(), UUID, AGORA).ok).toBe(false);
    expect(montarContagem(so(preenchido({ leituras: { 'oben/M01': 10 } })), ctx(), UUID, AGORA).ok).toBe(true);
    expect(montarContagem(so(preenchido({ leituras: { 'oben/M01': 120 } })), ctx(), UUID, AGORA).ok).toBe(true);
  });

  it('falta a leitura de uma máquina ativa: recusa', () => {
    expect(montarContagem(so(preenchido({ leituras: {} })), ctx(), UUID, AGORA).ok).toBe(false);
  });

  it('nenhuma máquina ativa: recusa (a RPC exige leitura por máquina ativa)', () => {
    expect(montarContagem(so(preenchido()), ctx({ maquinas: [] }), UUID, AGORA).ok).toBe(false);
  });
});

describe('canister lido em ml na máquina (calibração ml_maquina)', () => {
  // A calibração da M01 semeada pela migration 20261207210000: do modelo, sem marcações (morto 350, resolução 1).
  const mlMaquina: ConversaoCanister = { ...tabelaModelo, id: 11, modo: 'ml_maquina', pontos: [] };
  const ctxMl = () => ctx({ conversoes: [mlMaquina] });

  it('o payload leva `ml` (e nunca `altura_mm`) com a leitura da tela da máquina', () => {
    const m = montarContagem(so(preenchido({ leituras: { 'oben/M01': 1234.5 } })), ctxMl(), UUID, AGORA);
    expect(m.ok).toBe(true);
    if (m.ok) expect(m.payload.itens[0].canisters).toEqual([{ account: 'oben', store_code: 'M01', ml: 1234.5 }]);
  });

  it('sem leitura da máquina ativa: recusa (ausente ≠ zero, nunca canister vazio suposto)', () => {
    const m = montarContagem(so(preenchido({ leituras: {} })), ctxMl(), UUID, AGORA);
    expect(m.ok).toBe(false);
    if (!m.ok) expect(m.erros[0].mensagem).toContain('informe o ml que a máquina mostra');
  });

  it('0 ml é leitura (canister vazio LIDO); a capacidade exata vale', () => {
    expect(montarContagem(so(preenchido({ leituras: { 'oben/M01': 0 } })), ctxMl(), UUID, AGORA).ok).toBe(true);
    expect(montarContagem(so(preenchido({ leituras: { 'oben/M01': 2300 } })), ctxMl(), UUID, AGORA).ok).toBe(true);
  });

  it('negativo, NaN, Infinity e acima da capacidade do canister: recusa', () => {
    for (const v of [-0.5, Number.NaN, Number.POSITIVE_INFINITY, 2300.1]) {
      const m = montarContagem(so(preenchido({ leituras: { 'oben/M01': v } })), ctxMl(), UUID, AGORA);
      expect(m.ok, `ml ${v}`).toBe(false);
    }
    const acima = montarContagem(so(preenchido({ leituras: { 'oben/M01': 2300.1 } })), ctxMl(), UUID, AGORA);
    if (!acima.ok) expect(acima.erros[0].mensagem).toContain('mais do que cabe no canister (2300 ml)');
  });

  it('WP sem capacidade cadastrada: sem teto local (o banco confere)', () => {
    const m = montarContagem(so(preenchido({ chegouQt: 0, chegouGl: 0, leituras: { 'oben/M01': 5000 } }), WP02), ctxMl(), UUID, AGORA);
    expect(m.ok).toBe(true);
  });

  it('a tabela de ALTURA do WP vence a ml_maquina do modelo: o payload volta a ser altura', () => {
    const alturaDoWp = { ...tabelaModelo, id: 12, tint_corante_id: WP01 };
    const m = montarContagem(so(preenchido({ leituras: { 'oben/M01': 60 } })), ctx({ conversoes: [mlMaquina, alturaDoWp] }), UUID, AGORA);
    expect(m.ok && m.payload.itens[0].canisters).toEqual([{ account: 'oben', store_code: 'M01', altura_mm: 60 }]);
  });
});

describe('conversaoVigente — a mesma escolha da tint_canister_ml', () => {
  const doWp = { ...tabelaModelo, id: 8, tint_corante_id: WP01, vigente_desde: '2026-11-01T00:00:00Z' };
  const v2 = { ...tabelaModelo, id: 9, versao: 2 };
  const futura = { ...tabelaModelo, id: 10, vigente_desde: '2026-12-06T00:00:00Z' };

  it('a tabela do WP vence a do modelo, mesmo mais antiga', () => {
    expect(conversaoVigente([tabelaModelo, doWp], M01, WP01, AGORA)?.id).toBe(8);
    expect(conversaoVigente([tabelaModelo, doWp], M01, WP02, AGORA)?.id).toBe(7);
  });
  it('na mesma vigência, a versão maior; vigência futura não vale', () => {
    expect(conversaoVigente([tabelaModelo, v2], M01, WP02, AGORA)?.id).toBe(9);
    expect(conversaoVigente([futura], M01, WP02, AGORA)).toBeNull();
  });
  it('outra máquina não serve', () => {
    expect(conversaoVigente([tabelaModelo], { account: 'oben', store_code: 'M02' }, WP01, AGORA)).toBeNull();
  });
});

describe('"chegou" do a caminho (§4.4)', () => {
  it('há a caminho e não respondeu: recusa', () => {
    const m = montarContagem(so(preenchido(), WP02), ctx(), UUID, AGORA);
    expect(m.ok).toBe(false);
    if (!m.ok) expect(m.erros.map((e) => e.campo)).toContain('chegou');
  });

  it('a caminho DESCONHECIDO (leitura falhou): a resposta é obrigatória até para quem não tinha nada', () => {
    expect(montarContagem(so(preenchido()), ctx({ aCaminho: null }), UUID, AGORA).ok).toBe(false);
    const m = montarContagem(so(preenchido({ chegouQt: 0, chegouGl: 0 })), ctx({ aCaminho: null }), UUID, AGORA);
    expect(m.ok).toBe(true);
  });

  it('WP fora do mapa do a caminho conta como desconhecido (fail-closed)', () => {
    const m = montarContagem(so(preenchido()), ctx({ aCaminho: new Map() }), UUID, AGORA);
    expect(m.ok).toBe(false);
  });

  it('respondido dentro do a caminho: vai no payload', () => {
    const m = montarContagem(so(preenchido({ chegouQt: 2, chegouGl: 0 }), WP02), ctx(), UUID, AGORA);
    expect(m.ok && [m.payload.itens[0].chegou_qt, m.payload.itens[0].chegou_gl]).toEqual([2, 0]);
  });

  it('só pedido VENCIDO (sem NF > 30 d): a pergunta é obrigatória e o teto é a_caminho + vencido', () => {
    const soVencido = ctx({ aCaminho: new Map([[WP01, { aCaminhoMl: 0, vencidoMl: 810 }]]) });
    expect(montarContagem(so(preenchido()), soVencido, UUID, AGORA).ok).toBe(false);
    expect(montarContagem(so(preenchido({ chegouQt: 1, chegouGl: 0 })), soVencido, UUID, AGORA).ok).toBe(true);
    expect(montarContagem(so(preenchido({ chegouQt: 2, chegouGl: 0 })), soVencido, UUID, AGORA).ok).toBe(false);
    const somados = ctx({ aCaminho: new Map([[WP01, { aCaminhoMl: 1620, vencidoMl: 1620 }]]) });
    expect(montarContagem(so(preenchido({ chegouQt: 0, chegouGl: 1 })), somados, UUID, AGORA).ok).toBe(true);
  });

  it('chegou mais do que está a caminho: recusa', () => {
    const m = montarContagem(so(preenchido({ chegouQt: 0, chegouGl: 1 }), WP02), ctx(), UUID, AGORA);
    expect(m.ok).toBe(false);
  });
});

describe('isoComOffset', () => {
  it('mesmo instante, com offset numérico explícito (nunca Z)', () => {
    const s = isoComOffset(AGORA);
    expect(s).toMatch(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}[+-]\d{2}:\d{2}$/);
    expect(new Date(s).getTime()).toBe(AGORA.getTime());
  });
});

describe('montarRecarga', () => {
  const c = ctx();
  const base = { tintCoranteId: WP01, maquina: M01, origem: 'lata_gl' as const, latas: 1, mlDespejado: 2000 };

  it('payload no contrato', () => {
    const m = montarRecarga(base, c, UUID, AGORA);
    expect(m.ok && m.payload).toEqual({
      client_uuid: UUID,
      empresa: 'OBEN',
      tint_corante_id: WP01,
      account: 'oben',
      store_code: 'M01',
      origem: 'lata_gl',
      latas: 1,
      ml_despejado: 2000,
      registrada_em: isoComOffset(AGORA),
    });
  });

  it('sobra: latas = 0; lata: latas ≥ 1 e ml ≤ latas × volume', () => {
    expect(montarRecarga({ ...base, origem: 'sobra', latas: 0 }, c, UUID, AGORA).ok).toBe(true);
    expect(montarRecarga({ ...base, origem: 'sobra', latas: 1 }, c, UUID, AGORA).ok).toBe(false);
    expect(montarRecarga({ ...base, latas: 0 }, c, UUID, AGORA).ok).toBe(false);
    expect(montarRecarga({ ...base, origem: 'lata_qt', mlDespejado: 811 }, c, UUID, AGORA).ok).toBe(false);
    expect(montarRecarga({ ...base, origem: 'lata_qt', mlDespejado: 810 }, c, UUID, AGORA).ok).toBe(true);
  });

  it('ml ausente, zero, NaN ou infinito: recusa', () => {
    for (const ml of [null, 0, Number.NaN, Number.POSITIVE_INFINITY]) {
      expect(montarRecarga({ ...base, mlDespejado: ml }, c, UUID, AGORA).ok).toBe(false);
    }
  });

  it('WP, máquina e origem obrigatórios', () => {
    expect(montarRecarga({ ...base, tintCoranteId: null }, c, UUID, AGORA).ok).toBe(false);
    expect(montarRecarga({ ...base, maquina: { account: 'oben', store_code: 'M09' } }, c, UUID, AGORA).ok).toBe(false);
    expect(montarRecarga({ ...base, origem: null }, c, UUID, AGORA).ok).toBe(false);
  });
});

describe('interpretarErroRpc — SQLSTATE → mensagem clara, sempre com o código', () => {
  const casos: [string, string][] = [
    ['TC001', 'fora da faixa medida'],
    ['TC002', 'Calibração do canister não cadastrada'],
    ['TC003', 'dado inválido'],
    ['TC004', 'já foi registrado com outro conteúdo'],
    ['42501', 'Sem permissão'],
    ['PGRST202', 'migration do estimador não aplicada'],
  ];
  for (const [code, trecho] of casos) {
    it(`${code}`, () => {
      const r = interpretarErroRpc({ code, message: 'msg do servidor' }, 'contagem');
      expect(r.codigo).toBe(code);
      expect(r.mensagem.startsWith(`[${code}] `)).toBe(true);
      expect(r.mensagem).toContain(trecho);
      expect(r.uuidReusado).toBe(code === 'TC004');
    });
  }

  it('TC003 repassa o detalhe do servidor (qual campo)', () => {
    const r = interpretarErroRpc({ code: 'TC003', message: 'informe quantas latas já chegaram' }, 'contagem');
    expect(r.mensagem).toContain('informe quantas latas já chegaram');
  });

  it('código desconhecido ou ausente nunca vira toast genérico mudo', () => {
    expect(interpretarErroRpc({ code: 'XX000', message: 'boom' }, 'recarga').mensagem).toBe('[XX000] Recarga não foi salva (boom).');
    expect(interpretarErroRpc(new Error('quebrou'), 'recarga').mensagem).toBe('[sem código] Recarga não foi salva (quebrou).');
  });
});

describe('client_uuid: um por contagem, reusado em todo reenvio', () => {
  const novo = () => 'novo';

  it('clientUuidDepois', () => {
    expect(clientUuidDepois('u1', 'salvo', false, novo)).toBe('novo');
    expect(clientUuidDepois('u1', 'na_fila', false, novo)).toBe('novo');
    expect(clientUuidDepois('u1', 'recusado', false, novo)).toBe('u1');
    expect(clientUuidDepois('u1', 'recusado', true, novo)).toBe('novo');
  });

  it('enviarRegistro: fila (null) → na_fila; recusa TC003 mantém o uuid; TC004 troca', async () => {
    const payload = { client_uuid: 'u1' };
    const fila = await enviarRegistro(payload, async () => null, 'contagem', novo);
    expect([fila.desfecho, fila.proximoUuid]).toEqual(['na_fila', 'novo']);

    const tc003 = await enviarRegistro(payload, async () => { throw { code: 'TC003', message: 'x' }; }, 'contagem', novo);
    expect([tc003.desfecho, tc003.proximoUuid, tc003.erro?.codigo]).toEqual(['recusado', 'u1', 'TC003']);

    const tc004 = await enviarRegistro(payload, async () => { throw { code: 'TC004', message: 'x' }; }, 'contagem', novo);
    expect([tc004.desfecho, tc004.proximoUuid]).toEqual(['recusado', 'novo']);

    const ok = await enviarRegistro(payload, async () => ({ id: 1 }), 'contagem', novo);
    expect([ok.desfecho, ok.proximoUuid, ok.resultado]).toEqual(['salvo', 'novo', { id: 1 }]);
  });

  it('gerarClientUuid devolve UUID v4 válido e distinto', () => {
    const a = gerarClientUuid();
    expect(a).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
    expect(gerarClientUuid()).not.toBe(a);
  });
});
