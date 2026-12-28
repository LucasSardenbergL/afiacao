// Leitura dos títulos do MÊS que alimentam o `calcularDRE` (CR e CP, competência e caixa).
//
// Por que mora fora do `index.ts`: até aqui as quatro leituras eram um `select` ÚNICO, sem
// `.range()`. O PostgREST capa cada resposta em 1.000 linhas EM SILÊNCIO (CLAUDE.md → PostgREST),
// então um mês acima disso gravava em `fin_dre_snapshots` um DRE/CMV truncado com cara de dado
// real — e desde o #3168 o cron `fin-dre-recalculo-diario` executa esse cálculo TODO DIA. Pior mês
// medido em 2026-10-20 (psql-ro): 655 títulos (CR competência colacor, 2023-08) — margem de ~1,5×,
// não um limite de verdade. O `index.ts` importa `npm:@supabase/supabase-js`, e a suíte de edge
// roda com `--no-remote`; o módulo isolado é o que deixa o teste do 1.001º título dirigir a
// QUERY REAL desta leitura, e não uma cópia dela.
//
// Paginação: `fetchAllKeyset` canônico por `id` (PK uuid — única no recorte), NÃO `fetchAll` por
// offset. Challenge Codex desta entrega (reproduzido no teste "INSERT concorrente"): o EOF do
// helper é a página VAZIA, então até um mês de 655 títulos faz uma 2ª requisição — e um título
// inserido/re-datado pelo sync ENTRE as duas desloca o offset e devolve o último título DUAS
// vezes (competência nem passa por dedupe). O select único antigo não tinha esse risco; trocar
// truncamento por duplicata seria regressão. Keyset (`id > cursor`) não desloca: nenhuma linha
// repete nem some por posição. Não é snapshot transacional — um título que entra/sai do recorte
// durante a leitura pode ou não ser visto, como numa leitura única feita um instante antes/depois.
// A comparação de cursor do helper é de STRING em JS; para uuid em texto (hex minúsculo, hífens
// em posições fixas) ela coincide com a ordem do `uuid` no Postgres.
import { fetchAllKeyset } from "../_shared/paginate.ts";
import {
  exigirLeitura,
  FalhaLeituraCritica,
  type ErroPostgrest,
  type RespostaLeitura,
} from "../_shared/leitura-critica.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";

/**
 * Teto de títulos num ÚNICO mês/empresa/tabela. 20.000 ≈ 30× o pior mês medido (655).
 * Estourar NÃO trunca: lança. Um mês com 20 mil títulos é anomalia (import duplicado, filtro
 * quebrado) e o DRE dele não deve ser gravado — ausente ≠ zero, e muito menos "parcial".
 * Protege também contra laço que não converge (servidor devolvendo página cheia para sempre).
 */
export const TETO_TITULOS_MES = 20_000;

// Contrato estrutural mínimo, local de propósito: o `QueryPostgrest` de `_shared/paginate.ts`
// não tem `neq`/`or`, e alargar aquela interface obrigaria todo fake que a implementa a crescer.
export interface QueryTitulos<T> extends PromiseLike<{ data: T[] | null; error: ErroPostgrest | null }> {
  select(colunas: string): QueryTitulos<T>;
  eq(coluna: string, valor: unknown): QueryTitulos<T>;
  neq(coluna: string, valor: unknown): QueryTitulos<T>;
  in(coluna: string, valores: readonly unknown[]): QueryTitulos<T>;
  gte(coluna: string, valor: unknown): QueryTitulos<T>;
  lt(coluna: string, valor: unknown): QueryTitulos<T>;
  gt(coluna: string, valor: unknown): QueryTitulos<T>;
  or(filtro: string): QueryTitulos<T>;
  order(coluna: string, opts?: { ascending?: boolean }): QueryTitulos<T>;
  limit(n: number): QueryTitulos<T>;
}
export interface BancoTitulos {
  from<T>(tabela: string): QueryTitulos<T>;
}

/**
 * Estouro do teto. Subclasse de `FalhaLeituraCritica` por dois motivos: `fetchAllKeyset` re-envelopa
 * em `REJEITADA` qualquer outra rejeição do `build` (apagando o modo), e o domínio fechado de
 * códigos de `_shared/leitura-critica.ts` não tem `TETO_EXCEDIDO` — alargá-lo mudaria o
 * fingerprint de toda edge que importa o módulo (fan-out de deploy) por um caso desta só.
 * A MARCA é a classe; a mensagem continua em domínio fechado (fonte = constante + mês).
 */
export class TetoTitulosExcedido extends FalhaLeituraCritica {
  constructor(fonte: string) {
    super(fonte, null);
    this.name = "TetoTitulosExcedido";
    this.message = `Leitura de ${fonte} passou de ${TETO_TITULOS_MES} títulos no mês — anomalia; DRE não é gravado parcial.`;
  }
}

export type TabelaTitulos = "fin_contas_receber" | "fin_contas_pagar";
/** v1.18: o extrato sem título (Onda B) usa o MESMO keyset + teto dos títulos. */
type TabelaLeituraDRE = TabelaTitulos | "fin_movimentacoes" | "fin_dividas" | "fin_divida_parcelas";
type Linha = Record<string, unknown>;

/**
 * Keyset por `id` + teto. `filtrar` aplica os filtros de NEGÓCIO sobre a query; o cursor, a ordem,
 * o limite e o `id` no select são daqui — o call-site não tem como esquecer nenhum deles.
 * O `id` volta nas linhas (o keyset precisa lê-lo); quem consome ignora a coluna.
 */
export async function paginarComTeto(
  db: BancoTitulos,
  tabela: TabelaLeituraDRE,
  select: string,
  filtrar: (q: QueryTitulos<Linha>) => QueryTitulos<Linha>,
  label: string,
): Promise<Linha[]> {
  let lidas = 0;
  return await fetchAllKeyset<Linha, string>(
    (cursor, limite) => {
      // Checado ANTES de pedir a próxima página, sobre o que de fato VEIO até aqui.
      if (lidas >= TETO_TITULOS_MES) throw new TetoTitulosExcedido(label);
      let q = filtrar(db.from<Linha>(tabela).select(`${select}, id`));
      if (cursor !== null) q = q.gt("id", cursor);
      return q.order("id", { ascending: true }).limit(limite).then((r) => {
        if (Array.isArray(r.data)) lidas += r.data.length;
        return r;
      });
    },
    (l) => l.id as string,
    label,
  );
}

/** Cliente mínimo para as RPCs de mapa de baixas — o supabase-js real satisfaz. */
export interface ClienteRpcBaixas {
  rpc(fn: string, args: Record<string, unknown>): PromiseLike<RespostaLeitura<unknown>>;
}

const FONTE_BAIXAS = {
  CR: "fin_titulo_baixas_cr_mapa",
  CP: "fin_titulo_baixas_cp_mapa",
} as const;

const DATA_ISO = /^\d{4}-\d{2}-\d{2}$/;

/** 'YYYY-MM-DD' que existe no calendário — a regex sozinha aceita '2026-99-99'. */
function dataDeCalendario(s: string): boolean {
  if (!DATA_ISO.test(s)) return false;
  const [a, m, d] = s.split("-").map(Number);
  // `Date.UTC` rola o excedente (30/02 → 02/03; mês 99 → anos adiante): só é data de verdade se
  // os componentes voltam iguais.
  const t = new Date(Date.UTC(a, m - 1, d));
  return t.getUTCFullYear() === a && t.getUTCMonth() === m - 1 && t.getUTCDate() === d;
}

/**
 * Mapa `omie_codigo_lancamento → data_baixa_final` (v_titulo_baixas) da empresa INTEIRA, para o
 * DRE-caixa, numa ÚNICA chamada: RPC `fin_titulo_baixas_cr_mapa` (migration 20261019110100) ou
 * `fin_titulo_baixas_cp_mapa` (20261026220000) — o ramo da view, verbatim, com a empresa dentro
 * do CTE `mov`, igualdade com a view provada na postcondição de cada migration.
 *
 * Até aqui era keyset sobre a view em páginas de 1.000 (#3234, que trocou o OFFSET que PULAVA
 * baixa). Medido em prod (psql-ro, 2026-10-26): cada página reavaliava a view INTEIRA — o CTE
 * `mov` é materializado sobre fin_movimentacoes sem pushdown de company —, 512–619 ms por página
 * no EXPLAIN ANALYZE, 41 páginas na colacor (29 CR + 12 CP). O cron gravava o caixa da colacor
 * 47 s após o disparo. Uma chamada também é UMA leitura consistente: nenhum movimento do sync
 * entra entre páginas.
 *
 * Fail-closed (ausente ≠ zero), no contrato do `_shared/baixas-cr.ts` do fin-cashflow-engine:
 * erro/rejeição → FalhaLeituraCritica; fora do envelope {total, pares}, pares.length ≠ total ou par
 * fora de forma → MALFORMADA. O envelope existe porque o supabase-js converte HTTP 404 com corpo
 * `[]` em {data: [], error: null} — um mapa vazio FABRICADO contaria todo título no mês errado.
 * Não reusa aquele módulo de propósito: generalizá-lo mudaria o fingerprint do engine e do
 * valor-cockpit (2 deploys sem mudança de comportamento) por um caso só desta edge.
 */
export async function carregarBaixaMap(
  db: ClienteRpcBaixas,
  company: string,
  tipo: "CR" | "CP",
): Promise<Map<number, string>> {
  const fonte = FONTE_BAIXAS[tipo];
  let res: RespostaLeitura<unknown>;
  try {
    // Nome LITERAL em cada call-site, não `db.rpc(fonte, …)`: o pré-flight de RPCs do deploy
    // (`pendencias:pacote` → scripts/lib/edge-rpcs.ts) só enxerga literal e recusa a edge com
    // indireção — e é ele que confere que a RPC existe em prod antes de a edge subir.
    res = tipo === "CR"
      ? await db.rpc("fin_titulo_baixas_cr_mapa", { p_company: company })
      : await db.rpc("fin_titulo_baixas_cp_mapa", { p_company: company });
  } catch (e) {
    throw new FalhaLeituraCritica(fonte, {
      code: "REJEITADA",
      message: mensagemDeErro(e) ?? "rejeição sem mensagem utilizável",
    });
  }
  const dados = exigirLeitura(res, fonte) as { total?: unknown; pares?: unknown } | null;
  if (
    dados == null || typeof dados !== "object" || Array.isArray(dados) ||
    !Array.isArray(dados.pares) || typeof dados.total !== "number" ||
    dados.pares.length !== dados.total
  ) {
    throw new FalhaLeituraCritica(fonte, { code: "MALFORMADA" });
  }
  const map = new Map<number, string>();
  for (const par of dados.pares as unknown[]) {
    // bigint chega como número JSON: acima de 2^53 ele ARREDONDA e casaria o título vizinho.
    // Maior código em prod: 1,2e10 (psql-ro, 2026-10-20) — a guarda torna o limite visível.
    if (
      !Array.isArray(par) || par.length !== 2 ||
      typeof par[0] !== "number" || !Number.isSafeInteger(par[0]) ||
      typeof par[1] !== "string" || !dataDeCalendario(par[1]) ||
      // Código repetido: o keyset antigo já recusava (chave estritamente crescente); um Map
      // last-wins escolheria uma das baixas em silêncio (Codex, P3 desta entrega).
      map.has(par[0])
    ) {
      throw new FalhaLeituraCritica(fonte, { code: "MALFORMADA" });
    }
    map.set(par[0], par[1]);
  }
  return map;
}

/** Competência: títulos EMITIDOS no mês, exceto cancelados. */
export function buscarTitulosCompetencia(
  db: BancoTitulos,
  p: { tabela: TabelaTitulos; select: string; company: string; inicioMes: string; fimMes: string },
): Promise<Linha[]> {
  return paginarComTeto(
    db, p.tabela, p.select,
    (q) =>
      q.eq("company", p.company).neq("status_titulo", "CANCELADO")
        .gte("data_emissao", p.inicioMes).lt("data_emissao", p.fimMes),
    `${p.tabela} competência ${p.company} ${p.inicioMes}`,
  );
}

/**
 * Caixa: baixado no mês pela data de baixa do Omie, OU sem baixa e vencido no mês. O ramo
 * "baixa derivada no mês" (v_titulo_baixas) continua no call-site, via `fetchTitulosPorCodigos`.
 * `inicioMes`/`fimMes` saem de `validateAno`/`validateMes` no call-site — o `.or()` não recebe
 * input livre.
 */
export function buscarTitulosCaixa(
  db: BancoTitulos,
  p: {
    tabela: TabelaTitulos;
    select: string;
    company: string;
    statuses: readonly string[];
    colunaBaixa: "data_recebimento" | "data_pagamento";
    inicioMes: string;
    fimMes: string;
  },
): Promise<Linha[]> {
  const c = p.colunaBaixa;
  return paginarComTeto(
    db, p.tabela, p.select,
    (q) =>
      q.eq("company", p.company).in("status_titulo", p.statuses)
        .or(`and(${c}.gte.${p.inicioMes},${c}.lt.${p.fimMes}),and(${c}.is.null,data_vencimento.gte.${p.inicioMes},data_vencimento.lt.${p.fimMes})`),
    `${p.tabela} caixa ${p.company} ${p.inicioMes}`,
  );
}

/**
 * v1.18 (Onda B) — extrato SEM título do mês: natureza EXTP/EXTR, ótica CONTA_CORRENTE_*, valor > 0,
 * pela `data_movimento` (a única data do lançamento; vale para caixa e competência). TRAP/TRAR
 * (transferência entre contas) ficam fora pela natureza. Triagem em `extrato-dre.ts`.
 */
export function buscarExtratoSemTitulo(
  db: BancoTitulos,
  p: { company: string; inicioMes: string; fimMes: string },
): Promise<Linha[]> {
  return paginarComTeto(
    db, "fin_movimentacoes", "natureza, valor, data_movimento, categoria_codigo",
    (q) =>
      q.eq("company", p.company).in("natureza", ["EXTP", "EXTR"])
        .in("categoria_descricao", ["CONTA_CORRENTE_REC", "CONTA_CORRENTE_PAG"])
        .gt("valor", 0).gte("data_movimento", p.inicioMes).lt("data_movimento", p.fimMes),
    `fin_movimentacoes extrato ${p.company} ${p.inicioMes}`,
  );
}

/** Valores por requisição no `in` da leitura de dobra (URL do PostgREST). */
export const LOTE_VALORES_DOBRA = 150;

/**
 * Títulos do MESMO lado que podem ser o mesmo fato de um lançamento de extrato: mesma empresa,
 * não cancelados, `valor_documento` no conjunto e vencimento OU emissão na janela [de, ate).
 * Duas leituras (uma por coluna de data) em vez de `.or()`; título repetido entre elas é inócuo
 * (a pergunta é "existe algum"). Erro de leitura LANÇA: sem a prova da dobra, o lançamento não
 * pode entrar (dobraria) nem ser descartado em silêncio.
 */
export async function buscarTitulosParaDobra(
  db: BancoTitulos,
  p: { tabela: TabelaTitulos; company: string; valores: readonly string[]; de: string; ate: string },
): Promise<Linha[]> {
  const out: Linha[] = [];
  for (let i = 0; i < p.valores.length; i += LOTE_VALORES_DOBRA) {
    const lote = p.valores.slice(i, i + LOTE_VALORES_DOBRA);
    for (const col of ["data_vencimento", "data_emissao"] as const) {
      const linhas = await paginarComTeto(
        db, p.tabela, "valor_documento, data_vencimento, data_emissao",
        (q) =>
          q.eq("company", p.company).neq("status_titulo", "CANCELADO")
            .in("valor_documento", lote).gte(col, p.de).lt(col, p.ate),
        `${p.tabela} dobra-extrato ${p.company} ${p.de}`,
      );
      out.push(...linhas);
    }
  }
  return out;
}
