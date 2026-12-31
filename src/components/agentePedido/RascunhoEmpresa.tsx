import { cn } from '@/lib/utils';
import { tituloRascunho } from '@/lib/agentePedido/rotulos';
import type { RascunhoFila } from '@/lib/agentePedido/tipos';
import { LinhaRascunho } from './LinhaRascunho';

const ESTADO: Partial<Record<RascunhoFila['estado'], string>> = {
  retirado: 'retirado: o cliente mudou o pedido',
  expirado: 'expirado',
};

export function RascunhoEmpresa({ rascunho }: { rascunho: RascunhoFila }) {
  const estado = ESTADO[rascunho.estado];
  return (
    <section className={cn('rounded-md border border-border px-3 py-2', estado && 'opacity-60')}>
      <h3 className="text-sm font-medium">
        {tituloRascunho(rascunho.empresa)}
        {estado && <span className="ml-2 text-xs font-normal text-muted-foreground">{estado}</span>}
      </h3>
      {rascunho.linhas.length === 0 && !estado && <p className="py-2 text-sm text-status-warning">Sem itens nesta leitura, veja a mensagem</p>}
      {rascunho.linhas.length > 0 && (
        <ul className="divide-y divide-border">
          {rascunho.linhas.map((l) => <LinhaRascunho key={l.id} linha={l} />)}
        </ul>
      )}
    </section>
  );
}
