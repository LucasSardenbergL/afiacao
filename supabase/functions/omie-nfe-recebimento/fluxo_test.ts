// Testa o FLUXO REAL da efetivação (fluxo.ts + regras.ts) no runtime real (Deno), com um Omie
// SIMULADO com estado (consulta devolve o que as escritas fizeram), banco e relógio falsos.
// Roda com: bun run test:edges  (ou: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-nfe-recebimento/)
//
// Cada teste casa a MARCA do ramo (`modo`, trecho do `erro`, chamadas ao Omie, linhas do ledger) —
// nunca só "falhou". Os casos vêm do PR 1.4 (efetivação única) e da tabela de falsificação do Codex
// challenge do desenho (2026-12-15). O caso norteador é a NF Sayerlack: 54 L = 3 baldes (UN).
import { efetivarNfe, ehMotivoReceberManualObsoleto, MARCA_RECEBIDA_VISTA, type DepsEfetivacao, type LinhaLedger, type NfeRow, type Posse, type RegistroLedger } from "./fluxo.ts";
import { type ItemPretendido, confrontarComPretendidos, ARMAZENS_COM_ESCRITA, NFS_COM_ESCRITA, nfLiberadaParaEscrita, asEtapa, asNum, classificarRespostaEscrita, classificarRespostaOmie, concluirFoiPedido, credenciaisDoArmazem, type DecisaoConversao, escritaHabilitada, type ItemApp, maxTentativasDoMetodo } from "./regras.ts";
import { statusHttpEfetivacao } from "./resposta.ts";
import type { LeituraJuiz } from "./juiz.ts";

function igual(a: unknown, b: unknown, msg: string) {
  const ja = JSON.stringify(a), jb = JSON.stringify(b);
  if (ja !== jb) throw new Error(`${msg}\n  esperado: ${jb}\n  obtido:   ${ja}`);
}
function contem(s: unknown, trecho: string, msg: string) {
  if (typeof s !== "string" || !s.includes(trecho)) throw new Error(`${msg}\n  esperava conter: ${trecho}\n  obtido: ${String(s)}`);
}

const CHAVE = "42261212345678000190550010000955811000955811";
const ESCRITAS = ["AlterarRecebimento", "AlterarEtapaRecebimento", "ConcluirRecebimento"];

interface ItemOmieSim { seq: number; prod: number; qNfe: number; qRec: number | null; uNfe: string | null; uEst: string | null; ign: string; mov: string | null; local: number | null; }
interface OmieSim {
  cRecebido: string | null; cCancelada: string | null; cEtapa: string; nIdReceb: number; chave: string | null; itens: ItemOmieSim[];
}
/** `corpo`: o Omie responde 200 com ESTE corpo (P1.9 — o contrato da resposta da escrita). */
type Desfecho = { tipo: "ok" } | { tipo: "fault"; msg: string } | { tipo: "indeterminada" } | { tipo: "corpo"; corpo: unknown; aplica?: boolean } | { tipo: "nao_enviado" };
/** Trava anti-redundância do Omie SIMULADA (omie-nfe-reconcile: por MÉTODO e conta, params distintos inclusive). */
const TRAVA_MS = 60_000;

function cenario(over: {
  nfe?: Partial<NfeRow>;
  itens?: Partial<ItemApp>[];
  omie?: Partial<OmieSim>;
  omieItens?: Partial<ItemOmieSim>[];
  ledger?: RegistroLedger[];
  /** `produto_lote` por produto no cadastro do Omie (padrão "N"); `null` = campo ausente. */
  cadastro?: Record<number, string | null>;
  /** Armazéns com escrita ligada (padrão ["OB"]); "producao" = NÃO injeta (vale `ARMAZENS_COM_ESCRITA`). */
  escrita?: readonly string[] | "producao";
  /** Trava por NF (padrão `null` = sem trava); com `escrita: "producao"` e sem isto, vale `NFS_COM_ESCRITA`. */
  nfs?: readonly string[] | null;
  /** O decisor canônico de conversão HOJE (P1.10); padrão: a mesma decisão gravada no item. */
  conversaoHoje?: (item: ItemApp) => DecisaoConversao | null | "erro";
  /** Desliga a trava simulada (só para isolar um ramo que não é sobre ela). */
  semTrava?: boolean;
  /** Hipótese CONSERVADORA para ConsultarProduto: trava por método e conta (não medida — Codex 1.5-B P1.7). */
  travaProdutoPorMetodo?: boolean;
  /** A 1ª ConsultarRecebimento leva N ms em trânsito: o estado é o do INÍCIO, a resposta chega depois. */
  transitoConsulta?: number;
  /** Campos extras no topo da resposta de ConsultarRecebimento (ex.: códigos de status contraditórios). */
  consultaExtra?: () => Record<string, unknown> | null;
  /** A requisição entrou N ms antes da execução (ex.: o lock demorou) — Codex 1.5-B P1.6. */
  inicioAtras?: number;
  /** Quem chama é master (aceite de divergência). Padrão: ausente. */
  master?: boolean;
} = {}) {
  const omie: OmieSim = {
    cRecebido: "N", cCancelada: "N", cEtapa: "10", nIdReceb: 777, chave: CHAVE,
    itens: (over.omieItens ?? [{}]).map((o, i) => ({ seq: i + 1, prod: 501 + i, qNfe: 54, qRec: 3, uNfe: "L", uEst: "UN", ign: "N", mov: "N", local: 12, ...o })),
    ...over.omie,
  };
  const nfe: NfeRow & { efetivacao_lock_at: string | null; efetivacao_erro: string | null; efetivacao_epoca: number } = {
    id: "nfe-1", numero_nfe: "000955811", status: "conferido", omie_id_receb: 777, chave_acesso: CHAVE,
    efetivacao_tentativas: 0, alterar_recebimento_ok: false, alterar_etapa_ok: false, concluir_recebimento_ok: false,
    armazem: "OB", confirmacao_intencao_id: null, efetivacao_lock_at: null, efetivacao_erro: null, efetivacao_epoca: 0, ...over.nfe,
  };
  const itens: ItemApp[] = (over.itens ?? [{}]).map((a, i) => ({
    id: `it-${i + 1}`, sequencia: i + 1, produto_omie_id: 501 + i, quantidade_nfe: 54, quantidade_conferida: 3,
    quantidade_esperada: 3, status_item: "conferido", unidade_estoque: "UN", unidade_nfe: "L", conversao_status: "conhecida",
    conversao_id: `regra-${501 + i}`, conversao_evidencia: { motivo: "regra", omie: { unidade_nfe: "L", unidade_estoque: "UN" } }, ...a,
  }));
  const conversoesPedidas: { seq: number; evidencia: Record<string, unknown> }[] = [];
  let emVoo = 0;
  let transitou = false;
  let maxEmVoo = 0;
  const ledger: (LinhaLedger & { ordem: number; id: string })[] = [];
  /** Decisão PRIVADA do Concluir (espelho de `nfe_concluir_decisao`, 1.5-C2b-i §4). */
  const decisoes = new Map<string, "envio_autorizado" | "nao_enviado">();
  /** Toda posse (lock + época) que o fluxo apresentou ao banco, por método — prova "época em todo UPDATE/liberar". */
  const posses: { metodo: string; posse: Posse }[] = [];
  /** Chamadas à trégua do banco (§8), em ordem. */
  const tregua: { acao: "reservar" | "liberar"; metodo: string; param: Record<string, unknown>; chamada: string; redundant?: boolean }[] = [];
  /** Toda intenção que o fluxo TENTOU gravar (antes das guardas do banco) — prova "nem tentou o SET". */
  const tentativasIntencao: string[] = [];
  const historicoInicial: RegistroLedger[] = over.ledger ?? [];
  const chamadas: { metodo: string; param: Record<string, unknown>; t: number; deadline: number }[] = [];
  const roteiro: Record<string, Desfecho[]> = {};
  const consultaFault: string[] = [];
  /** Campos extras para o CORPO da próxima ConsultarRecebimento (ex.: S + faultstring REDUNDANT juntos). */
  const consultaComCorpo: Record<string, unknown>[] = [];
  const produtoFault: string[] = [];
  const ganchos: Record<string, () => void> = {};
  const falhas = {
    atualizar: (_p: Record<string, unknown>) => false,
    registrar: (_l: LinhaLedger) => false,
    lockPerdido: false,
    /** Leitura do histórico: lança se devolver uma mensagem; `filtrar` simula leitura truncada. */
    historico: () => null as string | null,
    filtrar: (_r: RegistroLedger) => true,
    /** GET inicial servido por RÉPLICA (1.5-C1): devolve esta visão da NF em vez da atual. */
    nfeGet: (n: NfeRow): NfeRow => n,
    /** Resposta da RPC de tentativa (1.5-C2a): permite simular corpo fora do contrato. */
    tentativaResposta: (r: { tentativa: number; efetivacao_erro: string | null }): { tentativa: number; efetivacao_erro: string | null } => r,
    /** Autorização do Concluir (§4): `erro` = o banco recusa; `perdida` = grava a decisão e a resposta se perde. */
    autorizar: "normal" as "normal" | "erro" | "perdida" | "false",
    /** RPC de não envio: `erro` = recusa; `null` = posse perdida. */
    naoEnviado: "normal" as "normal" | "erro" | "null",
    /** Trégua do banco (§8): devolve a resposta da reserva, ou "erro"; `undefined` = livre. */
    treguaReservar: (_metodo: string, _param: Record<string, unknown>): { ok: boolean; esperaMs: number } | "erro" | undefined => undefined,
    /** Liberar a trégua lança. */
    treguaLiberar: false,
    /** RPC do aceite: `perdida` = grava e a resposta se perde; `recusa` = RCB33; `null` = posse perdida. */
    aceitar: "normal" as "normal" | "perdida" | "recusa" | "null",
    /** RPC do encerramento: `perdida` = grava e a resposta se perde; `recusa` = RCB34; `null` = posse perdida. */
    encerrar: "normal" as "normal" | "perdida" | "recusa" | "null",
    /** Desde quando o Omie mostra a situação (RPC `nfe_leitura_omie_desde`); "erro" = o banco recusou. */
    desde: "2026-12-15T10:00:00+00:00" as string | null | "erro",
    /** RPC do juiz (1.5-C2b-ii): `perdida` = grava e a resposta se perde; `erro` = recusa; `null` = posse perdida. */
    juiz: "normal" as "normal" | "perdida" | "erro" | "null" | "inconclusiva" | "discorda",
  };
  const juizes: { intencaoId: string; leitura: LeituraJuiz }[] = [];
  const aceites: { justificativa: string; impressao: string; impressaoVersao: number; lido: unknown; cienteIncompleta: boolean }[] = [];
  const encerramentos: string[] = [];
  const desdes: string[] = [];
  let relogio = Date.parse("2026-12-15T12:00:00Z");
  let ordem = 0;
  let execucoes = 0;
  /** Fim da última chamada por chave da trava (`ConsultarRecebimento` = método+conta; produto = por id). */
  const trava = new Map<string, number>();
  const travado = (k: string): boolean => {
    if (over.semTrava) return false;
    const ult = trava.get(k);
    trava.set(k, relogio);
    return ult !== undefined && relogio - ult < TRAVA_MS;
  };
  const MSG_REDUNDANT = "ERROR: Consumo redundante detectado. (REDUNDANT)";

  const corpoConsulta = () => ({
    cabec: { nIdReceb: omie.nIdReceb, cEtapa: omie.cEtapa, ...(omie.chave ? { cChaveNfe: omie.chave } : {}) },
    infoCadastro: { cRecebido: omie.cRecebido, cCancelada: omie.cCancelada },
    itensRecebimento: omie.itens.map((o) => ({
      itensCabec: { nSequencia: o.seq, nIdProduto: o.prod, nQtdeNFe: o.qNfe, cUnidadeNfe: o.uNfe, cIgnorarItem: o.ign },
      itensAjustes: { nQtdeRecebida: o.qRec, cUnidade: o.uEst, cNaoGerarMovEstoque: o.mov, ...(o.local != null ? { codigo_local_estoque: o.local } : {}) },
    })),
  });

  /** Posse = lock E época (1.5-C2b-i): espelho do predicado das RPCs que escrevem. */
  const possui = (p: Posse) => nfe.efetivacao_lock_at === p.lockTs && nfe.efetivacao_epoca === p.epoca;
  /** Execução corrente = a da última `consulta_pendente` gravada (o fluxo grava antes de tudo). */
  const exec0 = (): string => String(asRecordT([...ledger].reverse().find((x) => x.operacao === "consulta_pendente")?.detalhe).execucao ?? "");
  const deps: DepsEfetivacao = {
    ...(over.escrita === "producao" ? {} : { armazensComEscrita: over.escrita ?? ["OB"], nfsComEscrita: null }),
    ...(over.nfs !== undefined ? { nfsComEscrita: over.nfs } : {}),
    ...(over.inicioAtras !== undefined ? { inicio: relogio - over.inicioAtras } : {}),
    ...(over.master !== undefined ? { autorMaster: over.master } : {}),
    omieProduto: (param, _cred, _conta, deadline) => {
      const id = param.codigo_produto as number;
      ganchos["antes:ConsultarProduto"]?.();
      chamadas.push({ metodo: "ConsultarProduto", param, t: relogio, deadline });
      if (travado(over.travaProdutoPorMetodo ? "ConsultarProduto:OB" : `produto:${id}`)) return Promise.resolve({ error: false, data: { faultstring: MSG_REDUNDANT } });
      const f = produtoFault.shift();
      if (f) return Promise.resolve({ error: false, data: { faultstring: f } });
      const cad = over.cadastro ?? {};
      const flagLote = id in cad ? cad[id] : "N";
      return Promise.resolve({ error: false, data: { codigo_produto: id, ...(flagLote != null ? { produto_lote: flagLote } : {}) } });
    },
    agora: () => new Date(relogio),
    dormir: (ms) => { relogio += ms; return Promise.resolve(); },
    credenciais: (a) => credenciaisDoArmazem(a, (n) => ({ OMIE_OBEN_APP_KEY: "k", OMIE_OBEN_APP_SECRET: "s", OMIE_COLACOR_SC_APP_KEY: "k2", OMIE_COLACOR_SC_APP_SECRET: "s2" } as Record<string, string>)[n]),
    omie: (metodo, param, _cred, _conta, deadline) => {
      ganchos[`antes:${metodo}`]?.();
      chamadas.push({ metodo, param, t: relogio, deadline });
      if (metodo === "ConsultarRecebimento") {
        if (travado("ConsultarRecebimento:OB")) return Promise.resolve({ error: false, data: { faultstring: MSG_REDUNDANT } });
        const f = consultaFault.shift();
        if (f) return Promise.resolve({ error: false, data: { faultstring: f } });
        const corpo = { ...corpoConsulta(), ...(over.consultaExtra?.() ?? {}), ...(consultaComCorpo.shift() ?? {}) };
        if (over.transitoConsulta && !transitou) { transitou = true; relogio += over.transitoConsulta; }
        return Promise.resolve({ error: false, data: corpo });
      }
      const d = roteiro[metodo]?.shift() ?? { tipo: "ok" };
      if (d.tipo === "indeterminada") {
        if (metodo === "ConcluirRecebimento") omie.cRecebido = "S"; // gravou, mas a resposta se perdeu
        return Promise.resolve({ error: true, indeterminada: true, data: { message: `${metodo}: desfecho desconhecido` } });
      }
      if (d.tipo === "fault") return Promise.resolve({ error: false, data: { faultstring: d.msg } });
      if (d.tipo === "nao_enviado") return Promise.resolve({ error: true, naoEnviado: true, data: { message: `OMIE_TRANSIENT (OB): sem tempo para chamar ${metodo} dentro do teto da chamada — a chamada NÃO foi feita` } });
      if (d.tipo === "corpo" && !d.aplica) return Promise.resolve({ error: false, data: d.corpo });
      if (metodo === "AlterarRecebimento") {
        for (const e of (param.itensRecebimentoEditar as { itensIde: { nSequencia: number }; itensAjustes: { nQtdeRecebida: number } }[])) {
          const o = omie.itens.find((x) => x.seq === e.itensIde.nSequencia);
          if (o) o.qRec = e.itensAjustes.nQtdeRecebida;
        }
      }
      if (metodo === "AlterarEtapaRecebimento") omie.cEtapa = String(param.cEtapa);
      if (metodo === "ConcluirRecebimento") { omie.cRecebido = "S"; omie.cEtapa = "80"; }
      if (d.tipo === "corpo") return Promise.resolve({ error: false, data: d.corpo });
      // Contrato real dos três métodos: { nIdReceb, cCodStatus, cDescStatus } (P1.9: eco obrigatório).
      const enviado = (param.nIdReceb ?? asRecordT(param.ide).nIdReceb) as number;
      return Promise.resolve({ error: false, data: { nIdReceb: enviado, cCodStatus: "0", cDescStatus: "Recebimento alterado com sucesso!" } });
    },
    repo: {
      reservarLock: (lockTs) => {
        // Espelho de `reservar_efetivacao_nfe`: lock E época numa instrução; a época sobe +1.
        if (nfe.efetivacao_lock_at || nfe.status === "descartado") return Promise.resolve(null);
        nfe.efetivacao_lock_at = lockTs;
        nfe.efetivacao_epoca += 1;
        return Promise.resolve(nfe.efetivacao_epoca);
      },
      liberarLock: (posse) => {
        posses.push({ metodo: "liberarLock", posse });
        if (nfe.efetivacao_lock_at === posse.lockTs && nfe.efetivacao_epoca === posse.epoca) nfe.efetivacao_lock_at = null;
        return Promise.resolve();
      },
      registrarIntencao: (posse, l) => {
        // Espelho de `registrar_intencao_escrita_nfe` (§3): posse, status, encerrada, RCB19, RCB20, status/motivo atômicos.
        posses.push({ metodo: "registrarIntencao", posse });
        tentativasIntencao.push(l.operacao);
        ganchos["intencao"]?.();
        if (falhas.lockPerdido || !possui(posse)) return Promise.resolve(null);
        if (falhas.registrar(l)) return Promise.reject(new Error("insert recusado"));
        const todos = [...historicoInicial, ...ledger];
        if (!["conferido", "falha_efetivacao", "efetivacao_parcial"].includes(nfe.status ?? "")) return Promise.reject(new Error("RCB16"));
        if (todos.some((x) => x.operacao === "retomada_encerrada")) return Promise.reject(new Error("RCB21 retomada encerrada"));
        const concluirIntencoes = todos.filter((x) => x.operacao === "concluir_recebimento" && x.fase === "intencao");
        if (l.operacao !== "concluir_recebimento" && concluirIntencoes.length > 0) return Promise.reject(new Error("RCB19 SET depois de intenção de Concluir"));
        const itens = asRecordT(l.detalhe).itens;
        if (!Array.isArray(itens) || itens.length === 0) return Promise.reject(new Error("RCB15 intenção sem itens"));
        if (l.operacao === "concluir_recebimento") {
          const ultAlterar = [...todos].reverse().find((x) => x.operacao === "alterar_recebimento" && x.fase === "intencao");
          const ord = (v: unknown) => JSON.stringify([...(v as Record<string, unknown>[])].sort((a, b) => Number(a.nSequencia) - Number(b.nSequencia)));
          if (!ultAlterar || ord(asRecordT(ultAlterar.detalhe).itens ?? []) !== ord(itens)) return Promise.reject(new Error("RCB22 Concluir ≠ Alterar"));
          // Decisão `nao_enviado` = a da tabela privada; o histórico inicial prova pelo par (id ↔ intencao_id).
          const provada = (x: { id?: string }) => decisoes.get(String(x.id)) === "nao_enviado" ||
            todos.some((r) => r.operacao === "concluir_recebimento" && r.fase === "resultado" && asRecordT(r.detalhe).nao_enviado === true && asRecordT(r.detalhe).intencao_id === x.id);
          if (concluirIntencoes.some((x) => !provada(x))) return Promise.reject(new Error("RCB20 conclusão já pedida"));
        }
        const op = l.operacao;
        const orient = op === "concluir_recebimento"
          ? 'concluir_recebimento: NÃO receba manualmente no Omie — o app pediu a conclusão desta NF; use "Já recebida no Omie?" para confirmar'
          : `${op}: NÃO receba manualmente no Omie — o app está escrevendo esta NF; se parar, use Reprocessar`;
        nfe.status = "efetivacao_parcial";
        nfe.efetivacao_erro = (nfe.efetivacao_erro ?? "").startsWith(MARCA_RECEBIDA_VISTA) ? `${MARCA_RECEBIDA_VISTA} ${orient}` : orient;
        const id = crypto.randomUUID();
        ledger.push({ ...l, id, epoca: posse.epoca, detalhe: { ...(l.detalhe ?? {}), execucao: exec0(), epoca: posse.epoca }, ordem: ordem++ });
        return Promise.resolve({ intencaoId: id, status: "efetivacao_parcial", efetivacaoErro: nfe.efetivacao_erro });
      },
      autorizarEnvioConcluir: (posse, intencaoId) => {
        posses.push({ metodo: "autorizarEnvioConcluir", posse });
        ganchos["autorizar"]?.();
        if (falhas.autorizar === "erro") return Promise.reject(new Error("autorizar_envio_concluir_nfe: recusado"));
        if (falhas.autorizar === "false") return Promise.resolve(false);
        if (!possui(posse) || decisoes.has(intencaoId)) return Promise.resolve(false);
        decisoes.set(intencaoId, "envio_autorizado");
        nfe.confirmacao_intencao_id = intencaoId; // arma na mesma transação (1.5-C2b-ii)
        if (falhas.autorizar === "perdida") return Promise.reject(new Error("fetch failed (resposta perdida depois do COMMIT)"));
        return Promise.resolve(true);
      },
      registrarConcluirNaoEnviado: (posse, tentativa, intencaoId, erro) => {
        posses.push({ metodo: "registrarConcluirNaoEnviado", posse });
        if (falhas.naoEnviado === "erro") return Promise.reject(new Error("registrar_concluir_nao_enviado_nfe: recusado"));
        if (falhas.naoEnviado === "null" || !possui(posse)) return Promise.resolve(null);
        if (decisoes.has(intencaoId)) return Promise.reject(new Error("RCB20 a intenção já tem decisão"));
        decisoes.set(intencaoId, "nao_enviado");
        const ex = exec0();
        ledger.push({ tentativa, operacao: "concluir_recebimento", sucesso: false, erro, fase: "resultado", id: crypto.randomUUID(), epoca: posse.epoca, detalhe: { nao_enviado: true, intencao_id: intencaoId, execucao: ex, epoca: posse.epoca }, ordem: ordem++ });
        const orient = "concluir_recebimento: NÃO receba manualmente no Omie — a conclusão NÃO foi enviada e o app a retoma; use Reprocessar";
        nfe.efetivacao_erro = (nfe.efetivacao_erro ?? "").startsWith(MARCA_RECEBIDA_VISTA) ? `${MARCA_RECEBIDA_VISTA} ${orient}` : orient;
        const aberta = ledger.some((x) => x.operacao === "consulta_pendente" && asRecordT(x.detalhe).execucao === ex) &&
          !ledger.some((x) => x.operacao === "consulta_resolvida" && asRecordT(x.detalhe).execucao === ex);
        if (aberta) ledger.push({ tentativa, operacao: "consulta_resolvida", sucesso: true, fase: "resultado", id: crypto.randomUUID(), epoca: posse.epoca, detalhe: { execucao: ex, epoca: posse.epoca }, ordem: ordem++ });
        ganchos["depois:naoEnviado"]?.();
        return Promise.resolve({ efetivacaoErro: nfe.efetivacao_erro, pendenciaFechada: aberta });
      },
      aceitarDivergencia: (posse, tentativa, pedido) => {
        // Espelho de `aceitar_divergencia_recebimento_nfe`: posse, evidência desta execução com a mesma impressão, atômico.
        posses.push({ metodo: "aceitarDivergencia", posse });
        if (falhas.aceitar === "null" || !possui(posse)) return Promise.resolve(null);
        if (falhas.aceitar === "recusa") return Promise.resolve({ tipo: "recusado", codigo: "RCB33", erro: "o Omie bate com o pedido" });
        const vista = ledger.some((x) => x.operacao === "omie_recebida_vista" && asRecordT(x.detalhe).execucao === exec0() && asRecordT(x.detalhe).impressao === pedido.impressao);
        if (!vista) return Promise.resolve({ tipo: "recusado", codigo: "RCB28", erro: "o Omie não foi lido nesta chamada com estes números" });
        const evid = ledger.find((x) => x.operacao === "omie_recebida_vista" && asRecordT(x.detalhe).execucao === exec0() && asRecordT(x.detalhe).impressao === pedido.impressao);
        const incompleta = asRecordT(evid?.detalhe).leitura_incompleta === true;
        if (incompleta && !pedido.cienteIncompleta) return Promise.resolve({ tipo: "recusado", codigo: "RCB29", erro: "leitura incompleta sem ciência" });
        aceites.push(pedido);
        nfe.status = "efetivado"; nfe.efetivacao_erro = null;
        ledger.push({ tentativa, operacao: "divergencia_aceita", sucesso: true, fase: "resultado", id: crypto.randomUUID(), epoca: posse.epoca, detalhe: { execucao: exec0(), epoca: posse.epoca, impressao: pedido.impressao, leitura_incompleta: incompleta, lido: JSON.parse(JSON.stringify(pedido.lido)) }, ordem: ordem++ });
        if (falhas.aceitar === "perdida") return Promise.reject(new Error("fetch failed (resposta perdida depois do COMMIT)"));
        return Promise.resolve({ tipo: "aceito", concluirSemDesfecho: true });
      },
      encerrarCancelada: (posse, tentativa, justificativa) => {
        // Espelho de `encerrar_nfe_cancelada_omie`: posse, evidência desta execução, `descartado` e ledger juntos.
        posses.push({ metodo: "encerrarCancelada", posse });
        if (falhas.encerrar === "null" || !possui(posse)) return Promise.resolve(null);
        if (falhas.encerrar === "recusa") return Promise.resolve({ tipo: "recusado", codigo: "RCB34", erro: "o Omie mostra a NF cancelada há menos de 60 minutos" });
        const vista = ledger.some((x) => x.operacao === "omie_cancelada_vista" && x.sucesso === true && asRecordT(x.detalhe).execucao === exec0() &&
          asRecordT(x.detalhe).chave === nfe.chave_acesso && asRecordT(x.detalhe).nIdReceb === nfe.omie_id_receb);
        if (!vista) return Promise.resolve({ tipo: "recusado", codigo: "RCB28", erro: "o Omie não foi lido nesta chamada" });
        encerramentos.push(justificativa);
        Object.assign(nfe, { status: "descartado", efetivacao_erro: null, confirmacao_intencao_id: null });
        ledger.push({ tentativa, operacao: "encerrada_cancelada", sucesso: true, fase: "resultado", id: crypto.randomUUID(), epoca: posse.epoca, detalhe: { execucao: exec0(), epoca: posse.epoca }, ordem: ordem++ });
        if (falhas.encerrar === "perdida") return Promise.reject(new Error("fetch failed (resposta perdida depois do COMMIT)"));
        return Promise.resolve({ tipo: "encerrada" });
      },
      leituraDesde: (situacao) => {
        desdes.push(situacao);
        return falhas.desde === "erro" ? Promise.reject(new Error("permission denied")) : Promise.resolve(falhas.desde);
      },
      treguaReservar: (_conta, metodo, param, chamada) => {
        tregua.push({ acao: "reservar", metodo, param, chamada });
        const r = falhas.treguaReservar(metodo, param);
        if (r === "erro") return Promise.reject(new Error("omie_tregua_reservar: recusado"));
        return Promise.resolve(r ?? { ok: true, esperaMs: 0 });
      },
      treguaLiberar: (_conta, metodo, param, chamada, _chamou, redundant) => {
        tregua.push({ acao: "liberar", metodo, param, chamada, redundant });
        if (falhas.treguaLiberar) return Promise.reject(new Error("omie_tregua_liberar: recusado"));
        return Promise.resolve(true);
      },
      lerNfe: () => Promise.resolve(falhas.nfeGet({ ...nfe })),
      lerItens: () => Promise.resolve(itens.map((i) => ({ ...i }))),
      resolverConfirmacao: (posse, tentativa, intencaoId, leitura) => {
        // Espelho de `resolver_confirmacao_nfe`: posse, intenção armada, evidência desta execução; grava tudo junto.
        posses.push({ metodo: "resolverConfirmacao", posse });
        juizes.push({ intencaoId, leitura });
        if (falhas.juiz === "null" || !possui(posse)) return Promise.resolve(null);
        if (falhas.juiz === "erro" || nfe.confirmacao_intencao_id !== intencaoId) return Promise.reject(new Error("RCB32"));
        if (!ledger.some((x) => x.operacao === "omie_recebida_vista" && asRecordT(x.detalhe).execucao === exec0())) return Promise.reject(new Error("RCB30"));
        if (falhas.juiz === "inconclusiva") return Promise.resolve({ desfecho: "inconclusiva", diferencas: [], inconclusivos: ["seq 1: local de estoque ausente"], efetivacaoErro: nfe.efetivacao_erro });
        if (falhas.juiz === "discorda") return Promise.resolve({ desfecho: "divergente", diferencas: ["seq 1: unidade de estoque UN ≠ UN\u00a0"], inconclusivos: [], efetivacaoErro: nfe.efetivacao_erro });
        const pedido = [...historicoInicial, ...ledger].find((x) => x.operacao === "concluir_recebimento" && x.fase === "intencao");
        const conf = confrontarComPretendidos(leitura, { nIdReceb: 777, chaveAcesso: CHAVE, pretendidos: asRecordT(pedido?.detalhe).itens as ItemPretendido[], recebido: "S" });
        if (conf.confirmado) Object.assign(nfe, { status: "efetivado", efetivacao_erro: null, confirmacao_intencao_id: null });
        else nfe.efetivacao_erro = `reconsulta: ${conf.divergencias.join(" | ")}`;
        ledger.push({ tentativa, operacao: "reconciliado", sucesso: conf.confirmado, fase: "resultado", id: crypto.randomUUID(), epoca: posse.epoca, detalhe: { execucao: exec0(), epoca: posse.epoca }, ordem: ordem++ });
        if (falhas.juiz === "perdida") return Promise.reject(new Error("fetch failed (resposta perdida depois do COMMIT)"));
        return Promise.resolve({ desfecho: conf.confirmado ? "confirmada" : "divergente", diferencas: conf.divergencias, inconclusivos: [], efetivacaoErro: nfe.efetivacao_erro });
      },
      atualizarNfe: (posse, patch, statusEsperado, erroEsperado) => {
        // Guarda RCB31: NF armada não muda de status nem ganha data de efetivação por UPDATE direto.
        if (nfe.confirmacao_intencao_id && ((patch.status !== undefined && patch.status !== nfe.status) || patch.efetivado_at !== undefined)) return Promise.reject(new Error("RCB31"));
        posses.push({ metodo: "atualizarNfe", posse });
        const lockTs = posse.epoca === nfe.efetivacao_epoca ? posse.lockTs : "época vencida";
        if (falhas.atualizar(patch)) return Promise.reject(new Error("nfe_recebimentos.update alterou 0 linhas (lock perdido?)"));
        if (statusEsperado !== undefined && nfe.status !== statusEsperado) return Promise.reject(new Error("nfe_recebimentos.update alterou 0 linhas (status mudou)"));
        if (erroEsperado !== undefined && nfe.efetivacao_erro !== erroEsperado) return Promise.reject(new Error("nfe_recebimentos.update alterou 0 linhas (motivo mudou)"));
        if (nfe.efetivacao_lock_at !== lockTs) return Promise.reject(new Error("lock perdido"));
        Object.assign(nfe, patch);
        return Promise.resolve({ efetivacao_erro: nfe.efetivacao_erro });
      },
      incrementarTentativa: (posse) => {
        // Espelho da RPC (1.5-C2b-i): `+ 1` sobre a LINHA atual, só para o dono do lock E da época.
        posses.push({ metodo: "incrementarTentativa", posse });
        if (falhas.atualizar({ efetivacao_tentativas: null })) return Promise.reject(new Error("incrementar_tentativa_efetivacao_nfe: recusado"));
        if (!possui(posse)) return Promise.reject(new Error("incrementar_tentativa_efetivacao_nfe: lock/época da NF não é desta execução"));
        nfe.efetivacao_tentativas = (nfe.efetivacao_tentativas ?? 0) + 1;
        return Promise.resolve(falhas.tentativaResposta({ tentativa: nfe.efetivacao_tentativas, efetivacao_erro: nfe.efetivacao_erro }));
      },
      registrar: (l) => {
        if (falhas.registrar(l)) return Promise.reject(new Error("insert recusado"));
        // Espelho do CHECK `ck_nfe_efetivacao_prova` e da guarda de INSERT (1.5-C2b-i §2).
        const d = asRecordT(l.detalhe);
        if (l.epoca === undefined || d.epoca !== l.epoca || typeof d.execucao !== "string") return Promise.reject(new Error("ck_nfe_efetivacao_prova: época/execução"));
        if (l.fase === "intencao") return Promise.reject(new Error("RCB05 intenção só pela RPC"));
        if (l.operacao === "retomada_encerrada") return Promise.reject(new Error("RCB05 encerramento da retomada só pela RPC do dono"));
        // Índices únicos de pendência/resolução por (NF, execução).
        if ((l.operacao === "consulta_pendente" || l.operacao === "consulta_resolvida") &&
            ledger.some((x) => x.operacao === l.operacao && asRecordT(x.detalhe).execucao === d.execucao)) {
          return Promise.reject(new Error(`duplicate key value violates unique constraint "uq_nfe_${l.operacao}_execucao"`));
        }
        if (l.operacao === "concluir_recebimento") {
          if ("nao_enviado" in d || "decisao" in d) return Promise.reject(new Error("RCB05 prova de não envio só pela RPC"));
          const alvo = [...historicoInicial, ...ledger].find((x) => x.id === d.intencao_id && x.operacao === "concluir_recebimento" && x.fase === "intencao");
          if (!alvo || asRecordT(alvo.detalhe).epoca !== l.epoca) return Promise.reject(new Error("RCB05 resultado de Concluir sem o vínculo"));
        }
        ledger.push({ ...l, id: crypto.randomUUID(), ordem: ordem++ });
        return Promise.resolve();
      },
      redecidirConversao: (item, evidencia) => {
        conversoesPedidas.push({ seq: item.sequencia, evidencia });
        emVoo++; maxEmVoo = Math.max(maxEmVoo, emVoo);
        queueMicrotask(() => { emVoo--; });
        const h = over.conversaoHoje ? over.conversaoHoje(item) : {
          status: item.conversao_status, conversaoId: item.conversao_id, quantidadeEsperada: item.quantidade_esperada, unidadeEstoque: item.unidade_estoque,
        };
        return h === "erro" ? Promise.reject(new Error("permission denied for function recebimento_resolver_conversao")) : Promise.resolve(h);
      },
      lerEstado: (lockTs) => {
        // Espelho da RPC (1.5-C1): só o dono do lock lê; a NF é a ATUAL (primário), não a do GET.
        if (nfe.efetivacao_lock_at !== lockTs) return Promise.reject(new Error("ler_estado_efetivacao_nfe: lock da NF não é desta execução"));
        const falhaHist = falhas.historico();
        if (falhaHist) return Promise.reject(new Error(falhaHist));
        const { efetivacao_lock_at: _l, efetivacao_epoca: _e, ...atual } = nfe;
        const novos = ledger.filter((l) => ["alterar_recebimento", "alterar_etapa", "concluir_recebimento", "reconciliado", "omie_recebida_vista", "consulta_pendente", "consulta_resolvida", "retomada_encerrada", "divergencia_aceita"].includes(l.operacao))
          .map((l) => ({ id: l.id, operacao: l.operacao, fase: l.fase, sucesso: l.sucesso, detalhe: l.detalhe ?? null }));
        // Pareamento como na RPC: só UUID VÁLIDO, comparação exata, pendente+resolvida da mesma execução saem.
        const todos = [...novos.reverse(), ...historicoInicial];
        const exec = (r: RegistroLedger) => asRecordT(r.detalhe).execucao;
        const uuid = (v: unknown): v is string => typeof v === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(v);
        const ids = (op: string) => new Set(todos.filter((r) => r.operacao === op).map(exec).filter(uuid));
        const pend = ids("consulta_pendente"), resol = ids("consulta_resolvida");
        const pares = new Set([...resol].filter((x) => pend.has(x)));
        const conjunto = todos.filter((r) => !(["consulta_pendente", "consulta_resolvida"].includes(r.operacao) && uuid(exec(r)) && pares.has(exec(r) as string)));
        return Promise.resolve({ nfe: atual, historico: conjunto.filter((r) => falhas.filtrar(r)) });
      },
    },
  };
  // Reexecução (Reprocessar) acontece depois: 2 min entre execuções, como um humano clicando de novo.
  const rodar = (corpo: Record<string, unknown> = { acao: "efetivar" }) => {
    if (execucoes++ > 0) relogio += 120_000;
    return efetivarNfe(corpo, nfe.id, deps);
  };
  const avancar = (ms: number) => { relogio += ms; };
  /** Execução no MESMO instante da anterior (mesmo `lockTs`): simula duas chamadas no mesmo milissegundo. */
  const rodarMesmoInstante = (corpo: Record<string, unknown> = { acao: "efetivar" }) => { execucoes++; return efetivarNfe(corpo, nfe.id, deps); };
  const escritas = () => chamadas.filter((c) => ESCRITAS.includes(c.metodo)).map((c) => c.metodo);
  return { aceites, encerramentos, desdes, juizes, omie, nfe, itens, ledger, chamadas, roteiro, consultaFault, consultaComCorpo, produtoFault, ganchos, falhas, rodar, rodarMesmoInstante, escritas, avancar, conversoesPedidas, maxEmVoo: () => maxEmVoo, relogio: () => relogio, decisoes, posses, tregua, tentativasIntencao };
}
/**
 * 1ª execução até os SETs (contrato "cadastro nesta chamada", 1.5-B 5ª rodada): a consulta decisora dos SETs
 * vem depois do cadastro e da trégua, e a do Concluir precisaria de outra trégua — não cabe na mesma chamada.
 */
async function ateOsSets(c: ReturnType<typeof cenario>) {
  const r = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "1ª execução: os dois SETs");
  igual(r.body.modo, "efetivacao_parcial", "1ª execução: parcial");
  contem(causa(r.body), "conclusão adiada", "1ª execução: o Concluir fica para o Reprocessar");
  return r;
}
/**
 * Marca do ramo na resposta: em retomada (1.5-C2b-i §6) o `erro` é a ORIENTAÇÃO (nunca "receba no Omie") e o
 * erro bruto vai em `causa`; fora da retomada, `causa` não existe e o bruto é o `erro`.
 */
function causa(body: Record<string, unknown>): unknown {
  return "causa" in body ? body.causa : body.erro;
}
/** O `detalhe` sem as chaves de coordenação (1.5-C2b-i: `execucao`/`epoca` em toda linha, `intencao_id` no resultado). */
function semCoord(d: unknown): Record<string, unknown> {
  const { execucao: _x, epoca: _e, intencao_id: _i, ...resto } = asRecordT(d);
  return resto;
}
function asRecordT(v: unknown): Record<string, unknown> {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}

Deno.test("caso norteador 1.1: 54 L = 3 UN conferidos → envia 3 (não 54), intenção antes de cada escrita, aguarda confirmação, Reprocessar efetiva", async () => {
  const c = cenario();
  await ateOsSets(c);
  const alterar = c.chamadas.find((x) => x.metodo === "AlterarRecebimento")!;
  igual(alterar.param.itensRecebimentoEditar, [{ itensIde: { nSequencia: 1, cAcao: "EDITAR" }, itensAjustes: { nQtdeRecebida: 3 } }], "payload");
  const consultas1 = c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento");
  igual(consultas1.length, 2, "1ª: consulta inicial + decisora dos SETs");
  igual(Object.keys(consultas1[1].param), ["cChaveNfe"], "decisora dos SETs pela chave");
  if (!(c.chamadas.findIndex((x) => x.metodo === "ConsultarProduto") < c.chamadas.indexOf(consultas1[1]))) {
    throw new Error("o cadastro tem de vir ANTES da consulta decisora dos SETs");
  }
  c.chamadas.length = 0;
  const r = await c.rodar();
  // 1.5-B (P1-D): sem juiz final síncrono — 2×61s não cabem no teto. Concluído no Omie, aguardando confirmação.
  igual(r.body.modo, "efetivacao_parcial", "modo");
  igual(r.body.aguardando_confirmacao, true, "marca: aguardando confirmação (não é falha)");
  contem(causa(r.body), "confirmação pendente", "mensagem");
  igual(c.escritas(), ["ConcluirRecebimento"], "2ª: só o Concluir");
  for (const op of ["alterar_recebimento", "alterar_etapa", "concluir_recebimento"]) {
    const i = c.ledger.find((l) => l.operacao === op && l.fase === "intencao");
    const res = c.ledger.find((l) => l.operacao === op && l.fase === "resultado");
    if (!i || !res || i.ordem > res.ordem) throw new Error(`intenção de ${op} não veio antes do resultado`);
    igual(i.sucesso, null, `intenção de ${op} sem desfecho`);
  }
  igual((c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "intencao")!.detalhe as Record<string, unknown>).itens,
    [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }],
    "intenção com o payload inteiro (com a premissa da conversão e o local — Codex P1-F/P0.3)");
  igual(c.nfe.status, "efetivacao_parcial", "status gravado: parcial aguardando confirmação");
  igual(c.nfe.efetivacao_lock_at, null, "lock liberado");
  const consultas = c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento");
  igual(consultas.length, 2, "consulta inicial + decisora do Concluir (a trava simulada recusaria uma 2ª dentro da trégua)");
  igual(Object.keys(consultas[1].param), ["nIdReceb"], "decisora do Concluir");
  const produto2 = c.chamadas.findIndex((x) => x.metodo === "ConsultarProduto");
  if (!(c.chamadas.indexOf(consultas[0]) < produto2 && produto2 < c.chamadas.indexOf(consultas[1]))) {
    throw new Error("2ª: consulta inicial → cadastro → decisora → Concluir");
  }
  const r2 = await c.rodar();
  igual(r2.body.modo, "reconciliado", "Reprocessar: o Omie mostra recebida e bate com a intenção");
  igual(c.nfe.status, "efetivado", "efetivada no 3º passo");
  igual(c.escritas(), ["ConcluirRecebimento"], "o Reprocessar não escreve nada");
});

Deno.test("1.1 conhecida, esperada 3, Omie agora pré-preenche 54 → recusa pela quantidade viva, zero escritas, status intacto", async () => {
  const c = cenario({ omieItens: [{ qRec: 54 }] });
  const r = await c.rodar();
  igual(r.body.modo, "recusado", "modo");
  contem(causa(r.body), "o Omie espera 54 UN, o app 3", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "recusa pré-escrita não muda o status");
  contem(c.nfe.efetivacao_erro, "cruzar_itens", "motivo gravado");
});

Deno.test("unidades SEPARADAS: itensCabec diz UN mas a unidade de estoque do Omie é L → recusa (o colapso `cUnidadeNfe ?? cUnidade` aprovaria)", async () => {
  // NF em L (= a importada) e estoque em KG: o colapso leria L como estoque e a mensagem diria "Omie L".
  const c = cenario({ omieItens: [{ qNfe: 54, qRec: 3, uNfe: "L", uEst: "KG" }] });
  const r = await c.rodar();
  contem(causa(r.body), "unidade de estoque mudou (app UN ≠ Omie KG)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("item legado (sem decisão do 1.1) → só reconcilia: recusa antes de escrever", async () => {
  const c = cenario({ itens: [{ conversao_status: null, quantidade_esperada: 54, quantidade_conferida: 54 }], omieItens: [{ qRec: 54, uEst: "UN", uNfe: "UN" }] });
  const r = await c.rodar();
  contem(causa(r.body), "antes da conversão versionada (1.1)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("contado a mais (4 conferidas, esperada 3) → recusa como divergência", async () => {
  const c = cenario({ itens: [{ quantidade_conferida: 4 }] });
  const r = await c.rodar();
  contem(causa(r.body), "conferido 4 ≠ esperado 3 — trate como divergência", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("conversão desconhecida/divergente no item → recusa, nunca fator 1", async () => {
  for (const st of ["desconhecida", "divergente", "fracionada", "nao_movimenta"]) {
    const c = cenario({ itens: [{ conversao_status: st, quantidade_esperada: null }] });
    const r = await c.rodar();
    contem(causa(r.body), `conversão "${st}"`, `marca do ramo (${st})`);
    igual(c.escritas(), [], `zero escritas (${st})`);
  }
});

Deno.test("item a mais ativo no Omie → recusa pelo conjunto", async () => {
  const c = cenario({ omieItens: [{}, { seq: 2, prod: 999 }] });
  const r = await c.rodar();
  contem(causa(r.body), "itens divergem (app 1 ≠ Omie 1,2)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("chave ausente na resposta do Omie → recusa de identidade, zero escritas", async () => {
  const c = cenario({ omie: { chave: null } });
  const r = await c.rodar();
  contem(causa(r.body), "consulta do Omie sem chave de acesso", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("NF cancelada no Omie → modo cancelada; nem escreve nem reconcilia", async () => {
  const c = cenario({ omie: { cCancelada: "S", cRecebido: "S" } });
  const r = await c.rodar();
  igual(r.body.modo, "cancelada", "modo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "status intacto");
});

Deno.test("estado do Omie sem cCancelada explícito → desconhecido, recusa", async () => {
  const c = cenario({ omie: { cCancelada: null } });
  const r = await c.rodar();
  contem(causa(r.body), "estado da NF no Omie desconhecido", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("'Já recebida no Omie?' numa NF pendente e aberta → aberta_no_omie, status NÃO vira falha", async () => {
  const c = cenario({ nfe: { status: "pendente" } });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "aberta_no_omie", "modo");
  igual(c.nfe.status, "pendente", "status intacto");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("corpo antigo sem acao numa NF já conferida → só consulta (escrever exige acao explícita)", async () => {
  const c = cenario();
  const r = await c.rodar({});
  igual(r.body.modo, "aberta_no_omie", "modo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("reconciliação às cegas só sem escrita anterior do app: pendente + Omie recebido → efetivado", async () => {
  const c = cenario({ nfe: { status: "pendente" }, omie: { cRecebido: "S", cEtapa: "80" } });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "reconciliado", "modo");
  igual(c.nfe.status, "efetivado", "status");
});

Deno.test("app pediu 3, Omie concluiu com 54 → 'Reprocessar' NÃO apaga a divergência (fica parcial)", async () => {
  const c = cenario({
    nfe: { status: "efetivacao_parcial", alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true },
    omie: { cRecebido: "S", cEtapa: "80" },
    omieItens: [{ qRec: 54 }],
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }] } }],
  });
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  contem(JSON.stringify(r.body.divergencias), "qtd recebida 54 ≠ 3", "marca do ramo");
  igual(c.nfe.status, "efetivacao_parcial", "não virou efetivado");
});

Deno.test("Alterar OK → Etapa recusada → parcial; retomada NÃO repete o Alterar e conclui", async () => {
  const c = cenario();
  c.roteiro.AlterarEtapaRecebimento = [{ tipo: "fault", msg: "Etapa inválida" }];
  const r1 = await c.rodar();
  igual(r1.body.modo, "efetivacao_parcial", "1ª: parcial");
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "1ª: parou na etapa");
  c.chamadas.length = 0;
  const r2 = await c.rodar();
  igual(c.escritas(), ["AlterarEtapaRecebimento"], "2ª: sem repetir o Alterar; o Concluir fica para a próxima");
  contem(causa(r2.body), "conclusão adiada", "2ª: adiada");
  c.chamadas.length = 0;
  const r2b = await c.rodar();
  igual(r2b.body.aguardando_confirmacao, true, "3ª: concluída, aguardando confirmação");
  igual(c.escritas(), ["ConcluirRecebimento"], "3ª: só o Concluir");
  const r3 = await c.rodar();
  igual(r3.body.modo, "reconciliado", "4ª: confirmada");
  igual(c.nfe.status, "efetivado", "efetivada");
});

Deno.test("retomada com operação DIFERENTE da intenção persistida → recusa, zero escritas", async () => {
  const c = cenario({
    nfe: { status: "efetivacao_parcial", alterar_recebimento_ok: true },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 2, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }] } }],
  });
  const r = await c.rodar();
  contem(causa(r.body), "não é a mesma que o app pediu antes", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("Concluir indeterminada → parcial; a próxima execução com o Omie ainda N/N NÃO reenvia o Concluir", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "indeterminada" }];
  await ateOsSets(c);
  const r1 = await c.rodar();
  igual(r1.body.modo, "efetivacao_parcial", "2ª: parcial (efeito possível)");
  contem(causa(r1.body), "desfecho desconhecido", "2ª: Concluir indeterminado");
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40"; // lag de propagação: o Omie ainda mostra aberta
  c.chamadas.length = 0;
  const r2 = await c.rodar();
  igual(r2.body.modo, "efetivacao_parcial", "2ª: parcial");
  contem(causa(r2.body), "conclusão anterior sem desfecho — não reenviada", "marca do ramo");
  igual(c.escritas(), [], "2ª: nenhum Concluir");
});

Deno.test("intenção órfã de Concluir (processo morreu) bloqueia o reenvio", async () => {
  const c = cenario({
    nfe: { status: "efetivacao_parcial", alterar_recebimento_ok: true, alterar_etapa_ok: true },
    omie: { cEtapa: "40" },
    ledger: [
      { operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: {} },
      { operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }] } },
    ],
  });
  const r = await c.rodar();
  contem(causa(r.body), "conclusão anterior sem desfecho", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("Alterar indeterminada → efetivacao_parcial (efeito possível), nunca falha_efetivacao", async () => {
  const c = cenario();
  c.roteiro.AlterarRecebimento = [{ tipo: "indeterminada" }];
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  igual(c.escritas(), ["AlterarRecebimento"], "parou no Alterar");
});

Deno.test("Alterar recusado pelo Omie depois da intenção → efetivacao_parcial em retomada (C2b-i: não rebaixa)", async () => {
  const c = cenario();
  c.roteiro.AlterarRecebimento = [{ tipo: "fault", msg: "Produto inválido" }];
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  igual(r.body.em_retomada, true, "em retomada");
});

Deno.test("movimento de estoque muda para S antes da conclusão → revalidação barra o Concluir", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.chamadas.length = 0;
  c.ganchos["antes:ConsultarRecebimento"] = () => {
    // o gancho roda ANTES de registrar a chamada: 1 consulta anterior = esta é a decisora do Concluir
    if (c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === 1) c.omie.itens[0].mov = "S";
  };
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  contem(causa(r.body), "movimento de estoque = S", "marca do ramo");
  igual(c.escritas(), [], "sem Concluir");
});

Deno.test("UPDATE da flag não grava depois do Alterar → estado_nao_gravado (500), para ali", async () => {
  const c = cenario();
  c.falhas.atualizar = (p) => "alterar_recebimento_ok" in p;
  const r = await c.rodar();
  igual(r.body.modo, "estado_nao_gravado", "modo");
  igual(r.http, 500, "http");
  igual(c.escritas(), ["AlterarRecebimento"], "não seguiu para a etapa");
});

Deno.test("tentativa não grava → nada vai ao Omie", async () => {
  const c = cenario();
  c.falhas.atualizar = (p) => "efetivacao_tentativas" in p;
  const r = await c.rodar();
  igual(r.http, 500, "http");
  igual(c.chamadas.length, 0, "zero chamadas ao Omie");
});

Deno.test("1.5-C2a: GET da réplica atrasado não regride o contador — a tentativa vem do primário (+1 sobre a linha)", async () => {
  const c = cenario();
  c.nfe.efetivacao_tentativas = 5;
  c.falhas.nfeGet = (n) => ({ ...n, efetivacao_tentativas: 0 }); // réplica atrasada
  await c.rodar({ acao: "reconciliar" });
  igual(c.nfe.efetivacao_tentativas, 6, "o banco sobe de 5 para 6, não volta a 1");
  const tentativas = [...new Set(c.ledger.map((l) => l.tentativa))];
  igual(tentativas, [6], "toda linha do ledger desta execução carrega a tentativa do primário");
});

Deno.test("1.5-C2a: resposta da tentativa fora do contrato (0, fracionária, NaN) → 500, nada vai ao Omie", async () => {
  for (const t of [0, 1.5, Number.NaN, -1]) {
    const c = cenario();
    c.falhas.tentativaResposta = (r) => ({ ...r, tentativa: t });
    const r = await c.rodar();
    igual(r.http, 500, `http (tentativa=${t})`);
    contem(r.body.error, "resposta sem tentativa inteira", `marca do ramo (tentativa=${t})`);
    igual(c.chamadas.length, 0, `zero chamadas ao Omie (tentativa=${t})`);
  }
});

Deno.test("intenção não grava → a escrita não sai", async () => {
  const c = cenario();
  c.falhas.registrar = (l) => l.fase === "intencao";
  const r = await c.rodar();
  igual(r.body.modo, "falha_efetivacao", "modo");
  contem(causa(r.body), "intenção não gravada — nada enviado", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("lock perdido antes de escrever → lock_perdido, zero escritas", async () => {
  const c = cenario();
  c.falhas.lockPerdido = true;
  const r = await c.rodar();
  igual(r.body.modo, "lock_perdido", "modo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("REDUNDANT na revalidação (outra execução consultou) → Concluir NÃO sai, parcial, sem rajada", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.chamadas.length = 0;
  c.ganchos["antes:ConsultarProduto"] = () => c.consultaFault.push("Consumo redundante detectado (REDUNDANT)");
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  contem(causa(r.body), "REDUNDANT", "marca do ramo");
  igual(c.escritas(), [], "sem Concluir");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 2, "sem rajada de reconsultas");
});

Deno.test("REDUNDANT na 1ª consulta → throttle 429, status intacto", async () => {
  const c = cenario();
  c.consultaFault.push("REDUNDANT");
  const r = await c.rodar();
  igual(r.body.modo, "throttle", "modo");
  igual(r.http, 429, "http");
  igual(c.nfe.status, "conferido", "status intacto");
});

// ── PR 1.5 — lote não bloqueante: a POLÍTICA do cadastro decide; escrita desligada por armazém ──

/** `nfe_recebimentos.id` da NF 000098588 (Mirka), escolhida pelo Lucas para o piloto. */
const PILOTO = "423a35dc-2f80-4547-bd5c-ec8d1df08d8b";

Deno.test("PR D produção: ARMAZENS_COM_ESCRITA é SÓ OB — nenhum outro armazém escreve no Omie", () => {
  igual([...ARMAZENS_COM_ESCRITA], ["OB"], "lista de produção");
  igual(escritaHabilitada("OB"), true, "OB ligado");
  for (const outro of ["CC", "XX", "OBX", "O", "", null, undefined]) {
    igual(escritaHabilitada(outro), false, `${String(outro)} desligado`);
  }
});

Deno.test("1.5 escrita desligada: efetivar responde escrita_desligada — zero escritas, zero cadastro, status intacto", async () => {
  const c = cenario({ escrita: [] });
  const r = await c.rodar();
  igual(r.body.modo, "escrita_desligada", "marca do ramo");
  contem(causa(r.body), "ainda desligada para o armazém OB", "motivo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarProduto").length, 0, "nem consulta o cadastro");
  igual(c.nfe.status, "conferido", "status intacto");
  contem(c.nfe.efetivacao_erro, "escrita_desligada", "motivo gravado");
});

Deno.test("1.5 escrita desligada: reconciliar NF já recebida no Omie continua funcionando", async () => {
  const c = cenario({ escrita: [], omie: { cRecebido: "S", cEtapa: "80" } });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "reconciliado", "marca do ramo");
  igual(c.nfe.status, "efetivado", "fechada pela reconciliação");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 gate ramo N: cadastro do Omie produto_lote=N → passa e grava a evidência na intenção", async () => {
  const c = cenario();
  await ateOsSets(c);
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarProduto").map((x) => x.param), [{ codigo_produto: 501 }],
    "um ConsultarProduto por produto distinto, UMA rodada por chamada");
  const r = await c.rodar();
  igual(r.body.aguardando_confirmacao, true, "passa até o Concluir");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarProduto").length, 2, "a retomada consulta o cadastro de novo, nesta chamada (P0.7)");
  const det = c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "intencao")!.detalhe as Record<string, unknown>;
  igual((det.politica_lote as Record<string, unknown>).produtos, { "501": "N" }, "evidência na intenção");
});

Deno.test("1.5 gate ramo S (cache N × Omie S): produto controla lote no Omie → recusa, zero escritas", async () => {
  const c = cenario({ cadastro: { 501: "S" } });
  const r = await c.rodar();
  igual(r.body.modo, "recusado", "modo");
  contem(causa(r.body), "controla lote no Omie", "marca do ramo S");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "status intacto (sem intenção anterior)");
  contem(c.nfe.efetivacao_erro, "politica_lote", "motivo gravado");
});

Deno.test("1.5 gate: produto_lote ausente no cadastro → recusa (ausente ≠ N)", async () => {
  const c = cenario({ cadastro: { 501: null } });
  const r = await c.rodar();
  contem(causa(r.body), "controle de lote não informado pelo Omie (ausente)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 gate: produtos distintos — o 2º com S barra a NF inteira; consulta deduplicada", async () => {
  const c = cenario({
    itens: [{}, {}, { produto_omie_id: 501 }],
    omieItens: [{}, {}, { prod: 501 }],
    cadastro: { 502: "S" },
  });
  const r = await c.rodar();
  contem(causa(r.body), "produto 502 controla lote", "marca do ramo");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarProduto").map((x) => x.param.codigo_produto), [501, 502], "sem repetir o 501");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 gate: REDUNDANT no ConsultarProduto → throttle, status intacto", async () => {
  const c = cenario();
  c.produtoFault.push("Consumo redundante detectado (REDUNDANT)");
  const r = await c.rodar();
  igual(r.body.modo, "throttle", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "status intacto");
});

Deno.test("1.5 local de estoque muda antes do Concluir → revalidação barra o Concluir (Codex P0.3)", async () => {
  const c = cenario();
  await ateOsSets(c);
  // muda DURANTE o cadastro da retomada: depois da consulta inicial, antes da decisora (Codex 1.5-B P0.1 5ª rodada)
  c.ganchos["antes:ConsultarProduto"] = () => { c.omie.itens[0].local = 99; };
  const r = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "Concluir não sai");
  contem(causa(r.body), "local de estoque 99 ≠ 12", "marca do ramo");
  igual(c.nfe.status, "efetivacao_parcial", "parcial");
});

Deno.test("1.5 unidade da NF muda antes do Concluir → a premissa da conversão cai, Concluir não sai (Codex P1-F)", async () => {
  const c = cenario();
  await ateOsSets(c);
  // muda DURANTE o cadastro da retomada: depois da consulta inicial, antes da decisora (Codex 1.5-B P0.1 5ª rodada)
  c.ganchos["antes:ConsultarProduto"] = () => { c.omie.itens[0].uNfe = "GL"; };
  const r = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "Concluir não sai");
  contem(causa(r.body), "unidade da NF GL ≠ L", "marca do ramo");
});

Deno.test("1.5 quantidade da NF muda antes do Concluir → Concluir não sai (Codex P1-F)", async () => {
  const c = cenario();
  await ateOsSets(c);
  // muda DURANTE o cadastro da retomada: depois da consulta inicial, antes da decisora (Codex 1.5-B P0.1 5ª rodada)
  c.ganchos["antes:ConsultarProduto"] = () => { c.omie.itens[0].qNfe = 36; };
  const r = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "Concluir não sai");
  contem(causa(r.body), "qtd da NF 36 ≠ 54", "marca do ramo");
});

Deno.test("1.5 Omie sem local de estoque → recusa antes de escrever", async () => {
  const c = cenario({ omieItens: [{ local: null }] });
  const r = await c.rodar();
  contem(causa(r.body), "não informou o local de estoque", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 mesma_unidade fracionada (1000,0008 UN → 1000) → recusa sem tolerância (Codex P0.6)", async () => {
  const c = cenario({
    itens: [{ conversao_status: "mesma_unidade", unidade_nfe: "UN", unidade_estoque: "UN", quantidade_nfe: 1000.0008, quantidade_esperada: 1000, quantidade_conferida: 1000 }],
    omieItens: [{ qNfe: 1000.0008, qRec: 1000.0008, uNfe: "UN", uEst: "UN" }],
  });
  const r = await c.rodar();
  contem(causa(r.body), "\"mesma_unidade\" exige NF inteira e igual", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 retomada com intenção de OUTRA conta/recebimento e mesmos itens → recusa, flags não reaproveitadas (Codex P0.4)", async () => {
  const itensInt = [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }];
  const c = cenario({
    nfe: { alterar_recebimento_ok: true, alterar_etapa_ok: true, status: "efetivacao_parcial" },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "CC", nIdReceb: 987, chave: CHAVE, itens: itensInt } }],
  });
  const r = await c.rodar();
  contem(causa(r.body), "não é a mesma que o app pediu antes", "marca do ramo");
  igual(c.escritas(), [], "nenhum Concluir para outra NF");
});

Deno.test("1.5 interromper nunca fabrica efetivado: 3 flags ligadas + recusa na retomada → efetivacao_parcial (Codex P1.6)", async () => {
  const c = cenario({
    nfe: { alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true, status: "conferido" },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [] } }],
  });
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "marca do ramo (parar)");
  igual(c.nfe.status, "efetivacao_parcial", "conferido → parcial, nunca efetivado sem o Omie confirmar");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 conclusão anterior no histórico + recusa de itens → parcial ANTES dos gates (Codex P2-A)", async () => {
  const c = cenario({
    nfe: { status: "conferido", alterar_recebimento_ok: true, alterar_etapa_ok: true },
    itens: [{ quantidade_conferida: 4 }], // os itens agora recusariam — e a conclusão anterior tem de aparecer primeiro
    ledger: [{ operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: {} }],
  });
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "marca do ramo");
  contem(causa(r.body), "conclusão anterior sem desfecho", "motivo");
  igual(c.nfe.status, "efetivacao_parcial", "status deixa de ser o de antes");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 intenção anterior (sem Concluir) + recusa antes de escrever → parcial, não o status limpo (Codex P2-A)", async () => {
  const c = cenario({
    nfe: { status: "conferido" },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: {} }],
  });
  const r = await c.rodar();
  contem(causa(r.body), "não é a mesma que o app pediu antes", "marca do ramo (intenção ilegível)");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "efetivacao_parcial", "efeito anterior conta");
});

Deno.test("PR D PRODUÇÃO sem injeção (vale ARMAZENS_COM_ESCRITA): a NF do piloto escreve — SETs, depois UM Concluir", async () => {
  const c = cenario({ escrita: "producao", nfe: { id: PILOTO } });
  await ateOsSets(c);
  const r = await c.rodar();
  igual(r.body.aguardando_confirmacao, true, "Concluir aceito aguarda confirmação");
  igual(c.escritas(), ESCRITAS, "as três escritas, uma vez cada");
});

Deno.test("PR D PRODUÇÃO sem injeção: CC → escrita_desligada, zero escritas (nem com o id do piloto)", async () => {
  const c = cenario({ escrita: "producao", nfe: { id: PILOTO, armazem: "CC" } });
  const r = await c.rodar();
  igual(r.body.modo, "escrita_desligada", "marca do ramo");
  contem(causa(r.body), "ainda desligada para o armazém CC", "motivo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "status intacto");
});

Deno.test("PR D trava do piloto: a lista de produção tem UMA NF, e a comparação é exata", () => {
  igual([...(NFS_COM_ESCRITA ?? [])], [PILOTO], "só a NF 000098588 (null = sem trava reprova aqui)");
  igual(nfLiberadaParaEscrita(PILOTO), true, "piloto");
  for (const id of ["nfe-1", PILOTO.slice(0, 8), `${PILOTO} `, "", null, undefined]) igual(nfLiberadaParaEscrita(id), false, String(id));
  igual(nfLiberadaParaEscrita(PILOTO, []), false, "lista vazia = nenhuma");
  igual(nfLiberadaParaEscrita("nfe-1", null), true, "null = sem trava");
});

Deno.test("PR D PRODUÇÃO sem injeção: OUTRA NF do OB → escrita_desligada, zero escritas, status intacto", async () => {
  // Mesmo número da NF do piloto, id diferente: o número não libera.
  const c = cenario({ escrita: "producao", nfe: { numero_nfe: "000098588" } });
  const r = await c.rodar();
  igual(r.body.modo, "escrita_desligada", "marca do ramo");
  contem(causa(r.body), "armazém OB (piloto restrito a outra NF)", "motivo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarProduto").length, 0, "nem consulta o cadastro");
  igual(c.nfe.status, "conferido", "status intacto");
  igual(c.nfe.alterar_recebimento_ok, false, "nenhuma flag");
});

Deno.test("PR D trava do piloto: o motivo gravado na outra NF é reconhecido e trocado quando o Omie a mostra recebida", async () => {
  const c = cenario({ nfs: ["outra"] });
  await c.rodar();
  contem(c.nfe.efetivacao_erro, "receba a NF no Omie", "orientação da NF fora do piloto");
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  c.falhas.atualizar = (p) => p.status === "efetivado";
  await c.rodar({ acao: "reconciliar" });
  if (/receba a NF no Omie/.test(c.nfe.efetivacao_erro ?? "")) throw new Error(`ainda orienta receber: ${c.nfe.efetivacao_erro}`);
  c.falhas.atualizar = () => false;
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "reconciliado", "recebida no Omie, a outra NF fecha normalmente");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("PR D trava do piloto vale também em RETOMADA: NF fora da lista com os SETs feitos não recebe o Concluir", async () => {
  const nfs = ["nfe-1"];
  const c = cenario({ nfs });
  await ateOsSets(c);
  nfs[0] = "outra";
  const r = await c.rodar();
  contem(causa(r.body), "(piloto restrito a outra NF) com a NF em retomada", "marca do ramo");
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "sem Concluir");
  igual(c.nfe.status, "efetivacao_parcial", "o efeito dos SETs continua contando");
});

Deno.test("PR D desligar ENTRE os SETs e o Concluir → o Concluir não sai, a NF fica em retomada suspensa", async () => {
  const lista = ["OB"];
  const c = cenario({ escrita: lista });
  await ateOsSets(c);
  lista.length = 0; // deploy com a lista vazia
  const r = await c.rodar();
  contem(r.body.erro, "suspensa neste armazém", "marca do ramo");
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "nada além dos SETs já feitos");
  igual(c.nfe.status, "efetivacao_parcial", "o efeito dos SETs continua contando");
});

Deno.test("PR D desligar DEPOIS do Concluir aceito → a confirmação por consulta continua, sem nova escrita", async () => {
  const lista = ["OB"];
  const c = cenario({ escrita: lista });
  await ateOsSets(c);
  await c.rodar();
  lista.length = 0;
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "reconciliado", "marca do ramo");
  igual(c.nfe.status, "efetivado", "fecha com o que o Omie mostra");
  igual(c.escritas(), ESCRITAS, "nenhuma escrita depois de desligar");
});

Deno.test("1.5 escrita desligada COM intenção anterior → parcial, não o status limpo (Codex código P2.1)", async () => {
  const c = cenario({
    escrita: [],
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [] } }],
  });
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "marca do ramo");
  contem(causa(r.body), "escrita_desligada", "motivo");
  igual(c.nfe.status, "efetivacao_parcial", "efeito anterior conta");
});

for (const [campo, det] of [
  ["conta", { conta: "CC", nIdReceb: 777, chave: CHAVE }],
  ["nIdReceb", { conta: "OB", nIdReceb: 778, chave: CHAVE }],
  ["chave", { conta: "OB", nIdReceb: 777, chave: CHAVE.replace(/1$/, "2") }],
] as const) {
  Deno.test(`1.5 retomada: só o campo ${campo} da intenção diverge → recusa (Codex código P1.4/P2.5)`, async () => {
    const itensInt = [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }];
    const c = cenario({
      nfe: { alterar_recebimento_ok: true, alterar_etapa_ok: true, status: "conferido" },
      ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { ...det, itens: itensInt } }],
    });
    const r = await c.rodar();
    contem(causa(r.body), "não é a mesma que o app pediu antes", `marca do ramo (${campo})`);
    igual(c.escritas(), [], "zero escritas");
    igual(c.nfe.status, "efetivacao_parcial", "parcial");
  });
}

const ITENS_OK = [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }];

Deno.test("1.5 reconciliar: Alterar OB/777 certo + intenção de Concluir de CC/987 → NÃO reconcilia (Codex código P1.4)", async () => {
  const c = cenario({
    omie: { cRecebido: "S", cEtapa: "80" },
    nfe: { status: "efetivacao_parcial" },
    ledger: [
      { operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "CC", nIdReceb: 987, chave: CHAVE } },
      { operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: ITENS_OK } },
    ],
  });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "efetivacao_parcial", "não vira reconciliado");
  igual(r.body.divergencias, ["o histórico tem intenção de escrita de outra conta/recebimento/chave"], "marca do ramo");
  igual(c.nfe.status, "efetivacao_parcial", "status");
});

Deno.test("1.5 reconciliar NF já efetivada com intenção de outra identidade → recusa pos_efetivacao (Codex código P1.4)", async () => {
  const c = cenario({
    omie: { cRecebido: "S", cEtapa: "80" },
    nfe: { status: "efetivado" },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 999, chave: CHAVE, itens: ITENS_OK } }],
  });
  const r = await c.rodar({ acao: "reconciliar" });
  contem(causa(r.body), "outra conta/recebimento/chave", "marca do ramo");
  igual(c.nfe.status, "efetivado", "status histórico preservado");
});

Deno.test("1.5 controle: reconciliar com intenção da MESMA identidade e Omie batendo → reconciliado", async () => {
  const c = cenario({
    omie: { cRecebido: "S", cEtapa: "80" },
    omieItens: [{ qRec: 3 }],
    nfe: { status: "efetivacao_parcial" },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: ITENS_OK } }],
  });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "reconciliado", "controle verde");
});

Deno.test("1.5 parar com CAS: conferência vira divergencia no meio → NÃO sobrescreve com parcial (Codex código P1.5)", async () => {
  const c = cenario({
    nfe: { status: "conferido" },
    ledger: [{ operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE } }],
  });
  c.ganchos["antes:ConsultarRecebimento"] = () => { c.nfe.status = "divergencia"; };
  const r = await c.rodar();
  igual(r.body.modo, "estado_nao_gravado", "marca do ramo");
  igual(c.nfe.status, "divergencia", "divergência preservada");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 mesma_unidade: Omie com 3,0000000005 → recusa (igualdade estrita dos dois lados, Codex código P2.3)", async () => {
  const c = cenario({
    itens: [{ conversao_status: "mesma_unidade", unidade_nfe: "UN", unidade_estoque: "UN", quantidade_nfe: 3, quantidade_esperada: 3, quantidade_conferida: 3 }],
    omieItens: [{ qNfe: 3.0000000005, qRec: 3.0000000005, uNfe: "UN", uEst: "UN" }],
  });
  const r = await c.rodar();
  contem(causa(r.body), "Omie 3.0000000005", "marca do ramo (estrito, não o EPS)");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B transporte: todo método desta edge em UMA tentativa", () => {
  // 1.5-B (Codex P1.3/P1.7): UMA tentativa em todo método — o retry apagava a ambiguidade da escrita e,
  // na leitura, caía sempre em REDUNDANT (trava por método e conta).
  for (const m of ["ConcluirRecebimento", "AlterarRecebimento", "AlterarEtapaRecebimento", "ConsultarRecebimento", "ConsultarProduto"]) {
    igual(maxTentativasDoMetodo(m), 1, `${m} sem retentativa no transporte`);
  }
});

Deno.test("status em_conferencia/pendente → gate recusa a escrita", async () => {
  for (const st of ["pendente", "em_conferencia", "divergencia"]) {
    const c = cenario({ nfe: { status: st } });
    const r = await c.rodar();
    contem(causa(r.body), `status "${st}"`, `marca do ramo (${st})`);
    igual(c.escritas(), [], `zero escritas (${st})`);
  }
});

Deno.test("credencial explícita: CC = Colacor SC; armazém desconhecido não cai na Oben", async () => {
  const env = (n: string) => ({ OMIE_OBEN_APP_KEY: "ob", OMIE_OBEN_APP_SECRET: "x", OMIE_COLACOR_SC_APP_KEY: "cc", OMIE_COLACOR_SC_APP_SECRET: "y" } as Record<string, string>)[n];
  igual(credenciaisDoArmazem("CC", env)?.appKey, "cc", "CC");
  igual(credenciaisDoArmazem("OB", env)?.appKey, "ob", "OB");
  igual(credenciaisDoArmazem("XX", env), null, "XX");
  igual(credenciaisDoArmazem(null, env), null, "ausente");
  const c = cenario({ nfe: { armazem: "XX" } });
  const r = await c.rodar();
  igual(r.http, 500, "http");
  igual(c.chamadas.length, 0, "zero chamadas ao Omie");
});

Deno.test("todo retorno com veredito usa statusHttpEfetivacao(body) (só efetivado/reconciliado é 2xx)", async () => {
  const casos = [
    cenario(), cenario({ omieItens: [{ qRec: 54 }] }), cenario({ nfe: { status: "pendente" } }),
  ];
  casos[1].roteiro.AlterarRecebimento = [{ tipo: "fault", msg: "x" }];
  for (const c of casos) {
    const r = await c.rodar();
    if (typeof r.body.success === "boolean" && r.body.modo !== "estado_nao_gravado" && r.body.modo !== "lock_perdido") {
      igual(r.http, statusHttpEfetivacao(r.body as { success: boolean; modo: string }), `http de ${String(r.body.modo)}`);
    }
  }
});

// ── Regressões do Codex no CÓDIGO final (2026-12-15) ──────────────────────────────────────────────

Deno.test("P0.1 código: Concluir com SUCESSO no ledger e flag não gravada → reprocessar com Omie ainda N/N NÃO reenvia", async () => {
  const c = cenario({
    nfe: { status: "efetivacao_parcial", alterar_recebimento_ok: true, alterar_etapa_ok: true },
    omie: { cEtapa: "40" },
    omieItens: [{ qRec: 3 }],
    ledger: [
      { operacao: "concluir_recebimento", fase: "resultado", sucesso: true, detalhe: null },
      { operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: null },
      { operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }] } },
    ],
  });
  const r = await c.rodar();
  igual(c.escritas(), [], "nenhum Concluir reenviado");
  igual(c.nfe.status, "efetivacao_parcial", "fica parcial");
  contem(causa(r.body), "conclusão anterior sem desfecho", "marca do ramo");
});

Deno.test("P0.2 código: Concluir recusado com faultstring desconhecida → parcial (não falha), e a 2ª execução não reenvia", async () => {
  const c = cenario({});
  c.roteiro.ConcluirRecebimento = [{ tipo: "fault", msg: "Tempo limite excedido" }];
  await ateOsSets(c);
  const r1 = await c.rodar();
  igual(c.nfe.status, "efetivacao_parcial", "Concluir que falhou é efeito possível");
  // Pelo motivo CERTO (Codex 1.5-B P2.11): aceite e recusa dividem o status parcial, então o teste casa a recusa.
  const res = c.ledger.find((l) => l.operacao === "concluir_recebimento" && l.fase === "resultado")!;
  igual(res.sucesso, false, "ledger: recusa");
  igual(res.erro, "Tempo limite excedido", "motivo original preservado");
  igual(c.nfe.concluir_recebimento_ok, false, "flag do Concluir desligada");
  igual(r1.body.aguardando_confirmacao, undefined, "recusa não é 'aguardando confirmação'");
  contem(causa(r1.body), "Tempo limite excedido", "a resposta diz a recusa");
  await c.rodar();
  igual(c.escritas().filter((m) => m === "ConcluirRecebimento").length, 1, "um único Concluir entre as duas execuções");
});

Deno.test("P1.1 código: reconciliar duas vezes a NF recebida fora do app é idempotente (efetivado nas duas)", async () => {
  const c = cenario({ nfe: { status: "pendente" }, omie: { cRecebido: "S", cEtapa: "80" } });
  const r1 = await c.rodar({ acao: "reconciliar" });
  igual(r1.body.modo, "reconciliado", "1ª reconcilia");
  const efetivadoAt = (c.nfe as unknown as Record<string, unknown>).efetivado_at;
  const r2 = await c.rodar({ acao: "reconciliar" });
  igual(r2.body.modo, "reconciliado", "2ª também (antes: efetivacao_parcial)");
  igual(c.nfe.status, "efetivado", "segue efetivada");
  igual((c.nfe as unknown as Record<string, unknown>).efetivado_at, efetivadoAt, "não reescreve efetivado_at");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("P1.2 código: Alterar indeterminado → parcial; a retomada recusada pelo Omie continua PARCIAL (efeito anterior conta)", async () => {
  const c = cenario({});
  c.roteiro.AlterarRecebimento = [{ tipo: "indeterminada" }, { tipo: "fault", msg: "Recebimento bloqueado" }];
  await c.rodar();
  igual(c.nfe.status, "efetivacao_parcial", "1ª: parcial");
  await c.rodar();
  igual(c.nfe.status, "efetivacao_parcial", "2ª: continua parcial, nunca falha_efetivacao");
});

Deno.test("P1.5 código: quantidade booleana do Omie não vira 1", () => {
  igual(asNum(true), null, "true");
  igual(asNum([]), null, "[]");
  igual(asNum("3"), 3, "string numérica");
  igual(asNum("3,5"), null, "vírgula não é número");
});

Deno.test("P1.5 código: unidade da NF no Omie diferente da importada → recusa, zero escritas", async () => {
  const c = cenario({ omieItens: [{ uNfe: "CX" }] });
  const r = await c.rodar();
  contem(causa(r.body), "unidade da NF mudou (app L ≠ Omie CX)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("P1.5 código: mesma_unidade com NF em CX e estoque em UN → recusa", async () => {
  const c = cenario({
    itens: [{ conversao_status: "mesma_unidade", unidade_nfe: "CX", quantidade_nfe: 3 }],
    omieItens: [{ uNfe: "CX", qNfe: 3, qRec: 3 }],
  });
  const r = await c.rodar();
  contem(causa(r.body), "\"mesma_unidade\" com NF em CX e estoque em UN", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("P1.6 código: Omie volta para etapa 10 depois da Etapa 40 → revalidação barra o Concluir", async () => {
  const c = cenario({});
  c.ganchos["antes:ConsultarRecebimento"] = () => { if (c.omie.cEtapa === "40") c.omie.cEtapa = "10"; };
  await c.rodar();
  igual(c.escritas().includes("ConcluirRecebimento"), false, "sem Concluir");
  igual(c.nfe.status, "efetivacao_parcial", "parcial");
});

Deno.test("P2.2 código: reconciliar com etapa 80 sem cRecebido=S não diz 'aberta_no_omie'", async () => {
  const c = cenario({ nfe: { status: "pendente" }, omie: { cRecebido: "N", cEtapa: "80" } });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo !== "aberta_no_omie", true, "inconclusivo não vira aberta");
  contem(causa(r.body), "etapa 80 sem cRecebido=S", "marca do ramo");
  igual(c.nfe.status, "pendente", "status intacto");
});

Deno.test("P1.1b código: flags ligadas SEM escrita no ledger (reconciliação externa) e Omie recebida → reconcilia, não vira parcial", async () => {
  const c = cenario({
    nfe: { status: "falha_efetivacao", alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true },
    omie: { cRecebido: "S", cEtapa: "80" },
  });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "reconciliado", "flags não são prova de escrita do app");
  igual(c.nfe.status, "efetivado", "efetivada");
  igual(c.escritas(), [], "zero escritas");
});

// ── Re-verificação do Codex (2026-12-15) — caminho de reconciliação, alcançável hoje ─────────────

Deno.test("P1-A: parcial com só alterar_ok e SEM ledger de escrita + Omie recebida com outra quantidade → recusa, não efetiva", async () => {
  const c = cenario({ nfe: { status: "efetivacao_parcial", alterar_recebimento_ok: true }, omie: { cRecebido: "S", cEtapa: "80" }, omieItens: [{ qRec: 54 }] });
  const r = await c.rodar({ acao: "reconciliar" });
  contem(causa(r.body), "passos marcados pela metade", "marca do ramo");
  igual(c.nfe.status, "efetivacao_parcial", "status intacto");
});

Deno.test("P1-B: efetivada com intenção de 3 UN e o Omie hoje com 54 → sinaliza divergência, não 'reconciliado'", async () => {
  const c = cenario({
    nfe: { status: "efetivado", alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true },
    omie: { cRecebido: "S", cEtapa: "80" }, omieItens: [{ qRec: 54 }],
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }] } }],
  });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo !== "reconciliado", true, "não declara reconciliado");
  contem(causa(r.body), "o Omie hoje diverge do que o app pediu", "marca do ramo");
  igual(c.nfe.status, "efetivado", "status histórico preservado");
});

Deno.test("P1-E: cRecebido=S com cCancelada ausente não é 'recebida' — não efetiva", async () => {
  const c = cenario({ nfe: { status: "pendente" }, omie: { cRecebido: "S", cCancelada: null, cEtapa: "80" } });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(c.nfe.status, "pendente", "status intacto");
  igual(r.body.modo !== "reconciliado", true, "não reconcilia");
});

Deno.test("P1.4: conferência vira divergencia durante a reconciliação → o UPDATE condicionado ao status não sobrescreve", async () => {
  const c = cenario({ nfe: { status: "em_conferencia" }, omie: { cRecebido: "S", cEtapa: "80" } });
  c.ganchos["antes:ConsultarRecebimento"] = () => { c.nfe.status = "divergencia"; };
  const r = await c.rodar({ acao: "reconciliar" });
  igual(c.nfe.status, "divergencia", "a divergência registrada no meio sobrevive");
  igual(r.body.modo, "estado_nao_gravado", "o UPDATE não pegou e a resposta diz isso");
});

// ── 3ª verificação do Codex (2026-12-15) ─────────────────────────────────────────────────────────

Deno.test("P1-A residual: efetivada com UMA flag e sem ledger de escrita → recusa, não 'reconciliado'", async () => {
  const c = cenario({ nfe: { status: "efetivado", alterar_recebimento_ok: true }, omie: { cRecebido: "S", cEtapa: "80" } });
  const r = await c.rodar({ acao: "reconciliar" });
  contem(causa(r.body), "passos marcados pela metade", "marca do ramo");
});

Deno.test("3ª P1: escrita no ledger + Omie recebida divergente + divergência concorrente → o UPDATE para parcial não sobrescreve", async () => {
  const c = cenario({
    nfe: { status: "em_conferencia" },
    omie: { cRecebido: "S", cEtapa: "80" }, omieItens: [{ qRec: 54 }],
    ledger: [{ operacao: "alterar_recebimento", fase: "resultado", sucesso: false, detalhe: null }],
  });
  c.ganchos["antes:ConsultarRecebimento"] = () => { c.nfe.status = "divergencia"; };
  const r = await c.rodar({ acao: "reconciliar" });
  igual(c.nfe.status, "divergencia", "a divergência sobrevive");
  igual(r.body.modo, "estado_nao_gravado", "o UPDATE não pegou");
});

Deno.test("3ª P2: UPDATE da reconciliação rejeitado → o ledger NÃO registra reconciliado com sucesso", async () => {
  const c = cenario({
    nfe: { status: "efetivacao_parcial", alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true },
    omie: { cRecebido: "S", cEtapa: "80" },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }] } }],
  });
  c.falhas.atualizar = (p) => p.status === "efetivado";
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "estado_nao_gravado", "o UPDATE falhou");
  igual(c.ledger.some((l) => l.operacao === "reconciliado" && l.sucesso === true), false, "sem sucesso fantasma no ledger");
});

Deno.test("3ª P2: recebida com cancelamento ausente → 'desconhecido', nunca a orientação 'etapa 80 sem cRecebido=S'", async () => {
  const c = cenario({ nfe: { status: "pendente" }, omie: { cRecebido: "S", cCancelada: null, cEtapa: "80" } });
  const r = await c.rodar({ acao: "reconciliar" });
  contem(causa(r.body), "estado da NF no Omie desconhecido", "marca do ramo");
});

// ── Recebimento 1.5-B (pré-requisitos da escrita, PR B: edge defensiva) ───────────────────────────────────────────────────
// A trava SIMULADA está ligada em todos os testes (por método e conta, como a medida no reconcile):
// um desenho que consultasse de novo dentro da trégua cairia em REDUNDANT e os testes acima quebrariam.

Deno.test("1.5-B P1.9: AlterarRecebimento responde 200 com {} → indeterminada (efeito possível), nada mais é enviado", async () => {
  const c = cenario();
  c.roteiro.AlterarRecebimento = [{ tipo: "corpo", corpo: {} }];
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "efeito possível = parcial, nunca falha 'limpa'");
  contem(causa(r.body), "sem cCodStatus", "marca do ramo");
  igual(c.escritas(), ["AlterarRecebimento"], "para no 1º passo");
  const res = c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "resultado")!;
  igual(semCoord(res.detalhe), { indeterminada: true }, "ledger marca indeterminada");
  igual(c.nfe.alterar_recebimento_ok, false, "flag NÃO liga");
});

Deno.test("1.5-B P1.9: cCodStatus 0 SEM o nIdReceb ecoado no Concluir → indeterminada; a reexecução NÃO reenvia o Concluir", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "corpo", corpo: { cCodStatus: "0", cDescStatus: "ok" } }]; // Omie NÃO aplicou
  await ateOsSets(c);
  const r = await c.rodar();
  contem(causa(r.body), "sem o nIdReceb ecoado", "marca do ramo");
  igual(c.nfe.concluir_recebimento_ok, false, "flag do Concluir NÃO liga");
  const r2 = await c.rodar();
  contem(causa(r2.body), "conclusão anterior sem desfecho", "a reexecução bloqueia o reenvio");
  igual(c.escritas().filter((m) => m === "ConcluirRecebimento").length, 1, "um Concluir só, na vida da NF");
});

Deno.test("1.5-B P1.9: eco de OUTRO nIdReceb → indeterminada, nunca sucesso", async () => {
  const c = cenario();
  c.roteiro.AlterarRecebimento = [{ tipo: "corpo", corpo: { nIdReceb: 999, cCodStatus: "0" } }];
  const r = await c.rodar();
  contem(causa(r.body), "nIdReceb ecoado 999 ≠ enviado 777", "marca do ramo");
  igual(c.nfe.alterar_recebimento_ok, false, "flag NÃO liga");
});

Deno.test("1.5-B P1.9: cCodStatus ≠ 0 → rejeitada com a descrição do Omie", async () => {
  const c = cenario();
  c.roteiro.AlterarRecebimento = [{ tipo: "corpo", corpo: { nIdReceb: 777, cCodStatus: "5", cDescStatus: "Produto inválido" } }];
  const r = await c.rodar();
  contem(causa(r.body), "Produto inválido", "marca do ramo");
  const res = c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "resultado")!;
  igual(semCoord(res.detalhe), {}, "rejeitada não é indeterminada");
  igual(res.omie_status, "5", "status do Omie no ledger");
});

Deno.test("1.5-B P1-D: a decisora do Concluir espera a trégua desde a consulta inicial e o Concluir sai na retomada", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.chamadas.length = 0;
  await c.rodar();
  const cons = c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento");
  if (cons[1].t - cons[0].t < 61_000) throw new Error(`decisora ${cons[1].t - cons[0].t}ms depois da 1ª consulta (exige ≥ 61s)`);
  const conc = c.chamadas.find((x) => x.metodo === "ConcluirRecebimento")!;
  if (conc.t - cons[0].t > 90_000) throw new Error("o Concluir saiu fora do prazo da execução");
});

Deno.test("1.5-B P0.7: o cadastro passa a controlar lote depois dos SETs → a retomada consulta de novo e o Concluir NÃO sai", async () => {
  const cad: Record<number, string | null> = { 501: "N" };
  const c = cenario({ cadastro: cad });
  await ateOsSets(c);
  cad[501] = "S";
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  contem(causa(r.body), "controla lote no Omie", "marca do ramo");
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "sem Concluir");
});

Deno.test("1.5-B P0.2/P0.8: cadastro demorou além da trégua → reconsulta pela chave antes do 1º SET; prazo estoura → conclusão adiada; Reprocessar conclui", async () => {
  const c = cenario();
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "politica_lote") { uma = false; c.avancar(70_000); } return false; }; // registro lento, cadastro rápido
  const r = await c.rodar();
  const cons = c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento");
  igual(cons[1].param, { cChaveNfe: CHAVE }, "reconsulta só pela chave (medida no diagnóstico)");
  igual(c.ledger.find((l) => l.operacao === "reconsultar_antes_set")!.sucesso, true, "confere");
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "SET feitos, Concluir não");
  contem(causa(r.body), "conclusão adiada", "a trégua não coube no prazo: adia, não dorme além");
  if (c.relogio() - Date.parse("2026-12-15T12:00:00Z") > 90_000) throw new Error("dormiu além do prazo da execução");
  const r2 = await c.rodar();
  igual(r2.body.aguardando_confirmacao, true, "retomada conclui");
  igual(c.escritas(), ESCRITAS, "sem repetir os SET");
});

Deno.test("1.5-B P0.2/P0.8: alguém mexeu na NF no Omie durante a checagem do cadastro → recusa ANTES do 1º SET, status intacto", async () => {
  const c = cenario();
  let uma = true;
  c.ganchos["antes:ConsultarProduto"] = () => {
    if (!uma) return;
    uma = false;
    c.avancar(70_000);
    c.omie.itens[0].qRec = 5; // o escritório editou a quantidade no Omie
  };
  const r = await c.rodar();
  igual(r.body.modo, "recusado", "recusa pré-escrita");
  contem(causa(r.body), "a NF mudou no Omie desde a 1ª consulta", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "status intacto");
});

Deno.test("1.5-B P0.2/P0.8: etapa mudou no Omie durante a checagem → recusa antes do 1º SET", async () => {
  const c = cenario();
  let uma = true;
  c.ganchos["antes:ConsultarProduto"] = () => { if (uma) { uma = false; c.avancar(70_000); c.omie.cEtapa = "20"; } };
  const r = await c.rodar();
  contem(causa(r.body), "etapa mudou no Omie (10 → 20)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B P0.1 5ª: cadastro rápido → reconsulta MESMO ASSIM antes do SET (a decisora vem depois do cadastro)", async () => {
  const c = cenario();
  await c.rodar();
  igual(c.ledger.some((l) => l.operacao === "reconsultar_antes_set"), true, "com reconsulta");
  const cons = c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento");
  if (cons[1].t - cons[0].t < 61_000) throw new Error("a decisora não esperou a trégua desde a consulta inicial");
});

Deno.test("1.5-B P1.10: regra suspensa depois da importação → recusa ANTES de escrever, status intacto", async () => {
  const c = cenario({ conversaoHoje: () => ({ status: "desconhecida", conversaoId: null, quantidadeEsperada: null, unidadeEstoque: null }) });
  const r = await c.rodar();
  igual(r.body.modo, "recusado", "modo");
  contem(causa(r.body), "a regra de conversão mudou (decidido conhecida, hoje desconhecida)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarProduto").length, 0, "nem gasta a consulta do cadastro");
  igual(c.nfe.status, "conferido", "status intacto");
  contem(c.nfe.efetivacao_erro, "conversao", "motivo gravado");
});

Deno.test("1.5-B P1.10: versão mais nova da regra vale hoje → recusa", async () => {
  const c = cenario({ conversaoHoje: (i) => ({ status: "conhecida", conversaoId: "regra-v2", quantidadeEsperada: i.quantidade_esperada, unidadeEstoque: "UN" }) });
  const r = await c.rodar();
  contem(causa(r.body), "outra versão da regra de conversão vale hoje (regra-501 → regra-v2)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B P1.10: mesma regra, esperada diferente → recusa", async () => {
  const c = cenario({ conversaoHoje: (i) => ({ status: "conhecida", conversaoId: i.conversao_id, quantidadeEsperada: 4, unidadeEstoque: "UN" }) });
  const r = await c.rodar();
  contem(causa(r.body), "quantidade esperada mudou (3 → 4)", "marca do ramo");
});

Deno.test("1.5-B P1.10: decisor falhou → recusa fail-closed; sem evidência gravada → recusa", async () => {
  const c1 = cenario({ conversaoHoje: () => "erro" });
  contem((await c1.rodar()).body.erro, "decisor de conversão falhou (fail-closed)", "marca: erro do banco");
  igual(c1.escritas(), [], "zero escritas");
  const c2 = cenario({ itens: [{ conversao_evidencia: null }] });
  contem((await c2.rodar()).body.erro, "sem a evidência da decisão de conversão", "marca: sem evidência");
  igual(c2.escritas(), [], "zero escritas");
});

Deno.test("1.5-B P1.10: o decisor recebe a evidência que o importador passou (`conversao_evidencia.omie`)", async () => {
  const c = cenario();
  await ateOsSets(c);
  igual(c.conversoesPedidas[0], { seq: 1, evidencia: { unidade_nfe: "L", unidade_estoque: "UN" } }, "evidência crua do Omie");
  igual(c.conversoesPedidas.length, 2, "1ª: cedo (falha rápida) e logo antes do 1º SET");
  await c.rodar();
  igual(c.conversoesPedidas.length, 4, "retomada: cedo e logo antes do Concluir");
});

Deno.test("1.5-B P1.10: regra suspensa ENTRE o Alterar e o Concluir → Concluir NÃO sai", async () => {
  let suspensa = false;
  const c = cenario({
    conversaoHoje: (i) => suspensa
      ? { status: "desconhecida", conversaoId: null, quantidadeEsperada: null, unidadeEstoque: null }
      : { status: i.conversao_status, conversaoId: i.conversao_id, quantidadeEsperada: i.quantidade_esperada, unidadeEstoque: i.unidade_estoque },
  });
  await ateOsSets(c);
  c.chamadas.length = 0;
  // suspensa durante a decisora da retomada: passou na checagem cedo, cai na de logo antes do Concluir
  c.ganchos["antes:ConsultarRecebimento"] = () => { if (c.chamadas.some((x) => x.metodo === "ConsultarProduto")) suspensa = true; };
  const r = await c.rodar();
  contem(causa(r.body), "conclusão não enviada", "marca do ponto");
  contem(causa(r.body), "a regra de conversão mudou", "marca do ramo");
  igual(c.escritas(), [], "sem Concluir");
});

Deno.test("1.5-B P1.9 classificarRespostaEscrita: ramos que o fluxo não alcança", () => {
  const c = (httpOk: boolean, status: number | undefined, body: unknown) => classificarRespostaEscrita({ httpOk, status, body }, 777);
  igual(c(true, 200, { nIdReceb: "777", cCodStatus: 0 }).tipo, "sucesso", "status numérico 0 e eco em texto numérico");
  igual(c(true, 200, { nIdReceb: 777, codigo_status: "0" }).tipo, "indeterminada", "codigo_status sozinho NÃO autoriza sucesso (o contrato é cCodStatus)");
  igual(c(true, 200, { nIdReceb: 777, cCodStatus: "0", codigo_status: "5" }).tipo, "indeterminada", "sinais contraditórios");
  igual(c(true, 200, { nIdReceb: 777, codigo_status: "5", cDescStatus: "x" }).tipo, "rejeitada", "codigo_status ≠ 0 ainda é rejeição");
  igual(c(true, 200, { nIdReceb: 777, cCodStatus: true }).tipo, "indeterminada", "booleano não é status");
  igual(c(true, 200, { nIdReceb: 777, cCodStatus: "" }).tipo, "indeterminada", "status vazio");
  const ilegivel = c(false, 200, { raw: "<html>" });
  igual(ilegivel.tipo, "indeterminada", "2xx de corpo ilegível");
  contem(ilegivel.tipo === "indeterminada" ? ilegivel.erro : "", "corpo ilegível", "marca");
  const naoEnviada = c(false, undefined, { message: "sem tempo para chamar o Omie" });
  igual(naoEnviada.tipo, "rejeitada", "exceção não-indeterminada do transporte = não enviada");
  igual(c(false, 500, { faultstring: "ERROR: produto inválido" }).tipo, "rejeitada", "fault do Omie");
  igual(c(true, 200, { faultcode: "SOAP-ENV:Client-5" }).tipo, "rejeitada", "faultcode");
  igual(c(true, 200, { nIdReceb: 777 }).tipo, "indeterminada", "eco sem status");
});

Deno.test("1.5-B P1-D: a reconsulta antes do SET renova a trava → a revalidação ADIA (não cai em REDUNDANT)", async () => {
  // O atraso vem DEPOIS do cadastro: só a espera da decisora do Concluir (desde a ÚLTIMA
  // ConsultarRecebimento, a de antes do SET) segura o REDUNDANT.
  const c = cenario();
  c.falhas.registrar = (l) => { if (l.operacao === "politica_lote") c.avancar(70_000); return false; };
  const r = await c.rodar();
  contem(causa(r.body), "conclusão adiada", "adiada pelo prazo");
  if (String(r.body.erro).includes("REDUNDANT")) throw new Error("revalidou dentro da trégua e caiu em REDUNDANT");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 2, "1ª + a de antes do SET; a revalidação não saiu");
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "sem Concluir");
});

Deno.test("1.5-B P0.2/P0.8: local de estoque mudou no Omie durante a checagem → recusa antes do 1º SET", async () => {
  const c = cenario();
  let uma = true;
  c.ganchos["antes:ConsultarProduto"] = () => { if (uma) { uma = false; c.avancar(70_000); c.omie.itens[0].local = 13; } };
  const r = await c.rodar();
  contem(causa(r.body), "os itens da NF mudaram no Omie desde a 1ª consulta", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B P0.2/P0.8: NF cancelada no Omie durante a checagem → recusa antes do 1º SET", async () => {
  const c = cenario();
  let uma = true;
  c.ganchos["antes:ConsultarProduto"] = () => { if (uma) { uma = false; c.avancar(70_000); c.omie.cCancelada = "S"; } };
  const r = await c.rodar();
  contem(causa(r.body), "a NF no Omie não está mais aberta (cancelada)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B P1.10: unidade de estoque da regra mudou → recusa", async () => {
  const c = cenario({ conversaoHoje: (i) => ({ status: "conhecida", conversaoId: i.conversao_id, quantidadeEsperada: 3, unidadeEstoque: "CX" }) });
  const r = await c.rodar();
  contem(causa(r.body), "unidade de estoque da regra mudou (UN → CX)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

// ── Codex 1.5-B (re-verificação): os buracos reproduzidos ─────────────────────────────────────

Deno.test("1.5-B P0.1: regra suspensa DURANTE a trégua da revalidação → Concluir NÃO sai", async () => {
  let suspensa = false;
  const c = cenario({
    conversaoHoje: (i) => suspensa
      ? { status: "desconhecida", conversaoId: null, quantidadeEsperada: null, unidadeEstoque: null }
      : { status: i.conversao_status, conversaoId: i.conversao_id, quantidadeEsperada: i.quantidade_esperada, unidadeEstoque: i.unidade_estoque },
  });
  await ateOsSets(c);
  c.chamadas.length = 0;
  // suspende depois das esperas, na própria decisora da retomada (a ordem antiga checava antes de esperar)
  c.ganchos["antes:ConsultarRecebimento"] = () => { if (c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === 1) suspensa = true; };
  const r = await c.rodar();
  contem(causa(r.body), "a regra de conversão mudou", "marca do ramo");
  igual(c.escritas(), [], "sem Concluir");
});

Deno.test("1.5-B P0.2: a intenção do 1º SET demora e a consulta envelhece além da trégua → NADA é enviado", async () => {
  const c = cenario();
  // a decisora sai fresca; a gravação da intenção leva 62s (passa da trégua)
  c.falhas.registrar = (l) => { if (l.operacao === "alterar_recebimento" && l.fase === "intencao") c.avancar(62_000); return false; };
  const r = await c.rodar();
  igual(c.escritas(), [], "o Alterar não sai com a consulta velha");
  const res = c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "resultado")!;
  igual(semCoord(res.detalhe), { nao_enviado: true }, "ledger: intenção sem envio");
  contem(causa(r.body), "envelheceu além da trégua antes do envio", "marca do ramo");
});

Deno.test("1.5-B P0.2: consulta perto do fim da trégua → espera completar e reconsulta antes do 1º SET", async () => {
  const c = cenario();
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "politica_lote") { uma = false; c.avancar(50_000); } return false; }; // registro lento, cadastro rápido // 50s ≥ 61-15
  await c.rodar();
  const cons = c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento");
  igual(cons[1].param, { cChaveNfe: CHAVE }, "reconsultou pela chave");
  if (cons[1].t - cons[0].t < 61_000) throw new Error("reconsultou dentro da trégua");
  igual(c.escritas()[0], "AlterarRecebimento", "e só então escreveu");
});

Deno.test("1.5-B P1.4: Concluir rejeitado com 'já foi concluído' → NÃO vira sucesso: flag desligada, parcial, ledger com a rejeição", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "corpo", corpo: { nIdReceb: 777, cCodStatus: "5", cDescStatus: "Não é possível receber, o pedido já foi concluído" } }];
  await ateOsSets(c);
  const r = await c.rodar();
  igual(c.nfe.concluir_recebimento_ok, false, "flag desligada");
  igual(r.body.aguardando_confirmacao, undefined, "não anuncia aceite");
  contem(causa(r.body), "recusou dizendo que já está concluído", "marca do ramo");
  const res = c.ledger.find((l) => l.operacao === "concluir_recebimento" && l.fase === "resultado")!;
  igual([res.sucesso, semCoord(res.detalhe)], [false, { benigno: true }], "rejeição preservada, marcada benigna");
  igual(c.nfe.status, "efetivacao_parcial", "parcial");
});

Deno.test("1.5-B P1.4: Etapa rejeitada com 'já está na etapa' → flag desligada, segue, e a consulta (etapa 40 confirmada) decide", async () => {
  // Começa na 10 e o Omie vai para a 40 DURANTE o SET (Codex 1.5-B P2.8 5ª rodada): o SET de etapa É
  // enviado e a rejeição benigna é consumida — começar já na 40 pulava o SET e não cobria nada.
  const c = cenario();
  c.ganchos["antes:AlterarRecebimento"] = () => { c.omie.cEtapa = "40"; };
  c.roteiro.AlterarEtapaRecebimento = [{ tipo: "fault", msg: "Recebimento já está na etapa 40" }];
  const r1 = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "o SET de etapa saiu e foi rejeitado");
  igual(c.roteiro.AlterarEtapaRecebimento, [], "a rejeição preparada foi consumida");
  igual(c.nfe.alterar_etapa_ok, false, "flag da etapa NÃO liga");
  const res = c.ledger.find((l) => l.operacao === "alterar_etapa" && l.fase === "resultado")!;
  igual([res.sucesso, semCoord(res.detalhe)], [false, { benigno: true }], "rejeição preservada, marcada benigna");
  contem(causa(r1.body), "conclusão adiada", "1ª: o Concluir precisa de consulta depois da escrita");
  const r2 = await c.rodar();
  igual(r2.body.aguardando_confirmacao, true, "a consulta confirmou a etapa 40 e o Concluir saiu");
  igual(c.escritas(), ESCRITAS, "a etapa não foi reenviada");
  const c2 = cenario();
  c2.roteiro.AlterarEtapaRecebimento = [{ tipo: "fault", msg: "Recebimento já está na etapa 40" }, { tipo: "fault", msg: "Recebimento já está na etapa 40" }];
  await c2.rodar();
  const r22 = await c2.rodar();
  igual(c2.nfe.alterar_etapa_ok, false, "Omie ainda na 10: a mensagem não liga a flag");
  contem(causa(r22.body), "conclusão adiada", "a mensagem não basta: sem consulta que mostre a 40, o Concluir não sai");
  igual(c2.escritas().includes("ConcluirRecebimento"), false, "sem Concluir");
});

Deno.test("1.5-B P1.6: a requisição entrou 40s antes (lock lento) → o prazo conta da entrada: nada enviado; deadline absoluto no transporte", async () => {
  const c = cenario({ inicioAtras: 40_000 });
  const r = await c.rodar();
  contem(causa(r.body), "a trégua do Omie não cabe no tempo desta chamada", "a espera da decisora passaria do prazo contado da entrada");
  igual(c.escritas(), [], "nada enviado");
  const t0 = Date.parse("2026-12-15T12:00:00Z") - 40_000;
  for (const ch of c.chamadas) igual(ch.deadline, t0 + 140_000, `${ch.metodo}: deadline = entrada + 140s`);
});

Deno.test("1.5-B P1.6: sem tempo para gravar intenção → nada é registrado nem enviado", async () => {
  // a decisora sai aos ~63s da entrada; o Alterar leva 44s (decisora ainda < 46s) e a Etapa passaria dos 105s
  const c = cenario({ inicioAtras: 2_000 });
  c.ganchos["antes:AlterarRecebimento"] = () => c.avancar(44_000);
  const r = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento"], "só o Alterar");
  igual(c.ledger.some((l) => l.operacao === "alterar_etapa"), false, "nem intenção da etapa");
  contem(causa(r.body), "sem tempo nesta chamada", "marca do ramo");
});

Deno.test("1.5-B P1.7: hipótese conservadora (ConsultarProduto travado por método e conta) → 2 produtos = throttle, zero escritas", async () => {
  const c = cenario({ travaProdutoPorMetodo: true, itens: [{}, {}], omieItens: [{}, {}] });
  const r = await c.rodar();
  igual(r.body.modo, "throttle", "fail-closed: segurança vale sob as duas hipóteses; a liveness depende da medição");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B P1.8: 'reconciliar' depois de um Concluir aceito com o Omie ainda aberto → NÃO manda receber no Omie", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "corpo", corpo: { nIdReceb: 777, cCodStatus: "0" } }]; // aceito, Omie ainda N
  await ateOsSets(c);
  await c.rodar();
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "efetivacao_parcial", "não é aberta_no_omie");
  igual(r.body.aguardando_confirmacao, true, "aguardando");
  contem(causa(r.body), "NÃO receba manualmente no Omie", "marca do ramo");
  igual(c.escritas().filter((m) => m === "ConcluirRecebimento").length, 1, "um Concluir só");
});

Deno.test("1.5-B P2.9: etapa legível na 1ª leitura e ausente na reconsulta → recusa antes do 1º SET", async () => {
  const c = cenario();
  let uma = true;
  c.ganchos["antes:ConsultarProduto"] = () => { if (uma) { uma = false; c.avancar(70_000); c.omie.cEtapa = undefined as unknown as string; } };
  const r = await c.rodar();
  contem(causa(r.body), "etapa ilegível no Omie", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

// ── Codex 1.5-B (2ª re-verificação): portão único antes de cada escrita ───────────────────────

const mesmaDecisao = (i: ItemApp): DecisaoConversao => ({ status: i.conversao_status, conversaoId: i.conversao_id, quantidadeEsperada: i.quantidade_esperada, unidadeEstoque: i.unidade_estoque });

Deno.test("1.5-B 2ª P0: conversões lentas DEPOIS da revalidação → a consulta perto de vencer barra o Concluir (sem intenção); o Reprocessar conclui", async () => {
  let n = 0;
  const c: ReturnType<typeof cenario> = cenario({ conversaoHoje: (i) => { if (++n === 4) c.avancar(50_000); return mesmaDecisao(i); } });
  await ateOsSets(c); // conversões 1 (cedo) e 2 (antes do SET)
  const r = await c.rodar(); // 3 cedo; 4 logo antes do Concluir, lenta, depois da decisora
  // Com a revalidação ≥ 61s após a 1ª consulta, o prazo de intenção (105s) chega antes do frescor (46s):
  // qualquer dos dois portões basta — o que importa é que nada foi gravado nem enviado.
  contem(causa(r.body), "nada enviado", "barrado no portão antes da intenção");
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "sem Concluir");
  igual(c.ledger.some((l) => l.operacao === "concluir_recebimento"), false, "nem intenção de Concluir");
  const r2 = await c.rodar();
  igual(r2.body.aguardando_confirmacao, true, "Reprocessar envia o Concluir");
});

Deno.test("C2b-i E2 (era 1.5-B 2ª P0/P1.6): a intenção do Concluir demora além da trégua → não envio PROVADO pela RPC; o Reprocessar retoma o Concluir numa época nova, sem SET", async () => {
  const c = cenario();
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "concluir_recebimento" && l.fase === "intencao") { uma = false; c.avancar(62_000); } return false; };
  await ateOsSets(c);
  const r = await c.rodar();
  contem(causa(r.body), "envelheceu além da trégua antes do envio", "marca do ramo");
  igual(c.escritas().includes("ConcluirRecebimento"), false, "não enviou");
  const intencao = c.ledger.find((l) => l.operacao === "concluir_recebimento" && l.fase === "intencao")!;
  const res = c.ledger.find((l) => l.operacao === "concluir_recebimento" && l.fase === "resultado")!;
  igual([semCoord(res.detalhe), asRecordT(res.detalhe).intencao_id], [{ nao_enviado: true }, intencao.id], "prova de não envio pareada à SUA intenção (RPC)");
  igual(c.decisoes.get(intencao.id), "nao_enviado", "decisão privada nao_enviado");
  igual(r.body.em_retomada, true, "em retomada");
  contem(r.body.erro, "a conclusão NÃO foi enviada e o app a retoma", "orientação de retomada, nunca receber no Omie");
  const antes = c.escritas().length;
  const r2 = await c.rodar();
  igual(c.escritas().slice(antes), ["ConcluirRecebimento"], "Reprocessar: SÓ o Concluir (nenhum SET reenviado)");
  igual(r2.body.aguardando_confirmacao, true, "Concluir enviado, aguardando confirmação");
  const intencoes = c.ledger.filter((l) => l.operacao === "concluir_recebimento" && l.fase === "intencao");
  igual(intencoes.length, 2, "2ª intenção de Concluir");
  if (!(Number(intencoes[1].epoca) > Number(intencoes[0].epoca))) throw new Error("a 2ª intenção tem de vir numa época nova");
  igual(c.decisoes.get(intencoes[1].id), "envio_autorizado", "a 2ª passou pela autorização");
});

Deno.test("C2b-i (era 1.5-B 2ª P1.6): o transporte recusa o Concluir JÁ AUTORIZADO (chamada NÃO feita) → `nao_enviado_transporte`, não é prova: fica PEDIDO e o Reprocessar não reenvia", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "nao_enviado" }];
  await ateOsSets(c);
  const r = await c.rodar();
  contem(causa(r.body), "a chamada NÃO foi feita", "marca do ramo");
  const res = c.ledger.find((l) => l.operacao === "concluir_recebimento" && l.fase === "resultado")!;
  igual(semCoord(res.detalhe), { nao_enviado_transporte: true }, "texto/flag do transporte NÃO é prova");
  const antes = c.escritas().length;
  const r2 = await c.rodar();
  contem(causa(r2.body), "conclusão anterior sem desfecho", "pedido: não reenvia");
  igual(c.escritas().length, antes, "nada reenviado");
  igual(r2.body.em_retomada, true, "em retomada, sem receber no Omie");
  // a saída é o Omie mostrar recebida (ou o encerramento do dono, §7)
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  const r3 = await c.rodar({ acao: "reconciliar" });
  igual(r3.body.modo, "reconciliado", "reconcilia contra a intenção de Concluir");
});

Deno.test("1.5-B 2ª: concluirFoiPedido conta par a par (intenção órfã ou outro resultado = pedido)", () => {
  const I = { id: "i1", operacao: "concluir_recebimento", fase: "intencao", detalhe: {} };
  const N = { operacao: "concluir_recebimento", fase: "resultado", detalhe: { nao_enviado: true, intencao_id: "i1" } };
  const S = { operacao: "concluir_recebimento", fase: "resultado", detalhe: null };
  igual(concluirFoiPedido([]), false, "nada");
  igual(concluirFoiPedido([{ operacao: "alterar_etapa", fase: "intencao" }]), false, "outra operação");
  igual(concluirFoiPedido([I]), true, "intenção órfã");
  igual(concluirFoiPedido([N, I]), false, "par intenção→não enviado");
  const I2 = { id: "i2", operacao: "concluir_recebimento", fase: "intencao", detalhe: {} };
  igual(concluirFoiPedido([I2, N, I]), true, "2ª intenção órfã");
  const N2 = { operacao: "concluir_recebimento", fase: "resultado", detalhe: { nao_enviado: true, intencao_id: "i2" } };
  igual(concluirFoiPedido([N2, I2, N, I]), false, "cada intenção com a SUA prova → retomável");
  // C2b-i §5: espelho por `intencao_id` — prova de OUTRA intenção não absolve esta (a v2.4 contava N=N).
  igual(concluirFoiPedido([N2, I]), true, "prova pareada a intenção ausente");
  igual(concluirFoiPedido([{ operacao: "concluir_recebimento", fase: "resultado", detalhe: { nao_enviado: true } }, I]), true, "prova sem vínculo");
  igual(concluirFoiPedido([N, { operacao: "concluir_recebimento", fase: "intencao", detalhe: {} }]), true, "intenção sem id");
  igual(concluirFoiPedido([{ operacao: "concluir_recebimento", fase: "resultado", detalhe: { nao_enviado_transporte: true, intencao_id: "i1" } }, I]), true, "não envio do transporte NÃO é prova");
  igual(concluirFoiPedido([S, I]), true, "resultado comum");
  igual(concluirFoiPedido([N]), true, "não enviado sem intenção");
  igual(concluirFoiPedido([S, N, I, I]), true, "par + indeterminada");
});

Deno.test("1.5-B 2ª P1: regra suspensa DURANTE a espera antes do 1º SET → nenhum SET sai", async () => {
  let suspensa = false;
  const c = cenario({ conversaoHoje: (i) => suspensa ? { status: "desconhecida", conversaoId: null, quantidadeEsperada: null, unidadeEstoque: null } : mesmaDecisao(i) });
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "politica_lote") { uma = false; c.avancar(50_000); } return false; }; // registro lento, cadastro rápido
  c.ganchos["antes:ConsultarRecebimento"] = () => { if (c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === 1) suspensa = true; };
  const r = await c.rodar();
  contem(causa(r.body), "a regra de conversão mudou", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B 2ª P1.5: contradição prevalece sobre faultstring e benigno; leitura contraditória não autoriza", async () => {
  const w = (corpo: Record<string, unknown>) => classificarRespostaEscrita({ httpOk: true, status: 200, body: corpo }, 777).tipo;
  igual(w({ nIdReceb: 777, cCodStatus: "0", codigo_status: "5", faultstring: "Produto inválido" }), "indeterminada", "escrita: contradição + faultstring");
  igual(classificarRespostaOmie({ httpOk: true, body: { codigo_status: "0", cCodStatus: "5" } }).sucesso, false, "leitura: contradição");
  igual(classificarRespostaOmie({ httpOk: true, body: { codigo_status: "0", cCodStatus: "0" } }).sucesso, true, "leitura: concordam");
  const c = cenario();
  c.roteiro.AlterarEtapaRecebimento = [{ tipo: "corpo", corpo: { nIdReceb: 777, cCodStatus: "0", codigo_status: "5", faultstring: "Recebimento já está na etapa 40" }, aplica: true }];
  await c.rodar();
  igual(c.escritas().includes("ConcluirRecebimento"), false, "Etapa contraditória: sem Concluir");
  let n = 0;
  const c2 = cenario({ consultaExtra: () => (++n === 2 ? { codigo_status: "0", cCodStatus: "5" } : null) });
  const r2 = await c2.rodar();
  igual(c2.escritas().includes("ConcluirRecebimento"), false, "revalidação contraditória: sem Concluir");
  contem(causa(r2.body), "contradiz", "marca do ramo");
});

Deno.test("1.5-B 2ª P1: revalidação de conversão em lotes concorrentes (100 itens em série estouravam o prazo)", async () => {
  const vinte = Array.from({ length: 20 }, () => ({}));
  const c = cenario({ itens: vinte, omieItens: vinte });
  await ateOsSets(c);
  const r = await c.rodar();
  igual(c.maxEmVoo(), 8, "8 em voo ao mesmo tempo");
  igual(r.body.aguardando_confirmacao, true, "conclui");
});

Deno.test("1.5-B 2ª P1.8: Concluir aceito e o Omie em etapa 80 sem recebido → nenhuma ação orienta receber manualmente", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "corpo", corpo: { nIdReceb: 777, cCodStatus: "0" } }];
  await ateOsSets(c);
  await c.rodar();
  c.omie.cEtapa = "80";
  const antes = c.nfe.status;
  const r = await c.rodar({ acao: "reconciliar" });
  igual([r.body.modo, r.body.aguardando_confirmacao], ["efetivacao_parcial", true], "reconciliar: aguardando");
  contem(c.nfe.efetivacao_erro, "NÃO receba manualmente no Omie", "motivo persistido trocado");
  igual(c.nfe.status, antes, "status intacto");
  const r2 = await c.rodar();
  contem(causa(r2.body), "NÃO receba manualmente no Omie", "efetivar também");
  if (String(c.nfe.efetivacao_erro).includes("requer recebimento manual")) throw new Error("orientou entrada manual");
});

Deno.test("1.5-B 2ª P2.9: cEtapa booleana não é etapa → recusa antes de qualquer SET", async () => {
  igual([asEtapa(false), asEtapa("40"), asEtapa(40), asEtapa(" 10 "), asEtapa("4a"), asEtapa(4.5)], [null, "40", "40", "10", null, null], "asEtapa estrita");
  const c = cenario({ omie: { cEtapa: false as unknown as string } });
  const r = await c.rodar();
  contem(causa(r.body), "etapa ilegível na consulta", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 1, "falha rápida: nem gasta a trégua da decisora");
});

Deno.test("1.5-B 3ª: conversão lenta DEPOIS da decisora → o portão barra (nada gravado nem enviado); o Reprocessar segue e os SETs saem", async () => {
  let n = 0;
  const c: ReturnType<typeof cenario> = cenario({ conversaoHoje: (i) => { if (++n === 2) c.avancar(50_000); return mesmaDecisao(i); } });
  const r = await c.rodar();
  contem(causa(r.body), "nada enviado", "barrado antes da intenção");
  igual(c.escritas(), [], "nenhum SET com a decisora velha");
  igual(c.ledger.some((l) => l.fase === "intencao"), false, "nem intenção");
  await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "os SETs saem na retomada (antes: Reprocessar travado para sempre)");
});

Deno.test("1.5-B 3ª portão pré-intenção: a Etapa depois de um Alterar lento → nada gravado nem enviado para a Etapa", async () => {
  // A decisora começa ≥ 61s depois da entrada: 46s de idade só aos 107s, depois do prazo de intenção (105s).
  const c = cenario();
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "alterar_recebimento" && l.fase === "intencao") { uma = false; c.avancar(47_000); } return false; };
  const r = await c.rodar();
  contem(causa(r.body), "sem tempo nesta chamada", "marca do ramo");
  igual(c.escritas(), ["AlterarRecebimento"], "só o Alterar saiu");
  igual(c.ledger.some((l) => l.operacao === "alterar_etapa"), false, "nem intenção da Etapa");
});

Deno.test("1.5-B 2ª portão pós-intenção: deadline curto depois de gravar a intenção → não enviado com motivo honesto", async () => {
  // decisora aos 61s; a intenção leva 60s → envio aos 121s: decisora com 60s (< 61), deadline restante 19s (< 20)
  const c = cenario();
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "alterar_recebimento" && l.fase === "intencao") { uma = false; c.avancar(60_000); } return false; };
  const r = await c.rodar();
  contem(causa(r.body), "sem tempo para enviar depois de gravar a intenção", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(semCoord(c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "resultado")!.detalhe), { nao_enviado: true }, "ledger");
});

Deno.test("1.5-B 3ª P0: frescor conta do INÍCIO da consulta — resposta lenta não rejuvenesce a informação", async () => {
  // a 1ª consulta captura o estado em t=0 e a resposta chega em t=20s; o cadastro termina em t=62s com o
  // Omie já na etapa 20 → idade REAL 62s (não 42s): reconsulta, vê a mudança, zero escritas
  const c = cenario({ transitoConsulta: 20_000 });
  let uma = true;
  c.ganchos["antes:ConsultarProduto"] = () => { if (uma) { uma = false; c.avancar(42_000); c.omie.cEtapa = "20"; } };
  const r = await c.rodar();
  contem(causa(r.body), "a NF mudou no Omie desde a 1ª consulta", "reconsultou e viu a etapa 20");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("C2b-i (era 1.5-B 3ª P1.6): Concluir retomável (não envio provado) + humano muda a etapa no Omie → o Reprocessar NÃO reenvia SET; para em retomada", async () => {
  const c = cenario();
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "concluir_recebimento" && l.fase === "intencao") { uma = false; c.avancar(62_000); } return false; };
  await ateOsSets(c);
  await c.rodar(); // Concluir: intenção demora → não envio provado pela RPC
  c.omie.cEtapa = "10";
  const antes = c.escritas().length;
  const r2 = await c.rodar();
  igual(c.escritas().length, antes, "nenhuma escrita nova (nem SET, nem Concluir)");
  igual(r2.body.em_retomada, true, "em retomada");
  contem(causa(r2.body), "etapa", "a revalidação viu a etapa fora da 40");
  if (/receba (a NF |esta NF )?no Omie/.test(String(r2.body.erro))) throw new Error("orientou receber no Omie em retomada");
});

Deno.test("1.5-B 3ª P1.8: o Omie já mostrou recebida (reconciliado no ledger) e depois mostra aberta → nem reconciliar nem efetivar orientam receber; motivo e status intactos", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "nao_enviado" }];
  await ateOsSets(c);
  await c.rodar();
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; c.omie.itens[0].qRec = 54; // humano recebeu, com outra quantidade
  await c.rodar({ acao: "reconciliar" });
  const motivo = c.nfe.efetivacao_erro; const status = c.nfe.status;
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40"; c.omie.itens[0].qRec = 3; // leitura regressiva
  const r1 = await c.rodar({ acao: "reconciliar" });
  const r2 = await c.rodar();
  for (const r of [r1, r2]) {
    if (r.body.modo === "aberta_no_omie") throw new Error("orientou receber de novo");
    contem(causa(r.body), "NÃO receba de novo", "marca do ramo");
  }
  igual([c.nfe.efetivacao_erro, c.nfe.status], [motivo, status], "motivo e status intactos");
});

Deno.test("1.5-B 3ª P1.8: NF efetivada + leitura inconclusiva (cancelada ausente) → continua efetivada", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "corpo", corpo: { nIdReceb: 777, cCodStatus: "0" }, aplica: true }];
  await ateOsSets(c);
  await c.rodar();
  await c.rodar({ acao: "reconciliar" });
  igual(c.nfe.status, "efetivado", "efetivada");
  c.omie.cCancelada = undefined as unknown as string;
  await c.rodar();
  igual(c.nfe.status, "efetivado", "não regride para parcial");
});

Deno.test("1.5-B 3ª P1: teto de produtos distintos — acima de 40 recusa antes de qualquer escrita; 40 conclui", async () => {
  const n41 = Array.from({ length: 41 }, () => ({}));
  const c = cenario({ itens: n41, omieItens: n41 });
  const r = await c.rodar();
  contem(causa(r.body), "41 produtos distintos", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.chamadas.some((x) => x.metodo === "ConsultarProduto"), false, "nem consulta cadastro");
  const n40 = Array.from({ length: 40 }, () => ({}));
  const c40 = cenario({ itens: n40, omieItens: n40 });
  await ateOsSets(c40);
  const r40 = await c40.rodar();
  igual(r40.body.aguardando_confirmacao, true, "40 conclui");
});

Deno.test("1.5-B 3ª P1.5: código de status malformado (array) nunca é sucesso, nem com faultstring benigna", () => {
  const w = (corpo: Record<string, unknown>) => classificarRespostaEscrita({ httpOk: true, status: 200, body: corpo }, 777).tipo;
  igual(w({ nIdReceb: 777, cCodStatus: "0", codigo_status: [5] }), "indeterminada", "alias array");
  igual(w({ nIdReceb: 777, cCodStatus: "0", codigo_status: [5], faultstring: "Recebimento já está na etapa 40" }), "indeterminada", "alias array + benigno");
  igual(w({ nIdReceb: 777, cCodStatus: { v: 0 } }), "indeterminada", "cCodStatus objeto");
});

Deno.test("1.5-B 3ª P1.8: NF efetivada no formato ANTIGO (sem reconciliado no ledger) + Concluir no histórico + leitura inconclusiva → continua efetivada", async () => {
  const c = cenario({
    nfe: { status: "efetivado", alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true },
    omie: { cRecebido: "S", cEtapa: "80", cCancelada: undefined as unknown as string },
    ledger: [{ operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: {} } as unknown as RegistroLedger],
  });
  await c.rodar();
  igual(c.nfe.status, "efetivado", "não regride para parcial");
});

Deno.test("1.5-B 3ª: regra suspensa durante a consulta de cadastro → a revalidação antes do 1º SET barra", async () => {
  let suspensa = false;
  const c = cenario({ conversaoHoje: (i) => suspensa ? { status: "desconhecida", conversaoId: null, quantidadeEsperada: null, unidadeEstoque: null } : mesmaDecisao(i) });
  c.ganchos["antes:ConsultarProduto"] = () => { suspensa = true; };
  const r = await c.rodar();
  contem(causa(r.body), "a regra de conversão mudou", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 2, "inicial + decisora");
});

// ── Codex 1.5-B (4ª re-verificação) ───────────────────────────────────────────────────────────

Deno.test("1.5-B 4ª P0: a revalidação VÊ a NF recebida → evidência no ledger; leituras regressivas depois não soltam o Concluir nem orientam receber", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.chamadas.length = 0;
  // a decisora do Concluir (2ª consulta da retomada) vê a NF recebida
  c.ganchos["antes:ConsultarRecebimento"] = () => {
    if (c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === 1) { c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; }
  };
  await c.rodar();
  igual(c.ledger.filter((l) => l.operacao === "omie_recebida_vista").map((l) => asRecordT(l.detalhe).origem), ["revalidar"], "evidência gravada pela revalidação");
  c.ganchos["antes:ConsultarRecebimento"] = () => {};
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  const r2 = await c.rodar();
  const r3 = await c.rodar({ acao: "reconciliar" });
  igual(c.escritas().includes("ConcluirRecebimento"), false, "sem Concluir");
  for (const r of [r2, r3]) contem(causa(r.body), "NÃO receba de novo", "marca do ramo");
});

Deno.test("1.5-B 4ª P0: recebida vista na reconsulta antes do 1º SET → a tentativa seguinte, com leitura regressiva, não escreve nada", async () => {
  const c = cenario();
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "politica_lote") { uma = false; c.avancar(50_000); } return false; };
  c.ganchos["antes:ConsultarRecebimento"] = () => {
    if (c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === 1) { c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; }
  };
  await c.rodar();
  c.ganchos["antes:ConsultarRecebimento"] = () => {};
  c.omie.cRecebido = "N"; c.omie.cEtapa = "10";
  await c.rodar();
  igual(c.escritas(), [], "zero escritas nas duas");
});

Deno.test("1.5-B 4ª P1.8: efetivada antiga (sem reconciliado) + leitura N/40 ou N/80 → nem regride nem orienta receber, nas duas ações", async () => {
  for (const etapa of ["40", "80"]) {
    const c = cenario({
      nfe: { status: "efetivado", alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true },
      omie: { cRecebido: "N", cEtapa: etapa },
      ledger: [{ operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: {} } as unknown as RegistroLedger],
    });
    const r1 = await c.rodar();
    const r2 = await c.rodar({ acao: "reconciliar" });
    igual(c.nfe.status, "efetivado", `N/${etapa}: continua efetivada`);
    for (const r of [r1, r2]) {
      if (r.body.modo === "aberta_no_omie") throw new Error("orientou receber");
      contem(causa(r.body), "NÃO receba de novo", `N/${etapa}: marca do ramo`);
    }
  }
});

Deno.test("1.5-B 5ª: o cadastro passa a controlar lote DEPOIS da rodada desta chamada → risco aceito nos SETs; a retomada consulta de novo e barra o Concluir", async () => {
  // Contrato "cadastro nesta chamada" (founder, 2026-12-19): o cadastro vale na chamada em que foi consultado,
  // antes da decisora; um produto que passa a controlar lote nesses minutos deixa estoque sem lote (corrigível).
  const cad: Record<number, string | null> = { 501: "N" };
  const c = cenario({ cadastro: cad });
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "politica_lote") { uma = false; c.avancar(46_000); cad[501] = "S"; } return false; };
  await ateOsSets(c);
  const r = await c.rodar();
  contem(causa(r.body), "controla lote no Omie", "marca do ramo");
  igual(c.escritas().includes("ConcluirRecebimento"), false, "sem Concluir");
});

Deno.test("1.5-B 4ª P1: Reprocessar SEM escrita nesta chamada reaproveita a decisora dos SETs (posterior ao cadastro) → conclui sem a 2ª espera", async () => {
  const c = cenario({ omie: { cEtapa: "40" } });
  const r1 = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento"], "1ª: só o Alterar (a etapa já está na 40)");
  contem(causa(r1.body), "conclusão adiada", "1ª: o Concluir fica para o Reprocessar");
  const antes = c.chamadas.length;
  const r2 = await c.rodar();
  igual(r2.body.aguardando_confirmacao, true, "2ª conclui");
  const novas = c.chamadas.slice(antes).map((x) => x.metodo);
  igual(novas, ["ConsultarRecebimento", "ConsultarProduto", "ConsultarRecebimento", "ConcluirRecebimento"], "inicial, cadastro, decisora, Concluir — sem 2ª espera");
  igual(semCoord(c.ledger.filter((l) => l.operacao === "revalidar").at(-1)!.detalhe), { reaproveitada: true }, "decisora reaproveitada");
});

Deno.test("1.5-B 4ª P1: etapa 40 comprovada pela consulta → a Etapa NÃO é reenviada (nem a benigna recorrente trava)", async () => {
  const c = cenario({ omie: { cEtapa: "40" } });
  c.roteiro.AlterarEtapaRecebimento = [{ tipo: "fault", msg: "Recebimento já está na etapa 40" }];
  await c.rodar();
  const r = await c.rodar();
  igual(c.escritas().includes("AlterarEtapaRecebimento"), false, "Etapa não enviada");
  igual(c.nfe.alterar_etapa_ok, false, "flag não liga sem sucesso do app");
  igual(r.body.aguardando_confirmacao, true, "conclui");
});

Deno.test("1.5-B 4ª P1.5: código malformado na LEITURA ([0], []) nunca autoriza", async () => {
  igual(classificarRespostaOmie({ httpOk: true, body: { cCodStatus: [0] } }).sucesso, false, "[0]");
  igual(classificarRespostaOmie({ httpOk: true, body: { codigo_status: [] } }).sucesso, false, "[]");
  let n = 0;
  const c = cenario({ consultaExtra: () => (++n === 2 ? { cCodStatus: [0] } : null) });
  await c.rodar();
  igual(c.escritas().includes("ConcluirRecebimento"), false, "revalidação malformada: sem Concluir");
});

Deno.test("1.5-B 4ª P2: a intenção do Alterar registra o instante REAL da consulta de cadastro", async () => {
  const c = cenario();
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "politica_lote") { uma = false; c.avancar(30_000); } return false; };
  await c.rodar();
  const int = c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "intencao")!;
  igual(asRecordT(asRecordT(int.detalhe).politica_lote).consultado_em, "2026-12-15T12:00:00.000Z", "instante da consulta, não do registro");
});

Deno.test("1.5-B 4ª: COM escrita nesta chamada o Concluir exige decisora nova — o local muda durante o cadastro da retomada → sem Concluir", async () => {
  const c = cenario({ omie: { cEtapa: "40" } });
  const r1 = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento"], "1ª: só o Alterar (Etapa já em 40), sem Concluir");
  contem(causa(r1.body), "conclusão adiada", "1ª: depois da escrita, a decisora do Concluir não cabe");
  let n = 0;
  c.ganchos["antes:ConsultarProduto"] = () => { n++; c.omie.itens[0].local = 13; };
  const r2 = await c.rodar();
  igual(n, 1, "o gancho rodou no cadastro da retomada");
  igual(c.escritas(), ["AlterarRecebimento"], "2ª: sem Concluir");
  contem(causa(r2.body), "a NF mudou no Omie desde a 1ª consulta", "a decisora (posterior ao cadastro) viu a mudança");
});

// ── Codex 1.5-B (5ª re-verificação): contrato "cadastro nesta chamada" ─────────────────────────

for (const [nome, mudar, marca] of [
  ["cancelada", (c: ReturnType<typeof cenario>) => { c.omie.cCancelada = "S"; }, "cCancelada = S"],
  ["recebida fora do app", (c: ReturnType<typeof cenario>) => { c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; }, "cRecebido = S"],
  ["quantidade 3 → 54", (c: ReturnType<typeof cenario>) => { c.omie.itens[0].qRec = 54; }, "54"],
  ["local 12 → 13", (c: ReturnType<typeof cenario>) => { c.omie.itens[0].local = 13; }, "local de estoque 13 ≠ 12"],
] as const) {
  Deno.test(`1.5-B 5ª P0.1: retomada — NF ${nome} no Omie DURANTE o ConsultarProduto → a decisora (posterior ao cadastro) barra o Concluir`, async () => {
    const c = cenario();
    await ateOsSets(c);
    c.ganchos["antes:ConsultarProduto"] = () => { c.avancar(2_000); mudar(c); };
    const r = await c.rodar();
    igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "Concluir não sai");
    contem(causa(r.body), marca, "marca do ramo");
    igual(c.ledger.some((l) => l.operacao === "revalidar" && asRecordT(l.detalhe).reaproveitada === true), false, "nada reaproveitado da consulta inicial");
  });
}

Deno.test("1.5-B 5ª P0.2: consulta INICIAL vê recebida e só o UPDATE para efetivado falha → a evidência fica; a leitura regressiva depois não escreve", async () => {
  const c = cenario({ nfe: { status: "conferido" }, omie: { cRecebido: "S", cEtapa: "80" } });
  c.falhas.atualizar = (p) => p.status === "efetivado";
  const r1 = await c.rodar();
  igual(r1.body.modo, "estado_nao_gravado", "o UPDATE falhou");
  const ev = c.ledger.find((l) => l.operacao === "omie_recebida_vista")!;
  igual(asRecordT(ev.detalhe).origem, "consultar", "evidência da consulta inicial, gravada ANTES do UPDATE");
  c.falhas.atualizar = () => false;
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  const r2 = await c.rodar();
  const r3 = await c.rodar({ acao: "reconciliar" });
  igual(c.escritas(), [], "zero escritas");
  for (const r of [r2, r3]) contem(causa(r.body), "NÃO receba de novo", "marca do ramo");
});

Deno.test("1.5-B 5ª P0.2: recebida com cCancelada AUSENTE → evidência gravada mesmo assim; a leitura regressiva depois não escreve", async () => {
  const c = cenario({ omie: { cRecebido: "S", cCancelada: null, cEtapa: "80" } });
  const r1 = await c.rodar();
  contem(causa(r1.body), "estado da NF no Omie desconhecido", "a própria chamada não se diz 'regressiva'");
  igual(c.ledger.some((l) => l.operacao === "omie_recebida_vista"), true, "evidência gravada");
  c.omie.cRecebido = "N"; c.omie.cCancelada = "N"; c.omie.cEtapa = "10";
  const r2 = await c.rodar();
  contem(causa(r2.body), "NÃO receba de novo", "leitura regressiva");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B 5ª P0.2: a evidência não grava na consulta INICIAL → falha fechado: nada muda; a marca durável segura a regressiva seguinte", async () => {
  const c = cenario({ omie: { cRecebido: "S", cEtapa: "80" } });
  c.falhas.registrar = (l) => l.operacao === "omie_recebida_vista";
  const r1 = await c.rodar();
  igual(r1.body.modo, "evidencia_nao_gravada", "modo");
  igual(c.nfe.status, "conferido", "status intacto (não virou efetivado sem a evidência)");
  contem(c.nfe.efetivacao_erro, MARCA_RECEBIDA_VISTA, "marca durável no motivo");
  c.omie.cRecebido = "N"; c.omie.cEtapa = "10";
  const r2 = await c.rodar();
  contem(causa(r2.body), "NÃO receba de novo", "a marca vale como evidência");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B 5ª P0.2: a evidência não grava na decisora dos SETs → recusa sem escrever, a marca sobrevive ao motivo da recusa", async () => {
  const c = cenario();
  c.falhas.registrar = (l) => l.operacao === "omie_recebida_vista";
  c.ganchos["antes:ConsultarRecebimento"] = () => {
    if (c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === 1) { c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; }
  };
  const r1 = await c.rodar();
  igual(c.escritas(), [], "nenhum SET");
  contem(causa(r1.body), "não conseguiu gravar essa evidência", "marca do ramo");
  contem(c.nfe.efetivacao_erro, MARCA_RECEBIDA_VISTA, "o motivo da recusa preserva a marca");
  c.ganchos["antes:ConsultarRecebimento"] = () => {};
  c.falhas.registrar = () => false;
  c.omie.cRecebido = "N"; c.omie.cEtapa = "10";
  await c.rodar();
  igual(c.escritas(), [], "a tentativa seguinte, com leitura regressiva, não escreve");
});

Deno.test("1.5-B 5ª P0.2: a evidência não grava na decisora do Concluir → Concluir não sai; o Reprocessar com leitura regressiva também não", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.falhas.registrar = (l) => l.operacao === "omie_recebida_vista";
  c.ganchos["antes:ConsultarRecebimento"] = () => {
    if (c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === 3) { c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; }
  };
  const r1 = await c.rodar();
  contem(causa(r1.body), "não conseguiu gravar essa evidência", "marca do ramo");
  contem(c.nfe.efetivacao_erro, MARCA_RECEBIDA_VISTA, "marca durável");
  c.ganchos["antes:ConsultarRecebimento"] = () => {};
  c.falhas.registrar = () => false;
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  const r2 = await c.rodar();
  contem(causa(r2.body), "NÃO receba de novo", "leitura regressiva");
  igual(c.escritas().includes("ConcluirRecebimento"), false, "nunca o Concluir");
});

Deno.test("1.5-B 5ª P1.5: 31 produtos a 1,5s por consulta de cadastro → SETs na 1ª, Concluir na retomada (rodada única por chamada)", async () => {
  const n31 = Array.from({ length: 31 }, () => ({}));
  const c = cenario({ itens: n31, omieItens: n31 });
  c.ganchos["antes:ConsultarProduto"] = () => c.avancar(1_500);
  await ateOsSets(c);
  const r = await c.rodar();
  igual(r.body.aguardando_confirmacao, true, "a retomada conclui");
  igual(c.escritas(), ESCRITAS, "um Concluir, sem repetir SET");
});

Deno.test("1.5-B 5ª P1.6: cCodStatus/codigo_status null PRESENTES reprovam a leitura e deixam a escrita indeterminada", async () => {
  igual(classificarRespostaOmie({ httpOk: true, body: { cCodStatus: null } }).sucesso, false, "leitura: cCodStatus null");
  igual(classificarRespostaOmie({ httpOk: true, body: { codigo_status: null } }).sucesso, false, "leitura: codigo_status null");
  igual(classificarRespostaOmie({ httpOk: true, body: {} }).sucesso, true, "leitura: chaves ausentes seguem valendo");
  const w = (corpo: Record<string, unknown>) => classificarRespostaEscrita({ httpOk: true, status: 200, body: corpo }, 777).tipo;
  igual(w({ nIdReceb: 777, cCodStatus: "0", codigo_status: null }), "indeterminada", "escrita: codigo_status null");
  igual(w({ nIdReceb: 777, cCodStatus: null }), "indeterminada", "escrita: cCodStatus null");
  for (const extra of [{ cCodStatus: null }, { codigo_status: null }]) {
    let ligado = false;
    let n = 0;
    // a decisora do Concluir (2ª consulta da retomada) volta com o código null presente
    const c = cenario({ consultaExtra: () => (ligado && ++n === 2 ? extra : null) });
    await ateOsSets(c);
    ligado = true;
    const r = await c.rodar();
    igual(c.escritas().includes("ConcluirRecebimento"), false, `decisora com ${JSON.stringify(extra)}: sem Concluir`);
    contem(causa(r.body), "malformado", "marca do ramo");
  }
  const cw = cenario();
  cw.roteiro.ConcluirRecebimento = [{ tipo: "corpo", corpo: { nIdReceb: 777, cCodStatus: "0", codigo_status: null }, aplica: true }];
  await ateOsSets(cw);
  const rw = await cw.rodar();
  contem(causa(rw.body), "malformado", "Concluir com codigo_status null: indeterminada");
  igual(cw.nfe.concluir_recebimento_ok, false, "flag não liga");
});

// ── Codex 1.5-B (6ª re-verificação) ───────────────────────────────────────────────────────────

for (const [ponto, alvo] of [["consulta inicial", 1], ["decisora dos SETs", 2]] as const) {
  Deno.test(`1.5-B 6ª P0.1: ${ponto} vê S com código de status null → evidência gravada mesmo com a leitura recusada; a regressiva seguinte não escreve`, async () => {
    let n = 0;
    let malformar = true;
    const c = cenario({ consultaExtra: () => (malformar && ++n === alvo ? { cCodStatus: null } : null) });
    c.ganchos["antes:ConsultarRecebimento"] = () => {
      if (malformar && c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === alvo - 1) { c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; }
    };
    await c.rodar();
    igual(c.ledger.some((l) => l.operacao === "omie_recebida_vista"), true, "evidência gravada");
    malformar = false;
    c.ganchos["antes:ConsultarRecebimento"] = () => {};
    c.omie.cRecebido = "N"; c.omie.cEtapa = "10";
    const r2 = await c.rodar();
    contem(causa(r2.body), "NÃO receba de novo", "leitura regressiva");
    igual(c.escritas(), [], "zero escritas");
  });
}

Deno.test("1.5-B 6ª P0.1: decisora do Concluir vê S com codigo_status null → evidência; o Reprocessar N/40 não envia o Concluir", async () => {
  let ligado = false;
  let n = 0;
  const c = cenario({ consultaExtra: () => (ligado && ++n === 2 ? { codigo_status: null } : null) });
  await ateOsSets(c);
  ligado = true;
  c.ganchos["antes:ConsultarRecebimento"] = () => {
    if (ligado && n === 1) { c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; }
  };
  const r1 = await c.rodar();
  contem(causa(r1.body), "malformado", "a leitura malformada não autoriza");
  igual(c.ledger.filter((l) => l.operacao === "omie_recebida_vista").map((l) => asRecordT(l.detalhe).origem), ["revalidar"], "evidência da decisora");
  ligado = false;
  c.ganchos["antes:ConsultarRecebimento"] = () => {};
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  const r2 = await c.rodar();
  contem(causa(r2.body), "NÃO receba de novo", "leitura regressiva");
  igual(c.escritas().includes("ConcluirRecebimento"), false, "nunca o Concluir");
});

Deno.test("1.5-B 6ª P1.3: retomada com etapa 40 comprovada e flag desligada, 31 produtos e latências realistas → conclui dentro do prazo", async () => {
  const n31 = Array.from({ length: 31 }, () => ({}));
  const c: ReturnType<typeof cenario> = cenario({
    itens: n31, omieItens: n31, omie: { cEtapa: "40" },
    conversaoHoje: (i) => { c.avancar(250); return mesmaDecisao(i); }, // ~2s por lote de 8
  });
  c.ganchos["antes:ConsultarProduto"] = () => c.avancar(1_500);
  c.ganchos["antes:ConsultarRecebimento"] = () => c.avancar(15_000);
  const r1 = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento"], "1ª: só o Alterar (a etapa já está na 40)");
  contem(causa(r1.body), "conclusão adiada", "1ª: adiada");
  igual(c.nfe.alterar_etapa_ok, false, "flag da etapa desligada");
  const r2 = await c.rodar();
  igual(r2.body.aguardando_confirmacao, true, "a retomada conclui (antes: a 2ª checagem de conversão passava dos 105s)");
  igual(c.escritas(), ["AlterarRecebimento", "ConcluirRecebimento"], "sem SET de etapa");
});

Deno.test("1.5-B 6ª P1.4: motivo 'receba a NF no Omie' obsoleto → a leitura regressiva o troca; divergência legítima fica", async () => {
  const c = cenario({ escrita: [] });
  await c.rodar();
  contem(c.nfe.efetivacao_erro, "receba a NF no Omie", "motivo da escrita desligada");
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  c.falhas.atualizar = (p) => p.status === "efetivado";
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "estado_nao_gravado", "só o UPDATE para efetivado falhou");
  c.falhas.atualizar = () => false;
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  const r2 = await c.rodar({ acao: "reconciliar" });
  contem(causa(r2.body), "NÃO receba de novo", "resposta de segurança");
  if (/receba a NF no Omie/.test(c.nfe.efetivacao_erro ?? "")) throw new Error(`o motivo persistido ainda orienta receber: ${c.nfe.efetivacao_erro}`);
  contem(c.nfe.efetivacao_erro, "NÃO receba de novo", "motivo trocado pela orientação de segurança");
});

Deno.test("1.5-B 6ª P2: a marca só vale como PREFIXO reservado — citada no meio de uma mensagem não bloqueia a NF", async () => {
  const c = cenario({ nfe: { efetivacao_erro: `consultar: erro do Omie citando ${MARCA_RECEBIDA_VISTA} no texto` } });
  await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "os SETs saem: não houve S visto");
  const c2 = cenario({ nfe: { efetivacao_erro: `${MARCA_RECEBIDA_VISTA} evidencia: x` } });
  const r2 = await c2.rodar();
  contem(causa(r2.body), "NÃO receba de novo", "com o prefixo, vale como evidência");
  igual(c2.escritas(), [], "zero escritas");
});

// ── Pendência de consulta (founder, 2026-12-19 — Codex 1.5-B P0.2 6ª rodada) ─────────────────────

Deno.test("1.5-B pendência: o banco recusa o INSERT da evidência E a marca → a pendência fica aberta; com o banco de volta e leitura N/40, a NF trava (sem Concluir)", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  c.falhas.registrar = (l) => l.operacao === "omie_recebida_vista";
  c.falhas.atualizar = (p) => "efetivacao_erro" in p;
  const r1 = await c.rodar();
  igual(r1.body.modo, "evidencia_nao_gravada", "1ª: a evidência não gravou");
  igual(c.ledger.some((l) => l.operacao === "consulta_resolvida" && asRecordT(l.detalhe).execucao === c.ledger.filter((x) => x.operacao === "consulta_pendente").at(-1)!.detalhe!.execucao), false, "pendência desta execução NÃO fechada");
  c.falhas.registrar = () => false;
  c.falhas.atualizar = () => false;
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  const r2 = await c.rodar();
  const r3 = await c.rodar({ acao: "reconciliar" });
  for (const r of [r2, r3]) contem(causa(r.body), "a NF fica travada no app", "marca do ramo");
  igual(c.escritas().includes("ConcluirRecebimento"), false, "nunca o Concluir");
  // destrava pela consulta que mostra recebida
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  const r4 = await c.rodar({ acao: "reconciliar" });
  igual(r4.body.modo, "reconciliado", "a consulta que vê S destrava pela reconciliação");
});

Deno.test("1.5-B pendência: não grava antes da consulta → nada é consultado nem enviado", async () => {
  const c = cenario();
  c.falhas.registrar = (l) => l.operacao === "consulta_pendente";
  const r = await c.rodar();
  igual(r.body.modo, "pendencia_nao_gravada", "modo");
  igual(r.http, 500, "http");
  igual(c.chamadas.length, 0, "zero chamadas ao Omie");
});

Deno.test("1.5-B pendência: execução normal fecha a própria pendência; a seguinte não trava", async () => {
  const c = cenario();
  await ateOsSets(c);
  const pend = c.ledger.filter((l) => l.operacao === "consulta_pendente").map((l) => asRecordT(l.detalhe).execucao);
  const res = c.ledger.filter((l) => l.operacao === "consulta_resolvida").map((l) => asRecordT(l.detalhe).execucao);
  igual(res, pend, "a pendência da execução foi fechada por ela mesma");
  const r = await c.rodar();
  igual(r.body.aguardando_confirmacao, true, "a retomada segue normalmente");
});

Deno.test("1.5-B pendência: a resolução não grava → a próxima execução trava (fail-closed), zero escritas", async () => {
  const c = cenario();
  c.falhas.registrar = (l) => l.operacao === "consulta_resolvida";
  const r1 = await c.rodar({ acao: "reconciliar" });
  igual(r1.body.ledger_incompleto, true, "a resposta avisa");
  c.falhas.registrar = () => false;
  const r2 = await c.rodar();
  contem(causa(r2.body), "a NF fica travada no app", "trava");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-B pendência: só o INSERT falha e a marca grava → a pendência fecha (a marca já é durável)", async () => {
  const c = cenario({ omie: { cRecebido: "S", cEtapa: "80" } });
  c.falhas.registrar = (l) => l.operacao === "omie_recebida_vista";
  await c.rodar();
  igual(c.ledger.some((l) => l.operacao === "consulta_resolvida"), true, "pendência fechada");
  contem(c.nfe.efetivacao_erro, MARCA_RECEBIDA_VISTA, "a marca é a evidência");
});

// ── Codex 1.5-B (7ª re-verificação) ───────────────────────────────────────────────────────────

Deno.test("1.5-B 7ª P0: duas execuções no MESMO milissegundo — a 2ª não resolve a pendência da 1ª; a NF trava e o Concluir nunca sai", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  c.falhas.registrar = (l) => l.operacao === "omie_recebida_vista";
  c.falhas.atualizar = (p) => "efetivacao_erro" in p;
  const rA = await c.rodar({ acao: "reconciliar" });
  igual(rA.body.modo, "evidencia_nao_gravada", "A: evidência perdida");
  c.falhas.registrar = () => false;
  c.falhas.atualizar = () => false;
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  const rB = await c.rodarMesmoInstante({ acao: "reconciliar" });
  igual(rB.body.modo, "throttle", "B (mesmo lockTs) cai na trava do Omie e fecha a PRÓPRIA pendência");
  const pend = c.ledger.filter((l) => l.operacao === "consulta_pendente").map((l) => asRecordT(l.detalhe).execucao);
  igual(new Set(pend).size, pend.length, "cada execução tem id próprio");
  const rC = await c.rodar();
  contem(causa(rC.body), "a NF fica travada no app", "C também trava");
  igual(c.escritas().includes("ConcluirRecebimento"), false, "nunca o Concluir");
});

Deno.test("1.5-B 7ª P1.4: cada motivo interno que orienta receber no Omie, como o fluxo o grava, é reconhecido (com e sem a marca)", async () => {
  const motivos: string[] = [];
  const c1 = cenario({ escrita: [] });
  await c1.rodar();
  motivos.push(c1.nfe.efetivacao_erro ?? "");
  const n41 = Array.from({ length: 41 }, () => ({}));
  const c2 = cenario({ itens: n41, omieItens: n41 });
  await c2.rodar();
  motivos.push(c2.nfe.efetivacao_erro ?? "");
  const c3 = cenario({ cadastro: { 501: "S" } });
  await c3.rodar();
  motivos.push(c3.nfe.efetivacao_erro ?? "");
  const c4 = cenario({ omie: { cEtapa: "80" } });
  await c4.rodar();
  motivos.push(c4.nfe.efetivacao_erro ?? "");
  // O motivo da v2.4 para o Concluir não enviado (a v2.5 retoma o Concluir em vez de mandar receber) continua
  // reconhecido como obsoleto: NFs antigas ainda o têm persistido.
  motivos.push('concluir_recebimento: a conclusão anterior NÃO foi enviada ao Omie e um novo pedido ainda não é possível pelo app — receba a NF no Omie e use "Já recebida no Omie?"');
  for (const [i, m] of motivos.entries()) {
    if (!ehMotivoReceberManualObsoleto(m)) throw new Error(`motivo ${i + 1} não reconhecido: ${m}`);
    if (!ehMotivoReceberManualObsoleto(`${MARCA_RECEBIDA_VISTA} ${m}`)) throw new Error(`motivo ${i + 1} com marca não reconhecido`);
  }
  for (const m of [
    "consultar: Divergência no item 23. NÃO receba a NF no Omie sem conferir o lote.",
    `${motivos[0]} | alterar_recebimento: rejeitada`,
    `reconciliar: ${motivos[3]}`,
  ]) if (ehMotivoReceberManualObsoleto(m)) throw new Error(`texto de terceiros/composto reconhecido como obsoleto: ${m}`);
});

Deno.test("1.5-B 7ª P1.4: divergência de terceiros que cita 'receba a NF no Omie' é PRESERVADA na leitura regressiva", async () => {
  const legit = "consultar: Divergência no item 23. NÃO receba a NF no Omie sem conferir o lote.";
  const c = cenario({ nfe: { status: "efetivado", efetivacao_erro: legit } });
  const r = await c.rodar({ acao: "reconciliar" });
  contem(causa(r.body), "NÃO receba de novo", "leitura regressiva");
  igual(c.nfe.efetivacao_erro, legit, "texto legítimo intacto");
});

Deno.test("1.5-B 7ª P1.4: S com identidade válida e REDUNDANT na consulta inicial → evidência E o motivo 'receba no Omie' trocado", async () => {
  const c = cenario({ escrita: [] });
  await c.rodar();
  contem(c.nfe.efetivacao_erro, "receba a NF no Omie", "motivo da escrita desligada");
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  c.consultaComCorpo.push({ faultstring: "Consumo redundante detectado (REDUNDANT)" });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "throttle", "saída antecipada");
  igual(c.ledger.some((l) => l.operacao === "omie_recebida_vista"), true, "evidência");
  if (/receba a NF no Omie/.test(c.nfe.efetivacao_erro ?? "")) throw new Error(`orientação obsoleta ficou: ${c.nfe.efetivacao_erro}`);
  contem(c.nfe.efetivacao_erro, "NÃO receba de novo", "orientação de segurança");
});

Deno.test("1.5-B 7ª P1.4: NF efetivada com motivo interno 'receba a NF no Omie' antigo, sem S nesta chamada → a leitura regressiva troca o motivo", async () => {
  const antigo = 'escrita_desligada: escrita no Omie pelo app ainda desligada para o armazém OB — receba a NF no Omie e use "Já recebida no Omie?"';
  const c = cenario({ nfe: { status: "efetivado", efetivacao_erro: antigo } });
  const r = await c.rodar({ acao: "reconciliar" });
  contem(causa(r.body), "NÃO receba de novo", "leitura regressiva");
  igual(c.ledger.some((l) => l.operacao === "omie_recebida_vista"), false, "nenhum S nesta chamada");
  contem(c.nfe.efetivacao_erro, "leitura_regressiva: ", "motivo trocado pelo ramo da regressiva");
});

// ── Codex 1.5-B (8ª re-verificação) ───────────────────────────────────────────────────────────

Deno.test("1.5-B 8ª P1.1 (C1): as 2 tentativas de uma orientação falham → a próxima orientação da MESMA chamada tem orçamento próprio e troca", async () => {
  const c = cenario({ escrita: [] });
  c.falhas.registrar = (l) => l.operacao === "consulta_resolvida";
  await c.rodar();
  contem(c.nfe.efetivacao_erro, "receba a NF no Omie", "A: motivo da escrita desligada, pendência aberta");
  c.falhas.registrar = () => false;
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80"; c.omie.cCancelada = null;
  let n = 0;
  c.falhas.atualizar = (p) => "efetivacao_erro" in p && ++n <= 2; // as 2 tentativas do notar falham
  const r = await c.rodar();
  igual(c.ledger.some((l) => l.operacao === "omie_recebida_vista"), true, "B: evidência gravada");
  contem(causa(r.body), "a NF fica travada no app", "B: leitura regressiva pela pendência aberta de A");
  igual(n >= 3, true, "tentou de novo depois das 2 falhas da 1ª orientação");
  // C1: as 2 falhas atingem a orientação ANTECIPADA (pendência alheia); a 3ª tentativa é a do notar (recebida).
  contem(c.nfe.efetivacao_erro, "o Omie mostrou esta NF recebida", "a 3ª tentativa gravou a orientação de recebida");
  if (/receba a NF no Omie/.test(c.nfe.efetivacao_erro ?? "")) throw new Error(`orientação obsoleta ficou: ${c.nfe.efetivacao_erro} | ${JSON.stringify(r.body)}`);
});

Deno.test("1.5-B 8ª P1.2: motivo LEGADO 'requer conferência/recebimento manual' é reconhecido (com e sem a marca) e trocado na regressiva", async () => {
  const legado = "inconsistente: etapa 80 sem cRecebido=S no Omie — requer conferência/recebimento manual";
  igual(ehMotivoReceberManualObsoleto(legado), true, "legado");
  igual(ehMotivoReceberManualObsoleto(`${MARCA_RECEBIDA_VISTA} ${legado}`), true, "legado com marca");
  igual(ehMotivoReceberManualObsoleto(`${legado} | x: y`), false, "composto não");
  const c = cenario({ nfe: { status: "efetivado", efetivacao_erro: legado } });
  await c.rodar({ acao: "reconciliar" });
  contem(c.nfe.efetivacao_erro, "leitura_regressiva: ", "trocado");
});

// ── Decisão da 9ª rodada (Codex + Fable): página única com completude provada ─────────────────────

Deno.test("1.5-B 9ª: leitura do ledger falha com divergência persistida → recusa SEM sobrescrever o motivo, ler_ledger no ledger, zero escritas", async () => {
  const legit = "reconsulta: seq 1: qtd recebida 54 ≠ 3";
  const c = cenario({ nfe: { status: "efetivacao_parcial", efetivacao_erro: legit } });
  c.falhas.historico = () => "timeout no offset 11";
  const r = await c.rodar();
  igual(r.body.modo, "recusado", "recusa");
  contem(causa(r.body), "leitura do ledger falhou", "marca do ramo");
  igual(c.nfe.efetivacao_erro, legit, "divergência intacta");
  igual(c.nfe.status, "efetivacao_parcial", "status intacto");
  igual(c.ledger.some((l) => l.operacao === "ler_ledger"), true, "falha registrada");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5-C1 (era 1.5-B 9ª): leitura falha depois de S ter trocado a orientação → a orientação de segurança fica, e nada é consultado", async () => {
  // No C1 a leitura decisória vem ANTES da 1ª consulta: "ver S e a leitura falhar na mesma chamada" não existe
  // mais. O equivalente: uma execução viu S e trocou a orientação; a seguinte falha ao ler o estado.
  const c = cenario({ escrita: [] });
  await c.rodar();
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  c.consultaComCorpo.push({ faultstring: "Consumo redundante detectado (REDUNDANT)" });
  igual((await c.rodar({ acao: "reconciliar" })).body.modo, "throttle", "S + REDUNDANT: saída antecipada");
  contem(c.nfe.efetivacao_erro, "NÃO receba de novo", "a execução com S trocou a orientação");
  c.falhas.historico = () => "timeout";
  c.chamadas.length = 0;
  const r = await c.rodar({ acao: "reconciliar" });
  contem(causa(r.body), "leitura do ledger falhou", "marca do ramo");
  contem(c.nfe.efetivacao_erro, "NÃO receba de novo", "orientação de segurança preservada");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 0, "leitura falhou antes: nada consultado");
});

Deno.test("1.5-B 9ª: leitura falha com motivo interno 'receba a NF no Omie' → trocado pela orientação conservadora", async () => {
  const c = cenario({ escrita: [] });
  await c.rodar();
  c.falhas.historico = () => "timeout";
  await c.rodar();
  if (/receba a NF no Omie/.test(c.nfe.efetivacao_erro ?? "")) throw new Error(`orientação de receber ficou: ${c.nfe.efetivacao_erro}`);
  contem(c.nfe.efetivacao_erro, "NÃO receba no Omie sem conferir", "orientação conservadora");
});

Deno.test("1.5-B 9ª: histórico truncado (sem a pendência desta execução e sem a evidência antiga) → recusa, o Concluir nunca sai", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  await c.rodar({ acao: "reconciliar" }).catch(() => null);
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  // servidor devolve só as linhas mais novas: some a evidência E a própria pendência
  c.falhas.filtrar = (r) => r.operacao !== "omie_recebida_vista" && r.operacao !== "reconciliado" && r.operacao !== "consulta_pendente";
  const r = await c.rodar();
  contem(causa(r.body), "histórico incompleto", "marca do ramo");
  igual(c.escritas().includes("ConcluirRecebimento"), false, "nunca o Concluir");
});

Deno.test("1.5-B 9ª P1 residual: S + REDUNDANT e o 1º UPDATE do motivo falha → 2ª tentativa na mesma chamada troca a orientação", async () => {
  for (const [falhasN, tentativasEsperadas, trocou] of [[0, 1, true], [1, 2, true], [2, 2, false]] as const) {
    const c = cenario({ escrita: [] });
    await c.rodar();
    c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
    c.consultaComCorpo.push({ faultstring: "Consumo redundante detectado (REDUNDANT)" });
    let n = 0;
    c.falhas.atualizar = (p) => "efetivacao_erro" in p && String(p.efetivacao_erro).includes("NÃO receba de novo") && ++n <= falhasN;
    let tentativas = 0;
    const orig = c.falhas.atualizar;
    c.falhas.atualizar = (p) => { if ("efetivacao_erro" in p && String(p.efetivacao_erro).includes("NÃO receba de novo")) tentativas++; return orig(p); };
    const r = await c.rodar({ acao: "reconciliar" });
    igual(r.body.modo, "throttle", `falhas=${falhasN}: saída antecipada`);
    igual(tentativas, tentativasEsperadas, `falhas=${falhasN}: tentativas`);
    igual(/receba a NF no Omie/.test(c.nfe.efetivacao_erro ?? ""), !trocou, `falhas=${falhasN}: orientação`);
    if (!trocou) igual(r.body.ledger_incompleto, true, "duas falhas: ledger_incompleto");
  }
});

// ── 1.5-C1: leitura decisória no PRIMÁRIO (RPC ler_estado_efetivacao_nfe) ─────────────────────────────

Deno.test("1.5-C1: GET atrasado (réplica) diz 'conferido', o primário diz 'efetivado' → decide pelo primário: leitura regressiva, zero escritas", async () => {
  const c = cenario({ nfe: { status: "efetivado", alterar_recebimento_ok: true, alterar_etapa_ok: true, concluir_recebimento_ok: true } });
  c.falhas.nfeGet = (n) => ({ ...n, status: "conferido", alterar_recebimento_ok: false, alterar_etapa_ok: false, concluir_recebimento_ok: false });
  const r = await c.rodar();
  contem(causa(r.body), "já mostrou esta NF recebida antes", "regressiva pelo status do primário");
  igual(c.escritas(), [], "nada escrito no Omie");
  igual(c.nfe.status, "efetivado", "status intacto");
});

Deno.test("1.5-C1 (Codex 3ª P1): leitura falha, GET atrasado com 'receba no Omie' e o primário com a marca de recebida → nada trocado, marca intacta", async () => {
  const persistido = `${MARCA_RECEBIDA_VISTA} consultar: o Omie mostrou esta NF recebida — NÃO receba de novo; use "Já recebida no Omie?" para reconciliar`;
  const c = cenario({ nfe: { efetivacao_erro: persistido } });
  c.falhas.nfeGet = (n) => ({ ...n, efetivacao_erro: 'escrita_desligada: escrita no Omie pelo app ainda desligada para o armazém OB — receba a NF no Omie e use "Já recebida no Omie?"' });
  c.falhas.historico = () => "timeout";
  const r = await c.rodar();
  contem(causa(r.body), "leitura do ledger falhou", "marca do ramo");
  igual(c.nfe.efetivacao_erro, persistido, "motivo do primário intacto (a troca só decide pelo RETURNING, nunca pelo GET)");
});

Deno.test("1.5-C1 (Codex 3ª P1): leitura falha e o RETURNING da tentativa mostra 'receba no Omie' → trocado pela orientação conservadora, com a marca preservada", async () => {
  const manual = `${MARCA_RECEBIDA_VISTA} escrita_desligada: escrita no Omie pelo app ainda desligada para o armazém OB — receba a NF no Omie e use "Já recebida no Omie?"`;
  const c = cenario({ nfe: { efetivacao_erro: manual } });
  c.falhas.nfeGet = (n) => ({ ...n, efetivacao_erro: null }); // GET atrasado nem viu o motivo
  c.falhas.historico = () => "timeout";
  await c.rodar();
  contem(c.nfe.efetivacao_erro, "NÃO receba no Omie sem conferir", "orientação conservadora");
  igual((c.nfe.efetivacao_erro ?? "").startsWith(MARCA_RECEBIDA_VISTA), true, "marca durável preservada");
});

Deno.test("1.5-C1: outro escritor muda o motivo durante a leitura → a troca é compare-and-update e o motivo dele vence", async () => {
  const c = cenario({ escrita: [] });
  await c.rodar();
  contem(c.nfe.efetivacao_erro, "receba a NF no Omie", "pré: motivo manual");
  c.falhas.historico = () => { c.nfe.efetivacao_erro = "reconsulta: divergência gravada por outro escritor"; return "timeout"; };
  await c.rodar();
  igual(c.nfe.efetivacao_erro, "reconsulta: divergência gravada por outro escritor", "CAS: 0 linhas, nada sobrescrito");
});

Deno.test("1.5-C1: a NF trocou de recebimento entre o GET e o primário → recusa sem consultar o Omie", async () => {
  const c = cenario();
  c.falhas.nfeGet = (n) => ({ ...n, omie_id_receb: 778 });
  const r = await c.rodar();
  contem(causa(r.body), "não confere com a do início", "marca do ramo");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 0, "nada consultado");
  igual(c.escritas(), [], "nada escrito");
});

Deno.test("1.5-C1 (Codex 2ª bloqueio 4): pendência alheia + REDUNDANT com motivo 'receba no Omie' → orientação trocada ANTES da saída antecipada", async () => {
  const c = cenario({ escrita: [] });
  await c.rodar();
  contem(c.nfe.efetivacao_erro, "receba a NF no Omie", "pré: motivo manual");
  c.ledger.push({ tentativa: 9, operacao: "consulta_pendente", sucesso: true, fase: "resultado", detalhe: { execucao: "execucao-alheia" }, ordem: 999, id: "pend-alheia" });
  c.consultaComCorpo.push({ faultstring: "Consumo redundante detectado (REDUNDANT)" });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "throttle", "saída antecipada");
  contem(c.nfe.efetivacao_erro, "a NF fica travada no app", "orientação da pendência alheia");
});

Deno.test("1.5-C1: precedência — pendência alheia não rebaixa a orientação de recebida persistida", async () => {
  const forte = 'consultar: o Omie mostrou esta NF recebida — NÃO receba de novo; use "Já recebida no Omie?" para reconciliar';
  const c = cenario({ nfe: { efetivacao_erro: forte }, ledger: [{ operacao: "consulta_pendente", fase: "resultado", sucesso: true, detalhe: { execucao: "execucao-alheia" } }] });
  c.consultaComCorpo.push({ faultstring: "Consumo redundante detectado (REDUNDANT)" });
  await c.rodar({ acao: "reconciliar" });
  igual(c.nfe.efetivacao_erro, forte, "orientação mais forte intacta");
});

// ── 1.5-C1: revisão de código do Codex (1ª rodada) ──────────────────────────────────────────────────

Deno.test("1.5-C1 (Codex código P1.1): pendência SEM UUID + resolução órfã sem UUID → pendência segue aberta: regressiva, zero escritas", async () => {
  const c = cenario({ ledger: [
    { operacao: "consulta_resolvida", fase: "resultado", sucesso: true, detalhe: {} },
    { operacao: "consulta_pendente", fase: "resultado", sucesso: true, detalhe: {} },
  ] });
  const r = await c.rodar();
  contem(causa(r.body), "a NF fica travada no app", "pendência sem UUID não é fechada por resolução órfã");
  igual(c.escritas(), [], "nada escrito");
});

Deno.test("1.5-C1 (Codex código P1.2): orientação antecipada + recusa por classificação → a orientação fica, a falha vai só ao ledger", async () => {
  const c = cenario({ escrita: [] });
  await c.rodar();
  c.ledger.push({ tentativa: 9, operacao: "consulta_pendente", sucesso: true, fase: "resultado", detalhe: { execucao: "execucao-alheia" }, ordem: 999, id: "pend-alheia" });
  c.consultaFault.push("SOAP-ERROR: falha qualquer do Omie");
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "recusado", "recusa por classificação");
  contem(c.nfe.efetivacao_erro, "a NF fica travada no app", "orientação antecipada preservada");
  igual(c.ledger.some((l) => l.operacao === "consultar" && l.sucesso === false), true, "falha registrada no ledger");
});

Deno.test("1.5-C1 (Codex código P1.2): a recusa é compare-and-update — divergência gravada por outro escritor no meio não é sobrescrita", async () => {
  const c = cenario({ nfe: { efetivacao_erro: "motivo antigo qualquer" } });
  c.consultaFault.push("SOAP-ERROR: falha qualquer do Omie");
  c.ganchos["antes:ConsultarRecebimento"] = () => { c.nfe.efetivacao_erro = "reconsulta: divergência de outro escritor"; };
  await c.rodar({ acao: "reconciliar" });
  igual(c.nfe.efetivacao_erro, "reconsulta: divergência de outro escritor", "CAS: o outro escritor vence");
});

Deno.test("1.5-C1 (Codex código P1.3): Concluir já pedido + REDUNDANT com motivo 'receba no Omie' → trocado antes da saída antecipada", async () => {
  const manual = 'escrita_desligada: escrita no Omie pelo app ainda desligada para o armazém OB — receba a NF no Omie e use "Já recebida no Omie?"';
  const c = cenario({ nfe: { efetivacao_erro: manual, status: "efetivacao_parcial" }, ledger: [
    { operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE } },
  ] });
  c.consultaComCorpo.push({ faultstring: "Consumo redundante detectado (REDUNDANT)" });
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "throttle", "saída antecipada");
  contem(c.nfe.efetivacao_erro, "o app já pediu a conclusão desta NF", "orientação de conclusão pedida");
  if (/receba a NF no Omie/.test(c.nfe.efetivacao_erro ?? "")) throw new Error(`orientação manual ficou: ${c.nfe.efetivacao_erro}`);
});

// ── 1.5-C1: revisão de código do Codex (2ª rodada) ──────────────────────────────────────────────────

Deno.test("1.5-C1 (Codex código 2ª P1.1): par pendente+resolvida com execução que NÃO é UUID (ou difere só no espaço) não fecha a pendência", async () => {
  for (const [p, rr] of [["x", "x"], ["x", "x "], ["", ""]] as const) {
    const c = cenario({ ledger: [
      { operacao: "consulta_resolvida", fase: "resultado", sucesso: true, detalhe: { execucao: rr } },
      { operacao: "consulta_pendente", fase: "resultado", sucesso: true, detalhe: { execucao: p } },
    ] });
    const r = await c.rodar();
    contem(causa(r.body), "a NF fica travada no app", `par [${p}]/[${rr}] segue aberto`);
    igual(c.escritas(), [], `par [${p}]/[${rr}]: nada escrito`);
  }
});

Deno.test("1.5-C1 (Codex código 2ª P1.2): a parada não rebaixa a orientação de recebida desta execução (precedência 2→4 não volta a 2)", async () => {
  const manual = 'escrita_desligada: escrita no Omie pelo app ainda desligada para o armazém OB — receba a NF no Omie e use "Já recebida no Omie?"';
  const c = cenario({ nfe: { efetivacao_erro: manual, status: "efetivacao_parcial" }, omie: { cRecebido: "S", cEtapa: "80", cCancelada: null }, ledger: [
    { operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE } },
  ] });
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "parou em parcial");
  contem(c.nfe.efetivacao_erro, "o Omie mostrou esta NF recebida", "a orientação mais forte (recebida) ficou");
});

Deno.test("1.5-C1 (Codex código 2ª P1.2): na parada, outro escritor mudou o motivo → o motivo dele fica E a transição de status é gravada", async () => {
  const c = cenario({ nfe: { status: "conferido" }, ledger: [
    { operacao: "concluir_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE } },
    { operacao: "concluir_recebimento", fase: "resultado", sucesso: false, detalhe: { indeterminada: true } },
  ] });
  c.ganchos["antes:ConsultarRecebimento"] = () => { c.nfe.efetivacao_erro = "reconsulta: divergência de outro escritor"; };
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "parou em parcial");
  igual(c.nfe.status, "efetivacao_parcial", "transição de status gravada");
  igual(c.nfe.efetivacao_erro, "reconsulta: divergência de outro escritor", "CAS: o motivo do outro escritor fica");
});

// ════════════════════════════════════════════════════════════════════════════════════════════════════
// Recebimento 1.5-C2b-i (v2.5) — provas da RÉGUA do Caminho B (c2b-i-regua-caminho-b.md §1/§2). Cada uma casa
// a marca do ramo; as que têm sabotagem própria estão no falsificador
// (scripts/falsificar-recebimento-c2b-i-edge.sh, uma camada por vez, controle verde na mesma invocação).
// ════════════════════════════════════════════════════════════════════════════════════════════════════

/** Texto que manda RECEBER no Omie (o "NÃO receba manualmente no Omie" da retomada não casa). */
function mandaReceber(t: unknown): boolean {
  return /(?<!NÃO )receba (a NF |esta NF )?no Omie|requer recebimento manual/.test(String(t ?? ""));
}
/** I(A)N(A): intenção de Alterar gravada e não enviada (a intenção demora além da trégua). */
async function comIntencaoNaoEnviada(c: ReturnType<typeof cenario>) {
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "alterar_recebimento" && l.fase === "intencao") { uma = false; c.avancar(62_000); } return false; };
  const r = await c.rodar();
  c.falhas.registrar = () => false;
  igual(c.escritas(), [], "I(A)N(A): nada enviado");
  igual(c.ledger.filter((l) => l.operacao === "alterar_recebimento").map((l) => l.fase), ["intencao", "resultado"], "I(A)N(A) no ledger");
  return r;
}

Deno.test("C2b-i D-AUT4 (F-P01): a autorização do Concluir demora 4 s e cruza o frescor → o ÚLTIMO PORTÃO segura: 0 ConcluirRecebimento, sem não envio", async () => {
  const c = cenario();
  await ateOsSets(c);
  // 2ª execução: a intenção do Concluir leva 58 s (o portão pós-intenção ainda passa: decisora com 58 s < 61 s,
  // deadline restante ≥ 20 s); a autorização leva mais 4 s → decisora com 62 s no instante do envio.
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "concluir_recebimento" && l.fase === "intencao") { uma = false; c.avancar(58_000); } return false; };
  c.ganchos["autorizar"] = () => c.avancar(4_000);
  const antes = c.escritas().length;
  const r = await c.rodar();
  igual(c.escritas().slice(antes), [], "0 ConcluirRecebimento");
  const intencao = c.ledger.find((l) => l.operacao === "concluir_recebimento" && l.fase === "intencao")!;
  igual(c.decisoes.get(intencao.id), "envio_autorizado", "autorizou (a decisão existe) e mesmo assim não enviou");
  const res = c.ledger.filter((l) => l.operacao === "concluir_recebimento" && l.fase === "resultado");
  igual(res.map((l) => semCoord(l.detalhe)), [{ envio: "ultimo_portao" }], "resultado do último portão, NUNCA a prova de não envio");
  contem(causa(r.body), "durante a autorização", "marca do ramo: último portão");
  igual(r.body.em_retomada, true, "em retomada (pedido possível)");
  // pedido: o Reprocessar não reenvia (a saída é o Omie mostrar recebida ou o §7)
  c.ganchos["autorizar"] = () => {};
  const r2 = await c.rodar();
  igual(c.escritas().slice(antes), [], "Reprocessar: nada reenviado");
  contem(causa(r2.body), "conclusão anterior sem desfecho", "pedido");
});

Deno.test("C2b-i D-AUT-PERDIDA: a autorização grava e a resposta se perde → sem envio E sem não envio (pedido)", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.falhas.autorizar = "perdida";
  const antes = c.escritas().length;
  const r = await c.rodar();
  igual(c.escritas().slice(antes), [], "0 ConcluirRecebimento");
  const intencao = c.ledger.find((l) => l.operacao === "concluir_recebimento" && l.fase === "intencao")!;
  igual(c.decisoes.get(intencao.id), "envio_autorizado", "a decisão ficou gravada no banco");
  const res = c.ledger.filter((l) => l.operacao === "concluir_recebimento" && l.fase === "resultado");
  igual(res.map((l) => semCoord(l.detalhe)), [{ envio: "nao_autorizado" }], "sem prova de não envio");
  igual(r.body.em_retomada, true, "em retomada");
  contem(r.body.erro, "o app já pediu a conclusão desta NF", "orientação de pedido, nunca receber no Omie");
});

Deno.test("C2b-i D-AUT-FALSE: autorização devolve false → não envia, não produz não envio", async () => {
  const c = cenario();
  await ateOsSets(c);
  c.falhas.autorizar = "false";
  const antes = c.escritas().length;
  await c.rodar();
  igual(c.escritas().slice(antes), [], "0 ConcluirRecebimento");
  igual([...c.decisoes.values()], [], "nenhuma decisão de não envio");
});

Deno.test("C2b-i D-TRG1: reserva da trégua NEGADA na 1ª consulta → nada consultado, status intacto, motivo obsoleto já trocado pela orientação de retomada", async () => {
  const c = cenario();
  await comIntencaoNaoEnviada(c);
  // o motivo persistido virou um obsoleto que manda receber (ex.: gravado por uma v2.4) e o status foi para parcial
  c.nfe.efetivacao_erro = 'escrita_desligada: escrita no Omie pelo app ainda desligada para o armazém OB — receba a NF no Omie e use "Já recebida no Omie?"';
  const statusAntes = c.nfe.status;
  c.chamadas.length = 0;
  c.falhas.treguaReservar = (metodo) => (metodo === "ConsultarRecebimento" ? { ok: false, esperaMs: 200_000 } : undefined);
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "throttle", "throttle da trégua");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 0, "nada consultado");
  igual(c.nfe.status, statusAntes, "status intacto");
  igual(mandaReceber(c.nfe.efetivacao_erro), false, "o obsoleto saiu ANTES da reserva");
  contem(c.nfe.efetivacao_erro, "alterar_recebimento: NÃO receba manualmente no Omie", "orientação de retomada");
  // a leitura C1 rodou com a pendência desta execução (a testemunha) — e a pendência fechou no fim
  const exec = asRecordT(c.ledger.filter((l) => l.operacao === "consulta_pendente").at(-1)!.detalhe).execucao;
  igual(c.ledger.some((l) => l.operacao === "consulta_resolvida" && asRecordT(l.detalhe).execucao === exec), true, "pendência fechada (nada visto)");
});

Deno.test("C2b-i D-TRG-ESPERA: reserva negada com espera que cabe no prazo → dorme e tenta 1 vez; liberada depois da chamada", async () => {
  const c = cenario();
  let n = 0;
  c.falhas.treguaReservar = (metodo) => (metodo === "ConsultarRecebimento" && n++ === 0 ? { ok: false, esperaMs: 5_000 } : undefined);
  const t0 = c.relogio();
  await c.rodar({ acao: "reconciliar" });
  if (c.relogio() - t0 < 5_000) throw new Error("não esperou a trégua do banco");
  const doReceb = c.tregua.filter((x) => x.metodo === "ConsultarRecebimento").map((x) => x.acao);
  igual(doReceb, ["reservar", "reservar", "liberar"], "reserva, espera, reserva de novo, libera");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 1, "uma consulta");
});

Deno.test("C2b-i D-TRG-ERRO: o banco recusa a reserva → throttle, nada consultado", async () => {
  const c = cenario();
  c.falhas.treguaReservar = () => "erro";
  const r = await c.rodar();
  igual(r.body.modo, "throttle", "throttle");
  igual(c.chamadas.length, 0, "nenhuma chamada ao Omie");
  igual(c.nfe.status, "conferido", "status intacto");
});

Deno.test("C2b-i D-TRG-LIBERAR (P0.1): liberar a trégua FALHA + S com REDUNDANT + N regressivo → evidência gravada antes de liberar; 0 escritas em 3 consultas", async () => {
  const c = cenario();
  c.falhas.treguaLiberar = true;
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  c.consultaComCorpo.push({ faultstring: "ERROR: Consumo redundante detectado. (REDUNDANT)" });
  const r1 = await c.rodar();
  igual(r1.body.modo, "throttle", "REDUNDANT: throttle");
  igual(c.ledger.some((l) => l.operacao === "omie_recebida_vista"), true, "o S virou evidência mesmo com REDUNDANT e liberar falhando");
  igual(c.tregua.find((x) => x.acao === "liberar")?.redundant, true, "tentou liberar marcando REDUNDANT");
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  const r2 = await c.rodar();
  const r3 = await c.rodar({ acao: "reconciliar" });
  for (const r of [r2, r3]) contem(r.body.erro, "o Omie já mostrou esta NF recebida antes", "leitura regressiva");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 3, "3 consultas");
  igual(c.escritas(), [], "0 escritas");
});

Deno.test("C2b-i D-RET3: SETs feitos, busca ANTES do 1º Concluir → `reconciliar` com o Omie aberto NÃO responde aberta_no_omie nem manda receber; `efetivar` segue a coreografia", async () => {
  const c = cenario();
  await ateOsSets(c);
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "efetivacao_parcial", "parcial, não aberta_no_omie");
  igual(r.body.em_retomada, true, "em retomada");
  igual(mandaReceber(r.body.erro), false, "a resposta não manda receber");
  igual(mandaReceber(c.nfe.efetivacao_erro), false, "o motivo persistido não manda receber");
  contem(c.nfe.efetivacao_erro, "NÃO receba manualmente no Omie", "família de retomada");
  const antes = c.escritas().length;
  const r2 = await c.rodar();
  igual(c.escritas().slice(antes), ["ConcluirRecebimento"], "efetivar segue: só o Concluir");
  igual(r2.body.aguardando_confirmacao, true, "aguardando confirmação");
});

Deno.test("C2b-i matriz de retomada: I(A)N(A) × {aberta etapa 40, etapa 80, lote, escrita desligada} → nenhuma aberta_no_omie, nenhum receber no Omie, motivo nunca bruto", async () => {
  const variantes: { nome: string; prep: (c: ReturnType<typeof cenario>, x: { cad: Record<number, string | null>; esc: string[] }) => void; acao: string }[] = [
    { nome: "aberta etapa 40 (reconciliar)", prep: (c) => { c.omie.cEtapa = "40"; }, acao: "reconciliar" },
    { nome: "etapa 80 sem recebido (efetivar)", prep: (c) => { c.omie.cEtapa = "80"; }, acao: "efetivar" },
    { nome: "lote no cadastro (efetivar)", prep: (_c, x) => { x.cad[501] = "S"; }, acao: "efetivar" },
    { nome: "escrita desligada (efetivar)", prep: (_c, x) => { x.esc.length = 0; }, acao: "efetivar" },
  ];
  for (const v of variantes) {
    const x = { cad: {} as Record<number, string | null>, esc: ["OB"] };
    const c = cenario({ cadastro: x.cad, escrita: x.esc });
    await comIntencaoNaoEnviada(c);
    v.prep(c, x);
    const r = await c.rodar({ acao: v.acao });
    if (r.body.modo === "aberta_no_omie") throw new Error(`${v.nome}: aberta_no_omie em retomada`);
    if (mandaReceber(r.body.erro)) throw new Error(`${v.nome}: a resposta manda receber: ${r.body.erro}`);
    if (mandaReceber(c.nfe.efetivacao_erro)) throw new Error(`${v.nome}: o motivo persistido manda receber: ${c.nfe.efetivacao_erro}`);
    contem(c.nfe.efetivacao_erro, "NÃO receba manualmente no Omie", `${v.nome}: família de retomada`);
    igual(r.body.em_retomada, true, `${v.nome}: em retomada`);
    if (typeof r.body.causa !== "string" || r.body.causa === "") throw new Error(`${v.nome}: causa bruta ausente da resposta`);
    if (v.nome.startsWith("escrita desligada")) contem(r.body.erro, "suspensa neste armazém", "R8: orientação de retomada suspensa");
  }
});

Deno.test("C2b-i D-QUEDA + D-QUEDA-2 (R1): não envio provado, o repo morre logo depois; a próxima execução com o Omie N/40 manda 1 Concluir numa época nova, sem SET; a pendência não fecha 2 vezes", async () => {
  const c = cenario();
  await ateOsSets(c);
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "concluir_recebimento" && l.fase === "intencao") { uma = false; c.avancar(62_000); } return false; };
  // o banco morre logo depois da RPC de não envio (que já fechou a pendência desta execução)
  c.ganchos["depois:naoEnviado"] = () => { c.falhas.atualizar = () => true; };
  const r = await c.rodar();
  igual(r.body.ledger_incompleto, undefined, "R1: a pendência fechada pela RPC não é regravada (sem ledger_incompleto)");
  const execs = c.ledger.filter((l) => l.operacao === "consulta_resolvida").map((l) => asRecordT(l.detalhe).execucao);
  igual(execs.length, new Set(execs).size, "uma resolução por execução");
  // o processo morreu: o lock ficou (vence no TTL)
  c.falhas.atualizar = () => false;
  c.ganchos["depois:naoEnviado"] = () => {};
  c.nfe.efetivacao_lock_at = null;
  const epocaAntes = c.nfe.efetivacao_epoca;
  const antes = c.escritas().length;
  const r2 = await c.rodar();
  igual(c.escritas().slice(antes), ["ConcluirRecebimento"], "1 Concluir, sem SET");
  igual(r2.body.aguardando_confirmacao, true, "aguardando confirmação");
  const ultima = c.ledger.filter((l) => l.operacao === "concluir_recebimento" && l.fase === "intencao").at(-1)!;
  igual(Number(ultima.epoca) > epocaAntes, true, "época nova");
});

Deno.test("C2b-i retomada do Concluir: nenhum SET é sequer TENTADO (RCB19 é a 2ª camada)", async () => {
  const c = cenario();
  await ateOsSets(c);
  let uma = true;
  c.falhas.registrar = (l) => { if (uma && l.operacao === "concluir_recebimento" && l.fase === "intencao") { uma = false; c.avancar(62_000); } return false; };
  await c.rodar();
  // o humano voltou a etapa; e as flags dos SETs não estão ligadas (o UPDATE delas falhou numa execução antiga):
  // só a guarda da retomada do Concluir impede reenviar SET — a flag não pode ser a camada que segura.
  c.omie.cEtapa = "10";
  c.nfe.alterar_recebimento_ok = false; c.nfe.alterar_etapa_ok = false;
  c.tentativasIntencao.length = 0;
  await c.rodar();
  igual(c.tentativasIntencao.filter((op) => op !== "concluir_recebimento"), [], "nenhuma intenção de SET tentada");
});

Deno.test("C2b-i D-CAS (R2): a intenção põe a NF em parcial; um `parar` depois dela compara com o status DEVOLVIDO pela RPC — nunca estado_nao_gravado falso", async () => {
  const c = cenario();
  c.roteiro.AlterarRecebimento = [{ tipo: "fault", msg: "Item inválido" }];
  const r = await c.rodar();
  // Rejeição explícita depois da intenção: a NF está em retomada e NÃO rebaixa para falha_efetivacao (o motivo
  // manda não receber no Omie e o encerramento do dono exige parcial — revisão Fable C2b-i). O CAS compara com
  // o `efetivacao_parcial` DEVOLVIDO pela RPC (com o `conferido` lido antes → estado_nao_gravado falso).
  igual(r.body.modo, "efetivacao_parcial", "parcial, não estado_nao_gravado nem falha_efetivacao");
  igual(c.nfe.status, "efetivacao_parcial", "status gravado");
  igual(r.body.ledger_incompleto, undefined, "ledger completo");
  contem(c.nfe.efetivacao_erro, "alterar_recebimento: NÃO receba manualmente no Omie", "motivo é o da RPC, não o bruto");
  contem(causa(r.body), "Item inválido", "o bruto vai em causa");
});

Deno.test("C2b-i D-PAYLOAD (R3): o Omie recebe exatamente os pretendidos validados; Etapa e Concluir levam os MESMOS itens da intenção do Alterar", async () => {
  const c = cenario({ itens: [{}, {}], omieItens: [{}, {}] });
  await ateOsSets(c);
  await c.rodar();
  const intencoes = c.ledger.filter((l) => l.fase === "intencao");
  igual(intencoes.map((l) => l.operacao), ["alterar_recebimento", "alterar_etapa", "concluir_recebimento"], "três intenções");
  const itensA = asRecordT(intencoes[0].detalhe).itens as Record<string, unknown>[];
  for (const i of intencoes.slice(1)) igual(asRecordT(i.detalhe).itens, itensA, `${i.operacao}: mesmos itens do Alterar`);
  const alterar = c.chamadas.find((x) => x.metodo === "AlterarRecebimento")!;
  igual((alterar.param.itensRecebimentoEditar as { itensIde: { nSequencia: number }; itensAjustes: { nQtdeRecebida: number } }[]).map((e) => [e.itensIde.nSequencia, e.itensAjustes.nQtdeRecebida]),
    itensA.map((p) => [p.nSequencia, p.nQtdeRecebida]), "payload = pretendidos da intenção");
});

Deno.test("C2b-i época em TODO UPDATE/liberar/RPC: cada execução apresenta a SUA época; toda linha do ledger leva época e execução", async () => {
  const c = cenario();
  await ateOsSets(c);
  const n1 = c.posses.length;
  await c.rodar();
  const porExec = [c.posses.slice(0, n1), c.posses.slice(n1)];
  for (const [i, ps] of porExec.entries()) {
    const epocas = new Set(ps.map((p) => p.posse.epoca));
    igual([...epocas], [i + 1], `execução ${i + 1}: uma época, a reservada`);
    for (const m of ["atualizarNfe", "liberarLock", "incrementarTentativa", "registrarIntencao"]) {
      if (!ps.some((p) => p.metodo === m)) throw new Error(`execução ${i + 1}: ${m} sem posse`);
    }
  }
  if (!c.posses.some((p) => p.metodo === "autorizarEnvioConcluir")) throw new Error("autorização sem posse");
  for (const l of c.ledger) {
    const d = asRecordT(l.detalhe);
    if (typeof l.epoca !== "number" || d.epoca !== l.epoca || typeof d.execucao !== "string") throw new Error(`linha ${l.operacao}/${l.fase} sem época/execução`);
  }
});

Deno.test("C2b-i época VELHA: outra execução reservou no mesmo milissegundo (mesmo lockTs, época nova) → a intenção não grava e nada é enviado", async () => {
  const c = cenario();
  c.ganchos["antes:ConsultarProduto"] = () => { c.nfe.efetivacao_epoca += 1; };
  const r = await c.rodar();
  igual(c.escritas(), [], "zero escritas");
  igual(c.ledger.some((l) => l.fase === "intencao"), false, "nenhuma intenção");
  igual(["estado_nao_gravado", "lock_perdido"].includes(String(r.body.modo)), true, "posse perdida percebida");
});

Deno.test("C2b-i D-REC7: reconciliação contra a intenção de Concluir — local ausente → parcial; local divergente → parcial; leitura completa posterior → efetivado", async () => {
  const c = cenario();
  await ateOsSets(c);
  await c.rodar(); // Concluir enviado
  c.omie.itens[0].local = null;
  const r1 = await c.rodar({ acao: "reconciliar" });
  igual(r1.body.modo, "efetivacao_parcial", "local ausente: parcial");
  c.omie.itens[0].local = 99;
  const r2 = await c.rodar({ acao: "reconciliar" });
  igual(r2.body.modo, "efetivacao_parcial", "local 99: parcial");
  c.omie.itens[0].local = 12;
  const r3 = await c.rodar({ acao: "reconciliar" });
  igual(r3.body.modo, "reconciliado", "local 12: reconciliado");
  igual(c.nfe.status, "efetivado", "efetivado");
});

Deno.test("C2b-i retomada ENCERRADA (§7): efetivar recusa antes de ler itens; reconciliar volta a aberta_no_omie; recebida reconcilia", async () => {
  const c = cenario();
  await ateOsSets(c);
  await c.rodar(); // Concluir pedido
  // o dono rodou recebimento_encerrar_retomada_nfe: só acrescenta a linha e o motivo (status/flags intactos)
  c.ledger.push({ tentativa: 9, operacao: "retomada_encerrada", sucesso: true, fase: "resultado", detalhe: { justificativa: "conferido no Omie pelo founder", por: "u" }, id: "enc-1", ordem: 9999 });
  c.nfe.efetivacao_erro = 'retomada_encerrada: o app NÃO escreve mais nesta NF — confira no Omie: se não estiver recebida lá, receba no Omie e use "Já recebida no Omie?"';
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40";
  c.chamadas.length = 0;
  const r = await c.rodar();
  igual(r.body.modo, "retomada_encerrada", "efetivar recusado");
  igual(r.body.ledger_incompleto, undefined, "a recusa fica no ledger (o banco recusa `retomada_encerrada` vindo da edge)");
  igual(c.ledger.filter((x) => x.operacao === "recusa_retomada_encerrada").length, 1, "recusa auditada");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarProduto").length, 0, "antes de ler itens/cadastro");
  igual(c.escritas(), [], "0 escritas");
  contem(c.nfe.efetivacao_erro, "retomada_encerrada: o app NÃO escreve mais", "motivo do encerramento preservado");
  const r2 = await c.rodar({ acao: "reconciliar" });
  igual(r2.body.modo, "aberta_no_omie", "reconciliar: aberta_no_omie de novo");
  c.omie.cRecebido = "S"; c.omie.cEtapa = "80";
  const r3 = await c.rodar({ acao: "reconciliar" });
  igual(r3.body.modo, "reconciliado", "recebida: reconcilia contra a intenção");
});

Deno.test("C2b-i D-TRG-40 (R5): 40 produtos com a trégua no banco custando 100 ms por RPC → a 1ª execução ainda chega aos SETs", async () => {
  const n40 = Array.from({ length: 40 }, () => ({}));
  const c = cenario({ itens: n40, omieItens: n40 });
  c.falhas.treguaReservar = () => { c.avancar(100); return undefined; };
  await ateOsSets(c);
  igual(c.tregua.filter((x) => x.metodo === "ConsultarProduto" && x.acao === "reservar").length, 40, "40 reservas de cadastro");
});

// ── Aceite de divergência (db/2026-12-22-recebimento-aceite-divergencia.sql) ──
const JUST_ACEITE = "Conferido com o fornecedor: chegaram 2 baldes";
/** O app pediu 3; o Omie mostra RECEBIDA com 2 (ou o que o caso mudar). */
function divergente(over: { item?: Partial<ItemOmieSim>; op?: string; master?: boolean; detalhe?: Record<string, unknown>; status?: string; omie?: Partial<OmieSim> } = {}) {
  return cenario({
    semTrava: true, master: over.master ?? true, nfe: { status: over.status ?? "efetivacao_parcial" },
    omie: { cRecebido: "S", cEtapa: "80", ...over.omie }, omieItens: [{ qRec: 2, ...over.item }],
    ledger: [{ id: "00000000-0000-4000-8000-000000000001", operacao: over.op ?? "concluir_recebimento", fase: "intencao", sucesso: null,
      detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: ITENS_OK, ...over.detalhe } }],
  });
}
const oferta = (b: Record<string, unknown>) => asRecordT(b.aceite);
const aceitar = (impressao: unknown, justificativa: unknown = JUST_ACEITE) => ({ acao: "aceitar_divergencia", justificativa, impressao });
const opsDo = (c: ReturnType<typeof cenario>, op: string) => c.ledger.filter((l) => l.operacao === op);

Deno.test("aceite: a consulta oferece pedido × lido, e o aceite com a mesma impressão efetiva", async () => {
  const c = divergente();
  const r1 = await c.rodar({});
  igual(r1.body.modo, "efetivacao_parcial", "1ª chamada continua parcial");
  const o = oferta(r1.body);
  igual(o.concluir_sem_desfecho, true, "Concluir pedido e sem resposta");
  const it = asRecordT((o.itens as unknown[])[0]);
  igual([asRecordT(it.pedido).nQtdeRecebida, asRecordT(it.lido).nQtdeRecebida], [3, 2], "pedido × lido");
  const r2 = await c.rodar(aceitar(o.impressao));
  igual([r2.http, r2.body.success, r2.body.modo, r2.body.concluir_sem_desfecho], [200, true, "divergencia_aceita", true], "aceito");
  igual(c.nfe.status, "efetivado", "estado terminal");
  igual(c.aceites.map((a) => [a.justificativa, a.impressao]), [[JUST_ACEITE, o.impressao as string]], "uma RPC, com o conferido");
  igual(opsDo(c, "reconciliado").filter((l) => l.sucesso === true).length, 0, "nunca vira confirmação que bateu");
  igual(c.escritas(), [], "nada escrito no Omie");
});
Deno.test("aceite: Alterar rejeitado, sem Concluir, também é oferecido, sem o aviso de duas entradas", async () => {
  const r = await divergente({ op: "alterar_recebimento" }).rodar({});
  igual(oferta(r.body).concluir_sem_desfecho, false, "nenhuma conclusão pedida");
});
Deno.test("aceite: quem não é master é recusado antes do lock e do Omie", async () => {
  for (const master of [false, undefined]) {
    const semMaster = cenario({ ...(master === undefined ? {} : { master }), nfe: { status: "efetivacao_parcial" } });
    const r = await semMaster.rodar(aceitar("a".repeat(64)));
    igual([r.http, r.body.modo], [403, "aceite_proibido"], `master=${master}`);
    igual([semMaster.chamadas.length, semMaster.ledger.length, semMaster.nfe.efetivacao_epoca], [0, 0, 0], "nada tocado");
    igual(semMaster.aceites.length, 0, "sem RPC");
  }
});
Deno.test("aceite: justificativa curta ou impressão malformada → 400, nada consultado", async () => {
  for (const corpo of [aceitar("a".repeat(64), "ok"), aceitar("a".repeat(64), " ".repeat(40)), aceitar("xyz"), aceitar(undefined)]) {
    const c = divergente();
    const r = await c.rodar(corpo);
    igual([r.http, r.body.modo, c.chamadas.length, c.nfe.efetivacao_epoca], [400, "aceite_invalido", 0, 0], "recusa de entrada");
  }
});
Deno.test("aceite: o Omie mudou entre a tela e o clique → mostra os números novos e não aceita", async () => {
  const c = divergente();
  const o1 = oferta((await c.rodar({})).body);
  c.omie.itens[0].qRec = 1;
  const r = await c.rodar(aceitar(o1.impressao));
  igual([r.body.success, r.body.modo, c.aceites.length, c.nfe.status], [false, "divergencia_mudou", 0, "efetivacao_parcial"], "não aceitou");
  igual(asRecordT(asRecordT((oferta(r.body).itens as unknown[])[0]).lido).nQtdeRecebida, 1, "número novo");
  if (oferta(r.body).impressao === o1.impressao) throw new Error("a impressão tinha de mudar");
});
Deno.test("aceite: leitura sem cancelamento explícito ou sem pedido legível não é oferecida nem aceita", async () => {
  const casos: [string, Parameters<typeof divergente>[0]][] = [
    ["cancelamento ausente", { omie: { cCancelada: null } }],
    ["pedido de outra conta", { detalhe: { conta: "CC" } }], ["pedido ilegível", { detalhe: { itens: [] } }],
  ];
  for (const [nome, over] of casos) {
    const c = divergente(over);
    const r1 = await c.rodar({});
    igual("aceite" in r1.body, false, `${nome}: sem oferta`);
    const r2 = await c.rodar(aceitar("a".repeat(64)));
    igual([r2.body.success, c.aceites.length, c.nfe.status], [false, 0, "efetivacao_parcial"], `${nome}: sem aceite`);
  }
});
Deno.test("aceite: item que não movimentou estoque é divergência aceitável e aparece no lido", async () => {
  const r = await divergente({ item: { qRec: 3, mov: "S" } }).rodar({});
  igual(asRecordT(asRecordT((oferta(r.body).itens as unknown[])[0]).lido).cNaoGerarMovEstoque, "S", "a tela vê");
});
Deno.test("aceite: corrigiram no Omie antes do clique → reconciliação normal, sem aceite", async () => {
  const c = divergente();
  const o = oferta((await c.rodar({})).body);
  c.omie.itens[0].qRec = 3;
  const r = await c.rodar(aceitar(o.impressao));
  igual([r.body.modo, c.aceites.length, c.nfe.status], ["reconciliado", 0, "efetivado"], "bateu");
});
Deno.test("aceite: Omie ainda aberto → não aceita e não muda o status", async () => {
  const c = divergente({ omie: { cRecebido: "N", cEtapa: "40" } });
  const r = await c.rodar(aceitar("a".repeat(64)));
  igual([r.body.success, c.aceites.length, c.nfe.status, c.escritas()], [false, 0, "efetivacao_parcial", []], "nada aceito nem escrito");
});
Deno.test("aceite: resposta perdida depois do COMMIT → a próxima consulta confirma, sem segundo aceite", async () => {
  const c = divergente();
  const o = oferta((await c.rodar({})).body);
  c.falhas.aceitar = "perdida";
  const r = await c.rodar(aceitar(o.impressao));
  igual([r.body.success, r.body.modo], [false, "aceite_nao_confirmado"], "não afirma nada");
  const r2 = await c.rodar({});
  igual([r2.body.success, r2.body.modo, c.aceites.length], [true, "divergencia_aceita", 1], "idempotente");
});
Deno.test("aceite: NF já aceita e consulta ao Omie falha → não volta à orientação de retomada", async () => {
  const c = divergente();
  await c.rodar(aceitar(oferta((await c.rodar({})).body).impressao));
  igual(c.nfe.status, "efetivado", "pré: aceita");
  c.falhas.treguaReservar = (metodo) => (metodo === "ConsultarRecebimento" ? { ok: false, esperaMs: 200_000 } : undefined);
  const r = await c.rodar({});
  igual([r.body.modo, r.body.em_retomada ?? false, c.nfe.status], ["throttle", false, "efetivado"], "trégua");
  igual(/NÃO receba manualmente/.test(String(c.nfe.efetivacao_erro ?? "")), false, "motivo não é de retomada");
});
Deno.test("aceite: Omie em trégua no clique → não aceita, status intacto", async () => {
  const c = divergente();
  const o = oferta((await c.rodar({})).body);
  c.falhas.treguaReservar = (metodo) => (metodo === "ConsultarRecebimento" ? { ok: false, esperaMs: 200_000 } : undefined);
  const r = await c.rodar(aceitar(o.impressao));
  igual([r.body.success, r.body.modo, c.nfe.status, c.aceites.length], [false, "throttle", "efetivacao_parcial", 0], "trégua");
});
Deno.test("aceite: banco recusou ou posse perdida → recusado, status intacto", async () => {
  for (const modo of ["recusa", "null"] as const) {
    const c = divergente();
    const o = oferta((await c.rodar({})).body);
    c.falhas.aceitar = modo;
    const r = await c.rodar(aceitar(o.impressao));
    igual([r.body.success, r.body.modo, c.nfe.status], [false, "aceite_recusado", "efetivacao_parcial"], modo);
  }
});
Deno.test("aceite: NF aceita que o Omie mudou depois → aceite_desatualizado, mesmo se passou a bater ou ficou inconclusiva", async () => {
  for (const qRec of [1, 3, null]) {
    const c = divergente();
    await c.rodar(aceitar(oferta((await c.rodar({})).body).impressao));
    igual(c.nfe.status, "efetivado", "pré: aceita");
    c.omie.itens[0].qRec = qRec;
    const r = await c.rodar({});
    igual([r.body.success, r.body.modo, c.nfe.status], [false, "aceite_desatualizado", "efetivado"], `qRec=${qRec}`);
    igual(opsDo(c, "reconciliado").filter((l) => l.sucesso === true).length, 0, "nunca reconciliado");
  }
});
Deno.test("aceite: evidência leva a impressão da leitura; a incompleta vem marcada, e cancelamento desconhecido não tem", async () => {
  const com = divergente(); const sem = divergente({ item: { qRec: null } });
  const o = oferta((await com.rodar({})).body); await sem.rodar({});
  igual(asRecordT(opsDo(com, "omie_recebida_vista")[0].detalhe).impressao, o.impressao, "a mesma da oferta");
  igual("leitura_incompleta" in asRecordT(opsDo(com, "omie_recebida_vista")[0].detalhe), false, "completa: sem a marca");
  const inc = asRecordT(opsDo(sem, "omie_recebida_vista")[0].detalhe);
  igual([inc.leitura_incompleta, inc.impressao_versao, inc.impressao !== o.impressao], [true, 2, true], "incompleta: marcada, com impressão própria");
  const canc = divergente({ omie: { cCancelada: null } }); await canc.rodar({});
  igual("impressao" in asRecordT(opsDo(canc, "omie_recebida_vista")[0].detalhe), false, "cancelamento desconhecido: sem impressão");
});

// ── Saída para NF travada (db/2026-12-24-recebimento-saida-nf-travada.sql) ──
const incompletaDe = (b: Record<string, unknown>) => asRecordT(oferta(b).incompleta);
const encerrar = (justificativa: unknown = "Cancelada pelo fornecedor, confirmado por telefone") => ({ acao: "encerrar_cancelada", justificativa });

Deno.test("incompleta: a oferta mostra o ausente como null, os avisos e quando libera; sem ciência o banco recusa, com ciência aceita", async () => {
  const campos: [string, Partial<ItemOmieSim>, string][] = [
    ["quantidade", { qRec: null }, "nQtdeRecebida"], ["unidade", { uEst: null }, "cUnidadeEstoque"],
    ["local", { local: null }, "codigoLocalEstoque"], ["movimento", { mov: null }, "cNaoGerarMovEstoque"],
  ];
  for (const [nome, item, campo] of campos) {
    const c = divergente({ item });
    const r1 = await c.rodar({});
    igual(incompletaDe(r1.body).liberado_em, "2026-12-15T11:00:00.000Z", `${nome}: 60 min depois da 1ª leitura`);
    igual((incompletaDe(r1.body).avisos as unknown[]).length > 0, true, `${nome}: diz o que faltou`);
    igual(c.desdes, ["incompleta"], `${nome}: pergunta ao banco`);
    igual(asRecordT(asRecordT((oferta(r1.body).itens as unknown[])[0]).lido)[campo], null, `${nome}: ausente é null, nunca o do pedido`);
    const r2 = await c.rodar(aceitar(oferta(r1.body).impressao));
    igual([r2.body.success, r2.body.modo, c.nfe.status], [false, "aceite_recusado", "efetivacao_parcial"], `${nome}: sem ciência`);
    const r3 = await c.rodar({ ...aceitar(oferta(r1.body).impressao), ciente_incompleta: true });
    igual([r3.body.success, r3.body.modo, c.nfe.status], [true, "divergencia_aceita", "efetivado"], `${nome}: com ciência`);
    igual([c.aceites[0].impressaoVersao, asRecordT((c.aceites[0].lido as unknown[])[0])[campo]], [2, null], `${nome}: o banco recebe o lido cru`);
    igual(c.escritas(), [], `${nome}: nada escrito no Omie`);
  }
});
Deno.test("incompleta: ciência só vale como true literal", async () => {
  for (const v of ["true", 1, null]) {
    const c = divergente({ item: { local: null } });
    const o = oferta((await c.rodar({})).body);
    igual((await c.rodar({ ...aceitar(o.impressao), ciente_incompleta: v })).body.success, false, JSON.stringify(v));
  }
});
Deno.test("incompleta: sem saber desde quando, a oferta diz null e não inventa horário", async () => {
  for (const desde of ["erro", null, "ontem"]) {
    const c = divergente({ item: { local: null } });
    c.falhas.desde = desde;
    igual(incompletaDe((await c.rodar({})).body).liberado_em, null, String(desde));
  }
});
Deno.test("incompleta: lista quebrada → nenhum item do Omie casa com o pedido, e ainda há saída", async () => {
  for (const itens of [[], [{ seq: 1 }, { seq: 1 }]] as Partial<ItemOmieSim>[][]) {
    const c = divergente();
    c.omie.itens = itens.map((x) => ({ ...c.omie.itens[0], ...x }));
    const o = oferta((await c.rodar({})).body);
    igual((o.itens as { lido: unknown }[]).map((i) => i.lido), [null], `${itens.length} item(ns)`);
  }
});
Deno.test("incompleta: a ordem dos itens não muda a impressão; o campo que aparece muda", async () => {
  const c = cenario({ semTrava: true, master: true, nfe: { status: "efetivacao_parcial" }, itens: [{}, {}], omie: { cRecebido: "S", cEtapa: "80" }, omieItens: [{ local: null }, {}],
    ledger: [{ id: "00000000-0000-4000-8000-000000000001", operacao: "concluir_recebimento", fase: "intencao", sucesso: null,
      detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [ITENS_OK[0], { ...ITENS_OK[0], nSequencia: 2, nIdProduto: 502 }] } }] });
  const a = oferta((await c.rodar({})).body).impressao;
  c.omie.itens.reverse();
  igual(oferta((await c.rodar({})).body).impressao, a, "ordem");
  c.omie.itens[0].uEst = null;
  igual(oferta((await c.rodar({})).body).impressao === a, false, "outro ausente");
});
Deno.test("incompleta: resposta recusada pelo Omie não vira leitura incompleta", async () => {
  const c = divergente({ item: { local: null } });
  c.consultaComCorpo.push({ faultstring: "ERROR: Consumo redundante detectado. (REDUNDANT)" });
  await c.rodar({});
  igual("impressao" in asRecordT(opsDo(c, "omie_recebida_vista")[0]?.detalhe), false, "sem impressão");
});
Deno.test("incompleta: aceita e o Omie segue igual → segue aceita; completou depois → aceite_desatualizado", async () => {
  const c = divergente({ item: { local: null } });
  const o = oferta((await c.rodar({})).body);
  await c.rodar({ ...aceitar(o.impressao), ciente_incompleta: true });
  igual((await c.rodar({})).body.modo, "divergencia_aceita", "igual ao aceito");
  c.omie.itens[0].local = 12;
  igual([(await c.rodar({})).body.modo, c.nfe.status], ["aceite_desatualizado", "efetivado"], "completou");
});
Deno.test("incompleta: resposta perdida → manda procurar o selo certo; repetir confirma sem segundo aceite", async () => {
  const c = divergente({ item: { local: null } });
  const o = oferta((await c.rodar({})).body);
  c.falhas.aceitar = "perdida";
  const r = await c.rodar({ ...aceitar(o.impressao), ciente_incompleta: true });
  igual(r.body.modo, "aceite_nao_confirmado", "não afirma nada");
  contem(r.body.erro, "Efetivado sem conferência completa", "o selo que a tela mostra");
  igual([(await c.rodar({})).body.modo, c.aceites.length], ["divergencia_aceita", 1], "idempotente");
});
Deno.test("incompleta: o banco recusa por tempo → a oferta volta com o horário", async () => {
  const c = divergente({ item: { local: null } });
  const o = oferta((await c.rodar({})).body);
  c.falhas.aceitar = "recusa";
  const r = await c.rodar({ ...aceitar(o.impressao), ciente_incompleta: true });
  igual([r.body.modo, incompletaDe(r.body).liberado_em], ["aceite_recusado", "2026-12-15T11:00:00.000Z"], "recusa com horário");
});

Deno.test("cancelada: a consulta grava a evidência com identidade e oferece o encerramento", async () => {
  const c = divergente({ omie: { cCancelada: "S" } });
  const r = await c.rodar({});
  igual([r.body.success, r.body.modo], [false, "cancelada"], "continua recusa");
  igual(r.body.encerramento, { liberado_em: "2026-12-15T11:00:00.000Z", recebida_no_omie: true, concluir_enviado: true }, "oferta com o rastro");
  const ev = opsDo(c, "omie_cancelada_vista");
  igual(ev.map((l) => [l.sucesso, asRecordT(l.detalhe).chave, asRecordT(l.detalhe).nIdReceb, asRecordT(l.detalhe).recebido]), [[true, CHAVE, 777, "S"]], "uma evidência");
  // Contrato com nfe_leitura_omie_desde: recebida ANTES da cancelada, na mesma execução, e `recebido: "S"` na segunda.
  const leituras = c.ledger.filter((l) => ["omie_recebida_vista", "omie_cancelada_vista", "consultar"].includes(l.operacao));
  igual(leituras.map((l) => l.operacao), ["omie_recebida_vista", "omie_cancelada_vista", "consultar"], "ordem do rastro");
  igual([c.encerramentos.length, c.nfe.status], [0, "efetivacao_parcial"], "só oferece");
});
Deno.test("cancelada: master encerra → descartado, sem escrita no Omie; repetir diz que já está descartada", async () => {
  for (const status of ["conferido", "falha_efetivacao", "efetivacao_parcial"]) {
    const c = divergente({ status, omie: { cCancelada: "S" } });
    const r = await c.rodar(encerrar());
    igual([r.http, r.body.success, r.body.modo, c.nfe.status], [200, true, "cancelada_encerrada", "descartado"], status);
    igual([c.encerramentos, c.escritas(), c.nfe.efetivacao_lock_at], [["Cancelada pelo fornecedor, confirmado por telefone"], [], null], `${status}: uma RPC, lock livre`);
    const r2 = await c.rodar(encerrar());
    igual([r2.http, r2.body.success, r2.body.modo, c.encerramentos.length], [409, false, "ja_descartada", 1], `${status}: repetido`);
  }
});
Deno.test("cancelada: quem não é master, ou justificativa curta, é recusado antes do lock e do Omie", async () => {
  const casos: [boolean, unknown, number, string][] = [
    [false, "Cancelada pelo fornecedor", 403, "encerramento_proibido"], [true, "ok", 400, "encerramento_invalido"], [true, " ".repeat(40), 400, "encerramento_invalido"], [true, undefined, 400, "encerramento_invalido"],
  ];
  for (const [master, just, http, modo] of casos) {
    const c = divergente({ master, omie: { cCancelada: "S" } });
    const r = await c.rodar({ acao: "encerrar_cancelada", justificativa: just });
    igual([r.http, r.body.modo, c.chamadas.length, c.ledger.length, c.nfe.efetivacao_epoca, c.encerramentos.length], [http, modo, 0, 0, 0, 0], modo);
  }
});
Deno.test("cancelada: o Omie não mostra mais cancelada, ou é outra NF → não encerra", async () => {
  for (const omie of [{ cCancelada: "N" }, { cCancelada: null }, { cCancelada: "N", cRecebido: "N", cEtapa: "40" }, { cCancelada: "S", nIdReceb: 1 }, { cCancelada: "S", chave: CHAVE.replace(/1$/, "2") }] as Partial<OmieSim>[]) {
    const c = divergente({ omie });
    const r = await c.rodar(encerrar());
    igual([r.body.success, c.encerramentos.length, opsDo(c, "omie_cancelada_vista").length, c.nfe.status === "descartado", c.escritas()], [false, 0, 0, false, []], JSON.stringify(omie));
  }
});
Deno.test("cancelada: NF já efetivada que o Omie cancelou não tem esta saída", async () => {
  const c = divergente({ status: "efetivado", omie: { cCancelada: "S" } });
  const r = await c.rodar(encerrar());
  igual([r.body.success, "encerramento" in r.body, c.encerramentos.length, c.nfe.status], [false, false, 0, "efetivado"], "recusa de sempre");
});
Deno.test("cancelada: banco recusou, posse perdida ou resposta perdida → não afirma encerramento", async () => {
  for (const [falha, modo, status] of [["recusa", "encerramento_recusado", "efetivacao_parcial"], ["null", "encerramento_recusado", "efetivacao_parcial"], ["perdida", "encerramento_nao_confirmado", "descartado"]] as const) {
    const c = divergente({ omie: { cCancelada: "S" } });
    c.falhas.encerrar = falha;
    const r = await c.rodar(encerrar());
    igual([r.body.success, r.body.modo, c.nfe.status], [false, modo, status], falha);
  }
});
Deno.test("cancelada: evidência que não grava não impede a recusa, e o encerramento fica para a próxima", async () => {
  const c = divergente({ omie: { cCancelada: "S" } });
  c.falhas.registrar = (l) => l.operacao === "omie_cancelada_vista";
  const r = await c.rodar(encerrar());
  igual([r.body.success, r.body.modo, c.nfe.status], [false, "encerramento_recusado", "efetivacao_parcial"], "sem evidência, sem encerramento");
});

// ── 1.5-C2b-ii: NF armada (Concluir autorizado) — quem promove é o banco ──
async function armada(over: Parameters<typeof cenario>[0] = {}) {
  const c = cenario(over);
  await ateOsSets(c);
  await c.rodar();
  if (!c.nfe.confirmacao_intencao_id) throw new Error("cenário: o Concluir não armou a NF");
  c.chamadas.length = 0;
  c.avancar(61_000);
  return c;
}
Deno.test("C2b-ii: NF armada e igual → o banco efetiva; a edge não faz UPDATE de status", async () => {
  const c = await armada();
  const id = c.nfe.confirmacao_intencao_id;
  const patches: Record<string, unknown>[] = [];
  c.falhas.atualizar = (p) => { patches.push(p); return false; };
  const r = await c.rodar({ acao: "reconciliar" });
  igual([r.body.success, r.body.modo], [true, "reconciliado"], "resposta");
  igual(c.juizes.map((j) => j.intencaoId), [id], "uma chamada ao juiz, com a intenção armada");
  igual(Object.keys(c.juizes[0].leitura).sort(), ["cCancelada", "cChaveNfe", "cEtapa", "cRecebido", "chaveConflitante", "itensOmie", "nIdReceb"], "chaves exatas da leitura");
  igual(patches.filter((p) => "status" in p || "efetivado_at" in p), [], "nenhum UPDATE de status");
  igual([c.nfe.status, c.escritas()], ["efetivado", []], "efetivada sem escrita no Omie");
});
Deno.test("C2b-ii: NF armada e diferente → divergente pelo banco, com a oferta de aceite", async () => {
  const c = await armada({ master: true });
  c.omie.itens[0].qRec = 54;
  const r = await c.rodar({ acao: "reconciliar" });
  igual([r.body.success, r.body.modo, r.body.confirmacao], [false, "efetivacao_parcial", "divergente"], "resposta");
  if (!r.body.aceite) throw new Error("a oferta de aceite sumiu");
  igual(c.nfe.status, "efetivacao_parcial", "segue parcial");
  igual(c.ledger.filter((l) => l.operacao === "reconciliado").length, 1, "só o banco grava reconciliado");
});
Deno.test("C2b-ii: leitura inconclusiva → parcial, com a oferta da leitura incompleta", async () => {
  const c = await armada({ master: true });
  c.omie.itens[0].local = null;
  c.falhas.juiz = "inconclusiva";
  const r = await c.rodar({ acao: "reconciliar" });
  igual([r.body.modo, r.body.confirmacao], ["efetivacao_parcial", "inconclusiva"], "resposta");
  igual(asRecordT(asRecordT(r.body.aceite).incompleta).avisos, ["seq 1: local de estoque ausente"], "a oferta diz o que faltou");
  contem((r.body.divergencias as string[]).join("|"), "local de estoque ausente", "diz o campo que faltou");
});
Deno.test("C2b-ii: aceite de divergência numa NF armada decide antes: o juiz não é chamado, nem depois do aceite", async () => {
  const c = await armada({ master: true });
  c.omie.itens[0].qRec = 54;
  const oferta = (await c.rodar({ acao: "reconciliar" })).body.aceite as { impressao: string };
  c.juizes.length = 0;
  c.avancar(61_000);
  const corpo = { acao: "aceitar_divergencia", justificativa: "conferido na doca com o fornecedor", impressao: oferta.impressao };
  igual((await c.rodar(corpo)).body.modo, "divergencia_aceita", "aceite");
  c.avancar(61_000);
  const r = await c.rodar({ acao: "reconciliar" });
  igual(r.body.modo, "divergencia_aceita", "reconciliar depois do aceite");
  igual(c.juizes.length, 0, "juiz nunca chamado");
});
Deno.test("C2b-ii: juiz sem resposta → estado_nao_gravado; a próxima chamada converge", async () => {
  const c = await armada();
  c.falhas.juiz = "perdida";
  const r = await c.rodar({ acao: "reconciliar" });
  igual([r.http, r.body.modo], [500, "estado_nao_gravado"], "não afirma nada");
  c.falhas.juiz = "normal";
  c.avancar(61_000);
  igual((await c.rodar({ acao: "reconciliar" })).body.success, true, "converge");
});
Deno.test("C2b-ii: juiz devolve posse perdida → recusado, sem reconciliado", async () => {
  const c = await armada();
  c.falhas.juiz = "null";
  const r = await c.rodar({ acao: "reconciliar" });
  igual([r.body.success, r.body.modo], [false, "recusado"], "resposta");
  igual(c.ledger.some((l) => l.operacao === "reconciliado"), false, "ledger");
});
Deno.test("C2b-ii: NF nunca armada segue pelo caminho antigo", async () => {
  const c = cenario({ omie: { cRecebido: "S", cEtapa: "80" } });
  igual((await c.rodar({ acao: "reconciliar" })).body.modo, "reconciliado", "modo");
  igual([c.juizes.length, c.nfe.status], [0, "efetivado"], "sem juiz");
});
Deno.test("C2b-ii: depois do Concluir a tela diz que confirma sozinho e que não é para receber", async () => {
  const c = cenario();
  await ateOsSets(c);
  const r = await c.rodar();
  contem(r.body.erro, "o app confirma sozinho", "automático");
  contem(r.body.erro, "NÃO receba manualmente no Omie", "não receber");
  contem(r.body.erro, "Já recebida no Omie?", "o clique segue valendo");
});
Deno.test("C2b-ii: a edge acha igual e o banco diz divergente → a oferta aparece e o aceite funciona (Fable P1-1)", async () => {
  const c = await armada({ master: true });
  c.falhas.juiz = "discorda";
  const r = await c.rodar({ acao: "reconciliar" });
  igual([r.body.success, r.body.confirmacao], [false, "divergente"], "vale o banco");
  const oferta = r.body.aceite as { impressao: string } | undefined;
  if (!oferta) throw new Error("NF sem saída: divergente no banco e sem oferta de aceite");
  c.avancar(61_000);
  const a = await c.rodar({ acao: "aceitar_divergencia", justificativa: "conferido na doca com o fornecedor", impressao: oferta.impressao });
  igual([a.body.success, a.body.modo, c.nfe.status], [true, "divergencia_aceita", "efetivado"], "aceite");
});
Deno.test("C2b-ii: aceite pedido e o banco confirma igual → reconciliado, sem aceite gravado", async () => {
  const c = await armada({ master: true });
  const r = await c.rodar({ acao: "aceitar_divergencia", justificativa: "conferido na doca com o fornecedor", impressao: "0".repeat(64) });
  igual([r.body.modo, c.aceites.length], ["reconciliado", 0], "sem divergência não há o que aceitar");
});
Deno.test("C2b-ii: a consulta do cron é a mesma da consulta inicial do clique", async () => {
  const c = cenario();
  await c.rodar({ acao: "reconciliar" });
  igual(c.chamadas[0].param, { nIdReceb: 777, cChaveNfe: CHAVE }, "parâmetro da trégua");
});
