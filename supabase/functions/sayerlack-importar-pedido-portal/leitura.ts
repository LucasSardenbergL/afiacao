// Leitura de um pedido JÁ EXISTENTE no portal Sayerlack — funções PURAS (Deno scope; nada aqui roda no Browserless).
//
// Fontes (spike no Chrome do founder, 2026-10-14, pedido real 2140603):
//   Consulta Pedidos (/order-viewer) → linha da datatable: Estab · Pedido · Pedido Cliente · Cliente · Situação ·
//     Data Emissão · Data Entrega · Vlr Mercadoria · Vlr Total. Os CABEÇALHOS são campos de filtro (input com
//     placeholder), por isso o browser manda o texto do header como `innerText || placeholder`.
//     Vlr Total = total COBRADO (mercadoria + IPI): 4865,5600 + 316,26 = 5181,8200.
//   GET /order-creation/busca-itens-pedido/<nº> → {"success":true,"itens":[[...]]}, cada item um ARRAY posicional:
//     [0] seq · [1] sku portal · [3] UN · [4] cap. emb · [5] qtd fat (= cap × qtd UN) · [6] qtd UN (embalagens) ·
//     [8] preço UN de tabela · [11] % desconto ("14,9488") · [12] Preço Venda = TOTAL DA LINHA sem IPI · [13] descrição
//     (10 · DFA.4080LT · L · 18 · 288 · 16 · 357,5466 · 14,9488 · 4865,5584 · DILUENTE PU 4080A LT).
//
// A semântica posicional foi INFERIDA de uma amostra — então ela é PROVADA a cada leitura, não presumida
// (precisão > recall): qtd fat = cap × qtd UN; Preço Venda = Preço UN × qtd UN × (1 − desc); Σ Preço Venda = Vlr
// Mercadoria da consulta. Qualquer elo falhando ⇒ recusa com motivo, nada é importado. Se o portal reordenar colunas,
// a prova quebra em vez de importar número errado.

export interface LinhaConsultaRaw {
  [coluna: string]: string;
}

export interface CabecalhoPedidoPortal {
  protocolo: string;
  cliente: string;
  situacao: string;
  data_entrega: string; // ISO yyyy-mm-dd
  valor_mercadoria: number;
  valor_total: number;
}

export interface ItemPortalLido {
  seq: number;
  sku_portal: string;
  descricao: string;
  qtde_portal: number; // embalagens (Qtd UN)
  valor_mercadoria: number; // Preço Venda = total da linha sem IPI
}

export type MotivoLeitura =
  | "nao_encontrado"
  | "consulta_ambigua"
  | "consulta_incompleta"
  | "pedido_cancelado"
  | "situacao_ilegivel"
  | "itens_ausentes"
  | "item_malformado"
  | "item_incoerente"
  | "mercadoria_diverge_da_consulta";

export type ResultadoLeitura =
  | { ok: true; cabecalho: CabecalhoPedidoPortal; itens: ItemPortalLido[] }
  | { ok: false; motivo: MotivoLeitura; detalhe: string };

/** "4.865,5600" / "4865,56" / "4865.5584" → número. null quando não há número limpo. */
export function numeroBR(v: unknown): number | null {
  if (typeof v === "number") return Number.isFinite(v) ? v : null;
  if (typeof v !== "string") return null;
  const s = v.trim();
  if (!/^-?[\d.,]+$/.test(s)) return null;
  const n = Number(s.includes(",") ? s.replace(/\./g, "").replace(",", ".") : s);
  return Number.isFinite(n) ? n : null;
}

/** "26/10/2026" → "2026-10-26"; qualquer outra forma → null. */
export function dataBRparaISO(s: unknown): string | null {
  if (typeof s !== "string") return null;
  const m = s.trim().match(/^(\d{2})\/(\d{2})\/(\d{4})$/);
  if (!m) return null;
  const [, d, mo, a] = m;
  // Data de CALENDÁRIO (não "hoje"): 31/02 rola para março no Date.UTC — os componentes de volta provam que existe.
  const dt = new Date(Date.UTC(Number(a), Number(mo) - 1, Number(d)));
  if (dt.getUTCFullYear() !== Number(a) || dt.getUTCMonth() !== Number(mo) - 1 || dt.getUTCDate() !== Number(d)) return null;
  return `${a}-${mo}-${d}`;
}

const norm = (s: string) => s.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/\s+/g, " ").trim();

/** Acha a coluna pelo nome do header (sem acento/caixa); "Vlr Mercadori" truncado no placeholder também casa. */
function coluna(linha: LinhaConsultaRaw, ...prefixos: string[]): string | null {
  for (const [k, v] of Object.entries(linha)) {
    const nk = norm(k);
    if (prefixos.some((p) => nk.startsWith(norm(p)))) return v;
  }
  return null;
}

/**
 * A linha da consulta que É o pedido. Filtramos por nº início = fim = protocolo, mas a prova é a coluna Pedido:
 * exatamente UMA linha com aquele número (proposta e pedido com o mesmo nº = ambíguo, recusa).
 */
export function lerCabecalho(linhas: LinhaConsultaRaw[], protocolo: string): { ok: true; cab: CabecalhoPedidoPortal } | { ok: false; motivo: MotivoLeitura; detalhe: string } {
  // "Pedido" EXATO: o prefixo casaria também "Pedido Clien[te]", o nº que o cliente digitou (pode ser outro).
  const doPedido = linhas.filter((l) => Object.entries(l).some(([k, v]) => norm(k) === "pedido" && v.trim() === protocolo));
  if (doPedido.length === 0) {
    return { ok: false, motivo: "nao_encontrado", detalhe: `Pedido ${protocolo} não aparece na Consulta Pedidos da OBEN (${linhas.length} linha(s) lida(s)).` };
  }
  if (doPedido.length > 1) {
    return { ok: false, motivo: "consulta_ambigua", detalhe: `${doPedido.length} linhas com o nº ${protocolo} na consulta.` };
  }
  const l = doPedido[0];
  const cliente = (coluna(l, "Cliente") ?? "").trim();
  const situacao = (coluna(l, "Situa") ?? "").trim();
  const dataEntrega = dataBRparaISO(coluna(l, "Data Entrega"));
  const vlrMerc = numeroBR(coluna(l, "Vlr Merc"));
  const vlrTotal = numeroBR(coluna(l, "Vlr Total"));
  const faltando = [
    !cliente && "Cliente",
    !situacao && "Situação",
    !dataEntrega && "Data Entrega",
    !(vlrMerc != null && vlrMerc > 0) && "Vlr Mercadoria",
    !(vlrTotal != null && vlrTotal > 0) && "Vlr Total",
  ].filter(Boolean);
  if (faltando.length > 0) {
    return { ok: false, motivo: "consulta_incompleta", detalhe: `Consulta sem ${faltando.join(", ")} legível(is) para o pedido ${protocolo}.` };
  }
  if (!/oben/i.test(cliente)) {
    return { ok: false, motivo: "consulta_incompleta", detalhe: `O pedido ${protocolo} é do cliente "${cliente}", não da OBEN.` };
  }
  if (situacaoCancelada(situacao)) {
    return { ok: false, motivo: "pedido_cancelado", detalhe: `O pedido ${protocolo} está cancelado no portal ("${situacao}") — pedido cancelado não vira pedido de compra no Omie.` };
  }
  // Situação RECONHECIDA (revisão 2, B1): o portal mostra "<código> - <nome>" com código 1..7 (select real). Texto
  // sem código — vazio, "???", renomeado — não prova que o pedido segue valendo: nem o botão (que aceita qualquer
  // situação, decisão do founder) importa ou re-dispara com situação ilegível.
  if (!/^\s*[1-7]\s*-/.test(situacao)) {
    return { ok: false, motivo: "situacao_ilegivel", detalhe: `A situação do pedido ${protocolo} no portal ("${situacao.slice(0, 60)}") não tem código reconhecido (1 a 7) — não sei se ele segue valendo. Nada foi gravado.` };
  }
  return {
    ok: true,
    cab: { protocolo, cliente, situacao, data_entrega: dataEntrega as string, valor_mercadoria: vlrMerc as number, valor_total: vlrTotal as number },
  };
}

/**
 * Situação do pedido OBSERVADA na consulta (Onda 5A, 2026-11-08) — o que vai para o escritor único
 * `sayerlack_registrar_situacao_portal`. Independe do resto do cabeçalho estar legível (um cancelado nunca chega a
 * `lerCabecalho` ok), mas exige identidade: exatamente UMA linha com "Pedido" = protocolo, cliente OBEN e código
 * 1..7 no texto "<código> - <nome>". Qualquer outra coisa ⇒ null (nada a gravar — situação ilegível nunca substitui
 * a observação vigente).
 */
export function situacaoObservada(linhas: LinhaConsultaRaw[], protocolo: string): { protocolo: string; codigo: string; texto: string } | null {
  const doPedido = linhas.filter((l) => Object.entries(l).some(([k, v]) => norm(k) === "pedido" && v.trim() === protocolo));
  if (doPedido.length !== 1) return null;
  const l = doPedido[0];
  if (!/oben/i.test((coluna(l, "Cliente") ?? "").trim())) return null;
  const texto = (coluna(l, "Situa") ?? "").trim();
  const m = texto.match(/^([1-7])\s*-/);
  return m ? { protocolo, codigo: m[1], texto: texto.slice(0, 200) } : null;
}

/**
 * Situação "6 - Cancelado" (código 6 do select #situacao do portal): pedido cancelado no fornecedor não vira PO
 * (palavra do founder, 2026-10-16). Casa pelo código E pelo texto — o portal mostra "<código> - <nome>".
 */
export function situacaoCancelada(situacao: string): boolean {
  return /^\s*6\s*-/.test(situacao) || norm(situacao).includes("cancelad");
}

/**
 * "3 - Atendido Total" / "7 - Fatur Balcão": a Sayerlack já faturou o pedido inteiro (revisão 2, B2). Re-disparar o PO
 * de um pedido do app nessa situação arrisca o 2º PO por cima da NF já lançada — o botão recusa o RE-DISPARO (a
 * importação NOVA segue aceitando qualquer situação, decisão do founder).
 */
export function situacaoFaturada(situacao: string): boolean {
  return /^\s*[37]\s*-/.test(situacao);
}

/**
 * A varredura automática só importa situação em LISTA FECHADA de códigos — e a lista tem de valer sobre a RELEITURA
 * que precede a gravação, não só sobre a lista vista minutos antes (o pedido pode faturar no meio da rodada; Codex
 * 2026-10-16, P1). Sem código legível ⇒ não permitido.
 */
export function situacaoPermitida(situacao: string, codigos: readonly string[]): boolean {
  const m = situacao.match(/^\s*(\d+)\s*-/);
  return !!m && codigos.includes(m[1]);
}

/**
 * Tolerância da prova por linha. O portal NÃO calcula Preço UN × qtd UN × (1 − desc): ele TRUNCA o preço líquido da
 * UNIDADE DE FATURAMENTO (litro/kg, [7] × (1 − desc)) em 4 casas e multiplica pela qtd fat — pedido 2157659:
 * 18,4732 × 0,850512 = 15,71167… → 15,7116 × 432 = 6787,4112 (a fórmula direta dá 6787,4450). O truncamento custa
 * até 0,0001 por unidade faturada, então a folga cresce com a qtd fat; a fixa de 0,02 recusava linhas de ≥ 200 L.
 * A prova continua sendo de SEMÂNTICA POSICIONAL (o valor importado é o Preço Venda lido, nunca o recalculado).
 */
const TOL_LINHA_BASE = 0.02;
const TRUNCAMENTO_POR_UNIDADE_FAT = 0.0001;

export function lerItens(resposta: unknown): { ok: true; itens: ItemPortalLido[] } | { ok: false; motivo: MotivoLeitura; detalhe: string } {
  const itensRaw = resposta && typeof resposta === "object" ? (resposta as { itens?: unknown }).itens : undefined;
  const sucesso = resposta && typeof resposta === "object" ? (resposta as { success?: unknown }).success : undefined;
  if (sucesso !== true || !Array.isArray(itensRaw) || itensRaw.length === 0) {
    return { ok: false, motivo: "itens_ausentes", detalhe: "O portal não devolveu os itens do pedido (busca-itens-pedido vazio ou sem success)." };
  }
  const itens: ItemPortalLido[] = [];
  for (const raw of itensRaw) {
    if (!Array.isArray(raw) || raw.length < 14) {
      return { ok: false, motivo: "item_malformado", detalhe: `Item do portal fora do formato conhecido: ${JSON.stringify(raw).slice(0, 160)}` };
    }
    const seq = numeroBR(raw[0]);
    const sku = typeof raw[1] === "string" ? raw[1].trim().toUpperCase() : "";
    const cap = numeroBR(raw[4]);
    const qtdFat = numeroBR(raw[5]);
    const qtdUn = numeroBR(raw[6]);
    const precoUn = numeroBR(raw[8]);
    const desc = numeroBR(raw[11]);
    const precoVenda = numeroBR(raw[12]);
    const descricao = typeof raw[13] === "string" ? raw[13].trim() : "";
    if (seq == null || !sku || cap == null || qtdFat == null || qtdUn == null || precoUn == null || desc == null || precoVenda == null) {
      return { ok: false, motivo: "item_malformado", detalhe: `Item ${sku || "(sem SKU)"} com campo ilegível: ${JSON.stringify(raw).slice(0, 160)}` };
    }
    if (!(qtdUn > 0) || !Number.isInteger(qtdUn) || !(precoVenda > 0) || !(precoUn > 0) || desc < 0 || desc >= 100) {
      return { ok: false, motivo: "item_malformado", detalhe: `Item ${sku}: quantidade/preço/desconto fora da faixa (qtd ${qtdUn}, venda ${precoVenda}, desc ${desc}).` };
    }
    // Prova da semântica posicional, por linha.
    if (Math.abs(cap * qtdUn - qtdFat) > 1e-6 * Math.max(1, qtdFat)) {
      return { ok: false, motivo: "item_incoerente", detalhe: `Item ${sku}: qtd fat ${qtdFat} ≠ cap ${cap} × qtd UN ${qtdUn} — formato do portal mudou?` };
    }
    const esperado = precoUn * qtdUn * (1 - desc / 100);
    if (Math.abs(esperado - precoVenda) > TOL_LINHA_BASE + TRUNCAMENTO_POR_UNIDADE_FAT * qtdFat) {
      return { ok: false, motivo: "item_incoerente", detalhe: `Item ${sku}: Preço Venda ${precoVenda} ≠ ${precoUn} × ${qtdUn} × (1 − ${desc}%) = ${esperado.toFixed(4)}.` };
    }
    itens.push({ seq, sku_portal: sku, descricao, qtde_portal: qtdUn, valor_mercadoria: precoVenda });
  }
  return { ok: true, itens };
}

/** Consulta + itens ⇒ pedido lido, com a soma das linhas fechando com o Vlr Mercadoria da consulta. */
export function lerPedidoPortal(linhasConsulta: LinhaConsultaRaw[], respostaItens: unknown, protocolo: string): ResultadoLeitura {
  const cab = lerCabecalho(linhasConsulta, protocolo);
  if (!cab.ok) return cab;
  const it = lerItens(respostaItens);
  if (!it.ok) return it;
  const soma = it.itens.reduce((s, i) => s + i.valor_mercadoria, 0);
  // Vlr Mercadoria da consulta vem com 2 casas efetivas: meio centavo do total + meio por linha.
  const tol = 0.005 + 0.005 * it.itens.length;
  if (Math.abs(soma - cab.cab.valor_mercadoria) > tol) {
    return {
      ok: false,
      motivo: "mercadoria_diverge_da_consulta",
      detalhe: `Σ das linhas ${soma.toFixed(4)} ≠ Vlr Mercadoria da consulta ${cab.cab.valor_mercadoria.toFixed(4)} — algum item não foi lido.`,
    };
  }
  return { ok: true, cabecalho: cab.cab, itens: it.itens };
}

// ---- Mensagens da RPC de importação (SQLSTATE → texto para o operador). Desconhecida = erro genérico, nunca motivo fabricado.
const MENSAGEM_SQLSTATE: Readonly<Record<string, string>> = {
  IP001: "Dados do pedido inválidos para importar.",
  IP002: "Há item sem de-para no app (cadastre em Mapeamento de SKU e importe de novo).",
  IP003: "Quantidade do portal não vira quantidade inteira no Omie (confira o fator do de-para).",
  IP004: "O de-para aponta para um fornecedor que não é a Sayerlack.",
  IP005: "O mesmo SKU aparece duas vezes no pedido do portal.",
  IP006: "Já existe pedido de compra no Omie com este número do portal no contrato (lançado direto no Omie).",
  IP007: "A condição de pagamento do portal não tem correspondente único no cadastro de condições do Omie.",
  IP008: "Há pedido do próprio app sendo enviado ao portal agora; espere ele terminar (ou concilie) e importe de novo.",
  IP009: "O pedido gravado não bateu com a leitura do portal na conferência — nada foi gravado. Importe de novo.",
  IP010: "Outra leitura viu este pedido CANCELADO no portal depois desta — nada foi gravado. Confira no portal antes de importar de novo.",
  CP007: "O total com IPI calculado não bate com o Vlr Total do portal.",
  CP004: "Itens divergentes ao aplicar o custo.",
  CP002: "Este pedido já tem pedido de compra no Omie.",
  "42501": "Acesso negado.",
};

/** NCMs (8 dígitos) citados na mensagem do CP006 ("… (NCM: 32091020, 32110000) — nada gravado"). */
export function ncmsDoCp006(message: string | null | undefined): string[] {
  const m = /NCM:\s*([0-9,\s]+)/.exec(message ?? "");
  return m ? [...new Set(m[1].split(/[,\s]+/).filter((x) => /^\d{8}$/.test(x)))] : [];
}

export function mensagemErroImportacao(code: string | null | undefined, message: string | null | undefined): string {
  if (code === "CP006") {
    // Diz QUAL NCM e o PASSO (Fable C4) — "peça ao administrador" não destravava ninguém: o founder é o administrador.
    const ncms = ncmsDoCp006(message);
    const quais = ncms.length > 0 ? `O NCM ${ncms.join(", ")} não tem` : "Um item tem NCM sem";
    return `${quais} alíquota de IPI cadastrada no app, então não consigo provar o custo com IPI. Nada foi gravado. ` +
      "Passo: ler a alíquota numa NF de entrada desse produto e cadastrar em ipi_aliquota_ncm (runbook " +
      "docs/runbooks/sayerlack-pedido-portal-nao-entrou.md, seção CP006); depois importe de novo." +
      (message ? ` Detalhe: ${message}` : "");
  }
  const base = (code && MENSAGEM_SQLSTATE[code]) ?? "Falha ao gravar a importação.";
  return message ? `${base} Detalhe: ${message}` : base;
}

/**
 * Por que a condição de pagamento não veio (C16) — o que ESTA leitura observou, não causa confirmada (Codex C16, P2).
 * Nenhuma causa vira condição: todas recusam. `repetirResolve` = repetir provavelmente adianta.
 */
export type CausaCondicaoAusente =
  | "sem_retrato"
  | "fora_do_detalhe"
  | "campo_ausente"
  | "campo_sem_opcoes"
  | "sem_selecao"
  | "fora_do_prazo";

/**
 * Lê o retrato da tela (`diagnosticarCondicaoDom`, devolvido como `condicao_diag`) e diz POR QUE a condição não veio,
 * numa frase para o operador. Fail-closed: isto só explica a recusa — nunca devolve uma condição (C16, 2026-11-11:
 * 13 leituras recusaram com "tente de novo" sem dizer que tentar de novo não resolveria).
 */
export function explicarCondicaoAusente(diag: unknown): { causa: CausaCondicaoAusente; porque: string; repetirResolve: boolean } {
  const d = (diag && typeof diag === "object" && !Array.isArray(diag)) ? diag as Record<string, unknown> : null;
  if (!d || typeof d.erro === "string" || typeof d.caminho !== "string" || typeof d.select_presente !== "boolean") {
    return {
      causa: "sem_retrato",
      porque: "não consegui ler a condição de pagamento na tela de detalhe do portal, nem o retrato dessa tela.",
      repetirResolve: true,
    };
  }
  if (!d.caminho.includes("/order-creation-form-edit/")) {
    return {
      causa: "fora_do_detalhe",
      porque: `o portal abriu "${d.caminho || "?"}" em vez da tela de detalhe do pedido (sessão caiu ou o portal redirecionou).`,
      repetirResolve: true,
    };
  }
  if (!d.select_presente) {
    return {
      causa: "campo_ausente",
      porque: "a tela de detalhe abriu, mas nesta leitura não tinha o campo de condição de pagamento que o app lê (#condicoes_pagamento).",
      repetirResolve: false,
    };
  }
  if (d.select_n_opcoes === 0) {
    return {
      causa: "campo_sem_opcoes",
      porque: "o campo de condição de pagamento da tela de detalhe veio sem nenhuma opção nesta leitura.",
      repetirResolve: false,
    };
  }
  const sel = typeof d.select_selecionada === "string" ? d.select_selecionada.trim() : "";
  if (sel && !sel.toLowerCase().includes("selecione")) {
    return {
      causa: "fora_do_prazo",
      porque: `a condição ("${sel}") só apareceu na tela de detalhe depois do prazo de leitura.`,
      repetirResolve: true,
    };
  }
  return {
    causa: "sem_selecao",
    porque: sel
      ? `o campo de condição de pagamento está em "${sel}" na tela de detalhe, sem condição escolhida.`
      : "o campo de condição de pagamento está sem condição escolhida na tela de detalhe.",
    repetirResolve: true,
  };
}

/** Mensagem da recusa por condição ausente num pedido NOVO (nada gravado). */
export function mensagemCondicaoAusente(protocolo: string, diag: unknown): { causa: CausaCondicaoAusente; mensagem: string } {
  const e = explicarCondicaoAusente(diag);
  const proximo = e.repetirResolve
    ? "Tente de novo em alguns minutos."
    : "Tente de novo uma vez; se a recusa se repetir, tentar de novo não adianta — o leitor do app precisa de ajuste (o " +
      "retrato da tela ficou na evidência). Precisa do pedido de compra antes? Lance à mão no Omie com a condição que " +
      `aparece no portal e o nº ${protocolo} no campo contrato, só depois de conferir que não há PO nem importação em ` +
      'andamento — e não importe de novo até esse PO aparecer no app (runbook "Condição de pagamento ilegível").';
  return {
    causa: e.causa,
    mensagem: `Não importei o pedido ${protocolo}: ${e.porque} Nada foi gravado e nenhum pedido de compra foi criado — ` +
      `a condição de pagamento nunca é presumida. ${proximo}`,
  };
}
