import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';

type MudancaPermissao = {
  target_user_id: string;
  changed_by: string;
  change_type: 'commercial_role_change' | 'permission_override';
  new_value: string;
};

/** Barra ANTES de mudar a permissão: sem autor, o registro seria recusado depois de ela já valer. */
export function exigirAutor(userId: string | undefined): string {
  if (!userId) throw new Error('não identifiquei quem está fazendo a mudança. Entre de novo e repita.');
  return userId;
}

/**
 * Grava a mudança no histórico. Devolve `false` em vez de lançar: aqui a permissão JÁ mudou, e um
 * erro faria a tela dizer que nada aconteceu.
 */
export async function registrarMudancaPermissao(mudanca: MudancaPermissao): Promise<boolean> {
  try {
    const { error } = await supabase.from('permission_change_log').insert(mudanca);
    if (error) throw error;
    return true;
  } catch (e) {
    console.error('[governanca] permissão mudou sem registro no histórico', e);
    return false;
  }
}

export function avisarMudancaPermissao(registrado: boolean, sucesso: string): void {
  if (registrado) {
    toast.success(sucesso);
    return;
  }
  toast.warning('A permissão mudou, mas o registro da mudança falhou', {
    description: 'A mudança já vale, só não vai aparecer no histórico. Anote o que mudou e avise o administrador.',
    duration: 15_000,
  });
}
