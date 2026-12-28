// Edge Function: enviar-pedido-portal-sayerlack
// Automatiza envio de pedidos aprovados (OBEN -> Sayerlack) via Browserless.io
// Modos: lote (cron), individual (manual), watchdog (varredura/reprocesso).
// ⚠️ NÃO existe modo de validação/ensaio: todo modo real SUBMETE no portal do fornecedor. O header
// citava um modo "ECO (validacao)" que não existe no código — ler isso como caminho seguro é a
// armadilha que custou uma verificação impossível no #1747. Para diagnóstico use a SONDA
// (`{"probe":true}`), que responde antes de qualquer IO. Ver versao.ts.
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import { classificarPosLogin, decidirAlertaPortal, ehFalhaSistemicaDoPortal } from "../_shared/sayerlack-pos-login.ts";
import {
  type AjusteLote,
  type ContextoLoteMinimo,
  decidirAjusteLote,
  decidirAlertaAjusteLote,
  decidirAlertaLoteMinimo,
  extrairCamposPayloadEfetivar,
  extrairLoteMinimoPortal,
  lerAjustesLoteDaEvidencia,
  lerLoteMinimoDaEvidencia,
  provarGradeAjustada,
} from "../_shared/sayerlack-lote-minimo.ts";
import {
  FatorAprovadoDivergenteError,
  FatorConversaoInvalidoError,
  indexarMapeamentos,
  MapeamentoAmbiguoError,
  QtdeNaoMultiploEmbalagemError,
  qtdePortalCanonica,
  verificarFatorAprovado,
} from "./qtde-portal.ts";
import {
  casarLinhasComItens, classificarErroRpcCusto, consolidarLinhasPortal, derivarCustos, extrairAddJson, resumirCaptura,
  type AddJsonPortal, type ItemPedido, type LinhaDom, type MotivoRpcCusto, type ResultadoMatch,
} from "./captura-custo.ts";
import { escritaCritica } from "../_shared/escrita-critica.ts";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
import { obterSenhaPortal, redispararSeParada, solicitarRotacaoSenha } from "../_shared/sayerlack-credencial.ts";
import { ESPERAR_LOADER_SUMIR } from "../_shared/sayerlack-portal-loader.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? Deno.env.get("VITE_SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const SAYERLACK_PORTAL_USER = Deno.env.get("SAYERLACK_PORTAL_USER");
const SAYERLACK_PORTAL_PASS = Deno.env.get("SAYERLACK_PORTAL_PASS");
const SAYERLACK_PORTAL_URL = Deno.env.get("SAYERLACK_PORTAL_URL");
const SAYERLACK_PORTAL_CLIENTE_CODIGO = Deno.env.get("SAYERLACK_PORTAL_CLIENTE_CODIGO");
const BROWSERLESS_TOKEN = Deno.env.get("BROWSERLESS_TOKEN");

const MAX_TENTATIVAS = 3;

// Funcao JS que roda no Chrome remoto via Browserless
// Sintaxe: Browserless v2 (/function endpoint) — usa "export default" e API Puppeteer
// Browserless v2 usa Puppeteer (NAO Playwright). Helpers Puppeteer-only:
//   - page.type(sel, txt) [nao page.fill]
//   - page.$ / page.$$ [nao page.locator]
//   - seletores CSS puros, sem :has-text
// Ref: https://docs.browserless.io/rest-apis/function
const BROWSERLESS_FUNCTION = `
export default async ({ page, context }) => {
  const { user, pass, portalUrl, clienteCodigo, items, ltEsperado } = context;
  const trace = [];
  const t0 = Date.now();

  // Confirmação POSITIVA de dashboard pós-login (money-path), interpolada do
  // _shared via .toString() — fonte única testada em vitest. A COLETA dos sinais
  // fica no page.evaluate abaixo porque ele roda no contexto da página e não
  // enxerga este escopo.
  const classificarPosLogin = ${classificarPosLogin.toString()};
  const extrairLoteMinimoPortal = ${extrairLoteMinimoPortal.toString()};
  // Fase 1 (lote mínimo): decisão de subir ao lote, prova da grade e leitura do payload do Efetivar —
  // fonte única em _shared/sayerlack-lote-minimo.ts (vitest + paridade), interpoladas como as de cima.
  const decidirAjusteLote = ${decidirAjusteLote.toString()};
  const provarGradeAjustada = ${provarGradeAjustada.toString()};
  const extrairCamposPayloadEfetivar = ${extrairCamposPayloadEfetivar.toString()};
  // Leitor do JSON do "Efetivar" (POST /order-creation/form/add → data.itens + data.value), interpolado
  // do ./captura-custo.ts via .toString() — fonte única testada em deno test (money-path: custo).
  const extrairAddJson = ${extrairAddJson.toString()};
  // Não usamos timeout interno menor que o Browserless: em 14/05, o pedido #116
  // clicou em "Efetivar Pedido" por volta de 53s e a Promise.race anterior
  // devolveu TIMEOUT_INTERNO aos 55s, encerrando o browser antes do portal concluir.

  // preLoginScreenshot é referenciado em returns de erro; declarado aqui para
  // nunca lançar ReferenceError (que mascararia o envelope estruturado).
  let preLoginScreenshot = null;

  // Flag de finalização (money-path). Setado IMEDIATAMENTE ANTES do clique em
  // "Efetivar Pedido" (#btnSalvarNovoPedido) — o ÚNICO ponto que coloca o pedido
  // na Sayerlack. Em closure (fora do runFlow) p/ sobreviver aos try/catch e ser
  // lido pelo buildEnvelope. false EXPLÍCITO = prova de que nenhum pedido foi
  // colocado → falha vira erro_retentavel; true/desconhecido → indeterminado.
  // Ver src/lib/reposicao/sayerlack-classificacao.ts (espelho).
  let efetivarAttempted = false;

  // Fase 1 (lote mínimo): itens que o robô SUBIU ao lote nesta execução ({idx, skuPortal, qtdeOriginal, lote,
  // trecho, linhaAntes}). Em closure, como efetivarAttempted: sobrevive a exceção pós-clique e o buildEnvelope
  // SEMPRE a copia para evidence.ajustesLote — o Deno precisa dela para registrar a divergência portal ≠ Omie.
  const ajustesLote = [];
  // Campos item/qtde do payload do Efetivar (POST form/add), lidos pelo recorder — evidência pós-clique.
  let efetivarPayloadCampos = null;

  // === PR2: Budget management (deadline global) ===
  // O Browserless mata a função em ~60s. Em vez de esperar isso acontecer com
  // um waitFor pendurado (cenário do bug original — "Waiting failed: 7000ms"
  // mascarando o teto externo), morremos controlado dentro de 58s e devolvemos
  // envelope estruturado. Todos os timeouts do script passam por budgetFor.
  // PR9: upgrade do Browserless Free (60s) -> Prototyping (15min). Subimos o
  // deadline interno para 280s (4min40s) — cabe pedido de 30+ SKUs em uma única
  // sessão. Mantém 20s de margem antes do timeout HTTP de 300s na URL.
  const HARD_CEILING_MS = 280_000;
  const RETURN_GUARD_MS = 2_000;    // tempo para Browserless serializar o JSON
  const SUBMIT_RESERVED_MS = 8_000; // reservado para o click + sinal pós-submit
  const ITEM_MIN_BUDGET_MS = 3_000; // tempo mínimo viável por item do loop
  const deadline = t0 + HARD_CEILING_MS;

  const remainingMs = () => Math.max(0, deadline - Date.now());

  // budgetFor: calcula min(idealMs, restante - reserva); lança BUDGET_EXHAUSTED
  // se o resultado for menor que minMs. NUNCA retorna fallback silencioso —
  // preferimos abortar limpo a deixar um waitFor pendurado quando o teto chega.
  const budgetFor = (label, idealMs, opts) => {
    const reserveSubmit = !(opts && opts.reserveSubmit === false);
    const minMs = (opts && typeof opts.minMs === 'number') ? opts.minMs : 500;
    const reserved = (reserveSubmit ? SUBMIT_RESERVED_MS : 0) + RETURN_GUARD_MS;
    const budget = Math.max(0, remainingMs() - reserved);
    const allowed = Math.min(idealMs, budget);
    if (allowed < minMs) {
      const err = new Error(
        'BUDGET_EXHAUSTED em "' + label + '": precisava de >=' + minMs +
        'ms mas só restam ' + allowed + 'ms (deadline em ' + remainingMs() + 'ms)'
      );
      err.code = 'BUDGET_EXHAUSTED';
      err.label = label;
      throw err;
    }
    return allowed;
  };

  // Verificação antes de cada item: se o restante não comporta os itens que
  // faltam + reserva de submit + return guard, aborta agora. Evita o pior
  // cenário (montar 80% do pedido, chegar no submit com budget zero e gerar
  // indeterminado por timeout do banner).
  const assertEnoughTimeForRemainingItems = (currentIndex, totalItems) => {
    const remainingItems = Math.max(0, totalItems - currentIndex);
    const need = remainingItems * ITEM_MIN_BUDGET_MS + SUBMIT_RESERVED_MS + RETURN_GUARD_MS;
    const rem = remainingMs();
    if (rem < need) {
      const err = new Error(
        'BUDGET_EXHAUSTED: faltam ' + need + 'ms para completar ' + remainingItems +
        ' itens + submit, mas só restam ' + rem + 'ms (item ' + currentIndex +
        ' de ' + totalItems + ')'
      );
      err.code = 'BUDGET_EXHAUSTED';
      err.label = 'remaining-items-' + currentIndex + '-of-' + totalItems;
      throw err;
    }
  };

  // === PR1: Network Recorder ===
  // Listener global armado ANTES de qualquer navegação. Captura todo POST que
  // bate em endpoints suspeitos de efetivação (campo requestSent). ATENCAO:
  // requestSent hoje é só EVIDENCIA/log — NAO mais a regra de classificação. A
  // regra usa efetivarAttempted (o clique do Efetivar); ver buildEnvelope +
  // src/lib/reposicao/sayerlack-classificacao.ts.
  const installOrderNetworkRecorder = (pg) => {
    const SUSPECT_RE = /pedido|efetivar|salvar|criar|order|novo[-_]?pedido/i;
    const events = [];
    let requestSent = false;
    pg.on('request', (req) => {
      try {
        const method = req.method();
        const url = req.url();
        if (method === 'POST' && SUSPECT_RE.test(url)) {
          requestSent = true;
          let postDataPreview = null;
          try { postDataPreview = String(req.postData() || '').slice(0, 500); } catch (e) {}
          if (url.indexOf('/form/add') !== -1) {
            try { efetivarPayloadCampos = extrairCamposPayloadEfetivar(String(req.postData() || '')); } catch (e) { efetivarPayloadCampos = null; }
          }
          events.push({ phase: 'request', method, url, postDataPreview, t: Date.now() - t0 });
        }
      } catch (e) {}
    });
    pg.on('response', (resp) => {
      try {
        const req = resp.request();
        const method = req.method();
        const url = resp.url();
        if (method === 'POST' && SUSPECT_RE.test(url)) {
          const entry = {
            phase: 'response',
            method,
            url,
            status: resp.status(),
            contentType: (resp.headers() || {})['content-type'] || null,
            bodyPreview: null,
            t: Date.now() - t0,
          };
          events.push(entry);
          // Enriquecimento assíncrono do corpo — best-effort. Pode não resolver
          // antes da classificação; PR3 trata isso com microjanela dedicada.
          resp.text()
            .then((txt) => { entry.bodyPreview = String(txt || '').slice(0, 1000); })
            .catch((e) => { entry.bodyPreview = '<<sem-corpo:' + String((e && e.message) || '').slice(0, 60) + '>>'; });
        }
      } catch (e) {}
    });
    return {
      getSubmitEvidence: () => {
        const requests = events.filter((e) => e.phase === 'request');
        const responses = events.filter((e) => e.phase === 'response');
        const okResponse = responses.find((r) => r.status >= 200 && r.status < 300) || null;
        return {
          requestSent,
          requestCount: requests.length,
          responseCount: responses.length,
          okResponse: okResponse ? { url: okResponse.url, status: okResponse.status, contentType: okResponse.contentType } : null,
          events,
        };
      },
    };
  };

  // === PR1.5: Extração automática de protocolo do corpo da resposta ===
  // Quando o script morre por timeout (60s do Browserless) mas o portal já
  // respondeu OK ao POST, o recorder captura o corpo da resposta. Se der pra
  // extrair o número do protocolo, recuperamos o pedido como sucesso_portal
  // automaticamente — sem precisar de conciliação manual.
  // Conservador por design: só extrai com padrões específicos (JSON com chave
  // conhecida ou texto "Pedido NNN criado"). Falso positivo geraria pedido
  // duplicado no Omie, então preferimos errar pra "indeterminado".
  // Chaves conhecidas para extração de protocolo. Lista ordenada por
  // confiabilidade (mais específicas e reais do Sayerlack primeiro).
  // Capturado via DevTools real do portal Sayerlack (15/05/2026):
  //   POST /order-creation/form/add → 200 JSON com nr_pedido (number),
  //   nr_pedido_cliente (string), data.ordernum (number), data.ordercust (string).
  const PROTOCOLO_KEYS_SAYERLACK = ['nr_pedido', 'nr_pedido_cliente', 'ordernum', 'ordercust'];
  // Padrões genéricos para outros portais (mantidos pra futuro/defesa).
  const PROTOCOLO_KEYS_GENERICOS = ['nNumPed', 'numero_pedido', 'numeroPedido', 'protocolo', 'cNumPed', 'numero', 'pedido', 'idPedido', 'id_pedido', 'codigoPedido', 'codigo_pedido'];

  const tryExtractProtocoloFromObject = (obj) => {
    if (!obj || typeof obj !== 'object') return null;
    // Gate de sucesso: se o JSON tem success: false explicitamente, NÃO extrai —
    // a resposta indica falha mesmo que contenha um número.
    if (obj.success === false) return null;
    const KEYS = PROTOCOLO_KEYS_SAYERLACK.concat(PROTOCOLO_KEYS_GENERICOS);
    const isProtocolo = (v) => v != null && /^\\d{3,12}$/.test(String(v).trim());
    const checkObj = (o) => {
      for (const k of KEYS) {
        if (o && Object.prototype.hasOwnProperty.call(o, k) && isProtocolo(o[k])) return String(o[k]).trim();
      }
      return null;
    };
    const top = checkObj(obj);
    if (top) return top;
    // 1 nível aninhado (resposta normalmente vem como { data: {...} } / { result: {...} }).
    for (const k of Object.keys(obj)) {
      const v = obj[k];
      if (v && typeof v === 'object') {
        const nested = checkObj(v);
        if (nested) return nested;
      }
    }
    return null;
  };

  const tryExtractProtocolo = (body) => {
    if (typeof body !== 'string' || !body) return null;
    // 1. JSON estruturado (caminho principal do Sayerlack).
    try {
      const obj = JSON.parse(body);
      const fromJson = tryExtractProtocoloFromObject(obj);
      if (fromJson) return fromJson;
    } catch (e) { /* não é JSON, segue pro fallback de texto */ }
    // 2. Regex textual conservadora (HTML / texto puro / JSON mal formado).
    const PATTERNS = [
      /Pedido\\s+(\\d{3,12})\\s+(?:criado|cadastrado|salvo|registrado)/i,
      /"(?:nr_pedido|nr_pedido_cliente|ordernum|ordercust|nNumPed|numero_pedido|numeroPedido|protocolo|cNumPed|codigoPedido)"\\s*:\\s*"?(\\d{3,12})"?/i,
    ];
    for (const re of PATTERNS) {
      const m = body.match(re);
      if (m && m[1]) return m[1];
    }
    return null;
  };

  const extractProtocoloFromEvidence = (evidence) => {
    if (!evidence || !Array.isArray(evidence.events)) return null;
    // Procura primeiro nas respostas OK; se nada bater, tenta qualquer resposta
    // com body capturado (defensivo — alguns portais retornam 200 com erro embutido).
    const okResponses = evidence.events.filter((e) =>
      e.phase === 'response' && typeof e.status === 'number' && e.status >= 200 && e.status < 300
    );
    for (const ev of okResponses) {
      const p = tryExtractProtocolo(ev.bodyPreview);
      if (p) return { protocolo: p, source: 'response_ok', url: ev.url, status: ev.status };
    }
    return null;
  };

  // === PR3: Wait composto pós-submit ===
  // Promise.any de 4 sinais positivos. Vence o primeiro que cumprir; rejeições
  // individuais são ignoradas (até todos rejeitarem). É a substituição do
  // waitForFunction de banner único, frágil. Os 4 sinais são complementares:
  //  - network:  POST de efetivação capturado (evidência primária + body).
  //  - banner:   "Pedido NNN criado com sucesso" no DOM (fonte clássica).
  //  - modal:    modal de sucesso (Bootstrap, SweetAlert, toast).
  //  - url:      URL muda para /pedidos (navegação pós-submit comum).
  const SUBMIT_SUSPECT_RE = /pedido|efetivar|salvar|criar|order|novo[-_]?pedido/i;
  const waitForPositiveSubmitSignal = (pg, timeoutMs) => {
    const networkSignal = pg.waitForResponse(
      (r) => {
        try {
          return r.request().method() === 'POST' && SUBMIT_SUSPECT_RE.test(r.url());
        } catch (e) { return false; }
      },
      { timeout: timeoutMs }
    ).then((resp) => ({ kind: 'network', response: resp }));
    const bannerSignal = pg.waitForFunction(
      () => /Pedido\\s+\\d+\\s+criado/i.test(document.body && document.body.innerText || ''),
      { timeout: timeoutMs }
    ).then(() => ({ kind: 'banner' }));
    const modalSignal = pg.waitForSelector(
      '.modal.show .alert-success, .swal2-success, .toast.show.bg-success',
      { timeout: timeoutMs }
    ).then(() => ({ kind: 'modal' }));
    const urlSignal = pg.waitForFunction(
      () => /pedidos?\\/?($|\\?)/.test(location.pathname || ''),
      { timeout: timeoutMs }
    ).then(() => ({ kind: 'url' }));
    return Promise.any([networkSignal, bannerSignal, modalSignal, urlSignal]);
  };

  // === PR3: leitura defensiva do corpo da resposta ===
  // Puppeteer pode lançar ao ler body de resposta consumida / redirect / etc.
  // Devolve sempre um envelope simples; nunca propaga exception.
  const readResponseBodySafe = async (resp) => {
    if (!resp) return { status: null, ok: false, contentType: null, body: null, parsed: null };
    let status = null;
    try { status = resp.status(); } catch (e) {}
    const headers = (() => { try { return resp.headers() || {}; } catch (e) { return {}; } })();
    const contentType = headers['content-type'] || null;
    const ok = typeof status === 'number' && status >= 200 && status < 300;
    let body = null;
    try { body = await resp.text(); } catch (e) { body = null; }
    let parsed = null;
    if (body) {
      try { parsed = JSON.parse(body); } catch (e) { parsed = null; }
    }
    return { status, ok, contentType, body, parsed };
  };

  // === PR1: Envelope estruturado ===
  // Traduz o resultado bruto do runFlow (legado: { data: {...} }) + a evidência
  // do recorder na máquina de estados. Regra de ouro (efetivarAttempted): só
  // relaxa pra retentável quando o clique do Efetivar NAO ocorreu
  // (efetivarAttempted === false). Ver src/lib/reposicao/sayerlack-classificacao.ts.
  const buildEnvelope = (raw, evidence) => {
    const elapsedMs = Date.now() - t0;
    const data = (raw && raw.data) ? raw.data : {};
    const screenshot = raw ? (raw.screenshot || null) : null;
    const preLogin = raw ? (raw.preLoginScreenshot || null) : null;
    let protocolo = data.protocolo || null;

    // PR1.5: se a runFlow não capturou protocolo, tenta extrair do recorder.
    let protocoloAutoExtraido = null;
    if (!protocolo) {
      const extracted = extractProtocoloFromEvidence(evidence);
      if (extracted) {
        protocolo = extracted.protocolo;
        protocoloAutoExtraido = extracted;
      }
    }

    // ESPELHO VERBATIM de classifyEnvelopeStatus (src/lib/reposicao/sayerlack-classificacao.ts).
    // Decisão de FALHA é PURA por efetivarAttempted (closure); requestSent NÃO entra
    // (era proxy ruim: falso-perigo no rascunho + falso-seguro quando o recorder perde
    // o POST de finalização). Manter as duas cópias em sincronia.
    let status;
    let ok;
    let safeToRetry;
    let needsReconciliation;

    const tipo = data.erroTipo || 'UNKNOWN';
    const erroLogicoPreSubmit =
      tipo === 'LOGIN_FAILED' || tipo === 'PASSWORD_CHANGE_REQUIRED'
      || tipo === 'CLIENTE_NOT_FOUND' || tipo === 'SKU_NOT_FOUND'
      || tipo === 'GRUPO_LEADTIME_MISMATCH' || tipo === 'LOTE_MINIMO_PORTAL'
      || tipo === 'GRADE_COM_LINHA_A_MAIS' || tipo === 'GRADE_ITEM_TROCADO';

    if (data.success === true) {
      ok = true;
      status = protocolo ? 'sucesso_portal' : 'aceito_portal_sem_protocolo';
      safeToRetry = false;
      needsReconciliation = !protocolo;
    } else if (protocoloAutoExtraido && efetivarAttempted === true) {
      // PR1.5: protocolo auto-extraído SÓ vira sucesso se o Efetivar foi REALMENTE
      // clicado. Protocolo de resposta de rascunho é pré-clique (efetivarAttempted
      // false) → este ramo é pulado → não vira falso-sucesso.
      ok = true;
      status = 'sucesso_portal';
      safeToRetry = false;
      needsReconciliation = false;
    } else if (erroLogicoPreSubmit) {
      // Erro lógico pré-submit (login/cliente/sku/grupo) — retentar não adianta.
      ok = false;
      status = 'erro_nao_retentavel';
      safeToRetry = false;
      needsReconciliation = false;
    } else if (efetivarAttempted === false) {
      // Clique de Efetivar NUNCA ocorreu → nenhum pedido colocado → seguro retentar.
      ok = false;
      status = 'erro_retentavel';
      safeToRetry = true;
      needsReconciliation = false;
    } else {
      // efetivarAttempted true (clicou → pode ter colocado) OU desconhecido.
      ok = false;
      status = 'indeterminado_requer_conciliacao';
      safeToRetry = false;
      needsReconciliation = true;
    }

    // Mantém a forma externa { data, type, screenshot, preLoginScreenshot } que
    // o Browserless v2 já serializa hoje; o envelope estruturado vai dentro de data.
    // PR4: portal_data_entrega vem do submit quando o sinal vencedor foi
    // network e o JSON foi parseado (ISO YYYY-MM-DD); null nos outros casos.
    return {
      data: {
        ok,
        status,
        protocolo,
        portal_data_entrega: data.portal_data_entrega || null,
        // Condição de pagamento lida no formulário antes do Efetivar ({presente, texto, opcoes}); null = não lida.
        portal_condicao: data.portal_condicao || null,
        // Totais capturados do #datatable_itens (custo). Propaga o que o runFlow
        // anexou em raw.data.itens_capturados pro Deno casar com os itens.
        itens_capturados: Array.isArray(data.itens_capturados) ? data.itens_capturados : [],
        // JSON do Efetivar ({itens, value, ordernum}) e diagnóstico do scrape (headers/idx/amostra) —
        // consumidos pela captura de custo no Deno. null/ausente = sem prova, nunca lista vazia.
        portal_add_json: data.portal_add_json || null,
        scrape_debug: data.scrape_debug || null,
        safeToRetry,
        needsReconciliation,
        evidence: {
          efetivarAttempted,
          requestSent: evidence ? evidence.requestSent : false,
          requestCount: evidence ? evidence.requestCount : 0,
          responseCount: evidence ? evidence.responseCount : 0,
          okResponse: evidence ? evidence.okResponse : null,
          network: evidence ? evidence.events : [],
          protocoloAutoExtraido,
          erroTipo: data.erroTipo || null,
          erro: data.erro || null,
          successText: data.successText || null,
          loginCheckResult: data.loginCheckResult || null,
          // Sem isto não dá para MEDIR falso positivo da classificação depois do deploy
          // (Codex challenge, item e): o envelope só copia campos selecionados.
          posLoginCheck: data.posLoginCheck || null,
          // Recusa por lote mínimo no salvar-item ({skuPortal, lote, trecho, qtdeEnviada, linha}).
          loteMinimo: data.loteMinimo || null,
          // v1.16: prova do gate de grupo ({lt_esperado, header_prz, linhas_total, linhas_validadas, mismatches[]}).
          // Lida SÓ pelo servidor (reposicao_regrupar_por_recusa_portal) a partir de pedidos_portal_tentativas.
          grupoLeadtime: data.grupoLeadtime || null,
          // Fase 1: ajustes ao lote feitos nesta execução (closure — vale em QUALQUER caminho, inclusive exceção).
          ajustesLote: ajustesLote.slice(),
          efetivarPayloadCampos: efetivarPayloadCampos,
          trace: data.trace || trace,
        },
        elapsedMs,
      },
      type: 'application/json',
      screenshot,
      preLoginScreenshot: preLogin,
    };
  };

  // Helper: limpa input e digita (substitui page.fill do Playwright)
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

  // Helper: clica em botao por texto (substitui :has-text do Playwright)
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

  // Helper: sleep (substitui page.waitForTimeout que sumiu em puppeteer recente)
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  // Helper: aplica mascaras anti-deteccao (validado em teste isolado contra WAF Sayerlack)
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

  const runFlow = async () => {
   try {

    await applyStealth();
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

    // Heuristica robusta: aguarda evidencia POSITIVA de login bem-sucedido
    // (URL mudou para fora de /login OU elemento exclusivo da area logada apareceu)
    // PR2: budget único para os 3 caminhos da Promise.race. Computado FORA dos
    // IIFEs para que um BUDGET_EXHAUSTED propague pelo catch externo em vez de
    // virar primeiro-settle da race (que mataria os outros caminhos cedo).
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
      (async () => {
        try {
          await page.waitForFunction(
            () => {
              const userSpan = document.querySelector('.navbar-user .d-md-inline');
              return userSpan && userSpan.innerText.trim().length > 0;
            },
            { timeout: loginCheckMs }
          );
          return { ok: true, via: 'user_in_header', url: page.url() };
        } catch {
          return { ok: false, via: 'user_not_in_header', url: page.url() };
        }
      })(),
    ]);

    if (!loginCheck.ok) {
      const errorScreenshot = await page.screenshot({ type: 'png', encoding: 'base64' });
      const loginErrorInfo = await page.evaluate(() => {
        const body = document.body.innerText;
        const url = window.location.href;
        const alertEl = document.querySelector('.alert, .alert-danger, .error-message, .login-error, [role="alert"]');
        return {
          url,
          alertText: alertEl ? alertEl.innerText.trim() : null,
          bodyPreview: body.substring(0, 1500),
        };
      });
      return {
        data: {
          success: false,
          erro: loginErrorInfo.alertText || 'Login falhou — area logada nao detectada apos submit (possivel bloqueio ou credenciais invalidas)',
          erroTipo: 'LOGIN_FAILED',
          urlFinal: page.url(),
          loginCheckResult: loginCheck,
          alertText: loginErrorInfo.alertText,
          bodyPreview: loginErrorInfo.bodyPreview.substring(0, 800),
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
        preLoginScreenshot,
      };
    }
    trace.push({ step: 'login_success', via: loginCheck.via, url: loginCheck.url, t: Date.now() - t0 });

    await sleep(2000); // dá tempo do portal estabilizar sessão pós-login antes de navegar

    // === Confirmação POSITIVA de dashboard (money-path) ===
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
      const posLoginScreenshot = await page.screenshot({ type: 'png', encoding: 'base64' }).catch(() => null);
      return {
        data: {
          success: false,
          erro: posLogin.motivo,
          erroTipo: posLogin.erroTipo,
          urlFinal: sinaisPosLogin.url,
          posLoginCheck: {
            tipo: posLogin.tipo,
            origemDivergente: posLogin.origemDivergente,
            menuLinks: sinaisPosLogin.menuLinks,
            camposSenha: sinaisPosLogin.camposSenha,
            titulo: sinaisPosLogin.titulo,
            textoPreview: sinaisPosLogin.texto.substring(0, 300),
          },
          trace,
        },
        type: 'application/json',
        screenshot: posLoginScreenshot,
        preLoginScreenshot,
      };
    }

    // Navegação para /order-creation: SEMPRE via click no menu, NUNCA via goto direto
    // Razão: portal Sayerlack redireciona goto direto para /login/order-creation (rota de erro)
    trace.push({ step: 'navegacao_via_menu_start', urlAtual: page.url(), t: Date.now() - t0 });

    const urlAposLogin = page.url();

    // Sidebar já foi expandida e confirmada na checagem pós-login acima (uma etapa só:
    // expandir → esperar o sinal → classificar). O segundo par expandir+esperar que morava
    // aqui era redundante e gastava o MESMO deadline global (Codex challenge, item d).
    await sleep(800);

    // Click em "Vendas" para expandir submenu
    const expandiu_vendas = await page.evaluate(() => {
      const links = Array.from(document.querySelectorAll('#sidebar .menu-link, .app-sidebar .menu-link'));
      const vendasLink = links.find((l) => (l.innerText || '').trim().includes('Vendas'));
      if (vendasLink) {
        vendasLink.click();
        return { clicked: true, found_links: links.length, vendas_text: (vendasLink.innerText || '').trim().substring(0, 50) };
      }
      return { clicked: false, found_links: links.length, all_texts: links.map((l) => (l.innerText || '').trim().substring(0, 30)).slice(0, 10) };
    });
    trace.push({ step: 'clicked_vendas', expandiu_vendas, t: Date.now() - t0 });
    await page.waitForFunction(function() {
      const links = Array.from(document.querySelectorAll('a'));
      return links.some(function(a) {
        return a.getAttribute('href') === '/order-creation' && a.offsetParent !== null;
      });
    }, { timeout: budgetFor('sidebar-pedidos-link', 3_000, { minMs: 300 }), polling: 100 });

    // Click em "Pedidos / Propostas" — esse SIM navega corretamente
    const clicou_pedidos = await page.evaluate(() => {
      // Procura especificamente por <a href="/order-creation"> que contenha "Pedidos"
      const allLinks = Array.from(document.querySelectorAll('a'));
      const pedidosLink = allLinks.find((l) =>
        l.getAttribute('href') === '/order-creation' &&
        (l.innerText || '').trim().toLowerCase().includes('pedidos')
      );
      if (pedidosLink) {
        pedidosLink.click();
        return { clicked: true, href: pedidosLink.getAttribute('href'), text: (pedidosLink.innerText || '').trim().substring(0, 50) };
      }
      // Fallback 1: qualquer <a> apontando para /order-creation
      const fallbackLink = allLinks.find((l) => l.getAttribute('href') === '/order-creation');
      if (fallbackLink) {
        fallbackLink.click();
        return { clicked: true, href: '/order-creation', text: (fallbackLink.innerText || '').trim().substring(0, 50), via_fallback: true };
      }
      return {
        clicked: false,
        total_links: allLinks.length,
        links_com_order_creation: allLinks.filter((l) => (l.getAttribute('href') || '').includes('order-creation')).map((l) => ({ href: l.getAttribute('href'), text: (l.innerText || '').trim().substring(0, 50) })),
      };
    });
    trace.push({ step: 'clicked_pedidos', clicou_pedidos, t: Date.now() - t0 });

    if (!clicou_pedidos.clicked) {
      const errorScreenshot = await page.screenshot({ type: 'png', encoding: 'base64' }).catch(() => null);
      return {
        data: {
          success: false,
          erro: 'Não conseguiu clicar em "Pedidos / Propostas" no menu lateral. Sidebar pode não estar carregada ou estrutura mudou.',
          erroTipo: 'NAVIGATION_FAILED',
          urlFinal: page.url(),
          debug_clicou_pedidos: clicou_pedidos,
          debug_expandiu_vendas: expandiu_vendas,
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
        preLoginScreenshot,
      };
    }

    // Aguarda navegação completar (URL muda para /order-creation)
    await page.waitForFunction(
      () => window.location.href.endsWith('/order-creation'),
      { timeout: budgetFor('nav-order-creation', 15_000) }
    ).catch(() => null);
    await sleep(2000); // dá tempo do DOM da página de pedidos estabilizar

    const urlAposClick = page.url();
    trace.push({ step: 'after_click_pedidos', url: urlAposClick, t: Date.now() - t0 });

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
      const errorScreenshot = await page.screenshot({ type: 'png', encoding: 'base64' });
      return {
        data: {
          success: false,
          erro: 'Cliente ' + clienteCodigo + ' nao encontrado no Select2',
          erroTipo: 'CLIENTE_NOT_FOUND',
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
      };
    }
    await clienteOption.click();
    await sleep(500);
    trace.push({ step: 'cliente_selecionado', t: Date.now() - t0 });

    // === Lote mínimo (spec 2026-11-18-sayerlack-lote-minimo-portal, Fase 0) ===
    // O portal recusa a linha com "Quantidade informada menor que o lote minimo de venda (N)".
    // Antes isso passava calado (ou virava erro retentável repetido 3x). Fontes lidas: corpo do
    // POST do salvar-item, alertas VISÍVEIS do DOM e diálogos nativos. Casou → aborta ANTES do
    // Efetivar com erro NÃO retentável (efetivarAttempted segue false).
    // Diálogos nativos: só REGISTRADOS — nunca aceitos/dispensados aqui (sem mudança de comportamento).
    const dialogosVistos = [];
    page.on('dialog', function(d) {
      try { dialogosVistos.push(String(d.message() || '').substring(0, 500)); } catch (e) { /* diagnóstico */ }
    });
    const lerAlertasPortal = async () => {
      try {
        return await page.evaluate(function() {
          const sel = '.alert, .alert-danger, .swal2-html-container, .swal2-title, .toast, [role="alert"], .invalid-feedback';
          // Fase 1: o alerta de lote CONTINUA visível depois da recusa e dois itens com o mesmo lote dão o MESMO
          // texto — texto não distingue recusa nova de velha. Cada leitura MARCA os nós vistos (data-afi-visto);
          // 'novos' = nós ainda não marcados (re-render do portal = nó novo). Atributo inerte para o portal.
          const textos = [];
          const novos = [];
          Array.from(document.querySelectorAll(sel))
            .filter(function(el) { return el.offsetParent !== null; })
            .forEach(function(el) {
              const tx = (el.innerText || '').trim().substring(0, 500);
              if (tx.length === 0) return;
              if (textos.length < 10) textos.push(tx);
              if (el.getAttribute('data-afi-visto') !== '1' && novos.length < 10) novos.push(tx);
              el.setAttribute('data-afi-visto', '1');
            });
          // Diagnóstico: a última linha da grade lida POR CABEÇALHO (UN, Cap Emb, Qtd Fat, Qtd UN...),
          // e o cabeçalho da coluna onde a qtde é digitada (td 7) — evidência, não trava o envio.
          let linha = null;
          const ths = Array.from(document.querySelectorAll('#datatable_itens thead th'))
            .map(function(th) { return (th.innerText || '').replace(/\\s+/g, ' ').trim(); });
          const tr = document.querySelector('#datatable_itens tbody tr:nth-last-child(1)');
          if (tr) {
            linha = { colunaDigitada: ths[6] || null };
            Array.from(tr.querySelectorAll('td')).forEach(function(td, idx) {
              const inp = td.querySelector('input, select');
              const v = inp ? (inp.value || '') : (td.innerText || '');
              linha[ths[idx] || ('col' + idx)] = String(v).trim().substring(0, 80);
            });
          }
          return { textos: textos, novos: novos, linha: linha };
        });
      } catch (e) {
        return { textos: [], novos: [], linha: null }; // sem DOM legível → só corpo/diálogo contam
      }
    };
    // Só conta evidência NOVA desde 'antes' (alerta velho de outro item não aborta este): texto que não estava
    // em antes.textos OU nó ainda não marcado. antes.textos === null → SÓ nós não marcados (Fase 1, pós-ajuste).
    const detectarLoteMinimo = async (bodyText, antes) => {
      await sleep(300); // o alerta do portal renderiza logo após a resposta do POST
      const dom = await lerAlertasPortal();
      // Codex P0 (diff): nó NOVO com texto que JÁ estava visível pode ser o portal re-renderizando o alerta de OUTRO
      // item — não prova recusa DESTE. Só texto novo (ou corpo/diálogo novo) atribui; o resto vira 'ambiguo'.
      const textosNovos = antes.textos
        ? (dom.textos || []).filter(function(x) { return !antes.textos.has(x); })
        : [];
      const reRender = antes.textos
        ? (dom.novos || []).filter(function(x) { return antes.textos.has(x); })
        : (dom.novos || []);
      const novosDom = textosNovos.concat(antes.textos ? [] : reRender);
      const novosDialogos = dialogosVistos.slice(antes.dialogos);
      const achado = extrairLoteMinimoPortal([bodyText].concat(novosDom, novosDialogos));
      if (achado) return { achado: achado, linha: dom.linha, ambiguo: false };
      const achadoReRender = antes.textos ? extrairLoteMinimoPortal(reRender) : null;
      return achadoReRender ? { achado: achadoReRender, linha: dom.linha, ambiguo: true } : null;
    };
    // motivo (Fase 1): por que NÃO subiu ao lote / não provou o ajuste (null = recusa da Fase 0). Sempre ANTES
    // do Efetivar → efetivarAttempted segue false → erro_nao_retentavel, nada colocado.
    const abortarLoteMinimo = async (det, idx, item, motivo, prova) => {
      const errorScreenshot = await page.screenshot({ type: 'png', encoding: 'base64' }).catch(() => null);
      trace.push({ step: 'lote_minimo_recusa', t: Date.now() - t0, item: idx, lote: det.achado.lote, motivo: motivo || null });
      const sku = item ? item.sku_portal : null;
      return {
        data: {
          success: false,
          erro: 'Portal recusou ' + (item ? 'o item ' + idx + ' (SKU ' + sku + ')' : 'um item (SKU nao identificado)') +
            ': ' + det.achado.trecho + (item ? ' - qtde enviada ' + String(item.qtde) + ' UN' : '') +
            (motivo ? ' [sem ajuste automatico: ' + motivo + ']' : ''),
          erroTipo: 'LOTE_MINIMO_PORTAL',
          skuFalho: sku,
          loteMinimo: {
            skuPortal: sku,
            lote: det.achado.lote,
            trecho: det.achado.trecho,
            qtdeEnviada: item ? Number(item.qtde) : null,
            linha: det.linha,
            motivo: motivo || null,
            prova: prova || null,
          },
          trace,
        },
        type: 'application/json',
        screenshot: errorScreenshot,
      };
    };

    // === Fase 1 (lote mínimo): prova pela GRADE ===
    // O POST do salvar-item não leva qtde e volta success:true mesmo na recusa (4505): só a grade prova.
    const skusGrade = items.map(function(it) { return (it.sku_portal || '').trim().toUpperCase(); }).filter(Boolean);
    const loteAplicado = {}; // idx → lote lançado
    const esperadosAte = (ultimo) => items.slice(0, ultimo + 1).map(function(it, k) {
      return { sku_portal: it.sku_portal, qtde: loteAplicado[k] !== undefined ? loteAplicado[k] : Number(it.qtde) };
    });
    // Linhas da grade com Qtd UN lida POR CABEÇALHO como TEXTO (linha confirmada) e o flag de edição.
    // null = grade/cabeçalho ilegível → provarGradeAjustada reprova (nunca "passa por falta de dado").
    const lerGradeProva = async () => {
      try {
        return await page.evaluate(function(skus) {
          function norm(s) { return (s || '').trim().toUpperCase(); }
          const table = document.querySelector('#datatable_itens');
          if (!table) return null;
          const ths = Array.from(table.querySelectorAll('thead th')).map(function(th) { return (th.innerText || '').replace(/\\s+/g, ' ').trim(); });
          const hits = [];
          ths.forEach(function(h, k) { if (/qtd\\.?\\s*un\\b/i.test(h)) hits.push(k); });
          if (hits.length !== 1) return null;
          const qi = hits[0];
          const trs = Array.from(table.querySelectorAll('tbody tr')).filter(function(tr) { return !tr.querySelector('td.dataTables_empty'); });
          return trs.map(function(tr) {
            const editores = Array.from(tr.querySelectorAll('input:not([type=hidden]), select')).filter(function(el) { return el.offsetParent !== null; });
            const tds = Array.from(tr.querySelectorAll('td'));
            const cel = tds[qi] || null;
            const celComEditor = cel ? !!cel.querySelector('input:not([type=hidden]), select') : true;
            let texto = tr.innerText || '';
            editores.forEach(function(el) { if (typeof el.value === 'string') texto += ' ' + el.value; });
            const tokens = norm(texto).split(/[^A-Z0-9.]+/).map(function(tk) { return tk.replace(/^\\.+|\\.+$/g, ''); });
            const achados = skus.filter(function(s) { return tokens.indexOf(s) !== -1; });
            return {
              sku_portal: achados.length === 1 ? achados[0] : '',
              qtd_un_texto: (cel && !celComEditor) ? (cel.innerText || '').trim().substring(0, 30) : null,
              em_edicao: editores.length > 0,
            };
          });
        }, skusGrade);
      } catch (e) {
        return null;
      }
    };
    // Espera a última linha sair do modo edição (gravada). false = não confirmou no prazo.
    const esperarLinhaConfirmada = async (nLinhas, label, idealMs) => {
      try {
        await page.waitForFunction(function(n) {
          const trs = Array.from(document.querySelectorAll('#datatable_itens tbody tr')).filter(function(tr) { return !tr.querySelector('td.dataTables_empty'); });
          if (trs.length !== n) return false;
          const ult = trs[trs.length - 1];
          return !Array.from(ult.querySelectorAll('input:not([type=hidden]), select')).some(function(el) { return el.offsetParent !== null; });
        }, { timeout: budgetFor(label, idealMs, { minMs: 500 }), polling: 200 }, nLinhas);
        return true;
      } catch (e) {
        if (e && e.code === 'BUDGET_EXHAUSTED') throw e;
        return false;
      }
    };
    let dialogosBaseFinal = 0;

    for (let i = 0; i < items.length; i++) {
      const item = items[i];
      // PR2: aborta cedo se não há janela para os itens restantes + submit.
      // Evita o pior cenário (montar 80% do pedido, chegar no submit com
      // budget zero e gerar indeterminado).
      assertEnoughTimeForRemainingItems(i, items.length);
      trace.push({ step: 'item_' + i + '_start', sku: item.sku_portal, t: Date.now() - t0, remaining: remainingMs() });

      // Aguardar fim da janela de validação assíncrona da data de entrega.
      // O portal Sayerlack substitui os botões "Incluir Item" por "Validando data de entrega"
      // durante validação backend; precisamos esperar voltar antes do próximo click.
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
      }, { timeout: budgetFor('item-' + i + '-validacao-data', 15_000), polling: 250 });
      // Buffer mínimo pós-validação pra DOM estabilizar
      await sleep(300);
      trace.push({ step: 'validacao_data_entrega_ok_iter_' + i, t: Date.now() - t0 });

      // Tenta o seletor primário primeiro (mesmo do primeiro item, geralmente persiste)
      // Se não achar, tenta fallbacks até funcionar
      const addItemClicado = await page.evaluate(function(idx) {
        const allBtns = Array.from(document.querySelectorAll('button'));
        const visibleBtns = allBtns.filter(function(b) { return b.offsetParent !== null; });
        const debug_btns_visible = visibleBtns
          .map(function(b) { return (b.innerText || '').trim().substring(0, 60); })
          .slice(0, 20);
        // Tentativa 1 (PRIMÁRIA): texto "+ Incluir Item" excluindo "Múltiplos"
        const incluirBtn = visibleBtns.find(function(b) {
          const txt = (b.innerText || '').trim();
          return txt.includes('Incluir Item') && !txt.includes('Múltiplos');
        });
        if (incluirBtn) {
          incluirBtn.click();
          return {
            clicked: true,
            via: 'text_match',
            text: (incluirBtn.innerText || '').trim().substring(0, 30),
            debug_btns_visible: debug_btns_visible
          };
        }
        // Tentativa 2 (#colSpanBtnIncluirItem): APENAS no primeiro item.
        // Para idx > 0 esse seletor é armadilha — pega button visível mas inerte.
        if (idx === 0) {
          const primario = document.querySelector('#colSpanBtnIncluirItem button.btn-primary');
          if (primario && primario.offsetParent !== null) {
            primario.click();
            return {
              clicked: true,
              via: 'colSpanBtnIncluirItem',
              debug_btns_visible: debug_btns_visible
            };
          }
        }
        // Tentativa 3 (tfoot): sempre disponível
        const tfootBtn = document.querySelector('tfoot button.btn-primary');
        if (tfootBtn && tfootBtn.offsetParent !== null) {
          tfootBtn.click();
          return {
            clicked: true,
            via: 'tfoot',
            debug_btns_visible: debug_btns_visible
          };
        }
        return {
          clicked: false,
          debug_btns_visible: debug_btns_visible
        };
      }, i);
      trace.push({ step: 'incluir_item_clicked_iter_' + i, addItemClicado, t: Date.now() - t0 });
      if (!addItemClicado.clicked) {
        const errorScreenshot = await page.screenshot({ type: 'png', encoding: 'base64' }).catch(() => null);
        return {
          data: {
            success: false,
            erro: 'Nao conseguiu clicar em "+ Incluir Item" para o item ' + i + ' (' + item.sku_portal + '). Botao nao encontrado por nenhum dos 3 seletores.',
            erroTipo: 'INCLUIR_ITEM_NOT_FOUND',
            iteracao: i,
            sku_falho: item.sku_portal,
            debug_addItemClicado: addItemClicado,
            trace,
          },
          type: 'application/json',
          screenshot: errorScreenshot,
          preLoginScreenshot,
        };
      }
      await sleep(500); // dá tempo do botão de incluir abrir o Select2
      // Diagnóstico DOM 1.5s após click do incluir, antes do waitForSelector
      await sleep(2000); // tempo extra pra portal montar a linha nova (aumentado de 1000 pra 2000)
      const debugDomAposIncluir = await page.evaluate(() => {
        const allSelect2Containers = Array.from(document.querySelectorAll('[id^="select2-it_codigo"], [id*="it_codigo"]'));
        const allSelect2Search = Array.from(document.querySelectorAll('.select2-search__field'));
        const datatableRows = document.querySelectorAll('#datatable_itens tbody tr');
        const selectIts = Array.from(document.querySelectorAll('select[id^="it_codigo"], select[id*="it_codigo"]'));
        return {
          rows_count: datatableRows.length,
          select2_containers_it_codigo: allSelect2Containers.map(function(el) {
            return { id: el.id, visible: el.offsetParent !== null, tag: el.tagName };
          }),
          select2_search_fields_count: allSelect2Search.length,
          select_native_it_codigo: selectIts.map(function(el) {
            return { id: el.id, name: el.name || null };
          }),
          has_select2_it_codigo_container_exact: !!document.querySelector('#select2-it_codigo-container'),
        };
      });
      trace.push({ step: 'dom_apos_incluir_iter_' + i, debugDomAposIncluir, t: Date.now() - t0 });
      // AGORA o waitForSelector original, mas com fallback inteligente
      let select2ContainerSel = '#select2-it_codigo-container';
      if (!debugDomAposIncluir.has_select2_it_codigo_container_exact && debugDomAposIncluir.select2_containers_it_codigo.length > 0) {
        const visibleContainer = debugDomAposIncluir.select2_containers_it_codigo.find(function(c) { return c.visible; });
        if (visibleContainer) {
          select2ContainerSel = '#' + visibleContainer.id;
          trace.push({ step: 'select2_fallback_iter_' + i, sel: select2ContainerSel, t: Date.now() - t0 });
        }
      }
      await page.waitForSelector(select2ContainerSel, { timeout: budgetFor('item-' + i + '-select2-container', 12_000) });
      const debugPosIncluir = await page.evaluate(() => {
        const allBtns = Array.from(document.querySelectorAll('#panel_novo_pedido button.btn-primary, #colSpanBtnIncluirItem button.btn-primary, tfoot button.btn-primary'));
        return {
          select2_sku_visible: !!document.querySelector('#select2-it_codigo-container'),
          select2_search_field_visible: !!document.querySelector('.select2-search__field'),
          btn_primary_count: allBtns.length,
          btn_primary_texts: allBtns.map((b) => (b.innerText || '').trim().substring(0, 30)),
        };
      });
      await page.click(select2ContainerSel);
      await sleep(300);
      await page.waitForSelector('.select2-search__field', { timeout: budgetFor('item-' + i + '-select2-search', 5_000) });
      await fillInput('.select2-search__field', item.sku_portal);
      await sleep(2000);
      // Só a opção que COMEÇA pelo código exato ("CODIGO - DESCRICAO", mesma regra da captura de preço): a primeira da lista pode ser o código
      // parecido ("WP06.3900QTX" para "WP06.3900QT"), e aí a compra sai errada.
      const escolhaSku = await page.evaluate(function(cod) {
        var alvo = String(cod || '').trim().toUpperCase();
        var ops = Array.from(document.querySelectorAll('.select2-results__option:not(.select2-results__message)'));
        for (var k = 0; k < ops.length; k++) {
          if ((ops[k].innerText || '').trim().toUpperCase().split(/\\s+/)[0] === alvo) { ops[k].setAttribute('data-envio-alvo', '1'); return { achou: true, n_opcoes: ops.length }; }
        }
        return { achou: false, n_opcoes: ops.length, amostra: ops.slice(0, 3).map(function(o){ return (o.innerText || '').trim().substring(0, 60); }) };
      }, item.sku_portal);
      trace.push({ step: 'item_' + i + '_select2_escolha', escolha: escolhaSku, t: Date.now() - t0 });
      const skuOption = escolhaSku.achou ? await page.$('.select2-results__option[data-envio-alvo="1"]') : null;
      if (!skuOption) {
        const errorScreenshot = await page.screenshot({ type: 'png', encoding: 'base64' });
        return {
          data: {
            success: false,
            erro: 'SKU ' + item.sku_portal + ' (' + item.sku_descricao + ') nao encontrado no portal',
            erroTipo: 'SKU_NOT_FOUND',
            skuFalho: item.sku_portal,
            trace,
          },
          type: 'application/json',
          screenshot: errorScreenshot,
        };
      }
      await skuOption.click();
      await sleep(800);
      const qtdInputSel = '#datatable_itens tbody tr:nth-last-child(1) td:nth-of-type(7) input';
      await fillInput(qtdInputSel, String(item.qtde));

      // Diagnóstico: confirmar identidade do botão de gravar item
      const debugGravarItem = await page.evaluate(function() {
        const btn = document.querySelector('#btnGravarItem');
        if (!btn) return { found: false };
        return {
          found: true,
          visible: btn.offsetParent !== null,
          text: (btn.innerText || '').trim().substring(0, 40),
          title: btn.getAttribute('title') || '',
          classes: btn.className.substring(0, 80),
          tagName: btn.tagName,
          parentTag: btn.parentElement ? btn.parentElement.tagName : null,
          parentClass: btn.parentElement ? btn.parentElement.className.substring(0, 60) : null,
          candidatos_gravar: Array.from(document.querySelectorAll('button, a[role="button"], i.fa-save, span.fa-save'))
            .filter(function(el) { return el.offsetParent !== null; })
            .map(function(el) {
              return {
                tag: el.tagName,
                id: el.id || '',
                text: (el.innerText || '').trim().substring(0, 30),
                title: el.getAttribute('title') || '',
                classes: el.className.substring(0, 60)
              };
            })
            .filter(function(info) {
              const blob = (info.text + ' ' + info.title + ' ' + info.classes).toLowerCase();
              return blob.includes('grav') || blob.includes('salv') || blob.includes('save') || blob.includes('disco') || blob.includes('disquete') || info.id.toLowerCase().includes('grav');
            })
            .slice(0, 10)
        };
      });
      trace.push({ step: 'debug_btn_gravar_iter_' + i, t: Date.now() - t0, debugGravarItem: debugGravarItem });

      // PR12: o portal Sayerlack às vezes ignora o click do #btnGravarItem
      // silenciosamente — o POST /save-tab-preco-session não dispara e a row
      // fica em modo edit no DOM. O script anterior achava que salvou
      // (waitForFunction de row count passava porque a row já existe na UI),
      // continuava pro próximo item, e a próxima iteração travava na validação
      // (15s timeout em validacao_data_entrega) porque o portal estava em
      // estado inconsistente.
      //
      // Correção: armar waitForResponse('save-tab-preco-session') ANTES do
      // click. Se o POST não vier em 7s, retentamos o click uma vez.
      const SAVE_TAB_RE = /save-tab-preco-session/i;
      const armarSaveWait = (label) => page.waitForResponse(
        (resp) => {
          try {
            return resp.request().method() === 'POST' && SAVE_TAB_RE.test(resp.url());
          } catch (e) { return false; }
        },
        { timeout: budgetFor(label, 7_000, { minMs: 1_000 }) }
      ).then(async (r) => {
        // Corpo do POST: o portal pode recusar o item no próprio JSON (ex.: lote mínimo).
        let body = null;
        // Deadline próprio: o timeout do waitForResponse não cobre o corpo (Codex P2).
        try {
          const txt = await Promise.race([r.text(), sleep(2000).then(() => null)]);
          body = txt === null ? null : String(txt).substring(0, 2000);
        } catch (e) { body = null; }
        return { ok: true, status: r.status(), body: body };
      }).catch(() => ({ ok: false, body: null }));

      const alertasAntes = { textos: new Set((await lerAlertasPortal()).textos || []), dialogos: dialogosVistos.length };
      let saveConfirm = armarSaveWait('item-' + i + '-save-confirm');
      await page.click('#btnGravarItem');
      let saveResult = await saveConfirm;

      let loteDet = await detectarLoteMinimo(saveResult.body, alertasAntes);

      if (!loteDet && !saveResult.ok) {
        // Retry: portal ignorou o click. Tenta de novo.
        trace.push({ step: 'item_' + i + '_save_retry', t: Date.now() - t0 });
        saveConfirm = armarSaveWait('item-' + i + '-save-retry');
        await page.click('#btnGravarItem');
        saveResult = await saveConfirm;

        loteDet = await detectarLoteMinimo(saveResult.body, alertasAntes);

        if (!loteDet && !saveResult.ok) {
          // Falhou 2x — POST do save nunca saiu. Aborta o pedido com erro
          // específico pra ficar claro na auditoria que foi o save do item
          // que travou (não outra coisa). Sem POST de submit ainda → vira
          // erro_retentavel via buildEnvelope.
          const errSave = new Error(
            'Portal Sayerlack ignorou o click do Gravar Item duas vezes para o item ' +
            i + ' (SKU ' + item.sku_portal + '). Save POST nunca disparou.'
          );
          errSave.code = 'ITEM_SAVE_NAO_CONFIRMADO';
          throw errSave;
        }
      }

      // Recusa TARDIA (Codex P1, Fase 1): o alerta pode renderizar depois dos 300ms. Se a linha não sair do modo
      // edição, olha de novo. Linha aberta + alerta de lote que só pode ser o VELHO (mesmo nó, mesmo texto) =
      // recusa que não dá para atribuir → aborta (precisão > recall: nunca sobe ao lote um item não recusado).
      if (!loteDet) {
        const confirmada = await esperarLinhaConfirmada(i + 1, 'item-' + i + '-linha-confirmada', 2_500);
        if (!confirmada) {
          loteDet = await detectarLoteMinimo(null, alertasAntes);
          if (!loteDet) {
            const loteVisivel = await detectarLoteMinimo(null, { textos: new Set(), dialogos: alertasAntes.dialogos });
            if (loteVisivel) return await abortarLoteMinimo(loteVisivel, i, item, 'recusa_ambigua');
            trace.push({ step: 'item_' + i + '_linha_nao_confirmada', t: Date.now() - t0 });
          }
        }
      }

      // === Fase 1: subir ao lote (decisão do founder, 2026-11-18 — sem teto de valor) ===
      // Redigita Qtd UN = lote na linha AINDA em edição, grava de novo (sem 2º clique cego: timeout do save não
      // prova clique perdido) e só aceita com a linha CONFIRMADA e a grade até aqui batendo por cabeçalho.
      if (loteDet && loteDet.ambiguo) return await abortarLoteMinimo(loteDet, i, item, 'recusa_ambigua');
      if (loteDet) {
        const dec = decidirAjusteLote(loteDet.achado.lote, Number(item.qtde), loteAplicado[i] !== undefined);
        if (dec.acao !== 'ajustar') return await abortarLoteMinimo(loteDet, i, item, dec.motivo);
        assertEnoughTimeForRemainingItems(i, items.length);
        trace.push({ step: 'item_' + i + '_lote_ajustando', de: Number(item.qtde), para: dec.lote, t: Date.now() - t0 });
        const antesAjuste = { textos: new Set((await lerAlertasPortal()).textos || []), dialogos: dialogosVistos.length };
        await fillInput(qtdInputSel, String(dec.lote));
        const saveAjuste = armarSaveWait('item-' + i + '-lote-save');
        await page.click('#btnGravarItem');
        const resAjuste = await saveAjuste;
        const det2 = await detectarLoteMinimo(resAjuste.body, antesAjuste);
        if (det2) return await abortarLoteMinimo(det2, i, item, 'recusa_apos_ajuste');
        const confAjuste = await esperarLinhaConfirmada(i + 1, 'item-' + i + '-lote-confirmada', 6_000);
        loteAplicado[i] = dec.lote;
        const provaLinha = confAjuste
          ? provarGradeAjustada(await lerGradeProva(), esperadosAte(i))
          : { ok: false, motivo: 'linha_em_edicao', linha: i };
        if (!provaLinha.ok) return await abortarLoteMinimo(loteDet, i, item, 'ajuste_nao_confirmado', provaLinha);
        ajustesLote.push({
          idx: i,
          skuPortal: item.sku_portal,
          qtdeOriginal: Number(item.qtde),
          lote: dec.lote,
          trecho: loteDet.achado.trecho,
          linhaAntes: loteDet.linha,
          saveAjusteOk: resAjuste.ok,
        });
        dialogosBaseFinal = dialogosVistos.length;
        trace.push({ step: 'item_' + i + '_lote_ajustado', lote: dec.lote, t: Date.now() - t0 });
        saveResult = { ok: true, status: resAjuste.status, body: null };
      }
      trace.push({ step: 'item_' + i + '_save_confirmed', t: Date.now() - t0, httpStatus: saveResult.status });

      // Mantém o waitForFunction da row count como segunda checagem (defensivo).
      await page.waitForFunction(
        (esperado) => {
          const rows = document.querySelectorAll('#datatable_itens tbody tr');
          return rows.length === esperado;
        },
        { timeout: budgetFor('item-' + i + '-row-count', 5_000) },
        i + 1
      ).catch(() => null);
      await sleep(400); // buffer pos-render
      trace.push({ step: 'item_' + i + '_saved', t: Date.now() - t0 });
    }

    // Aguardar fim da janela "Validando data de entrega" pós-último item.
    // O portal aplica disabled+pointer-events:none+opacity:0.65 no btnSalvarNovoPedido durante validação.
    // Mesmo padrão usado entre items, agora antes do click do Efetivar.
    await page.waitForFunction(function() {
      const btns = Array.from(document.querySelectorAll('button'));
      const visiveis = btns.filter(function(b) { return b.offsetParent !== null; });
      const temValidando = visiveis.some(function(b) {
        return (b.innerText || '').includes('Validando');
      });
      const btnEfetivar = document.querySelector('#btnSalvarNovoPedido');
      const efetivarHabilitado = btnEfetivar && !btnEfetivar.disabled;
      return !temValidando && efetivarHabilitado;
    }, { timeout: budgetFor('validacao-pre-efetivar', 15_000), polling: 250 });
    trace.push({ step: 'validacao_data_entrega_ok_pre_efetivar', t: Date.now() - t0, remaining: remainingMs() });

    // === Scrape #datatable_itens (Prz Ent + Qtd UN + Preço Venda) — header-matching + identidade por TOKEN ===
    // Histórico: 97/97 envios (jun→set/2026) vinham com sku_portal='' e total_raw='' — o sku só era
    // atribuído se UMA célula fosse IGUAL ao código (a célula não é texto puro) e o "total" era a ÚLTIMA
    // célula (coluna de ações, vazia). A tabela NÃO tem coluna Total: colunas reais (spec 2026-07-14) são
    // UN · Cap Emb · Qtd Fat · Qtd UN · Preço Fat · Preço UN · Prz Ent · % Desconto · Preço Venda (líquido/embalagem).
    // O custo de linha nasce no Deno (captura-custo.ts) SÓ quando Σ(Preço Venda × Qtd UN) FECHA com o total
    // do JSON do Efetivar — coluna errada aqui não vira custo. A amostra viaja no envelope pra diagnóstico.
    const skusConhecidos = items.map(function(it){ return (it.sku_portal || '').trim().toUpperCase(); }).filter(Boolean);
    const scrape = await page.evaluate(function(skus) {
      function norm(s){ return (s || '').trim().toUpperCase(); }
      var table = document.querySelector('#datatable_itens');
      if (!table) return { ok: false, motivo: 'sem_tabela', headers: [], przIdx: -1, idx: {}, rows: [], amostra: [] };
      function compacta(s, n){ return (s || '').replace(/\\s+/g, ' ').trim().substring(0, n); }
      var ths = Array.from(table.querySelectorAll('thead th')).map(function(th){ return compacta(th.innerText, 40); });
      // EXATAMENTE um header casando; 0 ou >1 ⇒ -1 (coluna ambígua não é coluna).
      function idxDe(re){ var hits = []; ths.forEach(function(h, i){ if (re.test(h)) hits.push(i); }); return hits.length === 1 ? hits[0] : -1; }
      var przIdx = idxDe(/prz|prazo/i);
      var itemIdx = idxDe(/^item$/i);
      var idx = {
        qtd_un: idxDe(/qtd\\.?\\s*un\\b/i),
        preco_venda: idxDe(/pre[çc]o\\s*venda/i),
        preco_un: idxDe(/pre[çc]o\\s*un\\b/i),
        desconto: idxDe(/desconto/i),
      };
      // Célula com input/select VISÍVEL usa .value (linha em edição renderiza inputs); senão innerText.
      function cellVal(tds, i) {
        if (i < 0 || i >= tds.length) return '';
        var input = tds[i].querySelector('input:not([type=hidden]):not([type=password]), select');
        if (input && typeof input.value === 'string' && input.value.trim() !== '') return input.value.trim();
        return compacta(tds[i].innerText, 60);
      }
      // Placeholder do DataTables ("Nenhum dado disponível") é <tr> real — não é linha (pegadinha #2).
      var trs = Array.from(table.querySelectorAll('tbody tr')).filter(function(tr){ return !tr.querySelector('td.dataTables_empty'); });
      var amostra = [];
      var rows = trs.map(function(tr, ri){
        var tds = Array.from(tr.querySelectorAll('td'));
        var texto = (tr.innerText || '');
        Array.from(tr.querySelectorAll('input:not([type=hidden]):not([type=password]), select')).forEach(function(el){
          if (typeof el.value === 'string') texto += ' ' + el.value;
          if (el.tagName === 'SELECT' && el.selectedOptions && el.selectedOptions.length) texto += ' ' + (el.selectedOptions[0].innerText || '');
        });
        // Identidade por TOKEN exato (tokenização [^A-Z0-9.], pontas sem ponto): "WP06.3900QT - DESC" casa,
        // "WP06.3900QTX" não. Exatamente 1 sku conhecido ⇒ sku; 0 ou >1 ⇒ '' (naoCasado, seguro).
        var tokens = norm(texto).split(/[^A-Z0-9.]+/).map(function(t){ return t.replace(/^\\.+|\\.+$/g, ''); });
        var achados = skus.filter(function(s){ return tokens.indexOf(s) !== -1; });
        // Diagnóstico estritamente limitado: 2 linhas × 20 células × 30 chars (nunca evidência pra liberar escrita).
        if (ri < 2) amostra.push(tds.slice(0, 20).map(function(_td, ci){ return compacta(cellVal(tds, ci), 30); }));
        return {
          sku_portal: achados.length === 1 ? achados[0] : '',
          codigo_item: cellVal(tds, itemIdx).toUpperCase().split(/\\s+/)[0],
          prz_ent_raw: cellVal(tds, przIdx),
          qtd_un_raw: cellVal(tds, idx.qtd_un),
          preco_venda_raw: cellVal(tds, idx.preco_venda),
          preco_un_raw: cellVal(tds, idx.preco_un),
          desconto_raw: cellVal(tds, idx.desconto),
        };
      });
      return { ok: true, przIdx: przIdx, idx: idx, headers: ths.slice(0, 20), rows: rows, amostra: amostra };
    }, skusConhecidos);
    var scrapeDebug = { ok: scrape.ok, motivo: scrape.motivo || null, przIdx: scrape.przIdx, idx: scrape.idx || {}, headers: scrape.headers || [], amostra: scrape.amostra || [] };
    trace.push({ step: 'scrape_datatable', n: (scrape.rows || []).length, przIdx: scrape.przIdx, idx: scrape.idx || {}, skus_identificados: (scrape.rows || []).filter(function(r){ return !!r.sku_portal; }).length, t: Date.now() - t0 });
    var linhasPortal = scrape.rows || [];

    // Linha que este pedido não digitou (rascunho de alguém, ou sobra da leitura de preço): efetivar compraria o que
    // ninguém aprovou. Para ANTES do clique. Nos envios de ago a dez/2026 a grade sempre teve o número de itens do pedido.
    if (scrape.ok && linhasPortal.length > items.length) {
      trace.push({ step: 'grade_com_linha_a_mais', linhas: linhasPortal.length, itens: items.length, t: Date.now() - t0 });
      return {
        data: { success: false, erro: 'O pedido no portal tem ' + linhasPortal.length + ' linhas e o aprovado tem ' + items.length + '. Nada foi enviado. Limpe o pedido em digitação no portal e reenvie.', erroTipo: 'GRADE_COM_LINHA_A_MAIS', trace: trace },
        type: 'application/json',
      };
    }

    // Cada item aprovado tem de estar na grade com o SEU código. Nos 109 envios com registro (até dez/2026) a grade
    // reconheceu todos; faltar um é item trocado ou grade ilegível, e nenhum dos dois se efetiva. O código vem do
    // começo da coluna "Item": a descrição de outro produto pode citar o nosso.
    {
      var naGrade = linhasPortal.map(function(l) { return l.codigo_item || ''; });
      // Cada linha da grade atende UM item: código repetido no pedido exige a mesma repetição na grade.
      var sobram = naGrade.slice();
      var faltando = skusConhecidos.filter(function(s) { var k = sobram.indexOf(s); if (k === -1) return true; sobram.splice(k, 1); return false; });
      if (!scrape.ok || linhasPortal.length !== items.length || faltando.length > 0) {
        trace.push({ step: 'grade_item_trocado', faltando: faltando.slice(0, 5), grade_lida: scrape.ok, linhas: linhasPortal.length, t: Date.now() - t0 });
        return {
          data: { success: false, erro: 'A lista no portal não confere com os itens aprovados' + (faltando.length ? ' (falta ' + faltando.slice(0, 5).join(', ') + ')' : '') + '. Nada foi enviado. Limpe o pedido em digitação no portal e confira o código do item.', erroTipo: 'GRADE_ITEM_TROCADO', trace: trace },
          type: 'application/json',
        };
      }
    }

    // === Condição de pagamento que o PORTAL aplicou (D-1, 2026-11-07) — SÓ LEITURA, nenhum clique ===
    // O pedido do app vai ao Omie com a condição real do contrato, não com o "000 À Vista" fixo. Lê o texto da opção
    // selecionada de #condicoes_pagamento e, para o de-para D-2, a lista de opções. Falha aqui nunca trava o envio.
    var condicaoPortal = await page.evaluate(function() {
      var sel = document.querySelector('#condicoes_pagamento');
      if (!sel) return { presente: false, texto: null, opcoes: [] };
      var opt = sel.selectedOptions && sel.selectedOptions[0];
      var txt = opt ? String(opt.text || '').trim() : '';
      var opcoes = Array.prototype.slice.call(sel.options || []).map(function(o) { return String(o.text || '').trim(); }).slice(0, 80);
      return { presente: true, texto: (txt && txt.toLowerCase().indexOf('selecione') === -1) ? txt : null, opcoes: opcoes };
    }).catch(function() { return { presente: false, texto: null, opcoes: [], erro: true }; });
    trace.push({ step: 'condicao_portal', condicao: condicaoPortal.texto, presente: condicaoPortal.presente, n_opcoes: condicaoPortal.opcoes.length, t: Date.now() - t0 });

    // === Gate de grupo: Prz Ent (inteiro) === ltEsperado, EXATO. Fail-OPEN na incerteza (bug de seletor/sem config NÃO trava). ===
    if (typeof ltEsperado === 'number' && Number.isInteger(ltEsperado) && scrape.ok && scrape.przIdx >= 0 && linhasPortal.length > 0) {
      var mismatches = [];
      var validados = 0;
      var exatas = 0;
      for (var li = 0; li < linhasPortal.length; li++) {
        // v1.16: célula inteira = inteiro exato ("5"; nunca "5-8"). Sem barra invertida (template literal).
        if (/^[0-9]+$/.test(String(linhasPortal[li].prz_ent_raw || '').trim())) exatas++;
        var mm = (linhasPortal[li].prz_ent_raw || '').match(/-?\\d+/);
        if (!mm) continue;
        validados++;
        var prz = Number(mm[0]);
        if (prz !== ltEsperado) {
          // v1.16 (regrupo): prova estruturada p/ a RPC reposicao_regrupar_por_recusa_portal. Só célula que é um
          // inteiro EXATO ("5", nunca "5-8"/"5 dias") e linha com SKU identificado podem corrigir cadastro; o resto
          // continua recusando o envio (gate igual), mas a RPC recusa corrigir (fail-closed).
          var przRaw = String(linhasPortal[li].prz_ent_raw || '');
          mismatches.push({
            sku_portal: linhasPortal[li].sku_portal || ('linha ' + (li + 1)),
            sku_identificado: !!linhasPortal[li].sku_portal,
            linha: li + 1,
            prz_ent: prz,
            prz_ent_raw: przRaw.slice(0, 60),
            prz_ent_exato: /^[0-9]+$/.test(przRaw.trim()),
            lt_esperado: ltEsperado,
          });
        }
      }
      if (mismatches.length > 0) {
        var listaMm = mismatches.map(function(x){ return x.sku_portal + ' (Prz ' + x.prz_ent + ' != ' + x.lt_esperado + ')'; }).join('; ');
        var grupoLeadtime = {
          lt_esperado: ltEsperado,
          header_prz: String((scrape.headers || [])[scrape.przIdx] || '').slice(0, 40),
          linhas_total: linhasPortal.length,
          linhas_validadas: validados,
          linhas_exatas: exatas,
          // SKUs que ESTA execução digitou (de-para vivo, normalizado) — a RPC só corrige SKU que está aqui.
          enviados: skusConhecidos.slice(0, 200),
          mismatches: mismatches,
        };
        return {
          data: { success: false, erro: 'Grupo errado (Prz Ent != lead time do grupo): ' + listaMm + '. Confira o de-para/grupo.', erroTipo: 'GRUPO_LEADTIME_MISMATCH', mismatches: mismatches, grupoLeadtime: grupoLeadtime, trace: trace },
          type: 'application/json',
        };
      }
      // validados < total = tabela parcialmente validada (linhas com Prz Ent ilegível foram puladas, fail-open).
      trace.push({ step: 'gate_grupo_ok', validados: validados, total: linhasPortal.length, t: Date.now() - t0 });
    }

    // PR13: scroll do botão "Efetivar Pedido" pra dentro da viewport ANTES do
    // click. O navbar sticky do portal Sayerlack cobre o topo da página; quando
    // há vários itens no formulário, a rolagem deixa o botão atrás do navbar
    // (y negativo). O Puppeteer clica na coordenada certa mas o navbar
    // intercepta — click some silenciosamente. Reproduzido em pedido de 6 SKUs
    // (trace mostrou rect.y=-17, elementoNoCentro=div.navbar-nav).
    await page.evaluate(() => {
      const btn = document.querySelector('#btnSalvarNovoPedido');
      if (btn) btn.scrollIntoView({ block: 'center' });
    });
    await sleep(300); // tempo do scroll completar e DOM estabilizar

    // Diagnóstico rico pré-click: estado do botão, contexto, hit-test, listeners jQuery
    const preClickDiag = await page.evaluate(function() {
      const btn = document.querySelector('#btnSalvarNovoPedido');
      if (!btn) return { btnEncontrado: false };

      const rect = btn.getBoundingClientRect();
      const cx = rect.left + rect.width / 2;
      const cy = rect.top + rect.height / 2;
      const elemPonto = document.elementFromPoint(cx, cy);

      // jQuery handlers count (se jQuery existir)
      let jqHandlersInfo = 'sem_jquery';
      try {
        if (window.$ && window.$._data) {
          const events = window.$._data(btn, 'events');
          jqHandlersInfo = events ? JSON.stringify(Object.keys(events)) : 'sem_handlers_jq';
        } else if (window.jQuery && window.jQuery._data) {
          const events = window.jQuery._data(btn, 'events');
          jqHandlersInfo = events ? JSON.stringify(Object.keys(events)) : 'sem_handlers_jq';
        }
      } catch (e) { jqHandlersInfo = 'erro_acesso_jq:' + (e.message || '').substring(0, 50); }

      // Buscar pistas textuais no body
      const corpo = (document.body.innerText || '').toLowerCase();
      const temObrigatorio = corpo.includes('obrigatório') || corpo.includes('obrigatorio');
      const temPreenchaCampo = corpo.includes('preencha') || corpo.includes('preenchimento');
      const temErroGenerico = /\berro\b/.test(corpo);

      // Estado computed do botão
      const computed = window.getComputedStyle(btn);

      return {
        btnEncontrado: true,
        disabled: btn.disabled,
        ariaDisabled: btn.getAttribute('aria-disabled'),
        classListContemDisabled: btn.classList.contains('disabled'),
        classes: (btn.className || '').substring(0, 150),
        offsetParentNull: btn.offsetParent === null,
        rect: { x: Math.round(rect.x), y: Math.round(rect.y), w: Math.round(rect.width), h: Math.round(rect.height) },
        pointerEvents: computed.pointerEvents,
        opacity: computed.opacity,
        visibility: computed.visibility,
        elementoNoCentro: elemPonto ? {
          tag: elemPonto.tagName,
          id: elemPonto.id || '',
          classes: (elemPonto.className || '').toString().substring(0, 100),
          mesmoBotaoOuFilho: elemPonto === btn || btn.contains(elemPonto),
          contemBotao: elemPonto.contains ? elemPonto.contains(btn) : false
        } : null,
        jqHandlersInfo: jqHandlersInfo,
        pistasNoBody: {
          temObrigatorio: temObrigatorio,
          temPreenchaCampo: temPreenchaCampo,
          temErroGenerico: temErroGenerico
        },
        parentHTML: btn.parentElement ? btn.parentElement.outerHTML.substring(0, 500) : null
      };
    });
    trace.push({ step: 'pre_click_efetivar_diag', t: Date.now() - t0, diag: preClickDiag });

    // Recusa por lote mínimo que apareceu DEPOIS da checagem do item (Codex P1): última varredura
    // antes do Efetivar. Qualquer mensagem de lote mínimo visível agora é prova suficiente —
    // sem atribuição de SKU (a mensagem não traz), o alerta diz "nao identificado".
    // Fase 1: com ajuste, o alerta de lote do item ajustado CONTINUA visível — só conta nó NOVO (não marcado), e
    // a GRADE inteira tem de provar, AQUI, imediatamente antes do clique (Codex P0): linha i ↔ item i, nenhuma em
    // edição, Qtd UN como texto = lote (ajustado) ou qtde. Sem ajuste, a varredura é a da Fase 0, idêntica.
    if (ajustesLote.length === 0) {
      const loteFinal = await detectarLoteMinimo(null, { textos: new Set(), dialogos: 0 });
      if (loteFinal) return await abortarLoteMinimo(loteFinal, null, null);
    } else {
      const loteNovo = await detectarLoteMinimo(null, { textos: null, dialogos: dialogosBaseFinal });
      if (loteNovo) return await abortarLoteMinimo(loteNovo, null, null, 'recusa_apos_ajuste');
      // A prova da GRADE inteira roda mais abaixo, colada no clique (Codex P1: janela prova→clique mínima).
    }

    // === PR3: wait composto pós-submit ===
    // Arma os 4 sinais ANTES do click — qualquer um que cumpra ganha. Ignora
    // rejeições individuais via Promise.any. Substitui o waitForFunction de
    // banner único do PR1/PR2 (sinal frágil que perdia respostas atrasadas).
    // PR11: 60s em vez de 14s. Descoberta no trace do pedido #230 (20 SKUs):
    // a resposta do POST /order-creation/form/add ESCALA COM O TAMANHO DO
    // PEDIDO no Sayerlack:
    //   4 SKUs  → ~9s   (era o que o PR6 calibrou)
    //   20 SKUs → ~20s  (estoura os 14s do PR6 facilmente)
    // Com HARD_CEILING_MS=280s do PR9 e ~118s sobrando no click típico,
    // usar 60s aqui é confortável. budgetFor cai pra (restante - 2s) se
    // o pedido for mais lento e chegar com menos folga.
    const postSubmitBudget = budgetFor('submit-pedido', 60_000, { reserveSubmit: false, minMs: 2_000 });
    const signalPromise = waitForPositiveSubmitSignal(page, postSubmitBudget);

    // Fronteira money-path: a partir DAQUI o pedido pode ter sido colocado na
    // Sayerlack. Setar ANTES do click (não depois): se o próprio click pendurar
    // ou lançar, efetivarAttempted já é true → classificação cai em indeterminado
    // (conservador), nunca em retentável.
    // Fase 1: com ajuste de lote, a GRADE inteira prova AQUI — a última leitura antes da fronteira money-path —
    // linha i ↔ item i, nenhuma em edição, Qtd UN como texto = lote (ajustado) ou qtde. Furo → aborta ANTES do
    // efetivarAttempted (nada colocado). Sem ajuste, nada muda.
    if (ajustesLote.length > 0) {
      const provaFinal = provarGradeAjustada(await lerGradeProva(), esperadosAte(items.length - 1));
      trace.push({ step: 'prova_grade_pre_efetivar', ok: provaFinal.ok, motivo: provaFinal.ok ? null : provaFinal.motivo, ajustes: ajustesLote.length, t: Date.now() - t0 });
      if (!provaFinal.ok) {
        signalPromise.catch(function() { return null; }); // o sinal armado fica órfão; nada foi clicado
        return await abortarLoteMinimo(
          { achado: { lote: ajustesLote[0].lote, trecho: 'prova da grade antes do Efetivar' }, linha: null },
          null, null, 'grade_divergente', provaFinal,
        );
      }
    }
    efetivarAttempted = true;
    await page.click('#btnSalvarNovoPedido');
    trace.push({ step: 'efetivar_clicked', t: Date.now() - t0, postSubmitBudget, remaining: remainingMs() });

    // Snapshot imediato (sem sleep) pra capturar mudança instantânea no DOM.
    const snapImediato = await page.evaluate(function() {
      const btn = document.querySelector('#btnSalvarNovoPedido');
      return {
        btnAindaPresente: !!btn,
        btnDisabled: btn ? btn.disabled : null,
        btnClassListDisabled: btn ? btn.classList.contains('disabled') : null,
        btnClasses: btn ? (btn.className || '').substring(0, 150) : null,
        url: location.href,
        bodyTextSnippet: (document.body.innerText || '').substring(0, 300)
      };
    });
    trace.push({ step: 'snapshot_pos_efetivar_imediato', t: Date.now() - t0, snapshot: snapImediato });

    // Aguarda o primeiro sinal positivo. Se nenhum cumprir no budget, lança
    // AggregateError (Promise.any) — capturado e classificado abaixo.
    let firstSignal;
    try {
      firstSignal = await signalPromise;
    } catch (err) {
      firstSignal = { kind: 'none', error: (err && err.message) || String(err) };
    }
    trace.push({ step: 'first_signal', kind: firstSignal.kind, t: Date.now() - t0, remaining: remainingMs() });

    // Microjanela: 250ms a mais pro recorder receber o body da response caso o
    // sinal vencedor tenha sido banner/modal/url (que chegam antes do network
    // em alguns cenários).
    if (remainingMs() > 800) {
      await sleep(250);
    }

    // Extrai protocolo via cascata de fontes confiáveis:
    //   1. body da response do POST capturado pelo Promise.any (mais confiável)
    //   2. DOM do banner (quando o sinal vencedor foi banner)
    //   3. fallback PR1.5: qualquer response capturada pelo recorder
    let protocolo = null;
    let protocoloSource = null;
    let responseInfo = null;
    let bodySuccessFalse = false;  // portal devolveu success:false explícito
    // PR4: data_entrega devolvida pelo portal (campo top-level "data_entrega"
    // do JSON em formato ISO YYYY-MM-DD; ex.: "2026-05-22"). Usada pelo
    // disparar-pedidos-aprovados como base do dDtPrevisao do Omie (+ 2 dias).
    let portalDataEntrega = null;
    // Custo: JSON do Efetivar (data.itens[{item,value}] + data.value). null = sem prova (nunca lista vazia).
    let portalAddJson = null;

    if (firstSignal.kind === 'network' && firstSignal.response) {
      const r = await readResponseBodySafe(firstSignal.response);
      responseInfo = {
        status: r.status,
        ok: r.ok,
        contentType: r.contentType,
        parsedKind: r.parsed ? 'json' : (r.body ? 'text' : 'empty'),
      };
      if (r.parsed && r.parsed.success === false) bodySuccessFalse = true;
      if (r.parsed && !bodySuccessFalse) {
        try { portalAddJson = extrairAddJson(r.parsed); } catch (e) { portalAddJson = null; }
        protocolo = tryExtractProtocoloFromObject(r.parsed);
        if (protocolo) protocoloSource = 'network_json';
        // PR4: data_entrega top-level (ISO YYYY-MM-DD). Validação estrita
        // para não persistir lixo no banco.
        if (typeof r.parsed.data_entrega === 'string' && /^\\d{4}-\\d{2}-\\d{2}$/.test(r.parsed.data_entrega)) {
          portalDataEntrega = r.parsed.data_entrega;
        }
      }
      if (!protocolo && r.body && !bodySuccessFalse) {
        protocolo = tryExtractProtocolo(r.body);
        if (protocolo) protocoloSource = 'network_text';
      }
    }

    if (!protocolo && firstSignal.kind === 'banner') {
      protocolo = await page.evaluate(() => {
        const body = (document.body && document.body.innerText) || '';
        const m = body.match(/Pedido\\s+(\\d+)\\s+criado/i);
        return m ? m[1] : null;
      });
      if (protocolo) protocoloSource = 'banner_dom';
    }

    if (!protocolo && !bodySuccessFalse) {
      // Fallback PR1.5: olha qualquer response no recorder (não só a que o
      // Promise.any pegou — outros POSTs podem ter trazido o número também).
      const evidenceForExtract = recorder.getSubmitEvidence();
      const fromRecorder = extractProtocoloFromEvidence(evidenceForExtract);
      if (fromRecorder) {
        protocolo = fromRecorder.protocolo;
        protocoloSource = 'recorder_fallback';
      }
    }

    trace.push({
      step: 'submit_classified',
      firstSignalKind: firstSignal.kind,
      protocolo,
      protocoloSource,
      portalDataEntrega,
      responseInfo,
      bodySuccessFalse,
      t: Date.now() - t0
    });

    const screenshot = await page.screenshot({ type: 'jpeg', quality: 70, fullPage: false, encoding: 'base64' }).catch(() => null);

    // Decisão final (alinhada com a cascata de classifySubmitResult do doc):
    //  - Portal devolveu success:false explícito → falha; aqui o Efetivar JÁ foi
    //    clicado (efetivarAttempted=true) → buildEnvelope classifica indeterminado.
    //  - Sinal positivo (network/banner/modal) OU protocolo extraído de
    //    qualquer fonte → success:true; buildEnvelope mapeia para
    //    sucesso_portal (com protocolo) ou aceito_portal_sem_protocolo.
    //  - firstSignal === 'url' (só URL change, sem nada mais) → success:false
    //    com erroTipo AMBIGUO_URL_ONLY → indeterminado.
    //  - firstSignal === 'none' → success:false com erroTipo NO_POSITIVE_SIGNAL
    //    → buildEnvelope decide via efetivarAttempted (aqui clicou=true →
    //    indeterminado; NUNCA retentável após o clique do Efetivar).
    if (bodySuccessFalse) {
      return {
        data: {
          success: false,
          erroTipo: 'PORTAL_RESPONSE_FAILURE',
          erro: 'Portal devolveu success:false na resposta do POST de efetivação',
          firstSignal: { kind: firstSignal.kind },
          responseInfo,
          durationMs: Date.now() - t0,
          trace,
        },
        type: 'application/json',
        screenshot,
      };
    }

    const positiveKinds = ['network', 'banner', 'modal'];
    if (positiveKinds.indexOf(firstSignal.kind) !== -1 || protocolo) {
      trace.push({ step: 'success_detected', protocolo, source: protocoloSource, portalDataEntrega, t: Date.now() - t0 });
      return {
        data: {
          success: true,
          protocolo,
          protocoloSource,
          portal_data_entrega: portalDataEntrega,
          portal_condicao: condicaoPortal,
          itens_capturados: linhasPortal,
          portal_add_json: portalAddJson,
          scrape_debug: scrapeDebug,
          firstSignal: { kind: firstSignal.kind },
          responseInfo,
          successText: protocolo ? ('Pedido ' + protocolo + ' criado com sucesso') : null,
          durationMs: Date.now() - t0,
          trace,
        },
        type: 'application/json',
        screenshot,
      };
    }

    // firstSignal === 'url' ou 'none', sem protocolo.
    return {
      data: {
        success: false,
        erroTipo: firstSignal.kind === 'url' ? 'AMBIGUO_URL_ONLY' : 'NO_POSITIVE_SIGNAL',
        erro: firstSignal.kind === 'url'
          ? 'Apenas mudança de URL detectada após submit — sem protocolo, requer conciliação'
          : 'Nenhum sinal positivo de submit em ' + postSubmitBudget + 'ms (banner/modal/network/url todos timed out)',
        firstSignal: { kind: firstSignal.kind, error: firstSignal.error || null },
        durationMs: Date.now() - t0,
        trace,
      },
      type: 'application/json',
      screenshot,
    };
  } catch (err) {
    const errorScreenshot = await page.screenshot({ type: 'png', encoding: 'base64' }).catch(() => null);
    // PR12: propaga qualquer err.code conhecido (BUDGET_EXHAUSTED, ITEM_SAVE_NAO_CONFIRMADO, ...)
    // pra auditoria. Sem code → EXCEPTION genérico.
    const erroTipo = (err && err.code) ? err.code : 'EXCEPTION';
    return {
      data: {
        success: false,
        erro: (err && err.message) ? err.message : String(err),
        erroTipo,
        budgetLabel: (err && err.label) || null,
        elapsedMs: Date.now() - t0,
        remainingMs: remainingMs(),
        trace,
      },
      type: 'application/json',
      screenshot: errorScreenshot,
    };
   }
  };

  // Recorder armado ANTES do runFlow (logo, antes de qualquer page.goto).
  const recorder = installOrderNetworkRecorder(page);
  let raw;
  try {
    raw = await runFlow();
  } catch (err) {
    // Rede de segurança: runFlow tem try/catch interno, mas qualquer escape
    // ainda devolve envelope estruturado (nunca um throw nu para o Browserless).
    // PR12: propaga qualquer err.code conhecido (BUDGET_EXHAUSTED, ITEM_SAVE_NAO_CONFIRMADO, ...)
    // pra auditoria. Sem code → EXCEPTION genérico.
    const erroTipo = (err && err.code) ? err.code : 'EXCEPTION';
    raw = {
      data: {
        success: false,
        erro: (err && err.message) ? err.message : String(err),
        erroTipo,
        budgetLabel: (err && err.label) || null,
        elapsedMs: Date.now() - t0,
        remainingMs: remainingMs(),
        trace,
      },
      type: 'application/json',
      screenshot: null,
    };
  }
  return buildEnvelope(raw, recorder.getSubmitEvidence());
};
`;

// ============================================================================
// Captura de custo do portal: funções puras em ./captura-custo.ts (espelho verbatim em
// src/lib/reposicao/sayerlack-scraping-pedido.ts, comparado byte a byte no vitest).
// ============================================================================

interface PedidoCandidato {
  id: number;
  empresa: string;
  fornecedor_nome: string;
  status_envio_portal: string | null;
  portal_tentativas: number | null;
  portal_protocolo: string | null;
}

interface ItemMapeado {
  item_id: number;
  sku_codigo_omie: string;
  sku_descricao: string;
  qtde_final: number;
  sku_portal: string | null;
  unidade_portal: string | null;
  fator_conversao: number;
  mapeamento_ativo: boolean | null;
  // fator com que o MOTOR arredondou qtde_final ao múltiplo da embalagem (#2157). NULL/undefined = não
  // arredondou. Conferido contra o fator VIVO antes do envio (`verificarFatorAprovado`) — TOCTOU aprovação→envio.
  fator_embalagem_portal?: number | string | null;
}

interface ProcessResult {
  pedido_id: number;
  status_inicial: string;
  status_final: string;
  protocolo: string | null;
  tentativas: number;
  erro: string | null;
  screenshot_url: string | null;
  duracao_ms: number;
  // erroTipo do envelope — o lote usa para o circuit breaker de falha sistêmica.
  erro_tipo?: string | null;
  // v1.16: desfecho da RPC reposicao_regrupar_por_recusa_portal (só em GRUPO_LEADTIME_MISMATCH).
  regrupo?: { cancelado?: boolean; motivo?: string } | null;
}

interface PostgrestErrorLike {
  message: string;
  code?: string;
  details?: string;
}

interface PedidoItemDireto {
  id: number;
  sku_codigo_omie: string;
  sku_descricao: string;
  qtde_final: number | string;
  fator_embalagem_portal: number | string | null;
}

interface SkuFornecedorExternoRow {
  sku_omie: string;
  sku_portal: string | null;
  unidade_portal: string | null;
  fator_conversao: number | string | null;
  ativo: boolean | null;
}

/** O que o script do navegador manda em `evidence` e este arquivo lê pelo nome. */
type EvidenciaPortal = Record<string, unknown> & {
  erro?: string | null;
  erroTipo?: string | null;
  posLoginCheck?: { origemDivergente?: boolean } | null;
};

interface BrowserlessEnvelope {
  protocolo?: string | null;
  evidence?: EvidenciaPortal;
  elapsedMs?: number;
  preLoginScreenshotUrl?: string | null;
  portal_data_entrega?: string;
  /** Condição lida no formulário do portal antes do Efetivar (D-1). */
  portal_condicao?: { presente?: boolean; texto?: string | null; opcoes?: string[] } | null;
  [key: string]: unknown;
}

interface BrowserlessResponse {
  data?: BrowserlessEnvelope;
  type?: string;
  screenshot?: string | null;
  preLoginScreenshot?: string | null;
  raw?: string;
  [key: string]: unknown;
}

async function uploadScreenshot(
  supabase: SupabaseClient,
  pedidoId: number,
  base64: string,
  suffix: string = "",
): Promise<string | null> {
  try {
    // Browserless v2 as vezes retorna data URL ("data:image/png;base64,XXXX") em vez de base64 puro.
    // atob() falha com prefixo, entao removemos defensivamente.
    let cleaned = base64;
    if (cleaned && cleaned.startsWith("data:")) {
      const commaIdx = cleaned.indexOf(",");
      if (commaIdx !== -1) cleaned = cleaned.substring(commaIdx + 1);
    }
    const bytes = Uint8Array.from(atob(cleaned), (c) => c.charCodeAt(0));
    const path = `pedido_${pedidoId}_${Date.now()}${suffix}.png`;
    const { error: upErr } = await supabase.storage
      .from("portal_screenshots")
      .upload(path, bytes, { contentType: "image/png", upsert: false });
    if (upErr) {
      console.error(`[envio-portal] Erro upload screenshot pedido ${pedidoId}:`, upErr.message);
      return null;
    }
    // Bucket privado: guarda só o PATH. Quem abre a captura assina na hora, sob a RLS do próprio usuário.
    // Até o lote 8 ia a URL assinada de 30 dias, que abria sem login e vencia na tela.
    return path;
  } catch (e) {
    console.error(`[envio-portal] Excecao upload screenshot pedido ${pedidoId}:`, e);
    return null;
  }
}

/**
 * D-1 (2026-11-07): o pedido do app aceito no portal leva ao PO a condição que o PORTAL aplicou. A RPC traduz pela
 * mesma função da importação (de-para D-2 + regra exata), só troca o padrão "000 À Vista" (nunca escolha humana), só
 * antes do PO, e devolve o motivo quando não aplica. Não lança: o pedido JÁ está no portal e a transição tem de sair.
 * Não resolvida ⇒ o pedido segue `default_a_vista` e o `disparar-pedidos-aprovados` RECUSA o PO até alguém escolher a
 * condição (Codex P1: sucesso no portal não prova pagamento à vista). O texto lido fica gravado para o sensor.
 */
async function aplicarCondicaoDoPortal(supabase: SupabaseClient, pedidoId: number, texto: string | null) {
  try {
    const { data, error } = await supabase.rpc("sayerlack_aplicar_condicao_portal", { p_pedido_id: pedidoId, p_condicao_portal: texto });
    if (error) {
      console.warn(`[envio-portal] Pedido #${pedidoId}: condição do portal não aplicada (RPC: ${error.code ?? "?"} ${error.message})`);
      return;
    }
    console.log(`[envio-portal] Pedido #${pedidoId}: condição do portal "${texto ?? "(não lida)"}" → ${JSON.stringify(data)}`);
  } catch (e) {
    console.warn(`[envio-portal] Pedido #${pedidoId}: condição do portal não aplicada (${mensagemDeErro(e) ?? "erro sem mensagem"})`);
  }
}

async function registrarPedidoOmieAposPortal(pedido: PedidoCandidato) {
  try {
    const resp = await fetch(`${SUPABASE_URL}/functions/v1/disparar-pedidos-aprovados`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${SERVICE_ROLE_KEY}`,
      },
      body: JSON.stringify({ empresa: pedido.empresa, pedido_id: pedido.id }),
    });
    const text = await resp.text();
    if (!resp.ok) {
      console.error(`[envio-portal] Pedido #${pedido.id}: falha ao registrar Omie apos portal [${resp.status}] ${text.slice(0, 300)}`);
      return;
    }
    console.log(`[envio-portal] Pedido #${pedido.id}: Omie acionado apos portal [${resp.status}] ${text.slice(0, 300)}`);
  } catch (e) {
    console.error(`[envio-portal] Pedido #${pedido.id}: excecao ao registrar Omie apos portal`, e instanceof Error ? e.message : String(e));
  }
}

// PR1: grava uma linha de auditoria em pedidos_portal_tentativas.
// Best-effort — uma falha aqui nunca aborta o processamento do pedido.
async function gravarTentativa(
  supabase: SupabaseClient,
  pedidoId: number,
  params: {
    iniciadoEm: string;
    statusResultado: string;
    elapsedMs: number | null;
    evidence: Record<string, unknown>;
    browserlessResponseMs: number | null;
    erro: string | null;
  },
): Promise<string | null> {
  // Devolve o id da tentativa gravada (null = não gravou). v1.16: o regrupo identifica a recusa por ESTE id.
  try {
    const { data, error } = await supabase.from("pedidos_portal_tentativas").insert({
      pedido_id: pedidoId,
      iniciado_em: params.iniciadoEm,
      concluido_em: new Date().toISOString(),
      status_resultado: params.statusResultado,
      elapsed_ms: params.elapsedMs,
      evidence: params.evidence ?? {},
      browserless_response_ms: params.browserlessResponseMs,
      erro: params.erro,
    }).select("id").maybeSingle();
    if (error) {
      console.error(`[envio-portal] Pedido #${pedidoId}: falha ao gravar tentativa de auditoria:`, error.message);
      return null;
    }
    const id = (data as { id?: unknown } | null)?.id;
    return typeof id === "string" ? id : null;
  } catch (e) {
    console.error(`[envio-portal] Pedido #${pedidoId}: excecao ao gravar tentativa de auditoria:`, e instanceof Error ? e.message : String(e));
    return null;
  }
}

async function processarPedido(
  supabase: SupabaseClient,
  pedido: PedidoCandidato,
  senhaPortal: string,
): Promise<ProcessResult> {
  const t0 = Date.now();
  const iniciadoEm = new Date(t0).toISOString();
  const result: ProcessResult = {
    pedido_id: pedido.id,
    status_inicial: pedido.status_envio_portal ?? "pendente_envio_portal",
    status_final: "",
    protocolo: null,
    tentativas: (pedido.portal_tentativas ?? 0),
    erro: null,
    screenshot_url: null,
    duracao_ms: 0,
  };

  // Recusa ANTES de qualquer efeito externo (nenhum POST ao Browserless): não-retentável, motivo visível ao
  // comprador em `portal_erro`, evidência com `requestSent: false`. escritaCritica: se o status não gravar,
  // o pedido voltaria à fila e re-tentaria com o MESMO dado — a recusa tem de ser durável.
  async function recusarPreBrowserless(motivo: string, e: Error, extra: Record<string, unknown> = {}): Promise<ProcessResult> {
    result.status_final = "erro_nao_retentavel";
    result.erro = e.message;
    result.tentativas += 1;
    await escritaCritica(
      `pedido_compra_sugerido.update(erro_nao_retentavel:${motivo})`,
      supabase.from("pedido_compra_sugerido").update({
        status_envio_portal: result.status_final,
        portal_tentativas: result.tentativas,
        portal_erro: result.erro,
        portal_proximo_retry_em: null,
      }).eq("id", pedido.id),
    );
    await gravarTentativa(supabase, pedido.id, {
      iniciadoEm,
      statusResultado: result.status_final,
      elapsedMs: Date.now() - t0,
      evidence: { phase: "pre_browserless", motivo, ...extra, requestSent: false },
      browserlessResponseMs: null,
      erro: result.erro,
    });
    console.log(`[envio-portal] Pedido #${pedido.id}: recusado pré-Browserless (${motivo}) — ${e.message}`);
    result.duracao_ms = Date.now() - t0;
    return result;
  }

  // Falha TRANSIENTE pré-Browserless (banco indisponível ao ler itens/de-para): retentável em 15 min até
  // MAX_TENTATIVAS, depois definitiva. Nenhum POST foi enviado.
  async function falharTransientePreBrowserless(motivo: string, erro: string): Promise<ProcessResult> {
    result.erro = erro;
    result.tentativas += 1;
    const esgotado = result.tentativas >= MAX_TENTATIVAS;
    result.status_final = esgotado ? "erro_nao_retentavel" : "erro_retentavel";
    await escritaCritica(
      `pedido_compra_sugerido.update(${result.status_final}:${motivo})`,
      supabase.from("pedido_compra_sugerido").update({
        status_envio_portal: result.status_final,
        portal_tentativas: result.tentativas,
        portal_erro: result.erro,
        portal_proximo_retry_em: esgotado ? null : new Date(Date.now() + 15 * 60 * 1000).toISOString(),
      }).eq("id", pedido.id)
        // Só se ainda é deste run: devolver à fila um pedido que o watchdog já deu como incerto tiraria a proteção dele.
        .eq("status_envio_portal", "enviando_portal"),
    );
    await gravarTentativa(supabase, pedido.id, {
      iniciadoEm,
      statusResultado: result.status_final,
      elapsedMs: Date.now() - t0,
      evidence: { phase: "pre_browserless", motivo, requestSent: false },
      browserlessResponseMs: null,
      erro: result.erro,
    });
    result.duracao_ms = Date.now() - t0;
    return result;
  }

  // Idempotencia: pedido comprovadamente no portal nao e reprocessado.
  // Cobre o estado legado (enviado_portal) e o novo (sucesso_portal), ambos
  // exigem protocolo confirmado.
  if (
    pedido.portal_protocolo &&
    (pedido.status_envio_portal === "enviado_portal" ||
      pedido.status_envio_portal === "sucesso_portal")
  ) {
    console.log(`[envio-portal] Pedido #${pedido.id}: ja enviado (protocolo=${pedido.portal_protocolo}), pulando`);
    result.status_final = pedido.status_envio_portal;
    result.protocolo = pedido.portal_protocolo;
    result.duracao_ms = Date.now() - t0;
    return result;
  }

  // 1. Buscar itens + de-para do fornecedor — caminho ÚNICO.
  // Aqui havia uma tentativa de RPC `envio_portal_itens_mapeados` com esta query como fallback. A RPC
  // nunca existiu em nenhum schema de prod (medido 2× em 2026-09-05): o fallback SEMPRE foi o caminho
  // vivo, e a chamada só gastava um roundtrip PostgREST e um erro de log por envio.
  // A RPC não foi escrita de propósito — sem contrato definido, um de-para divergente do que o MOTOR
  // usou manda o pedido errado ao fornecedor (precisão>recall, docs/agent/reposicao.md §portal Sayerlack).
  const { data: itensDirectRaw, error: itensErr } = await supabase
    .from("pedido_compra_item")
    .select(`
      id,
      sku_codigo_omie,
      sku_descricao,
      qtde_final,
      fator_embalagem_portal
    `)
    .eq("pedido_id", pedido.id)
    .order("id", { ascending: true });
  const itensDirect = (itensDirectRaw ?? []) as unknown as PedidoItemDireto[];
  if (itensErr || !itensDirectRaw) {
    // Erro de banco ao buscar itens — transiente, nenhum POST foi enviado.
    result.erro = `Erro ao buscar itens: ${itensErr?.message ?? "desconhecido"}`;
    result.tentativas += 1;
    const esgotado = result.tentativas >= MAX_TENTATIVAS;
    result.status_final = esgotado ? "erro_nao_retentavel" : "erro_retentavel";
    await supabase.from("pedido_compra_sugerido").update({
      status_envio_portal: result.status_final,
      portal_tentativas: result.tentativas,
      portal_erro: result.erro,
      portal_proximo_retry_em: esgotado ? null : new Date(Date.now() + 15 * 60 * 1000).toISOString(),
    }).eq("id", pedido.id);
    await gravarTentativa(supabase, pedido.id, {
      iniciadoEm,
      statusResultado: result.status_final,
      elapsedMs: Date.now() - t0,
      evidence: { phase: "pre_browserless", motivo: "erro_buscar_itens", requestSent: false },
      browserlessResponseMs: null,
      erro: result.erro,
    });
    result.duracao_ms = Date.now() - t0;
    return result;
  }
  const skus = itensDirect.map((i) => i.sku_codigo_omie);
  const { data: mapsRaw, error: mapsErr } = await supabase
    .from("sku_fornecedor_externo")
    .select("sku_omie, sku_portal, unidade_portal, fator_conversao, ativo")
    .eq("empresa", pedido.empresa)
    // Chave EXATA do pedido — a mesma que o motor usa (sp.fornecedor_nome = sfe.fornecedor_nome, #2157).
    // Era ILIKE '%SAYERLACK%': com um alias cadastrado, o Map podia escolher outro fator/SKU do que o motor.
    .eq("fornecedor_nome", pedido.fornecedor_nome)
    .in("sku_omie", skus);
  if (mapsErr || !mapsRaw) {
    // Falha de banco ao ler o de-para é TRANSIENTE — antes virava mapa vazio → "SKUs sem mapeamento ativo"
    // definitivo e FALSO (challenge Codex 2026-09-05, P2). Mesmo contrato do "Erro ao buscar itens" acima.
    return await falharTransientePreBrowserless("erro_buscar_mapeamentos", `Erro ao buscar mapeamentos: ${mapsErr?.message ?? "desconhecido"}`);
  }
  const maps = mapsRaw as unknown as SkuFornecedorExternoRow[];
  let mapByOmie: Map<string, SkuFornecedorExternoRow>;
  try {
    mapByOmie = indexarMapeamentos(maps);
  } catch (e) {
    if (!(e instanceof MapeamentoAmbiguoError)) throw e;
    return await recusarPreBrowserless("mapeamento_ambiguo", e, { sku: e.sku, n: e.n });
  }
  const itensList: ItemMapeado[] = itensDirect.map((i) => {
    const m = mapByOmie.get(i.sku_codigo_omie);
    return {
      item_id: i.id,
      sku_codigo_omie: i.sku_codigo_omie,
      sku_descricao: i.sku_descricao,
      qtde_final: Number(i.qtde_final),
      sku_portal: m?.sku_portal ?? null,
      unidade_portal: m?.unidade_portal ?? null,
      fator_conversao: Number(m?.fator_conversao ?? 1),
      mapeamento_ativo: m?.ativo ?? null,
      fator_embalagem_portal: i.fator_embalagem_portal,
    };
  });

  if (itensList.length === 0) {
    // Erro logico — retentar nao resolve.
    result.status_final = "erro_nao_retentavel";
    result.erro = "Pedido sem itens";
    result.tentativas += 1;
    await supabase.from("pedido_compra_sugerido").update({
      status_envio_portal: result.status_final,
      portal_tentativas: result.tentativas,
      portal_erro: result.erro,
      portal_proximo_retry_em: null,
    }).eq("id", pedido.id);
    await gravarTentativa(supabase, pedido.id, {
      iniciadoEm,
      statusResultado: result.status_final,
      elapsedMs: Date.now() - t0,
      evidence: { phase: "pre_browserless", motivo: "pedido_sem_itens", requestSent: false },
      browserlessResponseMs: null,
      erro: result.erro,
    });
    result.duracao_ms = Date.now() - t0;
    return result;
  }

  // 2. Validar SKUs

  const semMap = itensList.filter(
    (i) => !i.sku_portal || i.mapeamento_ativo === false,
  );
  if (semMap.length > 0) {
    const lista = semMap.map((i) => `${i.sku_codigo_omie} (${i.sku_descricao})`).join("; ");
    // Erro logico — retentar nao resolve enquanto o mapeamento nao for corrigido.
    result.status_final = "erro_nao_retentavel";
    result.erro = `SKUs sem mapeamento ativo: ${lista}`;
    result.tentativas += 1;
    await supabase.from("pedido_compra_sugerido").update({
      status_envio_portal: result.status_final,
      portal_tentativas: result.tentativas,
      portal_erro: result.erro,
      portal_proximo_retry_em: null,
    }).eq("id", pedido.id);
    await gravarTentativa(supabase, pedido.id, {
      iniciadoEm,
      statusResultado: result.status_final,
      elapsedMs: Date.now() - t0,
      evidence: { phase: "pre_browserless", motivo: "skus_sem_mapeamento", skus: semMap.map((i) => i.sku_codigo_omie), requestSent: false },
      browserlessResponseMs: null,
      erro: result.erro,
    });
    console.log(`[envio-portal] Pedido #${pedido.id}: falha SKUs sem mapeamento`);
    result.duracao_ms = Date.now() - t0;
    return result;
  }

  // lead time esperado do grupo (validação de Prz Ent). Null = sem config → gate fica indisponível (fail-open).
  // grupo_codigo não vem no PedidoCandidato (select enxuto) — buscamos a config direto por empresa+fornecedor+grupo.
  let ltEsperado: number | null = null;
  {
    const { data: pedRow } = await supabase
      .from("pedido_compra_sugerido")
      .select("grupo_codigo")
      .eq("id", pedido.id)
      .maybeSingle();
    const grupoCodigo = (pedRow as { grupo_codigo?: string | null } | null)?.grupo_codigo ?? null;
    if (grupoCodigo) {
      const { data: grp } = await supabase
        .from("fornecedor_grupo_producao")
        .select("lt_producao_dias, lt_producao_unidade")
        .eq("empresa", pedido.empresa)
        .eq("fornecedor_nome", pedido.fornecedor_nome)
        .eq("grupo_codigo", grupoCodigo)
        .maybeSingle();
      if (grp && ((grp as { lt_producao_unidade?: string }).lt_producao_unidade ?? 'uteis') === 'uteis'
          && Number.isInteger((grp as { lt_producao_dias?: number }).lt_producao_dias)) {
        ltEsperado = (grp as { lt_producao_dias: number }).lt_producao_dias;
      }
    }
  }

  // 3. Calcular qtde portal — ENVIADO = APROVADO (nada aqui transforma a compra; só confere e recusa)
  // Portal Sayerlack só aceita unidades inteiras: `qtdePortal` converte a unidade do Omie para a do portal via
  // `fator_conversao` (ex.: litro → balde 0,2) com ceil. Fail-closed: fator inválido aborta o pedido INTEIRO antes
  // de qualquer status/Browserless — enviar parcial ou "NaN" no input do portal é irreversível.
  // TOCTOU aprovação→envio (Codex 2026-09-05): o comprador aprovou `qtde_final` arredondada pelo motor com
  // `fator_embalagem_portal`; se o fator VIVO mudou desde então (0,2 → 0,18) — ou o item foi aprovado SEM fator
  // (NULL = 1:1) e alguém cadastrou 0,2 depois — esta compra seria outra: recusar o pedido INTEIRO.
  // Quantidade fora do múltiplo (Codex P0 no #2166): 37 L editado à mão com fator 0,2 virava 8 BB = 40 L gravados
  // e enviados sem reaprovação. `qtdePortalCanonica` faz o round-trip (qtdeFisicaOmie(qtdePortal(q)) = q) e recusa;
  // a normalização que ANTES escrevia `qtde_final` aqui SAIU — a edge não é mais escritora de item. O ciclo regrava
  // e/ou o comprador corrige (a UI já grava no múltiplo) e reaprova.
  let itemsPortal: Array<{ sku_portal: string; qtde: number; sku_descricao: string }>;
  try {
    itemsPortal = itensList.map((i) => {
      verificarFatorAprovado(i.fator_embalagem_portal, i.fator_conversao, i.sku_codigo_omie);
      return {
        sku_portal: i.sku_portal!,
        qtde: qtdePortalCanonica(i.qtde_final, i.fator_conversao, i.sku_codigo_omie),
        sku_descricao: i.sku_descricao,
      };
    });
  } catch (e) {
    if (e instanceof FatorAprovadoDivergenteError) {
      return await recusarPreBrowserless(e.motivo, e, {
        sku: e.sku, fator_aprovado: e.fatorAprovado, fator_vivo: e.fatorVivo,
      });
    }
    if (e instanceof QtdeNaoMultiploEmbalagemError) {
      return await recusarPreBrowserless("qtde_nao_multiplo_embalagem", e, {
        sku: e.sku, qtde_final: e.qtdeFinal, fator: e.fator, qtde_portal: e.qtdePortal, qtde_fisica: e.qtdeFisica,
      });
    }
    if (!(e instanceof FatorConversaoInvalidoError)) throw e;
    return await recusarPreBrowserless("fator_conversao_invalido", e, { sku: e.sku });
  }

  // 4. Última conferência antes do efeito externo: só envia se o pedido ainda é o que este run reservou. Entre a reserva e aqui o watchdog
  // pode tê-lo dado como incerto e o master declarado "a fábrica não recebeu": enviar agora compraria o item em dobro. O carimbo faz
  // o watchdog e os 15 min da declaração contarem do envio, e não da reserva.
  const { data: aindaReservado, error: reservaErr } = await supabase.from("pedido_compra_sugerido")
    .update({ status_envio_portal: "enviando_portal", atualizado_em: new Date().toISOString() })
    .eq("id", pedido.id)
    .eq("status_envio_portal", "enviando_portal")
    .in("status", ["aprovado_aguardando_disparo", "disparado", "falha_envio"])
    .select("id");
  if (reservaErr) return await falharTransientePreBrowserless("reserva_nao_conferida", reservaErr.message);
  if (!aindaReservado || aindaReservado.length === 0) {
    // Sem gravar nada: o estado é de quem mudou o pedido.
    result.status_final = "reserva_perdida";
    result.erro = "o pedido mudou de estado depois da reserva; nada foi enviado ao portal";
    result.duracao_ms = Date.now() - t0;
    console.warn(`[envio-portal] Pedido #${pedido.id}: ${result.erro}`);
    return result;
  }
  console.log(`[envio-portal] Pedido #${pedido.id}: ${result.status_inicial} -> enviando_portal (locked)`);
  console.log(`[envio-portal] Pedido #${pedido.id}: chamando Browserless... (${itemsPortal.length} SKUs)`);

  // 5. Invocar Browserless
  const tBrowserless = Date.now();
  let httpStatus = 0;
  let bResp: BrowserlessResponse | null = null;
  let httpErr: string | null = null;

  try {
    const ctrl = new AbortController();
    // PR9: 350s no abort do fetch (50s de margem após o ?timeout=300000 do
    // Browserless Prototyping). Antes era 150s + ?timeout=60000.
    const timeout = setTimeout(() => ctrl.abort(), 350_000);
    const resp = await fetch(
      `https://chrome.browserless.io/function?token=${BROWSERLESS_TOKEN}&timeout=300000`,
      {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        signal: ctrl.signal,
        body: JSON.stringify({
          code: BROWSERLESS_FUNCTION,
          context: {
            user: SAYERLACK_PORTAL_USER,
            pass: senhaPortal,
            portalUrl: SAYERLACK_PORTAL_URL,
            clienteCodigo: SAYERLACK_PORTAL_CLIENTE_CODIGO,
            items: itemsPortal,
            ltEsperado,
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
      bResp = { raw: txt };
    }
  } catch (e) {
    httpErr = e instanceof Error ? e.message : String(e);
  }
  const browserlessMs = Date.now() - tBrowserless;
  console.log(`[envio-portal] Pedido #${pedido.id}: Browserless retornou em ${browserlessMs}ms — status=${httpStatus}`);

  // 6. Tratar respostas HTTP do Browserless
  if (httpStatus === 401 || httpStatus === 403) {
    // Token invalido — o Browserless rejeitou a chamada na camada HTTP: nenhum
    // browser subiu, nenhum POST saiu. Seguro retentar (erro_retentavel, nunca
    // mais reverte cegamente para pendente_envio_portal). Lanca pra fora para o
    // caller devolver 500 e o operador notar o problema do token.
    console.error(`[envio-portal] BROWSERLESS_TOKEN invalido (HTTP ${httpStatus})`);
    const erroToken = `BROWSERLESS_TOKEN invalido: HTTP ${httpStatus}`;
    await supabase.from("pedido_compra_sugerido").update({
      status_envio_portal: "erro_retentavel",
      portal_erro: erroToken,
      portal_proximo_retry_em: new Date(Date.now() + 15 * 60 * 1000).toISOString(),
    }).eq("id", pedido.id);
    await gravarTentativa(supabase, pedido.id, {
      iniciadoEm,
      statusResultado: "erro_retentavel",
      elapsedMs: Date.now() - t0,
      evidence: { phase: "browserless_http", httpStatus, motivo: "token_invalido", requestSent: false },
      browserlessResponseMs: browserlessMs,
      erro: erroToken,
    });
    throw new Error(erroToken);
  }

  const tempFail =
    httpErr !== null ||
    httpStatus === 408 ||
    httpStatus === 0 ||
    (httpStatus >= 500 && httpStatus < 600);

  // Extrair envelope estruturado (PR1): o script sempre devolve
  // { data: <envelope>, type, screenshot, preLoginScreenshot }.
  const envelope: BrowserlessEnvelope = (bResp?.data ?? (bResp as BrowserlessEnvelope | null) ?? {}) as BrowserlessEnvelope;
  const screenshotB64: string | null = bResp?.screenshot ?? null;
  const preLoginScreenshotB64: string | null = bResp?.preLoginScreenshot ?? null;
  const evidence: EvidenciaPortal = (envelope?.evidence ?? {}) as EvidenciaPortal;
  // Sinal money-path: o clique de "Efetivar Pedido" foi disparado? `false`
  // EXPLÍCITO = prova de que nenhum pedido foi colocado; `undefined` (envelope
  // velho/parcial) = desconhecido → fail-closed (indeterminado). Substitui o
  // antigo `requestSent` (proxy ruim — ver sayerlack-classificacao.ts).
  const efetivarAttempted = evidence?.efetivarAttempted as boolean | undefined;

  // Upload de screenshots (instrumentacao — comportamento inalterado)
  if (screenshotB64) {
    result.screenshot_url = await uploadScreenshot(supabase, pedido.id, screenshotB64);
    if (result.screenshot_url) {
      console.log(`[envio-portal] Pedido #${pedido.id}: screenshot uploaded`);
    }
  }
  if (preLoginScreenshotB64) {
    const preUrl = await uploadScreenshot(
      supabase,
      pedido.id,
      preLoginScreenshotB64,
      "_pre_login",
    );
    if (preUrl) {
      console.log(`[envio-portal] Pedido #${pedido.id}: pre_login_screenshot uploaded`);
      envelope.preLoginScreenshotUrl = preUrl;
    }
  }

  const novasTentativas = result.tentativas + 1;
  result.tentativas = novasTentativas;

  // Helper local: aplica a transicao de estado, grava a linha de auditoria
  // e fecha o ProcessResult. Fonte unica de UPDATE em pedido_compra_sugerido
  // pos-Browserless.
  // Id da tentativa gravada pela ÚLTIMA aplicarTransicao desta execução (v1.16 — regrupo por recusa do portal).
  let tentativaIdTransicao: string | null = null;
  const aplicarTransicao = async (
    statusFinal: string,
    opts: {
      erro: string | null;
      protocolo?: string | null;
      proximoRetryEm?: string | null;
      enviadoPortalEm?: boolean;
    },
  ): Promise<ProcessResult> => {
    result.status_final = statusFinal;
    result.erro = opts.erro;
    if (opts.protocolo !== undefined && opts.protocolo !== null) {
      result.protocolo = opts.protocolo;
    }
    const update: Record<string, unknown> = {
      status_envio_portal: statusFinal,
      portal_screenshot_url: result.screenshot_url,
      portal_tentativas: novasTentativas,
      portal_erro: opts.erro,
      portal_resposta: envelope,
      portal_proximo_retry_em: opts.proximoRetryEm ?? null,
    };
    if (opts.protocolo !== undefined) update.portal_protocolo = opts.protocolo;
    if (opts.enviadoPortalEm) update.enviado_portal_em = new Date().toISOString();
    // PR4: persiste a data_entrega devolvida pelo portal (formato ISO YYYY-MM-DD).
    // Só grava se veio um valor válido — não sobrescreve com null em re-tentativas
    // que não capturaram a data (ex.: caminho PR1.5 do recorder fallback).
    const portalDataEntrega = envelope?.portal_data_entrega;
    if (typeof portalDataEntrega === "string" && /^\d{4}-\d{2}-\d{2}$/.test(portalDataEntrega)) {
      update.portal_data_entrega = portalDataEntrega;
    }
    await supabase.from("pedido_compra_sugerido").update(update).eq("id", pedido.id);
    tentativaIdTransicao = await gravarTentativa(supabase, pedido.id, {
      iniciadoEm,
      statusResultado: statusFinal,
      elapsedMs: typeof envelope?.elapsedMs === "number" ? envelope.elapsedMs : (Date.now() - t0),
      evidence: {
        ...evidence,
        httpStatus,
        envelopeStatus: envelope?.status ?? null,
        ok: envelope?.ok ?? null,
        protocolo: opts.protocolo ?? null,
        statusFinal,
      },
      browserlessResponseMs: browserlessMs,
      erro: opts.erro,
    });
    console.log(`[envio-portal] Pedido #${pedido.id}: enviando_portal -> ${statusFinal} (envelope=${envelope?.status ?? "?"})`);
    result.duracao_ms = Date.now() - t0;
    return result;
  };

  // tempFail: o Browserless nao entregou um envelope estruturado.
  if (tempFail) {
    const erroMsg = httpErr ?? `HTTP ${httpStatus} do Browserless`;
    if (httpErr !== null) {
      // fetch lancou (conexao caiu / abort): genuinamente ambiguo — nao da pra
      // provar que nenhum POST saiu. Conciliacao.
      return await aplicarTransicao("indeterminado_requer_conciliacao", {
        erro: `Browserless sem resposta (ambiguo): ${erroMsg}`,
      });
    }
    // Status HTTP de erro do Browserless (>=500 / 0 / 408): SEM envelope
    // estruturado, NAO da pra provar que o script nao clicou "Efetivar" antes do
    // erro HTTP. Estado desconhecido → conciliacao (money-path: nunca retentar um
    // pedido talvez-colocado; tempo decorrido nao prova ausencia de clique).
    return await aplicarTransicao("indeterminado_requer_conciliacao", {
      erro: `Browserless erro HTTP sem envelope (ambiguo): ${erroMsg}`,
    });
  }

  // HTTP 200 mas sem envelope estruturado inteligivel — nao da pra descartar
  // que um POST saiu. Conciliacao.
  if (!envelope || typeof envelope.status !== "string") {
    return await aplicarTransicao("indeterminado_requer_conciliacao", {
      erro: "Browserless devolveu HTTP 200 sem envelope estruturado",
    });
  }

  // Rede de seguranca (efetivarAttempted-aware) — ESPELHO de decidirStatusDeno
  // (src/lib/reposicao/sayerlack-classificacao.ts). So' ENDURECE, nunca afrouxa.
  const STATUS_CONHECIDOS = [
    "sucesso_portal", "aceito_portal_sem_protocolo", "indeterminado_requer_conciliacao",
    "erro_nao_retentavel", "erro_retentavel",
  ];
  let envStatus: string = envelope.status;
  if (STATUS_CONHECIDOS.indexOf(envStatus) === -1) {
    // Status desconhecido (envelope corrompido / formato futuro) → fail-closed.
    console.warn(`[envio-portal] Pedido #${pedido.id}: envelope.status desconhecido ("${envStatus}") — forcando indeterminado`);
    envStatus = "indeterminado_requer_conciliacao";
  } else if (envStatus === "erro_retentavel" && efetivarAttempted !== false) {
    // So' mantem retentavel com efetivarAttempted EXPLICITO false (prova de que o
    // Efetivar nunca foi clicado). true/undefined → conciliacao (pode ter colocado).
    console.warn(`[envio-portal] Pedido #${pedido.id}: erro_retentavel mas efetivarAttempted!==false (${String(efetivarAttempted)}) — forcando indeterminado`);
    envStatus = "indeterminado_requer_conciliacao";
  }

  // === Fase 1 (lote mínimo): o pedido pode ter ido com o LOTE num item (portal ≠ Omie, intencional) ===
  // evidence.ajustesLote vem do Chrome (não confiável): lido CONTRA o que esta execução enviou. Com o Efetivar
  // possivelmente clicado, a divergência TEM de ficar registrada no ledger ANTES de qualquer transição que libere o
  // PO (Codex P0): ledger que não gravou (ou ajuste ilegível) → indeterminado → conciliação, PO não sai sozinho.
  // Com efetivarAttempted === false nada foi colocado: sem ledger.
  const ajustesLeitura = lerAjustesLoteDaEvidencia(evidence, itemsPortal);
  // Codex P1: o script desta versão SEMPRE devolve ajustesLote (array; [] no pedido comum). Clique feito e campo
  // ausente = envelope parcial/estranho → não se prova "zero ajustes" → conta como ilegível (vai a conciliação).
  if (efetivarAttempted === true && !Array.isArray(evidence?.ajustesLote)) ajustesLeitura.invalidos += 1;
  const teveAjusteLote = ajustesLeitura.validos.length > 0 || ajustesLeitura.invalidos > 0;
  let erroAjusteLote: string | null = null;
  if (
    teveAjusteLote && efetivarAttempted !== false &&
    (envStatus === "sucesso_portal" || envStatus === "aceito_portal_sem_protocolo" ||
      envStatus === "indeterminado_requer_conciliacao")
  ) {
    const ledgerOk = await registrarAjustesLote(supabase, pedido, itensList, ajustesLeitura, {
      statusEnvio: envStatus,
      protocolo: envelope.protocolo ?? null,
      evidencia: {
        efetivarPayloadCampos: evidence?.efetivarPayloadCampos ?? null,
        portal_valor_total: (envelope?.portal_add_json as AddJsonPortal | null | undefined)?.value ?? null,
        ajustesBrutos: Array.isArray(evidence?.ajustesLote) ? evidence.ajustesLote : null,
      },
    });
    if (!ledgerOk) {
      erroAjusteLote = "Pedido efetivado com ajuste de lote minimo, mas o registro do ajuste nao foi provado " +
        "(ledger pedido_portal_ajuste_qtde) — conferir as quantidades no portal; PO do Omie retido.";
      if (envStatus !== "indeterminado_requer_conciliacao") {
        console.warn(`[envio-portal] Pedido #${pedido.id}: ajuste de lote sem ledger provado — ${envStatus} -> indeterminado`);
        envStatus = "indeterminado_requer_conciliacao";
      }
    }
  }

  // Maquina de estados guiada pelo envelope.
  if (envStatus === "sucesso_portal") {
    // Condição REAL antes da transição (Codex P1, 2026-11-07): com o pedido ainda em enviando_portal nenhum disparo cria
    // o PO, então quem enxerga sucesso_portal já enxerga a condição aplicada (ou a recusa do disparo, se não resolveu).
    await aplicarCondicaoDoPortal(supabase, pedido.id, envelope?.portal_condicao?.texto ?? null);
    const r = await aplicarTransicao("sucesso_portal", {
      erro: null,
      protocolo: envelope.protocolo ?? null,
      enviadoPortalEm: true,
    });
    // Captura de custo do portal (best-effort; idempotente — só antes do PO Omie existir).
    // Fontes: portal_add_json (JSON do Efetivar) + itens_capturados (DOM). O custo de linha só nasce
    // PROVADO (1 item ⇒ total do pedido; N itens ⇒ DOM com checksum) — ver ./captura-custo.ts.
    // ESCRITA: uma RPC transacional (`sayerlack_aplicar_custo_portal`) — o gate "só antes do PO Omie" é
    // compare-and-set NO BANCO (não o snapshot `jaTemOmie`, que fica como atalho barato), e os itens são
    // tudo-ou-nada (ROW_COUNT == n ⇒ senão SQLSTATE CP004 + ROLLBACK): nunca custo MISTO persistido.
    // SENSOR: envio com sucesso e ≥1 item sem custo provado = `cego` → warn estruturado + resumo em
    // portal_resposta.captura_custo (esta edge é o único writer de portal_resposta neste estado).
    // Medir: docs/agent/reposicao.md §Portal Sayerlack (query de captura cega).
    // (envelope === bResp.data já é o envelope achatado do buildEnvelope; itens_capturados é top-level, não envelope.data.)
    // Fase 1: pedido com ajuste de lote NÃO passa pela captura de custo — o total cobrado é do LOTE e a RPC confere
    // contra qtde_final (real). Pulado de propósito (registrado no ledger), nunca custo fabricado.
    if (ajustesLeitura.validos.length > 0) {
      console.log(`[envio-portal] Pedido #${pedido.id}: captura de custo pulada (ajuste de lote minimo em ${ajustesLeitura.validos.length} item(ns))`);
    } else try {
      const capturados = (Array.isArray(envelope?.itens_capturados) ? envelope.itens_capturados : []) as LinhaDom[];
      const addJson = (envelope?.portal_add_json ?? null) as AddJsonPortal | null;
      const jaTemOmie = !!(pedido as { omie_pedido_compra_numero?: string | null }).omie_pedido_compra_numero;
      // IPI de cada item: NCM do cadastro × `ipi_aliquota_ncm`, pela MESMA função com que a RPC confere. Falha de
      // leitura vira 'ipi_leitura_falhou' (não consegui ler ≠ NCM desconhecido) — nunca alíquota 0.
      const { data: ipiRows, error: eIpi } = await supabase.rpc("sayerlack_ipi_itens", { p_pedido_id: pedido.id }) as unknown as {
        data: { item_id: number; ncm: string | null; aliquota_pct: number | string | null }[] | null; error: PostgrestErrorLike | null;
      };
      if (eIpi) console.error(`[envio-portal] Pedido #${pedido.id}: leitura das alíquotas de IPI falhou (${eIpi.code ?? 'sem código'}):`, eIpi.message);
      const ipiPorItem = new Map((ipiRows ?? []).map((r) => [Number(r.item_id), {
        ncm: r.ncm ?? null,
        aliquota_pct: r.aliquota_pct === null || r.aliquota_pct === undefined ? null : Number(r.aliquota_pct),
      }]));
      // O que ESTA execução digitou no portal (sku + qtde em unidade do portal) + o IPI do NCM de cada item.
      // `itemsPortal` nasce de `itensList.map` (passo 3), na MESMA ordem: o índice liga os dois.
      const esperados = itemsPortal.map((p, idx) => {
        const ipi = ipiPorItem.get(itensList[idx].item_id);
        return { sku_portal: p.sku_portal, qtde_portal: p.qtde, ncm: ipi?.ncm ?? null, aliquota_ipi_pct: ipi?.aliquota_pct ?? null };
      });
      const cons = consolidarLinhasPortal(capturados, addJson, esperados, eIpi || !Array.isArray(ipiRows) ? 'falhou' : 'ok');
      let match: ResultadoMatch | null = null;
      let pulados: { sku_codigo_omie: string; motivo: string }[] = [];
      let planejados = 0;
      let atualizados = 0;
      let erroRpc: { motivo: MotivoRpcCusto; sqlstate: string | null } | null = null;
      if (!jaTemOmie) {
        const itensParaCusto: ItemPedido[] = itensList.map((i) => ({
          item_id: i.item_id, sku_codigo_omie: i.sku_codigo_omie, sku_descricao: i.sku_descricao,
          sku_portal: i.sku_portal, qtde_final: Number(i.qtde_final),
        }));
        match = casarLinhasComItens(cons.linhas, itensParaCusto);
        const derivado = derivarCustos(match);
        pulados = derivado.pulados;
        // Só escreve com o pedido INTEIRO provado (fonte ≠ nenhuma ⇒ conjunto local↔JSON↔DOM fechado, IPI de todo item
        // conhecido e a prova com IPI fechando), todo item casado e derivado: nunca custo misto no mesmo PO.
        const pedidoInteiroProvado = cons.fonte !== 'nenhuma' && cons.total_pedido != null && match.naoCasados.length === 0
          && match.ambiguos.length === 0 && match.casados.length === itensParaCusto.length && pulados.length === 0;
        if (pedidoInteiroProvado) {
          planejados = derivado.updates.length;
          {
            // UMA transação: CAS (omie IS NULL + sucesso_portal) no próprio UPDATE + o pedido inteiro (com o eco da
            // qtde_final) + IPI conferido contra a tabela + prova contra o total cobrado + a decomposição e o custo com
            // IPI gravados + o derivado remantido. Recusa = SQLSTATE CP00x + ROLLBACK; `data` = nº de itens gravados.
            // Antes do apply de 20261006120000 a execução nem chega aqui: sayerlack_ipi_itens não existe (PGRST202)
            // ⇒ ipi_leitura_falhou ⇒ captura cega, nunca número errado (a ordem recomendada é banco → edge).
            const { data: gravados, error: eRpc } = await supabase.rpc("sayerlack_aplicar_custo_portal", {
              p_pedido_id: pedido.id,
              p_itens: derivado.updates,
              p_valor_total: cons.total_pedido,
            }) as unknown as { data: number | null; error: PostgrestErrorLike | null };
            if (eRpc) {
              // Casa a MARCA (SQLSTATE) — código desconhecido é `erro_rpc` (transiente), nunca motivo fabricado.
              erroRpc = { motivo: classificarErroRpcCusto(eRpc.code), sqlstate: eRpc.code ?? null };
              console.error(`[envio-portal] Pedido #${pedido.id}: RPC de custo recusou (${eRpc.code ?? 'sem código'} → ${erroRpc.motivo}):`, eRpc.message);
            } else if (Number(gravados) !== planejados) {
              // Contrato violado (não devia acontecer: a RPC lança quando ROW_COUNT ≠ n) — trate como não gravado.
              erroRpc = { motivo: 'erro_rpc', sqlstate: null };
              console.error(`[envio-portal] Pedido #${pedido.id}: RPC de custo devolveu ${String(gravados)} ≠ planejados ${planejados}`);
            } else {
              atualizados = planejados;
            }
          }
        }
      }
      const resumo = resumirCaptura({
        cons, match, pulados, planejados, atualizados, jaTemOmie, erroRpc,
        nDom: capturados.length, nJson: addJson?.itens.length ?? 0, nItens: itensList.length,
      });
      const linhaLog = JSON.stringify({ pedido_id: pedido.id, protocolo: envelope?.protocolo ?? null, ...resumo, scrape_debug: envelope?.scrape_debug ?? null });
      if (resumo.cego) console.warn('[SENSOR_CAPTURA_CUSTO_CEGA]', linhaLog);
      else console.log('[envio-portal] captura_custo', linhaLog);
      // Auditoria NÃO autoritativa (ninguém decide custo/PO por ela). CAS por estado: só escreve se o pedido
      // ainda está no sucesso_portal que ESTA execução acabou de gravar (watchdog/outra execução não é atropelada).
      const traceAnterior = Array.isArray(envelope?.trace) ? envelope.trace : [];
      const { error: eResumo } = await supabase.from("pedido_compra_sugerido").update({
        portal_resposta: {
          ...envelope,
          captura_custo: resumo,
          trace: [...traceAnterior, { step: 'captura_custo', fonte: resumo.fonte, motivo: resumo.motivo, atualizados: resumo.atualizados, cego: resumo.cego }],
        },
      }).eq("id", pedido.id).eq("status_envio_portal", "sucesso_portal");
      if (eResumo) console.error(`[envio-portal] Pedido #${pedido.id}: persistir captura_custo falhou:`, eResumo.message);
    } catch (e) {
      console.error(`[envio-portal] Pedido #${pedido.id}: falha best-effort na captura de custo:`, e instanceof Error ? e.message : String(e));
    }
    // Fase 2a (lote mínimo): com o sucesso_portal GRAVADO e o ledger provado, publica a autorização do e-mail ao CRS
    // (1 por pedido). O banco reconfere tudo; recusa/erro aqui não envia nada e o varredor SQL alerta "envie à mão".
    if (ajustesLeitura.validos.length > 0) {
      await autorizarEmailCrs(supabase, pedido.id, envelope.protocolo ?? null, ajustesLeitura.validos.length);
    }
    await registrarPedidoOmieAposPortal(pedido);
    return r;
  }

  if (envStatus === "aceito_portal_sem_protocolo") {
    // Portal aceitou mas sem numero confirmado: NAO registra no Omie ainda —
    // exige conciliacao para obter o protocolo.
    return await aplicarTransicao("aceito_portal_sem_protocolo", {
      erro: "Portal aceitou o pedido sem protocolo — requer conciliacao",
      protocolo: envelope.protocolo ?? null,
    });
  }

  if (envStatus === "indeterminado_requer_conciliacao") {
    return await aplicarTransicao("indeterminado_requer_conciliacao", {
      erro: erroAjusteLote ?? evidence?.erro ?? "Resultado ambiguo — requer conciliacao manual",
    });
  }

  if (envStatus === "erro_nao_retentavel") {
    // Erro logico do automador (login / senha / cliente / sku invalido).
    const erroTipo: string = evidence?.erroTipo ?? "UNKNOWN";
    const erroMsg: string = evidence?.erro ?? "Falha logica do automador";
    const r = await aplicarTransicao("erro_nao_retentavel", { erro: erroMsg });
    r.erro_tipo = erroTipo;
    // v1.16 — regrupo: o portal provou (Prz Ent) que o SKU está no grupo errado. O SERVIDOR decide tudo a partir
    // da tentativa gravada (fail-closed): corrige sku_grupo_producao e cancela este pedido; o próximo ciclo do motor
    // regera no grupo certo para nova aprovação humana. Best-effort: falha aqui mantém o alerta de hoje.
    if (erroTipo === "GRUPO_LEADTIME_MISMATCH" && efetivarAttempted === false && tentativaIdTransicao) {
      const regrupo = await regruparPorRecusaPortal(supabase, pedido.id, tentativaIdTransicao);
      if (regrupo) r.regrupo = regrupo;
      if (regrupo?.cancelado === true) return r;
    }
    await alertarFornecedor(supabase, erroTipo, pedido.id, {
      esgotado: true,
      origemDivergente: evidence?.posLoginCheck?.origemDivergente === true,
      loteMinimo: lerLoteMinimoDaEvidencia(evidence),
    });
    return r;
  }

  // erro_retentavel (default): só chega aqui com efetivarAttempted === false
  // (Efetivar nunca clicado → nenhum pedido colocado), seguro retentar. Status
  // desconhecido já foi endurecido pra indeterminado na rede de segurança acima.
  const erroMsg: string = evidence?.erro ?? "Falha do automador (retentavel)";
  const esgotado = novasTentativas >= MAX_TENTATIVAS;
  // O incidente de 2026-08-20 morreu AQUI: 3 tentativas idênticas, o pedido parou
  // por esgotamento e nenhum alerta saiu — o insert só existia no ramo acima. Causa
  // possivelmente transitória alerta ao ESGOTAR (antes disso seria ruído que
  // dessensibiliza); `decidirAlertaPortal` decide, e devolve null quando não há o
  // que dizer.
  await alertarFornecedor(supabase, evidence?.erroTipo ?? null, pedido.id, {
    esgotado,
    origemDivergente: evidence?.posLoginCheck?.origemDivergente === true,
  });
  const rFinal = await aplicarTransicao(
    esgotado ? "erro_nao_retentavel" : "erro_retentavel",
    {
      erro: erroMsg,
      proximoRetryEm: esgotado ? null : new Date(Date.now() + 15 * 60 * 1000).toISOString(),
    },
  );
  rFinal.erro_tipo = evidence?.erroTipo ?? null;
  return rFinal;
}

// Fase 2a (lote mínimo): autoriza o e-mail automático ao CRS. Best-effort por desenho: falhar aqui = nenhum e-mail
// automático (o seguro), e o ciclo SQL `ajuste_lote_email_ciclo` alerta o founder em 30 min para enviar à mão.
async function autorizarEmailCrs(
  supabase: SupabaseClient,
  pedidoId: number,
  protocolo: string | null,
  nAjustes: number,
): Promise<void> {
  if (protocolo == null) return;
  try {
    const { data, error } = await supabase.rpc("ajuste_lote_email_autorizar", {
      p_pedido_id: pedidoId,
      p_protocolo: String(protocolo),
      p_n_ajustes: nAjustes,
    });
    if (error) {
      console.error(`[envio-portal] Pedido #${pedidoId}: autorizar e-mail ao CRS falhou (${error.code ?? "sem código"}): ${error.message}`);
    } else {
      console.log(`[envio-portal] Pedido #${pedidoId}: e-mail ao CRS -> ${String(data)}`);
    }
  } catch (e) {
    console.error(`[envio-portal] Pedido #${pedidoId}: exceção ao autorizar e-mail ao CRS:`, mensagemDeErro(e));
  }
}

// Fase 1 (lote mínimo): grava 1 linha por item ajustado em `pedido_portal_ajuste_qtde` (1 escritor: esta edge) e
// alerta o founder com o texto pronto do e-mail ao CRS. Devolve true SÓ com a escrita PROVADA por releitura
// (2ª testemunha) e nenhum ajuste ilegível — o caller usa isso para segurar o PO. Idempotente por
// (pedido_id, pedido_item_id). O alerta sai SEMPRE (gravou ou não): a divergência nunca fica em silêncio.
async function registrarAjustesLote(
  supabase: SupabaseClient,
  pedido: PedidoCandidato,
  itensList: ItemMapeado[],
  leitura: { validos: AjusteLote[]; invalidos: number },
  ctx: { statusEnvio: string; protocolo: string | null; evidencia: Record<string, unknown> },
): Promise<boolean> {
  let ok = leitura.invalidos === 0;
  if (leitura.validos.length > 0) {
    const linhas = leitura.validos.map((a) => {
      const it = itensList[a.idx];
      return {
        pedido_id: pedido.id,
        pedido_item_id: it.item_id,
        empresa: pedido.empresa,
        sku_portal: a.skuPortal,
        sku_codigo_omie: it.sku_codigo_omie,
        qtde_omie: Number(it.qtde_final),
        qtde_portal_necessaria: a.qtdeOriginal,
        qtde_portal_lancada: a.lote,
        lote_minimo: a.lote,
        portal_protocolo: ctx.protocolo == null ? null : String(ctx.protocolo),
        status_envio: ctx.statusEnvio,
        evidencia: ctx.evidencia,
      };
    });
    try {
      const { error } = await supabase.from("pedido_portal_ajuste_qtde")
        .upsert(linhas, { onConflict: "pedido_id,pedido_item_id", ignoreDuplicates: true });
      if (error) {
        ok = false;
        console.error(`[envio-portal] Pedido #${pedido.id}: ledger de ajuste de lote falhou (${error.code ?? "sem código"}):`, error.message);
      } else {
        // 2ª testemunha (Codex P1): relê e compara CAMPO A CAMPO — uma linha antiga preservada pelo ignoreDuplicates
        // (outro lote, outro protocolo) não pode passar por "gravado".
        const ids = linhas.map((l) => l.pedido_item_id);
        const { data: lidas, error: eLeitura } = await supabase.from("pedido_portal_ajuste_qtde")
          .select("pedido_item_id, sku_portal, qtde_portal_necessaria, qtde_portal_lancada, lote_minimo, portal_protocolo")
          .eq("pedido_id", pedido.id)
          .in("pedido_item_id", ids);
        const porItem = new Map(((lidas ?? []) as Array<Record<string, unknown>>).map((r) => [Number(r.pedido_item_id), r]));
        const divergentes = linhas.filter((l) => {
          const r = porItem.get(l.pedido_item_id);
          return !r || r.sku_portal !== l.sku_portal || Number(r.qtde_portal_necessaria) !== l.qtde_portal_necessaria
            || Number(r.qtde_portal_lancada) !== l.qtde_portal_lancada || Number(r.lote_minimo) !== l.lote_minimo
            || (r.portal_protocolo ?? null) !== (l.portal_protocolo ?? null);
        });
        if (eLeitura || divergentes.length > 0) {
          ok = false;
          console.error(`[envio-portal] Pedido #${pedido.id}: ledger de ajuste não provado na releitura (${divergentes.length} divergente(s))`, eLeitura?.message ?? "");
        }
      }
    } catch (e) {
      ok = false;
      console.error(`[envio-portal] Pedido #${pedido.id}: exceção no ledger de ajuste de lote:`, mensagemDeErro(e));
    }
  }
  const alerta = decidirAlertaAjusteLote({
    protocolo: ctx.protocolo,
    ajustes: leitura.validos.map((a) => ({ ...a, descricao: itensList[a.idx]?.sku_descricao ?? null })),
    invalidos: leitura.invalidos,
    ledgerGravado: ok,
    // Fase 2a: só o caminho que vai AUTORIZAR o envio (sucesso_portal + protocolo + ledger provado) diz "automático".
    emailAutomatico: ok && ctx.statusEnvio === "sucesso_portal" && ctx.protocolo != null && leitura.validos.length > 0,
  });
  const { error: eAlerta } = await supabase.from("fornecedor_alerta").insert({
    empresa: "OBEN",
    fornecedor_nome: "RENNER SAYERLACK S/A",
    tipo: "outro",
    severidade: alerta.severidade,
    titulo: alerta.titulo,
    mensagem: alerta.mensagem,
    status: "pendente_notificacao",
    metadata: {
      pedido_id: pedido.id,
      edge_function: "enviar-pedido-portal-sayerlack",
      erro_tipo: "LOTE_MINIMO_AJUSTADO",
      protocolo: ctx.protocolo,
      ledger_gravado: ok,
    },
  });
  if (eAlerta) {
    console.error("[ALERTA_FORNECEDOR] falha ao inserir alerta de ajuste de lote", { pedidoId: pedido.id, error: eAlerta.message });
  }
  return ok;
}

// Insere o `fornecedor_alerta` quando o automador falha de um jeito que exige ação
// humana. A DECISÃO (se alerta, com que texto) vive em `decidirAlertaPortal`
// (_shared, testado em vitest); aqui fica só a escrita.
//
// Sítio ÚNICO de escrita de propósito: antes existia um `.insert()` solto no ramo de
// `erro_nao_retentavel` que cobria só LOGIN_FAILED — e a falha de 2026-08-20 chegou
// como EXCEPTION, por fora dele. O `{ error }` é capturado porque um alerta que falha
// em silêncio é a mesma classe de bug que este PR conserta.
// v1.16 — chama a RPC do regrupo (service_role). Devolve o jsonb da RPC, ou null em erro (o chamador alerta como hoje).
// Quando a RPC cancela, ELA grava o alerta de desfecho (mesma transação) — a edge não duplica.
async function regruparPorRecusaPortal(
  supabase: SupabaseClient,
  pedidoId: number,
  tentativaId: string,
): Promise<{ cancelado?: boolean; motivo?: string } | null> {
  try {
    const { data, error } = await supabase.rpc("reposicao_regrupar_por_recusa_portal", {
      p_pedido_id: pedidoId,
      p_tentativa_id: tentativaId,
    });
    if (error) {
      console.error(`[envio-portal] Pedido #${pedidoId}: regrupo falhou:`, error.message);
      return null;
    }
    console.log(`[envio-portal] Pedido #${pedidoId}: regrupo ->`, JSON.stringify(data));
    return (data && typeof data === "object") ? data as { cancelado?: boolean; motivo?: string } : null;
  } catch (e) {
    console.error(`[envio-portal] Pedido #${pedidoId}: excecao no regrupo:`, mensagemDeErro(e) ?? "erro sem mensagem");
    return null;
  }
}

async function alertarFornecedor(
  supabase: SupabaseClient,
  erroTipo: string | null,
  pedidoId: number,
  ctx: { esgotado: boolean; origemDivergente?: boolean; loteMinimo?: ContextoLoteMinimo | null },
): Promise<void> {
  // Senha EXPIRADA: pede a rotação automática (linha durável + disparo da rotacionadora) antes do alerta.
  if (erroTipo === "PASSWORD_CHANGE_REQUIRED") {
    const r = await solicitarRotacaoSenha(supabase, `enviar-pedido-portal:${pedidoId}`, { supabaseUrl: SUPABASE_URL, serviceKey: SERVICE_ROLE_KEY });
    console.log(`[envio-portal] rotacao de senha solicitada=${r.solicitada}${r.motivo ? ` (${r.motivo})` : ""}`);
  }
  // LOTE_MINIMO_PORTAL tem texto próprio (lote/SKU/qtde) e alerta na 1ª vez — ver _shared/sayerlack-lote-minimo.ts.
  const alerta = erroTipo === "LOTE_MINIMO_PORTAL"
    ? decidirAlertaLoteMinimo(ctx.loteMinimo ?? null)
    : decidirAlertaPortal(erroTipo, {
      esgotado: ctx.esgotado,
      portalUrl: SAYERLACK_PORTAL_URL,
    });
  if (!alerta) return;

  const { error } = await supabase.from("fornecedor_alerta").insert({
    empresa: "OBEN",
    fornecedor_nome: "RENNER SAYERLACK S/A",
    tipo: "outro",
    severidade: alerta.severidade,
    titulo: alerta.titulo,
    mensagem: alerta.mensagem,
    status: "pendente_notificacao",
    metadata: {
      pedido_id: pedidoId,
      edge_function: "enviar-pedido-portal-sayerlack",
      erro_tipo: erroTipo,
    },
  });
  if (error) {
    console.error("[ALERTA_FORNECEDOR] falha ao inserir alerta", {
      erroTipo,
      pedidoId,
      error: error.message,
    });
  }
}

// Watchdog: trata pedidos travados em "enviando_portal" há mais de N minutos.
// Acontece quando o background task (EdgeRuntime.waitUntil) é interrompido.
// PR1: NUNCA reverte para pendente_envio_portal — um pedido travado em
// enviando_portal pode ter submetido um POST antes de o task morrer. Sem
// evidência, o destino seguro é conciliação manual.
async function runWatchdog(supabase: SupabaseClient, minutos = 5) {
  const cutoff = new Date(Date.now() - minutos * 60 * 1000).toISOString();
  const { data: stuck, error } = await supabase
    .from("pedido_compra_sugerido")
    .select("id")
    .eq("empresa", "OBEN")
    .ilike("fornecedor_nome", "%SAYERLACK%")
    .eq("status_envio_portal", "enviando_portal")
    .lt("atualizado_em", cutoff);
  if (error) {
    console.error("[envio-portal][watchdog] erro:", error.message);
    return { conciliacao: 0, erro: error.message };
  }
  let conciliacao = 0;
  const agora = new Date().toISOString();
  for (const p of (stuck ?? []) as Array<{ id: number }>) {
    const erroMsg = `Watchdog: pedido travou em enviando_portal por mais de ${minutos}min — requer conciliacao`;
    const { data: marcado } = await supabase.from("pedido_compra_sugerido").update({
      status_envio_portal: "indeterminado_requer_conciliacao",
      portal_erro: erroMsg,
      portal_proximo_retry_em: null,
      // Sobrescreve evidencia OBSOLETA: a tentativa ANTERIOR pode ter gravado
      // efetivarAttempted=false; esta interrupcao e' de uma tentativa que talvez
      // efetivou → marca desconhecido (null) pra nenhum leitor concluir "sem
      // pedido" e re-enviar (duplicata).
      portal_resposta: { phase: "watchdog", motivo: "travado_em_enviando_portal", efetivarAttempted: null },
    })
      .eq("id", p.id)
      .eq("status_envio_portal", "enviando_portal") // condicional: nao pisa conclusao concorrente
      .lt("atualizado_em", cutoff) // nem o robô que acabou de renovar o carimbo para enviar
      .select("id");
    if (!marcado || marcado.length === 0) continue;
    await gravarTentativa(supabase, p.id, {
      iniciadoEm: agora,
      statusResultado: "indeterminado_requer_conciliacao",
      elapsedMs: null,
      evidence: { phase: "watchdog", motivo: "travado_em_enviando_portal", minutos },
      browserlessResponseMs: null,
      erro: erroMsg,
    });
    conciliacao++;
  }
  console.log(`[envio-portal][watchdog] cutoff=${minutos}min conciliacao=${conciliacao}`);
  return { conciliacao };
}

// Processa lista de candidatos. Pode rodar em foreground (response síncrona)
// ou em background via EdgeRuntime.waitUntil (modo async).
/**
 * Quem este run pode enviar. `55P03` = o gerador ficou com a trava por mais de 5 s: nada foi reservado e o pedido segue como
 * estava. Responder erro fazia o disparo gravar `falha_envio`, que não conta como a caminho, e o motor recomprava o item.
 */
async function reservar(
  supabase: SupabaseClient,
  candidatos: PedidoCandidato[],
): Promise<{ reservados: PedidoCandidato[]; travaOcupada: boolean; erro: string | null }> {
  const { data, error } = await supabase.rpc("envio_portal_claim_ids", { p_ids: candidatos.map((c) => c.id) });
  if (error) return { reservados: [], travaOcupada: error.code === "55P03", erro: error.code === "55P03" ? null : error.message };
  const ids = new Set((data ?? []).map((r: unknown) => Number((r as { id: number }).id)));
  return { reservados: candidatos.filter((c) => ids.has(Number(c.id))), travaOcupada: false, erro: null };
}

async function processCandidatos(
  supabase: SupabaseClient,
  candidatos: PedidoCandidato[],
  senhaPortal: string,
): Promise<{ detalhes: ProcessResult[]; sucesso: number; falhasDef: number; falhasTmp: number; indeterminados: number }> {
  const detalhes: ProcessResult[] = [];
  let sucesso = 0;
  let falhasDef = 0;
  let falhasTmp = 0;
  let indeterminados = 0;
  for (const p of candidatos) {
    try {
      const r = await processarPedido(supabase, p, senhaPortal);
      detalhes.push(r);
      // sucesso_portal/enviado_portal (legado) = confirmado no portal.
      if (r.status_final === "sucesso_portal" || r.status_final === "enviado_portal") sucesso++;
      // erro_nao_retentavel/falha_envio_portal (legado) = falha definitiva.
      else if (r.status_final === "erro_nao_retentavel" || r.status_final === "falha_envio_portal") falhasDef++;
      // erro_retentavel/pendente_envio_portal (legado) = falha temporaria, volta pra fila.
      else if (r.status_final === "erro_retentavel" || r.status_final === "pendente_envio_portal") falhasTmp++;
      // aceito_portal_sem_protocolo/indeterminado = precisa conciliacao manual.
      else if (r.status_final === "aceito_portal_sem_protocolo" || r.status_final === "indeterminado_requer_conciliacao") indeterminados++;
    } catch (e) {
      const errMsg = e instanceof Error ? e.message : String(e);
      console.error(`[envio-portal] Excecao no pedido #${p.id}:`, errMsg);
      detalhes.push({
        pedido_id: p.id,
        status_inicial: p.status_envio_portal ?? "pendente_envio_portal",
        status_final: "erro_excecao",
        protocolo: null,
        tentativas: p.portal_tentativas ?? 0,
        erro: errMsg,
        screenshot_url: null,
        duracao_ms: 0,
      });
    }

    // Circuit breaker: falha de CREDENCIAL é do portal, não do pedido — os que sobraram
    // bateriam na mesma parede. Sair aqui deixa os demais PENDENTES (nenhum status é
    // gravado sem tentativa), então eles voltam sozinhos quando a senha for corrigida.
    const ultimo = detalhes[detalhes.length - 1];
    if (ultimo && ehFalhaSistemicaDoPortal(ultimo.erro_tipo)) {
      console.warn(
        `[envio-portal] lote interrompido apos pedido #${ultimo.pedido_id}: ${ultimo.erro_tipo} ` +
          `e falha sistemica do portal — ${candidatos.length - detalhes.length} pedido(s) seguem pendentes`,
      );
      break;
    }
  }
  return { detalhes, sucesso, falhasDef, falhasTmp, indeterminados };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) {
    return new Response(JSON.stringify({ error: "Unauthorized" }), {
      status: 401,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  const tStart = Date.now();
  console.log("[envio-portal] === Iniciando ===");

  let body: Record<string, unknown> = {};
  try {
    if (req.method === "POST") {
      const txt = await req.text();
      body = txt ? (JSON.parse(txt) as Record<string, unknown>) : {};
    }
  } catch {
    body = {};
  }

  // ⚠️ SONDA DE VERSÃO — único caminho sem efeito colateral, e por isso vem antes do createClient
  // e de todo o resto: daqui pra frente a edge SUBMETE o pedido no portal do fornecedor via
  // Browserless (o fornecedor recebe de verdade) e registra o PO no Omie. Nem o modo watchdog
  // serve de sonda: ele varre e reprocessa. Ver versao.ts / _shared/sonda-versao.ts.
  const decisaoSonda = classificarSonda(body);
  if (decisaoSonda.tipo === "sonda") {
    return new Response(JSON.stringify(respostaSonda(VERSAO)), {
      status: 200,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  if (decisaoSonda.tipo === "ambiguo") {
    return new Response(
      JSON.stringify({ ok: false, versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }),
      { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } },
    );
  }
  // Compras e recálculo são do MASTER (scanner lote 8): cron e service_role seguem, employee para aqui.
  const recusaMaster = await recusarHumanoNaoMaster(req, auth, "enviar pedido de compra ao fornecedor");
  if (recusaMaster) return recusaMaster;

  const supabase = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // === MODO WATCHDOG ===
  if (body?.watchdog === true || body?.modo === "watchdog") {
    const minutos = Number.isFinite(body?.minutos) ? Number(body.minutos) : 5;
    const r = await runWatchdog(supabase, minutos);
    return new Response(
      JSON.stringify({ modo: "watchdog", ...r, duracao_ms: Date.now() - tStart }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 200 },
    );
  }

  // === MODO ECO ===
  if (body?.test_eco === true) {
    const secretsOk = !!(
      SAYERLACK_PORTAL_USER &&
      SAYERLACK_PORTAL_PASS &&
      SAYERLACK_PORTAL_URL &&
      SAYERLACK_PORTAL_CLIENTE_CODIGO &&
      BROWSERLESS_TOKEN
    );
    const { count } = await supabase
      .from("pedido_compra_sugerido")
      .select("id", { count: "exact", head: true })
      .eq("status", "disparado")
      .in("status_envio_portal", ["pendente_envio_portal", "erro_retentavel"])
      .lt("portal_tentativas", MAX_TENTATIVAS)
      .ilike("fornecedor_nome", "%SAYERLACK%")
      .eq("empresa", "OBEN");
    console.log(`[envio-portal] ECO secrets_ok=${secretsOk} candidatos=${count ?? 0}`);
    return new Response(
      JSON.stringify({
        modo: "eco",
        secrets_ok: secretsOk,
        candidatos_encontrados: count ?? 0,
      }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 200 },
    );
  }

  // Sem `pedido_id` não há envio. O antigo modo lote pegava a fila direto, sem as conferências do disparo (valor mínimo, item
  // ativo, quantidade inteira, portal aberto), e nenhum cron ou tela o chama.
  if (!body?.pedido_id) {
    return new Response(
      JSON.stringify({ error: "Informe pedido_id: o envio em lote foi desativado, use o disparo de pedidos aprovados" }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 410 },
    );
  }

  // Validar token
  if (!BROWSERLESS_TOKEN) {
    console.error("[envio-portal] BROWSERLESS_TOKEN nao configurado");
    return new Response(
      JSON.stringify({ error: "BROWSERLESS_TOKEN nao configurado" }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 500 },
    );
  }
  // A senha NÃO entra aqui: vem do Vault (env só como bootstrap) — ver obterSenhaPortal abaixo.
  if (!SAYERLACK_PORTAL_USER || !SAYERLACK_PORTAL_URL || !SAYERLACK_PORTAL_CLIENTE_CODIGO) {
    return new Response(
      JSON.stringify({ error: "Secrets do portal Sayerlack incompletos" }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 500 },
    );
  }

  // Credencial ANTES de reservar qualquer pedido: rotação de senha em curso (ou Vault ilegível) ⇒ não
  // loga e não consome tentativa — os pedidos seguem na fila e voltam quando a senha nova for provada.
  const cred = await obterSenhaPortal(supabase, SAYERLACK_PORTAL_PASS);
  if (!cred.ok) {
    await redispararSeParada(cred, { supabaseUrl: SUPABASE_URL, serviceKey: SERVICE_ROLE_KEY }, "enviar-pedido-portal:fila-parada");
    console.warn(`[envio-portal] ${cred.erroTipo}: ${cred.motivo}`);
    return new Response(
      JSON.stringify({ ok: false, bloqueado: true, erro_tipo: cred.erroTipo, motivo: cred.motivo, processados: 0 }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: cred.erroTipo === "CREDENCIAL_BLOQUEADA" ? 200 : 503 },
    );
  }

  const modo = "individual";
  const pid = Number(body.pedido_id);
  if (!Number.isInteger(pid) || pid <= 0) {
    return new Response(
      JSON.stringify({ error: "pedido_id invalido" }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 400 },
    );
  }
  const { data, error } = await supabase
    .from("pedido_compra_sugerido")
    .select("id, empresa, fornecedor_nome, status_envio_portal, portal_tentativas, portal_protocolo")
    .eq("id", pid)
    .maybeSingle();
  if (error || !data) {
    return new Response(
      JSON.stringify({ error: `Pedido ${pid} nao encontrado` }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 404 },
    );
  }
  const candidatos = [data as PedidoCandidato];

  console.log(`[envio-portal] Modo: ${modo}, candidatos: ${candidatos.length}`);

  // === MODO ASYNC ===
  // Retorna 202 imediato e processa em background via EdgeRuntime.waitUntil.
  // UI faz polling em status_envio_portal. Imune ao cap de 60s do Browserless +
  // ao timeout do edge function caller.
  const asyncMode = body?.async_mode === true || body?.async === true;
  if (asyncMode) {
    // CLAIM ATÔMICO: transiciona p/ enviando_portal SÓ os candidatos que NÃO estão
    // já em voo. Um UPDATE ... RETURNING é atômico (lock de linha + re-avaliação do
    // WHERE após o commit concorrente): se 2 requests competem pelo MESMO pedido
    // (ex.: "aprovar e disparar" + cron de corte no mesmo instante), só um claима;
    // o outro vê enviando_portal e é EXCLUÍDO do RETURNING. Fecha o duplo-envio ao
    // portal (2ª sessão no Browserless → PO duplicado no fornecedor). O `is.null`
    // cobre o pedido fresco (status_envio_portal NULL), que o `neq` sozinho perderia.
    // Hoje o claim é a RPC envio_portal_claim_ids (o .or() em UPDATE via PostgREST quebrava com 42703): ver `reservar`.
    const { reservados: candidatosClaimed, travaOcupada, erro: claimErr } = await reservar(supabase, candidatos);
    if (claimErr !== null) {
      console.error("[envio-portal][async] Erro no claim atomico:", claimErr);
      return new Response(
        JSON.stringify({ error: `Falha ao reservar pedidos: ${claimErr}` }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 500 },
      );
    }
    const jaEmVoo = candidatos.length - candidatosClaimed.length;
    if (jaEmVoo > 0) {
      console.log(`[envio-portal][async] ${jaEmVoo} pedido(s) não reservados (${travaOcupada ? "gerador de pedidos em curso" : "já em voo ou já recomprados"}) — pulados pelo claim atomico`);
    }
    if (candidatosClaimed.length === 0) {
      return new Response(
        JSON.stringify({
          modo,
          async: true,
          // Nada foi aceito: dizer `true` fazia o disparo gravar "envio iniciado" num pedido que não saiu.
          accepted: false,
          pedido_ids: [],
          nao_reservados: candidatos.map((c) => c.id),
          trava_ocupada: travaOcupada,
          ja_em_voo: jaEmVoo,
          candidatos_encontrados: candidatos.length,
          duracao_total_ms: Date.now() - tStart,
        }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 202 },
      );
    }

    // Dispara em background SÓ os reservados. Erros vão para o log e o watchdog libera depois.
    const bgTask = processCandidatos(supabase, candidatosClaimed, cred.senha)
      .then((r) => {
        console.log(`[envio-portal][async] OK processados=${r.detalhes.length} sucesso=${r.sucesso} falhas=${r.falhasDef + r.falhasTmp} indeterminados=${r.indeterminados}`);
      })
      .catch((e) => {
        console.error("[envio-portal][async] Excecao geral:", e?.message ?? e);
      });
    // eslint-disable-next-line @typescript-eslint/ban-ts-comment -- @ts-ignore intencional: EdgeRuntime é global do Deno/Supabase Edge (pode não estar tipado); @ts-expect-error quebraria o deploy se estivesse
    // @ts-ignore - EdgeRuntime existe no runtime do Supabase Edge
    if (typeof EdgeRuntime !== "undefined" && typeof EdgeRuntime.waitUntil === "function") {
      // eslint-disable-next-line @typescript-eslint/ban-ts-comment -- idem acima
      // @ts-ignore
      EdgeRuntime.waitUntil(bgTask);
    }

    return new Response(
      JSON.stringify({
        modo,
        async: true,
        accepted: true,
        pedido_ids: candidatosClaimed.map((c) => c.id),
        ja_em_voo: jaEmVoo,
        candidatos_encontrados: candidatos.length,
        duracao_total_ms: Date.now() - tStart,
      }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 202 },
    );
  }

  // === MODO SÍNCRONO (legado) ===
  // Mesmo CLAIM ATÔMICO do async (ver acima). Hoje não-exercido (todos os callers
  // reais — disparar-pedidos-aprovados e o botão — usam async_mode), mas fecha a rota: sem isso o processarPedido marcaria enviando_portal de
  // forma incondicional → duplo-envio se 2 síncronos concorressem no mesmo pedido.
  const { reservados: candidatosSync, erro: claimSyncErr } = await reservar(supabase, candidatos);
  if (claimSyncErr !== null) {
    console.error("[envio-portal][sync] Erro no claim atomico:", claimSyncErr);
    return new Response(
      JSON.stringify({ error: `Falha ao reservar pedidos: ${claimSyncErr}` }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 500 },
    );
  }
  const { detalhes, sucesso, falhasDef, falhasTmp, indeterminados } = await processCandidatos(supabase, candidatosSync, cred.senha);

  // Se algum erro foi BROWSERLESS_TOKEN invalido, devolve 500
  const tokenInvalid = detalhes.find((d) => (d.erro ?? "").includes("BROWSERLESS_TOKEN invalido"));
  if (tokenInvalid) {
    return new Response(
      JSON.stringify({ error: tokenInvalid.erro, detalhes }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 500 },
    );
  }

  const duracao = Date.now() - tStart;
  console.log(`[envio-portal] === Sumario === processados=${detalhes.length} sucesso=${sucesso} falhas=${falhasDef + falhasTmp} indeterminados=${indeterminados} duracao_total=${duracao}ms`);

  return new Response(
    JSON.stringify({
      modo,
      candidatos_encontrados: candidatos.length,
      processados: detalhes.length,
      sucesso,
      falhas_definitivas: falhasDef,
      falhas_temporarias: falhasTmp,
      indeterminados,
      duracao_total_ms: duracao,
      detalhes,
    }),
    { headers: { ...corsHeaders, "Content-Type": "application/json" }, status: 200 },
  );
});
