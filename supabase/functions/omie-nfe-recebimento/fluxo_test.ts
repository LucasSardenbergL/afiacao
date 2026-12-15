// Testa o FLUXO REAL da efetivação (fluxo.ts + regras.ts) no runtime real (Deno), com um Omie
// SIMULADO com estado (consulta devolve o que as escritas fizeram), banco e relógio falsos.
// Roda com: bun run test:edges  (ou: deno test --no-remote --allow-read=supabase/functions supabase/functions/omie-nfe-recebimento/)
//
// Cada teste casa a MARCA do ramo (`modo`, trecho do `erro`, chamadas ao Omie, linhas do ledger) —
// nunca só "falhou". Os casos vêm do PR 1.4 (efetivação única) e da tabela de falsificação do Codex
// challenge do desenho (2026-12-15). O caso norteador é a NF Sayerlack: 54 L = 3 baldes (UN).
import { efetivarNfe, type DepsEfetivacao, type LinhaLedger, type NfeRow, type RegistroLedger } from "./fluxo.ts";
import { ARMAZENS_COM_ESCRITA, asNum, credenciaisDoArmazem, escritaHabilitada, type ItemApp, maxTentativasDoMetodo } from "./regras.ts";
import { statusHttpEfetivacao } from "./resposta.ts";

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
type Desfecho = { tipo: "ok" } | { tipo: "fault"; msg: string } | { tipo: "indeterminada" };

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
} = {}) {
  const omie: OmieSim = {
    cRecebido: "N", cCancelada: "N", cEtapa: "10", nIdReceb: 777, chave: CHAVE,
    itens: (over.omieItens ?? [{}]).map((o, i) => ({ seq: i + 1, prod: 501 + i, qNfe: 54, qRec: 3, uNfe: "L", uEst: "UN", ign: "N", mov: "N", local: 12, ...o })),
    ...over.omie,
  };
  const nfe: NfeRow & { efetivacao_lock_at: string | null; efetivacao_erro: string | null } = {
    id: "nfe-1", numero_nfe: "000955811", status: "conferido", omie_id_receb: 777, chave_acesso: CHAVE,
    efetivacao_tentativas: 0, alterar_recebimento_ok: false, alterar_etapa_ok: false, concluir_recebimento_ok: false,
    armazem: "OB", efetivacao_lock_at: null, efetivacao_erro: null, ...over.nfe,
  };
  const itens: ItemApp[] = (over.itens ?? [{}]).map((a, i) => ({
    id: `it-${i + 1}`, sequencia: i + 1, produto_omie_id: 501 + i, quantidade_nfe: 54, quantidade_conferida: 3,
    quantidade_esperada: 3, status_item: "conferido", unidade_estoque: "UN", unidade_nfe: "L", conversao_status: "conhecida", ...a,
  }));
  const ledger: (LinhaLedger & { ordem: number })[] = [];
  const historicoInicial: RegistroLedger[] = over.ledger ?? [];
  const chamadas: { metodo: string; param: Record<string, unknown> }[] = [];
  const roteiro: Record<string, Desfecho[]> = {};
  const consultaFault: string[] = [];
  const produtoFault: string[] = [];
  const ganchos: Record<string, () => void> = {};
  const falhas = { atualizar: (_p: Record<string, unknown>) => false, registrar: (_l: LinhaLedger) => false, lockPerdido: false };
  let relogio = Date.parse("2026-12-15T12:00:00Z");
  let ordem = 0;

  const corpoConsulta = () => ({
    cabec: { nIdReceb: omie.nIdReceb, cEtapa: omie.cEtapa, ...(omie.chave ? { cChaveNfe: omie.chave } : {}) },
    infoCadastro: { cRecebido: omie.cRecebido, cCancelada: omie.cCancelada },
    itensRecebimento: omie.itens.map((o) => ({
      itensCabec: { nSequencia: o.seq, nIdProduto: o.prod, nQtdeNFe: o.qNfe, cUnidadeNfe: o.uNfe, cIgnorarItem: o.ign },
      itensAjustes: { nQtdeRecebida: o.qRec, cUnidade: o.uEst, cNaoGerarMovEstoque: o.mov, ...(o.local != null ? { codigo_local_estoque: o.local } : {}) },
    })),
  });

  const deps: DepsEfetivacao = {
    ...(over.escrita === "producao" ? {} : { armazensComEscrita: over.escrita ?? ["OB"] }),
    omieProduto: (param) => {
      const id = param.codigo_produto as number;
      chamadas.push({ metodo: "ConsultarProduto", param });
      const f = produtoFault.shift();
      if (f) return Promise.resolve({ error: false, data: { faultstring: f } });
      const cad = over.cadastro ?? {};
      const flagLote = id in cad ? cad[id] : "N";
      return Promise.resolve({ error: false, data: { codigo_produto: id, ...(flagLote != null ? { produto_lote: flagLote } : {}) } });
    },
    agora: () => new Date(relogio),
    dormir: (ms) => { relogio += ms; return Promise.resolve(); },
    credenciais: (a) => credenciaisDoArmazem(a, (n) => ({ OMIE_OBEN_APP_KEY: "k", OMIE_OBEN_APP_SECRET: "s", OMIE_COLACOR_SC_APP_KEY: "k2", OMIE_COLACOR_SC_APP_SECRET: "s2" } as Record<string, string>)[n]),
    omie: (metodo, param) => {
      chamadas.push({ metodo, param });
      ganchos[`antes:${metodo}`]?.();
      if (metodo === "ConsultarRecebimento") {
        const f = consultaFault.shift();
        if (f) return Promise.resolve({ error: false, data: { faultstring: f } });
        return Promise.resolve({ error: false, data: corpoConsulta() });
      }
      const d = roteiro[metodo]?.shift() ?? { tipo: "ok" };
      if (d.tipo === "indeterminada") {
        if (metodo === "ConcluirRecebimento") omie.cRecebido = "S"; // gravou, mas a resposta se perdeu
        return Promise.resolve({ error: true, indeterminada: true, data: { message: `${metodo}: desfecho desconhecido` } });
      }
      if (d.tipo === "fault") return Promise.resolve({ error: false, data: { faultstring: d.msg } });
      if (metodo === "AlterarRecebimento") {
        for (const e of (param.itensRecebimentoEditar as { itensIde: { nSequencia: number }; itensAjustes: { nQtdeRecebida: number } }[])) {
          const o = omie.itens.find((x) => x.seq === e.itensIde.nSequencia);
          if (o) o.qRec = e.itensAjustes.nQtdeRecebida;
        }
      }
      if (metodo === "AlterarEtapaRecebimento") omie.cEtapa = String(param.cEtapa);
      if (metodo === "ConcluirRecebimento") { omie.cRecebido = "S"; omie.cEtapa = "80"; }
      return Promise.resolve({ error: false, data: { codigo_status: "0" } });
    },
    repo: {
      reservarLock: (lockTs) => {
        if (nfe.efetivacao_lock_at) return Promise.resolve(false);
        nfe.efetivacao_lock_at = lockTs;
        return Promise.resolve(true);
      },
      liberarLock: (lockTs) => { if (nfe.efetivacao_lock_at === lockTs) nfe.efetivacao_lock_at = null; return Promise.resolve(); },
      registrarIntencao: (lockTs, l) => {
        // Espelho da RPC: posse + intenção juntas; 2ª intenção de Concluir na vida da NF = índice único.
        if (falhas.lockPerdido || nfe.efetivacao_lock_at !== lockTs) return Promise.resolve(false);
        if (falhas.registrar(l)) return Promise.reject(new Error("insert recusado"));
        const jaConcluir = [...historicoInicial, ...ledger].some((x) => x.operacao === "concluir_recebimento" && x.fase === "intencao");
        if (l.operacao === "concluir_recebimento" && jaConcluir) return Promise.reject(new Error("duplicate key value violates unique constraint \"uq_nfe_concluir_intencao\""));
        ledger.push({ ...l, ordem: ordem++ });
        return Promise.resolve(true);
      },
      lerNfe: () => Promise.resolve({ ...nfe }),
      lerItens: () => Promise.resolve(itens.map((i) => ({ ...i }))),
      atualizarNfe: (lockTs, patch, statusEsperado) => {
        if (falhas.atualizar(patch)) return Promise.reject(new Error("nfe_recebimentos.update alterou 0 linhas (lock perdido?)"));
        if (statusEsperado !== undefined && nfe.status !== statusEsperado) return Promise.reject(new Error("nfe_recebimentos.update alterou 0 linhas (status mudou)"));
        if (nfe.efetivacao_lock_at !== lockTs) return Promise.reject(new Error("lock perdido"));
        Object.assign(nfe, patch);
        return Promise.resolve();
      },
      registrar: (l) => {
        if (falhas.registrar(l)) return Promise.reject(new Error("insert recusado"));
        ledger.push({ ...l, ordem: ordem++ });
        return Promise.resolve();
      },
      historicoEscrita: () => {
        const novos = ledger.filter((l) => ["alterar_recebimento", "alterar_etapa", "concluir_recebimento"].includes(l.operacao))
          .map((l) => ({ operacao: l.operacao, fase: l.fase, sucesso: l.sucesso, detalhe: l.detalhe ?? null }));
        return Promise.resolve([...novos.reverse(), ...historicoInicial]);
      },
    },
  };
  const rodar = (corpo: Record<string, unknown> = { acao: "efetivar" }) => efetivarNfe(corpo, nfe.id, deps);
  const escritas = () => chamadas.filter((c) => ESCRITAS.includes(c.metodo)).map((c) => c.metodo);
  return { omie, nfe, itens, ledger, chamadas, roteiro, consultaFault, produtoFault, ganchos, falhas, rodar, escritas, relogio: () => relogio };
}

Deno.test("caso norteador 1.1: 54 L = 3 UN conferidos → envia 3 (não 54), intenção antes de cada escrita, efetivado", async () => {
  const c = cenario();
  const r = await c.rodar();
  igual(r.body.modo, "efetivado", "modo");
  igual(r.http, 200, "http");
  igual(c.escritas(), ESCRITAS, "a tríade, na ordem");
  const alterar = c.chamadas.find((x) => x.metodo === "AlterarRecebimento")!;
  igual(alterar.param.itensRecebimentoEditar, [{ itensIde: { nSequencia: 1, cAcao: "EDITAR" }, itensAjustes: { nQtdeRecebida: 3 } }], "payload");
  for (const op of ["alterar_recebimento", "alterar_etapa", "concluir_recebimento"]) {
    const i = c.ledger.find((l) => l.operacao === op && l.fase === "intencao");
    const res = c.ledger.find((l) => l.operacao === op && l.fase === "resultado");
    if (!i || !res || i.ordem > res.ordem) throw new Error(`intenção de ${op} não veio antes do resultado`);
    igual(i.sucesso, null, `intenção de ${op} sem desfecho`);
  }
  igual((c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "intencao")!.detalhe as Record<string, unknown>).itens,
    [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }],
    "intenção com o payload inteiro (com a premissa da conversão e o local — Codex P1-F/P0.3)");
  igual(c.nfe.status, "efetivado", "status gravado");
  igual(c.nfe.efetivacao_lock_at, null, "lock liberado");
  // a reconsulta idêntica à 1ª só sai depois da trégua de ~60s do Omie
  const consultas = c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento");
  igual(consultas.length, 3, "consulta + revalidação + reconsulta");
  igual(Object.keys(consultas[1].param), ["nIdReceb"], "revalidação com parâmetros diferentes da 1ª");
});

Deno.test("1.1 conhecida, esperada 3, Omie agora pré-preenche 54 → recusa pela quantidade viva, zero escritas, status intacto", async () => {
  const c = cenario({ omieItens: [{ qRec: 54 }] });
  const r = await c.rodar();
  igual(r.body.modo, "recusado", "modo");
  contem(r.body.erro, "o Omie espera 54 UN, o app 3", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "recusa pré-escrita não muda o status");
  contem(c.nfe.efetivacao_erro, "cruzar_itens", "motivo gravado");
});

Deno.test("unidades SEPARADAS: itensCabec diz UN mas a unidade de estoque do Omie é L → recusa (o colapso `cUnidadeNfe ?? cUnidade` aprovaria)", async () => {
  // NF em L (= a importada) e estoque em KG: o colapso leria L como estoque e a mensagem diria "Omie L".
  const c = cenario({ omieItens: [{ qNfe: 54, qRec: 3, uNfe: "L", uEst: "KG" }] });
  const r = await c.rodar();
  contem(r.body.erro, "unidade de estoque mudou (app UN ≠ Omie KG)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("item legado (sem decisão do 1.1) → só reconcilia: recusa antes de escrever", async () => {
  const c = cenario({ itens: [{ conversao_status: null, quantidade_esperada: 54, quantidade_conferida: 54 }], omieItens: [{ qRec: 54, uEst: "UN", uNfe: "UN" }] });
  const r = await c.rodar();
  contem(r.body.erro, "antes da conversão versionada (1.1)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("contado a mais (4 conferidas, esperada 3) → recusa como divergência", async () => {
  const c = cenario({ itens: [{ quantidade_conferida: 4 }] });
  const r = await c.rodar();
  contem(r.body.erro, "conferido 4 ≠ esperado 3 — trate como divergência", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("conversão desconhecida/divergente no item → recusa, nunca fator 1", async () => {
  for (const st of ["desconhecida", "divergente", "fracionada", "nao_movimenta"]) {
    const c = cenario({ itens: [{ conversao_status: st, quantidade_esperada: null }] });
    const r = await c.rodar();
    contem(r.body.erro, `conversão "${st}"`, `marca do ramo (${st})`);
    igual(c.escritas(), [], `zero escritas (${st})`);
  }
});

Deno.test("item a mais ativo no Omie → recusa pelo conjunto", async () => {
  const c = cenario({ omieItens: [{}, { seq: 2, prod: 999 }] });
  const r = await c.rodar();
  contem(r.body.erro, "itens divergem (app 1 ≠ Omie 1,2)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("chave ausente na resposta do Omie → recusa de identidade, zero escritas", async () => {
  const c = cenario({ omie: { chave: null } });
  const r = await c.rodar();
  contem(r.body.erro, "consulta do Omie sem chave de acesso", "marca do ramo");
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
  contem(r.body.erro, "estado da NF no Omie desconhecido", "marca do ramo");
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
  igual(r2.body.modo, "efetivado", "2ª: efetivado");
  igual(c.escritas(), ["AlterarEtapaRecebimento", "ConcluirRecebimento"], "2ª: sem repetir o Alterar");
});

Deno.test("retomada com operação DIFERENTE da intenção persistida → recusa, zero escritas", async () => {
  const c = cenario({
    nfe: { status: "efetivacao_parcial", alterar_recebimento_ok: true },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 2, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }] } }],
  });
  const r = await c.rodar();
  contem(r.body.erro, "não é a mesma que o app pediu antes", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("Concluir indeterminada → parcial; a próxima execução com o Omie ainda N/N NÃO reenvia o Concluir", async () => {
  const c = cenario();
  c.roteiro.ConcluirRecebimento = [{ tipo: "indeterminada" }];
  const r1 = await c.rodar();
  igual(r1.body.modo, "efetivacao_parcial", "1ª: parcial (efeito possível)");
  c.omie.cRecebido = "N"; c.omie.cEtapa = "40"; // lag de propagação: o Omie ainda mostra aberta
  c.chamadas.length = 0;
  const r2 = await c.rodar();
  igual(r2.body.modo, "efetivacao_parcial", "2ª: parcial");
  contem(r2.body.erro, "conclusão anterior sem desfecho — não reenviada", "marca do ramo");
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
  contem(r.body.erro, "conclusão anterior sem desfecho", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("Alterar indeterminada → efetivacao_parcial (efeito possível), nunca falha_efetivacao", async () => {
  const c = cenario();
  c.roteiro.AlterarRecebimento = [{ tipo: "indeterminada" }];
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  igual(c.escritas(), ["AlterarRecebimento"], "parou no Alterar");
});

Deno.test("Alterar recusado pelo Omie sem efeito → falha_efetivacao", async () => {
  const c = cenario();
  c.roteiro.AlterarRecebimento = [{ tipo: "fault", msg: "Produto inválido" }];
  const r = await c.rodar();
  igual(r.body.modo, "falha_efetivacao", "modo");
});

Deno.test("movimento de estoque muda para S antes da conclusão → revalidação barra o Concluir", async () => {
  const c = cenario();
  c.ganchos["antes:ConsultarRecebimento"] = () => {
    if (c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length === 2) c.omie.itens[0].mov = "S";
  };
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  contem(r.body.erro, "movimento de estoque = S", "marca do ramo");
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "sem Concluir");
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

Deno.test("intenção não grava → a escrita não sai", async () => {
  const c = cenario();
  c.falhas.registrar = (l) => l.fase === "intencao";
  const r = await c.rodar();
  igual(r.body.modo, "falha_efetivacao", "modo");
  contem(r.body.erro, "intenção não gravada — nada enviado", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("lock perdido antes de escrever → lock_perdido, zero escritas", async () => {
  const c = cenario();
  c.falhas.lockPerdido = true;
  const r = await c.rodar();
  igual(r.body.modo, "lock_perdido", "modo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("REDUNDANT na reconsulta → uma só, fica parcial com 'confirmação pendente'", async () => {
  const c = cenario();
  c.ganchos["antes:ConcluirRecebimento"] = () => c.consultaFault.push("Consumo redundante detectado (REDUNDANT)");
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "modo");
  contem(JSON.stringify(r.body.divergencias), "confirmação pendente", "marca do ramo");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarRecebimento").length, 3, "sem rajada de reconsultas");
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

Deno.test("1.5 produção: ARMAZENS_COM_ESCRITA é VAZIA — nenhum armazém escreve no Omie", () => {
  igual([...ARMAZENS_COM_ESCRITA], [], "lista de produção");
  igual(escritaHabilitada("OB"), false, "OB desligado");
  igual(escritaHabilitada("CC"), false, "CC desligado");
});

Deno.test("1.5 escrita desligada: efetivar responde escrita_desligada — zero escritas, zero cadastro, status intacto", async () => {
  const c = cenario({ escrita: [] });
  const r = await c.rodar();
  igual(r.body.modo, "escrita_desligada", "marca do ramo");
  contem(r.body.erro, "ainda desligada para o armazém OB", "motivo");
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
  const r = await c.rodar();
  igual(r.body.modo, "efetivado", "passa");
  igual(c.chamadas.filter((x) => x.metodo === "ConsultarProduto").map((x) => x.param), [{ codigo_produto: 501 }], "um ConsultarProduto por produto distinto");
  const det = c.ledger.find((l) => l.operacao === "alterar_recebimento" && l.fase === "intencao")!.detalhe as Record<string, unknown>;
  igual((det.politica_lote as Record<string, unknown>).produtos, { "501": "N" }, "evidência na intenção");
});

Deno.test("1.5 gate ramo S (cache N × Omie S): produto controla lote no Omie → recusa, zero escritas", async () => {
  const c = cenario({ cadastro: { 501: "S" } });
  const r = await c.rodar();
  igual(r.body.modo, "recusado", "modo");
  contem(r.body.erro, "controla lote no Omie", "marca do ramo S");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "status intacto (sem intenção anterior)");
  contem(c.nfe.efetivacao_erro, "politica_lote", "motivo gravado");
});

Deno.test("1.5 gate: produto_lote ausente no cadastro → recusa (ausente ≠ N)", async () => {
  const c = cenario({ cadastro: { 501: null } });
  const r = await c.rodar();
  contem(r.body.erro, "controle de lote não informado pelo Omie (ausente)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 gate: produtos distintos — o 2º com S barra a NF inteira; consulta deduplicada", async () => {
  const c = cenario({
    itens: [{}, {}, { produto_omie_id: 501 }],
    omieItens: [{}, {}, { prod: 501 }],
    cadastro: { 502: "S" },
  });
  const r = await c.rodar();
  contem(r.body.erro, "produto 502 controla lote", "marca do ramo");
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
  c.ganchos["antes:AlterarEtapaRecebimento"] = () => { c.omie.itens[0].local = 99; };
  const r = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "Concluir não sai");
  contem(r.body.erro, "local de estoque 99 ≠ 12", "marca do ramo");
  igual(c.nfe.status, "efetivacao_parcial", "parcial");
});

Deno.test("1.5 unidade da NF muda antes do Concluir → a premissa da conversão cai, Concluir não sai (Codex P1-F)", async () => {
  const c = cenario();
  c.ganchos["antes:AlterarEtapaRecebimento"] = () => { c.omie.itens[0].uNfe = "GL"; };
  const r = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "Concluir não sai");
  contem(r.body.erro, "unidade da NF GL ≠ L", "marca do ramo");
});

Deno.test("1.5 quantidade da NF muda antes do Concluir → Concluir não sai (Codex P1-F)", async () => {
  const c = cenario();
  c.ganchos["antes:AlterarEtapaRecebimento"] = () => { c.omie.itens[0].qNfe = 36; };
  const r = await c.rodar();
  igual(c.escritas(), ["AlterarRecebimento", "AlterarEtapaRecebimento"], "Concluir não sai");
  contem(r.body.erro, "qtd da NF 36 ≠ 54", "marca do ramo");
});

Deno.test("1.5 Omie sem local de estoque → recusa antes de escrever", async () => {
  const c = cenario({ omieItens: [{ local: null }] });
  const r = await c.rodar();
  contem(r.body.erro, "não informou o local de estoque", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 mesma_unidade fracionada (1000,0008 UN → 1000) → recusa sem tolerância (Codex P0.6)", async () => {
  const c = cenario({
    itens: [{ conversao_status: "mesma_unidade", unidade_nfe: "UN", unidade_estoque: "UN", quantidade_nfe: 1000.0008, quantidade_esperada: 1000, quantidade_conferida: 1000 }],
    omieItens: [{ qNfe: 1000.0008, qRec: 1000.0008, uNfe: "UN", uEst: "UN" }],
  });
  const r = await c.rodar();
  contem(r.body.erro, "\"mesma_unidade\" exige NF inteira e igual", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 retomada com intenção de OUTRA conta/recebimento e mesmos itens → recusa, flags não reaproveitadas (Codex P0.4)", async () => {
  const itensInt = [{ nSequencia: 1, nIdProduto: 501, nQtdeRecebida: 3, unidade_estoque: "UN", conversao_status: "conhecida", unidade_nfe: "L", quantidade_nfe: 54, codigo_local_estoque: 12 }];
  const c = cenario({
    nfe: { alterar_recebimento_ok: true, alterar_etapa_ok: true, status: "efetivacao_parcial" },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "CC", nIdReceb: 987, chave: CHAVE, itens: itensInt } }],
  });
  const r = await c.rodar();
  contem(r.body.erro, "não é a mesma que o app pediu antes", "marca do ramo");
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
  contem(r.body.erro, "conclusão anterior sem desfecho", "motivo");
  igual(c.nfe.status, "efetivacao_parcial", "status deixa de ser o de antes");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 intenção anterior (sem Concluir) + recusa antes de escrever → parcial, não o status limpo (Codex P2-A)", async () => {
  const c = cenario({
    nfe: { status: "conferido" },
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: {} }],
  });
  const r = await c.rodar();
  contem(r.body.erro, "não é a mesma que o app pediu antes", "marca do ramo (intenção ilegível)");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "efetivacao_parcial", "efeito anterior conta");
});

Deno.test("1.5 PRODUÇÃO sem injeção (vale ARMAZENS_COM_ESCRITA): efetivar → escrita_desligada, zero escritas", async () => {
  const c = cenario({ escrita: "producao" });
  const r = await c.rodar();
  igual(r.body.modo, "escrita_desligada", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
  igual(c.nfe.status, "conferido", "status intacto");
});

Deno.test("1.5 escrita desligada COM intenção anterior → parcial, não o status limpo (Codex código P2.1)", async () => {
  const c = cenario({
    escrita: "producao",
    ledger: [{ operacao: "alterar_recebimento", fase: "intencao", sucesso: null, detalhe: { conta: "OB", nIdReceb: 777, chave: CHAVE, itens: [] } }],
  });
  const r = await c.rodar();
  igual(r.body.modo, "efetivacao_parcial", "marca do ramo");
  contem(r.body.erro, "escrita_desligada", "motivo");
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
    contem(r.body.erro, "não é a mesma que o app pediu antes", `marca do ramo (${campo})`);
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
  contem(r.body.erro, "outra conta/recebimento/chave", "marca do ramo");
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
  contem(r.body.erro, "Omie 3.0000000005", "marca do ramo (estrito, não o EPS)");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("1.5 transporte: ConcluirRecebimento em UMA tentativa; os demais no padrão do núcleo", () => {
  igual(maxTentativasDoMetodo("ConcluirRecebimento"), 1, "Concluir sem retentativa");
  igual(maxTentativasDoMetodo("AlterarRecebimento"), undefined, "SET no padrão");
  igual(maxTentativasDoMetodo("ConsultarProduto"), undefined, "leitura no padrão");
});

Deno.test("status em_conferencia/pendente → gate recusa a escrita", async () => {
  for (const st of ["pendente", "em_conferencia", "divergencia"]) {
    const c = cenario({ nfe: { status: st } });
    const r = await c.rodar();
    contem(r.body.erro, `status "${st}"`, `marca do ramo (${st})`);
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
  contem(r.body.erro, "conclusão anterior sem desfecho", "marca do ramo");
});

Deno.test("P0.2 código: Concluir recusado com faultstring desconhecida → parcial (não falha), e a 2ª execução não reenvia", async () => {
  const c = cenario({});
  c.roteiro.ConcluirRecebimento = [{ tipo: "fault", msg: "Tempo limite excedido" }];
  await c.rodar();
  igual(c.nfe.status, "efetivacao_parcial", "Concluir que falhou é efeito possível");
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
  contem(r.body.erro, "unidade da NF mudou (app L ≠ Omie CX)", "marca do ramo");
  igual(c.escritas(), [], "zero escritas");
});

Deno.test("P1.5 código: mesma_unidade com NF em CX e estoque em UN → recusa", async () => {
  const c = cenario({
    itens: [{ conversao_status: "mesma_unidade", unidade_nfe: "CX", quantidade_nfe: 3 }],
    omieItens: [{ uNfe: "CX", qNfe: 3, qRec: 3 }],
  });
  const r = await c.rodar();
  contem(r.body.erro, "\"mesma_unidade\" com NF em CX e estoque em UN", "marca do ramo");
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
  contem(r.body.erro, "etapa 80 sem cRecebido=S", "marca do ramo");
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
  contem(r.body.erro, "passos marcados pela metade", "marca do ramo");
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
  contem(r.body.erro, "o Omie hoje diverge do que o app pediu", "marca do ramo");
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
  contem(r.body.erro, "passos marcados pela metade", "marca do ramo");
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
  contem(r.body.erro, "estado da NF no Omie desconhecido", "marca do ramo");
});
