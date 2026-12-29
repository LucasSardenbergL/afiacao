import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { identidadeDistinta, normalizarCodigoItemOmie } from "../_shared/omie-codigo-item.ts";
import { complementoParaCadastro, criarClienteComRegraRadar, emailParaCadastro, lerExigenciaRadar } from "./radar-cadastro.ts";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { planejarLinhasEstoque } from "./estoque-linhas.ts";
import { codigoExplicito } from "../_shared/pos-estoque.ts";
import { documentoParaCadastro, normalizarDocumento } from "../_shared/cnpj-alfanumerico.ts";
import { buscarClienteEstrito, docDoPedido, erroDeIdentidadeDoPedido, type ListarPagina, matchesDoPedido } from "../_shared/lookup-cliente-estrito.ts";
import { gravarConfirmacao, linhaConfirmacao } from "./confirmacao-cadastro.ts";
import { fantasiaParaExibicao, fontesDaRazaoFiscalVendas, razaoFiscalParaCadastro, razaoParaExibicao, razaoSemCpf, temCpfMascarado } from "../_shared/razao-fiscal.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import { codigosComContatoVisivel, type LeitorCarteira } from "../_shared/pii-carteira.ts";
import { decidirRevelacao, lerCodigoRevelar, mascararLinhaBusca } from "./pii-busca.ts";
import { omieDateToIso, classifyOmieTransient, classifyPedidosPage, mensagemDaParada, gerarJanelasMensais } from "./pagination.ts";
import { concluirSyncProdutos, erroComFalhasAcumuladas, type FalhasCatalogo, gravarPaginaCatalogo, novasFalhasCatalogo } from "./catalogo-gravacao.ts";
import { concluirSyncPedidosIncremental, erroDoCursorPausado } from "./desfecho-pedidos.ts";
import { edicaoExigeGate, gateCredito, MENSAGEM_CREDITO_INDISPONIVEL } from "./gate-credito.ts";
import { gateV2Efetivo } from "./gate-v2.ts";
import { calendarioDaParcela, parcelaEfetiva, registrarRevisao, totalCentavos } from "./revisao-credito.ts";
import { centavosDaLinhaExata, reaisDosCentavos, somaDasLinhasEmCentavos } from "../_shared/centavos-exato.ts";
import { contarItemSemCodigo, contarPuladosDaRpc, contarSemCodigo, puladosZerados } from "./pedidos-pulados.ts";
import { contadoresVendedorZerados, registrarVendedoresDaPagina } from "./vendedor-pedido.ts";
import { OBS_PREFIX, padroesDaConta } from "./observacao-padrao.ts";
import { contadoresCondicaoZerados, registrarCondicoesDaPagina } from "./condicao-pedido.ts";
import { mensagemPedidoAlterado, mesmosItensDeEnvio } from "./claim-conferido.ts";
import { carregarProductMap } from "../_shared/mapas-paginados.ts";
import { descontoItemOmie } from "../_shared/desconto-omie.ts";
import { classificarErroAtpGate, classificarRetornoAtpGate } from "../_shared/atp-gate.ts";
import { classificarEnvioPedido } from "../_shared/reenvio-pedido.ts";
import {
  avisoPrevisaoEntregaPv,
  avisoPvReconciliado,
  classificarConsultaExclusao,
  classificarErroConsultaExclusao,
  compararCarrinhoPv,
  compararPrevisaoEntregaPv,
  type ComparacaoPrevisao,
  type ConsultaExclusao,
  edicaoBloqueadaPorPvDivergente,
  payloadDoPvReconciliado,
  vereditoExclusaoNoOmie,
} from "../_shared/atp-pv-omie.ts";
import { deltaEdicaoOben } from "../_shared/atp-edicao.ts";
import { aplicarCorPreservandoItens, apurarSubtotalPedido, omieStatusDoPedido, precoUnitarioOmie, quantidadeOmie, quantidadeSabidaOmie } from "../_shared/omie-pedido.ts";
import { descontoNaLeituraDoOmie } from "../_shared/edicao-desconto-omie.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { hojeSP, paraDataOmie } from "../_shared/hoje-sp.ts";
import { infoAdicionalItem, infoAdicionalItemAninhada, previsaoEntregaOmie, previsaoOrdemProducao, rotuloCorItem } from "./o-que-vai-ao-omie.ts";
import { agruparItensOp, type DesfechoOp, lerRespostaOp, motivoDaFalhaOp, resumoOps, rotuloOp } from "./ordem-producao.ts";
import {
  type CabecalhoLido,
  cabecalhoDaEdicao,
  codigoClienteDoPayload,
  freteDaEdicao,
  informacoesAdicionaisDaEdicao,
  lerCabecalhoParaEdicao,
  vereditoClienteEdicao,
  vereditoEtapaEdicao,
  vereditoGemeoEdicao,
  vereditoItensVivosEdicao,
  vereditoParcelaReleitura,
  itensIguaisAoRecibo,
  baselineLegivel,
  itensVivosLegiveis,
  assinaturaDosItensLocais,
  assinaturaDosItensVivos,
  vereditoParcelaEdicao,
  vereditoPedidoLocalEdicao,
  corpoDoErro,
  notasDaEdicao,
  observacaoParaOmie,
  recusaDaExclusao,
  recusaDaReivindicacao,
  CHAVE_EDICAO_DESLIGADA,
  recusaDaChaveDeEdicao,
  recusaDoDespacho,
  tokenDaEdicao,
  versaoDaEdicao,
  desfechoDaLiberacao,
  FaultDefinitivoOmie,
  faultDefinitivoOmie,
  faultMudoOmie,
  exigirObjetoOmie,
  planoCfopDaReinclusao,
  recusaDaQuantidade,
} from "./edicao-omie.ts";
import { argsDaLiberacao, cabecalhoDaReleitura, reciboDaReleitura } from "./recibo-da-releitura.ts";
import {
  acaoResolverRecibo,
  consultaPorChaveClassificada,
  type DepsReciboPv,
  type DepsResolverRecibo,
  ehDuplicidadeDoPedido,
  ehRecusaDefinitivaOmie,
  enviarPvPorRecibo,
  exclusaoComPvAchado,
  provaDeCancelamento,
  reconciliarPvPorRecibo,
  resolverReciboAnterior,
  type ResultadoConfirmacao,
} from "./recibo-pv.ts";
import { conferirReciboParaEnvio, itensConferemComRecibo, itensPvDoRecibo, type ReciboEnvio, recusaSemRecibo } from "../_shared/recibo-conta.ts";
import { avaliarAssinaturaA2, CONTRATO_A2 } from "./assinatura-a2.ts";
import { clientesParaConsultarEndereco, hashesDaPagina } from "./endereco-cliente.ts";
import { acquireVendasLease, falhasDaPagina, finishVendasCursor, heartbeatVendasCursor, type LeaseCursor, pendenciasDoLote, registrarFalhasVendasCursor, releaseVendasCursor } from "./cursor-lease.ts";
import type { BancoPostgrest } from "../_shared/paginate.ts";
import { avaliarPagina, MAX_PAGINAS_LISTAGEM, MAX_PAGINAS_PEDIDOS, MAX_PAGINAS_POS_ESTOQUE, proximoTotalPaginas } from "../_shared/omie-paginacao.ts";
import { atenderSondaOptions } from '../_shared/sonda-cron.ts';
import { clienteCotaDoAmbiente, comVezOmie, CotaOmieIndisponivel, metodoCoordenado, sinalDaChamada } from "../_shared/omie-cota.ts";
import {
  chamarComRelogio,
  decidirFaultTransitorio,
  ehEscritaOmie,
  erroEscritaAmbigua,
  prazoDaChamadaOmie,
  tetoEsperaTravaMs,
} from "../_shared/omie-chamada-relogio.ts";
import { cabeEspera } from "../_shared/omie-deadline.ts";

type OmieGenericResponse = Record<string, unknown> & { faultstring?: string; codigo_status?: number | string; descricao_status?: string };

interface OmieProdutoCadastro {
  codigo_produto?: number;
  codigo_produto_integracao?: string | null;
  codigo?: string;
  descricao?: string;
  unidade?: string;
  ncm?: string | null;
  valor_unitario?: number;
  inativo?: string;
  tipo?: string;
  descricao_familia?: string;
  imagens?: Array<{ url_imagem?: string }>;
  marca?: string;
  modelo?: string;
  peso_bruto?: number;
  peso_liq?: number;
  cfop?: string;
  recomendacoes_fiscais?: { tipo_produto?: string };
  // Tipo do item no Omie (00..99; '04' = Produto Acabado = fabricado internamente, nunca comprar).
  // A doc do Omie usa `tipoItem`; o retorno do ListarProdutos pode vir snake_case (`tipo_item`)
  // ou no genérico `tipo`. O batch NÃO traz `recomendacoes_fiscais.tipo_produto` (sempre null),
  // por isso lemos as variações abaixo.
  tipoItem?: string | number;
  tipo_item?: string | number;
}

interface OmiePosEstoque {
  nCodProd?: number;
  nSaldo?: unknown; // o contrato diz number; a gravação não confia (./estoque-linhas.ts)
}

interface OmieClienteCadastro {
  codigo_cliente_omie?: number;
  razao_social?: string;
  nome_fantasia?: string;
  cnpj_cpf?: string;
  codigo_vendedor?: number | null;
  recomendacoes?: { codigo_vendedor?: number | null };
  endereco?: string;
  endereco_numero?: string;
  complemento?: string;
  bairro?: string;
  cidade?: string;
  estado?: string;
  cep?: string;
  telefone1_ddd?: string;
  telefone1_numero?: string;
  contato?: string;
  tags?: Array<{ tag?: string } | string>;
  atividade?: string;
  codigo_transportadora?: number | string;
}

interface OmieParcela {
  cInativo?: string;
  cCodigo?: string;
  nCodigo?: number;
  cDescricao?: string;
  cDescParcela?: string;
}

interface OmieDetalheItem {
  ide?: { codigo_item?: number; codigo_item_integracao?: number };
  produto?: {
    codigo_produto?: number;
    descricao?: string;
    quantidade?: number;
    valor_unitario?: number;
    /** LEGADO — a API do Omie NÃO envia este campo. Declarado porque o código ainda o lê para a
     *  coluna `order_items.discount`; em runtime é sempre `undefined`, e foi assim que 71.006
     *  linhas nasceram com desconto 0 sem que ninguém medisse nada. */
    desconto?: number;
    /** O trio REAL de desconto de `det.produto` (doc oficial, lida 2026-09-07). Sem estes três
     *  campos declarados, `prod` continua atribuível a `DescontoOmieBruto` — todos os campos são
     *  opcionais lá — e o type-check ficaria verde sobre um objeto que o tipo diz não ter
     *  desconto nenhum. Quem lê é `descontoItemOmie`. */
    tipo_desconto?: string;
    percentual_desconto?: number;
    valor_desconto?: number;
    cfop?: string;
  };
  imposto?: { cfop?: string };
  // Observação/dados adicionais do item — o submit grava a cor da tinta aqui
  // ("Cor: ..."). O sync de entrada extrai de volta (ver parseCorObs).
  observacao?: { obs_item?: string };
  inf_adic?: { dados_adicionais_item?: string };
}

/**
 * Extrai a cor da tinta da observação do item do Omie. Espelho VERBATIM de
 * `src/lib/tint/parse-cor-obs.ts` (Deno não importa de src/). Formato gravado
 * pelo submit: "Cor: <label> - <embalagem>". Conservador: só prefixo "Cor:",
 * remove embalagem conhecida no fim, não quebra nome com hífen, null sem cor.
 */
function parseCorObs(obs: string | null | undefined): { tint_nome_cor: string } | null {
  if (!obs) return null;
  const m = /^\s*cor:\s*(.+)$/i.exec(obs);
  if (!m) return null;
  const label = m[1].replace(/\s*-\s*(?:QT|GL|LT|\d+(?:[.,]\d+)?\s*ML)\s*$/i, '').trim();
  if (!label) return null;
  return { tint_nome_cor: label };
}

interface OmiePedidoCabecalho {
  codigo_cliente?: number;
  codigo_pedido?: number;
  numero_pedido?: number | string;
  etapa?: string;
  data_previsao?: string;
  observacoes_pedido?: string;
  codigo_parcela?: string;
}

interface OmiePedidoVendaProduto {
  cabecalho?: OmiePedidoCabecalho;
  det?: OmieDetalheItem[];
  // `cancelado` = 'S' ⟹ pedido cancelado no Omie em QUALQUER etapa (omieStatusDoPedido).
  infoCadastro?: { dInc?: string; cancelado?: string };
  // `codVend` = vendedor do PRÓPRIO pedido (não do cadastro do cliente) → ./vendedor-pedido.ts
  informacoes_adicionais?: { codVend?: unknown } | null;
}

interface OmieListarPedidosResponse {
  pedido_venda_produto?: OmiePedidoVendaProduto[];
  total_de_paginas?: number;
}

interface ProfileRow { user_id: string; document?: string | null }
interface SalesOrderHashRow { hash_payload?: string | null }
interface OmieClienteMapRow { omie_codigo_cliente: number; user_id: string | null }
interface OmieProductMapRow { id: string; omie_codigo_produto: number }
interface AdminProfileRow { user_id?: string }

interface OrderItemPayload {
  omie_codigo_produto?: number;
  descricao?: string;
  /** `null` = quantidade NÃO SABIDA (`quantidadeOmie`). Só sobra em item SEM código — pedido com
   *  item COM código e quantidade desconhecida nem é publicado. Nunca 1 inventado. */
  quantidade: number | null;
  /** `null` = preço NÃO SABIDO (o Omie não informou, ou informou lixo). Os leitores do
   *  items-jsonb devem mostrar "—", nunca R$ 0,00 — ausente ≠ zero. */
  valor_unitario: number | null;
  desconto?: number;
  tint_cor_id?: string;
  tint_nome_cor?: string;
  // Fase 3 tint: metadados de precificação do picker — insumo do gate de
  // revalidação (tint_gate_revalida) na fronteira. Ausentes = item legado.
  tint_formula_id?: string;
  tint_price_source?: string;
  tint_discount_pct?: number;
  tint_preco_sem_desconto?: number;
}

// (OrderBatchRow/OrderItemBatchRow/PriceHistoryBatchRow removidos: o sync agora monta o payload
//  da RPC criar_pedidos_com_itens — pai+itens+preços atômicos — em vez de 3 inserts soltos.)

interface EditItemInput {
  product_id?: string | null;
  omie_codigo_produto?: number;
  codigo?: string;
  descricao?: string;
  unidade?: string;
  quantidade: number;
  valor_unitario: number;
  tint_cor_id?: string;
  tint_nome_cor?: string;
  // Fase 3 tint: metadados de precificação (ver OrderItemPayload)
  tint_formula_id?: string;
  tint_price_source?: string;
  tint_discount_pct?: number;
  tint_preco_sem_desconto?: number;
}

interface OpItemInput {
  product_id?: string | null;
  omie_codigo_produto?: number;
  codigo?: string;
  descricao?: string;
  quantidade: number;
  unidade?: string;
  assigned_to?: string | null;
  ready_by_date?: string | null;
}

interface CreatedOP { id?: string; omie_ordem_id: number | null; omie_ordem_numero: string | null; descricao?: string }

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
};

const OMIE_API_URL = "https://app.omie.com.br/api/v1";

type Account = "oben" | "colacor";
// Conta só de LEITURA: a Colacor SC (Afiação) entra aqui apenas como fonte da razão fiscal no autocadastro (MÉDIO 1 do
// Codex no #3803 — 3 MEI só têm a razão completa nela). Nunca escreve, e o ListarClientes não é método coordenado da
// cota (_shared/omie-cota.ts), então ela não passa pela trava compartilhada.
type ContaLeitura = Account | "colacor_sc";

// Trava compartilhada do Omie (Fase 0.2 do picking v2) — cliente service_role, uma vez por isolate.
const clienteCota = clienteCotaDoAmbiente((url, chave) => createClient(url, chave));

function getCredentials(account: ContaLeitura) {
  if (account === "colacor_sc") {
    const APP_KEY = Deno.env.get("OMIE_COLACOR_SC_APP_KEY");
    const APP_SECRET = Deno.env.get("OMIE_COLACOR_SC_APP_SECRET");
    if (!APP_KEY || !APP_SECRET) throw new Error("Credenciais da Colacor SC não configuradas");
    return { APP_KEY, APP_SECRET };
  }
  if (account === "colacor") {
    const APP_KEY = Deno.env.get("OMIE_COLACOR_APP_KEY");
    const APP_SECRET = Deno.env.get("OMIE_COLACOR_APP_SECRET");
    if (!APP_KEY || !APP_SECRET) throw new Error("Credenciais da Colacor não configuradas");
    return { APP_KEY, APP_SECRET };
  }
  const APP_KEY = Deno.env.get("OMIE_OBEN_APP_KEY");
  const APP_SECRET = Deno.env.get("OMIE_OBEN_APP_SECRET");
  if (!APP_KEY || !APP_SECRET) throw new Error("Credenciais da Oben não configuradas");
  return { APP_KEY, APP_SECRET };
}

async function callOmieVendasApi(
  endpoint: string,
  call: string,
  params: Record<string, unknown>,
  account: ContaLeitura = "oben",
  // throwOnTransient: erro transitório que ESGOTOU os retries vira THROW em
  // vez de null. Sem isso, o null é AMBÍGUO ("não existe" × "Omie fora do
  // ar") — e no caminho de criação de cliente a ambiguidade vira DUPLICATA
  // no ERP (lookup falho lido como ausência → IncluirCliente). Usar nos
  // lookups de identidade e em TODA listagem paginada (guarda: paginacao-transitorio_test.ts) — nelas o
  // `null` restante é só o "Não existem registros" (fim real).
  // deadline: fim ABSOLUTO (ms) imposto pelo chamador, quando ele cabe antes do teto de 140s desta chamada — o
  // lookup estrito do cliente divide UM prazo entre as páginas e deixa tempo para o Incluir* que vem depois
  // (Codex P2, v1.28). Estourou numa leitura → OMIE_TRANSIENT (nunca ausência).
  // antesDeReenviar: roda DEPOIS do backoff e ANTES de cada reenvio — o IncluirCliente do lote revalida a posse do
  // Radar aqui (Codex código 2026-11-14, P1: o reenvio pós rate-limit criava o cliente de um lead que outro vendedor
  // assumiu durante a espera). Lançou → nada é reenviado e o erro sobe ao chamador.
  opts?: { throwOnTransient?: boolean; deadline?: number; antesDeReenviar?: () => Promise<void> },
): Promise<OmieGenericResponse | null> {
  const { APP_KEY, APP_SECRET } = getCredentials(account);

  const body = {
    call,
    app_key: APP_KEY,
    app_secret: APP_SECRET,
    param: [params],
  };

  console.log(`[Omie Vendas][${account}] Chamando ${endpoint} - ${call}`);

  // Relógio da CHAMADA LÓGICA (M-33 p3, molde do #3001): as tentativas e os backoffs abaixo
  // dividem um prazo só de 140s. Cada request herda o que sobra dele; a falha de uma ESCRITA sai
  // marcada como indeterminada (o Omie pode ter gravado) e nunca entra no retry deste laço, que
  // só reage a faultstring de uma resposta RECEBIDA — e, numa escrita, só repete o rate-limit (ou
  // um SET Alterar*/Totalizar*) — ver _shared/omie-chamada-relogio.ts.
  const deadline = Math.min(prazoDaChamadaOmie(Date.now()), opts?.deadline ?? Number.POSITIVE_INFINITY);
  // Uma tentativa anterior desta ESCRITA recebeu fault transitória ambígua (pode ter gravado):
  // a partir daí, "esgotou"/"sem tempo" é desfecho INDETERMINADO, nunca "não foi feita".
  let envioAmbiguo = false;
  const maxRetries = 3;
  for (let attempt = 0; attempt <= maxRetries; attempt++) {
    // Método coordenado (ListarPedidos): pede a vez na trava compartilhada com as outras edges
    // (_shared/omie-cota.ts) e registra o "aguarde" do Omie para todas. Trava sem resposta → a
    // chamada não é feita (fail-closed) e cai na semântica do rate-limit persistente abaixo.
    let response: Response;
    let result: OmieGenericResponse;
    try {
      ({ response, result } = await chamarComRelogio(
        (signal) =>
          comVezOmie(
            account === "colacor_sc" ? null : clienteCota(),
            account === "colacor_sc" ? "oben" : account, // sem cliente de cota a conta não é lida: a chamada vai direto
            call,
            async () => {
              const response = await fetch(`${OMIE_API_URL}/${endpoint}`, {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify(body),
                // o teto da chamada; no método coordenado, também os 80s da trava (o 1º a disparar vence)
                signal,
              });
              const result = (await response.json()) as OmieGenericResponse;
              return { response, result };
            },
            (r) => (r.result?.faultstring ? String(r.result.faultstring) : null),
            // a espera pela trava também respeita o prazo da chamada (não só a conta)
            { tetoEsperaMs: tetoEsperaTravaMs(Date.now(), deadline) },
          ),
        { metodo: call, conta: account, deadline, sinalExtra: sinalDaChamada(call), envioAnteriorAmbiguo: envioAmbiguo },
      ));
    } catch (e) {
      if (!(e instanceof CotaOmieIndisponivel)) throw e;
      // Mesma semântica do rate-limit que persistiu: a chamada NÃO foi feita.
      if (opts?.throwOnTransient) {
        throw new Error(`OMIE_TRANSIENT (${account}): ${e.message} — não dá pra afirmar ausência`);
      }
      console.log(`[Omie Vendas][${account}] ${e.message}, returning null`);
      return null;
    }

    // Corpo não-objeto (ex.: `null`) não prova nada: lança, nunca "resposta válida vazia" (Codex 2026-12-13).
    exigirObjetoOmie(result, account);

    if (result.faultstring) {
      const fs = String(result.faultstring);
      const isRateLimit = fs.includes("Já existe uma requisição desse método")
        || fs.includes("Consumo redundante")
        || fs.includes("REDUNDANT")
        || fs.includes("consumo redundante");
      const isTransient = fs.includes("SOAP-ERROR")
        || fs.includes("Broken response")
        || fs.includes("Application Server")
        || fs.includes("timeout")
        || fs.includes("Timeout");
      if (isRateLimit || isTransient) {
        // Escrita NÃO-repetível (Incluir*/Excluir*/Cancelar*) com transitório AMBÍGUO: repetir pode
        // duplicar o documento — para aqui, indeterminada. Rate-limit (o Omie recusou) segue repetindo.
        if (decidirFaultTransitorio(call, isRateLimit) === "indeterminada") throw erroEscritaAmbigua(call, account, fs);
        if (!isRateLimit && ehEscritaOmie(call)) envioAmbiguo = true;
        const waitMatch = fs.match(/Aguarde (\d+) segundos/);
        const requestedDelay = waitMatch ? parseInt(waitMatch[1]) : (attempt + 1) * 5;
        // Método COORDENADO (só leitura): se o Omie pediu mais do que a espera cabe, re-tentar ANTES
        // do prazo renova a trava e escala para "bloqueada por consumo indevido" (~30 min) — desiste
        // sem chamar (o prazo já ficou registrado para as outras edges). Os demais métodos seguem
        // como eram: a edição de pedido (exclui itens → reinclui) e o cancelamento dependem desse
        // retry para não parar no meio (revisão Codex 2026-10-10).
        const prazoCabe = !metodoCoordenado(call) || !waitMatch || requestedDelay + 2 <= 15;
        const delay = Math.min(requestedDelay + 2, 15) * 1000;
        // Dormir só se, depois do sono, ainda sobrar uma chamada viável no relógio da chamada —
        // senão é o mesmo "esgotou" de sempre (null / OMIE_TRANSIENT), sem adiar o kill.
        if (attempt < maxRetries && prazoCabe && cabeEspera(Date.now(), deadline, delay)) {
          console.log(`[Omie Vendas][${account}] ${isRateLimit ? 'Rate limit' : 'Transient error'}, waiting ${delay/1000}s (attempt ${attempt + 1}/${maxRetries})`);
          await new Promise(r => setTimeout(r, delay));
          if (opts?.antesDeReenviar) await opts.antesDeReenviar();
          continue;
        }
        if (envioAmbiguo) throw erroEscritaAmbigua(call, account, fs);
        if (opts?.throwOnTransient) {
          throw new Error(`OMIE_TRANSIENT (${account}): ${isRateLimit ? 'rate limit' : 'erro transitório'} persistiu após ${maxRetries} tentativas — não dá pra afirmar ausência [omie: ${fs.slice(0, 200)}]`);
        }
        console.log(`[Omie Vendas][${account}] ${isRateLimit ? 'Rate limit' : 'Transient error'} persists after ${maxRetries} retries, returning null`);
        return null;
      }
      // "No records" is not an error – return empty/null
      if (fs.includes("Não existem registros para a página")) {
        console.log(`[Omie Vendas][${account}] Nenhum registro encontrado, retornando null`);
        return null;
      }
      // Resposta RECEBIDA com recusa: sem tentativa anterior ambígua, a chamada não teve efeito (P2-4, leva 7).
      if (faultDefinitivoOmie({ faultcode: (result as { faultcode?: unknown }).faultcode, envioAnteriorAmbiguo: envioAmbiguo })) {
        throw new FaultDefinitivoOmie(`Erro Omie Vendas (${account}): ${fs}`);
      }
      throw new Error(`Erro Omie Vendas (${account}): ${fs}`);
    }

    if (!response.ok) {
      const httpMessage = result?.descricao_status || `HTTP ${response.status}`;
      throw new Error(`Erro Omie Vendas (${account}): ${httpMessage}`);
    }

    // Fault MUDO (faultcode sem faultstring): era lido como resposta válida → fim de listagem / cliente ausente.
    // Sem texto não há prova de fim, recusa nem ausência de efeito: leitura LANÇA (o laço pausa), escrita fica
    // INDETERMINADA (nunca FaultDefinitivoOmie). Fora dos classificadores textuais de propósito (faultMudoOmie).
    const faultMudo = faultMudoOmie(result);
    if (faultMudo !== null) {
      const texto = `fault sem faultstring (faultcode ${faultMudo}, HTTP ${response.status})`;
      if (ehEscritaOmie(call)) throw erroEscritaAmbigua(call, account, texto);
      throw new Error(`Erro Omie Vendas (${account}): ${texto}`);
    }

    if (
      result?.codigo_status !== undefined
      && result?.codigo_status !== null
      && String(result.codigo_status) !== "0"
    ) {
      // `codigo_status ≠ 0` num 200 não prova ausência de efeito: segue Error comum (desfecho ambíguo → divergente).
      throw new Error(
        `Erro Omie Vendas (${account}): ${result?.descricao_status || `status ${result.codigo_status}`}`,
      );
    }

    return result;
  }
  return null;
}

// Exclusão sem PID (ATP 3.3): decisão do gate mais nova que isto = envio ao Omie possivelmente em
// curso. Cobre com folga a vida de uma invocação da edge (≤ ~400s).
const JANELA_ENVIO_EM_CURSO_MS = 10 * 60_000;

function getOmieItemIntegrationCode(index: number): number {
  const code = index + 1;

  if (!Number.isInteger(code) || code < 1 || code > 999) {
    throw new Error(
      `Código de integração do item inválido (${code}). O Omie aceita apenas valores inteiros entre 1 e 999.`,
    );
  }

  return code;
}

// Sincronizar todos os produtos da empresa de vendas
async function syncProducts(supabase: SupabaseClient, startPage = 1, maxPages = 12, account: Account = "oben") {
  const falhas = novasFalhasCatalogo();
  try {
    return await syncProductsPaginas(supabase, startPage, maxPages, account, falhas);
  } catch (e) {
    // Exceção (Omie transitório, página anômala) DEPOIS de uma falha de gravação: a contagem das
    // linhas não gravadas viaja na mensagem que o catch global grava no fin_sync_log.
    throw erroComFalhasAcumuladas(e, falhas);
  }
}

async function syncProductsPaginas(
  supabase: SupabaseClient,
  startPage: number,
  maxPages: number,
  account: Account,
  falhas: FalhasCatalogo,
) {
  let pagina = startPage;
  let totalPaginas = 1;
  // Fim REAL declarado por avaliarPagina (página vazia NA/apos a última declarada) — distingue
  // "catálogo esgotado" de "lote esgotado" no `complete` abaixo.
  let fimReal = false;
  let totalSynced = 0;
  let pagesProcessed = 0;

  // `pagesProcessed === 0` força a 1ª iteração mesmo com startPage > 1: totalPaginas (init=1) só é
  // aprendido DENTRO do loop, então `pagina <= totalPaginas` era falso de cara p/ startPage>1 →
  // no-op silencioso (não paginava além da pág. 12; bug pego pelo founder 2026-05-31). startPage=1 inalterado.
  while ((pagina <= totalPaginas || pagesProcessed === 0) && pagesProcessed < maxPages) {
    const result = await callOmieVendasApi(
      "geral/produtos/",
      "ListarProdutos",
      {
        pagina,
        registros_por_pagina: 100,
        apenas_importado_api: "N",
        filtrar_apenas_omiepdv: "N",
      },
      account,
      // throwOnTransient (achado Codex C, P1): sem ele o `null` é AMBÍGUO — "fim real" e
      // "rate-limit esgotado" chegavam iguais aqui, e o `break` num resume (startPage=13,
      // totalPaginas ainda 1) caía em `complete = pagina > totalPaginas` = 13>1 = TRUE →
      // nextPage=null → cursor APAGADO com a cauda stale, e a UI dizendo sucesso. Com o
      // throw, `null` significa SÓ fim real e o transitório vira erro visível (o caller
      // retoma do mesmo start_page; o upsert por página é idempotente).
      { throwOnTransient: true },
    );

    if (!result) {
      // null agora é EOF do contrato Omie ("Não existem registros para a página") — fim REAL,
      // não interrupção. Marcar fimReal fecha o cursor honestamente.
      console.log(`[Omie Vendas][${account}] Products: fim real (sem registros) na página ${pagina}`);
      fimReal = true;
      break;
    }

    // Piso MONOTÔNICO + teto fail-fast + anomalia (_shared/omie-paginacao.ts; money-path §9):
    // era `|| 1` POR RESPOSTA — uma intermediária sem o campo encolhia o teto e o cursor
    // devolvia complete=true/nextPage=null com o catálogo parcial.
    totalPaginas = proximoTotalPaginas(totalPaginas, result.total_de_paginas as number | undefined, MAX_PAGINAS_LISTAGEM);
    const produtos: OmieProdutoCadastro[] = (result.produto_servico_cadastro as OmieProdutoCadastro[] | undefined) || [];
    const veredicto = avaliarPagina(produtos.length, pagina, totalPaginas);
    if (veredicto === "anomalia") {
      // Vazia ANTES do fim declarado = fault disfarçado → aborta fail-closed; o caller re-invoca
      // do start_page e o upsert por página é idempotente.
      throw new Error(`página ${pagina}/${totalPaginas} do ListarProdutos veio vazia antes do fim declarado — abortando (retrato parcial)`);
    }
    if (veredicto === "fim") {
      fimReal = true;
      break;
    }

    const EXCLUDED_FAMILIES = ['imobilizado', 'uso e consumo', 'matérias primas para conversão de cintas', 'jumbos de lixa para discos', 'material para tingimix'];

    const rows = produtos
      .filter((prod) => {
        // Excluir produtos do tipo Kit (apenas Simples)
        if (prod.tipo && prod.tipo.toUpperCase() === "K") return false;
        const familia = (prod.descricao_familia || '').toLowerCase().trim();
        if (EXCLUDED_FAMILIES.some(ex => familia.includes(ex)) || familia.startsWith('jumbo')) return false;
        const desc = (prod.descricao || '').toLowerCase();
        if (desc.includes('810ml') || desc.includes('810 ml')) return false;
        return true;
      })
      .map((prod) => ({
        omie_codigo_produto: prod.codigo_produto,
        omie_codigo_produto_integracao: prod.codigo_produto_integracao || null,
        codigo: prod.codigo || `PROD-${prod.codigo_produto}`,
        descricao: prod.descricao || prod.descricao_familia || "Produto sem descrição",
        unidade: prod.unidade || "UN",
        ncm: prod.ncm || null,
        valor_unitario: prod.valor_unitario || 0,
        // Sem `estoque`: o campo do cadastro é DEPRECATED no Omie (chega 0); quem grava é o sync de estoque.
        ativo: prod.inativo !== "S",
        familia: prod.descricao_familia || null,
        imagem_url: prod.imagens?.[0]?.url_imagem || null,
        metadata: {
          marca: prod.marca,
          modelo: prod.modelo,
          peso_bruto: prod.peso_bruto,
          peso_liq: prod.peso_liq,
          descricao_familia: prod.descricao_familia,
          cfop: prod.cfop,
          // tipo_produto saiu daqui (2026-06-04): virou COLUNA dedicada de omie_products,
          // escrita SÓ pelo writer autoritativo omie-sync-metadados. Mantê-lo aqui criava
          // dado vestigial divergente da coluna — e este sync nem cobre o catálogo inteiro
          // (maxPages=12). Ver docs/superpowers/specs/2026-06-04-tipo-produto-coluna-dedicada-design.md
        },
        account,
        updated_at: new Date().toISOString(),
      }));

    // N2: falha do upsert é CONTADA (não só logada) e decide o desfecho da action — ver
    // catalogo-gravacao.ts. As páginas seguintes seguem sendo gravadas.
    const gravacao = await gravarPaginaCatalogo(supabase, rows, pagina, falhas);
    if (gravacao.erro !== null) {
      console.error(`[Omie Vendas][${account}] Erro batch upsert página ${pagina}:`, gravacao.erro);
    }
    totalSynced += gravacao.gravadas;

    console.log(`[Omie Vendas][${account}] Página ${pagina}/${totalPaginas} - ${produtos.length} produtos processados`);
    pagina++;
    pagesProcessed++;
  }

  const complete = fimReal || pagina > totalPaginas;
  return {
    resultado: { totalSynced, totalPaginas, lastPage: pagina - 1, nextPage: complete ? null : pagina, complete },
    falhas,
  };
}

// Sincronizar estoque real dos produtos via ListarPosEstoque (paginado)
async function syncEstoque(supabase: SupabaseClient, startPage = 1, maxPages = 3, account: Account = "oben") {
  let pagina = startPage;
  let totalPaginas = 1;
  // mesma distinção do syncProducts: fim REAL (avaliarPagina) ≠ lote esgotado.
  let fimReal = false;
  let totalUpdated = 0;
  let totalSemSaldo = 0; // produtos locais vindos sem nSaldo explícito — não gravados
  let pagesProcessed = 0;

  // mesmo fix do syncProducts: força a 1ª iteração p/ startPage>1 funcionar (era no-op). startPage=1 inalterado.
  while ((pagina <= totalPaginas || pagesProcessed === 0) && pagesProcessed < maxPages) {
    const result = await callOmieVendasApi(
      "estoque/consulta/",
      "ListarPosEstoque",
      {
        nPagina: pagina,
        nRegPorPagina: 100,
        dDataPosicao: paraDataOmie(hojeSP()), // a posição de HOJE em SP (toLocaleDateString sem fuso = dia UTC às 21h+)
      },
      account,
      // throwOnTransient: mesmo achado C do syncProducts — `null` ambíguo num resume fechava
      // `complete=true/nextPage=null` com o estoque parcial e a UI reportando sucesso.
      { throwOnTransient: true },
    );

    if (!result) {
      // null = EOF do contrato Omie (fim REAL), não mais rate-limit disfarçado.
      console.log(`[Omie Vendas][${account}] Estoque: fim real (sem registros) na página ${pagina}`);
      fimReal = true;
      break;
    }

    // Piso MONOTÔNICO + teto fail-fast + anomalia (money-path §9): era `|| 1` POR RESPOSTA —
    // intermediária sem o campo encolhia o teto e o cursor fechava complete com estoque parcial.
    totalPaginas = proximoTotalPaginas(totalPaginas, result.nTotPaginas as number | undefined, MAX_PAGINAS_POS_ESTOQUE);
    const produtos: OmiePosEstoque[] = Array.isArray(result.produtos) ? (result.produtos as OmiePosEstoque[]) : [];
    const veredictoEstoque = avaliarPagina(produtos.length, pagina, totalPaginas);
    if (veredictoEstoque === "anomalia") {
      // Vazia ANTES do fim declarado = fault disfarçado → aborta; o caller re-invoca do
      // start_page (UPDATE por id é idempotente).
      throw new Error(`página ${pagina}/${totalPaginas} do ListarPosEstoque veio vazia antes do fim declarado — abortando (retrato parcial)`);
    }
    if (veredictoEstoque === "fim") {
      fimReal = true;
      break;
    }
    const updatedAt = new Date().toISOString();

    const productCodes = produtos
      .map((prod) => codigoExplicito(prod.nCodProd)) // `Number([123])` = 123 inventaria o SKU (./estoque-linhas.ts)
      .filter((code): code is number => code !== null);

    if (productCodes.length > 0) {
      const { data: existingProducts, error: existingError } = await supabase
        .from("omie_products")
        .select("id, omie_codigo_produto")
        .eq("account", account)
        .in("omie_codigo_produto", productCodes);

      if (existingError) {
        console.error(`[Omie Vendas][${account}] Erro buscando produtos para atualizar estoque na página ${pagina}:`, existingError);
      } else {
        const existingMap = new Map<number, string>(
          ((existingProducts ?? []) as OmieProductMapRow[]).map((product) => [Number(product.omie_codigo_produto), product.id])
        );

        // Sem `nSaldo` explícito o produto não é tocado — ausente ≠ zero (./estoque-linhas.ts).
        const { linhas: stockRows, semSaldo } = planejarLinhasEstoque(produtos, existingMap, account, updatedAt);
        totalSemSaldo += semSaldo.length;
        if (semSaldo.length > 0) {
          console.warn(`[Omie Vendas][${account}] ${semSaldo.length} produtos da página ${pagina} vieram sem nSaldo explícito — estoque NÃO gravado (ausente ≠ zero): ${semSaldo.slice(0, 20).join(",")}`);
        }

        if (stockRows.length > 0) {
          // Não há unique constraint (omie_codigo_produto,account) — usar UPDATE por id
          // em vez de upsert para evitar tentativas de INSERT que violam NOT NULL.
          let okCount = 0;
          for (const row of stockRows) {
            const { error: updErr } = await supabase
              .from("omie_products")
              .update({ estoque: row.estoque, updated_at: row.updated_at })
              .eq("id", row.id);
            if (updErr) {
              console.error(`[Omie Vendas][${account}] Erro update estoque ${row.omie_codigo_produto}:`, updErr.message);
            } else {
              okCount++;
            }
          }
          totalUpdated += okCount;
        }

        const skippedProducts = productCodes.length - stockRows.length - semSaldo.length;
        if (skippedProducts > 0) {
          console.log(`[Omie Vendas][${account}] ${skippedProducts} produtos da página ${pagina} foram ignorados por não existirem localmente`);
        }
      }
    }

    console.log(`[Omie Vendas][${account}] Estoque página ${pagina}/${totalPaginas} - ${produtos.length} produtos`);
    pagina++;
    pagesProcessed++;
  }

  const complete = fimReal || pagina > totalPaginas;
  return { totalUpdated, totalSemSaldo, totalPaginas, lastPage: pagina - 1, nextPage: complete ? null : pagina, complete };
}

// Buscar/listar clientes na empresa de vendas
/** Uma linha da busca de cliente (`listar_clientes`/`revelar_cliente`), ANTES do corte da carteira (pii-busca.ts). */
type LinhaBuscaCliente = {
    codigo_cliente: number;
    razao_social: string;
    /** Só com o CPF de MEI na razão: vai ao payload do autocadastro, nunca à exibição (razaoParaExibicao). */
    razao_fiscal?: string;
    fantasia_fiscal?: string;
    nome_fantasia: string;
    cnpj_cpf: string;
    codigo_vendedor: number | null;
    endereco: string;
    endereco_numero: string;
    complemento: string;
    bairro: string;
    cidade: string;
    estado: string;
    cep: string;
    telefone: string;
    contato: string;
    tags: string[];
    atividade: string;
  };

function linhaDaBusca(c: OmieClienteCadastro): LinhaBuscaCliente {
  return {
    codigo_cliente: c.codigo_cliente_omie ?? 0,
    ...razaoParaExibicao(c.razao_social || ""),
    ...fantasiaParaExibicao(c.nome_fantasia || ""),
    cnpj_cpf: c.cnpj_cpf || "",
    codigo_vendedor: c.recomendacoes?.codigo_vendedor || c.codigo_vendedor || null,
    endereco: c.endereco || "",
    endereco_numero: c.endereco_numero || "",
    complemento: c.complemento || "",
    bairro: c.bairro || "",
    cidade: c.cidade || "",
    estado: c.estado || "",
    cep: c.cep || "",
    telefone: c.telefone1_ddd && c.telefone1_numero ? `(${c.telefone1_ddd}) ${c.telefone1_numero}` : "",
    contato: c.contato || "",
    tags: (c.tags || []).map((t) => typeof t === 'string' ? t : (t.tag ?? '')),
    atividade: c.atividade || "",
  };
}

async function listarClientesVendas(searchTerm: string, account: Account = "oben") {
  const results: LinhaBuscaCliente[] = [];

  // Try searching by name first
  try {
    const result = await callOmieVendasApi(
      "geral/clientes/",
      "ListarClientes",
      {
        pagina: 1,
        registros_por_pagina: 20,
        clientesFiltro: {
          razao_social: searchTerm,
        },
      },
      account
    );

    const clientes = result?.clientes_cadastro as OmieClienteCadastro[] | undefined;
    if (clientes) {
      for (const c of clientes) {
            results.push(linhaDaBusca(c));
      }
    }
  } catch (e) {
    console.log(`[Omie Vendas][${account}] Busca por razão social falhou:`, e);
  }

  // Also try by document if search looks like a number
  const cleanSearch = searchTerm.replace(/\D/g, "");
  if (cleanSearch.length >= 3 && results.length === 0) {
    try {
      const result = await callOmieVendasApi(
        "geral/clientes/",
        "ListarClientes",
        {
          pagina: 1,
          registros_por_pagina: 10,
          clientesFiltro: {
            cnpj_cpf: cleanSearch,
          },
        },
        account
      );

      const clientes2 = result?.clientes_cadastro as OmieClienteCadastro[] | undefined;
      if (clientes2) {
        for (const c of clientes2) {
          if (!results.find(r => r.codigo_cliente === c.codigo_cliente_omie)) {
            results.push(linhaDaBusca(c));
          }
        }
      }
    } catch (e) {
      console.log(`[Omie Vendas][${account}] Busca por documento falhou:`, e);
    }
  }

  return results;
}

// Página do ListarClientes filtrado pelo documento, para o lookup ESTRITO (_shared/lookup-cliente-estrito.ts).
// throwOnTransient: transitório esgotado LANÇA; `null` só no fault "Não existem registros" (página vazia).
function listarClientesPorDocumento(docClean: string, account: ContaLeitura): ListarPagina {
  return (pagina, porPagina, prazo) =>
    callOmieVendasApi(
      "geral/clientes/",
      "ListarClientes",
      { pagina, registros_por_pagina: porPagina, clientesFiltro: { cnpj_cpf: docClean } },
      account,
      { throwOnTransient: true, deadline: prazo },
    );
}

// Buscar histórico de preços no Omie (pedidos anteriores do cliente)
async function buscarHistoricoPrecosOmie(codigoCliente: number, account: Account = "oben") {
  try {
    const result = await callOmieVendasApi(
      "produtos/pedido/",
      "ListarPedidos",
      {
        pagina: 1,
        registros_por_pagina: 50,
        filtrar_por_cliente: codigoCliente,
        filtrar_apenas_inclusao: "N",
      },
      account
    );

    const precos: Record<number, number> = {};
    const pedidos: OmiePedidoVendaProduto[] = (result?.pedido_venda_produto as OmiePedidoVendaProduto[] | undefined) || [];

    // Percorrer pedidos do mais recente ao mais antigo
    for (const pedido of pedidos) {
      const itens = pedido.det || [];
      for (const item of itens) {
        const codigoProduto = item.produto?.codigo_produto;
        const valorUnit = item.produto?.valor_unitario;
        if (codigoProduto && valorUnit && !precos[codigoProduto]) {
          precos[codigoProduto] = valorUnit;
        }
      }
    }

    return precos;
  } catch (error) {
    console.error(`[Omie Vendas][${account}] Erro ao buscar histórico de preços:`, error);
    return {};
  }
}

// Listar formas de pagamento (parcelas) do Omie
async function listarFormasPagamento(account: Account = "oben") {
  // Common payment conditions used as hardcoded fallback
  const defaultFormas = [
    { codigo: "999", descricao: "A Vista" },
    { codigo: "000", descricao: "A Vista (faturamento)" },
    { codigo: "001", descricao: "30 dias" },
    { codigo: "002", descricao: "30/60 dias" },
    { codigo: "003", descricao: "30/60/90 dias" },
    { codigo: "030", descricao: "30dd" },
    { codigo: "A03", descricao: "30/60/90 DDL" },
    { codigo: "A04", descricao: "28/56/84 DDL" },
  ];

  // Motivo da degradação, propagado no retorno (ver o bloco de fallback no fim da função).
  let motivoFallback: string | null = null;

  try {
    const allParcelas: OmieParcela[] = [];
    let pagina = 1;
    let totalPaginas = 1;

    do {
      // throwOnTransient: rate-limit/transitório ESGOTADO vira throw (→ fallback padrão do catch,
      // degradação declarada e visível) em vez de null — que aqui era lido como fim e devolvia a
      // lista PARCIAL como completa (classe money-path §9): parcela ausente = condição de
      // pagamento do cliente indisponível na criação do pedido. null passa a significar SÓ fim real
      // ("Não existem registros").
      const result = await callOmieVendasApi(
        "geral/parcelas/",
        "ListarParcelas",
        { pagina, registros_por_pagina: 500 },
        account,
        { throwOnTransient: true },
      );
      if (!result) break;

      const parcelas: OmieParcela[] =
        (result.cadastros as OmieParcela[] | undefined)
        || (result.parcela_cadastro as OmieParcela[] | undefined)
        || (result.lista_parcelas as OmieParcela[] | undefined)
        || [];
      // Piso monotônico + teto fail-fast: era `|| 1` POR RESPOSTA (intermediária sem o campo
      // encolhia o teto). Vazia ANTES do fim declarado = anomalia → throw → fallback padrão.
      totalPaginas = proximoTotalPaginas(totalPaginas, result.total_de_paginas as number | undefined, MAX_PAGINAS_LISTAGEM);
      if (avaliarPagina(parcelas.length, pagina, totalPaginas) === "anomalia") {
        throw new Error(`página ${pagina}/${totalPaginas} do ListarParcelas veio vazia antes do fim declarado`);
      }
      console.log(`[Omie Vendas][${account}] ListarParcelas página ${pagina}/${totalPaginas} retornou ${parcelas.length} parcelas.`);
      allParcelas.push(...parcelas);
      pagina++;
    } while (pagina <= totalPaginas);

    if (allParcelas.length > 0) {
      const formas = allParcelas
        .filter((f) => f.cInativo !== "S")
        .map((f) => ({
          codigo: f.cCodigo || f.nCodigo?.toString() || '',
          descricao: f.cDescricao || f.cDescParcela || '',
        }))
        .filter((f) => f.codigo && f.descricao);
      return { formas, source: "omie" as const, degraded: false, motivo: null as string | null };
    }
  } catch (error) {
    motivoFallback = error instanceof Error ? error.message : String(error);
    console.error(`[Omie Vendas][${account}] Erro ao buscar parcelas:`, error);
  }

  // Fallback: condições comuns hardcoded. DECLARADO no retorno (achado Codex D): o caller
  // recebia `{success:true, formas}` idêntico ao caminho bom e não tinha COMO distinguir
  // "estas são as condições do Omie" de "o Omie não respondeu, aqui vão 8 genéricas" — o
  // vendedor não vê a condição customizada do cliente e escolhe outra, que o Omie rejeita
  // na hora de gravar o pedido. Trocar perda silenciosa por fallback silencioso não é
  // degradação honesta (money-path §6: a falha tem de estar no CONTRATO).
  // ⚠️ DEFESA DO FUTURO, declarada como tal: os 3 consumidores (useUnifiedOrder,
  // useSalesOrderEdit, SalesPrintDashboard) hoje leem só `formas` e ignoram estes campos —
  // exibir o aviso na tela é o follow-up. Sem eles, porém, nem dá para MEDIR a frequência.
  console.warn(
    `[Omie Vendas][${account}] Usando formas de pagamento padrão (FALLBACK degradado)` +
      (motivoFallback ? ` — motivo: ${motivoFallback}` : " — Omie devolveu lista vazia"),
  );
  return { formas: defaultFormas, source: "fallback" as const, degraded: true, motivo: motivoFallback };
}

// Buscar última forma de pagamento e ranking de parcelas do cliente
async function buscarUltimaParcela(codigoCliente: number, account: Account = "oben") {
  try {
    const result = await callOmieVendasApi(
      "produtos/pedido/",
      "ListarPedidos",
      {
        pagina: 1,
        registros_por_pagina: 50,
        filtrar_por_cliente: codigoCliente,
        filtrar_apenas_inclusao: "N",
      },
      account
    );

    const pedidos: OmiePedidoVendaProduto[] = (result?.pedido_venda_produto as OmiePedidoVendaProduto[] | undefined) || [];
    const parcelaCount: Record<string, number> = {};
    let ultimaParcela: string | null = null;

    for (const pedido of pedidos) {
      const parcela = pedido.cabecalho?.codigo_parcela;
      if (parcela) {
        if (!ultimaParcela) ultimaParcela = parcela;
        parcelaCount[parcela] = (parcelaCount[parcela] || 0) + 1;
      }
    }

    // Sort by frequency descending
    const parcelaRanking = Object.entries(parcelaCount)
      .sort((a, b) => b[1] - a[1])
      .map(([codigo, count]) => ({ codigo, count }));

    return { ultima_parcela: ultimaParcela, parcela_ranking: parcelaRanking };
  } catch (error) {
    console.error(`[Omie Vendas][${account}] Erro ao buscar última parcela:`, error);
    return { ultima_parcela: null, parcela_ranking: [] };
  }
}

// dInc do Omie é DD/MM/YYYY → ms UTC (0 se ausente/ilegível, p/ NÃO vencer o merge
// por data no frontend). Usado p/ escolher, por produto/parcela, o pedido de maior data.
function parseDIncMs(s: string): number {
  const m = (s || "").match(/^(\d{2})\/(\d{2})\/(\d{4})$/);
  if (!m) return 0;
  const d = Number(m[1]), mo = Number(m[2]), y = Number(m[3]);
  if (mo < 1 || mo > 12 || d < 1 || d > 31) return 0;
  return Date.UTC(y, mo - 1, d);
}

// Fase 2: CONTEXTO COMERCIAL do cliente numa ÚNICA passada de ListarPedidos.
// Substitui buscar_precos_cliente + buscar_ultima_parcela + buscar_cliente (colacor) +
// historico_produtos_cliente, que disparavam VÁRIAS ListarPedidos concorrentes na mesma
// conta → rate-limit do Omie ("Já existe uma requisição desse método") → retries 5-15s×3
// → ~40s. Aqui: 1 ListarPedidos/conta (ordenar_por DATA_INCLUSAO) devolve preço + dInc
// por produto + parcela + ranking. Para colacor (sem código conhecido), resolve o código
// por documento ANTES (ListarClientes → ListarPedidos, SERIAL → métodos diferentes, sem
// colisão). dInc (inclusão) é a data de precedência — NÃO data_previsao.
async function buscarContextoComercialCliente(
  opts: { codigoCliente?: number | null; document?: string | null },
  account: Account = "oben",
) {
  let codigoCliente = opts.codigoCliente ?? null;
  let codigoVendedor: number | null = null;

  if (!codigoCliente && opts.document) {
    // Lookup ESTRITO (_shared/lookup-cliente-estrito.ts, v1.29): o 1º registro do ListarClientes trazia o histórico de preço
    // e a parcela de OUTRO cliente quando o Omie devolvia outro documento ou dois códigos. Ambíguo/divergente/resposta
    // inválida e transitório LANÇAM (a action falha) — contexto de outro cliente é pior que nenhum; ausência provada
    // segue devolvendo o contexto vazio, como antes.
    const docCtx = docDoPedido(opts.document);
    const cli = docCtx ? await buscarClienteEstrito(docCtx, account, listarClientesPorDocumento(docCtx, account)) : null;
    if (cli) {
      codigoCliente = cli.codigo_cliente;
      codigoVendedor = cli.codigo_vendedor;
    }
  }

  const empty = {
    codigo_cliente: codigoCliente,
    codigo_vendedor: codigoVendedor,
    precos: {} as Record<number, number>,
    datas: {} as Record<number, string>,
    ultima_parcela: null as string | null,
    parcela_ranking: [] as Array<{ codigo: string; count: number }>,
  };
  if (!codigoCliente) return empty;

  const result = await callOmieVendasApi(
    "produtos/pedido/",
    "ListarPedidos",
    {
      pagina: 1,
      registros_por_pagina: 50,
      filtrar_por_cliente: codigoCliente,
      filtrar_apenas_inclusao: "N",
      ordenar_por: "DATA_INCLUSAO",
    },
    account,
  );

  const pedidos: OmiePedidoVendaProduto[] =
    (result?.pedido_venda_produto as OmiePedidoVendaProduto[] | undefined) || [];

  const precos: Record<number, number> = {};
  const datas: Record<number, string> = {};
  const parcelaCount: Record<string, number> = {};
  let ultimaParcela: string | null = null;

  // Order-independent: por produto/parcela mantém o de MAIOR dInc (a ordem da lista do
  // Omie NÃO é garantida). dInc = precedência; NÃO data_previsao (data futura de entrega
  // venceria o merge indevidamente). Sem dInc → '' → o frontend trata como sem-data e o
  // local datado vence (seguro).
  const dIncMs: Record<number, number> = {};
  let ultimaParcelaMs = -1;
  for (const pedido of pedidos) {
    const dataInc = pedido.infoCadastro?.dInc || "";
    const incMs = parseDIncMs(dataInc);
    const parcela = pedido.cabecalho?.codigo_parcela;
    if (parcela) {
      parcelaCount[parcela] = (parcelaCount[parcela] || 0) + 1;
      if (ultimaParcela === null || incMs > ultimaParcelaMs) {
        ultimaParcela = parcela;
        ultimaParcelaMs = incMs;
      }
    }
    for (const item of pedido.det || []) {
      const cod = item.produto?.codigo_produto;
      const val = item.produto?.valor_unitario;
      if (cod && val && val > 0 && (precos[cod] === undefined || incMs > (dIncMs[cod] ?? -1))) {
        precos[cod] = val;
        datas[cod] = dataInc;
        dIncMs[cod] = incMs;
      }
    }
  }

  const parcela_ranking = Object.entries(parcelaCount)
    .sort((a, b) => b[1] - a[1])
    .map(([codigo, count]) => ({ codigo, count }));

  return {
    codigo_cliente: codigoCliente,
    codigo_vendedor: codigoVendedor,
    precos,
    datas,
    ultima_parcela: ultimaParcela,
    parcela_ranking,
  };
}

// Sincronizar pedidos de venda do Omie para o banco local (OPTIMIZED)
async function syncPedidos(
  supabase: SupabaseClient,
  startPage = 1,
  maxPages = 10,
  account: Account = "oben",
  dateFrom?: string, // DD/MM/YYYY
  dateTo?: string,   // DD/MM/YYYY
  // Modo cursor (backfill): presença ⟹ heartbeat CERCADO do lease por página + completude
  // null-discriminada (vendas_sync_cursor). df/dt são as datas ISO (PK do cursor); `lease` traz
  // o fencing token — sem ele o banco recusa heartbeat/finish/release (20261015221600).
  cursor?: { df: string; dt: string; lease: LeaseCursor },
) {
  let pagina = startPage;
  let totalPaginas = 1;
  let totalSynced = 0;
  let totalItems = 0;
  let pagesProcessed = 0;
  let skippedNoClient = 0;
  let skippedExisting = 0;
  let totalFailed = 0;
  // SENSOR da identidade de linha, COM DENOMINADOR — o mesmo par de `sync-reprocess`. Sem o
  // denominador, `itensComIdentidade = 0` é indistinguível de "não houve item nesta janela":
  // ausência de dado lida como veredito. `pedidosIdentidadeAmbigua` é o G-a batendo.
  let itensLidos = 0;
  let itensComIdentidade = 0;
  let pedidosIdentidadeAmbigua = 0;
  // Pedidos NÃO publicados porque o líquido é desconhecido (desconto que a régua não sabe ler).
  // A amostra de ids viaja no resultado → `fin_sync_log.results`: é o registro que sobrevive à
  // janela do cron. Sem ele, o pedido pulado some em silêncio quando a data sai da janela.
  let pedidosDescontoIlegivel = 0;
  const amostraDescontoIlegivel: number[] = [];
  // Idem, quantidade NÃO SABIDA em item que vira linha (`quantidadeOmie` → null). Medido 0 no acervo
  // em 2026-11-28; este contador é o sensor que diz se o Omie algum dia manda isso.
  let pedidosQuantidadeIlegivel = 0;
  const amostraQuantidadeIlegivel: number[] = [];
  // QUEM VENDEU (./vendedor-pedido.ts): sensor com denominador — lidos/atualizados/falhas por run.
  const vendedorAcc = contadoresVendedorZerados();
  const condicaoAcc = contadoresCondicaoZerados();
  // Pulados que antes sumiam sem rastro (./pedidos-pulados.ts). Só observa: não muda o que é importado.
  const pulados = puladosZerados();
  let leasePerdido = false;          // o banco recusou o heartbeat: outro worker tomou a janela
  let reachedEnd = false;            // true SÓ no fim real do Omie (null = "Não existem registros", ou página vazia)
  let lastErrorKind: 'rate_limit' | 'transient' | 'http' | null = null;
  // A MENSAGEM da parada (fault do Omie, cliente, página) — antes só ia ao console e o log da edge
  // retém ~10 min: as 3 paradas seguidas na pág 4 da Oben (04/12/2026, alerta 792) ficaram sem causa.
  // Vai para fin_sync_log.results (e, no incremental, para o error_message via desfecho-pedidos).
  let lastErrorMessage: string | null = null;

  // ── Snapshot atômico de identidade doc→user (RPC server-side) — fecha a corrida A1 ──
  // Antes: paginação KEYSET de profiles montava o docToUserMap com buildDocUserMapFailClosed. Era
  // não-atômica (Codex xhigh 2026-07-10): um profile que nascia/mudava ENTRE páginas escapava da
  // detecção de doc-ambíguo. Agora a unicidade doc→user é resolvida num ÚNICO snapshot MVCC server-side
  // pgSize/hasMore ficam declarados aqui pois o pré-load do clientCache (abaixo) os reusa.
  const pgSize = 1000;
  let hasMore = true;

  // Dedupe DENTRO da run (evita mandar o mesmo pedido 2x na mesma chamada). NÃO pré-carregamos
  // hashes do banco: todos os pedidos válidos da janela vão para a RPC criar_pedidos_com_itens,
  // que decide insert/skip-completo/reparo atomicamente (ON CONFLICT parcial + SELECT FOR UPDATE
  // + NOT EXISTS). Assim um órfão (pai sem itens) que reaparece na janela é AUTO-REPARADO — antes
  // era pulado pelo hash do pai e os itens nunca eram restaurados.
  const seenHashes = new Set<string>();

  // ── Pre-load mapping (codigo_cliente -> user_id) da VIEW FRESCA account-correta p/ EVITAR chamadas API ──
  // P0-B-bis PR-2: a fonte era o espelho poluído omie_clientes SEM filtro de conta. Como o código Omie é
  // numerado POR conta, um código desta conta podia colidir com o mesmo número em OUTRA conta e o cache (1
  // chave global codigo->user) mapeava o user_id ERRADO — pedido atribuído ao cliente errado (bug #4 do
  // design; o espelho é sobrescrito ao longo do dia pelos writers colacor_sc, então a colisão é intermitente).
  // A view omie_customer_account_map_fresco é account-correta (UNIQUE(codigo,account)) e document-first; o
  // miss aqui cai no resolveClientUserId → API ConsultarCliente (fail-safe).
  // Paginação KEYSET (.gt no código + .limit), não offset: a view filtra updated_at>=now()-7d, então uma
  // linha pode cruzar o TTL ENTRE páginas; keyset é imune a esse deslocamento (offset .range pularia/repetiria
  // — Codex P2). O código é UNIQUE(codigo,account) → ordenação sem empate. Erro de query é FAIL-CLOSED (throw):
  // engolir o error (capa silenciosa do PostgREST) deixaria um cache parcial → milhares de miss → rate-limit
  // no Omie → skip/atribuição arbitrária no fallback. Melhor abortar o run e retomar na próxima janela.
  const clientCache = new Map<number, string | null>();
  let lastCodigo = 0;
  hasMore = true;
  while (hasMore) {
    const { data: batch, error: cacheErr } = await supabase
      .from('omie_customer_account_map_fresco')
      .select('omie_codigo_cliente, user_id')
      .eq('account', account)
      .gt('omie_codigo_cliente', lastCodigo)
      .order('omie_codigo_cliente')
      .limit(pgSize);
    if (cacheErr) throw new Error(`pre-load client cache (${account}): ${cacheErr.message}`);
    // data:null SEM error = resposta malformada (≠ fim): lida como fim, o cache sai PARCIAL →
    // milhares de miss no fallback → rate-limit no Omie → skip/atribuição arbitrária (§9).
    if (batch == null) throw new Error(`pre-load client cache (${account}): data null sem error — resposta malformada, não é fim`);
    if (batch.length === 0) { hasMore = false; }
    else {
      for (const oc of batch) {
        clientCache.set(oc.omie_codigo_cliente, oc.user_id);
      }
      lastCodigo = batch[batch.length - 1].omie_codigo_cliente;
      if (batch.length < pgSize) hasMore = false;
    }
  }
  console.log(`[sync_pedidos][${account}] Client cache from omie_customer_account_map_fresco: ${clientCache.size}`);

  // ── Identidade por snapshot atômico — lida DEPOIS do cache da view, de propósito ─────────────────
  // Ordem invertida na 2ª rodada do challenge Codex xhigh. Antes a RPC era lida ANTES da view, e a
  // sobreposição abaixo escrevia a prova por cima de um cache MAIS NOVO: numa transferência de vínculo
  // concorrente, a view já trazia o dono novo e a prova velha o revertia — inversão de recência que o
  // código sem este PR não tinha. As duas leituras seguem em instantes distintos (a view é paginada, e
  // um snapshot conjunto exigiria devolver o cache pela própria RPC — fica para o PR-3), mas agora a
  // mais nova é a que vence.
  // (omie_sync_identity_snapshot, sql STABLE): doc com 2+ users DISTINTOS já vem FORA de doc_to_user e
  // listado em ambiguous_docs (métrica). O fail-closed (precisão>recall) vive no SQL, não mais no TS.
  // .rpc() NÃO lança em erro (resolve {error}) → checar e FAIL-CLOSED (throw): um mapa PARCIAL silencioso
  // causaria miss no fallback resolveClientUserId → skip/atribuição arbitrária. Aborta e retoma.
  const { data: snap, error: snapErr } = await supabase.rpc('omie_sync_identity_snapshot', { p_account: account });
  if (snapErr) throw new Error(`identity snapshot (${account}): ${snapErr.message}`);
  // Validação ESTRITA do contrato (Codex challenge PR-1): .rpc() error=null só prova HTTP/SQL, NÃO o JSON.
  // Uma RPC revertida devolvendo {doc_to_user:null,...} (HTTP 200) degradaria p/ Map(0) SILENCIOSO → pedidos
  // pulados. parseIdentitySnapshot LANÇA em shape inválido (null/array/não-UUID/doc ambíguo vazado) — fail-closed.
  const { docToUserMap, ambiguousDocs, clientToUser, revokedClientCodes } = parseIdentitySnapshot(snap);
  console.log(`[sync_pedidos][${account}] Identity snapshot: ${docToUserMap.size} doc(s) único(s), ${ambiguousDocs.size} ambíguo(s) excluído(s) (fail-closed server-side)`);

  // ── PR-2/A2: PROVA POSITIVA + REVOGAÇÃO por cima do cache ────────────────────────────────────
  // O clientCache acima é vínculo por AUSÊNCIA DE CONTRAINDICAÇÃO: a view fresca só atesta "existe um
  // vínculo com menos de 7 dias", nunca QUAL documento o provou. Por isso um C→u1 casado com o doc X
  // sobrevivia a u1 migrar para Y e u2 receber X — sem a evidência, "não há contraindicação" era
  // indistinguível de "há prova". `client_to_user` vem do MESMO snapshot MVCC de `doc_to_user` e só
  // traz o vínculo cuja evidência ainda é ÚNICA e aponta para o MESMO user (RPC omie_sync_identity_
  // snapshot, migration 20260821192817). Onde há prova, ela VENCE o cache.
  //
  // A sobreposição vive AQUI, na construção, e não só dentro de resolveClientUserId — porque o dono do
  // pedido é lido DIRETO do cache mais abaixo (`clientCache.get(codigoCliente)`), e resolveClientUserId
  // só roda para os códigos que NÃO estão no cache (`unknownCodes`). Corrigir apenas lá seria INERTE
  // exatamente no caso do achado, em que o vínculo obsoleto ESTÁ no cache.
  //
  // E a metade que de fato fecha o achado é a REVOGAÇÃO: a prova só EMITE o código quando a evidência
  // ainda concorda com a linha que alimenta a view, então em estado estável ela sempre concorda —
  // omitir o vínculo podre deixaria o cache servindo-o igual. `revokedClientCodes` traz os códigos cuja
  // evidência EXISTE mas não sustenta mais o vínculo, e o helper os REMOVE do cache; eles caem em
  // `unknownCodes` e são refeitos pelo ConsultarCliente, que resolve pelo doc ATUAL do Omie.
  //
  // Enquanto o omie-analytics-sync não repovoar `evidence_document_normalized` (o backfill é NULL =
  // sem prova, fail-closed), os dois conjuntos vêm VAZIOS e este bloco é no-op: nasce INERTE e ganha
  // cobertura a cada run do sync de clientes. Os números do log são o sensor disso.
  const prova = aplicarProvaPositivaNoCache(clientCache, clientToUser, revokedClientCodes);
  console.log(`[sync_pedidos][${account}] Prova positiva: ${prova.provados} código(s) com evidência viva sobre ${prova.cacheDaView} do cache (${prova.cobertura}% de cobertura); ${prova.divergencias} divergiram do cache e foram corrigidos; ${prova.revogados} REVOGADOS do cache (evidência morta) → refazem pela API`);

  // ── Pre-load product mapping ──
  // Leitura COMPLETA e fail-closed (`_shared/mapas-paginados.ts`): o laço aqui descartava `error`,
  // então página que falhava virava "acabou" e todo produto da cauda resolvia `product_id: null`
  // no item do pedido — null GRAVADO, perda de vínculo persistida (docs/agent/money-path.md §6).
  const productMap = await carregarProductMap(supabase as unknown as BancoPostgrest, account);
  console.log(`[sync_pedidos][${account}] Product map: ${productMap.size}`);

  // `created_by` de pedido IMPORTADO é NULL: o sync não é autor. Antes ia aqui o 1º
  // `profiles.is_employee` do PostgREST (`limit(1)` sem ORDER BY) — 30.447 de 32.310 importados
  // atribuídos à Tatyana em prod (2026-11-12), assinatura do sync lida como autoria. Quem VENDEU
  // é `vendedor_user_id`, pelo `codVend` do pedido (./vendedor-pedido.ts, migration 20261113120000).

  // Cache for client address/phone (populated during ConsultarCliente calls)
  const clientAddressCache = new Map<number, { address: string; phone: string }>();

  // Helper: resolve codigo_cliente -> user_id (cache-first, API fallback only for unknown)
  async function resolveClientUserId(codigoCliente: number): Promise<string | null> {
    // PR-2/A2: a PROVA POSITIVA é consultada ANTES do cache. Na prática o clientCache já foi sobreposto
    // por ela na construção (acima), então os dois concordam — esta consulta é a defesa em profundidade
    // que sobrevive a alguém remover a sobreposição, e deixa a precedência explícita onde a decisão
    // acontece. O cache segue valendo onde não há prova: degradação para o status quo, nunca fabricação.
    const userProvado = clientToUser.get(codigoCliente);
    if (userProvado) return userProvado;
    if (clientCache.has(codigoCliente)) return clientCache.get(codigoCliente) || null;
    // Fallback: chama a API Omie só p/ clientes fora do cache. throwOnTransient em AMBOS os modos (cursor
    // E incremental — P2 Codex xhigh 2026-07-10): um rate-limit/transitório do ConsultarCliente NÃO pode
    // virar "cliente ausente" cacheado. No incremental (sem cursor) isso pulava o pedido (skippedNoClient++)
    // e a janela COMPLETAVA success:true; se a falha persistisse até o pedido sair da janela de ~5 dias →
    // PERDA PERMANENTE silenciosa. SEM try/catch: o transitório (e qualquer erro de lookup) PROPAGA — no
    // cursor o loop PAUSA e retoma; no incremental propaga (500 + fin_sync_log error) e a próxima run
    // reprocessa a janela (idempotente, a RPC decide skip/reparo). Só o caminho SEM erro cacheia null:
    // result null ("Não existem registros" no Omie) ou doc<11 (cliente sem CPF/CNPJ usável) = ausência
    // CONFIRMADA. Ver callOmieVendasApi: "Não existem registros"/HTTP-erro independem de throwOnTransient.
    const result = (await callOmieVendasApi(
      "geral/clientes/",
      "ConsultarCliente",
      { codigo_cliente_omie: codigoCliente },
      account,
      { throwOnTransient: true },
    )) as OmieClienteCadastro | null;
    if (!result) {
      clientCache.set(codigoCliente, null);
      return null;
    }
    const doc = normalizarDocumento(result.cnpj_cpf);
    // Cache address/phone from ConsultarCliente result
    const addrParts = [result.endereco, result.endereco_numero, result.complemento, result.bairro, result.cidade, result.estado, result.cep].filter(Boolean);
    const phone = result.telefone1_ddd && result.telefone1_numero ? `(${result.telefone1_ddd}) ${result.telefone1_numero}` : '';
    clientAddressCache.set(codigoCliente, { address: addrParts.join(', '), phone });

    if (doc.length >= 11) {
      const userId = docToUserMap.get(doc) || null;
      clientCache.set(codigoCliente, userId);
      return userId;
    }
    clientCache.set(codigoCliente, null);
    return null;
  }

  // Helper: get address/phone for a client code (from cache or fetch)
  async function getClientAddressPhone(codigoCliente: number): Promise<{ address: string; phone: string }> {
    if (clientAddressCache.has(codigoCliente)) return clientAddressCache.get(codigoCliente)!;
    try {
      const result = (await callOmieVendasApi(
        "geral/clientes/",
        "ConsultarCliente",
        { codigo_cliente_omie: codigoCliente },
        account
      )) as OmieClienteCadastro | null;
      if (result) {
        const addrParts = [
          result.endereco,
          result.endereco_numero ? `nº ${result.endereco_numero}` : '',
          result.complemento,
          result.bairro ? `– ${result.bairro}` : '',
          result.cidade && result.estado ? `${result.cidade}/${result.estado}` : '',
          result.cep ? `CEP: ${result.cep}` : '',
        ].filter(Boolean);
        const phone = result.telefone1_ddd && result.telefone1_numero ? `(${result.telefone1_ddd}) ${result.telefone1_numero}` : (result.contato || '');
        const entry = { address: addrParts.join(', '), phone };
        clientAddressCache.set(codigoCliente, entry);
        return entry;
      }
    } catch (e) {
      console.warn(`[sync_pedidos][${account}] getClientAddressPhone ${codigoCliente} falhou:`, (e as Error).message);
    }
    return { address: '', phone: '' };
  }

  // Loop de paginação. A COMPLETUDE vem do FIM REAL do Omie — `null` ("Não existem
  // registros", desambiguado por throwOnTransient) ou página vazia — NUNCA de
  // total_de_paginas (que mente; CLAUDE.md: "paginar até página vazia + guard").
  // maxPages limita a invocação; no modo cursor a próxima retoma do next_page.
  // throwOnTransient distingue rate-limit/transitório (throw → PAUSA, não completa)
  // de fim real (null) — conserta o defeito #1 do spec (null ambíguo).
  while (pagesProcessed < maxPages) {
    // Modo cursor: renova o lease + persiste progresso (next_page := pagina em curso)
    // ANTES da página longa (~40s/pág + lookups). Crash → retoma daqui, não do run-start.
    // CERCADO — o heartbeat é a conferência de POSSE antes de cada página:
    //  • 'perdido': o banco diz que o lease agora é de OUTRO worker (este ficou >3 min sem heartbeat
    //    e foi substituído) → PARA; continuar seria trabalhar em dobro sobre a janela do sucessor.
    //  • 'erro': sem confirmação de posse → PARA também, como pausa 'transient' (retoma da página
    //    em curso no próximo ciclo, ≤6 min; não conta para o terminal). Seguir best-effort deixava
    //    um zumbi escrever VÁRIAS páginas depois do takeover (challenge Codex 2026-10-15, P2).
    if (cursor) {
      const posse = await heartbeatVendasCursor(supabase, account, cursor.df, cursor.dt, cursor.lease, pagina);
      if (posse === 'perdido') { leasePerdido = true; break; }
      if (posse === 'erro') { lastErrorKind = 'transient'; lastErrorMessage = mensagemDaParada(pagina, 'heartbeat do cursor sem confirmacao de posse'); break; }
    }

    const listParams: Record<string, unknown> = { pagina, registros_por_pagina: 50, filtrar_apenas_inclusao: "N" };
    if (dateFrom) listParams.filtrar_por_data_de = dateFrom;
    if (dateTo) listParams.filtrar_por_data_ate = dateTo;

    let result: OmieGenericResponse | null = null;
    try {
      result = await callOmieVendasApi(
        "produtos/pedido/",
        "ListarPedidos",
        listParams,
        account,
        { throwOnTransient: true },
      );
    } catch (e) {
      const msg = (e as Error).message || '';
      if (msg.startsWith('OMIE_TRANSIENT')) {
        // rate-limit/transitório esgotado → PAUSA (nextPage retoma, NÃO marca completo).
        lastErrorKind = classifyOmieTransient(msg);
        lastErrorMessage = mensagemDaParada(pagina, msg);
        console.log(`[sync_pedidos][${account}] transitório (${lastErrorKind}) na pág ${pagina} — pausa, não marca completo`);
        break;
      }
      if (cursor) {
        // Erro Omie não-transitório no backfill: pausa graciosa (kind fica visível no
        // cursor p/ o relatório §4.4), sem derrubar o edge nem marcar completo.
        lastErrorKind = 'http';
        lastErrorMessage = mensagemDaParada(pagina, msg);
        console.error(`[sync_pedidos][${account}] erro Omie não-transitório na pág ${pagina} (cursor pausa):`, msg);
        break;
      }
      throw e; // incremental: propaga (comportamento de hoje → 500 + fin_sync_log error)
    }

    const pageClass = classifyPedidosPage(result, pagina);
    if (pageClass === 'end') {
      // FIM REAL: result null ("Não existem registros") OU página vazia que não
      // contradiz total_de_paginas. throwOnTransient garante que NÃO é rate-limit.
      // Só ISTO completa a janela (nunca total_de_paginas como autoridade de fim).
      reachedEnd = true;
      console.log(`[sync_pedidos][${account}] fim real na pág ${pagina} (sem registros)`);
      break;
    }
    if (pageClass === 'anomaly') {
      // Página vazia CONTRADIZENDO total_de_paginas → suspeito → PAUSA, não completa
      // (precisão > recall: janela presa visível no cursor > falsa completude silenciosa).
      lastErrorKind = 'http';
      // A causa segue a MESMA regra do classifyPedidosPage: faultcode sem array = fault sem faultstring.
      const faultSemTexto = !Array.isArray(result?.pedido_venda_produto) && result?.faultcode != null;
      const causaAnomalia = faultSemTexto
        ? `resposta sem pedido_venda_produto com faultcode=${String(result?.faultcode)}`
        : `pagina vazia mas total_de_paginas=${String(result?.total_de_paginas ?? '?')}`;
      lastErrorMessage = mensagemDaParada(pagina, causaAnomalia);
      console.error(`[sync_pedidos][${account}] ANOMALIA pág ${pagina}: ${causaAnomalia} — pausa, NÃO completa`);
      break;
    }

    totalPaginas = (result!.total_de_paginas as number) || 1; // só p/ log/ETA — NÃO decide completude
    const pedidos: OmiePedidoVendaProduto[] = (result!.pedido_venda_produto as OmiePedidoVendaProduto[] | undefined) || [];

    // Resolve only unknown client codes (most should be in cache from omie_clientes)
    const uniqueClientCodes = [...new Set(pedidos.map((p) => p.cabecalho?.codigo_cliente).filter((c): c is number => Boolean(c)))];
    const unknownCodes = uniqueClientCodes.filter(c => !clientCache.has(c));
    if (unknownCodes.length > 0) {
      console.log(`[sync_pedidos][${account}] Resolving ${unknownCodes.length} unknown clients via API (concurrency=5)`);
      // Antes: for of await (serial). Agora: chunks de 5 em paralelo pra acelerar
      // sem floodar API Omie (rate limits Omie não documentados; 5 é conservador).
      const CHUNK = 5;
      try {
        for (let i = 0; i < unknownCodes.length; i += CHUNK) {
          // O erro leva o código do cliente (o prefixo OMIE_TRANSIENT segue no início: a classificação não muda).
          await Promise.all(unknownCodes.slice(i, i + CHUNK).map(c => resolveClientUserId(c).catch((e: unknown) => {
            throw new Error(`${(e as Error)?.message || String(e)} [ConsultarCliente codigo_cliente=${c}]`);
          })));
        }
      } catch (e) {
        // #4/#A: no backfill, QUALQUER erro ao resolver cliente PAUSA a janela (não
        // cacheia ausência falsa nem completa sem o pedido). `break` sai do while.
        const msg = (e as Error).message || '';
        if (cursor) {
          lastErrorKind = msg.startsWith('OMIE_TRANSIENT') ? classifyOmieTransient(msg) : 'http';
          lastErrorMessage = mensagemDaParada(pagina, msg);
          console.log(`[sync_pedidos][${account}] erro (${lastErrorKind}) ao resolver cliente na pág ${pagina} — pausa, não marca completo`);
          break;
        }
        throw e; // incremental: propaga (comportamento de hoje)
      }
    }

    // Endereço/telefone só para cliente com pedido NOVO na página (./endereco-cliente.ts): a RPC
    // descarta o valor em pedido que já existe. Leitura que falha → `null` → consulta todos (como antes).
    const hashesPagina = hashesDaPagina(account, pedidos);
    let hashesExistentes: Set<string> | null = null;
    if (hashesPagina.length > 0) {
      const { data: existentes, error: erroExistentes } = await supabase
        .from('sales_orders')
        .select('hash_payload')
        .eq('account', account)
        .in('hash_payload', hashesPagina);
      if (erroExistentes) {
        console.warn(`[sync_pedidos][${account}] leitura dos pedidos já gravados falhou (consulta endereço de todos): ${erroExistentes.message}`);
      } else {
        hashesExistentes = new Set(((existentes || []) as SalesOrderHashRow[]).map((r) => r.hash_payload).filter((h): h is string => Boolean(h)));
      }
    }
    const codesNeedingAddress = clientesParaConsultarEndereco(account, pedidos, hashesExistentes,
      (c) => !clientAddressCache.has(c) && clientCache.has(c) && Boolean(clientCache.get(c)));
    if (codesNeedingAddress.length > 0) {
      console.log(`[sync_pedidos][${account}] Fetching address/phone for ${codesNeedingAddress.length} clients (concurrency=5)`);
      const CHUNK = 5;
      for (let i = 0; i < codesNeedingAddress.length; i += CHUNK) {
        await Promise.all(codesNeedingAddress.slice(i, i + CHUNK).map(c => getClientAddressPhone(c)));
      }
    }

    // ── Monta o array de pedidos (pai + itens + preços) para a RPC transacional ──
    const pedidosRpc: Array<Record<string, unknown>> = [];

    for (const pedido of pedidos) {
      const cab = pedido.cabecalho || {};
      const codigoCliente = cab.codigo_cliente;
      const codigoPedido = cab.codigo_pedido;
      const numeroPedido = cab.numero_pedido;
      if (!codigoCliente || !codigoPedido) { contarSemCodigo(pulados, codigoPedido, numeroPedido); continue; }

      const customerUserId = clientCache.get(codigoCliente) || null;
      if (!customerUserId) { skippedNoClient++; continue; }

      const hashPayload = `omie_${account}_${codigoPedido}`;

      // Dedupe dentro da run (a RPC decide skip-completo/reparo no banco — não pulamos por hash aqui).
      if (seenHashes.has(hashPayload)) continue;
      seenHashes.add(hashPayload);

      const detalhes: OmieDetalheItem[] = pedido.det || [];

      // Subtotal LÍQUIDO pela fórmula ÚNICA dos três escritores do total (_shared/omie-pedido.ts):
      // Σ (qtd·preço − desconto da régua). A conta que morava aqui lia `prod.desconto`, chave que a
      // API do Omie não tem, e gravava o total BRUTO. `null` = algum item com preço tem desconto que
      // a régua não sabe ler ⇒ o líquido é desconhecido e o pedido NÃO se publica (nem pai, nem
      // itens, nem preço): somar parcial ou pelo bruto seria fabricar o total.
      // Quantidade NÃO SABIDA (ausente/ilegível) em item que vira linha também derruba o subtotal:
      // o `|| 1` que morava aqui inventava uma unidade, e a RPC faria o mesmo com o null
      // (`coalesce(quantity, 1)`). Motivo registrado à parte — não é desconto ilegível.
      const apurado = apurarSubtotalPedido(detalhes);
      if (apurado.itensQuantidadeIlegivel > 0) {
        pedidosQuantidadeIlegivel++;
        if (amostraQuantidadeIlegivel.length < 20) amostraQuantidadeIlegivel.push(codigoPedido);
        continue;
      }
      if (apurado.subtotal === null) {
        pedidosDescontoIlegivel++;
        if (amostraDescontoIlegivel.length < 20) amostraDescontoIlegivel.push(codigoPedido);
        continue;
      }
      const subtotal = apurado.subtotal;
      const itemsJson: OrderItemPayload[] = [];

      for (const det of detalhes) {
        const prod = det.produto || {};
        // `null` só sobra em item SEM código (não vira linha; o guard acima só olha os com código).
        const qty = quantidadeOmie(prod.quantidade);
        // `null` = o Omie NÃO informou preço (ausente ≠ zero). O item fica FORA do subtotal —
        // o número não muda por isso (somar qty·0 e omitir dão a mesma soma), mas a
        // incompletude passa a ser legível: `valor_unitario: null` no items-jsonb.
        const price = precoUnitarioOmie(prod.valor_unitario);
        // `desconto` do items-jsonb é a chave LEGADO — a mesma que a API não tem, então sempre 0.
        // Intocada de propósito: a trigger de coerência do agregado a compara com
        // `order_items.discount` (também legado), e mudar um lado sem o outro recusaria o pedido.
        const desc = prod.desconto || 0;
        // Cor da tinta: preferimos obs_item (onde a cor sempre vai); o
        // dados_adicionais_item pode conter ordem de compra (parseCorObs filtra
        // por "Cor:", então não confunde). Sem cor → item comum.
        const cor = parseCorObs(det.observacao?.obs_item ?? det.inf_adic?.dados_adicionais_item);
        itemsJson.push({
          omie_codigo_produto: prod.codigo_produto,
          descricao: prod.descricao || '',
          quantidade: qty,
          valor_unitario: price,
          desconto: desc,
          ...(cor ? { tint_nome_cor: cor.tint_nome_cor } : {}),
        });
      }

      // Cancelado no Omie (`infoCadastro.cancelado='S'`) vence a etapa — o Omie congela o pedido
      // cancelado na etapa em que ele estava (canon em _shared/omie-pedido.ts).
      const status = omieStatusDoPedido(cab.etapa, pedido.infoCadastro);

      // Data canônica do pedido: dInc (inclusão no Omie = quando o cliente comprou) → previsão de
      // entrega → hoje (civil SP). UMA verdade para order_date_kpi (KPI de positivação) E created_at
      // (recência/scoring/cockpit). Antes o created_at vinha de data_previsao (entrega FUTURA) ou now(),
      // divergindo do dInc e re-sujando a recência a cada sync — o patch 20260618130000 era anulado em
      // dias (100% dos pedidos novos divergiam, psql-ro 2026-06-24). Money-path/recência.
      let orderDateKpi: string = new Date().toLocaleDateString('en-CA', { timeZone: 'America/Sao_Paulo' });
      const dIncParts = pedido.infoCadastro?.dInc?.split('/');
      const dPrevParts = cab.data_previsao?.split('/');
      if (dIncParts && dIncParts.length === 3) {
        orderDateKpi = `${dIncParts[2]}-${dIncParts[1].padStart(2, '0')}-${dIncParts[0].padStart(2, '0')}`;
      } else if (dPrevParts && dPrevParts.length === 3) {
        orderDateKpi = `${dPrevParts[2]}-${dPrevParts[1].padStart(2, '0')}-${dPrevParts[0].padStart(2, '0')}`;
      }
      // created_at = MEIO-DIA UTC da data canônica. 12h de folga → created_at::date bate order_date_kpi
      // em UTC (edge) E America/Sao_Paulo (app); meia-noite UTC recuaria 1 dia em fuso negativo. Paridade
      // EXATA com o backfill/trigger (G6 universalizado em 20260624170000).
      const createdAt = `${orderDateKpi}T12:00:00.000Z`;

      // Get cached address/phone for this client
      const clientInfo = clientAddressCache.get(codigoCliente) || { address: '', phone: '' };

      // Itens (order_items) e preços (sales_price_history) deste pedido — entram na MESMA
      // transação da RPC (atômico com o pai). Mantém o filtro por codigo_produto e a regra
      // de preço (>0 + produto mapeado) do comportamento anterior.
      const itensRpc: Array<Record<string, unknown>> = [];
      const precosRpc: Array<Record<string, unknown>> = [];
      for (const det of detalhes) {
        const prod = det.produto || {};
        if (!prod.codigo_produto) continue;
        const productId = productMap.get(prod.codigo_produto) || null;
        // `null` = o Omie não informou; a RPC grava NULL em order_items.unit_price. O `|| 0`
        // daqui era a origem da margem negativa fabricada: receita 0 com custo cheio.
        const precoItem = precoUnitarioOmie(prod.valor_unitario);
        // Desconto CANÔNICO, em R$ da linha, pela régua única (_shared/desconto-omie.ts). Ela lê
        // o trio que a API do Omie realmente manda (`tipo_desconto` "V"/"P" + `valor_desconto` +
        // `percentual_desconto`) — `prod.desconto`, que o `discount` abaixo ainda usa, é uma chave
        // que a API NÃO tem, e por isso a coluna legado é 0 em 71.006 linhas por cegueira.
        //
        // `null` = não sei ler este desconto, e vai NULL para a coluna: `?? 0` aqui devolveria
        // receita cheia, indistinguível do caso legítimo "não há desconto". A base do percentual
        // é qtd × preço; sem preço não há base, e a régua degrada sozinha.
        // Quantidade SABIDA por construção: `apurarSubtotalPedido` acima já pulou o pedido com
        // quantidade desconhecida em item com código. `quantidadeSabidaOmie` lança se o guard
        // sumir — nunca inventa a unidade que o `|| 1` daqui inventava.
        const qtdItem = quantidadeSabidaOmie(prod.quantidade);
        const descontoItem = descontoItemOmie(prod, precoItem === null ? null : qtdItem * precoItem);
        itensRpc.push({
          customer_user_id: customerUserId,
          product_id: productId,
          omie_codigo_produto: prod.codigo_produto,
          quantity: qtdItem,
          unit_price: precoItem,
          // LEGADO, intocado de propósito: 5 consumidores ainda a leem como percentual e 2 como
          // valor. Como ela é 0 em todo o acervo, as duas fórmulas coincidem e ninguém erra hoje.
          // Mudá-la aqui ativaria a divergência — é entrega própria.
          discount: prod.desconto || 0,
          desconto_valor: descontoItem,
          hash_payload: `${hashPayload}_${prod.codigo_produto}`,
          // IDENTIDADE DE LINHA (`det.ide.codigo_item`). Medido em prod 2026-09-08: o
          // `ListarPedidos` — este MESMO endpoint — devolve o campo em 4.220/4.220 itens lidos
          // pelo `sync-reprocess`. Nascer com identidade é o que torna o guard de ambiguidade da
          // `reconciliar_pedidos_omie` INALCANÇÁVEL por construção, em vez de contornável.
          omie_codigo_item: normalizarCodigoItemOmie(det.ide?.codigo_item),
        });
        // O histórico de preço praticado já era fail-closed (só grava > 0) — mantido, agora
        // pela MESMA régua. Ele exige POSITIVO porque "preço praticado zero" não é preço.
        if (productId && precoItem !== null && precoItem > 0) {
          precosRpc.push({
            customer_user_id: customerUserId,
            product_id: productId,
            unit_price: precoItem,
          });
        }
      }

      contarItemSemCodigo(pulados, codigoPedido, detalhes.length, itensRpc.length);

      // G-a NO CLIENTE: identidade repetida entre linhas do MESMO pedido é PIOR que ausente —
      // ela cria a condição `G-b` da `reconciliar_pedidos_omie` (identidade duplicada no ATUAL),
      // que faz o reconciliador PULAR aquele pedido para sempre. Ausente é reversível (degrada
      // para o casamento por SKU, o comportamento de hoje); ambíguo GRAVADO congela o pedido.
      // Vale para o pedido inteiro, como o `v_ident` da RPC — a régua é por pedido, não por linha.
      const idsDoPedido = itensRpc.map((it) => (it.omie_codigo_item ?? null) as number | null);
      itensLidos += idsDoPedido.length;
      if (identidadeDistinta(idsDoPedido)) {
        itensComIdentidade += idsDoPedido.filter((c) => c !== null).length;
      } else {
        pedidosIdentidadeAmbigua++;
        for (const it of itensRpc) it.omie_codigo_item = null;
      }

      pedidosRpc.push({
        customer_user_id: customerUserId,
        created_by: null,
        items: itemsJson,
        subtotal,
        // `discount` do CABEÇALHO segue 0: o desconto já está DENTRO do subtotal/total (é do item,
        // não da capa). Pôr Σ desconto aqui faria o cupom impresso — que mostra "Subtotal" e, para
        // alguns CNPJs, "Desconto: −discount" — parecer descontar duas vezes.
        discount: 0,
        total: subtotal,
        status,
        omie_pedido_id: codigoPedido,
        omie_numero_pedido: String(numeroPedido || codigoPedido),
        account,
        hash_payload: hashPayload,
        created_at: createdAt,
        order_date_kpi: orderDateKpi,
        notes: cab.observacoes_pedido || null,
        customer_address: clientInfo.address || null,
        customer_phone: clientInfo.phone || null,
        itens: itensRpc,
        precos: precosRpc,
      });
    }

    // ── Escrita ATÔMICA pai+filhos via RPC (substitui os 2 inserts PostgREST não-transacionais
    // que deixavam pedidos órfãos sem itens). A RPC decide por pedido: insert (novo) / repair
    // (órfão de cabeçalho compatível) / skip (completo ou divergente). Ver migration
    // 20260617160000_criar_pedidos_com_itens.sql + prove em db/test-criar-pedidos-com-itens.sh.
    if (pedidosRpc.length > 0) {
      // Modo cursor: PRÉ-REGISTRA a identidade de cada pedido do lote ANTES de gravar. A janela só
      // completa quando o banco PROVA (sales_orders) que todos existem — não há mais intervalo entre
      // "gravar" e "anotar" em que um pedido some (2º challenge Codex, P2). Sem confirmação, LANÇA
      // antes de escrever: o release preserva a página em curso e a próxima passada a refaz.
      if (cursor) {
        const pendencias = pendenciasDoLote(pedidosRpc, pagina);
        if (pendencias.length > 0) {
          const pre = await registrarFalhasVendasCursor(supabase, account, cursor.df, cursor.dt, cursor.lease, pendencias);
          if (pre === 'perdido') { leasePerdido = true; break; }
          if (pre === 'erro') {
            throw new Error(`[sync_pedidos][${account}] sem confirmação do pré-registro de ${pendencias.length} pedido(s) da pág ${pagina} — não gravo sem a pendência anotada`);
          }
        }
      }
      const { data: rpcRes, error: rpcErr } = await supabase.rpc('criar_pedidos_com_itens', { p_pedidos: pedidosRpc });
      if (rpcErr) {
        // Money-path: a RPC é o ÚNICO caminho de escrita agora. Se ela falha (migration não
        // aplicada, grant, schema, conexão), LANÇAR — senão o sync fica verde sem gravar nada e
        // o fin_sync_log marca 'complete' mascarando perda total (achado /codex challenge).
        throw new Error(`[sync_pedidos][${account}] RPC criar_pedidos_com_itens falhou pág ${pagina}: ${rpcErr.message}`);
      }
      contarPuladosDaRpc(pulados, rpcRes, pedidosRpc);
      if (rpcRes) {
        const r = rpcRes as { inserted?: number; repaired?: number; items?: number; skipped_complete?: number; skipped_no_items?: number; divergence?: unknown[]; failed?: unknown[] };
        totalSynced += (r.inserted || 0) + (r.repaired || 0);
        totalItems += r.items || 0;
        skippedExisting += r.skipped_complete || 0;
        const divs = r.divergence || [];
        const fails = r.failed || [];
        totalFailed += fails.length;
        if (divs.length > 0) console.warn(`[sync_pedidos][${account}] ${divs.length} pedido(s) com cabeçalho divergente (Fase 2, NÃO reconciliado):`, JSON.stringify(divs.slice(0, 5)));
        if (fails.length > 0) console.error(`[sync_pedidos][${account}] ${fails.length} pedido(s) FALHARAM na RPC pág ${pagina}:`, JSON.stringify(fails.slice(0, 5)));
        // Modo cursor: anexa o SQLSTATE/mensagem aos pedidos falhos (já pré-registrados acima) — é o
        // diagnóstico que o staff vê no card. A completude NÃO depende disto: depende da prova em
        // sales_orders. Sem confirmação, LANÇA (a página é refeita e anotada de novo).
        if (cursor && fails.length > 0) {
          const registro = await registrarFalhasVendasCursor(supabase, account, cursor.df, cursor.dt, cursor.lease, falhasDaPagina(fails, pagina));
          if (registro === 'perdido') { leasePerdido = true; break; }
          if (registro === 'erro') {
            throw new Error(`[sync_pedidos][${account}] sem confirmação do registro de ${fails.length} pedido(s) falho(s) da pág ${pagina} — a janela não segue sem eles`);
          }
        }
        console.log(`[sync_pedidos][${account}] RPC pág ${pagina}: inserted=${r.inserted || 0} repaired=${r.repaired || 0} items=${r.items || 0} skip_completo=${r.skipped_complete || 0} skip_sem_item=${r.skipped_no_items || 0} divergencia=${divs.length} falhas=${fails.length} itens_com_codigo_item=${itensComIdentidade}/${itensLidos} identidade_ambigua=${pedidosIdentidadeAmbigua}`);
      }
    }

    // Vendedor da página INTEIRA (novo e já existente — o escritor casa só o que está no banco e
    // só escreve o que mudou). Depois da RPC dos pedidos: pedido novo já existe. Falha aqui não
    // derruba o import (pedido é dinheiro; vendedor é atribuição) — fica em `vendedor_falhas`.
    await registrarVendedoresDaPagina(
      supabase,
      account,
      pedidos,
      vendedorAcc,
    );
    // Condição de pagamento da página INTEIRA (leva 10, ./condicao-pedido.ts): o cupom do /sales e o /sales/print
    // imprimem o "Prazo" dela. Mesmo regime do vendedor: escritor único e idempotente; falha não derruba o import,
    // fica em `condicao_falhas`.
    await registrarCondicoesDaPagina(supabase, account, pedidos, condicaoAcc);

    console.log(`[sync_pedidos][${account}] Página ${pagina}/${totalPaginas} — ${pedidosRpc.length} processados, ${skippedNoClient} sem cliente, ${pedidosDescontoIlegivel} não publicados por desconto ilegível, ${pedidosQuantidadeIlegivel} por quantidade ilegível (acumulado)`);
    pagina++;
    pagesProcessed++;
  }

  // Completude = FIM REAL alcançado (null/página vazia), NUNCA pagina>totalPaginas.
  // Pausa (transitório/erro) ou budget de página esgotado ⟹ complete=false, retoma do `pagina`.
  const complete = reachedEnd && !leasePerdido;
  return { lastErrorMessage, leasePerdido, totalSynced, totalItems, totalFailed, skippedNoClient, skippedExisting, itensLidos, itensComIdentidade, pedidosIdentidadeAmbigua, pedidosDescontoIlegivel, amostraDescontoIlegivel, pedidosQuantidadeIlegivel, amostraQuantidadeIlegivel, ...pulados, ...vendedorAcc, ...condicaoAcc, totalPaginas, lastPage: pagina - 1, nextPage: complete ? null : pagina, complete, lastErrorKind };
}

// ── Reparo dos órfãos PRESOS (pai sem itens, fora da janela do cron) ──────────────────
// Recebe a lista de omie_pedido_id a reparar (calculada via psql-ro). Para cada um:
// ConsultarPedido no Omie → monta itens → chama a MESMA RPC criar_pedidos_com_itens, que só
// repara se o cabeçalho local for compatível (guard de divergência). customer_user_id/created_by/
// order_date_kpi vêm do PAI existente; total/status vêm do Omie ATUAL, para a RPC detectar pedido
// alterado (→ relatório, não reconcilia). Idempotente: reprocessar é seguro (RPC faz NOT EXISTS).
async function repararOrfaosItens(
  supabase: SupabaseClient,
  account: Account,
  pedidoIds: number[],
) {
  let reparados = 0, itens = 0, divergencias = 0, falhas = 0, semDados = 0, jaCompletos = 0;
  const divergenciaAmostra: unknown[] = [];
  // Órfão cujo líquido é desconhecido (desconto que a régua não sabe ler): NÃO vai à RPC. Com um
  // total parcial no payload, o G5 compararia contra o pai e poderia APROVAR o reparo errado.
  let descontoIlegivel = 0;
  const descontoIlegivelAmostra: number[] = [];
  // Órfão com quantidade NÃO SABIDA em item que vira linha: idem, não vai à RPC (que faria
  // `coalesce(quantity, 1)`). Motivo à parte do desconto.
  let quantidadeIlegivel = 0;
  const quantidadeIlegivelAmostra: number[] = [];
  // ConsultarPedido que o Omie NÃO respondeu (rate-limit/transitório esgotado): antes caía em `semDados`
  // como se o pedido não existisse. Motivo à parte — o órfão continua órfão e o operador re-roda.
  let consultaTransitoria = 0;
  const consultaTransitoriaAmostra: number[] = [];
  if (!Array.isArray(pedidoIds) || pedidoIds.length === 0) {
    return { reparados, itens, divergencias, falhas, semDados, jaCompletos, descontoIlegivel, descontoIlegivelAmostra, quantidadeIlegivel, quantidadeIlegivelAmostra, total: 0, divergenciaAmostra, consultaTransitoria, consultaTransitoriaAmostra };
  }

  // Pre-load product map (codigo_produto -> product_id). Leitura COMPLETA e fail-closed
  // (`_shared/mapas-paginados.ts`): o laço aqui descartava `error`, então página que falhava
  // virava "acabou" e o item do pedido órfão era reparado com `product_id: null` — reparo que
  // GRAVA a perda de vínculo em vez de corrigi-la (docs/agent/money-path.md §6).
  const productMap = await carregarProductMap(supabase as unknown as BancoPostgrest, account);

  // Busca os pais por hash_payload determinístico (omie_<account>_<pid>), NÃO por omie_pedido_id:
  // (account, omie_pedido_id) é duplicado por design (push×pull, ver onda1_fase0) → buscar por id
  // pegaria a linha errada (ex.: a do push com hash_payload NULL). O hash é único (índice parcial).
  const paiByHash = new Map<string, { customer_user_id: string; created_by: string | null; hash_payload: string; order_date_kpi: string | null }>();
  for (let i = 0; i < pedidoIds.length; i += 300) {
    const hashes = pedidoIds.slice(i, i + 300).map((pid) => `omie_${account}_${pid}`);
    const { data: pais } = await supabase
      .from('sales_orders')
      .select('customer_user_id, created_by, hash_payload, order_date_kpi')
      .in('hash_payload', hashes);
    for (const p of (pais || [])) paiByHash.set(p.hash_payload, p);
  }

  const LOTE = 20;
  for (let i = 0; i < pedidoIds.length; i += LOTE) {
    const lote = pedidoIds.slice(i, i + LOTE);
    const pedidosRpc: Array<Record<string, unknown>> = [];

    for (const pid of lote) {
      const pai = paiByHash.get(`omie_${account}_${pid}`);
      if (!pai) { semDados++; continue; } // sem pai (com hash omie) p/ esse id

      // throwOnTransient: sem ele, transitório esgotado devolvia `null` e virava `semDados` (= "o Omie não
      // tem") — ausência fabricada. Só OMIE_TRANSIENT é absorvido, POR ID; o resto segue lançando.
      let consulta: { pedido_venda_produto?: OmiePedidoVendaProduto } | OmiePedidoVendaProduto | null;
      try {
        consulta = await callOmieVendasApi(
          "produtos/pedido/", "ConsultarPedido", { codigo_pedido: pid }, account, { throwOnTransient: true },
        ) as { pedido_venda_produto?: OmiePedidoVendaProduto } | OmiePedidoVendaProduto | null;
      } catch (e) {
        if (!(e instanceof Error) || !e.message.startsWith("OMIE_TRANSIENT")) throw e;
        consultaTransitoria++;
        if (consultaTransitoriaAmostra.length < 20) consultaTransitoriaAmostra.push(pid);
        continue;
      }
      if (!consulta) { semDados++; continue; }
      const pv = ((consulta as { pedido_venda_produto?: OmiePedidoVendaProduto }).pedido_venda_produto ?? consulta) as OmiePedidoVendaProduto;
      const det: OmieDetalheItem[] = pv.det || [];
      const cab = pv.cabecalho || {};

      // O `total` daqui só serve ao G5 — comparar contra o total que o PAI gravou ao nascer. Por
      // isso tem de ser a MESMA conta do sync (mesma fórmula, mesmo universo de itens): antes o
      // reparo somava só itens com código e o sync somava todo `det`. `null` = líquido desconhecido.
      // Apurado ANTES de montar os itens: quantidade desconhecida pula o órfão sem nem chegar ao
      // laço (que lê a quantidade como SABIDA). Função pura — a ordem não muda o que vai à RPC.
      const apurado = apurarSubtotalPedido(det);
      if (apurado.itensQuantidadeIlegivel > 0) {
        quantidadeIlegivel++;
        if (quantidadeIlegivelAmostra.length < 20) quantidadeIlegivelAmostra.push(pid);
        continue;
      }
      if (apurado.subtotal === null) {
        descontoIlegivel++;
        if (descontoIlegivelAmostra.length < 20) descontoIlegivelAmostra.push(pid);
        continue;
      }

      const itensRpc: Array<Record<string, unknown>> = [];
      const precosRpc: Array<Record<string, unknown>> = [];
      for (const d of det) {
        const prod = d.produto || {};
        if (!prod.codigo_produto) continue;
        // `null` = o Omie não informou preço (ausente ≠ zero) — mesma régua do sync acima: o item
        // vai para a RPC com unit_price NULL em vez de um R$ 0,00 fabricado. `desc` é a chave
        // LEGADO (inexistente na API, sempre 0), que só alimenta a coluna legado `discount`.
        // Quantidade SABIDA: o guard acima já pulou o órfão com quantidade desconhecida.
        const qty = quantidadeSabidaOmie(prod.quantidade), price = precoUnitarioOmie(prod.valor_unitario), desc = prod.desconto || 0;
        const productId = productMap.get(prod.codigo_produto) || null;
        // Mesma régua do caminho principal — os dois escrevem na MESMA coluna, e uma delas
        // divergindo reintroduz a ambiguidade que esta frente inteira existe para fechar.
        itensRpc.push({
          customer_user_id: pai.customer_user_id, product_id: productId,
          omie_codigo_produto: prod.codigo_produto,
          quantity: qty, unit_price: price, discount: desc,
          desconto_valor: descontoItemOmie(prod, price === null ? null : qty * price),
          hash_payload: `${pai.hash_payload}_${prod.codigo_produto}`,
        });
        if (productId && price !== null && price > 0) precosRpc.push({ customer_user_id: pai.customer_user_id, product_id: productId, unit_price: price });
      }
      if (itensRpc.length === 0) { semDados++; continue; } // Omie tb não tem item válido (limite L2)

      // Cancelado no Omie (`infoCadastro.cancelado='S'`) vence a etapa — o Omie congela o pedido
      // cancelado na etapa em que ele estava (canon em _shared/omie-pedido.ts).
      const status = omieStatusDoPedido(cab.etapa, pv.infoCadastro);

      pedidosRpc.push({
        account, hash_payload: pai.hash_payload, omie_pedido_id: pid,
        customer_user_id: pai.customer_user_id, created_by: pai.created_by,
        total: apurado.subtotal, status, order_date_kpi: pai.order_date_kpi,
        itens: itensRpc, precos: precosRpc,
      });
    }

    if (pedidosRpc.length > 0) {
      const { data: r, error } = await supabase.rpc('criar_pedidos_com_itens', { p_pedidos: pedidosRpc });
      if (error) {
        falhas += pedidosRpc.length;
        console.error(`[reparar_orfaos][${account}] RPC falhou no lote ${i}:`, error.message);
      } else if (r) {
        const rr = r as { repaired?: number; items?: number; skipped_complete?: number; divergence?: unknown[]; failed?: unknown[] };
        reparados += rr.repaired || 0;
        itens += rr.items || 0;
        jaCompletos += rr.skipped_complete || 0;
        divergencias += (rr.divergence || []).length;
        falhas += (rr.failed || []).length;
        for (const d of (rr.divergence || [])) if (divergenciaAmostra.length < 20) divergenciaAmostra.push(d);
      }
    }
    console.log(`[reparar_orfaos][${account}] lote ${Math.floor(i / LOTE) + 1}: reparados=${reparados} itens=${itens} divergencias=${divergencias} falhas=${falhas} semDados=${semDados} descontoIlegivel=${descontoIlegivel} quantidadeIlegivel=${quantidadeIlegivel} consultaTransitoria=${consultaTransitoria}`);
  }

  return { reparados, itens, divergencias, falhas, semDados, jaCompletos, descontoIlegivel, descontoIlegivelAmostra, quantidadeIlegivel, quantidadeIlegivelAmostra, total: pedidoIds.length, divergenciaAmostra, consultaTransitoria, consultaTransitoriaAmostra };
}

// Buscar transportadora pelo nome (razão social) no Omie
async function buscarTransportadoraPorNome(nomeTransportadora: string, account: Account): Promise<number | null> {
  try {
    const result = await callOmieVendasApi(
      "geral/clientes/",
      "ListarClientes",
      {
        pagina: 1,
        registros_por_pagina: 5,
        clientesFiltro: { razao_social: nomeTransportadora },
      },
      account
    );
    const clientes: OmieClienteCadastro[] = (result?.clientes_cadastro as OmieClienteCadastro[] | undefined) || [];
    if (clientes.length > 0) {
      const codigo = clientes[0].codigo_cliente_omie ?? null;
      console.log(`[Omie Vendas][${account}] Transportadora '${nomeTransportadora}' encontrada: ${codigo}`);
      return codigo;
    }
  } catch (e) {
    console.warn(`[Omie Vendas][${account}] Erro ao buscar transportadora '${nomeTransportadora}':`, (e as Error).message);
  }
  return null;
}

// Buscar transportadora do cadastro do cliente
async function buscarTransportadoraCliente(codigoCliente: number, account: Account): Promise<number | null> {
  try {
    const result = (await callOmieVendasApi(
      "geral/clientes/",
      "ConsultarCliente",
      { codigo_cliente_omie: codigoCliente },
      account
    )) as OmieClienteCadastro | null;
    const codTransp = result?.codigo_transportadora;
    if (codTransp && Number(codTransp) > 0) {
      console.log(`[Omie Vendas][${account}] Cliente ${codigoCliente} tem transportadora: ${codTransp}`);
      return Number(codTransp);
    }
  } catch (e) {
    console.warn(`[Omie Vendas][${account}] Erro ao consultar transportadora do cliente ${codigoCliente}:`, (e as Error).message);
  }
  return null;
}

// Cache de transportadora padrão por empresa (evitar busca repetida)
const transportadoraCache: Record<string, number | null> = {};

async function getTransportadoraPadrao(account: Account): Promise<number | null> {
  if (account in transportadoraCache) return transportadoraCache[account];
  const nome = account === "oben" ? "Oben Comercio LTDA" : "Colacor Comercial LTDA";
  const codigo = await buscarTransportadoraPorNome(nome, account);
  transportadoraCache[account] = codigo;
  return codigo;
}

// Config por empresa para criação de pedido
function getAccountConfig(account: Account) {
  if (account === "colacor") {
    return {
      codigo_categoria: "1.01.01",
      codigo_conta_corrente: 394054131,
      obs_prefix: OBS_PREFIX.colacor,
    };
  }
  return {
    codigo_categoria: "1.01.01",
    codigo_conta_corrente: 8693825504,
    obs_prefix: OBS_PREFIX.oben,
  };
}

// ── Guard money-path (espelha src/services/orderSubmission/priceGuard.ts —
// `isInvalidProductPrice`; Deno não importa de src/). Item de PRODUTO a preço ≤ 0 / NaN /
// Infinity NUNCA pode virar PV no Omie: valor zerado = pedido cobrado errado / prejuízo, e
// fica invisível ao cockpit de markup / Régua de Preço (que filtram preco > 0). Esta é a
// fronteira definitiva — cobre TODAS as vias num só ponto: envio do unified-order
// (submitOrder), conversão de orçamento (SalesQuotes) e edição de pedido (useSalesOrderEdit).
// Só trafegam produtos aqui (afiação tem fluxo próprio), logo não há R$0 legítimo.
// `typeof === "number"` endurece a borda: o payload é JSON cru, não confiável. ──
function isInvalidOmieItemPrice(valor: unknown): boolean {
  return !(typeof valor === "number" && Number.isFinite(valor) && valor > 0);
}

function assertOmieItemPricesValid(
  items: Array<{ valor_unitario?: number; descricao?: string; omie_codigo_produto?: number | string }>,
): void {
  const invalidos = items.filter((it) => isInvalidOmieItemPrice(it.valor_unitario));
  if (invalidos.length > 0) {
    const nomes = invalidos
      .map((it) => it.descricao || (it.omie_codigo_produto != null ? String(it.omie_codigo_produto) : "item sem nome"))
      .join(", ");
    throw new Error(
      `Pedido rejeitado (preço inválido): item(ns) de produto com preço R$ 0 ou negativo: ${nomes}. Corrija o preço antes de enviar ao Omie.`,
    );
  }
}

// ── Guard money-path (ATIVO) — par do assertOmieItemPricesValid acima. Produto desativado no
// Omie (omie_products.ativo=false) NUNCA pode virar/alterar PV: orçamento antigo carrega produto
// depois desativado, e ~50–75% do espelho está inativo. Espelha a semântica do gate de ativo do
// tint (#894): SÓ ativo===false bloqueia (coluna default true; ausente do espelho = desatualizado,
// NÃO desativação → libera, pra não travar venda legítima). Cobre conversão de orçamento + edição
// (vias que furam o preflight de ativo do #897, só no wizard); valida por omie_codigo_produto +
// account (a conversão só tem o código). Oráculo puro em src/services/orderSubmission/ativoGate.ts. ──
async function assertOmieItemsAtivos(
  supabase: SupabaseClient,
  items: Array<{ omie_codigo_produto?: number | string; descricao?: string }>,
  account: Account,
): Promise<void> {
  const codigos = Array.from(
    new Set((items ?? []).map((it) => Number(it?.omie_codigo_produto)).filter((c) => Number.isFinite(c))),
  );
  if (codigos.length === 0) return;
  const { data, error } = await supabase
    .from("omie_products")
    .select("omie_codigo_produto, ativo")
    .eq("account", account)
    .in("omie_codigo_produto", codigos);
  // Fail-closed: sem confirmar o status no espelho, não cria/altera PV (venda atrasada é recuperável;
  // PV de produto desativado, não).
  if (error) {
    throw new Error(`Pedido rejeitado: falha ao validar produtos ativos no Omie (${error.message}). Tente novamente.`);
  }
  const inativos = new Set<number>();
  for (const r of (data ?? []) as Array<{ omie_codigo_produto: number | string; ativo: boolean | null }>) {
    if (r.ativo === false) {
      const c = Number(r.omie_codigo_produto);
      if (Number.isFinite(c)) inativos.add(c);
    }
  }
  const vistos = new Set<number>();
  const bloqueados: string[] = [];
  for (const it of items) {
    const cod = Number(it?.omie_codigo_produto);
    if (!Number.isFinite(cod) || vistos.has(cod) || !inativos.has(cod)) continue;
    vistos.add(cod);
    bloqueados.push(it.descricao || String(cod));
  }
  if (bloqueados.length > 0) {
    throw new Error(
      `Pedido rejeitado (produto desativado no Omie): ${bloqueados.join(", ")}. Reative o produto no Omie ou remova-o do pedido.`,
    );
  }
}

// [2026-07-16] `codeBelongsToWrongAccount` (P0-A) foi REMOVIDO daqui — não restaure sem ler isto.
// Ele provava "conta errada" pelo rótulo `empresa_omie` do espelho `omie_clientes`, e o rótulo é
// DEFAULT POLUÍDO: 6909/6909 linhas da prod são 'colacor' (ZERO 'oben'), com código oben do bulk
// syncCustomers morando sob esse rótulo. Para account='oben' a prova positiva era estruturalmente
// falsa — `matchesTarget` nunca casava e QUALQUER código conhecido acusava. Barrou o PC 214820 com
// o código oben CORRETO. O design do P0-B (§4.3) já o dava como redundante: a divergência
// advisory×derivado em decideAccountIdentity é fail-closed e cobre o mesmo ataque com a âncora certa
// (documento + API Omie), sem depender de rótulo local. Invariante em edge-money-path-invariants.

// MIRROR-START omie derive-account-identity — espelhado verbatim em supabase/functions/omie-vendas-sync/index.ts
// Decisão de identidade Omie por conta (money-path P0-B). PURA: recebe dados já buscados (espelho local
// + matches da API Omie) e decide o código autoritativo OU fail-closed. Precisão>recall: ambiguidade,
// ausência confirmada, divergência com o código do payload, ou código não-representável = REJECT.
// A âncora (documento) e o I/O (buscar espelho/Omie, backfill) ficam no chamador; aqui só a decisão.
interface MirrorRow { omie_codigo_cliente: number; omie_codigo_vendedor: number | null; empresa_omie: string }
interface OmieMatch { codigo_cliente: number; codigo_vendedor: number | null }
interface DecideInput {
  account: string;
  /** Código que o cliente mandou no payload — ADVISORY (verificado contra o derivado). */
  suppliedCodigo: number | null;
  /** Linhas de omie_clientes dos users do documento (qualquer empresa). */
  mirrorRows: ReadonlyArray<MirrorRow>;
  /** buscarClienteVendas(registros_por_pagina:2) na conta; null = o chamador ainda não buscou. */
  omieMatches: ReadonlyArray<OmieMatch> | null;
}
type DecideResult =
  | { ok: true; source: 'mirror' | 'omie'; codigo_cliente: number; codigo_vendedor: number | null; backfill: boolean }
  | { ok: false; needOmie: true }
  | { ok: false; reason: 'ambiguous_mirror' | 'ambiguous_omie' | 'absent' | 'divergence' | 'unsafe_integer' };

// bigint-safe: compara como string decimal canônica (códigos Omie são bigint; Number perde precisão ≥ 2^53).
const sameCode = (a: number, b: number): boolean => String(a) === String(b);

function decideAccountIdentity(input: DecideInput): DecideResult {
  const { account, suppliedCodigo, mirrorRows, omieMatches } = input;

  // 1. Espelho, restrito à conta alvo (linhas de OUTRA conta são ignoradas — não acusam nem servem).
  const naConta = mirrorRows.filter((r) => r.empresa_omie === account);
  const distintos = [...new Map(naConta.map((r) => [String(r.omie_codigo_cliente), r])).values()];

  let cand: { codigo_cliente: number; codigo_vendedor: number | null; source: 'mirror' | 'omie'; backfill: boolean };

  if (distintos.length === 1) {
    cand = { codigo_cliente: distintos[0].omie_codigo_cliente, codigo_vendedor: distintos[0].omie_codigo_vendedor, source: 'mirror', backfill: false };
  } else if (distintos.length > 1) {
    return { ok: false, reason: 'ambiguous_mirror' };
  } else {
    // 0 no espelho → precisa da API Omie
    if (omieMatches === null) return { ok: false, needOmie: true };
    if (omieMatches.length > 1) return { ok: false, reason: 'ambiguous_omie' }; // duplicata-CNPJ — não chuta
    if (omieMatches.length === 0) return { ok: false, reason: 'absent' };
    cand = { codigo_cliente: omieMatches[0].codigo_cliente, codigo_vendedor: omieMatches[0].codigo_vendedor, source: 'omie', backfill: true };
  }

  // 2. Segurança de representação (bigint): código fora do range seguro não vai pro Omie.
  if (!Number.isSafeInteger(cand.codigo_cliente) || cand.codigo_cliente <= 0) return { ok: false, reason: 'unsafe_integer' };

  // 3. Divergência: o código do payload é advisory; se contradiz o derivado, fail-closed (não override).
  if (suppliedCodigo != null && !sameCode(suppliedCodigo, cand.codigo_cliente)) return { ok: false, reason: 'divergence' };

  return { ok: true, source: cand.source, codigo_cliente: cand.codigo_cliente, codigo_vendedor: cand.codigo_vendedor, backfill: cand.backfill };
}
// MIRROR-END

// [PR-1/A1] O fail-closed doc→user (doc com 2+ users FORA do mapa) migrou do TS para a RPC SQL
// omie_sync_identity_snapshot (snapshot atômico). O helper abaixo valida o CONTRATO da resposta.
// MIRROR-START omie identity-snapshot-parse — espelhado verbatim nos edges omie-vendas-sync e omie-analytics-sync
// Valida o CONTRATO JSON da RPC omie_sync_identity_snapshot e constrói os mapas. FAIL-CLOSED (Codex
// challenge PR-1): supabase-js .rpc() resolve {error} — error=null só prova HTTP/SQL bem-sucedido, NÃO o
// contrato. Uma RPC revertida/malformada pode devolver HTTP 200 com {doc_to_user:null,...}; o `?? {}` a
// degradaria para Map(0) SILENCIOSO (vendas pula pedidos, analytics não vincula) sem SQLSTATE. Aqui shape
// inválido (null/array/tipo errado/valor não-UUID/doc ambíguo vazado em doc_to_user) LANÇA — precisão>recall.
const OMIE_SNAPSHOT_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
// PR-2/A2: código Omie decimal puro. NÃO usar só `Number()`: ele aceita '0x10' (16), '1e3' (1000),
// ' 12 ' e '' (0) — cada um vira um código de cliente FABRICADO no cache do sync, que é a família
// `Number(null)===0` aplicada a uma CHAVE de identidade. Só dígitos, sem zero à esquerda.
const OMIE_SNAPSHOT_CODIGO_RE = /^[1-9][0-9]*$/;

function parseIdentitySnapshot(
  snap: unknown,
): {
  docToUserMap: Map<string, string>;
  ambiguousDocs: Set<string>;
  clientToUser: Map<number, string>;
  revokedClientCodes: Set<number>;
} {
  if (!snap || typeof snap !== "object" || Array.isArray(snap)) {
    throw new Error("identity snapshot: resposta não é objeto (fail-closed)");
  }
  const s = snap as Record<string, unknown>;
  const d2u = s.doc_to_user;
  const amb = s.ambiguous_docs;
  if (!d2u || typeof d2u !== "object" || Array.isArray(d2u)) {
    throw new Error("identity snapshot: doc_to_user ausente ou não-objeto (fail-closed)");
  }
  if (!Array.isArray(amb)) {
    throw new Error("identity snapshot: ambiguous_docs ausente ou não-array (fail-closed)");
  }
  const ambiguousDocs = new Set<string>();
  for (const doc of amb) {
    if (typeof doc !== "string") throw new Error("identity snapshot: ambiguous_docs com item não-string (fail-closed)");
    ambiguousDocs.add(doc);
  }
  const docToUserMap = new Map<string, string>();
  for (const [doc, user] of Object.entries(d2u)) {
    if (typeof user !== "string" || !OMIE_SNAPSHOT_UUID_RE.test(user)) {
      throw new Error("identity snapshot: user_id não-UUID em doc_to_user (fail-closed)");
    }
    // disjunção: um doc não pode estar em doc_to_user E em ambiguous_docs (seria fail-open da RPC)
    if (ambiguousDocs.has(doc)) {
      throw new Error("identity snapshot: doc presente em doc_to_user E ambiguous_docs — fail-open da RPC (fail-closed)");
    }
    docToUserMap.set(doc, user);
  }
  // PR-2/A2 — PROVA POSITIVA código Omie → user, por conta. Vazio é o estado ESPERADO enquanto o
  // omie-analytics-sync não repovoar `evidence_document_normalized` (o backfill é NULL, fail-closed):
  // o leitor degrada para o comportamento de hoje. Ausente/não-objeto, porém, é contrato QUEBRADO —
  // uma RPC anterior ao PR-1 não tem a chave, e aí `{}` silencioso seria indistinguível de "sem prova".
  const c2u = s.client_to_user;
  if (!c2u || typeof c2u !== "object" || Array.isArray(c2u)) {
    throw new Error("identity snapshot: client_to_user ausente ou não-objeto (fail-closed)");
  }
  // A prova v1 é só `source='document'`, e ela exige um doc ÚNICO apontando para o MESMO user do
  // vínculo — logo TODO user provado está, por construção, no contradomínio de doc_to_user. Um user
  // fora dele significa que a RPC no ar não é a deste contrato (revertida, ou já com manual/code):
  // fail-closed em vez de confiar num vínculo cuja regra não conhecemos.
  const usuariosComDocUnico = new Set(docToUserMap.values());
  const clientToUser = new Map<number, string>();
  for (const [codigo, user] of Object.entries(c2u)) {
    if (typeof user !== "string" || !OMIE_SNAPSHOT_UUID_RE.test(user)) {
      throw new Error("identity snapshot: user_id não-UUID em client_to_user (fail-closed)");
    }
    if (!OMIE_SNAPSHOT_CODIGO_RE.test(codigo) || !Number.isSafeInteger(Number(codigo))) {
      throw new Error("identity snapshot: código de cliente inválido em client_to_user (fail-closed)");
    }
    if (!usuariosComDocUnico.has(user)) {
      throw new Error("identity snapshot: user de client_to_user fora de doc_to_user — RPC divergente do contrato v1 (fail-closed)");
    }
    clientToUser.set(Number(codigo), user);
  }
  // PR-2/A2 — REVOGAÇÃO. Sem ela a prova só OMITE, e omitir não corrige nada: o código obsoleto
  // continua no cache do leitor. Aqui vêm os códigos cuja evidência EXISTE mas deixou de sustentar o
  // vínculo (doc migrou de dono, virou ambíguo, ou o profile sumiu) — o leitor os REMOVE do cache e
  // refaz pela API. Ausente/não-array é contrato QUEBRADO: `[]` silencioso reabriria o fail-open.
  const rev = s.revoked_client_codes;
  if (!Array.isArray(rev)) {
    throw new Error("identity snapshot: revoked_client_codes ausente ou não-array (fail-closed)");
  }
  const revokedClientCodes = new Set<number>();
  for (const codigo of rev) {
    if (typeof codigo !== "string" || !OMIE_SNAPSHOT_CODIGO_RE.test(codigo) || !Number.isSafeInteger(Number(codigo))) {
      throw new Error("identity snapshot: código de cliente inválido em revoked_client_codes (fail-closed)");
    }
    const cod = Number(codigo);
    // disjunção: um código não pode ser provado E revogado (seria fail-open da RPC). A UNIQUE
    // (omie_codigo_cliente, account) garante 1 linha por código/conta, então os dois conjuntos nascem
    // disjuntos; ver os dois juntos significa que a RPC no ar não é a deste contrato.
    if (clientToUser.has(cod)) {
      throw new Error("identity snapshot: código em client_to_user E revoked_client_codes — fail-open da RPC (fail-closed)");
    }
    revokedClientCodes.add(cod);
  }
  return { docToUserMap, ambiguousDocs, clientToUser, revokedClientCodes };
}
// MIRROR-END

// MIRROR-START omie prova-positiva-cache — espelhado verbatim de src/lib/omie/omie-identity-snapshot.ts
// PR-2/A2: sobrepõe a PROVA POSITIVA (`client_to_user`) ao cache de identidade montado da view fresca
// `omie_customer_account_map_fresco`. O cache é vínculo por AUSÊNCIA DE CONTRAINDICAÇÃO — a view só
// atesta "existe vínculo com menos de 7 dias", nunca QUAL documento o provou; a prova vem do mesmo
// snapshot MVCC de `doc_to_user` e exige evidência viva, única e consistente. Onde há prova, ela VENCE.
// MUTA o cache de propósito: é a fronteira única por onde toda leitura de dono de pedido passa (o
// `clientCache.get()` que decide o dono, e o `resolveClientUserId` dos códigos ausentes). Uma correção
// feita só dentro de resolveClientUserId seria inerte justamente no caso do achado — o vínculo obsoleto
// mora NO cache, e resolveClientUserId só roda para quem está FORA dele.
// `divergencias` e `revogados` são os sensores do achado em produção. `cobertura` é o denominador —
// enquanto o writer não repovoar a evidência, os dois conjuntos vêm vazios e a função é no-op (nasce
// INERTE). Ausência de prova NUNCA apaga o cache: degrada para o status quo, não fabrica nem zera.
//
// A REVOGAÇÃO é o que de fato fecha o achado, e sobrepor positivos não a substitui (challenge Codex
// xhigh): a prova só EMITE o código quando a evidência ainda concorda com a linha que alimenta a view,
// então em estado estável ela sempre concorda — omitir o vínculo podre deixa o cache servindo-o igual.
// Remover do cache faz o código cair em `unknownCodes` e ser refeito pelo ConsultarCliente, que resolve
// pelo doc ATUAL do Omie via doc_to_user. Por isso o `delete` tem de acontecer ANTES de `unknownCodes`.
function aplicarProvaPositivaNoCache(
  cache: Map<number, string | null>,
  prova: ReadonlyMap<number, string>,
  revogados: ReadonlySet<number>,
): { cacheDaView: number; provados: number; divergencias: number; revogados: number; cobertura: number } {
  const cacheDaView = cache.size;
  // Teto de sanidade ANTES de mutar (2ª rodada do challenge Codex xhigh). Revogar é caro: cada código
  // removido vira uma chamada ConsultarCliente no fallback. Transferência de documento é rara, então
  // revogação em MASSA não é a realidade — é assinatura de snapshot degradado (doc_to_user parcial,
  // migration meio-aplicada, conta errada no p_account). Nesse estado, empurrar milhares de códigos
  // para a API do Omie derrubaria o run por rate-limit de qualquer forma, só que depois de já ter
  // gravado metade dos pedidos. Abortar aqui é a mesma decisão, tomada cedo e com nome: o run pausa e
  // retoma na próxima janela (a RPC de criação de pedidos é idempotente), nada se perde e o alarme
  // aparece. 30% é folgado de propósito — pega catástrofe, não regula o regime normal.
  //
  // O PISO de 100 não é detalhe: percentual sobre denominador pequeno é ruído. Numa conta com 3
  // clientes no cache, revogar 1 já daria 33% e abortaria o sync inteiro por um caso banal. Abaixo de
  // 100 o volume absoluto de chamadas é pequeno por definição, então não há catástrofe a evitar —
  // o guard só faz sentido onde a proporção significa alguma coisa.
  if (cacheDaView >= 100 && revogados.size > cacheDaView * 0.3) {
    throw new Error(
      `identity snapshot: ${revogados.size} de ${cacheDaView} vínculos do cache revogados (>30%) — ` +
        `revogação em massa é sinal de snapshot degradado, não de realidade; abortando fail-closed`,
    );
  }
  let divergencias = 0;
  for (const [codigo, userProvado] of prova) {
    const doCache = cache.get(codigo);
    if (doCache !== undefined && doCache !== userProvado) divergencias++;
    cache.set(codigo, userProvado);
  }
  // Depois da sobreposição, de propósito: os conjuntos são disjuntos por construção (e o parser
  // assere isso), mas se algum dia deixarem de ser, a revogação vence — fail-closed, não fail-open.
  let revogadosNoCache = 0;
  for (const codigo of revogados) {
    if (cache.delete(codigo)) revogadosNoCache++;
  }
  return {
    cacheDaView,
    provados: prova.size,
    divergencias,
    revogados: revogadosNoCache,
    cobertura: cacheDaView > 0 ? Math.round((prova.size / cacheDaView) * 100) : 0,
  };
}
// MIRROR-END

// Resolve os matches de cliente por documento na conta pelo lookup ESTRITO (_shared/lookup-cliente-estrito.ts): pagina até
// a página vazia e confere o documento de TODO registro. 0 ou 1 match; ambíguo/divergente/resposta inválida LANÇAM com a
// marca (o chamador rejeita o envio); transitório segue lançando OMIE_TRANSIENT (ausência só como página vazia válida).
async function buscarClienteVendasMatches(document: string, account: Account = "oben"): Promise<OmieMatch[]> {
  const documentClean = normalizarDocumento(document);
  return await matchesDoPedido(documentClean, account, listarClientesPorDocumento(documentClean, account));
}

// Deriva a identidade Omie AUTORITATIVA de (documento do pedido, conta) — money-path P0-B. Âncora = documento
// (imune ao fallback customer_user_id || user.id). Omie-por-doc → fail-closed. Sem espelho: ver o bloco
// abaixo (o rótulo local não prova conta e o backfill barrava PV legítimo).
async function deriveOmieAccountIdentity(
  supabase: SupabaseClient,
  soRow: { customer_user_id: string | null; customer_document: string | null; created_by: string | null },
  account: Account,
  suppliedCodigo: number | null,
): Promise<{ codigo_cliente: number; codigo_vendedor: number | null }> {
  const rawDoc = (soRow.customer_document || "").trim();
  // Gramática ESTRITA (documentoParaCadastro, via docDoPedido): `123ABC45678909` virava o CPF 12345678909 de
  // OUTRA pessoa pelo só-dígitos (Codex ALTO, v1.28). PROD 2026-10-27: 0 documentos com letra em sales_orders e
  // profiles; 5.668/5.668 profiles na gramática numérica.
  let doc = docDoPedido(rawDoc);
  // Fallback p/ profiles.document SÓ quando customer_user_id é CONFIÁVEL (≠ created_by). O submit faz
  // customer_user_id = customerUserId || created_by → quando cai no created_by (staff sem cliente local),
  // derivar do doc do VENDEDOR rotearia o PV pro vendedor (Codex P1 #1). Sem doc confiável → fail-closed.
  if (!doc && soRow.customer_user_id && soRow.customer_user_id !== soRow.created_by) {
    const { data: prof } = await supabase.from("profiles").select("document").eq("user_id", soRow.customer_user_id).maybeSingle();
    doc = docDoPedido(prof?.document);
  }
  if (!doc) {
    throw new Error(`Pedido rejeitado: sem documento CONFIÁVEL do cliente para provar a identidade Omie na conta ${account} — envio bloqueado (não roteia pelo vendedor).`);
  }

  // [2026-07-16] Espelho `omie_clientes` FORA do caminho de PV — a leitura era morta e a escrita
  // bloqueava. Não religue sem antes re-rotular o espelho por conta (a "Fatia 3" nunca aconteceu):
  //  • LER era inútil: mirrorRows filtrava `empresa_omie = account`, e o rótulo é DEFAULT POLUÍDO —
  //    6909/6909 linhas da prod são 'colacor' (ZERO 'oben'/'colacor_sc'), e 'colacor' já era forçado
  //    a [] pelo BUG-1. O fast-path NUNCA casava em NENHUMA conta: a API Omie por documento sempre
  //    foi o caminho real. Remover não muda comportamento nem adiciona 1 chamada sequer.
  //  • ESCREVER bloqueava: o backfill upsertava sob `unique_user_omie UNIQUE(user_id)` — a constraint
  //    REAL da prod (o design §4.4 assumiu `(user_id, empresa)`, e o harness espelhou a suposição, por
  //    isso o teste nunca viu). Com a linha 'colacor' do user já presente, o INSERT 'oben' violava a
  //    UNIQUE → a RPC devolve 'contested' → este edge barrava um PV LEGÍTIMO (2º bloqueio, em série
  //    com o P0-A; ambos atingiram o PC 214820). Auto-cura do espelho é trabalho do sync diário, não
  //    do caminho de dinheiro — e a proof-table account-correta é `omie_customer_account_map`.
  // Sobra UMA fonte autoritativa: documento (âncora) + API Omie, com divergência advisory×derivado,
  // ambiguidade, ausência e bigint fora de range todos fail-closed em decideAccountIdentity.
  let omieMatches: OmieMatch[];
  try {
    omieMatches = await buscarClienteVendasMatches(doc, account);
  } catch (e) {
    throw erroDeIdentidadeDoPedido(e, account);
  }
  const decision = decideAccountIdentity({ account, suppliedCodigo, mirrorRows: [], omieMatches });
  if (!decision.ok) {
    const reason = "reason" in decision ? decision.reason : "unknown";
    throw new Error(`Pedido rejeitado: identidade Omie do cliente na conta ${account} não pôde ser provada (${reason}) — envio bloqueado para não registrar no cliente errado.`);
  }
  return { codigo_cliente: decision.codigo_cliente, codigo_vendedor: decision.codigo_vendedor };
}

// Criar pedido de venda no Omie
// Pontas reais do caminho NOVO (./recibo-pv.ts): banco (RPCs da migration 20261203230000) e Omie. Toda falha de
// RPC LANÇA com o código — inclusive PGRST202 (RPC ausente): o recibo não tem fallback legado.
function depsReciboPv(supabase: SupabaseClient, account: Account): DepsReciboPv {
  // O nome da RPC é LITERAL em cada call-site (`supabase.rpc("x", …)`): o `preflight:rpcs` não lê nome por indireção e,
  // sem a lista completa, o `pendencias:pacote` recusa liberar o deploy (lição de 2026-11-07, radar-socios).
  const conferir = (nome: string, r: { data: unknown; error: { code?: string; message: string } | null }) => {
    if (r.error) throw new Error(`${nome} falhou [${r.error.code ?? "sem código"}]: ${r.error.message}`);
    return r.data;
  };
  const infoDe = (c: unknown) => {
    const r = (c ?? {}) as { pedido_venda_produto?: Record<string, unknown> } & Record<string, unknown>;
    const pv = (r.pedido_venda_produto ?? r) as { cabecalho?: { etapa?: string }; infoCadastro?: { cancelado?: string } };
    return { etapa: pv.cabecalho?.etapa, info: pv.infoCadastro };
  };
  return {
    registrarDespacho: async (reciboId) => {
      const d = conferir("registrar_despacho", await supabase.rpc("registrar_despacho", { p_recibo_id: reciboId })) as { despacho_id?: unknown } | null;
      if (typeof d?.despacho_id !== "string" || d.despacho_id === "") {
        throw new Error(`registrar_despacho não devolveu o despacho (${JSON.stringify(d)}) — nada enviado ao Omie.`);
      }
      return d.despacho_id;
    },
    concluirDespacho: async (despachoId, desfecho) => {
      conferir("concluir_despacho", await supabase.rpc("concluir_despacho", { p_despacho_id: despachoId, p_desfecho: desfecho }));
    },
    incluirPedido: async (payload, antesDeReenviar) => {
      // throwOnTransient: rate-limit esgotado LANÇA (null seria ambíguo) e o despacho fecha como transporte.
      return await callOmieVendasApi("produtos/pedido/", "IncluirPedido", payload, account, { throwOnTransient: true, antesDeReenviar });
    },
    consultarPedido: async (chave) =>
      await callOmieVendasApi("produtos/pedido/", "ConsultarPedido", { codigo_pedido_integracao: chave }, account, { throwOnTransient: true }),
    confirmarRecibo: async (args) => conferir("confirmar_recibo", await supabase.rpc("confirmar_recibo", { ...args })) as ResultadoConfirmacao,
    // B1a: a leitura do ERP é registrada ANTES do ConsultarPedido (migration 20261205200000).
    iniciarLeitura: async (reciboId) => {
      const l = conferir("iniciar_leitura_recibo", await supabase.rpc("iniciar_leitura_recibo", { p_recibo_id: reciboId })) as { leitura_id?: unknown } | null;
      if (typeof l?.leitura_id !== "string" || l.leitura_id === "") {
        throw new Error(`iniciar_leitura_recibo não devolveu a leitura (${JSON.stringify(l)}) — nada consultado.`);
      }
      return l.leitura_id;
    },
    concluirLeitura: async (leituraId) => {
      conferir("concluir_leitura_recibo", await supabase.rpc("concluir_leitura_recibo", { p_leitura_id: leituraId }));
    },
    registrarCancelamento: async ({ chave, erpId, prova, leituraId }) => {
      conferir("registrar_cancelamento_observado", await supabase.rpc("registrar_cancelamento_observado", {
        p_account: account, p_chave: chave, p_erp_id: erpId, p_prova: prova, p_leitura_id: leituraId,
      }));
    },
    // Mais estrito que o do caminho antigo: só a chave do PEDIDO já cadastrada é duplicata ("Pedido já cadastrado para
    // o Código de Integração [...]"). Produto/cliente (já cadastrado ou não) é recusa: na dúvida, desfecho ambíguo e
    // a recuperação pela consulta decide — nunca uma duplicata presumida.
    ehDuplicidade: ehDuplicidadeDoPedido,
    // B6 (P2-1): só a fault de resposta RECEBIDA sem tentativa ambígua (FaultDefinitivoOmie) fecha como 'recusado'.
    ehRecusaDefinitiva: ehRecusaDefinitivaOmie,
    // Cancelado vence e ausente ≠ 'N' (mesma regra do caminho antigo).
    cancelado: (c) => {
      const { etapa, info } = infoDe(c);
      return omieStatusDoPedido(etapa, info) === "cancelado" || info?.cancelado !== "N";
    },
    cancelamentoComprovado: (c) => provaDeCancelamento(c),
    payloadReconciliado: (c) => payloadDoPvReconciliado(c),
    log: (m) => console.warn(`[Omie Vendas][${account}] ${m}`),
  };
}

// B5 (P1-1): as pontas da resolução da tentativa anterior (resolver_recibo). A consulta pela chave usa o MESMO
// classificador da exclusão: só o EOF do contrato ou o fault "não cadastrado" afirmam ausência.
function depsResolverRecibo(supabase: SupabaseClient, account: Account): DepsResolverRecibo {
  const pv = depsReciboPv(supabase, account);
  return {
    resolver: async ({ reciboId, versao, despachos, consulta }) => {
      const r = await supabase.rpc("resolver_recibo", {
        p_recibo_id: reciboId, p_versao: versao, p_despachos: despachos, p_consulta: consulta,
      });
      if (r.error) throw new Error(`resolver_recibo falhou [${r.error.code ?? "sem código"}]: ${r.error.message}`);
      // Resposta vazia não é "resolvido": o resolverReciboAnterior LANÇA sem resultado/estado legíveis.
      const d: unknown = r.data;
      return (d !== null && typeof d === "object" ? d : {}) as { resultado?: unknown; estado?: unknown };
    },
    consultarPorChave: (chave) =>
      consultaPorChaveClassificada(() =>
        callOmieVendasApi("produtos/pedido/", "ConsultarPedido", { codigo_pedido_integracao: chave }, account, { throwOnTransient: true })
      ),
    iniciarLeitura: pv.iniciarLeitura,
    concluirLeitura: pv.concluirLeitura,
    reconciliar: (recibo, lido) => reconciliarPvPorRecibo(pv, recibo, lido),
    log: pv.log,
  };
}

async function criarPedidoVenda(
  supabase: SupabaseClient,
  salesOrderId: string,
  codigoCliente: number,
  codigoVendedor: number | null,
  items: Array<{
    omie_codigo_produto: number;
    quantidade: number;
    valor_unitario: number;
    descricao?: string;
    tint_cor_id?: string;
    tint_nome_cor?: string;
  }>,
  observacao?: string,
  codigoParcela?: string,
  account: Account = "oben",
  quantidadeVolumes?: number,
  ordemCompra?: string,
  // Pedidos programados (Lider): mensagem fixa + nº do PC nas informações
  // complementares da NF e no campo dedicado "Nº do Pedido do Cliente".
  dadosAdicionaisNf?: string,
  numeroPedidoCliente?: string,
  // Data prometida ao cliente, já no formato do Omie (`previsaoEntregaOmie`); null = não vai.
  previsaoEntrega?: string | null,
  // PR-A do 2.2: com o recibo por conta, o envio segue o caminho NOVO (./recibo-pv.ts) — despacho antes do HTTP,
  // valor LIDO do ERP, confirmação atômica (confirmar_recibo, que chama atp_confirmar_pv). Ausente = caminho antigo.
  recibo?: ReciboEnvio | null,
) {
  // Determinístico (espelha src/lib/omie/pedido-integration-code.ts): re-enviar o mesmo
  // sales_order_id gera a MESMA chave → o Omie rejeita a duplicata (idempotência).
  const cCodIntPed = `PV_${salesOrderId}`;
  if (recibo && recibo.chave_externa !== cCodIntPed) {
    throw new Error(`Recibo ${recibo.id} com chave ${recibo.chave_externa} ≠ ${cCodIntPed} — envio recusado.`);
  }
  // Espelha src/lib/omie/pedido-duplicate.ts (callOmieVendasApi LANÇA em fault).
  const isOmieDuplicatePedido = (e: unknown): boolean => {
    const m = (e instanceof Error ? e.message : typeof e === 'string' ? e : '').toLowerCase();
    return !!m && (m.includes('já cadastrad') || m.includes('ja cadastrad') || (m.includes('integra') && m.includes('cadastrad')));
  };
  const config = getAccountConfig(account);

  const det = items.map((item, index) => {
    const itemIntegrationCode = getOmieItemIntegrationCode(index);
    const entry: Record<string, unknown> = {
      ide: { codigo_item_integracao: itemIntegrationCode },
      produto: {
        codigo_produto: item.omie_codigo_produto,
        quantidade: item.quantidade,
        valor_unitario: item.valor_unitario,
      },
    };
    // Cor do tintométrico E ordem de compra JUNTAS (antes a OC apagava a cor) — ./o-que-vai-ao-omie.ts.
    Object.assign(entry, infoAdicionalItemAninhada(item, ordemCompra));
    return entry;
  });

  const cabecalho: Record<string, unknown> = {
    codigo_pedido_integracao: cCodIntPed,
    codigo_cliente: codigoCliente,
    // HOJE em SP: sem dInc, a data_previsao vira o order_date_kpi — o dia UTC punha a venda das 21h+ BRT
    // no dia seguinte (e, no último dia do mês, no mês seguinte).
    data_previsao: paraDataOmie(hojeSP()),
    etapa: "10",
    codigo_parcela: codigoParcela || "999",
  };

  const informacoes_adicionais: Record<string, unknown> = {
    codigo_categoria: config.codigo_categoria,
    codigo_conta_corrente: config.codigo_conta_corrente,
  };

  if (codigoVendedor && codigoVendedor > 0) {
    informacoes_adicionais.codVend = codigoVendedor;
  }

  if (dadosAdicionaisNf) {
    informacoes_adicionais.dados_adicionais_nf = dadosAdicionaisNf;
  }
  if (numeroPedidoCliente) {
    informacoes_adicionais.numero_pedido_cliente = numeroPedidoCliente;
  }

  // Buscar transportadora: primeiro do cadastro do cliente, senão usa a padrão da empresa
  let codigoTransportadora: number | null = await buscarTransportadoraCliente(codigoCliente, account);
  if (!codigoTransportadora) {
    codigoTransportadora = await getTransportadoraPadrao(account);
  }

  const frete: Record<string, unknown> = {
    modalidade: "0",
    especie_volumes: "VOL",
  };
  if (codigoTransportadora && codigoTransportadora > 0) {
    frete.codigo_transportadora = codigoTransportadora;
  }
  // Data prometida → `frete.previsao_entrega`. O `data_previsao` do cabeçalho é a previsão de
  // FATURAMENTO e segue sendo o dia do envio (o sync e o sensor de empurradas o leem assim).
  if (previsaoEntrega) {
    frete.previsao_entrega = previsaoEntrega;
  }
  if (quantidadeVolumes && quantidadeVolumes > 0) {
    frete.quantidade_volumes = quantidadeVolumes;
  }

  const payload: Record<string, unknown> = {
    cabecalho,
    frete,
    det,
    observacoes: {
      obs_venda: observacao || config.obs_prefix,
    },
    informacoes_adicionais,
  };

  // Só a forma do pedido: o payload traz CPF/CNPJ e endereço do cliente (PII — M-36, LGPD).
  console.log(`[Omie Vendas][${account}] Payload PedidoVenda (campos):`, Object.keys(payload ?? {}).join(","));

  if (recibo) {
    const desfecho = await enviarPvPorRecibo(depsReciboPv(supabase, account), { recibo, payload });
    if (desfecho.estado === "divergente") {
      // Como o aviso do PV reconciliado do caminho antigo: o vínculo FICA gravado (write-back feito), e o vendedor
      // fica sabendo que o que o Omie tem não é o recibo — o recibo divergente sai do caminho até ser resolvido.
      throw new Error(
        `PV ${desfecho.omie_pedido_id} vinculado ao pedido ${salesOrderId}, mas o que o Omie TEM diverge do recibo (itens ou valor) — confira o PV no Omie antes de seguir.` +
          (desfecho.aviso_estoque ? ` ${desfecho.aviso_estoque}` : "") +
          (desfecho.aviso_parcela ? ` ${desfecho.aviso_parcela}` : ""),
      );
    }
    return {
      omie_pedido_id: desfecho.omie_pedido_id,
      omie_numero_pedido: desfecho.omie_numero_pedido,
      aviso_previsao: desfecho.aviso_previsao,
      recibo_estado: desfecho.estado,
      valor_observado: desfecho.valor_observado,
      aviso_estoque: desfecho.aviso_estoque,
      aviso_parcela: desfecho.aviso_parcela,
    };
  }

  let omie_pedido_id: number | null;
  let omie_numero_pedido: string | number;
  let omie_response: unknown = null;
  let comparacaoPv: "igual" | "divergente" | "ilegivel" | null = null;
  let comparacaoPrevisao: ComparacaoPrevisao | null = null;
  // O que `sales_orders.omie_payload` guarda: o que FOI ao Omie. Reconciliado ⇒ o PV que o Omie TEM
  // (PR 2.5): o payload deste envio foi recusado como duplicata e gravá-lo faria o local mentir.
  let payloadGravado: Record<string, unknown> | null = payload;
  try {
    const result = await callOmieVendasApi(
      "produtos/pedido/",
      "IncluirPedido",
      payload,
      account
    );
    if (!result) {
      throw new Error(
        `Omie (${account}) não respondeu ao incluir pedido (provável rate limit 429 após retries). Tente novamente em alguns segundos.`
      );
    }
    const codPed = result.codigo_pedido as number | undefined;
    if (typeof codPed !== "number" || codPed <= 0) {
      // P1-1: Omie respondeu "ok" mas SEM número → NÃO escrever 'enviado' (senão o retry
      // acha omie_pedido_id=null, reusa e reenvia). Lançar → o retry tenta de novo
      // (e a chave determinística + dedup do Omie reconciliam se o pedido já existir).
      throw new Error(`Omie (${account}) retornou sucesso sem codigo_pedido válido (${JSON.stringify(result?.codigo_pedido)}).`);
    }
    omie_pedido_id = codPed;
    omie_numero_pedido = (result.numero_pedido as string | number | undefined) || cCodIntPed;
    omie_response = result;
  } catch (e) {
    // Reconciliação (idempotência): se a chave determinística já existe no Omie (tentativa
    // anterior criou o pedido mas o write-back falhou), consultar e vincular em vez de falhar.
    if (!isOmieDuplicatePedido(e)) throw e;
    const consulta = await callOmieVendasApi(
      "produtos/pedido/", "ConsultarPedido", { codigo_pedido_integracao: cCodIntPed }, account,
    ) as {
      pedido_venda_produto?: {
        cabecalho?: { codigo_pedido?: number; numero_pedido?: string | number; etapa?: string };
        infoCadastro?: { cancelado?: string };
      };
      cabecalho?: { codigo_pedido?: number; numero_pedido?: string | number; etapa?: string };
      infoCadastro?: { cancelado?: string };
    } | null;
    const cab = consulta?.pedido_venda_produto?.cabecalho ?? consulta?.cabecalho;
    if (!cab?.codigo_pedido) {
      throw new Error(`Omie (${account}) reportou pedido duplicado mas ConsultarPedido(${cCodIntPed}) não retornou o pedido — reconciliação falhou.`);
    }
    // Cancelado no Omie vence (decisão do founder 2026-11-21): o PV que a chave já tem pode ter
    // sido CANCELADO entre a tentativa anterior e esta. Vincular gravaria 'enviado' num pedido
    // que não é venda — recusa, NADA é gravado, e o vendedor vê o motivo (challenge Codex 2026-11-22).
    // Só vincula com 'N' EXPLÍCITO e etapa ≠ 80: marca ausente/ilegível também recusa (ausente ≠ 'N').
    const infoDup = consulta?.pedido_venda_produto?.infoCadastro ?? consulta?.infoCadastro;
    if (omieStatusDoPedido(cab.etapa, infoDup) === "cancelado" || infoDup?.cancelado !== "N") {
      throw new Error(`Omie (${account}): o PV ${cab.codigo_pedido} da chave ${cCodIntPed} já existe e está CANCELADO (ou sem marca legível) no Omie — não vinculo como enviado.`);
    }
    omie_pedido_id = cab.codigo_pedido;
    omie_numero_pedido = cab.numero_pedido ?? cab.codigo_pedido;
    omie_response = { reconciled: true, consulta };
    comparacaoPv = compararCarrinhoPv(items, consulta);
    comparacaoPrevisao = compararPrevisaoEntregaPv(previsaoEntrega, consulta);
    payloadGravado = payloadDoPvReconciliado(consulta);
  }

  // PR 2.5: previsão de entrega do PV reconciliado — só AVISA (não lança: lançar pulava a OP da
  // Colacor). Vai no resultado do criar_pedido; a verdade fica no omie_payload (o PV do Omie).
  const avisoPrevisao = avisoPrevisaoEntregaPv(comparacaoPrevisao, omie_pedido_id);
  if (comparacaoPrevisao !== null && comparacaoPrevisao.estado !== "igual" && previsaoEntrega) {
    console.warn(`[Omie Vendas][${account}] PV ${omie_pedido_id} reconciliado: previsão de entrega ${comparacaoPrevisao.estado} (enviada ${previsaoEntrega})`);
  }

  // Write-back ATÔMICO (ATP fase 3.1, migration 20261009120000): a RPC grava o PV em
  // sales_orders E carimba o par (omie_account, omie_pedido_id) nas reservas ativas do pedido
  // NA MESMA TRANSAÇÃO. Esse par é o elo reserva↔PV que sobrevive ao DELETE da linha push
  // (`excluir_pedido` apaga a push mesmo quando o CancelarPedido falha). O `.update()` solto
  // que existia aqui deixava o estado intermediário "PV criado + reserva por transicionar".
  // Contrato preservado (P1-2): casa por id + account e exige EXATAMENTE 1 linha — a RPC lança
  // P0002 e NADA é gravado. Qualquer erro DEPOIS do pedido existir no Omie = linha potencialmente
  // órfã → surfaça (NÃO engolir). (Não há UNIQUE(account, omie_pedido_id): push+pull gravam o
  // mesmo omie_pedido_id em linhas distintas por design — ver a migração 20260613120000.)
  const { data: wb, error: wbError } = await supabase.rpc("atp_confirmar_pv", {
    p_sales_order_id: salesOrderId,
    p_account: account,
    p_omie_pedido_id: omie_pedido_id,
    p_omie_numero_pedido: String(omie_numero_pedido),
    p_omie_payload: payloadGravado,
    p_omie_response: omie_response,
  });
  if (wbError?.code === "PGRST202") {
    // A RPC NÃO EXISTE no banco = migration 20261009120000 ainda não aplicada (a ordem certa é
    // migration ANTES deste edge). Nunca deixar um PV criado no Omie sem write-back: cai no
    // write-back legado, com log ALTO — a reserva fica firme pelo vínculo (fase 3), mas sem o
    // par próprio não sobrevive ao DELETE. Só PGRST202: qualquer outro erro LANÇA abaixo.
    console.error(
      `[atp] atp_confirmar_pv AUSENTE (migration 20261009120000 não aplicada) — write-back LEGADO do pedido ${omie_pedido_id}; a reserva não ganha o par próprio`,
    );
    const { data: wbRows, error: wbLegErr } = await supabase
      .from("sales_orders")
      .update({
        omie_pedido_id,
        omie_numero_pedido: String(omie_numero_pedido),
        omie_payload: payloadGravado,
        omie_response,
        status: "enviado",
      })
      .eq("id", salesOrderId)
      .eq("account", account)
      .select("id");
    if (wbLegErr) {
      throw new Error(`Pedido no Omie (${omie_pedido_id}) mas o write-back em sales_orders falhou: ${wbLegErr.message}.`);
    }
    if (!wbRows || wbRows.length !== 1) {
      throw new Error(`Pedido no Omie (${omie_pedido_id}) mas o write-back não casou exatamente 1 linha (id=${salesOrderId}, account=${account}) — linha órfã, investigar.`);
    }
    return { omie_pedido_id, omie_numero_pedido, aviso_previsao: avisoPrevisao };
  }
  if (wbError?.code === "P0002") {
    throw new Error(`Pedido no Omie (${omie_pedido_id}) mas o write-back não casou exatamente 1 linha (id=${salesOrderId}, account=${account}) — linha órfã, investigar.`);
  }
  if (wbError) {
    throw new Error(`Pedido no Omie (${omie_pedido_id}) mas o write-back em sales_orders falhou: ${wbError.message}.`);
  }
  if ((wb as { ok?: unknown } | null)?.ok !== true) {
    throw new Error(`Pedido no Omie (${omie_pedido_id}) mas o write-back não confirmou (resposta ${JSON.stringify(wb)}) — investigar.`);
  }
  // ATP 3.3 (#1): o PV reconciliado pode ter os itens da tentativa ANTERIOR. A RPC já ajustou a
  // RESERVA a ele (lê o `consulta` dentro do omie_response); aqui o vendedor fica sabendo que o
  // carrinho atual NÃO foi ao Omie. Depois do write-back: o vínculo fica gravado.
  if (comparacaoPv !== null) {
    const aviso = avisoPvReconciliado(comparacaoPv, wb, omie_pedido_id);
    if (aviso) throw new Error(aviso);
  }

  return { omie_pedido_id, omie_numero_pedido, aviso_previsao: avisoPrevisao };
}

// ─── Observabilidade do sync em fin_sync_log (best-effort) ───
// ── Trava de crédito (piso vencido > 60 d sobre o GRUPO, fail-closed) — ver ./gate-credito.ts.
// Toda via de pedido passa por aqui: criar_pedido e alterar_pedido chamam o gate.

// ── Gate tintométrico Fase 3 — revalidação de preço na fronteira comum ──
// TODA via de pedido (submit, conversão de orçamento, edição, retry) cruza
// criar_pedido/alterar_pedido; o guard do preço tint mora AQUI, não na UI
// (money-path §5). A RPC tint_gate_revalida (provada em db/test-tint-gate-
// revalida.sh) revalida cada item COM tint_cor_id contra o estado ATUAL:
// canônica viva + preço recomputado + fonte declarada pela vendedora.
// ⚠️ FAIL-CLOSED na indisponibilidade — deliberadamente ≠ gateCredito (que é
// fail-open com log durável): (a) o blast radius é só pedido COM item tint
// (o caminho comum nem chama a RPC); (b) o risco real aqui é a migration
// custom NÃO aplicada no Lovable (falha silenciosa clássica) — fail-open
// criaria um gate fantasma invisível; fail-closed grita na primeira venda.
interface GateTintResultado {
  ok: boolean;
  bloqueios: Array<Record<string, unknown>>;
  warnings?: Array<Record<string, unknown>>;
}

async function gateTintPreco(
  supabase: SupabaseClient,
  account: Account,
  customerUserId: string | null,
  salesOrderId: string,
  contexto: "criacao" | "edicao",
  items: Array<{ tint_cor_id?: string; omie_codigo_produto?: number | string }>,
): Promise<{ permitido: true } | { permitido: false; bloqueios: Array<Record<string, unknown>> }> {
  if (items.length === 0) return { permitido: true };

  // Classificação em BATCH antes da RPC (Codex P1 do diff): a RPC só roda
  // quando há marcador tint, produto classificado como BASE tintométrica ou
  // código ilegível (que a RPC bloqueia como payload_invalido). Assim uma
  // migration ausente/RPC indisponível NÃO derruba venda comum — o blast
  // radius do fail-closed fica restrito a pedido com cara de tint. A
  // classificação lê omie_products (tabela pré-existente — funciona mesmo
  // sem a migration da Fase 3).
  const temMarcador = items.some((i) => typeof i.tint_cor_id === "string" && i.tint_cor_id.length > 0);
  const codigos = [...new Set(items.map((i) => Number(i.omie_codigo_produto)).filter((n) => Number.isFinite(n) && n > 0))];
  const temCodigoIlegivel = items.some((i) => !Number.isFinite(Number(i.omie_codigo_produto)) || Number(i.omie_codigo_produto) <= 0);
  let temBaseTint = false;
  if (!temMarcador && !temCodigoIlegivel && codigos.length > 0) {
    const { data: prods, error: clsErr } = await supabase
      .from("omie_products")
      .select("omie_codigo_produto, is_tintometric, tint_type")
      .eq("account", account)
      .in("omie_codigo_produto", codigos);
    if (clsErr) {
      // classificação indisponível = não sei se há base tint ⇒ fail-closed
      // (mesma infra da RPC; se isto falhou, nada do pedido funcionaria)
      throw new Error(`Classificação tintométrica indisponível (${clsErr.message}) — pedido não enviado (fail-closed).`);
    }
    temBaseTint = (prods ?? []).some(
      (p) => (p as { is_tintometric?: boolean; tint_type?: string | null }).is_tintometric === true &&
        (p as { tint_type?: string | null }).tint_type === "base",
    );
  }
  if (!temMarcador && !temBaseTint && !temCodigoIlegivel) return { permitido: true };

  const { data, error } = await supabase.rpc("tint_gate_revalida", {
    p_account: account,
    p_customer_user_id: customerUserId,
    p_sales_order_id: salesOrderId,
    p_contexto: contexto,
    p_items: items,
  });
  if (error) {
    throw new Error(
      `Gate tintométrico indisponível (${error.message}) — pedido com item de tinta NÃO enviado (fail-closed). ` +
        `Confira se a migration 20260722100001_tint_gate_revalida_submit foi aplicada.`,
    );
  }
  const r = data as GateTintResultado | null;
  if (!r || typeof r.ok !== "boolean") {
    throw new Error("Gate tintométrico devolveu resposta inválida — pedido NÃO enviado (fail-closed).");
  }
  if (!r.ok) {
    console.warn(`[gate-tint][${account}] pedido bloqueado:`, JSON.stringify(r.bloqueios));
    return { permitido: false, bloqueios: r.bloqueios };
  }
  if (r.warnings && r.warnings.length > 0) {
    console.log(`[gate-tint][${account}] warnings:`, JSON.stringify(r.warnings));
  }
  return { permitido: true };
}

// Só as actions de SYNC logam (não as interativas de PV). Com action LIKE 'sync_%'
// + companies=[account], a varredura de órfãs (>30min) e o sinal sync_error do
// watchdog (#330) passam a cobrir vendas SEM mudar o watchdog. BEST-EFFORT: uma
// falha de log NUNCA pode derrubar o sync (indisponibilidade por observabilidade).
async function logVendaSync(
  db: SupabaseClient,
  action: string,
  companies: string[],
  triggeredBy: string,
): Promise<string> {
  try {
    const { data } = await db
      .from("fin_sync_log")
      .insert({ action, companies, status: "running", triggered_by: triggeredBy, started_at: new Date().toISOString() })
      .select("id")
      .single();
    return (data as { id?: string } | null)?.id || "";
  } catch (e) {
    console.error("[Omie Vendas] logVendaSync falhou (segue sem log):", e);
    return "";
  }
}

async function completeVendaSync(
  db: SupabaseClient,
  logId: string,
  results: unknown,
  errorMsg?: string,
): Promise<void> {
  if (!logId) return;
  try {
    await db
      .from("fin_sync_log")
      .update({
        status: errorMsg ? "error" : "complete",
        results: (results as Record<string, unknown>) ?? {},
        error_message: errorMsg ?? null,
        completed_at: new Date().toISOString(),
      })
      .eq("id", logId);
  } catch (e) {
    console.error("[Omie Vendas] completeVendaSync falhou (best-effort):", e);
  }
}

// ─── Cursor + lease CERCADO do BACKFILL de pedidos (vendas_sync_cursor) ───
// Helpers em ./cursor-lease.ts (fencing token, migration 20261015221600; testes no Deno).

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    // Sonda de deploy por cron (F4, onda 3). Só responde com a credencial HMAC válida; sem
    // ela o preflight do browser recebe a mesma resposta de sempre, byte a byte.
    const sonda = await atenderSondaOptions(req, respostaSonda, VERSAO);
    if (sonda) return sonda;
    return new Response(null, { headers: corsHeaders });
  }
  const __auth = await authorizeCronOrStaff(req);
  if (!__auth.ok) return __auth.response;

  // SONDA DE VERSÃO — logo após o gate, sem gate próprio, e ANTES de qualquer client/log: ela não
  // toca banco nenhum.
  //
  // Lê um CLONE do corpo de propósito. `req.json()` é one-shot, e a alternativa — içar o parse para
  // cá e reaproveitá-lo no destructuring lá embaixo, como fez a `omie-analytics-sync` — obrigaria a
  // dar um tipo ao `...params`, que hoje é `any` por vir do `req.json()` e é lido em ~36 campos
  // livres (`start_page`, `max_pages`, `dry_run`, …). Com o clone, o CÓDIGO POSTERIOR fica intacto
  // — não o custo: o clone materializa um 2º objeto e o `tee` retém os bytes do ramo original, então
  // memória e timing MUDAM (challenge Codex/#2026: sob corpo anormalmente grande o worker pode bater
  // o teto de 256 MB e devolver 546). É falha-SEGURA — indisponibilidade daquele sync, nunca escrita
  // errada no Omie — e foi o que fez a troca valer numa edge irreversível
  // e a sonda é puramente ADITIVA, que é a fronteira certa numa edge que escreve no Omie.
  //
  // Corpo ausente ou inválido: o parse do clone lança, tratamos como "não é sonda" e seguimos — o
  // `await req.json()` de baixo lança igual e cai no catch geral, exatamente como hoje.
  let corpoSonda: unknown = null;
  try {
    corpoSonda = await req.clone().json();
  } catch {
    corpoSonda = null;
  }
  const decisaoSonda = classificarSonda(corpoSonda);
  if (decisaoSonda.tipo === "sonda") {
    return new Response(JSON.stringify(respostaSonda(VERSAO)), {
      status: 200,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  // Fail-CLOSED: `probe` com valor não reconhecido NUNCA cai no fluxo real por omissão — o 400 cita
  // o EFEITO para que quem sondou entenda o que teria disparado.
  if (decisaoSonda.tipo === "ambiguo") {
    return new Response(JSON.stringify({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }), {
      status: 400,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  // Admin client (service_role, bypassa RLS) + estado do log órfão-safe içados
  // pra fora do try: o catch precisa finalizar o log de sync como 'error' em vez
  // de deixar 'running' (senão o watchdog veria órfã eterna).
  const supabaseAdmin = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!
  );
  const SYNC_ACTIONS = ["sync_products", "sync_estoque", "sync_pedidos"];
  let vendaLogId = "";
  let vendaSyncFinalized = false;
  // `alterar_pedido` já reservou o pedido (versão trocada; o Omie pode ter mudado): o 500 diz à tela que
  // o formulário dela é um retrato velho (#30, ./edicao-omie.ts `corpoDoErro`).
  let edicaoReservada = false;
  let emAlterarPedido = false;
  // Posse DURÁVEL da edição (migration 20261127120100, ./edicao-omie.ts `tokenDaEdicao`): em TODA saída da
  // action — `break` com recusa ou erro — `encerrarPosseEdicao` libera a reserva que não chegou ao Omie, ou
  // marca DIVERGENTE a que chegou e não concluiu. Concluída (write-back com posse) não é tocada.
  const posseEdicao: { token: string | null; fase: "nenhuma" | "reservada" | "despachada" | "concluida" } = {
    token: null,
    fase: "nenhuma",
  };
  const encerrarPosseEdicao = async (motivo: string) => {
    const { token, fase } = posseEdicao;
    posseEdicao.fase = "nenhuma";
    if (!token) return;
    // Nunca lança: roda dentro do `catch` da action e não pode trocar a resposta dela.
    try {
      if (fase === "reservada") {
        // Só vale se a tentativa NÃO foi despachada (a RPC confere): nada foi ao Omie.
        const { error } = await supabaseAdmin.rpc("pedido_edicao_omie_liberar", { p_token: token });
        if (error) console.error(`[edicao] liberar a reserva ${token} falhou (ela vence sozinha em 10 min): ${error.message}`);
      } else if (fase === "despachada") {
        const { error } = await supabaseAdmin.rpc("pedido_edicao_omie_marcar_divergente", { p_token: token, p_motivo: motivo });
        if (error) console.error(`[edicao] marcar divergente ${token} falhou (vira divergente sozinha em 10 min): ${error.message}`);
      }
    } catch (e) {
      console.error(`[edicao] encerrar a posse ${token} (${fase}) lançou: ${mensagemDeErro(e)}`);
    }
  };

  try {
    const authHeader = req.headers.get("Authorization");

    // Resolve userId quando vier JWT staff; cron/service_role passam sem user.
    let userId: string | null = null;
    // Client com o JWT do CHAMADOR (staff): lê o que depende de quem chama — a posse do Radar (`eh_meu` no banco).
    let supabaseDoUsuario: typeof supabaseAdmin | null = null;
    if (__auth.via === "staff" && authHeader?.startsWith("Bearer ")) {
      const supabase = createClient(
        Deno.env.get("SUPABASE_URL")!,
        Deno.env.get("SUPABASE_ANON_KEY")!,
        { global: { headers: { Authorization: authHeader } } }
      );
      const { data: { user } } = await supabase.auth.getUser(
        authHeader.replace("Bearer ", "")
      );
      userId = user?.id ?? null;
      if (userId) supabaseDoUsuario = supabase;
    }

    const { action, account: rawAccount, ...params } = await req.json();
    const account: Account = (rawAccount === "colacor") ? "colacor" : "oben";

    // Loga só as actions de SYNC (não as interativas de PV) — best-effort.
    if (SYNC_ACTIONS.includes(action)) {
      vendaLogId = await logVendaSync(
        supabaseAdmin,
        action,
        [account],
        __auth.via === "cron" ? "cron" : (userId || "staff"),
      );
    }

    let result: unknown;

    switch (action) {
      case "sync_products": {
        const startPage = params.start_page || 1;
        const execucao = await syncProducts(supabaseAdmin, startPage, 12, account);
        // N2: linha não gravada em omie_products (preço) ⇒ o run NÃO é sucesso. fin_sync_log
        // vira 'error' com os contadores (watchdog + data_health enxergam) e a resposta é 500 —
        // o único sinal que o front (res.error do supabase-js) enxerga.
        const saida = await concluirSyncProdutos(execucao, async (corpo, erro) => {
          await completeVendaSync(supabaseAdmin, vendaLogId, corpo, erro);
          vendaSyncFinalized = true;
        });
        if (saida.status !== 200) {
          return new Response(JSON.stringify(saida.corpo), {
            status: saida.status,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          });
        }
        result = saida.corpo;
        break;
      }

      case "sync_estoque": {
        const startPageEstoque = params.start_page || 1;
        const maxPagesEstoque = Number(params.max_pages) || 2;
        const estoqueResult = await syncEstoque(supabaseAdmin, startPageEstoque, maxPagesEstoque, account);
        result = { success: true, ...estoqueResult };
        break;
      }

      case "backfill_tint_cor": {
        // Fase 2 — backfill da cor da tinta nos pedidos JÁ sincronizados: re-lê a
        // observação do item no Omie (que o sync de entrada descartava) e popula
        // tint_nome_cor no jsonb `sales_orders.items`.
        //   dry_run=true  → PROBE: amostra o que o Omie devolve (obs crua + cor
        //                   parseada), NÃO altera nada. Use p/ confirmar a fonte.
        //   dry_run=false → atualiza SÓ registros sem cor (idempotente, não toca
        //                   o registro do wizard que já tem cor; não-destrutivo).
        // Cursor por `start_page`; retorna `next_page` p/ retomar. Rate-limit via callOmie.
        const bfDryRun = params.dry_run === true;
        const bfNumeroPedido = params.numero_pedido ? Number(params.numero_pedido) : undefined;
        let bfPagina = Number(params.start_page) || 1;
        const bfMaxPages = Number(params.max_pages) || 5;
        let bfTotalPaginas = 1;
        // fim REAL (avaliarPagina) ≠ lote esgotado — decide o next_page abaixo.
        let bfFimReal = false;
        let bfPages = 0;
        let bfPedidosComCor = 0;
        let bfPedidosAtualizados = 0;
        const bfAmostra: Array<Record<string, unknown>> = [];

        while ((bfPagina <= bfTotalPaginas || bfPages === 0) && bfPages < bfMaxPages) {
          const bfParams: Record<string, unknown> = { pagina: bfPagina, registros_por_pagina: 50, filtrar_apenas_inclusao: "N" };
          if (bfNumeroPedido) { bfParams.numero_pedido_de = bfNumeroPedido; bfParams.numero_pedido_ate = bfNumeroPedido; }
          // throwOnTransient (achado Codex C, P1): `null` era AMBÍGUO — rate-limit esgotado e fim
          // real chegavam iguais. Num resume (start_page=7 com bfTotalPaginas ainda 1), o break
          // por rate-limit caía em `next_page = bfPagina <= bfTotalPaginas ? … : null` = null e
          // APAGAVA o cursor: o backfill se declarava terminado com a cauda por processar.
          const bfRes = (await callOmieVendasApi(
            "produtos/pedido/", "ListarPedidos", bfParams, account, { throwOnTransient: true },
          )) as OmieListarPedidosResponse | null;
          if (!bfRes) { bfFimReal = true; break; } // null = fim real ("Não existem registros")
          // Piso MONOTÔNICO + teto fail-fast (money-path §9): era `|| 1` POR RESPOSTA — uma
          // intermediária sem o campo encerrava o cursor prematuro (next_page=null com cauda viva).
          bfTotalPaginas = proximoTotalPaginas(bfTotalPaginas, bfRes.total_de_paginas, MAX_PAGINAS_PEDIDOS);
          const bfPedidos = bfRes.pedido_venda_produto || [];
          const bfVeredicto = avaliarPagina(bfPedidos.length, bfPagina, bfTotalPaginas);
          if (bfVeredicto === "anomalia") {
            // vazia ANTES do fim declarado = fault disfarçado → aborta; o caller retoma do
            // start_page desta invocação (o UPDATE só toca registros sem cor — idempotente).
            throw new Error(`página ${bfPagina}/${bfTotalPaginas} do ListarPedidos (backfill) veio vazia antes do fim declarado`);
          }
          if (bfVeredicto === "fim") {
            bfFimReal = true;
            break;
          }

          for (const bfPedido of bfPedidos) {
            const bfCab = bfPedido.cabecalho || {};
            const bfCodigoPedido = bfCab.codigo_pedido;
            if (!bfCodigoPedido) continue;
            const bfDet: OmieDetalheItem[] = bfPedido.det || [];
            let bfTemCor = false;
            const bfItems: OrderItemPayload[] = bfDet.map((d) => {
              const prod = d.produto || {};
              const obsItem = d.observacao?.obs_item ?? d.inf_adic?.dados_adicionais_item;
              const cor = parseCorObs(obsItem);
              if (cor) bfTemCor = true;
              // amostra do probe: só itens com observação preenchida (mostra a fonte crua).
              if (bfDryRun && bfAmostra.length < 25 && obsItem) {
                bfAmostra.push({
                  numero_pedido: bfCab.numero_pedido,
                  descricao: prod.descricao ?? null,
                  obs_item: d.observacao?.obs_item ?? null,
                  dados_adicionais_item: d.inf_adic?.dados_adicionais_item ?? null,
                  cor_parseada: cor?.tint_nome_cor ?? null,
                });
              }
              return {
                omie_codigo_produto: prod.codigo_produto,
                descricao: prod.descricao || '',
                // Só a COR desta leitura é usada (`aplicarCorPreservandoItens` preserva o gravado);
                // ainda assim, sem 1 inventado: null = o Omie não informou.
                quantidade: quantidadeOmie(prod.quantidade),
                valor_unitario: precoUnitarioOmie(prod.valor_unitario),
                desconto: prod.desconto || 0,
                ...(cor ? { tint_nome_cor: cor.tint_nome_cor } : {}),
              };
            });
            if (bfTemCor) bfPedidosComCor++;
            if (!bfDryRun && bfTemCor) {
              // UPDATE só registros SEM cor (idempotente; não toca o do wizard que já tem).
              const { data: bfRows } = await supabaseAdmin
                .from('sales_orders')
                .select('id, items')
                .eq('account', account)
                .eq('omie_pedido_id', bfCodigoPedido);
              for (const bfRow of bfRows || []) {
                const jaTemCor = JSON.stringify(bfRow.items ?? []).includes('tint_nome_cor');
                if (!jaTemCor) {
                  // Este UPDATE já SUBSTITUIU o items-jsonb inteiro por uma reconstrução da
                  // leitura ATUAL do Omie. O escopo do backfill é acrescentar `tint_nome_cor`,
                  // mas ele carregava junto todo o resto — produto, quantidade, preço, desconto.
                  // Preservar só o preço (`mesclarPrecoPreservado`) tapava metade do buraco: num
                  // pedido canônico, que TEM linhas em `order_items` e cujas linhas ninguém
                  // reescreve aqui, mover o jsonb e deixar as linhas paradas é a MESMA classe de
                  // defeito do write-back da edição — o agregado sai incoerente em silêncio.
                  // Agora a base é o que ESTÁ gravado e só a cor entra: o conjunto de itens, os
                  // valores e o desconto ficam intocados, e a invariante vale por construção.
                  // `null` = nada a acrescentar → não gasta UPDATE (que dispara trigger e mexe
                  // em updated_at) para reescrever o mesmo jsonb.
                  const itemsComCor = aplicarCorPreservandoItens(bfRow.items, bfItems);
                  if (itemsComCor) {
                    const { error: bfUpErr } = await supabaseAdmin.from('sales_orders').update({ items: itemsComCor }).eq('id', bfRow.id);
                    if (!bfUpErr) bfPedidosAtualizados++;
                  }
                }
              }
            }
          }
          bfPages++;
          bfPagina++;
        }
        result = {
          success: true,
          dry_run: bfDryRun,
          account,
          pedidos_com_cor: bfPedidosComCor,
          pedidos_atualizados: bfPedidosAtualizados,
          next_page: !bfFimReal && bfPagina <= bfTotalPaginas ? bfPagina : null,
          ...(bfDryRun ? { amostra: bfAmostra } : {}),
        };
        break;
      }

      case "listar_clientes": {
        const { search } = params;
        if (!search || String(search).length < 2) throw new Error("Busca deve ter ao menos 2 caracteres");
        const clientes = await listarClientesVendas(String(search), account);
        // Onda D 4b-3: PII só da carteira/cobertura do chamador (ou da gestão); cron/sem JWT → tudo mascarado.
        const visiveisBusca = await codigosComContatoVisivel(
          supabaseAdmin as unknown as LeitorCarteira, supabaseDoUsuario as unknown as LeitorCarteira | null, userId, account, clientes.map((c) => Number(c.codigo_cliente)),
        );
        result = {
          success: true,
          clientes: clientes.map((c) =>
            mascararLinhaBusca(c, visiveisBusca === "todos" || visiveisBusca.has(Number(c.codigo_cliente)))
          ),
        };
        break;
      }

      case "revelar_cliente": {
        // Onda D 4b-3: o cadastro inteiro do cliente SELECIONADO no Novo Pedido. Na carteira (ou gestão) abre
        // direto; fora dela, só pela exceção `novo_pedido` (ledger gravado com o JWT de quem chama). Fail-closed.
        const codigo = lerCodigoRevelar(params.codigo_cliente);
        if (codigo == null) throw new Error("[revelar_cliente] codigo_cliente inválido");
        if (!userId || !supabaseDoUsuario) throw new Error("[revelar_cliente] só para staff logado");
        const cadastro = (await callOmieVendasApi(
          "geral/clientes/", "ConsultarCliente", { codigo_cliente_omie: codigo }, account,
          { throwOnTransient: true },
        )) as OmieClienteCadastro | null;
        if (!cadastro || Number(cadastro.codigo_cliente_omie) !== codigo) {
          throw new Error("[revelar_cliente] cliente não encontrado na Omie");
        }
        const linha = linhaDaBusca(cadastro);
        const visiveis = await codigosComContatoVisivel(
          supabaseAdmin as unknown as LeitorCarteira, supabaseDoUsuario as unknown as LeitorCarteira | null, userId, account, [codigo],
        );
        const naCarteira = visiveis === "todos" || visiveis.has(codigo);
        let usuariosDoCodigo = new Set<string>();
        let linhasRpc: Array<{ customer_user_id?: string | null; document?: string | null; cnpj?: string | null }> = [];
        if (!naCarteira) {
          const { data: vinc, error: vincErro } = await supabaseAdmin
            .from("omie_customer_account_map_fresco")
            .select("user_id")
            .eq("account", account)
            .eq("omie_codigo_cliente", codigo);
          if (vincErro) throw new Error(`[revelar_cliente] vínculo não lido (${vincErro.code})`);
          usuariosDoCodigo = new Set((vinc ?? []).map((v) => v.user_id).filter((u): u is string => !!u));
          if (usuariosDoCodigo.size === 1) {
            // O ledger: 1 cliente por chamada, teto diário por staff no banco (54000).
            const { data: rpc, error: rpcErro } = await supabaseDoUsuario.rpc("contato_cliente_operacional", {
              p_objeto_tipo: "novo_pedido",
              p_objeto_ids: [...usuariosDoCodigo],
              p_motivo: "novo_pedido",
            });
            if (rpcErro) {
              throw new Error(
                rpcErro.code === "54000"
                  ? "[revelar_cliente] limite diário de clientes fora da sua carteira atingido"
                  : `[revelar_cliente] exceção operacional recusada (${rpcErro.code})`,
              );
            }
            linhasRpc = (rpc ?? []) as typeof linhasRpc;
          }
        }
        const decisao = decidirRevelacao({ naCarteira, usuariosDoCodigo, linhasRpc, cnpjCpfOmie: cadastro.cnpj_cpf });
        if (!decisao.abre) {
          throw new Error(
            decisao.motivo === "sem_vinculo"
              ? "[revelar_cliente] cliente fora da sua carteira e sem cadastro vinculado no app: peça à gestão"
              : "[revelar_cliente] o cadastro local deste cliente não confere com a Omie: peça à gestão",
          );
        }
        result = { success: true, cliente: { ...linha, contato_visivel: true }, via: decisao.via };
        break;
      }

      case "buscar_cliente": {
        const { document } = params;
        if (!document) throw new Error("Documento é obrigatório");
        // Estrito: transient esgotado vira ERRO da action (o invoke do client
        // rejeita → o tri-state marca lookupFalhou e NÃO cria às cegas) em vez
        // de 200 com null, que o client lia como "não existe".
        // Documento pela gramática estrita do cadastro: o código devolvido vira o cliente do pedido, e o
        // só-dígitos reduzia "ABC12345678909" ao CPF 12345678909 de OUTRA pessoa (Codex ALTO, #3180).
        const docBusca = documentoParaCadastro(document);
        // O código vira o cliente do pedido: mesmo lookup ESTRITO do criar_cliente (lookup-cliente-estrito.ts) —
        // OUTRO documento (DIVERGENTE), 2+ códigos (AMBIGUO) ou resposta inválida (INDETERMINADO) lançam, e o
        // client marca lookupFalhou em vez de seguir com código alheio ou com o 1º de vários (Codex, #3293).
        const achado = await buscarClienteEstrito(docBusca, account, listarClientesPorDocumento(docBusca, account));
        // A resposta vai ao navegador do staff: razão com o CPF do titular de MEI sai mascarada (só o código é lido).
        const cliente = achado ? { ...achado, razao_social: razaoSemCpf(achado.razao_social) } : achado;
        result = { success: true, cliente };
        break;
      }

      case "criar_cliente": {
        const { document: docCriar, razao_social, nome_fantasia, endereco, endereco_numero, bairro, cidade, estado, cep, telefone, contato, email, complemento, radar } = params;
        if (!docCriar || !razao_social) throw new Error("Documento e razão social são obrigatórios");
        const docClean = documentoParaCadastro(docCriar);
        // Lookup anti-duplicação ESTRITO (retroativo Codex): com o null
        // ambíguo, um flake do Omie pós-retries era lido como "não existe" e
        // o IncluirCliente abaixo criava DUPLICATA no ERP. Transient → throw
        // → a action falha honesta e o client não cria.
        // O lookup usa o documento VALIDADO (docClean), o mesmo que vai ao IncluirCliente — com o cru,
        // "CNPJ: AEG12345678909" consultava 12345678909 e cadastrava AEG12345678909 (Codex 2026-10-21).
        // Lookup ESTRITO (achado 4 do Codex no #3293, lookup-cliente-estrito.ts): pagina até a página vazia e
        // confere TODOS os registros — resposta inválida = OMIE_LOOKUP_INDETERMINADO, registro com outro
        // documento = OMIE_LOOKUP_DIVERGENTE (Codex ALTO 2026-10-20), 2+ códigos para o documento =
        // OMIE_LOOKUP_AMBIGUO. Só a ausência PROVADA (1ª página vazia e válida) segue para o IncluirCliente.
        const existingCliente = await buscarClienteEstrito(docClean, account, listarClientesPorDocumento(docClean, account));
        if (existingCliente) {
          // Confirmação do SERVIDOR (ledger omie_cliente_confirmacoes): é o que a RPC do Radar exige para marcar
          // ja_cliente — o código que o front repassa deixou de bastar. null = nada a confirmar (outra conta/CPF).
          const linhaLookup = linhaConfirmacao(account, docClean, existingCliente.codigo_cliente, "lookup", userId);
          result = {
            success: true,
            codigo_cliente: existingCliente.codigo_cliente,
            razao_social: razaoSemCpf(existingCliente.razao_social),
            codigo_vendedor: existingCliente.codigo_vendedor,
            created: false,
            confirmacao_registrada: linhaLookup ? await gravarConfirmacao(supabaseAdmin, linhaLookup) : null,
          };
          break;
        }
        // Radar (revisão 2026-11-11, item 5): só a CRIAÇÃO exige o lead elegível AGORA — o lookup acima, que reconcilia
        // um cliente já existente, vale sempre (radar-cadastro.ts). Recusa é resposta de REGRA (não retentável).
        // Posse (2026-11-14): o lote do gestor PULA o lead em atendimento por OUTRO vendedor — lida IMEDIATAMENTE antes
        // do IncluirCliente, pela RPC canônica com a identidade do chamador. A ORDEM mora em criarClienteComRegraRadar.
        const exigenciaRadar = lerExigenciaRadar(radar);
        const clienteDoUsuario = supabaseDoUsuario;
        const prepararCliente = async () => {
          // Create the client. Chave de integração DETERMINÍSTICA por
          // conta+documento (era Date.now()): se dois caminhos tentarem criar o
          // mesmo cliente, o Omie rejeita a 2ª por integração duplicada
          // ("já cadastrado") em vez de aceitar uma duplicata.
          // Razão com o CPF mascarado (perfil de cliente MEI, lead do Radar em build velho) nunca vira cadastro no ERP:
          // vira a razão FISCAL do mesmo documento na outra conta, pelo lookup estrito, ou a action recusa
          // (_shared/razao-fiscal.ts). Fica DEPOIS do lookup desta conta: cliente que já existe resolve o código.
          // Fontes: a outra conta de vendas e a Colacor SC (Afiação), nesta ordem — todas pelo lookup estrito.
          const razaoFiscal = await razaoFiscalParaCadastro(String(razao_social), fontesDaRazaoFiscalVendas(account), async (conta) =>
            (await buscarClienteEstrito(docClean, conta, listarClientesPorDocumento(docClean, conta as ContaLeitura)))?.razao_social ?? null);
          const fantasia = typeof nome_fantasia === "string" && nome_fantasia.trim() !== "" && !temCpfMascarado(nome_fantasia)
            ? nome_fantasia : razaoFiscal;
          const clienteParams: Record<string, unknown> = {
            codigo_cliente_integracao: `APP_${account.toUpperCase()}_${docClean}`,
            razao_social: razaoFiscal,
            nome_fantasia: fantasia,
            cnpj_cpf: docClean,
            pessoa_fisica: docClean.length <= 11 ? "S" : "N",
          };
          if (endereco) clienteParams.endereco = endereco;
          if (endereco_numero) clienteParams.endereco_numero = endereco_numero;
          if (bairro) clienteParams.bairro = bairro;
          if (cidade) clienteParams.cidade = cidade;
          if (estado) clienteParams.estado = estado;
          if (cep) clienteParams.cep = String(cep).replace(/\D/g, "");
          if (telefone) clienteParams.telefone1_numero = telefone;
          if (contato) clienteParams.contato = contato;
          // Item 7: e-mail e complemento da Receita. Inválido/longo = omitido (radar-cadastro.ts), nunca truncado.
          const emailCadastro = emailParaCadastro(email);
          if (emailCadastro) clienteParams.email = emailCadastro;
          const complementoCadastro = complementoParaCadastro(complemento);
          if (complementoCadastro) clienteParams.complemento = complementoCadastro;
          return clienteParams;
        };
        const fluxo = await criarClienteComRegraRadar({
          exigencia: exigenciaRadar,
          documento: docClean,
          banco: {
            // `async` + await: devolve uma Promise de verdade (o builder do PostgREST é só thenable — o typecheck do
            // Lovable acusava TS2739 aqui; em runtime já funcionava).
            lerLead: async (doc) => await supabaseAdmin.from("radar_empresas")
              .select("ja_cliente, omie_codigo_cliente, rfb_situacao, prospeccao_status").eq("cnpj", doc).maybeSingle(),
            // `.limit(2)`: 2 linhas bastam para acusar contrato quebrado (o índice único garante ≤ 1 posse aberta) — e
            // esta edge não pagina à mão (gate _shared/paginacao-delegada_test.ts).
            lerPosse: clienteDoUsuario
              ? async (doc) => await clienteDoUsuario.rpc("radar_atendimentos_ativos")
                .eq("cnpj", doc).order("cnpj", { ascending: true }).limit(2)
              : null,
          },
          preparar: prepararCliente,
          incluir: async (clienteParams, antesDeReenviar) => {
            console.log(`[Omie Vendas][${account}] Criando cliente (${docClean.length === 11 ? "CPF" : "CNPJ"})`); // sem nome/documento: PII (M-36)
            return await callOmieVendasApi(
              "geral/clientes/", "IncluirCliente", clienteParams, account,
              antesDeReenviar ? { antesDeReenviar } : undefined,
            );
          },
        });
        if ("recusa" in fluxo) {
          result = fluxo.recusa;
          break;
        }
        const createRes = fluxo.criado;
        const createResTyped = createRes as { codigo_cliente_omie?: number; nCodCli?: number } | null;
        const codigoCriado = createResTyped?.codigo_cliente_omie ?? createResTyped?.nCodCli ?? null;
        // Código null (rate-limit esgotado) = INDETERMINADO: não confirma nada (linhaConfirmacao devolve null).
        const linhaIncluir = linhaConfirmacao(account, docClean, codigoCriado, "incluir", userId);
        result = {
          success: true,
          codigo_cliente: codigoCriado,
          // Eco ao navegador: mascarado (a fiscal foi só ao IncluirCliente).
          razao_social: razaoSemCpf(String(razao_social)),
          codigo_vendedor: null,
          created: true,
          confirmacao_registrada: linhaIncluir ? await gravarConfirmacao(supabaseAdmin, linhaIncluir) : null,
        };
        break;
      }

      case "resolver_recibo": {
        // B5 (P1-1): a saída do resolver_antes / contas_mudaram. O front chama com o recibo da tentativa ANTERIOR que
        // prende o preparo; só o dono do rascunho resolve (o mesmo gate do criar_pedido). Nunca IncluirPedido.
        // B6 (P3-2): o gate do dono e a conta do recibo vivem em acaoResolverRecibo (recibo-pv.ts), com teste.
        result = await acaoResolverRecibo({
          lerRecibo: async (id) => await supabaseAdmin.rpc("recibo_para_envio", { p_recibo_id: id }),
          resolver: (recibo, conta) => resolverReciboAnterior(depsResolverRecibo(supabaseAdmin, conta), recibo),
        }, { reciboId: (params as { recibo_id?: unknown }).recibo_id, userId });
        break;
      }

      case "buscar_precos_cliente": {
        const { codigo_cliente } = params;
        if (!codigo_cliente) throw new Error("Código do cliente é obrigatório");
        const precos = await buscarHistoricoPrecosOmie(codigo_cliente, account);
        result = { success: true, precos };
        break;
      }

      case "criar_pedido": {
        const { sales_order_id, codigo_cliente, codigo_vendedor, items, observacao, codigo_parcela, quantidade_volumes, ordem_compra, dados_adicionais_nf, numero_pedido_cliente } = params;
        // codigo_cliente é ADVISORY (o edge deriva o autoritativo do documento). convertToOrder nem manda.
        if (!sales_order_id || !items?.length) {
          throw new Error("Dados insuficientes para criar pedido de venda");
        }
        // PR-A do 2.2: com `recibo_id`, o envio sai do RECIBO por conta (o front só manda no PR-B). Lido e conferido
        // ANTES de qualquer efeito: conta, estado, vínculo e itens (incl. cor) = os do pedido. Sem `recibo_id`, nada muda.
        const reciboId = (params as { recibo_id?: unknown }).recibo_id;
        let recibo: ReciboEnvio | null = null;
        // B4a: sem `recibo_id`, o PV que NASCEU do recibo (checkout_id = rascunho) é recusado antes de qualquer efeito.
        if (reciboId === undefined || reciboId === null) {
          const recusa = await recusaSemRecibo(supabaseAdmin, { salesOrderId: sales_order_id });
          if (recusa) throw new Error(recusa);
        }
        if (reciboId !== undefined && reciboId !== null) {
          if (typeof reciboId !== "string" || reciboId === "") throw new Error("Envio recusado: recibo_id inválido.");
          const { data: rec, error: recErr } = await supabaseAdmin.rpc("recibo_para_envio", { p_recibo_id: reciboId });
          if (recErr) throw new Error(`Envio recusado: não consegui ler o recibo ${reciboId} (${recErr.code ?? "sem código"}: ${recErr.message}).`);
          if (!rec || typeof rec !== "object") throw new Error(`Envio recusado: recibo ${reciboId} não encontrado.`);
          recibo = rec as ReciboEnvio;
          const recusa = conferirReciboParaEnvio(recibo, { account, salesOrderId: sales_order_id });
          if (recusa) throw new Error(`Envio recusado: ${recusa}.`);
          // Só o dono do rascunho despacha (o mesmo gate do preparar_envio): a política de leitura deixa outro staff VER
          // o recibo, e a edge o lê como service_role.
          if (!userId || recibo.vendedor_id !== userId) {
            throw new Error(`Envio recusado: o recibo ${reciboId} é de outro vendedor.`);
          }
          // Recibo JÁ despachado: conclui pela chave congelada ANTES dos gates de venda nova (PID gravado, SKU
          // inativado ou crédito travado barrariam o reenvio que só precisa reconciliar).
          // B1a (P0-1b): recibo 'aberta' com o PID JÁ gravado no pedido (uma aba legada enviou depois do preparo)
          // também só reconcilia — nunca IncluirPedido; o confirmar_recibo exige o MESMO PID (PID_TARDIO).
          let pidLocalAberta: number | null = null;
          if (recibo.estado === "aberta") {
            const { data: soPid, error: soPidErr } = await supabaseAdmin
              .from("sales_orders").select("omie_pedido_id").eq("id", sales_order_id).maybeSingle();
            if (soPidErr) throw new Error(`Envio recusado: não consegui ler o pedido ${sales_order_id} (${soPidErr.message}).`);
            pidLocalAberta = Number(soPid?.omie_pedido_id) > 0 ? Number(soPid?.omie_pedido_id) : null;
          }
          if (recibo.estado === "despachada" || pidLocalAberta !== null) {
            const rec = await reconciliarPvPorRecibo(depsReciboPv(supabaseAdmin, account), recibo);
            if (!rec && pidLocalAberta !== null) {
              throw new Error(
                `Envio recusado: o pedido ${sales_order_id} já tem o PV ${pidLocalAberta} gravado, mas a consulta pela chave ${recibo.chave_externa} não o achou (ou falhou) — nada enviado; tente de novo e, persistindo, confira no Omie.`,
              );
            }
            if (rec) {
              if (rec.estado === "divergente") {
                throw new Error(
                  `PV ${rec.omie_pedido_id} vinculado ao pedido ${sales_order_id}, mas o que o Omie TEM diverge do recibo (itens ou valor) — confira o PV no Omie antes de seguir.` +
                    (rec.aviso_estoque ? ` ${rec.aviso_estoque}` : "") +
                    (rec.aviso_parcela ? ` ${rec.aviso_parcela}` : ""),
                );
              }
              result = {
                success: true, omie_pedido_id: rec.omie_pedido_id, omie_numero_pedido: rec.omie_numero_pedido,
                aviso_previsao: rec.aviso_previsao, recibo_estado: rec.estado, valor_observado: rec.valor_observado,
                aviso_estoque: rec.aviso_estoque, aviso_parcela: rec.aviso_parcela, reconciliado: true,
              };
              break;
            }
          }
          if (!itensConferemComRecibo(items, recibo.linhas, rotuloCorItem)) {
            throw new Error(`Envio recusado: os itens do pedido ${sales_order_id} não são os do recibo ${reciboId} — reabra o pedido.`);
          }
        }
        // Guard money-path: rejeita ANTES de montar o payload Omie (ver assertOmieItemPricesValid).
        assertOmieItemPricesValid(items);
        await assertOmieItemsAtivos(supabaseAdmin, items, account);
        // Anti-downgrade de conta (veredito Codex): account desconhecido normaliza
        // silenciosamente pra 'oben' — o pedido local é a âncora server-side.
        const { data: soRow, error: soErr } = await supabaseAdmin
          .from("sales_orders")
          .select("account, customer_user_id, customer_document, created_by, checkout_id, omie_pedido_id, hash_payload, deleted_at, ready_by_date, items, updated_at")
          .eq("id", sales_order_id)
          .maybeSingle();
        // Guard de REENVIO (achado Codex 2026-08-29) — ANTES do IncluirPedido, porque um CHECK
        // no banco seria TARDIO: falharia depois de o pedido já existir no Omie. Vale para TODA
        // conta (o gate ATP abaixo é só 'oben', e seu 'ja_enviado' significa "não re-reservar",
        // não "pode reenviar"). Decisão pura+testada em _shared/reenvio-pedido.ts.
        const vereditoEnvio = classificarEnvioPedido(soRow);
        if (!vereditoEnvio.permitido) {
          // throw (não `{success:false, blocked}`): os 3 chamadores já tratam erro como falha,
          // e caller antigo lê `blocked` DESCONHECIDO como sucesso (mordido no submitOrder).
          throw new Error(
            `Envio recusado [${vereditoEnvio.motivo}] para o pedido ${sales_order_id}: ${vereditoEnvio.detalhe}` +
              (soErr ? ` (leitura do pedido local falhou: ${soErr.message})` : ""),
          );
        }
        // ATP 3.3: pedido marcado para exclusão (o front grava deleted_at ANTES de chamar o
        // excluir_pedido) não vai ao Omie — estreita a corrida exclusão × criação (Codex 3.3).
        if ((soRow as { deleted_at?: string | null } | null)?.deleted_at) {
          throw new Error(`Envio recusado: o pedido ${sales_order_id} está sendo excluído.`);
        }
        if (soRow?.account && soRow.account !== account) {
          throw new Error(
            `Conta do payload (${account}) diverge do pedido local (${soRow.account}) — pedido não enviado`,
          );
        }
        // Claim conferido, 1ª metade (./claim-conferido.ts): a versão da linha é lida AQUI, antes do
        // gate ATP (que reserva sobre a LINHA), e o claim lá embaixo só carimba se ela não mudou. A
        // pré-checagem recusa a foto velha de uma tela aberta antes de outra salvar SEM reservar estoque.
        const versaoLida = (soRow as { updated_at?: unknown } | null)?.updated_at;
        if (typeof versaoLida !== "string" || versaoLida === "") {
          throw new Error(`Envio recusado: o pedido ${sales_order_id} veio sem versão (updated_at) — não dá para provar que ele não mudou.`);
        }
        if (!mesmosItensDeEnvio((soRow as { items?: unknown } | null)?.items, items)) {
          throw new Error(mensagemPedidoAlterado(sales_order_id));
        }
        // [2026-07-16] O guard de coerência conta×código (P0-A) saiu daqui: ele lia o rótulo
        // `empresa_omie` do espelho `omie_clientes`, que é default poluído (ver o tombstone acima),
        // e barrava pedido oben LEGÍTIMO por prova positiva falsa. A cobertura real do cross-conta
        // é a derivação abaixo: âncora no DOCUMENTO + API Omie, com divergência advisory×derivado
        // fail-closed — o mesmo ataque, provado pela fonte certa.
        // P0-B: identidade Omie AUTORITATIVA derivada do DOCUMENTO do pedido (prova positiva). Fecha o gap
        // do guard acima (código de OUTRO user passava) e destrava a conversão oben. codigo_cliente do
        // payload é advisory; fail-closed em ambiguidade/ausência/divergência/contested. USA o derivado.
        const ident = await deriveOmieAccountIdentity(
          supabaseAdmin,
          {
            customer_user_id: soRow?.customer_user_id ?? null,
            customer_document: (soRow as { customer_document?: string | null } | null)?.customer_document ?? null,
            created_by: (soRow as { created_by?: string | null } | null)?.created_by ?? null,
          },
          account,
          codigo_cliente != null ? Number(codigo_cliente) : null,
        );
        if (recibo && Number(ident.codigo_cliente) !== Number(recibo.cliente_conta)) {
          throw new Error(`Envio recusado: o cliente derivado (${ident.codigo_cliente}) não é o do recibo (${recibo.cliente_conta}).`);
        }
        // Crédito-IA PR 3: revisão imutável ANTES do gate — o avaliado nasce antes da decisão e o
        // envio abaixo usa o conteúdo DELA (parcela efetiva + código/quantidade/preço). Conversão de
        // orçamento sem parcela vira 999 `default_999` com prazo NULL, nunca em silêncio. Não segura o
        // envio se falhar (spec §10: a trava nova só liga após a 1ª leva) — `null` = caminho do PR 1.
        const parcelaCriacao = parcelaEfetiva(codigo_parcela);
        const { revisao: revisaoCriacao, itensEnvio, parcelaEnvio } = await registrarRevisao(supabaseAdmin, {
          salesOrderId: sales_order_id,
          company: account,
          contexto: "criacao",
          codigoCliente: ident.codigo_cliente,
          parcela: parcelaCriacao,
          items: items as Parameters<typeof criarPedidoVenda>[4],
          userId,
        });
        // Trava de crédito Fase 2: bloqueia cliente com vencido 60+ sem exceção DESTE pedido.
        const credito = await gateCredito(supabaseAdmin, {
          company: account,
          codigo: ident.codigo_cliente,
          salesOrderId: sales_order_id,
          userId,
          contexto: "criacao",
        });
        if (!credito.permitido && credito.motivo === "credito_indisponivel") {
          // Fail-closed (P1 Codex 2026-11-20): gate mudo SEGURA o envio. ERRO (não `blocked`
          // novo) de propósito: todo bundle — inclusive o antigo em cache — trata erro como
          // falha retentável; um `blocked` desconhecido poderia ser lido como sucesso.
          throw new Error(`${MENSAGEM_CREDITO_INDISPONIVEL} (${credito.detalhe})`);
        }
        if (!credito.permitido) {
          result = { success: false, blocked: "credito", gate: credito.gate };
          break;
        }
        // Gate tintométrico Fase 3: revalida preço/fórmula dos itens tint contra
        // o estado ATUAL, IMEDIATAMENTE antes da mutação Omie (janela TOCTOU
        // mínima — veredito Codex). Bloqueio = 200 estruturado, pedido local
        // intacto p/ retry após reprecificar no balcão.
        const gateTint = await gateTintPreco(
          supabaseAdmin,
          account,
          soRow?.customer_user_id ?? null,
          sales_order_id,
          "criacao",
          items as Array<{ tint_cor_id?: string }>,
        );
        if (!gateTint.permitido) {
          result = { success: false, blocked: "tint_preco", bloqueios: gateTint.bloqueios };
          break;
        }
        // Gate ATP fase 2 (parecer Codex 2026-08-06): reserva de estoque na
        // FRONTEIRA, imediatamente antes da mutação Omie. A RPC deriva os itens
        // da linha sales_orders (nunca do payload) e audita em atp_decisoes.
        // atp_capaz ausente (bundle antigo em cache) → advisory: a RPC registra
        // e reserva, mas NÃO bloqueia — caller antigo leria um blocked
        // desconhecido como sucesso (submitOrder antigo cai no ramo do
        // omie_numero_pedido). Erro 42501/22023 = autorização/contrato, sem
        // override; falha de transporte = contingência com fricção na UI.
        if (account === "oben") {
          const atpCapaz = (params as { atp_capaz?: unknown }).atp_capaz === true;
          const atpBackorder = (params as { atp_backorder?: { autorizado?: unknown; motivo?: unknown } }).atp_backorder;
          const backorderAutorizado = atpBackorder?.autorizado === true;
          const chamarGate = (comOverride: boolean) =>
            supabaseAdmin.rpc("atp_gate_pedido", {
              p_sales_order_id: sales_order_id,
              p_enforcement: atpCapaz,
              p_actor: userId ?? null,
              p_autorizar_backorder: comOverride,
              p_motivo_backorder: comOverride && typeof atpBackorder?.motivo === "string"
                ? atpBackorder.motivo
                : null,
            });
          let atpCls;
          try {
            let { data: atpData, error: atpError } = await chamarGate(backorderAutorizado);
            if (atpError && backorderAutorizado) {
              // Override inválido (sem bloqueio prévio / itens mudaram desde o
              // bloqueio): re-avalia SEM override — a recusa FRESCA volta ao
              // painel para nova decisão, nunca um erro opaco.
              const fresco = await chamarGate(false);
              atpData = fresco.data;
              atpError = fresco.error;
            }
            atpCls = atpError ? classificarErroAtpGate(atpError) : classificarRetornoAtpGate(atpData);
          } catch (e) {
            atpCls = classificarErroAtpGate(e);
          }
          if (atpCls.acao === "bloquear") {
            result = { success: false, blocked: "atp", contexto: "criacao", recusas: atpCls.recusas };
            break;
          }
          if (atpCls.acao === "falha_verificacao") {
            // Trilha best-effort: a transação da RPC não existe neste caminho.
            const { error: trilhaErr } = await supabaseAdmin.from("atp_decisoes").insert({
              sales_order_id,
              checkout_id: (soRow as { checkout_id?: string | null } | null)?.checkout_id ?? sales_order_id,
              pool: "oben",
              account,
              decisao: "verificacao_indisponivel",
              contexto: "criacao",
              enforcement: atpCapaz,
              actor_user_id: userId ?? null,
            });
            if (trilhaErr) console.error("[atp] trilha verificacao_indisponivel falhou:", trilhaErr.message);
            if (atpCapaz) {
              result = {
                success: false,
                blocked: "atp",
                contexto: "criacao",
                recusas: [],
                verificacao_indisponivel: true,
                sem_override: atpCls.semOverride,
                detalhe: atpCls.detalhe,
              };
              break;
            }
            // Erro SEM override (42501/22023) é recusa por contrato, não falha de
            // transporte: seguir criaria o PV sem reserva nenhuma. Ex. (Codex,
            // ATP 3.2): o reservar_estoque recusa substituir a reserva firme de um
            // pedido anterior do MESMO checkout — o caller antigo seguia e o PV novo
            // nascia sem reserva. Throw (não blocked): caller antigo lê blocked
            // desconhecido como sucesso, e já trata erro como falha.
            if (atpCls.semOverride) {
              throw new Error(
                `Pedido não enviado: a verificação de estoque recusou o pedido (${atpCls.detalhe ?? "sem detalhe"}). Recarregue a página e tente de novo.`,
              );
            }
            // caller antigo, falha de TRANSPORTE: segue como hoje (o registro acima mede o furo)
          }
        }
        // Crédito-IA 6b — gate v2 EFETIVO, DORMENTE (gate-v2.ts): com o flag da conta desligado a RPC
        // devolve `desligado` e o envio segue exatamente o caminho de hoje. Depois do piso, tint e ATP
        // e antes do claim: nada foi despachado ainda. Segura = ERRO (nunca `blocked` novo).
        const creditoV2 = await gateV2Efetivo(supabaseAdmin, {
          salesOrderId: sales_order_id,
          company: account,
          revisao: revisaoCriacao?.revisao ?? null,
          contexto: "criacao",
        });
        if (!creditoV2.segue) throw new Error(creditoV2.mensagem);
        // Claim ATÔMICO do envio (migration 20261120230001), o mais perto possível do IncluirPedido:
        // carimba o pedido SÓ se ele não está marcado para exclusão. A leitura de deleted_at lá em
        // cima é só o atalho; esta é a disputa de verdade com o excluir_pedido (lock de linha).
        // Falha da RPC RECUSA: sem o carimbo a exclusão concorrente apagaria o pedido com o PV vivo.
        // CONFERIDO (migration 20261126190127): o carimbo só sai se os itens da LINHA forem os que vão
        // ao Omie. Uma tela aberta antes de outra salvar o orçamento mandaria a foto velha: o PV
        // nasceria com os itens/total antigos e a linha (e a reserva ATP, que lê a linha) com os novos.
        // Lança (não `blocked`): caller antigo lê `blocked` desconhecido como sucesso (Codex, #6).
        const { data: claimVeredito, error: claimErr } = await supabaseAdmin
          .rpc("sales_order_reivindicar_envio_conferido", {
            p_sales_order_id: sales_order_id,
            p_itens: itensEnvio.map((it) => ({
              omie_codigo_produto: it.omie_codigo_produto,
              quantidade: it.quantidade,
              valor_unitario: it.valor_unitario,
              tint_cor_id: (it as { tint_cor_id?: unknown }).tint_cor_id ?? null,
            })),
            p_versao: versaoLida,
          });
        if (claimErr) {
          throw new Error(`Envio recusado: não consegui reservar o pedido ${sales_order_id} para o envio (${claimErr.message}).`);
        }
        if (claimVeredito === "pedido_alterado") {
          throw new Error(mensagemPedidoAlterado(sales_order_id));
        }
        if (claimVeredito !== "reivindicado") {
          throw new Error(`Envio recusado: o pedido ${sales_order_id} está sendo excluído (${String(claimVeredito)}).`);
        }
        // Com recibo, o payload sai DELE (cor congelada incluída); a revisão de crédito tem de ter liberado o mesmo.
        if (recibo && !itensConferemComRecibo(itensEnvio, recibo.linhas)) {
          throw new Error(`Envio recusado: a revisão de crédito liberou itens diferentes do recibo ${recibo.id}.`);
        }
        const pedido = await criarPedidoVenda(
          supabaseAdmin,
          sales_order_id,
          ident.codigo_cliente,
          ident.codigo_vendedor,
          recibo ? itensPvDoRecibo(recibo.linhas, rotuloCorItem) : itensEnvio,
          observacao,
          parcelaEnvio,
          account,
          quantidade_volumes,
          ordem_compra,
          dados_adicionais_nf,
          numero_pedido_cliente,
          // A data prometida vem do pedido LOCAL (o front a grava antes de chamar), não do params.
          previsaoEntregaOmie((soRow as { ready_by_date?: unknown } | null)?.ready_by_date, hojeSP()),
          recibo,
        );
        result = { success: true, ...pedido, revisao_credito: revisaoCriacao?.revisao ?? null };
        break;
      }

      case "listar_formas_pagamento": {
        // `formas` continua no mesmo lugar (os 3 consumidores atuais não quebram); `source`/
        // `degraded`/`motivo` são ADITIVOS e existem para que a lista de fallback deixe de ser
        // indistinguível da real — achado Codex D deste PR.
        const parcelas = await listarFormasPagamento(account);
        result = {
          success: true,
          formas: parcelas.formas,
          source: parcelas.source,
          degraded: parcelas.degraded,
          motivo: parcelas.motivo,
        };
        break;
      }

      case "buscar_ultima_parcela": {
        const { codigo_cliente: codCli } = params;
        if (!codCli) throw new Error("Código do cliente é obrigatório");
        const parcelaData = await buscarUltimaParcela(codCli, account);
        result = { success: true, ...parcelaData };
        break;
      }

      // Fase 2: 1 chamada consolidada (preço+dInc por produto + parcela + ranking +
      // código resolvido p/ colacor). Substitui as ListarPedidos concorrentes que
      // colidiam no rate-limit (~40s). codigo_cliente p/ oben; document p/ colacor.
      case "buscar_contexto_comercial_cliente": {
        const { codigo_cliente: ctxCod, document: ctxDoc } = params;
        const ctx = await buscarContextoComercialCliente(
          { codigoCliente: ctxCod ?? null, document: ctxDoc ?? null },
          account,
        );
        result = { success: true, ...ctx };
        break;
      }

      case "alterar_pedido": {
        emAlterarPedido = true;
        const {
          sales_order_id: editSoId,
          items: editItems,
          observacao: editObs,
          codigo_parcela: editParcela,
          quantidade_volumes: editVolumes,
          ordem_compra: editOrdemCompra,
        } = params;
        if (!editSoId || !editItems?.length) throw new Error("Dados insuficientes para alterar pedido");
        // KILL SWITCH (v1.64): `company_config.edicao_pedido_omie_desligada = 'true'` desliga a edição SEM deploy.
        // Antes de tudo — reserva, leitura do Omie, registro de crédito. Falha de leitura RECUSA (fail-closed).
        const chaveEdicao = await supabaseAdmin
          .from("company_config")
          .select("value")
          .eq("key", CHAVE_EDICAO_DESLIGADA)
          .maybeSingle();
        const recusaDesligada = recusaDaChaveDeEdicao({
          erro: chaveEdicao.error ? chaveEdicao.error.message : null,
          valor: chaveEdicao.data?.value ?? null,
        });
        if (recusaDesligada) {
          result = { success: false, blocked: "edicao_desligada", contexto: "edicao", motivo: recusaDesligada };
          break;
        }
        // Guard money-path: rejeita ANTES de consultar/excluir itens no Omie (passo destrutivo).
        assertOmieItemPricesValid(editItems);
        // P2-5 (leva 7): quantidade 0/negativa de uma tela antiga excluiria os itens do PV e falharia no
        // IncluirItemPedido — recusa aqui, antes da reserva e de qualquer leitura do Omie.
        const recusaQtd = recusaDaQuantidade(editItems);
        if (recusaQtd) throw new Error(recusaQtd);

        // Versão da tela (#7) NA ENTRADA, antes até de ler o pedido (Codex 2026-11-26): sem ela não há como provar que o formulário
        // não é um retrato velho — a lista inteira reenviada desfaria a edição de outra pessoa. Front antigo
        // recebe a instrução de recarregar o app, antes de qualquer registro de crédito ou leitura do Omie.
        const versaoEdit = versaoDaEdicao({
          presente: Object.prototype.hasOwnProperty.call(params, "versao"),
          informada: (params as { versao?: unknown }).versao,
        });
        if (!versaoEdit.ok) {
          // ERRO, não `blocked`: a tela antiga só mostra o texto da edge no ramo de erro ("Erro ao sincronizar
          // com Omie: <texto>"); um `blocked` desconhecido ela traduz como "Tente novamente" (Codex 2026-11-26).
          // Antes da reserva → o 500 leva `precisa_recarregar: false`.
          throw new Error(`Edição recusada: ${versaoEdit.motivo}`);
        }

        // Load existing order
        const { data: existingOrder } = await supabaseAdmin
          .from("sales_orders")
          .select("*")
          .eq("id", editSoId)
          .single();
        if (!existingOrder) throw new Error("Pedido não encontrado");
        if (!existingOrder.omie_pedido_id) throw new Error("Pedido não possui ID no Omie para alteração");

        // Pedido local, antes de qualquer escrita (./edicao-omie.ts): conta conhecida (antes qualquer valor
        // que não fosse 'colacor' virava 'oben'), origem do app e status editável — a trava do React não
        // protege uma tela antiga aberta. 200 estruturado com o motivo, como os outros `blocked`.
        const vereditoLocal = vereditoPedidoLocalEdicao({
          account: existingOrder.account,
          hashPayload: (existingOrder as { hash_payload?: string | null }).hash_payload ?? null,
          status: (existingOrder as { status?: string | null }).status ?? null,
          excluido: (existingOrder as { deleted_at?: string | null }).deleted_at != null,
        });
        if (!vereditoLocal.permitido) {
          result = { success: false, blocked: vereditoLocal.bloqueio, contexto: "edicao", motivo: vereditoLocal.motivo };
          break;
        }
        const editAccount: Account = existingOrder.account === "colacor" ? "colacor" : "oben";
        const editConfig = getAccountConfig(editAccount);

        // POSSE durável por (conta, PV) — ANTES de toda leitura do PV e do registro de revisão de crédito
        // (Codex no desenho do PR 2): duas abas/aparelhos do mesmo PV não chegam juntas ao gate de crédito.
        // Não move a versão do pedido: uma recusa adiante (crédito, ATP, tint) não envelhece a tela.
        // Só QUEM recebeu `reivindicado` marca a posse (e a libera na saída): um reenvio do mesmo token recebe
        // `token_encerrado` e não pode soltar a reserva da invocação original (Codex no diff). Resposta perdida
        // depois de a RPC gravar: a reserva fica e VENCE em 10 min — o PV espera, nada vai ao Omie.
        const tokenEdit = tokenDaEdicao({
          presente: Object.prototype.hasOwnProperty.call(params, "token"),
          informado: (params as { token?: unknown }).token,
          gerar: () => crypto.randomUUID(),
        });
        if (!tokenEdit.ok) throw new Error(`Edição recusada: ${tokenEdit.motivo}`);
        const { data: reivindicacaoEdit, error: reivindicacaoErr } = await supabaseAdmin.rpc("pedido_edicao_omie_reivindicar", {
          p_sales_order_id: editSoId,
          p_versao: versaoEdit.valor,
          p_token: tokenEdit.valor,
          p_ator: userId ?? null,
        });
        if (reivindicacaoErr) {
          throw new Error(`Edição recusada: não consegui reservar o pedido (${reivindicacaoErr.message}). Nada foi alterado no Omie.`);
        }
        const recusaPosse = recusaDaReivindicacao(reivindicacaoEdit);
        if (recusaPosse) {
          result = { success: false, blocked: recusaPosse.bloqueio, contexto: "edicao", motivo: recusaPosse.motivo };
          break;
        }
        posseEdicao.token = tokenEdit.valor;
        posseEdicao.fase = "reservada";

        // Trava do GÊMEO: o recibo do app cujo espelho importado do mesmo PV já avançou não se edita
        // pelo app. A conta do espelho é a do pedido (a que o sync usa no hash). Leitura que falha
        // RECUSA: sem ela não dá para provar nada. O cliente é provado depois, pelo ConsultarPedido.
        const { data: gemeoEdit, error: gemeoErr } = await supabaseAdmin
          .from("sales_orders")
          .select("status")
          .eq("account", editAccount)
          .eq("hash_payload", `omie_${editAccount}_${Number(existingOrder.omie_pedido_id)}`)
          .maybeSingle();
        if (gemeoErr) {
          throw new Error(`Edição recusada: não consegui ler o espelho do pedido no Omie (${gemeoErr.message}). Nada foi alterado.`);
        }
        const vereditoGemeo = vereditoGemeoEdicao(
          gemeoEdit ? { status: (gemeoEdit.status as string | null) ?? null } : null,
        );
        if (!vereditoGemeo.permitido) {
          result = { success: false, blocked: vereditoGemeo.bloqueio, contexto: "edicao", motivo: vereditoGemeo.motivo };
          break;
        }

        // Leva 11 (Codex no diff): recibo local ilegível ({} / [null]) recusa AQUI, estruturado — os `.map()` abaixo
        // estourariam um 500 sem motivo. O veredito completo (itens vivos × recibo) vem depois do ConsultarPedido.
        if (!baselineLegivel((existingOrder as { items?: unknown }).items)) {
          const v = vereditoItensVivosEdicao({ baseline: (existingOrder as { items?: unknown }).items, vivos: [] });
          if (!v.permitido) {
            result = { success: false, blocked: v.bloqueio, contexto: "edicao", motivo: v.motivo };
            break;
          }
        }
        // Itens da tela = os do recibo → edição SÓ de cabeçalho (decidido antes dos pré-requisitos da reinclusão: o CFOP
        // ambíguo só importa quando se reinclui; o item sem id deletável segue recusando — leitura incompleta do PV).
        const soCabecalhoPrevisto = itensIguaisAoRecibo({
          tela: editItems as Array<{ omie_codigo_produto?: unknown; quantidade?: unknown; valor_unitario?: unknown }>,
          recibo: (existingOrder as { items?: unknown }).items,
        });

        // ATP 3.3 (Codex P1): pedido vinculado por duplicidade a um PV com OUTROS itens. Os itens
        // locais são o carrinho, não o PV — o gate de aumento abaixo compararia carrinho × pedido e
        // liberaria trocar os itens do PV sem reserva. A correção desse pedido é no Omie.
        if (edicaoBloqueadaPorPvDivergente(
          (existingOrder as { omie_response?: unknown }).omie_response,
          ((existingOrder as { items?: Array<{ omie_codigo_produto?: unknown; quantidade?: unknown }> | null }).items ?? [])
            .map((i) => ({ omie_codigo_produto: Number(i.omie_codigo_produto), quantidade: Number(i.quantidade) })),
        )) {
          throw new Error(
            `Edição recusada: o pedido no Omie (PV ${existingOrder.omie_pedido_id}) foi vinculado por duplicidade e tem itens diferentes dos registrados no app. Corrija direto no Omie.`,
          );
        }

        // Guard money-path (ativo): aqui, após resolver editAccount e ANTES de consultar/excluir
        // itens no Omie (passo destrutivo). O caminho de edição re-envia itens pré-existentes sem
        // revalidar — é onde um produto desativado depois da criação do PV passaria batido.
        await assertOmieItemsAtivos(supabaseAdmin, editItems, editAccount);
        // Soma em CENTAVOS inteiros por linha sobre os decimais exatos (fatia dos escritores, 2026-12-04: era `toFixed(9)`
        // sobre o double de q × v) — a régua da RPC `aplicar_edicao_pedido_omie` (`valor_da_linha`). Linha ilegível ou
        // fora do inteiro seguro → NaN: recusa ANTES de tocar no Omie, nunca grava `valor_total` nulo nem soma parcial.
        const updatedSubtotalCentavos = somaDasLinhasEmCentavos(editItems as EditItemInput[], (item: EditItemInput) => [item.quantidade, item.valor_unitario] as const);
        // Cada linha e a soma têm de virar reais que o JSON leva sem mudar o centavo (perto do inteiro seguro, c / 100
        // serializa outro centavo e a RPC recusaria DEPOIS da alteração no Omie — Codex, fatia dos escritores, P2).
        const linhaIlegivel = (editItems as EditItemInput[]).some(
          (item) => !Number.isFinite(reaisDosCentavos(centavosDaLinhaExata(item.quantidade, item.valor_unitario))),
        );
        if (linhaIlegivel || !Number.isFinite(reaisDosCentavos(updatedSubtotalCentavos))) {
          throw new Error("Edição recusada: há item com quantidade ou preço que não fecha em centavos. Revise os itens.");
        }

        // Gate tintométrico Fase 3: a edição re-envia TODOS os itens ao Omie.
        // Revalida ANTES do delete+add destrutivo, contra o BASELINE persistido
        // (o front só persiste APÓS o sucesso — o baseline é o estado pré-
        // edição): item tint IDÊNTICO passa com warning (já está no Omie);
        // novo/alterado revalida; base-sem-cor só passa intocada (inbound).
        const gateTintEdit = await gateTintPreco(
          supabaseAdmin,
          editAccount,
          (existingOrder as { customer_user_id?: string | null }).customer_user_id ?? null,
          editSoId,
          "edicao",
          editItems as Array<{ tint_cor_id?: string }>,
        );
        if (!gateTintEdit.permitido) {
          result = { success: false, blocked: "tint_preco", contexto: "edicao", bloqueios: gateTintEdit.bloqueios };
          break;
        }

        // Guard ATP fase 2 na EDIÇÃO (sem isto o gate da criação tem bypass
        // trivial: criar dentro do ATP e depois aumentar a quantidade). Fase 2
        // BLOQUEIA aumento de quantidade/SKU novo Oben — sem override na edição;
        // a válvula é um pedido novo pelo balcão, onde reserva/backorder existem.
        // Reservar o DELTA da edição é desenho da fase 3 (parecer Codex).
        if (editAccount === "oben") {
          const editAtpCapaz = (params as { atp_capaz?: unknown }).atp_capaz === true;
          const delta = deltaEdicaoOben(
            (existingOrder as { items?: Array<{ omie_codigo_produto?: number; quantidade?: number }> | null }).items,
            editItems as Array<{ omie_codigo_produto?: number; quantidade?: number }>,
          );
          if (delta.aumentou) {
            const { error: trilhaEdErr } = await supabaseAdmin.from("atp_decisoes").insert({
              sales_order_id: editSoId,
              checkout_id: (existingOrder as { checkout_id?: string | null }).checkout_id ?? editSoId,
              pool: "oben",
              account: editAccount,
              decisao: "bloqueado",
              contexto: "edicao",
              enforcement: editAtpCapaz,
              actor_user_id: userId ?? null,
              recusas: delta.aumentos,
            });
            if (trilhaEdErr) console.error("[atp] trilha edicao falhou:", trilhaEdErr.message);
            if (editAtpCapaz) {
              result = { success: false, blocked: "atp", contexto: "edicao", aumentos: delta.aumentos };
              break;
            }
            // caller antigo: segue como hoje (o registro acima mede o furo)
          }
        }

        // Build updated items payload for local DB
        const editItemsTyped: EditItemInput[] = editItems;
        const updatedItemsPayload = editItemsTyped.map((item) => ({
          product_id: item.product_id,
          omie_codigo_produto: item.omie_codigo_produto,
          codigo: item.codigo,
          descricao: item.descricao,
          unidade: item.unidade,
          quantidade: item.quantidade,
          valor_unitario: item.valor_unitario,
          // `desconto` não é decorativo: a invariante do agregado compara os DOIS espelhos por
          // (produto, quantidade, preço, desconto), e NULL é distinto de 0. Sem esta chave o jsonb
          // diria NULL onde `order_items.discount` diz 0 e o pedido seria recusado. A edição não
          // envia desconto ao Omie (ver inclPayload), então 0 é o que o ERP grava — e o que o
          // sync leria de volta. Mesma chave/valor que `mapearItensJsonb` (_shared/omie-pedido.ts).
          desconto: 0,
          // Centavos por linha (leva 11, P2-4): a régua do Omie, do cupom e da RPC `aplicar_edicao_pedido_omie`.
          valor_total: reaisDosCentavos(centavosDaLinhaExata(item.quantidade, item.valor_unitario)),
          ...(item.tint_cor_id
            ? {
                tint_cor_id: item.tint_cor_id,
                tint_nome_cor: item.tint_nome_cor,
                // Fase 3: preservar auditoria de precificação no jsonb local
                ...(item.tint_formula_id ? { tint_formula_id: item.tint_formula_id } : {}),
                ...(item.tint_price_source ? { tint_price_source: item.tint_price_source } : {}),
                ...(typeof item.tint_discount_pct === "number" ? { tint_discount_pct: item.tint_discount_pct } : {}),
                ...(typeof item.tint_preco_sem_desconto === "number"
                  ? { tint_preco_sem_desconto: item.tint_preco_sem_desconto }
                  : {}),
              }
            : {}),
        }));
        const updatedSubtotal = reaisDosCentavos(updatedSubtotalCentavos);

        // Build Omie payload
        const codigoPedido = Number(existingOrder.omie_pedido_id);
        // Uma só régua (./edicao-omie.ts) para a conferência final E para o baseline antes da 1ª mutação (leva 11).
        const buildExpectedSignature = (items: EditItemInput[]) => assinaturaDosItensLocais(items);
        const buildOmieSignature = (items: OmieDetalheItem[]) => assinaturaDosItensVivos(items);

        // Step 1: Consult the real order in Omie to get actual item codes
        let omieCurrentItems: OmieDetalheItem[] = [];
        let consultEditOk = false;
        let omieCodigoClienteEdit: number | null = null;
        let omieParcelaEdit: string | null = null;
        let omieTotalPedidoEdit: { valor_descontos?: unknown } | null = null;
        // Etapa/previsão/frete/classificação LIDOS do PV (./edicao-omie.ts): é o que o AlterarPedidoVenda
        // reenvia — antes ia `etapa "10"`, previsão de hoje e um frete montado do zero.
        let cabecalhoLidoEdit: CabecalhoLido | null = null;
        try {
          const consultResult = (await callOmieVendasApi(
            "produtos/pedido/",
            "ConsultarPedido",
            { codigo_pedido: codigoPedido },
            editAccount,
            // throwOnTransient: sem ele, rate-limit ESGOTADO devolve `null` e a leitura vira
            // `omieCurrentItems = []` com `consultEditOk = true` — o guard abaixo ainda aborta
            // (pela lista vazia), mas a trilha durável registra "ConsultarPedido sem itens",
            // que é uma AFIRMAÇÃO sobre o PEDIDO quando o fato é sobre a CHAMADA. Com o throw,
            // o catch marca `consultEditOk = false` e a trilha diz "ConsultarPedido falhou".
            // Mesmo desfecho (abortar antes de qualquer mutação) — nenhum caminho novo se abre,
            // só a causa deixa de ser fabricada.
            { throwOnTransient: true },
          )) as {
            pedido_venda_produto?: {
              det?: OmieDetalheItem[];
              cabecalho?: { codigo_cliente?: number; codigo_parcela?: string };
              total_pedido?: { valor_descontos?: unknown };
            };
            det?: OmieDetalheItem[];
            cabecalho?: { codigo_cliente?: number; codigo_parcela?: string };
            total_pedido?: { valor_descontos?: unknown };
          } | null;
          // Omie returns items under pedido_venda_produto.det
          omieCurrentItems = consultResult?.pedido_venda_produto?.det
            || consultResult?.det
            || [];
          // 2º eixo do guard de desconto (abaixo): a capa sofre o MESMO drift de shape do det.
          omieTotalPedidoEdit = consultResult?.pedido_venda_produto?.total_pedido
            ?? consultResult?.total_pedido
            ?? null;
          cabecalhoLidoEdit = lerCabecalhoParaEdicao(consultResult as Parameters<typeof lerCabecalhoParaEdicao>[0]);
          consultEditOk = true;
          // Cabeçalho sofre o MESMO drift de shape do det (aninhado ou no topo).
          omieCodigoClienteEdit =
            Number(consultResult?.pedido_venda_produto?.cabecalho?.codigo_cliente) ||
            Number(consultResult?.cabecalho?.codigo_cliente) ||
            null;
          omieParcelaEdit =
            consultResult?.pedido_venda_produto?.cabecalho?.codigo_parcela ??
            consultResult?.cabecalho?.codigo_parcela ??
            null;
          console.log(`[Omie Vendas][${editAccount}] Pedido consultado: ${omieCurrentItems.length} itens no Omie`);
        } catch (consultErr) {
          const msg = consultErr instanceof Error ? consultErr.message : String(consultErr);
          console.warn(`[Omie Vendas][${editAccount}] Erro ao consultar pedido: ${msg}`);
        }

        // Guard anti-duplicação [P1+P2 Codex 2026-07-04]: a edição é DESTRUTIVA — o Step 2 apaga
        // TODOS os itens que o ConsultarPedido revelou e o Step 3 re-inclui a lista nova. Ela
        // ASSUME que `omieCurrentItems` reflete o pedido real E que cada item é deletável. Três
        // formas de o estado ser NÃO confiável, todas levando a DUPLICAÇÃO no Omie (dobra o valor
        // faturado) se seguíssemos para o delete+add:
        //   (1) consult FALHOU (rate-limit/transiente → catch acima): lista `[]`, o delete não acha
        //       nada e os novos entram por cima dos antigos;
        //   (2) consult voltou SEM itens (shape drift): idem — e um PV existente sempre tem ≥1
        //       item, então lista vazia aqui já é sinal de estado não confiável;
        //   (3) [P2 Codex] algum item atual SEM identificador deletável (ide.codigo_item /
        //       codigo_item_integracao): o Step 2 o PULA em silêncio e o Step 3 inclui os novos →
        //       duplicação PARCIAL (a validação final pegaria, mas só DEPOIS da mutação).
        // Qualquer uma → ABORTAR antes de qualquer mutação. Fail-closed OBSERVÁVEL (log durável +
        // erro; o transiente do Omie passa no reenvio). NÃO é o gate de crédito: é integridade da
        // edição destrutiva (antes, o ramo `else` fazia fail-open e SEGUIA — a duplicação).
        const itemSemIdDeletavel = omieCurrentItems.some(
          (oi) => !oi?.ide?.codigo_item && !oi?.ide?.codigo_item_integracao,
        );
        if (!consultEditOk || omieCurrentItems.length === 0 || itemSemIdDeletavel) {
          const { error: logErr } = await supabaseAdmin.from("venda_bloqueio_credito_log").insert({
            company: editAccount,
            omie_codigo_cliente: omieCodigoClienteEdit,
            sales_order_id: editSoId,
            acao: "gate_indisponivel",
            user_id: userId,
            detalhe: !consultEditOk
              ? "edicao: ConsultarPedido falhou — itens atuais desconhecidos, edição abortada (anti-duplicação)"
              : omieCurrentItems.length === 0
                ? "edicao: ConsultarPedido sem itens — estado do Omie não confiável, edição abortada (anti-duplicação)"
                : "edicao: item atual sem identificador deletável — delete+add duplicaria, edição abortada (anti-duplicação)",
          });
          if (logErr) {
            throw new Error(`Edição não aplicada e sem log durável (${logErr.message}) — tente novamente.`);
          }
          throw new Error(
            "Edição não aplicada: não foi possível confirmar com segurança os itens atuais do pedido no Omie. Nada foi alterado — tente novamente.",
          );
        }

        // Estado VIVO do PV, antes de qualquer mutação no ERP (./edicao-omie.ts). (1) etapa: em separação,
        // faturado ou cancelado — inclusive o cancelado congelado em 10/20, por isso a marca 'N' explícita
        // — o app não edita; leitura sem etapa/previsão/frete também recusa, porque o cabeçalho reenviado
        // seria inventado. (2) cliente: o PV ainda é do cliente para quem o APP o criou? Os recibos não
        // têm `customer_document`, então o verify-before-edit abaixo é pulado neles; a âncora que existe
        // é o `codigo_cliente` do payload de criação (PV reaproveitado no Omie para outro cliente).
        const lidoEdit = cabecalhoLidoEdit as CabecalhoLido;
        const vereditoEtapa = vereditoEtapaEdicao(lidoEdit);
        const vereditoCliente = vereditoEtapa.permitido
          ? vereditoClienteEdicao({
            codigoClienteAncora: codigoClienteDoPayload(existingOrder.omie_payload),
            codigoClienteVivo: omieCodigoClienteEdit,
            // `reconciled` também vai no PV criado pelo recibo (o ATP lê a consulta); lá o payload gravado é o ENVIADO.
            ancoraIndependente: (() => {
              const r = (existingOrder as { omie_response?: { reconciled?: unknown; payload_origem?: unknown } | null }).omie_response;
              return r?.reconciled !== true || r?.payload_origem === "enviado";
            })(),
          })
          : vereditoEtapa;
        const vereditoParcela = vereditoCliente.permitido
          ? vereditoParcelaEdicao({ informada: editParcela, viva: omieParcelaEdit })
          : vereditoCliente;
        if (!vereditoParcela.permitido) {
          result = { success: false, blocked: vereditoParcela.bloqueio, contexto: "edicao", motivo: vereditoParcela.motivo };
          break;
        }

        // Leva 11 (revisão final Codex, P1): os itens VIVOS do PV têm de ser os do recibo local. A fase destrutiva abaixo
        // exclui o que o Omie tem e reinclui o que a tela mandou — com o PV corrigido no Omie (preço/quantidade), salvar só
        // a observação desfaria a correção e a conferência final aprovaria (ela compara Omie × TELA). Antes da revisão de
        // crédito e do despacho: a posse sai `reservada` e é liberada, nada vai ao Omie.
        const vereditoVivos = vereditoItensVivosEdicao({
          baseline: (existingOrder as { items?: unknown }).items,
          vivos: omieCurrentItems,
        });
        if (!vereditoVivos.permitido) {
          result = { success: false, blocked: vereditoVivos.bloqueio, contexto: "edicao", motivo: vereditoVivos.motivo };
          break;
        }

        // Guard money-path: a edição APAGA o desconto do Omie — o Step 2 exclui cada item e o Step 3 reinclui
        // sem `tipo_desconto`/`percentual_desconto`/`valor_desconto` (docs/historico/
        // edicao-do-app-apaga-desconto-do-omie.md). Pedido cuja leitura ATUAL mostra desconto de item ou de
        // capa — ou não permite afirmar que não há — NÃO se edita pelo app. Roda aqui, sobre o estado já
        // confiável do anti-duplicação e ANTES do verify-before-edit, da trava de crédito e de qualquer
        // mutação. 200 estruturado (como credito/tint_preco/atp), não throw: o 500 chega ao app só como
        // "non-2xx" e a instrução de editar no Omie se perderia. Sem override — é contrato, não exposição.
        // Efeito colateral: quem passa daqui tem desconto zero, então o total atual (em centavos) da trava de
        // crédito abaixo é também o líquido.
        const descontoNoOmie = descontoNaLeituraDoOmie({ det: omieCurrentItems, total_pedido: omieTotalPedidoEdit });
        if (descontoNoOmie.acusado) {
          // Rastro durável, no precedente do anti-duplicação acima: `acao` é CHECK ao vocabulário do crédito
          // e o fluxo de exceção (`useExcecaoCredito`) só lê `bloqueado`/`bloqueado_edicao`. Best-effort:
          // falha do insert não pode transformar a recusa num 500 que esconde o motivo.
          const { error: trilhaDescontoErr } = await supabaseAdmin.from("venda_bloqueio_credito_log").insert({
            company: editAccount,
            omie_codigo_cliente: omieCodigoClienteEdit,
            sales_order_id: editSoId,
            acao: "gate_indisponivel",
            user_id: userId,
            detalhe:
              `edicao: desconto no Omie — edição recusada antes de mutar ` +
              `(itens acusados ${descontoNoOmie.itens.length}, capa ${descontoNoOmie.capa?.motivo ?? "sem desconto"})`,
          });
          if (trilhaDescontoErr) console.error("[desconto] trilha da recusa falhou:", trilhaDescontoErr.message);
          result = {
            success: false,
            blocked: "desconto_omie",
            contexto: "edicao",
            itens: descontoNoOmie.itens,
            capa: descontoNoOmie.capa,
          };
          break;
        }

        // P0-B: verify-before-edit (princípio 5) — a edição destrutiva pode mutar um PV historicamente
        // mal-atribuído. SÓ verifica com ÂNCORA CONFIÁVEL (customer_document presente): pedidos LEGADOS
        // (customer_document NULL, customer_user_id podendo ser o vendedor) derivariam do vendedor/ausente
        // → divergência → fail-closariam uma edição LEGÍTIMA (Codex P1 #4). Sem âncora, pula (a edição não
        // troca o cliente do PV; barrar toda edição legada é pior que o risco raro de PV mal-atribuído).
        const editDoc = ((existingOrder as { customer_document?: string | null }).customer_document || "").trim();
        if (omieCodigoClienteEdit !== null && editDoc.length > 0) {
          await deriveOmieAccountIdentity(
            supabaseAdmin,
            {
              customer_user_id: (existingOrder as { customer_user_id?: string | null }).customer_user_id ?? null,
              customer_document: editDoc,
              created_by: (existingOrder as { created_by?: string | null }).created_by ?? null,
            },
            editAccount,
            omieCodigoClienteEdit,
          );
        }

        // Trava de crédito Fase 2 na EDIÇÃO — sobre estado CONFIÁVEL (consult ok + itens provados),
        // antes da fase destrutiva. Só bloqueia AUMENTO de exposição: total atual provado pelo
        // ConsultarPedido do Omie (nunca client/DB local — veredito Codex); reduzir dívida sempre pode.
        // Crédito-IA PR 3: parcela EFETIVA da edição = a informada, senão a ATUAL do PV (antes a
        // omissão regravava 999 — "Informar o número de parcelas" — por cima da condição real).
        // Revisão registrada antes do gate; o envio abaixo usa o conteúdo dela (não bloqueia se falhar).
        const parcelaEdicao = parcelaEfetiva(editParcela, omieParcelaEdit);
        const { revisao: revisaoEdicao, itensEnvio: editItensEnvio, parcelaEnvio: editParcelaEnvio } =
          await registrarRevisao(supabaseAdmin, {
          salesOrderId: editSoId,
          company: editAccount,
          contexto: "edicao",
          codigoCliente: omieCodigoClienteEdit,
          parcela: parcelaEdicao,
          items: editItems as EditItemInput[],
          userId,
          // A revisão só grava se ESTA tentativa ainda está reservada (mesma transação): um save abandonado pela
          // tela não deixa revisão por cima da do save que o substituiu (Codex no diff).
          tokenEdicao: posseEdicao.token,
        });
        if (revisaoEdicao) console.log(`[Omie Vendas][${editAccount}] revisão de crédito ${revisaoEdicao.revisao} (seq ${revisaoEdicao.seq})`);
        const parcelaMudou = editParcelaEnvio.trim() !== String(omieParcelaEdit ?? "").trim();
        const [calendarioNovo, calendarioOmie] = parcelaMudou && omieParcelaEdit
          ? await Promise.all([
            calendarioDaParcela(supabaseAdmin, editParcelaEnvio, editAccount),
            calendarioDaParcela(supabaseAdmin, String(omieParcelaEdit), editAccount),
          ])
          : [null, null];
        // Totais em CENTAVOS arredondados por linha (como a revisão e o Omie): somar o bruto deixava
        // 2,00+2,02 → 2,01+2,01 (×0,5) passar como "não subiu" (Codex diff P1).
        if (edicaoExigeGate({
          subtotalNovo: totalCentavos(editItensEnvio),
          subtotalOmie: totalCentavos(omieCurrentItems.map((oi) => ({
            quantidade: oi?.produto?.quantidade,
            valor_unitario: oi?.produto?.valor_unitario,
          }))),
          parcelaNova: editParcelaEnvio,
          parcelaOmie: omieParcelaEdit,
          calendarioNovo,
          calendarioOmie,
        })) {
          // Sem codigo_cliente no consult não há par COMPROVADO para expandir o grupo → a edição
          // fica INDETERMINADA e é segurada (antes: liberava com log). P1 review Codex 2026-11-20.
          if (omieCodigoClienteEdit === null) {
            const { error: logErr } = await supabaseAdmin.from("venda_bloqueio_credito_log").insert({
              company: editAccount,
              omie_codigo_cliente: null,
              sales_order_id: editSoId,
              acao: "gate_indisponivel",
              user_id: userId,
              detalhe: "edicao: ConsultarPedido sem codigo_cliente — gate não avaliável, edição SEGURADA",
            });
            if (logErr) console.warn(`[gate-credito] log gate_indisponivel (edição sem código) falhou: ${logErr.message}`);
            throw new Error(
              `${MENSAGEM_CREDITO_INDISPONIVEL} (edição: cliente do pedido não identificado no Omie)`,
            );
          }
          const creditoEdit = await gateCredito(supabaseAdmin, {
            company: editAccount,
            codigo: omieCodigoClienteEdit,
            salesOrderId: editSoId,
            userId,
            contexto: "edicao",
          });
          if (!creditoEdit.permitido && creditoEdit.motivo === "credito_indisponivel") {
            throw new Error(`${MENSAGEM_CREDITO_INDISPONIVEL} (${creditoEdit.detalhe})`);
          }
          if (!creditoEdit.permitido) {
            result = { success: false, blocked: "credito", contexto: "edicao", gate: creditoEdit.gate };
            break;
          }
        }
        // Crédito-IA 6b — gate v2 EFETIVO, DORMENTE (gate-v2.ts). FORA do `edicaoExigeGate` (Codex Q3):
        // o predicado é do PISO; com o flag ligado toda revisão nova é avaliada. Desligado → segue o
        // caminho de hoje. Antes da fase destrutiva (ExcluirItemPedido): nada mudou no Omie ainda.
        const creditoV2Edit = await gateV2Efetivo(supabaseAdmin, {
          salesOrderId: editSoId,
          company: editAccount,
          revisao: revisaoEdicao?.revisao ?? null,
          contexto: "edicao",
        });
        if (!creditoV2Edit.segue) throw new Error(creditoV2Edit.mensagem);

        // P1-3 (leva 7): CFOP de cada item da reinclusão, decidido ANTES de tocar o Omie. Nunca inventa e nunca omite:
        // SKU que já estava no PV leva o CFOP dele; SKU novo leva o CFOP ÚNICO do PV (o comportamento que já roda em
        // prod quando o PV é homogêneo); PV com CFOPs mistos (ou SKU ambíguo) recusa aqui, antes da 1ª mutação.
        // Só cabeçalho não reinclui nada → não precisa de plano de CFOP (um PV com CFOPs mistos editaria a observação).
        const soCabecalhoEnvio = soCabecalhoPrevisto && itensIguaisAoRecibo({
          tela: editItensEnvio,
          recibo: (existingOrder as { items?: unknown }).items,
        });
        if (soCabecalhoPrevisto && !soCabecalhoEnvio) {
          // A revisão de crédito devolveu itens diferentes dos da tela: os pré-requisitos dispensados acima valeriam.
          throw new Error("Edição recusada: os itens a enviar diferem dos da tela depois da revisão. Nada foi enviado ao Omie — recarregue o pedido.");
        }
        const planoCfop = soCabecalhoEnvio
          ? { ok: true as const, cfops: [] as string[] }
          : planoCfopDaReinclusao({
            det: omieCurrentItems, itens: editItensEnvio,
            // N5: só a Oben herda o CFOP do PV no SKU novo (lá o CFOP segue a operação); allowlist — conta nova não herda.
            skuNovoHerdaCfopDoPv: editAccount === "oben",
          });
        if (!planoCfop.ok) {
          console.warn(`[edicao] cfop_ambiguo (${planoCfop.diagnostico}) no PV ${editAccount}:${codigoPedido}`);
          result = {
            success: false, blocked: "cfop_ambiguo", contexto: "edicao", motivo: planoCfop.motivo,
            cfop_diagnostico: planoCfop.diagnostico,
          };
          break;
        }

        // DESPACHO da edição (RPC `pedido_edicao_omie_despachar`, migration 20261127120100): na fronteira da 1ª
        // mutação no Omie, sob FOR UPDATE do pedido, prova que ele AINDA é o que a tela e as checagens acima
        // leram — mesma versão (o trigger a move em TODO UPDATE: status, PV, conta e origem iguais), não
        // excluído, o gêmeo importado do PV como lido (o sync o avança sem mexer na versão do recibo — Codex
        // no desenho), e a posse deste token ainda válida. Grava o despacho (daqui em diante, desfecho sem
        // prova é DIVERGÊNCIA durável) e move a versão: o mesmo formulário é recusado no reenvio (#30).
        // Resposta perdida: a versão PODE ter mudado — a tela tem de recarregar (`edicaoReservada`) e
        // perguntar ao banco pelo token; a saída da action tenta liberar (só vale se não despachou).
        const { data: despachoEdit, error: despachoErr } = await supabaseAdmin.rpc("pedido_edicao_omie_despachar", {
          p_sales_order_id: editSoId,
          p_token: posseEdicao.token,
          p_versao: versaoEdit.valor,
          p_gemeo_presente: gemeoEdit != null,
          p_gemeo_status: gemeoEdit ? ((gemeoEdit.status as string | null) ?? null) : null,
        });
        if (despachoErr) {
          edicaoReservada = true;
          throw new Error(`Edição recusada: não consegui confirmar a reserva do pedido (${despachoErr.message}). Nada foi enviado ao Omie — recarregue o pedido.`);
        }
        const recusaDespacho = recusaDoDespacho(despachoEdit);
        if (recusaDespacho) {
          result = { success: false, blocked: recusaDespacho.bloqueio, contexto: "edicao", motivo: recusaDespacho.motivo };
          break;
        }
        posseEdicao.fase = "despachada";
        edicaoReservada = true;

        // Step 2 (cabeçalho ANTES do delete+add): etapa, previsão, frete e classificação são os LIDOS
        // do PV (./edicao-omie.ts) — salvar só a observação não regride etapa, não troca a previsão e
        // não apaga transportadora/volumes/valor do frete. Vem antes da fase destrutiva de propósito: o
        // frete reenviado é o objeto que o próprio Omie devolveu (não provado em homologação — Codex
        // 2026-11-26); se o Omie o recusar, a edição falha com os ITENS intactos, em vez de deixá-los
        // trocados e o cabeçalho para trás. O TotalizarPedido do fim recalcula as parcelas.
        const editCabecalho = cabecalhoDaEdicao({ codigoPedido, lido: lidoEdit, codigoParcela: editParcelaEnvio });
        // #17: uma só normalização para o AlterarPedidoVenda e o espelho no omie_payload (./edicao-omie.ts).
        const obsEnvioEdit = observacaoParaOmie({
          presente: Object.prototype.hasOwnProperty.call(params, "observacao"),
          informada: editObs,
          viva: lidoEdit.observacaoViva,
          notaLocal: (existingOrder as { notes?: string | null }).notes ?? null,
          padraoDaConta: editConfig.obs_prefix,
        });
        const editInfoAdic = informacoesAdicionaisDaEdicao(lidoEdit);
        const editFrete = freteDaEdicao({ lido: lidoEdit, quantidadeVolumes: editVolumes });

        try {
          // throwOnTransient: o `null` aqui deixava o cabeçalho VELHO (parcela, observações, volumes) no
          // ERP e a action seguia para a troca de itens como se tivesse aplicado.
          await callOmieVendasApi("produtos/pedido/", "AlterarPedidoVenda",
            { cabecalho: editCabecalho, frete: editFrete, observacoes: { obs_venda: obsEnvioEdit }, informacoes_adicionais: editInfoAdic },
            editAccount, { throwOnTransient: true });
        } catch (headerErr) {
          const msg = headerErr instanceof Error ? headerErr.message : String(headerErr);
          // P2-4 (leva 7): o Omie RESPONDEU recusando o cabeçalho (fault definitivo, sem tentativa ambígua antes) — é
          // a 1ª mutação, nada mudou no ERP. A tentativa sai como `recusada` (não divergente) e o PV fica livre. Se
          // a RPC falhar, a posse segue despachada e a saída a marca divergente (fail-closed).
          if (headerErr instanceof FaultDefinitivoOmie) {
            const { data: recusadaOk, error: recusadaErr } = await supabaseAdmin.rpc("pedido_edicao_omie_recusada_pelo_omie", {
              p_token: posseEdicao.token,
              p_motivo: msg,
            });
            if (!recusadaErr && recusadaOk === true) {
              posseEdicao.fase = "nenhuma";
              throw new Error(
                `O Omie recusou a alteração do pedido: ${msg}. Nada foi alterado no Omie (nem itens nem cabeçalho) ` +
                  `e o registro local não mudou. Recarregue o pedido antes de tentar de novo.`,
              );
            }
            console.error(`[edicao] registrar a recusa do Omie falhou (fica divergente): ${recusadaErr?.message ?? JSON.stringify(recusadaOk)}`);
          }
          // Estado no ERP: NENHUM item foi tocado; o cabeçalho pode ou não ter sido aplicado (o
          // transitório é ambíguo quanto ao efeito).
          throw new Error(
            `Falha ao atualizar cabeçalho do pedido no Omie: ${msg}. ` +
              `O pedido no Omie pode ter ficado PARCIALMENTE alterado (os itens NÃO foram tocados; a ` +
              `condição de pagamento/observações podem ou não ter sido atualizadas) e o registro local ` +
              `NÃO foi gravado. Confira o pedido no Omie e NÃO re-salve sem recarregar.`,
          );
        }

        // Leva 11 (Codex no desenho): itens da tela = os do recibo (que o guard acima provou = os vivos) → edição SÓ de
        // cabeçalho. Não exclui nem reinclui: se alguém corrigir o item no Omie entre a leitura e daqui, a correção fica e
        // a conferência final (tela × Omie) a acusa — a tentativa vira divergente em vez de sobrescrever o ERP.
        const soCabecalho = soCabecalhoEnvio;
        const itensParaExcluir = soCabecalho ? [] : omieCurrentItems;
        const itensParaIncluir = soCabecalho ? [] : editItensEnvio;
        if (soCabecalho) console.log(`[Omie Vendas][${editAccount}] Edição só de cabeçalho: itens não são excluídos/reincluídos`);

        // Step 3a: Delete all existing items
        // Contador de exclusões CONFIRMADAS (resposta recebida). Não é o mesmo que "itens que sumiram
        // do ERP": um transitório esgotado é ambíguo quanto ao EFEITO — a chamada pode ter sido
        // aplicada e só a resposta ter se perdido. É por isso que a mensagem abaixo fala em
        // confirmações e diz que a que falhou pode ou não ter valido, em vez de afirmar o dano.
        let exclusoesConfirmadas = 0;
        for (const omieItem of itensParaExcluir) {
          const codItem = omieItem?.ide?.codigo_item;
          const codItemInt = omieItem?.ide?.codigo_item_integracao;
          if (codItem || codItemInt) {
            try {
              await callOmieVendasApi(
                "produtos/pedidovenda/",
                "ExcluirItemPedido",
                {
                  codigo_pedido: codigoPedido,
                  ...(codItem ? { codigo_item: Number(codItem) } : {}),
                  ...(codItemInt ? { codigo_item_integracao: codItemInt } : {}),
                },
                editAccount,
                // throwOnTransient nas 4 mutações desta action (achado do challenge Codex 2026-09-14,
                // na entrega do guard de desconto): sem ele o rate-limit ESGOTADO devolve `null`, o
                // `try/catch` não dispara (nada foi lançado), o log abaixo mente "excluído" e a action
                // segue. Com os MESMOS SKU/quantidade/preço, uma exclusão e a inclusão correspondente
                // falhando juntas deixam o pedido do Omie INTOCADO e a assinatura final
                // (`codigo_produto:quantidade:valor_unitario`) APROVA — a edição reporta sucesso sem
                // ter mutado nada. O eixo do DESCONTO já é coberto pelas duas checagens de
                // `descontoNaLeituraDoOmie`; este é o eixo GERAL: `null` do transitório esgotado não
                // pode passar por "chamada aplicada".
                { throwOnTransient: true },
              );
              exclusoesConfirmadas++;
              console.log(`[Omie Vendas][${editAccount}] Item ${codItemInt || codItem} excluído`);
            } catch (delErr) {
              const msg = delErr instanceof Error ? delErr.message : String(delErr);
              // Estado no ERP: itens já excluídos e NENHUM item novo incluído — o pedido está com itens
              // A MENOS. O número é de exclusões CONFIRMADAS: a que falhou pode ter valido mesmo assim.
              throw new Error(
                `Falha ao excluir item existente do pedido no Omie: ${msg}. ` +
                  `O pedido no Omie pode ter ficado PARCIALMENTE alterado ` +
                  `(${exclusoesConfirmadas} de ${omieCurrentItems.length} exclusões confirmadas, a que ` +
                  `falhou pode ou não ter sido aplicada, nenhum item novo foi incluído e o cabeçalho já foi atualizado) e o registro ` +
                  `local NÃO foi gravado. Confira o pedido no Omie e NÃO re-salve sem recarregar.`,
              );
            }
          }
        }

        // Step 3b: Add each new item individually
        const newDetForPayload: Array<{ ide: Record<string, unknown>; produto: { codigo_produto: number; quantidade: number; valor_unitario: number } }> = [];

        // P1-3 (leva 7): CFOP por item do plano decidido antes do despacho — antes ia o CFOP do 1º item (ou um 5102
        // inventado) para todos.

        for (let index = 0; index < itensParaIncluir.length; index++) {
          const item = itensParaIncluir[index];
          const itemCode = getOmieItemIntegrationCode(index);
          const inclPayload: Record<string, unknown> = {
            codigo_pedido: codigoPedido,
            codigo_item_integracao: itemCode,
            codigo_produto: item.omie_codigo_produto,
            quantidade: item.quantidade,
            valor_unitario: item.valor_unitario,
            cfop: planoCfop.cfops[index],
          };

          // Mesma regra da criação (./o-que-vai-ao-omie.ts): cor E OC juntas — a cópia daqui apagava a cor
          // quando havia OC e esquecia a embalagem em ML.
          Object.assign(inclPayload, infoAdicionalItem(item, editOrdemCompra));

          try {
            // throwOnTransient: par da exclusão acima — sem ele o `null` do transitório esgotado
            // era lido como "incluído" e a assinatura final aprovava um item que nunca entrou.
            await callOmieVendasApi(
              "produtos/pedidovenda/", "IncluirItemPedido", inclPayload, editAccount,
              { throwOnTransient: true },
            );
            console.log(`[Omie Vendas][${editAccount}] Item ${index + 1} incluído: ${item.descricao}`);
          } catch (inclErr) {
            const msg = inclErr instanceof Error ? inclErr.message : String(inclErr);
            // Estado no ERP: o Step 2 já excluiu TODOS os itens antigos e só os anteriores a este
            // foram reincluídos — o pedido está com itens FALTANDO (no limite, VAZIO, e aí a próxima
            // tentativa nem passa do guard anti-duplicação: pedido sem item é estado não confiável,
            // e o conserto é no Omie). O número é de inclusões CONFIRMADAS, pela mesma ambiguidade.
            throw new Error(
              `Falha ao incluir item ${index + 1} no Omie: ${msg}. ` +
                `O pedido no Omie ficou PARCIALMENTE alterado (os itens antigos já foram excluídos e ` +
                `${index} de ${editItems.length} inclusões estão confirmadas, com a que falhou podendo ` +
                `ou não ter sido aplicada; o cabeçalho já foi atualizado) e o registro local NÃO foi gravado. Confira o pedido no Omie ` +
                `e NÃO re-salve sem recarregar.`,
            );
          }

          newDetForPayload.push({
            ide: { codigo_item_integracao: itemCode },
            produto: { codigo_produto: item.omie_codigo_produto as number, quantidade: item.quantidade, valor_unitario: item.valor_unitario },
          });
        }

        try {
          // throwOnTransient: é o TotalizarPedido que recalcula os totais do PV depois do delete+add.
          // Sem ele, o `null` do transitório esgotado — de uma chamada cujo retorno nem era lido —
          // deixava o ERP com itens novos e TOTAL velho, e a action seguia para o write-back: o número
          // que fatura ficaria divergente do que o app grava, calado. Money-path: erro explícito.
          await callOmieVendasApi(
            "produtos/pedidovenda/",
            "TotalizarPedido",
            { codigo_pedido: codigoPedido },
            editAccount,
            { throwOnTransient: true },
          );
        } catch (totErr) {
          const msg = mensagemDeErro(totErr) ?? "erro sem mensagem";
          throw new Error(
            `Falha ao totalizar o pedido no Omie: ${msg}. ` +
              `O pedido no Omie ficou PARCIALMENTE alterado (itens e cabeçalho já foram gravados, mas os ` +
              `TOTAIS podem não ter sido recalculados) e o registro local NÃO foi gravado. Confira o ` +
              `pedido no Omie e NÃO re-salve sem recarregar.`,
          );
        }

        // Carimbo da leitura final do Omie — é ele que vira `p_lido_em` no compare-and-set do
        // write-back. Tirado ANTES da chamada de propósito: carimbo mais VELHO é o lado seguro
        // (no máximo recusa esta escrita), carimbo mais NOVO poderia encobrir uma leitura alheia.
        const finalLidoEm = new Date().toISOString();
        type FinalConsulta = {
          pedido_venda_produto?: {
            det?: OmieDetalheItem[];
            total_pedido?: { valor_descontos?: unknown };
            cabecalho?: { codigo_parcela?: unknown };
          };
          det?: OmieDetalheItem[];
          total_pedido?: { valor_descontos?: unknown };
          cabecalho?: { codigo_parcela?: unknown };
        } | null;
        let finalConsultResult: FinalConsulta;
        try {
          // throwOnTransient: esta leitura é a PROVA da edição — dela saem a assinatura, a pós-checagem
          // de desconto e os `codigo_item` do espelho relacional. Sem o opt, o transitório esgotado
          // voltava `null`, `finalOmieItems` virava `[]` e a divergência era reportada como "esperado N
          // itens e recebeu 0": uma AFIRMAÇÃO sobre o pedido (que estaria vazio no ERP) fabricada a
          // partir de uma leitura que nunca chegou. Lançar aqui não abre caminho novo — os dois ramos
          // abortam antes do write-back —, só troca a mentira pela causa.
          finalConsultResult = (await callOmieVendasApi(
            "produtos/pedido/",
            "ConsultarPedido",
            { codigo_pedido: codigoPedido },
            editAccount,
            { throwOnTransient: true },
          )) as FinalConsulta;
        } catch (finalErr) {
          const msg = mensagemDeErro(finalErr) ?? "erro sem mensagem";
          // Estado no ERP: as 4 mutações PASSARAM (cada uma lança por conta própria). O que falhou foi
          // LER de volta — então não dá para afirmar que o pedido ficou como o app pediu, nem o
          // contrário. "Alterado, confirmação impossível" ≠ "não alterado".
          throw new Error(
            `Pedido ALTERADO no Omie, mas a leitura de confirmação falhou: ${msg}. ` +
              `Não foi possível verificar como o pedido ficou no Omie e o registro local NÃO foi ` +
              `gravado — o pedido pode estar PARCIALMENTE alterado. Confira o pedido no Omie e NÃO ` +
              `re-salve sem recarregar.`,
          );
        }
        const finalOmieItems: OmieDetalheItem[] = finalConsultResult?.pedido_venda_produto?.det
          || finalConsultResult?.det
          || [];
        const finalTotalPedido = finalConsultResult?.pedido_venda_produto?.total_pedido
          ?? finalConsultResult?.total_pedido
          ?? null;
        // Leitura final ilegível (quantidade booleana, preço nulo) NÃO vira assinatura igual — `Number(true)` = 1
        // (Codex, diff da leva 11). O Omie já foi mutado: erro → a posse despachada sai divergente.
        if (!itensVivosLegiveis(finalOmieItems)) {
          throw new Error(
            "Pedido ALTERADO no Omie, mas a leitura de confirmação veio com itens ilegíveis (sem código, quantidade ou preço). " +
              "O registro local NÃO foi gravado. Confira o pedido no Omie e NÃO re-salve sem recarregar.",
          );
        }
        const expectedSignature = buildExpectedSignature(editItems);
        const omieSignature = buildOmieSignature(finalOmieItems);

        console.log(
          `[Omie Vendas][${editAccount}] Validação final do pedido ${codigoPedido}: esperado=${editItems.length}, omie=${finalOmieItems.length}`,
        );

        if (finalOmieItems.length !== editItems.length || expectedSignature !== omieSignature) {
          console.error(
            `[Omie Vendas][${editAccount}] Divergência após alteração. esperado=${expectedSignature} omie=${omieSignature}`,
          );
          throw new Error(
            `Omie não confirmou a substituição completa dos itens do pedido (esperado ${editItems.length} itens e recebeu ${finalOmieItems.length}).`,
          );
        }

        // #4427: a releitura confere também o PRAZO. A assinatura acima é cega a cabeçalho — numa edição só de prazo o
        // Omie podia gravar outra parcela e o app confirmaria a pedida (o cupom/print leem `cabecalho.codigo_parcela`).
        // Mesmo drift de shape do det (aninhado ou no topo). O Omie já foi mutado: lançar → posse divergente.
        const parcelaNaReleitura = vereditoParcelaReleitura({
          enviada: editParcelaEnvio,
          relida: finalConsultResult?.pedido_venda_produto?.cabecalho?.codigo_parcela
            ?? finalConsultResult?.cabecalho?.codigo_parcela,
        });
        if (!parcelaNaReleitura.confirmada) {
          console.error(
            `[Omie Vendas][${editAccount}] ${parcelaNaReleitura.ramo} no pedido ${codigoPedido}: enviada=${editParcelaEnvio}`,
          );
          throw new Error(parcelaNaReleitura.motivo);
        }

        // Pós-condição do write-back: a RPC grava `discount: 0` e total bruto porque o contrato diz que a edição
        // termina SEM desconto. A assinatura acima é cega a desconto, então confere aqui, com a mesma régua de
        // presença do guard. Acusar é o Omie contradizendo o contrato — reaplicou desconto sozinho, ou uma
        // exclusão/inclusão voltou `null` por transitório esgotado e o item descontado ficou (achado do
        // challenge Codex). O Omie JÁ foi mutado: gravar o bruto local registraria um número que o ERP
        // desmente, então ERRO explícito, como a falha do write-back abaixo.
        const descontoNaLeituraFinal = descontoNaLeituraDoOmie({ det: finalOmieItems, total_pedido: finalTotalPedido });
        if (descontoNaLeituraFinal.acusado) {
          console.error(
            `[Omie Vendas][${editAccount}] Desconto na leitura final do pedido ${codigoPedido}: ${JSON.stringify(descontoNaLeituraFinal)}`,
          );
          throw new Error(
            `Omie ATUALIZADO, mas a leitura final do pedido mostra desconto que a edição não envia ` +
              `(${descontoNaLeituraFinal.itens.length} item(ns)${descontoNaLeituraFinal.capa ? " e a capa" : ""}) — ` +
              `o registro local NÃO foi gravado. Confira o pedido no Omie e NÃO re-salve sem recarregar.`,
          );
        }

        // Só cabeçalho: o det do espelho é o que o Omie tem (as linhas não foram recriadas).
        if (soCabecalho) {
          for (const oi of finalOmieItems) {
            newDetForPayload.push({
              ide: { ...(oi?.ide ?? {}) },
              produto: {
                codigo_produto: Number(oi?.produto?.codigo_produto),
                quantidade: Number(oi?.produto?.quantidade),
                valor_unitario: Number(oi?.produto?.valor_unitario),
              },
            });
          }
        }
        const editPayload: Record<string, unknown> = {
          // `codigo_cliente` = o vivo, já provado igual à âncora: sem ele o payload regravado perdia a âncora
          // e a PRÓXIMA edição seria recusada por "sem registro do cliente".
          cabecalho: { ...editCabecalho, codigo_cliente: omieCodigoClienteEdit }, frete: editFrete, det: newDetForPayload,
          observacoes: { obs_venda: obsEnvioEdit }, informacoes_adicionais: editInfoAdic,
        };

        console.log(`[Omie Vendas][${editAccount}] Pedido atualizado: ${editItems.length} itens`);
        const editResult = {
          descricao_status: "Pedido alterado com sucesso!",
          validated: true,
          validated_items: finalOmieItems.length,
        };

        // Identidade de linha do Omie para o espelho relacional. A edição APAGOU e RECRIOU
        // todas as linhas lá, então os `codigo_item` que estavam gravados deixaram de existir.
        // Os novos vêm da consulta final, casados pelo `codigo_item_integracao` que NÓS
        // enviamos (índice+1) — casar por SKU ou pela posição da resposta erra com produto
        // repetido. Sem correspondência → null: ausente não é zero, e a reconciliação seguinte
        // ainda casa a linha por SKU. Guardar o código VELHO é que seria mentira.
        // Só cabeçalho: as linhas NÃO foram recriadas, então o `codigo_item_integracao` lá não é o índice desta tela —
        // casa por SKU quando ele aparece UMA vez no PV; repetido → null (a reconciliação seguinte casa).
        const codigoItemPorSkuUnico = new Map<number, number | null>();
        for (const oi of finalOmieItems) {
          const sku = Number(oi?.produto?.codigo_produto);
          const cod = Number(oi?.ide?.codigo_item);
          codigoItemPorSkuUnico.set(sku, codigoItemPorSkuUnico.has(sku) ? null : (Number.isInteger(cod) && cod > 0 ? cod : null));
        }
        const codigoItemPorIntegracao = new Map<number, number>();
        for (const oi of finalOmieItems) {
          const integ = Number(oi?.ide?.codigo_item_integracao);
          const cod = Number(oi?.ide?.codigo_item);
          if (Number.isInteger(integ) && integ > 0 && Number.isInteger(cod) && cod > 0) {
            codigoItemPorIntegracao.set(integ, cod);
          }
        }
        const itensRelacionais = editItemsTyped.map((item, index) => ({
          omie_codigo_produto: item.omie_codigo_produto,
          product_id: item.product_id ?? null,
          quantity: item.quantidade,
          unit_price: item.valor_unitario,
          // Espelho de `desconto: 0` no jsonb — os dois lados têm de dizer a MESMA coisa.
          discount: 0,
          omie_codigo_item: soCabecalho
            ? (codigoItemPorSkuUnico.get(Number(item.omie_codigo_produto)) ?? null)
            : (codigoItemPorIntegracao.get(getOmieItemIntegrationCode(index)) ?? null),
        }));

        // Write-back local ATÔMICO (RPC `aplicar_edicao_pedido_omie`): o front depende
        // EXCLUSIVAMENTE deste write-back (não persiste antes do gate — o baseline é sagrado).
        // Antes daqui havia um `.update()` PostgREST que gravava SÓ o cabeçalho: num pedido
        // canônico (que TEM linhas em `order_items`) as linhas ficavam na revisão VELHA enquanto
        // o jsonb e o total iam para a NOVA. Medido em 2026-09-07: 15 pedidos, 14 `faturado`,
        // R$ 27.795,25, 63 diferenças de item — e, como `fin-valor-cockpit`, `algorithm-a-audit`
        // e `_shared/apriori.ts` ancoram em `order_items`, o item não escrito virava VAZIO (não
        // erro): R$ 10.676,56 de venda faturada invisível para o money-path.
        //
        // A RPC grava as duas metades na MESMA transação, sob FOR UPDATE do pai, e confere a
        // coerência RELENDO o que gravou. `p_lido_em` é o compare-and-set: sem ele um pull que
        // leu o Omie ANTES desta edição e escreve DEPOIS reverte tudo — e reverte de forma
        // COERENTE, então nenhuma invariante de agregado pegaria a reversão.
        //
        // O tratamento de erro segue o mesmo, e pelo mesmo motivo: o Omie JÁ foi mutado quando
        // isto roda, então falha aqui = estado divergente entre os dois sistemas → ERRO
        // explícito (nunca success), para ninguém re-salvar por cima sem recarregar.
        const { data: editWb, error: editWbErr } = await supabaseAdmin.rpc("aplicar_edicao_pedido_omie", {
          p_sales_order_id: editSoId,
          p_items: updatedItemsPayload,
          p_itens: itensRelacionais,
          p_total: updatedSubtotal,
          // #17: `""` limpa (NULL); chave ausente mantém. Antes `editObs || notes` ressuscitava a antiga.
          p_notes: notasDaEdicao({
            presente: Object.prototype.hasOwnProperty.call(params, "observacao"),
            informada: editObs,
            atuais: (existingOrder as { notes?: string | null }).notes ?? null,
          }),
          p_omie_payload: editPayload,
          p_omie_response: editResult,
          p_lido_em: finalLidoEm,
          // Overload de 9 args: confere, sob FOR UPDATE, deleted_at e que ESTE token despachou a edição, e
          // conclui a tentativa na MESMA transação do write-back.
          p_token: posseEdicao.token,
        });
        // A RPC LANÇA em tudo que dá errado, então `error` cobre quase todo o espaço. O eco do
        // id é o que separa "gravou" de "respondeu qualquer coisa": sem ele, um retorno vazio
        // (RPC ausente/renomeada, assinatura trocada) passaria como sucesso. `posse: 'concluida'` prova
        // que foi o overload COM posse (o de 8 args não devolve a chave).
        const editWbEco = (editWb as { sales_order_id?: string } | null)?.sales_order_id;
        const editWbPosse = (editWb as { posse?: string } | null)?.posse;
        if (editWbErr || editWbEco !== editSoId || editWbPosse !== "concluida") {
          throw new Error(
            `Omie ATUALIZADO (${editItems.length} itens) mas o registro local falhou ` +
              `(${editWbErr?.message ?? `RPC nao confirmou o pedido (${editWbEco ?? "sem eco"})`}) — NÃO re-salve sem recarregar o pedido; ` +
              `o Omie está com a versão nova e o app com a antiga.`,
          );
        }
        posseEdicao.fase = "concluida";
        console.log(`[Omie Vendas][${editAccount}] Write-back atômico: ${JSON.stringify(editWb)}`);

        result = { success: true, omie_response: editResult };
        break;
      }

      case "resolver_divergencia_edicao": {
        // P1-1 (revisão final Fable, 2026-11-29): liberar a divergência durável RELÊ o PV e grava o recibo dele na
        // MESMA transação que encerra a tentativa (`pedido_edicao_omie_resolver_com_recibo`). Antes a liberação só
        // encerrava a tentativa: itens e total locais ficavam os de antes da edição, e o cupom e o WhatsApp saíam com
        // o valor velho. Leitura que não permite afirmar o recibo → NADA é liberado (a divergência fica).
        // Só master (a RPC confere o papel do ator); a identidade (conta, PV) vem do BANCO, nunca do request.
        const { sales_order_id: resSoId, token: resToken } = params as { sales_order_id?: unknown; token?: unknown };
        if (typeof resSoId !== "string" || !resSoId || typeof resToken !== "string" || !resToken) {
          throw new Error("Liberação recusada: pedido e token da divergência são obrigatórios.");
        }
        if (!userId) throw new Error("Liberação recusada: só um gestor (master) logado libera a divergência.");
        const { data: resOrder, error: resOrderErr } = await supabaseAdmin
          .from("sales_orders")
          .select("id, account, omie_pedido_id, items, omie_payload, deleted_at")
          .eq("id", resSoId)
          .maybeSingle();
        if (resOrderErr) throw new Error(`Liberação recusada: leitura do pedido falhou (${resOrderErr.message}).`);
        if (!resOrder) throw new Error("Liberação recusada: pedido não encontrado.");
        if (resOrder.deleted_at) throw new Error("Liberação recusada: o pedido foi excluído do app.");
        if (resOrder.account !== "oben" && resOrder.account !== "colacor") {
          throw new Error(`Liberação recusada: conta do pedido desconhecida (${String(resOrder.account)}).`);
        }
        const resAccount = resOrder.account as Account;
        const resPv = Number(resOrder.omie_pedido_id);
        if (!Number.isInteger(resPv) || resPv <= 0) throw new Error("Liberação recusada: o pedido não tem PV no Omie.");

        // Carimbo ANTES da leitura (o lado seguro do compare-and-set do write-back, como na edição).
        const resLidoEm = new Date().toISOString();
        let resConsulta: {
          pedido_venda_produto?: {
            det?: OmieDetalheItem[];
            total_pedido?: { valor_descontos?: unknown };
            cabecalho?: { codigo_parcela?: unknown };
            observacoes?: { obs_venda?: unknown };
          };
          det?: OmieDetalheItem[];
          total_pedido?: { valor_descontos?: unknown };
          cabecalho?: { codigo_parcela?: unknown };
          observacoes?: { obs_venda?: unknown };
        } | null;
        try {
          resConsulta = (await callOmieVendasApi(
            "produtos/pedido/", "ConsultarPedido", { codigo_pedido: resPv }, resAccount, { throwOnTransient: true },
          )) as typeof resConsulta;
        } catch (e) {
          throw new Error(
            `Liberação recusada: não consegui reler o pedido no Omie (${mensagemDeErro(e) ?? "erro sem mensagem"}). Nada foi liberado. ` +
              `Se o erro for de comunicação, tente de novo em instantes; se o pedido foi excluído no Omie, fale com o suporte.`,
          );
        }
        const recibo = reciboDaReleitura({
          det: (resConsulta?.pedido_venda_produto?.det || resConsulta?.det || []) as Parameters<typeof reciboDaReleitura>[0]["det"],
          totalPedido: resConsulta?.pedido_venda_produto?.total_pedido ?? resConsulta?.total_pedido ?? null,
          itensLocais: Array.isArray(resOrder.items) ? resOrder.items : [],
        });
        if (!recibo.ok) {
          result = { success: false, blocked: "releitura_incompleta", motivo: `Liberação recusada: ${recibo.motivo}` };
          break;
        }
        // Leva 9 (N1): a condição de pagamento e a observação entram no 1º AlterarPedidoVenda, ANTES dos itens — o
        // PV divergente pode estar com o prazo NOVO. Saem da MESMA releitura; sem a parcela lida, nada é liberado.
        const resCabecalho = cabecalhoDaReleitura({ consulta: resConsulta, padroesDaConta: padroesDaConta(resAccount) });
        if (!resCabecalho.ok) {
          result = { success: false, blocked: "releitura_incompleta", motivo: `Liberação recusada: ${resCabecalho.motivo}` };
          break;
        }
        // A ligação edge ↔ RPC mora em `argsDaLiberacao` (provada executando: fixtures + db/test-pedido-edicao-cabecalho.sh).
        const { data: resolucao, error: resolucaoErr } = await supabaseAdmin.rpc(
          "pedido_edicao_omie_resolver_com_recibo",
          argsDaLiberacao({
            salesOrderId: resSoId,
            token: resToken,
            ator: userId,
            recibo,
            payloadAtual: resOrder.omie_payload,
            cabecalho: resCabecalho,
            lidoEm: resLidoEm,
          }),
        );
        if (resolucaoErr) throw new Error(`Liberação recusada: ${resolucaoErr.message}`);
        result = { success: true, resolucao: desfechoDaLiberacao(resolucao), itens: recibo.itens.length, total: recibo.total };
        break;
      }

      case "excluir_pedido": {
        const { omie_pedido_id: pedidoId, sales_order_id: soId } = params;
        // Intenção da tela de orçamentos: só apaga se a linha AINDA é orçamento/rascunho (Codex P2).
        const somenteOrcamento = params.somente_orcamento === true;
        if (!soId) throw new Error("ID do pedido é obrigatório");

        // Identidade do BANCO, nunca do request (Codex 2026-10-11): conta, PID e origem vêm da linha.
        // Falha de leitura ou conta desconhecida RECUSA — o default 'oben' daqui decidia por omissão.
        const { data: orderData, error: orderErr } = await supabaseAdmin
          .from("sales_orders")
          .select("account, omie_pedido_id, hash_payload")
          .eq("id", soId)
          .maybeSingle();
        if (orderErr) throw new Error(`Exclusão recusada: leitura do pedido falhou (${orderErr.message}).`);
        if (!orderData) {
          result = { success: true }; // já não existe: exclusão idempotente
          break;
        }
        if (orderData.account !== "oben" && orderData.account !== "colacor") {
          throw new Error(`Exclusão recusada: conta do pedido desconhecida (${String(orderData.account)}).`);
        }
        const orderAccount = orderData.account as Account;
        const pidLocal = Number(orderData.omie_pedido_id) > 0 ? Number(orderData.omie_pedido_id) : null;
        if (pidLocal !== null && pedidoId && Number(pedidoId) > 0 && Number(pedidoId) !== pidLocal) {
          throw new Error(`Exclusão recusada: o PV informado (${pedidoId}) diverge do registrado (${pidLocal}). Recarregue a página.`);
        }

        // Gêmeo lido (só com PV): a prova de cancelamento — reconferida sob lock na RPC de exclusão.
        let gemeoExclusao: { presente: boolean; status: string | null } | null = null;
        if (pidLocal !== null) {
          // O app NÃO cancela no Omie (decisão 2026-10-11, ver vereditoExclusaoNoOmie): sai daqui só o
          // pedido cujo cancelamento — feito no Omie — o sync já trouxe para a linha canônica.
          const { data: canon, error: canonErr } = await supabaseAdmin
            .from("sales_orders")
            .select("status")
            .eq("account", orderAccount)
            .eq("hash_payload", `omie_${orderAccount}_${pidLocal}`)
            .maybeSingle();
          if (canonErr) throw new Error(`Exclusão recusada: não consegui ler o status do pedido no Omie (${canonErr.message}).`);
          gemeoExclusao = { presente: canon != null, status: (canon?.status as string | null | undefined) ?? null };
          const veredito = vereditoExclusaoNoOmie({
            hashPayload: (orderData.hash_payload as string | null) ?? null,
            omiePedidoId: pidLocal,
            statusCanonico: (canon?.status as string | null) ?? null,
          });
          if (!veredito.permitido) throw new Error(`Exclusão recusada: ${veredito.motivo}`);
        } else {
          // Vale para as DUAS contas (Codex 2026-10-11: Colacor sem PID apagava com PV vivo).
          // ATP 3.3 (#3): sem PID local o PV pode existir mesmo assim (o write-back falhou depois do
          // IncluirPedido). Apagar soltaria a reserva (FK SET NULL → TTL) com o PV vivo. A chave
          // PV_<id> é o registro durável do envio: TODO pedido Oben sem PID é consultado (a trilha
          // ATP não prova ausência de envio — Codex 3.3 P1). Ambiguidade RECUSA a exclusão (o front
          // desfaz o deleted_at). Nenhuma mutação no Omie aqui: PV achado ⇒ o vínculo é recuperado
          // e a exclusão recusada, com a instrução de cancelar no Omie.
          // Envio em curso (Codex 3.3 P1): a consulta antes do IncluirPedido terminar diria
          // "ausente" e o DELETE deixaria o PV nascer órfão. A janela cobre a vida de uma invocação.
          const { data: rastro, error: rastroErr } = await supabaseAdmin
            .from("atp_decisoes")
            .select("created_at")
            .eq("sales_order_id", soId)
            .order("created_at", { ascending: false })
            .limit(1);
          if (rastroErr) {
            throw new Error(`Exclusão recusada: não consegui conferir se o pedido chegou a ser enviado ao Omie (${rastroErr.message}).`);
          }
          const ultimoGate = rastro?.[0]?.created_at ? Date.parse(rastro[0].created_at as string) : null;
          if (ultimoGate !== null && Date.now() - ultimoGate < JANELA_ENVIO_EM_CURSO_MS) {
            throw new Error("Exclusão recusada: o pedido passou pela verificação de estoque há menos de 10 minutos e o envio ao Omie pode estar em andamento. Tente de novo em alguns minutos.");
          }
          const cCodIntPed = `PV_${soId}`;
          let consulta: ConsultaExclusao;
          try {
            consulta = classificarConsultaExclusao(await callOmieVendasApi(
              "produtos/pedido/", "ConsultarPedido", { codigo_pedido_integracao: cCodIntPed }, orderAccount,
              { throwOnTransient: true },
            ));
          } catch (e) {
            consulta = classificarErroConsultaExclusao(e);
          }
          // Só a ausência AFIRMADA libera o DELETE — com ou sem rastro ATP (Codex 2026-11-20, P1).
          // Antes, sem rastro a consulta indeterminada SEGUIA ("rascunho"), mas a falta de rastro não
          // prova ausência de envio (trilha que falhou junto com o write-back): o DELETE apagava a
          // linha com o PV vivo no Omie. Rascunho sai quando a resposta é uma ausência que o
          // classificador RECONHECE (EOF "Não existem registros para a página" ou fault "pedido … não
          // cadastrado/encontrado"); texto de ausência que ele não conhece também recusa — o warn
          // abaixo é o que ensina a régua o texto real do Omie.
          if (consulta.tipo === "indeterminado") {
            if (ultimoGate === null) {
              console.warn(`[Omie Vendas][${orderAccount}] exclusão sem rastro de envio: consulta de ${cCodIntPed} indeterminada (${consulta.detalhe}) — recusada`);
            }
            throw new Error(
              `Exclusão recusada: não deu para confirmar no Omie se o pedido ${cCodIntPed} existe (${consulta.detalhe}). Tente de novo em instantes.`,
            );
          }
          if (consulta.tipo === "existe") {
            // B1a (./recibo-pv.ts, exclusaoComPvAchado): sem recibo, o legado de origin/main idêntico (vincula e
            // recusa); com recibo, nunca vincula daqui — só o cancelamento comprovado, com chave, PID e cliente
            // ecoados, vira fato e libera o DELETE conferido (o trigger do recibo o aceita só com esse fato).
            const achado = consulta;
            await exclusaoComPvAchado({
              recibosDoPedido: async () => {
                const { data: recs, error: recErr } = await supabaseAdmin
                  .from("pedido_recibo_conta")
                  .select("account, chave_externa, cliente_conta, erp_id")
                  .eq("sales_order_id", soId);
                if (recErr) throw new Error(`Exclusão recusada: não consegui ler o recibo do pedido (${recErr.message}).`);
                return recs ?? [];
              },
              vincularLegado: async () => {
                const cab = (achado.consulta as { pedido_venda_produto?: { cabecalho?: { numero_pedido?: unknown } }; cabecalho?: { numero_pedido?: unknown } })
                  ?.pedido_venda_produto?.cabecalho ?? (achado.consulta as { cabecalho?: { numero_pedido?: unknown } })?.cabecalho;
                const { error: vincErr } = await supabaseAdmin.rpc("atp_confirmar_pv", {
                  p_sales_order_id: soId,
                  p_account: orderAccount,
                  p_omie_pedido_id: achado.codigoPedido,
                  p_omie_numero_pedido: String(cab?.numero_pedido ?? achado.codigoPedido),
                  p_omie_payload: null,
                  p_omie_response: { reconciled: true, consulta: achado.consulta, origem: "exclusao" },
                });
                return vincErr ? vincErr.message : null;
              },
              registrarCancelamento: async ({ chave, erpId, prova }) => {
                const { error: cancErr } = await supabaseAdmin.rpc("registrar_cancelamento_observado", {
                  p_account: orderAccount, p_chave: chave, p_erp_id: erpId, p_prova: prova, p_leitura_id: null,
                });
                if (cancErr) throw new Error(`[${cancErr.code ?? "sem código"}] ${cancErr.message}`);
              },
            }, { account: orderAccount, chave: cCodIntPed, codigoPedido: achado.codigoPedido, consulta: achado.consulta });
          }
        }

        // DELETE condicionado (migration 20261120230001): só apaga se nenhum envio reivindicou o
        // pedido nos últimos 10 min. É o ponto ATÔMICO da corrida envio × exclusão — a consulta ao
        // Omie acima pode dizer "ausente" porque o IncluirPedido ainda não gravou (Colacor não tem
        // rastro ATP); o lock de linha faz o envio e a exclusão disputarem o MESMO pedido.
        // Conferida (migration 20261127120100): sob o MESMO lock, a conta e o PV ainda são os que a prova de
        // cancelamento acima leu (o DELETE só por UUID apagaria o recibo de outro PV se a linha trocasse de
        // identidade no meio — Codex), e nenhuma edição deste pedido está reservada ou em voo.
        const { data: desfechoDel, error: delError } = await supabaseAdmin.rpc("sales_order_excluir_conferido", {
          p_sales_order_id: soId,
          p_somente_orcamento: somenteOrcamento,
          p_account: orderData.account,
          p_omie_pedido_id: orderData.omie_pedido_id ?? null,
          p_gemeo_presente: gemeoExclusao?.presente ?? null,
          p_gemeo_status: gemeoExclusao?.status ?? null,
        });
        if (delError) throw new Error(`Exclusão recusada: falha ao apagar o pedido (${delError.message}).`);
        const recusaDel = recusaDaExclusao(desfechoDel);
        if (recusaDel) throw new Error(recusaDel);

        result = { success: true };
        break;
      }

      case "sync_pedidos": {
        const maxPagesPedidos = Number(params.max_pages) || 10;
        const dateFrom = params.date_from || undefined; // DD/MM/YYYY
        const dateTo = params.date_to || undefined;     // DD/MM/YYYY

        // Modo BACKFILL (cursor + lease) — o cron de continuação */6 passa use_cursor:true.
        if (params.use_cursor === true) {
          if (!dateFrom || !dateTo) throw new Error("use_cursor exige date_from e date_to");
          const dfIso = omieDateToIso(dateFrom);
          const dtIso = omieDateToIso(dateTo);
          if (!dfIso || !dtIso) throw new Error(`Datas inválidas (esperado DD/MM/YYYY): ${dateFrom}..${dateTo}`);

          // Lease atômico CERCADO: serialização REAL (não intervalo de cron). null = outra
          // invocação viva / janela já completa / RPC ausente → sai no-op (não processa).
          const lease = await acquireVendasLease(supabaseAdmin, account, dfIso, dtIso);
          if (lease == null) {
            result = { success: true, skipped: "lease_nao_adquirido", account, date_from: dateFrom, date_to: dateTo };
            break;
          }
          try {
            const r = await syncPedidos(supabaseAdmin, lease.resumePage, maxPagesPedidos, account, dateFrom, dateTo, { df: dfIso, dt: dtIso, lease });
            // Lease PERDIDO no meio do run: a janela é de outro worker, que a fecha. Chamar o
            // finish aqui seria escrever o estado DESTE worker sobre o do dono (o banco recusaria
            // de qualquer forma — o finish é cercado —, mas nem tentar deixa o log honesto).
            const fechamento = r.leasePerdido
              ? "lease_perdido"
              : await finishVendasCursor(supabaseAdmin, account, dfIso, dtIso, lease, r.complete, r.nextPage, r.lastErrorKind);
            // Pausa por ERRO (≠ orçamento): a retomada segue igual (HTTP 200, o cursor guarda a página),
            // mas o fin_sync_log fecha 'error' com a causa — não renova o "último sucesso" do data_health.
            // fechamento "perdido": outro worker assumiu a janela DURANTE a chamada que falhou (o último
            // heartbeat ainda confirmara a posse, então r.leasePerdido=false) — a janela é dele (Codex P2).
            const erroPausa = erroDoCursorPausado({ ...r, leasePerdido: r.leasePerdido || fechamento === "perdido" });
            const corpoCursor = { success: true, use_cursor: true, resume_page: lease.resumePage, fechamento, ...r, ...(erroPausa ? { erro_pausa: erroPausa } : {}) };
            result = corpoCursor;
            if (erroPausa) {
              await completeVendaSync(supabaseAdmin, vendaLogId, corpoCursor, erroPausa);
              vendaSyncFinalized = true;
            }
          } catch (e) {
            // Erro inesperado (DB/bug) escapou do syncPedidos: LIBERA o lease preservando
            // o next_page que o heartbeat persistiu (retoma da página EM CURSO, re-faz ≤1
            // página idempotente — NÃO o run inteiro, achado Codex). Cercado: se o lease já
            // era de outro worker, o banco recusa e nada muda. Propaga p/ visibilidade.
            await releaseVendasCursor(supabaseAdmin, account, dfIso, dtIso, lease, "error");
            throw e;
          }
          break;
        }

        // Modo INCREMENTAL (rolante, sem cursor): cron 2h, start_page=1, janela today-5..today.
        // Sem cursor para retomar, parar antes do fim real (transitório esgotado, página anômala,
        // orçamento de páginas) NÃO é sucesso — 500 + fin_sync_log 'error' (./desfecho-pedidos.ts).
        const startPagePedidos = params.start_page || 1;
        const syncPedidosResult = await syncPedidos(supabaseAdmin, startPagePedidos, maxPagesPedidos, account, dateFrom, dateTo);
        const saidaPedidos = await concluirSyncPedidosIncremental(syncPedidosResult, async (corpo, erro) => {
          await completeVendaSync(supabaseAdmin, vendaLogId, corpo, erro);
          vendaSyncFinalized = true;
        });
        if (saidaPedidos.status !== 200) {
          return new Response(JSON.stringify(saidaPedidos.corpo), {
            status: saidaPedidos.status,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          });
        }
        result = saidaPedidos.corpo;
        break;
      }

      case "backfill_vendedor": {
        // BACKFILL de QUEM VENDEU (./vendedor-pedido.ts) sobre o acervo já importado. Só lê o
        // `ListarPedidos` (100/pág, SEM ConsultarCliente — ~1-2s/pág, não os ~40s do sync) e chama o
        // escritor único, que só toca o que mudou: re-rodar é seguro. Sem `date_from/date_to` pagina o
        // acervo INTEIRO da conta. Responde `proxima_pagina` (null = fim real do Omie) — o chamador
        // re-invoca com `start_page` até `completo:true`. Só cron (x-cron-secret): é escrita em massa.
        if (__auth.via !== "cron") {
          return new Response(JSON.stringify({ error: "backfill_vendedor: só cron (x-cron-secret)" }), {
            status: 403,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          });
        }
        const ORCAMENTO_MS = 100_000; // net.http_post do disparo usa timeout 150s; folga p/ a última página
        const t0Backfill = Date.now();
        const inicioBackfill = Math.max(1, Math.trunc(Number(params.start_page) || 1));
        const maxPaginasBackfill = Math.min(200, Math.max(1, Math.trunc(Number(params.max_pages) || 60)));
        const accBackfill = contadoresVendedorZerados();
        let paginaBackfill = inicioBackfill;
        let paginasLidasBackfill = 0;
        let pedidosLidosBackfill = 0;
        let fimBackfill = false;
        let paradaBackfill: string | null = null;
        while (paginasLidasBackfill < maxPaginasBackfill) {
          if (Date.now() - t0Backfill > ORCAMENTO_MS) { paradaBackfill = "orcamento_tempo"; break; }
          const paramsLista: Record<string, unknown> = { pagina: paginaBackfill, registros_por_pagina: 100, filtrar_apenas_inclusao: "N" };
          if (params.date_from) paramsLista.filtrar_por_data_de = params.date_from;
          if (params.date_to) paramsLista.filtrar_por_data_ate = params.date_to;
          let lista: OmieGenericResponse | null;
          try {
            lista = await callOmieVendasApi("produtos/pedido/", "ListarPedidos", paramsLista, account, { throwOnTransient: true });
          } catch (e) {
            const msg = (e as Error).message || "";
            // Transitório esgotado = PAUSA (retoma desta página), nunca "fim".
            if (msg.startsWith("OMIE_TRANSIENT")) { paradaBackfill = classifyOmieTransient(msg); break; }
            throw e;
          }
          const classe = classifyPedidosPage(lista, paginaBackfill);
          if (classe === "end") { fimBackfill = true; break; }
          if (classe === "anomaly") { paradaBackfill = "anomalia"; break; }
          const pedidosPagina = (lista!.pedido_venda_produto as OmiePedidoVendaProduto[] | undefined) || [];
          pedidosLidosBackfill += pedidosPagina.length;
          const falhasAntes = accBackfill.vendedor_falhas;
          await registrarVendedoresDaPagina(supabaseAdmin, account, pedidosPagina, accBackfill);
          // Escritor falhou: PARA nesta página (não avança) — retomar daqui refaz só ela.
          if (accBackfill.vendedor_falhas > falhasAntes) { paradaBackfill = "escritor_falhou"; break; }
          paginaBackfill++;
          paginasLidasBackfill++;
        }
        result = {
          success: paradaBackfill === null || paradaBackfill === "orcamento_tempo",
          account,
          start_page: inicioBackfill,
          proxima_pagina: fimBackfill ? null : paginaBackfill,
          completo: fimBackfill,
          parada: paradaBackfill,
          paginas_lidas: paginasLidasBackfill,
          pedidos_lidos: pedidosLidosBackfill,
          duracao_ms: Date.now() - t0Backfill,
          ...accBackfill,
        };
        break;
      }

      case "backfill_condicao": {
        // BACKFILL da CONDIÇÃO DE PAGAMENTO (./condicao-pedido.ts, leva 10) sobre o acervo já importado — o cupom do
        // /sales e o /sales/print imprimem o "Prazo" dela. Molde do `backfill_vendedor`: só lê o `ListarPedidos`
        // (100/pág, sem ConsultarCliente) e chama o escritor único, que só toca o que mudou — re-rodar é seguro.
        // `date_from/date_to` (dd/mm/aaaa) recortam pela data do pedido; sem eles pagina a conta INTEIRA. Responde
        // `proxima_pagina` (null = fim real do Omie): o chamador re-invoca com `start_page` até `completo:true`.
        // Só cron (x-cron-secret): é escrita em massa.
        if (__auth.via !== "cron") {
          return new Response(JSON.stringify({ error: "backfill_condicao: só cron (x-cron-secret)" }), {
            status: 403,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          });
        }
        const ORCAMENTO_COND_MS = 100_000; // net.http_post do disparo usa timeout 150s; folga p/ a última página
        const t0Cond = Date.now();
        const inicioCond = Math.max(1, Math.trunc(Number(params.start_page) || 1));
        const maxPaginasCond = Math.min(200, Math.max(1, Math.trunc(Number(params.max_pages) || 60)));
        const accCond = contadoresCondicaoZerados();
        let paginaCond = inicioCond;
        let paginasLidasCond = 0;
        let pedidosLidosCond = 0;
        let fimCond = false;
        let paradaCond: string | null = null;
        while (paginasLidasCond < maxPaginasCond) {
          if (Date.now() - t0Cond > ORCAMENTO_COND_MS) { paradaCond = "orcamento_tempo"; break; }
          const paramsListaCond: Record<string, unknown> = { pagina: paginaCond, registros_por_pagina: 100, filtrar_apenas_inclusao: "N" };
          if (params.date_from) paramsListaCond.filtrar_por_data_de = params.date_from;
          if (params.date_to) paramsListaCond.filtrar_por_data_ate = params.date_to;
          let listaCond: OmieGenericResponse | null;
          try {
            listaCond = await callOmieVendasApi("produtos/pedido/", "ListarPedidos", paramsListaCond, account, { throwOnTransient: true });
          } catch (e) {
            const msg = (e as Error).message || "";
            // Transitório esgotado = PAUSA (retoma desta página), nunca "fim".
            if (msg.startsWith("OMIE_TRANSIENT")) { paradaCond = classifyOmieTransient(msg); break; }
            throw e;
          }
          const classeCond = classifyPedidosPage(listaCond, paginaCond);
          if (classeCond === "end") { fimCond = true; break; }
          if (classeCond === "anomaly") { paradaCond = "anomalia"; break; }
          const pedidosPaginaCond = (listaCond!.pedido_venda_produto as OmiePedidoVendaProduto[] | undefined) || [];
          pedidosLidosCond += pedidosPaginaCond.length;
          const falhasAntesCond = accCond.condicao_falhas;
          await registrarCondicoesDaPagina(supabaseAdmin, account, pedidosPaginaCond, accCond);
          // Escritor falhou: PARA nesta página (não avança) — retomar daqui refaz só ela.
          if (accCond.condicao_falhas > falhasAntesCond) { paradaCond = "escritor_falhou"; break; }
          paginaCond++;
          paginasLidasCond++;
        }
        result = {
          success: paradaCond === null || paradaCond === "orcamento_tempo",
          account,
          start_page: inicioCond,
          proxima_pagina: fimCond ? null : paginaCond,
          completo: fimCond,
          parada: paradaCond,
          paginas_lidas: paginasLidasCond,
          pedidos_lidos: pedidosLidosCond,
          duracao_ms: Date.now() - t0Cond,
          ...accCond,
        };
        break;
      }

      case "reparar_orfaos_itens": {
        // Reparo dos órfãos PRESOS (pai sem itens, fora da janela do cron). A lista de
        // omie_pedido_id é calculada via psql-ro (read-only) e passada em pedido_ids.
        const pedidoIdsReparo = Array.isArray(params.pedido_ids) ? (params.pedido_ids as number[]) : [];
        if (pedidoIdsReparo.length === 0) throw new Error("reparar_orfaos_itens requer pedido_ids: number[] (omie_pedido_id dos órfãos)");
        const reparoResult = await repararOrfaosItens(supabaseAdmin, account, pedidoIdsReparo);
        result = { success: true, ...reparoResult };
        break;
      }

      case "probe_count_pedidos": {
        // SONDA read-only (Fase 2b): contagem APROXIMADA de pedidos/mês no Omie p/ achar janelas
        // sub-sincronizadas SEM semear às cegas (achado Codex — o buraco do colacor é ~5 anos).
        // NÃO escreve nada. registros_por_pagina:1 → total_de_paginas ≈ nº de pedidos (subreporta,
        // mas serve de SCREEN: 0 vs tem-dado + ordem de grandeza); a contagem EXATA vem do backfill
        // (paginar-até-vazio). Chunk por ~2-3 anos se a janela grande estourar o timeout (150s).
        const pdFrom = String(params.date_from || "");
        const pdTo = String(params.date_to || "");
        if (!/^\d{4}-\d{2}-\d{2}$/.test(pdFrom) || !/^\d{4}-\d{2}-\d{2}$/.test(pdTo)) {
          throw new Error("probe_count_pedidos requer date_from/date_to ISO 'YYYY-MM-DD'");
        }
        const janelasProbe = gerarJanelasMensais(pdFrom, pdTo);
        const probe: Array<{ mes: string; omie_aprox: number; tem_dado: boolean }> = [];
        for (const w of janelasProbe) {
          const rp = (await callOmieVendasApi(
            "produtos/pedido/",
            "ListarPedidos",
            { pagina: 1, registros_por_pagina: 1, filtrar_apenas_inclusao: "N", filtrar_por_data_de: w.de, filtrar_por_data_ate: w.ate },
            account,
            // Rate-limit/trava sem resposta LANÇA: o null viraria `omie_aprox:0, tem_dado:false` —
            // a sonda afirmando ausência sem ter consultado o Omie (revisão Codex, rodada 2).
            { throwOnTransient: true },
          )) as { total_de_paginas?: number; pedido_venda_produto?: unknown[] } | null;
          const lista = Array.isArray(rp?.pedido_venda_produto) ? (rp!.pedido_venda_produto as unknown[]) : [];
          probe.push({ mes: w.mes, omie_aprox: Number(rp?.total_de_paginas ?? 0), tem_dado: lista.length > 0 });
        }
        result = { success: true, account, meses: probe.length, probe };
        break;
      }

      case "credito_gate_probe": {
        // CANÁRIA de deploy da trava de crédito Fase 2 — NÃO escreve, NÃO chama o Omie, NÃO
        // cria PV. Prova, sobre o edge DEPLOYADO (não a `main`), duas coisas que o commit de
        // deploy não prova: (1) esta action RESPONDE → o gate subiu no MESMO build (senão viria
        // "ação desconhecida" = binário velho); (2) a RPC venda_gate_credito_grupo MORDE — para um par
        // sabidamente bloqueável ela retorna bloqueado=true. A RPC é STABLE (100% read-only), o
        // sales_order_id é sintético (sem exceção → bloqueia se o par é bloqueável). Gated por
        // authorizeCronOrStaff como toda action.
        // [P2 Codex] `codigo` é OBRIGATÓRIO: sem ele, um gate_no_ar:true sozinho daria falsa
        // tranquilidade (só provaria que a action respondeu, não a MORDIDA). E a resposta expõe
        // apenas {bloqueado, motivo} — NÃO vencido/títulos: a canária não precisa ser um oracle
        // de saldo por código arbitrário.
        const codigoProbe = Number(params.codigo) || null;
        if (!codigoProbe) {
          result = {
            success: false,
            gate_no_ar: true, // a action respondeu → o gate da Fase 2 está no build deployado
            account,
            erro: "credito_gate_probe requer `codigo` de um cliente sabidamente bloqueável (senão não prova a mordida)",
          };
          break;
        }
        // PR 1 (2026-11-20): prova o gate do GRUPO — um `codigo` cuja dívida esteja SÓ numa conta
        // irmã do grupo prova a mordida do furo fechado.
        const { data, error } = await supabaseAdmin.rpc("venda_gate_credito_grupo", {
          p_sales_order_id: crypto.randomUUID(),
          p_company: account,
          p_codigo: codigoProbe,
        });
        if (error) throw new Error(`credito_gate_probe: RPC venda_gate_credito_grupo falhou: ${error.message}`);
        const gp = data as { bloqueado?: boolean; motivo?: string } | null;
        result = {
          success: true,
          gate_no_ar: true, // a action respondeu → o gate está no build deployado
          account,
          codigo: codigoProbe,
          provado_morde: gp?.bloqueado === true, // true = a RPC bloqueou o par bloqueável (morde)
          motivo: gp?.motivo ?? null,
        };
        break;
      }

      case "identidade_probe": {
        // CANÁRIA COMPORTAMENTAL da derivação de identidade Omie por conta (P0-B) — NÃO escreve, NÃO
        // chama o Omie, NÃO cria PV, NÃO toca o DB. Roda a DECISÃO PURA `decideAccountIdentity`
        // DEPLOYADA (não a `main`) sobre fixtures fixos e compara com o esperado. Prova duas coisas que
        // o commit de deploy NÃO prova: (1) esta action RESPONDE → a derivação P0-B subiu no MESMO build
        // (senão viria "Ação desconhecida" = binário velho); (2) a tabela-verdade certa está no ar —
        // 1-dono resolve, divergência/ambiguidade/ausência fail-closam. É a contraparte-DEPLOY do guard
        // TEXTUAL (que cobre a FONTE/paridade src×edge): a probe cobre o COMPORTAMENTO deployado.
        // ⚠️ Chama a função PURA (não `deriveOmieAccountIdentity`, que busca espelho/Omie): determinística
        // e read-only. NÃO prova que o real-path usa a decisão (isso é o guard textual + paridade) —
        // prova que a DECISÃO deployada está correta. [Codex] Quebra no WRAPPER de I/O (âncora do
        // documento, query do espelho, fallback Omie, backfill, confirmação de espelho stale) fica FORA
        // por design (cobri-la exigiria tocar DB/Omie = deixaria de ser dry-run): isso é o quote OBEN
        // e2e pós-deploy. Gated por authorizeCronOrStaff como toda action.
        // Igualdade estrutural ESTÁVEL: ordena chaves em qualquer nível (os ramos de DecideResult
        // retornam chaves em ordens distintas → comparar string crua daria falso-negativo).
        const stableId = (o: unknown): string =>
          JSON.stringify(o, (_k, v) =>
            v && typeof v === "object" && !Array.isArray(v)
              ? Object.fromEntries(Object.entries(v as Record<string, unknown>).sort(([a], [b]) => a.localeCompare(b)))
              : v);
        // Cobertura COMPLETA da tabela-verdade de decideAccountIdentity (9 casos = enumeração do
        // oráculo em src/lib/omie/derive-account-identity.test.ts). [Codex] cobrir só 5 deixaria
        // um bug deployado em omie/backfill, ambiguous_omie, unsafe_integer ou supplied-equality
        // passar como ok:true — precisão>recall pede a tabela inteira.
        const fixturesId: Array<{ caso: string; input: DecideInput; expected: DecideResult }> = [
          { // caminho feliz: espelho 1-dono na conta resolve (source mirror, sem backfill)
            caso: "mirror_1_dono",
            input: { account: "oben", suppliedCodigo: null, mirrorRows: [{ omie_codigo_cliente: 123, omie_codigo_vendedor: 7, empresa_omie: "oben" }], omieMatches: null },
            expected: { ok: true, source: "mirror", codigo_cliente: 123, codigo_vendedor: 7, backfill: false },
          },
          { // advisory que CONFIRMA o derivado (supplied == derived) → ok, NÃO diverge
            caso: "supplied_confirma",
            input: { account: "oben", suppliedCodigo: 123, mirrorRows: [{ omie_codigo_cliente: 123, omie_codigo_vendedor: 7, empresa_omie: "oben" }], omieMatches: null },
            expected: { ok: true, source: "mirror", codigo_cliente: 123, codigo_vendedor: 7, backfill: false },
          },
          { // advisory divergente do derivado → fail-closed (não override) — o coração do P0-B
            caso: "divergencia_supplied",
            input: { account: "oben", suppliedCodigo: 999, mirrorRows: [{ omie_codigo_cliente: 123, omie_codigo_vendedor: 7, empresa_omie: "oben" }], omieMatches: null },
            expected: { ok: false, reason: "divergence" },
          },
          { // 2 códigos distintos na conta → não chuta (precisão>recall)
            caso: "ambiguous_mirror",
            input: { account: "oben", suppliedCodigo: null, mirrorRows: [{ omie_codigo_cliente: 123, omie_codigo_vendedor: 7, empresa_omie: "oben" }, { omie_codigo_cliente: 124, omie_codigo_vendedor: 7, empresa_omie: "oben" }], omieMatches: null },
            expected: { ok: false, reason: "ambiguous_mirror" },
          },
          { // espelho só tem linha de OUTRA conta → ignora e pede Omie (não vaza cross-conta)
            caso: "outra_conta_ignorada_pede_omie",
            input: { account: "oben", suppliedCodigo: null, mirrorRows: [{ omie_codigo_cliente: 123, omie_codigo_vendedor: 7, empresa_omie: "colacor" }], omieMatches: null },
            expected: { ok: false, needOmie: true },
          },
          { // espelho vazio + Omie 1 match → resolve por Omie COM backfill (grava o código no espelho)
            caso: "omie_1match_backfill",
            input: { account: "oben", suppliedCodigo: null, mirrorRows: [], omieMatches: [{ codigo_cliente: 200, codigo_vendedor: 7 }] },
            expected: { ok: true, source: "omie", codigo_cliente: 200, codigo_vendedor: 7, backfill: true },
          },
          { // Omie >1 match (duplicata-CNPJ) → não chuta (precisão>recall)
            caso: "ambiguous_omie",
            input: { account: "oben", suppliedCodigo: null, mirrorRows: [], omieMatches: [{ codigo_cliente: 200, codigo_vendedor: 7 }, { codigo_cliente: 201, codigo_vendedor: 7 }] },
            expected: { ok: false, reason: "ambiguous_omie" },
          },
          { // Omie confirmou ausência (0 match) → fail-closed absent (ausência ≠ zero)
            caso: "omie_ausente_absent",
            input: { account: "oben", suppliedCodigo: null, mirrorRows: [], omieMatches: [] },
            expected: { ok: false, reason: "absent" },
          },
          { // código fora do range seguro do bigint (≥ 2^53) → não vai pro Omie (fail-closed)
            caso: "unsafe_integer",
            input: { account: "oben", suppliedCodigo: null, mirrorRows: [], omieMatches: [{ codigo_cliente: Number.MAX_SAFE_INTEGER + 1, codigo_vendedor: 1 }] },
            expected: { ok: false, reason: "unsafe_integer" },
          },
        ];
        const casosId = fixturesId.map((c) => {
          const resolved = decideAccountIdentity(c.input);
          return { caso: c.caso, resolved, expected: c.expected, ok: stableId(resolved) === stableId(c.expected) };
        });
        // `contrato` é o VERSION MARKER exigido por docs/agent/deploy.md §Canárias. Sem ele esta
        // canária responde IGUAL num bundle de hoje e num de três fatias atrás: um deploy
        // integralmente velho carrega o `expected` VELHO junto, compara velho×velho e responde
        // ok:true mentindo verde (a ⚠️ #2 do guia). O nome NOMEIA a fatia que a canária verifica —
        // a tabela-verdade fail-closed do P0-B (1-dono resolve; divergência advisory×derivado,
        // ambiguidade espelho/Omie, ausência e bigint fora de range TODOS recusam).
        // ⚠️ BUMP obrigatório a cada fatia que mude essa tabela-verdade.
        // `canary: true` acompanha o `probe_no_ar` histórico porque a receita SQL do guia lê
        // `content::jsonb->'canary'`: sem o campo o verificador leria NULL e concluiria "sem canária".
        // ASSINATURA A2 (#1888): a tabela-verdade acima cobre o `decideAccountIdentity` do P0-B, e o
        // #1888 não tocou aquele bloco (0 linhas) — sem isto a canária responde IGUAL num bundle com
        // a prova positiva e num sem ela. Puro e IO-free como o resto do bloco: exercita
        // `parseIdentitySnapshot` e `aplicarProvaPositivaNoCache` DEPLOYADOS sobre fixtures, mutando
        // só Maps criados dentro do avaliador. Detalhe do desenho em `assinatura-a2.ts`.
        const assinaturaA2 = avaliarAssinaturaA2({
          parse: parseIdentitySnapshot,
          aplicar: aplicarProvaPositivaNoCache,
        });
        result = {
          success: true,
          canary: true,
          // ⚠️ BUMPADO para v3 (#2026): a fixture é a MESMA — o que mudou é a RESPOSTA, que passou
          // a ecoar `versao`. E é bump legítimo, não burocracia: sem ele um bundle PRÉ-eco responde
          // `…-v2` sem o campo, e quem verifica só o `contrato` concluiria "no ar" lendo o marcador
          // de uma fatia que não subiu. Com o bump, o `contrato` sozinho já discrimina esta fatia.
          // ⚠️ O marcador NOMEIA a fatia que a canária verifica HOJE. O `identidade-fail-closed-v1`
          // do #1922 já provava o #1888 por TRANSITIVIDADE (nasceu depois dele), mas responderia
          // idêntico antes e depois desta fatia — e é esta que instala a prova COMPORTAMENTAL do A2,
          // a única que sobrevive a um deploy em que o Lovable reinterpreta o código (#1272,
          // #1445→#1478). Bumpar aqui exige bumpar junto o gate de `edge-money-path-invariants`, a
          // tabela de `docs/agent/deploy.md` e o mapa de `_shared/sonda-versao-contrato_test.ts`.
          // v6 (2026-12-04): fatia dos escritores (follow-ups do #4426) — o gate `canaria:bump` acusou a superfície.
          contrato: "identidade-a2-client-to-user-v6",
          // O `contrato` acima nomeia a FATIA que a fixture verifica; o `versao` diz QUAL BUNDLE
          // respondeu. São papéis distintos e o `contrato` pode ficar parado de forma legítima —
          // por isso o discriminador de bundle viaja JUNTO, como na `generate-tactical-plan`:
          // quem verifica a canária lê os dois sem uma segunda chamada — MAS só enquanto a fatia for
          // edge-local: nem `contrato` nem `versao` bumpam por mudança em `_shared/`, e o `fonte`
          // (que bumpa) NÃO viaja aqui ⇒ fatia que toca `_shared/` exige a rota `{"probe":true}`
          // TAMBÉM (ver a ⚠️ dos marcadores em `docs/agent/deploy.md`). O `versao` é gateado pelo
          // `sonda:bump`, então não depende de alguém lembrar de bumpá-lo.
          versao: VERSAO,
          probe_no_ar: true, // a action respondeu → a derivação P0-B está no build deployado
          account,
          // O `ok` agregado inclui a assinatura DE PROPÓSITO: se ficasse só com a tabela do P0-B, um
          // bundle com o A2 revertido responderia `ok:true` e a receita de leitura concluiria
          // "íntegro" — o falso verde que esta fatia existe para fechar.
          ok: casosId.every((c) => c.ok) && assinaturaA2.ok,
          casos: casosId,
          contrato_a2: CONTRATO_A2,
          assinatura_a2: assinaturaA2,
        };
        break;
      }

      case "identidade_snapshot_probe": {
        // CANÁRIA DE DEPLOY da RPC omie_sync_identity_snapshot (PR-1/A1) — read-only, NÃO escreve, NÃO
        // chama o Omie. Prova que a RPC subiu no MESMO build (senão PGRST202) E que a resposta satisfaz o
        // CONTRATO (parseIdentitySnapshot valida shape/UUID/disjunção e LANÇA). NÃO prova o fail-closed
        // comportamental (doc-ambíguo=0 em prod hoje); esse é provado no PG17 semeado
        // (db/test-omie-identidade-snapshot.sh). ⚠️ success/ok refletem o DEPLOY REAL — Codex challenge PR-1:
        // success:true em PGRST202/nulls era falso-verde (typeof null==='object' + `?? {}` mascaravam).
        const { data: snapProbe, error: snapProbeErr } = await supabaseAdmin.rpc('omie_sync_identity_snapshot', { p_account: account });
        let parsedOk = false;
        let parseErro: string | null = null;
        let docsUnicos = 0;
        let ambiguos = 0;
        let clientesProvados = 0;
        let codigosRevogados = 0;
        if (!snapProbeErr) {
          try {
            const p = parseIdentitySnapshot(snapProbe);
            docsUnicos = p.docToUserMap.size;
            ambiguos = p.ambiguousDocs.size;
            // PR-2/A2: SENSOR da cobertura da prova positiva, sem escrever nada. Nasce 0 (o backfill é
            // NULL) e sobe conforme o omie-analytics-sync repovoa evidence_document_normalized — é o
            // número que decide se a fase seguinte tem sinal, em vez de "está no ar e ninguém reclamou".
            clientesProvados = p.clientToUser.size;
            codigosRevogados = p.revokedClientCodes.size;
            parsedOk = true;
          } catch (e) {
            parseErro = (e as Error).message;
          }
        }
        result = {
          success: !snapProbeErr && parsedOk, // falso em PGRST202 (deploy quebrado) OU contrato inválido
          canary: true,
          probe_no_ar: !snapProbeErr,
          account,
          ok: !snapProbeErr && parsedOk,
          docs_unicos: docsUnicos,
          ambiguos,
          clientes_provados: clientesProvados,
          codigos_revogados: codigosRevogados,
          erro: snapProbeErr?.message ?? parseErro,
        };
        break;
      }

      case "salvar_segmento_cliente": {
        const { codigo_cliente: codCliSeg, tags: clientTags, atividade: clientAtividade, segment: clientSegment } = params;
        if (!codCliSeg) throw new Error("Código do cliente é obrigatório");
        
        await supabaseAdmin.from('customer_segments').upsert({
          omie_codigo_cliente: codCliSeg,
          account,
          segment: clientSegment || null,
          tags: clientTags || [],
          atividade: clientAtividade || null,
        }, { onConflict: 'omie_codigo_cliente,account' });
        
        result = { success: true };
        break;
      }

      case "criar_ordem_producao": {
        const { sales_order_id: opSalesId, items: opItems } = params;
        if (!opSalesId || !opItems?.length) throw new Error("Dados insuficientes para criar ordem de produção");

        // Data prometida: a do item, senão a do PEDIDO LOCAL (front antigo não manda no item).
        // Leitura que falha não fabrica prazo — degrada para hoje na OP e prazo nulo, como antes.
        const { data: opSoRow, error: opSoErr } = await supabaseAdmin
          .from("sales_orders").select("ready_by_date").eq("id", opSalesId).maybeSingle();
        if (opSoErr) console.warn(`[Omie Vendas][${account}] OP sem prazo do pedido (leitura falhou): ${opSoErr.message}`);
        const prazoDoPedido = (opSoRow as { ready_by_date?: unknown } | null)?.ready_by_date;
        // Mesmo produto em duas linhas → UMA OP com a soma (o cCodIntOP é por produto). ./ordem-producao.ts
        const opProdutos = agruparItensOp(opItems as OpItemInput[], prazoDoPedido);
        const createdOPs: CreatedOP[] = [];
        // `quantidade` = a da OP agregada (soma das linhas) — a conferência no Omie é por esse total (3ª rodada do Codex).
        const desfechosOp: (DesfechoOp & { descricao: string | null; quantidade?: number })[] = [];
        for (const opItem of opProdutos) {
          const descricaoOp = opItem.descricao || opItem.codigo || null;
          // Determinística por (sales_order, produto) → o Omie dedup o re-fire da OP.
          // Últimos 12 chars do UUID (não o inteiro): mantém a chave curta — o limite do
          // cCodIntOP no Omie não é confirmado e a chave precisa caber com folga (~16+N chars).
          const chaveOp = opItem.omie_codigo_produto ? `OP_${opSalesId.slice(-12)}_${opItem.omie_codigo_produto}` : null;
          const opPayload = {
            cCodIntOP: chaveOp,
            nCodProd: opItem.omie_codigo_produto,
            nQtde: opItem.quantidade,
            // Previsão da PRODUÇÃO = a data prometida ao cliente (já resolvida com o prazo do pedido no
            // agrupamento e gravada em production_orders.ready_by_date abaixo); sem ela, hoje. ./o-que-vai-ao-omie.ts.
            dDtPrevisao: previsaoOrdemProducao(opItem.ready_by_date, hojeSP()),
            cObservacao: `Gerado automaticamente via App - Pedido ${opSalesId.substring(0, 8)}`,
          };

          if (opItem.invalido) {
            // Nem foi ao Omie: sem linha local executável (uma linha `pending` com a soma parcial ofereceria
            // "Iniciar Produção" da quantidade errada — 2ª rodada do Codex). O vendedor vê a falha por produto.
            console.error(`[Omie Vendas][${account}] OP não enviada (${opItem.invalido}):`, descricaoOp);
            desfechosOp.push({ status: "falhou", tipo: "invalido", motivo: opItem.invalido, chave: null, descricao: descricaoOp });
            continue;
          }

          let omieOrdemId: number | null = null;
          let omieOrdemNumero: string | null = null;
          let motivoFalha: string | null = null;
          try {
            const opResult = await callOmieVendasApi(
              "manufatura/ordemproducao/",
              "IncluirOrdemProducao",
              opPayload,
              account
            );
            const lida = lerRespostaOp(opResult);
            if (lida) {
              omieOrdemId = lida.id;
              omieOrdemNumero = lida.numero;
              console.log(`[Omie Vendas][${account}] OP criada: ${rotuloOp(lida.id, lida.numero)}`);
            } else {
              motivoFalha = "o Omie respondeu sem o id da OP";
            }
          } catch (opErr) {
            // Recusa OU resultado indeterminado (timeout depois de gravar): o front manda conferir no Omie.
            console.error(`[Omie Vendas][${account}] IncluirOrdemProducao falhou (erro completo):`, opErr);
            motivoFalha = motivoDaFalhaOp(opErr);
          }
          if (motivoFalha) console.error(`[Omie Vendas][${account}] Erro ao criar OP:`, motivoFalha);

          // Linha local, mesmo sem OP confirmada no Omie: a produção vê o item (comportamento de antes).
          const { data: insertedOP, error: insErr } = await supabaseAdmin.from("production_orders").insert({
            sales_order_id: opSalesId,
            product_id: opItem.product_id || null,
            product_codigo: opItem.codigo || null,
            product_descricao: opItem.descricao || null,
            quantidade: opItem.quantidade,
            unidade: opItem.unidade || 'UN',
            status: 'pending',
            omie_ordem_producao_id: omieOrdemId,
            omie_ordem_numero: omieOrdemNumero,
            assigned_to: opItem.assigned_to || null,
            ready_by_date: opItem.ready_by_date || null,
            account,
            created_by: userId,
          }).select('id').single();

          if (motivoFalha) {
            desfechosOp.push({
              status: "falhou", tipo: "indeterminado", motivo: motivoFalha, chave: chaveOp, descricao: descricaoOp,
              quantidade: opItem.quantidade,
            });
          } else if (insErr) {
            // A OP EXISTE no Omie, mas o app não a guardou: diz qual é, para ninguém criar outra à mão.
            desfechosOp.push({
              status: "falhou",
              tipo: "sem_registro_local",
              motivo: `${rotuloOp(omieOrdemId as number, omieOrdemNumero)} existe no Omie, mas o app não confirmou o registro local (${insErr.message})`,
              chave: chaveOp,
              descricao: descricaoOp,
            });
          } else {
            desfechosOp.push({
              status: "criada", omie_ordem_id: omieOrdemId as number, omie_ordem_numero: omieOrdemNumero,
              descricao: descricaoOp,
            });
          }
          createdOPs.push({
            id: (insertedOP as { id?: string } | null)?.id, omie_ordem_id: omieOrdemId,
            omie_ordem_numero: omieOrdemNumero, descricao: opItem.descricao,
          });
        }

        // success só sem falha (antes: true incondicional). O desfecho por item vai ao front.
        const resumoOp = resumoOps(desfechosOp);
        result = { ...resumoOp, production_orders: createdOPs, desfecho: desfechosOp };
        break;
      }

      case "finalizar_ordem_producao": {
        const { production_order_id } = params;
        if (!production_order_id) throw new Error("ID da ordem de produção é obrigatório");

        const { data: poData } = await supabaseAdmin
          .from("production_orders")
          .select("*")
          .eq("id", production_order_id)
          .single();
        if (!poData) throw new Error("Ordem de produção não encontrada");

        const po = poData as { account?: string; omie_ordem_producao_id?: number | null; omie_ordem_numero?: string | null };
        const poAccount: Account = po.account === "colacor" ? "colacor" : "oben";

        // Finalize in Omie if it has an Omie ID
        if (po.omie_ordem_producao_id) {
          try {
            await callOmieVendasApi(
              "manufatura/ordemproducao/",
              "AlterarOrdemProducao",
              {
                nCodOP: po.omie_ordem_producao_id,
                cEtapa: "50", // Encerrada
              },
              poAccount
            );
            console.log(`[Omie Vendas][${poAccount}] OP ${po.omie_ordem_numero} finalizada no Omie`);
          } catch (omieErr) {
            const msg = omieErr instanceof Error ? omieErr.message : String(omieErr);
            console.warn(`[Omie Vendas][${poAccount}] Erro ao finalizar OP no Omie:`, msg);
          }
        }

        await supabaseAdmin
          .from("production_orders")
          .update({ status: "completed", completed_at: new Date().toISOString() })
          .eq("id", production_order_id);

        result = { success: true };
        break;
      }

      default:
        throw new Error(`Ação desconhecida: ${action}`);
    }

    // Recusa estruturada da edição (crédito, ATP, tint, concorrência…): é sempre ANTES do despacho → libera.
    await encerrarPosseEdicao(`a edição saiu sem concluir (${JSON.stringify((result as { blocked?: unknown } | null)?.blocked ?? null)})`);

    if (vendaLogId && !vendaSyncFinalized) {
      await completeVendaSync(supabaseAdmin, vendaLogId, result);
      vendaSyncFinalized = true;
    }

    return new Response(JSON.stringify(result), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (error) {
    console.error("[Omie Vendas] Erro:", error);
    // Erro da edição: antes do despacho libera; depois dele, a tentativa fica DIVERGENTE com o motivo.
    await encerrarPosseEdicao(mensagemDeErro(error) ?? "erro sem mensagem");
    // Finaliza o log de sync órfão como 'error' (best-effort interno → não
    // mascara nem altera a resposta 500 original).
    if (vendaLogId && !vendaSyncFinalized) {
      await completeVendaSync(
        supabaseAdmin,
        vendaLogId,
        null,
        // Exceção SEM mensagem (ex.: AbortError com message "") fechava o log como 'complete', porque o
        // completeVendaSync decide pelo texto (Codex 2026-12-13, P3). Exceção aqui é sempre erro.
        mensagemDeErro(error) ?? "erro sem mensagem",
      );
      vendaSyncFinalized = true;
    }
    return new Response(
      JSON.stringify(corpoDoErro({
        mensagem: error instanceof Error ? error.message : "Erro desconhecido",
        edicao: !emAlterarPedido ? "fora" : edicaoReservada ? "depois" : "antes",
      })),
      {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      }
    );
  }
});
