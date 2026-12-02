import { useState } from 'react';
import { Bell, BellOff, BellRing } from 'lucide-react';
import { toast } from 'sonner';
import { DropdownMenuItem } from '@/components/ui/dropdown-menu';
import { track } from '@/lib/analytics';
import { usePushSubscription } from '@/hooks/usePushSubscription';
import { descreverPushNoMenu } from '@/lib/push/estadoMenu';

/**
 * Item fixo do menu da conta: estado do push neste aparelho e, quando dá, o botão de ativar.
 * Ao contrário do card de /meu-dia, nunca some — é o lugar permanente para ativar.
 */
export function NotificacoesDoMenu() {
  const { status, ativar } = usePushSubscription();
  const [ativando, setAtivando] = useState(false);
  const e = descreverPushNoMenu(status);
  const Icone = status === 'ativo' ? BellRing : e.podeAtivar || status === 'carregando' ? Bell : BellOff;

  const onSelect = async (ev: Event) => {
    if (!e.podeAtivar || ativando) {
      ev.preventDefault();
      return;
    }
    ev.preventDefault();
    setAtivando(true);
    track('push.ativar_pelo_menu');
    const ok = await ativar();
    setAtivando(false);
    if (ok) toast.success('Notificações ativadas neste aparelho');
    else toast.error('Não foi possível ativar', { description: 'Verifique a permissão de notificações do navegador.' });
  };

  return (
    <DropdownMenuItem onSelect={onSelect} disabled={status === 'carregando'} className="items-start">
      <Icone className="mr-2 mt-0.5 h-4 w-4 shrink-0" />
      <span className="flex flex-col">
        <span>{ativando ? 'Ativando…' : e.rotulo}</span>
        {e.detalhe && <span className="text-[11px] text-muted-foreground">{e.detalhe}</span>}
      </span>
    </DropdownMenuItem>
  );
}
