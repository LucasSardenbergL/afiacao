// src/components/telefonia/CadastrarProspectDialog.tsx
import { useState } from 'react';
import { useMutation, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { cadastrarProspectDaLigacao } from '@/lib/call-log/cadastrar-prospect';
import { registrarProspectCadastrado } from '@/lib/call-log/sensor-historico';
import { formatBrPhone } from '@/lib/phone';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import {
  Dialog, DialogContent, DialogHeader, DialogTitle, DialogDescription, DialogFooter,
} from '@/components/ui/dialog';

export interface AlvoProspect {
  callId: string;
  phoneNormalized: string | null;
}

/**
 * "Cadastrar prospect" a partir do histórico (Fase 3.5). Não cria cliente: grava um prospect da própria
 * vendedora e vincula as ligações dela daquele número. A RPC usa o JWT real e lê o telefone da ligação; o
 * pai só abre isto fora da lente. Erro do servidor fica na tela, com o motivo — nunca um "ok" sem gravação.
 */
export function CadastrarProspectDialog({
  alvo, onClose,
}: { alvo: AlvoProspect | null; onClose: () => void }) {
  const [nome, setNome] = useState('');
  const [empresa, setEmpresa] = useState('');
  const qc = useQueryClient();
  const aberto = alvo != null;
  const nomeValido = nome.trim().length >= 2 && nome.trim().length <= 120 && empresa.trim().length <= 160;

  const fechar = () => { setNome(''); setEmpresa(''); onClose(); };

  const cadastrar = useMutation({
    mutationFn: async () => {
      if (!alvo) throw new Error('sem ligação selecionada');
      const r = await cadastrarProspectDaLigacao({ callId: alvo.callId, nome, empresa: empresa || null });
      if (!r.ok) throw new Error(r.mensagem);
      return r;
    },
    onSuccess: (r) => {
      if (alvo) registrarProspectCadastrado(alvo.callId, r.novo, r.linhas);
      void qc.invalidateQueries({ queryKey: ['call_log'] });
      void qc.invalidateQueries({ queryKey: ['call_log_nomes_prospects'] });
      toast.success(r.novo ? 'Prospect cadastrado' : 'Prospect atualizado', {
        description: r.linhas > 1 ? `${r.linhas} ligações vinculadas` : undefined,
      });
      fechar();
    },
    onError: (e) => {
      toast.error('Não foi possível cadastrar', { description: e instanceof Error ? e.message : undefined });
    },
  });

  return (
    <Dialog open={aberto} onOpenChange={(o) => { if (!o) fechar(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Cadastrar prospect</DialogTitle>
          <DialogDescription>
            {alvo?.phoneNormalized
              ? `Suas ligações sem cliente de ${formatBrPhone(alvo.phoneNormalized)} passam a mostrar este prospect.`
              : 'Esta ligação passa a mostrar este prospect.'}
            {' '}Não cria cliente: para isso, o cadastro segue pelo Omie.
          </DialogDescription>
        </DialogHeader>
        <form
          className="space-y-3"
          onSubmit={(e) => { e.preventDefault(); if (nomeValido && !cadastrar.isPending) cadastrar.mutate(); }}
        >
          <div className="space-y-1.5">
            <Label htmlFor="prospect-nome">Nome do contato</Label>
            <Input id="prospect-nome" value={nome} maxLength={120} autoFocus autoComplete="off"
              onChange={(e) => setNome(e.target.value)} placeholder="Ex.: João" />
          </div>
          <div className="space-y-1.5">
            <Label htmlFor="prospect-empresa">Empresa (opcional)</Label>
            <Input id="prospect-empresa" value={empresa} maxLength={160} autoComplete="off"
              onChange={(e) => setEmpresa(e.target.value)} placeholder="Ex.: Marcenaria Silva" />
          </div>
          <DialogFooter>
            <Button type="button" variant="ghost" onClick={fechar}>Cancelar</Button>
            <Button type="submit" disabled={!nomeValido || cadastrar.isPending}>
              {cadastrar.isPending ? 'Cadastrando…' : 'Cadastrar'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
