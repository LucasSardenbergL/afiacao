// Marcador de versão da edge `whatsapp-disparo-rota` (Canal WhatsApp PR-6 — motor de disparo por rota).
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida. */
export const respostaSonda = criarRespostaSonda("whatsapp-disparo-rota");

// v1.1 (2026-12-13, PR-6 r6) — destino pela chave da tabela única de consentimento (waChaveTelefone: '0055 …'
// e '+55' sem DDD não divergem mais do helper da edge) e os novos motivos de agenda da reserva final
// (rota_fora_de_amanha/rota_inativa) param o lote.
// v1.2 (2026-12-14, PR-6 r7) — a cidade da agenda que pôs o cliente na fila vai na vaga (rota_cidade/rota_uf)
// antes do POST; sem ela a reserva final recusa (cidade desativada depois da fila não é mascarada por outra).
// v1.3 (2026-12-21, PR-6 follow-up Codex D4-r13 P2) — a virada do dia SP durante o lote PARA o lote
// (data_divergente): conferida a cada cliente e de novo antes de reservar; a recusa da reserva também encerra.
/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.4 (2026-12-22) — 429 virada_do_dia da send-template ⇒ pulado/virada_do_dia e o lote para (nunca incerto).
// v1.5 (2026-12-23, revisão do Fable) — data_divergente e prazo_divergente na reserva final param o lote na hora; reserva
// presa na virada do dia aparece no motivo do ledger (…:reserva_presa).
// v1.6 (2026-12-23, 2ª revisão do Fable) — 500 com `nada_reservado` da send-template ⇒ falhou (cliente liberado, lote para),
// não mais incerto (14 dias na cadência sem nada ter saído).
// v1.7 (2026-12-23) — falha provada (recusa do provedor, antes da reserva, leitura) não para mais o lote na 1ª: só na 3ª
// seguida; e quem falhou nesta rota vai para o fim da fila (um cliente com falha permanente adiava todos os outros).
// v1.8 (2026-12-24, revisão do Fable) — erro na reserva de um cliente não derruba a execução; falhas seguidas contadas por
// etapa; inbound não reconciliado e parada sem telefone param o lote; 400 repetido para; carteiras em rodízio no teto.
// v1.9 (2026-12-24, revisão do Fable sobre #4794/#4797) — falha geral ou de simulação não manda o cliente para o fim da fila;
// cidade que não grava na vaga para o lote.
// v1.10 (2026-12-24, revisão do Fable sobre a fila) — no envio real, quem não tem aceite de ofertas é pulado antes de cotar;
// na simulação vai para o fim, cotado. Pulados e adiados gravados em lote; o orçamento de tempo conta desde o início.
// v1.12 (2027-01-02) — a saudação usa o nome inteiro do cadastro, limpo (sem CNPJ/CPF/forma jurídica), não a 1ª palavra.
export const VERSAO = "v1.12-saudacao-nome-inteiro";

/** O que um disparo (não-sonda) faz — citado no erro de sonda ambígua. */
export const EFEITO =
  "esta edge monta a fila da rota de amanhã e, com a chave ligada, envia a proposta de recompra " +
  "(template TARIFADO do WhatsApp) aos clientes do piloto e grava orçamentos";
