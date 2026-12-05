import { Minus, Plus } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';

interface ContadorProps {
  rotulo: string;
  valor: number | null;
  onChange: (v: number | null) => void;
  max: number;
  /** id estável para o rótulo (acessibilidade e testes). */
  id: string;
}

/**
 * Contador de balcão (botões de 56px). `null` = não preenchido e aparece vazio — o "−" a partir do vazio
 * grava 0 por AÇÃO da pessoa; nada vira 0 sozinho (ausente ≠ zero).
 */
export function Contador({ rotulo, valor, onChange, max, id }: ContadorProps) {
  const menos = () => onChange(valor === null ? 0 : Math.max(0, valor - 1));
  const mais = () => onChange(valor === null ? 1 : Math.min(max, valor + 1));
  return (
    <div className="space-y-1">
      <label htmlFor={id} className="text-sm text-muted-foreground">
        {rotulo}
      </label>
      <div className="flex items-center gap-2">
        <Button type="button" variant="outline" size="balcao-icon" onClick={menos} aria-label={`${rotulo}: menos um`}>
          <Minus className="h-5 w-5" />
        </Button>
        <Input
          id={id}
          inputMode="numeric"
          className="h-14 w-20 text-center text-lg tabular-nums"
          value={valor === null ? '' : String(valor)}
          placeholder="—"
          onChange={(e) => {
            const t = e.target.value.trim();
            if (t === '') onChange(null);
            else if (/^\d+$/.test(t)) onChange(Math.min(max, Number(t)));
          }}
        />
        <Button type="button" variant="outline" size="balcao-icon" onClick={mais} aria-label={`${rotulo}: mais um`}>
          <Plus className="h-5 w-5" />
        </Button>
      </div>
    </div>
  );
}
