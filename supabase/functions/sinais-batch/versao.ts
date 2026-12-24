// Marcador de versão da edge `sinais-batch`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: para cada ligação dos últimos 14 dias com transcrição e sem sinais, chama
// `extrair-sinais-ligacao`, que gasta IA e grava em `farmer_calls`.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("sinais-batch");

/** v1.0: instrumentada no lote 11 do scanner (24/12/2026), junto da trava "humano só master". */
export const VERSAO = "v1.0-humano-so-master";

export const EFEITO = "analisa com IA as ligações recentes e grava os sinais em farmer_calls";
