import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";

/**
 * Revisão Fable (2026-12): o Salvar do mapeamento é uma SUBSTITUIÇÃO (a RPC apaga e regrava). Com a
 * leitura do mapeamento atual falhando/pendente, o diálogo abria vazio e o Salvar apagava tudo com
 * "Mapeamento salvo". Agora o Salvar só habilita com a leitura fresca hidratada.
 */

type Resposta = { data: unknown; error: { message: string } | null };
let mapeamento: Resposta;
const rpc = vi.fn();

function builder(resposta: () => Resposta) {
  const q: Record<string, unknown> = {};
  for (const m of ["select", "ilike", "not", "order", "range", "eq", "limit"]) q[m] = () => q;
  q.then = (ok: (r: Resposta) => unknown, ko?: (e: unknown) => unknown) => Promise.resolve(resposta()).then(ok, ko);
  return q;
}

vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    from: (tabela: string) =>
      builder(() =>
        tabela === "categoria_aumento_familia_mapeamento" ? mapeamento : { data: [], error: null },
      ),
    rpc: (...a: unknown[]) => rpc(...a),
  },
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

import { MapeamentoDialog } from "../MapeamentoDialog";

const ITEM = {
  id: 7, aumento_id: 1, categoria_fornecedor: "SELADORES", aumento_perc: 5,
  data_vigencia_especifica: null, confirmado: true, ativo: true, observacoes: null,
};

function renderDialog() {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <MapeamentoDialog open onOpenChange={() => {}} item={ITEM} onSaved={() => {}} />
    </QueryClientProvider>,
  );
}

const botaoSalvar = () => screen.getByRole("button", { name: /Salvar mapeamento/ }) as HTMLButtonElement;

beforeEach(() => {
  rpc.mockReset();
});

describe("MapeamentoDialog — Salvar só com o mapeamento atual em mãos", () => {
  it("CONTROLE: leitura boa hidrata a família existente e habilita o Salvar", async () => {
    mapeamento = { data: [{ familia_omie: "FAM_EXISTENTE", sku_codigo_omie_especifico: null }], error: null };
    renderDialog();
    // Espera a HIDRATAÇÃO (o texto) antes de olhar o botão — senão o assert passa no 1º render.
    expect(await screen.findByText("FAM_EXISTENTE")).toBeTruthy();
    await waitFor(() => expect(botaoSalvar().disabled).toBe(false));
  });

  it("leitura FALHOU: aviso na tela e Salvar bloqueado (não apaga às cegas)", async () => {
    mapeamento = { data: null, error: { message: "permission denied" } };
    renderDialog();
    expect(await screen.findByTestId("aviso-leitura-mapeamento")).toBeTruthy();
    expect(botaoSalvar().disabled).toBe(true);
    botaoSalvar().click();
    expect(rpc).not.toHaveBeenCalled();
  });
});
