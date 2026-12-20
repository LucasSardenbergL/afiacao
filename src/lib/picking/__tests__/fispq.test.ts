import { describe, expect, it } from "vitest";
import {
  caminhoFispq,
  formatarRevisao,
  lerCobertura,
  lerCodigoProduto,
  lerConsultaFispq,
  lerOrigem,
  lerVigentes,
  urlQrFispq,
} from "../fispq";

// Borda da FISPQ por QR (I1): ausente ≠ vazio. "Sem FISPQ" só com `fispq: null` EXPLÍCITO;
// chave ausente ou tipo trocado LANÇA (a tela mostra "não consegui verificar").

const produto = { codigo: "FO20.6827.00GL", descricao: "VERNIZ GL", ativo: true };
const fispq = {
  id: "d1", vinculo_id: "v1", arquivo_path: "fispq/x.pdf", produto_nome: "Verniz FO20",
  fabricante: "Sayerlack", revisao_em: "2026-01-10", vinculado_em: "2026-12-13T10:00:00Z",
};

describe("lerConsultaFispq", () => {
  it("com FISPQ", () => {
    const r = lerConsultaFispq({ produto, fispq });
    expect(r.tipo).toBe("com_fispq");
    if (r.tipo === "com_fispq") {
      expect(r.fispq.arquivoPath).toBe("fispq/x.pdf");
      expect(r.produto.codigo).toBe("FO20.6827.00GL");
    }
  });
  it("sem FISPQ só com null explícito", () => {
    expect(lerConsultaFispq({ produto, fispq: null }).tipo).toBe("sem_fispq");
  });
  it("SKU inexistente", () => {
    expect(lerConsultaFispq({ produto: null, fispq: null }).tipo).toBe("sku_inexistente");
  });
  it("chave fispq AUSENTE lança (não vira sem_fispq)", () => {
    expect(() => lerConsultaFispq({ produto })).toThrow('fispq_consultar: sem "fispq"');
  });
  it("FISPQ sem produto lança", () => {
    expect(() => lerConsultaFispq({ produto: null, fispq })).toThrow("fispq_consultar: FISPQ sem produto");
  });
  it("tipo trocado lança", () => {
    expect(() => lerConsultaFispq({ produto, fispq: { ...fispq, arquivo_path: 3 } })).toThrow(
      'fispq_consultar.fispq: "arquivo_path" não é texto',
    );
    expect(() => lerConsultaFispq({ produto: { ...produto, ativo: "sim" }, fispq: null })).toThrow(
      'fispq_consultar.produto: "ativo" não é booleano',
    );
  });
  it("resposta não-objeto lança", () => {
    expect(() => lerConsultaFispq(null)).toThrow("fispq_consultar: resposta não é objeto");
  });
});

describe("rota e QR", () => {
  it("código do produto só inteiro positivo", () => {
    expect(lerCodigoProduto("123")).toBe(123);
    expect(lerCodigoProduto("0")).toBeNull();
    expect(lerCodigoProduto("12a")).toBeNull();
    expect(lerCodigoProduto("-1")).toBeNull();
    expect(lerCodigoProduto(undefined)).toBeNull();
  });
  it("QR carrega só conta + código, com origem qr", () => {
    expect(urlQrFispq("https://app.exemplo/", "colacor", 42)).toBe("https://app.exemplo/admin/estoque/fispq/colacor/42?origem=qr");
    expect(caminhoFispq("oben", 7, "separacao")).toBe("/admin/estoque/fispq/oben/7?origem=separacao");
  });
  it("origem desconhecida vira qr", () => {
    expect(lerOrigem(null)).toBe("qr");
    expect(lerOrigem("x")).toBe("qr");
    expect(lerOrigem("admin")).toBe("admin");
  });
  it("revisão formatada sem fuso", () => {
    expect(formatarRevisao("2026-01-01")).toBe("01/01/2026");
  });
});

describe("cobertura e vigentes", () => {
  it("bigint como texto é aceito; conta desconhecida lança", () => {
    const [c] = lerCobertura([
      { account: "oben", skus_ativos: "985", skus_com_fispq: 0, consultas_30d: 3, consultas_sem_fispq_30d: 3 },
    ]);
    expect(c).toEqual({ conta: "oben", skusAtivos: 985, skusComFispq: 0, consultas30d: 3, consultasSemFispq30d: 3 });
    expect(() =>
      lerCobertura([{ account: "colacor_sc", skus_ativos: 1, skus_com_fispq: 0, consultas_30d: 0, consultas_sem_fispq_30d: 0 }]),
    ).toThrow("fispq_cobertura: conta desconhecida colacor_sc");
  });
  it("número ausente lança (não vira zero)", () => {
    expect(() => lerCobertura([{ account: "oben", skus_com_fispq: 0, consultas_30d: 0, consultas_sem_fispq_30d: 0 }])).toThrow(
      'fispq_cobertura: sem "skus_ativos"',
    );
  });
  it("vigentes", () => {
    const [v] = lerVigentes([
      { vinculo_id: "v1", account: "colacor", omie_codigo_produto: 101, codigo: null, descricao: null, fispq_documento_id: "d1",
        produto_nome: "Verniz", fabricante: null, revisao_em: "2026-01-10" },
    ]);
    expect(v.omieCodigoProduto).toBe(101);
    expect(v.codigo).toBeNull();
  });
});
