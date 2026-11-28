import { Badge } from '@/components/ui/badge';
import { Input } from '@/components/ui/input';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { ALL_COMPANIES, COMPANIES, type Company } from '@/contexts/CompanyContext';
import { useUrlState } from '@/hooks/useUrlState';
import { useConferenciaSaldo } from '@/hooks/useFinanceiroConferenciaSaldo';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { formatPrecoOuAusente } from '@/lib/format';
import {
  mesFechadoAnterior,
  resumirConferencia,
  seloN1,
  seloN2,
  type ContaConferencia,
  type Selo,
} from '@/lib/financeiro/conferencia-saldo';
import { hojeSaoPaulo } from '@/lib/financeiro/extrato/saldo-manual';

const COR_TOM: Record<Selo['tom'], string> = {
  sucesso: 'bg-status-success-bg text-status-success',
  erro: 'bg-status-error-bg text-status-error',
  neutro: 'bg-muted text-muted-foreground',
};

function SeloBadge({ selo }: { selo: Selo }) {
  return (
    <Badge variant="outline" className={`border-0 ${COR_TOM[selo.tom]}`} title={selo.texto}>
      {selo.rotulo}
    </Badge>
  );
}

function ehEmpresa(v: string): v is Company {
  return (ALL_COMPANIES as string[]).includes(v);
}

function LinhaConta({ c }: { c: ContaConferencia }) {
  return (
    <TableRow className={c.ativo ? undefined : 'text-muted-foreground'}>
      <TableCell className="font-medium" title={c.lidoEm ? `Saldo do Omie lido em ${new Date(c.lidoEm).toLocaleString('pt-BR')}` : 'Saldo do Omie não lido'}>
        {c.descricao}
        {!c.ativo && <span className="ml-1 text-xs">(inativa)</span>}
      </TableCell>
      <TableCell className="text-right tabular-nums">{formatPrecoOuAusente(c.saldoInicio)}</TableCell>
      <TableCell className="text-right tabular-nums">{formatPrecoOuAusente(c.saldoFim)}</TableCell>
      <TableCell className="text-right tabular-nums">{formatPrecoOuAusente(c.variacaoOmie)}</TableCell>
      <TableCell className="text-right tabular-nums" title={`${c.linhasEspelho} movimentações no mês`}>
        {formatPrecoOuAusente(c.variacaoEspelho)}
      </TableCell>
      <TableCell className="text-right tabular-nums">{formatPrecoOuAusente(c.n1Diferenca)}</TableCell>
      <TableCell><SeloBadge selo={seloN1(c)} /></TableCell>
      <TableCell
        className="text-right tabular-nums"
        title={`Soma Omie das contas do banco: ${formatPrecoOuAusente(c.saldoOmieFimBanco)} · diferença ${formatPrecoOuAusente(c.n2Diferenca)}`}
      >
        {formatPrecoOuAusente(c.saldoBancoFim)}
      </TableCell>
      <TableCell className="text-right tabular-nums">{formatPrecoOuAusente(c.n2Diferenca)}</TableCell>
      <TableCell className="text-xs text-muted-foreground whitespace-nowrap">
        {c.lidoEm ? new Date(c.lidoEm).toLocaleDateString('pt-BR') : '—'}
      </TableCell>
      <TableCell><SeloBadge selo={seloN2(c)} /></TableCell>
    </TableRow>
  );
}

/**
 * Conferência de saldo do mês fechado (item 7 da DRE): N1 Omie × movimentações e N2 banco × Omie, por conta
 * Omie da empresa. Os valores ausentes aparecem como "—" com o motivo no selo, nunca R$ 0.
 */
export function ConferenciaSaldoMes() {
  const [estado, setEstado] = useUrlState({ confEmpresa: 'oben', confMes: mesFechadoAnterior(hojeSaoPaulo()) });
  const empresa: Company = ehEmpresa(estado.confEmpresa) ? estado.confEmpresa : 'oben';
  const q = useConferenciaSaldo(empresa, estado.confMes);
  const resumo = q.data ? resumirConferencia(q.data.contas) : null;

  return (
    <div className="space-y-3">
      <div className="flex flex-wrap items-center gap-2">
        <Select value={empresa} onValueChange={(v) => setEstado({ confEmpresa: v })}>
          <SelectTrigger className="w-[180px]" aria-label="Empresa da conferência"><SelectValue /></SelectTrigger>
          <SelectContent>
            {ALL_COMPANIES.map((c) => <SelectItem key={c} value={c}>{COMPANIES[c].shortName}</SelectItem>)}
          </SelectContent>
        </Select>
        <Input
          type="month"
          className="w-[170px]"
          aria-label="Mês da conferência"
          value={estado.confMes}
          onChange={(e) => setEstado({ confMes: e.target.value })}
        />
        {q.data && (
          <span className="text-xs text-muted-foreground">
            Tolerância {formatPrecoOuAusente(q.data.tolerancia)} · saldo do Omie lido no 1º dia do mês e do seguinte
          </span>
        )}
      </div>

      {q.isLoading && <PageSkeleton variant="list" />}
      {q.isError && (
        <p className="text-sm text-status-error">Não foi possível carregar a conferência: {mensagemDeErro(q.error)}</p>
      )}
      {resumo && q.data && (
        <>
          <p className="text-sm text-muted-foreground">
            {resumo.total} contas · Omie × movimentações: {resumo.n1Confere} conferem, {resumo.n1Diverge} divergem,
            {' '}{resumo.n1SemLeitura} sem leitura · Banco × Omie: {resumo.n2Confere} conferem, {resumo.n2Diverge} divergem,
            {' '}{resumo.n2SemExtrato} sem extrato, {resumo.n2SemVinculo} sem conta bancária, {resumo.n2SemLeitura} sem leitura.
            {' '}Movimentações lançadas depois da leitura do Omie aparecem como divergência até a próxima leitura.
          </p>
          <div className="overflow-x-auto">
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Conta Omie</TableHead>
                  <TableHead className="text-right">Saldo início</TableHead>
                  <TableHead className="text-right">Saldo fim</TableHead>
                  <TableHead className="text-right">Variação Omie</TableHead>
                  <TableHead className="text-right">Movimentações</TableHead>
                  <TableHead className="text-right">Diferença</TableHead>
                  <TableHead>Omie</TableHead>
                  <TableHead className="text-right">Saldo banco</TableHead>
                  <TableHead className="text-right">Dif. banco</TableHead>
                  <TableHead>Lido em</TableHead>
                  <TableHead>Banco</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {q.data.contas.map((c) => <LinhaConta key={c.omieNcodcc} c={c} />)}
              </TableBody>
            </Table>
          </div>
        </>
      )}
    </div>
  );
}
