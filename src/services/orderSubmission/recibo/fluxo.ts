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
  type ReciboLido,
} from './estado';
import type { ContaRecibo, LinhaReciboEnvio } from './linhas';
import {
  abrirRascunhoDoCheckout, cienteDoAnterior, marcarReciboPendenteMostrado, marcarReciboVisto, prepararEnvioDaConta, reciboVivoDaConta, relerRecibo,
  resolverTentativaAnterior,
} from './rpc';

/** Passos de TRANSPORTE (a resposta da edge se perdeu ou não veio): o recibo relido é quem diz se o documento existe.
 *  Qualquer outro passo da conta é um desfecho específico da edge e nunca é apagado pelo recibo. */
const PASSOS_DE_TRANSPORTE = new Set(['sync_oben_omie', 'sync_colacor_omie', 'sync_os_omie', 'aguardar_os_afiacao']);

export interface ContextoRecibo {
  rascunhoId: string;
  /** Contas pretendidas (com itens neste envio) — o `preparar_envio` as congela na 1ª chamada. */
  contas: ContaRecibo[];
  estados: Partial<Record<ContaRecibo, EstadoContaRecibo>>;
  /** B10: recibos das contas que a tela vai MOSTRAR no Omie. Quem grava o visto é a tela, DEPOIS de mostrar (revisão
   *  Fable do B10, A1: gravar aqui, antes do diálogo, deixava a resposta perdida virar "visto" sem o vendedor ver). */
  vistos?: string[];
}

const NOME_CONTA: Record<string, string> = { oben: 'Oben', colacor: 'Colacor', afiacao: 'Afiação' };

/** B9/B10: passo do aviso "este cliente já tem pedido no Omie". A tela o mostra FIXO (não some sozinho), seja o
 *  `anterior_no_omie` da abertura, seja a recusa de uma conta cuja tentativa anterior já está no Omie (P3 do B10:
 *  `ja_enviado_diverge` e companhia saíam num toast comum, que sumia). Não desconfirma conta nenhuma: o passo da
 *  própria conta (`recibo_<conta>`) vai junto. */
export const PASSO_ANTERIOR_NO_OMIE = 'recibo_anterior_no_omie';

/** O texto do aviso fixo (as mensagens do passo, sem repetir), ou `null` se o envio não tem esse aviso. */
export function avisoDoAnteriorNoOmie(errors: ReadonlyArray<SubmitErrorEntry>): string | null {
  const msgs = [...new Set(errors.filter((e) => e.step === PASSO_ANTERIOR_NO_OMIE).map((e) => e.message))];
  return msgs.length > 0 ? msgs.join(' | ') : null;
}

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
  return abrir();
}

/** O que `gravarVistosDepoisDeMostrar` lê da página: injetável no teste. */
export type PaginaVisivel = Pick<Document, 'visibilityState' | 'addEventListener' | 'removeEventListener'>;

/** B10: grava o visto dos recibos que a tela MOSTROU, depois de um tempo na tela (a aba que fecha antes não grava: o
 *  próximo pedido do cliente para uma vez, fail-closed). Nunca lança nem atrasa o envio; falha = o clique a mais.
 *  B11 (P3-1 da revisão do B10): o tempo só conta com a aba VISÍVEL. Em 2º plano o relógio para e recomeça do zero
 *  quando o vendedor volta; sem página (fora do navegador) não grava. Antes, a aba em 2º plano gravava o visto sem
 *  o vendedor ver, e o pedido seguinte deste cliente saía sem o aviso. */
export function gravarVistosDepoisDeMostrar(
  supabase: SubmitClient,
  reciboIds: readonly string[] | undefined,
  esperaMs = 2000,
  pagina: PaginaVisivel | undefined = typeof document === 'undefined' ? undefined : document,
): void {
  if (!reciboIds || reciboIds.length === 0 || !pagina) return;
  const ids = [...reciboIds];
  let timer: ReturnType<typeof setTimeout> | null = null;
  const gravar = () => {
    timer = null;
    pagina.removeEventListener('visibilitychange', aoMudar);
    for (const id of ids) void marcarReciboVisto(supabase, id);
  };
  function aoMudar() {
    if (pagina?.visibilityState === 'visible') {
      if (timer === null) timer = setTimeout(gravar, esperaMs);
    } else if (timer !== null) {
      clearTimeout(timer);
      timer = null;
    }
  }
  pagina.addEventListener('visibilitychange', aoMudar);
  aoMudar();
}

/** B11: a tela vai mostrar a tentativa PV sem desfecho final — o servidor guarda a marca ANTES de a tela mostrar (o
 *  aviso a mais custa um clique; a marca perdida custava o 2º PV fora da janela). Só PV, como o servidor. */
async function marcarPendenteMostrado(supabase: SubmitClient, account: ContaRecibo, reciboId: string | null): Promise<void> {
  if (account === 'afiacao' || !reciboId) return;
  await marcarReciboPendenteMostrado(supabase, reciboId);
}

/** B12 (P3): os bloqueios que a edge devolve ANTES do IncluirPedido (`blocked: 'credito' | 'atp' | 'tint_preco'`,
 *  traduzidos pelo submitOrder). O `bloqueio_desconhecido_*` fica de fora: não se sabe onde parou. */
const BLOQUEIOS_ANTES_DO_OMIE = ['bloqueio_credito_', 'bloqueio_atp_', 'bloqueio_tint_'] as const;

/** B12 (P3): o pedido foi barrado por bloqueio de crédito/estoque/tinta e NÃO houve PV no Omie. Precisão > recall —
 *  só com as duas provas juntas:
 *  - a edge RESPONDEU o bloqueio (resposta recebida, não erro de rede), e TODO erro desta conta é um desses bloqueios;
 *  - a releitura do recibo mostra a tentativa `aberta`: nunca despachada (o registrar_despacho a vira `despachada` na
 *    mesma transação, e não há volta). A `despachada` (a edge pode ter caído nos gates depois de uma reconciliação
 *    sem achado) e a releitura que falhou seguem marcando.
 *  Na dúvida, marca: o aviso a mais custa um clique; a marca perdida, o 2º PV. */
export function bloqueioSemPv(account: ContaRecibo, recibo: ReciboLido | null, errosDaChamada: SubmitErrorEntry[]): boolean {
  if (account === 'afiacao' || recibo?.estado !== 'aberta') return false;
  const daConta = errosDaChamada.filter((e) => passoDesconfirmaConta(account, e.step));
  return daConta.length > 0
    && daConta.every((e) => BLOQUEIOS_ANTES_DO_OMIE.some((p) => e.step === `${p}${account}`));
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
    // B11: a tentativa anterior que pode estar no Omie (no_erp, ou não conferida) e que a tela mostra só como aviso —
    // sem a marca, ela parava o envelope novo apenas dentro da janela do não visto.
    if (anterior !== 'ausente') {
      await marcarPendenteMostrado(supabase, account, vivo.lido && vivo.recibo ? vivo.recibo.id : acao.reciboId);
    }
    const estado: EstadoContaRecibo = { ...estadoRecusado(account, mensagem), numero, anterior };
    errors.push({ step, message: mensagem });
    if (anterior === 'no_erp') errors.push({ step: PASSO_ANTERIOR_NO_OMIE, message: mensagem });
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
      await marcarPendenteMostrado(supabase, account, acao.reciboId);   // B11: a tela mostra "conferir no Omie"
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
    // B11 (P2-1 da revisão do B10): a tela mostra "pendente". Se a edge confirmar depois, a marca para o envelope novo
    // deste cliente SEM janela (antes: só 24h pelo não visto, e o "sexta → segunda" saía como 2º PV).
    // B12 (P3): o bloqueio que a edge RESPONDEU antes do IncluirPedido (crédito, ATP, tinta), com a tentativa ainda
    // `aberta` na releitura, não teve PV — a marca seria um aviso falso no pedido seguinte. Na dúvida, marca.
    if (!bloqueioSemPv(account, recibo, errors.slice(errosAntes))) {
      await marcarPendenteMostrado(supabase, account, acao.reciboId);
    }
  }
  // B10: a tela vai MOSTRAR esta conta no Omie (número e estado) — o recibo entra na lista do visto, que a tela grava
  // DEPOIS de mostrar (`gravarVistosDepoisDeMostrar`). Sem o visto, o pedido seguinte deste cliente para uma vez
  // (`anterior_no_omie`): é o fecho do 2º PV quando a tela mostrou "pendente" e a edge confirmou depois. A conta que
  // fica `pendente` (erro da edge com o documento criado) NÃO entra: o vendedor leu "conferir no Omie" e pode refazer.
  if (recibo && (recibo.estado === 'confirmada' || recibo.estado === 'divergente')
      && (estado.situacao === 'confirmada' || estado.situacao === 'divergente')) {
    (rc.vistos ??= []).push(recibo.id);
  }
  rc.estados[account] = estado;
  return estado;
}
