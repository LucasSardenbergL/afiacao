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
  tentativasAResolver,
  type AcaoPreparo,
  type EstadoContaRecibo,
} from './estado';
import type { ContaRecibo, LinhaReciboEnvio } from './linhas';
import { abrirRascunhoDoCheckout, cienteDoAnterior, prepararEnvioDaConta, reciboVivoDaConta, relerRecibo, resolverTentativaAnterior } from './rpc';

/** Passos de TRANSPORTE (a resposta da edge se perdeu ou não veio): o recibo relido é quem diz se o documento existe.
 *  Qualquer outro passo da conta é um desfecho específico da edge e nunca é apagado pelo recibo. */
const PASSOS_DE_TRANSPORTE = new Set(['sync_oben_omie', 'sync_colacor_omie', 'sync_os_omie', 'aguardar_os_afiacao']);

export interface ContextoRecibo {
  rascunhoId: string;
  /** Contas pretendidas (com itens neste envio) — o `preparar_envio` as congela na 1ª chamada. */
  contas: ContaRecibo[];
  estados: Partial<Record<ContaRecibo, EstadoContaRecibo>>;
}

const NOME_CONTA: Record<string, string> = { oben: 'Oben', colacor: 'Colacor', afiacao: 'Afiação' };

/**
 * B8 (P1): abre o rascunho do checkout; se o servidor barrar por pedido ANTERIOR sem conferência (`pendente_anterior`),
 * confere cada tentativa pela edge (`resolver_recibo`, que nunca envia nada) e decide como o founder escolheu
 * (2026-12-08, "conferir e parar 1x"):
 *  - alguma não destravou → nada sai, com o motivo da edge;
 *  - todas destravaram → repete a abertura e o SERVIDOR decide (B9): se alguma estava no Omie, ele devolve
 *    `anterior_no_omie` (para UMA vez, dizendo qual PV, com o aviso gravado para ESTE envelope — o 2º clique NESTA aba
 *    manda a ciência explícita e abre o pedido novo de propósito; se a aba fechar antes, o aviso volta);
 *    se todas foram sem efeito, abre o pedido novo.
 */
/** B9: os envelopes (titular + checkout) a que ESTA aba mostrou o aviso `anterior_no_omie`. Só eles mandam a ciência
 *  no clique seguinte. Na memória de propósito: aba nova, recarga, outro aparelho ou resposta perdida → o aviso volta. */
const avisosMostrados = new Set<string>();

/** Só para os testes: a memória da aba entre um cenário e outro. */
export function esquecerAvisosMostrados(): void { avisosMostrados.clear(); }

export async function abrirRascunhoConferindoPendentes(
  supabase: SubmitClient,
  titularUserId: string,
  checkoutId: string,
): Promise<Awaited<ReturnType<typeof abrirRascunhoDoCheckout>>> {
  const chaveAviso = `${titularUserId}:${checkoutId}`;
  if (avisosMostrados.has(chaveAviso)) {
    const ciente = await cienteDoAnterior(supabase, titularUserId, checkoutId);
    if (!ciente.ok) return { ok: false, mensagem: ciente.mensagem };
    avisosMostrados.delete(chaveAviso);
  }
  const abrir = async (): Promise<Awaited<ReturnType<typeof abrirRascunhoDoCheckout>>> => {
    const r = await abrirRascunhoDoCheckout(supabase, titularUserId, checkoutId);
    if (!r.ok && r.anteriorNoOmie) avisosMostrados.add(chaveAviso);
    return r;
  };
  const aberto = await abrir();
  if (aberto.ok || !aberto.pendentes || aberto.pendentes.length === 0) return aberto;
  // Revisão adversarial (B8 #1): o que destravou é relido e reportado MESMO quando outra tentativa não destrava — senão
  // o PV que estava no Omie some do aviso e, no clique seguinte (já fora dos pendentes), o pedido novo abre sem que o
  // vendedor tenha lido que ele existia.
  const travadas: string[] = [];
  const destravados: string[] = [];
  for (const reciboId of aberto.pendentes) {
    const r = await resolverTentativaAnterior(supabase, reciboId);
    if (r.destravou) destravados.push(reciboId);
    else travadas.push(r.mensagem);
  }
  // Alguma não destravou: nada sai, e o que já estava no Omie vai junto no aviso (o servidor também guardou: B9).
  if (travadas.length > 0) {
    const noOmie: string[] = [];
    let naoRelido = false;
    for (const reciboId of destravados) {
      const recibo = await relerRecibo(supabase, reciboId);
      if (!recibo) { naoRelido = true; continue; }
      if (recibo.estado === 'confirmada' || recibo.estado === 'divergente') {
        noOmie.push(`${NOME_CONTA[recibo.account] ?? recibo.account}${recibo.erpNumero ? ` (PV ${recibo.erpNumero})` : ''}`);
      }
    }
    const partes = [
      ...(noOmie.length > 0 ? [`O pedido anterior deste cliente já estava no Omie: ${noOmie.join(', ')}. Confira lá; se este é OUTRO pedido, envie de novo.`] : []),
      ...(naoRelido ? ['Não consegui reler a conferência de uma tentativa anterior — confira no Omie antes de enviar de novo.'] : []),
      ...travadas,
    ];
    return { ok: false, mensagem: `${aberto.mensagem} ${partes.join(' ')}` };
  }
  // Todas destravaram: o servidor decide se o anterior estava no Omie (B9 `anterior_no_omie`, gravado para este
  // envelope) — a parada não depende mais desta aba ficar aberta.
  const repetido = await abrir();
  return repetido.ok ? repetido : { ok: false, mensagem: repetido.mensagem };
}

export async function decidirEnvioDaConta(
  supabase: SubmitClient,
  rc: ContextoRecibo,
  args: { account: ContaRecibo; linhas: LinhaReciboEnvio[]; salesOrderId?: string; condicoes: Record<string, string | null> },
): Promise<AcaoPreparo> {
  const preparar = async (): Promise<Awaited<ReturnType<typeof prepararEnvioDaConta>>> => {
    try {
      return await prepararEnvioDaConta(supabase, { rascunhoId: rc.rascunhoId, contas: rc.contas, ...args });
    } catch (e: unknown) {
      return { ok: false, mensagem: `Não consegui preparar o envio (${e instanceof Error ? e.message : 'erro'}). Nada foi enviado.` };
    }
  };
  let p = await preparar();
  if (!p.ok) return { tipo: 'recusar', reciboId: null, mensagem: p.mensagem };
  // B5 (P1-1): resolver_antes / contas_mudaram tinham só a saída de desfazer a mudança. Agora a tentativa anterior
  // que prende o preparo é resolvida pela edge (sem efeito provado ou reconciliada) e o preparo é repetido UMA vez.
  const pendentes = tentativasAResolver(p.resposta);
  if (pendentes.length > 0) {
    const travadas: string[] = [];
    for (const reciboId of pendentes) {
      const r = await resolverTentativaAnterior(supabase, reciboId);
      if (!r.destravou) travadas.push(r.mensagem);
    }
    if (travadas.length > 0) {
      const recusa = acaoDoPreparo(args.account, p.resposta);
      const base = recusa.tipo === 'recusar' ? recusa.mensagem : 'Uma tentativa anterior ainda não foi resolvida no Omie — nada foi enviado agora.';
      return { tipo: 'recusar', reciboId: p.resposta?.reciboId ?? null, mensagem: `${base} ${travadas.join(' ')}` };
    }
    p = await preparar();
    if (!p.ok) return { tipo: 'recusar', reciboId: null, mensagem: p.mensagem };
  }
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
    // A recusa não diz se uma tentativa ANTERIOR já criou documento (ex.: contas_mudaram com o PV confirmado):
    // relê o recibo vivo da conta e só afirma "não enviado" com prova de ausência.
    const vivo = await reciboVivoDaConta(supabase, rc.rascunhoId, account);
    const anterior: NonNullable<EstadoContaRecibo['anterior']> = !vivo.lido
      ? 'nao_conferido'
      : vivo.recibo && vivo.recibo.erpId !== null ? 'no_erp' : vivo.recibo ? 'nao_conferido' : 'ausente';
    const numero = vivo.lido && vivo.recibo ? vivo.recibo.erpNumero : null;
    const aviso = anterior === 'ausente' ? ''
      : anterior === 'no_erp'
        ? ` Atenção: ${rotulo}${numero ? ` ${numero}` : ''} já está no Omie por uma tentativa anterior — confira lá antes de reenviar.`
        : ' Não consegui conferir se uma tentativa anterior já chegou ao Omie — confira lá antes de reenviar.';
    const mensagem = `${acao.mensagem}${aviso}`;
    const estado: EstadoContaRecibo = { ...estadoRecusado(account, mensagem), numero, anterior };
    errors.push({ step, message: mensagem });
    results.push(anterior === 'ausente' ? `${rotulo} (não enviado)` : `${rotulo}${numero ? ` ${numero}` : ''} (conferir no Omie)`);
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
    // Só sai o erro de TRANSPORTE (a resposta se perdeu com o documento criado). Erro específico da edge
    // (ex.: `afiacao_os_cancelada` numa OS a orçar, registro local que falhou) continua valendo: a conta fica pendente.
    for (let i = errors.length - 1; i >= errosAntes; i--) {
      if (PASSOS_DE_TRANSPORTE.has(errors[i].step)) errors.splice(i, 1);
    }
    const erroDaEdge = errors.slice(errosAntes).find((e) => passoDesconfirmaConta(account, e.step));
    if (erroDaEdge) {
      const pendente: EstadoContaRecibo = {
        ...estado, situacao: 'pendente', valorErpCentavos: null,
        mensagem: `${rotulo}${estado.numero ? ` ${estado.numero}` : ''}: ${erroDaEdge.message}`,
      };
      results.splice(resultadosAntes);
      results.push(`${rotulo}${estado.numero ? ` ${estado.numero}` : ''} (conferir no Omie)`);
      rc.estados[account] = pendente;
      return pendente;
    }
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
