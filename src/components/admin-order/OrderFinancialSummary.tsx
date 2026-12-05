import { Card, CardContent } from '@/components/ui/card';

interface Props {
  subtotal: number;
  deliveryFee: number;
  total: number;
}

/** Total recusado (desconto ilegível/maior que a linha) chega como NaN: mostra "—", nunca "R$ NaN" nem um número. */
const reais = (v: number) => (Number.isFinite(v) ? `R$ ${v.toFixed(2)}` : '—');

export const OrderFinancialSummary = ({ subtotal, deliveryFee, total }: Props) => (
  <Card className="mb-6">
    <CardContent className="pt-4">
      <div className="space-y-2 text-sm">
        <div className="flex justify-between">
          <span className="text-muted-foreground">Subtotal</span>
          <span>{reais(subtotal)}</span>
        </div>
        <div className="flex justify-between">
          <span className="text-muted-foreground">Taxa de entrega</span>
          <span>R$ {deliveryFee.toFixed(2)}</span>
        </div>
        <div className="border-t pt-2 flex justify-between font-bold text-base">
          <span>Total</span>
          <span>{reais(total)}</span>
        </div>
      </div>
    </CardContent>
  </Card>
);
