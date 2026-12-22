import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen, fireEvent, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { MemoryRouter, Route, Routes } from "react-router-dom";

/**
 * Onda 2 do Mercado: dentro do Mercado, o estado vazio troca de ABA (não sai da tela) e diz por que
 * está vazio; na rota própria, navega para a rota antiga como antes.
 */
type Linha = Record<string, unknown>;
type Resp = { data: unknown; error: { message: string } | null; count: number | null };
/** Linhas por tabela; o builder APLICA os filtros. Um mock que os ignorava deixou passar rascunho vencido. */
let linhas: Record<string, Linha[]>;
/** Resposta fixa (falha/contagem nula) que substitui a leitura da tabela. */
let forcada: Record<string, Resp>;

const campo = (l: Linha, caminho: string) =>
  caminho.split(".").reduce<unknown>((o, k) => (o as Linha | null)?.[k], l);

function builder(tabela: string) {
  let r = [...(linhas[tabela] ?? [])];
  const filtro = (f: (v: never, alvo: never) => boolean) => (c: string, alvo: unknown) => {
    r = r.filter((l) => campo(l, c) != null && f(campo(l, c) as never, alvo as never));
    return q;
  };
  const q: Record<string, unknown> = {
    select: () => q,
    eq: filtro((v, a) => v === a),
    in: filtro((v, a) => (a as unknown[]).includes(v)),
    lte: filtro((v, a) => v <= a),
    gte: filtro((v, a) => v >= a),
    gt: filtro((v, a) => v > a),
    lt: filtro((v, a) => v < a),
    order: (c: string, o?: { ascending?: boolean }) => {
      const s = o?.ascending === false ? -1 : 1;
      r.sort((x, y) => (String(campo(x, c)) < String(campo(y, c)) ? -s : s));
      return q;
    },
    limit: (n: number) => { r = r.slice(0, n); return q; },
    range: (de: number, ate: number) => { r = r.slice(de, ate + 1); return q; },
  };
  q.then = (ok: (r: Resp) => unknown, ko?: (e: unknown) => unknown) =>
    Promise.resolve(forcada[tabela] ?? { data: r, error: null, count: r.length }).then(ok, ko);
  return q;
}
vi.mock("@/integrations/supabase/client", () => ({ supabase: { from: (t: string) => builder(t) } }));

import { MercadoAbasProvider } from "../abas";
import { EstadoVazio } from "../../oportunidades/components";
import { addDias, hojeSP } from "@/lib/time/sp-day";

const HOJE = hojeSP();
const campanha = (estado: string, data_inicio: string, data_fim: string, empresa = "OBEN") => ({ empresa, estado, data_inicio, data_fim });
const item = (id: number, aumento_id: number, vigItem: string | null, vigAumento: string, extra: Linha = {}) => ({
  id, aumento_id, ativo: true, confirmado: true, data_vigencia_especifica: vigItem,
  fornecedor_aumento_anunciado: { empresa: "OBEN", estado: "ativo", data_vigencia: vigAumento },
  ...extra,
});

function renderVazio(irPara?: (aba: string) => void) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  const vazio = irPara ? <MercadoAbasProvider irPara={irPara}><EstadoVazio /></MercadoAbasProvider> : <EstadoVazio />;
  return { qc, ...render(
    <QueryClientProvider client={qc}>
      <MemoryRouter initialEntries={["/admin/reposicao/oportunidades"]}>
        <Routes>
          <Route path="/admin/reposicao/oportunidades" element={vazio} />
          <Route path="/admin/reposicao/promocoes" element={<div>ROTA-PROMOCOES</div>} />
        </Routes>
      </MemoryRouter>
    </QueryClientProvider>,
  ) };
}
const CHAVE = ["oportunidades-diagnostico-vazio", "OBEN"];

beforeEach(() => {
  // Recorte de prod em 2026-12-22 (OBEN): encerradas, canceladas e 2 rascunhos VENCIDOS.
  linhas = {
    promocao_campanha: [
      campanha("encerrada", "2026-05-01", "2026-05-15"),
      campanha("encerrada", "2026-06-01", "2026-06-30"),
      campanha("cancelada", "2026-04-01", "2026-04-30"),
      campanha("rascunho", "2026-04-16", "2026-04-30"),
      campanha("rascunho", "2026-04-16", "2026-04-30"),
    ],
  };
  forcada = {};
});

describe("EstadoVazio + abas do Mercado", () => {
  it("diz o porquê (campanha vencida em 30/06/2026, 0 aumentos) e, embutido, troca de aba", async () => {
    const irPara = vi.fn();
    renderVazio(irPara);
    expect(await screen.findByText(/a última terminou em 30\/06\/2026/)).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Cadastrar promoção" }));
    expect(irPara).toHaveBeenCalledWith("promocoes");
    expect(screen.queryByText("ROTA-PROMOCOES")).toBeNull();
  });

  it("CONTROLE: fora do Mercado (sem provider), navega para a rota antiga", async () => {
    renderVazio();
    fireEvent.click(await screen.findByRole("button", { name: "Cadastrar promoção" }));
    expect(await screen.findByText("ROTA-PROMOCOES")).toBeTruthy();
  });

  // O texto genérico também é o estado PENDENTE: esperar a query chegar a "error" antes de afirmar,
  // senão o teste passa em loading mesmo se o erro virasse contagem 0.
  it("diagnóstico falhou → texto genérico, sem afirmar 'nenhuma promoção vigente'", async () => {
    forcada.fornecedor_aumento_anunciado = { data: null, error: { message: "boom" }, count: null };
    const { qc } = renderVazio(vi.fn());
    await waitFor(() => expect(qc.getQueryState(CHAVE)?.status).toBe("error"));
    expect(screen.getByRole("button", { name: "Ver promoções" })).toBeTruthy();
    expect(screen.queryByText(/Nenhuma promoção vigente/)).toBeNull();
  });

  it("contagem nula sem erro é ausência de dado, não 0 → texto genérico", async () => {
    forcada.fornecedor_aumento_anunciado = { data: null, error: null, count: null };
    const { qc } = renderVazio(vi.fn());
    await waitFor(() => expect(qc.getQueryState(CHAVE)?.status).toBe("error"));
    expect(screen.queryByText(/Nenhuma promoção vigente/)).toBeNull();
  });

  it("rascunho VENCIDO não 'aguarda ativação' (prod: 2, vencidos em 30/04) → Cadastrar promoção", async () => {
    renderVazio(vi.fn());
    expect(await screen.findByText(/terminou em 30\/06\/2026/)).toBeTruthy();
    expect(screen.queryByText(/ativação/)).toBeNull();
    expect(screen.getByRole("button", { name: "Cadastrar promoção" })).toBeTruthy();
  });

  it("CONTROLE: rascunho que termina hoje ainda pode ser ativado → Revisar campanhas", async () => {
    linhas.promocao_campanha.push(campanha("rascunho", HOJE, HOJE));
    renderVazio(vi.fn());
    expect(await screen.findByText(/1 campanha ainda no prazo aguarda ativação/)).toBeTruthy();
    expect(screen.getByRole("button", { name: "Revisar campanhas" })).toBeTruthy();
  });

  it("campanha futura não é 'a última'", async () => {
    linhas.promocao_campanha.push(campanha("ativa", addDias(HOJE, 5), addDias(HOJE, 30)));
    renderVazio(vi.fn());
    expect(await screen.findByText(/terminou em 30\/06\/2026\); 1 campanha começa em breve/)).toBeTruthy();
  });

  it("encerrada à mão antes do prazo é a última, sem dizer que 'terminou' no futuro", async () => {
    linhas.promocao_campanha.push(campanha("encerrada", addDias(HOJE, -10), addDias(HOJE, 10)));
    renderVazio(vi.fn());
    expect(await screen.findByText(/a última foi encerrada antes do prazo/)).toBeTruthy();
  });

  it("aumento fora do recorte do motor (velho, não confirmado, inativo) não conta como vigente", async () => {
    linhas.fornecedor_aumento_anunciado = [{ id: 7, empresa: "OBEN", estado: "ativo" }];
    linhas.fornecedor_aumento_item = [
      item(1, 7, null, addDias(HOJE, -8)),
      item(2, 7, addDias(HOJE, -8), HOJE), // a data do item vence a do aumento (COALESCE)
      item(3, 7, null, HOJE, { confirmado: false }),
      item(4, 7, null, HOJE, { ativo: false }),
    ];
    renderVazio(vi.fn());
    expect(await screen.findByText(/o 1 aumento cadastrado não está vigente e confirmado/)).toBeTruthy();
    expect(screen.getByRole("button", { name: "Revisar aumentos" })).toBeTruthy();
  });

  it("CONTROLE: dentro da janela (hoje−7, inclusive) conta, uma vez por aumento", async () => {
    linhas.fornecedor_aumento_anunciado = [{ id: 7, empresa: "OBEN", estado: "ativo" }];
    linhas.fornecedor_aumento_item = [item(1, 7, null, addDias(HOJE, -7)), item(2, 7, addDias(HOJE, -7), addDias(HOJE, -90))];
    renderVazio(vi.fn());
    expect(await screen.findByText(/Há 1 aumento\(s\) vigente\(s\), mas nenhum SKU foi afetado/)).toBeTruthy();
  });
});
