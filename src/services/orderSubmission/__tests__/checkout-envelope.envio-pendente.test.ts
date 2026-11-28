import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import {
  carrinhoEhEnvioPendente, itensDaFingerprintDoCarrinho, decidirEnvelopeDoCliente, type CheckoutEnvelope,
  gravarEnvelopeNoDisco, lerEnvelopesDoDisco, envioJaProtegidoNoDisco, CHECKOUT_ENV_KEY,
  CHECKOUT_ENVS_KEY, removerEnvelopeDoDisco, decidirEnvelopeNaLista, envelopeDoCliente, envelopeDoRascunho,
} from '../checkout-envelope';

// P0-5 (follow-up Codex do #4271): a reprecificação automática não pode mexer no carrinho do envio pendente.
const produto = (account: string, codigo: number, quantity: number, unit_price: number) => ({
  type: 'product', account, quantity, unit_price, product: { omie_codigo_produto: codigo },
});
const CARRINHO = [produto('oben', 11, 2, 10), produto('colacor', 22, 1, 7.5)];
const UUID_A = '6f1c2a9e-0000-4000-8000-00000000000a';

function envelopeDe(cart: typeof CARRINHO, committed = true): CheckoutEnvelope {
  const { fingerprint } = decidirEnvelopeDoCliente(null, { customerUserId: UUID_A, localUserId: UUID_A, codigoCliente: 173 }, itensDaFingerprintDoCarrinho(cart));
  return { checkoutId: 'ck-1', fingerprint, committed, customerUserId: UUID_A, origem: 'web_staff', atendimentoId: null } as CheckoutEnvelope;
}

describe('itensDaFingerprintDoCarrinho', () => {
  it('só produto Oben/Colacor entra (serviço e tinta de outra conta ficam fora)', () => {
    const itens = itensDaFingerprintDoCarrinho([
      ...CARRINHO,
      { type: 'service', quantity: 1, unit_price: 50 },
      produto('afiacao', 33, 1, 1),
    ]);
    expect(itens).toEqual([
      { account: 'oben', omie_codigo_produto: 11, quantity: 2, unit_price: 10 },
      { account: 'colacor', omie_codigo_produto: 22, quantity: 1, unit_price: 7.5 },
    ]);
  });
});

describe('carrinhoEhEnvioPendente', () => {
  const env = envelopeDe(CARRINHO);

  it('CONTROLE: o carrinho idêntico ao enviado É o envio pendente (e o submit o reusaria)', () => {
    expect(carrinhoEhEnvioPendente(env, itensDaFingerprintDoCarrinho(CARRINHO))).toBe(true);
    expect(decidirEnvelopeDoCliente(env, { customerUserId: UUID_A, localUserId: UUID_A, codigoCliente: 173 },
      itensDaFingerprintDoCarrinho(CARRINHO)).decision).toBe('reuse');
  });

  it('a ordem dos itens não importa', () => {
    expect(carrinhoEhEnvioPendente(env, itensDaFingerprintDoCarrinho([...CARRINHO].reverse()))).toBe(true);
  });

  it('preço reprecificado em 1 centavo já NÃO é o mesmo envio (é exatamente o que a trava impede)', () => {
    const repreciado = [produto('oben', 11, 2, 10.01), CARRINHO[1]];
    expect(carrinhoEhEnvioPendente(env, itensDaFingerprintDoCarrinho(repreciado))).toBe(false);
    expect(decidirEnvelopeDoCliente(env, { customerUserId: UUID_A, localUserId: UUID_A, codigoCliente: 173 },
      itensDaFingerprintDoCarrinho(repreciado)).decision).toBe('conflict');
  });

  it('envelope NÃO comprometido não congela nada', () => {
    expect(carrinhoEhEnvioPendente(envelopeDe(CARRINHO, false), itensDaFingerprintDoCarrinho(CARRINHO))).toBe(false);
  });

  it('sem envelope, carrinho vazio ou outros itens → não congela', () => {
    expect(carrinhoEhEnvioPendente(null, itensDaFingerprintDoCarrinho(CARRINHO))).toBe(false);
    expect(carrinhoEhEnvioPendente(env, [])).toBe(false);
    expect(carrinhoEhEnvioPendente(env, itensDaFingerprintDoCarrinho([CARRINHO[0]]))).toBe(false);
    expect(carrinhoEhEnvioPendente(env, itensDaFingerprintDoCarrinho([produto('oben', 11, 3, 10), CARRINHO[1]]))).toBe(false);
  });

  it('não depende do usuário selecionado: na (re)seleção o usuário fica nulo e a trava não pisca', () => {
    // A chave do cliente não entra na comparação — só os itens.
    const envOutraChave = { ...env, fingerprint: `999#${env.fingerprint.split('#')[1]}` };
    expect(carrinhoEhEnvioPendente(envOutraChave, itensDaFingerprintDoCarrinho(CARRINHO))).toBe(true);
  });

  it('envelope SÓ de serviço (itens vazios na fp) não congela o carrinho vazio', () => {
    expect(carrinhoEhEnvioPendente(envelopeDe([]), [])).toBe(false);
  });

  it('envelope legado com fp sem "#" não congela (fail-open aqui é o comportamento de sempre)', () => {
    expect(carrinhoEhEnvioPendente({ ...env, fingerprint: 'lixo' }, itensDaFingerprintDoCarrinho(CARRINHO))).toBe(false);
  });
});

// P0-7: o disco é a proteção. Um Storage em memória, com `setItem` que pode recusar (cota cheia).
class StorageFalso {
  dados = new Map<string, string>();
  recusar = false;
  getItem(k: string) { return this.dados.get(k) ?? null; }
  setItem(k: string, v: string) {
    if (this.recusar) throw new DOMException('cheio', 'QuotaExceededError');
    this.dados.set(k, v);
  }
  removeItem(k: string) { this.dados.delete(k); }
}

describe('envelope no disco (P0-7)', () => {
  let disco: StorageFalso;
  beforeEach(() => { disco = new StorageFalso(); vi.stubGlobal('localStorage', disco); });
  afterEach(() => { vi.unstubAllGlobals(); });

  it('CONTROLE: gravar devolve true e o envelope volta igual', () => {
    const env = envelopeDe(CARRINHO);
    expect(gravarEnvelopeNoDisco(env)).toBe(true);
    expect(lerEnvelopesDoDisco()).toEqual([env]);
    expect(disco.getItem(CHECKOUT_ENVS_KEY)).not.toBeNull();
  });

  it('cota cheia: gravar devolve FALSE e o disco fica como estava', () => {
    disco.recusar = true;
    expect(gravarEnvelopeNoDisco(envelopeDe(CARRINHO))).toBe(false);
    expect(lerEnvelopesDoDisco()).toEqual([]);
  });

  it('envio já protegido: só quando o disco tem o MESMO checkoutId comprometido', () => {
    const env = envelopeDe(CARRINHO);
    expect(envioJaProtegidoNoDisco('ck-1')).toBe(false); // disco vazio
    gravarEnvelopeNoDisco(env);
    expect(envioJaProtegidoNoDisco('ck-1')).toBe(true);
    expect(envioJaProtegidoNoDisco('ck-outro')).toBe(false); // envelope NOVO não está no disco
    gravarEnvelopeNoDisco(envelopeDe(CARRINHO, false));
    expect(envioJaProtegidoNoDisco('ck-1')).toBe(false); // não comprometido não protege
  });
});

// Envelope por TITULAR (r3 do Codex no #4271) + P0-6 (multi-aba): uma lista, não uma vaga única.
const UUID_B = '6f1c2a9e-0000-4000-8000-00000000000b';
const ID_A = { customerUserId: UUID_A, localUserId: UUID_A, codigoCliente: 173 };
const ID_B = { customerUserId: UUID_B, localUserId: UUID_B, codigoCliente: 360 };
const OUTRO_CARRINHO = [produto('oben', 11, 3, 10)];
function envelopeDoTitular(id: typeof ID_A, checkoutId: string, cart = CARRINHO): CheckoutEnvelope {
  const { fingerprint } = decidirEnvelopeDoCliente(null, id, itensDaFingerprintDoCarrinho(cart));
  return { checkoutId, fingerprint, committed: true, customerUserId: id.customerUserId, origem: 'web_staff', atendimentoId: null };
}

describe('envelope por titular e multi-aba', () => {
  let disco: StorageFalso;
  beforeEach(() => { disco = new StorageFalso(); vi.stubGlobal('localStorage', disco); });
  afterEach(() => { vi.unstubAllGlobals(); });

  it('CONTROLE: A e B convivem no disco e cada um acha o SEU', () => {
    const a = envelopeDoTitular(ID_A, 'ck-a');
    const b = envelopeDoTitular(ID_B, 'ck-b');
    gravarEnvelopeNoDisco(a); gravarEnvelopeNoDisco(b);
    expect(lerEnvelopesDoDisco().map(e => e.checkoutId).sort()).toEqual(['ck-a', 'ck-b']);
    expect(envelopeDoCliente(lerEnvelopesDoDisco(), ID_A)?.checkoutId).toBe('ck-a');
    expect(envelopeDoCliente(lerEnvelopesDoDisco(), ID_B)?.checkoutId).toBe('ck-b');
  });

  it('"Trocar e limpar" de B (remover o de B) NÃO apaga a proteção de A', () => {
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_A, 'ck-a'));
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_B, 'ck-b'));
    removerEnvelopeDoDisco('ck-b');
    expect(lerEnvelopesDoDisco().map(e => e.checkoutId)).toEqual(['ck-a']);
    expect(envioJaProtegidoNoDisco('ck-a')).toBe(true);
  });

  it('B com o envelope comprometido de A na tela decide NEW (não conflict que obrigava a limpar)', () => {
    const lista = [envelopeDoTitular(ID_A, 'ck-a')];
    expect(decidirEnvelopeNaLista(lista, ID_B, itensDaFingerprintDoCarrinho(OUTRO_CARRINHO)).decision).toBe('new');
  });

  it('A reenviando o MESMO carrinho reusa o checkoutId de A; outro carrinho de A é conflict', () => {
    const lista = [envelopeDoTitular(ID_B, 'ck-b'), envelopeDoTitular(ID_A, 'ck-a')];
    const reuso = decidirEnvelopeNaLista(lista, ID_A, itensDaFingerprintDoCarrinho(CARRINHO));
    expect(reuso.decision).toBe('reuse');
    expect(reuso.envelope?.checkoutId).toBe('ck-a');
    const outro = decidirEnvelopeNaLista(lista, ID_A, itensDaFingerprintDoCarrinho(OUTRO_CARRINHO));
    expect(outro.decision).toBe('conflict');
    expect(outro.envelope?.checkoutId).toBe('ck-a');
  });

  it('P0-6: a 2ª aba, que leu o disco ANTES do envio da 1ª, relê no envio e reusa o checkoutId da 1ª', () => {
    const naMontagemDaAba2 = lerEnvelopesDoDisco();
    expect(naMontagemDaAba2).toEqual([]);
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_A, 'ck-aba1')); // a aba 1 envia
    const noEnvioDaAba2 = decidirEnvelopeNaLista(lerEnvelopesDoDisco(), ID_A, itensDaFingerprintDoCarrinho(CARRINHO));
    expect(noEnvioDaAba2.decision).toBe('reuse');
    expect(noEnvioDaAba2.envelope?.checkoutId).toBe('ck-aba1');
  });

  it('P0-6: o sucesso/descarte de uma aba remove SÓ o próprio checkoutId', () => {
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_A, 'ck-aba1'));
    removerEnvelopeDoDisco('ck-aba2');
    expect(envioJaProtegidoNoDisco('ck-aba1')).toBe(true);
    expect(disco.getItem(CHECKOUT_ENV_KEY)).not.toBeNull(); // o espelho da aba 1 também fica
  });

  it('vaga antiga (gravada antes do Publish / aba no build velho) é lida e removida pelo checkoutId', () => {
    const antigo = envelopeDoTitular(ID_A, 'ck-velho');
    disco.dados.set(CHECKOUT_ENV_KEY, JSON.stringify(antigo));
    expect(envelopeDoCliente(lerEnvelopesDoDisco(), ID_A)?.checkoutId).toBe('ck-velho');
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_B, 'ck-b')); // o espelho passa a ser o de B…
    disco.dados.set(CHECKOUT_ENV_KEY, JSON.stringify(antigo)); // …mas a aba velha regrava o dela
    removerEnvelopeDoDisco('ck-velho');
    expect(lerEnvelopesDoDisco().map(e => e.checkoutId)).toEqual(['ck-b']);
  });

  it('P0 (revisão): envelope SÓ na vaga antiga é migrado para a lista quando outro cliente grava', () => {
    disco.dados.set(CHECKOUT_ENV_KEY, JSON.stringify(envelopeDoTitular(ID_A, 'ck-velho')));
    expect(gravarEnvelopeNoDisco(envelopeDoTitular(ID_B, 'ck-b'))).toBe(true);
    expect(envioJaProtegidoNoDisco('ck-velho')).toBe(true);
    expect(JSON.parse(disco.getItem(CHECKOUT_ENVS_KEY) ?? '[]').map((e: CheckoutEnvelope) => e.checkoutId)).toEqual(['ck-velho', 'ck-b']);
  });

  it('remover OUTRO checkoutId não toca o envelope que só a aba no build velho gravou na vaga antiga', () => {
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_B, 'ck-b'));
    disco.dados.set(CHECKOUT_ENV_KEY, JSON.stringify(envelopeDoTitular(ID_A, 'ck-velho'))); // aba velha grava
    removerEnvelopeDoDisco('ck-b');
    expect(envioJaProtegidoNoDisco('ck-velho')).toBe(true);
  });

  it('remover o espelhado re-espelha um comprometido que sobrou (rollback ainda vê o pendente)', () => {
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_A, 'ck-a'));
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_B, 'ck-b')); // espelho = B
    removerEnvelopeDoDisco('ck-b');
    expect(JSON.parse(disco.getItem(CHECKOUT_ENV_KEY) ?? 'null')?.checkoutId).toBe('ck-a');
    removerEnvelopeDoDisco('ck-a');
    expect(disco.getItem(CHECKOUT_ENV_KEY)).toBeNull();
  });

  it('espelho: a vaga antiga guarda o último envelope gravado (rollback do front não perde a proteção)', () => {
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_A, 'ck-a'));
    expect(JSON.parse(disco.getItem(CHECKOUT_ENV_KEY) ?? 'null')?.checkoutId).toBe('ck-a');
  });

  it('lista corrompida: a vaga antiga ainda protege', () => {
    disco.dados.set(CHECKOUT_ENVS_KEY, '{quebrado');
    disco.dados.set(CHECKOUT_ENV_KEY, JSON.stringify(envelopeDoTitular(ID_A, 'ck-a')));
    expect(envioJaProtegidoNoDisco('ck-a')).toBe(true);
  });

  it('cota cheia na 2ª gravação: devolve false e o envelope de A continua no disco', () => {
    gravarEnvelopeNoDisco(envelopeDoTitular(ID_A, 'ck-a'));
    disco.recusar = true;
    expect(gravarEnvelopeNoDisco(envelopeDoTitular(ID_B, 'ck-b'))).toBe(false);
    expect(lerEnvelopesDoDisco().map(e => e.checkoutId)).toEqual(['ck-a']);
  });

  it('envelope legado SEM titular congelado: é do cliente só pela chave (código/vínculo)', () => {
    const { fingerprint } = decidirEnvelopeDoCliente(null, { customerUserId: null, localUserId: null, codigoCliente: 173 }, itensDaFingerprintDoCarrinho(CARRINHO));
    const legado: CheckoutEnvelope = { checkoutId: 'ck-leg', fingerprint, committed: true };
    expect(envelopeDoCliente([legado], ID_A)?.checkoutId).toBe('ck-leg');
    expect(envelopeDoCliente([legado], ID_B)).toBeNull();
    expect(envelopeDoCliente([legado], { customerUserId: null, localUserId: null, codigoCliente: null })).toBeNull();
  });

  it('o comprometido vence o não comprometido do mesmo cliente', () => {
    const solto = { ...envelopeDoTitular(ID_A, 'ck-solto'), committed: false };
    const preso = envelopeDoTitular(ID_A, 'ck-preso');
    expect(envelopeDoCliente([solto, preso], ID_A)?.checkoutId).toBe('ck-preso');
  });

  it('rascunho COM titular: só o envelope dele, nunca o de outro cliente com os mesmos itens', () => {
    const lista = [envelopeDoTitular(ID_B, 'ck-b'), envelopeDoTitular(ID_A, 'ck-a')];
    expect(envelopeDoRascunho(lista, { codigo: 173, userId: UUID_A, cart: CARRINHO })?.checkoutId).toBe('ck-a');
    expect(envelopeDoRascunho([envelopeDoTitular(ID_B, 'ck-b')], { codigo: 173, userId: UUID_A, cart: CARRINHO })).toBeNull();
  });

  it('rascunho ANTIGO (sem titular): acha o envelope pelos itens do envio; carrinho diferente não acha', () => {
    const lista = [envelopeDoTitular(ID_A, 'ck-a')];
    expect(envelopeDoRascunho(lista, { codigo: 173, userId: null, cart: CARRINHO })?.checkoutId).toBe('ck-a');
    expect(envelopeDoRascunho(lista, { codigo: 173, userId: null, cart: OUTRO_CARRINHO })).toBeNull();
  });

  it('rascunho antigo + envelope legado: acha pelo código Oben mesmo com o carrinho editado', () => {
    const { fingerprint } = decidirEnvelopeDoCliente(null, { customerUserId: null, localUserId: null, codigoCliente: 173 }, itensDaFingerprintDoCarrinho(CARRINHO));
    const legado: CheckoutEnvelope = { checkoutId: 'ck-leg', fingerprint, committed: true };
    expect(envelopeDoRascunho([legado], { codigo: 173, userId: null, cart: OUTRO_CARRINHO })?.checkoutId).toBe('ck-leg');
  });

  it('o titular congelado de OUTRO usuário nunca é deste, nem com o mesmo código Oben', () => {
    const deOutro = { ...envelopeDoTitular(ID_A, 'ck-a'), customerUserId: UUID_B };
    expect(envelopeDoCliente([deOutro], ID_A)).toBeNull();
  });
});

describe('fiação no hook', () => {
  const hook = readFileSync(resolve(__dirname, '../../../hooks/useUnifiedOrder.ts'), 'utf8');

  it('o efeito de reprecificação devolve `prev` intacto quando o carrinho é o envio pendente', () => {
    const ini = hook.indexOf('if (precoPartidaLoading) return;');
    expect(ini).toBeGreaterThan(-1);
    const trava = hook.indexOf('if ([checkoutEnvRef.current, ...lerEnvelopesDoDisco()].some(e => carrinhoEhEnvioPendente(e, itensAgora))) return prev;', ini);
    const reprecifica = hook.indexOf('const novo = getProductPrice(p.product);', ini);
    expect(trava).toBeGreaterThan(ini);
    expect(trava).toBeLessThan(reprecifica);
  });

  it('o envio monta a fp com o MESMO helper', () => {
    expect(hook).toContain('const fpItems = itensDaFingerprintDoCarrinho([...obenProductItems, ...colacorProductItems]);');
  });
});
