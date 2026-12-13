// Botão "FISPQ" de uma linha da separação (I1): abre a ficha no próprio lugar (sem sair da tarefa)
// e mostra o QR, para quem estiver ao lado escanear. A consulta só acontece ao abrir.
import { useState } from "react";
import { ShieldAlert } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { FispqPainel } from "@/components/picking/FispqPainel";
import type { ContaFispq } from "@/lib/picking/fispq";

export function FispqDialogo({ conta, omieCodigoProduto }: { conta: ContaFispq; omieCodigoProduto: number }) {
  const [aberto, setAberto] = useState(false);
  return (
    <>
      <Button size="touch" variant="ghost" onClick={() => setAberto(true)} aria-label="Ver FISPQ do produto">
        <ShieldAlert className="h-4 w-4" aria-hidden /> FISPQ
      </Button>
      <Dialog open={aberto} onOpenChange={setAberto}>
        <DialogContent className="max-w-md">
          <DialogHeader>
            <DialogTitle>Ficha de segurança (FISPQ)</DialogTitle>
          </DialogHeader>
          {aberto && <FispqPainel conta={conta} omieCodigoProduto={omieCodigoProduto} origem="separacao" mostrarQr />}
        </DialogContent>
      </Dialog>
    </>
  );
}
