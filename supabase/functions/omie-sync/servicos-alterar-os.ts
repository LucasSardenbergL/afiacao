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

function decimalCanonico(x: unknown): string | null {
  const n = typeof x === "number" ? x : typeof x === "string" && x.trim() !== "" ? Number(x) : Number.NaN;
  return Number.isFinite(n) ? String(n) : null;
}

/** Os descontos dos itens são os das linhas congeladas do recibo? (o espelho de `descontosConferemComRecibo` do admin) */
export function descontosConferemComRecibo(
  items: ItemAlterarOs[],
  linhas: Array<Pick<LinhaRecibo, "codigo" | "descricao" | "quantidade" | "desconto">>,
): boolean {
  if (!Array.isArray(linhas) || items.length !== linhas.length || items.length === 0) return false;
  const chave = (cod: string | null, desc: string | null, q: unknown, d: unknown): string | null => {
    const qn = decimalCanonico(q);
    const dn = decimalCanonico(d);
    if (qn === null || dn === null) return null;
    return [cod === null ? "-" : cod, cod === null ? (desc ?? "").trim() : "-", qn, dn].join("|");
  };
  const contagem = new Map<string, number>();
  for (const l of linhas) {
    const cod = l.codigo === null || String(l.codigo).trim() === "" ? null : String(l.codigo).trim();
    const k = chave(cod, l.descricao, l.quantidade, l.desconto);
    if (k === null) return false;
    contagem.set(k, (contagem.get(k) ?? 0) + 1);
  }
  for (const [i, item] of items.entries()) {
    let d: number;
    try {
      d = descontoDoItem(item, i);
    } catch {
      return false;
    }
    const cod = typeof item.omie_codigo_servico === "number" && item.omie_codigo_servico > 0 ? String(item.omie_codigo_servico) : null;
    const k = chave(cod, cod === null ? String(item.category ?? "") : null, item.quantity, d);
    if (k === null || !contagem.get(k)) return false;
    contagem.set(k, (contagem.get(k) ?? 0) - 1);
  }
  return true;
}

/** `linhasDoRecibo` = null → pedido SEM recibo (legado: desconto ignorado, payload de antes). */
export function servicosDoAlterarOs(
  items: ItemAlterarOs[],
  linhasDoRecibo: Array<Pick<LinhaRecibo, "codigo" | "descricao" | "quantidade" | "desconto">> | null,
): Record<string, unknown>[] {
  const deRecibo = linhasDoRecibo !== null;
  if (deRecibo && !descontosConferemComRecibo(items, linhasDoRecibo)) {
    throw new Error(`${DESCONTO_ALTERAR_OS_RECUSADO}: os descontos do pedido não conferem com o recibo`);
  }
  return items.map((item, i) => {
    const desconto = deRecibo ? descontoDoItem(item, i) : 0;
    if (desconto > 0) {
      const cabe = descontoCabeNaLinha(Number(item.quantity), Number(item.unitPrice ?? 0), desconto);
      if (cabe === null) throw new Error(`${DESCONTO_ALTERAR_OS_RECUSADO}: item ${i + 1} com valor de linha ilegível`);
      if (!cabe) throw new Error(`${DESCONTO_ALTERAR_OS_RECUSADO}: item ${i + 1} com desconto maior que a linha`);
    }
    const baseService: Record<string, unknown> = {
      nQtde: item.quantity,
      nValUnit: item.unitPrice || 0,
    };

    if (item.omie_codigo_servico && item.omie_codigo_servico > 0) {
      baseService.nCodServico = item.omie_codigo_servico;
      if (deRecibo) {
        baseService.cTpDesconto = "V";
        baseService.nValorDesconto = desconto;
      }
    } else {
      baseService.cCodServLC116 = "14.01";
      baseService.cCodServMun = "01015";
      baseService.cDescServ = item.category;
      baseService.cRetemISS = "N";
      baseService.cTribServ = "01";
      baseService.cTpDesconto = "V";
      baseService.nValorDesconto = desconto;
    }

    if (item.brandModel || item.notes) {
      baseService.cDadosAdicItem = item.brandModel
        ? `Marca/Modelo: ${item.brandModel}${item.notes ? ` | Obs: ${item.notes}` : ""}`
        : item.notes || "";
    }

    return baseService;
  });
}
