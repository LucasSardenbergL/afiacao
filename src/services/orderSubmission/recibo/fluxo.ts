// 2.2 · PR-B3 — os dois momentos do recibo dentro de cada conta do `submitOrder`: ANTES da edge (`preparar_envio` →
// enviar | já enviado | recusar) e DEPOIS (o recibo relido decide o estado da conta e quais erros da edge seguem
// valendo). Os gates da edge (crédito, tint, ATP) continuam no `submitOrder`, idênticos: um PV barrado deixa o recibo
// `aberta`, e o erro específico do gate fica.
import { passoDesconfirmaConta } from '../contasConfirmadas';
import type { SubmitClient, SubmitErrorEntry } from '../types';
import {
  acaoDoPreparo,
  contaEnviada,
  estadoDaConta,
  estadoRecusado,
  stepDaConta,
  type AcaoPreparo,
  type EstadoContaRecibo,
} from './estado';
import type { ContaRecibo, LinhaReciboEnvio } from './linhas';
import { prepararEnvioDaConta, relerRecibo } from './rpc';

export interface ContextoRecibo {
  rascunhoId: string;
  /** Contas pretendidas (com itens neste envio) — o `preparar_envio` as congela na 1ª chamada. */
  contas: ContaRecibo[];
  estados: Partial<Record<ContaRecibo, EstadoContaRecibo>>;
}

export async function decidirEnvioDaConta(
  supabase: SubmitClient,
  rc: ContextoRecibo,
  args: { account: ContaRecibo; linhas: LinhaReciboEnvio[]; salesOrderId?: string; condicoes: Record<string, string | null> },
): Promise<AcaoPreparo> {
  let p: Awaited<ReturnType<typeof prepararEnvioDaConta>>;
  try {
    p = await prepararEnvioDaConta(supabase, { rascunhoId: rc.rascunhoId, contas: rc.contas, ...args });
  } catch (e: unknown) {
    p = { ok: false, mensagem: `Não consegui preparar o envio (${e instanceof Error ? e.message : 'erro'}). Nada foi enviado.` };
  }
  if (!p.ok) return { tipo: 'recusar', reciboId: null, mensagem: p.mensagem };
  return acaoDoPreparo(args.account, p.resposta);
}

/**
 * Fecha a conta pelo recibo. `errosAntes`/`resultadosAntes` marcam o que esta conta empurrou nesta chamada:
 * - enviada (confirmada, ou OS a orçar criada): os erros da edge que desconfirmavam a conta saem — a resposta pode ter
 *   se perdido com o documento criado (retomada) — e o resultado vira o número do ERP;
 * - divergente: o erro da edge (que no PV é um `throw` de texto) dá lugar à mensagem do recibo;
 * - pendente: o erro específico da edge (crédito, tint, ATP, transporte) fica; sem nenhum, entra o do recibo.
 */
export async function concluirContaPorRecibo(
  supabase: SubmitClient,
  rc: ContextoRecibo,
  args: {
    account: ContaRecibo;
    acao: AcaoPreparo;
    rotulo: string;
    errors: SubmitErrorEntry[];
    results: string[];
    errosAntes: number;
    resultadosAntes: number;
  },
): Promise<EstadoContaRecibo> {
  const { account, acao, rotulo, errors, results, errosAntes, resultadosAntes } = args;
  const step = stepDaConta(account);
  if (acao.tipo === 'recusar') {
    const estado = estadoRecusado(account, acao.mensagem);
    errors.push({ step, message: acao.mensagem });
    results.push(`${rotulo} (não enviado)`);
    rc.estados[account] = estado;
    return estado;
  }
  const recibo = await relerRecibo(supabase, acao.reciboId);
  const estado = estadoDaConta(account, recibo, { jaEnviado: acao.tipo === 'ja_enviado' });
  const tirarErrosDaConta = () => {
    for (let i = errors.length - 1; i >= errosAntes; i--) {
      if (passoDesconfirmaConta(account, errors[i].step)) errors.splice(i, 1);
    }
  };
  if (contaEnviada(estado)) {
    tirarErrosDaConta();
    results.splice(resultadosAntes);
    results.push(`${rotulo}${estado.numero ? ` ${estado.numero}` : ''}${estado.jaEnviado ? ' (já enviado)' : ''}`);
  } else if (estado.situacao === 'divergente') {
    tirarErrosDaConta();
    errors.push({ step, message: estado.mensagem ?? `${rotulo}: confira no Omie.` });
    results.splice(resultadosAntes);
    results.push(`${rotulo}${estado.numero ? ` ${estado.numero}` : ''} (conferir no Omie)`);
  } else {
    const temErroDaConta = errors.slice(errosAntes).some((e) => passoDesconfirmaConta(account, e.step));
    if (!temErroDaConta) errors.push({ step, message: estado.mensagem ?? `${rotulo}: sem confirmação do Omie.` });
    if (results.length === resultadosAntes) results.push(`${rotulo} (pendente ERP)`);
  }
  rc.estados[account] = estado;
  return estado;
}
