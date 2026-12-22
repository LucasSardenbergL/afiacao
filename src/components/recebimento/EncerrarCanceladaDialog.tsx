import { useState } from 'react';
import { AlertTriangle, Loader2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { CampoJustificativa } from '@/components/recebimento/CampoJustificativa';
import { AvisoDeEspera } from '@/components/recebimento/EsperaDaSaida';
import { useAguardando } from '@/lib/recebimento/useAguardando';
import { useAuth } from '@/contexts/AuthContext';
import { faltamNaJustificativa, type PropostaEncerramento } from '@/lib/recebimento/aceite-divergencia';

/**
 * O Omie mostra CANCELADA uma NF que o app já conferiu. O master encerra: a NF sai do recebimento, sem escrever no
 * Omie. A edge relê o Omie e o banco confere de novo. Monte com `key` por NF.
 */
export function EncerrarCanceladaDialog({ numero, proposta, aviso, enviando, onEncerrar, onFechar }: {
  numero: string;
  proposta: PropostaEncerramento;
  /** O que a última tentativa respondeu. */
  aviso: string | null;
  enviando: boolean;
  onEncerrar: (justificativa: string) => void;
  onFechar: () => void;
}) {
  // Papel REAL, nunca o da lente "Ver como": encerrar é escrita.
  const { isMaster } = useAuth();
  const [justificativa, setJustificativa] = useState('');
  const aguardando = useAguardando(proposta.liberadoEm);
  return (
    <Dialog open onOpenChange={(aberto) => { if (!aberto && !enviando) onFechar(); }}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>NF-e {numero}: cancelada no Omie</DialogTitle>
          <DialogDescription>
            {isMaster
              ? 'Encerrar tira a NF do recebimento e não tem volta pelo app. Não altera nada no Omie. Se a mercadoria ficou na loja, ela precisa entrar pela NF que substituiu esta.'
              : 'O responsável precisa encerrar esta NF. Não a receba no Omie.'}
          </DialogDescription>
        </DialogHeader>
        {(proposta.recebidaNoOmie || proposta.concluirEnviado) && (
          <p role="alert" className="flex gap-2 rounded-md bg-status-warning-bg p-3 text-sm text-status-warning-foreground">
            <AlertTriangle className="h-4 w-4 shrink-0" />
            {proposta.recebidaNoOmie
              ? 'O Omie chegou a mostrar esta NF recebida. Confira lá se o estoque dela foi estornado.'
              : 'O app pediu a conclusão desta NF ao Omie. Confira lá se ela deu entrada no estoque e se foi estornada.'}
          </p>
        )}
        {isMaster && <AvisoDeEspera liberadoEm={proposta.liberadoEm} aguardando={aguardando} />}
        {isMaster && <CampoJustificativa id="justificativa-encerramento" valor={justificativa} onMudar={setJustificativa} desabilitado={enviando} exemplo="Ex.: fornecedor cancelou e emitiu a NF 1234 no lugar" />}
        {aviso && <p role="status" className="text-sm text-status-warning">{aviso}</p>}
        <DialogFooter>
          <Button variant="outline" onClick={onFechar} disabled={enviando}>{isMaster ? 'Cancelar' : 'Fechar'}</Button>
          {isMaster && <Button onClick={() => onEncerrar(justificativa.trim())} disabled={enviando || aguardando || faltamNaJustificativa(justificativa) > 0}>
            {enviando && <Loader2 className="mr-2 h-4 w-4 animate-spin" />}
            {enviando ? 'Relendo o Omie (até 1 min)' : 'Encerrar NF cancelada'}
          </Button>}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
