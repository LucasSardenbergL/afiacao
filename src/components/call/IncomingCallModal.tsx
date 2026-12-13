import { useEffect, useState } from 'react';
import { useWebRTCCallContextOptional } from '@/contexts/webrtc-call-context';
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
  DialogDescription,
} from '@/components/ui/dialog';
import { Button } from '@/components/ui/button';
import { Switch } from '@/components/ui/switch';
import { Phone, PhoneOff, Loader2 } from 'lucide-react';
import { formatBrPhone } from '@/lib/phone';
import { supabase } from '@/integrations/supabase/client';
import { resolveCustomerByPhone } from '@/lib/call-session/resolve-customer';
import { classificarRealceDono, type RealceDono } from '@/lib/call-session/owner-highlight';
import { useAuth } from '@/contexts/AuthContext';

// Label amigável pra cargo (PR-CONTACTS) — mantido inline pra evitar dep direta de types
const CARGO_FRIENDLY: Record<string, string> = {
  dono: 'Dono',
  socio: 'Sócio',
  gerente: 'Gerente',
  comprador: 'Comprador',
  secretaria: 'Secretaria',
  aplicador: 'Aplicador',
  tecnico: 'Técnico',
  outro: 'Outro',
};

/**
 * Modal centralizado que aparece quando uma chamada inbound chega no ramal SIP
 * do vendedor (PR-INBOUND-CALLS).
 *
 * Identifica cliente automaticamente via match de telefone em profiles.
 * Frente 1 degradada: destaca se o cliente é da carteira do vendedor logado
 * (⭐ "seu cliente") vs de outra ("cliente da Regina") vs sem dono — via wa_owner_efetivo
 * (dono efetivo, considera cobertura de férias). Como todas as vendas tocam juntas
 * (ring-all no Nvoip), o realce direciona socialmente sem owner-first "duro".
 *
 * Vendedor clica Atender → mesmo fluxo de áudio do outbound:
 * - rawMic + preroll LGPD da Sara mixado
 * - transcript Deepgram + copilot SPIN automáticos
 * - persistência em farmer_calls automática
 */
export function IncomingCallModal() {
  const ctx = useWebRTCCallContextOptional();
  const incomingCall = ctx?.incomingCall ?? null;
  const acceptIncoming = ctx?.acceptIncoming;
  const rejectIncoming = ctx?.rejectIncoming;
  const { user } = useAuth();
  const [resolvedCompany, setResolvedCompany] = useState<string | null>(null);
  const [contactName, setContactName] = useState<string | null>(null);
  const [contactCargo, setContactCargo] = useState<string | null>(null);
  const [accepting, setAccepting] = useState(false);
  const [realce, setRealce] = useState<RealceDono>('desconhecido');
  const [donoNome, setDonoNome] = useState<string | null>(null);
  // Aviso LGPD + transcrição: null = a vendedora não mexeu → a regra automática do contexto decide
  // (cliente identificado grava, desconhecido não). Mexeu → o valor dela vai como forceRecord.
  const [gravarEscolha, setGravarEscolha] = useState<boolean | null>(null);

  // Tenta identificar cliente + contato pelo telefone, e o dono efetivo (realce)
  useEffect(() => {
    // Zera SEMPRE no início, não só quando a chamada some: uma chamada pode
    // substituir outra direto (sem passar por incomingCall=null) e, se a busca
    // do novo dono falhar, o nome do dono ANTERIOR ficaria na tela — afirmando
    // "cliente da Regina" sobre a chamada errada.
    setResolvedCompany(null);
    setContactName(null);
    setContactCargo(null);
    setRealce('desconhecido');
    setDonoNome(null);
    setGravarEscolha(null);
    if (!incomingCall) return;
    let cancelled = false;
    (async () => {
      try {
        const resolved = await resolveCustomerByPhone(incomingCall.phone);
        if (cancelled) return;
        // PR-CONTACTS: contactName + cargo vêm direto se identificou via customer_contacts
        if (resolved.contactName) setContactName(resolved.contactName);
        if (resolved.contactCargo) setContactCargo(resolved.contactCargo);
        if (!resolved.customerUserId) {
          if (!cancelled) setRealce('desconhecido');
          return;
        }

        const { data } = await supabase.from('profiles')
          .select('name, razao_social')
          .eq('user_id', resolved.customerUserId)
          .maybeSingle();
        if (!cancelled && data) {
          setResolvedCompany(data.razao_social || data.name);
        }

        // Frente 1 degradada: dono efetivo (com cobertura de férias) → realça meu/outro/sem-dono
        const { data: ownerId, error: ownerErr } = await supabase.rpc('wa_owner_efetivo', { p_customer: resolved.customerUserId });
        if (cancelled) return;
        // ⚠️ supabase-js NÃO lança em erro de RPC — devolve {data,error} (lição #1387).
        // O catch abaixo não cobre 42501/timeout/RAISE. Sem checar `error`, uma FALHA
        // viraria data=null e seria classificada como 'sem_dono' — afirmar "não tem
        // dono" sobre cliente que tem. Erro ≠ ausência: degrada p/ 'desconhecido'.
        if (ownerErr) {
          setRealce('desconhecido');
          return;
        }
        const owner = (ownerId as string | null) ?? null;
        setRealce(classificarRealceDono({ ownerUserId: owner, currentUserId: user?.id ?? null, customerUserId: resolved.customerUserId }));
        if (owner && owner !== user?.id) {
          const { data: dono } = await supabase.from('profiles').select('name').eq('user_id', owner).maybeSingle();
          if (!cancelled && dono?.name) setDonoNome(dono.name);
        }
      } catch {
        // ignore — modal mostra só telefone (degradação honesta: realce fica 'desconhecido')
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [incomingCall, user?.id]);

  if (!incomingCall) return null;

  // Hierarquia de exibição:
  // 1. Nome do contato + cargo (se identificado via customer_contacts) — PR-CONTACTS
  // 2. Razão social da empresa (se cliente identificado em profiles)
  // 3. Display name do SIP FROM
  // 4. Telefone formatado
  const primaryLabel = contactName ?? resolvedCompany ?? incomingCall.displayName ?? formatBrPhone(incomingCall.phone);
  const secondaryLabel = contactName && resolvedCompany ? resolvedCompany : null;
  const cargoLabel = contactCargo ? CARGO_FRIENDLY[contactCargo] ?? contactCargo : null;
  // Espelha a regra automática na tela (identificado → grava). É só o default exibido: quem decide
  // sem escolha explícita é o contexto, com o reconhecimento dele.
  const identificado = !!(contactName || resolvedCompany);

  const handleAccept = async () => {
    setAccepting(true);
    try {
      await acceptIncoming?.(gravarEscolha === null ? undefined : { forceRecord: gravarEscolha });
    } finally {
      setAccepting(false);
    }
  };

  return (
    // C8: Esc, clique fora e "fechar" NÃO recusam — antes o onOpenChange(false) do Esc chamava o reject e
    // a vendedora derrubava a chamada sem querer. Só o botão "Rejeitar" recusa; o modal sai sozinho quando
    // a chamada sai do slot (atendida, recusada, desistência).
    <Dialog open={true}>
      <DialogContent
        className="max-w-md text-center"
        ocultarFechar
        onPointerDownOutside={(e) => e.preventDefault()}
        onEscapeKeyDown={(e) => e.preventDefault()}
      >
        <DialogHeader>
          <DialogTitle className="flex items-center justify-center gap-2 text-base">
            <Phone className="w-4 h-4 animate-pulse text-status-success" />
            Chamada entrando
          </DialogTitle>
          <DialogDescription className="space-y-2 pt-4">
            {realce === 'meu' && (
              <span className="block rounded-md bg-status-success-bg px-3 py-1.5 text-sm font-semibold text-status-success">
                ⭐ Seu cliente — atenda
              </span>
            )}
            {realce === 'outro' && (
              <span className="block rounded-md bg-muted px-3 py-1.5 text-xs text-muted-foreground">
                Cliente {donoNome ? `da ${donoNome}` : 'de outra carteira'}
              </span>
            )}
            <span className="block text-2xl font-semibold text-foreground">
              {primaryLabel}
              {cargoLabel && (
                <span className="ml-2 text-sm font-normal text-muted-foreground">
                  ({cargoLabel})
                </span>
              )}
            </span>
            {secondaryLabel && (
              <span className="block text-xs text-foreground/70">{secondaryLabel}</span>
            )}
            {(contactName || resolvedCompany) && (
              <span className="block text-xs text-muted-foreground">
                {formatBrPhone(incomingCall.phone)}
              </span>
            )}
            {!contactName && !resolvedCompany && (
              <span className="block text-2xs text-status-warning">
                Cliente não identificado — após atender, cadastre novo prospect
              </span>
            )}
          </DialogDescription>
        </DialogHeader>

        <div className="flex items-center justify-center gap-2 pt-2 text-xs">
          <span className="text-muted-foreground">Aviso e transcrição</span>
          <Switch
            checked={gravarEscolha ?? identificado}
            onCheckedChange={setGravarEscolha}
            disabled={accepting}
            aria-label="Aviso e transcrição da chamada"
          />
        </div>

        <div className="flex items-center justify-center gap-3 pt-2">
          <Button
            variant="outline"
            size="lg"
            className="gap-2 border-status-error text-status-error hover:bg-status-error-bg"
            onClick={rejectIncoming}
            disabled={accepting}
          >
            <PhoneOff className="w-4 h-4" />
            Rejeitar
          </Button>
          <Button
            size="lg"
            className="gap-2 bg-status-success hover:bg-status-success/90"
            onClick={handleAccept}
            disabled={accepting}
          >
            {accepting ? (
              <Loader2 className="w-4 h-4 animate-spin" />
            ) : (
              <Phone className="w-4 h-4" />
            )}
            Atender
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  );
}
