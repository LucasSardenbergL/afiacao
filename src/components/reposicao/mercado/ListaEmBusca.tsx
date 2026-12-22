// Enquanto a resposta do filtro novo não chega, a lista anterior fica na tela esmaecida e o texto diz
// que está buscando — nunca passa por resultado do filtro novo.
import type { ReactNode } from "react";
import { Loader2 } from "lucide-react";

export function ListaEmBusca({ buscando, children }: { buscando: boolean; children: ReactNode }) {
  return (
    <div aria-busy={buscando} className="space-y-2">
      <div role="status" className="text-xs text-muted-foreground">
        {buscando && (
          <span className="flex items-center gap-2">
            <Loader2 className="h-3 w-3 animate-spin" /> Buscando…
          </span>
        )}
      </div>
      <div className={buscando ? "opacity-50 transition-opacity" : "transition-opacity"}>{children}</div>
    </div>
  );
}
