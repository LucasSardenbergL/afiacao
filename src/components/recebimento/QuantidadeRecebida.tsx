import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { cn } from '@/lib/utils';
import type { QuantidadeInterpretada } from '@/lib/recebimento/quantidade-recebida';

interface Props {
  texto: string;
  onTexto: (v: string) => void;
  porEmbalagem: boolean;
  onPorEmbalagem: (v: boolean) => void;
  unidadesPorEmbalagem: string;
  onUnidadesPorEmbalagem: (v: string) => void;
  unidadeEstoque: string;
  interpretada: QuantidadeInterpretada;
}

/**
 * "Recebi N" por item ou por embalagem (Recebimento 1.2). A quantidade vira UM evento de contagem; o total
 * do item é o que o banco devolve (soma dos eventos), nunca uma conta da tela.
 */
export function QuantidadeRecebida({
  texto, onTexto, porEmbalagem, onPorEmbalagem, unidadesPorEmbalagem, onUnidadesPorEmbalagem, unidadeEstoque, interpretada,
}: Props) {
  return (
    <div className="space-y-2" data-testid="quantidade-recebida">
      <div className="flex gap-2" role="group" aria-label="Contar por">
        <Button
          type="button" size="sm" variant={porEmbalagem ? 'outline' : 'secondary'}
          className="flex-1" aria-pressed={!porEmbalagem}
          onClick={() => onPorEmbalagem(false)}
        >
          Por {unidadeEstoque}
        </Button>
        <Button
          type="button" size="sm" variant={porEmbalagem ? 'secondary' : 'outline'}
          className="flex-1" aria-pressed={porEmbalagem}
          onClick={() => onPorEmbalagem(true)}
        >
          Por embalagem
        </Button>
      </div>
      <div className={cn('grid gap-3', porEmbalagem ? 'grid-cols-2' : 'grid-cols-1')}>
        <div className="space-y-1">
          <Label htmlFor="recebi-n" className="text-sm font-medium">
            {porEmbalagem ? 'Recebi (embalagens)' : `Recebi (${unidadeEstoque})`}
          </Label>
          <Input
            id="recebi-n" inputMode="numeric" value={texto}
            onChange={(e) => onTexto(e.target.value)} className="text-lg h-12"
          />
        </div>
        {porEmbalagem && (
          <div className="space-y-1">
            <Label htmlFor="un-por-embalagem" className="text-sm font-medium">{unidadeEstoque} por embalagem</Label>
            <Input
              id="un-por-embalagem" inputMode="numeric" value={unidadesPorEmbalagem}
              onChange={(e) => onUnidadesPorEmbalagem(e.target.value)} placeholder="Ex: 12" className="text-lg h-12"
            />
          </div>
        )}
      </div>
      {!interpretada.ok && <p className="text-xs text-status-warning" role="status">{interpretada.motivo}</p>}
    </div>
  );
}
