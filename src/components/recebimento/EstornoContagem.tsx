import { useState } from 'react';
import { RotateCw, Undo2 } from 'lucide-react';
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
  /** Saldos por lote ainda não confirmados pelo banco: não se escolhe grupo sobre número provisório. */
  carregando: boolean;
  desabilitado: boolean;
  /** Estorno já enviado sem resposta conhecida: só ele pode ser reenviado (mesmo evento). */
  pendente: { quantidade: number; lote: string | null } | null;
  onEstornar: (quantidade: number, lote: string | null) => void;
  onReenviarPendente: () => void;
}

// Chaves DISJUNTAS para o <select>: um lote real nunca colide com o grupo sem lote (Codex review P2 — o
// sentinela antigo `__sem_lote__` era um lote aceitável pelo banco).
const chaveDe = (o: { lote: string | null }) => (o.lote === null ? 'sem' : `lote:${o.lote}`);
const rotuloDe = (lote: string | null) => (lote === null ? 'sem lote' : `lote ${lote}`);

/**
 * Estorno = evento de quantidade NEGATIVA no mesmo lote (Recebimento 1.2). O banco recusa saldo negativo
 * por lote (REC30); aqui só se oferece o que tem saldo. Só online (quem chama confere): um estorno recusado
 * na fila poderia ser aceito depois e consumir uma contagem posterior.
 *
 * A escolha do grupo é EXPLÍCITA: se o grupo escolhido some (saldo zerado por outro coletor), a tela pede
 * nova escolha em vez de cair no primeiro que sobrou (Codex review P1 — o estorno saía de outro lote).
 */
export function EstornoContagem({ opcoes, carregando, desabilitado, pendente, onEstornar, onReenviarPendente }: Props) {
  const comSaldo = opcoes.filter((o) => o.saldo > 0);
  const [aberto, setAberto] = useState(false);
  const [texto, setTexto] = useState('1');
  const [escolha, setEscolha] = useState<string>(comSaldo.length === 1 ? chaveDe(comSaldo[0]) : '');

  if (pendente) {
    return (
      <div className="space-y-2 rounded-md border border-status-warning p-3" data-testid="estorno-pendente">
        <p className="text-xs text-status-warning">
          Estorno de {pendente.quantidade} ({rotuloDe(pendente.lote)}) sem confirmação do banco. Reenviar é seguro: conta uma vez só.
        </p>
        <Button type="button" variant="outline" size="sm" className="w-full" onClick={onReenviarPendente} disabled={desabilitado}>
          <RotateCw className="h-3 w-3 mr-1" /> Reenviar estorno
        </Button>
      </div>
    );
  }
  if (comSaldo.length === 0) return null;

  const opcao = comSaldo.find((o) => chaveDe(o) === escolha);
  const escolhaSumiu = escolha !== '' && !opcao;
  const n = /^\d+$/.test(texto.trim()) ? Number(texto.trim()) : NaN;
  const valido = !carregando && opcao !== undefined && Number.isSafeInteger(n) && n > 0 && n <= opcao.saldo;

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
            id="estorno-lote" value={opcao ? escolha : ''} onChange={(e) => setEscolha(e.target.value)}
            disabled={carregando}
            className="h-10 w-full rounded-md border border-input bg-background px-2 text-sm"
          >
            <option value="" disabled>escolha</option>
            {comSaldo.map((o) => (
              <option key={chaveDe(o)} value={chaveDe(o)}>
                {rotuloDe(o.lote)} ({o.saldo})
              </option>
            ))}
          </select>
        </div>
      </div>
      {carregando && <p className="text-xs text-muted-foreground">Conferindo os saldos por lote…</p>}
      {escolhaSumiu && <p className="text-xs text-status-warning">O grupo escolhido não tem mais saldo. Escolha de novo.</p>}
      <div className="flex gap-2">
        <Button type="button" variant="outline" size="sm" className="flex-1" onClick={() => setAberto(false)}>Cancelar</Button>
        <Button
          type="button" variant="destructive" size="sm" className="flex-1"
          disabled={desabilitado || !valido}
          onClick={() => {
            if (!opcao) return;
            onEstornar(n, opcao.lote);
            setAberto(false);
            setTexto('1');
          }}
        >
          Estornar {valido ? n : ''}
        </Button>
      </div>
    </div>
  );
}
