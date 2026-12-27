import { cn } from '@/lib/utils';
import { Card } from '@/components/ui/card';
import { dataHora, nomeEntrada, situacaoEntrada, textoMensagem, TOM_CLASSE } from '@/lib/agentePedido/rotulos';
import type { EntradaFila } from '@/lib/agentePedido/tipos';
import { LinhaSemEmpresa } from './LinhaRascunho';
import { RascunhoEmpresa } from './RascunhoEmpresa';

export function EntradaCartao({ entrada }: { entrada: EntradaFila }) {
  const s = situacaoEntrada(entrada);
  const temItens = entrada.rascunhos.length > 0 || entrada.sem_empresa.length > 0;
  return (
    <Card className="p-4 space-y-3">
      <header className="flex flex-wrap items-start justify-between gap-x-4 gap-y-1">
        <div className="min-w-0">
          <h2 className="text-sm font-semibold break-words">{nomeEntrada(entrada)}</h2>
          <p className="text-xs text-muted-foreground">
            {dataHora(entrada.primeira_mensagem_em)} · final {entrada.telefone_final}
            {!entrada.cliente && ' · cliente não identificado'}
            {entrada.cliente?.origem === 'escolha_equipe' &&
              ` · cliente escolhido pela equipe${entrada.cliente.escolhido_em ? ` em ${dataHora(entrada.cliente.escolhido_em)}` : ''}`}
          </p>
        </div>
        <div className="sm:text-right">
          <p className={cn('text-sm font-medium', TOM_CLASSE[s.tom])}>{s.texto}</p>
          {s.detalhe && <p className="text-xs text-muted-foreground">{s.detalhe}</p>}
        </div>
      </header>

      <div className={cn('grid gap-3', temItens && 'md:grid-cols-2')}>
        <section aria-label="O que o cliente mandou" className="space-y-1.5 min-w-0">
          {entrada.mensagens.length === 0 && <p className="text-sm text-muted-foreground">Sem mensagens para mostrar.</p>}
          {entrada.mensagens.map((m) => (
            <p key={m.id} className="rounded-md bg-muted px-3 py-2 text-sm whitespace-pre-wrap break-words">{textoMensagem(m)}</p>
          ))}
        </section>
        {temItens && (
          <section aria-label="O que o agente entendeu" className="space-y-2 min-w-0">
            {entrada.rascunhos.map((r) => <RascunhoEmpresa key={r.empresa} rascunho={r} />)}
            {entrada.sem_empresa.length > 0 && (
              <div className="rounded-md border border-border px-3 py-2">
                <h3 className="text-sm font-medium">Falta decidir</h3>
                <ul className="divide-y divide-border">
                  {entrada.sem_empresa.map((l) => <LinhaSemEmpresa key={l.id} linha={l} />)}
                </ul>
              </div>
            )}
          </section>
        )}
      </div>
    </Card>
  );
}
