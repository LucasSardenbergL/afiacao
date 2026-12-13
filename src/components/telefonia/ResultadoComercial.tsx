// Resultado comercial em UM toque no card da ligação encerrada (Fase 5.4, E6 — plano
// 2026-12-13-telefonia-fase-5-discador). Grava em call_log.resultado_comercial pelo sip_call_id.
//
// Vocabulário = `DESFECHOS` do plano tático (fonte única; os mesmos 5 valores do CHECK do banco).
// Guarda no call_log e não na farmer_calls: esta só nasce em ligação gravada com conteúdo.
import { useState } from 'react';
import { Loader2 } from 'lucide-react';
import { toast } from 'sonner';
import { useQueryClient } from '@tanstack/react-query';
import { Button } from '@/components/ui/button';
import { useAuth } from '@/contexts/AuthContext';
import { isLensActive } from '@/lib/impersonation/lens-write-guard';
import { registrarResultadoComercial } from '@/lib/call-log/record';
import { avisarFalhaRegistro } from '@/lib/call-log/aviso-falha';
import { track } from '@/lib/analytics';
import { DESFECHOS } from '@/components/farmer/tacticalPlan/BotoesDesfecho';

const AVISO_LENTE = 'Registrar resultado indisponível na lente (somente leitura).';

export function ResultadoComercial({ sipCallId }: { sipCallId: string }) {
  // Escrita = sessão REAL (useAuth), nunca o id do alvo da lente: a policy `call_log own update` exige a linha
  // da própria vendedora, e a lente recusa antes de chegar aqui.
  const { user } = useAuth();
  const qc = useQueryClient();
  const [escolhido, setEscolhido] = useState<string | null>(null);
  const [salvando, setSalvando] = useState<string | null>(null);
  const [falhou, setFalhou] = useState(false);

  const tocar = async (valor: string) => {
    if (salvando) return;
    if (isLensActive()) { toast.info(AVISO_LENTE); return; }
    if (!user) return;
    // Tocar na escolhida desmarca (a lib zera resultado E instante — o CHECK de par exige).
    const novo = escolhido === valor ? null : valor;
    setSalvando(valor);
    setFalhou(false);
    const r = await registrarResultadoComercial(user.id, sipCallId, novo);
    setSalvando(null);
    if (!r.ok) {
      if (r.codigo === 'lente') { toast.info(AVISO_LENTE); return; }
      // Nunca finge sucesso: a marca não muda, o aviso padrão do call_log sai (toast + track da perda)
      // e o card diz que não gravou — o toast tem janela anti-rajada e pode ter sido engolido.
      avisarFalhaRegistro(r);
      setFalhou(true);
      return;
    }
    setEscolhido(novo);
    // Sem telefone nem nome: só o enum (ou 'desmarcado').
    track('telefonia.resultado_registrado', { resultado: novo ?? 'desmarcado' });
    void qc.invalidateQueries({ queryKey: ['call_log'] });
  };

  return (
    <div className="mt-3 border-t border-border pt-3">
      <p className="mb-1.5 text-xs text-muted-foreground">Resultado da ligação</p>
      <div className="grid grid-cols-3 gap-1 sm:grid-cols-5">
        {DESFECHOS.map((d) => {
          const marcado = escolhido === d.valor;
          return (
            <Button
              key={d.valor}
              type="button"
              variant={marcado ? 'default' : 'outline'}
              size="touch"
              className="px-1 text-[11px] gap-1 min-w-0"
              aria-label={d.rotulo}
              aria-pressed={marcado}
              title={d.rotulo}
              disabled={!!salvando}
              onClick={() => { void tocar(d.valor); }}
            >
              {salvando === d.valor
                ? <Loader2 className="w-3 h-3 animate-spin shrink-0" />
                : <span aria-hidden="true">{d.emoji}</span>}
              <span className="truncate">{d.curto}</span>
            </Button>
          );
        })}
      </div>
      {falhou && <p className="mt-1.5 text-xs text-status-error">Não gravou o resultado. Toque de novo.</p>}
    </div>
  );
}
