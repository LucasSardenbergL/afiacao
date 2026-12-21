// FISPQ por SKU — gestão e etiquetas (I1): /admin/estoque/fispq
//  · cobertura com denominador (o mesmo card do supervisor);
//  · etiquetas com QR para imprimir (prateleira/volume) — o QR aponta para o SKU, então a etiqueta
//    continua valendo quando a FISPQ for revisada (a rota sempre mostra a VIGENTE);
//  · cadastro em LOTE (master): solta vários PDFs, a leitura preenche os campos e SUGERE os SKUs
//    Oben por código exato; só grava no clique do master (precisão > recall — spec I1, decisão 4).
import { useMemo, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { Printer } from "lucide-react";
import { QRCodeSVG } from "qrcode.react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Checkbox } from "@/components/ui/checkbox";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import { EmptyState } from "@/components/EmptyState";
import { BuscaSkuFispq } from "@/components/picking/BuscaSkuFispq";
import { CadastroFispqLote } from "@/components/picking/CadastroFispqLote";
import { CoberturaFispqCard } from "@/components/picking/CoberturaFispqCard";
import { useAuth } from "@/contexts/AuthContext";
import { useImpersonation } from "@/contexts/ImpersonationContext";
import { track } from "@/lib/analytics";
import {
  chaveSku,
  type ContaFispq,
  desvincularFispq,
  formatarRevisao,
  listarFispqVigentes,
  ROTULO_CONTA,
  urlQrFispq,
} from "@/lib/picking/fispq";

const chave = chaveSku;

/** Imprime só a área das etiquetas (o resto da tela some no papel). */
const CSS_IMPRESSAO = `@media print {
  body * { visibility: hidden !important; }
  #etiquetas-fispq, #etiquetas-fispq * { visibility: visible !important; }
  #etiquetas-fispq { position: absolute; left: 0; top: 0; width: 100%; }
}`;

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

      {podeEscrever && <CadastroFispqLote />}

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
          <BuscaSkuFispq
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
