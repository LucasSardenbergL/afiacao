// Busca de SKU ativo (cadastro de FISPQ e etiquetas). Abre em OBEN: a Colacor SC não tem estoque
// físico e a Colacor quase não guarda químico — abrir em Colacor era armadilha.
import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { buscarSkus, CONTA_PADRAO_FISPQ, CONTAS_FISPQ, chaveSku, type ContaFispq, ROTULO_CONTA, type SkuBusca } from "@/lib/picking/fispq";

export function BuscaSkuFispq({ aoEscolher, rotulo }: { aoEscolher: (s: SkuBusca) => void; rotulo: string }) {
  const [conta, setConta] = useState<ContaFispq>(CONTA_PADRAO_FISPQ);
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
            <li key={chaveSku(s)} className="flex items-center justify-between gap-2 p-2 text-sm">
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
