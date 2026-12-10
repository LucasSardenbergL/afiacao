/**
 * Fila de cobrança com estado e dona (Frente B do plano Oben PME/PMR, PR2).
 * Fatos vêm das RPCs `cobranca_fila` / `cobranca_regua_hoje` (SECURITY DEFINER, gate staff, visibilidade
 * por dona/gestão); regra de tela aqui, pura e testável. Dinheiro ausente é `null`, nunca 0.
 */

export type EstadoCobranca = 'a_contatar' | 'contatado' | 'promessa' | 'pago_informado' | 'negociado' | 'disputa';
/** Estado derivado da fila: caso cancelado pela gestão e vencido ainda na view (não é `a_contatar`). */
export type EstadoFila = EstadoCobranca | 'cancelado_gestao';
export type FaixaCobranca = '<=45d' | '46-90d' | '>90d';
/** `saldo_caiu`, não "cumprida": sem baixa não se afirma recebimento (pode ser cancelamento/renegociação). */
export type SituacaoPromessa = 'aberta' | 'vencida' | 'saldo_caiu';
export type CanalContato = 'whatsapp' | 'telefone' | 'email' | 'presencial';

const ESTADOS: ReadonlyArray<EstadoCobranca> = ['a_contatar', 'contatado', 'promessa', 'pago_informado', 'negociado', 'disputa'];
export const ROTULO_ESTADO: Record<EstadoFila, string> = {
  a_contatar: 'A contatar', contatado: 'Contatado', promessa: 'Promessa', pago_informado: 'Pago (informado)',
  negociado: 'Negociado', disputa: 'Em disputa', cancelado_gestao: 'Cancelado (gestão)',
};
export const ROTULO_PROMESSA: Record<SituacaoPromessa, string> = { aberta: 'aberta', vencida: 'vencida', saldo_caiu: 'saldo caiu (sem baixa confirmada)' };
export const ROTULO_FAIXA: Record<FaixaCobranca, string> = { '<=45d': 'Até 45 dias', '46-90d': '46 a 90 dias', '>90d': 'Mais de 90 dias' };
const ORDEM_FAIXA: ReadonlyArray<FaixaCobranca> = ['<=45d', '46-90d', '>90d'];
export const CANAIS: ReadonlyArray<{ codigo: CanalContato; rotulo: string }> = [
  { codigo: 'whatsapp', rotulo: 'WhatsApp' }, { codigo: 'telefone', rotulo: 'Telefone' },
  { codigo: 'email', rotulo: 'E-mail' }, { codigo: 'presencial', rotulo: 'Presencial' },
];

export type FilaItem = {
  company: string; omieCodigoCliente: number; nomeCliente: string | null;
  saldoVencido: number | null; nVencidas: number | null; diasVencidoMax: number | null; faixa: FaixaCobranca | null;
  donaUserId: string | null; donaNome: string | null;
  casoId: string | null; estado: EstadoFila; proximoContatoEm: string | null; notaAtual: string | null; atualizadoEm: string | null;
  promessaId: string | null; promessaData: string | null; promessaValor: number | null; promessaSituacao: SituacaoPromessa | null;
  saldoInicialCoorte: number | null; nTitulosCoorte: number | null; saldoAtualCoorte: number | null; coorteCorteEm: string | null;
  ultimoContatoEm: string | null; nContatos: number; podeAgir: boolean; podeQuitar: boolean;
  /** Idade do vencido (PR B/C do programa "cobrança HighRadius"). `null` = a RPC ainda não devolve a coluna
   *  (migration não aplicada / build antigo) ⇒ a tela se comporta como antes; nunca vira 0. */
  diasVencidoMin: number | null; saldoVencidoAntigo: number | null; diasVencidoMaxAtivo: number | null;
  saldoVencidoRecente: number | null; dividaAntiga: boolean | null;
};

export type ReguaItem = {
  marco: 'D-2' | 'D+1' | 'D+7'; company: string; omieCodigoCliente: number; nomeCliente: string | null;
  omieCodigoLancamento: number; numeroDocumento: string | null; dataVencimento: string; saldo: number | null;
  telefone: string | null; donaUserId: string | null; casoId: string | null; estado: EstadoCobranca | null; podeAgir: boolean;
};

function num(x: unknown): number | null {
  if (typeof x === 'number') return Number.isFinite(x) ? x : null;
  if (typeof x === 'string' && x.trim() !== '') { const n = Number(x); return Number.isFinite(n) ? n : null; }
  return null;
}
const str = (x: unknown): string | null => (typeof x === 'string' && x !== '' ? x : null);
const ehEstado = (x: unknown): x is EstadoCobranca => typeof x === 'string' && (ESTADOS as readonly string[]).includes(x);
const ehEstadoFila = (x: unknown): x is EstadoFila => ehEstado(x) || x === 'cancelado_gestao';
const ehFaixa = (x: unknown): x is FaixaCobranca => x === '<=45d' || x === '46-90d' || x === '>90d';

/** Linha da RPC `cobranca_fila` → item de tela. Linha sem cliente é descartada (sem chave não há fila). */
export function normalizarFila(row: Record<string, unknown>): FilaItem | null {
  const codigo = num(row.omie_codigo_cliente);
  const company = str(row.company);
  if (codigo === null || !company) return null;
  const sit = row.promessa_situacao;
  return {
    company, omieCodigoCliente: codigo, nomeCliente: str(row.nome_cliente),
    saldoVencido: num(row.saldo_vencido), nVencidas: num(row.n_vencidas), diasVencidoMax: num(row.dias_vencido_max),
    faixa: ehFaixa(row.faixa) ? row.faixa : null,
    donaUserId: str(row.dona_user_id), donaNome: str(row.dona_nome),
    casoId: str(row.caso_id), estado: ehEstadoFila(row.estado) ? row.estado : 'a_contatar',
    proximoContatoEm: str(row.proximo_contato_em), notaAtual: str(row.nota_atual), atualizadoEm: str(row.atualizado_em),
    promessaId: str(row.promessa_id), promessaData: str(row.promessa_data), promessaValor: num(row.promessa_valor),
    promessaSituacao: sit === 'aberta' || sit === 'vencida' || sit === 'saldo_caiu' ? sit : null,
    saldoInicialCoorte: num(row.saldo_inicial_coorte), nTitulosCoorte: num(row.n_titulos_coorte),
    saldoAtualCoorte: num(row.saldo_atual_coorte), coorteCorteEm: str(row.coorte_corte_em),
    ultimoContatoEm: str(row.ultimo_contato_em), nContatos: num(row.n_contatos) ?? 0, podeAgir: row.pode_agir === true,
    podeQuitar: row.pode_quitar === true,
    diasVencidoMin: num(row.dias_vencido_min), saldoVencidoAntigo: num(row.saldo_vencido_antigo),
    diasVencidoMaxAtivo: num(row.dias_vencido_max_ativo), saldoVencidoRecente: num(row.saldo_vencido_recente),
    dividaAntiga: typeof row.divida_antiga === 'boolean' ? row.divida_antiga : null,
  };
}

export function normalizarRegua(row: Record<string, unknown>): ReguaItem | null {
  const codigo = num(row.omie_codigo_cliente);
  const lanc = num(row.omie_codigo_lancamento);
  const company = str(row.company);
  const marco = row.marco;
  const venc = str(row.data_vencimento);
  if (codigo === null || lanc === null || !company || !venc || (marco !== 'D-2' && marco !== 'D+1' && marco !== 'D+7')) return null;
  return {
    marco, company, omieCodigoCliente: codigo, nomeCliente: str(row.nome_cliente), omieCodigoLancamento: lanc,
    numeroDocumento: str(row.numero_documento), dataVencimento: venc, saldo: num(row.saldo), telefone: str(row.telefone),
    donaUserId: str(row.dona_user_id), casoId: str(row.caso_id), estado: ehEstado(row.estado) ? row.estado : null, podeAgir: row.pode_agir === true,
  };
}

/** Estados que a tela oferece a partir do atual. `promessa` só pela ação própria (data + valor); fechar é ação à parte. */
export function proximosEstados(atual: EstadoCobranca): EstadoCobranca[] {
  const todos: EstadoCobranca[] = ['a_contatar', 'contatado', 'pago_informado', 'negociado', 'disputa'];
  return todos.filter((e) => e !== atual);
}

/**
 * Janela do aviso "pode já ter pago" (PR C do programa "cobrança HighRadius"). A baixa de boleto é MANUAL no Omie
 * (integração Omie↔Itaú suspensa desde 30/06/2026) e atrasa: medido em 10/12/2026 sobre 1.985 títulos CR, o atraso
 * pagamento→baixa tem p50 0 · p90 7 · p95 16 dias (censurado à direita: o real é maior). 7 d = p90, sem virar
 * ruído (15 d pegaria a maior parte do vencido recente). A parcela vem da RPC (`saldo_vencido_recente`).
 */
export const JANELA_BAIXA_DIAS = 7;

/** R$ vencido há ≤ 7 d que pode já ter sido pago e ainda não baixado. Coluna ausente ou 0 ⇒ sem aviso (`null`). */
export function saldoPodeEstarPago(it: FilaItem): number | null {
  return it.saldoVencidoRecente != null && it.saldoVencidoRecente > 0 ? it.saldoVencidoRecente : null;
}

/** Régua: D+1 e D+7 caem na janela da baixa atrasada; D−2 ainda não venceu. */
export const reguaPodeEstarPago = (marco: ReguaItem['marco']): boolean => marco !== 'D-2';

/** Corte da dívida antiga (régua fiscal de perda); a regra vive na RPC (`divida_antiga`), aqui só o rótulo. */
export const CORTE_DIVIDA_ANTIGA_DIAS = 180;

const faixaPorDias = (d: number): FaixaCobranca => (d <= 45 ? '<=45d' : d <= 90 ? '46-90d' : '>90d');

/**
 * Faixa da FILA DO DIA: pelo vencido mais velho que ainda se cobra (≤ 180 d), não pelo título de 2019 do mesmo
 * cliente. Sem a coluna nova (RPC antiga) ou com tudo antigo, cai na `faixa` da RPC (comportamento anterior).
 */
export function faixaDoDia(it: FilaItem): FaixaCobranca | null {
  return it.diasVencidoMaxAtivo != null ? faixaPorDias(it.diasVencidoMaxAtivo) : it.faixa;
}

/** Saldo que ainda se cobra = vencido − parcela antiga. Antiga desconhecida ⇒ o vencido inteiro (como antes). */
export function saldoAtivo(it: FilaItem): number | null {
  if (it.saldoVencido === null) return null;
  return it.saldoVencidoAntigo == null ? it.saldoVencido : it.saldoVencido - it.saldoVencidoAntigo;
}

/** Ordem de ataque: faixa do dia (recentes primeiro; sem faixa por último), saldo ATIVO DESC, código — um cliente
 *  com R$ 20 mil de 2019 e R$ 300 de ontem não sobe pelo antigo (revisão Fable, eixo da ordenação). A leitura
 *  pagina por código (ordem estável do PostgREST), então a ordem de tela é refeita AQUI, nunca presumida da RPC. */
export function ordenarFila(itens: FilaItem[]): FilaItem[] {
  const pos = (f: FaixaCobranca | null) => (f === null ? ORDEM_FAIXA.length : ORDEM_FAIXA.indexOf(f));
  return [...itens].sort((a, b) => pos(faixaDoDia(a)) - pos(faixaDoDia(b)) || (saldoAtivo(b) ?? -1) - (saldoAtivo(a) ?? -1) || a.omieCodigoCliente - b.omieCodigoCliente);
}

/** Régua: D+7 antes de D+1 antes de D−2 (o mais atrasado primeiro), depois saldo DESC. */
export function ordenarRegua(itens: ReguaItem[]): ReguaItem[] {
  const pos: Record<ReguaItem['marco'], number> = { 'D+7': 0, 'D+1': 1, 'D-2': 2 };
  return [...itens].sort((a, b) => pos[a.marco] - pos[b.marco] || (b.saldo ?? -1) - (a.saldo ?? -1) || a.omieCodigoLancamento - b.omieCodigoLancamento);
}

export type GrupoFila = FaixaCobranca | 'sem_vencido' | 'divida_antiga';

/** Agrupa pela faixa do dia na ordem de ataque (recentes antes de envelhecer); a dívida antiga (todo o vencido
 *  > 180 d e ninguém trabalhando o caso — regra da RPC) vai para o FIM, à parte. Dentro, mantém a ordem recebida. */
export function agruparPorFaixa(itens: FilaItem[]): Array<{ faixa: GrupoFila; itens: FilaItem[]; saldo: number | null }> {
  const grupos = new Map<GrupoFila, FilaItem[]>();
  for (const it of itens) {
    const k: GrupoFila = it.dividaAntiga === true ? 'divida_antiga' : faixaDoDia(it) ?? 'sem_vencido';
    if (!grupos.has(k)) grupos.set(k, []);
    grupos.get(k)!.push(it);
  }
  const ordem: GrupoFila[] = [...ORDEM_FAIXA, 'sem_vencido', 'divida_antiga'];
  return ordem.filter((k) => grupos.has(k)).map((k) => {
    const lista = grupos.get(k)!;
    const comSaldo = lista.filter((i) => i.saldoVencido !== null);
    return { faixa: k, itens: lista, saldo: comSaldo.length === lista.length ? comSaldo.reduce((a, i) => a + (i.saldoVencido ?? 0), 0) : null };
  });
}

/**
 * Variação do saldo da coorte pelos MESMOS títulos congelados (rótulo honesto: NÃO é "recuperado" — cancelamento e
 * renegociação também baixam). Atual desconhecido (título sumiu da fonte) ⇒ `null`, nunca 0.
 */
export function variacaoCoorte(it: FilaItem): { inicial: number; atual: number; variacao: number } | null {
  if (it.saldoInicialCoorte === null || it.saldoAtualCoorte === null) return null;
  return { inicial: it.saldoInicialCoorte, atual: it.saldoAtualCoorte, variacao: it.saldoInicialCoorte - it.saldoAtualCoorte };
}

/**
 * Valor em R$ digitado: aceita `1234`, `1234,50`, `1.234,50` (pt-BR) e `1234.50` (ponto decimal). Rejeita grupos de
 * milhar inválidos (`1.2.3`, `1250.50` com vírgula ausente mas 2 casas após ponto é DECIMAL, não milhar) — nunca
 * multiplica por 100 em silêncio (achado Codex: `1250.50 → 125050`).
 */
export function parseValorBR(texto: string): number | null {
  const t = texto.trim();
  if (t === '') return null;
  let n: number;
  if (/^\d{1,3}(\.\d{3})*(,\d{1,2})?$/.test(t)) n = Number(t.replace(/\./g, '').replace(',', '.'));
  else if (/^\d+(,\d{1,2})?$/.test(t)) n = Number(t.replace(',', '.'));
  else if (/^\d+(\.\d{1,2})?$/.test(t)) n = Number(t);
  else return null;
  return Number.isFinite(n) && n > 0 ? n : null;
}

/**
 * Telefone BR para `wa.me`: só dígitos; 10–11 dígitos = DDD+número (prefixa 55); 12–13 começando por 55 = já com DDI.
 * Fora disso ⇒ `null` (sem botão) — texto não vazio não é destino válido (achado Codex: `(55) 99999-0010` virava DDI).
 */
export function telefoneWa(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const d = raw.replace(/\D/g, '');
  if (d.length === 10 || d.length === 11) return `55${d}`;
  if ((d.length === 12 || d.length === 13) && d.startsWith('55')) return d;
  return null;
}

export function urlWa(telefone: string, mensagem: string): string {
  return `https://wa.me/${telefone}?text=${encodeURIComponent(mensagem)}`;
}

/** Formatadores do módulo (não se importa `@/lib/reposicao`: fronteira entre módulos). */
export const brl = (v: number) => v.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' });
export const dataBr = (iso: string) => { const [a, m, d] = iso.slice(0, 10).split('-'); return `${d}/${m}/${a}`; };

/** Mensagem da régua para o WhatsApp (abre o app; o envio é do humano — nunca automático). */
export function mensagemRegua(it: ReguaItem, empresa: string): string {
  const nome = it.nomeCliente ? `, ${it.nomeCliente}` : '';
  const doc = it.numeroDocumento ? ` (NF ${it.numeroDocumento})` : '';
  const valor = it.saldo !== null ? ` de ${brl(it.saldo)}` : '';
  const venc = dataBr(it.dataVencimento);
  if (it.marco === 'D-2') return `Olá${nome}! Aqui é da ${empresa}. Passando para lembrar que o boleto${doc}${valor} vence em ${venc}. Qualquer dúvida, estamos à disposição.`;
  if (it.marco === 'D+1') return `Olá${nome}! Aqui é da ${empresa}. Não identificamos o pagamento do boleto${doc}${valor} com vencimento em ${venc}. Pode confirmar se já foi pago ou se precisa da 2ª via?`;
  return `Olá${nome}! Aqui é da ${empresa}. O boleto${doc}${valor} venceu em ${venc} e segue em aberto há 7 dias. Podemos combinar o pagamento? Se preferir, enviamos a 2ª via atualizada.`;
}
