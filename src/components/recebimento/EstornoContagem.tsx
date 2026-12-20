import { useState } from 'react';
import { Undo2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';

/** Um grupo estornável: um lote (ou o grupo sem lote) com o saldo que o banco devolveu. */
export interface OpcaoEstorno {
  lote: string | null;
  saldo: number;
}

interface Props {
  opcoes: OpcaoEstorno[];
  desabilitado: boolean;
  onEstornar: (quantidade: number, lote: string | null) => void;
}

const SEM_LOTE = '__sem_lote__';

/**
 * Estorno = evento de quantidade NEGATIVA no mesmo lote (Recebimento 1.2). O banco recusa saldo negativo
 * por lote (REC30); aqui só se oferece o que tem saldo. Só online (quem chama confere): um estorno recusado
 * na fila poderia ser aceito depois e consumir uma contagem posterior.
 */
export function EstornoContagem({ opcoes, desabilitado, onEstornar }: Props) {
  const comSaldo = opcoes.filter((o) => o.saldo > 0);
  const [aberto, setAberto] = useState(false);
  const [texto, setTexto] = useState('1');
  const [escolha, setEscolha] = useState<string>(comSaldo[0]?.lote ?? SEM_LOTE);
  if (comSaldo.length === 0) return null;

  const opcao = comSaldo.find((o) => (o.lote ?? SEM_LOTE) === escolha) ?? comSaldo[0];
  const n = /^\d+$/.test(texto.trim()) ? Number(texto.trim()) : NaN;
  const valido = Number.isSafeInteger(n) && n > 0 && n <= opcao.saldo;

  if (!aberto) {
    return (
      <Button type="button" variant="ghost" size="sm" className="w-full text-xs" onClick={() => setAberto(true)} disabled={desabilitado}>
        <Undo2 className="h-3 w-3 mr-1" /> Contei a mais? Estornar
      </Button>
    );
  }
  return (
    <div className="space-y-2 rounded-md border border-border p-3" data-testid="estorno-contagem">
      <p className="text-xs text-muted-foreground">O estorno fica registrado (não apaga a contagem anterior). Exige conexão.</p>
      <div className="grid grid-cols-2 gap-2">
        <div className="space-y-1">
          <Label htmlFor="estorno-n" className="text-xs">Tirar</Label>
          <Input id="estorno-n" inputMode="numeric" value={texto} onChange={(e) => setTexto(e.target.value)} className="h-10" />
        </div>
        <div className="space-y-1">
          <Label htmlFor="estorno-lote" className="text-xs">De</Label>
          <select
            id="estorno-lote" value={opcao.lote ?? SEM_LOTE} onChange={(e) => setEscolha(e.target.value)}
            className="h-10 w-full rounded-md border border-input bg-background px-2 text-sm"
          >
            {comSaldo.map((o) => (
              <option key={o.lote ?? SEM_LOTE} value={o.lote ?? SEM_LOTE}>
                {o.lote === null ? 'sem lote' : `lote ${o.lote}`} ({o.saldo})
              </option>
            ))}
          </select>
        </div>
      </div>
      <div className="flex gap-2">
        <Button type="button" variant="outline" size="sm" className="flex-1" onClick={() => setAberto(false)}>Cancelar</Button>
        <Button
          type="button" variant="destructive" size="sm" className="flex-1"
          disabled={desabilitado || !valido}
          onClick={() => { onEstornar(n, opcao.lote); setAberto(false); setTexto('1'); }}
        >
          Estornar {valido ? n : ''}
        </Button>
      </div>
    </div>
  );
}
