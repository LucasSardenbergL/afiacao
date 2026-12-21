// Cadastro de FISPQ em LOTE (master): solta vários PDFs, cada um vira uma linha de revisão.
//  · o texto do PDF é lido no navegador (pdf.js) e as regras de `fispqLote.ts` preenchem produto,
//    código, fabricante e revisão — o que não deu para ler fica VAZIO e destacado (fail-closed);
//  · SKUs sugeridos (Oben) por CÓDIGO EXATO + sufixo de embalagem, pré-marcados e editáveis;
//    código ambíguo ou sem casamento = sem sugestão (o master vincula à mão, ou não vincula);
//  · nada é gravado sem o clique em "Registrar todas" (humano no circuito — spec I1, decisão 4).
import { useMemo, useRef, useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { CheckCircle2, FileUp, Upload, X } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { BuscaSkuFispq } from "@/components/picking/BuscaSkuFispq";
import { track } from "@/lib/analytics";
import { cn } from "@/lib/utils";
import {
  buscarSkusPorCodigo,
  CONTA_PADRAO_FISPQ,
  chaveSku,
  formatarRevisao,
  listarFispqVigentes,
  registrarFispq,
  ROTULO_CONTA,
  type SkuBusca,
  TETO_BUSCA_CODIGO,
} from "@/lib/picking/fispq";
import { casarCodigoComSkus, hojeLocalIso, lerTextoFispq, motivoBloqueio, type VigenteDoSku } from "@/lib/picking/fispqLote";
import { extrairLinhasPdf } from "@/lib/picking/fispqPdf";

type Sugestao =
  | { tipo: "casou"; n: number }
  | { tipo: "sem_codigo" }
  | { tipo: "sem_casamento" }
  | { tipo: "ambiguo"; motivo: string }
  | { tipo: "falhou"; motivo: string };

interface Linha {
  id: string;
  arquivo: File;
  estado: "lendo" | "pronta" | "gravando" | "gravada";
  leituraFalhou: boolean;
  codigo: string | null;
  produtoNome: string;
  fabricante: string;
  revisaoEm: string;
  /** SKUs mostrados na linha (sugeridos + adicionados à mão). */
  opcoes: SkuBusca[];
  marcados: Set<string>;
  sugestao: Sugestao | null;
  adicionando: boolean;
  erroGravacao: string | null;
}

interface Resumo {
  gravadas: { arquivo: string; skus: number }[];
  paraTras: { arquivo: string; motivo: string }[];
}

const ehPdf = (f: File) => f.type === "application/pdf" || f.name.toLowerCase().endsWith(".pdf");

function TextoSugestao({ s }: { s: Sugestao | null }) {
  if (!s) return null;
  const txt: Record<Sugestao["tipo"], string> = {
    casou: s.tipo === "casou" ? `${s.n} SKU(s) Oben sugeridos pelo código` : "",
    sem_codigo: "Código não lido: vincule os SKUs à mão",
    sem_casamento: "Nenhum SKU Oben com este código exato: vincule à mão",
    ambiguo: s.tipo === "ambiguo" ? `Ambíguo, sem sugestão (${s.motivo})` : "",
    falhou: s.tipo === "falhou" ? `Não consegui sugerir SKUs (${s.motivo})` : "",
  };
  return <p className={cn("text-xs", s.tipo === "casou" ? "text-muted-foreground" : "text-status-warning")}>{txt[s.tipo]}</p>;
}

const destaqueVazio = (v: string) => (v.trim() === "" ? "border-status-warning/40 bg-status-warning/10" : "");

export function CadastroFispqLote() {
  const qc = useQueryClient();
  const entrada = useRef<HTMLInputElement>(null);
  const [linhas, setLinhas] = useState<Linha[]>([]);
  const [arrastando, setArrastando] = useState(false);
  const [registrando, setRegistrando] = useState(false);
  const [resumo, setResumo] = useState<Resumo | null>(null);
  const vigentes = useQuery({ queryKey: ["fispq", "vigentes"], queryFn: listarFispqVigentes });
  const hoje = hojeLocalIso();

  const atualizar = (id: string, f: (l: Linha) => Linha) => setLinhas((ls) => ls.map((l) => (l.id === id ? f(l) : l)));

  const lerArquivo = async (id: string, arquivo: File) => {
    let leitura;
    try {
      leitura = lerTextoFispq(await extrairLinhasPdf(arquivo), hojeLocalIso());
    } catch {
      atualizar(id, (l) => ({ ...l, estado: "pronta", leituraFalhou: true, sugestao: { tipo: "sem_codigo" } }));
      return;
    }
    let opcoes: SkuBusca[] = [];
    let sugestao: Sugestao;
    if (!leitura.codigo) {
      sugestao = { tipo: "sem_codigo" };
    } else {
      try {
        const candidatos = await buscarSkusPorCodigo(CONTA_PADRAO_FISPQ, leitura.codigo);
        if (candidatos.length >= TETO_BUSCA_CODIGO) {
          sugestao = { tipo: "ambiguo", motivo: "código genérico demais" };
        } else {
          const c = casarCodigoComSkus(leitura.codigo, candidatos);
          if (c.tipo === "casou") {
            opcoes = c.skus;
            sugestao = { tipo: "casou", n: c.skus.length };
          } else sugestao = c;
        }
      } catch (e) {
        sugestao = { tipo: "falhou", motivo: e instanceof Error ? e.message : "erro" };
      }
    }
    atualizar(id, (l) => ({
      ...l,
      estado: "pronta",
      codigo: leitura.codigo,
      produtoNome: leitura.produtoNome ?? "",
      fabricante: leitura.fabricante ?? "",
      revisaoEm: leitura.revisaoEm ?? "",
      opcoes,
      marcados: new Set(opcoes.map(chaveSku)),
      sugestao,
    }));
  };

  const adicionarArquivos = async (lista: FileList | File[]) => {
    const arquivos = Array.from(lista).filter(ehPdf);
    const ignorados = Array.from(lista).length - arquivos.length;
    if (ignorados > 0) toast.info(`${ignorados} arquivo(s) ignorado(s): só PDF`);
    if (arquivos.length === 0) return;
    setResumo(null);
    const novas: Linha[] = arquivos.map((arquivo) => ({
      id: crypto.randomUUID(),
      arquivo,
      estado: "lendo",
      leituraFalhou: false,
      codigo: null,
      produtoNome: "",
      fabricante: "",
      revisaoEm: "",
      opcoes: [],
      marcados: new Set(),
      sugestao: null,
      adicionando: false,
      erroGravacao: null,
    }));
    setLinhas((ls) => [...ls, ...novas]);
    track("fispq.lote_lido", { arquivos: novas.length });
    // Um de cada vez: pdf.js é pesado e a máquina do balcão é modesta.
    for (const n of novas) await lerArquivo(n.id, n.arquivo);
  };

  const mapaVigentes = useMemo(() => {
    const m = new Map<string, VigenteDoSku>();
    for (const v of vigentes.data ?? []) m.set(chaveSku(v), { produtoNome: v.produtoNome, revisaoEm: v.revisaoEm });
    return m;
  }, [vigentes.data]);

  const ativas = linhas.filter((l) => l.estado !== "gravada");

  const bloqueios = useMemo(() => {
    const contagem = new Map<string, number>();
    for (const l of ativas) for (const k of l.marcados) contagem.set(k, (contagem.get(k) ?? 0) + 1);
    const out = new Map<string, string | null>();
    for (const l of ativas) {
      if (l.estado === "lendo") {
        out.set(l.id, "ainda lendo o PDF");
        continue;
      }
      const emOutras = new Set([...l.marcados].filter((k) => (contagem.get(k) ?? 0) > 1));
      const skus = l.opcoes.filter((s) => l.marcados.has(chaveSku(s))).map((s) => ({ chave: chaveSku(s), rotulo: s.codigo ?? String(s.omieCodigoProduto) }));
      out.set(l.id, motivoBloqueio({ produtoNome: l.produtoNome, revisaoEm: l.revisaoEm, skus }, mapaVigentes, emOutras, hoje));
    }
    return out;
  }, [ativas, mapaVigentes, hoje]);

  const prontas = ativas.filter((l) => bloqueios.get(l.id) === null);
  // Sem a lista de vigentes não dá para checar o versionamento → não grava nada (fail-closed).
  const vigentesOk = vigentes.isSuccess;

  const registrarTodas = async () => {
    if (!vigentesOk || registrando) return;
    setRegistrando(true);
    const r: Resumo = { gravadas: [], paraTras: [] };
    for (const l of ativas) {
      const motivo = bloqueios.get(l.id);
      if (motivo) {
        r.paraTras.push({ arquivo: l.arquivo.name, motivo });
        continue;
      }
      atualizar(l.id, (x) => ({ ...x, estado: "gravando", erroGravacao: null }));
      try {
        const skus = l.opcoes.filter((s) => l.marcados.has(chaveSku(s)));
        const n = await registrarFispq({ arquivo: l.arquivo, produtoNome: l.produtoNome, fabricante: l.fabricante, revisaoEm: l.revisaoEm, skus });
        r.gravadas.push({ arquivo: l.arquivo.name, skus: n });
        atualizar(l.id, (x) => ({ ...x, estado: "gravada" }));
      } catch (e) {
        const msg = e instanceof Error ? e.message : "falha ao gravar";
        r.paraTras.push({ arquivo: l.arquivo.name, motivo: msg });
        atualizar(l.id, (x) => ({ ...x, estado: "pronta", erroGravacao: msg }));
      }
    }
    setResumo(r);
    setRegistrando(false);
    track("fispq.lote_registrado", { gravadas: r.gravadas.length, para_tras: r.paraTras.length });
    if (r.gravadas.length > 0) {
      track("fispq.registrada", { skus: r.gravadas.reduce((a, g) => a + g.skus, 0) });
      void qc.invalidateQueries({ queryKey: ["fispq"] });
    }
  };

  return (
    <Card>
      <CardHeader className="pb-2">
        <CardTitle className="text-base">Cadastrar FISPQs</CardTitle>
      </CardHeader>
      <CardContent className="space-y-3">
        <div
          role="button"
          tabIndex={0}
          onClick={() => entrada.current?.click()}
          onKeyDown={(e) => (e.key === "Enter" || e.key === " ") && entrada.current?.click()}
          onDragOver={(e) => {
            e.preventDefault();
            setArrastando(true);
          }}
          onDragLeave={() => setArrastando(false)}
          onDrop={(e) => {
            e.preventDefault();
            setArrastando(false);
            void adicionarArquivos(e.dataTransfer.files);
          }}
          className={cn(
            "flex cursor-pointer flex-col items-center gap-1 rounded-md border border-dashed p-6 text-center text-sm",
            arrastando ? "border-primary bg-primary/5" : "text-muted-foreground",
          )}
        >
          <FileUp className="h-6 w-6" aria-hidden />
          <span>Solte aqui os PDFs das FISPQs ou clique para escolher (vários de uma vez)</span>
          <input
            ref={entrada}
            type="file"
            accept="application/pdf"
            multiple
            className="hidden"
            onChange={(e) => {
              const fs = e.currentTarget.files;
              if (fs) void adicionarArquivos(fs);
              e.currentTarget.value = "";
            }}
          />
        </div>

        {linhas.length > 0 && (
          <div className="overflow-x-auto rounded-md border">
            <table className="w-full text-sm">
              <thead className="bg-muted/40 text-left text-xs text-muted-foreground">
                <tr>
                  <th className="p-2">PDF</th>
                  <th className="p-2">Produto (como está na FISPQ)</th>
                  <th className="p-2">Fabricante</th>
                  <th className="p-2">Revisão</th>
                  <th className="p-2">SKUs</th>
                  <th className="p-2">Situação</th>
                  <th className="p-2" />
                </tr>
              </thead>
              <tbody className="divide-y align-top">
                {linhas.map((l) => {
                  const travada = l.estado !== "pronta";
                  const motivo = bloqueios.get(l.id);
                  return (
                    <tr key={l.id}>
                      <td className="max-w-40 p-2">
                        <div className="truncate" title={l.arquivo.name}>
                          {l.arquivo.name}
                        </div>
                        {l.codigo && <div className="text-xs text-muted-foreground">código {l.codigo}</div>}
                        {l.leituraFalhou && <div className="text-xs text-status-warning">não consegui ler o PDF</div>}
                      </td>
                      <td className="min-w-56 p-2">
                        <Input
                          aria-label="Produto"
                          disabled={travada}
                          value={l.produtoNome}
                          className={destaqueVazio(l.produtoNome)}
                          onChange={(e) => {
                            const v = e.currentTarget.value;
                            atualizar(l.id, (x) => ({ ...x, produtoNome: v }));
                          }}
                        />
                      </td>
                      <td className="min-w-40 p-2">
                        <Input
                          aria-label="Fabricante"
                          disabled={travada}
                          value={l.fabricante}
                          className={destaqueVazio(l.fabricante)}
                          onChange={(e) => {
                            const v = e.currentTarget.value;
                            atualizar(l.id, (x) => ({ ...x, fabricante: v }));
                          }}
                        />
                      </td>
                      <td className="p-2">
                        <Input
                          aria-label="Data da revisão"
                          type="date"
                          max={hoje}
                          disabled={travada}
                          value={l.revisaoEm}
                          className={destaqueVazio(l.revisaoEm)}
                          onChange={(e) => {
                            const v = e.currentTarget.value;
                            atualizar(l.id, (x) => ({ ...x, revisaoEm: v }));
                          }}
                        />
                      </td>
                      <td className="min-w-72 p-2">
                        {l.estado === "lendo" ? (
                          <span className="text-xs text-muted-foreground">lendo…</span>
                        ) : (
                          <div className="space-y-1">
                            <TextoSugestao s={l.sugestao} />
                            {l.opcoes.map((s) => {
                              const k = chaveSku(s);
                              const vig = mapaVigentes.get(k);
                              return (
                                <label key={k} className="flex items-start gap-2 text-xs">
                                  <Checkbox
                                    disabled={travada}
                                    checked={l.marcados.has(k)}
                                    onCheckedChange={(c) =>
                                      atualizar(l.id, (x) => {
                                        const m = new Set(x.marcados);
                                        if (c === true) m.add(k);
                                        else m.delete(k);
                                        return { ...x, marcados: m };
                                      })
                                    }
                                  />
                                  <span>
                                    {ROTULO_CONTA[s.conta]} · {s.codigo ?? s.omieCodigoProduto} · {s.descricao}
                                    {vig && <span className="text-muted-foreground"> (substitui a revisão {formatarRevisao(vig.revisaoEm)})</span>}
                                  </span>
                                </label>
                              );
                            })}
                            {!travada &&
                              (l.adicionando ? (
                                <BuscaSkuFispq
                                  rotulo="Vincular"
                                  aoEscolher={(s) =>
                                    atualizar(l.id, (x) => ({
                                      ...x,
                                      opcoes: x.opcoes.some((o) => chaveSku(o) === chaveSku(s)) ? x.opcoes : [...x.opcoes, s],
                                      marcados: new Set([...x.marcados, chaveSku(s)]),
                                    }))
                                  }
                                />
                              ) : (
                                <Button size="sm" variant="ghost" onClick={() => atualizar(l.id, (x) => ({ ...x, adicionando: true }))}>
                                  + adicionar SKU
                                </Button>
                              ))}
                          </div>
                        )}
                      </td>
                      <td className="min-w-40 p-2 text-xs">
                        {l.estado === "gravada" ? (
                          <span className="inline-flex items-center gap-1 text-status-success">
                            <CheckCircle2 className="h-4 w-4" aria-hidden /> gravada
                          </span>
                        ) : l.estado === "gravando" ? (
                          <span className="text-muted-foreground">gravando…</span>
                        ) : l.erroGravacao ? (
                          <span className="text-status-error">{l.erroGravacao}</span>
                        ) : motivo ? (
                          <span className="text-status-warning">{motivo}</span>
                        ) : (
                          <span className="text-status-success">pronta</span>
                        )}
                      </td>
                      <td className="p-2">
                        {l.estado === "pronta" && (
                          <Button size="sm" variant="ghost" aria-label="Tirar do lote" onClick={() => setLinhas((ls) => ls.filter((x) => x.id !== l.id))}>
                            <X className="h-4 w-4" aria-hidden />
                          </Button>
                        )}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}

        {linhas.length > 0 && (
          <div className="flex flex-wrap items-center gap-3">
            <Button disabled={registrando || !vigentesOk || prontas.length === 0} onClick={() => void registrarTodas()}>
              <Upload className="h-4 w-4" aria-hidden /> Registrar todas ({prontas.length} pronta(s))
            </Button>
            {vigentes.isError && <span className="text-xs text-status-error">Não consegui ler as FISPQs vigentes; sem isso não gravo (versionamento).</span>}
            <span className="text-xs text-muted-foreground">
              Só grava as linhas prontas. Se o SKU já tem FISPQ, a nova passa a vigente e a anterior fica no histórico; revisão mais antiga que a vigente não grava.
            </span>
          </div>
        )}

        {resumo && (
          <div className="space-y-1 rounded-md border p-3 text-sm">
            <p className="font-medium">
              Gravadas: {resumo.gravadas.length} FISPQ(s), {resumo.gravadas.reduce((a, g) => a + g.skus, 0)} SKU(s) vinculados
            </p>
            {resumo.paraTras.length > 0 && (
              <>
                <p className="font-medium text-status-warning">Ficaram para trás: {resumo.paraTras.length}</p>
                <ul className="list-disc pl-5 text-xs">
                  {resumo.paraTras.map((p) => (
                    <li key={p.arquivo + p.motivo}>
                      {p.arquivo}: {p.motivo}
                    </li>
                  ))}
                </ul>
              </>
            )}
          </div>
        )}
      </CardContent>
    </Card>
  );
}
