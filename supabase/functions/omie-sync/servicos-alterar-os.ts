// ServicosPrestados do AlterarOS (update_order, o "Salvar e sincronizar" do admin) — 2.2 · PR-B2, desconto da linha.
// Antes: serviço cadastrado ia SEM campo de desconto e avulso com `nValorDesconto: 0` fixo — a OS de R$ 30 − R$ 1 que o
// recibo confirmou voltava a R$ 30 no Omie no 1º save do admin (Codex r2 #6 / r4 #5 do PR-A2).
//
// FRONTEIRA (Codex r1 do B2, P0): o desconto só vale em OS DE RECIBO (`omie_ordens_servico.recibo_id`). Sem recibo,
// `orders.items` veio do CORPO do `sync_order` legado e o titular pode reescrever o próprio pedido — então o desconto é
// IGNORADO e o payload sai BYTE A BYTE como antes (cadastrado sem campo; avulso V/0). OS de recibo: o desconto de cada
// item tem de CONFERIR com as linhas congeladas (multiconjunto por serviço, quantidade e desconto — sem o unitário, que o
// admin pode reprecificar); o cadastrado leva sempre `V` + `nValorDesconto` (inclusive 0, para zerar); desconto acima do
// bruto (comparação EXATA, antes do arredondamento) ou ilegível → LANÇA, e o update_order devolve success:false SEM
// chamar o Omie.
import { descontoCabeNaLinha } from "../_shared/centavos-exato.ts";
import type { LinhaRecibo } from "../_shared/recibo-conta.ts";

export interface ItemAlterarOs {
  category: string;
  quantity: number;
  omie_codigo_servico?: number;
  brandModel?: string;
  notes?: string;
  unitPrice?: number;
  desconto?: unknown;
}

/** Marca ASCII da recusa (o update_order a devolve como erro; os testes casam por ela). */
export const DESCONTO_ALTERAR_OS_RECUSADO = "DESCONTO_ALTERAR_OS_RECUSADO";

function descontoDoItem(item: ItemAlterarOs, i: number): number {
  if (!Object.prototype.hasOwnProperty.call(item, "desconto")) return 0;
  const d = item.desconto;
  if (typeof d !== "number" || !Number.isFinite(d) || d < 0) {
    throw new Error(`${DESCONTO_ALTERAR_OS_RECUSADO}: item ${i + 1} com desconto ilegível (${JSON.stringify(d)})`);
  }
  return d;
}

type LinhaConf = Pick<LinhaRecibo, "codigo" | "descricao" | "quantidade" | "desconto">;

function decimalCanonico(x: unknown): string | null {
  const n = typeof x === "number" ? x : typeof x === "string" && x.trim() !== "" ? Number(x) : Number.NaN;
  return Number.isFinite(n) ? String(n) : null;
}

/** Chave de conferência do item: código (número > 0 ou texto não vazio, normalizado) ou, sem código, a descrição. */
function codigoDoItem(item: ItemAlterarOs): string | null {
  const c = item.omie_codigo_servico as unknown;
  if (typeof c === "number") return Number.isFinite(c) && c > 0 ? String(c) : null;
  if (typeof c === "string" && c.trim() !== "") return c.trim();
  return null;
}
function codigoDaLinha(l: LinhaConf): string | null {
  return l.codigo === null || l.codigo === undefined || String(l.codigo).trim() === "" ? null : String(l.codigo).trim();
}
function chaveConf(cod: string | null, desc: string | null, q: unknown, d: unknown): string | null {
  const qn = decimalCanonico(q);
  const dn = decimalCanonico(d);
  if (qn === null || dn === null) return null;
  return [cod === null ? "-" : cod, cod === null ? (desc ?? "").trim() : "-", qn, dn].join("|");
}

/** Pareia cada item a UMA linha congelada (multiconjunto por serviço, quantidade e desconto — sem o unitário, que o
 *  admin pode reprecificar), CONSUMINDO a linha. Devolve as linhas na ordem dos itens, ou null se não conferir.
 *  O envio usa a LINHA pareada (código, descrição, quantidade, desconto): o que conferiu é o que sai (Codex r2 #5). */
export function pareamentoComRecibo(items: ItemAlterarOs[], linhas: LinhaConf[]): LinhaConf[] | null {
  if (!Array.isArray(linhas) || !Array.isArray(items) || items.length !== linhas.length || items.length === 0) return null;
  const livres = new Map<string, LinhaConf[]>();
  for (const l of linhas) {
    const cod = codigoDaLinha(l);
    const k = chaveConf(cod, l.descricao, l.quantidade, l.desconto);
    if (k === null) return null;
    livres.set(k, [...(livres.get(k) ?? []), l]);
  }
  const out: LinhaConf[] = [];
  for (const [i, item] of items.entries()) {
    let d: number;
    try {
      d = descontoDoItem(item, i);
    } catch {
      return null;
    }
    const cod = codigoDoItem(item);
    const k = chaveConf(cod, cod === null ? String(item.category ?? "") : null, item.quantity, d);
    const fila = k === null ? undefined : livres.get(k);
    if (!fila || fila.length === 0) return null;
    out.push(fila.shift() as LinhaConf);
  }
  return out;
}

/** Os descontos dos itens são os das linhas congeladas do recibo? (o espelho de `descontosConferemComRecibo` do admin) */
export function descontosConferemComRecibo(items: ItemAlterarOs[], linhas: LinhaConf[]): boolean {
  return pareamentoComRecibo(items, linhas) !== null;
}

/** O recibo é DESTA OS? `recibo_id` do espelho é gravável pelo staff (policy FOR ALL): sem conferir conta, pedido e
 *  OS do Omie, o recibo de outra OS autorizaria o desconto dela (Codex r2 #4). Mesma identidade que a RPC confere. */
export function reciboPertenceAOs(
  rec: { account?: unknown; os_order_id?: unknown; erp_id?: unknown } | null | undefined,
  orderId: string,
  nCodOS: unknown,
): boolean {
  if (!rec) return false;
  return rec.account === "afiacao" && rec.os_order_id === orderId && rec.erp_id !== null && rec.erp_id !== undefined &&
    nCodOS !== null && nCodOS !== undefined && String(rec.erp_id) === String(nCodOS);
}

function servicoDeRecibo(item: ItemAlterarOs, l: LinhaConf, i: number): Record<string, unknown> {
  const recusa = (m: string) => new Error(`${DESCONTO_ALTERAR_OS_RECUSADO}: item ${i + 1} ${m}`);
  const u = item.unitPrice as unknown;
  // Preço de TODA linha de recibo é validado (não só a com desconto): desconhecido ou negativo não vira 0 no Omie.
  if (typeof u !== "number" || !Number.isFinite(u) || u < 0) throw recusa(`com preço desconhecido ou inválido (${JSON.stringify(u)})`);
  const q = Number(l.quantidade);
  const d = Number(l.desconto ?? 0);
  const cabe = descontoCabeNaLinha(q, u, d);
  if (cabe === null) throw recusa("com valor de linha ilegível");
  if (!cabe) throw recusa("com desconto maior que a linha");
  const s: Record<string, unknown> = { nQtde: q, nValUnit: u };
  const cod = codigoDaLinha(l);
  if (cod !== null) {
    const n = Number(cod);
    if (!Number.isInteger(n) || n <= 0) throw recusa(`com código de serviço inválido (${cod})`);
    s.nCodServico = n;
  } else {
    s.cCodServLC116 = "14.01";
    s.cCodServMun = "01015";
    s.cDescServ = (l.descricao ?? "").trim();
    s.cRetemISS = "N";
    s.cTribServ = "01";
  }
  s.cTpDesconto = "V";
  s.nValorDesconto = d;
  return s;
}

function dadosAdicionais(item: ItemAlterarOs, s: Record<string, unknown>): Record<string, unknown> {
  if (item.brandModel || item.notes) {
    s.cDadosAdicItem = item.brandModel
      ? `Marca/Modelo: ${item.brandModel}${item.notes ? ` | Obs: ${item.notes}` : ""}`
      : item.notes || "";
  }
  return s;
}

/** `linhasDoRecibo` = null → pedido SEM recibo (legado: desconto ignorado, payload de antes, byte a byte). */
export function servicosDoAlterarOs(items: ItemAlterarOs[], linhasDoRecibo: LinhaConf[] | null): Record<string, unknown>[] {
  if (linhasDoRecibo !== null) {
    const pares = pareamentoComRecibo(items, linhasDoRecibo);
    if (pares === null) throw new Error(`${DESCONTO_ALTERAR_OS_RECUSADO}: os descontos do pedido não conferem com o recibo`);
    return items.map((item, i) => dadosAdicionais(item, servicoDeRecibo(item, pares[i], i)));
  }
  return items.map((item) => {
    const baseService: Record<string, unknown> = {
      nQtde: item.quantity,
      nValUnit: item.unitPrice || 0,
    };
    if (item.omie_codigo_servico && item.omie_codigo_servico > 0) {
      baseService.nCodServico = item.omie_codigo_servico;
    } else {
      baseService.cCodServLC116 = "14.01";
      baseService.cCodServMun = "01015";
      baseService.cDescServ = item.category;
      baseService.cRetemISS = "N";
      baseService.cTribServ = "01";
      baseService.cTpDesconto = "V";
      baseService.nValorDesconto = 0;
    }
    return dadosAdicionais(item, baseService);
  });
}
