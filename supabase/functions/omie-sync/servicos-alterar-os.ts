// ServicosPrestados do AlterarOS (update_order, o "Salvar e sincronizar" do admin) — 2.2 · PR-B2, desconto da linha.
// Antes: serviço cadastrado ia SEM campo de desconto e avulso com `nValorDesconto: 0` fixo — a OS de R$ 30 − R$ 1 que o
// recibo confirmou voltava a R$ 30 no Omie no 1º save do admin (Codex r2 #6 / r4 #5 do PR-A2).
//
// Desconto do item (`orders.items[].desconto`, R$ da LINHA inteira — o contrato de `src/components/admin-order/total-os.ts`):
//   - chave AUSENTE = item do legado → 0 por construção, e o payload sai BYTE A BYTE como antes (cadastrado sem campo de
//     desconto; avulso com V/0);
//   - número finito > 0 → `cTpDesconto: "V"` + `nValorDesconto` no cadastrado E no avulso;
//   - presente e ilegível (null, string, NaN, negativo) ou maior que a linha → LANÇA: o update_order devolve
//     success:false SEM chamar o Omie (nunca manda 0 no lugar de um desconto que não sabe ler).
// O item vem do CORPO do admin (staff autenticado, que já manda o unitário e grava orders.items direto); o front recusa
// antes de gravar com a mesma régua — esta é a defesa da fronteira.
import { centavosDaLinhaExata } from "../_shared/centavos-exato.ts";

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

export function servicosDoAlterarOs(items: ItemAlterarOs[]): Record<string, unknown>[] {
  return items.map((item, i) => {
    const desconto = descontoDoItem(item, i);
    if (desconto > 0) {
      const linha = centavosDaLinhaExata(Number(item.quantity), Number(item.unitPrice ?? 0), desconto);
      if (!Number.isSafeInteger(linha)) {
        throw new Error(`${DESCONTO_ALTERAR_OS_RECUSADO}: item ${i + 1} com valor de linha ilegível`);
      }
      if (linha < 0) throw new Error(`${DESCONTO_ALTERAR_OS_RECUSADO}: item ${i + 1} com desconto maior que a linha`);
    }
    const baseService: Record<string, unknown> = {
      nQtde: item.quantity,
      nValUnit: item.unitPrice || 0,
    };

    if (item.omie_codigo_servico && item.omie_codigo_servico > 0) {
      baseService.nCodServico = item.omie_codigo_servico;
      if (desconto > 0) {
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
