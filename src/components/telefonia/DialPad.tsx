// src/components/telefonia/DialPad.tsx
import { useState, type ReactNode } from 'react';
import { Phone, Delete } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Switch } from '@/components/ui/switch';
import { formatBrPhone } from '@/lib/phone';
import { analisarDiscagem } from '@/lib/call/analisar-discagem';

const KEYS = ['1','2','3','4','5','6','7','8','9','*','0','#'];
/** Teclas que não existem num número de telefone: só valem no teclado da ligação (DTMF). */
const SO_DTMF = new Set(['*', '#']);

export interface DialPadProps {
  initialPhone?: string;
  /** Inicia a chamada via backend (NVOIP/WebRTC). Dono da sessão é a página. */
  onCall: (phone: string, opts: { forceRecord: boolean }) => void;
  /** Desabilita o botão "Ligar" enquanto há chamada em andamento. */
  busy?: boolean;
  /** Switch controlado pela página (o "religar" do histórico segue o mesmo valor). Sem ele, estado local. */
  gravar?: boolean;
  onGravarChange?: (v: boolean) => void;
  /** E3: ligação ESTABELECIDA — o teclado manda tons (URA) em vez de editar o número. */
  emChamada?: boolean;
  /** E3: manda um tom; devolve true se saiu (o eco mostra só o que saiu). */
  onDtmf?: (tom: string) => boolean;
  /** E4: prévia de quem é o número (só com número válido e fora da ligação). */
  renderPrevia?: (numero: string) => ReactNode;
}

export function DialPad({
  initialPhone = '', onCall, busy = false, gravar, onGravarChange, emChamada = false, onDtmf, renderPrevia,
}: DialPadProps) {
  const [value, setValue] = useState(initialPhone);
  // Eco dos tons enviados nesta ligação; zera quando a ligação acaba (prop emChamada desce).
  const [tons, setTons] = useState('');
  const [emChamadaAnterior, setEmChamadaAnterior] = useState(emChamada);
  if (emChamadaAnterior !== emChamada) {
    setEmChamadaAnterior(emChamada);
    setTons('');
  }
  // Política (founder, 2026-06-09): gravação OBRIGATÓRIA na Central de Telefonia —
  // o switch é a exceção ("cliente pediu pra não gravar") e re-arma a cada chamada.
  const [gravarLocal, setGravarLocal] = useState(true);
  const forceRecord = gravar ?? gravarLocal;
  const setForceRecord = (v: boolean) => (onGravarChange ? onGravarChange(v) : setGravarLocal(v));
  // E2: o que vai ser discado é decidido aqui, com motivo e avisos visíveis — nada some em silêncio.
  const analise = analisarDiscagem(value);
  const numero = analise.estado === 'valido' ? analise.numero : null;
  const tecladoDaLigacao = emChamada && !!onDtmf;

  const discar = () => {
    if (!numero || busy) return;
    onCall(numero, { forceRecord });
    // Re-arma: o opt-out vale só pra ESTA chamada — não vaza pra próxima.
    setForceRecord(true);
  };

  const tecla = (k: string) => {
    if (tecladoDaLigacao) {
      if (onDtmf(k)) setTons((t) => (t + k).slice(-24));
      return;
    }
    setValue((v) => v + k);
  };

  return (
    <div className="w-full max-w-[260px] rounded-lg border border-border bg-card p-3">
      <div className="text-[10px] uppercase tracking-wide text-muted-foreground mb-1.5">
        {tecladoDaLigacao ? 'Teclado da ligação' : 'Discar'}
      </div>
      <div className="flex items-center gap-1">
        <Input value={value} onChange={(e) => setValue(e.target.value)}
          onKeyDown={(e) => { if (e.key === 'Enter') { e.preventDefault(); discar(); } }}
          readOnly={tecladoDaLigacao}
          inputMode="tel" placeholder="número" className="text-center font-mono" />
        <Button size="icon" variant="ghost" className="h-11 w-11 shrink-0"
          aria-label="Apagar último dígito" disabled={tecladoDaLigacao}
          onClick={() => setValue((v) => v.slice(0, -1))}><Delete className="h-4 w-4" /></Button>
      </div>
      {tons && (
        <p className="mt-1 text-center font-mono text-sm tabular-nums text-status-success" aria-label="Tons enviados">
          {tons}
        </p>
      )}
      <div className="grid grid-cols-3 gap-1.5 mt-2">
        {KEYS.map((k) => (
          <Button key={k} variant="outline" className="h-12 text-base"
            disabled={!tecladoDaLigacao && SO_DTMF.has(k)}
            onClick={() => tecla(k)}>{k}</Button>
        ))}
      </div>
      <div className="flex items-center justify-between mt-2 text-xs">
        {/* Não há gravação de ÁUDIO (docs/agent/telefonia.md): o switch liga o aviso LGPD + a transcrição. */}
        <span className="text-muted-foreground">Aviso e transcrição</span>
        <Switch checked={forceRecord} onCheckedChange={setForceRecord} aria-label="Aviso e transcrição da chamada" />
      </div>
      {/* Número fica numa linha NÃO-interativa — fora do label do botão pra não
          virar <a href="tel:"> auto-detectado pelo iOS (abriria o app Telefone do SO). */}
      {numero && (
        <p className="mt-2 text-center font-mono text-sm tabular-nums" aria-hidden="true">
          {formatBrPhone(numero)}
        </p>
      )}
      {numero && !tecladoDaLigacao && renderPrevia?.(numero)}
      {analise.estado === 'invalido' && (
        <p className="mt-1 text-center text-xs text-status-error" role="alert">{analise.motivo}</p>
      )}
      {analise.avisos.map((a) => (
        <p key={a} className="mt-1 text-center text-[11px] text-status-warning">{a}</p>
      ))}
      <Button className="w-full mt-2 h-12 bg-status-success hover:bg-status-success/90"
        disabled={!numero || busy}
        aria-label={numero ? `Ligar para ${formatBrPhone(numero)}` : 'Ligar'}
        onClick={discar}>
        <Phone className="h-4 w-4 mr-1.5" /> {busy ? 'Em chamada…' : 'Ligar'}
      </Button>
      <p className="text-[10px] text-center text-muted-foreground mt-1.5">
        Aviso LGPD obrigatório — desligue só a pedido do cliente
      </p>
    </div>
  );
}
