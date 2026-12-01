// Paralelo COM TETO (PR 3.3). As consultas por termo saíram da série, mas um texto longo tem
// dezenas de termos — `Promise.all` cru dispararia todas de uma vez contra o PostgREST. O teto
// mantém a vazão sem afogar o pool. A ordem do resultado é a da entrada (determinística), não a
// de chegada.
//
// Módulo sem import remoto: a suíte de edge roda `--no-remote`.

/** Teto de consultas simultâneas ao banco por análise. */
export const TETO_CONCORRENCIA = 6;

export async function mapearComTeto<T, R>(
  itens: readonly T[],
  teto: number,
  fn: (item: T, indice: number) => Promise<R>,
): Promise<R[]> {
  if (!Number.isInteger(teto) || teto < 1) throw new Error(`teto de concorrência inválido: ${teto}`);
  const saida = new Array<R>(itens.length);
  let proximo = 0;
  const trabalhador = async () => {
    while (proximo < itens.length) {
      const i = proximo++;
      saida[i] = await fn(itens[i], i);
    }
  };
  await Promise.all(Array.from({ length: Math.min(teto, itens.length) }, trabalhador));
  return saida;
}
