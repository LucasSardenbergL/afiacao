import { useState } from 'react';
import { toast } from 'sonner';
import { Button } from '@/components/ui/button';
import { Card, CardContent } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { useOfflineMutation } from '@/hooks/useOfflineMutation';
import { track } from '@/lib/analytics';
import {
  chaveMaquina,
  enviarRegistro,
  gerarClientUuid,
  montarRecarga,
  volumeDaLata,
  KIND_RECARGA,
  MAX_LATAS,
  type ContextoContagem,
  type ErroCampo,
  type OrigemRecarga,
  type RascunhoRecarga,
  type RecargaPayload,
} from '@/lib/tint/contagem-wp';
import { registrarRecarga, type ResultadoRecarga } from '@/lib/tint/contagem-wp-rpc';
import { Contador } from './Contador';

const ORIGENS: { valor: OrigemRecarga; rotulo: string }[] = [
  { valor: 'lata_qt', rotulo: 'Lata QT' },
  { valor: 'lata_gl', rotulo: 'Lata GL' },
  { valor: 'sobra', rotulo: 'Sobra' },
];

function rascunhoInicial(ctx: Pick<ContextoContagem, 'maquinas'>): RascunhoRecarga {
  return {
    tintCoranteId: null,
    // Uma máquina só (o piloto, M01): já vem escolhida.
    maquina: ctx.maquinas.length === 1 ? ctx.maquinas[0] : null,
    origem: null,
    latas: null,
    mlDespejado: null,
  };
}

/** Recarga do canister (§6): transferência interna — não muda o total, só a divisão lacrado/sobra/canister. */
export function FormRecarga({ ctx }: { ctx: ContextoContagem }) {
  const [r, setR] = useState<RascunhoRecarga>(() => rascunhoInicial(ctx));
  const [clientUuid, setClientUuid] = useState(gerarClientUuid);
  const [erros, setErros] = useState<ErroCampo[]>([]);
  const mut = useOfflineMutation<ResultadoRecarga, RecargaPayload>({
    kind: KIND_RECARGA,
    mutationFn: (p) => registrarRecarga(p),
  });
  const set = (parcial: Partial<RascunhoRecarga>) => setR((atual) => ({ ...atual, ...parcial }));
  const vol = r.origem ? volumeDaLata(r.origem) : null;

  const salvar = async () => {
    const m = montarRecarga(r, ctx, clientUuid, new Date());
    if (!m.ok) {
      setErros(m.erros);
      toast.error(`Recarga não salva: ${m.erros.length} pendência(s) no formulário.`);
      return;
    }
    setErros([]);
    const d = await enviarRegistro(m.payload, mut.mutateAsync, 'recarga');
    setClientUuid(d.proximoUuid);
    if (d.erro) {
      toast.error(d.erro.mensagem);
      return;
    }
    track('tint.recarga_registrada', { origem: m.payload.origem, fila: d.desfecho === 'na_fila' });
    if (d.desfecho === 'na_fila') toast.info('Recarga salva no aparelho — vai sincronizar quando a conexão voltar.');
    else toast.success('Recarga registrada.');
    setR(rascunhoInicial(ctx));
  };

  return (
    <Card>
      <CardContent className="space-y-5 pt-6">
        <div className="space-y-1">
          <p className="text-sm text-muted-foreground">Corante</p>
          <div className="flex flex-wrap gap-2">
            {ctx.catalogo.map((w) => (
              <Button
                key={w.tint_corante_id}
                type="button"
                size="balcao"
                variant={r.tintCoranteId === w.tint_corante_id ? 'default' : 'outline'}
                aria-pressed={r.tintCoranteId === w.tint_corante_id}
                onClick={() => set({ tintCoranteId: w.tint_corante_id })}
              >
                {w.wp_codigo}
              </Button>
            ))}
          </div>
        </div>

        {ctx.maquinas.length > 1 && (
          <div className="space-y-1">
            <p className="text-sm text-muted-foreground">Máquina</p>
            <div className="flex flex-wrap gap-2">
              {ctx.maquinas.map((m) => (
                <Button
                  key={chaveMaquina(m)}
                  type="button"
                  size="balcao"
                  variant={r.maquina && chaveMaquina(r.maquina) === chaveMaquina(m) ? 'default' : 'outline'}
                  onClick={() => set({ maquina: m })}
                >
                  {m.store_code}
                </Button>
              ))}
            </div>
          </div>
        )}

        <div className="space-y-1">
          <p className="text-sm text-muted-foreground">De onde saiu o corante</p>
          <div className="flex flex-wrap gap-2">
            {ORIGENS.map((o) => (
              <Button
                key={o.valor}
                type="button"
                size="balcao"
                variant={r.origem === o.valor ? 'default' : 'outline'}
                aria-pressed={r.origem === o.valor}
                onClick={() => set({ origem: o.valor, latas: o.valor === 'sobra' ? 0 : r.latas === 0 ? null : r.latas })}
              >
                {o.rotulo}
              </Button>
            ))}
          </div>
        </div>

        {r.origem && r.origem !== 'sobra' && (
          <Contador id="recarga-latas" rotulo="Latas abertas" valor={r.latas} max={MAX_LATAS} onChange={(v) => set({ latas: v })} />
        )}

        <div className="space-y-1">
          <label htmlFor="recarga-ml" className="text-sm text-muted-foreground">
            ml despejados no canister
          </label>
          <div className="flex flex-wrap items-center gap-2">
            <Input
              id="recarga-ml"
              inputMode="decimal"
              className="h-14 max-w-[10rem] text-lg tabular-nums"
              value={r.mlDespejado === null ? '' : String(r.mlDespejado)}
              placeholder="—"
              onChange={(e) => {
                const t = e.target.value.trim().replace(',', '.');
                if (t === '') set({ mlDespejado: null });
                else if (/^\d+(\.\d+)?$/.test(t)) set({ mlDespejado: Number(t) });
              }}
            />
            {vol !== null && r.latas !== null && r.latas >= 1 && (
              <Button type="button" size="balcao" variant="outline" onClick={() => set({ mlDespejado: (r.latas as number) * vol })}>
                Despejei tudo ({(r.latas as number) * vol} ml)
              </Button>
            )}
          </div>
          {vol !== null && <p className="text-xs text-muted-foreground">O que não coube no canister vai para a sobra.</p>}
        </div>

        {erros.length > 0 && (
          <ul className="space-y-1" aria-live="polite">
            {erros.map((e) => (
              <li key={e.campo} className="text-sm text-status-error">
                {e.mensagem}
              </li>
            ))}
          </ul>
        )}

        <Button type="button" size="balcao" className="w-full sm:w-auto" disabled={mut.isPending} onClick={() => void salvar()}>
          {mut.isPending ? 'Salvando…' : 'Salvar recarga'}
        </Button>
      </CardContent>
    </Card>
  );
}
