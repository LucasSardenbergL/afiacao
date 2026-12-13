// Destino do QR da FISPQ (I1): /admin/estoque/fispq/:conta/:produto?origem=qr
// Rota AUTENTICADA (RequireStaff): a URL carrega só conta + código Omie; o PDF sai do bucket
// privado por signed URL de 10 min. Quem escaneia sem sessão cai no login e volta para cá.
import { Link, useParams, useSearchParams } from "react-router-dom";
import { ShieldAlert } from "lucide-react";
import { EmptyState } from "@/components/EmptyState";
import { FispqPainel } from "@/components/picking/FispqPainel";
import { ehContaFispq, lerCodigoProduto, lerOrigem } from "@/lib/picking/fispq";

export default function FispqProduto() {
  const { conta, produto } = useParams();
  const [params] = useSearchParams();
  const codigo = lerCodigoProduto(produto);

  return (
    <div className="mx-auto flex max-w-xl flex-col gap-4 p-4">
      <h1 className="font-display text-2xl">FISPQ</h1>
      {ehContaFispq(conta) && codigo !== null ? (
        <FispqPainel conta={conta} omieCodigoProduto={codigo} origem={lerOrigem(params.get("origem"))} />
      ) : (
        <EmptyState
          tone="operational"
          icon={ShieldAlert}
          title="Etiqueta inválida"
          description="Este QR não aponta para um produto válido. Use a etiqueta impressa pelo sistema."
        />
      )}
      <Link to="/admin/estoque/fispq" className="text-sm text-muted-foreground underline">
        FISPQs cadastradas e etiquetas
      </Link>
    </div>
  );
}
