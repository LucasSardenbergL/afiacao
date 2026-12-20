// Cobertura e uso da FISPQ por empresa (I1) — o denominador que o supervisor acompanha:
// SKUs ativos com FISPQ vigente / SKUs ativos, e consultas dos últimos 30 dias (quantas sem FISPQ).
import { Link } from "react-router-dom";
import { useQuery } from "@tanstack/react-query";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import { lerCoberturaFispq, ROTULO_CONTA } from "@/lib/picking/fispq";

const pct = (n: number, d: number) =>
  d === 0 ? "—" : `${((n / d) * 100).toLocaleString("pt-BR", { maximumFractionDigits: 1 })}%`;

export function CoberturaFispqCard({ comLink = true }: { comLink?: boolean }) {
  const q = useQuery({ queryKey: ["fispq", "cobertura"], queryFn: lerCoberturaFispq });
  return (
    <Card>
      <CardHeader className="pb-2">
        <CardTitle className="text-base">FISPQ por SKU</CardTitle>
      </CardHeader>
      <CardContent className="space-y-2 text-sm">
        {q.isLoading ? (
          <Skeleton className="h-10 w-full" />
        ) : q.isError || !q.data ? (
          <p className="text-status-error">Não consegui ler a cobertura de FISPQ.</p>
        ) : (
          <ul className="space-y-1">
            {q.data.map((c) => (
              <li key={c.conta} className="flex flex-wrap justify-between gap-2 tabular-nums">
                <span className="font-medium">{ROTULO_CONTA[c.conta]}</span>
                <span>
                  {c.skusComFispq.toLocaleString("pt-BR")} de {c.skusAtivos.toLocaleString("pt-BR")} SKUs ativos com FISPQ ({pct(c.skusComFispq, c.skusAtivos)})
                </span>
                <span className="w-full text-xs text-muted-foreground">
                  {c.consultas30d.toLocaleString("pt-BR")} consulta(s) em 30 dias · {c.consultasSemFispq30d.toLocaleString("pt-BR")} sem FISPQ
                </span>
              </li>
            ))}
          </ul>
        )}
        {comLink && (
          <Link to="/admin/estoque/fispq" className="inline-block text-sm underline">
            Cadastrar FISPQ e imprimir etiquetas
          </Link>
        )}
      </CardContent>
    </Card>
  );
}
