// Marcador de versão da edge `whatsapp-inbound`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge: recebe o webhook da 360dialog e, com o `x-whatsapp-secret` certo, grava o
// payload bruto em `whatsapp_webhook_events`, cria/atualiza `whatsapp_conversations` — inclusive o
// `opt_in_status`, onde o STOP do cliente vira `opt_out` (LGPD) —, insere `whatsapp_messages` e
// avança o status de entrega em `whatsapp_messages`/`whatsapp_template_sends`.
//
// Entrou na 13ª leva (2026-09-26) pelo critério "não existe caminho de prova": quem chama é a
// 360dialog, não cron nem browser, então não há rastro em `net._http_response`; e o log próprio
// (`whatsapp_webhook_events`) é gravado por TODAS as versões, logo não discrimina bundle. Medido na
// entrada: a versão servida era INDETERMINADA entre v0 (#479/#513, aceitava o segredo por
// `?token=`), v1 (#1123, só header) e v2 (#1316, processa `statuses[]`) —
// docs/historico/whatsapp-inbound-sem-prova-edicao-de-tipo.md.
//
// ⚠️ SONDAR O BUNDLE PRÉ-SENSOR (a triagem de `docs/agent/deploy.md` §"O CUSTO da sonda, edge a
// edge", que decide `--caro`): BARATA porém AMBÍGUA. O gate do fluxo real é `x-whatsapp-secret`, que
// o SQL Editor não emite, então as três versões pré-sensor devolvem 401 ANTES de qualquer I/O —
// seguro de disparar antes ou depois do deploy. Mas 401 não distingue "bundle velho" de "credencial
// errada": cruze com `controle_credencial`, como manda o bloco gerado pelo `sonda:sql`.
//
// Fora da sonda por cron (`_shared/sonda-cron-alvos.ts`) de propósito: o ramo do relé exige um
// bloco `OPTIONS` com CORS, e esta edge é webhook servidor-a-servidor, sem preflight nenhum.
// Mudar o `OPTIONS` só para caber no relé não vale — a atestação vem de uma sonda por leva.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("whatsapp-inbound");

// v1.2 (2026-09-27) — o MESMO corpo da v1.1: desfaz de novo o `SupabaseClient<any>` que o bot do Lovable
// reaplicou (16:58Z). O bump só existe porque o `sonda:bump` compara com a base, que já tinha o commit do bot.
// v1.3 (2026-09-27) — só TIPO: os helpers recebem `SupabaseClient` em vez de `ReturnType<typeof
// createClient>` (schema `never` ⇒ o `deno check` do preview acusava as tabelas `whatsapp_*`, a isca
// dos 3 incidentes). JS emitido byte-idêntico ao da v1.2; o bump é o que o `sonda:bump` exige.
// v1.6 (2026-12-12, PR-6) — o consentimento sai da edge: cada mensagem vai a whatsapp_inbound_registrar
// (migration 20261213120000), que faz find-or-create da conversa, dedupe, transição ordenada por wa_timestamp
// (OFERTAS/VOLTAR exatos; PARAR sempre vale) e a mensagem numa transação. Mensagens processadas ANTES da
// resposta: falhou ⇒ 5xx e a 360dialog reentrega (a v1.5 respondia 200 antes e um PARAR podia se perder).
// Exige a migration aplicada ANTES do deploy (sem a RPC, toda mensagem dá 5xx — nada se perde, nada se registra).
// v1.7 (2026-12-13, PR-6 r6) — o consentimento é a TABELA ÚNICA (20261212090435): a RPC grava OFERTAS como
// aceite e PARAR como revogação com wa_message_id; a legenda de imagem/vídeo/documento vai em p_body (um
// 'PARAR' na legenda revoga). Mesma ordem de deploy: DEPOIS da migration.
/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.8 (2026-12-15, PR-6 r8) — webhook validado no TIPO ORIGINAL (Codex r7 P1-7): mensagem sem `id`, remetente
// que não é o número internacional inteiro ou `text.body` que não é string NÃO são confirmadas com 200 (422,
// depois de registrar as válidas). A RPC exige o remetente íntegro e serializa pela LINHA (par de variantes).
// v1.9 (2026-12-15, PR-6 r9) — timestamp no tipo original (segundos inteiros, intervalo plausível; inválido conta
// como mensagem inválida), erro de ESTRUTURA (entry/changes/messages que não são lista) conta, e JSON ilegível
// autenticado recebe 400 (era 200 `no-json`). Codex r8 P0-4/P1-4.
// v1.10 (2026-12-15, PR-6 r10) — paradas do lote primeiro e a 1ª falha interrompe o lote (503 antes de qualquer
// OFERTAS/VOLTAR do mesmo webhook); statuses lidos só depois das mensagens e elemento malformado ignorado. Codex r9.
// v1.11 (2026-12-15, PR-6 r11) — paradas em 2 fases (todas, independentes; falha ⇒ 503), ilegível ⇒ 422 antes de
// OFERTAS/VOLTAR, classificação de parada idêntica ao SQL (wa_is_stop_keyword). Codex r10.
// v1.12 (2026-12-15, PR-6 r12) — entry/change/value e o objeto da mídia com legenda têm de ser objetos de verdade;
// estrutura errada conta como inválida (422 antes de OFERTAS/VOLTAR). Codex r11 P0-2.
// v1.13 (2026-12-15, PR-6 r13) — type só [a-z_]+ e `text` só com type 'text'; envelope raiz tem de ser objeto. Codex r12 P0-1.
// v1.14 (2026-12-15, PR-6 r14) — campo de conteúdo de outro tipo (text/image/video/document) ⇒ inválida. Codex r13 P0-1.
// v1.15 (2026-12-19, PR-6 r15) — timestamp no máximo 5 min à frente (antes 24h). Codex r14 P0-2.
// v1.16 (2026-12-19, PR-6 decisão B) — núcleo pessimista: bruto gravado ANTES (falhou ⇒ 503; é a pendência
// durável), parada ilegível identificável vira fato com id por ocorrência, positivos de lote 422 gravados SEM
// transição (p_admitir=false), futuro decodificável é horário válido (a RPC decide). Spec 2026-12-19.
// v1.17 (2026-12-19, PR-6 D4) — a pendência de parada mora no BANCO (trigger do bruto → whatsapp_inbound_paradas):
// id válido só ASCII imprimível 1..200 (paridade com o trigger; fora disso a parada vira 'sem-id'), legenda/corpo
// de parada classificados em CADA candidato (bloco verbatim <paradas>), e vídeo/documento levam o id da mídia (abrem
// a janela). Exige a migration ANTES (o trigger e o registrar que resolve a ocorrência). Codex D3.
// v1.18 (2026-12-19, PR-6 D4-r2) — id externo com os prefixos internos 'sem-id:'/'conflito:' é inválido (a parada vira
// sintética; espelho de whatsapp_inbound_msg_valida). Codex D4-r2 #5.
export const VERSAO = "v1.18-prefixos-reservados";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge grava o webhook bruto em whatsapp_webhook_events, registra as mensagens pela RPC " +
  "whatsapp_inbound_registrar (conversa, opt-in/opt-out LGPD e aceite de ofertas) e atualiza o status de " +
  "entrega dos templates enviados";
