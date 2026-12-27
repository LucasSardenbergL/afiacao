import { cn } from '@/lib/utils';
import { nomeEmpresa, textoPendencia, textoQuantidade } from '@/lib/agentePedido/rotulos';
import type { LinhaRascunhoFila, LinhaSemEmpresaFila } from '@/lib/agentePedido/tipos';

const Trecho = ({ texto }: { texto: string | null }) =>
  texto ? <p className="text-xs text-muted-foreground break-words">“{texto}”</p> : null;

export function LinhaRascunho({ linha }: { linha: LinhaRascunhoFila }) {
  return (
    <li className="flex items-start justify-between gap-3 py-2">
      <div className="min-w-0">
        <p className="text-sm break-words">
          {linha.codigo && <span className="font-mono text-xs text-muted-foreground mr-1.5">{linha.codigo}</span>}
          {linha.descricao ?? 'Item sem descrição no cadastro'}
        </p>
        <Trecho texto={linha.trecho} />
      </div>
      <span className={cn('shrink-0 max-w-[45%] text-right text-sm tabular-nums', linha.quantidade === null && 'text-status-warning')}>
        {textoQuantidade(linha)}
      </span>
    </li>
  );
}

/** Linha que ainda não é de nenhuma empresa: o banco não decide quando há dúvida. */
export function LinhaSemEmpresa({ linha }: { linha: LinhaSemEmpresaFila }) {
  return (
    <li className="py-2 space-y-1">
      <div className="flex items-start justify-between gap-3">
        <p className="text-sm text-status-warning">{textoPendencia(linha)}</p>
        <span className={cn('shrink-0 max-w-[45%] text-right text-sm tabular-nums', linha.quantidade === null && 'text-status-warning')}>
          {textoQuantidade(linha)}
        </span>
      </div>
      <Trecho texto={linha.trecho} />
      {linha.candidatos.length > 0 && (
        <ul className="text-xs text-muted-foreground space-y-0.5">
          {linha.candidatos.map((c, i) => (
            <li key={`${c.empresa}-${c.codigo}-${i}`} className="break-words">
              {nomeEmpresa(c.empresa)}: {c.codigo} {c.descricao}
            </li>
          ))}
        </ul>
      )}
    </li>
  );
}
