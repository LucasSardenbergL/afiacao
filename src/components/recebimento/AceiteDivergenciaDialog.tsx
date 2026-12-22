import { useState } from 'react';
import { AlertTriangle, Loader2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Checkbox } from '@/components/ui/checkbox';
import { Label } from '@/components/ui/label';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { useAuth } from '@/contexts/AuthContext';
import { cn } from '@/lib/utils';
import { CampoJustificativa } from '@/components/recebimento/CampoJustificativa';
import { AvisoDeEspera } from '@/components/recebimento/EsperaDaSaida';
import { useAguardando } from '@/lib/recebimento/useAguardando';
import { diferencasDoItem, faltamNaJustificativa, formatarQuantidade, type PropostaAceite } from '@/lib/recebimento/aceite-divergencia';

/**
 * O Omie mostra a NF recebida e diferente do pedido do app. O master aceita, com justificativa, o que está na
 * tela: a edge relê o Omie e só aceita se os números ainda forem estes. Monte com `key` por NF: a justificativa
 * sobrevive a uma nova proposta da MESMA NF, nunca passa para outra.
 *
 * Leitura INCOMPLETA (o Omie recebeu e não informou tudo): mostra o que faltou, exige a ciência e espera o Omie
 * repetir a mesma coisa por 1 hora. Quem decide é o banco; aqui só não se oferece o clique que ele recusaria.
 */
export function AceiteDivergenciaDialog({ numero, proposta, aviso, enviando, onAceitar, onFechar }: {
  numero: string;
  proposta: PropostaAceite;
  /** O que a última tentativa respondeu (trégua do Omie, números que mudaram, recusa). */
  aviso: string | null;
  enviando: boolean;
  onAceitar: (justificativa: string, cienteIncompleta: boolean) => void;
  onFechar: () => void;
}) {
  // Papel REAL, nunca o da lente "Ver como": aceitar é escrita.
  const { isMaster } = useAuth();
  const [justificativa, setJustificativa] = useState('');
  const [ciente, setCiente] = useState(false);
  const { incompleta } = proposta;
  // Lista do Omie ilegível: nenhum item casa. Com algum legível, o que falta falta mesmo.
  const ilegivel = incompleta !== null && proposta.itens.every((i) => i.recebido === null);
  const aguardando = useAguardando(incompleta?.liberadoEm ?? null);
  const pronto = faltamNaJustificativa(justificativa) <= 0 && (!incompleta || (ciente && !aguardando));
  return (
    <Dialog open onOpenChange={(aberto) => { if (!aberto && !enviando) onFechar(); }}>
      <DialogContent className="max-w-2xl">
        <DialogHeader>
          <DialogTitle>NF-e {numero}: {incompleta ? 'o Omie recebeu e não informou tudo' : 'o Omie recebeu diferente do pedido'}</DialogTitle>
          <DialogDescription>
            {!isMaster
              ? 'O responsável precisa conferir e aceitar esta divergência. Não receba esta NF de novo no Omie.'
              : incompleta
              ? 'Confira esta NF no Omie antes. Aceitar encerra a NF no app como recebida, com o que faltou registrado como desconhecido, e guarda seu nome, a data e a justificativa. Não altera nada no Omie e não pode ser desfeito.'
              : 'Aceitar encerra esta NF no app com o que está no Omie e registra seu nome, a data e a justificativa. Não altera nada no Omie e não pode ser desfeito.'}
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
                    <TableCell className="py-2 text-right tabular-nums">{i.recebido ? formatarQuantidade(i.recebido.quantidade, i.recebido.unidade) : ilegivel ? 'não informado' : 'não consta'}</TableCell>
                    <TableCell className={cn('py-2', difs.length > 0 ? 'text-status-error' : 'text-muted-foreground')}>{ilegivel ? 'o Omie não mostrou este item de forma legível' : difs.length > 0 ? difs.join('; ') : 'igual'}</TableCell>
                  </TableRow>
                );
              })}
            </TableBody>
          </Table>
        </div>
        {incompleta && incompleta.avisos.length > 0 && (
          <ul aria-label="O que a leitura do Omie mostrou" className="max-h-24 list-disc overflow-auto pl-5 text-xs text-muted-foreground">
            {incompleta.avisos.map((a, n) => <li key={n}>{a}</li>)}
          </ul>
        )}
        {isMaster && incompleta && <AvisoDeEspera liberadoEm={incompleta.liberadoEm} aguardando={aguardando} />}
        {isMaster && <CampoJustificativa id="justificativa-aceite" valor={justificativa} onMudar={setJustificativa} desabilitado={enviando} exemplo="Ex.: conferido com o fornecedor, chegaram 2 baldes" />}
        {isMaster && incompleta && (
          <div className="flex items-start gap-2">
            <Checkbox id="ciente-incompleta" checked={ciente} disabled={enviando} onCheckedChange={(v) => setCiente(v === true)} />
            <Label htmlFor="ciente-incompleta" className="text-sm font-normal leading-snug">Conferi no Omie e sei que o app não consegue comparar tudo desta NF.</Label>
          </div>
        )}
        {aviso && <p role="status" className="text-sm text-status-warning">{aviso}</p>}
        <DialogFooter>
          <Button variant="outline" onClick={onFechar} disabled={enviando}>{isMaster ? 'Cancelar' : 'Fechar'}</Button>
          {isMaster && <Button onClick={() => onAceitar(justificativa.trim(), ciente)} disabled={enviando || !pronto}>
            {enviando && <Loader2 className="mr-2 h-4 w-4 animate-spin" />}
            {enviando ? 'Relendo o Omie (até 1 min)' : incompleta ? 'Aceitar sem conferência completa' : 'Aceitar divergência'}
          </Button>}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
