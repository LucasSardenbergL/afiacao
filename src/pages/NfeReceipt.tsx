import { lazy, Suspense } from 'react';
import { Card, CardContent } from '@/components/ui/card';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { STATUS_ABA_HISTORICO, STATUS_ABERTOS } from '@/lib/recebimento/fila';

const Recebimento = lazy(() => import('./Recebimento'));

/** Todo status que o app conhece, menos o descarte: a busca acha a NF-e onde quer que ela esteja. */
const STATUS_BUSCA: readonly string[] = [...STATUS_ABERTOS, ...STATUS_ABA_HISTORICO];

/**
 * Aba "Manual" do recebimento — desde o PR 1.4 (efetivação única) ela NÃO escreve no Omie.
 *
 * Antes ela chamava a edge `process-nfe`, que fazia Alterar → Etapa 40 → Concluir por número de NF,
 * sem contagem física, sem a regra de conversão do 1.1, sem lote e com a credencial Oben por padrão
 * (0 execuções medidas desde 2026-10-21). A efetivação agora tem UM caminho só — a edge
 * `omie-nfe-recebimento`, a partir de uma NF-e conferida — e esta aba virou busca: achar a NF-e em
 * qualquer status, abrir a conferência, importar pela chave ou perguntar ao Omie se ela já foi
 * recebida ("Já recebida no Omie?", que só consulta).
 */
export default function NfeReceipt({ armazemId }: { armazemId?: string } = {}) {
  return (
    <div className="space-y-4">
      <Card>
        <CardContent className="py-3 text-sm text-muted-foreground">
          A efetivação no Omie é feita só a partir de uma NF-e <strong>conferida</strong>. Busque a NF-e pelo número,
          fornecedor ou chave: abra a conferência, importe pela chave se ela ainda não estiver no app, ou use{' '}
          <em>Já recebida no Omie?</em> — que só consulta o Omie e fecha a NF-e se ela já foi recebida lá.
        </CardContent>
      </Card>
      <Suspense fallback={<PageSkeleton variant="list" />}>
        <Recebimento key="manual" warehouseId={armazemId} statusFilter={[...STATUS_BUSCA]} somenteConsulta />
      </Suspense>
    </div>
  );
}
