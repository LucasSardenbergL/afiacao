/**
 * Contagem e recarga dos 14 corantes WP no balcão — lógica PURA (Giro de corante, Fase 2, PR 3).
 *
 * Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §4.4 (chegada vista na contagem),
 * §5 (contagem: latas QT e GL, sobra em quartos de GL, leitura do canister por máquina) e §6 (recarga).
 * A leitura do canister segue a CALIBRAÇÃO vigente da máquina (`tint_canister_conversao.modo`, migration
 * `20261207210000_tint_contagem_canister_ml_maquina.sql`): 'ml_maquina' = o ml que o software da máquina mostra
 * (o total no canister; o volume morto sai no estimador); 'altura' = altura em mm convertida pela tabela.
 * Contrato: as RPCs `tint_contagem_registrar(jsonb)` e `tint_recarga_registrar(jsonb)` da migration
 * `20261205110000_tint_estoque_wp_estimador.sql` (PR 2). O BANCO é a autoridade: tudo o que se valida aqui
 * espelha a RPC só para recusar ANTES de enfileirar offline (um item recusado pela RPC fica preso na fila).
 *
 * Regras que esta camada garante (e que os testes falsificam):
 *  - nenhum número é fabricado: campo não preenchido é ERRO, nunca 0 (ausente ≠ zero);
 *  - canister sem calibração = o WP não é contado (nunca supor canister vazio, §5.2);
 *  - altura fora da faixa medida é recusada, nunca extrapolada; ml negativo ou acima da capacidade do canister
 *    do corante (quando cadastrada) é recusado, nunca truncado;
 *  - com algo a caminho (ou a caminho DESCONHECIDO), a resposta "quantas latas já chegaram" é obrigatória;
 *  - `contado_em`/`registrada_em` saem do relógio do aparelho COM offset explícito;
 *  - o `client_uuid` é de UMA contagem: reenvio (fila offline ou nova tentativa) usa o MESMO.
 */

/** Depósito do piloto (seed do PR 2: `tint_estoque_deposito` OBEN, máquina M01). */
export const EMPRESA_WP = 'OBEN';
/** `tint_corantes.account` dos WP da Oben. */
export const ACCOUNT_WP = 'oben';

/** Volumes de `tint_estoque_wp_constantes()` (ml); a sobra é contada em quartos de GL (¼ = 810 ml, §5.1). */
const LATA_QT_ML = 810;
const LATA_GL_ML = 3240;
/** Tolerância da RPC ao comparar o "chegou" com o a caminho (ml). */
const FOLGA_CHEGOU_ML = 0.5;
/** Teto de digitação: protege o `integer` da RPC e pega o dedo escorregado (999 latas de um WP não existe). */
export const MAX_LATAS = 999;
const MAX_SOBRA_QUARTOS = 3;

export const KIND_CONTAGEM = 'tint.contagem-registrar';
export const KIND_RECARGA = 'tint.recarga-registrar';

// ── Tipos do contrato (payload exatamente como a RPC lê) ──────────────────────────────────────────────

/** Uma leitura por máquina ativa: `ml` (calibração 'ml_maquina') OU `altura_mm` (calibração 'altura') — nunca os dois. */
type LeituraCanisterPayload =
  | { account: string; store_code: string; ml: number }
  | { account: string; store_code: string; altura_mm: number };

interface ItemContagemPayload {
  tint_corante_id: string;
  latas_qt: number;
  latas_gl: number;
  sobra_quartos: number;
  chegou_qt: number;
  chegou_gl: number;
  canisters: LeituraCanisterPayload[];
}

export interface ContagemPayload {
  client_uuid: string;
  empresa: string;
  contado_em: string;
  itens: ItemContagemPayload[];
}

export type OrigemRecarga = 'lata_qt' | 'lata_gl' | 'sobra';

export interface RecargaPayload {
  client_uuid: string;
  empresa: string;
  tint_corante_id: string;
  account: string;
  store_code: string;
  origem: OrigemRecarga;
  latas: number;
  ml_despejado: number;
  registrada_em: string;
}

// ── Contexto lido do banco ────────────────────────────────────────────────────────────────────────────

export interface WpCatalogo {
  tint_corante_id: string;
  wp_codigo: string;
  /** `tint_corantes.capacidade_canister_ml`: teto da leitura em ml. `null` = não cadastrada (sem teto local). */
  capacidade_canister_ml: number | null;
}

export interface Maquina {
  account: string;
  store_code: string;
}

export interface PontoCanister {
  altura_mm: number;
  ml: number;
}

/** O que a contagem lê no canister daquela máquina (`tint_canister_conversao.modo`). */
export type ModoCanister = 'altura' | 'ml_maquina';

export interface ConversaoCanister {
  id: number;
  modo: ModoCanister;
  account: string;
  store_code: string;
  /** NULL = vale para todo canister da máquina (mesmo modelo). */
  tint_corante_id: string | null;
  versao: number;
  vigente_desde: string;
  /** Marcações altura → ml; só a calibração 'altura' as usa ('ml_maquina' não tem). */
  pontos: PontoCanister[];
}

/** O que o livro de entradas diz de UM WP no instante (`tint_entrada_wp_em`). */
export interface ACaminhoWp {
  aCaminhoMl: number;
  /** Pedido sem NF há > 30 d: sai do a caminho, mas a lata pode estar na loja — também confirmável no "chegou". */
  vencidoMl: number;
}

export interface ContextoContagem {
  catalogo: WpCatalogo[];
  /** Máquinas ATIVAS no depósito agora — a RPC exige uma leitura de canister por máquina ativa. */
  maquinas: Maquina[];
  conversoes: ConversaoCanister[];
  /**
   * a caminho e vencido por WP, de `tint_entrada_wp_em`. `null` = a leitura falhou: fail-closed, a pergunta do
   * "chegou" vira obrigatória para todo WP (responder "0" é uma resposta; omitir não).
   */
  aCaminho: ReadonlyMap<string, ACaminhoWp> | null;
}

/** O que a pessoa preencheu para UM WP. `null` = não preenchido (nunca vira 0 sozinho). */
export interface RascunhoWp {
  latasQt: number | null;
  latasGl: number | null;
  sobraQuartos: number | null;
  chegouQt: number | null;
  chegouGl: number | null;
  /**
   * Leitura do canister por máquina, chave `chaveMaquina()`: ml (calibração 'ml_maquina') ou altura em mm
   * (calibração 'altura'), conforme a calibração vigente daquela máquina para o WP.
   */
  leituras: Record<string, number | null>;
}

export function rascunhoVazio(): RascunhoWp {
  return { latasQt: null, latasGl: null, sobraQuartos: null, chegouQt: null, chegouGl: null, leituras: {} };
}

export function chaveMaquina(m: Maquina): string {
  return `${m.account}/${m.store_code}`;
}

export interface ErroCampo {
  tint_corante_id: string | null;
  campo: string;
  mensagem: string;
}

export type Montagem<P> = { ok: true; payload: P } | { ok: false; erros: ErroCampo[] };

// ── Relógio do aparelho com offset ────────────────────────────────────────────────────────────────────

const p2 = (n: number) => String(n).padStart(2, '0');

/**
 * Instante LOCAL do aparelho com o offset explícito (`2026-12-05T11:30:00.000-03:00`). Não usa
 * `toISOString()`: o `Z` perde a hora de parede de quem contou, e a RPC pode exigir offset numérico.
 */
export function isoComOffset(d: Date): string {
  const off = -d.getTimezoneOffset();
  const sinal = off >= 0 ? '+' : '-';
  const abs = Math.abs(off);
  return (
    `${d.getFullYear()}-${p2(d.getMonth() + 1)}-${p2(d.getDate())}` +
    `T${p2(d.getHours())}:${p2(d.getMinutes())}:${p2(d.getSeconds())}.${String(d.getMilliseconds()).padStart(3, '0')}` +
    `${sinal}${p2(Math.floor(abs / 60))}:${p2(abs % 60)}`
  );
}

// ── Canister ──────────────────────────────────────────────────────────────────────────────────────────

/**
 * A calibração que a RPC vai usar para (máquina, WP) no instante `em` (a mesma escolha de `tint_contagem_registrar`
 * e `tint_canister_ml`): a da máquina para ESTE WP vence a do modelo (WP NULL); depois a vigência mais recente;
 * depois a versão maior.
 */
export function conversaoVigente(
  conversoes: readonly ConversaoCanister[],
  maquina: Maquina,
  tintCoranteId: string,
  em: Date,
): ConversaoCanister | null {
  const candidatas = conversoes.filter(
    (c) =>
      c.account === maquina.account &&
      c.store_code === maquina.store_code &&
      (c.tint_corante_id === tintCoranteId || c.tint_corante_id === null) &&
      Date.parse(c.vigente_desde) <= em.getTime(),
  );
  candidatas.sort((a, b) => {
    const especificaA = a.tint_corante_id === null ? 1 : 0;
    const especificaB = b.tint_corante_id === null ? 1 : 0;
    if (especificaA !== especificaB) return especificaA - especificaB;
    const vig = Date.parse(b.vigente_desde) - Date.parse(a.vigente_desde);
    if (vig !== 0) return vig;
    return b.versao - a.versao;
  });
  return candidatas[0] ?? null;
}

/** Marcações em ordem de altura. A tabela é inválida (a RPC recusa com TC002) com < 2 pontos ou ml decrescente. */
export function marcacoesValidas(conv: ConversaoCanister): PontoCanister[] | null {
  const pontos = [...conv.pontos].sort((a, b) => a.altura_mm - b.altura_mm);
  if (pontos.length < 2) return null;
  for (let i = 1; i < pontos.length; i++) if (pontos[i].ml < pontos[i - 1].ml) return null;
  return pontos;
}

/** A calibração serve para contar: 'ml_maquina' sempre; 'altura' só com marcações válidas. */
export function calibracaoUtilizavel(conv: ConversaoCanister | null): boolean {
  if (!conv) return false;
  return conv.modo === 'ml_maquina' || marcacoesValidas(conv) !== null;
}

export const MSG_SEM_TABELA = 'tabela de conversão do canister não cadastrada';

/**
 * Por que a leitura do canister não serve — ou `null` se serve. `valor` é ml (calibração 'ml_maquina') ou altura
 * em mm ('altura'). ml: 0 ≤ ml ≤ capacidade do canister (quando cadastrada). Altura fora da faixa medida: RECUSA.
 */
export function problemaDaLeitura(
  conv: ConversaoCanister | null,
  valor: number | null,
  capacidadeMl: number | null,
): string | null {
  if (!conv) return `${MSG_SEM_TABELA} — este WP não pode ser contado`;
  if (conv.modo === 'ml_maquina') {
    if (valor === null) return 'informe o ml que a máquina mostra neste canister';
    if (!Number.isFinite(valor) || valor < 0) return 'ml do canister inválido';
    if (capacidadeMl !== null && valor > capacidadeMl) {
      return `${valor} ml é mais do que cabe no canister (${capacidadeMl} ml) — confira na tela da máquina`;
    }
    return null;
  }
  const altura = valor;
  const pontos = marcacoesValidas(conv);
  if (!pontos) return `tabela de conversão do canister inválida (versão ${conv.versao}) — este WP não pode ser contado`;
  if (altura === null) return 'escolha a marcação do canister';
  if (!Number.isFinite(altura) || altura < 0) return 'altura do canister inválida';
  const min = pontos[0].altura_mm;
  const max = pontos[pontos.length - 1].altura_mm;
  if (altura < min || altura > max) return `altura ${altura} mm fora da faixa medida (${min} a ${max} mm)`;
  return null;
}

/**
 * Teto do "chegou" de um WP, como a RPC calcula: `a_caminho_ml + vencido_ml`. `null` = desconhecido (leitura falhou
 * ou o WP não veio no livro) — a pergunta vira obrigatória e sem teto local; o banco confere.
 */
export function limiteChegouMl(ctx: Pick<ContextoContagem, 'aCaminho'>, wpId: string): number | null {
  const l = ctx.aCaminho?.get(wpId);
  return l ? l.aCaminhoMl + l.vencidoMl : null;
}

// ── Montagem da contagem ──────────────────────────────────────────────────────────────────────────────

const inteiroNaFaixa = (n: number | null, max: number): n is number =>
  n !== null && Number.isInteger(n) && n >= 0 && n <= max;

/**
 * Valida o rascunho e monta o payload da RPC. Só os WP presentes em `rascunhos` entram (contagem parcial).
 * `clientUuid` vem de fora (um por contagem, reusado em todo reenvio); `contadoEm` é o instante do toque.
 */
export function montarContagem(
  rascunhos: ReadonlyMap<string, RascunhoWp>,
  ctx: ContextoContagem,
  clientUuid: string,
  contadoEm: Date,
): Montagem<ContagemPayload> {
  const erros: ErroCampo[] = [];
  const itens: ItemContagemPayload[] = [];
  if (rascunhos.size === 0) {
    return { ok: false, erros: [{ tint_corante_id: null, campo: 'itens', mensagem: 'escolha ao menos um WP para contar' }] };
  }
  const doCatalogo = new Set(ctx.catalogo.map((w) => w.tint_corante_id));

  for (const [wpId, r] of rascunhos) {
    const erro = (campo: string, mensagem: string) => erros.push({ tint_corante_id: wpId, campo, mensagem });
    if (!doCatalogo.has(wpId)) {
      erro('wp', 'corante fora do catálogo de WP do depósito');
      continue;
    }
    if (!inteiroNaFaixa(r.latasQt, MAX_LATAS)) erro('latasQt', `informe as latas QT lacradas (0 a ${MAX_LATAS})`);
    if (!inteiroNaFaixa(r.latasGl, MAX_LATAS)) erro('latasGl', `informe as latas GL lacradas (0 a ${MAX_LATAS})`);
    if (!inteiroNaFaixa(r.sobraQuartos, MAX_SOBRA_QUARTOS)) erro('sobraQuartos', 'informe a sobra de lata aberta (0, ¼, ½ ou ¾ de GL)');

    // "Chegou" (§4.4): obrigatório se há algo a caminho ou vencido, ou se o livro é desconhecido.
    const limite = limiteChegouMl(ctx, wpId);
    const perguntaChegou = limite === null || limite > 0;
    let chegouQt = 0;
    let chegouGl = 0;
    if (perguntaChegou) {
      if (!inteiroNaFaixa(r.chegouQt, MAX_LATAS) || !inteiroNaFaixa(r.chegouGl, MAX_LATAS)) {
        erro('chegou', 'responda quantas latas do a caminho já estão na loja (0 é uma resposta)');
      } else {
        chegouQt = r.chegouQt;
        chegouGl = r.chegouGl;
        const chegouMl = chegouQt * LATA_QT_ML + chegouGl * LATA_GL_ML;
        if (limite !== null && chegouMl > limite + FOLGA_CHEGOU_ML) {
          erro('chegou', `chegaram ${chegouMl} ml, mas só há ${limite} ml a caminho (vencido incluído)`);
        }
      }
    }

    // Canister: uma leitura por máquina ativa, no que a calibração dela pede; sem calibração, o WP não é contado.
    const canisters: LeituraCanisterPayload[] = [];
    const capacidade = ctx.catalogo.find((w) => w.tint_corante_id === wpId)?.capacidade_canister_ml ?? null;
    if (ctx.maquinas.length === 0) erro('canister', 'nenhuma máquina ativa no depósito — não há canister para ler');
    for (const m of ctx.maquinas) {
      const conv = conversaoVigente(ctx.conversoes, m, wpId, contadoEm);
      const valor = r.leituras[chaveMaquina(m)] ?? null;
      const problema = problemaDaLeitura(conv, valor, capacidade);
      if (problema || !conv || valor === null) {
        erro(`canister:${chaveMaquina(m)}`, `${m.store_code}: ${problema ?? 'leitura ausente'}`);
        continue;
      }
      canisters.push(
        conv.modo === 'ml_maquina'
          ? { account: m.account, store_code: m.store_code, ml: valor }
          : { account: m.account, store_code: m.store_code, altura_mm: valor },
      );
    }

    if (erros.some((e) => e.tint_corante_id === wpId)) continue;
    itens.push({
      tint_corante_id: wpId,
      latas_qt: r.latasQt as number,
      latas_gl: r.latasGl as number,
      sobra_quartos: r.sobraQuartos as number,
      chegou_qt: chegouQt,
      chegou_gl: chegouGl,
      canisters,
    });
  }

  if (erros.length > 0) return { ok: false, erros };
  return {
    ok: true,
    payload: { client_uuid: clientUuid, empresa: EMPRESA_WP, contado_em: isoComOffset(contadoEm), itens },
  };
}

// ── Montagem da recarga ───────────────────────────────────────────────────────────────────────────────

export interface RascunhoRecarga {
  tintCoranteId: string | null;
  maquina: Maquina | null;
  origem: OrigemRecarga | null;
  latas: number | null;
  mlDespejado: number | null;
}

export function volumeDaLata(origem: OrigemRecarga): number | null {
  if (origem === 'lata_qt') return LATA_QT_ML;
  if (origem === 'lata_gl') return LATA_GL_ML;
  return null;
}

export function montarRecarga(
  r: RascunhoRecarga,
  ctx: Pick<ContextoContagem, 'catalogo' | 'maquinas'>,
  clientUuid: string,
  registradaEm: Date,
): Montagem<RecargaPayload> {
  const erros: ErroCampo[] = [];
  const erro = (campo: string, mensagem: string) => erros.push({ tint_corante_id: r.tintCoranteId, campo, mensagem });

  if (!r.tintCoranteId || !ctx.catalogo.some((w) => w.tint_corante_id === r.tintCoranteId)) erro('wp', 'escolha o WP');
  const maquina = r.maquina;
  if (!maquina || !ctx.maquinas.some((m) => chaveMaquina(m) === chaveMaquina(maquina))) erro('maquina', 'escolha a máquina');
  if (!r.origem) erro('origem', 'escolha de onde saiu o corante (lata QT, lata GL ou sobra)');

  let latas = 0;
  if (r.origem === 'sobra') {
    if (r.latas !== null && r.latas !== 0) erro('latas', 'recarga a partir da sobra não abre lata');
  } else if (r.origem) {
    if (!inteiroNaFaixa(r.latas, MAX_LATAS) || r.latas < 1) erro('latas', 'informe quantas latas foram abertas (≥ 1)');
    else latas = r.latas;
  }

  const ml = r.mlDespejado;
  if (ml === null || !Number.isFinite(ml) || ml <= 0) {
    erro('ml', 'informe os ml despejados no canister (> 0)');
  } else if (r.origem && r.origem !== 'sobra' && latas >= 1) {
    const teto = latas * (volumeDaLata(r.origem) as number);
    if (ml > teto) erro('ml', `${latas} lata(s) têm no máximo ${teto} ml`);
  }

  if (erros.length > 0) return { ok: false, erros };
  return {
    ok: true,
    payload: {
      client_uuid: clientUuid,
      empresa: EMPRESA_WP,
      tint_corante_id: r.tintCoranteId as string,
      account: (maquina as Maquina).account,
      store_code: (maquina as Maquina).store_code,
      origem: r.origem as OrigemRecarga,
      latas,
      ml_despejado: ml as number,
      registrada_em: isoComOffset(registradaEm),
    },
  };
}

// ── Erros da RPC por SQLSTATE ─────────────────────────────────────────────────────────────────────────

export interface ErroRpcInterpretado {
  /** SQLSTATE/código do PostgREST, ou `null` se o erro não trouxe código. */
  codigo: string | null;
  /** Mensagem para o toast — SEMPRE com o código entre colchetes (nunca um "erro" genérico). */
  mensagem: string;
  /** O mesmo `client_uuid` já gravou OUTRO conteúdo: a próxima tentativa precisa de um uuid novo. */
  uuidReusado: boolean;
}

function campoTexto(err: unknown, campo: string): string | null {
  if (err && typeof err === 'object' && campo in err) {
    const v = (err as Record<string, unknown>)[campo];
    return typeof v === 'string' && v.length > 0 ? v : null;
  }
  return null;
}

/** Traduz o erro da RPC (PostgrestError `{ code, message }`) numa mensagem clara, por SQLSTATE. */
export function interpretarErroRpc(err: unknown, acao: 'contagem' | 'recarga'): ErroRpcInterpretado {
  const codigo = campoTexto(err, 'code');
  const doServidor = campoTexto(err, 'message') ?? (err instanceof Error ? err.message : null);
  const nome = acao === 'contagem' ? 'Contagem' : 'Recarga';
  const detalhe = doServidor ? ` (${doServidor})` : '';
  let texto: string;
  switch (codigo) {
    case 'TC001':
      texto = `Leitura do canister fora da faixa medida da tabela — confira a marcação. ${nome} não foi salva.`;
      break;
    case 'TC002':
      texto = `Calibração do canister não cadastrada (ou tabela de altura inválida) para alguma máquina — esse WP não pode ser contado até ela ser cadastrada. ${nome} não foi salva.`;
      break;
    case 'TC003':
      texto = `${nome} recusada: dado inválido${detalhe}. Nada foi salvo.`;
      break;
    case 'TC004':
      texto = `Este código de ${acao} já foi registrado com outro conteúdo — o registro anterior vale e este foi recusado. Se precisar corrigir, salve de novo (vira um registro novo).`;
      break;
    case '42501':
      texto = `Sem permissão para registrar ${acao} (só a equipe interna). Nada foi salvo.`;
      break;
    case 'PGRST202':
      texto = `A função de ${acao} ainda não existe no banco (migration do estimador não aplicada). Nada foi salvo.`;
      break;
    default:
      texto = `${nome} não foi salva${detalhe || ' (erro sem mensagem)'}.`;
  }
  return { codigo, mensagem: `[${codigo ?? 'sem código'}] ${texto}`, uuidReusado: codigo === 'TC004' };
}

// ── O client_uuid de uma contagem/recarga ─────────────────────────────────────────────────────────────

/** UUID v4 válido para o `::uuid` da RPC — `randomUUID` some fora de contexto seguro; cai no `getRandomValues`. */
export function gerarClientUuid(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  const b = crypto.getRandomValues(new Uint8Array(16));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  const h = [...b].map((x) => x.toString(16).padStart(2, '0')).join('');
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

export type Desfecho = 'salvo' | 'na_fila' | 'recusado';

/**
 * Qual `client_uuid` a PRÓXIMA tentativa usa. Gerado uma vez por contagem e reusado em todo reenvio:
 *  - `salvo` / `na_fila`: a contagem acabou (a fila reenvia o payload CONGELADO, com o uuid dele) → uuid novo
 *    para a próxima contagem;
 *  - `recusado` com TC004: o uuid já gravou outro conteúdo → novo (senão toda tentativa bateria no TC004);
 *  - `recusado` por outro motivo (inclusive erro SEM código, que pode ter gravado): MESMO uuid — a RPC é
 *    tudo-ou-nada e idempotente, então reenviar o mesmo conteúdo devolve o mesmo resultado e nunca duplica.
 */
export function clientUuidDepois(atual: string, desfecho: Desfecho, uuidReusado: boolean, gerar: () => string): string {
  if (desfecho === 'salvo' || desfecho === 'na_fila') return gerar();
  return uuidReusado ? gerar() : atual;
}

export interface DesfechoEnvio<R> {
  desfecho: Desfecho;
  resultado: R | null;
  erro: ErroRpcInterpretado | null;
  /** O `client_uuid` da PRÓXIMA tentativa (ver `clientUuidDepois`). */
  proximoUuid: string;
}

/**
 * Um envio da tela: `enviar` devolve o resultado (online), `null` (caiu na fila offline com ESTE payload) ou
 * lança (a RPC recusou → mensagem por SQLSTATE). O payload já vem congelado com o `client_uuid` da contagem.
 */
export async function enviarRegistro<P extends { client_uuid: string }, R>(
  payload: P,
  enviar: (p: P) => Promise<R | null>,
  acao: 'contagem' | 'recarga',
  gerar: () => string = gerarClientUuid,
): Promise<DesfechoEnvio<R>> {
  try {
    const resultado = await enviar(payload);
    const desfecho: Desfecho = resultado === null ? 'na_fila' : 'salvo';
    return { desfecho, resultado, erro: null, proximoUuid: clientUuidDepois(payload.client_uuid, desfecho, false, gerar) };
  } catch (e) {
    const erro = interpretarErroRpc(e, acao);
    return {
      desfecho: 'recusado',
      resultado: null,
      erro,
      proximoUuid: clientUuidDepois(payload.client_uuid, 'recusado', erro.uuidReusado, gerar),
    };
  }
}

// ── Exibição ──────────────────────────────────────────────────────────────────────────────────────────

/** ml → "1,62 L". `null` vira "—" (ausente ≠ zero). */
export function formatarLitros(ml: number | null): string {
  if (ml === null || !Number.isFinite(ml)) return '—';
  return `${(ml / 1000).toLocaleString('pt-BR', { minimumFractionDigits: 2, maximumFractionDigits: 2 })} L`;
}

export const ROTULO_SOBRA = ['0', '¼', '½', '¾'] as const;

export const ROTULO_ESTADO: Record<string, string> = {
  ok: 'ok',
  projetada: 'projetada',
  vencida: 'contagem vencida',
  negativo: 'negativo',
  desconhecido: 'desconhecido',
  sem_contagem: 'sem contagem',
};
