import { useState } from 'react';
import { AlertTriangle, Loader2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Label } from '@/components/ui/label';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { Textarea } from '@/components/ui/textarea';
import { useAuth } from '@/contexts/AuthContext';
import { cn } from '@/lib/utils';
import { diferencasDoItem, formatarQuantidade, JUSTIFICATIVA_MIN, type PropostaAceite } from '@/lib/recebimento/aceite-divergencia';

/**
 * O Omie mostra a NF recebida e diferente do pedido do app. O master aceita, com justificativa, o que está na
 * tela: a edge relê o Omie e só aceita se os números ainda forem estes. Monte com `key` por NF: a justificativa
 * sobrevive a uma nova proposta da MESMA NF, nunca passa para outra.
 */
export function AceiteDivergenciaDialog({ numero, proposta, aviso, enviando, onAceitar, onFechar }: {
  numero: string;
  proposta: PropostaAceite;
  /** O que a última tentativa respondeu (trégua do Omie, números que mudaram, recusa). */
  aviso: string | null;
  enviando: boolean;
  onAceitar: (justificativa: string) => void;
  onFechar: () => void;
}) {
  // Papel REAL, nunca o da lente "Ver como": aceitar é escrita.
  const { isMaster } = useAuth();
  const [justificativa, setJustificativa] = useState('');
  const falta = JUSTIFICATIVA_MIN - [...justificativa.trim()].length;
  return (
    <Dialog open onOpenChange={(aberto) => { if (!aberto && !enviando) onFechar(); }}>
      <DialogContent className="max-w-2xl">
        <DialogHeader>
          <DialogTitle>NF-e {numero}: o Omie recebeu diferente do pedido</DialogTitle>
          <DialogDescription>
            {isMaster
              ? 'Aceitar encerra esta NF no app com o que está no Omie e registra seu nome, a data e a justificativa. Não altera nada no Omie e não pode ser desfeito.'
              : 'O responsável precisa conferir e aceitar esta divergência. Não receba esta NF de novo no Omie.'}
          </DialogDescription>
        </DialogHeader>
        {proposta.concluirSemDesfecho && (
          <p role="alert" className="flex gap-2 rounded-md bg-status-warning-bg p-3 text-sm text-status-warning-foreground">
            <AlertTriangle className="h-4 w-4 shrink-0" />
            O app pediu a conclusão desta NF e não teve resposta. Confira no Omie se há uma só entrada antes de aceitar.
          </p>
        )}
        <div className="max-h-[40vh] overflow-auto rounded-md border">
          <Table className="text-sm">
            <TableHeader>
              <TableRow>
                <TableHead>Item</TableHead>
                <TableHead className="text-right">App pediu</TableHead>
                <TableHead className="text-right">Omie recebeu</TableHead>
                <TableHead>O que difere</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              {proposta.itens.map((i) => {
                const difs = diferencasDoItem(i);
                return (
                  <TableRow key={i.sequencia} data-testid="item-aceite">
                    <TableCell className="py-2">{i.sequencia}</TableCell>
                    <TableCell className="py-2 text-right tabular-nums">{i.pedido ? formatarQuantidade(i.pedido.quantidade, i.pedido.unidade) : 'não consta'}</TableCell>
                    <TableCell className="py-2 text-right tabular-nums">{i.recebido ? formatarQuantidade(i.recebido.quantidade, i.recebido.unidade) : 'não consta'}</TableCell>
                    <TableCell className={cn('py-2', difs.length > 0 ? 'text-status-error' : 'text-muted-foreground')}>{difs.length > 0 ? difs.join('; ') : 'igual'}</TableCell>
                  </TableRow>
                );
              })}
            </TableBody>
          </Table>
        </div>
        {isMaster && <div className="space-y-1.5">
          <Label htmlFor="justificativa-aceite">Justificativa</Label>
          <Textarea
            id="justificativa-aceite" value={justificativa} maxLength={1000} rows={3} disabled={enviando}
            onChange={(e) => setJustificativa(e.target.value)}
            placeholder="Ex.: conferido com o fornecedor, chegaram 2 baldes"
          />
          {falta > 0 && <p className="text-xs text-muted-foreground">Faltam {falta} caracteres.</p>}
        </div>}
        {aviso && <p role="status" className="text-sm text-status-warning">{aviso}</p>}
        <DialogFooter>
          <Button variant="outline" onClick={onFechar} disabled={enviando}>{isMaster ? 'Cancelar' : 'Fechar'}</Button>
          {isMaster && <Button onClick={() => onAceitar(justificativa.trim())} disabled={enviando || falta > 0}>
            {enviando && <Loader2 className="mr-2 h-4 w-4 animate-spin" />}
            {enviando ? 'Relendo o Omie (até 1 min)' : 'Aceitar divergência'}
          </Button>}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
