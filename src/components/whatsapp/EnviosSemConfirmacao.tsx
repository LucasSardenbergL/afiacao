import { useSyncExternalStore } from 'react';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { assinarEnvios, lerEnvios, removerEnvio, type SituacaoEnvio } from '@/lib/whatsapp/envio-pendente';

const AVISOS: Record<Exclude<SituacaoEnvio, 'enviando'>, string> = {
  sem_resposta: 'Ainda não sabemos se esta mensagem saiu. Ao conferir: se já saiu, não sai outra vez; se não saiu, é enviada agora.',
  incerto: 'Não há como saber se esta mensagem chegou. Confira com o cliente antes de escrever de novo; este mesmo texto não será reenviado.',
  sem_historico: 'Esta mensagem foi enviada, mas não ficou registrada na conversa. Não envie de novo.',
  nao_enviado: 'Esta mensagem não foi enviada.',
};

/**
 * Mensagens que pedem atenção. Fica acima do campo de resposta até alguém resolver: um toast some em segundos, e a
 * vendedora reenviaria achando que não saiu. Enquanto não há desfecho não existe botão de dispensar, porque
 * dispensar jogaria fora a chave que impede o segundo envio.
 */
export function EnviosSemConfirmacao({ conversationId, onRepetir, onEditar, campoVazio }: {
  conversationId: string;
  onRepetir: (texto: string) => void;
  onEditar: (texto: string) => void;
  campoVazio: boolean;
}) {
  const { user } = useAuth();
  const envios = useSyncExternalStore(assinarEnvios, lerEnvios)
    .filter((e) => e.usuarioId === user?.id && e.conversationId === conversationId);
  return (
    <div role="status">
      {envios.map((e) => e.situacao !== 'enviando' && (
        <div key={e.chave} className="border-t p-3 space-y-1 text-sm">
          <div className={e.situacao === 'nao_enviado' ? 'text-status-error' : 'text-status-warning'}>{AVISOS[e.situacao]}</div>
          <div className="whitespace-pre-wrap break-words text-muted-foreground">{e.texto}</div>
          <div className="flex gap-2">
            {e.situacao === 'sem_resposta' && (
              <Button type="button" variant="outline" size="sm" onClick={() => onRepetir(e.texto)}>Conferir ou enviar</Button>
            )}
            {e.situacao === 'nao_enviado' && (
              <Button type="button" variant="outline" size="sm" disabled={!campoVazio}
                onClick={() => { onEditar(e.texto); removerEnvio(e.chave); }}>Voltar para o campo</Button>
            )}
            {e.situacao !== 'sem_resposta' && (
              <Button type="button" variant="ghost" size="sm" onClick={() => removerEnvio(e.chave)}>
                {e.situacao === 'nao_enviado' ? 'Descartar' : 'Entendi'}
              </Button>
            )}
          </div>
        </div>
      ))}
    </div>
  );
}
