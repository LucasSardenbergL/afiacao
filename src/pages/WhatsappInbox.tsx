import { useEffect, useMemo, useState } from 'react';
import { MessageCircle } from 'lucide-react';
import { useWhatsappConversa, useWhatsappConversations, useWhatsappThread, useLoadOlderWhatsappMessages } from '@/queries/useWhatsappInbox';
import { useWhatsappSla } from '@/queries/useWhatsappSla';
import { SlaBadge } from '@/components/whatsapp/SlaBadge';
import { ClienteDaConversa } from '@/components/whatsapp/ClienteDaConversa';
import { EnviosSemConfirmacao } from '@/components/whatsapp/EnviosSemConfirmacao';
import { useSendWhatsapp } from '@/hooks/useSendWhatsapp';
import { estaEnviando, idCanonico, recarregarAoRestaurar } from '@/lib/whatsapp/envio-pendente';
import { useAuth } from '@/contexts/AuthContext';
import { toast } from 'sonner';
import { isOptimisticMessage, THREAD_LIMIT } from '@/lib/whatsapp/thread-cache';
import { formatBrPhone } from '@/lib/phone';
import { useUrlState } from '@/hooks/useUrlState';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Skeleton } from '@/components/ui/skeleton';
import { EmptyState } from '@/components/EmptyState';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';

/**
 * Form de resposta com estado PRÓPRIO: digitar não re-renderiza a lista de
 * conversas (até 200 itens) nem a thread — antes o draft vivia na page e cada
 * tecla re-executava os dois maps. O draft limpa NO CLIQUE (a mensagem
 * otimista já apareceu na thread via useSendWhatsapp.onMutate); se algo der
 * errado, o texto fica no aviso acima do campo (EnviosSemConfirmacao).
 */
function ReplyForm({ conversationId }: { conversationId: string }) {
  const send = useSendWhatsapp(conversationId);
  const [draft, setDraft] = useState('');
  const usuarioId = useAuth().user?.id;
  const repetir = (t: string) => {
    // o mesmo texto redigitado no campo sairia outra vez depois da confirmação
    setDraft((atual) => (atual.trim() === t ? '' : atual));
    void send.enviar(t);
  };
  return (
    <>
      <EnviosSemConfirmacao conversationId={conversationId} onRepetir={repetir} onEditar={setDraft} campoVazio={!draft} />
      <form
        className="p-3 border-t flex gap-2"
        onSubmit={(e) => {
          e.preventDefault();
          const t = draft.trim();
          if (!t || !usuarioId) return;
          // Limpa sempre: deixar o texto no campo faria o 2º clique virar outro envio assim que o 1º terminasse.
          setDraft('');
          if (estaEnviando(usuarioId, conversationId, t)) {
            toast.info('Esta mensagem já está sendo enviada.');
            return;
          }
          void send.enviar(t);
        }}
      >
        <Input value={draft} onChange={(e) => setDraft(e.target.value)} placeholder="Responder…" autoFocus />
        <Button type="submit">Enviar</Button>
      </form>
    </>
  );
}

/**
 * Botão "carregar mensagens anteriores" no topo da thread. Só aparece quando
 * a janela está cheia (count >= THREAD_LIMIT = pode haver histórico); some ao
 * esgotar. Estado local — montar com key={conversationId} pra zerar na troca.
 * Scroll: navegadores com overflow-anchor (Chrome/Edge/Firefox) mantêm o
 * ponto de leitura no prepend; no Safari o scroll pode pular (aceito na v1 —
 * ação manual, o usuário acabou de clicar no topo).
 */
function LoadOlderButton({ conversationId, count }: { conversationId: string; count: number }) {
  const { loadOlder, isLoadingOlder, exhausted } = useLoadOlderWhatsappMessages(conversationId);
  if (exhausted || count < THREAD_LIMIT) return null;
  return (
    <div className="flex justify-center pb-1">
      <Button variant="ghost" size="sm" disabled={isLoadingOlder} onClick={() => void loadOlder()}>
        {isLoadingOlder ? 'Carregando…' : 'Carregar mensagens anteriores'}
      </Button>
    </div>
  );
}

const ConversationsSkeleton = () => (
  <div className="p-3 space-y-3">
    {[0, 1, 2, 3, 4].map((i) => (
      <div key={i} className="space-y-1.5">
        <Skeleton className="h-4 w-2/3" />
        <Skeleton className="h-3 w-1/3" />
      </div>
    ))}
  </div>
);

export default function WhatsappInbox() {
  useEffect(() => recarregarAoRestaurar(), []);
  const conversationsQuery = useWhatsappConversations();
  const conversations = conversationsQuery.data ?? [];
  // `useWhatsappSla` LANÇA (fetchWhatsappSla faz `throw new Error(res.error.message)`) —
  // quem convertia a falha em vazio era o `= []` DESTE binding. Com o Map vazio o
  // <SlaBadge> sumia de TODAS as linhas e a lista ficava completa e sem nenhum sinal:
  // a leitura natural é "ninguém estourando SLA", sobre um relógio de 15/30 min.
  const slaQuery = useWhatsappSla();
  const slaRows = slaQuery.data ?? [];
  const estadoSla = estadoDeLeitura(slaQuery);
  const slaByConv = useMemo(
    () => new Map(slaRows.map((r) => [r.conversation_id, r])),
    [slaRows],
  );
  // Conversa ativa na URL (?conversa=) — deep-link do CTA "Responder" da fila
  // do Meu Dia (PR-2 do Canal WhatsApp) e sobrevive a F5 (convenção useUrlState).
  const [urlState, setUrlState] = useUrlState({ conversa: '' });
  const activeId = idCanonico(urlState.conversa) || undefined;
  const setActiveId = (id: string) => setUrlState({ conversa: id });
  const threadQuery = useWhatsappThread(activeId);
  const messages = threadQuery.data ?? [];
  const naLista = conversations.find((c) => c.id === activeId);
  const avulsa = useWhatsappConversa(activeId, !conversationsQuery.isLoading && !naLista);
  const ativa = naLista ?? avulsa.data;

  return (
    <div className="flex h-[calc(100dvh-theme(spacing.topo-conteudo)-2rem-env(safe-area-inset-bottom))] lg:h-[calc(100dvh-theme(spacing.topo-conteudo)-3rem-env(safe-area-inset-bottom))]">
      <aside className="w-80 border-r overflow-y-auto">
        {naoConsegui(estadoSla) && (
          <div className="p-3 pb-0">
            <AvisoLeituraFalhou
              oque="o tempo de espera (SLA) das conversas"
              estado={estadoSla}
              testId="aviso-sla-whatsapp"
              className="mb-0"
            />
          </div>
        )}
        {conversationsQuery.isLoading ? (
          // Loading ≠ vazio: o "Sem conversas" durante o fetch escondia
          // cliente esperando resposta (SLA de 15/30min em jogo).
          <ConversationsSkeleton />
        ) : conversationsQuery.isError ? (
          <EmptyState tone="operational" icon={MessageCircle} title="Não consegui carregar"
            description="Falha ao buscar as conversas — não significa que não há clientes esperando."
            actionLabel="Tentar de novo" onAction={() => conversationsQuery.refetch()} />
        ) : conversations.length === 0 ? (
          <EmptyState tone="operational" icon={MessageCircle} title="Sem conversas"
            description="As conversas aparecem quando um cliente responde." />
        ) : conversations.map((c) => {
          const sla = slaByConv.get(c.id);
          return (
            <button key={c.id} onClick={() => setActiveId(c.id)}
              className={`block w-full text-left p-3 border-b hover:bg-muted ${activeId === c.id ? 'bg-muted' : ''}`}>
              <div className="flex items-center justify-between gap-2">
                <div className="font-medium truncate">{c.contact_name ?? formatBrPhone(c.phone_e164)}</div>
                {sla && <SlaBadge minutos={sla.minutos_uteis_aguardando} nivel={sla.nivel} />}
              </div>
              <div className="text-xs text-muted-foreground">{c.status}{c.customer_user_id ? '' : ' · sem cliente'}</div>
            </button>
          );
        })}
      </aside>
      <main className="flex-1 flex flex-col">
        {!activeId ? (
          <EmptyState tone="operational" icon={MessageCircle} title="Selecione uma conversa" description="" />
        ) : (
          <>
            {!naLista && avulsa.isError && (
              <div className="px-4 py-2 border-b text-sm text-status-error" role="alert">
                Não consegui conferir o cliente desta conversa.{' '}
                <Button variant="link" size="sm" onClick={() => void avulsa.refetch()}>Tentar de novo</Button>
              </div>
            )}
            {ativa && <ClienteDaConversa key={ativa.id} conversaId={ativa.id} clienteId={ativa.customer_user_id}
              onAbrirConversa={setActiveId} />}
            <div className="flex-1 overflow-y-auto p-4 space-y-2">
              {threadQuery.isError ? (
                <EmptyState tone="operational" icon={MessageCircle} title="Não consegui carregar a conversa"
                  description="" actionLabel="Tentar de novo" onAction={() => threadQuery.refetch()} />
              ) : (
                <>
                  <LoadOlderButton key={activeId} conversationId={activeId} count={messages.length} />
                  {messages.map((m) => (
                    <div
                      key={m.id}
                      className={`max-w-[70%] rounded p-2 text-sm ${m.direction === 'out' ? 'ml-auto bg-primary text-primary-foreground' : 'bg-muted'} ${isOptimisticMessage(m) ? 'opacity-60' : ''}`}
                    >
                      {m.type === 'text' ? m.body : `[${m.type}]`}
                    </div>
                  ))}
                </>
              )}
            </div>
            {/* key por conversa: troca de conversa zera o draft */}
            <ReplyForm key={activeId} conversationId={activeId} />
          </>
        )}
      </main>
    </div>
  );
}
