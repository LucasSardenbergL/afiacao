// Item 8 da DRE — linha GERENCIAL "Folha rateada": ajuste = folha do grupo × % da receita bruta sem
// intercompany − folha própria. A DRE por CNPJ (linhas acima) NÃO muda; Σ ajuste entre as 3 empresas = 0.
// Mesma fonte do ponto de equilíbrio (fin_rateio_folha_ano). Master-only (a RPC trava na fronteira).
// Mês degradado: "—" com o motivo no title, nunca R$ 0.
import { TableCell, TableRow } from '@/components/ui/table';
import { useAuth } from '@/contexts/AuthContext';
import { fmtCompact } from '@/components/financeiro/dashboard/format';
import { useRateioFolha } from '@/hooks/useRateioFolha';
import { celulaRateio } from '@/lib/financeiro/rateio-folha';

export function LinhaFolhaRateada({ company, ano, meses }: { company: string; ano: number; meses: number[] }) {
  const { isMaster } = useAuth();
  const q = useRateioFolha([ano], isMaster);
  if (!isMaster) return null;

  return (
    <TableRow className="border-t-2">
      <TableCell
        className="sticky left-0 bg-background text-sm text-muted-foreground"
        title="Gerencial: folha 2.03.* do grupo × % da receita bruta do mês sem a venda intercompany, menos a folha já lançada nesta empresa. Positivo = custo a mais para esta empresa. A soma entre as 3 empresas é zero; a DRE por CNPJ não muda."
      >
        Folha rateada (gerencial)
      </TableCell>
      {meses.map((mes) => {
        if (q.error) {
          return (
            <TableCell key={mes} role="alert" title={q.error.message} className="text-right text-sm text-status-error">
              erro
            </TableCell>
          );
        }
        if (q.isLoading || !q.data) {
          return <TableCell key={mes} className="text-right text-sm text-muted-foreground">…</TableCell>;
        }
        const c = celulaRateio(q.data.find((m) => m.ano === ano && m.mes === mes), company);
        if (c.estado !== 'valor') {
          return <TableCell key={mes} title={c.texto} className="text-right text-sm text-muted-foreground">—</TableCell>;
        }
        const baixa = c.confianca === 'baixa';
        return (
          <TableCell
            key={mes}
            title={baixa ? `Confiança baixa · ${c.texto}` : c.texto}
            className={`text-right text-sm ${baixa ? 'text-status-warning' : 'text-muted-foreground'}`}
          >
            {c.ajuste > 0 ? '+' : ''}{fmtCompact(c.ajuste)}{baixa ? '*' : ''}
          </TableCell>
        );
      })}
    </TableRow>
  );
}
