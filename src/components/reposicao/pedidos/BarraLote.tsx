import { Button } from '@/components/ui/button';
import { Checkbox } from '@/components/ui/checkbox';
import type { PedidoSugerido } from './types';

/** Seleção da fila: marcar todos, quantos estão marcados e o que saiu da lista enquanto se marcava. */
export function BarraLote({
  pedidos,
  marcados,
  onMarcarTodos,
  onLimpar,
  onRevisar,
}: {
  pedidos: readonly PedidoSugerido[];
  /** id → fornecedor de quando foi marcado: o motor troca os ids, e o nome é o que sobra para avisar. */
  marcados: ReadonlyMap<number, string>;
  onMarcarTodos: () => void;
  onLimpar: () => void;
  onRevisar: () => void;
}) {
  const pendentes = pedidos.filter((p) => p.status === 'pendente_aprovacao');
  const guardrail = pedidos.filter((p) => p.status === 'bloqueado_guardrail').length;
  const idsPendentes = new Set(pendentes.map((p) => p.id));
  const sairam = [...marcados].filter(([id]) => !idsPendentes.has(id));
  if (pendentes.length === 0 && marcados.size === 0) return null;

  const todos = pendentes.length > 0 && pendentes.every((p) => marcados.has(p.id));
  return (
    <div className="mb-3 space-y-1" data-testid="barra-lote">
      <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
        {pendentes.length > 0 && (
          <label className="inline-flex items-center gap-2 text-sm cursor-pointer">
            <Checkbox
              checked={todos ? true : marcados.size > 0 ? 'indeterminate' : false}
              onCheckedChange={() => (todos ? onLimpar() : onMarcarTodos())}
            />
            Marcar todos os pendentes ({pendentes.length})
          </label>
        )}
        {marcados.size > 0 && (
          <>
            <Button size="sm" onClick={onRevisar}>
              Revisar e aprovar {marcados.size}
            </Button>
            <Button size="sm" variant="ghost" onClick={onLimpar}>
              Limpar seleção
            </Button>
          </>
        )}
      </div>
      {guardrail > 0 && (
        <p className="text-xs text-muted-foreground">
          {guardrail === 1 ? '1 pedido bloqueado por guardrail fica' : `${guardrail} pedidos bloqueados por guardrail ficam`} fora do lote: abra e
          aprove um a um.
        </p>
      )}
      {sairam.length > 0 && (
        <p className="text-xs text-status-warning" role="status">
          {sairam.length === 1 ? '1 pedido marcado saiu' : `${sairam.length} pedidos marcados saíram`} da lista de pendentes ({sairam.map(([id, f]) => `${f} #${id}`).join(', ')}): o motor regerou a lista ou alguém já decidiu. O
          resumo confere de novo antes de aprovar.
        </p>
      )}
    </div>
  );
}
