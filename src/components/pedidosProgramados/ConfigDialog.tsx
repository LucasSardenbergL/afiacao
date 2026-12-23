import { useEffect, useState } from 'react';
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogTrigger } from '@/components/ui/dialog';
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { Input } from '@/components/ui/input';
import { Textarea } from '@/components/ui/textarea';
import { Button } from '@/components/ui/button';
import { Label } from '@/components/ui/label';
import { Lock } from 'lucide-react';
import { useAuth } from '@/contexts/AuthContext';
import {
  usePedidosProgramadosConfig,
  usePedidosProgramadosMutations,
  type PedidoProgramadoConfig,
} from '@/hooks/usePedidosProgramados';

function FormConta({ cfg, onSave, saving, podeAlterar }: {
  cfg: PedidoProgramadoConfig;
  onSave: (c: PedidoProgramadoConfig) => void;
  saving: boolean;
  /** Só o master muda o destino dos envios; os demais veem a config em leitura (o servidor recusa a gravação). */
  podeAlterar: boolean;
}) {
  const [draft, setDraft] = useState(cfg);
  useEffect(() => setDraft(cfg), [cfg]);
  const id = (campo: string) => `pp-config-${cfg.account}-${campo}`;
  return (
    <div className="space-y-3">
      <div className="grid grid-cols-2 gap-3">
        <div>
          <Label className="text-xs" htmlFor={id('cliente')}>Código do cliente no Omie</Label>
          <Input
            id={id('cliente')}
            disabled={!podeAlterar}
            value={draft.codigo_cliente_omie ?? ''}
            onChange={(e) => setDraft({ ...draft, codigo_cliente_omie: e.target.value ? Number(e.target.value) : null })}
            inputMode="numeric"
          />
        </div>
        <div>
          <Label className="text-xs" htmlFor={id('parcela')}>Código da parcela (Omie, opcional)</Label>
          <Input
            id={id('parcela')}
            disabled={!podeAlterar}
            value={draft.codigo_parcela ?? ''}
            onChange={(e) => setDraft({ ...draft, codigo_parcela: e.target.value || null })}
          />
        </div>
      </div>
      <div>
        <Label className="text-xs" htmlFor={id('obs')}>Observações do pedido (NÃO sai na NF)</Label>
        <Textarea
          id={id('obs')}
          disabled={!podeAlterar}
          rows={6}
          value={draft.obs_venda ?? ''}
          onChange={(e) => setDraft({ ...draft, obs_venda: e.target.value || null })}
        />
      </div>
      <div>
        <Label className="text-xs" htmlFor={id('nf')}>
          Dados Adicionais da NF (sai nas informações complementares; o nº do PC é acrescentado automaticamente na frente)
        </Label>
        <Textarea
          id={id('nf')}
          disabled={!podeAlterar}
          rows={6}
          value={draft.dados_adicionais_nf ?? ''}
          onChange={(e) => setDraft({ ...draft, dados_adicionais_nf: e.target.value || null })}
        />
      </div>
      {podeAlterar ? (
        <Button size="sm" onClick={() => onSave(draft)} disabled={saving}>Salvar</Button>
      ) : (
        <p role="note" data-testid="config-so-master" className="flex items-center gap-1.5 text-sm text-muted-foreground">
          <Lock className="h-3.5 w-3.5 shrink-0" aria-hidden />
          Só o master altera esta configuração.
        </p>
      )}
    </div>
  );
}

export function PedidosProgramadosConfigDialog({ children }: { children: React.ReactNode }) {
  const { data: configs } = usePedidosProgramadosConfig();
  const { salvarConfig } = usePedidosProgramadosMutations();
  // Escrita: identidade REAL (useAuth), nunca a da lente "Ver como". Role ilegível = leitura (fail-closed).
  const podeAlterar = useAuth().isMaster === true;
  const porConta = (acc: 'oben' | 'colacor'): PedidoProgramadoConfig =>
    configs?.find((c) => c.account === acc) ?? {
      account: acc,
      codigo_cliente_omie: null,
      customer_user_id: null,
      obs_venda: null,
      dados_adicionais_nf: null,
      codigo_parcela: null,
    };
  return (
    <Dialog>
      <DialogTrigger asChild>{children}</DialogTrigger>
      <DialogContent className="max-w-xl">
        <DialogHeader>
          <DialogTitle className="text-base">Config — pedidos programados (Lider)</DialogTitle>
        </DialogHeader>
        <Tabs defaultValue="oben">
          <TabsList>
            <TabsTrigger value="oben">Oben</TabsTrigger>
            <TabsTrigger value="colacor">Colacor</TabsTrigger>
          </TabsList>
          <TabsContent value="oben">
            <FormConta cfg={porConta('oben')} onSave={(c) => salvarConfig.mutate(c)} saving={salvarConfig.isPending} podeAlterar={podeAlterar} />
          </TabsContent>
          <TabsContent value="colacor">
            <FormConta cfg={porConta('colacor')} onSave={(c) => salvarConfig.mutate(c)} saving={salvarConfig.isPending} podeAlterar={podeAlterar} />
          </TabsContent>
        </Tabs>
      </DialogContent>
    </Dialog>
  );
}
