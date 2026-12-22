import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen, fireEvent, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { MemoryRouter, Route, Routes } from "react-router-dom";

/**
 * Onda 2 do Mercado: dentro do Mercado, o estado vazio troca de ABA (não sai da tela) e diz por que
 * está vazio; na rota própria, navega para a rota antiga como antes.
 */
vi.mock("@/integrations/supabase/client", async () => ({ supabase: (await import("./postgrest-falso")).supabaseFalso }));

import { banco, zerarBanco, type Linha } from "./postgrest-falso";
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
  zerarBanco();
  banco.linhas = {
    promocao_campanha: [
      campanha("encerrada", "2026-05-01", "2026-05-15"),
      campanha("encerrada", "2026-06-01", "2026-06-30"),
      campanha("cancelada", "2026-04-01", "2026-04-30"),
      campanha("rascunho", "2026-04-16", "2026-04-30"),
      campanha("rascunho", "2026-04-16", "2026-04-30"),
    ],
  };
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
    banco.forcada.fornecedor_aumento_anunciado = { data: null, error: { message: "boom" }, count: null };
    const { qc } = renderVazio(vi.fn());
    await waitFor(() => expect(qc.getQueryState(CHAVE)?.status).toBe("error"));
    expect(screen.getByRole("button", { name: "Ver promoções" })).toBeTruthy();
    expect(screen.queryByText(/Nenhuma promoção vigente/)).toBeNull();
  });

  it("contagem nula sem erro é ausência de dado, não 0 → texto genérico", async () => {
    banco.forcada.fornecedor_aumento_anunciado = { data: null, error: null, count: null };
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
    banco.linhas.promocao_campanha.push(campanha("rascunho", HOJE, HOJE));
    renderVazio(vi.fn());
    expect(await screen.findByText(/1 campanha ainda no prazo aguarda ativação/)).toBeTruthy();
    expect(screen.getByRole("button", { name: "Revisar campanhas" })).toBeTruthy();
  });

  it("campanha futura não é 'a última'", async () => {
    banco.linhas.promocao_campanha.push(campanha("ativa", addDias(HOJE, 5), addDias(HOJE, 30)));
    renderVazio(vi.fn());
    expect(await screen.findByText(/terminou em 30\/06\/2026\); 1 campanha começa em breve/)).toBeTruthy();
  });

  it("encerrada à mão antes do prazo é a última, sem dizer que 'terminou' no futuro", async () => {
    banco.linhas.promocao_campanha.push(campanha("encerrada", addDias(HOJE, -10), addDias(HOJE, 10)));
    renderVazio(vi.fn());
    expect(await screen.findByText(/a última foi encerrada antes do prazo/)).toBeTruthy();
  });

  it("corte de pedido vencido tira a promoção do motor, e a tela diz por quê", async () => {
    banco.linhas.promocao_campanha.push({ ...campanha("ativa", addDias(HOJE, -10), addDias(HOJE, 10)), data_corte_pedido: addDias(HOJE, -1) });
    renderVazio(vi.fn());
    expect(await screen.findByText(/A promoção vigente já passou do prazo de pedido/)).toBeTruthy();
    expect(screen.getByRole("button", { name: "Revisar campanhas" })).toBeTruthy();
  });

  it.each([["hoje", HOJE], ["sem corte", null]])("CONTROLE: corte %s ainda conta como vigente", async (_, corte) => {
    banco.linhas.promocao_campanha.push({ ...campanha("ativa", addDias(HOJE, -10), addDias(HOJE, 10)), data_corte_pedido: corte });
    renderVazio(vi.fn());
    expect(await screen.findByText(/Há 1 promoção\(ões\) vigente\(s\), mas nenhum SKU foi afetado/)).toBeTruthy();
  });

  it("aumento fora do recorte do motor (velho, não confirmado, inativo) não conta como vigente", async () => {
    banco.linhas.fornecedor_aumento_anunciado = [{ id: 7, empresa: "OBEN", estado: "ativo" }];
    banco.linhas.fornecedor_aumento_item = [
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
    banco.linhas.fornecedor_aumento_anunciado = [{ id: 7, empresa: "OBEN", estado: "ativo" }];
    banco.linhas.fornecedor_aumento_item = [item(1, 7, null, addDias(HOJE, -7)), item(2, 7, addDias(HOJE, -7), addDias(HOJE, -90))];
    renderVazio(vi.fn());
    expect(await screen.findByText(/Há 1 aumento\(s\) vigente\(s\), mas nenhum SKU foi afetado/)).toBeTruthy();
  });
});
