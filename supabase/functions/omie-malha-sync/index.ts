// omie-malha-sync — espelha a ESTRUTURA de produtos (malha) do Omie Colacor para pcp_malha_staging.
// Ações: {action:"probe"} → shape da página 1 (não escreve nada); {action:"sync"} → pagina até vazio + upsert.
// Spec: docs/superpowers/specs/2026-07-03-pcp-colacor-blueprint-design.md (§3 Camada 0 item 2)
import { createClient } from "npm:@supabase/supabase-js@2";
import { authorizeCronOrStaff } from "../_shared/auth.ts";
import { recusarHumanoNaoMaster } from "../_shared/gate-master.ts";
import { avaliarPagina, proximoTotalPaginas } from "../_shared/omie-paginacao.ts";
import { chamarOmie, classificarResposta } from "../_shared/omie-cliente.ts";
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from "./versao.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-cron-secret",
};

const OMIE_API_URL = "https://app.omie.com.br/api/v1";
const REG_POR_PAGINA = 50;
const MAX_PAGINAS = 400; // guarda dura: 400×50 = 20k estruturas >> ~1.9k produtos fabricados

// O Omie sinaliza ERRO de negócio E fim-de-paginação pelo MESMO canal: HTTP 200 + `faultstring`
// (nunca por status HTTP). Checar só `resp.ok` deixaria uma faultstring do meio virar "página vazia"
// → sync para cedo e marca "ok" com malha TRUNCADA (o pior modo de falha da F1A).
// FIM_PAGINACAO = faultstrings que significam "acabou" (não é erro) → para o loop.
// TRANSITORIO = flakiness do servidor Omie/rede → re-tenta com backoff (idem omie-analytics-sync).
// Fail-safe: faultstring NÃO reconhecida como fim nem transitório → THROW (run vira "erro" VISÍVEL,
// nunca "ok" silencioso). ListarEstruturas é não-confirmado — CONFIRMAR/AJUSTAR estes marcadores no probe.
const FIM_PAGINACAO = ["não existem registros", "nao existem registros", "nenhum registro",
  "não foram encontrados", "nao foram encontrados", "consulta não retornou", "consulta nao retornou",
  "página informada", "pagina informada"];
const TRANSITORIO = ["broken response", "soap-error", "timeout", "timed out", "network",
  "connection", "fetch failed", "500", "502", "503", "504", "429", "too many", "rate limit"];

function omieCreds() {
  const key = Deno.env.get("OMIE_COLACOR_APP_KEY");
  const secret = Deno.env.get("OMIE_COLACOR_APP_SECRET");
  if (!key || !secret) throw new Error("OMIE_COLACOR_APP_KEY/SECRET ausentes no ambiente");
  return { key, secret };
}

// Retorna o objeto da malha, OU null quando o Omie sinaliza FIM de paginação (não é erro).
// Transporte, teto de relógio e retentativa: núcleo compartilhado (_shared/omie-cliente.ts, M-48).
// Os marcadores DESTA edge decidem a classe: FIM nunca é repetido; TRANSITORIO e corpo ilegível
// (resposta cortada) repetem; o resto é definitivo e lança (run "erro" VISÍVEL, nunca "ok").
async function chamadaOmie(call: string, params: Record<string, unknown>): Promise<Record<string, unknown> | null> {
  const creds = omieCreds();
  const res = await chamarOmie(
    { url: `${OMIE_API_URL}/geral/malha/`, metodo: call, param: params, credenciais: { appKey: creds.key, appSecret: creds.secret } },
    {
      conta: "colacor",
      maxTentativas: 4,
      atrasoMs: (tentativa) => 800 * Math.pow(2, tentativa - 1),
      classificar: (r) => {
        const f = (r.faultstring ?? "").toLowerCase();
        if (f && FIM_PAGINACAO.some((m) => f.includes(m))) return "final";
        if (f && TRANSITORIO.some((t) => f.includes(t))) return "transitorio";
        return classificarResposta(r);
      },
    },
  );
  const fault = res.faultstring ?? "";
  if (fault) {
    const f = fault.toLowerCase();
    if (FIM_PAGINACAO.some((m) => f.includes(m))) return null; // fim normal — NÃO é erro
    throw new Error(`Omie ${call}: ${fault}`);                 // erro de negócio
  }
  if (!res.ok) throw new Error(`Omie ${call} HTTP ${res.status}: ${res.texto.slice(0, 300)}`);
  if (res.corpo === null) throw new Error(`Omie ${call}: resposta não-JSON após retentativas`);
  return res.corpo;
}

// Total DECLARADO da resposta, quando presente (nome varia por versão da API, como extractLista).
// Alimenta o piso monotônico do guard de página-vazia-antes-do-fim; ausente ⇒ undefined (o piso
// fica em 1 e página vazia segue valendo como fim, o desenho histórico deste edge).
function extractTotalPaginas(resp: Record<string, unknown>): number | undefined {
  for (const k of ["nTotPaginas", "total_de_paginas", "nTotalPaginas"]) {
    const v = resp[k];
    // Aceita número OU string numérica (o helper canônico faz Number(nTot) — paridade).
    const n = typeof v === "number" ? v : (typeof v === "string" && v.trim() !== "" ? Number(v) : NaN);
    if (Number.isFinite(n)) return n;
  }
  return undefined;
}

// A lista de estruturas pode vir sob nomes diferentes conforme a versão da API — candidatos conhecidos.
// O probe existe para TRAVAR qual é o real antes do sync completo.
function extractLista(resp: Record<string, unknown>): unknown[] | null {
  for (const k of ["listaEstruturas", "estruturas", "malhaCadastro", "cadastros", "estruturasEncontradas"]) {
    const v = resp[k];
    if (Array.isArray(v)) return v;
  }
  // fallback: primeiro valor array do objeto
  for (const v of Object.values(resp)) if (Array.isArray(v)) return v as unknown[];
  return null;
}

// Código do produto-pai: cadeia de candidatos; NaN ⇒ shape_err (nunca inventar id).
function extractPaiCodigo(item: unknown): number {
  const it = item as Record<string, unknown> | null;
  const ident = (it?.ident ?? {}) as Record<string, unknown>;
  const cand = ident.idProduto ?? ident.intCodigo ?? ident.nCodProduto ?? it?.idProduto ?? it?.codigo_produto;
  const n = Number(cand);
  return Number.isFinite(n) && n > 0 ? n : NaN;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders });
  // AuthResult da casa (_shared/auth.ts): no erro já traz uma Response 401 pronta (com CORS) — reusar.
  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;
  // Humano só master (P2 da revisão dos lotes 8 a 11, 25/12/2026): nenhuma tela chama; o cron segue passando.
  const recusaMaster = await recusarHumanoNaoMaster(req, auth, "sincronizar a malha de produção");
  if (recusaMaster) return recusaMaster;

  // ⚠️ SONDA DE VERSÃO ({"probe":true}) — ANTES do createClient, para seguir sendo o único caminho
  // sem custo. O `authorizeCronOrStaff` acima aceita o `x-cron-secret` do SQL Editor ⇒ sem gate
  // próprio. Daqui pra frente a edge reescreve `pcp_malha_staging`, a lista técnica de onde sai a
  // necessidade de compra. Corpo lido UMA vez e reaproveitado abaixo (req.json() não se consome
  // duas). Ver versao.ts / _shared/sonda-versao.ts.
  //
  // ⚠️ Colisão de nomes que NÃO é a mesma coisa: o `action: "probe"` desta edge (default logo
  // abaixo) inspeciona a FORMA do payload do Omie; a sonda de versão decide pelo campo `probe` do
  // corpo e responde qual BUNDLE está no ar. Um não substitui o outro.
  const corpoBruto = await req.json().catch(() => ({} as Record<string, unknown>));
  const decisaoSonda = classificarSonda(corpoBruto);
  if (decisaoSonda.tipo === "sonda") {
    return new Response(JSON.stringify(respostaSonda(VERSAO)), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  if (decisaoSonda.tipo === "ambiguo") {
    return new Response(
      JSON.stringify({ versao: VERSAO, error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }),
      { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } },
    );
  }

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );
  // Já parseado acima (para a sonda). Normaliza não-objeto para {} — preserva o comportamento
  // antigo do `.catch(() => ({}))` sem deixar um corpo `null`/array quebrar os acessos abaixo.
  const body = (typeof corpoBruto === "object" && corpoBruto !== null && !Array.isArray(corpoBruto)
    ? corpoBruto
    : {}) as Record<string, unknown>;
  const action = (body.action as string) ?? "probe";

  let runId: number | null = null;
  try {
    if (action === "probe") {
      const resp = await chamadaOmie("ListarEstruturas", { nPagina: 1, nRegPorPagina: 2 });
      if (resp === null) {
        return new Response(JSON.stringify({ aviso: "Omie sinalizou fim/vazio já na página 1 (catálogo sem estruturas?)" },
          null, 2), { headers: { ...corsHeaders, "Content-Type": "application/json" } });
      }
      const lista = extractLista(resp);
      const first = (lista?.[0] ?? null) as Record<string, unknown> | null;
      return new Response(JSON.stringify({
        topKeys: Object.keys(resp),
        listaDetectada: lista ? lista.length : null,
        itemKeys: first ? Object.keys(first) : null,
        identKeys: first?.ident ? Object.keys(first.ident as Record<string, unknown>) : null,
        sampleItem: first, // página de 2 itens: pequeno o bastante p/ inspeção
      }, null, 2), { headers: { ...corsHeaders, "Content-Type": "application/json" } });
    }

    if (action !== "sync") throw new Error(`action desconhecida: ${String(action)}`);
    // desde_pagina (painel Gemini): retomar um sync que estourou o tempo do edge
    // (estimativa real ~40 páginas ≈ 30-40s; o resume é o seguro, não o caminho normal).
    const desdePagina = Number(body.desde_pagina) || 1;

    const { data: run, error: runErr } = await supabase
      .from("pcp_run_logs")
      .insert({ funcao: "omie-malha-sync", status: "rodando" })
      .select("id").single();
    if (runErr) throw new Error(`pcp_run_logs insert: ${runErr.message}`);
    runId = run.id; // eleva p/ o catch fechar o run se algo lançar (não deixar 'rodando' órfão)

    let paginas = 0, registros = 0, shapeErr = 0;
    let sampleErr: unknown = null;
    const syncedAt = new Date().toISOString();

    let fimVisto = false;
    // Piso monotônico do total declarado (quando a resposta o traz). LIMITAÇÃO CONHECIDA do
    // resume (desde_pagina>1): o piso da run abortada não é persistido — se o total só veio
    // nas páginas já puladas, o guard de anomalia recomeça sem ele (o de página-curta idem).
    // Resume é o seguro raro, não o caminho normal; o próximo sync completo re-protege.
    let totalDeclarado = 1;
    for (let pagina = desdePagina; pagina <= MAX_PAGINAS; pagina++) {
      const resp = await chamadaOmie("ListarEstruturas", { nPagina: pagina, nRegPorPagina: REG_POR_PAGINA });
      if (resp === null) { fimVisto = true; break; } // Omie sinalizou FIM via faultstring (não é erro)
      totalDeclarado = proximoTotalPaginas(totalDeclarado, extractTotalPaginas(resp), MAX_PAGINAS);
      const lista = extractLista(resp);
      // Malformada ≠ fim: 200 sem NENHUMA lista reconhecível era colapsado com "página vazia"
      // e fechava o run "ok" com malha TRUNCADA (o pior modo de falha da F1A).
      if (lista === null) {
        throw new Error(`ListarEstruturas p.${pagina}: resposta sem lista reconhecível (shape inesperado) — malformada ≠ fim`);
      }
      const veredicto = avaliarPagina(lista.length, pagina, totalDeclarado);
      if (veredicto === "anomalia") {
        throw new Error(`página ${pagina}/${totalDeclarado} do ListarEstruturas veio vazia antes do fim declarado — abortando (retrato parcial)`);
      }
      if (veredicto === "fim") { fimVisto = true; break; }
      paginas++;

      // dedupe DENTRO da página: upsert com PK repetida no MESMO statement quebra
      // ("cannot affect row a second time"); entre páginas o upsert resolve.
      const byCod = new Map<number, Record<string, unknown>>();
      for (const item of lista) {
        const cod = extractPaiCodigo(item);
        if (Number.isNaN(cod)) { shapeErr++; sampleErr ??= item; continue; }
        byCod.set(cod, { omie_codigo_produto: cod, payload: item, sync_run_id: runId, synced_at: syncedAt });
      }
      const rows = [...byCod.values()];
      if (rows.length > 0) {
        const { error } = await supabase.from("pcp_malha_staging")
          .upsert(rows, { onConflict: "omie_codigo_produto" });
        if (error) throw new Error(`upsert staging p.${pagina}: ${error.message}`);
        registros += rows.length;
      }
      if (lista.length < REG_POR_PAGINA) {
        // Página curta SÓ é fim quando não há piso declarado à frente (achado Codex do
        // challenge deste PR: curta em 39/40 fecharia 1.925/2.000 como "ok" e a limpeza de
        // órfãos, dentro dos 90% de plausibilidade, apagaria os registros das páginas perdidas).
        if (pagina < totalDeclarado) {
          throw new Error(`página ${pagina}/${totalDeclarado} do ListarEstruturas veio CURTA (${lista.length}/${REG_POR_PAGINA}) antes do fim declarado — abortando (retrato parcial)`);
        }
        fimVisto = true;
        break;
      }
    }
    // Teto esgotado sem ver o fim ≠ fim da fonte (money-path §8): fechar "ok" parcial aqui
    // deixaria a malha truncada passar por completa (e habilitaria a limpeza de órfãos em cima
    // de um retrato parcial). Retomável via body.desde_pagina.
    if (!fimVisto) {
      throw new Error(`ListarEstruturas esgotou ${MAX_PAGINAS} páginas sem ver o fim — abort anti-truncamento`);
    }

    // Limpeza de órfãos (painel Codex P1: estrutura removida no Omie ficaria eterna no staging)
    // com guarda de plausibilidade (painel Gemini: página vazia prematura = truncamento silencioso —
    // NUNCA limpar se este run veio anormalmente menor que o último ok).
    // LIMITAÇÃO CONHECIDA (painel, Important #3): a limpeza de órfãos só roda no caminho normal
    // (desde_pagina === 1). Um sync que precisou de RESUME (raro: ~40 páginas cabem em 1 execução)
    // não limpa — estruturas removidas no Omie sobrevivem até o próximo sync completo sem resume.
    // Não corrompe (só deixa órfão a mais); a reconciliação da Fase 2 (cron + frescor) fecha isso.
    let limpos = 0, limpezaPulada = false;
    if (shapeErr === 0 && desdePagina === 1) {
      const { data: ultimoOk } = await supabase.from("pcp_run_logs")
        .select("registros").eq("funcao", "omie-malha-sync").eq("status", "ok")
        .not("registros", "is", null).order("id", { ascending: false }).limit(1).maybeSingle();
      const plausivel = !ultimoOk?.registros || registros >= 0.9 * ultimoOk.registros;
      if (plausivel) {
        // sync_run_id é NOT NULL (M1) → .neq apaga TODOS os outros runs sem furo NULL-blind.
        const { count, error: delErr } = await supabase.from("pcp_malha_staging")
          .delete({ count: "exact" }).neq("sync_run_id", runId);
        if (delErr) throw new Error(`limpeza de órfãos: ${delErr.message}`);
        limpos = count ?? 0;
      } else {
        limpezaPulada = true; // run muito menor que o histórico: manter órfãos e ACUSAR
      }
    }

    const status = shapeErr > 0 ? "erro" : "ok";
    await supabase.from("pcp_run_logs").update({
      finished_at: new Date().toISOString(), status, paginas, registros,
      // itens_vistos ≠ registros quando há shape_err: separa "volume gravado" de "volume processado"
      detalhe: { shape_err: shapeErr, sample_err: sampleErr, itens_vistos: registros + shapeErr,
        orfaos_limpos: limpos, limpeza_pulada: limpezaPulada },
    }).eq("id", runId);

    return new Response(JSON.stringify({
      ok: status === "ok", paginas, registros, shape_err: shapeErr,
      orfaos_limpos: limpos, limpeza_pulada: limpezaPulada,
    }), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    // fecha o run como 'erro' (best-effort) — sem isso ele fica 'rodando' órfão e o Sentinela lê "motor travado"
    if (runId !== null) {
      await supabase.from("pcp_run_logs")
        .update({ finished_at: new Date().toISOString(), status: "erro", detalhe: { erro: msg } })
        .eq("id", runId).then(() => {}, () => {});
    }
    return new Response(JSON.stringify({ error: msg }), {
      status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
