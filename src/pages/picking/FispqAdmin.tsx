// FISPQ por SKU — gestão e etiquetas (I1): /admin/estoque/fispq
//  · cobertura com denominador (o mesmo card do supervisor);
//  · etiquetas com QR para imprimir (prateleira/volume) — o QR aponta para o SKU, então a etiqueta
//    continua valendo quando a FISPQ for revisada (a rota sempre mostra a VIGENTE);
//  · cadastro (master): sobe o PDF e vincula aos SKUs escolhidos por um humano — nada de casar
//    código automaticamente (precisão > recall: FISPQ errada é pior que nenhuma).
import { useMemo, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { Printer, Upload } from "lucide-react";
import { QRCodeSVG } from "qrcode.react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Checkbox } from "@/components/ui/checkbox";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import { EmptyState } from "@/components/EmptyState";
import { CoberturaFispqCard } from "@/components/picking/CoberturaFispqCard";
import { useAuth } from "@/contexts/AuthContext";
import { useImpersonation } from "@/contexts/ImpersonationContext";
import { track } from "@/lib/analytics";
import {
  buscarSkus,
  CONTAS_FISPQ,
  type ContaFispq,
  desvincularFispq,
  formatarRevisao,
  listarFispqVigentes,
  registrarFispq,
  ROTULO_CONTA,
  type SkuBusca,
  urlQrFispq,
} from "@/lib/picking/fispq";

const chave = (s: Pick<SkuBusca, "conta" | "omieCodigoProduto">) => `${s.conta}:${s.omieCodigoProduto}`;

/** Imprime só a área das etiquetas (o resto da tela some no papel). */
const CSS_IMPRESSAO = `@media print {
  body * { visibility: hidden !important; }
  #etiquetas-fispq, #etiquetas-fispq * { visibility: visible !important; }
  #etiquetas-fispq { position: absolute; left: 0; top: 0; width: 100%; }
}`;

function BuscaSku({ aoEscolher, rotulo }: { aoEscolher: (s: SkuBusca) => void; rotulo: string }) {
  const [conta, setConta] = useState<ContaFispq>("colacor");
  const [termo, setTermo] = useState("");
  const busca = useQuery({
    queryKey: ["fispq", "busca-sku", conta, termo.trim()],
    queryFn: () => buscarSkus(conta, termo),
    enabled: termo.trim().length >= 2,
  });
  return (
    <div className="space-y-2">
      <div className="flex gap-2">
        {CONTAS_FISPQ.map((c) => (
          <Button key={c} size="sm" variant={c === conta ? "default" : "outline"} onClick={() => setConta(c)}>
            {ROTULO_CONTA[c]}
          </Button>
        ))}
      </div>
      <Input placeholder="Buscar SKU por código ou descrição" value={termo} onChange={(e) => setTermo(e.currentTarget.value)} />
      {busca.isError && <p className="text-sm text-status-error">Não consegui buscar os SKUs.</p>}
      {busca.data && busca.data.length === 0 && <p className="text-sm text-muted-foreground">Nenhum SKU ativo encontrado.</p>}
      {busca.data && busca.data.length > 0 && (
        <ul className="max-h-56 divide-y overflow-auto rounded-md border">
          {busca.data.map((s) => (
            <li key={chave(s)} className="flex items-center justify-between gap-2 p-2 text-sm">
              <span className="min-w-0 truncate">
                <span className="text-muted-foreground">{s.codigo ?? s.omieCodigoProduto}</span> · {s.descricao}
              </span>
              <Button size="sm" variant="outline" onClick={() => aoEscolher(s)}>
                {rotulo}
              </Button>
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}

type ItemEtiqueta = { conta: ContaFispq; omieCodigoProduto: number; codigo: string | null; descricao: string | null };

function Etiquetas({ itens }: { itens: ItemEtiqueta[] }) {
  const origem = window.location.origin;
  return (
    <div id="etiquetas-fispq" className="grid grid-cols-2 gap-2 sm:grid-cols-3">
      {itens.map((s) => (
        <div key={chave(s)} className="flex break-inside-avoid items-center gap-2 rounded-md border p-2">
          <QRCodeSVG value={urlQrFispq(origem, s.conta, s.omieCodigoProduto)} size={88} level="M" />
          <div className="min-w-0 text-xs leading-tight">
            <div className="font-semibold">FISPQ</div>
            <div className="truncate">{s.codigo ?? s.omieCodigoProduto}</div>
            <div className="line-clamp-3">{s.descricao}</div>
            <div className="text-muted-foreground">{ROTULO_CONTA[s.conta]}</div>
          </div>
        </div>
      ))}
    </div>
  );
}

function Cadastro() {
  const qc = useQueryClient();
  const [arquivo, setArquivo] = useState<File | null>(null);
  const [produtoNome, setProdutoNome] = useState("");
  const [fabricante, setFabricante] = useState("");
  const [revisaoEm, setRevisaoEm] = useState("");
  const [skus, setSkus] = useState<SkuBusca[]>([]);

  const registrar = useMutation({
    mutationFn: () => {
      if (!arquivo) throw new Error("Escolha o PDF da FISPQ");
      return registrarFispq({ arquivo, produtoNome, fabricante, revisaoEm, skus });
    },
    onSuccess: (n) => {
      track("fispq.registrada", { skus: n });
      toast.success(`FISPQ vinculada a ${n} SKU(s)`);
      setArquivo(null);
      setProdutoNome("");
      setFabricante("");
      setRevisaoEm("");
      setSkus([]);
      void qc.invalidateQueries({ queryKey: ["fispq"] });
    },
    onError: (e) => toast.error(e instanceof Error ? e.message : "Falha ao registrar a FISPQ"),
  });

  const pronto = arquivo !== null && produtoNome.trim() !== "" && revisaoEm !== "" && skus.length > 0;

  return (
    <Card>
      <CardHeader className="pb-2">
        <CardTitle className="text-base">Cadastrar FISPQ</CardTitle>
      </CardHeader>
      <CardContent className="space-y-3">
        <div className="grid gap-3 sm:grid-cols-2">
          <div className="space-y-1">
            <Label htmlFor="fispq-arquivo">PDF da FISPQ</Label>
            <Input id="fispq-arquivo" type="file" accept="application/pdf" onChange={(e) => setArquivo(e.currentTarget.files?.[0] ?? null)} />
          </div>
          <div className="space-y-1">
            <Label htmlFor="fispq-revisao">Data da revisão (no PDF)</Label>
            <Input id="fispq-revisao" type="date" value={revisaoEm} onChange={(e) => setRevisaoEm(e.currentTarget.value)} />
          </div>
          <div className="space-y-1">
            <Label htmlFor="fispq-produto">Produto (como está na FISPQ)</Label>
            <Input id="fispq-produto" value={produtoNome} onChange={(e) => setProdutoNome(e.currentTarget.value)} />
          </div>
          <div className="space-y-1">
            <Label htmlFor="fispq-fabricante">Fabricante</Label>
            <Input id="fispq-fabricante" value={fabricante} onChange={(e) => setFabricante(e.currentTarget.value)} />
          </div>
        </div>
        <div className="space-y-1">
          <Label>SKUs cobertos por esta FISPQ (todas as embalagens do mesmo produto)</Label>
          <BuscaSku rotulo="Vincular" aoEscolher={(s) => setSkus((xs) => (xs.some((x) => chave(x) === chave(s)) ? xs : [...xs, s]))} />
          {skus.length > 0 && (
            <ul className="space-y-1 text-sm">
              {skus.map((s) => (
                <li key={chave(s)} className="flex items-center justify-between gap-2">
                  <span className="truncate">
                    {ROTULO_CONTA[s.conta]} · {s.codigo ?? s.omieCodigoProduto} · {s.descricao}
                  </span>
                  <Button size="sm" variant="ghost" onClick={() => setSkus((xs) => xs.filter((x) => chave(x) !== chave(s)))}>
                    Remover
                  </Button>
                </li>
              ))}
            </ul>
          )}
        </div>
        <p className="text-xs text-muted-foreground">
          Se o SKU já tem FISPQ, esta passa a ser a vigente e a anterior fica no histórico.
        </p>
        <Button disabled={!pronto || registrar.isPending} onClick={() => registrar.mutate()}>
          <Upload className="h-4 w-4" aria-hidden /> Registrar FISPQ
        </Button>
      </CardContent>
    </Card>
  );
}

export default function FispqAdmin() {
  const { isMaster } = useAuth();
  const { isImpersonating } = useImpersonation();
  const qc = useQueryClient();
  const vigentes = useQuery({ queryKey: ["fispq", "vigentes"], queryFn: listarFispqVigentes });
  const [marcados, setMarcados] = useState<Set<string>>(new Set());
  const [avulsos, setAvulsos] = useState<ItemEtiqueta[]>([]);

  const desvincular = useMutation({
    mutationFn: desvincularFispq,
    onSuccess: (ok) => {
      toast[ok ? "success" : "info"](ok ? "FISPQ desvinculada" : "Este vínculo já tinha sido alterado");
      void qc.invalidateQueries({ queryKey: ["fispq"] });
    },
    onError: (e) => toast.error(e instanceof Error ? e.message : "Falha ao desvincular"),
  });

  const paraImprimir = useMemo<ItemEtiqueta[]>(() => {
    const daLista = (vigentes.data ?? []).filter((v) => marcados.has(chave(v)));
    const vistos = new Set(daLista.map(chave));
    return [...daLista, ...avulsos.filter((a) => !vistos.has(chave(a)))];
  }, [vigentes.data, marcados, avulsos]);

  const imprimir = () => {
    track("fispq.etiquetas_impressas", { quantidade: paraImprimir.length });
    window.print();
  };

  const alternar = (k: string) =>
    setMarcados((m) => {
      const n = new Set(m);
      if (n.has(k)) n.delete(k);
      else n.add(k);
      return n;
    });

  const podeEscrever = isMaster && !isImpersonating;

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-4 p-4">
      <style>{CSS_IMPRESSAO}</style>
      <h1 className="font-display text-2xl">FISPQ por SKU</h1>
      <CoberturaFispqCard comLink={false} />

      {podeEscrever && <Cadastro />}

      <Card>
        <CardHeader className="pb-2">
          <CardTitle className="text-base">FISPQs vigentes</CardTitle>
        </CardHeader>
        <CardContent className="space-y-2">
          {vigentes.isLoading ? (
            <PageSkeleton variant="list" />
          ) : vigentes.isError ? (
            <p className="text-sm text-status-error">Não consegui ler as FISPQs vigentes.</p>
          ) : (vigentes.data ?? []).length === 0 ? (
            <EmptyState
              tone="operational"
              icon={Printer}
              title="Nenhuma FISPQ cadastrada ainda"
              description="Cadastre a FISPQ do fabricante para que o QR da etiqueta abra a ficha certa."
            />
          ) : (
            <ul className="divide-y rounded-md border">
              {(vigentes.data ?? []).map((v) => (
                <li key={v.vinculoId} className="flex items-center gap-3 p-2 text-sm">
                  <Checkbox checked={marcados.has(chave(v))} onCheckedChange={() => alternar(chave(v))} aria-label="Incluir na impressão" />
                  <div className="min-w-0 flex-1">
                    <div className="truncate">
                      {ROTULO_CONTA[v.conta]} · {v.codigo ?? v.omieCodigoProduto} · {v.descricao ?? "SKU fora do cadastro"}
                    </div>
                    <div className="text-xs text-muted-foreground">
                      {v.produtoNome} · revisão {formatarRevisao(v.revisaoEm)}
                      {v.fabricante ? ` · ${v.fabricante}` : ""}
                    </div>
                  </div>
                  {podeEscrever && (
                    <Button size="sm" variant="ghost" disabled={desvincular.isPending} onClick={() => desvincular.mutate(v.vinculoId)}>
                      Desvincular
                    </Button>
                  )}
                </li>
              ))}
            </ul>
          )}
        </CardContent>
      </Card>

      <Card>
        <CardHeader className="pb-2">
          <CardTitle className="text-base">Etiquetas com QR</CardTitle>
        </CardHeader>
        <CardContent className="space-y-3">
          <p className="text-sm text-muted-foreground">
            Marque FISPQs acima ou adicione qualquer SKU: o QR abre sempre a FISPQ vigente (ou avisa que não há).
          </p>
          <BuscaSku
            rotulo="Adicionar"
            aoEscolher={(s) => setAvulsos((xs) => (xs.some((x) => chave(x) === chave(s)) ? xs : [...xs, s]))}
          />
          <Button disabled={paraImprimir.length === 0} onClick={imprimir}>
            <Printer className="h-4 w-4" aria-hidden /> Imprimir {paraImprimir.length} etiqueta(s)
          </Button>
          {paraImprimir.length > 0 && <Etiquetas itens={paraImprimir} />}
        </CardContent>
      </Card>
    </div>
  );
}
