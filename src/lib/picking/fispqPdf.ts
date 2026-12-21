// Texto das 1ªs páginas de um PDF (pdf.js, só no navegador, carregado sob demanda).
// Reconstrói LINHAS agrupando os itens de texto pela altura (y) e ordenando por x — é o que as
// regras de `fispqLote.ts` leem. Falha de leitura LANÇA: a tela trata como "não consegui ler"
// e deixa todos os campos para o master (fail-closed), nunca como "PDF sem dados".
import { agruparEmLinhas, type ItemTexto } from "@/lib/picking/fispqLinhas";

const PAGINAS_LIDAS = 2;

export async function extrairLinhasPdf(arquivo: File): Promise<string[]> {
  const [pdfjs, { default: workerUrl }] = await Promise.all([
    import("pdfjs-dist"),
    import("pdfjs-dist/build/pdf.worker.min.mjs?url"),
  ]);
  pdfjs.GlobalWorkerOptions.workerSrc = workerUrl;
  const dados = new Uint8Array(await arquivo.arrayBuffer());
  const doc = await pdfjs.getDocument({ data: dados, isEvalSupported: false }).promise;
  try {
    const linhas: string[] = [];
    for (let p = 1; p <= Math.min(PAGINAS_LIDAS, doc.numPages); p++) {
      const pagina = await doc.getPage(p);
      const conteudo = await pagina.getTextContent();
      const itens: ItemTexto[] = [];
      for (const it of conteudo.items) {
        if ("str" in it && "transform" in it) itens.push({ str: it.str, x: it.transform[4], y: it.transform[5] });
      }
      linhas.push(...agruparEmLinhas(itens));
    }
    return linhas;
  } finally {
    void doc.destroy();
  }
}
