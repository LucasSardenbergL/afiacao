// Filtros de Oportunidades na URL. As 4 abas do Mercado dividem a mesma URL: prefixo `op_`.
// O padrão é sempre '' (some da URL). `op_sem_economia` é o INVERSO do switch porque o padrão dele é
// ligado, e useUrlState não grava `false` — "desligado" voltaria a ligado no F5.
import { CENARIOS } from "./shared";
import type { Cenario, OrdemKey } from "./types";

export const FILTROS_PADRAO = { op_cenarios: "", op_fornecedor: "", op_ordem: "", op_sem_economia: false };

const NENHUM = "nenhum";
const ORDENS: readonly OrdemKey[] = ["net", "economia", "data_limite", "desconto", "sku"];

/** '' = todos; `nenhum` = todos desmarcados (que não é o mesmo que ausência de filtro). */
export function lerCenarios(raw: string): Set<Cenario> {
  if (raw === NENHUM) return new Set();
  const pedidos = raw.split("|");
  const validos = CENARIOS.map((c) => c.value).filter((c) => pedidos.includes(c));
  return new Set(validos.length > 0 ? validos : CENARIOS.map((c) => c.value));
}

export function gravarCenarios(s: ReadonlySet<Cenario>): string {
  if (s.size === 0) return NENHUM;
  if (s.size === CENARIOS.length) return "";
  return CENARIOS.map((c) => c.value).filter((c) => s.has(c)).join("|");
}

export function lerOrdem(raw: string): OrdemKey {
  return ORDENS.find((o) => o === raw) ?? "net";
}
