// FISPQ vigente de UM SKU (I1). Usado pela rota do QR e pelo diálogo da separação.
// Três desfechos distintos, nunca confundidos: com FISPQ · sem FISPQ cadastrada · não consegui verificar.
import { useEffect } from "react";
import { useQuery } from "@tanstack/react-query";
import { FileText, ShieldAlert } from "lucide-react";
import { QRCodeSVG } from "qrcode.react";
import { Button } from "@/components/ui/button";
import { PageSkeleton } from "@/components/ui/page-skeleton";
import { EmptyState } from "@/components/EmptyState";
import { track } from "@/lib/analytics";
import {
  type ContaFispq,
  type OrigemFispq,
  consultarFispq,
  formatarRevisao,
  linkAssinadoFispq,
  ROTULO_CONTA,
  urlQrFispq,
} from "@/lib/picking/fispq";

export function FispqPainel({
  conta,
  omieCodigoProduto,
  origem,
  mostrarQr = false,
}: {
  conta: ContaFispq;
  omieCodigoProduto: number;
  origem: OrigemFispq;
  mostrarQr?: boolean;
}) {
  const consulta = useQuery({
    queryKey: ["fispq", "consulta", conta, omieCodigoProduto, origem],
    queryFn: () => consultarFispq(conta, omieCodigoProduto, origem),
    staleTime: 5 * 60_000,
  });
  const dado = consulta.data;
  const arquivo = dado?.tipo === "com_fispq" ? dado.fispq.arquivoPath : null;
  const link = useQuery({
    queryKey: ["fispq", "link", arquivo],
    queryFn: () => linkAssinadoFispq(arquivo as string),
    enabled: arquivo !== null,
    staleTime: 5 * 60_000, // o link vale 10 min
  });

  useEffect(() => {
    if (dado) track("fispq.consultada", { origem, resultado: dado.tipo, conta });
  }, [dado, origem, conta]);

  if (consulta.isLoading) return <PageSkeleton variant="detail" />;
  if (consulta.isError || !dado) {
    return (
      <div role="alert" className="rounded-md border border-status-error p-4 text-status-error">
        <p className="font-medium">Não consegui verificar a FISPQ deste produto.</p>
        <p className="text-sm">Isto NÃO quer dizer que ela não existe. Tente de novo ou peça ao supervisor.</p>
        <Button size="touch" variant="outline" className="mt-3" onClick={() => void consulta.refetch()}>
          Tentar de novo
        </Button>
      </div>
    );
  }

  if (dado.tipo === "sku_inexistente") {
    return (
      <EmptyState
        tone="operational"
        icon={ShieldAlert}
        title="Produto não encontrado"
        description={`O código ${omieCodigoProduto} não existe no cadastro da ${ROTULO_CONTA[conta]}. Confira a etiqueta.`}
      />
    );
  }

  const cabecalho = (
    <div>
      <div className="text-xs uppercase tracking-wide text-muted-foreground">
        {ROTULO_CONTA[conta]} · {dado.produto.codigo ?? omieCodigoProduto}
        {!dado.produto.ativo && " · inativo"}
      </div>
      <div className="text-lg font-semibold">{dado.produto.descricao ?? `Produto ${omieCodigoProduto}`}</div>
    </div>
  );

  const qr = mostrarQr ? (
    <div className="flex flex-col items-center gap-1 pt-2">
      <QRCodeSVG value={urlQrFispq(window.location.origin, conta, omieCodigoProduto)} size={140} level="M" includeMargin />
      <span className="text-xs text-muted-foreground">Escaneie com a câmera para abrir esta ficha</span>
    </div>
  ) : null;

  if (dado.tipo === "sem_fispq") {
    return (
      <div className="flex flex-col gap-3">
        {cabecalho}
        <div className="rounded-md border border-status-warning bg-status-warning/10 p-4">
          <p className="font-medium text-status-warning">Nenhuma FISPQ cadastrada para este produto.</p>
          <p className="text-sm text-muted-foreground">
            Não há ficha de segurança vinculada a este SKU no sistema. Peça ao supervisor ou consulte o fabricante.
          </p>
        </div>
        {qr}
      </div>
    );
  }

  const f = dado.fispq;
  return (
    <div className="flex flex-col gap-3">
      {cabecalho}
      <div className="rounded-md border bg-card p-4">
        <div className="flex items-center gap-2 font-medium">
          <FileText className="h-4 w-4" aria-hidden /> FISPQ — {f.produtoNome}
        </div>
        <div className="text-sm text-muted-foreground">
          Revisão de {formatarRevisao(f.revisaoEm)}
          {f.fabricante ? ` · ${f.fabricante}` : ""}
        </div>
        {link.isError ? (
          <p className="mt-3 text-sm text-status-error">Não consegui gerar o link do PDF. Tente de novo.</p>
        ) : (
          <Button asChild={!!link.data} size="touch" className="mt-3 w-full" disabled={!link.data}>
            {link.data ? (
              <a href={link.data} target="_blank" rel="noopener noreferrer" onClick={() => track("fispq.pdf_aberto", { origem, conta })}>
                Abrir FISPQ (PDF)
              </a>
            ) : (
              <span>Preparando o PDF…</span>
            )}
          </Button>
        )}
      </div>
      {qr}
    </div>
  );
}
