import { useState } from 'react';
import { BellRing } from 'lucide-react';
import { Button } from '@/components/ui/button';
import {
  destravarAudio, pedirPermissaoNotificacao, permissaoNotificacao, type PermissaoAviso,
} from '@/lib/call/toque-entrante';

/**
 * F1 (PR 4.3): pede a permissão de notificação do sistema NUM CLIQUE — nunca no boot (o navegador ignora
 * ou penaliza o pedido sem gesto). O mesmo clique destrava o áudio do toque. Concedida → some; negada →
 * diz onde reativar (o navegador não deixa pedir de novo). Lente "Ver como": não aparece.
 */
export function AvisoChamadaBotao({ bloqueado }: { bloqueado?: boolean }) {
  const [permissao, setPermissao] = useState<PermissaoAviso>(() => permissaoNotificacao());

  if (bloqueado || permissao === 'granted' || permissao === 'indisponivel') return null;

  if (permissao === 'denied') {
    return (
      <span className="text-2xs text-muted-foreground">
        Avisos bloqueados no navegador — libere as notificações do site para ser avisada de chamadas.
      </span>
    );
  }

  return (
    <Button
      variant="outline"
      size="sm"
      className="gap-1.5"
      onClick={async () => {
        destravarAudio();
        setPermissao(await pedirPermissaoNotificacao());
      }}
    >
      <BellRing className="w-3.5 h-3.5" />
      Avisar chamadas
    </Button>
  );
}
