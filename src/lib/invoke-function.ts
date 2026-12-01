import { supabase } from '@/integrations/supabase/client';
import { logger } from '@/lib/logger';
import type { FunctionInvokeOptions } from '@supabase/supabase-js';

class AuthRequiredError extends Error {
  constructor() {
    super('Sessão expirada. Faça login novamente.');
    this.name = 'AuthRequiredError';
  }
}

export class EdgeFunctionError extends Error {
  constructor(
    message: string,
    public functionName: string,
    /** Status HTTP real da edge. Sem ele, quem chama não distingue "sua cota
     *  acabou" (429, esperar adianta) de falha transitória (retentar adianta). */
    public status?: number,
    /** Segundos do header `Retry-After`, quando a edge mandou. */
    public retryAfterSeconds?: number,
  ) {
    super(message);
    this.name = 'EdgeFunctionError';
  }
}

/**
 * Centralized helper to invoke Supabase edge functions with session validation.
 * Throws AuthRequiredError if no active session, EdgeFunctionError on function errors.
 */
export async function invokeFunction<T = unknown>(
  functionName: string,
  body?: FunctionInvokeOptions['body'],
  // `signal`: quem chama pode abortar o fetch (ex.: Cancelar da análise de IA). O erro do abort sobe
  // como qualquer outro — é o chamador que sabe que ele não é falha (token da operação).
  opcoes?: { signal?: AbortSignal },
): Promise<T> {
  const { data: { session } } = await supabase.auth.getSession();

  if (!session?.access_token) {
    throw new AuthRequiredError();
  }

  const { data, error } = await supabase.functions.invoke(functionName, {
    body,
    ...(opcoes?.signal ? { signal: opcoes.signal } : {}),
  });

  if (error) {
    const errWithMeta = error as { message?: string; code?: string; status?: number; context?: unknown };
    // FunctionsHttpError expõe a Response da função em `context`. O corpo traz o erro
    // REAL do servidor (ex.: "Falha ao autenticar na Nvoip: 401"); o `error.message` do
    // supabase é sempre o genérico "Edge Function returned a non-2xx status code".
    let serverMessage: string | undefined;
    let httpStatus: number | undefined = errWithMeta.status;
    let retryAfterSeconds: number | undefined;
    const ctx = errWithMeta.context;
    if (ctx && typeof (ctx as Response).clone === 'function') {
      const resp = ctx as Response;
      // O status vive na Response, não em `error.status` — que costuma vir vazio.
      if (typeof resp.status === 'number') httpStatus = resp.status;
      const retry = Number(resp.headers?.get('Retry-After'));
      if (Number.isFinite(retry) && retry > 0) retryAfterSeconds = retry;
      try {
        const parsed: unknown = await resp.clone().json();
        if (
          parsed && typeof parsed === 'object' &&
          'error' in parsed && typeof (parsed as { error: unknown }).error === 'string'
        ) {
          serverMessage = (parsed as { error: string }).error;
        }
      } catch {
        /* corpo não-JSON ou já consumido — mantém o fallback genérico */
      }
    }
    logger.error(`Edge function failed: ${functionName}`, {
      functionName,
      errorCode: errWithMeta.code,
      httpStatus,
      serverMessage,
      error,
    });
    throw new EdgeFunctionError(
      serverMessage || error.message || `Erro ao chamar ${functionName}`,
      functionName,
      httpStatus,
      retryAfterSeconds,
    );
  }

  return data as T;
}

/**
 * Mensagem REAL de um erro de `supabase.functions.invoke` (o `error.message` do supabase-js é o
 * genérico "Edge Function returned a non-2xx status code"; o texto da edge vem no corpo, em
 * `context`). Para quem chama `invoke` direto e precisa mostrar ao usuário o que o servidor disse —
 * ex.: o aviso de PV reconciliado do `criar_pedido` (ATP 3.3). `null` = sem corpo legível.
 */
export async function mensagemDoErroEdge(err: unknown): Promise<string | null> {
  const ctx = (err as { context?: unknown } | null)?.context;
  if (!ctx || typeof (ctx as Response).clone !== 'function') return null;
  try {
    const parsed: unknown = await (ctx as Response).clone().json();
    if (parsed && typeof parsed === 'object') {
      // `error` é o contrato antigo; edges novas (ex.: importar do portal) mandam `mensagem` — as duas valem.
      const { error, mensagem } = parsed as { error?: unknown; mensagem?: unknown };
      if (typeof error === 'string') return error;
      if (typeof mensagem === 'string') return mensagem;
    }
  } catch {
    /* corpo não-JSON ou já consumido */
  }
  return null;
}
