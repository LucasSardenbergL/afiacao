// Dialog de confirmação "Gerar ciclo de oportunidade do dia".
// Extraído de src/pages/AdminReposicaoOportunidades.tsx (god-component split).
import {
  AlertDialog, AlertDialogAction, AlertDialogCancel, AlertDialogContent,
  AlertDialogDescription, AlertDialogFooter, AlertDialogHeader, AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Loader2 } from "lucide-react";
import { formatBRL, skus } from "./shared";

export function GerarCicloDialog({
  open, onOpenChange, oportunidadesCount, totalEconomia, economiaSemEstimativa = 0, executando, onConfirm,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  /** `null` = a lista de oportunidades não pôde ser lida (não é "0 SKUs"). */
  oportunidadesCount: number | null;
  /** `null` com a contagem conhecida = nenhum SKU tem estimativa (não é R$ 0). */
  totalEconomia: number | null;
  /** SKUs cuja economia é desconhecida — ficam FORA da soma, e a confirmação diz isso. */
  economiaSemEstimativa?: number;
  executando: boolean;
  onConfirm: () => void;
}) {
  return (
    <AlertDialog open={open} onOpenChange={onOpenChange}>
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>Gerar ciclo de oportunidade do dia</AlertDialogTitle>
          <AlertDialogDescription>
            {oportunidadesCount == null ? (
              // Sem leitura da lista, a tela NÃO sabe quantos SKUs nem quanto — e não diz "0".
              // O ciclo é calculado no servidor, então gerar continua possível.
              <>
                Vai gerar os pedidos de oportunidade do dia.{" "}
                <span className="text-status-warning">
                  A lista de oportunidades não pôde ser carregada agora, então a quantidade de SKUs e
                  a economia estimada não estão disponíveis
                </span>
                . Continuar?
              </>
            ) : (
              <>
                Vai gerar pedidos de oportunidade para{" "}
                <strong>{skus(oportunidadesCount)}</strong>
                {totalEconomia == null ? (
                  <>
                    .{" "}
                    <span className="text-status-warning" data-testid="ciclo-sem-estimativa">
                      {oportunidadesCount === 1 ? "Ele não tem" : "Nenhum deles tem"} economia estimada
                    </span>
                  </>
                ) : (
                  <>
                    , com economia {economiaSemEstimativa > 0 ? "estimada parcial" : "total estimada"} de{" "}
                    <strong className="text-status-success">{formatBRL(totalEconomia)}</strong>
                    {economiaSemEstimativa > 0 && (
                      <span className="text-status-warning" data-testid="ciclo-economia-parcial">
                        {" "}({skus(economiaSemEstimativa)} sem estimativa{" "}
                        {economiaSemEstimativa === 1 ? "ficou" : "ficaram"} fora da soma)
                      </span>
                    )}
                  </>
                )}
                . Continuar?
              </>
            )}
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel disabled={executando}>
            Cancelar
          </AlertDialogCancel>
          <AlertDialogAction
            onClick={(e) => {
              e.preventDefault();
              onConfirm();
            }}
            disabled={executando}
          >
            {executando && <Loader2 className="h-4 w-4 animate-spin mr-2" />}
            Confirmar e gerar
          </AlertDialogAction>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  );
}
