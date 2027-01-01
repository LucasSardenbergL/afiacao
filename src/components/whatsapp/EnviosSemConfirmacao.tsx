import { useSyncExternalStore } from 'react';
import { Button } from '@/components/ui/button';
import { assinarEnvios, lerEnvios, removerEnvio } from '@/lib/whatsapp/envio-pendente';

/**
 * Mensagens que podem ou não ter chegado ao cliente. Fica acima do campo de resposta até alguém resolver:
 * um toast some em segundos, e a vendedora reenviaria achando que não saiu.
 */
export function EnviosSemConfirmacao({ conversationId, onRepetir }: {
  conversationId: string;
  onRepetir: (texto: string) => void;
}) {
  const envios = useSyncExternalStore(assinarEnvios, lerEnvios)
    .filter((e) => e.conversationId === conversationId && e.situacao !== 'enviando');
  if (envios.length === 0) return null;
  return (
    <div role="status" className="border-t p-3 space-y-2 text-sm">
      {envios.map((e) => (
        <div key={e.chave} className="space-y-1">
          <div className="text-status-warning">
            {e.situacao === 'incerto'
              ? 'Não sabemos se esta mensagem chegou. Confira com o cliente antes de escrever de novo; este mesmo texto não será reenviado.'
              : 'Sem resposta do servidor. Pode tentar de novo por aqui: se a mensagem já saiu, ela não sai outra vez.'}
          </div>
          <div className="whitespace-pre-wrap break-words text-muted-foreground">{e.texto}</div>
          {e.situacao === 'incerto'
            ? <Button type="button" variant="ghost" size="sm" onClick={() => removerEnvio(e.chave)}>Já conferi</Button>
            : <Button type="button" variant="outline" size="sm" onClick={() => onRepetir(e.texto)}>Tentar de novo</Button>}
        </div>
      ))}
    </div>
  );
}
