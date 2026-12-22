import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { useReativarMembro, type MembroDesativado } from './useMembrosRetrato';

/** O caminho de volta: o grupo que fica com uma embalagem só some da lista, então a desativada aparece aqui. */
export function EmbalagensDesativadas({ membros, podeAgir }: { membros: MembroDesativado[]; podeAgir: boolean }) {
  const reativar = useReativarMembro();
  if (membros.length === 0) return null;
  return (
    <Card>
      <CardHeader className="py-3">
        <CardTitle className="text-base">Desativadas no grupo</CardTitle>
        <CardDescription>O motor de compra não conta o estoque destas embalagens.</CardDescription>
      </CardHeader>
      <CardContent className="space-y-2">
        {membros.map((m) => (
          <div key={m.id} className="flex flex-wrap items-center justify-between gap-2 text-sm">
            <div>
              {m.descricao}{' '}
              <span className="text-muted-foreground text-xs font-tabular">
                cód {m.sku_codigo_omie}{m.desativadoEm && ` · desde ${m.desativadoEm.split('-').reverse().join('/')}`}
              </span>
            </div>
            {podeAgir && (
              <Button variant="outline" size="sm" onClick={() => reativar.mutate(m)} disabled={reativar.isPending}>
                Reativar
              </Button>
            )}
          </div>
        ))}
      </CardContent>
    </Card>
  );
}
