import type { ReactNode } from 'react';
import { AlertTriangle, Eye } from 'lucide-react';
import { plural } from '@/lib/agentePedido/rotulos';
import type { FilaAgentePedido } from '@/lib/agentePedido/tipos';

export function FaixaSombra() {
  return (
    <p className="flex items-center gap-2 rounded-md border border-border bg-muted px-3 py-2 text-sm">
      <Eye className="h-4 w-4 shrink-0 text-status-info" aria-hidden />
      Modo sombra: o agente só lê. Nada daqui vai ao Omie.
    </p>
  );
}

const Aviso = ({ children }: { children: ReactNode }) => (
  <p role="status" className="flex items-center gap-2 text-sm text-status-warning">
    <AlertTriangle className="h-4 w-4 shrink-0" aria-hidden />
    <span>{children}</span>
  </p>
);

export function AvisosDaFila({ fila }: { fila: FilaAgentePedido }) {
  const desligado = fila.nao_lidas_enquanto_desligado;
  return (
    <div className="space-y-1.5">
      {!fila.config.ativo && <Aviso>Agente desligado: as mensagens novas não estão sendo lidas.</Aviso>}
      {fila.sem_destino > 0 && <Aviso>{plural(fila.sem_destino, 'mensagem ainda não lida', 'mensagens ainda não lidas')} pelo agente.</Aviso>}
      {fila.paradas > 0 && <Aviso>{plural(fila.paradas, 'conversa esperando leitura', 'conversas esperando leitura')} há mais tempo que o normal.</Aviso>}
      {desligado > 0 && (
        <Aviso>{plural(desligado, 'mensagem chegou', 'mensagens chegaram')} com o agente desligado e ele não vai ler.</Aviso>
      )}
      {fila.total > fila.entradas.length && <Aviso>Mostrando {fila.entradas.length} de {fila.total}.</Aviso>}
    </div>
  );
}

/** O que o agente tirou da fila, para a equipe conferir se ele não perdeu pedido. */
export function ForaDaFila({ fila }: { fila: FilaAgentePedido }) {
  const { antigas, nao_pedido_de_cliente: naoPedido, nao_pedido_de_cliente_total: comCliente, nao_pedido_sem_cliente: semCliente } = fila;
  if (antigas.total === 0 && comCliente === 0 && semCliente === 0) return null;
  return (
    <section className="space-y-2">
      {(comCliente > 0 || semCliente > 0) && (
        <details className="rounded-md border border-border px-3 py-2">
          <summary className="cursor-pointer text-sm">
            O agente achou que não é pedido ({comCliente + semCliente})
          </summary>
          <ul className="mt-2 divide-y divide-border">
            {naoPedido.map((n) => (
              <li key={n.id} className="py-2 text-sm break-words">
                <span className="font-medium">{n.cliente ?? `Telefone final ${n.telefone_final}`}</span>
                <span className="text-muted-foreground"> {n.texto ?? 'sem texto'}</span>
              </li>
            ))}
          </ul>
          {comCliente > naoPedido.length && (
            <p className="mt-2 text-xs text-muted-foreground">Mostrando os {naoPedido.length} mais recentes de {comCliente}.</p>
          )}
          {semCliente > 0 && (
            <p className="mt-2 text-xs text-muted-foreground">
              {plural(semCliente, 'conversa', 'conversas')} de telefone sem cliente no cadastro. Pode ser cliente novo: confira no WhatsApp.
            </p>
          )}
        </details>
      )}
      {antigas.total > 0 && (
        <details className="rounded-md border border-border px-3 py-2">
          <summary className="cursor-pointer text-sm">Mensagem antiga, veja ({antigas.total})</summary>
          <ul className="mt-2 divide-y divide-border">
            {antigas.por_telefone.map((a, i) => (
              <li key={`${a.telefone_final}-${i}`} className="flex justify-between gap-3 py-2 text-sm">
                <span className="min-w-0 break-words">{a.cliente ?? `Telefone final ${a.telefone_final}`}</span>
                <span className="shrink-0 text-muted-foreground">{plural(a.mensagens, 'mensagem', 'mensagens')}</span>
              </li>
            ))}
          </ul>
        </details>
      )}
    </section>
  );
}
