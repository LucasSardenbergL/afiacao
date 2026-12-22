import { Loader2, MoreHorizontal, Stethoscope, Truck } from 'lucide-react';
import type { Tables } from '@/integrations/supabase/types';
import { decodeHtmlEntities, cn } from '@/lib/utils';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { RotuloItensDaNf } from '@/components/recebimento/RotuloItensDaNf';
import { situacaoItensNf } from '@/lib/recebimento/itens-da-nf';
import { formatarDataEmissao, idadeNaFila, motivoEhAvisoReservado, proximaAcao } from '@/lib/recebimento/lista';
import { rotuloFornecedor } from '@/lib/recebimento/fornecedor';

type NfeItem = Pick<
  Tables<'nfe_recebimento_itens'>,
  'id' | 'status_item' | 'quantidade_conferida' | 'quantidade_esperada'
>;
type CteAssociado = Pick<Tables<'cte_associados'>, 'id' | 'valor_frete'>;

/** Colunas que a lista lê — sem `xml_completo` (o `select('*')` antigo trazia o XML de cada NF-e). */
export const COLUNAS_LISTA =
  'id, numero_nfe, serie_nfe, razao_social_emitente, cnpj_emitente, chave_acesso, data_emissao, valor_total, status, omie_id_receb, warehouse_id, efetivacao_erro, divergencia_aceita_em, nfe_divergencia_aceita(leitura_incompleta), ' +
  'nfe_recebimento_itens(id, status_item, quantidade_conferida, quantidade_esperada), cte_associados(id, valor_frete)';

type AceiteNaLista = { leitura_incompleta: boolean };
/** O PostgREST devolve objeto ou lista conforme a relação que ele deduz; as duas formas valem. */
const aceiteIncompleto = (a: AceiteNaLista | AceiteNaLista[] | null | undefined) => (Array.isArray(a) ? a[0] : a)?.leitura_incompleta === true;

export type NfeDaLista = Pick<
  Tables<'nfe_recebimentos'>,
  'id' | 'numero_nfe' | 'serie_nfe' | 'razao_social_emitente' | 'cnpj_emitente' | 'chave_acesso' | 'data_emissao' | 'valor_total' | 'status' | 'omie_id_receb' | 'warehouse_id' | 'efetivacao_erro'
> & {
  nfe_recebimento_itens: NfeItem[] | null;
  cte_associados: CteAssociado[] | null;
  /** Efetivada por ACEITE de divergência (db/2026-12-22-recebimento-aceite-divergencia.sql), não porque bateu. */
  divergencia_aceita_em: string | null;
  /** O registro do aceite (1 por NF). `leitura_incompleta`: o Omie não informou tudo (db/2026-12-24-recebimento-saida-nf-travada.sql). */
  nfe_divergencia_aceita?: AceiteNaLista | AceiteNaLista[] | null;
};

// `descartado`: cabeçalho que não é recebimento de mercadoria (ex.: CT-e de frete importado como NF-e
// até a v1.5 da omie-nfe-recebimento-sync). Fica no banco, com o motivo em `observacoes`, mas sai da
// lista de conferência e de toda contagem de pendência (docs/historico/nfe-recebimento-ignora-cte.md).
// `conferido` entra no 1.5: com a escrita do app no Omie desligada, a NF conferida é recebida no
// Omie e fechada aqui por "Já recebida no Omie?" (Codex código 1.5 P1.1).
const STATUS_RECONCILIAVEIS: ReadonlySet<string> = new Set(['pendente', 'divergencia', 'conferido']);
/** Na busca, toda NF-e ainda não efetivada pode ser consultada no Omie (é o único botão dela). */
const STATUS_RECONCILIAVEIS_CONSULTA: ReadonlySet<string> = new Set([
  'pendente', 'em_conferencia', 'divergencia', 'conferido', 'falha_efetivacao', 'efetivacao_parcial',
]);

const STATUS_CONFIG: Record<string, { label: string; className: string }> = {
  pendente: { label: 'Pendente', className: 'bg-status-warning-bg text-status-warning-foreground' },
  em_conferencia: { label: 'Em Conferência', className: 'bg-status-info-bg text-status-info-foreground' },
  divergencia: { label: 'Divergência', className: 'bg-status-error-bg text-status-error-foreground' },
  conferido: { label: 'Conferido', className: 'bg-status-success-bg text-status-success-foreground' },
  efetivado: { label: 'Efetivado', className: 'bg-muted text-muted-foreground' },
  falha_efetivacao: { label: 'Falha na efetivação', className: 'bg-status-error-bg text-status-error-foreground' },
  efetivacao_parcial: { label: 'Efetivação parcial', className: 'bg-status-warning-bg text-status-warning-foreground' },
  descartado: { label: 'Descartado', className: 'bg-muted text-muted-foreground' },
};

const EFETIVADO_COM_DIVERGENCIA = { label: 'Efetivado com divergência', className: 'bg-status-warning-bg text-status-warning-foreground' };
const EFETIVADO_INCOMPLETO = { ...EFETIVADO_COM_DIVERGENCIA, label: 'Efetivado sem conferência completa' };

function formatCurrency(value: number | null) {
  if (value == null) return '—';
  return new Intl.NumberFormat('pt-BR', { style: 'currency', currency: 'BRL' }).format(value);
}

/** Idade com tom: até 3 dias neutro, até 10 alerta, além disso erro. */
function tomDaIdade(dias: number) {
  return dias > 10 ? 'text-status-error' : dias > 3 ? 'text-status-warning' : 'text-muted-foreground';
}

export function TabelaRecebimentos({
  nfes,
  hoje,
  efetivando,
  diagnosticando,
  onAbrir,
  onEfetivar,
  onDiagnosticar,
  somenteConsulta = false,
}: {
  nfes: NfeDaLista[];
  /** Data de negócio em SP (AAAA-MM-DD), base da idade. */
  hoje: string;
  efetivando: string | null;
  diagnosticando: string | null;
  onAbrir: (nfe: NfeDaLista) => void;
  /** `efetivar` escreve no Omie; `reconciliar` só consulta e fecha se o Omie já recebeu. */
  onEfetivar: (nfeId: string, acao: 'efetivar' | 'reconciliar') => void;
  onDiagnosticar: (nfeId: string, numero: string) => void;
  /** Aba Buscar (PR 1.4): sem Efetivar/Reprocessar — só "Já recebida no Omie?", que apenas consulta. */
  somenteConsulta?: boolean;
}) {
  return (
    <div className="rounded-md border overflow-x-auto">
      <Table className="text-sm">
        <TableHeader>
          <TableRow>
            <TableHead>NF-e</TableHead>
            <TableHead>Fornecedor</TableHead>
            <TableHead className="whitespace-nowrap">Emissão</TableHead>
            <TableHead className="text-right" title="Dias desde a emissão, para NF-es em aberto">Idade</TableHead>
            <TableHead className="text-right">Valor</TableHead>
            <TableHead>Itens</TableHead>
            <TableHead>Status</TableHead>
            <TableHead>Próxima ação</TableHead>
            <TableHead className="text-right"><span className="sr-only">Ações</span></TableHead>
          </TableRow>
        </TableHeader>
        <TableBody>
          {nfes.map((nfe) => {
            const itens = nfe.nfe_recebimento_itens ?? [];
            const totalItens = itens.length;
            const conferidos = itens.filter((i) => i.status_item === 'conferido').length;
            const situacaoItens = situacaoItensNf(nfe.status, itens);
            const ctes = nfe.cte_associados ?? [];
            const totalFrete = ctes.reduce((s, c) => s + (c.valor_frete ?? 0), 0);
            const status = nfe.status;
            const config = status === 'efetivado' && nfe.divergencia_aceita_em ? (aceiteIncompleto(nfe.nfe_divergencia_aceita) ? EFETIVADO_INCOMPLETO : EFETIVADO_COM_DIVERGENCIA) : STATUS_CONFIG[status] ?? { label: status, className: 'bg-muted text-muted-foreground' };
            const idade = idadeNaFila(status, nfe.data_emissao, hoje);
            const acao = proximaAcao(status);

            const isClickable = status === 'pendente' || status === 'em_conferencia';
            // Reconciliar: o Omie já recebeu (humano) e o app ficou pendente → marca efetivado (read-only no Omie).
            const reconciliaveis = somenteConsulta ? STATUS_RECONCILIAVEIS_CONSULTA : STATUS_RECONCILIAVEIS;
            const canReconciliar = reconciliaveis.has(status) && nfe.omie_id_receb != null;
            const canReprocessar = !somenteConsulta && (status === 'falha_efetivacao' || status === 'efetivacao_parcial');
            const acionando = efetivando === nfe.id;

            return (
              <TableRow
                key={nfe.id}
                data-testid="linha-nfe"
                className={cn(isClickable && 'cursor-pointer')}
                onClick={() => isClickable && onAbrir(nfe)}
                tabIndex={isClickable ? 0 : undefined}
                onKeyDown={(e) => {
                  if (isClickable && e.key === 'Enter') onAbrir(nfe);
                }}
              >
                <TableCell className="py-2 whitespace-nowrap">
                  <span className="font-medium text-foreground">{nfe.numero_nfe}</span>
                  {nfe.serie_nfe && <span className="ml-1 text-xs text-muted-foreground">s{nfe.serie_nfe}</span>}
                </TableCell>
                <TableCell className="py-2 max-w-[260px] truncate text-muted-foreground">
                  {rotuloFornecedor({ ...nfe, razao_social_emitente: decodeHtmlEntities(nfe.razao_social_emitente) }) ?? 'Fornecedor não identificado'}
                </TableCell>
                <TableCell className="py-2 whitespace-nowrap text-muted-foreground">
                  {formatarDataEmissao(nfe.data_emissao)}
                </TableCell>
                <TableCell className={cn('py-2 text-right tabular-nums', idade != null && tomDaIdade(idade))}>
                  {idade != null ? `${idade} d` : ''}
                </TableCell>
                <TableCell className="py-2 text-right tabular-nums whitespace-nowrap">
                  <span className="font-medium text-foreground">{formatCurrency(nfe.valor_total)}</span>
                  {ctes.length > 0 && (
                    <span className="ml-2 inline-flex items-center gap-1 text-xs text-muted-foreground" title="Frete (CT-e)">
                      <Truck className="h-3 w-3" />
                      {formatCurrency(totalFrete)}
                    </span>
                  )}
                </TableCell>
                <TableCell className="py-2 text-xs whitespace-nowrap">
                  {situacaoItens === 'com_itens' ? (
                    <span className="text-muted-foreground">
                      <span>{totalItens} {totalItens === 1 ? 'item' : 'itens'}</span>
                      {' · '}
                      <span className={cn(conferidos === totalItens ? 'text-status-success' : 'text-status-warning')}>
                        {conferidos} de {totalItens} conferidos
                      </span>
                    </span>
                  ) : (
                    <RotuloItensDaNf situacao={situacaoItens} />
                  )}
                </TableCell>
                <TableCell className="py-2">
                  <Badge className={cn('text-xs whitespace-nowrap', config.className)}>{config.label}</Badge>
                  {/* O impedimento da última tentativa (recusa sem efeito, falha ou parcial): a recusa
                      pré-escrita não muda o status, então o motivo é o que diz por que a NF ainda está aqui. */}
                  {nfe.efetivacao_erro && (status === 'conferido' || status === 'falha_efetivacao' || status === 'efetivacao_parcial') && (
                    // Aviso de prefixo reservado (1.5-C2b-i P2.6: "NÃO receba manualmente no Omie…") sai INTEIRO — cortado,
                    // escondia a instrução que evita a 2ª entrada de estoque.
                    <p
                      className={cn('mt-1 max-w-[16rem] text-xs text-muted-foreground', !motivoEhAvisoReservado(nfe.efetivacao_erro) && 'line-clamp-2')}
                      title={nfe.efetivacao_erro} data-testid="motivo-efetivacao"
                    >
                      {nfe.efetivacao_erro}
                    </p>
                  )}
                </TableCell>
                <TableCell className="py-2 text-xs whitespace-nowrap" data-testid="proxima-acao">
                  {acao ?? <span className="text-muted-foreground">—</span>}
                </TableCell>
                <TableCell className="py-2">
                  <div className="flex items-center justify-end gap-1.5">
                    {/* Diagnóstico read-only (JSON cru do Omie) é ferramenta técnica: fica num menu (D9). */}
                    {nfe.omie_id_receb != null && (
                      <DropdownMenu>
                        <DropdownMenuTrigger asChild>
                          <Button
                            size="sm"
                            variant="ghost"
                            onClick={(e) => e.stopPropagation()}
                            disabled={diagnosticando === nfe.id}
                            aria-label="Mais ações"
                          >
                            {diagnosticando === nfe.id ? (
                              <Loader2 className="h-4 w-4 animate-spin" />
                            ) : (
                              <MoreHorizontal className="h-4 w-4" />
                            )}
                          </Button>
                        </DropdownMenuTrigger>
                        <DropdownMenuContent align="end" onClick={(e) => e.stopPropagation()}>
                          <DropdownMenuItem onSelect={() => onDiagnosticar(nfe.id, nfe.numero_nfe)}>
                            <Stethoscope className="h-4 w-4 mr-2" />
                            Ver resposta do Omie (técnico)
                          </DropdownMenuItem>
                        </DropdownMenuContent>
                      </DropdownMenu>
                    )}
                    {status === 'conferido' && !somenteConsulta && (
                      <Button size="sm" onClick={(e) => { e.stopPropagation(); onEfetivar(nfe.id, 'efetivar'); }} disabled={acionando}>
                        {acionando ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Efetivar'}
                      </Button>
                    )}
                    {canReconciliar && (
                      <Button
                        size="sm"
                        variant="outline"
                        onClick={(e) => { e.stopPropagation(); onEfetivar(nfe.id, 'reconciliar'); }}
                        disabled={acionando}
                        // O botão consulta o Omie: se a NF-e já foi recebida lá, fecha aqui como efetivada;
                        // se não, devolve "confira no app antes" — o rótulo diz isso (D10).
                        title="Consulta o Omie: se esta NF-e já foi recebida lá, ela é fechada aqui. Se ainda não foi, a NF-e precisa ser conferida."
                      >
                        {acionando ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Já recebida no Omie?'}
                      </Button>
                    )}
                    {canReprocessar && (
                      <Button
                        size="sm"
                        variant="outline"
                        onClick={(e) => { e.stopPropagation(); onEfetivar(nfe.id, 'efetivar'); }}
                        disabled={acionando}
                      >
                        {acionando ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Reprocessar'}
                      </Button>
                    )}
                  </div>
                </TableCell>
              </TableRow>
            );
          })}
        </TableBody>
      </Table>
    </div>
  );
}
