// Busca de cliente no Omie (modo texto e só-imagem) — PR 3.3: com teto de relógio e em paralelo.
//
// Até a v1.16 eram até 3 `fetch` crus ao Omie EM SÉRIE e SEM timeout, antes do LLM: um Omie lento
// segurava a análise inteira até o kill da plataforma (~150s), e o erro virava "nenhum cliente" —
// a falha era lida como resposta. Agora cada termo é UMA tentativa pelo núcleo `enviarOmie`
// (`_shared/omie-cliente.ts`, gate M-48), sob o relógio, e o desfecho distingue:
//
//   · `ok`      — o Omie respondeu (com ou sem clientes; o EOF "não existem registros" é `ok` vazio);
//   · `falhou`  — timeout, rede, 5xx, fault: NÃO SEI. Nunca vira lista vazia (ausente ≠ zero).
//
// `consolidarBuscaOmie` leva isso ao chamador como `consultado: true | false | null`, e é o `null`
// (alguma consulta não respondeu) que o handler transforma em aviso ao vendedor.
//
// Módulo sem import remoto: a suíte de edge roda `--no-remote`.
import { enviarOmie, fimDePaginacao } from "../_shared/omie-cliente.ts";
import { mensagemDeErro } from "../_shared/erro-mensagem.ts";

/** O tipo do núcleo não é exportado; derivá-lo evita tocar o `_shared` (cuja mudança pede deploy de outras edges). */
type CredenciaisOmie = Parameters<typeof enviarOmie>[0]["credenciais"];

export const URL_CLIENTES_OMIE = "https://app.omie.com.br/api/v1/geral/clientes/";
/** Teto de relógio de UMA busca de cliente — a análise espera no máximo isto pelo Omie. */
export const TIMEOUT_BUSCA_CLIENTE_OMIE_MS = 8_000;
/** Termos do nome que vão ao Omie (API externa com cota): os 3 primeiros, como na v1.16. */
export const MAX_TERMOS_OMIE = 3;

export interface ClienteOmieCadastro {
  codigo_cliente_omie?: number;
  nome_fantasia?: string;
  razao_social?: string;
  cnpj_cpf?: string;
  cidade?: string;
  estado?: string;
}

export type DesfechoBuscaOmie =
  | { tipo: "ok"; clientes: ClienteOmieCadastro[] }
  | { tipo: "falhou"; motivo: string };

export interface OpcoesBuscaOmie {
  credenciais: CredenciaisOmie;
  /** Cancelamento do chamador (o vendedor desistiu da análise). */
  sinal?: AbortSignal;
  timeoutMs?: number;
  fetchImpl?: typeof fetch;
  agora?: () => number;
}

export async function buscarClienteOmie(termo: string, o: OpcoesBuscaOmie): Promise<DesfechoBuscaOmie> {
  const agora = o.agora ?? Date.now;
  const timeoutMs = o.timeoutMs ?? TIMEOUT_BUSCA_CLIENTE_OMIE_MS;
  try {
    const r = await enviarOmie({
      url: URL_CLIENTES_OMIE,
      metodo: "ListarClientes",
      param: { pagina: 1, registros_por_pagina: 10, clientesFiltro: { nome_fantasia: termo } },
      credenciais: o.credenciais,
    }, {
      conta: "oben",
      deadline: agora() + timeoutMs,
      tetoPorRequestMs: timeoutMs,
      sinalExtra: o.sinal,
      fetchImpl: o.fetchImpl,
      agora: o.agora,
      // A busca é interativa e curta: o piso padrão do núcleo é pensado para sync em lote. Metade do
      // teto, no máximo 2s: piso IGUAL ao teto não deixa folga, e 1ms entre calcular o deadline e o
      // núcleo conferi-lo transformava a chamada em "sem tempo viável" antes de sair (medido na suíte).
      minimoMs: Math.min(Math.floor(timeoutMs / 2), 2_000),
    });
    if (fimDePaginacao(r)) return { tipo: "ok", clientes: [] };
    if (!r.ok || r.faultstring !== null || r.corpo === null) {
      return { tipo: "falhou", motivo: r.faultstring ?? `HTTP ${r.status}` };
    }
    const lista = r.corpo.clientes_cadastro;
    if (lista === undefined) return { tipo: "ok", clientes: [] };
    if (!Array.isArray(lista)) return { tipo: "falhou", motivo: "clientes_cadastro malformado" };
    return { tipo: "ok", clientes: lista as ClienteOmieCadastro[] };
  } catch (e) {
    return { tipo: "falhou", motivo: mensagemDeErro(e) ?? "erro sem mensagem" };
  }
}

export interface BuscaOmieConsolidada {
  clientes: ClienteOmieCadastro[];
  /**
   * `true` = todas as consultas responderam · `false` = nenhuma foi feita (sem termo/credencial) ·
   * `null` = ALGUMA não respondeu: a lista pode estar incompleta e não se sabe — nunca "nenhum".
   */
  consultado: boolean | null;
  falhas: number;
}

export function consolidarBuscaOmie(desfechos: readonly DesfechoBuscaOmie[]): BuscaOmieConsolidada {
  const clientes: ClienteOmieCadastro[] = [];
  let falhas = 0;
  for (const d of desfechos) {
    if (d.tipo === "ok") clientes.push(...d.clientes);
    else falhas++;
  }
  return { clientes, consultado: desfechos.length === 0 ? false : falhas > 0 ? null : true, falhas };
}

/** Todas as buscas EM PARALELO (no máximo `MAX_TERMOS_OMIE` termos). */
export async function buscarClientesOmie(
  termos: readonly string[],
  o: OpcoesBuscaOmie | null,
): Promise<BuscaOmieConsolidada> {
  if (o === null) return { clientes: [], consultado: false, falhas: 0 };
  const alvo = termos.slice(0, MAX_TERMOS_OMIE);
  return consolidarBuscaOmie(await Promise.all(alvo.map((t) => buscarClienteOmie(t, o))));
}
