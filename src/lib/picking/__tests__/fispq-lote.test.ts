import { describe, expect, it } from "vitest";
import { agruparEmLinhas } from "@/lib/picking/fispqLinhas";
import { casarCodigoComSkus, dataValida, lerTextoFispq, motivoBloqueio, type SkuCandidato } from "@/lib/picking/fispqLote";

const HOJE = "2026-12-21";

// Cabeçalho real (texto reconstruído) de uma FDS NBR 14725 da Sayerlack.
const FDS_FC7074 = [
  "FDS",
  "Em conformidade com ABNT NBR 14725",
  "FICHA COM DADOS DE SEGURANÇA",
  "Produto: FC.7074 - CATALISADOR PU 7074 VIDRO",
  "Versão: 06 Data: 12/09/2025 Página: 1/12",
  "1 - IDENTIFICAÇÃO",
  "Identificação do FC.7074 - CATALISADOR PU 7074 VIDRO",
  "Detalhes do fornecedor: Renner Sayerlack S.A",
  "Endereço : Avenida Jordano Mendes, 1500. CEP: 07776-015 - Brasil.",
  "Versão: 06 Data: 12/09/2025 Página: 2/12",
];

describe("lerTextoFispq", () => {
  it("lê produto, código, fabricante e revisão do cabeçalho Sayerlack", () => {
    expect(lerTextoFispq(FDS_FC7074, HOJE)).toEqual({
      produtoNome: "FC.7074 - CATALISADOR PU 7074 VIDRO",
      codigo: "FC.7074",
      fabricante: "Renner Sayerlack S.A",
      revisaoEm: "2025-09-12",
    });
  });

  it("mantém segmentos do código (FL.6269.02, FC.6975.EXP)", () => {
    expect(lerTextoFispq(["Produto: FL.6269.02 - PRIMER PU 6269 BRANCO 02"], HOJE).codigo).toBe("FL.6269.02");
    expect(lerTextoFispq(["Produto: FC.6975.EXP - CATALISADOR"], HOJE).codigo).toBe("FC.6975.EXP");
  });

  it("fail-closed: sem rótulos → tudo null (nada inventado)", () => {
    expect(lerTextoFispq(["COLA PVA EXTRA", "emitido em 10/02/2024"], HOJE)).toEqual({
      produtoNome: null,
      codigo: null,
      fabricante: null,
      revisaoEm: null,
    });
  });

  it("produto sem código no padrão → nome lido, código null", () => {
    const r = lerTextoFispq(["Nome do produto: Cola Amarela Mastercol"], HOJE);
    expect(r.produtoNome).toBe("Cola Amarela Mastercol");
    expect(r.codigo).toBeNull();
  });

  it("duas datas rotuladas diferentes → revisão null (não escolhe uma)", () => {
    const r = lerTextoFispq(["Data de revisão: 01/02/2024", "Data: 05/06/2025"], HOJE);
    expect(r.revisaoEm).toBeNull();
  });

  it("data futura ou inválida → null; 'Data de emissão' não conta como revisão", () => {
    expect(lerTextoFispq(["Data: 01/01/2027"], HOJE).revisaoEm).toBeNull();
    expect(lerTextoFispq(["Data: 31/02/2025"], HOJE).revisaoEm).toBeNull();
    expect(lerTextoFispq(["Data de emissão: 10/03/2025"], HOJE).revisaoEm).toBeNull();
    expect(lerTextoFispq(["Data da revisão: 10/03/2025"], HOJE).revisaoEm).toBe("2025-03-10");
  });

  it("dataValida rejeita calendário impossível", () => {
    expect(dataValida(29, 2, 2025, HOJE)).toBeNull();
    expect(dataValida(29, 2, 2024, HOJE)).toBe("2024-02-29");
  });
});

const sku = (n: number, descricao: string): SkuCandidato => ({ omieCodigoProduto: n, codigo: `PRD${n}`, descricao });

describe("casarCodigoComSkus", () => {
  it("casa o código seguido de sufixo de embalagem (colado ou com volume em ML)", () => {
    const r = casarCodigoComSkus("FC.6975", [
      sku(1, "CATALISADOR FC.6975LT"),
      sku(2, "CATALISADOR FC.6975L5"),
      sku(3, "CATALISADOR FC.6975QT"),
    ]);
    expect(r.tipo).toBe("casou");
    if (r.tipo === "casou") expect(r.skus.map((s) => s.omieCodigoProduto)).toEqual([1, 2, 3]);

    const w = casarCodigoComSkus("WFOB.6501", [
      sku(4, "BASE BRIL 20 FOSCO BRANC WFOB.6501 405ML"),
      sku(5, "BASE BRIL 20 FOSCO BRANC WFOB.6501Q4"),
    ]);
    expect(w.tipo === "casou" && w.skus.length).toBe(2);
  });

  it("não casa prefixo nem continuação do código (outro produto)", () => {
    // FC.697 ≠ FC.6975; FL.6269 ≠ FL.6269.02; FC.6975 ≠ FC.6975.EXP
    expect(casarCodigoComSkus("FC.697", [sku(1, "CATALISADOR FC.6975LT")]).tipo).toBe("sem_casamento");
    expect(casarCodigoComSkus("FL.6269", [sku(2, "PRIMER PU FL.6269.02BD")]).tipo).toBe("sem_casamento");
    expect(casarCodigoComSkus("FC.6975", [sku(3, "CATALISADOR FC.6975.EXP LT")]).tipo).toBe("sem_casamento");
    // limite à esquerda: XFC.6975LT não é FC.6975
    expect(casarCodigoComSkus("FC.6975", [sku(4, "KIT XFC.6975LT")]).tipo).toBe("sem_casamento");
  });

  it("sem casamento: nenhum candidato", () => {
    expect(casarCodigoComSkus("FC.6975.EXP", [])).toEqual({ tipo: "sem_casamento" });
  });

  it("ambíguo: código com resto desconhecido → nenhuma sugestão, mesmo havendo casados", () => {
    const r = casarCodigoComSkus("DPA.1505", [sku(1, "DILUENTE DPA.1505LT"), sku(2, "DILUENTE DPA.1505AQT")]);
    expect(r.tipo).toBe("ambiguo");
    if (r.tipo === "ambiguo") expect(r.motivo).toContain("DPA.1505AQT");
  });

  it("sem código (ou código fora do padrão) → sem sugestão", () => {
    expect(casarCodigoComSkus(null, [sku(1, "X FC.6975LT")])).toEqual({ tipo: "sem_codigo" });
    expect(casarCodigoComSkus("6975", [sku(1, "X FC.6975LT")])).toEqual({ tipo: "sem_codigo" });
  });
});

describe("motivoBloqueio", () => {
  const linha = { produtoNome: "FC.7074 - CATALISADOR", revisaoEm: "2025-09-12", skus: [{ chave: "oben:1", rotulo: "PRD1" }] };
  const vazio = new Map();
  const nenhum = new Set<string>();

  it("linha completa e SKU sem FISPQ → pode gravar", () => {
    expect(motivoBloqueio(linha, vazio, nenhum, HOJE)).toBeNull();
  });

  it("campos obrigatórios", () => {
    expect(motivoBloqueio({ ...linha, produtoNome: " " }, vazio, nenhum, HOJE)).toBe("falta o nome do produto");
    expect(motivoBloqueio({ ...linha, revisaoEm: "" }, vazio, nenhum, HOJE)).toBe("falta a data da revisão");
    expect(motivoBloqueio({ ...linha, skus: [] }, vazio, nenhum, HOJE)).toBe("nenhum SKU marcado");
  });

  it("SKU repetido em outra linha do lote", () => {
    expect(motivoBloqueio(linha, vazio, new Set(["oben:1"]), HOJE)).toContain("mais de uma FISPQ");
  });

  it("versionamento: revisão mais antiga que a vigente é bloqueada; mesma revisão = já cadastrada; mais nova substitui", () => {
    const v = (revisaoEm: string) => new Map([["oben:1", { produtoNome: "FC.7074 - CATALISADOR", revisaoEm }]]);
    expect(motivoBloqueio(linha, v("2026-01-01"), nenhum, HOJE)).toContain("mais nova");
    expect(motivoBloqueio(linha, v("2025-09-12"), nenhum, HOJE)).toContain("já cadastrada");
    expect(motivoBloqueio(linha, v("2024-01-01"), nenhum, HOJE)).toBeNull();
  });
});

describe("agruparEmLinhas", () => {
  it("agrupa por y (de cima para baixo) e ordena por x", () => {
    const linhas = agruparEmLinhas([
      { str: "FC.7074 - CATALISADOR", x: 120, y: 700 },
      { str: "Produto:", x: 40, y: 700.8 },
      { str: "Versão: 06", x: 40, y: 680 },
      { str: "Data: 12/09/2025", x: 200, y: 680 },
      { str: " ", x: 10, y: 600 },
    ]);
    expect(linhas).toEqual(["Produto: FC.7074 - CATALISADOR", "Versão: 06 Data: 12/09/2025"]);
  });
});
