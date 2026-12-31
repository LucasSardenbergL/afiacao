// Prazo das chamadas ao LLM e cancelamento pelo vendedor (PR 3.3).
//
// O cliente da Anthropic já tem coleira POR TENTATIVA (`_shared/anthropic.ts`, 120s × 2 tentativas).
// Faltavam duas coisas, e as duas custam dinheiro ou tempo do vendedor:
//
//   1. ORÇAMENTO DA REQUISIÇÃO. No modo só-imagem são DUAS chamadas em série (transcrição e
//      análise): 120s + 120s passa do kill de ~150s da plataforma, e o isolate morria sem resposta
//      (5xx genérico). Agora cada chamada recebe o que SOBRA do orçamento total, com teto próprio.
//   2. CANCELAMENTO. O botão Cancelar do front aborta o fetch; o `req.signal` da edge dispara e a
//      chamada ao LLM é abortada junto — token que ninguém vai ler não é pago até o fim.
//
// Interrompido nunca vira "não identifiquei itens": o handler responde 504 (prazo) ou 499
// (cancelada), e o front não aplica nada (o token da análise já mudou).
//
// Módulo sem import remoto: a suíte de edge roda `--no-remote`.

/** Orçamento da requisição inteira — abaixo do kill de ~150s, com folga para o catch responder. */
export const ORCAMENTO_REQUISICAO_MS = 135_000;
/** Teto do passo 1 do só-imagem (transcrição, saída curta). */
export const TETO_TRANSCRICAO_MS = 60_000;
/** Teto da análise. */
export const TETO_ANALISE_MS = 110_000;
/** Abaixo disto a chamada nasce condenada: melhor dizer "demorou" já do que gastar token à toa. */
export const MINIMO_CHAMADA_MS = 5_000;

/** Quanto a próxima chamada pode durar: o menor entre o teto dela e o que sobra do orçamento. 0 = não chame. */
export function prazoDaChamadaMs(inicio: number, agora: number, tetoMs: number): number {
  const sobra = inicio + ORCAMENTO_REQUISICAO_MS - agora;
  const prazo = Math.min(tetoMs, sobra);
  return prazo >= MINIMO_CHAMADA_MS ? prazo : 0;
}

/** Sinal da chamada: aborta no prazo OU quando o vendedor cancela (cliente desconectou). */
export function sinalDaChamada(cancelamento: AbortSignal | undefined, prazoMs: number): AbortSignal {
  const prazo = AbortSignal.timeout(prazoMs);
  return cancelamento ? AbortSignal.any([cancelamento, prazo]) : prazo;
}

export type Interrupcao = "cancelada" | "prazo";

/**
 * Por que a chamada parou, lido dos SINAIS e não da mensagem do erro (o SDK embrulha o abort em
 * classes próprias). `null` = não foi interrupção nossa — o erro segue para o mapeamento por status.
 */
export function classificarInterrupcao(
  cancelamento: AbortSignal | undefined,
  sinal: AbortSignal,
): Interrupcao | null {
  if (cancelamento?.aborted) return "cancelada";
  if (sinal.aborted) return "prazo";
  return null;
}

export const MENSAGEM_INTERRUPCAO: Record<Interrupcao, { status: number; error: string }> = {
  // 499: convenção de "cliente fechou a requisição". Ninguém lê — o front já descartou a análise.
  cancelada: { status: 499, error: "Análise cancelada." },
  prazo: {
    status: 504,
    error: "A IA demorou demais para responder. Tente de novo ou divida o pedido em partes menores.",
  },
};

/**
 * A promessa da chamada, ou a rejeição NO INSTANTE em que o sinal abortar (revisão do Codex na
 * Frente 3, P0). O SDK honra o sinal no fetch, mas a espera do `Retry-After` entre tentativas é um
 * `sleep` que o sinal não corta: um 429 aos 100 s com `Retry-After: 60` atravessava o orçamento e o
 * kill da plataforma. A promessa original segue sozinha e é descartada (o `catch` vazio evita a
 * rejeição não tratada); a nova rejeita com o motivo do sinal, que `classificarInterrupcao` lê.
 */
export function correrAteSinal<T>(promessa: Promise<T>, sinal: AbortSignal): Promise<T> {
  promessa.catch(() => {});
  const motivo = () => sinal.reason ?? new DOMException("Aborted", "AbortError");
  if (sinal.aborted) return Promise.reject(motivo());
  return new Promise<T>((resolve, reject) => {
    const aoAbortar = () => reject(motivo());
    sinal.addEventListener("abort", aoAbortar, { once: true });
    promessa.then(
      (v) => { sinal.removeEventListener("abort", aoAbortar); resolve(v); },
      (e) => { sinal.removeEventListener("abort", aoAbortar); reject(e); },
    );
  });
}
