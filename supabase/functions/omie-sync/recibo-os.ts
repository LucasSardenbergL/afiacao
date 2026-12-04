// Caminho NOVO da OS de Afiação: envio a partir do RECIBO por conta (PR-A do 2.2, migration 20261203230000).
// Espelho do `omie-vendas-sync/recibo-pv.ts`, com as regras da OS do caminho antigo (`os-idempotente.ts`):
//   1. registrar_despacho (commit próprio; garante a reserva em afiacao_os_envio com a chave DO RECIBO) ANTES do
//      IncluirOS — falhou, nada vai ao Omie;
//   2. IncluirOS com a chave FIXA do recibo (v2 por order_id, ou a v1 da reserva antiga);
//   3. QUALQUER falha ou resposta que não prova a criação → ConsultarOS pela chave (o texto do "já cadastrado" da OS
//      não é conhecido): achou a NOSSA ativa → reconcilia; cancelada → nada confirmado; não achou → relança o ORIGINAL;
//   4. ConsultarOS de novo após a criação: o valor confirmado é o LIDO do ERP (nValorTotal), nunca o enviado;
//   5. confirmar_recibo: vínculo em afiacao_os_envio + veredito + total observado, numa transação só. Sem a RPC
//      (PGRST202) LANÇA — não há fallback legado para recibo (o deploy é migration → edge).
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { chaveDaLinha, decidirVeredito, lerOsOmie, type LinhaRecibo, mesmoMulticonjunto, type ReciboEnvio, type Veredito } from "../_shared/recibo-conta.ts";
import { inclusaoValida, lerConsultaOS } from "./chave-os.ts";

export interface ConfirmacaoOsArgs {
  p_recibo_id: string;
  p_despacho_id: string;
  p_erp_id: number;
  p_erp_numero: string;
  p_valor_observado: string | null;
  p_linhas_erp: unknown[] | null;
  p_prova: Record<string, unknown>;
  p_desfecho: "criado" | "duplicidade";
  p_omie_payload: Record<string, unknown> | null;
  p_omie_response: unknown;
}

export interface DepsReciboOs {
  registrarDespacho(reciboId: string): Promise<string>;
  concluirDespacho(despachoId: string, desfecho: "erro_transporte" | "recusado" | "duplicidade"): Promise<void>;
  incluirOS(payload: Record<string, unknown>): Promise<unknown>;
  consultarOS(chave: string): Promise<unknown>;
  confirmarRecibo(args: ConfirmacaoOsArgs): Promise<{ ok?: boolean; estado?: string; valor_observado?: number | string | null; total_enviado?: number | string | null }>;
  log?(m: string): void;
}

export interface DesfechoOsRecibo {
  nCodOS: number;
  cNumOS: string;
  estado: string;
  veredito_local: Veredito;
  valor_observado: number | string | null;
  reconciliada: boolean;
}

/** Os itens do pedido (o `orderData.items` que monta o payload) são os do recibo? Mesma tradução do
 *  `montarPayloadOS`: serviço com código compara pelo código; avulso, pela descrição (`category`). Sem preço
 *  (ausente ou 0) é "a orçar" dos dois lados — ausente ≠ zero só no TOTAL, que o recibo já marca incompleto. */
export function itensOsConferemComRecibo(
  itens: Array<{ omie_codigo_servico?: unknown; category?: unknown; quantity?: unknown; unitPrice?: unknown }>,
  linhas: LinhaRecibo[],
): boolean {
  const preco = (u: unknown) => (typeof u === "number" && u > 0 ? u : null);
  try {
    return mesmoMulticonjunto(
      itens.map((i) => {
        const cod = typeof i.omie_codigo_servico === "number" && i.omie_codigo_servico > 0 ? String(i.omie_codigo_servico) : null;
        return chaveDaLinha({ codigo: cod, descricao: cod ? null : String(i.category ?? ""), quantidade: Number(i.quantity), unitario: preco(i.unitPrice) }, true);
      }),
      linhas.map((l) => chaveDaLinha({ codigo: l.codigo, descricao: l.descricao, quantidade: l.quantidade, unitario: preco(l.unitario), desconto: l.desconto }, true)),
    );
  } catch {
    return false;
  }
}

export async function enviarOsPorRecibo(
  deps: DepsReciboOs,
  args: { recibo: ReciboEnvio; payload: Record<string, unknown> },
): Promise<DesfechoOsRecibo> {
  const { recibo, payload } = args;
  const chave = recibo.chave_externa;
  const cliente = Number(recibo.cliente_conta);
  const cab = (payload.Cabecalho ?? {}) as Record<string, unknown>;
  if (cab.cCodIntOS !== chave) throw new Error(`Payload com chave ${String(cab.cCodIntOS)} ≠ chave do recibo ${chave} — envio recusado.`);
  if (Number(cab.nCodCli) !== cliente) throw new Error(`Payload com cliente ${String(cab.nCodCli)} ≠ cliente do recibo ${cliente} — envio recusado.`);

  const despacho = await deps.registrarDespacho(recibo.id);
  const fechar = (d: "erro_transporte" | "duplicidade") =>
    deps.concluirDespacho(despacho, d).catch((e) => deps.log?.(`[recibo-os] concluir_despacho falhou: ${mensagemDeErro(e) ?? "sem mensagem"}`));

  let os: { nCodOS: number; cNumOS: string };
  let desfecho: "criado" | "duplicidade";
  let resposta: unknown = null;
  try {
    resposta = await deps.incluirOS(payload);
    const ok = inclusaoValida(resposta, chave);
    if (!ok) throw new Error(`IncluirOS sem prova de criação (resposta ${JSON.stringify(resposta)?.slice(0, 200)})`);
    os = ok;
    desfecho = "criado";
  } catch (erroInclusao) {
    let consulta: unknown;
    try {
      consulta = await deps.consultarOS(chave);
    } catch {
      // Ausência (ou leitura que falhou): sem prova de que a OS existe — o resolver só libera conteúdo com EOF + CAS.
      await fechar("erro_transporte");
      throw erroInclusao;
    }
    const lida = lerConsultaOS(consulta, chave, cliente);
    if (lida.tipo === "cancelada") {
      await fechar("duplicidade");
      throw new Error(`A OS ${lida.cNumOS} da chave ${chave} existe e está CANCELADA no Omie — não vinculo como enviada.`);
    }
    if (lida.tipo !== "ok") {
      await fechar("erro_transporte");
      throw new Error(`IncluirOS falhou e o ConsultarOS(${chave}) não comprovou a OS (${lida.motivo}) — nada confirmado. Erro original: ${mensagemDeErro(erroInclusao) ?? "sem mensagem"}`);
    }
    os = { nCodOS: lida.nCodOS, cNumOS: lida.cNumOS };
    desfecho = "duplicidade";
    resposta = { reconciled: true, consulta };
  }

  // Leitura do que o ERP TEM (valor e serviços). Falhou → PID gravado, leitura inconclusiva: pendente.
  let consulta: unknown = null;
  let motivo: string | null = null;
  try {
    consulta = await deps.consultarOS(chave);
    const lida = lerConsultaOS(consulta, chave, cliente);
    if (lida.tipo !== "ok" || lida.nCodOS !== os.nCodOS) motivo = lida.tipo === "invalida" ? lida.motivo : `consulta ${lida.tipo}`;
    // Número comercial da consulta VALIDADA (a inclusão pode omiti-lo e cair na chave).
    else if (lida.cNumOS !== chave) os = { nCodOS: os.nCodOS, cNumOS: lida.cNumOS };
  } catch (e) {
    motivo = mensagemDeErro(e) ?? "erro sem mensagem";
  }
  const leitura = motivo === null ? lerOsOmie(consulta) : { linhas: null, valorCentavos: null, motivo };
  const veredito = decidirVeredito(recibo, leitura);
  if (leitura.motivo) deps.log?.(`[recibo-os] ${chave}: leitura inconclusiva (${leitura.motivo}) — recibo fica pendente`);

  const conf = await deps.confirmarRecibo({
    p_recibo_id: recibo.id,
    p_despacho_id: despacho,
    p_erp_id: os.nCodOS,
    p_erp_numero: os.cNumOS,
    p_valor_observado: leitura.linhas !== null && leitura.valorCentavos !== null ? (leitura.valorCentavos / 100).toFixed(2) : null,
    p_linhas_erp: leitura.valorCentavos !== null ? leitura.linhas : null,
    p_prova: { chave_ecoada: chave, cliente, leitura: leitura.motivo ?? "ok", veredito_local: veredito },
    p_desfecho: desfecho,
    p_omie_payload: payload,
    p_omie_response: { ...(resposta && typeof resposta === "object" ? resposta as Record<string, unknown> : { resposta }), consulta },
  });
  if (conf?.ok !== true || typeof conf.estado !== "string") {
    throw new Error(`OS ${os.cNumOS} existe no Omie, mas a confirmação do recibo não respondeu (${JSON.stringify(conf)}) — reenvie para concluir.`);
  }
  return {
    nCodOS: os.nCodOS,
    cNumOS: os.cNumOS,
    estado: conf.estado,
    veredito_local: veredito,
    valor_observado: conf.valor_observado ?? null,
    reconciliada: desfecho === "duplicidade",
  };
}

/** ServicosPrestados A PARTIR do recibo (Codex r1): o unitário congelado vai ao ERP — o montador legado mandava
 *  `nValUnit: 0` para todo avulso, mesmo com preço. Serviço cadastrado sem unitário = "a orçar" (campo omitido, como
 *  o legado); avulso sem unitário segue com 0 (o Omie exige o campo) — o recibo dele é total incompleto e nunca
 *  confirma. Os textos do avulso vêm dos extras congelados (`x`), com a descrição como fallback. */
export function servicosDoRecibo(linhas: LinhaRecibo[]): Record<string, unknown>[] {
  return linhas.map((l) => {
    const x = l.x ?? {};
    if (l.codigo !== null) {
      const svc: Record<string, unknown> = { nCodServico: Number(l.codigo), nQtde: l.quantidade };
      if (l.unitario !== null) svc.nValUnit = l.unitario;
      if (l.desconto) Object.assign(svc, { cTpDesconto: "V", nValorDesconto: l.desconto });
      return svc;
    }
    const marca = typeof x.brandModel === "string" ? x.brandModel : "";
    const notas = typeof x.notes === "string" ? x.notes : "";
    return {
      cCodServLC116: "14.01",
      cCodServMun: "01015",
      cDescServ: l.descricao,
      cDadosAdicItem: marca ? `Marca/Modelo: ${marca}${notas ? ` | Obs: ${notas}` : ""}` : notas,
      cRetemISS: "N",
      cTribServ: "01",
      nQtde: l.quantidade,
      nValUnit: l.unitario ?? 0,
      cTpDesconto: "V",
      nValorDesconto: l.desconto ?? 0,
    };
  });
}
