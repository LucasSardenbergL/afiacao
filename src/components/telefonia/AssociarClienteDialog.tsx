// src/components/telefonia/AssociarClienteDialog.tsx
import { useState } from 'react';
import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { comContatoMascarado } from '@/lib/contato-cliente';
import { ilikeOr, isSearchablePostgrestTerm } from '@/lib/postgrest';
import { associarLigacaoACliente } from '@/lib/call-log/associar';
import { registrarClienteAssociado } from '@/lib/call-log/sensor-historico';
import { formatBrPhone } from '@/lib/phone';
import { Command, CommandInput, CommandList, CommandItem, CommandEmpty } from '@/components/ui/command';
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogDescription } from '@/components/ui/dialog';

export interface AlvoAssociar {
  callId: string;
  phoneNormalized: string | null;
  /** prospect_id da linha (Fase 3.5): o associar não atravessa prospects. */
  prospectId: string | null;
}

interface ClienteBusca {
  user_id: string;
  name: string;
  phone: string | null;
}

/**
 * "Associar a cliente" a partir do histórico (Fase 3, D4). A busca é a mesma do `/farmer/calls/pending-link`
 * (Onda D: nome casa em qualquer cliente; telefone só pela view MASCARADA). A escrita usa o id REAL de quem
 * está logado (`farmerId` vem do `useAuth`, nunca do id do alvo da lente) e o pai só abre isto fora da lente.
 */
export function AssociarClienteDialog({
  alvo, farmerId, onClose,
}: { alvo: AlvoAssociar | null; farmerId: string; onClose: () => void }) {
  const [search, setSearch] = useState('');
  const qc = useQueryClient();
  const aberto = alvo != null;

  const busca = useQuery({
    queryKey: ['telefonia-associar-busca', search],
    enabled: aberto && search.length >= 2,
    queryFn: async (): Promise<ClienteBusca[]> => {
      if (!isSearchablePostgrestTerm(search)) return [];
      const [porNome, porFone] = await Promise.all([
        supabase.from('profiles').select('user_id, name').or(ilikeOr(['name'], search)).limit(10),
        supabase.from('v_perfil_contato').select('user_id').or(ilikeOr(['phone'], search)).limit(10),
      ]);
      if (porNome.error) throw porNome.error;
      if (porFone.error) throw porFone.error;
      const jaTem = new Set((porNome.data ?? []).map((p) => p.user_id));
      const extras = (porFone.data ?? []).map((p) => p.user_id).filter((id): id is string => !!id && !jaTem.has(id));
      let linhas = porNome.data ?? [];
      if (extras.length > 0) {
        const { data: mais, error } = await supabase.from('profiles').select('user_id, name').in('user_id', extras);
        if (error) throw error;
        linhas = [...linhas, ...(mais ?? [])].slice(0, 10);
      }
      return (await comContatoMascarado(linhas)) as ClienteBusca[];
    },
  });

  const fechar = () => { setSearch(''); onClose(); };

  const associar = useMutation({
    mutationFn: async (customerUserId: string) => {
      if (!alvo) throw new Error('sem ligação selecionada');
      const r = await associarLigacaoACliente({
        farmerId, callId: alvo.callId, phoneNormalized: alvo.phoneNormalized, customerUserId, prospectId: alvo.prospectId,
      });
      if (!r.ok) throw new Error(r.mensagem);
      return r.linhas;
    },
    onSuccess: (linhas) => {
      if (alvo) registrarClienteAssociado(alvo.callId, linhas);
      void qc.invalidateQueries({ queryKey: ['call_log'] });
      toast.success(linhas > 1 ? `${linhas} ligações associadas ao cliente` : 'Ligação associada ao cliente');
      fechar();
    },
    onError: (e) => {
      toast.error('Não foi possível associar', { description: e instanceof Error ? e.message : undefined });
    },
  });

  const vazio = search.length < 2 ? 'Digite ao menos 2 caracteres'
    : busca.isError ? 'Não foi possível buscar clientes. Tente de novo.'
    : busca.isFetching ? 'Buscando…'
    : 'Nenhum cliente encontrado';

  return (
    <Dialog open={aberto} onOpenChange={(o) => { if (!o) fechar(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Associar a um cliente</DialogTitle>
          <DialogDescription>
            {alvo?.phoneNormalized
              ? `Todas as suas ligações sem cliente de ${formatBrPhone(alvo.phoneNormalized)} passam a mostrar o cliente escolhido.`
              : 'Esta ligação passa a mostrar o cliente escolhido.'}
          </DialogDescription>
        </DialogHeader>
        <Command shouldFilter={false}>
          <CommandInput placeholder="Busque por nome ou telefone…" value={search} onValueChange={setSearch} />
          <CommandList>
            <CommandEmpty>{vazio}</CommandEmpty>
            {(busca.data ?? []).map((p) => (
              <CommandItem key={p.user_id} value={p.user_id} disabled={associar.isPending}
                onSelect={() => associar.mutate(p.user_id)}>
                <div>
                  <div className="text-sm">{p.name}</div>
                  <div className="text-2xs text-muted-foreground">{p.phone ?? '—'}</div>
                </div>
              </CommandItem>
            ))}
          </CommandList>
        </Command>
      </DialogContent>
    </Dialog>
  );
}
