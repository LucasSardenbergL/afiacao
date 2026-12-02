// Mapa código→descrição da condição de pagamento para o CUPOM, por conta — uma leitura só para o /sales/print e o
// cupom avulso do /sales (leva 10: o avulso nem imprimia "Prazo").
//
// Sob degradação (edge #1597), as "formas" são 8 genéricas HARDCODED, não as do Omie — usá-las fabricaria um rótulo
// ("30/60 dias") para um código cuja descrição real ninguém leu. Money-path §2, ausente ≠ zero: a conta degradada não
// entra no mapa, o código cru aparece na via (dado bruto verdadeiro) e a tela avisa o porquê.
import { supabase } from '@/integrations/supabase/client';
import { lerRespostaFormas } from '@/services/orderSubmission/formasDegradacao';
import { chaveParcela } from './parcelas';

export const FORMAS_IMPRESSAO_QUERY_KEY = ['sales-print-formas-pagamento'] as const;
export const FORMAS_IMPRESSAO_STALE_MS = 1000 * 60 * 30; // cache 30 min

export interface FormasDaImpressao {
  mapa: Record<string, string>;
  contasDegradadas: string[];
}

export async function lerFormasDaImpressao(): Promise<FormasDaImpressao> {
  const mapa: Record<string, string> = {};
  const contasDegradadas: string[] = [];
  for (const acc of ['oben', 'colacor'] as const) {
    try {
      const { data, error } = await supabase.functions.invoke('omie-vendas-sync', {
        body: { action: 'listar_formas_pagamento', account: acc },
      });
      // O invoke RETORNA o erro, não lança: sem isto `lerRespostaFormas(null)` virava "lista vazia,
      // não degradada" e a via saía com o código cru sem o aviso da conta (leva 6).
      if (error) { contasDegradadas.push(acc); continue; }
      const estado = lerRespostaFormas(data);
      if (estado.degradado) { contasDegradadas.push(acc); continue; }
      // L2-c: chave POR CONTA — o código da Colacor não sobrescreve o da Oben.
      estado.formas.forEach((f) => { mapa[chaveParcela(acc, f.codigo)] = f.descricao; });
    } catch (_) { contasDegradadas.push(acc); }
  }
  return { mapa, contasDegradadas };
}
