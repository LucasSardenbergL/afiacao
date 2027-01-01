// CÓPIA VERBATIM de ../whatsapp-send-template/recusa.ts (recusa_paridade_test.ts reprova a divergência).
// Recusa PROVADA do provedor ⇒ `retry_seguro = true` (a MESMA dedupe_key pode tentar de novo: nada saiu).
// Money-path (precisão > recall): retry pago só com o que SABEMOS que é recusa síncrona da Cloud API
// (repassada pela 360dialog em `error.code` ou `errors[].code`). Código desconhecido, ausente, ilegível,
// 5xx, 408, ou corpo com id de mensagem = INCERTO → failed sem retry (Codex r5 P1: 409
// {"error":{"code":"DESCONHECIDO"}} e 429 {"errors":[{"code":-7}]} davam retry_seguro=true).
//
// Allowlist (Meta Cloud API — recusas na chamada, antes de a mensagem existir):
//   100 parâmetro inválido · 131008 parâmetro obrigatório ausente · 131009 valor de parâmetro inválido ·
//   131021 destinatário = remetente · 131030 destinatário fora da lista de teste · 131031 conta bloqueada ·
//   131042 pagamento da conta · 131045 número sem registro/certificado · 131047 janela de re-engajamento ·
//   131051 tipo não suportado · 132000 nº de parâmetros do template · 132001 template inexistente ·
//   132005 texto traduzido longo demais · 132007 política de formatação · 132012 formato de parâmetro ·
//   132015 template pausado · 132016 template desativado · 133010 número não registrado ·
//   130429 / 131048 / 131056 / 80007 / 4 limites de taxa · 368 bloqueio temporário por política ·
//   470 re-engajamento (legado).
const CODIGOS_RECUSA_PROVADA: ReadonlySet<number> = new Set([
  4, 100, 368, 470, 80007, 130429,
  131008, 131009, 131021, 131030, 131031, 131042, 131045, 131047, 131048, 131051, 131056,
  132000, 132001, 132005, 132007, 132012, 132015, 132016, 133010,
]);

/** Código só conta se for INTEIRO da allowlist (número, ou string só de dígitos). */
function codigoConhecido(c: unknown): boolean {
  if (typeof c === "number") return Number.isInteger(c) && CODIGOS_RECUSA_PROVADA.has(c);
  if (typeof c === "string" && /^[0-9]{1,7}$/.test(c.trim())) return CODIGOS_RECUSA_PROVADA.has(Number(c.trim()));
  return false;
}

/**
 * true só para 4xx (≠ 408) SEM id de mensagem e com erro estruturado cujo(s) código(s) estão TODOS na
 * allowlist: `error.code` conhecido, ou `errors[]` não vazio com todo `code` conhecido.
 */
export function recusaProvada(status: number, corpo: unknown): boolean {
  if (!(status >= 400 && status < 500) || status === 408) return false;
  if (typeof corpo !== "object" || corpo === null || Array.isArray(corpo)) return false;
  const b = corpo as { error?: unknown; errors?: unknown; messages?: unknown };
  if (b.messages !== undefined) return false;
  const errObj = b.error;
  const viaError = typeof errObj === "object" && errObj !== null && codigoConhecido((errObj as { code?: unknown }).code);
  const viaErrors = Array.isArray(b.errors) && b.errors.length > 0 &&
    b.errors.every((e) => typeof e === "object" && e !== null && codigoConhecido((e as { code?: unknown }).code));
  // Os dois formatos juntos, um conhecido e outro não: incerto.
  if (errObj !== undefined && errObj !== null && !viaError) return false;
  if (b.errors !== undefined && !viaErrors) return false;
  return viaError || viaErrors;
}
