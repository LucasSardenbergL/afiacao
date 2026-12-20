import { readFileSync } from 'node:fs';
import { describe, it, expect } from 'vitest';
import { waPhoneCandidates, parseInboundWebhook, is24hWindowOpen, parseStatusWebhook, isStatusUpgrade, waChaveTelefone, waCandidatosChave, contarMensagensInvalidas, isParadaSql, processarLote, paradasIlegiveis, ocorrenciasDeParada } from './inbound';

describe('waPhoneCandidates', () => {
  it('normaliza E.164 do WhatsApp (móvel 13 dígitos) e gera variante sem o 9', () => {
    const c = waPhoneCandidates('5537998765432');
    expect(c).toContain('37998765432');
    expect(c).toContain('3798765432');
  });
  it('normaliza fixo (12 dígitos) sem inventar 9', () => {
    const c = waPhoneCandidates('553733334444');
    expect(c).toContain('3733334444');
    expect(c).not.toContain('37933334444');
  });
  it('aceita número já sem 55 e com máscara', () => {
    const c = waPhoneCandidates('(37) 99876-5432');
    expect(c).toContain('37998765432');
  });
  it('retorna vazio pra entrada inválida', () => {
    expect(waPhoneCandidates('')).toEqual([]);
    expect(waPhoneCandidates(null as unknown as string)).toEqual([]);
  });
});

describe('parseInboundWebhook', () => {
  const textPayload = {
    entry: [{ changes: [{ value: {
      contacts: [{ profile: { name: 'Marcenaria Silva' }, wa_id: '5537998765432' }],
      messages: [{ from: '5537998765432', id: 'wamid.ABC', timestamp: '1716900000', type: 'text', text: { body: 'preciso de lixa 120' } }],
    } }] }],
  };
  it('extrai mensagem de texto com remetente, id, corpo, nome e timestamp', () => {
    const r = parseInboundWebhook(textPayload);
    expect(r).toHaveLength(1);
    expect(r[0]).toMatchObject({ waMessageId: 'wamid.ABC', fromPhone: '5537998765432', type: 'text', body: 'preciso de lixa 120', contactName: 'Marcenaria Silva' });
    expect(r[0].waTimestamp).toBeInstanceOf(Date);
  });
  it('extrai áudio com media_id e body nulo', () => {
    const p = { entry: [{ changes: [{ value: { messages: [{ from: '5537998765432', id: 'wamid.AUD', timestamp: '1716900001', type: 'audio', audio: { id: 'media-1' } }] } }] }] };
    const r = parseInboundWebhook(p);
    expect(r[0]).toMatchObject({ type: 'audio', mediaId: 'media-1', body: null });
  });
  it('retorna [] pra payload de status (sem messages)', () => {
    const status = { entry: [{ changes: [{ value: { statuses: [{ id: 'wamid.X', status: 'delivered' }] } }] }] };
    expect(parseInboundWebhook(status)).toEqual([]);
  });
  it('retorna [] pra payload malformado/nulo', () => {
    expect(parseInboundWebhook(null)).toEqual([]);
    expect(parseInboundWebhook({})).toEqual([]);
    expect(parseInboundWebhook({ entry: [{}] })).toEqual([]);
  });
});

describe('is24hWindowOpen', () => {
  const now = new Date('2026-05-28T15:00:00Z');
  it('aberta se última entrada do cliente < 24h', () => {
    expect(is24hWindowOpen(new Date('2026-05-28T10:00:00Z'), now)).toBe(true);
  });
  it('fechada se >= 24h', () => {
    expect(is24hWindowOpen(new Date('2026-05-27T14:59:00Z'), now)).toBe(false);
  });
  it('fechada se nunca houve entrada', () => {
    expect(is24hWindowOpen(null, now)).toBe(false);
  });
  it('aceita string ISO', () => {
    expect(is24hWindowOpen('2026-05-28T14:00:00Z', now)).toBe(true);
  });
});

// --- statuses do webhook (núcleo HSM) ---
describe('parseStatusWebhook', () => {
  const payload = {
    entry: [
      {
        changes: [
          {
            value: {
              statuses: [
                { id: 'wamid.A', status: 'delivered', timestamp: '1760000000', recipient_id: '5537999990000' },
                {
                  id: 'wamid.B',
                  status: 'failed',
                  timestamp: '1760000001',
                  errors: [{ code: 131047, title: 'Re-engagement message' }],
                },
              ],
            },
          },
        ],
      },
    ],
  };
  it('extrai id, status, erro e timestamp', () => {
    const out = parseStatusWebhook(payload);
    expect(out).toHaveLength(2);
    expect(out[0]).toMatchObject({ waMessageId: 'wamid.A', status: 'delivered', erro: null });
    expect(out[0].waTimestamp?.getTime()).toBe(1760000000 * 1000);
    expect(out[1]).toMatchObject({ waMessageId: 'wamid.B', status: 'failed' });
    expect(out[1].erro).toMatch(/131047/);
  });
  it('payload sem statuses → []', () => {
    expect(parseStatusWebhook({ entry: [{ changes: [{ value: { messages: [] } }] }] })).toEqual([]);
    expect(parseStatusWebhook(null)).toEqual([]);
  });
  it('status desconhecido é descartado (não inventa estado)', () => {
    const p = { entry: [{ changes: [{ value: { statuses: [{ id: 'x', status: 'warmed_up' }] } }] }] };
    expect(parseStatusWebhook(p)).toEqual([]);
  });
});

describe('isStatusUpgrade', () => {
  it('progride sent→delivered→read e nunca regride (webhooks chegam fora de ordem)', () => {
    expect(isStatusUpgrade('sent', 'delivered')).toBe(true);
    expect(isStatusUpgrade('read', 'delivered')).toBe(false);
    expect(isStatusUpgrade('delivered', 'delivered')).toBe(false);
    expect(isStatusUpgrade(null, 'sent')).toBe(true);
    expect(isStatusUpgrade('queued', 'sent')).toBe(true);
  });
  it('failed é terminal e sempre vence', () => {
    expect(isStatusUpgrade('read', 'failed')).toBe(true);
    expect(isStatusUpgrade('failed', 'delivered')).toBe(false);
  });
});

// Chave da conversa: os MESMOS casos de db/test-whatsapp-disparo-rota.sh (W1*) contra public.whatsapp_chave_telefone.
describe('waChaveTelefone (espelho de public.whatsapp_chave_telefone)', () => {
  it.each([
    ['+5537999990001', '37999990001'],          // W1  from BR (inbound passa '+' || from)
    ['(37) 99999-0001', '37999990001'],         // W1b cadastro BR sem DDI
    ['+33987654321', '+33987654321'],           // W1c from estrangeiro
    ['+33 9 87 65 43 21', '+33987654321'],      // W1d cadastro com DDI estrangeiro explícito
    ['0033 987654321', '+33987654321'],         // W1e 00 + DDI estrangeiro
    ['0055 37 99999-0001', '37999990001'],      // W1f 0055
    ['(33) 98765-4321', '33987654321'],         // W1h sem DDI = o brasileiro, não a França
  ])('%s ⇒ %s', (entrada, chave) => expect(waChaveTelefone(entrada)).toBe(chave));
  it('regra da tabela única: formato inteiro, \\s nas pontas (W1i-W1k)', () => {
    expect(waChaveTelefone('\t+33 9 87 65 43 21\n')).toBe('+33987654321');
    expect(waChaveTelefone('(37) 9999-0001 ramal 2')).toBeNull();
    expect(waChaveTelefone('+55 99999-0001')).toBeNull();
    expect(waChaveTelefone('(00) 99999-0001')).toBeNull(); // DDD fora da Anatel
    expect(waChaveTelefone('(37) 89999-0001')).toBeNull(); // 11 dígitos sem o 9
  });
  it('ilegível ⇒ null (W1g)', () => {
    expect(waChaveTelefone('+55 37 9999')).toBeNull();
    expect(waChaveTelefone('abc')).toBeNull();
    expect(waChaveTelefone(null)).toBeNull();
  });
  it('variantes: celular com/sem o 9; fixo só ele', () => {
    expect(waCandidatosChave('37932220001')).toEqual(['37932220001', '3732220001']);
    expect(waCandidatosChave('3732220001')).toEqual(['3732220001']);
  });
});

describe('parseInboundWebhook — tipo original (Codex r7 P1-7)', () => {
  const env = (m: unknown) => ({ entry: [{ changes: [{ value: { messages: [m] } }] }] });
  const ok = { from: '5537999990001', id: 'wamid.OK', timestamp: '1716900000', type: 'text', text: { body: 'PARAR' } };
  it('controle: mensagem íntegra passa e não conta como inválida', () => {
    expect(parseInboundWebhook(env(ok))).toHaveLength(1);
    expect(contarMensagensInvalidas(env(ok))).toBe(0);
  });
  it('PARAR sem id não some em silêncio: é recusada E contada', () => {
    const { id: _id, ...semId } = ok;
    expect(parseInboundWebhook(env(semId))).toEqual([]);
    expect(contarMensagensInvalidas(env(semId))).toBe(1);
  });
  it('body em array não vira texto por coerção', () => {
    const p = env({ ...ok, text: { body: ['OFERTAS'] } });
    expect(parseInboundWebhook(p)).toEqual([]);
    expect(contarMensagensInvalidas(p)).toBe(1);
  });
  it('remetente com ramal ou máscara não é reduzido a dígitos', () => {
    for (const from of ['553799990001x9', '+5537999990001', '55 37 99999-0001', 5537999990001]) {
      const p = env({ ...ok, from });
      expect(parseInboundWebhook(p)).toEqual([]);
      expect(contarMensagensInvalidas(p)).toBe(1);
    }
  });
  it('legenda que não é string recusa a mídia (um PARAR ali não pode sumir)', () => {
    const p = env({ from: '5537999990001', id: 'wamid.IMG', type: 'image', image: { id: 'm1', caption: ['PARAR'] } });
    expect(contarMensagensInvalidas(p)).toBe(1);
  });
});

describe('webhook — timestamp e estrutura (Codex r8 P0-4/P1-4)', () => {
  const env = (m: unknown) => ({ entry: [{ changes: [{ value: { messages: [m] } }] }] });
  const ok = { from: '5537999990001', id: 'wamid.OK', timestamp: '1716900000', type: 'text', text: { body: 'PARAR' } };
  it('timestamp em array não vira 1970: o PARAR passa SEM instante (o banco usa o relógio) e conta como inválido', () => {
    const p = env({ ...ok, timestamp: [] });
    const r = parseInboundWebhook(p);
    expect(r).toHaveLength(1);
    expect(r[0].waTimestamp).toBeNull();
    expect(contarMensagensInvalidas(p)).toBe(1);
  });
  it('timestamp fracionário, negativo, antigo demais ou depois de 9999 ⇒ null e inválido', () => {
    for (const timestamp of ['1716900000.5', '-1', '0', '253402300800', 1716900000.5]) {
      const p = env({ ...ok, timestamp });
      expect(parseInboundWebhook(p)[0].waTimestamp).toBeNull();
      expect(contarMensagensInvalidas(p)).toBe(1);
    }
  });
  it('controle: timestamp inteiro como número também vale', () => {
    const p = env({ ...ok, timestamp: 1716900000 });
    expect(parseInboundWebhook(p)[0].waTimestamp?.toISOString()).toBe('2024-05-28T12:40:00.000Z');
    expect(contarMensagensInvalidas(p)).toBe(0);
  });
  it('messages como OBJETO (não lista) é erro de estrutura — não some com received: 0', () => {
    expect(contarMensagensInvalidas({ entry: [{ changes: [{ value: { messages: ok } }] }] })).toBe(1);
    expect(contarMensagensInvalidas({ entry: { changes: [] } })).toBe(1);
    expect(contarMensagensInvalidas({ entry: [{ changes: {} }] })).toBe(1);
  });
  it('controle: webhook só de status (sem messages) não é erro', () => {
    expect(contarMensagensInvalidas({ entry: [{ changes: [{ value: { statuses: [{ id: 'x', status: 'sent' }] } }] }] })).toBe(0);
    expect(contarMensagensInvalidas({})).toBe(0);
  });
});

describe('parseStatusWebhook — elemento malformado (Codex r9 P1-1)', () => {
  it('null/número em statuses é ignorado, sem lançar — o PARAR do mesmo lote não cai junto', () => {
    const p = { entry: [{ changes: [{ value: { statuses: [null, 7, { id: 'wamid.S', status: 'delivered' }] } }] }] };
    expect(() => parseStatusWebhook(p)).not.toThrow();
    expect(parseStatusWebhook(p)).toHaveLength(1);
  });
});

describe('lote do webhook — duas fases (Codex r10 P0-2/P0-3/P1-4)', () => {
  const m = (body: string | null) => ({ body });
  it('classificação idêntica ao SQL: quebra de linha interna, acento, pontuação', () => {
    expect(isParadaSql('PA\nRAR')).toBe(true);
    expect(isParadaSql('  Parar! ')).toBe(true);
    expect(isParadaSql('DESCADASTRÁR')).toBe(true);
    expect(isParadaSql('PA\tRAR')).toBe(true);
    expect(isParadaSql('PARAR AGORA')).toBe(false);
    expect(isParadaSql(null)).toBe(false);
  });
  it('a 1ª parada que falha NÃO impede as outras; falha ⇒ 503 antes do OFERTAS', async () => {
    const vistos: string[] = [];
    const r = await processarLote([m('OFERTAS'), m('PARAR'), m('SAIR')], 0, async (x) => {
      vistos.push(x.body ?? '');
      if (x.body === 'PARAR') throw new Error('22023');
    });
    expect(r).toEqual({ status: 503, falhas: 1 });
    expect(vistos).toEqual(['PARAR', 'SAIR']);
  });
  it('mensagem ilegível no lote ⇒ 422; as paradas entram admitidas e o OFERTAS é GRAVADO sem transição (decisão B)', async () => {
    const vistos: string[] = [];
    const r = await processarLote([m('OFERTAS'), m('PA\nRAR')], 1, async (x, admitir) => { vistos.push(`${x.body}:${admitir}`); });
    expect(r).toEqual({ status: 422, falhas: 0 });
    expect(vistos).toEqual(['PA\nRAR:true', 'OFERTAS:false']);
  });
  it('lote 422 cujo positivo falha ao gravar ⇒ 503 (a 1ª recepção tem de ficar registrada)', async () => {
    const r = await processarLote([m('OFERTAS')], 1, async () => { throw new Error('40001'); });
    expect(r).toEqual({ status: 503, falhas: 1 });
  });
  it('controle: lote limpo ⇒ 200, paradas antes do resto', async () => {
    const vistos: string[] = [];
    const r = await processarLote([m('OFERTAS'), m('VOLTAR'), m('Parar')], 0, async (x, admitir) => { vistos.push(`${x.body}:${admitir}`); });
    expect(r).toEqual({ status: 200, falhas: 0 });
    expect(vistos).toEqual(['Parar:true', 'OFERTAS:true', 'VOLTAR:true']);
  });
  it('a edge carrega o bloco <lote> VERBATIM', () => {
    const fonte = readFileSync('src/lib/whatsapp/inbound.ts', 'utf8');
    const bloco = fonte.slice(fonte.indexOf('// <lote>'), fonte.indexOf('// </lote>'));
    expect(bloco.length).toBeGreaterThan(500);
    expect(readFileSync('supabase/functions/whatsapp-inbound/index.ts', 'utf8')).toContain(bloco);
  });
});

describe('estrutura que não é objeto (Codex r11 P0-2)', () => {
  const ofertas = { id: 'w1', from: '5537999990001', type: 'text', text: { body: 'OFERTAS' }, timestamp: '1765000000' };
  it('mídia com legenda em LISTA ⇒ inválida (o PARAR não some como "sem legenda")', () => {
    const p = { entry: [{ changes: [{ value: { messages: [ofertas,
      { id: 'w2', from: '5537999990001', type: 'image', image: [{ caption: 'PARAR' }], timestamp: '1765000000' }] } }] }] };
    expect(contarMensagensInvalidas(p)).toBe(1);
  });
  it('value em LISTA ⇒ erro estrutural', () => {
    const p = { entry: [{ changes: [{ value: { messages: [ofertas] } }, { value: [{ messages: [ofertas] }] }] }] };
    expect(contarMensagensInvalidas(p)).toBe(1);
  });
  it('entry/change nulos ⇒ erro estrutural; controle: legenda em objeto é válida', () => {
    expect(contarMensagensInvalidas({ entry: [null, { changes: [7] }] })).toBe(2);
    const ok = { entry: [{ changes: [{ value: { messages: [{ id: 'w3', from: '5537999990001', type: 'image', image: { caption: 'PARAR' }, timestamp: '1765000000' }] } }] }] };
    expect(contarMensagensInvalidas(ok)).toBe(0);
    expect(parseInboundWebhook(ok)[0]?.body).toBe('PARAR');
  });
});

describe('discriminador e envelope (Codex r12 P0-1)', () => {
  const msg = (type: unknown) => ({ id: 'w9', from: '5537999990001', type, text: { body: 'PARAR' }, timestamp: '1765000000' });
  const lote = (m: unknown) => ({ entry: [{ changes: [{ value: { messages: [m] } }] }] });
  it('type vazio ou com espaço ⇒ inválida (o PARAR não vira system com 200)', () => {
    expect(contarMensagensInvalidas(lote(msg('')))).toBe(1);
    expect(contarMensagensInvalidas(lote(msg('text ')))).toBe(1);
  });
  it('`text` com outro tipo ⇒ inválida', () => {
    expect(contarMensagensInvalidas(lote(msg('image')))).toBe(1);
  });
  it('envelope raiz em lista ⇒ erro estrutural; controle: tipo text válido', () => {
    expect(contarMensagensInvalidas([lote(msg('text'))])).toBe(1);
    expect(contarMensagensInvalidas(lote(msg('text')))).toBe(0);
    expect(contarMensagensInvalidas(lote({ id: 'w8', from: '5537999990001', type: 'system', timestamp: '1765000000' }))).toBe(0);
  });
});

describe('conteúdo de outro tipo (Codex r13 P0-1)', () => {
  const lote = (m: unknown) => ({ entry: [{ changes: [{ value: { messages: [m] } }] }] });
  it('type text com image.caption PARAR ⇒ inválida (a legenda não some)', () => {
    expect(contarMensagensInvalidas(lote({ id: 'w1', from: '5537999990001', type: 'text', text: { body: 'OFERTAS' },
      image: { caption: 'PARAR' }, timestamp: '1765000000' }))).toBe(1);
  });
  it('type system com video/document ⇒ inválida; controle: image só com image', () => {
    expect(contarMensagensInvalidas(lote({ id: 'w2', from: '5537999990001', type: 'system', video: { caption: 'PARAR' }, timestamp: '1765000000' }))).toBe(1);
    expect(contarMensagensInvalidas(lote({ id: 'w3', from: '5537999990001', type: 'system', document: { caption: 'PARAR' }, timestamp: '1765000000' }))).toBe(1);
    expect(contarMensagensInvalidas(lote({ id: 'w4', from: '5537999990001', type: 'image', image: { caption: 'PARAR' }, timestamp: '1765000000' }))).toBe(0);
  });
});

describe('timestamp no futuro (decisão B: futuro decodificável é válido — a RPC decide)', () => {
  const lote = (ts: string) => ({ entry: [{ changes: [{ value: { messages: [
    { id: 'wf', from: '5537999990001', type: 'text', text: { body: 'VOLTAR' }, timestamp: ts }] } }] }] });
  const agora = Math.floor(Date.now() / 1000);
  it('1h à frente é horário VÁLIDO (não derruba o lote); a RPC não transiciona positivo com horário futuro', () => {
    expect(contarMensagensInvalidas(lote(String(agora + 3600)))).toBe(0);
    expect(parseInboundWebhook(lote(String(agora + 3600)))[0]?.waTimestamp?.getTime()).toBe((agora + 3600) * 1000);
  });
  it('fora de [2010, 9999] ⇒ inválida; controle: passado válido', () => {
    expect(contarMensagensInvalidas(lote('253402300800'))).toBe(1);
    expect(contarMensagensInvalidas(lote('1262303999'))).toBe(1);
    expect(contarMensagensInvalidas(lote(String(agora - 60)))).toBe(0);
  });
});

// D4 (Codex D3 P0-1/P0-2/P0-5): a ocorrência de parada que a edge REGISTRA = a que o trigger do bruto GRAVA em
// whatsapp_inbound_paradas. O mesmo arquivo-ouro é conferido aqui (TS) e no PG17 (db/test-whatsapp-disparo-rota.sh).
type CasoParidade = { nome: string; payload: unknown; esperado: Array<{ ocorrencia: string; chave: string | null }> };
const OURO = JSON.parse(readFileSync('db/fixtures/whatsapp-paradas-paridade.json', 'utf8')) as CasoParidade[];
const chaveDe = (from: string | null) => (from === null ? null : waChaveTelefone(`+${from}`));
const distintos = (xs: string[]) => [...new Set(xs)].sort();

describe('paridade da ocorrência de parada (edge × trigger do bruto)', () => {
  it('o arquivo-ouro tem casos', () => { expect(OURO.length).toBeGreaterThan(15); });
  for (const c of OURO) {
    it(`ouro: ${c.nome}`, () => {
      const tsOracle = distintos(ocorrenciasDeParada(c.payload, '<EV>').map((o) => `${o.ocorrencia}=${chaveDe(o.from) ?? '-'}`));
      expect(tsOracle).toEqual(distintos(c.esperado.map((e) => `${e.ocorrencia}=${e.chave ?? '-'}`)));
    });
    it(`a edge registra exatamente as ocorrências com remetente: ${c.nome}`, () => {
      const registradas = [
        ...parseInboundWebhook(c.payload).filter((m) => isParadaSql(m.body)).map((m) => m.waMessageId),
        ...paradasIlegiveis(c.payload, '<EV>').map((m) => m.waMessageId),
      ];
      expect(distintos(registradas)).toEqual(
        distintos(ocorrenciasDeParada(c.payload, '<EV>').filter((o) => o.from !== null).map((o) => o.ocorrencia)));
    });
  }
  it('a edge carrega o bloco <paradas> VERBATIM', () => {
    const fonte = readFileSync('src/lib/whatsapp/inbound.ts', 'utf8');
    const bloco = fonte.slice(fonte.indexOf('// <paradas>'), fonte.indexOf('// </paradas>'));
    expect(bloco.length).toBeGreaterThan(500);
    expect(readFileSync('supabase/functions/whatsapp-inbound/index.ts', 'utf8')).toContain(bloco);
  });
  it('id válido é ASCII imprimível 1..200 (paridade com whatsapp_inbound_msg_valida)', () => {
    const p = (id: string) => ({ entry: [{ changes: [{ value: { messages: [{ id, from: '5537999990001', type: 'text', text: { body: 'oi' }, timestamp: '1765000000' }] } }] }] });
    expect(parseInboundWebhook(p('wamid.HBgM=+/_-'))).toHaveLength(1);
    for (const ruim of ['a b', 'w\u00e91', '\u00a0w1', 'x'.repeat(201), '']) expect(parseInboundWebhook(p(ruim))).toHaveLength(0);
  });
});

describe('janela humana: vídeo e documento sem legenda levam o id da mídia (Codex D3 P1-7)', () => {
  const um = (m: Record<string, unknown>) => parseInboundWebhook({ entry: [{ changes: [{ value: { messages: [
    { id: 'w1', from: '5537999990001', timestamp: '1765000000', ...m }] } }] }] })[0];
  it('vídeo sem legenda ⇒ system com mídia', () => {
    expect(um({ type: 'video', video: { id: 'v1' } })).toMatchObject({ type: 'system', body: null, mediaId: 'v1' });
  });
  it('documento sem legenda ⇒ system com mídia', () => {
    expect(um({ type: 'document', document: { id: 'd1' } })).toMatchObject({ type: 'system', body: null, mediaId: 'd1' });
  });
  it('controle: reação segue system sem corpo nem mídia (não abre a janela)', () => {
    expect(um({ type: 'reaction', reaction: { message_id: 'x', emoji: '👍' } })).toMatchObject({ type: 'system', body: null, mediaId: null });
  });
});
