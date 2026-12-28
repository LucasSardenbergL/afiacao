// Edge Function: sayerlack-captura-precos
// Captura mensal de preços dos concentrados WP (QT×GL) no portal Sayerlack —
// alimenta a tela de Embalagem econômica e o motor (troca estrita QT→GL).
// Spec: docs/superpowers/specs/2026-07-14-sayerlack-captura-preco-embalagem-design.md
//
// SEGURANÇA (money-path): esta edge é SEPARADA da de envio de pedido e compartilha
// só o PADRÃO de login/navegação. Não existe caminho de código que finalize/grave
// pedido no portal: o fluxo lê o preço da linha EM EDIÇÃO (o preço aparece ao
// selecionar o item no select2 — achado do spike-A) e CANCELA a linha. Nada é
// gravado, nem em sessão. O teste-invariante
// src/lib/reposicao/__tests__/embalagem-captura-edge-invariants.test.ts quebra o CI
// se qualquer token de finalização/gravação aparecer neste arquivo.
//
// Modos: 'spike' (1 grupo — WP01, referência conferível), 'full' (todos os grupos) e 'sem_preco' (item da Sayerlack que
// está sem preço num pedido sugerido: o banco diz quais, e o preço lido volta para o item do pedido).
// Disparo: 'cron' (mensal, dias 10-12, guard idempotente) | 'manual' (staff) |
// 'reajuste' (Fase 1.5 — reservado). Kill-switch company_config
// 'embalagem_captura_automatica_habilitada' gateia SÓ o disparo cron (a captura
// AUTOMÁTICA); manual staff roda com ele desligado (é como o spike-B valida em prod).

import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff, corsHeaders } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import {
  decidirLeituraEmbalagem,
  decidirExecucaoRun,
  resumirRun,
  situacaoDaRodada,
  montarInsertPreco,
  condicaoLida,
  exigirCondicao,
  podePersistirRun,
  escolherGrupoSpike,
  type CapturaItemBruto,
  type LeituraEmbalagem,
  type RunResumo,
  type ModoCaptura,
  type InsertPreco,
  classificarLinhasRascunho,
  ehPlaceholderDataTables,
  embalagensInativasQueCompensam,
  textoAvisoEmbalagem,
  type PrecoEmbalagemDoRun,
} from "../_shared/embalagem-captura-helpers.ts";
import { classificarPosLogin } from "../_shared/sayerlack-pos-login.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { obterSenhaPortal, redispararSeParada, solicitarRotacaoSenha } from "../_shared/sayerlack-credencial.ts";
import { ESPERAR_LOADER_SUMIR } from "../_shared/sayerlack-portal-loader.ts";
import { segurarWorker } from "../_shared/manter-vivo.ts";
import { portalSayerlackFechado } from "./janela-portal.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? Deno.env.get("VITE_SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const SAYERLACK_PORTAL_USER = Deno.env.get("SAYERLACK_PORTAL_USER");
const SAYERLACK_PORTAL_PASS = Deno.env.get("SAYERLACK_PORTAL_PASS");
const SAYERLACK_PORTAL_URL = Deno.env.get("SAYERLACK_PORTAL_URL");
const SAYERLACK_PORTAL_CLIENTE_CODIGO = Deno.env.get("SAYERLACK_PORTAL_CLIENTE_CODIGO");
const BROWSERLESS_TOKEN = Deno.env.get("BROWSERLESS_TOKEN");

// Função JS que roda no Chrome remoto via Browserless v2 (/function, Puppeteer).
// Mesmo padrão de budget/login/navegação da edge de envio (provado em prod), MAS o
// loop de itens só SELECIONA o item no select2, LÊ as células da linha em edição e
// CANCELA a linha (X vermelho). Nunca digita quantidade, nunca grava linha.
// Regex dentro deste template literal: '\\' produz '\' no código enviado.
const BROWSERLESS_FUNCTION = `
export default async ({ page, context }) => {
  const { user, pass, portalUrl, clienteCodigo, items } = context;
  const trace = [];
  const t0 = Date.now();

  // Regras compartilhadas (interpoladas do _shared via .toString() — fonte
  // única, testada em vitest): placeholder de tabela vazia do DataTables
  // (não é linha real — spike-B f4d9fd92) e classificação de rascunho.
  const ehPlaceholderDataTables = ${ehPlaceholderDataTables.toString()};
  const classificarLinhasRascunho = ${classificarLinhasRascunho.toString()};
  // Confirmação POSITIVA de dashboard pós-login: 'url_changed' só prova que a URL
  // saiu de /login (falso positivo real em 2026-08-20, quando o portal passou a
  // pedir troca de senha). Mesma fonte única da edge de envio.
  const classificarPosLogin = ${classificarPosLogin.toString()};

  // === Budget management (deadline global, aborto limpo) ===
  // Supabase edge tem wall-clock ~400s e a PERSISTÊNCIA pós-browser (uploads +
  // inserts) leva ~10-20s: 300s interno + 330s na URL + 335s no abort do fetch
  // deixam ≥60s de margem real. Run full 7b452dcb morreu órfão com 340s (a edge
  // estourou o wall-clock DURANTE a persistência — running eterno, 0 gravado);
  // full que não couber fecha PARCIAL limpo e a ordenação por última tentativa
  // gira a cauda nos retries dos dias 11/12 (design do cron mensal).
  const HARD_CEILING_MS = 300_000;
  const RETURN_GUARD_MS = 2_000;
  const ITEM_MIN_BUDGET_MS = 5_000;
  const deadline = t0 + HARD_CEILING_MS;
  const remainingMs = () => Math.max(0, deadline - Date.now());

  const budgetFor = (label, idealMs, opts) => {
    const minMs = (opts && typeof opts.minMs === 'number') ? opts.minMs : 500;
    const budget = Math.max(0, remainingMs() - RETURN_GUARD_MS);
    const allowed = Math.min(idealMs, budget);
    if (allowed < minMs) {
      const err = new Error(
        'BUDGET_EXHAUSTED em "' + label + '": precisava de >=' + minMs +
        'ms mas só restam ' + allowed + 'ms'
      );
      err.code = 'BUDGET_EXHAUSTED';
      err.label = label;
      throw err;
    }
    return allowed;
  };

  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  const fillInput = async (selector, value) => {
    await page.click(selector);
    await page.evaluate((sel) => {
      const el = document.querySelector(sel);
      if (el) {
        el.value = '';
        el.dispatchEvent(new Event('input', { bubbles: true }));
      }
    }, selector);
    await page.type(selector, String(value));
  };

  const clickButtonByText = async (text) => {
    const clicked = await page.evaluate((t) => {
      const btn = Array.from(document.querySelectorAll('button')).find(
        (b) => (b.innerText || '').trim().includes(t),
      );
      if (btn) { btn.click(); return true; }
      return false;
    }, text);
    if (!clicked) throw new Error('Botao com texto "' + text + '" nao encontrado');
  };

  const applyStealth = async () => {
    await page.setUserAgent('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36');
    await page.setViewport({ width: 1366, height: 768, deviceScaleFactor: 1 });
    await page.setExtraHTTPHeaders({
      'Accept-Language': 'pt-BR,pt;q=0.9,en-US;q=0.8,en;q=0.7',
      'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8',
      'Sec-Ch-Ua': '"Chromium";v="130", "Google Chrome";v="130", "Not?A_Brand";v="99"',
      'Sec-Ch-Ua-Mobile': '?0',
      'Sec-Ch-Ua-Platform': '"macOS"',
      'Upgrade-Insecure-Requests': '1',
    });
    await page.evaluateOnNewDocument(() => {
      Object.defineProperty(navigator, 'webdriver', { get: () => false });
      Object.defineProperty(navigator, 'plugins', { get: () => [1, 2, 3, 4, 5] });
      Object.defineProperty(navigator, 'languages', { get: () => ['pt-BR', 'pt', 'en-US', 'en'] });
    });
  };

  // Lê as células da ÚLTIMA linha do #datatable_itens (a linha em edição) por
  // header-matching — robusto a mudança de ordem de colunas. Célula com input
  // usa .value; senão innerText (a linha em edição pode renderizar inputs).
  // texto_linha_raw: o texto completo da linha viaja CRU pro Deno — a decisão
  // de identidade do item é do helper espelhado (token exato, não substring).
  const lerLinhaEdicao = (skuEsperado) => page.evaluate(function(skuEsp) {
    var table = document.querySelector('#datatable_itens');
    if (!table) return { ok: false, motivo: 'sem_tabela' };
    var ths = Array.from(table.querySelectorAll('thead th')).map(function(th){ return (th.innerText || '').trim(); });
    var idxPrecoVenda = ths.findIndex(function(h){ return /pre[çc]o\\s*venda/i.test(h); });
    var idxPrecoUN = ths.findIndex(function(h){ return /pre[çc]o\\s*un\\b/i.test(h); });
    var idxDesc = ths.findIndex(function(h){ return /desconto/i.test(h); });
    var idxPrz = ths.findIndex(function(h){ return /prz|prazo/i.test(h); });
    var rows = table.querySelectorAll('tbody tr');
    if (!rows.length) return { ok: false, motivo: 'sem_linha_em_edicao', headers: ths };
    var tr = rows[rows.length - 1];
    var tds = Array.from(tr.querySelectorAll('td'));
    function cell(idx) {
      if (idx < 0 || idx >= tds.length) return '';
      var td = tds[idx];
      var input = td.querySelector('input:not([type=hidden]):not([type=password]), select');
      if (input && typeof input.value === 'string' && input.value.trim() !== '') return input.value.trim();
      return (td.innerText || '').trim();
    }
    // O innerText de um <select> traz TODAS as opções: o catálogo inteiro entrava no texto e o corte de 600 letras jogava
    // fora o item escolhido, que vem no fim (captura de 2026-12-24, 2 de 2 recusadas). Pior sem o corte: qualquer SKU
    // "conferiria". Aqui a lista sai, e só a opção ESCOLHIDA volta abaixo.
    var textoLinha = tds.map(function(td) {
      var copia = td.cloneNode(true);
      Array.from(copia.querySelectorAll('select, script, style')).forEach(function(el) { el.remove(); });
      return (copia.textContent || '').trim();
    }).join(' ');
    Array.from(tr.querySelectorAll('input, select')).forEach(function(el) {
      if (typeof el.value === 'string') textoLinha += ' ' + el.value;
      if (el.tagName === 'SELECT' && el.selectedOptions && el.selectedOptions.length) {
        textoLinha += ' ' + (el.selectedOptions[0].innerText || '');
      }
    });
    // Condição de pagamento que o portal deixou selecionada. SÓ LEITURA, a mesma célula que o envio de pedido registra:
    // ninguém escolhe condição aqui.
    var selCond = document.querySelector('#condicoes_pagamento');
    var optCond = selCond && selCond.selectedOptions && selCond.selectedOptions[0];
    return {
      ok: true,
      headers: ths,
      n_rows: rows.length,
      condicao_raw: optCond ? String(optCond.text || '').trim() : '',
      texto_linha_raw: textoLinha.substring(0, 600),
      sku_esperado_eco: skuEsp,
      preco_venda_raw: cell(idxPrecoVenda),
      preco_un_raw: cell(idxPrecoUN),
      desconto_raw: cell(idxDesc),
      prz_ent_raw: cell(idxPrz),
    };
  }, skuEsperado);

  // Remove a ÚLTIMA linha da grade. Spike-B 91de2708 (screenshot): o portal
  // AUTO-GRAVA a linha na seleção do item (Seq preenchido) e em modo edição o
  // ✖ vermelho só CANCELA A EDIÇÃO — a linha gravada FICA. A remoção real é a
  // LIXEIRA (fa-trash), visível fora do modo edição (comprovado manualmente
  // pelo founder: lixeira + confirm removeu e persistiu). Por isso 2 tiers:
  //   tier 'remocao' — trash/excluir/delete: remove de fato (confirm aceito
  //     pelo handler page.on('dialog') do runFlow);
  //   tier 'edicao' — X/cancel: só sai do modo edição; o chamador re-tenta a
  //     remoção em seguida (a lixeira aparece fora da edição).
  // ESCOPO ESTRITO (achado Codex P0): só #btnCancelarItem OU botões DENTRO da
  // última linha. NUNCA a tabela/tfoot inteira — um matcher amplo fora da
  // linha poderia acertar um botão errado do formulário.
  // DONO da linha (Codex 2026-12-27): o rascunho de uma pessoa pode reaparecer DEPOIS da conferência inicial. Linha já
  // gravada (com lixeira) só sai se o código dela é desta captura, sem outra igual na grade, ou se está vazia (nenhum
  // código escolhido). A linha em edição é sempre desta sessão do navegador.
  const removerUltimaLinha = (skus, seqNossa) => page.evaluate(function(skus, seqNossa) {
    function visivel(el) { return el && el.offsetParent !== null; }
    function blob(b) {
      return ((b.className || '') + ' ' + (b.getAttribute('title') || '') + ' ' + (b.getAttribute('aria-label') || '') + ' ' + (b.innerHTML || '')).toLowerCase();
    }
    var table = document.querySelector('#datatable_itens');
    if (!table) return { clicked: false, motivo: 'sem_tabela' };
    var rows = Array.from(table.querySelectorAll('tbody tr')).filter(function(tr) {
      if (tr.querySelector('td.dataTables_empty')) return false;
      var t = (tr.innerText || '').trim().toLowerCase();
      return t.indexOf('nenhum dado dispon') === -1 && t.indexOf('no data available') === -1;
    });
    if (!rows.length) return { clicked: true, tier: 'sem_linha' };
    // Identidade = começo da coluna "Item" ("CODIGO - DESCRICAO"), nunca o texto da linha: a descrição de outro produto pode
    // citar o nosso código. Sem a coluna, null: ninguém é dono.
    var cols = Array.from(table.querySelectorAll('thead th')).reduce(function(acc, th, k) {
      if ((th.textContent || '').trim().toLowerCase() === 'item') acc.push(k);
      return acc;
    }, []);
    // "Seq" da linha: a que saiu da edição tem de ser a MESMA na lixeira (código igual, em outra Seq, é linha de outra pessoa).
    function seq(tr) {
      var pos = Array.from(table.querySelectorAll('thead th')).findIndex(function(th) { return (th.textContent || '').trim().toLowerCase() === 'seq'; });
      var td = pos >= 0 ? tr.querySelectorAll('td')[pos] : null;
      var campo = td ? td.querySelector('input:not([type=hidden])') : null;
      return td ? String((campo ? campo.value : td.textContent) || '').trim() : '';
    }
    var seqUltima = seq(rows[rows.length - 1]);
    function codigo(tr) {
      var td = cols.length === 1 ? tr.querySelectorAll('td')[cols[0]] : null;
      if (!td) return null;
      var sel = td.querySelector('select');
      var campo = td.querySelector('input:not([type=hidden])');
      var texto = sel ? (sel.selectedOptions && sel.selectedOptions.length ? sel.selectedOptions[0].textContent : '')
        : campo ? campo.value : td.textContent;
      texto = (texto || '').trim().toUpperCase();
      return texto.indexOf('SELECIONE') === 0 ? '' : texto.split(/\\s+/)[0];
    }
    var nossos = (skus || []).map(function(s) { return String(s).trim().toUpperCase(); });
    function nossa(tr) { var c = codigo(tr); return !!c && nossos.indexOf(c) !== -1; }
    var cands = Array.from(rows[rows.length - 1].querySelectorAll('button, a')).filter(visivel);
    var remocao = cands.find(function(b){ return /fa-trash|trash|lixeira|excluir|delete|remover/.test(blob(b)); });
    if (remocao) {
      var ultima = rows[rows.length - 1];
      var vazia = codigo(ultima) === '';
      var repetida = nossos.length === 1 && rows.filter(nossa).length > 1;
      var outraSeq = !!seqNossa && seqUltima !== seqNossa;
      if (outraSeq || (!vazia && (!nossa(ultima) || repetida))) return { clicked: false, motivo: 'linha_de_outro', linhas: rows.length };
      remocao.click();
      return { clicked: true, tier: 'remocao', debug: (remocao.outerHTML || '').substring(0, 120) };
    }
    var byId = document.querySelector('#btnCancelarItem');
    if (visivel(byId)) { byId.click(); return { clicked: true, tier: 'edicao', via: 'btnCancelarItem', seq: seqUltima }; }
    var edicao = cands.find(function(b){ return /cancel|fa-times|fa-ban|times-circle|btn-danger/.test(blob(b)); });
    if (edicao) {
      edicao.click();
      return { clicked: true, tier: 'edicao', seq: seqUltima, debug: (edicao.outerHTML || '').substring(0, 120) };
    }
    return {
      clicked: false,
      botoes_na_linha: cands.map(function(b){
        return { id: b.id || '', cls: (b.className || '').substring(0, 60), txt: (b.innerText || '').trim().substring(0, 30) };
      }).slice(0, 8),
    };
  }, skus, seqNossa);

  // Conta só linhas REAIS: o DataTables renderiza "Nenhum dado disponível na
  // tabela" como <tr> quando vazio (classe dataTables_empty) — contá-lo dava
  // falso "rascunho sujo" em grade limpa E falso "cancel não comprovado" após
  // remover a última linha (spike-B f4d9fd92). O filtro por texto abaixo é
  // espelho inline de ehPlaceholderDataTables (page.evaluate roda no contexto
  // da página, sem acesso ao escopo daqui) — manter em sincronia.
  const contarRows = () => page.evaluate(function() {
    var table = document.querySelector('#datatable_itens');
    if (!table) return -1;
    return Array.from(table.querySelectorAll('tbody tr')).filter(function(tr) {
      if (tr.querySelector('td.dataTables_empty')) return false;
      var t = (tr.innerText || '').trim().toLowerCase();
      return t.indexOf('nenhum dado dispon') === -1 && t.indexOf('no data available') === -1;
    }).length;
  });

  // Cancelamento é PROVA, não best-effort (Codex P0): sem comprovação (clique +
  // contagem no alvo), aborta o run inteiro — o Deno não persiste nada sem essa
  // prova. Até 3 fases de clique (spike-B 91de2708): a 1ª pode só SAIR do modo
  // edição (tier 'edicao'); as seguintes acham a lixeira e removem de fato.
  // Poll por fase (não sleep fixo): remoção é roundtrip AJAX no portal legado.
  // Linha a mais que a nossa = rascunho de alguém: tira só a nossa e para, sem perseguir o zero.
  const exigirCancelamento = async (i, contexto, skus, rowsAlvo) => {
    const alvoPedido = typeof rowsAlvo === 'number' ? rowsAlvo : 0;
    const rowsAntes = await contarRows().catch(function() { return -1; });
    let seqNossa = '';
    let deOutro = rowsAntes > alvoPedido + 1;
    const alvo = deOutro ? rowsAntes - 1 : alvoPedido;
    const fases = [];
    let rowsApos = -1;
    for (let fase = 0; fase < 3; fase++) {
      const clique = await removerUltimaLinha(skus, seqNossa).catch(function() { return { clicked: false, motivo: 'evaluate_erro' }; });
      if (clique.seq) seqNossa = clique.seq;
      fases.push(clique);
      if (clique && clique.motivo === 'linha_de_outro') { deOutro = true; break; }
      const polls = clique && clique.tier === 'remocao' ? 34 : 8; // ~10s remoção; ~2.4s pós-saída-de-edição
      for (let tent = 0; tent < polls; tent++) {
        await sleep(300);
        rowsApos = await contarRows().catch(function() { return -1; });
        if (rowsApos === alvo) break;
      }
      if (rowsApos === alvo) break;
      if (!(clique && clique.clicked)) break; // nada clicável — re-tentar não muda
      await sleep(500);
    }
    trace.push({ step: 'item_' + i + '_cancel_' + contexto, fases, rows_apos: rowsApos, rows_alvo: alvo, t: Date.now() - t0 });
    if (deOutro) {
      const err = new Error('há linha no rascunho que não é desta leitura (item ' + i + ', ' + contexto + '): ' + rowsAntes + ' linha(s). Nada de outra pessoa foi apagado; feche o pedido em digitação no portal');
      err.code = 'RASCUNHO_SUJO_HUMANO';
      throw err;
    }
    if (rowsApos !== alvo) {
      const err = new Error('cancelamento não comprovado no item ' + i + ' (' + contexto + '): rows_apos=' + rowsApos + ' alvo=' + alvo + ' fases=' + fases.map(function(f){ return (f && f.tier) || 'sem_clique'; }).join('>'));
      err.code = 'CANCEL_NAO_COMPROVADO';
      throw err;
    }
  };

  const runFlow = async () => {
    const itens = [];
    const naoProcessados = [];
    // Enquanto falso, nenhuma linha foi aberta: queda aqui não deixa nada no portal.
    let mexeuNoRascunho = false;
    let headersVistos = [];
   try {
    await applyStealth();
    // Confirm nativo do portal (ex.: remoção de linha gravada): o default do
    // puppeteer DISMISSA (= linha fica e o cancel nunca comprova — spike-B
    // 50e669c7). Aceitar é seguro NESTE fluxo: a captura nunca salva/efetiva,
    // então todo dialog aqui é de descarte/remoção.
    page.on('dialog', function(d) {
      trace.push({ step: 'dialog_accept', tipo: d.type(), msg: String(d.message() || '').substring(0, 80), t: Date.now() - t0 });
      d.accept().catch(function() {});
    });
    trace.push({ step: 'login_start', t: Date.now() - t0 });
    await page.goto(portalUrl + '/login', { waitUntil: 'domcontentloaded', timeout: budgetFor('login-goto', 30_000) });
    await page.waitForSelector('#user', { timeout: budgetFor('login-form', 10_000) });
    ${ESPERAR_LOADER_SUMIR.trim()}
    await esperarLoaderSumir('user');
    await fillInput('#user', user);
    await esperarLoaderSumir('password');
    await fillInput('#password', pass);

    const navPromise = page.waitForNavigation({ timeout: budgetFor('login-nav', 15_000) }).catch(() => null);
    await clickButtonByText('Entrar');
    await navPromise;

    const loginCheckMs = budgetFor('login-check', 15_000);
    const loginCheckPolls = Math.max(2, Math.floor(loginCheckMs / 500));
    const loginCheck = await Promise.race([
      (async () => {
        for (let i = 0; i < loginCheckPolls; i++) {
          const url = page.url();
          if (!url.includes('/login')) return { ok: true, via: 'url_changed', url };
          await sleep(500);
        }
        return { ok: false, via: 'url_stuck_login', url: page.url() };
      })(),
      (async () => {
        try {
          await page.waitForSelector('#sidebar, .app-sidebar', { timeout: loginCheckMs });
          return { ok: true, via: 'sidebar_found', url: page.url() };
        } catch {
          return { ok: false, via: 'sidebar_not_found', url: page.url() };
        }
      })(),
    ]);

    if (!loginCheck.ok) {
      const errorScreenshot = await page.screenshot({ type: 'jpeg', quality: 70, encoding: 'base64' }).catch(() => null);
      return {
        data: {
          success: false,
          erro: 'Login falhou — área logada não detectada após submit do formulário de login',
          erroTipo: 'LOGIN_FAILED',
          loginCheckResult: loginCheck,
          itens, itens_nao_processados: items.map(function(it){ return it.sku_portal; }),
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
      };
    }
    trace.push({ step: 'login_success', via: loginCheck.via, t: Date.now() - t0 });

    await sleep(2000);

    // === Confirmação POSITIVA de dashboard ===
    // 'url_changed' prova só que a URL saiu de /login — NÃO que a área logada abriu.
    // Em 2026-08-20 o portal redirecionou o login para a tela de troca de senha
    // obrigatória: o falso positivo seguiu até o menu, morreu 3s depois como
    // "Waiting failed: 3000ms exceeded" (erroTipo EXCEPTION) e, como o
    // fornecedor_alerta só disparava para LOGIN_FAILED, ninguém foi avisado da causa
    // real por ~1h (pedido 1939, 3 tentativas). Aqui a ausência de dashboard vira
    // erroTipo NOMEADO, e a classificação é a mesma testada em vitest.
    //
    // ⚠️ A EXPANSÃO DA SIDEBAR VEM ANTES DE MEDIR, e é por isso que ela mora aqui em vez
    // de no bloco de navegação (Codex challenge 2026-08-20, P1): o portal abre com a
    // sidebar minificada, e medir os itens de menu antes de expandir mediria o efeito da
    // interação que ainda não aconteceu — um dashboard legítimo viraria
    // POS_LOGIN_NAO_DASHBOARD e travaria pedido bom. "É o mesmo sinal que a navegação já
    // exigia" só vale se a ORDEM da interação for a mesma; ela não era.
    await page.evaluate(() => {
      const app = document.querySelector('#app');
      if (app && app.classList.contains('app-sidebar-minified')) {
        const minifyBtn = document.querySelector('.app-sidebar-minify-btn');
        if (minifyBtn) minifyBtn.click();
      }
    });

    await page.waitForFunction(
      () => document.querySelectorAll('#sidebar .menu-link, .app-sidebar .menu-link').length > 0,
      { timeout: budgetFor('pos-login-dashboard', 15_000), polling: 250 }
    ).catch(() => null);

    const sinaisPosLogin = await page.evaluate(function() {
      const menu = document.querySelectorAll('#sidebar .menu-link, .app-sidebar .menu-link');
      const senhas = Array.from(document.querySelectorAll('input[type=password]')).filter(function(el) {
        return el.offsetParent !== null;
      });
      return {
        url: window.location.href,
        menuLinks: menu.length,
        camposSenha: senhas.length,
        titulo: document.title || '',
        texto: (document.body ? (document.body.innerText || '') : '').substring(0, 3000),
      };
    });
    sinaisPosLogin.origemEsperada = portalUrl || null;

    const posLogin = classificarPosLogin(sinaisPosLogin);
    trace.push({
      step: 'pos_login_check',
      tipo: posLogin.tipo,
      url: sinaisPosLogin.url,
      menuLinks: sinaisPosLogin.menuLinks,
      camposSenha: sinaisPosLogin.camposSenha,
      origemDivergente: posLogin.origemDivergente,
      t: Date.now() - t0,
    });

    if (posLogin.tipo !== 'dashboard') {
      const posLoginScreenshot = await page.screenshot({ type: 'jpeg', quality: 70, encoding: 'base64' }).catch(() => null);
      return {
        data: {
          success: false,
          erro: posLogin.motivo,
          erroTipo: posLogin.erroTipo,
          posLoginCheck: {
            tipo: posLogin.tipo,
            origemDivergente: posLogin.origemDivergente,
            menuLinks: sinaisPosLogin.menuLinks,
            camposSenha: sinaisPosLogin.camposSenha,
            titulo: sinaisPosLogin.titulo,
            textoPreview: sinaisPosLogin.texto.substring(0, 300),
          },
          itens, itens_nao_processados: items.map(function(it){ return it.sku_portal; }),
          trace,
        },
        type: 'application/json',
        screenshot: posLoginScreenshot,
      };
    }

    // Navegação SEMPRE via clique no menu (goto direto redireciona p/ rota de erro).
    // A sidebar já foi expandida e confirmada na checagem pós-login acima.
    await sleep(800);
    await page.waitForFunction(
      () => document.querySelectorAll('#sidebar .menu-link, .app-sidebar .menu-link').length > 0,
      { timeout: budgetFor('sidebar-links', 15_000) }
    ).catch(() => null);

    await page.evaluate(() => {
      const links = Array.from(document.querySelectorAll('#sidebar .menu-link, .app-sidebar .menu-link'));
      const vendasLink = links.find((l) => (l.innerText || '').trim().includes('Vendas'));
      if (vendasLink) vendasLink.click();
    });
    await page.waitForFunction(function() {
      const links = Array.from(document.querySelectorAll('a'));
      return links.some(function(a) {
        return a.getAttribute('href') === '/order-creation' && a.offsetParent !== null;
      });
    }, { timeout: budgetFor('sidebar-pedidos-link', 5_000, { minMs: 300 }), polling: 100 }).catch(() => null);

    const clicouPedidos = await page.evaluate(() => {
      const allLinks = Array.from(document.querySelectorAll('a'));
      const link = allLinks.find((l) => l.getAttribute('href') === '/order-creation');
      if (link) { link.click(); return true; }
      return false;
    });
    if (!clicouPedidos) {
      const errorScreenshot = await page.screenshot({ type: 'jpeg', quality: 70, encoding: 'base64' }).catch(() => null);
      return {
        data: {
          success: false,
          erro: 'Não conseguiu navegar até Pedidos/Propostas pelo menu lateral',
          erroTipo: 'NAVIGATION_FAILED',
          mexeu_no_rascunho: mexeuNoRascunho,
          itens, itens_nao_processados: items.map(function(it){ return it.sku_portal; }),
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
      };
    }
    await page.waitForFunction(
      () => window.location.href.endsWith('/order-creation'),
      { timeout: budgetFor('nav-order-creation', 15_000) }
    ).catch(() => null);
    await sleep(2000);
    trace.push({ step: 'order_creation_ok', url: page.url(), t: Date.now() - t0 });

    await page.waitForSelector('#btnNovoPedido', { timeout: budgetFor('btn-novo-pedido', 25_000) });
    await esperarLoaderSumir('novo_pedido');
    await page.click('#btnNovoPedido');
    await page.waitForSelector('#select2-cliente-container', { timeout: budgetFor('select2-cliente-container', 10_000) });
    trace.push({ step: 'novo_pedido_open', t: Date.now() - t0 });

    await page.click('#select2-cliente-container');
    await sleep(300);
    await page.waitForSelector('.select2-search__field', { timeout: budgetFor('select2-cliente-search', 5_000) });
    await fillInput('.select2-search__field', clienteCodigo);
    await sleep(2000);
    const clienteOption = await page.$('.select2-results__option:not(.select2-results__message)');
    if (!clienteOption) {
      const errorScreenshot = await page.screenshot({ type: 'jpeg', quality: 70, encoding: 'base64' }).catch(() => null);
      return {
        data: {
          success: false,
          erro: 'Cliente ' + clienteCodigo + ' não encontrado no select2',
          erroTipo: 'CLIENTE_NOT_FOUND',
          itens, itens_nao_processados: items.map(function(it){ return it.sku_portal; }),
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
      };
    }
    await clienteOption.click();
    await sleep(500);
    // Identidade do CLIENTE conferida pós-seleção (Codex P1: a primeira option
    // pode não ser o cliente esperado; preço líquido é POR CLIENTE).
    const clienteSelecionado = await page.evaluate(function() {
      var c = document.querySelector('#select2-cliente-container');
      return c ? (c.getAttribute('title') || c.innerText || '').trim() : '';
    });
    if (String(clienteSelecionado).indexOf(String(clienteCodigo)) === -1) {
      const errorScreenshot = await page.screenshot({ type: 'jpeg', quality: 70, encoding: 'base64' }).catch(() => null);
      return {
        data: {
          success: false,
          erro: 'Cliente selecionado ("' + String(clienteSelecionado).substring(0, 80) + '") não contém o código esperado ' + clienteCodigo,
          erroTipo: 'CLIENTE_MISMATCH',
          itens, itens_nao_processados: items.map(function(it){ return it.sku_portal; }),
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
      };
    }
    trace.push({ step: 'cliente_selecionado', cliente: String(clienteSelecionado).substring(0, 80), t: Date.now() - t0 });

    // Guard: a grade de um pedido NOVO nasce vazia. Linha pré-existente = rascunho que o portal trouxe de volta, e para aqui
    // sem tocar (RASCUNHO_SUJO_HUMANO). Havia uma auto-limpeza quando todas as linhas eram de códigos do nosso mapa; saiu
    // (Codex 2026-12-27): são os códigos que compramos, então o pedido de uma pessoa também passava por resíduo nosso.
    const rowsIniciais = await contarRows().catch(function() { return -1; });
    if (rowsIniciais !== 0) {
      const textosLinhas = await page.evaluate(function() {
        var table = document.querySelector('#datatable_itens');
        if (!table) return [];
        return Array.from(table.querySelectorAll('tbody tr')).filter(function(tr) {
          if (tr.querySelector('td.dataTables_empty')) return false;
          var t = (tr.innerText || '').trim().toLowerCase();
          return t.indexOf('nenhum dado dispon') === -1 && t.indexOf('no data available') === -1;
        }).map(function(tr) {
          return (tr.innerText || '').trim().substring(0, 200);
        });
      }).catch(function() { return []; });
      const cls = classificarLinhasRascunho(textosLinhas, []);
      trace.push({ step: 'rascunho_sujo_detectado', rows: rowsIniciais, desconhecidas: cls.desconhecidas.slice(0, 3), t: Date.now() - t0 });
      const errorScreenshot = await page.screenshot({ type: 'jpeg', quality: 70, encoding: 'base64' }).catch(() => null);
      return {
        data: {
          success: false,
          erro: 'Rascunho com ' + rowsIniciais + ' linha(s) pré-existente(s) ' +
            (cls.desconhecidas.length ? ' (ex.: "' + cls.desconhecidas[0] + '")' : '') +
            ' — pode ser rascunho humano; limpar no portal antes de re-rodar',
          erroTipo: 'RASCUNHO_SUJO_HUMANO',
          itens, itens_nao_processados: items.map(function(it){ return it.sku_portal; }),
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
      };
    }

    // === Loop de captura: selecionar → ler linha em edição → cancelar ===
    for (let i = 0; i < items.length; i++) {
      const item = items[i];
      const restantes = items.length - i;
      if (remainingMs() < restantes * ITEM_MIN_BUDGET_MS + RETURN_GUARD_MS && remainingMs() < ITEM_MIN_BUDGET_MS * 2) {
        // Sem janela nem para ESTE item: aborta limpo devolvendo o que já foi lido.
        for (let j = i; j < items.length; j++) naoProcessados.push(items[j].sku_portal);
        trace.push({ step: 'budget_abort', item_index: i, remaining: remainingMs(), t: Date.now() - t0 });
        break;
      }
      trace.push({ step: 'item_' + i + '_start', sku: item.sku_portal, t: Date.now() - t0, remaining: remainingMs() });

      // Espera o portal sair de eventual validação assíncrona (botão some durante).
      await page.waitForFunction(function() {
        const btns = Array.from(document.querySelectorAll('button'));
        const visiveis = btns.filter(function(b) { return b.offsetParent !== null; });
        const temIncluirItem = visiveis.some(function(b) {
          const txt = (b.innerText || '').trim();
          return txt.includes('Incluir Item') && !txt.includes('Múltiplos');
        });
        const temValidando = visiveis.some(function(b) {
          return (b.innerText || '').includes('Validando');
        });
        return temIncluirItem && !temValidando;
      }, { timeout: budgetFor('item-' + i + '-incluir-visivel', 12_000, { minMs: 1_000 }), polling: 250 }).catch(() => null);
      await sleep(300);

      // O rascunho de alguém pode aparecer DEPOIS da conferência inicial: com linha na grade, não abre outra.
      const rowsAntesDeIncluir = await contarRows().catch(function() { return -1; });
      if (rowsAntesDeIncluir !== 0) {
        const err = new Error('a grade deixou de estar vazia antes do item ' + i + ': ' + rowsAntesDeIncluir + ' linha(s). Nada foi incluído nem apagado');
        if (rowsAntesDeIncluir > 0) err.code = 'RASCUNHO_SUJO_HUMANO';
        throw err;
      }
      mexeuNoRascunho = true;

      // Só seletores allowlisted: texto exato "Incluir Item" (sem Múltiplos) e o
      // ID #colSpanBtnIncluirItem no 1º item. SEM fallback genérico de tfoot —
      // um btn-primary desconhecido nunca deve receber clique (Codex P0).
      const addItemClicado = await page.evaluate(function(idx) {
        const allBtns = Array.from(document.querySelectorAll('button'));
        const visibleBtns = allBtns.filter(function(b) { return b.offsetParent !== null; });
        const incluirBtn = visibleBtns.find(function(b) {
          const txt = (b.innerText || '').trim();
          return txt.includes('Incluir Item') && !txt.includes('Múltiplos');
        });
        if (incluirBtn) { incluirBtn.click(); return { clicked: true, via: 'text_match' }; }
        if (idx === 0) {
          const primario = document.querySelector('#colSpanBtnIncluirItem button.btn-primary');
          if (primario && primario.offsetParent !== null) { primario.click(); return { clicked: true, via: 'colSpanBtnIncluirItem' }; }
        }
        return { clicked: false };
      }, i);
      trace.push({ step: 'incluir_item_' + i, addItemClicado, t: Date.now() - t0 });
      if (!addItemClicado.clicked) {
        // Sem botão de incluir — estado do formulário inesperado. Aborta limpo com o já lido.
        for (let j = i; j < items.length; j++) naoProcessados.push(items[j].sku_portal);
        trace.push({ step: 'incluir_indisponivel_abort', item_index: i, t: Date.now() - t0 });
        break;
      }
      await sleep(2000);

      // select2 do item (fallback de ID dinâmico, mesmo padrão da edge de envio)
      let select2Sel = '#select2-it_codigo-container';
      const domInfo = await page.evaluate(() => {
        const exact = !!document.querySelector('#select2-it_codigo-container');
        const cands = Array.from(document.querySelectorAll('[id^="select2-it_codigo"], [id*="it_codigo"]'))
          .filter(function(el) { return el.offsetParent !== null; })
          .map(function(el) { return el.id; });
        return { exact, cands };
      });
      if (!domInfo.exact && domInfo.cands.length > 0) select2Sel = '#' + domInfo.cands[0];
      const select2Ok = await page.waitForSelector(select2Sel, { timeout: budgetFor('item-' + i + '-select2', 10_000, { minMs: 1_000 }) }).then(() => true).catch(() => false);
      if (!select2Ok) {
        await exigirCancelamento(i, 'select2_indisponivel', []);
        // O código nem foi digitado: não é "o portal não tem", é item não lido.
        naoProcessados.push(item.sku_portal);
        continue;
      }
      await page.click(select2Sel);
      await sleep(300);
      await page.waitForSelector('.select2-search__field', { timeout: budgetFor('item-' + i + '-search', 5_000, { minMs: 800 }) });
      await fillInput('.select2-search__field', item.sku_portal);
      await sleep(2000);

      // Seleção EXATA no dropdown (run a5094f98: clicar a 1ª opção selecionou
      // item ERRADO — a conferência de identidade do Deno reprovou os 2 itens).
      // A opção certa é a que COMEÇA pelo código ("CODIGO - DESCRICAO"; a descrição
      // pode citar outro código); sem match exato = tratado como
      // não-encontrado (precisão > recall), nunca "a primeira que veio".
      const escolha = await page.evaluate(function(cod) {
        var alvo = String(cod || '').trim().toUpperCase();
        var ops = Array.from(document.querySelectorAll('.select2-results__option:not(.select2-results__message)'));
        for (var k = 0; k < ops.length; k++) {
          var txt = (ops[k].innerText || '').trim();
          if (txt.toUpperCase().split(/\\s+/)[0] === alvo) {
            ops[k].setAttribute('data-captura-alvo', '1');
            return { achou: true, opcao: txt.substring(0, 90), n_opcoes: ops.length };
          }
        }
        var msgEl = document.querySelector('.select2-results__message');
        return {
          achou: false,
          n_opcoes: ops.length,
          msg: msgEl ? (msgEl.innerText || '').trim().substring(0, 80) : null,
          amostra: ops.slice(0, 3).map(function(o){ return (o.innerText || '').trim().substring(0, 60); }),
        };
      }, item.sku_portal);
      // Clique REAL de mouse, igual ao envio: o select2 escolhe no mouseup, e o click() do DOM não gera um. Com ele a
      // escolha nunca chegava ao portal e a linha ficava em "Selecione" (captura de 2026-12-24, 2 de 2 recusadas).
      if (escolha.achou) {
        const opcaoAlvo = await page.$('.select2-results__option[data-captura-alvo="1"]');
        escolha.clicou = opcaoAlvo ? await opcaoAlvo.click().then(() => true).catch(() => false) : false;
        // Sem clique, segue para a leitura: a conferência recusa como FALHA, nunca como item inexistente.
        if (!escolha.clicou) await page.keyboard.press('Escape').catch(() => null);
      }
      trace.push({ step: 'item_' + i + '_select2_escolha', escolha, t: Date.now() - t0 });
      if (!escolha.achou) {
        // Nenhuma opção EXATA: inativada ("Nenhum resultado") ou só matches
        // parciais — ambos marcam e SEGUEM (≠ fluxo de pedido, que aborta).
        await page.keyboard.press('Escape').catch(() => null);
        await sleep(300);
        await exigirCancelamento(i, 'nao_encontrado', []);
        itens.push({ sku_portal: item.sku_portal, achado: false, motivo_nao_achado: escolha.msg || (escolha.n_opcoes > 0 ? 'sem_opcao_exata (' + escolha.n_opcoes + ' parciais)' : 'nenhum_resultado_select2'), cancelamento_ok: true });
        continue;
      }

      // Espera o preço popular na linha em edição (o portal preenche ao selecionar).
      await page.waitForFunction(function() {
        var table = document.querySelector('#datatable_itens');
        if (!table) return false;
        var rows = table.querySelectorAll('tbody tr');
        if (!rows.length) return false;
        var ths = Array.from(table.querySelectorAll('thead th')).map(function(th){ return (th.innerText || '').trim(); });
        var idx = ths.findIndex(function(h){ return /pre[çc]o\\s*venda/i.test(h); });
        if (idx < 0) return true;
        var tds = rows[rows.length - 1].querySelectorAll('td');
        if (idx >= tds.length) return true;
        var td = tds[idx];
        var input = td.querySelector('input:not([type=hidden]):not([type=password]), select');
        var v = input && typeof input.value === 'string' && input.value.trim() !== '' ? input.value.trim() : (td.innerText || '').trim();
        // Só vale preço MAIOR que zero: o portal usa 4 casas, e um "0,0000" provisório passava como preço pronto.
        return Number(v.replace(/[^0-9,-]/g, '').replace(',', '.')) > 0;
      }, { timeout: budgetFor('item-' + i + '-preco-populado', 8_000, { minMs: 800 }), polling: 250 }).catch(() => null);
      await sleep(400);

      const linha = await lerLinhaEdicao(item.sku_portal);
      if (linha && Array.isArray(linha.headers)) headersVistos = linha.headers;
      trace.push({ step: 'item_' + i + '_lido', linha_ok: !!(linha && linha.ok), preco_venda: String((linha && linha.preco_venda_raw) || '').substring(0, 30), preco_un: String((linha && linha.preco_un_raw) || '').substring(0, 30), desconto: String((linha && linha.desconto_raw) || '').substring(0, 30), colunas: headersVistos.length, condicao: String((linha && linha.condicao_raw) || '').substring(0, 60), t: Date.now() - t0 });

      // Cancelamento é PROVA (Codex P0): sem comprovação, aborta o run.
      await exigirCancelamento(i, 'pos_leitura', [item.sku_portal]);

      itens.push({
        sku_portal: item.sku_portal,
        achado: true,
        texto_linha_raw: linha && linha.ok ? linha.texto_linha_raw : '',
        preco_venda_raw: linha && linha.ok ? linha.preco_venda_raw : '',
        preco_un_raw: linha && linha.ok ? linha.preco_un_raw : '',
        desconto_raw: linha && linha.ok ? linha.desconto_raw : '',
        prz_ent_raw: linha && linha.ok ? linha.prz_ent_raw : '',
        condicao_raw: linha && linha.ok ? linha.condicao_raw : '',
        cancelamento_ok: true,
      });
    }

    // Verificação final: nenhuma linha pode ter sobrado no rascunho.
    const linhasFinais = await contarRows().catch(() => -1);
    const screenshot = await page.screenshot({ type: 'jpeg', quality: 70, fullPage: false, encoding: 'base64' }).catch(() => null);
    trace.push({ step: 'fim', linhas_finais: linhasFinais, t: Date.now() - t0 });

    return {
      data: {
        success: true,
        itens,
        itens_nao_processados: naoProcessados,
        linhas_finais: linhasFinais,
        mexeu_no_rascunho: mexeuNoRascunho,
        headers: headersVistos,
        durationMs: Date.now() - t0,
        trace,
      },
      type: 'application/json',
      screenshot,
    };
   } catch (err) {
    const errorScreenshot = await page.screenshot({ type: 'jpeg', quality: 70, encoding: 'base64' }).catch(() => null);
    const erroTipo = (err && err.code) ? err.code : 'EXCEPTION';
    // Aborto limpo: devolve o que já foi lido; os demais viram não-processados.
    // linhas_finais best-effort mesmo no erro — é a prova que o gate de
    // persistência exige (abort por budget com portal limpo ainda persiste).
    let linhasFinaisErr = null;
    try { linhasFinaisErr = await contarRows(); } catch (e2) { linhasFinaisErr = null; }
    const lidos = {};
    for (const it of itens) lidos[it.sku_portal] = true;
    const pendentes = items.map(function(it){ return it.sku_portal; }).filter(function(s){ return !lidos[s]; });
    return {
      data: {
        success: false,
        erro: (err && err.message) ? err.message : String(err),
        erroTipo,
        budgetLabel: (err && err.label) || null,
        itens,
        itens_nao_processados: pendentes,
        linhas_finais: linhasFinaisErr,
        mexeu_no_rascunho: mexeuNoRascunho,
        elapsedMs: Date.now() - t0,
        trace,
      },
      type: 'application/json',
      screenshot: errorScreenshot,
    };
   }
  };

  return await runFlow();
};
`;

interface BrowserlessData {
  success?: boolean;
  erro?: string | null;
  erroTipo?: string | null;
  itens?: CapturaItemBruto[];
  itens_nao_processados?: string[];
  linhas_finais?: number | null;
  mexeu_no_rascunho?: boolean | null;
  headers?: string[];
  trace?: unknown[];
  [key: string]: unknown;
}

interface BrowserlessResponse {
  data?: BrowserlessData;
  screenshot?: string | null;
  raw?: string;
  [key: string]: unknown;
}

function jsonResponse(status: number, body: Record<string, unknown>): Response {
  // `versao` em TODA resposta (sucesso e erro), não só na da sonda: é o que permite descobrir o
  // bundle a partir de uma corrida que já aconteceu — inclusive de uma que falhou, que é
  // justamente quando se pergunta "essa correção chegou a subir?".
  return new Response(JSON.stringify({ ...body, versao: VERSAO }), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

// ~7 s por item no portal: 12 cabem com folga nos 150 s do gateway. O resto fica para a rodada seguinte.
const MAX_ITENS_SEM_PRECO = 12;

const TIPO_ALERTA_EMBALAGEM = "embalagem_inativa_compensa";
const DIAS_SEM_REPETIR_AVISO = 25; // o ciclo é mensal com retry (dias 10 a 12): um aviso por embalagem por ciclo

/** Avisa por e-mail (fornecedor_alerta → dispatch-notifications). Devolve a mensagem de erro, ou null. */
async function avisarEmbalagemQueCompensa(
  supabase: SupabaseClient,
  args: { empresa: string; runId: string; precos: Omit<PrecoEmbalagemDoRun, "ativo_no_omie">[] },
): Promise<string | null> {
  try {
    // sku_status_omie guarda a empresa em MAIÚSCULAS.
    const { data: statusRaw, error: statusErr } = await supabase
      .from("sku_status_omie")
      .select("sku_codigo_omie, ativo_no_omie")
      .eq("empresa", args.empresa.toUpperCase())
      .in("sku_codigo_omie", args.precos.map((p) => p.sku_codigo_omie));
    if (statusErr) return `status no Omie ilegível: ${statusErr.message}`;
    const ativo = new Map(
      ((statusRaw ?? []) as { sku_codigo_omie: string; ativo_no_omie: boolean | null }[]).map((r) => [String(r.sku_codigo_omie), r.ativo_no_omie]),
    );
    const compensam = embalagensInativasQueCompensam(
      args.precos.map((p) => ({ ...p, ativo_no_omie: ativo.get(p.sku_codigo_omie) ?? null })),
    );
    if (compensam.length === 0) return null;

    const { data: anterioresRaw, error: anterioresErr } = await supabase
      .from("fornecedor_alerta")
      .select("metadata")
      .eq("tipo_alerta", TIPO_ALERTA_EMBALAGEM)
      .gte("criado_em", new Date(Date.now() - DIAS_SEM_REPETIR_AVISO * 24 * 3600 * 1000).toISOString());
    // Sem saber se já avisou, avisa: e-mail repetido é melhor que aviso perdido.
    if (anterioresErr) console.error(`[captura-precos] run ${args.runId}: avisos anteriores ilegíveis:`, anterioresErr.message);
    const jaAvisados = new Set(
      ((anterioresRaw ?? []) as { metadata: { itens?: string } | null }[]).flatMap((r) => (r.metadata?.itens ?? "").split(", ")),
    );
    const novos = compensam.filter((c) => !jaAvisados.has(c.sku_portal));
    if (novos.length === 0) return null;

    const { error: insErr } = await supabase.from("fornecedor_alerta").insert({
      empresa: args.empresa,
      fornecedor_nome: "Sayerlack",
      tipo: "outro",
      tipo_alerta: TIPO_ALERTA_EMBALAGEM,
      severidade: "atencao",
      ...textoAvisoEmbalagem(novos),
      metadata: { itens: novos.map((n) => n.sku_portal).join(", ") },
    });
    return insErr ? insErr.message : null;
  } catch (e) {
    return mensagemDeErro(e) ?? "erro sem mensagem";
  }
}

// Screenshots do fluxo são SEMPRE jpeg (Codex P2: bytes jpeg com extensão png
// confundem visualizador). Só o PATH sai daqui, no run e na resposta HTTP: quem
// exibe assina sob demanda. Até o lote 8 a resposta levava uma URL de 30 dias, que ninguém lia.
async function uploadEvidencia(
  supabase: SupabaseClient,
  runId: string,
  base64: string | null | undefined,
): Promise<{ path: string | null }> {
  if (!base64) return { path: null };
  try {
    let cleaned = base64;
    if (cleaned.startsWith("data:")) {
      const commaIdx = cleaned.indexOf(",");
      if (commaIdx !== -1) cleaned = cleaned.substring(commaIdx + 1);
    }
    const bytes = Uint8Array.from(atob(cleaned), (c) => c.charCodeAt(0));
    const path = `captura_${runId}_${Date.now()}.jpg`;
    const { error: upErr } = await supabase.storage
      .from("portal_screenshots")
      .upload(path, bytes, { contentType: "image/jpeg", upsert: false });
    if (upErr) {
      console.error(`[captura-precos] run ${runId}: falha upload screenshot:`, upErr.message);
      return { path: null };
    }
    return { path };
  } catch (e) {
    console.error(`[captura-precos] run ${runId}: exceção upload screenshot:`, mensagemDeErro(e) ?? "erro sem mensagem");
    return { path: null };
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;

  let body: Record<string, unknown> = {};
  try {
    const bruto = await req.json();
    // Não-objeto (array, string, número) normaliza para {} — o classificador da sonda trata isso
    // como "sem probe" e o fluxo real segue com os defaults, comportamento de antes.
    if (typeof bruto === "object" && bruto !== null && !Array.isArray(bruto)) {
      body = bruto as Record<string, unknown>;
    }
  } catch {
    body = {};
  }

  // ⚠️ SONDA DE VERSÃO — único caminho sem efeito colateral, e por isso vem antes do createClient,
  // do kill-switch e de qualquer navegação: daqui pra frente a edge abre sessão no portal do
  // FORNECEDOR e monta linhas de pedido para ler preço. Ver versao.ts / _shared/sonda-versao.ts.
  const decisaoSonda = classificarSonda(body);
  if (decisaoSonda.tipo === "sonda") {
    return new Response(JSON.stringify(respostaSonda(VERSAO)), {
      status: 200,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  if (decisaoSonda.tipo === "ambiguo") {
    return new Response(
      JSON.stringify({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO), versao: VERSAO }),
      { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } },
    );
  }
  // Compras é do MASTER (scanner lote 8): cron e service_role seguem, employee para aqui.
  const recusaMaster = await recusarHumanoNaoMaster(req, auth, "capturar preços no portal");
  if (recusaMaster) return recusaMaster;

  // Modo desconhecido é RECUSADO: até a v1.9 virava captura completa em silêncio.
  if (body.modo !== undefined && body.modo !== "spike" && body.modo !== "full" && body.modo !== "sem_preco") {
    return jsonResponse(400, { ok: false, erro: "modo inválido (spike | full | sem_preco)" });
  }
  const modo: ModoCaptura = (body.modo as ModoCaptura | undefined) ?? "full";
  // Disparo: o job AGENDADO não manda 'disparo' no body → via cron-secret sem body
  // é 'cron' (kill-switch aplica). Um operador no SQL Editor (spike-B, testes)
  // porta o MESMO secret mas declara disparo:'manual' explícito → tratado como
  // manual (quem tem o secret já é o operador do sistema — autorização
  // equivalente a staff). 'reajuste' (Fase 1.5) só via service_role.
  const disparo: "cron" | "manual" | "reajuste" =
    auth.via === "cron"
      ? body.disparo === "manual"
        ? "manual"
        : "cron"
      : body.disparo === "reajuste" && auth.via === "service_role"
        ? "reajuste"
        : "manual";
  const empresa = typeof body.empresa === "string" && body.empresa ? String(body.empresa).toLowerCase() : "oben";
  if (modo === "sem_preco" && empresa !== "oben") return jsonResponse(400, { ok: false, erro: "sem_preco só existe na oben" });
  // Botão da tela: só os itens do pedido aberto. Sem pedido (cron) = todos.
  if (body.pedido_id !== undefined && !(modo === "sem_preco" && Number.isSafeInteger(body.pedido_id) && Number(body.pedido_id) > 0)) {
    return jsonResponse(400, { ok: false, erro: "pedido_id inválido (inteiro, só no modo sem_preco)" });
  }
  const pedidoIds = body.pedido_id === undefined ? null : [Number(body.pedido_id)];
  const criadoPor = auth.via === "cron" ? "cron" : auth.via === "staff" ? (auth.userId ?? "staff") : "service_role";

  const supabase = createClient(SUPABASE_URL, SERVICE_ROLE_KEY);

  // Kill-switch: gateia a captura AUTOMÁTICA (cron). Ausente/inválido = desligada
  // (fail-closed). Manual staff roda com ele desligado — é como o spike-B valida
  // em prod antes de o founder decidir ligar a automação.
  if (disparo === "cron") {
    const { data: cfg, error: cfgErr } = await supabase
      .from("company_config")
      .select("value")
      .eq("key", modo === "sem_preco" ? "reposicao_preco_portal_automatico" : "embalagem_captura_automatica_habilitada")
      .maybeSingle();
    if (cfgErr) return jsonResponse(500, { ok: false, erro: `config indisponível: ${cfgErr.message}` });
    if ((cfg?.value ?? "false") !== "true") {
      console.log("[captura-precos] kill-switch desligado — saída limpa (cron)");
      return jsonResponse(200, { ok: false, motivo: "desligada" });
    }
  }

  // Portal desligado (sábado 12h → segunda 6h, SP): não abre navegador NEM rodada. Rodada que falha marca o item como
  // tentado e o automático só voltaria a ele 20 h depois, já na segunda à tarde.
  if (portalSayerlackFechado(new Date())) {
    console.log(`[captura-precos] portal fechado — nada tentado (modo=${modo}, disparo=${disparo})`);
    return jsonResponse(200, { ok: false, motivo: "portal_fechado" });
  }

  const secretsFaltando = [
    ["SAYERLACK_PORTAL_USER", SAYERLACK_PORTAL_USER],
    ["SAYERLACK_PORTAL_URL", SAYERLACK_PORTAL_URL],
    ["SAYERLACK_PORTAL_CLIENTE_CODIGO", SAYERLACK_PORTAL_CLIENTE_CODIGO],
    ["BROWSERLESS_TOKEN", BROWSERLESS_TOKEN],
  ].filter(([, v]) => !v).map(([k]) => k);
  if (secretsFaltando.length > 0) {
    return jsonResponse(500, { ok: false, erro: `secrets ausentes: ${secretsFaltando.join(", ")}` });
  }
  // Senha do Vault (env só bootstrap). Rotação em curso / Vault ilegível ⇒ não loga, não abre run.
  const cred = await obterSenhaPortal(supabase, SAYERLACK_PORTAL_PASS);
  if (!cred.ok) {
    await redispararSeParada(cred, { supabaseUrl: SUPABASE_URL, serviceKey: SERVICE_ROLE_KEY }, "captura-precos:parada");
    return jsonResponse(cred.erroTipo === "CREDENCIAL_BLOQUEADA" ? 200 : 503, { ok: false, bloqueado: true, erro_tipo: cred.erroTipo, motivo: cred.motivo });
  }

  // Guard de execução (lock + idempotência mensal + circuit-breaker do dia).
  // Fail-closed: run-log ilegível → não roda (não arriscar run duplo).
  const desde = new Date(Date.now() - 40 * 24 * 3600 * 1000).toISOString();
  const { data: runsRecentes, error: runsErr } = await supabase
    .from("sku_preco_captura_run")
    .select("status, iniciado_em, modo, linhas_finais_portal")
    .eq("empresa", empresa)
    .gte("iniciado_em", desde);
  if (runsErr) return jsonResponse(500, { ok: false, erro: `run-log indisponível: ${runsErr.message}` });
  const decisao = decidirExecucaoRun((runsRecentes ?? []) as RunResumo[], new Date().toISOString(), disparo, modo);
  if (!decisao.executa) {
    console.log(`[captura-precos] guard barrou o run: ${decisao.motivo} (disparo=${disparo})`);
    return jsonResponse(200, { ok: false, motivo: decisao.motivo });
  }

  // Alvo: grupos ativos de embalagem (empresa minúscula) + de-para do portal
  // (case-trap: sku_fornecedor_externo usa 'OBEN' MAIÚSCULO → ilike).
  const { data: equivRaw, error: equivErr } = await supabase
    .from("sku_embalagem_equivalencia")
    .select("grupo_id, sku_codigo_omie, fator_para_base")
    .eq("empresa", empresa)
    .eq("ativo", true);
  if (equivErr) return jsonResponse(500, { ok: false, erro: `equivalência indisponível: ${equivErr.message}` });
  const equiv = (equivRaw ?? []) as { grupo_id: string; sku_codigo_omie: string; fator_para_base: number | null }[];
  if (equiv.length === 0 && modo !== "sem_preco") return jsonResponse(200, { ok: false, motivo: "sem_grupos_ativos" });

  const skusGrupo = [...new Set(equiv.map((e) => String(e.sku_codigo_omie)))];
  const { data: deparaRaw, error: deparaErr } = await supabase
    .from("sku_fornecedor_externo")
    .select("sku_omie, sku_portal")
    .ilike("empresa", empresa)
    .ilike("fornecedor_nome", "%SAYERLACK%")
    .eq("ativo", true)
    .in("sku_omie", skusGrupo);
  if (deparaErr) return jsonResponse(500, { ok: false, erro: `de-para indisponível: ${deparaErr.message}` });
  // De-para ambíguo (Codex P2): o mesmo sku_omie com >1 sku_portal ATIVO
  // distinto (fornecedores nominais "%SAYERLACK%" diferentes) → fail-closed:
  // não capturar esse SKU em vez de escolher um mapeamento por acaso.
  const portalPorOmie = new Map<string, string>();
  const deparaAmbiguo = new Set<string>();
  for (const d of (deparaRaw ?? []) as { sku_omie: string; sku_portal: string | null }[]) {
    if (!d.sku_portal) continue;
    const k = String(d.sku_omie);
    const v = String(d.sku_portal).trim().toUpperCase();
    const atual = portalPorOmie.get(k);
    if (atual !== undefined && atual !== v) {
      deparaAmbiguo.add(k);
      continue;
    }
    portalPorOmie.set(k, v);
  }
  for (const k of deparaAmbiguo) portalPorOmie.delete(k);

  let alvo: { grupo_id: string | null; sku_codigo_omie: string; sku_portal: string | null }[] = equiv.map((e) => ({
    grupo_id: String(e.grupo_id),
    sku_codigo_omie: String(e.sku_codigo_omie),
    sku_portal: portalPorOmie.get(String(e.sku_codigo_omie)) ?? null,
  }));
  if (modo === "spike") {
    const grupoSpike = escolherGrupoSpike(
      alvo.filter((a) => a.sku_portal).map((a) => ({ grupo_id: a.grupo_id!, sku_portal: a.sku_portal! })),
    );
    if (!grupoSpike) return jsonResponse(200, { ok: false, motivo: "sem_grupo_spike" });
    alvo = alvo.filter((a) => a.grupo_id === grupoSpike);
  }
  if (modo === "sem_preco") {
    const { data: semPreco, error: semPrecoErr } = await supabase
      .rpc("reposicao_sem_preco_portal_skus", { p_automatico: disparo === "cron", p_pedido_ids: pedidoIds });
    if (semPrecoErr) return jsonResponse(500, { ok: false, erro: `itens sem preço ilegíveis: ${semPrecoErr.message}` });
    alvo = ((semPreco ?? []) as { sku_codigo_omie: string; sku_portal: string }[])
      .slice(0, MAX_ITENS_SEM_PRECO)
      .map((s) => ({ grupo_id: null, sku_codigo_omie: String(s.sku_codigo_omie), sku_portal: String(s.sku_portal) }));
    if (alvo.length === 0) {
      // Nada a ler, mas pode haver preço já lido (ou motivo) que o item ainda não tem.
      const { data: aplicado, error: aplicarErr } = await supabase.rpc("reposicao_aplicar_preco_portal", { p_pedido_ids: pedidoIds });
      if (aplicarErr) return jsonResponse(500, { ok: false, erro: `preço não levado ao pedido: ${aplicarErr.message}` });
      return jsonResponse(200, { ok: true, motivo: "nada_a_buscar", aplicado });
    }
  }

  const comDepara = alvo.filter((a) => a.sku_portal);
  const semDepara = alvo.filter((a) => !a.sku_portal);
  if (comDepara.length === 0) return jsonResponse(200, { ok: false, motivo: "sem_depara" });

  // Prioriza por última TENTATIVA (run-item), não por último preço (Codex P1):
  // SKU que falha repetidamente também "gasta a vez" — senão um item que só
  // consome timeout ficaria eternamente no topo e a cauda nunca rodaria.
  // "Nunca tentado" vem primeiro; erro na consulta só degrada a ordenação
  // (vira ordem por sku), nunca aborta o run.
  {
    const { data: tentativasRaw, error: tentativasErr } = await supabase
      .from("sku_preco_captura_run_item")
      .select("sku_codigo_omie, criado_em")
      .eq("empresa", empresa)
      .in("sku_codigo_omie", comDepara.map((a) => a.sku_codigo_omie))
      .gte("criado_em", new Date(Date.now() - 90 * 24 * 3600 * 1000).toISOString())
      .order("criado_em", { ascending: false })
      .limit(1000);
    if (tentativasErr) {
      console.error(`[captura-precos] ordenação por tentativa indisponível (${tentativasErr.message}) — usando ordem por sku`);
    }
    const ultimaTentativa = new Map<string, string>();
    for (const p of (tentativasRaw ?? []) as { sku_codigo_omie: string; criado_em: string }[]) {
      const k = String(p.sku_codigo_omie);
      if (!ultimaTentativa.has(k)) ultimaTentativa.set(k, p.criado_em);
    }
    comDepara.sort((a, b) => {
      const ta = ultimaTentativa.get(a.sku_codigo_omie) ?? "";
      const tb = ultimaTentativa.get(b.sku_codigo_omie) ?? "";
      return ta < tb ? -1 : ta > tb ? 1 : a.sku_portal!.localeCompare(b.sku_portal!, "en");
    });
  }

  // Cria o run (o lock do guard lê este registro; running órfão expira pela janela).
  // Reserva no banco, na mesma trava do envio de pedido: o rascunho do portal é um só, e linha aberta para ler preço
  // entraria na compra (e a limpeza apagaria a compra). Quem reserva primeiro faz o outro esperar. Vale para todo modo.
  const { data: reservaRaw, error: reservaErr } = await supabase.rpc("reposicao_captura_portal_reservar", {
    p_modo: modo,
    p_disparo: disparo,
    p_total: alvo.length,
    p_criado_por: criadoPor,
    p_empresa: empresa,
  });
  if (reservaErr) return jsonResponse(500, { ok: false, erro: `portal não reservado: ${reservaErr.message}` });
  const reserva = (reservaRaw ?? {}) as { run_id?: string; motivo?: string };
  if (!reserva.run_id) return jsonResponse(200, { ok: false, motivo: reserva.motivo ?? "portal_nao_reservado" });
  const runId = reserva.run_id;
  console.log(`[captura-precos] run ${runId} iniciado: modo=${modo} disparo=${disparo} alvo=${alvo.length} (${comDepara.length} com de-para)`);

  const processar = async (): Promise<Response> => {
  try {
    // Browserless
    const tBrowserless = Date.now();
    let httpStatus = 0;
    let bResp: BrowserlessResponse | null = null;
    let httpErr: string | null = null;
    try {
      const ctrl = new AbortController();
      const timeout = setTimeout(() => ctrl.abort(), 335_000);
      const resp = await fetch(
        `https://chrome.browserless.io/function?token=${BROWSERLESS_TOKEN}&timeout=330000`,
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          signal: ctrl.signal,
          body: JSON.stringify({
            code: BROWSERLESS_FUNCTION,
            context: {
              user: SAYERLACK_PORTAL_USER,
              pass: cred.senha,
              portalUrl: SAYERLACK_PORTAL_URL,
              clienteCodigo: SAYERLACK_PORTAL_CLIENTE_CODIGO,
              items: comDepara.map((a) => ({ sku_portal: a.sku_portal })),
            },
          }),
        },
      );
      clearTimeout(timeout);
      httpStatus = resp.status;
      const txt = await resp.text();
      try {
        bResp = JSON.parse(txt) as BrowserlessResponse;
      } catch {
        bResp = { raw: txt.slice(0, 2000) };
      }
    } catch (e) {
      httpErr = mensagemDeErro(e) ?? "erro sem mensagem";
    }
    const browserlessMs = Date.now() - tBrowserless;
    console.log(`[captura-precos] run ${runId}: Browserless retornou em ${browserlessMs}ms — status=${httpStatus}${httpErr ? ` erro=${httpErr}` : ""}`);

    const envelope: BrowserlessData = bResp?.data ?? {};

    const brutoPorPortal = new Map<string, CapturaItemBruto>();
    for (const it of envelope.itens ?? []) {
      if (it && typeof it.sku_portal === "string") {
        brutoPorPortal.set(it.sku_portal.trim().toUpperCase(), it);
      }
    }
    const naoProcessados = new Set((envelope.itens_nao_processados ?? []).map((s) => String(s).trim().toUpperCase()));

    const erroGlobal: string | null =
      httpErr ? `browserless fetch: ${httpErr}`
      : envelope.success === false ? `${envelope.erroTipo ?? "ERRO"}: ${envelope.erro ?? "sem detalhe"}`
      : httpStatus < 200 || httpStatus >= 300 ? `browserless HTTP ${httpStatus}`
      : null;
    if (envelope.success === false && envelope.erroTipo === "PASSWORD_CHANGE_REQUIRED") {
      await solicitarRotacaoSenha(supabase, "captura-precos", { supabaseUrl: SUPABASE_URL, serviceKey: SERVICE_ROLE_KEY });
    }

    // Classificação por embalagem (helper puro espelhado) + linhas sintéticas p/
    // cobertura total do alvo no run-log (sem-de-para / não-processado / sem retorno).
    const leituras: LeituraEmbalagem[] = [];
    const runItems: Record<string, unknown>[] = [];
    const insertsPreco: InsertPreco[] = [];

    for (const a of comDepara) {
      const key = a.sku_portal!;
      const bruto = brutoPorPortal.get(key);
      let leitura: LeituraEmbalagem;
      if (bruto) {
        leitura = decidirLeituraEmbalagem(bruto);
        if (modo === "sem_preco") leitura = exigirCondicao(leitura, bruto.condicao_raw);
      } else if (naoProcessados.has(key)) {
        leitura = { sku_portal: key, resultado: "falha", preco: null, fonte: null, detalhe: `não processado (${(envelope.success === false && envelope.erroTipo) || "tempo esgotado no browser"})` };
      } else {
        leitura = { sku_portal: key, resultado: "falha", preco: null, fonte: null, detalhe: erroGlobal ? `sem retorno do browser (${erroGlobal})` : "sem retorno do browser" };
      }
      leituras.push(leitura);
      runItems.push({
        run_id: runId,
        empresa,
        sku_codigo_omie: a.sku_codigo_omie,
        sku_portal: key,
        resultado: leitura.resultado,
        preco: leitura.preco,
        fonte: leitura.fonte,
        detalhe: leitura.detalhe,
        condicao_portal: condicaoLida(bruto?.condicao_raw),
      });
      const insert = montarInsertPreco(leitura, { empresa, skuCodigoOmie: a.sku_codigo_omie, runId, condicao: bruto?.condicao_raw, modo });
      if (insert) insertsPreco.push(insert);
    }
    for (const a of semDepara) {
      const motivoDepara = deparaAmbiguo.has(a.sku_codigo_omie)
        ? "de-para ambíguo: múltiplos sku_portal ativos p/ o mesmo SKU em sku_fornecedor_externo"
        : "sem de-para ativo em sku_fornecedor_externo";
      const leitura: LeituraEmbalagem = { sku_portal: a.sku_codigo_omie, resultado: "falha", preco: null, fonte: null, detalhe: motivoDepara };
      leituras.push(leitura);
      runItems.push({
        run_id: runId,
        empresa,
        sku_codigo_omie: a.sku_codigo_omie,
        sku_portal: a.sku_codigo_omie,
        resultado: "falha",
        preco: null,
        fonte: null,
        detalhe: leitura.detalhe,
      });
    }

    let resumo = resumirRun(leituras);
    let erroFinal = erroGlobal;

    // Gate duro (Codex P0): preço OFICIAL só entra com o portal comprovadamente
    // limpo — todos os itens processados com cancelamento provado E 0 linhas
    // restantes reportadas pelo browser. Sem prova → nada persiste (o run-log
    // ainda registra as leituras para auditoria; o retry 11/12 cobre o recall).
    let precosGravados = 0;
    let persistenciaRecusada = false;
    // A tabela de preço muda com a condição: rodada que leu duas não diz qual vale. Nada entra.
    // Conta toda condição legível, e não só a dos preços que seriam gravados: item de preço ilegível também mostra a troca.
    const condicaoMudou = modo === "sem_preco" &&
      new Set((envelope.itens ?? []).map((i) => condicaoLida((i as { condicao_raw?: string | null }).condicao_raw)).filter(Boolean)).size > 1;
    if (condicaoMudou) {
      // Leitura jogada fora não é leitura boa: volta à fila na espera curta.
      for (const it of runItems) {
        if (it.resultado === "ok") {
          Object.assign(it, { resultado: "falha", preco: null, detalhe: "não processado (a condição de pagamento mudou durante a leitura)" });
        }
      }
      erroFinal = `${erroFinal ? erroFinal + " | " : ""}a condição de pagamento mudou no meio da rodada — nenhum preço gravado`;
      resumo = { ...resumo, status: "falha" };
      insertsPreco.length = 0;
    }
    if (insertsPreco.length > 0) {
      const gate = podePersistirRun(
        (envelope.itens ?? []).map((i) => ({ cancelamento_ok: (i as { cancelamento_ok?: boolean | null }).cancelamento_ok })),
        typeof envelope.linhas_finais === "number" ? envelope.linhas_finais : null,
      );
      if (!gate.pode) {
        erroFinal = `${erroFinal ? erroFinal + " | " : ""}${gate.motivo}`;
        persistenciaRecusada = true;
        resumo = { ...resumo, status: "falha" };
        insertsPreco.length = 0;
      }
    }

    // Persistência money-path PRIMEIRO (Codex P1: a evidência não-crítica não
    // pode consumir a margem de wall-clock antes dos inserts).
    if (insertsPreco.length > 0) {
      const { error: precoErr } = await supabase.from("sku_preco_fornecedor_capturado").insert(insertsPreco);
      if (precoErr) {
        erroFinal = `${erroFinal ? erroFinal + " | " : ""}insert de preços falhou: ${precoErr.message}`;
        resumo = { ...resumo, status: "falha" };
      } else {
        precosGravados = insertsPreco.length;
      }
    }
    if (runItems.length > 0) {
      const { error: itemErr } = await supabase.from("sku_preco_captura_run_item").insert(runItems);
      if (itemErr) {
        // Contenção (Codex P1): o run-log é de onde UI/vigia leem ausência e o
        // guard mensal lê idempotência — sem ele o run NÃO pode se declarar
        // ok/parcial (cegaria o resto do mês).
        erroFinal = `${erroFinal ? erroFinal + " | " : ""}insert de run-items falhou: ${itemErr.message}`;
        resumo = { ...resumo, status: "falha" };
      }
    }

    // Leva o preço lido ao item do pedido — e, a quem não foi lido, o motivo. Roda mesmo sem preço gravado.
    let aplicado: unknown = null;
    if (modo === "sem_preco") {
      const { data, error: aplicarErr } = await supabase.rpc("reposicao_aplicar_preco_portal", { p_pedido_ids: pedidoIds });
      if (aplicarErr) {
        erroFinal = `${erroFinal ? erroFinal + " | " : ""}preço não levado ao pedido: ${aplicarErr.message}`;
        resumo = { ...resumo, status: "falha" };
      }
      aplicado = data ?? null;
    }

    if (precosGravados > 0 && modo !== "sem_preco") {
      const erroAviso = await avisarEmbalagemQueCompensa(supabase, {
        empresa,
        runId,
        precos: insertsPreco.flatMap((p) => {
          const e = equiv.find((x) => String(x.sku_codigo_omie) === String(p.sku_codigo_omie));
          const a = comDepara.find((x) => x.sku_codigo_omie === String(p.sku_codigo_omie));
          return e && a && p.status === "ok"
            ? [{ grupo_id: e.grupo_id, sku_codigo_omie: a.sku_codigo_omie, sku_portal: a.sku_portal!, fator_para_base: Number(e.fator_para_base), preco: p.preco }]
            : [];
        }),
      });
      // O preço já está gravado: aviso que falha aparece no run-log, mas não reprova a captura.
      if (erroAviso) erroFinal = `${erroFinal ? erroFinal + " | " : ""}aviso de embalagem falhou: ${erroAviso}`;
    }

    // Observabilidade de falha (spike-B 91de2708: ficamos cegos sem o trace —
    // o screenshot mostra o estado final, não a SEQUÊNCIA): run falho carrega
    // os últimos passos do trace do browser no próprio erro (truncado).
    if (resumo.status === "falha" && Array.isArray(envelope.trace) && envelope.trace.length > 0) {
      try {
        const tail = JSON.stringify(envelope.trace.slice(-8)).slice(0, 1600);
        erroFinal = `${erroFinal ?? "falha"} | trace_tail: ${tail}`;
      } catch { /* trace não-serializável não pode derrubar o fechamento do run */ }
    }

    const evidencia = await uploadEvidencia(supabase, runId, bResp?.screenshot ?? null);

    const { error: updErr } = await supabase
      .from("sku_preco_captura_run")
      .update({
        status: resumo.status,
        terminado_em: new Date().toISOString(),
        total_ok: resumo.total_ok,
        total_nao_encontrado: resumo.total_nao_encontrado,
        total_falha: resumo.total_falha,
        evidencia_url: evidencia.path,
        erro: erroFinal,
        linhas_finais_portal: typeof envelope.linhas_finais === "number" ? envelope.linhas_finais : null,
        situacao: situacaoDaRodada({
          transporteFalhou: httpErr !== null,
          httpStatus,
          success: typeof envelope.success === "boolean" ? envelope.success : null,
          erroTipo: envelope.erroTipo ?? null,
          mexeuNoRascunho: envelope.mexeu_no_rascunho ?? null,
          linhasFinais: typeof envelope.linhas_finais === "number" ? envelope.linhas_finais : null,
          temNaoLidos: naoProcessados.size > 0,
          persistenciaRecusada,
        }) ?? (condicaoMudou ? "queda_limpa" : null),
      })
      .eq("id", runId);
    if (updErr) {
      // Codex P1: run não-finalizado não pode virar HTTP 200 — ficaria 'running'
      // órfão com cara de sucesso pro chamador.
      console.error(`[captura-precos] run ${runId}: falha ao finalizar run:`, updErr.message);
      return jsonResponse(500, {
        ok: false,
        run_id: runId,
        erro: `processamento concluído (${precosGravados} preços gravados) mas o run não foi finalizado: ${updErr.message}`,
        precos_gravados: precosGravados,
      });
    }

    console.log(`[captura-precos] run ${runId} terminou: status=${resumo.status} ok=${resumo.total_ok} nao_encontrado=${resumo.total_nao_encontrado} falha=${resumo.total_falha} precos_gravados=${precosGravados}`);

    return jsonResponse(200, {
      ok: resumo.status !== "falha",
      run_id: runId,
      status_run: resumo.status,
      modo,
      disparo,
      total_alvo: alvo.length,
      total_ok: resumo.total_ok,
      total_nao_encontrado: resumo.total_nao_encontrado,
      total_falha: resumo.total_falha,
      precos_gravados: precosGravados,
      aplicado,
      linhas_finais_portal: envelope.linhas_finais ?? null,
      evidencia_url: evidencia.path,
      erro: erroFinal,
    });
  } catch (e) {
    const erro = mensagemDeErro(e) ?? "erro sem mensagem";
    console.error(`[captura-precos] run ${runId}: exceção:`, erro);
    await supabase
      .from("sku_preco_captura_run")
      .update({ status: "falha", terminado_em: new Date().toISOString(), erro })
      .eq("id", runId);
    return jsonResponse(500, { ok: false, run_id: runId, erro });
  }
  };

  // O full leva ~250s e o gateway derruba a request aos 150s: sem o waitUntil o worker morria no meio, com o run
  // preso em 'running' e nenhum preço gravado (5 de 5 fulls que passaram de 150s). A resposta segue só no fim.
  const trabalho = processar();
  if (!segurarWorker(trabalho)) console.warn(`[captura-precos] run ${runId}: waitUntil AUSENTE — worker não segurado (pode morrer aos 150s)`);
  return await trabalho;
});
