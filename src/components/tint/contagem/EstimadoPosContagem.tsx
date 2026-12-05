import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { useEstimadoWp } from '@/hooks/useTintContagemWp';
import { formatarLitros, ROTULO_ESTADO } from '@/lib/tint/contagem-wp';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';

const COR_ESTADO: Record<string, string> = {
  ok: 'text-status-success',
  projetada: 'text-status-info',
  vencida: 'text-status-warning',
  desconhecido: 'text-status-warning',
  negativo: 'text-status-error',
};

interface Props {
  contagemId: string;
  wpIds: readonly string[];
}

/** O estimado dos WP recém-contados — só aparece DEPOIS de salvar (§5.3: não ancorar a leitura). */
export function EstimadoPosContagem({ contagemId, wpIds }: Props) {
  const q = useEstimadoWp(contagemId);
  const estado = estadoDeLeitura(q);
  const linhas = (q.data ?? []).filter((l) => wpIds.includes(l.tint_corante_id));
  return (
    <Card>
      <CardHeader className="pb-2">
        <CardTitle className="text-base">Estimado depois desta contagem</CardTitle>
      </CardHeader>
      <CardContent>
        {naoConsegui(estado) ? (
          <AvisoLeituraFalhou
            oque="o estimado (a contagem foi salva; só a leitura do estimado falhou)"
            estado={estado}
            variante="bloco"
            testId="aviso-leitura-estimado"
          />
        ) : estado !== 'pronta' ? (
          <PageSkeleton variant="list" />
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-sm tabular-nums">
              <thead className="text-left text-muted-foreground">
                <tr>
                  <th className="py-1 pr-3">WP</th>
                  <th className="py-1 pr-3">Estado</th>
                  <th className="py-1 pr-3 text-right">Total útil</th>
                  <th className="py-1 pr-3 text-right">Lacrado</th>
                  <th className="py-1 pr-3 text-right">Sobra</th>
                  <th className="py-1 pr-3 text-right">Canister</th>
                  <th className="py-1 text-right">A caminho</th>
                </tr>
              </thead>
              <tbody>
                {linhas.map((l) => (
                  <tr key={l.tint_corante_id} className="border-t border-border">
                    <td className="py-1 pr-3 font-medium">{l.wp_codigo}</td>
                    <td className={`py-1 pr-3 ${COR_ESTADO[l.estado] ?? ''}`} title={l.motivos.join(', ')}>
                      {ROTULO_ESTADO[l.estado] ?? l.estado}
                    </td>
                    <td className="py-1 pr-3 text-right">{formatarLitros(l.total_util_ml)}</td>
                    <td className="py-1 pr-3 text-right">{formatarLitros(l.lacrado_ml)}</td>
                    <td className="py-1 pr-3 text-right">{formatarLitros(l.sobra_ml)}</td>
                    <td className="py-1 pr-3 text-right">{formatarLitros(l.canister_ml)}</td>
                    <td className="py-1 text-right">{formatarLitros(l.a_caminho_ml)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </CardContent>
    </Card>
  );
}
