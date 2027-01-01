import { format, subDays } from 'date-fns';
import type { StatusEnvioPortal } from './types';
import { podeCancelarPeloHumano } from './rejeitar-pedido';
import { textoRecomprado } from './falha-recomprada';

export function getEstoqueZoneClass(estoque: number, minimo: number, pp: number): string {
  if (estoque < minimo) return 'text-status-error font-semibold';
  if (estoque <= pp) return 'text-status-warning font-semibold';
  return 'text-status-success';
}

export const EMPRESA = 'OBEN';

/** Janela [data-30d, data] em 'yyyy-MM-dd'. Data inválida/vazia → hoje (o input date pode ficar vazio). */
export function janelaHistorico(data: string, hoje: Date = new Date()): { desde: string; ate: string } {
  const base = /^\d{4}-\d{2}-\d{2}$/.test(data) ? new Date(`${data}T12:00:00`) : hoje;
  const fim = Number.isNaN(base.getTime()) ? hoje : base;
  return { ate: format(fim, 'yyyy-MM-dd'), desde: format(subDays(fim, 30), 'yyyy-MM-dd') };
}

export const statusMeta: Record<string, { label: string; variant: 'default' | 'secondary' | 'destructive' | 'outline'; className?: string }> = {
  pendente_aprovacao: { label: 'Pendente', variant: 'secondary', className: 'bg-status-warning/15 text-status-warning border-status-warning/30' },
  aprovado_aguardando_disparo: { label: 'Aprovado', variant: 'secondary', className: 'bg-status-info/15 text-status-info border-status-info/30' },
  bloqueado_guardrail: { label: 'Bloqueado', variant: 'destructive' },
  disparado: { label: 'Disparado', variant: 'secondary', className: 'bg-status-success/15 text-status-success border-status-success/30' },
  disparado_simulado: { label: 'Disparo simulado', variant: 'secondary', className: 'bg-muted text-muted-foreground border-border' },
  falha_envio: { label: 'Falha no envio', variant: 'destructive' },
  cancelado: { label: 'Cancelado', variant: 'outline' },
  // Vocabulário da RPC cancelar_pedido_sugerido: Cancelar da lista, remoção de todos os itens e,
  // desde o M-02, a rejeição do Cockpit — humano, não "vazio" (rótulo antigo, Codex P2).
  cancelado_humano: { label: 'Cancelado (humano)', variant: 'outline' },
  expirado_sem_aprovacao: { label: 'Expirado sem aprovação', variant: 'secondary', className: 'bg-muted text-muted-foreground border-border' },
  // PR5: pedido pai de um split — não tem mais itens próprios, foi dividido em filhos.
  split_em_filhos: { label: 'Dividido', variant: 'secondary', className: 'bg-status-purple-bg text-status-purple-foreground border-status-purple/30' },
};

export function formatBRL(v: number | null | undefined) {
  return new Intl.NumberFormat('pt-BR', { style: 'currency', currency: 'BRL' }).format(Number(v ?? 0));
}

export function formatTime(iso: string | null) {
  if (!iso) return '—';
  try {
    return format(new Date(iso), 'HH:mm');
  } catch {
    return '—';
  }
}

/* ─── Feedback do disparo (compartilhado entre o botão "Disparar" e o "Aprovar e disparar") ─── */
export interface RespostaDisparo {
  disparados?: number | null;
  falhas?: number | null;
  aguardando_portal_sayerlack?: number | null;
  portal_fechado?: number | null;
  // Edge v1.28+: fora a Sayerlack, fornecedor não atende de sábado 0h a segunda 6h.
  fim_de_semana?: number | null;
  portal_recusa_definitiva?: number | null;
  // Edge v1.18+: desfechos que antes só iam para o log. Bundle velho não manda → undefined.
  nao_disparados?: number | null;
  // Edge v1.27+: por que não saíram. Bundle velho não manda → texto genérico.
  motivos_nao_disparados?: string[] | null;
  portal_requer_conciliacao?: number | null;
  disparados_sem_registro?: number | null;
  // Edge v1.19+: PO lançado à mão no Omie com o contrato do portal — o disparo NÃO criou outro.
  po_manual_no_omie?: number | null;
  // Edge v1.21+: reenvio recusado porque os itens já estão em pedido mais novo.
  recomprado_em_outro_pedido?: number | null;
  pedidos_novos?: number[] | null;
  // Edge v1.22+: recomprado com disparo anterior sem desfecho — só consultou o Omie.
  recompra_com_disparo_pendente?: number | null;
  // Edge v1.23+: dos acima, os que o Omie negou e esperam o prazo; e o "Conferir" que não achou mais recompra.
  recompra_aguarda_prazo?: number | null;
  consulta_sem_recompra?: number | null;
  // Edge v1.24+: o Omie negou, mas a liberação do cancelamento deu erro.
  recompra_liberacao_falhou?: number | null;
  // Edge v1.29+: "Conferir no Omie" de falha que não foi recomprada: pendência aberta, ou encerrada porque o Omie negou.
  disparo_sem_desfecho?: number | null;
  disparo_encerrado_sem_po?: number | null;
}

// Traduz a resposta da edge disparar-pedidos-aprovados num toast.
// O disparo do portal Sayerlack é assíncrono (202 + processamento em background):
// nesse caso a mensagem diz "iniciado", NUNCA "enviado" — o terminal (sucesso/falha)
// aparece na linha do pedido, que atualiza sozinha.
export function interpretarRespostaDisparo(
  data: RespostaDisparo | null | undefined,
  pedidoId: number,
): { tone: 'success' | 'error' | 'warning' | 'info'; message: string } {
  const ok = data?.disparados ?? 0;
  const fail = data?.falhas ?? 0;
  const aguardandoPortal = data?.aguardando_portal_sayerlack ?? 0;
  // O mais caro primeiro: o PO EXISTE no Omie e o banco não gravou. Antes caía em "nada a
  // disparar" (info), o tom que nenhum caller trata como problema.
  if ((data?.disparados_sem_registro ?? 0) > 0) {
    return {
      tone: 'error',
      message: `Pedido #${pedidoId}: o pedido de compra existe no Omie, mas não ficou registrado aqui. Confira o PC no Omie (código AFI-${pedidoId}) — um novo disparo reaproveita o mesmo código e reconcilia, não duplica`,
    };
  }
  if ((data?.consulta_sem_recompra ?? 0) > 0) {
    return {
      tone: 'info',
      message: `Pedido #${pedidoId}: os itens não estão mais em outro pedido. Nada foi enviado. Atualize a tela para ver a ação certa`,
    };
  }
  if ((data?.disparo_encerrado_sem_po ?? 0) > 0) {
    return {
      tone: 'success',
      message: `Pedido #${pedidoId}: o Omie confirmou que não tem este pedido. Nada foi enviado. Pode re-disparar; se não, o item volta a entrar na próxima sugestão de compra`,
    };
  }
  if ((data?.disparo_sem_desfecho ?? 0) > 0 && ok === 0) {
    if ((data?.recompra_liberacao_falhou ?? 0) > 0) {
      return { tone: 'error', message: `Pedido #${pedidoId}: o Omie confirmou que não tem este pedido, mas deu erro ao liberar a compra do item. Nada foi enviado. Confira de novo em alguns minutos` };
    }
    if ((data?.recompra_aguarda_prazo ?? 0) > 0) {
      return { tone: 'info', message: `Pedido #${pedidoId}: o Omie confirmou que não tem este pedido, mas houve movimento há menos de 15 minutos ou o pedido mudou. Confira de novo em 15 minutos` };
    }
    return { tone: 'warning', message: `Pedido #${pedidoId}: a consulta ao Omie não confirmou nem negou o pedido de compra. Nada foi enviado, e o item segue sem compra nova. Procure AFI-${pedidoId} no Omie ou confira de novo mais tarde` };
  }
  if ((data?.recompra_liberacao_falhou ?? 0) > 0) {
    return {
      tone: 'error',
      message: `Pedido #${pedidoId}: o Omie confirmou que não tem este pedido, mas deu erro ao liberar o cancelamento. Nada foi enviado. Confira de novo em alguns minutos`,
    };
  }
  if ((data?.recompra_aguarda_prazo ?? 0) > 0) {
    return {
      tone: 'info',
      message: `Pedido #${pedidoId}: o Omie confirmou que não tem este pedido, mas o cancelamento ainda não foi liberado: houve movimento há menos de 15 minutos ou o pedido mudou. Confira de novo em 15 minutos`,
    };
  }
  if ((data?.recompra_com_disparo_pendente ?? 0) > 0) {
    const listaNovos = (data?.pedidos_novos ?? []).map((n) => `#${n}`).join(', ') || 'mais novo';
    const novo = textoRecomprado({ pedidosNovos: data?.pedidos_novos ?? [] }).toLowerCase();
    return {
      tone: 'warning',
      message: ok > 0
        ? `Pedido #${pedidoId}: o pedido de compra já existia no Omie e foi registrado agora. Mas os itens também estão no pedido ${listaNovos}: cancele ou ajuste um dos dois, senão a compra sai em dobro`
        : `Pedido #${pedidoId}: ${novo}. Nada foi enviado. A consulta ao Omie não confirmou o pedido de compra de um disparo anterior: procure AFI-${pedidoId} no Omie`,
    };
  }
  // Antes do "não saiu" genérico: a edge soma este caso em nao_disparados.
  if ((data?.fim_de_semana ?? 0) > 0) {
    return {
      tone: 'warning',
      message: `Pedido #${pedidoId}: o fornecedor não atende no fim de semana. Nada foi enviado e o pedido ficou como estava — dispare de novo a partir de segunda 06:00`,
    };
  }
  // Uma parte do pedido (ou ele inteiro) NÃO saiu nesta tentativa. Vem antes dos sucessos: num pedido dividido, a parte que
  // saiu escondia a que ficou. Recompra e PO manual têm mensagem própria abaixo, com o que fazer.
  const naoSairam = data?.nao_disparados ?? 0;
  const sairam = ok + aguardandoPortal;
  if (naoSairam > 0 && !data?.recomprado_em_outro_pedido && !data?.po_manual_no_omie) {
    const partes = [
      ...(sairam > 0 ? [`${sairam} parte(s) enviada(s) ou em envio`] : []),
      sairam > 0 ? `${naoSairam} não disparada(s) nesta tentativa` : 'não foi disparado nesta tentativa',
      ...(fail > 0 ? [`${fail} com falha`] : []),
    ];
    const motivos = data?.motivos_nao_disparados?.length ? data.motivos_nao_disparados : ['Confira a linha do pedido antes de tentar de novo'];
    return { tone: fail > 0 ? 'error' : 'warning', message: `Pedido #${pedidoId}: ${partes.join(', ')}. ${sairam > 0 ? 'Sobre a que ficou: ' : ''}${motivos.join(' ')}` };
  }
  if ((data?.portal_requer_conciliacao ?? 0) > 0) {
    return { tone: 'warning', message: `Pedido #${pedidoId}: o portal pode ter recebido este pedido, então nada foi reenviado. Abra o pedido, confira no portal e concilie` };
  }
  if (ok > 0) {
    return { tone: 'success', message: `Pedido #${pedidoId} disparado e registrado no Omie` };
  }
  // Edge v1.19 (#4955): já existe PO no Omie com o contrato deste protocolo. Nada foi criado;
  // disparar de novo daria a mesma resposta.
  if ((data?.po_manual_no_omie ?? 0) > 0) {
    return {
      tone: 'warning',
      message: `Pedido #${pedidoId}: já existe pedido de compra no Omie com o contrato deste protocolo. Nada foi enviado — não dispare de novo; confira esse PO no Omie`,
    };
  }
  if ((data?.recomprado_em_outro_pedido ?? 0) > 0) {
    return {
      tone: 'warning',
      message: `Pedido #${pedidoId}: ${textoRecomprado({ pedidosNovos: data?.pedidos_novos ?? [] }).toLowerCase()}. Nada foi enviado, reenviar compraria em dobro. Cancele este pedido`,
    };
  }
  if (aguardandoPortal > 0) {
    return { tone: 'success', message: `Pedido #${pedidoId}: envio ao portal Sayerlack iniciado — acompanhe o status na lista (atualiza sozinho)` };
  }
  if (fail > 0) {
    return { tone: 'error', message: `Pedido #${pedidoId}: falha ao disparar` };
  }
  // Portal fora do ar (sáb 12h → seg 6h): nada foi enviado nem gasto; o pedido segue aprovado.
  // 'warning' e não 'info': no lote do Ciclo de Hoje, 'info' conta como disparado.
  if ((data?.portal_fechado ?? 0) > 0) {
    return {
      tone: 'warning',
      message: `Pedido #${pedidoId}: portal Sayerlack fora do ar (sábado 12h → segunda 6h). Nada foi enviado — dispare de novo a partir de segunda 06:00`,
    };
  }
  // Recusa definitiva do portal (edge v1.7, #3169): nada foi enviado nem reaberto.
  if ((data?.portal_recusa_definitiva ?? 0) > 0) {
    return {
      tone: 'warning',
      message: `Pedido #${pedidoId}: recusa definitiva do portal Sayerlack. Nada foi enviado — cancele o pedido (o ciclo regrava) ou corrija o cadastro e use "Forçar reenvio" no portal`,
    };
  }
  return { tone: 'info', message: `Pedido #${pedidoId}: nada a disparar` };
}

// Sucesso da conciliação só com o `desfecho` da edge v1.1: a v1.0 devolve ok:true para QUALQUER
// HTTP 200, inclusive falha e PC sem registro — sem o desfecho o booleano não prova nada (fail-closed).
export function conciliacaoOmieConfirmada(omie?: { ok?: boolean | null; desfecho?: string } | null): boolean {
  return omie?.ok === true && omie?.desfecho === 'disparado';
}

// Conciliação manual (PortalDrawer): o protocolo foi gravado, mas o disparo do Omie não trouxe
// prova positiva de PC criado (edge conciliar-pedido-portal v1.1 devolve `desfecho`).
// Bundle velho não manda `desfecho` → cai no genérico com o HTTP, como antes.
export function mensagemOmieSemProva(pedidoId: number, desfecho?: string, httpStatus?: number): string {
  const base = `Pedido #${pedidoId} marcado como enviado ao portal`;
  switch (desfecho) {
    case 'sem_registro':
      return `${base}, mas o pedido de compra existe no Omie sem ficar registrado aqui. Confira o PC no Omie (código AFI-${pedidoId}).`;
    case 'falha':
      return `${base}, mas o disparo do Omie não foi confirmado (falha ou timeout — o PC pode ter sido criado). Confira no Omie antes de refazer.`;
    case 'nao_disparado':
      return `${base}, mas o disparo do Omie não saiu nesta tentativa. Confira a linha do pedido.`;
    case 'nada_disparado':
    case 'corpo_ilegivel':
      return `${base}, mas não houve confirmação de pedido de compra criado no Omie. Confira no Omie.`;
    default:
      return `${base}, mas o disparo do Omie devolveu HTTP ${httpStatus ?? '?'}. Confira no Omie.`;
  }
}

/* ─── Frescor do snapshot de estoque + feedback do sync manual ─── */
//
// O motor de sugestões lê sku_estoque_atual (snapshot alimentado pela edge
// omie-sync-estoque, cron diário 06:00 BRT + intraday 2h). "Recalcular sugestões"
// NÃO roda esse sync — e quando ele para, a tela mostra estoque velho sem nenhum
// aviso (incidente de 2 dias, jul/2026). O badge torna a idade do snapshot visível
// e o botão "Sincronizar estoque" destrava sem esperar a próxima janela do cron.
//
// Régua do tone: intraday roda a cada 2h (06:40–16:40 BRT) → >4h = duas janelas
// perdidas (warning; inclui a madrugada — honesto, o dado ESTÁ velho e o diário
// 06:00 BRT o renova antes do corte 07:00); >24h = até o diário falhou (error).

export type FrescorTone = 'ok' | 'warning' | 'error';

export function frescorEstoque(
  ultimaSync: string | null | undefined,
  agora: Date,
): { tone: FrescorTone; label: string } {
  const ts = ultimaSync ? new Date(ultimaSync).getTime() : NaN;
  if (Number.isNaN(ts)) return { tone: 'error', label: 'estoque nunca sincronizado' };

  const horas = (agora.getTime() - ts) / 3_600_000;
  const tone: FrescorTone = horas > 24 ? 'error' : horas > 4 ? 'warning' : 'ok';
  const dias = Math.floor(horas / 24);
  const label =
    dias >= 1
      ? `sincronizado há ${dias} dia${dias > 1 ? 's' : ''}`
      : horas < 1
        ? 'sincronizado há menos de 1h'
        : `sincronizado há ${Math.floor(horas)}h`;
  return { tone, label };
}

// Uma edge de sync (omie-sync-estoque / omie-sync-status-produtos), chamada via
// supabase.functions.invoke dentro de Promise.allSettled, só conta como sucesso se o invoke NÃO
// falhou (rede/HTTP) E o corpo trouxe {ok:true}. HTTP 200 com {ok:false}/{error} é falha LÓGICA da
// edge — não pode virar sucesso, senão o toast mente ("sincronizado" quando não foi).
export function edgeSyncOk(
  settled: { status: 'fulfilled' | 'rejected'; value?: { data?: unknown; error?: unknown } | null },
): boolean {
  if (settled.status !== 'fulfilled' || !settled.value) return false;
  if (settled.value.error) return false;
  return (settled.value.data as { ok?: boolean } | null)?.ok === true;
}

// Botão "Sincronizar e recalcular": dispara SALDO (omie-sync-estoque) + STATUS ativo/inativo
// (omie-sync-status-produtos) em paralelo e, SÓ SE ambas deram certo, recalcula o ciclo. Se uma
// sync falhar, NÃO recalcula (regenerar com saldo/status velho geraria pedido errado = money-path)
// — o usuário reexecuta ou usa "Recalcular sugestões" à parte. `recalc` = null quando não recalculou.
export function resumoSyncRecalc(
  estoqueOk: boolean,
  statusOk: boolean,
  recalc: { ok: boolean; pedidos: number; erro?: string } | null,
  fimDeSemana = false,
): { tone: 'success' | 'warning' | 'error'; message: string } {
  if (!estoqueOk && !statusOk) {
    return { tone: 'error', message: 'Falha ao sincronizar estoque e status do Omie. Não recalculei — tente novamente.' };
  }
  if (!estoqueOk) {
    return { tone: 'warning', message: 'Status sincronizado, mas o estoque do Omie falhou. Não recalculei — tente novamente.' };
  }
  if (!statusOk) {
    return { tone: 'warning', message: 'Estoque sincronizado, mas o status do Omie falhou. Não recalculei — tente novamente.' };
  }
  if (!recalc || !recalc.ok) {
    // Preserva o motivo da RPC (lock/permissão/timeout/bug) — não achatar num genérico (Codex).
    const detalhe = recalc?.erro ? ` (${recalc.erro})` : '';
    return { tone: 'warning', message: `Omie sincronizado, mas o recálculo das sugestões falhou${detalhe}. Use "Recalcular sugestões".` };
  }
  const n = recalc.pedidos;
  if (fimDeSemana && n === 0) {
    return { tone: 'success', message: 'Omie sincronizado. Compras pausadas no fim de semana: as sugestões voltam ao cálculo na segunda, 06:15.' };
  }
  return {
    tone: 'success',
    message: `Omie sincronizado e sugestões recalculadas (${n} ${n === 1 ? 'pedido' : 'pedidos'}). Confira os itens antes de aprovar.`,
  };
}

/* ─── Conciliação inline (Fase 3 · 3b) ─── */
//
// O pedido cai num estado de conciliação quando o disparo ao portal Sayerlack termina
// AMBÍGUO. Dois estados, com risco DIFERENTE de PO duplicado no fornecedor:
//
//  - aceito_portal_sem_protocolo → o portal aceitou mas não devolveu o número.
//    O pedido quase-certamente JÁ EXISTE no fornecedor; conciliar (só registrar o
//    protocolo) é de baixo risco.
//  - indeterminado_requer_conciliacao → AMBÍGUO; o pedido pode ou NÃO existir no
//    portal. Conciliar às cegas pode duplicar → exige conferir no portal ANTES.
//
// Estados de erro genuíno (no fluxo portal-first o portal falhou ANTES de obter
// protocolo, então NÃO há PO no fornecedor) → reenviar é seguro (retry de verdade).
// Estados de sucesso / em-trânsito → reenviar duplicaria; não oferecer reset.

export type AcaoPortal =
  | { kind: 'conciliar'; warn: boolean } // warn=true → avisar risco de duplicar antes de conciliar
  | { kind: 'reenviar' } // erro genuíno sem PO criado → retry seguro
  | { kind: 'nenhuma' }; // sucesso / em-trânsito / nao_aplicavel → nenhuma ação destrutiva

const STATUS_CONCILIAVEIS_FRONT: ReadonlySet<StatusEnvioPortal> = new Set<StatusEnvioPortal>([
  'aceito_portal_sem_protocolo',
  'indeterminado_requer_conciliacao',
]);

// Erros genuínos onde (no fluxo portal-first) NÃO há PO no fornecedor → reset seguro.
const STATUS_REENVIO_SEGURO_FRONT: ReadonlySet<StatusEnvioPortal> = new Set<StatusEnvioPortal>([
  'erro_retentavel',
  'falha_envio_portal',
  'erro_nao_retentavel',
]);

// Decide a ação disponível no PortalDrawer p/ um status de envio ao portal.
// indeterminado_requer_conciliacao → conciliar com AVISO (risco de duplicar).
// aceito_portal_sem_protocolo → conciliar sem aviso (PO quase-certamente já existe).
// jaNaFabrica (tem protocolo): a fábrica já tem o pedido; reenviar seria outra encomenda.
export function decidirAcaoPortal(status: StatusEnvioPortal | null | undefined, jaNaFabrica = false): AcaoPortal {
  const s = (status ?? 'nao_aplicavel') as StatusEnvioPortal;
  if (STATUS_CONCILIAVEIS_FRONT.has(s)) {
    return { kind: 'conciliar', warn: s === 'indeterminado_requer_conciliacao' };
  }
  if (STATUS_REENVIO_SEGURO_FRONT.has(s) && !jaNaFabrica) {
    return { kind: 'reenviar' };
  }
  return { kind: 'nenhuma' };
}

/** O robô não passa de poucos minutos por pedido; 15 é o prazo que o banco também exige para "A fábrica não recebeu". */
export const MINUTOS_ENVIO_PRESO = 15;

/** Decide só se a TELA oferece a saída; quem confere o prazo de verdade é o servidor. Sem carimbo legível, não oferece. */
export function envioPreso(
  p: { status_envio_portal: StatusEnvioPortal | null | undefined; atualizado_em?: string | null },
  agora: number = Date.now(),
): boolean {
  if (p.status_envio_portal !== 'enviando_portal' || !p.atualizado_em) return false;
  return agora - Date.parse(p.atualizado_em) > MINUTOS_ENVIO_PRESO * 60_000;
}

// A recusa DEFINITIVA do portal não escreve o `status` do pedido: `recusarPreBrowserless` (e a
// classificação pós-Browserless) grava só `status_envio_portal='erro_nao_retentavel'`, e o pedido segue
// `aprovado_aguardando_disparo`. Até 2026-09-06 a ÚNICA ação oferecida aqui era "Forçar reenvio", que
// repete a MESMA recusa — o comprador ficava sem saída pela tela (achado P1 do challenge Codex
// retroativo do #2198; em prod o pedido #2388 ficou 3 dias travado assim, por `Grupo errado`).
//
// Política decidida pelo founder (2026-09-06): **cancelar + o ciclo regrava**. NÃO reabrir para
// `pendente_aprovacao` (é a reabertura que a §3.3.3 do #2187 propõe proibir no banco) e NÃO liberar
// edição de item de pedido aprovado (achado P0-A do mesmo PR). A saída vale para TODO motivo de recusa,
// inclusive os que editar quantidade não consertaria — `reposicao.md` já mandava cancelar no grupo
// errado ("não existe ação de recompor/dividir pedido").
//
// Precisão > recall: o cancelamento só é OFERECIDO onde é a saída certa. Oferecer onde ela não resolve
// é pior que não oferecer nada — vira a segunda saída falsa em cima da primeira.
//  - Só `erro_nao_retentavel`: `erro_retentavel` o motor `sayerlack-retry-orfaos` drena sozinho, e os
//    conciliáveis (`aceito_portal_sem_protocolo`/`indeterminado_requer_conciliacao`) podem ter PO no
//    fornecedor — ali a ordem é conciliar ANTES, e cancelar criaria compra órfã.
//  - Só com o `status` na allowlist HUMANA: em `disparado` existe PO real no Omie.
// Isto decide apenas o que a TELA oferece. O guard que vale é o do servidor: `rejeitarPedidos` relê o
// status do banco e a RPC `cancelar_pedido_sugerido` tem a allowlist própria (lição do #2204 — gate de
// cliente sobre `status` velho não é guard).
export function podeCancelarPorRecusaDefinitiva(p: {
  status: string | null | undefined;
  status_envio_portal: StatusEnvioPortal | null | undefined;
}): boolean {
  return p.status_envio_portal === 'erro_nao_retentavel' && podeCancelarPeloHumano(p.status);
}

/* ─── Ação primária da linha na fila "Precisam de atenção" ─── */
//
// Até 2026-10 a linha só oferecia "Disparar"/"Re-disparar", e a saída da recusa definitiva
// (`podeCancelarPorRecusaDefinitiva`) ficava escondida no drawer do portal. Caso real: #3169
// (aprovado + erro_nao_retentavel por GRUPO_LEADTIME_MISMATCH) ficou 11 dias na fila, com o alerta
// `reposicao_portal_humano` disparando, enquanto o ciclo seguinte (#3174) já tinha recomprado 10 dos
// 13 itens — o motor exclui esse pedido-fantasma do `em_transito`. Ali "Disparar" é a ação ERRADA:
// o pré-claim rebaixa o erro terminal para `pendente_envio_portal` e reenvia os mesmos itens (nada
// deduplica entre pedidos); no melhor caso repete a recusa.
//
// Por isso: com `erro_nao_retentavel` a linha NUNCA oferece disparo. O "Forçar reenvio" (para motivo
// de CADASTRO já corrigido) continua no drawer, admin-only e com confirmação — de propósito longe da
// linha. Aprovado → Cancelar direto na linha; `falha_envio` + erro_nao_retentavel → só o drawer.
export type AcaoLinhaAtencao = 'override' | 'cancelar' | 'conferir' | 'disparar' | 'nenhuma';

export function acaoLinhaAtencao(
  p: {
    status: string;
    status_envio_portal: StatusEnvioPortal | null | undefined;
    resposta_canal: { gate?: unknown; [key: string]: unknown } | null | undefined;
    disparo_claim_em?: string | null;
  },
  podeOverride: boolean,
  /** Os itens já estão em pedido mais novo (ver ./falha-recomprada): nenhum disparo, nem o do mínimo — só cancelar. */
  recomprado = false,
): AcaoLinhaAtencao {
  // Com disparo sem desfecho o banco recusa cancelar: antes, consultar o Omie. Se ele negar o PO, a pendência se encerra.
  if (recomprado && p.disparo_claim_em) return 'conferir';
  if (recomprado) return 'cancelar';
  if (p.status_envio_portal === 'erro_nao_retentavel') {
    return podeCancelarPorRecusaDefinitiva(p) ? 'cancelar' : 'nenhuma';
  }
  if (podeOverride && ehGateMinimoFaturamento(p)) return 'override';
  if (p.status === 'aprovado_aguardando_disparo' || p.status === 'falha_envio') return 'disparar';
  return 'nenhuma';
}

/* ─── "Precisa de atenção" — fila cross-ciclo (Fase 3 · 3c) ─── */
//
// Pedidos que EXIGEM ação humana, em QUALQUER ciclo (a lista "ciclo de hoje" não
// pega pedido travado de ciclo passado). Dois grupos:
//
//  - status='falha_envio' → o disparo ao Omie falhou (motivo em resposta_canal.erro).
//    Precisa re-disparar ou corrigir (ex.: SKU sem custo).
//  - status_envio_portal em {aceito_portal_sem_protocolo, indeterminado_requer_conciliacao,
//    falha_envio_portal, erro_nao_retentavel} → conciliação (PO pode existir no
//    fornecedor) + falhas duras do portal (definitiva / sem retry automático).
//
// NÃO inclui pendente_envio_portal/enviando_portal (drenados pelo motor de retry +
// já vigiados pelo Sentinela — incluí-los falsearia pedido em voo) nem erro_retentavel
// (o motor sayerlack-retry-orfaos re-tenta sozinho).
const STATUS_PORTAL_PRECISA_ATENCAO: ReadonlySet<StatusEnvioPortal> = new Set<StatusEnvioPortal>([
  'aceito_portal_sem_protocolo',
  'indeterminado_requer_conciliacao',
  'falha_envio_portal',
  'erro_nao_retentavel',
]);

// Predicado puro: o pedido precisa de ação humana? (usado pela fila cross-ciclo da
// tela de pedidos — o chip "⚠ N precisam de atenção").
export function pedidoPrecisaAtencao(p: {
  status: string;
  status_envio_portal: StatusEnvioPortal | null | undefined;
}): boolean {
  if (p.status === 'falha_envio') return true;
  return STATUS_PORTAL_PRECISA_ATENCAO.has((p.status_envio_portal ?? 'nao_aplicavel') as StatusEnvioPortal);
}

/* ─── Override do gate de mínimo de faturamento Sayerlack ─── */
//
// O gate [GATE-MIN-FATURAMENTO] da edge marca falha_envio + resposta_canal.gate=
// 'minimo_faturamento' quando um pedido Sayerlack fica abaixo da régua (R$3k = mínimo de
// faturamento do fornecedor; abaixo disso ele não fatura, o pedido fica parado lá). O botão
// "Re-disparar" re-bate no gate → loop sem saída. A exceção é o override consciente por
// pedido ("Disparar mesmo assim"), só pra gestor/master.
//
// Este predicado detecta SÓ esse estado: falha_envio cuja causa É o gate. Uma falha_envio
// por OUTRO motivo (SKU sem custo, qtde 0, erro do Omie) NÃO casa — oferecer override ali
// seria inútil (não há régua a pular) e mascararia o erro real.
export function ehGateMinimoFaturamento(p: {
  status: string;
  resposta_canal: { gate?: unknown; [key: string]: unknown } | null | undefined;
}): boolean {
  return p.status === 'falha_envio' && p.resposta_canal?.gate === 'minimo_faturamento';
}

/* ─── Partição da fila de atenção: ação real × barrado por mínimo (A′) ─── */
//
// A fila "precisa de atenção" mistura dois animais com risco money-path MUITO
// diferente:
//  - BENIGNO: falha_envio por gate de mínimo de faturamento Sayerlack (fornecedor
//    não fatura < R$3k). O pedido NÃO foi comprado e o motor re-sugere o SKU no
//    ciclo seguinte se ele seguir abaixo do ponto (ou o estoque normaliza). Não há
//    risco de compra-dupla — só de stockout silencioso. Vira RUÍDO vermelho que
//    acumula (o gate não dedup) e gera fadiga de alerta.
//  - AÇÃO REAL: conciliação de PO (aceito_portal_sem_protocolo / requer_conciliacao
//    — o pedido PODE já existir no fornecedor), falhas duras do portal, e qualquer
//    OUTRO falha_envio (SKU sem custo, qtde 0, erro do Omie).
//
// ⚠️ PORTAL VENCE SEMPRE (Codex xhigh, money-path): um pedido pode ser gate-mínimo
// E TAMBÉM estar em conciliação de portal. Recolhê-lo no balde benigno esconderia
// risco de comprar 2× no fornecedor. Só é benigno quem é gate-mínimo E não tem
// NENHUM status_envio_portal de atenção.
export function ehAbaixoMinimoBenigno(p: {
  status: string;
  status_envio_portal: StatusEnvioPortal | null | undefined;
  resposta_canal: { gate?: unknown; [key: string]: unknown } | null | undefined;
  disparo_claim_em?: string | null;
}): boolean {
  return (
    ehGateMinimoFaturamento(p) &&
    // Disparo sem resposta do Omie segura a compra do item até alguém conferir: nunca é benigno.
    !p.disparo_claim_em &&
    !STATUS_PORTAL_PRECISA_ATENCAO.has((p.status_envio_portal ?? 'nao_aplicavel') as StatusEnvioPortal)
  );
}

// Particiona a fila (JÁ filtrada por pedidoPrecisaAtencao na query) em:
//  - vermelha: exige ação humana AGORA (alarme no topo conta ISTO).
//  - abaixoMinimo: barrado por mínimo do fornecedor, benigno (seção neutra recolhida).
// Nada some — a soma das duas é a lista de entrada.
export function particionarAtencao<T extends {
  status: string;
  status_envio_portal: StatusEnvioPortal | null | undefined;
  resposta_canal: { gate?: unknown; [key: string]: unknown } | null | undefined;
  disparo_claim_em?: string | null;
}>(lista: readonly T[]): { vermelha: T[]; abaixoMinimo: T[] } {
  const vermelha: T[] = [];
  const abaixoMinimo: T[] = [];
  for (const p of lista) (ehAbaixoMinimoBenigno(p) ? abaixoMinimo : vermelha).push(p);
  return { vermelha, abaixoMinimo };
}

// [FILA estoque-não-confirmado] Seleciona as linhas de supressão do ÚLTIMO recálculo do motor.
// A fila reflete o resultado do ÚLTIMO run (limpo OU não) — não o último run que TEVE supressão:
// reposicao_estoque_nao_confirmado_log só grava EXCEÇÕES, então um recálculo limpo pós-sync não deixa rastro
// e a mensagem "N fora da compra" grudava por até 24h. Ancoramos no run carimbado em reposicao_motor_run.
//  - marcador com suprimidos_n=0 (run limpo): seu run_id não tem linhas no log → retorna [] (a mensagem SOME). ← o fix
//  - marcador com supressões: retorna só as linhas daquele run.
//  - marcador AUSENTE (1º deploy, ainda não populou): fallback legado = run mais recente do log.
export function selecionarUltimoRunSuprimido<T extends { run_id: string | null }>(
  ultimoRunMotor: { run_id: string } | null | undefined,
  supLinhas: readonly T[],
): { runId: string | null; linhas: T[] } {
  const runId = ultimoRunMotor?.run_id ?? supLinhas[0]?.run_id ?? null;
  return { runId, linhas: runId ? supLinhas.filter((s) => s.run_id === runId) : [] };
}

/**
 * [GATE estoque-não-confirmado] contagem dos suprimidos de um run por CAMINHO (linha × grupo de equivalência) e por
 * CAUSA (só cold-start × retrato fora do sync). Motivos do log (CHECK em reposicao_estoque_nao_confirmado_log):
 * linha_seed_only · grupo_membro_seed_only · linha_retrato_fora_do_sync · grupo_membro_retrato_fora_do_sync.
 * Motivo desconhecido não entra em nenhuma fatia e é contado à parte, nunca somado como "linha" de mentira.
 */
export function contarSuprimidosPorMotivo(linhas: readonly { motivo: string | null }[]): {
  linha: number;
  grupo: number;
  retrato: number;
  desconhecido: number;
} {
  const r = { linha: 0, grupo: 0, retrato: 0, desconhecido: 0 };
  for (const { motivo } of linhas) {
    switch (motivo) {
      case 'linha_seed_only':
        r.linha++;
        break;
      case 'linha_retrato_fora_do_sync':
        r.linha++;
        r.retrato++;
        break;
      case 'grupo_membro_seed_only':
        r.grupo++;
        break;
      case 'grupo_membro_retrato_fora_do_sync':
        r.grupo++;
        r.retrato++;
        break;
      default:
        r.desconhecido++;
    }
  }
  return r;
}

/* ─── Split (PR5) — esconder o pai da lista ─── */
//
// Quando um pedido grande é dividido em chunks, o PAI vira status='split_em_filhos':
// não tem mais itens próprios nem ação útil, e seu valor_total é a SOMA dos filhos.
// Exibir o pai E os N filhos dobra o "valor do ciclo" e polui a lista. Os FILHOS
// (status normal, com os itens reais + split_lote/split_total) é que ficam visíveis.
//
// Predicados PUROS (a página filtra a lista renderizada E os totais com eles).
export function ehPaiSplit(p: { status: string }): boolean {
  return p.status === 'split_em_filhos';
}

// Remove os pais de split de uma lista (mantém os filhos). Usar tanto pro render
// quanto pro cálculo de valor/contagem do ciclo — consistente em todo lugar.
export function pedidosVisiveis<T extends { status: string }>(lista: readonly T[]): T[] {
  return lista.filter((p) => !ehPaiSplit(p));
}

/* ─── Partição do ciclo de hoje: ativos × terminais ─── */
//
// A geração só apaga 'pendente_aprovacao'; o que já virou terminal (cancelado pelo
// humano, cancelado vazio, ou expirado por falta de aprovação) fica como fantasma no
// ciclo de hoje. A lista principal mostra só os ATIVOS; os terminais vão pro
// "Histórico de hoje" recolhido. Pura organização de UI — nada some do banco.
export const STATUS_TERMINAIS_CICLO: ReadonlySet<string> = new Set([
  'cancelado',
  'cancelado_humano',
  'expirado_sem_aprovacao',
]);

export function ehTerminalCiclo(p: { status: string }): boolean {
  return STATUS_TERMINAIS_CICLO.has(p.status);
}

// Particiona a lista do ciclo (JÁ sem pais de split — chamar sobre pedidosVisiveis)
// em ativos (lista principal) e historico (terminais, recolhido). Ordem preservada.
export function particionarCicloHoje<T extends { status: string }>(
  lista: readonly T[],
): { ativos: T[]; historico: T[] } {
  const ativos: T[] = [];
  const historico: T[] = [];
  for (const p of lista) (ehTerminalCiclo(p) ? historico : ativos).push(p);
  return { ativos, historico };
}

/* ─── Portal B2B status meta ─── */
export const portalStatusMeta: Record<StatusEnvioPortal, { label: string; className: string }> = {
  nao_aplicavel: { label: '—', className: 'bg-muted text-muted-foreground border-border' },
  pendente_envio_portal: { label: 'Aguardando envio', className: 'bg-status-info/15 text-status-info border-status-info/30' },
  enviando_portal: { label: 'Enviando…', className: 'bg-status-info/20 text-status-info border-status-info/40 animate-pulse' },
  erro_retentavel: { label: 'Retentável', className: 'bg-status-info/15 text-status-info border-status-info/30' },
  enviado_portal: { label: '✓ Enviado', className: 'bg-status-success/15 text-status-success border-status-success/30' },
  sucesso_portal: { label: '✓ Enviado', className: 'bg-status-success/15 text-status-success border-status-success/30' },
  aceito_portal_sem_protocolo: { label: 'Sem protocolo', className: 'bg-status-warning/15 text-status-warning border-status-warning/30' },
  indeterminado_requer_conciliacao: { label: 'Requer conciliação', className: 'bg-status-warning/15 text-status-warning border-status-warning/30' },
  falha_envio_portal: { label: 'Falha', className: 'bg-destructive/15 text-destructive border-destructive/30' },
  erro_nao_retentavel: { label: 'Falha definitiva', className: 'bg-destructive/15 text-destructive border-destructive/30' },
};
