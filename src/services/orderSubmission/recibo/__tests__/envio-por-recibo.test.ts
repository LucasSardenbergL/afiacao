// 2.2 · PR-B3 — prova do desenho v2 §6 do lado do FRONT: o submit até as 3 saídas (cupom, tela, WhatsApp) com um
// servidor e um ERP SIMULADOS. O ERP retém documentos por (conta, chave) mesmo quando a resposta se perde, e conta
// documentos criados. A conferência corpo × recibo usa os comparadores REAIS da edge (importados de
// supabase/functions): se o front montar as linhas diferente do corpo, a edge simulada recusa como a real.
import { describe, it, expect, vi, beforeEach } from 'vitest';
import type { User } from '@supabase/supabase-js';

import { itensConferemComRecibo } from '../../../../../supabase/functions/_shared/recibo-conta';
import { rotuloCorItem as rotuloCorEdge } from '../../../../../supabase/functions/omie-vendas-sync/o-que-vai-ao-omie';
import { itensOsConferemComRecibo } from '../../../../../supabase/functions/omie-sync/recibo-os';
import { centavosDaLinhaExata } from '@/lib/pedido/centavos';

vi.mock('@/services/omieService', () => ({ syncOrderToOmie: vi.fn() }));
vi.mock('../../helpers', async (importOriginal) => {
  const actual = await importOriginal<typeof import('../../helpers')>();
  return {
    ...actual,
    formatCustomerAddress: vi.fn().mockReturnValue('Rua X, 1'),
    resolveCustomerPhone: vi.fn().mockResolvedValue('11999999999'),
    findParcelaDesc: vi.fn().mockReturnValue(''),
  };
});
vi.mock('@/lib/logger', () => ({ logger: { info: vi.fn(), error: vi.fn(), critical: vi.fn(), warn: vi.fn() } }));

import { submitOrder } from '../../submitOrder';
import { bloqueioSemPv, esquecerAvisosMostrados, gravarVistosDepoisDeMostrar, type PaginaVisivel } from '../fluxo';
import type { ReciboLido } from '../estado';
import { syncOrderToOmie } from '@/services/omieService';
import type { SubmitClient, SubmitOrderParams, SubmitOrderResult } from '../../types';
import type { OmieCustomer, ProductCartItem, ServiceCartItem } from '@/hooks/unifiedOrder/types';

type Conta = 'oben' | 'colacor' | 'afiacao';
interface Linha { codigo: string | null; descricao: string | null; quantidade: number; unitario: number | null; desconto: number; cor: string | null; x: Record<string, string> }
interface Recibo {
  id: string; account: Conta; estado: string; marca: string; linhas: Linha[];
  erp_id: number | null; erp_numero: string | null; valor_observado: number | null;
  total_enviado: number | null; total_completo: boolean; confirmada_em: string | null;
}
type ModoEdge = 'ok' | 'perde_resposta' | 'erp_valor_outro' | 'credito_com_documento'
  // B12: a edge RESPONDE o bloqueio ANTES do IncluirPedido (nada despachado); `_despachada`: a tentativa já estava
  // despachada (a reconciliação não achou e a edge caiu nos gates); `bloqueio_estranho`: blocked desconhecido.
  | 'bloqueio_credito' | 'bloqueio_atp' | 'bloqueio_tint' | 'bloqueio_credito_despachada' | 'bloqueio_estranho';

/** Servidor + ERP simulados. `preparar_envio` espelha as decisões de M1:660-705 (marca = linhas + condições). */
class Simulado {
  recibos = new Map<Conta, Recibo>();
  erp = new Map<string, { numero: string; valor: number | null }>();
  documentosCriados = 0;
  chamadasEdge = 0;
  rpcs: string[] = [];
  argsRpc: Array<[string, Record<string, unknown>]> = [];
  decisaoAbrir: 'criado' | 'legado' | 'legado_com_id' | 'dois_caminhos' = 'criado';
  leiturasRecibo = 0;
  modo: Partial<Record<Conta, ModoEdge>> = {};
  valorErp: Partial<Record<Conta, number>> = {};
  falhaReleitura = false;
  falhaReciboVivo = false;
  /** B5: o que a edge `resolver_recibo` responde; `sem_efeito` tira a tentativa do caminho (o preparo cria outra). */
  resolucao: { resultado: string; estado?: string; mensagem?: string | null } | 'erro' = { resultado: 'sem_efeito', estado: 'sem_efeito', mensagem: null };
  resolvidos: string[] = [];
  /** B8: a linha de sales_orders por conta (o reenvio do MESMO checkout a acha por pedido_por_checkout) e cada UPDATE. */
  linhaSo = new Map<string, { id: string; items: unknown; subtotal: number; total: number }>();
  atualizacoesSo: Array<{ id: string; campos: Record<string, unknown>; edgeAntes: number }> = [];
  falhaGravarCarrinho = false;
  /** B8: tentativas de pedidos ANTERIORES (outro rascunho); o abrir devolve pendente_anterior com estes ids uma vez. */
  anteriores = new Map<string, Recibo>();
  abrirPendentes: string[] | null = null;
  /** B9: a ciência gravada no SERVIDOR por tentativa anterior (pendente devolvido, envelope avisado, envelope ciente) e
   *  as tentativas anteriores de um pedido pela metade (rascunho aberto) com o que ficou faltando. */
  ciencia = new Map<string, { pendente: boolean; avisado?: string; ciente?: string }>();
  metade = new Map<string, string[]>();
  falhaCiente = false;
  /** B10: o visto gravado pela tela (recibo_visto) e as tentativas anteriores de pedido ENCERRADO há < 24h. */
  vistos = new Set<string>();
  encerradoRecente = new Set<string>();
  falhaVisto = false;
  /** B11: a marca "a tela mostrou sem desfecho final" (recibo_pendente_mostrado), por recibo, na ordem. */
  pendentesMostrados: string[] = [];
  falhaPendente = false;
  /** B8: resolução por recibo (sobrepõe `resolucao`). */
  resolucaoPor = new Map<string, { resultado: string; estado?: string; mensagem?: string | null }>();
  private seq = 0;

  totalDe(linhas: Linha[]): number | null {
    if (linhas.some((l) => l.unitario === null)) return null;
    return linhas.reduce((s, l) => s + centavosDaLinhaExata(l.quantidade, l.unitario as number, l.desconto), 0) / 100;
  }

  preparar(a: { p_account: Conta; p_linhas: Linha[]; p_condicoes: unknown }) {
    const marca = JSON.stringify({ l: [...a.p_linhas].map((l) => JSON.stringify(l)).sort(), c: a.p_condicoes });
    const o = this.recibos.get(a.p_account);
    if (o) {
      const decisao = o.estado === 'confirmada' && o.marca === marca ? 'ja_enviado'
        : o.estado === 'confirmada' || o.estado === 'divergente' ? 'ja_enviado_diverge'
          : o.marca !== marca ? 'resolver_antes' : 'reenviar_mesma';
      return { decisao, account: a.p_account, recibo_id: o.id, estado: o.estado };
    }
    const total = this.totalDe(a.p_linhas);
    const r: Recibo = {
      id: `rec-${a.p_account}-${++this.seq}`, account: a.p_account, estado: 'aberta', marca, linhas: a.p_linhas,
      erp_id: null, erp_numero: null, valor_observado: null, total_enviado: total, total_completo: total !== null, confirmada_em: null,
    };
    this.recibos.set(a.p_account, r);
    return { decisao: 'enviar', account: a.p_account, recibo_id: r.id, estado: 'aberta' };
  }

  /** O ERP: um documento por (conta, recibo). Reenvio da mesma chave devolve o MESMO (nunca 2º documento). */
  despachar(conta: Conta, reciboId: string): Recibo {
    const r = [...this.recibos.values()].find((x) => x.id === reciboId)!;
    const chave = `${conta}|${reciboId}`;
    let doc = this.erp.get(chave);
    if (!doc) {
      this.documentosCriados++;
      const valor = this.valorErp[conta] ?? r.total_enviado;
      doc = { numero: conta === 'afiacao' ? `OS-${this.documentosCriados}` : `${1000 + this.documentosCriados}`, valor };
      this.erp.set(chave, doc);
    }
    r.erp_id = 900 + this.documentosCriados;
    r.erp_numero = doc.numero;
    r.valor_observado = doc.valor;
    if (!r.total_completo) r.estado = 'despachada';
    else if (doc.valor !== null && Math.round(doc.valor * 100) === Math.round((r.total_enviado as number) * 100)) {
      r.estado = 'confirmada';
      r.confirmada_em = '2026-12-05T14:03:00-03:00';
    } else r.estado = 'divergente';
    return r;
  }

  cliente(): SubmitClient {
    const from = vi.fn((tabela: string) => {
      if (tabela === 'omie_products') {
        return { select: () => ({ in: (_c: string, ids: string[]) => Promise.resolve({ data: ids.map((id) => ({ id, ativo: true })), error: null }) }) };
      }
      if (tabela === 'sales_orders') {
        return {
          insert: (row: { account: string; items: unknown; subtotal: number; total: number }) => ({ select: () => ({ single: () => {
            this.linhaSo.set(row.account, { id: `so-${row.account}`, items: row.items, subtotal: row.subtotal, total: row.total });
            return Promise.resolve({ data: { id: `so-${row.account}` }, error: null });
          } }) }),
          // B8: o reuso da linha (ensureSalesOrderRow) e a gravação do carrinho (gravarCarrinhoDoEnvio). O gatilho
          // sales_orders_itens_respeitam_recibo é emulado: itens diferentes com a tentativa despachada/terminal → 23514.
          update: (campos: Record<string, unknown>) => ({ eq: (_c: string, id: string) => ({ is: () => ({ select: () => {
            this.atualizacoesSo.push({ id, campos, edgeAntes: this.chamadasEdge });
            const conta = id.replace(/^so-/, '');
            const linha = this.linhaSo.get(conta);
            if (!linha) return Promise.resolve({ data: [], error: null });
            const mexeCarrinho = 'items' in campos || 'subtotal' in campos;
            if (mexeCarrinho && this.falhaGravarCarrinho) return Promise.resolve({ data: null, error: { code: '57014', message: 'timeout' } });
            const r = this.recibos.get(conta as Conta);
            if (mexeCarrinho && r && ['despachada', 'confirmada', 'divergente'].includes(r.estado)
                && JSON.stringify(campos.items ?? linha.items) !== JSON.stringify(linha.items)) {
              return Promise.resolve({ data: null, error: { code: '23514', message: 'SALES_ORDER_ITENS_RECIBO: ...' } });
            }
            Object.assign(linha, campos);
            return Promise.resolve({ data: [{ id }], error: null });
          } }) }) }),
        };
      }
      if (tabela === 'pedido_recibo_conta') {
        return {
          select: () => ({
            eq: (coluna: string, id: string) => coluna === 'rascunho_id' ? {
              // Recibo vivo da conta (recusa): eq(account).neq(estado).order(seq).limit(1).
              eq: (_a: string, conta: Conta) => ({ neq: () => ({ order: () => ({ limit: () => {
                if (this.falhaReciboVivo) return Promise.resolve({ data: null, error: { message: 'boom' } });
                const r = this.recibos.get(conta);
                return Promise.resolve({ data: r && r.estado !== 'sem_efeito' ? [{ ...r, valor_observado: r.valor_observado === null ? null : String(r.valor_observado) }] : [], error: null });
              } }) }) }),
            } : ({
              maybeSingle: () => {
                this.leiturasRecibo++;
                if (this.falhaReleitura) return Promise.resolve({ data: null, error: { message: 'boom' } });
                const r = [...this.recibos.values()].find((x) => x.id === id) ?? this.anteriores.get(id);
                return Promise.resolve({ data: r ? { ...r, valor_observado: r.valor_observado === null ? null : String(r.valor_observado) } : null, error: null });
              },
            }),
          }),
        };
      }
      throw new Error(`tabela inesperada: ${tabela}`);
    });
    const rpc = vi.fn(async (nome: string, args: Record<string, unknown>) => {
      this.rpcs.push(nome);
      this.argsRpc.push([nome, args]);
      if (nome === 'pedido_por_checkout') {
        const linha = this.linhaSo.get(String(args.p_account));
        return { data: linha ? [{ id: linha.id, omie_pedido_id: null, pv_reconciliado: false, pv_consulta: null }] : [], error: null };
      }
      if (nome === 'abrir_ou_retomar_rascunho' && this.abrirPendentes) {
        const pendentes = this.abrirPendentes;
        this.abrirPendentes = null;
        for (const id of pendentes) this.ciencia.set(id, { ...this.ciencia.get(id), pendente: true });
        return { data: { decisao: 'indeterminado', rascunho_id: null, motivo: 'pendente_anterior', candidatos: ['ras-antigo'],
          pendentes: pendentes.map((recibo_id) => ({ recibo_id, account: 'oben', rascunho_id: 'ras-antigo', estado: 'despachada' })) }, error: null };
      }
      if (nome === 'abrir_ou_retomar_rascunho' && this.decisaoAbrir === 'legado') {
        return { data: { decisao: 'legado', rascunho_id: null, motivo: 'checkout_com_documento_legado' }, error: null };
      }
      if (nome === 'abrir_ou_retomar_rascunho' && this.decisaoAbrir === 'dois_caminhos') {
        return { data: { decisao: 'indeterminado', rascunho_id: null, motivo: 'checkout_legado_e_rascunho' }, error: null };
      }
      if (nome === 'abrir_ou_retomar_rascunho' && this.decisaoAbrir === 'legado_com_id') {
        return { data: { decisao: 'legado', rascunho_id: '11111111-2222-4333-8444-555555555555' }, error: null };
      }
      if (nome === 'abrir_ou_retomar_rascunho') {
        // B9_ANTERIOR, como o servidor: o anterior no Omie (pela metade, ou que foi pendente) para o envelope até a
        // MESMA chave voltar depois do aviso.
        const chave = String(args.p_chave_comando);
        const cands = [...this.anteriores.values()].filter((r) => (r.estado === 'confirmada' || r.estado === 'divergente')
          && !this.ciencia.get(r.id)?.ciente && (this.ciencia.get(r.id)?.pendente || this.metade.has(r.id)
            || (this.encerradoRecente.has(r.id) && !this.vistos.has(r.id))));
        if (cands.length > 0) {
          for (const r of cands) this.ciencia.set(r.id, { pendente: false, ...this.ciencia.get(r.id), avisado: chave });
          return { data: { decisao: 'indeterminado', rascunho_id: null, motivo: 'anterior_no_omie', candidatos: ['ras-antigo'],
            anteriores: cands.map((r) => ({ recibo_id: r.id, account: r.account, estado: r.estado, erp_numero: r.erp_numero, rascunho_id: 'ras-antigo', rascunho_aberto: this.metade.has(r.id) })),
            faltando: cands.flatMap((r) => (this.metade.get(r.id) ?? []).map((account) => ({ rascunho_id: 'ras-antigo', account }))) }, error: null };
        }
      }
      if (nome === 'ciente_do_anterior' && this.falhaCiente) return { data: null, error: { code: '42501', message: 'negado' } };
      if (nome === 'ciente_do_anterior') {
        // B9_CIENCIA, como o servidor: só o que foi avisado a ESTE envelope.
        let n = 0;
        for (const [id, c] of this.ciencia) if (c.avisado === String(args.p_chave_comando) && !c.ciente) { this.ciencia.set(id, { ...c, ciente: c.avisado }); n++; }
        return { data: n, error: null };
      }
      if (nome === 'recibo_visto' && this.falhaVisto) return { data: null, error: { code: '57014', message: 'timeout' } };
      if (nome === 'recibo_visto') {
        // B10_VISTO, como o servidor: só a tentativa terminal.
        const id = String(args.p_recibo_id);
        const r = [...this.recibos.values()].find((x) => x.id === id) ?? this.anteriores.get(id);
        if (!r || (r.estado !== 'confirmada' && r.estado !== 'divergente')) return { data: false, error: null };
        this.vistos.add(id);
        return { data: true, error: null };
      }
      if (nome === 'recibo_pendente_mostrado' && this.falhaPendente) return { data: null, error: { code: '57014', message: 'timeout' } };
      if (nome === 'recibo_pendente_mostrado') {
        // B11_PENDENTE_MOSTRADO, como o servidor: só PV que não é sem_efeito; grava o pendente_em do B9.
        const id = String(args.p_recibo_id);
        this.pendentesMostrados.push(id);
        const r = [...this.recibos.values()].find((x) => x.id === id) ?? this.anteriores.get(id);
        if (!r || r.account === 'afiacao' || r.estado === 'sem_efeito') return { data: false, error: null };
        this.ciencia.set(id, { ...this.ciencia.get(id), pendente: true });
        return { data: true, error: null };
      }
      if (nome === 'abrir_ou_retomar_rascunho') return { data: { decisao: 'criado', rascunho_id: '11111111-2222-4333-8444-555555555555', estado: 'aberto' }, error: null };
      if (nome === 'preparar_envio') return { data: this.preparar(args as never), error: null };
      throw new Error(`rpc inesperada: ${nome}`);
    });
    const invoke = vi.fn(async (_n: string, arg: { body: { action: string; account: Conta; items: never[]; recibo_id?: string } }) => {
      const b = arg.body;
      if (b.action === 'resolver_recibo') {
        this.resolvidos.push(b.recibo_id as string);
        const resolucao = this.resolucaoPor.get(b.recibo_id as string) ?? this.resolucao;
        if (resolucao === 'erro') return { data: null, error: { message: 'Edge Function returned a non-2xx status code' } };
        if (resolucao.resultado === 'sem_efeito') {
          for (const [conta, r] of this.recibos) if (r.id === b.recibo_id) { r.estado = 'sem_efeito'; this.recibos.delete(conta); }
          const ant = this.anteriores.get(b.recibo_id as string);
          if (ant) ant.estado = 'sem_efeito';
        } else if (resolucao.resultado === 'reconciliada' && resolucao.estado === 'confirmada') {
          // B8: a tentativa anterior estava no Omie — a reconciliação a confirma com o documento que existe.
          const r = [...this.recibos.values()].find((x) => x.id === b.recibo_id) ?? this.anteriores.get(b.recibo_id as string);
          if (r) Object.assign(r, { estado: 'confirmada', erp_id: 777, erp_numero: '777', valor_observado: r.total_enviado });
        }
        return { data: { success: true, recibo_id: b.recibo_id, ...resolucao }, error: null };
      }
      if (b.action !== 'criar_pedido') throw new Error(`ação inesperada ${b.action}`);
      this.chamadasEdge++;
      if (!b.recibo_id) return { data: { omie_numero_pedido: 'LEGADO' }, error: null };
      const r = [...this.recibos.values()].find((x) => x.id === b.recibo_id)!;
      // A edge REAL confere o corpo contra o recibo antes de qualquer efeito.
      if (!itensConferemComRecibo(b.items, r.linhas as never, rotuloCorEdge)) {
        return { data: null, error: { message: 'Envio recusado: os itens do pedido não são os do recibo' } };
      }
      const modo = this.modo[b.account];
      if (modo === 'bloqueio_credito_despachada') r.estado = 'despachada';
      if (modo === 'bloqueio_credito' || modo === 'bloqueio_credito_despachada') return { data: { blocked: 'credito', gate: {} }, error: null };
      if (modo === 'bloqueio_atp') {
        return { data: { blocked: 'atp', contexto: 'criacao', recusas: [{ omie_codigo_produto: 111, solicitado: 1, disponivel: 0, motivo: 'insuficiente' }] }, error: null };
      }
      if (modo === 'bloqueio_tint') return { data: { blocked: 'tint_preco', bloqueios: [] }, error: null };
      if (modo === 'bloqueio_estranho') return { data: { blocked: 'cfop_ambiguo' }, error: null };
      const depois = this.despachar(b.account, b.recibo_id);
      if (this.modo[b.account] === 'perde_resposta') return { data: null, error: { message: 'Failed to fetch' } };
      // B11: a edge devolve um erro ESPECÍFICO (crédito) com o documento já criado — a tela mostra "conferir no Omie".
      if (this.modo[b.account] === 'credito_com_documento') return { data: { blocked: 'credito', gate: {} }, error: null };
      if (depois.estado === 'divergente') return { data: null, error: { message: `PV ${depois.erp_id} vinculado, mas diverge do recibo` } };
      return { data: { omie_numero_pedido: depois.erp_numero, recibo_estado: depois.estado, valor_observado: depois.valor_observado }, error: null };
    });
    vi.mocked(syncOrderToOmie).mockImplementation(async (_orderId, orderData, _p, _a, _s, _as, reciboId) => {
      this.chamadasEdge++;
      if (!reciboId) return { success: true, omie_os: { nCodOS: 1, cNumOS: 'OS-LEGADO' } };
      const r = [...this.recibos.values()].find((x) => x.id === reciboId)!;
      if (!itensOsConferemComRecibo(orderData.items as never, r.linhas as never)) {
        return { success: false, error: 'Envio recusado: os serviços do pedido não são os do recibo' };
      }
      const depois = this.despachar('afiacao', reciboId);
      if (this.modo.afiacao === 'perde_resposta') return { success: false, error: 'Failed to fetch' };
      return { success: true, omie_os: { nCodOS: depois.erp_id as number, cNumOS: depois.erp_numero as string } };
    });
    return { from, rpc, functions: { invoke } } as unknown as SubmitClient;
  }
}

const customer = {
  codigo_cliente: 100, codigo_cliente_colacor: 200, codigo_cliente_afiacao: 300,
  codigo_vendedor: 5, codigo_vendedor_colacor: 6, razao_social: 'ACME LTDA', nome_fantasia: 'ACME', cnpj_cpf: '12345678000199',
} as OmieCustomer;

function produto(conta: 'oben' | 'colacor', q: number, u: number, id: string, extra: Record<string, unknown> = {}): ProductCartItem {
  return {
    type: 'product', account: conta, quantity: q, unit_price: u,
    product: { id, omie_codigo_produto: Number(id.replace(/\D/g, '')) || 111, codigo: id, descricao: `Item ${id}`, unidade: 'UN' },
    ...extra,
  } as unknown as ProductCartItem;
}
function servico(q: number, codigo: number, preco: number | null): ServiceCartItem & { _preco: number | null } {
  return {
    type: 'service', quantity: q, notes: '', photos: [],
    servico: { descricao: `Afiação ${codigo}`, omie_codigo_servico: codigo },
    userTool: { id: `t${codigo}`, tool_category_id: 'tc1', specifications: {} },
    _preco: preco,
  } as unknown as ServiceCartItem & { _preco: number | null };
}

function params(sim: Simulado, cart: Partial<SubmitOrderParams['cart']>, over: Partial<SubmitOrderParams> = {}): SubmitOrderParams {
  const c = { obenProductItems: [], colacorProductItems: [], serviceItems: [], ...cart } as SubmitOrderParams['cart'];
  const soma = (xs: ProductCartItem[]) => xs.reduce((s, x) => s + x.quantity * x.unit_price, 0);
  return {
    customer, customerUserId: 'cu-1', user: { id: 'vend-1' } as User,
    cart: c,
    subtotals: { oben: soma(c.obenProductItems), colacor: soma(c.colacorProductItems), service: 0 },
    volumes: { oben: 0, colacor: 0 },
    payment: { parcelaOben: '000', parcelaColacor: '000', afiacaoMethod: 'a_vista', formasPagamentoOben: [], formasPagamentoColacor: [] },
    delivery: { option: 'balcao', selectedAddress: undefined },
    meta: { notes: '', readyByDate: '', ordemCompra: '' },
    companyProfiles: {},
    defaultProductionAssigneeId: null,
    getServicePrice: (s: ServiceCartItem) => (s as ServiceCartItem & { _preco: number | null })._preco ?? 0,
    checkoutId: 'checkout-abc-123',
    origem: null,
    atendimentoId: null,
    supabase: sim.cliente(),
    reciboPorConta: true,
    ...over,
  } as SubmitOrderParams;
}

beforeEach(() => { vi.clearAllMocks(); });

/** As saídas: o cupom (printDataList) e a tela (lastOrderData, que também alimenta o WhatsApp — formatação coberta em src/utils/__tests__/whatsappShare.test.ts). */
function saidas(r: SubmitOrderResult) {
  return { cupom: r.printDataList, tela: r.lastOrderData! };
}


// B9: a memória da aba (avisos mostrados) não vaza de um cenário para outro.
beforeEach(() => esquecerAvisosMostrados());
describe('B3 · gate desligado: o legado não toca o recibo', () => {
  it('reciboPorConta=false: nenhuma RPC/leitura de recibo, corpo sem recibo_id, a orçar vai 0', async () => {
    const sim = new Simulado();
    const r = await submitOrder(params(sim, {
      obenProductItems: [produto('oben', 2, 10, 'p111')], serviceItems: [servico(1, 7, null)],
    }, { reciboPorConta: false }));
    expect(sim.rpcs).toEqual(['pedido_por_checkout']);
    expect(sim.leiturasRecibo).toBe(0);
    const invoke = (params(sim, {}).supabase as unknown as { functions: { invoke: unknown } });
    void invoke;
    const corpoOs = vi.mocked(syncOrderToOmie).mock.calls[0];
    expect(corpoOs[0]).toBe('checkout-abc-123');
    expect((corpoOs[1].items as unknown as Array<{ unitPrice: unknown }>)[0].unitPrice).toBe(0);
    expect(corpoOs[6]).toBeUndefined();
    expect(r.lastOrderData?.contasRecibo).toBeUndefined();
    expect(r.allConfirmed).toBe(true);
  });

  it('sem o parâmetro, vale o gate do front — LIGADO desde o B4b: o envio abre rascunho e prepara pelo recibo', async () => {
    const sim = new Simulado();
    const p = params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] });
    delete (p as { reciboPorConta?: boolean }).reciboPorConta;
    await submitOrder(p);
    expect(sim.rpcs).toContain('abrir_ou_retomar_rascunho');
    expect(sim.rpcs).toContain('preparar_envio');
  });

  it('autoatendimento (cliente) fica no legado mesmo com o recibo ligado', async () => {
    const sim = new Simulado();
    await submitOrder(params(sim, { serviceItems: [servico(1, 7, 10)] }, { isCustomerMode: true }));
    expect(sim.rpcs).not.toContain('abrir_ou_retomar_rascunho');
  });
});

describe('B4a · P1-4: checkout começado no legado termina no legado', () => {
  it('servidor devolve legado → PV e OS pelo checkout do ENVELOPE, sem preparar_envio nem recibo_id', async () => {
    const sim = new Simulado();
    sim.decisaoAbrir = 'legado';
    const r = await submitOrder(params(sim, {
      obenProductItems: [produto('oben', 2, 10, 'p111')], serviceItems: [servico(1, 7, 10)],
    }));
    expect(sim.rpcs).toEqual(['abrir_ou_retomar_rascunho', 'pedido_por_checkout']);
    expect(sim.argsRpc[1][1]).toMatchObject({ p_checkout_id: 'checkout-abc-123', p_account: 'oben' });
    expect(sim.leiturasRecibo).toBe(0);
    const corpoOs = vi.mocked(syncOrderToOmie).mock.calls[0];
    expect(corpoOs[0]).toBe('checkout-abc-123');
    expect(corpoOs[6]).toBeUndefined();
    expect(sim.documentosCriados).toBe(0);
    expect(r.lastOrderData?.contasRecibo).toBeUndefined();
    expect(r.allConfirmed).toBe(true);
  });

  it('legado COM rascunho_id é resposta malformada → recusa antes de qualquer insert (nunca adivinha o caminho)', async () => {
    const sim = new Simulado();
    sim.decisaoAbrir = 'legado_com_id';
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    expect(r.success).toBe(false);
    expect(r.errors[0]).toMatchObject({ step: 'recibo_rascunho' });
    expect(r.errors[0].message).toMatch(/decisão legado/);
    expect(sim.rpcs).toEqual(['abrir_ou_retomar_rascunho']);
    expect(sim.chamadasEdge).toBe(0);
  });
});

describe('B4a · revisão: rascunho primeiro, legado depois na mesma chave', () => {
  it('servidor devolve indeterminado/checkout_legado_e_rascunho → nada enviado, manda conferir no Omie', async () => {
    const sim = new Simulado();
    sim.decisaoAbrir = 'dois_caminhos';
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    expect(r.success).toBe(false);
    expect(r.errors[0].message).toMatch(/^Este pedido já foi enviado por dois caminhos/);
    expect(sim.rpcs).toEqual(['abrir_ou_retomar_rascunho']);
    expect(sim.chamadasEdge).toBe(0);
  });
});

describe('B3 · envio por recibo até as 3 saídas', () => {
  it('2×10,0026 + 1×9,9974 → R$ 30,01 (3.001 centavos) no cupom, na tela e no WhatsApp', async () => {
    const sim = new Simulado();
    const r = await submitOrder(params(sim, {
      obenProductItems: [produto('oben', 2, 10.0026, 'p111'), produto('oben', 1, 9.9974, 'p112')],
    }));
    const { cupom, tela } = saidas(r);
    expect(r.allConfirmed).toBe(true);
    expect(sim.documentosCriados).toBe(1);
    expect(cupom).toHaveLength(1);
    expect(cupom[0].total).toBe(30.01);
    expect(cupom[0].orderNumber).toBe('1001');
    expect(tela.total).toBe(30.01);
    expect(tela.contasRecibo?.[0].texto).toMatch(/^PV Oben 1001 — R\$\s30,01 confirmado no Omie$/);
  });

  it('100 × 7,1249 com a RESPOSTA PERDIDA → o recibo relido confirma 71.249 centavos, sem 2º documento', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'perde_resposta';
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 100, 7.1249, 'p111')] }));
    expect(r.allConfirmed).toBe(true);
    expect(r.errors.filter((e) => e.step.includes('oben'))).toEqual([]);
    expect(r.printDataList[0].total).toBe(712.49);
    expect(r.lastOrderData!.total).toBe(712.49);
    // retomada: o mesmo checkout reenviado = já enviado, sem chamar a edge nem criar documento
    const chamadas = sim.chamadasEdge;
    const r2 = await submitOrder({ ...params(sim, { obenProductItems: [produto('oben', 100, 7.1249, 'p111')] }), supabase: sim.cliente() });
    expect(sim.chamadasEdge).toBe(chamadas);
    expect(sim.documentosCriados).toBe(1);
    expect(r2.results).toEqual(['PV Oben 1001 (já enviado)']);
    expect(r2.lastOrderData!.contasRecibo?.[0].texto).toMatch(/^PV Oben 1001 — já enviado, confirmado em \d\d\/\d\d às \d\d:\d\d: R\$\s?712,49$/);
    expect(r2.printDataList[0].orderNumber).toBe('1001');
  });

  it('OS 2×10,121 → R$ 20,24 e 2×10,124 → R$ 20,25 (2.024 / 2.025 centavos)', async () => {
    for (const [preco, esperado] of [[10.121, 20.24], [10.124, 20.25]] as const) {
      const sim = new Simulado();
      const r = await submitOrder(params(sim, { serviceItems: [servico(2, 7, preco)] }));
      expect(r.allConfirmed).toBe(true);
      expect(r.printDataList[0].total).toBe(esperado);
      expect(r.lastOrderData!.total).toBe(esperado);
      expect(vi.mocked(syncOrderToOmie).mock.calls[0][0]).toBe('11111111-2222-4333-8444-555555555555');
    }
  });

  it('OS com serviço A ORÇAR: vai null (não 0) à edge e ao recibo; criada = "valor a confirmar", sem total inventado', async () => {
    const sim = new Simulado();
    const r = await submitOrder(params(sim, { serviceItems: [servico(1, 7, 25), servico(1, 8, null)] }));
    const item = (vi.mocked(syncOrderToOmie).mock.calls[0][1].items as unknown as Array<{ unitPrice: unknown }>);
    expect(item.map((i) => i.unitPrice)).toEqual([25, null]);
    expect([...sim.recibos.values()][0].linhas.map((l) => l.unitario)).toEqual([25, null]);
    expect(r.allConfirmed).toBe(true);
    const { cupom, tela } = saidas(r);
    expect(tela.contasRecibo?.[0].texto).toBe('OS de Afiação OS-1 — valor a confirmar');
    expect(tela.itensAOrcar).toBe(1);
    expect(tela.total).toBe(25);
    expect(cupom[0].items.map((i) => i.valorTotal)).toEqual([25, null]);
    expect(tela.items.map((i) => i.unitPrice)).toContain(null);
  });

  it('ERP com OUTRO valor (recibo divergente, a edge lança): sem cupom, "valor a confirmar" na tela (fonte do WhatsApp)', async () => {
    const sim = new Simulado();
    sim.valorErp.oben = 29.99;
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 3, 10, 'p111')] }));
    const { cupom, tela } = saidas(r);
    expect(r.allConfirmed).toBe(false);
    expect(cupom).toEqual([]);
    expect(r.errors.map((e) => e.step)).toEqual(['recibo_oben']);
    expect(tela.items[0]).toMatchObject({ unitPrice: null, valorAConfirmar: true });
    expect(tela.total).toBe(0);
    expect(tela.contasRecibo?.[0].texto).toBe('PV Oben 1001 — diverge do pedido: conferir no Omie');
    // Nenhum preço (nem o 30,00 do carrinho nem o 29,99 do ERP) sai na tela, que é a fonte do WhatsApp.
    expect(tela.items.every((i) => i.unitPrice === null && i.valorAConfirmar === true)).toBe(true);
  });

  it('vermelho × azul ao mesmo preço depois de confirmado → ja_enviado_diverge: a edge nem é chamada', async () => {
    const sim = new Simulado();
    const tint = (cor: string) => ({ tint_cor_id: cor, tint_nome_cor: cor === 'R1' ? 'VERMELHO' : 'AZUL' });
    await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 712.49, 'p111', tint('R1'))] }));
    const chamadas = sim.chamadasEdge;
    const r = await submitOrder({ ...params(sim, { obenProductItems: [produto('oben', 1, 712.49, 'p111', tint('A1'))] }), supabase: sim.cliente() });
    expect(sim.chamadasEdge).toBe(chamadas);
    expect(r.printDataList).toEqual([]);
    expect(r.errors[0].message).toContain('já está no Omie com o conteúdo de uma tentativa anterior');
    expect(r.lastOrderData!.items[0].valorAConfirmar).toBe(true);
  });

  it('a cor congelada no recibo é a que a edge real manda ao Omie (o comparador real aceita o corpo)', async () => {
    const sim = new Simulado();
    const r = await submitOrder(params(sim, {
      obenProductItems: [produto('oben', 1, 712, 'p111', { tint_cor_id: 'A1', tint_nome_cor: 'AZUL', product: { id: 'p111', omie_codigo_produto: 111, codigo: 'X', descricao: 'TINTA PU 405ML', unidade: 'UN' } })],
    }));
    expect(r.allConfirmed).toBe(true);
    expect([...sim.recibos.values()][0].linhas[0].cor).toBe('Cor: A1 - AZUL - 405ML');
  });

  it('recibo que não relê → pendente: nada de cupom nem de valor do carrinho', async () => {
    const sim = new Simulado();
    sim.falhaReleitura = true;
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 2, 10, 'p111')] }));
    expect(r.allConfirmed).toBe(false);
    expect(r.printDataList).toEqual([]);
    expect(r.errors.map((e) => e.step)).toEqual(['recibo_oben']);
    expect(r.lastOrderData!.total).toBe(0);
  });

  it('multi-conta: Oben confirma e Colacor diverge → só o cupom da Oben, com o valor do ERP', async () => {
    const sim = new Simulado();
    sim.valorErp.colacor = 1;
    const r = await submitOrder(params(sim, {
      obenProductItems: [produto('oben', 2, 10.0026, 'p111'), produto('oben', 1, 9.9974, 'p112')],
      colacorProductItems: [produto('colacor', 1, 50, 'p222')],
    }));
    expect(r.printDataList.map((p) => p.total)).toEqual([30.01]);
    expect(r.lastOrderData!.total).toBe(30.01);
    expect(r.lastOrderData!.contasRecibo?.map((c) => c.situacao)).toEqual(['confirmada', 'divergente']);
    expect(r.allConfirmed).toBe(false);
  });
});

describe('B3 · revisão independente (Caminho B): o recibo nunca apaga um desfecho da edge nem afirma ausência sem prova', () => {
  it('P1-1: OS a orçar que a edge diz CANCELADA (recibo despachada com documento) → o erro fica, conta pendente, sem cupom', async () => {
    const sim = new Simulado();
    const p = params(sim, { serviceItems: [servico(1, 7, null)] });
    vi.mocked(syncOrderToOmie).mockImplementation(async (_o, _d, _p, _a, _s, _as, reciboId) => {
      const d = sim.despachar('afiacao', reciboId as string);
      return { success: false, motivo: 'os_cancelada', omie_os: { cNumOS: d.erp_numero as string }, error: 'A OS foi CANCELADA no Omie' } as never;
    });
    const r = await submitOrder(p);
    expect(r.allConfirmed).toBe(false);
    expect(r.errors.some((e) => e.step === 'afiacao_os_cancelada')).toBe(true);
    expect(r.printDataList).toEqual([]);
    expect(r.lastOrderData!.contasRecibo?.[0].situacao).toBe('pendente');
  });

  it('P1-2: Colacor de produto acabado com a RESPOSTA PERDIDA → PV confirmado pelo recibo e aviso de OP (nunca silêncio)', async () => {
    const sim = new Simulado();
    sim.modo.colacor = 'perde_resposta';
    const item = produto('colacor', 1, 50, 'p222');
    (item.product as unknown as Record<string, unknown>).tipo_produto = '04';
    const r = await submitOrder(params(sim, { colacorProductItems: [item] }, { defaultProductionAssigneeId: 'resp-1' }));
    expect(r.allConfirmed).toBe(true);
    const avisos = r.errors.filter((e) => e.step === 'create_production_order');
    expect(avisos).toHaveLength(1);
    expect(avisos[0].message).toContain('NÃO foi criada');
  });

  it('P1-5: recusa (contas_mudaram) de uma conta JÁ confirmada numa tentativa anterior → nunca "não enviado"', async () => {
    const sim = new Simulado();
    await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    const p = params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] });
    const cli = p.supabase as unknown as { rpc: (n: string, a: unknown) => Promise<unknown> };
    const orig = cli.rpc;
    cli.rpc = async (n, a) => n === 'preparar_envio'
      ? { data: { decisao: 'indeterminado', motivo: 'contas_mudaram', account: 'oben' }, error: null }
      : orig(n, a);
    const r = await submitOrder(p);
    const texto = r.lastOrderData!.contasRecibo?.[0].texto ?? '';
    expect(texto).not.toContain('não enviado');
    expect(texto).toContain('já no Omie por tentativa anterior');
    expect(r.errors[0].message).toContain('já está no Omie por uma tentativa anterior');
    expect(r.allConfirmed).toBe(false);
  });

  it('P1-5: recusa sem recibo anterior → "não enviado" (prova de ausência); leitura que falha → manda conferir', async () => {
    for (const falha of [false, true]) {
      const sim = new Simulado();
      sim.falhaReciboVivo = falha;
      const p = params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] });
      const cli = p.supabase as unknown as { rpc: (n: string, a: unknown) => Promise<unknown> };
      const orig = cli.rpc;
      cli.rpc = async (n, a) => n === 'preparar_envio' ? { data: { decisao: 'conflito_cliente', motivo: 'x', account: 'oben' }, error: null } : orig(n, a);
      const texto = (await submitOrder(p)).lastOrderData!.contasRecibo?.[0].texto ?? '';
      if (falha) expect(texto).toContain('não consegui conferir tentativa anterior');
      else expect(texto).toMatch(/^PV Oben — não enviado$/);
    }
  });
});

describe('B5 · P1-1: a saída do resolver_antes e do contas_mudaram', () => {
  const linhasVazias = { p_account: 'oben' as const, p_linhas: [], p_condicoes: {} };
  const preparos = (sim: Simulado) => sim.rpcs.filter((n) => n === 'preparar_envio').length;

  it('resolver_antes → a edge resolve a tentativa anterior (sem_efeito) e o preparo repetido envia: um documento só', async () => {
    const sim = new Simulado();
    const antiga = sim.preparar(linhasVazias).recibo_id;   // tentativa anterior com OUTRO conteúdo, sem despacho
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    expect(sim.resolvidos).toEqual([antiga]);
    expect(preparos(sim)).toBe(2);
    expect(sim.documentosCriados).toBe(1);
    expect(r.allConfirmed).toBe(true);
  });

  it('resolução que não destrava → recusa com o motivo da edge, sem repetir o preparo nem chamar o envio', async () => {
    const sim = new Simulado();
    sim.preparar(linhasVazias);
    sim.resolucao = { resultado: 'despacho_em_voo', estado: 'despachada', mensagem: 'Uma tentativa anterior deste pedido ainda está em envio ao Omie. Aguarde 1 minuto e tente de novo.' };
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    expect(preparos(sim)).toBe(1);
    expect(sim.chamadasEdge).toBe(0);
    expect(r.errors[0].message).toContain('ainda não foi resolvida no Omie');
    expect(r.errors[0].message).toContain('Aguarde 1 minuto');
    expect(r.allConfirmed).toBe(false);
  });

  it('edge que falha ou resposta sem destravar (reconciliada mas despachada) → recusa, nunca "enviar"', async () => {
    for (const resolucao of ['erro', { resultado: 'reconciliada', estado: 'despachada', mensagem: null }] as const) {
      const sim = new Simulado();
      sim.preparar(linhasVazias);
      sim.resolucao = resolucao;
      const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
      expect(sim.chamadasEdge).toBe(0);
      expect(preparos(sim)).toBe(1);
      expect(r.errors[0].message).toMatch(resolucao === 'erro' ? /Não consegui conferir no Omie a tentativa anterior/ : /não saiu do caminho \(reconciliada\)/);
    }
  });

  it('contas_mudaram com bloqueio NÃO terminal → resolve cada um e repete o preparo; com bloqueio terminal → não resolve', async () => {
    for (const estado of ['aberta', 'confirmada']) {
      const sim = new Simulado();
      const p = params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] });
      const cli = p.supabase as unknown as { rpc: (n: string, a: unknown) => Promise<unknown> };
      const orig = cli.rpc;
      let primeira = true;
      cli.rpc = async (n, a) => {
        if (n === 'preparar_envio' && primeira) {
          primeira = false;
          sim.rpcs.push(n);
          return { data: { decisao: 'indeterminado', motivo: 'contas_mudaram', account: 'oben',
            bloqueios: [{ account: 'colacor', recibo_id: 'rec-colacor-antigo', estado }] }, error: null };
        }
        return orig(n, a);
      };
      const r = await submitOrder(p);
      if (estado === 'aberta') {
        expect(sim.resolvidos).toEqual(['rec-colacor-antigo']);
        expect(r.allConfirmed).toBe(true);
      } else {
        expect(sim.resolvidos).toEqual([]);
        expect(sim.chamadasEdge).toBe(0);
        expect(r.errors[0].message).toContain('PV Colacor já está no Omie por uma tentativa anterior deste pedido e não pode sair dele');
      }
    }
  });
});

describe('B8 · P1: o envelope em conflito só segue pelo recibo, e nunca abre um 2º pedido', () => {
  const carrinhoA = () => ({ obenProductItems: [produto('oben', 1, 10, 'p111')] });
  const carrinhoB = () => ({ obenProductItems: [produto('oben', 3, 10, 'p111')] });

  it('fora do recibo (gate desligado ou autoatendimento): o envelope em conflito volta à barreira antiga, nada é chamado', async () => {
    for (const over of [{ reciboPorConta: false }, { isCustomerMode: true }] as const) {
      const sim = new Simulado();
      // autoatendimento só leva serviço (produto barra antes, em outra validação)
      const carrinho = 'isCustomerMode' in over ? { serviceItems: [servico(1, 7, 10)] } : carrinhoB();
      const r = await submitOrder(params(sim, carrinho, { ...over, envelopeEmConflito: true }));
      expect(r.success).toBe(false);
      expect(r.errors[0].step).toBe('conflito_envelope');
      expect(sim.rpcs).toEqual([]);
      expect(sim.chamadasEdge).toBe(0);
      expect(vi.mocked(syncOrderToOmie)).not.toHaveBeenCalled();
    }
  });

  it('o servidor devolve legado (envelope começado antes da virada): o conflito NÃO segue pelo legado', async () => {
    const sim = new Simulado();
    sim.decisaoAbrir = 'legado';
    const r = await submitOrder(params(sim, carrinhoB(), { envelopeEmConflito: true }));
    expect(r.errors[0].step).toBe('conflito_envelope');
    expect(sim.rpcs).toEqual(['abrir_ou_retomar_rascunho']);
    expect(sim.chamadasEdge).toBe(0);
  });

  it('pelo recibo: a tentativa A (timeout) sem efeito provado → o carrinho B sai pelo MESMO rascunho, um documento só', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'perde_resposta';
    await submitOrder(params(sim, carrinhoA()));          // A: a edge criou e a resposta se perdeu
    const docsA = sim.documentosCriados;
    // A nunca chegou ao Omie neste cenário: a edge resolve como sem efeito.
    sim.erp.clear(); sim.documentosCriados = 0; sim.modo.oben = 'ok';
    const reciboA = sim.recibos.get('oben')!; reciboA.estado = 'despachada';
    const r = await submitOrder({ ...params(sim, carrinhoB(), { envelopeEmConflito: true }), supabase: sim.cliente() });
    expect(docsA).toBe(1);
    expect(sim.resolvidos).toEqual([reciboA.id]);
    expect(sim.documentosCriados).toBe(1);
    expect(r.allConfirmed).toBe(true);
    const abrir = sim.argsRpc.filter(([n]) => n === 'abrir_ou_retomar_rascunho').map(([, a]) => a.p_chave_comando);
    expect(new Set(abrir)).toEqual(new Set(['checkout-abc-123']));   // nunca outro checkout → nunca outra chave PV_
  });
});

describe('B8 · P1: envelope NOVO com pedido anterior sem conferência ("conferir e parar 1x")', () => {
  const anterior = (sim: Simulado, id = 'rec-antigo') => {
    sim.anteriores.set(id, {
      id, account: 'oben', estado: 'despachada', marca: 'x', linhas: [], erp_id: null, erp_numero: null,
      valor_observado: null, total_enviado: 10, total_completo: true, confirmada_em: null,
    });
    sim.abrirPendentes = [...(sim.abrirPendentes ?? []), id];
  };

  it('o anterior não chegou ao Omie (sem efeito) → confere, repete a abertura e segue com o pedido novo', async () => {
    const sim = new Simulado();
    anterior(sim);
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    expect(sim.resolvidos).toEqual(['rec-antigo']);
    expect(sim.rpcs.filter((n) => n === 'abrir_ou_retomar_rascunho')).toHaveLength(2);
    expect(sim.documentosCriados).toBe(1);
    expect(r.allConfirmed).toBe(true);
  });

  it('o anterior ESTAVA no Omie → para uma vez dizendo qual PV (o servidor decide, B9); nada é preparado nem enviado', async () => {
    const sim = new Simulado();
    anterior(sim);
    sim.resolucao = { resultado: 'reconciliada', estado: 'confirmada', mensagem: null };
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    expect(r.success).toBe(false);
    expect(r.errors[0]).toMatchObject({ step: 'recibo_anterior_no_omie' });
    expect(r.errors[0].message).toContain('já estava no Omie: Oben (PV 777)');
    expect(r.errors[0].message).toContain('se este é OUTRO pedido, envie de novo');
    expect(sim.rpcs).toEqual(['abrir_ou_retomar_rascunho', 'abrir_ou_retomar_rascunho']);
    expect(sim.chamadasEdge).toBe(0);
    // o 2º clique no MESMO envelope é a ciência: o pedido novo sai
    const r2 = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    expect(r2.allConfirmed).toBe(true);
    expect(sim.documentosCriados).toBe(1);
  });

  it('revisão #1: um anterior estava no Omie e OUTRO não destrava → o aviso cita os DOIS (o PV não some do aviso)', async () => {
    const sim = new Simulado();
    anterior(sim, 'rec-oben'); anterior(sim, 'rec-colacor');
    sim.resolucaoPor.set('rec-oben', { resultado: 'reconciliada', estado: 'confirmada', mensagem: null });
    sim.resolucaoPor.set('rec-colacor', { resultado: 'aguardar_omie', estado: 'despachada', mensagem: 'Aguarde alguns minutos.' });
    const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    expect(r.errors[0].message).toContain('já estava no Omie: Oben (PV 777)');
    expect(r.errors[0].message).toContain('Aguarde alguns minutos.');
    expect(sim.chamadasEdge).toBe(0);
  });

  it('a conferência não destrava (em voo, erro da edge) → nada sai, com o motivo; a abertura não é repetida', async () => {
    for (const resolucao of ['erro', { resultado: 'despacho_em_voo', estado: 'despachada', mensagem: 'Aguarde 1 minuto e tente de novo.' }] as const) {
      const sim = new Simulado();
      anterior(sim);
      sim.resolucao = resolucao;
      const r = await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
      expect(r.success).toBe(false);
      expect(r.errors[0].message).toMatch(/^Um pedido anterior deste cliente pode ter chegado ao Omie/);
      expect(r.errors[0].message).toMatch(resolucao === 'erro' ? /Não consegui conferir no Omie/ : /Aguarde 1 minuto/);
      expect(sim.rpcs).toEqual(['abrir_ou_retomar_rascunho']);
      expect(sim.chamadasEdge).toBe(0);
    }
  });
});

describe('B8 · P2: a linha de sales_orders só recebe o carrinho depois de o preparo decidir enviar', () => {
  const carrinhoA = () => ({ obenProductItems: [produto('oben', 1, 10, 'p111')] });
  const carrinhoB = () => ({ obenProductItems: [produto('oben', 3, 10, 'p111')] });
  const itensDaLinha = (sim: Simulado) => (sim.linhaSo.get('oben')!.items as Array<{ quantidade: number }>).map((i) => i.quantidade);

  it('tentativa A no Omie, carrinho B: a reconciliação confirma A e a linha FICA com os itens de A (o cupom lê a linha)', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'perde_resposta';
    await submitOrder(params(sim, carrinhoA()));
    const reciboA = sim.recibos.get('oben')!;
    reciboA.estado = 'despachada';                        // a leitura não confirmou: a tentativa ficou pendente
    sim.resolucao = { resultado: 'reconciliada', estado: 'confirmada', mensagem: null };
    sim.modo.oben = 'ok';
    const r = await submitOrder({ ...params(sim, carrinhoB(), { envelopeEmConflito: true }), supabase: sim.cliente() });
    expect(reciboA.estado).toBe('confirmada');
    expect(r.errors.some((e) => /já está no Omie com o conteúdo de uma tentativa anterior/.test(e.message))).toBe(true);
    expect(itensDaLinha(sim)).toEqual([1]);                // A, nunca B
    // revisão #6: NADA da linha muda antes do preparo (nem observação, data ou endereço da tentativa nova)
    expect(sim.atualizacoesSo).toEqual([]);
    expect(sim.documentosCriados).toBe(1);
    expect(r.printDataList).toEqual([]);
  });

  it('tentativa A sem efeito provado: o carrinho B é gravado ANTES de chamar a edge, e é o que vai ao Omie', async () => {
    const sim = new Simulado();
    await submitOrder(params(sim, carrinhoA(), { reciboPorConta: false }));   // linha nasce (legado não importa aqui)
    sim.preparar({ p_account: 'oben', p_linhas: [], p_condicoes: {} });        // tentativa anterior de outro conteúdo
    sim.chamadasEdge = 0;
    const r = await submitOrder({ ...params(sim, carrinhoB(), { envelopeEmConflito: true }), supabase: sim.cliente() });
    const gravacao = sim.atualizacoesSo.find((u) => 'items' in u.campos);
    expect(gravacao).toBeDefined();
    expect(gravacao!.edgeAntes).toBe(0);
    expect(gravacao!.campos).toMatchObject({ subtotal: 30, total: 30 });
    expect(itensDaLinha(sim)).toEqual([3]);
    expect(r.allConfirmed).toBe(true);
  });

  it('reenvio da MESMA tentativa (reenviar_mesma) e "já enviado": a linha não é regravada', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'perde_resposta';
    await submitOrder(params(sim, carrinhoA()));
    sim.recibos.get('oben')!.estado = 'despachada';
    sim.atualizacoesSo = [];
    await submitOrder({ ...params(sim, carrinhoA()), supabase: sim.cliente() });   // mesma marca → reenviar_mesma
    expect(sim.atualizacoesSo.some((u) => 'items' in u.campos)).toBe(false);
  });

  it('a gravação do carrinho falha → recusa, a edge não é chamada (o PV não sai com itens que a linha não tem)', async () => {
    const sim = new Simulado();
    await submitOrder(params(sim, carrinhoA(), { reciboPorConta: false }));
    sim.chamadasEdge = 0;
    sim.falhaGravarCarrinho = true;
    const r = await submitOrder({ ...params(sim, carrinhoB()), supabase: sim.cliente() });
    expect(sim.chamadasEdge).toBe(0);
    expect(r.errors.some((e) => /Não consegui gravar os itens do pedido antes de enviar/.test(e.message))).toBe(true);
    expect(r.allConfirmed).toBe(false);
  });
});

describe('B9 · o pedido anterior no Omie para UMA vez, e a parada sobrevive à aba', () => {
  const noOmie = (sim: Simulado, id: string, conta: Conta, pv: string) => {
    sim.anteriores.set(id, {
      id, account: conta, estado: 'confirmada', marca: 'x', linhas: [], erp_id: Number(pv), erp_numero: pv,
      valor_observado: 10, total_enviado: 10, total_completo: true, confirmada_em: '2026-12-09T10:00:00Z',
    });
  };
  const carrinho = { obenProductItems: [produto('oben', 1, 10, 'p111')] };

  it('achado 2: o resolver confirmou e a aba fechou → em OUTRO envelope o aviso volta; o 2º clique NESSE envelope segue', async () => {
    const sim = new Simulado();
    noOmie(sim, 'rec-antigo', 'oben', '4242');
    sim.ciencia.set('rec-antigo', { pendente: true });   // o servidor devolveu pendente_anterior antes de a aba fechar
    const r = await submitOrder(params(sim, carrinho, { checkoutId: 'checkout-outro-aparelho' }));
    expect(r.success).toBe(false);
    expect(r.errors[0].message).toContain('já estava no Omie: Oben (PV 4242)');
    expect(r.errors[0].message).not.toContain('ficou pela metade');
    expect(sim.chamadasEdge).toBe(0);
    const r2 = await submitOrder(params(sim, carrinho, { checkoutId: 'checkout-outro-aparelho' }));
    expect(r2.allConfirmed).toBe(true);
    expect(sim.documentosCriados).toBe(1);
  });

  it('achado 1: pedido pela metade → o aviso diz o que estava no Omie e o que não foi; nada sai no 1º clique', async () => {
    const sim = new Simulado();
    noOmie(sim, 'rec-oben', 'oben', '5151');
    sim.metade.set('rec-oben', ['colacor']);
    const r = await submitOrder(params(sim, carrinho));
    expect(r.success).toBe(false);
    expect(r.errors[0]).toMatchObject({ step: 'recibo_anterior_no_omie' });
    expect(r.errors[0].message).toContain('já estava no Omie: Oben (PV 5151)');
    expect(r.errors[0].message).toContain('Ele ficou pela metade: Colacor não foi.');
    expect(r.errors[0].message).toContain('se este é OUTRO pedido, envie de novo');
    expect(sim.rpcs).toEqual(['abrir_ou_retomar_rascunho']);
    expect(sim.chamadasEdge).toBe(0);
  });

  it('revisão B9 (P1-a/P2-a): sem o aviso MOSTRADO nesta aba (aba nova, recarga, resposta perdida), o mesmo envelope para de novo e nenhuma ciência sai', async () => {
    const sim = new Simulado();
    noOmie(sim, 'rec-oben', 'oben', '5151');
    sim.metade.set('rec-oben', ['colacor']);
    await submitOrder(params(sim, carrinho));
    esquecerAvisosMostrados();   // a aba recarregou
    const r = await submitOrder(params(sim, carrinho));
    expect(r.success).toBe(false);
    expect(r.errors[0].message).toContain('já estava no Omie: Oben (PV 5151)');
    expect(sim.rpcs).not.toContain('ciente_do_anterior');
    expect(sim.chamadasEdge).toBe(0);
    // agora esta aba mostrou: o próximo clique manda a ciência e segue
    const r3 = await submitOrder(params(sim, carrinho));
    expect(sim.rpcs.filter((n) => n === 'ciente_do_anterior')).toHaveLength(1);
    expect(r3.allConfirmed).toBe(true);
  });

  it('a ciência que falha não deixa nada sair', async () => {
    const sim = new Simulado();
    noOmie(sim, 'rec-oben', 'oben', '5151');
    sim.metade.set('rec-oben', ['colacor']);
    await submitOrder(params(sim, carrinho));
    sim.falhaCiente = true;
    const r = await submitOrder(params(sim, carrinho));
    expect(r.success).toBe(false);
    expect(r.errors[0].message).toContain('Não consegui registrar que você conferiu o pedido anterior');
    expect(sim.chamadasEdge).toBe(0);
  });

  it('o aviso a um envelope não vale para outro: K1 avisado, K2 para de novo', async () => {
    const sim = new Simulado();
    noOmie(sim, 'rec-oben', 'oben', '5151');
    sim.metade.set('rec-oben', ['colacor']);
    await submitOrder(params(sim, carrinho, { checkoutId: 'checkout-k1' }));
    const r = await submitOrder(params(sim, carrinho, { checkoutId: 'checkout-k2' }));
    expect(r.success).toBe(false);
    expect(sim.chamadasEdge).toBe(0);
  });
});

describe('B10 · o pedido confirmado que a tela não mostrou não vira 2º PV', () => {
  const carrinho = { obenProductItems: [produto('oben', 1, 10, 'p111')] };

  it('a conta confirmada que a tela mostra vai para a lista do visto — e o envio NÃO grava nada antes de a tela mostrar (A1)', async () => {
    const sim = new Simulado();
    const r = await submitOrder(params(sim, carrinho));
    expect(r.allConfirmed).toBe(true);
    expect(r.recibosParaVisto).toEqual([sim.recibos.get('oben')!.id]);
    expect(sim.rpcs).not.toContain('recibo_visto');
  });

  it('a conta divergente também (a tela mostra o PV no Omie e "não reenvie")', async () => {
    const sim = new Simulado();
    sim.valorErp.oben = 9.99;
    const r = await submitOrder(params(sim, carrinho));
    expect(sim.recibos.get('oben')!.estado).toBe('divergente');
    expect(r.recibosParaVisto).toEqual([sim.recibos.get('oben')!.id]);
  });

  it('a tela que mostrou "pendente" (releitura falhou) NÃO grava o visto — é o caso que o servidor tem de parar', async () => {
    const sim = new Simulado();
    sim.falhaReleitura = true;
    const r = await submitOrder(params(sim, carrinho));
    expect(r.allConfirmed).toBe(false);
    expect(sim.recibos.get('oben')!.estado).toBe('confirmada');   // a edge confirmou fora da vista
    expect(r.recibosParaVisto).toEqual([]);
  });

  it('a tela grava o visto só DEPOIS de mostrar (2 s), e a falha do visto não lança (o custo é um clique a mais)', async () => {
    vi.useFakeTimers();
    try {
      const sim = new Simulado();
      const r = await submitOrder(params(sim, carrinho));
      const cli = sim.cliente();
      gravarVistosDepoisDeMostrar(cli, r.recibosParaVisto, undefined, paginaFalsa('visible'));   // o default (2 s) é o que o hook usa
      await vi.advanceTimersByTimeAsync(1999);
      expect(sim.vistos.size).toBe(0);
      await vi.advanceTimersByTimeAsync(1);
      expect([...sim.vistos]).toEqual(r.recibosParaVisto);
      sim.falhaVisto = true;
      expect(() => gravarVistosDepoisDeMostrar(cli, ['rec-x'], 2000, paginaFalsa('visible'))).not.toThrow();
      await vi.advanceTimersByTimeAsync(2000);
      gravarVistosDepoisDeMostrar(cli, []);
      gravarVistosDepoisDeMostrar(cli, undefined);
    } finally {
      vi.useRealTimers();
    }
  });

  it('o pedido anterior que a tela não viu para o envelope novo UMA vez, com o PV; o 2º clique manda a ciência e segue', async () => {
    const sim = new Simulado();
    sim.anteriores.set('rec-nao-visto', {
      id: 'rec-nao-visto', account: 'oben', estado: 'confirmada', marca: 'x', linhas: [], erp_id: 6161, erp_numero: '6161',
      valor_observado: 10, total_enviado: 10, total_completo: true, confirmada_em: '2026-12-09T10:00:00Z',
    });
    sim.encerradoRecente.add('rec-nao-visto');
    const r1 = await submitOrder(params(sim, carrinho, { checkoutId: 'checkout-refeito' }));
    expect(r1.success).toBe(false);
    expect(r1.errors[0].step).toBe('recibo_anterior_no_omie');
    expect(r1.errors[0].message).toContain('já estava no Omie: Oben (PV 6161)');
    expect(sim.chamadasEdge).toBe(0);
    const r2 = await submitOrder(params(sim, carrinho, { checkoutId: 'checkout-refeito' }));
    expect(sim.rpcs.filter((n) => n === 'ciente_do_anterior')).toHaveLength(1);
    expect(r2.allConfirmed).toBe(true);
  });

  it('P3: a recusa por tentativa anterior JÁ no Omie leva o passo do aviso fixo (não some num toast comum)', async () => {
    const sim = new Simulado();
    await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    const r = await submitOrder({ ...params(sim, { obenProductItems: [produto('oben', 2, 10, 'p111')] }), supabase: sim.cliente() });
    const conta = r.errors.find((e) => e.step === 'recibo_oben');
    expect(conta?.message).toContain('já está no Omie por uma tentativa anterior');
    expect(r.errors).toContainEqual({ step: 'recibo_anterior_no_omie', message: conta!.message });
  });

  it('P3: a recusa SEM documento anterior (ausente provado) não liga o aviso fixo', async () => {
    const sim = new Simulado();
    const cli = sim.cliente() as unknown as { rpc: (n: string, a: unknown) => Promise<unknown> };
    const orig = cli.rpc;
    cli.rpc = async (n, a) => n === 'preparar_envio'
      ? { data: { decisao: 'conflito_cliente', motivo: 'x', account: 'oben' }, error: null } : orig(n, a);
    const r = await submitOrder({ ...params(sim, carrinho), supabase: cli as unknown as SubmitClient });
    expect(r.errors.some((e) => e.step === 'recibo_oben')).toBe(true);
    expect(r.errors.some((e) => e.step === 'recibo_anterior_no_omie')).toBe(false);
  });
});

/** Página falsa para o visto do B11: visibilidade controlada pelo teste. */
function paginaFalsa(inicial: DocumentVisibilityState) {
  const ouvintes = new Set<() => void>();
  const pagina = {
    visibilityState: inicial,
    addEventListener: (_t: string, f: () => void) => { ouvintes.add(f); },
    removeEventListener: (_t: string, f: () => void) => { ouvintes.delete(f); },
    mudar(v: DocumentVisibilityState) { pagina.visibilityState = v; for (const f of [...ouvintes]) f(); },
    ouvintes,
  };
  return pagina as unknown as PaginaVisivel & { mudar: (v: DocumentVisibilityState) => void; ouvintes: Set<() => void> };
}

describe('B11 · a conta mostrada como "pendente" não escapa pela janela', () => {
  const carrinho = { obenProductItems: [produto('oben', 1, 10, 'p111')] };

  it('a tela que mostra "pendente ERP" grava a marca do recibo ANTES de devolver (P2-1), e não grava visto', async () => {
    const sim = new Simulado();
    sim.falhaReleitura = true;
    const r = await submitOrder(params(sim, carrinho));
    const id = sim.recibos.get('oben')!.id;
    expect(r.allConfirmed).toBe(false);
    expect(sim.pendentesMostrados).toEqual([id]);
    expect(sim.ciencia.get(id)?.pendente).toBe(true);
    expect(r.recibosParaVisto).toEqual([]);
  });

  it('o pedido seguinte do mesmo cliente para pela marca, mesmo FORA da janela do não visto', async () => {
    const sim = new Simulado();
    sim.falhaReleitura = true;
    await submitOrder(params(sim, carrinho));
    // a edge confirmou fora da vista; dias depois o vendedor refaz com outro envelope (fora da janela: sem encerradoRecente)
    const rec = sim.recibos.get('oben')!;
    sim.recibos.delete('oben');
    sim.anteriores.set(rec.id, rec);
    sim.falhaReleitura = false;
    const r1 = await submitOrder(params(sim, carrinho, { checkoutId: 'checkout-segunda' }));
    expect(r1.success).toBe(false);
    expect(r1.errors[0].step).toBe('recibo_anterior_no_omie');
    const r2 = await submitOrder(params(sim, carrinho, { checkoutId: 'checkout-segunda' }));
    expect(r2.allConfirmed).toBe(true);
  });

  it('erro específico da edge com o documento criado ("conferir no Omie") também grava a marca, sem visto', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'credito_com_documento';
    const r = await submitOrder(params(sim, carrinho));
    const id = sim.recibos.get('oben')!.id;
    expect(sim.recibos.get('oben')!.estado).toBe('confirmada');
    expect(r.lastOrderData!.contasRecibo?.find((c) => c.account === 'oben')?.situacao).toBe('pendente');
    expect(sim.pendentesMostrados).toEqual([id]);
    expect(r.recibosParaVisto).toEqual([]);
  });

  it('a OS pendente NÃO grava a marca (B8/B9/B10/B11 são só PV)', async () => {
    const sim = new Simulado();
    sim.modo.afiacao = 'perde_resposta';
    sim.falhaReleitura = true;
    const r = await submitOrder(params(sim, { serviceItems: [servico(1, 7, null)] }));
    expect(r.lastOrderData!.contasRecibo?.[0].situacao).toBe('pendente');
    expect(sim.pendentesMostrados).toEqual([]);
  });

  it('a conta confirmada que a tela mostra NÃO grava a marca (o visto é que vale)', async () => {
    const sim = new Simulado();
    const r = await submitOrder(params(sim, carrinho));
    expect(r.allConfirmed).toBe(true);
    expect(sim.pendentesMostrados).toEqual([]);
  });

  it('a recusa com a tentativa anterior JÁ no Omie grava a marca dela (o ja_enviado_diverge do B10 era só toast)', async () => {
    const sim = new Simulado();
    await submitOrder(params(sim, { obenProductItems: [produto('oben', 1, 10, 'p111')] }));
    const id = sim.recibos.get('oben')!.id;
    const r = await submitOrder({ ...params(sim, { obenProductItems: [produto('oben', 2, 10, 'p111')] }), supabase: sim.cliente() });
    expect(r.errors).toContainEqual(expect.objectContaining({ step: 'recibo_anterior_no_omie' }));
    expect(sim.pendentesMostrados).toEqual([id]);
  });

  it('a recusa SEM documento anterior (ausente provado) não grava marca', async () => {
    const sim = new Simulado();
    const cli = sim.cliente() as unknown as { rpc: (n: string, a: unknown) => Promise<unknown> };
    const orig = cli.rpc;
    cli.rpc = async (n, a) => n === 'preparar_envio'
      ? { data: { decisao: 'conflito_cliente', motivo: 'x', account: 'oben' }, error: null } : orig(n, a);
    await submitOrder({ ...params(sim, carrinho), supabase: cli as unknown as SubmitClient });
    expect(sim.pendentesMostrados).toEqual([]);
  });

  it('a falha da marca não muda o envio (o fallback é o não visto, sem prazo desde o B12)', async () => {
    const sim = new Simulado();
    sim.falhaReleitura = true;
    sim.falhaPendente = true;
    const r = await submitOrder(params(sim, carrinho));
    expect(r.allConfirmed).toBe(false);
    expect(sim.pendentesMostrados).toHaveLength(0);
  });

  describe('P3-1: o visto só conta o tempo com a aba VISÍVEL', () => {
    it('aba em 2º plano não grava; ao voltar, grava 2 s depois', async () => {
      vi.useFakeTimers();
      try {
        const sim = new Simulado();
        const r = await submitOrder(params(sim, carrinho));
        const pagina = paginaFalsa('hidden');
        gravarVistosDepoisDeMostrar(sim.cliente(), r.recibosParaVisto, undefined, pagina);
        await vi.advanceTimersByTimeAsync(60_000);
        expect(sim.vistos.size).toBe(0);
        pagina.mudar('visible');
        await vi.advanceTimersByTimeAsync(1999);
        expect(sim.vistos.size).toBe(0);
        await vi.advanceTimersByTimeAsync(1);
        expect([...sim.vistos]).toEqual(r.recibosParaVisto);
        expect(pagina.ouvintes.size).toBe(0);
      } finally {
        vi.useRealTimers();
      }
    });

    it('sair da aba no meio dos 2 s zera o relógio', async () => {
      vi.useFakeTimers();
      try {
        const sim = new Simulado();
        const r = await submitOrder(params(sim, carrinho));
        const pagina = paginaFalsa('visible');
        gravarVistosDepoisDeMostrar(sim.cliente(), r.recibosParaVisto, undefined, pagina);
        await vi.advanceTimersByTimeAsync(1500);
        pagina.mudar('hidden');
        await vi.advanceTimersByTimeAsync(10_000);
        expect(sim.vistos.size).toBe(0);
        pagina.mudar('visible');
        await vi.advanceTimersByTimeAsync(1999);
        expect(sim.vistos.size).toBe(0);
        await vi.advanceTimersByTimeAsync(1);
        expect(sim.vistos.size).toBe(1);
      } finally {
        vi.useRealTimers();
      }
    });

    it('sem página (fora do navegador) não grava o visto', async () => {
      vi.useFakeTimers();
      try {
        const sim = new Simulado();
        const r = await submitOrder(params(sim, carrinho));
        gravarVistosDepoisDeMostrar(sim.cliente(), r.recibosParaVisto, 2000, undefined);
        await vi.advanceTimersByTimeAsync(10_000);
        expect(sim.vistos.size).toBe(0);
      } finally {
        vi.useRealTimers();
      }
    });
  });
});

describe('B12 · o bloqueio antes do Omie não grava "pendente" (P3: aviso falso no pedido seguinte)', () => {
  const carrinho = { obenProductItems: [produto('oben', 1, 10, 'p111')] };

  it.each([
    ['bloqueio_credito', 'bloqueio_credito_oben'],
    ['bloqueio_atp', 'bloqueio_atp_oben'],
    ['bloqueio_tint', 'bloqueio_tint_oben'],
  ] as const)('%s com a tentativa ainda aberta: NÃO grava a marca, nem visto, e nada foi ao Omie', async (modo, passo) => {
    const sim = new Simulado();
    sim.modo.oben = modo;
    const r = await submitOrder(params(sim, carrinho));
    expect(sim.recibos.get('oben')!.estado).toBe('aberta');
    expect(sim.documentosCriados).toBe(0);
    expect(r.allConfirmed).toBe(false);
    expect(r.errors.map((e) => e.step)).toContain(passo);
    expect(sim.pendentesMostrados).toEqual([]);
    expect(r.recibosParaVisto).toEqual([]);
  });

  it('o bloqueio de crédito na Colacor (aberta) também não grava a marca', async () => {
    const sim = new Simulado();
    sim.modo.colacor = 'bloqueio_credito';
    const r = await submitOrder(params(sim, { colacorProductItems: [produto('colacor', 1, 50, 'p222')] }));
    expect(r.errors.map((e) => e.step)).toContain('bloqueio_credito_colacor');
    expect(sim.pendentesMostrados).toEqual([]);
  });

  it('o bloqueio com a tentativa JÁ despachada (pode haver PV) segue gravando a marca', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'bloqueio_credito_despachada';
    await submitOrder(params(sim, carrinho));
    const id = sim.recibos.get('oben')!.id;
    expect(sim.recibos.get('oben')!.estado).toBe('despachada');
    expect(sim.pendentesMostrados).toEqual([id]);
  });

  it('o bloqueio com a releitura que FALHOU segue gravando a marca (sem prova de que não houve PV)', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'bloqueio_credito';
    sim.falhaReleitura = true;
    await submitOrder(params(sim, carrinho));
    expect(sim.pendentesMostrados).toEqual([sim.recibos.get('oben')!.id]);
  });

  it('o bloqueio DESCONHECIDO (não se sabe onde parou) segue gravando a marca', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'bloqueio_estranho';
    const r = await submitOrder(params(sim, carrinho));
    expect(r.errors.map((e) => e.step)).toContain('bloqueio_desconhecido_oben');
    expect(sim.pendentesMostrados).toEqual([sim.recibos.get('oben')!.id]);
  });

  it('o erro de crédito com o documento já criado ("conferir no Omie") segue gravando a marca (B11)', async () => {
    const sim = new Simulado();
    sim.modo.oben = 'credito_com_documento';
    await submitOrder(params(sim, carrinho));
    expect(sim.pendentesMostrados).toEqual([sim.recibos.get('oben')!.id]);
  });

  describe('bloqueioSemPv (a decisão pura)', () => {
    const aberta = { estado: 'aberta' } as unknown as ReciboLido;
    const credito = { step: 'bloqueio_credito_oben', message: 'x' };
    it('exige a releitura aberta E só bloqueio-antes-do-Omie da conta', () => {
      expect(bloqueioSemPv('oben', aberta, [credito])).toBe(true);
      expect(bloqueioSemPv('oben', aberta, [])).toBe(false);
      expect(bloqueioSemPv('oben', null, [credito])).toBe(false);
      expect(bloqueioSemPv('oben', { estado: 'despachada' } as unknown as ReciboLido, [credito])).toBe(false);
      expect(bloqueioSemPv('oben', aberta, [credito, { step: 'sync_oben_omie', message: 'Failed to fetch' }])).toBe(false);
      expect(bloqueioSemPv('oben', aberta, [{ step: 'bloqueio_desconhecido_oben', message: 'x' }])).toBe(false);
      // o bloqueio da OUTRA conta não prova nada sobre esta
      expect(bloqueioSemPv('oben', aberta, [{ step: 'bloqueio_credito_colacor', message: 'x' }])).toBe(false);
      expect(bloqueioSemPv('afiacao', aberta, [credito])).toBe(false);
    });
  });
});
