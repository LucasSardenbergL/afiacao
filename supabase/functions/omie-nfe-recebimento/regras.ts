// Regras PURAS da efetivação de NF-e no Omie (Recebimento Fase 1 · PR 1.4 — efetivação única).
// Sem I/O e sem import remoto: o teste Deno (`regras_test.ts`, `--no-remote`) exercita cada ramo.
//
// Até o 1.4 estas funções eram um "espelho verbatim" de `src/lib/recebimento/efetivacao-helpers.ts`
// colado no `index.ts`, provado só pelo vitest da CÓPIA. A fonte da edge passa a ser esta, testada
// onde roda. O que mudou de regra (plano 2026-12-13 D2/D4/R0.8; Codex challenge do desenho, 2026-12-15):
//  - chave de acesso OBRIGATÓRIA na resposta do Omie, nas duas grafias (`cChaveNfe`/`cChaveNFe`);
//  - `cCancelada` decide antes de tudo, e "aberta" exige `cRecebido` e `cCancelada` = "N" explícitos;
//  - a unidade da NF (`itensCabec.cUnidadeNfe`) e a de estoque (`itensAjustes.cUnidade`) ficam
//    SEPARADAS — o `??` que as colapsava escondia a conversão 54 L → 3 UN;
//  - só item decidido pelo 1.1 (`conhecida`/`mesma_unidade`) vira quantidade no Omie: a ESPERADA,
//    com a contagem física igual a ela e o Omie concordando AGORA. Item legado (`conversao_status`
//    NULL) não escreve — só reconcilia (Codex P0.5: a regra antiga não tinha como provar a unidade);
//  - revalidação antes do `Concluir` e confirmação final sobre o CONJUNTO inteiro de itens;
//  - credencial explícita por armazém (OB, CC); código desconhecido não cai na Oben.
// Ausente ≠ 1: nenhum fator implícito, nenhum arredondamento (docs/agent/money-path.md).

export interface OmieClassificacao { sucesso: boolean; erro: string | null; omieStatus: string | null; }
export type EfetivacaoStatus = "efetivado" | "falha_efetivacao" | "efetivacao_parcial";
export interface PassoFlags { alterarOk: boolean; etapaOk: boolean; concluirOk: boolean; }
export interface ItemOmie {
  nSequencia: number | null;
  nIdProduto: number | null;
  nQtdeNFe: number | null;
  nQtdeRecebida: number | null;
  /** Unidade em que a NF foi emitida (`itensCabec.cUnidadeNfe`). */
  cUnidadeNfe: string | null;
  /** Unidade de ESTOQUE em que o Omie recebe (`itensAjustes.cUnidade`). */
  cUnidadeEstoque: string | null;
  /** "S"/"N"/null (ausente). */
  cIgnorarItem: string | null;
  cNaoGerarMovEstoque: string | null;
  /** Local de estoque que a conclusão movimenta (`itensAjustes.codigo_local_estoque`). Codex 1.5 P0.3. */
  codigoLocalEstoque: number | null;
}
export interface EstadoConsulta {
  cRecebido: string | null;
  cCancelada: string | null;
  cEtapa: string | null;
  nIdReceb: number | null;
  cChaveNfe: string | null;
  /** As duas grafias vieram com valores diferentes. */
  chaveConflitante: boolean;
  itensOmie: ItemOmie[];
}
/** Item do app, como lido de `nfe_recebimento_itens`. */
export interface ItemApp {
  id: string;
  sequencia: number;
  produto_omie_id: number | null;
  quantidade_nfe: number | null;
  quantidade_conferida: number | null;
  quantidade_esperada: number | null;
  status_item: string | null;
  unidade_estoque: string | null;
  /** Unidade da NF como o app importou — a premissa da conversão do 1.1 (Codex código P1.5). */
  unidade_nfe: string | null;
  /** Decisão do 1.1; NULL = item importado antes dele (legado). */
  conversao_status: string | null;
  /** Regra de `produto_conversao_fornecedor` que decidiu (`conhecida`); NULL nos demais. Codex 1.5 P1.10. */
  conversao_id: string | null;
  /** Evidência gravada pelo decisor; `.omie` é o que o importador passou a ele. */
  conversao_evidencia: unknown;
}
interface ItemEditar { itensIde: { nSequencia: number; cAcao: "EDITAR" }; itensAjustes: { nQtdeRecebida: number }; }
/** O que o app pede ao Omie por item — vai INTEIRO para o ledger na intenção do `AlterarRecebimento`. */
export interface ItemPretendido {
  nSequencia: number;
  nIdProduto: number;
  nQtdeRecebida: number;
  unidade_estoque: string;
  conversao_status: string;
  /** Premissa da conversão do 1.1 (Codex P1-F): a unidade e a quantidade da NF que a decisão usou. */
  unidade_nfe: string;
  quantidade_nfe: number;
  /** O local que o Omie mostrava quando o app decidiu (Codex 1.5 P0.3): mudou = recusa. */
  codigo_local_estoque: number;
}

// ── utilitários ──────────────────────────────────────────────────────────────────────────────
export function asRecord(v: unknown): Record<string, unknown> {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}
export function asNum(v: unknown): number | null {
  // Estrito (Codex código P1.5): `Number(true) === 1` e `Number([])===0` fabricariam quantidade.
  if (typeof v === "number") return Number.isFinite(v) ? v : null;
  if (typeof v !== "string" || !/^\s*-?\d+(\.\d+)?\s*$/.test(v)) return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}
export function asStr(v: unknown): string | null {
  if (v == null) return null;
  if (typeof v === "string") return v.trim() === "" ? null : v.trim();
  if (typeof v === "number" || typeof v === "boolean") return String(v);
  return null;
}
/** Etapa do Omie: só texto de dígitos ou inteiro (Codex 1.5-B P2.9 — `false` virava a etapa "false"). */
export function asEtapa(v: unknown): string | null {
  if (typeof v === "number") return Number.isInteger(v) && v >= 0 ? String(v) : null;
  if (typeof v === "string" && /^\s*\d+\s*$/.test(v)) return v.trim();
  return null;
}
function flag(v: unknown): string | null {
  return asStr(v)?.toUpperCase() ?? null;
}
function normUnidade(u: string | null): string {
  return (u ?? "").trim().toUpperCase();
}
/** Igualdade de quantidade já gravada (o Omie devolve o que recebeu): só ruído de ponto flutuante. */
const EPS_GRAVADO = 1e-9;

// ── credencial por armazém (sem default) ─────────────────────────────────────────────────────
export interface Credenciais { appKey: string; appSecret: string; }
/** Prefixo do secret por armazém. OB = Oben; CC = Colacor SC (afiação). Nada mais. */
const PREFIXO_POR_ARMAZEM: Readonly<Record<string, string>> = {
  OB: "OMIE_OBEN",
  CC: "OMIE_COLACOR_SC",
};
/**
 * Credencial do Omie para o armazém da NF. Código ausente, desconhecido ou secret vazio → `null`
 * (quem chama recusa). Antes, qualquer código que não fosse CC caía na Oben.
 */
export function credenciaisDoArmazem(codigo: string | null | undefined, env: (nome: string) => string | undefined): Credenciais | null {
  const prefixo = PREFIXO_POR_ARMAZEM[(codigo ?? "").trim().toUpperCase()];
  if (!prefixo) return null;
  const appKey = env(`${prefixo}_APP_KEY`) ?? "";
  const appSecret = env(`${prefixo}_APP_SECRET`) ?? "";
  return appKey && appSecret ? { appKey, appSecret } : null;
}

/**
 * Código de status PRESENTE (a chave existe) com tipo que não é texto nem número finito — inclusive `null`
 * explícito (Codex 1.5-B P1.6 5ª rodada). Ausência da chave não é malformação.
 */
function codigoMalformado(obj: Record<string, unknown>, chave: string): boolean {
  if (!Object.prototype.hasOwnProperty.call(obj, chave)) return false;
  const v = obj[chave];
  return !(typeof v === "string" || (typeof v === "number" && Number.isFinite(v)));
}

// ── resposta do Omie ─────────────────────────────────────────────────────────────────────────
/** Sucesso HTTP ≠ sucesso Omie: 200 com `faultstring`/`faultcode`/`codigo_status≠0` é falha. */
export function classificarRespostaOmie(r: { httpOk: boolean; status?: number; body: unknown }): OmieClassificacao {
  const obj = asRecord(r.body);
  const faultstring = typeof obj.faultstring === "string" ? obj.faultstring.trim() : "";
  const faultcode = asStr(obj.faultcode);
  // Tipo estrito também na LEITURA (Codex 1.5-B P1.5 4ª rodada): `[0]` virava "0" e `[]` virava "". Chave
  // PRESENTE com `null` também é malformada (Codex 1.5-B P1.6 5ª rodada): ausência é `!("k" in obj)`.
  if (codigoMalformado(obj, "codigo_status") || codigoMalformado(obj, "cCodStatus")) {
    return { sucesso: false, erro: "código de status malformado na resposta — leitura não confiável", omieStatus: null };
  }
  const codRaw = obj.codigo_status ?? obj.cCodStatus;
  const omieStatus = codRaw == null ? null : String(codRaw).trim();
  // Os dois campos presentes e diferentes: a leitura não autoriza nada (Codex 1.5-B P1.5).
  const st = (v: unknown) => (v == null ? null : String(v).trim());
  if (st(obj.codigo_status) != null && st(obj.cCodStatus) != null && st(obj.codigo_status) !== st(obj.cCodStatus)) {
    return { sucesso: false, erro: `codigo_status ${st(obj.codigo_status)} contradiz cCodStatus ${st(obj.cCodStatus)} — resposta não confiável`, omieStatus };
  }
  const desc =
    (typeof obj.descricao_status === "string" && obj.descricao_status.trim()) ||
    (typeof obj.cDescStatus === "string" && obj.cDescStatus.trim()) ||
    "";
  if (!r.httpOk) return { sucesso: false, erro: faultstring || `HTTP ${r.status ?? "???"}`, omieStatus };
  if (faultstring) return { sucesso: false, erro: faultstring, omieStatus };
  if (faultcode) return { sucesso: false, erro: `faultcode ${faultcode}`, omieStatus };
  if (omieStatus != null && omieStatus !== "" && omieStatus !== "0") {
    return { sucesso: false, erro: desc || `status ${omieStatus}`, omieStatus };
  }
  return { sucesso: true, erro: null, omieStatus };
}

/**
 * Desfecho de uma ESCRITA no Omie (Alterar, Etapa, Concluir) — Codex 1.5 P1.9. O contrato dos três
 * métodos é `{ nIdReceb, cCodStatus, cDescStatus }`. Sucesso exige `cCodStatus` "0" EXPLÍCITO **e** o
 * `nIdReceb` ecoado igual ao enviado: um 200 com `{}`, sem eco ou com o eco de outro recebimento não
 * prova efeito nem ausência dele — é INDETERMINADA (efeito possível; o Concluir nunca é reenviado).
 * Rejeição só com sinal explícito: `faultstring`/`faultcode`/status ≠ "0", ou resposta não-2xx que o
 * transporte (`_shared/omie-cliente.ts`) devolveu — ele já transforma em exceção indeterminada toda
 * resposta ambígua de escrita, e o que ele DEVOLVE é falha final ou rate-limit sem envio.
 * 2xx de corpo ilegível (o transporte devolve `error:true` com o status 2xx) é indeterminada.
 */
export type DesfechoEscrita =
  | { tipo: "sucesso"; omieStatus: string }
  | { tipo: "rejeitada"; erro: string; omieStatus: string | null }
  | { tipo: "indeterminada"; erro: string; omieStatus: string | null };
export function classificarRespostaEscrita(r: { httpOk: boolean; status?: number; body: unknown }, nIdRecebEnviado: number): DesfechoEscrita {
  const obj = asRecord(r.body);
  const faultstring = typeof obj.faultstring === "string" ? obj.faultstring.trim() : "";
  const faultcode = asStr(obj.faultcode);
  const texto = (v: unknown) => (typeof v === "string" || typeof v === "number" ? String(v).trim() : null);
  // O campo do CONTRATO é `cCodStatus` (Codex 1.5-B P1.5). `codigo_status` é de outros endpoints: só
  // vale como sinal de REJEIÇÃO; nunca autoriza sucesso, e contradizer o `cCodStatus` é indeterminada.
  const omieStatus = texto(obj.cCodStatus);
  const aliasStatus = texto(obj.codigo_status);
  const desc = asStr(obj.cDescStatus) ?? asStr(obj.descricao_status);
  // Código PRESENTE com tipo inválido (ex.: `[5]`, `null`) não é ausência (Codex 1.5-B P1.5 3ª rodada, P1.6
  // 5ª rodada): indeterminada.
  if (codigoMalformado(obj, "cCodStatus") || codigoMalformado(obj, "codigo_status")) {
    return { tipo: "indeterminada", erro: "código de status malformado na resposta — desfecho desconhecido", omieStatus: null };
  }
  // Contradição PREVALECE sobre faultstring e sobre o "benigno" (Codex 1.5-B P1.5 2ª rodada): com os dois
  // códigos discordando, nenhum sinal da resposta é confiável — nem o de rejeição.
  if (omieStatus != null && aliasStatus != null && aliasStatus !== omieStatus) {
    return { tipo: "indeterminada", erro: `cCodStatus ${omieStatus} contradiz codigo_status ${aliasStatus} — desfecho desconhecido`, omieStatus };
  }
  if (faultstring) return { tipo: "rejeitada", erro: faultstring, omieStatus };
  if (faultcode) return { tipo: "rejeitada", erro: `faultcode ${faultcode}`, omieStatus };
  if (!r.httpOk) {
    const st = r.status;
    if (st != null && st >= 200 && st < 300) {
      return { tipo: "indeterminada", erro: `HTTP ${st} com corpo ilegível — desfecho desconhecido`, omieStatus };
    }
    return { tipo: "rejeitada", erro: asStr(obj.message) ?? `HTTP ${st ?? "???"}`, omieStatus };
  }
  if (omieStatus != null && omieStatus !== "" && omieStatus !== "0") {
    return { tipo: "rejeitada", erro: desc ?? `status ${omieStatus}`, omieStatus };
  }
  if (omieStatus == null && aliasStatus != null && aliasStatus !== "" && aliasStatus !== "0") {
    return { tipo: "rejeitada", erro: desc ?? `status ${aliasStatus}`, omieStatus: aliasStatus };
  }
  if (omieStatus !== "0") return { tipo: "indeterminada", erro: "resposta sem cCodStatus — desfecho desconhecido", omieStatus: null };
  const eco = asNum(obj.nIdReceb);
  if (eco !== nIdRecebEnviado) {
    const erro = eco == null
      ? "cCodStatus 0 sem o nIdReceb ecoado — desfecho desconhecido"
      : `nIdReceb ecoado ${eco} ≠ enviado ${nIdRecebEnviado} — desfecho desconhecido`;
    return { tipo: "indeterminada", erro, omieStatus };
  }
  return { tipo: "sucesso", omieStatus };
}
/**
 * Tentativas por método no transporte: UMA para todo método desta edge (Codex 1.5-B P1.3/P1.7).
 * - Escrita: o núcleo (`_shared/omie-cliente.ts`) repete rate-limit/transitório, e uma 2ª tentativa que
 *   volta rejeitada (ex.: REDUNDANT) devolve resposta `final` que APAGA a ambiguidade do 1º envio — a NF
 *   virava falha "limpa" com o SET talvez aplicado. No Concluir, um "429" ambíguo repetido seria a 2ª entrada.
 * - Leitura: a trava anti-redundância do Omie é por método e conta; repetir 800 ms depois cai SEMPRE em
 *   REDUNDANT e ainda renova a trava contra a próxima consulta legítima.
 * O reenvio fica a cargo da coreografia (ledger + trégua), nunca do transporte.
 */
export function maxTentativasDoMetodo(_metodo: string): number {
  return 1;
}
/**
 * O app já PEDIU a conclusão desta NF? Espelho da regra do banco (Recebimento 1.5-C2b-i §5 — o banco é a
 * autoridade, pela tabela privada de decisão): PEDIDO ⇔ existe intenção de Concluir SEM a prova de não envio
 * pareada a ELA. A prova é o resultado de Concluir com `nao_enviado === true` e `detalhe.intencao_id === id`
 * da intenção — só o `postgres` (RPC `registrar_concluir_nao_enviado_nfe`) grava essas chaves, a guarda de
 * INSERT recusa para os outros papéis, então o espelho é fiel. Contagem solta (a v2.4 casava N intenções com
 * N "não enviado" quaisquer) não vale mais: uma prova de outra intenção não absolve esta.
 * Fail-closed: intenção sem `id`, resultado sem vínculo ou apontando para intenção ausente, ou QUALQUER
 * outro resultado de Concluir (sucesso, rejeição, indeterminado, autorizado sem resposta,
 * `nao_enviado_transporte`) é pedido. Ledger incompleto só pode PIORAR para "pedido".
 */
export function concluirFoiPedido(historico: { id?: unknown; operacao: string; fase: string | null; detalhe?: unknown }[]): boolean {
  const doConcluir = historico.filter((r) => r.operacao === "concluir_recebimento");
  if (doConcluir.length === 0) return false;
  return !concluirRetomavel(historico);
}
/**
 * Retomável ⇔ há ≥1 intenção de Concluir e TODA intenção tem a sua prova de não envio, e nenhum outro
 * resultado de Concluir existe (§5). É o único caso em que o app pode pedir a conclusão de novo, numa época
 * nova — e sem reenviar SET nenhum (RCB19 no banco).
 */
function concluirRetomavel(historico: { id?: unknown; operacao: string; fase: string | null; detalhe?: unknown }[]): boolean {
  const doConcluir = historico.filter((r) => r.operacao === "concluir_recebimento");
  const intencoes = doConcluir.filter((r) => r.fase === "intencao");
  if (intencoes.length === 0) return false;
  const ids = new Set<string>();
  for (const i of intencoes) {
    if (typeof i.id !== "string" || i.id === "") return false;
    ids.add(i.id);
  }
  const provadas = new Set<string>();
  for (const r of doConcluir) {
    if (r.fase === "intencao") continue;
    const d = asRecord(r.detalhe);
    const alvo = d.intencao_id;
    // Qualquer resultado que não seja a prova pareada a uma intenção conhecida = pedido.
    if (d.nao_enviado !== true || typeof alvo !== "string" || !ids.has(alvo)) return false;
    provadas.add(alvo);
  }
  return provadas.size === ids.size;
}
export function ehRedundante(erro: string | null | undefined): boolean {
  return /redundante|REDUNDANT/i.test(erro ?? "");
}

const BENIGNOS: Record<string, RegExp[]> = {
  alterar_etapa: [/j[áa]\s+est[áa]\s+(na|nesta|nessa)?\s*etapa/i, /mesma\s+etapa/i],
  concluir_recebimento: [/j[áa]\s+(foi\s+)?conclu/i, /j[áa]\s+(foi\s+)?efetiv/i],
};
/** "Já está na etapa"/"já concluído": o efeito pedido existe. A reconsulta continua sendo o juiz. */
export function erroBenigno(faultstring: string | null | undefined, operacao: string): boolean {
  const fs = (faultstring ?? "").trim();
  if (!fs) return false;
  const pats = BENIGNOS[operacao];
  return pats ? pats.some((re) => re.test(fs)) : false;
}

/**
 * Status depois de interromper a coreografia. `efeitoPossivel` = uma escrita saiu INDETERMINADA:
 * sem prova de ausência de efeito, não é `falha_efetivacao` (Codex P0.4).
 */
export function decidirStatusEfetivacao(f: PassoFlags, efeitoPossivel = false): Exclude<EfetivacaoStatus, "efetivado"> {
  // Interromper NUNCA produz `efetivado` (Codex 1.5 P1.6): três flags ligadas com o Omie ainda aberto
  // não são entrada confirmada — só a reconsulta/reconciliação com confronto integral promove.
  return f.alterarOk || f.etapaOk || f.concluirOk || efeitoPossivel ? "efetivacao_parcial" : "falha_efetivacao";
}
export function resumirErros(falhas: { operacao: string; erro: string }[], max = 500): string {
  const txt = falhas.map((f) => `${f.operacao}: ${f.erro}`).join(" | ");
  if (txt.length <= max) return txt;
  return txt.slice(0, Math.max(0, max - 1)) + "…";
}

// ── consulta ─────────────────────────────────────────────────────────────────────────────────
/** As duas grafias do local; conflitantes ou não numéricas = desconhecido (`null`, recusa a escrita). */
function lerLocal(aj: Record<string, unknown>): number | null {
  const a = asNum(aj.codigo_local_estoque);
  const b = asNum(aj.nCodLocalEstoque);
  if (a != null && b != null && a !== b) return null;
  return a ?? b;
}
function parseItemOmie(raw: unknown): ItemOmie {
  const it = asRecord(raw);
  const itc = asRecord(it.itensCabec);
  const aj = asRecord(it.itensAjustes);
  return {
    nSequencia: asNum(itc.nSequencia),
    nIdProduto: asNum(itc.nIdProduto),
    nQtdeNFe: asNum(itc.nQtdeNFe),
    nQtdeRecebida: asNum(aj.nQtdeRecebida),
    cUnidadeNfe: asStr(itc.cUnidadeNfe),
    cUnidadeEstoque: asStr(aj.cUnidade),
    cIgnorarItem: flag(itc.cIgnorarItem),
    cNaoGerarMovEstoque: flag(aj.cNaoGerarMovEstoque),
    codigoLocalEstoque: lerLocal(aj),
  };
}
export function extrairEstadoConsulta(body: unknown): EstadoConsulta {
  const obj = asRecord(body);
  const cabec = asRecord(obj.cabec);
  const infoCadastro = asRecord(obj.infoCadastro);
  const itensRaw = Array.isArray(obj.itensRecebimento) ? obj.itensRecebimento : [];
  const chaveA = asStr(cabec.cChaveNfe);
  const chaveB = asStr(cabec.cChaveNFe);
  return {
    cRecebido: flag(infoCadastro.cRecebido),
    cCancelada: flag(infoCadastro.cCancelada),
    cEtapa: asEtapa(cabec.cEtapa),
    nIdReceb: asNum(cabec.nIdReceb),
    cChaveNfe: chaveA ?? chaveB,
    chaveConflitante: chaveA != null && chaveB != null && chaveA !== chaveB,
    itensOmie: itensRaw.map(parseItemOmie),
  };
}

/** Chave de acesso de NF-e: 44 dígitos. */
function chaveValida(chave: string | null | undefined): chave is string {
  return typeof chave === "string" && /^\d{44}$/.test(chave);
}

/**
 * Identidade: o recebimento consultado é o desta NF. A chave é OBRIGATÓRIA dos dois lados — antes,
 * uma resposta sem `cChaveNfe` passava, e o único elo restante era o `nIdReceb` guardado no app.
 */
export function validarIdentidade(estado: EstadoConsulta, esperado: { nIdReceb: number; chaveAcesso: string | null }): { ok: boolean; erro: string | null } {
  if (!chaveValida(esperado.chaveAcesso)) return { ok: false, erro: "NF sem chave de acesso de 44 dígitos no app" };
  if (estado.nIdReceb == null) return { ok: false, erro: "consulta do Omie sem nIdReceb" };
  if (estado.nIdReceb !== esperado.nIdReceb) {
    return { ok: false, erro: `nIdReceb diverge (Omie ${estado.nIdReceb} ≠ app ${esperado.nIdReceb})` };
  }
  if (estado.chaveConflitante) return { ok: false, erro: "o Omie devolveu duas chaves diferentes" };
  if (estado.cChaveNfe == null) return { ok: false, erro: "consulta do Omie sem chave de acesso" };
  if (estado.cChaveNfe !== esperado.chaveAcesso) return { ok: false, erro: "chave de acesso diverge entre Omie e app" };
  return { ok: true, erro: null };
}

export type AcaoRecebimento = "cancelada" | "recebida" | "inconsistente" | "aberta" | "desconhecido";
/**
 * Estado do recebimento no Omie. Cancelada decide primeiro (NF cancelada não é entrada de estoque,
 * nem por reconciliação). "Aberta" exige evidência — `cRecebido` E `cCancelada` = "N" explícitos.
 */
export function decidirAcaoRecebimento(estado: EstadoConsulta): AcaoRecebimento {
  if (estado.cCancelada === "S") return "cancelada";
  // Recebida exige NÃO cancelada EXPLÍCITO (Codex P1-E): `cCancelada` ausente com `cRecebido=S` é desconhecido.
  if (estado.cRecebido === "S" && estado.cCancelada === "N") return "recebida";
  // Recebida com cancelamento incerto: NÃO é "etapa 80 sem recebido" (orientação errada) — é desconhecido.
  if (estado.cRecebido === "S") return "desconhecido";
  if ((estado.cEtapa ?? "") === "80") return "inconsistente";
  if (estado.cRecebido === "N" && estado.cCancelada === "N") return "aberta";
  return "desconhecido";
}

// ── gates ────────────────────────────────────────────────────────────────────────────────────
/**
 * Status que podem escrever. Retomada: `falha_efetivacao`/`efetivacao_parcial` voltam a escrever
 * (antes o gate exigia `conferido` e a NF parcial ficava presa — D4). Os itens continuam tendo de
 * estar conferidos; NF nunca conferida que caiu em falha por bug antigo é barrada nos itens.
 */
const STATUS_QUE_ESCREVEM: readonly string[] = ["conferido", "falha_efetivacao", "efetivacao_parcial"];
/**
 * Gate de STATUS. Até o 1.5 este gate também recusava qualquer NF com lote escaneado no app — e essa
 * trava era a única coisa entre a UI e uma escrita no Omie. No 1.5 o lote escaneado é dado do APP
 * (não vai ao Omie antes da Fase 5) e quem decide é a POLÍTICA do produto (`avaliarLoteDoProduto`).
 */
export function validarGatesEscrita(input: { statusApp: string }): { ok: boolean; erro: string | null } {
  if (!STATUS_QUE_ESCREVEM.includes(input.statusApp)) {
    return { ok: false, erro: `status "${input.statusApp}" — confira a NF no app antes de efetivar` };
  }
  return { ok: true, erro: null };
}

// ── política de lote (Recebimento 1.5 — lote não bloqueante) ─────────────────────────────────
export type LoteProduto =
  | { ok: true; produtoLote: "N" }
  | { ok: false; marca: "controla_lote" | "flag_ilegivel" | "identidade" | "consulta"; erro: string };
/**
 * O produto pode ser recebido pelo app SEM lote? Só com `produto_lote = "N"` EXPLÍCITO, lido AGORA no
 * cadastro do Omie da MESMA conta da NF (`ConsultarProduto`). O cache `omie_products` não autoriza nada:
 * o caso perigoso é cache "N" × Omie "S" (Codex challenge 2026-12-14). "S" recusa até a Fase 5 levar
 * `lote_validade` ao `AlterarRecebimento`; ausente, outro valor ou outro produto = recusa (ausente ≠ "N").
 */
export function avaliarLoteDoProduto(body: unknown, nIdProduto: number): LoteProduto {
  const obj = asRecord(body);
  const codigo = asNum(obj.codigo_produto);
  if (codigo == null || codigo !== nIdProduto) {
    return { ok: false, marca: "identidade", erro: `produto ${nIdProduto}: o Omie devolveu outro cadastro (${codigo ?? "sem codigo_produto"})` };
  }
  const f = typeof obj.produto_lote === "string" ? obj.produto_lote.trim().toUpperCase() : null;
  if (f === "S") {
    return { ok: false, marca: "controla_lote", erro: `produto ${nIdProduto} controla lote no Omie — o envio de lote ao Omie ainda não existe (Fase 5): receba esta NF no Omie` };
  }
  if (f !== "N") return { ok: false, marca: "flag_ilegivel", erro: `produto ${nIdProduto}: controle de lote não informado pelo Omie (${f ?? "ausente"})` };
  return { ok: true, produtoLote: "N" };
}

/** Status do 1.1 que autorizam uma quantidade. Qualquer outro (ou esperada ausente) recusa. */
const CONVERSAO_AUTORIZA: ReadonlySet<string> = new Set(["conhecida", "mesma_unidade"]);
/**
 * Tolerância entre o pré-preenchimento do Omie e a esperada: o erro demonstrável do fator de 6 casas
 * do Omie (1e-6 × qtd da NF, a mesma do 1.1), com TETO — numa NF de 1.000.000 a regra sem teto
 * aceitaria uma unidade inteira de diferença (Codex P2.1).
 */
function toleranciaPrePreenchimento(qtdNfe: number): number {
  return Math.min(1e-6 * Math.abs(qtdNfe), 1e-3);
}

export type DecisaoItens =
  | { ok: true; itensEditar: ItemEditar[]; pretendidos: ItemPretendido[] }
  | { ok: false; erro: string };

/**
 * A quantidade de CADA item que vai ao `AlterarRecebimento` — regra única da efetivação. Qualquer
 * recusa barra a NF inteira, antes de qualquer escrita. Por item, TODAS:
 *  - decisão do 1.1 `conhecida`/`mesma_unidade` com esperada > 0 (legado = recusa: só reconcilia);
 *  - contagem física: `status_item='conferido'` E conferida EXATAMENTE = esperada (a tela marca
 *    conferido com `conferida >= esperada`; contado a mais é divergência, não recebimento);
 *  - o Omie, AGORA: item ativo (`cIgnorarItem`/`cNaoGerarMovEstoque` = "N" explícitos), mesmo
 *    produto, mesma quantidade da NF que o app importou, mesma unidade de estoque, e pré-preenchida a
 *    esperada (tolerância com teto). Ausente em qualquer campo = recusa.
 * O conjunto de itens ativos do Omie tem de ser EXATAMENTE o do app (sequência única e positiva).
 */
export function decidirItensParaEscrita(itensOmie: ItemOmie[], itensApp: ItemApp[]): DecisaoItens {
  const recusa = (erro: string): DecisaoItens => ({ ok: false, erro });
  if (itensApp.length === 0) return recusa("NF sem itens no app");
  if (itensApp.some((a) => a.conversao_status == null)) {
    return recusa("NF importada antes da conversão versionada (1.1) — sem quantidade decidida: só reconciliação");
  }
  const conjunto = conjuntoAtivo(itensOmie);
  if (!conjunto.ok) return recusa(conjunto.erro);
  const appSeqs = new Set(itensApp.map((a) => a.sequencia));
  if (appSeqs.size !== itensApp.length) return recusa("sequência repetida nos itens do app");
  if (appSeqs.size !== conjunto.porSeq.size || [...appSeqs].some((s) => !conjunto.porSeq.has(s))) {
    return recusa(`itens divergem (app ${[...appSeqs].sort((a, b) => a - b).join(",")} ≠ Omie ${[...conjunto.porSeq.keys()].sort((a, b) => a - b).join(",")})`);
  }

  const editar: ItemEditar[] = [];
  const pretendidos: ItemPretendido[] = [];
  for (const app of itensApp) {
    const seq = app.sequencia;
    const omie = conjunto.porSeq.get(seq) as ItemOmie;
    const status = app.conversao_status as string;
    if (!CONVERSAO_AUTORIZA.has(status)) return recusa(`item seq ${seq}: conversão "${status}" — sem quantidade segura para o Omie`);
    const esperada = app.quantidade_esperada;
    if (esperada == null || !Number.isFinite(esperada) || esperada <= 0) return recusa(`item seq ${seq}: quantidade esperada ausente`);
    if (app.status_item !== "conferido") return recusa(`item seq ${seq} não conferido (status ${app.status_item ?? "?"})`);
    if (app.quantidade_conferida !== esperada) {
      return recusa(`item seq ${seq}: conferido ${app.quantidade_conferida ?? "?"} ≠ esperado ${esperada} — trate como divergência`);
    }
    if (app.produto_omie_id == null) return recusa(`item seq ${seq} sem produto associado no app`);
    if (omie.nIdProduto == null || omie.nIdProduto !== app.produto_omie_id) {
      return recusa(`produto diverge na seq ${seq} (app ${app.produto_omie_id} ≠ Omie ${omie.nIdProduto})`);
    }
    if (omie.cNaoGerarMovEstoque !== "N") return recusa(`item seq ${seq}: movimento de estoque no Omie = ${omie.cNaoGerarMovEstoque ?? "?"} (exige "N")`);
    if (app.unidade_estoque == null) return recusa(`item seq ${seq}: unidade de estoque ausente no app`);
    // A conversão do 1.1 foi decidida PARA uma unidade de NF: se o Omie mostra outra, a premissa caiu.
    if (app.unidade_nfe == null) return recusa(`item seq ${seq}: unidade da NF ausente no app`);
    if (omie.cUnidadeNfe == null) return recusa(`item seq ${seq}: o Omie não informou a unidade da NF`);
    if (normUnidade(omie.cUnidadeNfe) !== normUnidade(app.unidade_nfe)) {
      return recusa(`item seq ${seq}: unidade da NF mudou (app ${app.unidade_nfe} ≠ Omie ${omie.cUnidadeNfe})`);
    }
    if (status === "mesma_unidade" && normUnidade(app.unidade_nfe) !== normUnidade(app.unidade_estoque)) {
      return recusa(`item seq ${seq}: "mesma_unidade" com NF em ${app.unidade_nfe} e estoque em ${app.unidade_estoque}`);
    }
    if (omie.cUnidadeEstoque == null) return recusa(`item seq ${seq}: o Omie não informou a unidade de estoque`);
    if (normUnidade(omie.cUnidadeEstoque) !== normUnidade(app.unidade_estoque)) {
      return recusa(`item seq ${seq}: unidade de estoque mudou (app ${app.unidade_estoque} ≠ Omie ${omie.cUnidadeEstoque})`);
    }
    if (omie.nQtdeNFe == null || app.quantidade_nfe == null || Math.abs(omie.nQtdeNFe - app.quantidade_nfe) > EPS_GRAVADO) {
      return recusa(`item seq ${seq}: quantidade da NF mudou (app ${app.quantidade_nfe ?? "?"} ≠ Omie ${omie.nQtdeNFe ?? "?"})`);
    }
    if (omie.nQtdeRecebida == null) return recusa(`item seq ${seq}: o Omie não informou a quantidade a receber`);
    if (omie.codigoLocalEstoque == null) return recusa(`item seq ${seq}: o Omie não informou o local de estoque (ou informou dois)`);
    // Sem conversão, nada de tolerância (Codex 1.5 P0.6): NF fracionada (1000,0008 UN) não vira 1000.
    if (status === "mesma_unidade") {
      // Igualdade ESTRITA e inteiros dos DOIS lados (Codex código 1.5 P2.3): o EPS deixava 3,0000000005 do Omie virar 3.
      if (
        !Number.isInteger(app.quantidade_nfe) || !Number.isInteger(omie.nQtdeNFe) || !Number.isInteger(omie.nQtdeRecebida) ||
        esperada !== app.quantidade_nfe || omie.nQtdeNFe !== app.quantidade_nfe || omie.nQtdeRecebida !== esperada
      ) {
        return recusa(`item seq ${seq}: "mesma_unidade" exige NF inteira e igual (NF ${app.quantidade_nfe}, esperada ${esperada}, Omie ${omie.nQtdeRecebida})`);
      }
    }
    if (Math.abs(omie.nQtdeRecebida - esperada) > toleranciaPrePreenchimento(omie.nQtdeNFe)) {
      return recusa(`item seq ${seq}: o Omie espera ${omie.nQtdeRecebida} ${omie.cUnidadeEstoque}, o app ${esperada}`);
    }
    editar.push({ itensIde: { nSequencia: seq, cAcao: "EDITAR" }, itensAjustes: { nQtdeRecebida: esperada } });
    pretendidos.push({
      nSequencia: seq, nIdProduto: app.produto_omie_id, nQtdeRecebida: esperada, unidade_estoque: app.unidade_estoque,
      conversao_status: status, unidade_nfe: app.unidade_nfe, quantidade_nfe: app.quantidade_nfe,
      codigo_local_estoque: omie.codigoLocalEstoque,
    });
  }
  editar.sort((a, b) => a.itensIde.nSequencia - b.itensIde.nSequencia);
  pretendidos.sort((a, b) => a.nSequencia - b.nSequencia);
  return { ok: true, itensEditar: editar, pretendidos };
}

/** Itens ativos do Omie por sequência; `cIgnorarItem` tem de ser "S" ou "N" explícito. */
function conjuntoAtivo(itensOmie: ItemOmie[]): { ok: true; porSeq: Map<number, ItemOmie> } | { ok: false; erro: string } {
  const porSeq = new Map<number, ItemOmie>();
  for (const o of itensOmie) {
    if (o.nSequencia == null || !Number.isInteger(o.nSequencia) || o.nSequencia <= 0) return { ok: false, erro: "item do Omie sem nSequencia válida" };
    if (o.cIgnorarItem !== "S" && o.cIgnorarItem !== "N") return { ok: false, erro: `item seq ${o.nSequencia}: cIgnorarItem ausente no Omie` };
    if (o.cIgnorarItem === "S") continue;
    if (porSeq.has(o.nSequencia)) return { ok: false, erro: `sequência ${o.nSequencia} repetida no Omie` };
    porSeq.set(o.nSequencia, o);
  }
  if (porSeq.size === 0) return { ok: false, erro: "o Omie não devolveu itens ativos" };
  return { ok: true, porSeq };
}

/**
 * Confronta o estado do Omie com o que o app pediu (os pretendidos). Usado em três lugares: antes do
 * `Concluir` (revalidação, `recebido: "N"`), na reconsulta final e ao reconciliar uma NF em que o
 * app já escreveu (`recebido: "S"`). Confere o CONJUNTO inteiro: item a mais movimentando estoque
 * também é divergência (Codex P1.5).
 */
export function confrontarComPretendidos(
  estado: EstadoConsulta,
  esperado: { nIdReceb: number; chaveAcesso: string; pretendidos: ItemPretendido[]; recebido: "S" | "N"; etapaExigida?: string },
): { confirmado: boolean; divergencias: string[] } {
  const div: string[] = [];
  const ident = validarIdentidade(estado, { nIdReceb: esperado.nIdReceb, chaveAcesso: esperado.chaveAcesso });
  if (!ident.ok) div.push(ident.erro ?? "identidade");
  if (estado.cCancelada !== "N") div.push(`cCancelada = ${estado.cCancelada ?? "?"} (exige "N")`);
  if (estado.cRecebido !== esperado.recebido) div.push(`cRecebido = ${estado.cRecebido ?? "?"} (exige "${esperado.recebido}")`);
  if (esperado.recebido === "N" && (estado.cEtapa ?? "") === "80") div.push("etapa 80 antes da conclusão");
  // Antes do Concluir a coreografia exige etapa 40 CONFIRMADA — ausente ou outra não basta (Codex código P1.6).
  if (esperado.recebido === "N" && esperado.etapaExigida != null && estado.cEtapa !== esperado.etapaExigida) {
    div.push(`etapa ${estado.cEtapa ?? "ausente"} ≠ ${esperado.etapaExigida} antes da conclusão`);
  }
  const conjunto = conjuntoAtivo(estado.itensOmie);
  if (!conjunto.ok) {
    div.push(conjunto.erro);
    return { confirmado: false, divergencias: div };
  }
  const pretSeqs = new Set(esperado.pretendidos.map((p) => p.nSequencia));
  for (const s of conjunto.porSeq.keys()) if (!pretSeqs.has(s)) div.push(`seq ${s}: item ativo no Omie fora do pedido do app`);
  for (const p of esperado.pretendidos) {
    const o = conjunto.porSeq.get(p.nSequencia);
    if (!o) { div.push(`seq ${p.nSequencia}: ausente ou ignorado no Omie`); continue; }
    if (o.nIdProduto !== p.nIdProduto) div.push(`seq ${p.nSequencia}: produto ${o.nIdProduto} ≠ ${p.nIdProduto}`);
    if (o.cNaoGerarMovEstoque !== "N") div.push(`seq ${p.nSequencia}: movimento de estoque = ${o.cNaoGerarMovEstoque ?? "?"}`);
    if (normUnidade(o.cUnidadeEstoque) !== normUnidade(p.unidade_estoque)) div.push(`seq ${p.nSequencia}: unidade ${o.cUnidadeEstoque ?? "?"} ≠ ${p.unidade_estoque}`);
    // A premissa da conversão (unidade e quantidade da NF) também tem de seguir valendo (Codex P1-F).
    if (o.cUnidadeNfe == null || normUnidade(o.cUnidadeNfe) !== normUnidade(p.unidade_nfe)) {
      div.push(`seq ${p.nSequencia}: unidade da NF ${o.cUnidadeNfe ?? "?"} ≠ ${p.unidade_nfe}`);
    }
    if (o.nQtdeNFe == null || Math.abs(o.nQtdeNFe - p.quantidade_nfe) > EPS_GRAVADO) {
      div.push(`seq ${p.nSequencia}: qtd da NF ${o.nQtdeNFe ?? "?"} ≠ ${p.quantidade_nfe}`);
    }
    if (o.codigoLocalEstoque == null || o.codigoLocalEstoque !== p.codigo_local_estoque) {
      div.push(`seq ${p.nSequencia}: local de estoque ${o.codigoLocalEstoque ?? "?"} ≠ ${p.codigo_local_estoque}`);
    }
    if (o.nQtdeRecebida == null || Math.abs(o.nQtdeRecebida - p.nQtdeRecebida) > EPS_GRAVADO) {
      div.push(`seq ${p.nSequencia}: qtd recebida ${o.nQtdeRecebida ?? "?"} ≠ ${p.nQtdeRecebida}`);
    }
  }
  return { confirmado: div.length === 0, divergencias: div };
}

/** Lê os pretendidos gravados na intenção do `AlterarRecebimento` (ledger). Ilegível → `null`. */
export function pretendidosDaIntencao(detalhe: unknown): ItemPretendido[] | null {
  const itens = asRecord(detalhe).itens;
  if (!Array.isArray(itens) || itens.length === 0) return null;
  const out: ItemPretendido[] = [];
  for (const raw of itens) {
    const r = asRecord(raw);
    const nSequencia = asNum(r.nSequencia);
    const nIdProduto = asNum(r.nIdProduto);
    const nQtdeRecebida = asNum(r.nQtdeRecebida);
    const unidade = asStr(r.unidade_estoque);
    const status = asStr(r.conversao_status);
    const unidadeNfe = asStr(r.unidade_nfe);
    const qtdNfe = asNum(r.quantidade_nfe);
    const local = asNum(r.codigo_local_estoque);
    if (nSequencia == null || nIdProduto == null || nQtdeRecebida == null || unidade == null || status == null) return null;
    // Sem a premissa da conversão a intenção é ilegível (Codex P1-F) — não há intenção antiga sem ela em prod.
    if (unidadeNfe == null || qtdNfe == null || local == null) return null;
    out.push({
      nSequencia, nIdProduto, nQtdeRecebida, unidade_estoque: unidade, conversao_status: status,
      unidade_nfe: unidadeNfe, quantidade_nfe: qtdNfe, codigo_local_estoque: local,
    });
  }
  return out.sort((a, b) => a.nSequencia - b.nSequencia);
}

/**
 * A identidade da operação gravada na intenção (conta, recebimento, chave) é a de AGORA? Antes, a
 * retomada comparava só os itens: mesmos itens noutra conta/recebimento reaproveitavam as flags e o
 * Concluir saía para outra NF (Codex 1.5 P0.4). Ilegível = não confere.
 */
export function mesmaIdentidadeDaIntencao(detalhe: unknown, atual: { conta: string; nIdReceb: number; chave: string }): boolean {
  const d = asRecord(detalhe);
  return asStr(d.conta) === atual.conta && asNum(d.nIdReceb) === atual.nIdReceb && asStr(d.chave) === atual.chave;
}

/**
 * Armazéns em que o app PODE escrever no Omie. DESLIGADA na v2.10: o piloto do OB (v2.9) foi interrompido.
 * Religar só depois de resolver a causa, por PR. Ligar outro armazém é PR próprio, com medição e piloto (CC não tem).
 * No piloto, `NFS_COM_ESCRITA` limita a escrita a NFs nominais. Sem ela, vale para TODA NF do armazém, e a tela de
 * conferência chama `efetivar` ao finalizar.
 * Desligar = voltar a `[]` e deployar de novo; não desfaz nada no Omie. Pré-requisitos e runbook:
 * docs/historico/recebimento-ligar-escrita-ob.md.
 * Reconciliação ("Já recebida no Omie?") e diagnóstico não escrevem e valem em todos os armazéns.
 */
export const ARMAZENS_COM_ESCRITA: readonly string[] = [];
export function escritaHabilitada(armazem: string | null | undefined, lista: readonly string[] = ARMAZENS_COM_ESCRITA): boolean {
  return lista.includes((armazem ?? "").trim().toUpperCase());
}

/**
 * Trava do PILOTO (Lucas, 2026-12-23): só estas NFs (`nfe_recebimentos.id`, único; o número se repete entre
 * fornecedores) podem ser escritas no Omie, e ainda assim só num armazém ligado. As demais seguem em `escrita_desligada`.
 * `[]` = nenhuma; `null` = sem trava, todas as NFs dos armazéns ligados. Ampliar é decisão do Lucas, por PR.
 * 423a35dc… = NF 000098588, Mirka, OB (chave final 9810).
 */
export const NFS_COM_ESCRITA: readonly string[] | null = ["423a35dc-2f80-4547-bd5c-ec8d1df08d8b"];
export function nfLiberadaParaEscrita(nfeId: string | null | undefined, lista: readonly string[] | null = NFS_COM_ESCRITA): boolean {
  return lista === null || (typeof nfeId === "string" && lista.includes(nfeId));
}

/**
 * Posse operacional da NF no Omie (Codex 1.5 P0.2/P0.8): reconsulta ANTES do 1º SET, quando a 1ª
 * consulta envelheceu além da trégua. Alguém pode ter editado ou concluído a NF no Omie enquanto o app
 * conferia o cadastro dos produtos. Tudo o que decidiu a escrita tem de seguir igual: identidade,
 * NF aberta, a MESMA etapa e os MESMOS itens pretendidos (quantidade, unidade, local). Vazio = confere.
 */
export function confrontarAntesDoSet(
  antes: EstadoConsulta, agora: EstadoConsulta, itensApp: ItemApp[], pretendidos: ItemPretendido[],
  esperado: { nIdReceb: number; chaveAcesso: string },
): string[] {
  const div: string[] = [];
  const ident = validarIdentidade(agora, esperado);
  if (!ident.ok) div.push(ident.erro ?? "identidade");
  const situacao = decidirAcaoRecebimento(agora);
  if (situacao !== "aberta") div.push(`a NF no Omie não está mais aberta (${situacao})`);
  // Etapa ilegível em qualquer das leituras não confere (Codex 1.5-B P2.9): duas ausências não são "a mesma".
  if (antes.cEtapa == null || agora.cEtapa == null) div.push(`etapa ilegível no Omie (${antes.cEtapa ?? "ausente"} → ${agora.cEtapa ?? "ausente"})`);
  else if (agora.cEtapa !== antes.cEtapa) div.push(`etapa mudou no Omie (${antes.cEtapa} → ${agora.cEtapa})`);
  const d = decidirItensParaEscrita(agora.itensOmie, itensApp);
  if (!d.ok) div.push(d.erro);
  else if (!mesmosPretendidos(d.pretendidos, pretendidos)) div.push("os itens da NF mudaram no Omie desde a 1ª consulta");
  return div;
}

/** O que o decisor canônico de conversão (`recebimento_resolver_conversao`, o do importador) diz HOJE. */
export interface DecisaoConversao {
  status: string | null;
  conversaoId: string | null;
  quantidadeEsperada: number | null;
  unidadeEstoque: string | null;
}
/** A evidência do Omie que o importador passou ao decisor (`conversao_evidencia.omie`). Ilegível → `null`. */
export function evidenciaDaConversao(conversaoEvidencia: unknown): Record<string, unknown> | null {
  const o = asRecord(conversaoEvidencia).omie;
  return o && typeof o === "object" && !Array.isArray(o) ? (o as Record<string, unknown>) : null;
}
/**
 * Regra de conversão revalidada antes de escrever (Codex 1.5 P1.10). O decisor, rodado de novo com a
 * MESMA evidência, tem de chegar à MESMA decisão que o item gravou: regra suspensa (vira
 * `desconhecida`), versão mais nova (outro `conversao_id`) ou fator diferente (outra esperada) recusam.
 * A tabela de regras é append-only: o mesmo id é o mesmo fator. `null` = confere.
 */
export function confrontarConversao(item: ItemApp, hoje: DecisaoConversao | null): string | null {
  const seq = `seq ${item.sequencia}`;
  if (!hoje) return `${seq}: o decisor de conversão não respondeu`;
  if (hoje.status !== item.conversao_status) {
    return `${seq}: a regra de conversão mudou (decidido ${item.conversao_status ?? "?"}, hoje ${hoje.status ?? "?"})`;
  }
  if ((hoje.conversaoId ?? null) !== (item.conversao_id ?? null)) {
    return `${seq}: outra versão da regra de conversão vale hoje (${item.conversao_id ?? "nenhuma"} → ${hoje.conversaoId ?? "nenhuma"})`;
  }
  if (hoje.quantidadeEsperada == null || item.quantidade_esperada == null || hoje.quantidadeEsperada !== item.quantidade_esperada) {
    return `${seq}: quantidade esperada mudou (${item.quantidade_esperada ?? "?"} → ${hoje.quantidadeEsperada ?? "?"})`;
  }
  if (!hoje.unidadeEstoque || normUnidade(hoje.unidadeEstoque) !== normUnidade(item.unidade_estoque)) {
    return `${seq}: unidade de estoque da regra mudou (${item.unidade_estoque ?? "?"} → ${hoje.unidadeEstoque ?? "?"})`;
  }
  return null;
}

/** A intenção persistida é a MESMA operação que a decidida agora? (retomada só reaproveita flags assim) */
export function mesmosPretendidos(a: ItemPretendido[], b: ItemPretendido[]): boolean {
  if (a.length !== b.length) return false;
  return a.every((x, i) =>
    x.nSequencia === b[i].nSequencia && x.nIdProduto === b[i].nIdProduto &&
    Math.abs(x.nQtdeRecebida - b[i].nQtdeRecebida) <= EPS_GRAVADO && normUnidade(x.unidade_estoque) === normUnidade(b[i].unidade_estoque) &&
    normUnidade(x.unidade_nfe) === normUnidade(b[i].unidade_nfe) && Math.abs(x.quantidade_nfe - b[i].quantidade_nfe) <= EPS_GRAVADO &&
    x.conversao_status === b[i].conversao_status && x.codigo_local_estoque === b[i].codigo_local_estoque
  );
}

/**
 * Corpo do pedido. ESCREVER exige `acao:"efetivar"` explícita (Codex: o front antigo usava o mesmo
 * corpo para "Efetivar" e "Já recebida no Omie?"); sem `acao`, a edge só consulta e reconcilia.
 */
export type Acao = "efetivar" | "reconciliar" | "aceitar_divergencia" | "encerrar_cancelada";
export function lerAcao(corpo: Record<string, unknown>): Acao | null {
  const acao = corpo.acao ?? "reconciliar";
  return acao === "efetivar" || acao === "reconciliar" || acao === "aceitar_divergencia" || acao === "encerrar_cancelada" ? acao : null;
}
