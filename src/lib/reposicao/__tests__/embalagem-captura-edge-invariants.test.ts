import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

// Invariante de segurança da edge de CAPTURA de preços Sayerlack (money-path):
// "não existe caminho de código que alcance o Efetivar" (spec 2026-07-14, §Fase 1).
// O incidente de ~R$82k com pedidos órfãos no portal é o motivo do gate. A edge de
// captura compartilha só o PADRÃO de login com a de envio — nunca os seletores de
// efetivação/gravação. Se qualquer um destes tokens aparecer no arquivo, o CI quebra.
const EDGE = resolve(process.cwd(), 'supabase/functions/sayerlack-captura-precos/index.ts');

// - btnSalvarNovoPedido: o botão "Efetivar Pedido" — o ÚNICO ponto que coloca pedido na Sayerlack.
// - efetivar: qualquer menção (código/seletor/texto de clique) — a captura nem conhece o conceito.
// - btnGravarItem / save-tab-preco-session: gravação de linha no rascunho — o fluxo de captura
//   lê a linha EM EDIÇÃO e cancela; não grava linha (zero estado no portal, nem em sessão).
const TOKENS_PROIBIDOS = ['btnSalvarNovoPedido', 'efetivar', 'btnGravarItem', 'save-tab-preco-session'];

describe('edge sayerlack-captura-precos: sem caminho até o Efetivar', () => {
  it('o arquivo da edge não contém nenhum token de efetivação/gravação', () => {
    const codigo = readFileSync(EDGE, 'utf8').toLowerCase();
    for (const token of TOKENS_PROIBIDOS) {
      expect(codigo.includes(token.toLowerCase()), `token proibido presente: ${token}`).toBe(false);
    }
  });
});

// Fulls de jul/ago/out/dez de 2026 morreram aos 150s do gateway com o run preso em 'running' e 0 preço gravado.
describe('edge sayerlack-captura-precos: worker vivo até gravar', () => {
  it('entrega ao waitUntil o MESMO trabalho que a resposta aguarda', () => {
    const fim = readFileSync(EDGE, 'utf8').split('const trabalho = processar();')[1];
    expect(fim, 'o processamento precisa sair numa promise única').toBeDefined();
    expect(fim).toMatch(/^\s*if \(!segurarWorker\(trabalho\)\)/);
    expect(fim).toMatch(/return await trabalho;\s*\}\);\s*$/);
  });
});

// A condição do preço é a que o portal traz: a captura lê o campo e nunca escolhe outra.
describe('edge sayerlack-captura-precos: condição de pagamento e item de pedido', () => {
  const codigo = readFileSync(EDGE, 'utf8');

  it('o campo da condição aparece UMA vez, na leitura da linha', () => {
    expect(codigo.split('#condicoes_pagamento')).toHaveLength(2);
    expect(codigo).toContain("var selCond = document.querySelector('#condicoes_pagamento');");
    expect(codigo).not.toMatch(/selCond\.(value|selectedIndex|dispatchEvent|click)/);
  });
  it('reserva o portal no banco antes de abrir, e sem reserva não abre', () => {
    const reserva = codigo.indexOf('rpc("reposicao_captura_portal_reservar"');
    expect(reserva).toBeGreaterThan(0);
    expect(reserva).toBeLessThan(codigo.indexOf('https://chrome.browserless.io'));
    expect(codigo).toMatch(/if \(reservaErr\) return jsonResponse\(500/);
    expect(codigo).toMatch(/if \(!r\.run_id\) return jsonResponse\(200, \{ ok: false/);
  });
  it('no item avulso, linha achada no rascunho só é limpa com autoria provada', () => {
    expect(codigo).toContain('...(modo === "sem_preco" ? [] : alvo.filter(');
    expect(codigo.match(/linhaAberta = item\.sku_portal;/g)).toHaveLength(1);
    // Todo cancelamento provado dentro do laço encerra a autoria.
    expect(codigo.match(/await exigirCancelamento\(i, '[a-z0-9_]+'\);\s*linhaAberta = null;/g)).toHaveLength(3);
    expect(codigo.match(/await exigirCancelamento\(i, /g)).toHaveLength(3);
  });
  it('modo desconhecido é recusado, nunca vira captura completa', () => {
    expect(codigo).toMatch(/body\.modo !== "sem_preco"\) \{\s*return jsonResponse\(400/);
  });
  it('no modo sem_preco a condição é exigida antes de gravar', () => {
    expect(codigo).toContain('if (modo === "sem_preco") leitura = exigirCondicao(leitura, bruto.condicao_raw);');
  });
});
