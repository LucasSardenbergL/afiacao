// Marcador de versão da edge `omie-sync-lotes` (K5 opção A — spec 2026-12-14-picking-k5-integridade-lote-design.md §4).
// Classificador da sonda (compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: lê o `ListarLotes` do Omie (só leitura, nenhuma escrita no ERP) e SUBSTITUI o snapshot de
// saldo por lote da empresa (`omie_lote_captura`/`omie_lote_produto`/`omie_lote_saldo`) pela função
// `omie_lote_snapshot_substituir`. Só troca quando a listagem fechou completa; listagem parcial não apaga nada.
//
// Sonda: `{"probe":true}` responde ANTES do createClient e de qualquer chamada ao Omie — nasce instrumentada.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("omie-sync-lotes");

// v1.0 (2026-12-14) — nasce: ListarLotes até a página 1010, Oben e Colacor, troca atômica do snapshot por RPC.
/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
export const VERSAO = "v1.0-snapshot-lotes";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge chama o ListarLotes do Omie nas duas contas e substitui o snapshot de saldo por lote " +
  "(omie_lote_saldo) que a view de integridade K5 e o F2 leem";
