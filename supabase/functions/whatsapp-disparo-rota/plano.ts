// Decisões PURAS do motor de disparo por rota (PR-6). O index.ts só lê, chama e grava; o que decide
// mora aqui, testado em plano_test.ts. Money-path: na dúvida, NÃO envia e diz o porquê.
import { isValidUnitPrice } from "../_shared/wa-mergeCustomerPrices.ts";
import type { CotacaoProposta, LinhaCotada } from "../_shared/wa-proposta-cotacao.ts";
import { waCandidatosChave, waChaveTelefone } from "../_shared/wa-inbound.ts";
import { cityKeyEquals, normalizeCityKey } from "../_shared/wa-route-city.ts";

/** Mesmo template e mesma dedupe_key do 1-toque (src/services/whatsappProposta/enviarProposta.ts):
 * motor e vendedora nunca mandam a proposta 2× para o mesmo cliente e a mesma rota. */
export const TEMPLATE_PROPOSTA = "colacor_proposta_recompra";
export function dedupeKeyProposta(customerUserId: string, dataRotaIso: string): string {
  return `proposta:${customerUserId}:${dataRotaIso}`;
}

/** Tempo desde o INÍCIO da execução até o último cliente (a edge tem ~150 s; sobra para gravar o fim). O que não couber
 * fica 'adiado' e a execução seguinte retoma — cadência/dedupe impedem repetir quem já recebeu. */
export const ORCAMENTO_LACO_MS = 110_000;

/** Hora 'HH:MM' em America/Sao_Paulo (a janela disparo_inicio–corte é hora de negócio). */
export function hhmmSP(agora: Date): string {
  const p = Object.fromEntries(
    new Intl.DateTimeFormat("en-GB", { timeZone: "America/Sao_Paulo", hour: "2-digit", minute: "2-digit", hour12: false })
      .formatToParts(agora).map((x) => [x.type, x.value]),
  );
  const h = p.hour === "24" ? "00" : p.hour;
  return `${h}:${p.minute}`;
}

/** 'HH:MM:SS' (coluna time) → 'HH:MM'. Formato fora ⇒ null (janela ilegível não é janela aberta). */
export function hhmmDeTime(v: unknown): string | null {
  if (typeof v !== "string") return null;
  const m = /^([01]\d|2[0-3]):([0-5]\d)(:\d{2}(\.\d+)?)?$/.exec(v);
  return m ? `${m[1]}:${m[2]}` : null;
}

export type BloqueioEnvio = "simulacao_pedida" | "chave_desligada" | "template_inativo" | "sem_secret_d360" | "fora_da_janela";

/** Por que, AGORA, nada sai (vazio = pode tentar reservar). A simulação avalia a cesta igual; só não envia. */
export function bloqueiosDeEnvio(p: {
  modoSimular: boolean; envioAtivo: boolean; templateAtivo: boolean; secretsOk: boolean; dentroDaJanela: boolean;
}): BloqueioEnvio[] {
  const out: BloqueioEnvio[] = [];
  if (p.modoSimular) out.push("simulacao_pedida");
  if (!p.envioAtivo) out.push("chave_desligada");
  if (!p.templateAtivo) out.push("template_inativo");
  if (!p.secretsOk) out.push("sem_secret_d360");
  if (!p.dentroDaJanela) out.push("fora_da_janela");
  return out;
}

export interface LinhaElegibilidade {
  cliente_id: string;
  comprou_recente: boolean;
  proposta_recente: boolean;
  opt_out: boolean;
  janela_aberta: boolean;
}

/** Motivo de ficar fora (null = elegível). Precedência: consentimento → humano → cadência → compra. */
export function motivoInelegivel(e: LinhaElegibilidade): string | null {
  if (e.opt_out) return "opt_out";
  if (e.janela_aberta) return "janela_aberta_com_humano";
  if (e.proposta_recente) return "cadencia_proposta";
  if (e.comprou_recente) return "comprou_recente";
  return null;
}

/**
 * Indexa a resposta da RPC de elegibilidade e EXIGE 1 linha por cliente pedido: cliente sem linha não
 * vira "elegível" (ausência de sinal ≠ sinal negativo) — lança.
 */
export function indexarElegibilidade(pedidos: string[], linhas: LinhaElegibilidade[]): Map<string, LinhaElegibilidade> {
  const m = new Map(linhas.map((l) => [l.cliente_id, l]));
  const faltando = pedidos.filter((id) => !m.has(id));
  if (faltando.length > 0) {
    throw new Error(`elegibilidade sem linha para ${faltando.length} cliente(s) — fail-closed`);
  }
  return m;
}

/** Resultados do portão SQL que encerram a execução (mais nada vai passar nesta rodada). */
// data_divergente (Codex D4-r13 P2): o dia SP virou durante o lote (ou a rota não é mais a de amanhã) — toda
// reserva seguinte recusaria igual; seguir só gastaria cotações.
// Os dois de INBOUND_PARA_TUDO vêm de whatsapp_inbound_pendencia ANTES de olhar o telefone: bloqueiam todos os clientes.
const INBOUND_PARA_TUDO = ["inbound_nao_reconciliado", "parada_sem_telefone"];
const RESERVA_PARA_TUDO = new Set([
  "chave_desligada", "template_inativo", "config_ausente", "cap_meta", "cap_dia", "data_divergente", ...INBOUND_PARA_TUDO,
]);
export function reservaParaTudo(resultado: string): boolean {
  return RESERVA_PARA_TUDO.has(resultado);
}

/** Falhas PROVADAS (nada saiu) seguidas, na MESMA etapa (leitura, reserva ou envio), que encerram a execução. Uma só pode ser do cliente (nome que o provedor recusa,
 * conversa que não cria): parar nela deixava o MESMO cliente, 1º da fila, adiar todos os outros em toda execução. */
export const FALHAS_SEGUIDAS_PARAM = 3;

/** `se_repetir` = nada saiu e a causa pode ser só deste cliente: segue, e para se virar FALHAS_SEGUIDAS_PARAM seguidas. */
export type Parar = boolean | "se_repetir";

/** Falhas que não são do cliente (acesso, teto, template, banco): não tiram a vez dele. */
const FALHA_GERAL = new RegExp("^(" + [
  "edge_envio_http_\\d+", "teto_diario_templates", "template_inativo_na_edge", "cotacao_nao_gravada_antes_do_envio",
  "cidade_nao_gravada", "vaga sem envio liberada", "reserva: resposta ambígua( \\(vaga não conferida\\))?",
  // Reserva: só conexão, contenção, recurso e cancelamento (classes 08, 40, 53, 55, 57, 58) ou sem código (rede). Outro erro
  // (22023, parâmetro inválido) pode ser permanente DESTE cliente: poupado, 3 assim no topo travariam a fila de novo.
  "reserva: erro (\\?|(08|40|53|55|57|58)[0-9A-Z]{3})( \\(vaga não conferida\\))?",
].join("|") + ")$");

/** A falha gravada manda o cliente para o fim da fila? A de uma simulação só vale para outra simulação: "rodar agora"
 * com o banco oscilando não pode tirar a vez de ninguém no envio real. */
export function falhaTiraAVez(l: { motivo: string | null; simulacao: string | null }, envioReal: boolean): boolean {
  if (envioReal && l.simulacao === "true") return false;
  return !FALHA_GERAL.test(l.motivo ?? "");
}

/** Quem já falhou nesta rota vai para o fim, na mesma ordem relativa: a execução seguinte começa por quem falta. */
export function falhosPorUltimo<T extends { customerUserId: string }>(fila: readonly T[], falharam: ReadonlySet<string>): T[] {
  return [...fila.filter((c) => !falharam.has(c.customerUserId)), ...fila.filter((c) => falharam.has(c.customerUserId))];
}

/** Uma vaga por carteira a cada volta, na ordem de cada uma: concatenadas, a 1ª vendedora consumia o teto do dia sozinha.
 * Quem abre a volta gira com a data da rota: sempre a mesma levaria a vaga que sobra (teto 5, 3 carteiras ⇒ 2, 2 e 1). */
export function intercalarCarteiras<T extends { farmerId: string | null }>(fila: readonly T[], dataRota: string): T[] {
  const volta = new Map<string | null, number>();
  const comVolta = fila.map((c) => {
    const n = volta.get(c.farmerId) ?? 0;
    volta.set(c.farmerId, n + 1);
    return { c, n };
  });
  const carteiras = [...volta.keys()];
  const giro = Math.floor(Date.parse(`${dataRota}T00:00:00Z`) / 86_400_000) % (carteiras.length || 1);
  const vez = new Map(carteiras.map((f, i) => [f, (i - giro + carteiras.length) % carteiras.length]));
  return comVolta.sort((a, b) => a.n - b.n || vez.get(a.c.farmerId)! - vez.get(b.c.farmerId)!).map((x) => x.c);
}

/** Motivo da PRÉ-checagem do motor. Nome próprio: `sem_consentimento_ofertas` é o veredito do banco, na reserva. */
export const MOTIVO_PRE_SEM_ACEITE = "pre_sem_aceite_ofertas";

/** Ordem do laço: primeiro quem tem aceite de ofertas gravado, senão quem não pode receber gasta o tempo de quem pode. O
 * rodízio de carteiras e o "falhou vai para o fim" valem DENTRO de cada grupo (intercalar antes de separar deixaria a
 * carteira com mais aceites no topo levar as vagas da outra). */
export function ordemDoLaco<T extends { customerUserId: string; farmerId: string | null }>(
  elegiveis: readonly T[], dataRota: string, falharam: ReadonlySet<string>, comAceite: ReadonlySet<string>,
): { comAceite: T[]; semAceite: T[] } {
  const ordenar = (g: T[]) => falhosPorUltimo(intercalarCarteiras(g, dataRota), falharam);
  return {
    comAceite: ordenar(elegiveis.filter((c) => comAceite.has(c.customerUserId))),
    semAceite: ordenar(elegiveis.filter((c) => !comAceite.has(c.customerUserId))),
  };
}

export type DesfechoEnvio =
  | { decisao: "enviado"; motivo: "enviado"; conversationId: string | null; waMessageId: string; persistido: boolean; parar: false }
  | { decisao: "pulado" | "falhou" | "incerto"; motivo: string; conversationId: null; parar: Parar };

/** Recusas da reserva final (vaga do motor) que valem para o LOTE inteiro (config/agenda/dia), não só para o cliente:
 * seguir só gastaria cotações. */
// data_divergente: o dia SP virou entre a reserva e o POST. prazo_divergente, NO MOTOR, também nunca é de um cliente
// só: todos os ramos de whatsapp_template_reservar que o devolvem comparam a data da rota, o rótulo do prazo e o dia
// SP, e o motor calcula os dois primeiros UMA vez por execução (index.ts: dataRota e ctx.prazo). O que é do cliente
// tem motivo próprio, conferido antes (cliente_divergente, conversa_*, destino_divergente).
const VAGA_RECUSADA_PARA_TUDO = new Set([
  "chave_desligada", "template_inativo", "config_ausente", "template_diferente",
  "fora_da_janela", "rota_fora_de_amanha", "rota_cancelada", "rota_inativa",
  "data_divergente", "prazo_divergente", ...INBOUND_PARA_TUDO,
]);

/**
 * Resposta da edge whatsapp-send-template → desfecho do ledger. Incerto (rede, 5xx, 408, 2xx sem id,
 * `duplicate` de um envio anterior incerto, status desconhecido) PARA a execução e RETÉM a vaga:
 * 360dialog instável não pode virar cascata, e um incerto nunca é reenviado (pode ter saído).
 * Só o que PROVA que nada saiu (recusa da reserva, 400/401/403/404, 500 com `nada_reservado`, recusa do provedor)
 * libera a vaga.
 */
export function classificarRespostaEnvio(status: number, corpo: unknown): DesfechoEnvio {
  const b = (typeof corpo === "object" && corpo !== null ? corpo : {}) as {
    ok?: unknown; conversationId?: unknown; wa_message_id?: unknown; persisted?: unknown; error?: unknown; motivo?: unknown;
    reserva_liberada?: unknown; nada_reservado?: unknown;
    existing?: { status?: unknown } | null;
  };
  if (status >= 200 && status < 300) {
    // Sucesso só com RECIBO do provedor (wa_message_id). `persisted:false` = saiu, mas o log não gravou:
    // continua enviado (não reenvia) e o ledger marca a pendência de conciliação.
    const wamid = typeof b.wa_message_id === "string" && b.wa_message_id.trim() !== "" ? b.wa_message_id.trim() : null;
    if (b.ok === true && wamid) {
      const conv = typeof b.conversationId === "string" && b.conversationId !== "" ? b.conversationId : null;
      return { decisao: "enviado", motivo: "enviado", conversationId: conv, waMessageId: wamid, persistido: b.persisted !== false, parar: false };
    }
    return { decisao: "incerto", motivo: "envio_2xx_fora_do_contrato", conversationId: null, parar: true };
  }
  const erro = typeof b.error === "string" ? b.error : "";
  if (status === 409 && erro === "duplicate") {
    const st = b.existing && typeof b.existing.status === "string" ? b.existing.status : null;
    if (st === "queued") return { decisao: "pulado", motivo: "envio_em_andamento", conversationId: null, parar: false };
    if (st === "sent" || st === "delivered" || st === "read") {
      return { decisao: "pulado", motivo: "ja_enviada", conversationId: null, parar: false };
    }
    // 'failed' (ou ilegível) num duplicate = o envio anterior foi INCERTO (a recusa provada a reserva retenta)
    return { decisao: "incerto", motivo: "envio_anterior_incerto", conversationId: null, parar: true };
  }
  if (status === 409 && erro === "opt_out") return { decisao: "pulado", motivo: "opt_out", conversationId: null, parar: false };
  if (status === 409 && erro === "vaga_recusada") {
    // Nada saiu. Quase sempre a reserva comum recusou e desfez tudo (chave/piloto/consentimento/destino mudaram).
    // Exceção: data_divergente vem da EDGE, com a reserva JÁ commitada — a linha volta a 'failed' com retry_seguro, mas
    // a unidade do teto diário de templates fica gasta (1 por lote, porque o lote para aqui). Se a edge não conseguiu
    // liberar a linha (reserva_liberada: false), o ledger diz: outras propostas são recusadas por 24 h
    // (proposta_incerta_em_voo), a linha conta na cadência e só se solta à mão (docs/historico/programa-canal-whatsapp.md).
    const m = typeof b.motivo === "string" && b.motivo !== "" ? b.motivo : "?";
    const presa = b.reserva_liberada === false ? ":reserva_presa" : "";
    return { decisao: "pulado", motivo: `vaga_recusada:${m}`.slice(0, 100) + presa, conversationId: null, parar: VAGA_RECUSADA_PARA_TUDO.has(m) };
  }
  if (status === 409 && erro === "conflito_payload") {
    return { decisao: "falhou", motivo: "conflito_payload", conversationId: null, parar: false };
  }
  if (status === 409 && erro.startsWith("template inativo")) {
    return { decisao: "falhou", motivo: "template_inativo_na_edge", conversationId: null, parar: true };
  }
  if (status === 429 && erro === "cap_meta") return { decisao: "pulado", motivo: "cap_meta", conversationId: null, parar: true };
  // virada do dia durante a reserva: nada reservado nem enviado; o lote do dia acabou (como data_divergente).
  // Hoje o motor não chega aqui: a RPC só devolve virada_do_dia a origem ≠ 'proposta', e ele sempre envia 'proposta'
  // (a virada dele sai como prazo_divergente). Fica como defesa: sem este ramo, o 429 cairia em "incerto".
  if (status === 429 && erro === "virada_do_dia") return { decisao: "pulado", motivo: "virada_do_dia", conversationId: null, parar: true };
  if (status === 429 && erro === "teto_diario") return { decisao: "falhou", motivo: "teto_diario_templates", conversationId: null, parar: true };
  // pode ser do cliente (telefone, texto vazio) ou geral (o template mudou de nº de parâmetros)
  if (status === 400) return { decisao: "falhou", motivo: `parametro_recusado:${erro || "?"}`.slice(0, 120), conversationId: null, parar: "se_repetir" };
  // a edge recusou na porta (auth/rota): não chegou à reserva
  if (status === 401 || status === 403 || status === 404) {
    return { decisao: "falhou", motivo: `edge_envio_http_${status}`, conversationId: null, parar: true };
  }
  if (status === 502 && erro === "send_failed") {
    // recusa PROVADA do provedor: não saiu. Pode ser do cliente (parâmetro, número) ou geral (conta, template)
    return { decisao: "falhou", motivo: "recusa_do_provedor", conversationId: null, parar: "se_repetir" };
  }
  // a edge falhou ANTES de chamar a reserva e disse isso: não saiu. Mesma regra da falha de leitura do próprio motor
  // (index.ts, "leitura: …"): libera o cliente para a próxima execução, e o lote só para se a falha se repetir.
  if (status === 500 && b.nada_reservado === true) {
    return { decisao: "falhou", motivo: `antes_da_reserva:${erro || "?"}`.slice(0, 120), conversationId: null, parar: "se_repetir" };
  }
  // 5xx, 408 (timeout) e qualquer status fora do contrato: pode ter saído ⇒ incerto, vaga retida
  return { decisao: "incerto", motivo: `envio_incerto:${status}`, conversationId: null, parar: true };
}

/** Defesa em profundidade (espelha `violacaoInvariantes` do 1-toque): não confia só em `cotacao.travada`. */
export function violacaoInvariantes(cotacao: CotacaoProposta): string | null {
  if (cotacao.travada || cotacao.total === null || cotacao.render === null) return "proposta travada";
  if (!(Number.isFinite(cotacao.total) && cotacao.total > 0)) return "total inválido";
  if (cotacao.linhas.length === 0) return "cesta vazia";
  for (const l of cotacao.linhas) {
    if (l.motivoTrava !== null) return `linha travada: ${l.nome}`;
    if (!isValidUnitPrice(l.preco)) return `preço inválido: ${l.nome}`;
    if (!(Number.isFinite(l.qtd) && l.qtd > 0)) return `quantidade inválida: ${l.nome}`;
    // o template mostra a quantidade com 1 casa (fmtQty): o que o cliente lê TEM de ser o que o orçamento grava
    if (Math.round(l.qtd * 10) / 10 !== l.qtd) return `quantidade nao representavel no texto: ${l.nome}`;
  }
  return null;
}

/** Motivos de trava legíveis para o ledger (gerais + por linha). */
export function motivosTrava(cotacao: CotacaoProposta): string {
  const m = [
    ...cotacao.travasGerais,
    ...cotacao.linhas.filter((l) => l.motivoTrava).map((l) => `${l.omie_codigo_produto}:${l.motivoTrava}`),
  ];
  return (m.join(",") || "proposta travada").slice(0, 500);
}

/** Itens do orçamento — payload IGUAL ao do 1-toque (submitQuote). Linha sem preço ⇒ null (nunca R$ 0). */
export function itensDoOrcamento(linhas: LinhaCotada[]): Array<Record<string, unknown>> | null {
  const out: Array<Record<string, unknown>> = [];
  for (const l of linhas) {
    if (!isValidUnitPrice(l.preco) || !(Number.isFinite(l.qtd) && l.qtd > 0)) return null;
    out.push({
      product_id: l.product_id,
      omie_codigo_produto: l.omie_codigo_produto,
      codigo: l.codigo,
      descricao: l.descricao ?? l.nome,
      unidade: l.unidade,
      quantidade: l.qtd,
      valor_unitario: l.preco,
      valor_total: l.qtd * l.preco,
    });
  }
  return out;
}

/** Detalhe compacto do ledger (o que sairia / saiu): render, total e linhas cotadas. */
export function detalheDaCotacao(cotacao: CotacaoProposta): Record<string, unknown> {
  return {
    total: cotacao.total,
    render: cotacao.render,
    linhas: cotacao.linhas.map((l) => ({
      sku: l.omie_codigo_produto, qtd: l.qtd, preco: l.preco, fonte: l.fonte, estoque: l.estoque, trava: l.motivoTrava,
    })),
    cross_sell: cotacao.crossSellOk.map((c) => c.omie_codigo_produto),
    cross_sell_removidos: cotacao.crossSellRemovidos,
  };
}

/**
 * Destino do envio: o MESMO telefone em toda parte (conversa, tier, POST, consentimento). A chave é
 * waChaveTelefone — a phone_key da tabela única de consentimento (nacional EXATA, formato inteiro validado,
 * DDD da Anatel) —, o E.164 é '+55' + chave e as variantes (com/sem o 9) servem à leitura larga do portão
 * SQL (opt-out, compartilhado). Estrangeiro, ramal ou ilegível ⇒ null (trava). Codex r5: '0055 …' e
 * '+55 99999-0001' (sem DDD) divergiam do helper da edge.
 */
export function telefoneDestino(phone: string | null | undefined): { e164: string; keys: string[] } | null {
  const chave = waChaveTelefone(phone);
  if (!chave || !/^\d{10,11}$/.test(chave)) return null;
  const keys = waCandidatosChave(chave);
  if (keys[0] !== chave) return null;
  return { e164: `+55${chave}`, keys };
}

/**
 * A tela monta a fila POR CARTEIRA (RLS da vendedora) e corta pela capacidade dela; o motor (service_role)
 * tem de repetir isso — um corte global roubaria a fila de ligação das vendedoras. Sem dono = fora
 * (nenhuma tela o mostraria, e o orçamento não teria `created_by`). Ordem determinística por farmer_id.
 */
export function agruparPorCarteira<T extends { farmer_id: string | null }>(cands: T[]): { grupos: Array<[string, T[]]>; semDono: number } {
  const m = new Map<string, T[]>();
  let semDono = 0;
  for (const c of cands) {
    if (!c.farmer_id) { semDono++; continue; }
    const g = m.get(c.farmer_id);
    if (g) g.push(c); else m.set(c.farmer_id, [c]);
  }
  return { grupos: [...m.entries()].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)), semDono };
}

/** Únicas chaves aceitas no comando: o cron manda `origem`, o staff `simular`, a sonda `probe`. */
const CHAVES_DO_COMANDO = new Set(["origem", "simular", "probe"]);

/**
 * Comando da execução. Só POST com objeto JSON e só as chaves conhecidas (`{simulacao:true}` — erro de
 * grafia — seria lote REAL; é recusado). `simular` ausente = execução normal, booleano = ele, outra
 * coisa = RECUSA (um "simular" ilegível nunca pode virar lote real). `origem`, se vier, é texto.
 */
export function lerComando(metodo: string, corpo: unknown): { ok: true; simular: boolean } | { ok: false; erro: string; status: number } {
  if (metodo !== "POST") return { ok: false, erro: "use POST", status: 405 };
  if (typeof corpo !== "object" || corpo === null || Array.isArray(corpo)) {
    return { ok: false, erro: "corpo precisa ser um objeto JSON", status: 400 };
  }
  const desconhecidas = Object.keys(corpo).filter((k) => !CHAVES_DO_COMANDO.has(k));
  if (desconhecidas.length > 0) {
    return { ok: false, erro: `chave desconhecida no comando: ${desconhecidas.join(",").slice(0, 80)}`, status: 400 };
  }
  const origem = (corpo as Record<string, unknown>).origem;
  if (origem !== undefined && typeof origem !== "string") return { ok: false, erro: "origem precisa ser texto", status: 400 };
  const sim = (corpo as Record<string, unknown>).simular;
  if (sim === undefined) return { ok: true, simular: false };
  if (typeof sim === "boolean") return { ok: true, simular: sim };
  return { ok: false, erro: "simular precisa ser booleano", status: 400 };
}

/**
 * A linha da agenda (city/uf CRUS de route_schedule, como a fila as recebe) que pôs este cliente na fila — a MESMA
 * comparação de filtrarCandidatosPorCidade. Vai para a vaga (rota_cidade/rota_uf) e a reserva final exige essa
 * cidade ainda ativa para a rota (Codex r6 P1-8). Sem casamento ⇒ null (a edge não envia).
 */
export function rotaDoCliente(
  cidadeDoCliente: string | null | undefined, cidades: readonly { city: string; uf: string }[],
): { city: string; uf: string } | null {
  const ck = normalizeCityKey(cidadeDoCliente);
  if (ck === null) return null;
  const pc = cidades.find((c) => cityKeyEquals(c, ck));
  return pc ? { city: pc.city, uf: pc.uf } : null;
}
