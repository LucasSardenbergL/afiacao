// src/lib/call-log/aviso-falha.ts
// Falha de escrita no call_log NUNCA fica só no console: a vendedora precisa saber que a ligação
// pode não aparecer no histórico, e o track mede a taxa de perda. Módulo separado do record.ts
// porque os testes do contexto fazem vi.mock do record inteiro.
import { toast } from 'sonner';
import { track } from '@/lib/analytics';
import type { ResultadoRegistro } from './record';

export const AVISO_HISTORICO_FALHOU = 'Não consegui registrar esta ligação no histórico.';

/** Uma rajada de falhas (início + fechar da mesma ligação) vira 1 toast. */
const JANELA_TOAST_MS = 30_000;
let ultimoToast = 0;

export function avisarFalhaRegistro(r: ResultadoRegistro | undefined | void): void {
  if (!r || r.ok) return;
  track('telefonia.historico_falhou', { etapa: r.etapa, codigo: r.codigo });
  const agora = Date.now();
  if (agora - ultimoToast < JANELA_TOAST_MS) return;
  ultimoToast = agora;
  toast.error(AVISO_HISTORICO_FALHOU);
}

/** Só para teste. */
export function _resetAvisoFalha(): void {
  ultimoToast = 0;
}

/** Envolve uma escrita do call_log: espera, e avisa se falhou. Nunca rejeita. */
export async function registrar(p: PromiseLike<ResultadoRegistro> | ResultadoRegistro | undefined | void): Promise<void> {
  avisarFalhaRegistro(await p);
}
