import { validarEstado } from "./historico.ts";
import { autorizarArmazemDaNf } from "./autorizacao.ts";
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { authorizeCron, authorizeCronOrStaff } from "../_shared/auth.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";
import { chamarOmie } from "../_shared/omie-cliente.ts";
import { ehEscritaIndeterminada } from "../_shared/omie-chamada-relogio.ts";
import { escritaCritica } from "../_shared/escrita-critica.ts";
import { efetivarNfe, TETO_SINCRONO_MS, type LinhaLedger, type NfeRow, type OmieCallResult, type RegistroLedger, type RepoEfetivacao } from "./fluxo.ts";
import { confirmarNfe, type PedidoCron, portaDoCron, type RepoConfirmacao } from "./confirmacao.ts";
import { lerResultadoJuiz } from "./juiz.ts";

const RE_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const objeto = (v: unknown): Record<string, unknown> | null => (v && typeof v === "object" && !Array.isArray(v) ? v as Record<string, unknown> : null);
import { classificarRespostaOmie, credenciaisDoArmazem, type ItemApp, maxTentativasDoMetodo } from "./regras.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
};

const RECEB_URL = "https://app.omie.com.br/api/v1/produtos/recebimentonfe/";
/** Cadastro de produto (ConsultarProduto) — política de lote do 1.5. */
const PRODUTOS_URL = "https://app.omie.com.br/api/v1/geral/produtos/";

interface WarehouseJoin { code?: string | null; }

function jsonRes(body: Record<string, unknown>, status = 200) {
  // `versao` em TODA resposta (sucesso, parcial e erro), não só na da sonda: a pergunta "essa
  // correção subiu?" quase sempre é feita sobre uma efetivação que JÁ aconteceu.
  return new Response(JSON.stringify({ ...body, versao: VERSAO }), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

const credenciais = (armazem: string | null) => credenciaisDoArmazem(armazem, (n) => Deno.env.get(n));

// ── Chamada ao Omie: núcleo compartilhado (_shared/omie-cliente.ts, M-48) + adaptador legado ──
// O wrapper antigo REENVIAVA em 5xx/rede qualquer método — inclusive o `ConcluirRecebimento`, que
// não é escrita de SET: um 5xx com o recebimento já concluído no Omie virava segundo envio. Agora
// a política é a do núcleo: leitura repete transitório; `Alterar*` (SET) repete; `Concluir*` sai
// INDETERMINADA na hora, sem reenvio. A indeterminada volta como falha do passo (a flag `_ok` não
// é marcada) com a mensagem de vocabulário fixo — e a próxima efetivação CONSULTA antes de
// escrever: se o Omie já concluiu, a bifurcação reconcilia em vez de reenviar.
async function chamadaOmie(
  url: string,
  call: string,
  param: Record<string, unknown>,
  creds: { appKey: string; appSecret: string },
  conta: string,
  deadline?: number,
): Promise<OmieCallResult> {
  try {
    const res = await chamarOmie(
      { url, metodo: call, param, credenciais: creds },
      {
        conta,
        ...(deadline !== undefined ? { deadline } : {}),
        maxTentativas: maxTentativasDoMetodo(call),
        aoRepetir: ({ tentativa, atrasoMs }) =>
          console.warn(`[omie-nfe-recebimento] ${call} transitório, retry ${tentativa} in ${atrasoMs}ms`),
      },
    );
    const data: unknown = res.corpo ?? { raw: res.texto };
    // 2xx ilegível (já repetido pelo núcleo) é FALHA: como sucesso, a lista ausente virava fim.
    return res.ok && res.corpo !== null ? { error: false, data } : { error: true, status: res.status, data };
  } catch (err) {
    if (ehEscritaIndeterminada(err)) return { error: true, indeterminada: true, data: { message: err.message } };
    // Numa escrita, a única exceção que não é indeterminada é a recusa por falta de tempo ANTES do fetch
    // (`_shared/omie-chamada-relogio.ts`): a chamada não foi feita (Codex 1.5-B P1.6 2ª rodada).
    const msg = String(err);
    if (msg.includes("a chamada NÃO foi feita")) return { error: true, naoEnviado: true, data: { message: msg } };
    return { error: true, data: { message: msg } };
  }
}

Deno.serve(async (req) => {
  // Os prazos da efetivação contam da ENTRADA da requisição, não do lock (Codex 1.5-B P1.6).
  const inicioRequisicao = Date.now();
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonRes({ error: "Method not allowed" }, 405);
  }

  // ⚠️ SONDA DE VERSÃO — antes de tudo, porque daqui pra frente a edge EFETIVA a NF-e no Omie
  // (AlterarRecebimento → AlterarEtapaRecebimento etapa 40 → ConcluirRecebimento): entrada de
  // estoque e fiscal no ERP, mais o lock e uma tentativa consumida.
  //
  // Duas diferenças em relação às outras edges instrumentadas, ambas deliberadas:
  //  1. o corpo é consumido AQUI (req.json() é one-shot) e reaproveitado no fluxo real abaixo;
  //  2. a sonda tem gate PRÓPRIO (`authorizeCronOrStaff`) em vez de esperar o gate staff desta
  //     edge. O gate daqui exige JWT de usuário staff e não aceita x-cron-secret — mas é pelo SQL
  //     Editor, com cron-secret, que a sonda é invocada em produção; atrás dele, seria inalcançável
  //     para quem precisa dela. Nenhum caminho fica sem auth, e o FLUXO REAL continua exigindo o
  //     gate staff completo logo abaixo — o desvio vale só para a resposta sem efeito.
  // O custo é pago só quando `probe` vem no corpo: sem a chave, nada disto executa.
  // Ver versao.ts / _shared/sonda-versao.ts.
  let corpoBruto: unknown = {};
  try {
    corpoBruto = await req.json();
  } catch {
    corpoBruto = {};
  }
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo !== "disparo") {
    const authSonda = await authorizeCronOrStaff(req);
    if (!authSonda.ok) return authSonda.response;
    if (decisaoSonda.tipo === "sonda") return jsonRes(respostaSonda(VERSAO), 200);
    return jsonRes({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO), versao: VERSAO }, 400);
  }

  // ── Modo CRON (1.5-C2b-ii): só com `x-cron-secret`; JWT de staff com esta origem é 401. Só LÊ no Omie. ──
  const cron = portaDoCron(corpoBruto, () => authorizeCron(req).ok);
  if (cron?.tipo === "recusa") return jsonRes({ error: cron.erro }, cron.http);
  if (cron) {
    const { pedido } = cron;
    try {
      const execucaoId = crypto.randomUUID();
      const servico = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
      const r = await confirmarNfe(pedido, {
        execucaoId,
        repo: criarRepoConfirmacao(servico, pedido, execucaoId),
        consultarRecebimento: (param, cred, conta, deadline) => chamadaOmie(RECEB_URL, "ConsultarRecebimento", param, cred, conta, deadline),
        credenciais,
        inicio: inicioRequisicao,
        agora: () => new Date(),
      });
      console.log(`[omie-nfe-recebimento] cron ${pedido.nfeId} → ${String(r.body.modo)} execucao=${execucaoId}`);
      return jsonRes({ ...r.body, execucao_id: execucaoId }, r.http);
    } catch (err) {
      console.error("[omie-nfe-recebimento] cron: erro inesperado:", err);
      return jsonRes({ error: "Erro interno" }, 500);
    }
  }

  // ── Auth check ──
  const authHeader = req.headers.get("Authorization");
  if (!authHeader?.startsWith("Bearer ")) {
    return jsonRes({ error: "Unauthorized" }, 401);
  }

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );

  const supabaseAuth = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_ANON_KEY")!,
    { global: { headers: { Authorization: authHeader } } },
  );

  const token = authHeader.replace("Bearer ", "");
  const { data: claimsData, error: claimsErr } = await supabaseAuth.auth.getClaims(token);
  if (claimsErr || !claimsData?.claims) {
    return jsonRes({ error: "Unauthorized" }, 401);
  }

  // SECURITY: staff-only — o recebimento fica atribuído a quem o executa (ledger `executado_por`).
  const callerUserId = (claimsData.claims as { sub?: string }).sub;
  if (!callerUserId) return jsonRes({ error: "Unauthorized" }, 401);
  const { data: callerRoles, error: rolesErr } = await supabase
    .from("user_roles")
    .select("role")
    .eq("user_id", callerUserId);
  if (rolesErr) return jsonRes({ error: "Não consegui verificar o papel do usuário" }, 500);
  const allowed = new Set(["employee", "master"]);
  if (!(callerRoles ?? []).some((r: { role: string }) => allowed.has(r.role))) {
    return jsonRes({ error: "Forbidden" }, 403);
  }

  try {
    // Corpo já consumido no bloco da sonda acima (req.json() é one-shot).
    const body: Record<string, unknown> =
      typeof corpoBruto === "object" && corpoBruto !== null && !Array.isArray(corpoBruto)
        ? corpoBruto as Record<string, unknown>
        : {};
    const nfeRecebimentoId = typeof body.nfe_recebimento_id === "string" ? body.nfe_recebimento_id : "";
    if (!nfeRecebimentoId) {
      return jsonRes({ error: "nfe_recebimento_id obrigatório" }, 400);
    }

    // ── Gate de ARMAZÉM (1.5-C2a), antes de QUALQUER leitura ou escrita no Omie — diagnóstico incluído ──
    // Com o JWT de quem chama (`supabaseAuth`): `auth.uid()` é o usuário, e a regra é a mesma da RLS do 1.7.
    const gate = await autorizarArmazemDaNf((args) => supabaseAuth.rpc("recebimento_pode_nfe", args), nfeRecebimentoId);
    if (!gate.ok) return jsonRes({ error: gate.error }, gate.http);

    // ── A0: modo DIAGNÓSTICO read-only (ConsultarRecebimento, nada escrito no Omie) ──
    if (body.diagnostico === true) {
      const { data: nfeDiag, error: nfeDiagErr } = await supabase
        .from("nfe_recebimentos")
        .select("omie_id_receb, numero_nfe, status, efetivacao_tentativas, warehouses(code)")
        .eq("id", nfeRecebimentoId)
        .single();
      if (nfeDiagErr || !nfeDiag) return jsonRes({ error: "NF-e não encontrada" }, 404);
      if (!nfeDiag.omie_id_receb) return jsonRes({ error: "omie_id_receb ausente — NF-e não importada pelo Omie" }, 400);
      const whCode = (nfeDiag.warehouses as WarehouseJoin | null)?.code ?? null;
      const credD = credenciais(whCode);
      if (!credD) return jsonRes({ error: `Sem credencial Omie para o armazém "${whCode ?? "?"}"` }, 500);
      console.log(`[omie-nfe-recebimento] DIAGNÓSTICO read-only nIdReceb=${nfeDiag.omie_id_receb}`);
      const consultaRes = await chamadaOmie(RECEB_URL, "ConsultarRecebimento", { nIdReceb: nfeDiag.omie_id_receb }, credD, whCode ?? "", inicioRequisicao + TETO_SINCRONO_MS);
      const cls = classificarRespostaOmie({ httpOk: !consultaRes.error, status: consultaRes.error ? consultaRes.status : 200, body: consultaRes.data });
      const { error: diagLedgerErr } = await supabase.from("nfe_efetivacao_tentativas").insert({
        nfe_recebimento_id: nfeRecebimentoId,
        tentativa: (nfeDiag.efetivacao_tentativas as number | null) ?? 0,
        operacao: "diagnostico",
        sucesso: cls.sucesso,
        erro: cls.erro,
        omie_status: cls.omieStatus,
        fase: "resultado",
        executado_por: callerUserId,
        versao: VERSAO,
      });
      if (diagLedgerErr) console.error("[omie-nfe-recebimento] ledger do diagnóstico não gravou:", diagLedgerErr.message);
      return jsonRes({
        ok: cls.sucesso,
        modo: "diagnostico",
        nfe_recebimento_id: nfeRecebimentoId,
        numero_nfe: nfeDiag.numero_nfe,
        status_app: nfeDiag.status,
        warehouse: whCode,
        omie_id_receb: nfeDiag.omie_id_receb,
        classificacao: cls,
        ...(diagLedgerErr ? { ledger_incompleto: true } : {}),
        consultar_recebimento: consultaRes.data, // JSON CRU do Omie (campos reais)
      });
    }

    const execucaoId = crypto.randomUUID();
    const repo = criarRepo(supabase, nfeRecebimentoId, { execucaoId, executadoPor: callerUserId });
    console.log(`[omie-nfe-recebimento] ${String(body.acao ?? "reconciliar")} ${nfeRecebimentoId} execucao=${execucaoId}`);
    const r = await efetivarNfe(body, nfeRecebimentoId, {
      execucaoId,
      repo,
      omie: (metodo, param, cred, conta, deadline) => chamadaOmie(RECEB_URL, metodo, param, cred, conta, deadline),
      omieProduto: (param, cred, conta, deadline) => chamadaOmie(PRODUTOS_URL, "ConsultarProduto", param, cred, conta, deadline),
      credenciais,
      inicio: inicioRequisicao,
      agora: () => new Date(),
      dormir: (ms) => new Promise((res) => setTimeout(res, ms)),
      // Aceite de divergência: só master. O banco confere de novo (RCB25).
      autorMaster: (callerRoles ?? []).some((r: { role: string }) => r.role === "master"),
    });
    return jsonRes({ ...r.body, execucao_id: execucaoId }, r.http);
  } catch (err) {
    console.error("[omie-nfe-recebimento] Erro inesperado:", err);
    return jsonRes({ error: "Erro interno", details: String(err) }, 500);
  }
});


/** Repositório real: cada método LANÇA se o banco recusou (o fluxo decide o que fazer). */
function criarRepo(
  supabase: SupabaseClient,
  nfeId: string,
  execucao: { execucaoId: string; executadoPor: string },
): RepoEfetivacao {
  let contexto: Promise<{ conta: string | null; cnpj: string | null; emissao: string | null }> | undefined;
  return {
    async reservarLock(lockTs, cutoff) {
      // Lock E época numa instrução (db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql §1).
      const { data, error } = await supabase.rpc("reservar_efetivacao_nfe", { p_nfe_id: nfeId, p_lock_ts: lockTs, p_cutoff: cutoff });
      if (error) throw new Error(`reservar_efetivacao_nfe: ${error.message}`);
      if (data === null) return null;
      if (typeof data !== "number" || !Number.isSafeInteger(data) || data < 1) throw new Error("reservar_efetivacao_nfe: época fora do contrato");
      return data;
    },
    async liberarLock(posse) {
      await escritaCritica(
        "nfe_recebimentos.liberar_lock",
        supabase.from("nfe_recebimentos").update({ efetivacao_lock_at: null }).eq("id", nfeId)
          .eq("efetivacao_lock_at", posse.lockTs).eq("efetivacao_epoca", posse.epoca),
      );
    },
    async registrarIntencao(posse, linha) {
      // Posse (lock + época) + prova + intenção + status/motivo de retomada numa transação (§3).
      const { data, error } = await supabase.rpc("registrar_intencao_escrita_nfe", {
        p_nfe_id: nfeId,
        p_lock_ts: posse.lockTs,
        p_epoca: posse.epoca,
        p_execucao_id: execucao.execucaoId,
        p_tentativa: linha.tentativa,
        p_operacao: linha.operacao,
        p_detalhe: linha.detalhe ?? {},
        p_executado_por: execucao.executadoPor,
        p_versao: VERSAO,
      });
      if (error) throw new Error(`registrar_intencao_escrita_nfe: ${error.message}`);
      if (data === null) return null;
      // Contrato tipado (R2): fora dele = a intenção falhou e NADA é enviado.
      const r = objeto(data);
      if (!r || typeof r.intencao_id !== "string" || !RE_UUID.test(r.intencao_id)) throw new Error("registrar_intencao_escrita_nfe: resposta sem intencao_id uuid");
      if (r.status !== "efetivacao_parcial") throw new Error("registrar_intencao_escrita_nfe: status fora do contrato");
      if (typeof r.efetivacao_erro !== "string") throw new Error("registrar_intencao_escrita_nfe: resposta sem efetivacao_erro");
      return { intencaoId: r.intencao_id, status: r.status, efetivacaoErro: r.efetivacao_erro };
    },
    async resolverConfirmacao(posse, tentativa, intencaoId, leitura) {
      const { data, error } = await supabase.rpc("resolver_confirmacao_nfe", {
        p_nfe_id: nfeId, p_lock_ts: posse.lockTs, p_epoca: posse.epoca, p_execucao_id: execucao.execucaoId, p_tentativa: tentativa,
        p_intencao_id: intencaoId, p_leitura: leitura, p_despacho: null, p_executado_por: execucao.executadoPor, p_versao: VERSAO,
      });
      if (error) throw new Error(`resolver_confirmacao_nfe: ${error.message}`);
      return lerResultadoJuiz(data);
    },
    async autorizarEnvioConcluir(posse, intencaoId) {
      const { data, error } = await supabase.rpc("autorizar_envio_concluir_nfe", {
        p_nfe_id: nfeId, p_lock_ts: posse.lockTs, p_epoca: posse.epoca, p_execucao_id: execucao.execucaoId, p_intencao_id: intencaoId,
      });
      if (error) throw new Error(`autorizar_envio_concluir_nfe: ${error.message}`);
      // Só o booleano `true` autoriza; qualquer outra coisa é "não".
      return data === true;
    },
    async registrarConcluirNaoEnviado(posse, tentativa, intencaoId, erro) {
      const { data, error } = await supabase.rpc("registrar_concluir_nao_enviado_nfe", {
        p_nfe_id: nfeId, p_lock_ts: posse.lockTs, p_epoca: posse.epoca, p_execucao_id: execucao.execucaoId, p_tentativa: tentativa,
        p_intencao_id: intencaoId, p_erro: erro, p_executado_por: execucao.executadoPor, p_versao: VERSAO,
      });
      if (error) throw new Error(`registrar_concluir_nao_enviado_nfe: ${error.message}`);
      if (data === null) return null;
      const r = objeto(data);
      if (!r || typeof r.efetivacao_erro !== "string" || typeof r.pendencia_fechada !== "boolean") {
        throw new Error("registrar_concluir_nao_enviado_nfe: resposta fora do contrato");
      }
      return { efetivacaoErro: r.efetivacao_erro, pendenciaFechada: r.pendencia_fechada };
    },
    async aceitarDivergencia(posse, tentativa, pedido) {
      const { data, error } = await supabase.rpc("aceitar_divergencia_recebimento_nfe", {
        p_nfe_id: nfeId, p_lock_ts: posse.lockTs, p_epoca: posse.epoca, p_execucao_id: execucao.execucaoId, p_tentativa: tentativa,
        p_justificativa: pedido.justificativa, p_impressao: pedido.impressao, p_impressao_versao: pedido.impressaoVersao,
        p_lido: pedido.lido, p_executado_por: execucao.executadoPor, p_versao: VERSAO, p_ciente_incompleta: pedido.cienteIncompleta,
      });
      if (error) {
        // Só o código do banco prova a recusa. Qualquer outra falha pode ter gravado: lança, e a tela consulta de novo.
        const codigo = (error as { code?: string }).code ?? "";
        if (/^RCB[0-9]{2}$/.test(codigo) || codigo === "22023") return { tipo: "recusado", codigo, erro: error.message };
        throw new Error(`aceitar_divergencia_recebimento_nfe: ${error.message}`);
      }
      if (data === null) return null;
      const r = objeto(data);
      if (!r || r.status !== "efetivado" || typeof r.concluir_sem_desfecho !== "boolean") throw new Error("aceitar_divergencia_recebimento_nfe: resposta fora do contrato");
      return { tipo: "aceito", concluirSemDesfecho: r.concluir_sem_desfecho };
    },
    async encerrarCancelada(posse, tentativa, justificativa) {
      const { data, error } = await supabase.rpc("encerrar_nfe_cancelada_omie", {
        p_nfe_id: nfeId, p_lock_ts: posse.lockTs, p_epoca: posse.epoca, p_execucao_id: execucao.execucaoId, p_tentativa: tentativa,
        p_justificativa: justificativa, p_executado_por: execucao.executadoPor, p_versao: VERSAO,
      });
      if (error) {
        // Como no aceite: só o código do banco prova a recusa.
        const codigo = (error as { code?: string }).code ?? "";
        if (/^RCB[0-9]{2}$/.test(codigo) || codigo === "22023") return { tipo: "recusado", codigo, erro: error.message };
        throw new Error(`encerrar_nfe_cancelada_omie: ${error.message}`);
      }
      if (data === null) return null;
      if (objeto(data)?.status !== "descartado") throw new Error("encerrar_nfe_cancelada_omie: resposta fora do contrato");
      return { tipo: "encerrada" };
    },
    async leituraDesde(situacao) {
      const { data, error } = await supabase.rpc("nfe_leitura_omie_desde", { p_nfe_id: nfeId, p_situacao: situacao });
      if (error) throw new Error(`nfe_leitura_omie_desde: ${error.message}`);
      if (data !== null && typeof data !== "string") throw new Error("nfe_leitura_omie_desde: resposta fora do contrato");
      return data;
    },
    ...criarTregua(supabase, execucao.execucaoId),
    async lerNfe() {
      const { data, error } = await supabase
        .from("nfe_recebimentos")
        .select("id, numero_nfe, status, omie_id_receb, chave_acesso, efetivacao_tentativas, alterar_recebimento_ok, alterar_etapa_ok, concluir_recebimento_ok, efetivacao_erro, confirmacao_intencao_id, warehouses(code)")
        .eq("id", nfeId)
        .maybeSingle();
      if (error) throw new Error(`nfe_recebimentos: ${error.message}`);
      if (!data) return null;
      const { warehouses, ...resto } = data as Record<string, unknown>;
      return { ...(resto as Omit<NfeRow, "armazem">), armazem: (warehouses as WarehouseJoin | null)?.code ?? null };
    },
    async lerItens() {
      const { data, error } = await supabase
        .from("nfe_recebimento_itens")
        .select("id, sequencia, produto_omie_id, quantidade_nfe, quantidade_conferida, quantidade_esperada, status_item, unidade_estoque, unidade_nfe, conversao_status, conversao_id, conversao_evidencia")
        .eq("nfe_recebimento_id", nfeId)
        .order("sequencia")
        .range(0, 999);
      if (error) throw new Error(`nfe_recebimento_itens: ${error.message}`);
      if (!Array.isArray(data)) throw new Error("nfe_recebimento_itens: resposta sem linhas");
      if (data.length >= 1000) throw new Error("nfe_recebimento_itens: 1.000+ itens — fora do teto desta edge");
      return data as ItemApp[];
    },
    async atualizarNfe(posse, patch, statusEsperado, erroEsperado) {
      // Lock E época (1.5-C2b-i §1): uma execução atrasada com o mesmo lockTs não tem a época.
      let q = supabase
        .from("nfe_recebimentos")
        .update(patch)
        .eq("id", nfeId)
        .eq("efetivacao_lock_at", posse.lockTs)
        .eq("efetivacao_epoca", posse.epoca);
      if (statusEsperado !== undefined) q = q.eq("status", statusEsperado);
      // Compare-and-update pelo motivo observado (1.5-C1): NULL compara com IS, não com =.
      if (erroEsperado !== undefined) q = erroEsperado === null ? q.is("efetivacao_erro", null) : q.eq("efetivacao_erro", erroEsperado);
      // RETURNING: o motivo gravado, lido do primário na mesma instrução (base da troca de orientação).
      const { data, error } = await q.select("id, efetivacao_erro");
      if (error) throw new Error(`nfe_recebimentos.update: ${error.message}`);
      if (!Array.isArray(data) || data.length !== 1) throw new Error(`nfe_recebimentos.update alterou ${Array.isArray(data) ? data.length : "?"} linhas (lock perdido ou motivo mudou?)`);
      const linha = data[0] as { efetivacao_erro?: unknown };
      if (typeof linha.efetivacao_erro !== "string" && linha.efetivacao_erro !== null) throw new Error("nfe_recebimentos.update: resposta sem efetivacao_erro");
      return { efetivacao_erro: linha.efetivacao_erro };
    },
    async incrementarTentativa(posse) {
      // RPC → primário: `+ 1` sobre a linha, só para o dono do lock E da época (sobrecarga do C2b-i).
      const { data, error } = await supabase.rpc("incrementar_tentativa_efetivacao_nfe", { p_nfe_id: nfeId, p_lock_ts: posse.lockTs, p_epoca: posse.epoca });
      if (error) throw new Error(`incrementar_tentativa_efetivacao_nfe: ${error.message}`);
      const r = (data && typeof data === "object" && !Array.isArray(data) ? data : {}) as Record<string, unknown>;
      if (typeof r.tentativa !== "number" || !Number.isInteger(r.tentativa) || r.tentativa < 1) {
        throw new Error("incrementar_tentativa_efetivacao_nfe: resposta sem tentativa inteira ≥ 1");
      }
      if (!("efetivacao_erro" in r) || (typeof r.efetivacao_erro !== "string" && r.efetivacao_erro !== null)) {
        throw new Error("incrementar_tentativa_efetivacao_nfe: resposta sem efetivacao_erro");
      }
      return { tentativa: r.tentativa, efetivacao_erro: r.efetivacao_erro };
    },
    registrar: criarRegistrador(supabase, nfeId, execucao),
    async lerEstado(lockTs) {
      // POST (RPC) → primário: NF + histórico numa consulta, sob o lock (db/2026-12-20-…-c1-leitura-primario.sql).
      const r = await supabase.rpc("ler_estado_efetivacao_nfe", { p_nfe_id: nfeId, p_lock_ts: lockTs, p_execucao_id: execucao.execucaoId });
      const { nfe, historico } = validarEstado(r, nfeId);
      return { nfe: nfe as NfeRow, historico: historico as RegistroLedger[] };
    },
    async redecidirConversao(item, evidenciaOmie) {
      // Os MESMOS argumentos do importador (importar_nfe_recebimento, db/2026-12-14-…-conversao-versionada.sql):
      // conta = warehouses.code; CNPJ do emitente só com dígitos; emissão da NF; a evidência gravada.
      contexto ??= (async () => {
        const { data, error } = await supabase
          .from("nfe_recebimentos")
          .select("cnpj_emitente, data_emissao, warehouses(code)")
          .eq("id", nfeId)
          .maybeSingle();
        if (error) throw new Error(`nfe_recebimentos (contexto da conversão): ${error.message}`);
        if (!data) throw new Error("nfe_recebimentos (contexto da conversão): NF sumiu");
        const cnpj = String(data.cnpj_emitente ?? "").replace(/[^0-9]/g, "");
        return {
          conta: (data.warehouses as WarehouseJoin | null)?.code ?? null,
          cnpj: cnpj === "" ? null : cnpj,
          emissao: (data.data_emissao as string | null) ?? null,
        };
      })();
      const ctx = await contexto;
      const { data, error } = await supabase.rpc("recebimento_resolver_conversao", {
        p_conta: ctx.conta,
        p_produto_omie_id: item.produto_omie_id,
        p_cnpj: ctx.cnpj,
        p_quantidade_nfe: item.quantidade_nfe,
        p_data_emissao: ctx.emissao,
        p_evidencia: evidenciaOmie,
      });
      if (error) throw new Error(`recebimento_resolver_conversao: ${error.message}`);
      if (!Array.isArray(data)) throw new Error("recebimento_resolver_conversao: resposta sem linhas");
      if (data.length > 1) throw new Error(`recebimento_resolver_conversao: ${data.length} linhas (esperada 1)`);
      if (data.length === 0) return null;
      const l = data[0] as Record<string, unknown>;
      // Fora do contrato SQL = erro, nunca `null` (Codex 1.5-B P2.10): um `r_conversao_id` ausente ou
      // malformado viraria "sem regra" e casaria com o `null` de um item `mesma_unidade`.
      const campos = ["r_status", "r_conversao_id", "r_quantidade_esperada", "r_unidade_estoque"];
      for (const c of campos) if (!(c in l)) throw new Error(`recebimento_resolver_conversao: resposta sem ${c}`);
      const uuidOuNulo = (v: unknown) => {
        if (v === null) return null;
        if (typeof v === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(v)) return v.toLowerCase();
        throw new Error("recebimento_resolver_conversao: r_conversao_id fora do contrato (uuid ou null)");
      };
      const textoOuNulo = (v: unknown, c: string) => {
        if (v === null || typeof v === "string") return v as string | null;
        throw new Error(`recebimento_resolver_conversao: ${c} fora do contrato`);
      };
      const q = l.r_quantidade_esperada;
      if (q !== null && !(typeof q === "number" && Number.isInteger(q))) {
        throw new Error("recebimento_resolver_conversao: r_quantidade_esperada fora do contrato (inteiro ou null)");
      }
      return {
        status: textoOuNulo(l.r_status, "r_status"),
        conversaoId: uuidOuNulo(l.r_conversao_id),
        quantidadeEsperada: q as number | null,
        unidadeEstoque: textoOuNulo(l.r_unidade_estoque, "r_unidade_estoque"),
      };
    },
  };
}

/** Trégua no banco, igual para o clique e para o cron. */
function criarTregua(supabase: SupabaseClient, execucaoId: string) {
  return {
    async treguaReservar(conta: string, metodo: string, param: Record<string, unknown>, chamada: string) {
      const { data, error } = await supabase.rpc("omie_tregua_reservar", {
        p_conta: conta, p_metodo: metodo, p_parametro: param, p_execucao: execucaoId, p_chamada: chamada,
      });
      if (error) throw new Error(`omie_tregua_reservar: ${error.message}`);
      const r = objeto(data);
      if (!r || typeof r.ok !== "boolean" || typeof r.espera_ms !== "number" || !Number.isFinite(r.espera_ms)) {
        throw new Error("omie_tregua_reservar: resposta fora do contrato");
      }
      return { ok: r.ok, esperaMs: r.espera_ms };
    },
    async treguaLiberar(conta: string, metodo: string, param: Record<string, unknown>, chamada: string, chamou: boolean, redundant: boolean) {
      const { data, error } = await supabase.rpc("omie_tregua_liberar", {
        p_conta: conta, p_metodo: metodo, p_parametro: param, p_execucao: execucaoId, p_chamada: chamada,
        p_chamou: chamou, p_redundant: redundant,
      });
      if (error) throw new Error(`omie_tregua_liberar: ${error.message}`);
      return data === true;
    },
  };
}

/** Uma linha do ledger. `executadoPor` nulo = cron. */
function criarRegistrador(supabase: SupabaseClient, nfeId: string, execucao: { execucaoId: string; executadoPor: string | null }) {
  return async (linha: LinhaLedger): Promise<void> => {
    await escritaCritica(
      "nfe_efetivacao_tentativas.insert",
      supabase.from("nfe_efetivacao_tentativas").insert({
        nfe_recebimento_id: nfeId,
        tentativa: linha.tentativa,
        operacao: linha.operacao,
        sucesso: linha.sucesso,
        erro: linha.erro ?? null,
        omie_status: linha.omie_status ?? null,
        fase: linha.fase,
        detalhe: linha.detalhe ?? null,
        execucao_id: execucao.execucaoId,
        executado_por: execucao.executadoPor,
        versao: VERSAO,
        // Época na coluna (o fluxo pôs `execucao`/`epoca` no detalhe — CHECK ck_nfe_efetivacao_prova).
        epoca: linha.epoca ?? null,
      }),
    );
  };
}

/** Repositório do modo CRON: só RPCs e o INSERT do ledger — nenhum UPDATE em `nfe_recebimentos`. */
function criarRepoConfirmacao(supabase: SupabaseClient, pedido: PedidoCron, execucaoId: string): RepoConfirmacao {
  const alvo = { p_nfe_id: pedido.nfeId, p_intencao_id: pedido.intencaoId, p_despacho: pedido.despacho };
  return {
    ...criarTregua(supabase, execucaoId),
    registrar: criarRegistrador(supabase, pedido.nfeId, { execucaoId, executadoPor: null }),
    async reservar(lockTs, cutoff) {
      const { data, error } = await supabase.rpc("reservar_confirmacao_nfe", { ...alvo, p_lock_ts: lockTs, p_cutoff: cutoff });
      if (error) throw new Error(`reservar_confirmacao_nfe: ${error.message}`);
      const r = objeto(data);
      if (r?.ok === false && (r.motivo === "obsoleto" || r.motivo === "lock")) return { ok: false, motivo: r.motivo };
      const inteiro = (v: unknown): v is number => typeof v === "number" && Number.isSafeInteger(v) && v >= 1;
      const texto = (v: unknown): v is string | null => v === null || typeof v === "string";
      if (r?.ok !== true || !inteiro(r.epoca) || !inteiro(r.tentativa) || !inteiro(r.omie_id_receb) || !texto(r.chave_acesso) || !texto(r.armazem)) {
        throw new Error("reservar_confirmacao_nfe: resposta fora do contrato");
      }
      return { ok: true, epoca: r.epoca, tentativa: r.tentativa, nIdReceb: r.omie_id_receb, chaveAcesso: r.chave_acesso, armazem: r.armazem };
    },
    async resolver(posse, tentativa, leitura) {
      const { data, error } = await supabase.rpc("resolver_confirmacao_nfe", {
        ...alvo, p_lock_ts: posse.lockTs, p_epoca: posse.epoca, p_execucao_id: execucaoId, p_tentativa: tentativa,
        p_leitura: leitura, p_executado_por: null, p_versao: VERSAO,
      });
      if (error) throw new Error(`resolver_confirmacao_nfe: ${error.message}`);
      return lerResultadoJuiz(data);
    },
    async fechar(desfecho, erro) {
      const { data, error } = await supabase.rpc("fechar_despacho_confirmacao_nfe", { ...alvo, p_desfecho: desfecho, p_erro: erro });
      if (error) throw new Error(`fechar_despacho_confirmacao_nfe: ${error.message}`);
      return data === true;
    },
    async liberar(posse) {
      const { data, error } = await supabase.rpc("liberar_efetivacao_nfe", { p_nfe_id: pedido.nfeId, p_lock_ts: posse.lockTs, p_epoca: posse.epoca });
      if (error) throw new Error(`liberar_efetivacao_nfe: ${error.message}`);
      if (data !== true) console.warn("[omie-nfe-recebimento] cron: o lock já não era desta execução ao liberar");
    },
  };
}
