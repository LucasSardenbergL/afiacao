import { Label } from '@/components/ui/label';
import { Textarea } from '@/components/ui/textarea';
import { JUSTIFICATIVA_MIN } from '@/lib/recebimento/aceite-divergencia';

/** Por caractere, como o banco conta. */
const faltam = (texto: string) => JUSTIFICATIVA_MIN - [...texto.trim()].length;
export const faltaJustificar = (texto: string) => faltam(texto) > 0;

export function CampoJustificativa({ id, valor, onMudar, desabilitado, exemplo }: {
  id: string; valor: string; onMudar: (v: string) => void; desabilitado: boolean; exemplo: string;
}) {
  return (
    <div className="space-y-1.5">
      <Label htmlFor={id}>Justificativa</Label>
      <Textarea id={id} value={valor} maxLength={1000} rows={3} disabled={desabilitado} onChange={(e) => onMudar(e.target.value)} placeholder={exemplo} />
      {faltaJustificar(valor) && <p className="text-xs text-muted-foreground">Faltam {faltam(valor)} caracteres.</p>}
    </div>
  );
}
