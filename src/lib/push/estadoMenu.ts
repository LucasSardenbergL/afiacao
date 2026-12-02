// Como o item fixo "Notificações" do menu da conta descreve o estado do push NESTE aparelho.
// Existe porque o card de opt-in (/meu-dia) some para sempre quando é dispensado ou a permissão é negada,
// e em 2026-12-02 a tabela push_subscriptions tinha 0 linhas: ninguém achava onde ativar.
import type { PushStatus } from '@/hooks/usePushSubscription';

interface EstadoMenuPush {
  /** linha principal do item */
  rotulo: string;
  /** explicação curta abaixo, ou null */
  detalhe: string | null;
  /** o clique pede a permissão e grava a inscrição */
  podeAtivar: boolean;
}

export function descreverPushNoMenu(status: PushStatus): EstadoMenuPush {
  switch (status) {
    case 'ativo':
      return { rotulo: 'Notificações ativas', detalhe: 'neste aparelho', podeAtivar: false };
    case 'pronto':
      return { rotulo: 'Ativar notificações', detalhe: null, podeAtivar: true };
    case 'negado':
      return {
        rotulo: 'Notificações bloqueadas',
        detalhe: 'libere nas configurações do site e recarregue',
        podeAtivar: false,
      };
    case 'ios_precisa_instalar':
      return {
        rotulo: 'Notificações indisponíveis',
        detalhe: 'no iPhone, adicione o app à Tela de Início e abra por lá',
        podeAtivar: false,
      };
    case 'unsupported':
      return { rotulo: 'Notificações indisponíveis', detalhe: 'este navegador não suporta', podeAtivar: false };
    case 'carregando':
      return { rotulo: 'Notificações…', detalhe: null, podeAtivar: false };
  }
}
