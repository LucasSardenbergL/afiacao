import { Label } from '@/components/ui/label';
import { Textarea } from '@/components/ui/textarea';
import { faltamNaJustificativa } from '@/lib/recebimento/aceite-divergencia';

export function CampoJustificativa({ id, valor, onMudar, desabilitado, exemplo }: {
  id: string; valor: string; onMudar: (v: string) => void; desabilitado: boolean; exemplo: string;
}) {
  const faltam = faltamNaJustificativa(valor);
  return (
    <div className="space-y-1.5">
      <Label htmlFor={id}>Justificativa</Label>
      <Textarea id={id} value={valor} maxLength={1000} rows={3} disabled={desabilitado} onChange={(e) => onMudar(e.target.value)} placeholder={exemplo} />
      {faltam > 0 && <p className="text-xs text-muted-foreground">Faltam {faltam} caracteres.</p>}
    </div>
  );
}
