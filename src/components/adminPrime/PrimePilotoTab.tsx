// Prime PR-5 — aba "Piloto" do /admin/prime: coorte pré-registrada (oferta × controle) + painel.
// Spec 2026-07-09 §6. Honestidade: receita é PROVISÓRIA (o spec manda margem), pedidos e títulos SC
// nunca somados, sem controle/base/mês fechado = "—" com o motivo, nunca 0%.
import { useState } from 'react';
import { Check, ChevronsUpDown, FlaskConical, Trash2 } from 'lucide-react';
import { EmptyState } from '@/components/EmptyState';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Command, CommandEmpty, CommandGroup, CommandInput, CommandItem, CommandList } from '@/components/ui/command';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { desatualizado, estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { hojeSP } from '@/lib/prime/competencia';
import { formatBRL, formatData } from '@/lib/prime/format';
import {
  PISO_COBERTURA_CMC,
  REGUA_EXTERNA,
  margemConfiavel,
  type MotivoMargem,
  formatPontos,
  formatVariacao,
  type BracoPiloto,
  type ResumoBraco,
  type Serie,
} from '@/lib/prime/painel-piloto';
import { cn } from '@/lib/utils';
import { useBuscarClientes, type ClienteResumo } from '@/queries/usePrimeAdmin';
import {
  useCoortePiloto,
  useIncluirNaCoorte,
  usePainelPiloto,
  useRemoverDaCoorte,
} from '@/queries/usePrimePiloto';

const ROTULO_BRACO: Record<BracoPiloto, string> = { oferta: 'Oferta', controle: 'Controle' };

const TEXTO_MOTIVO: Record<MotivoMargem, string> = {
  sem_permissao: 'custo visível só para master ou perfil estratégico',
  sem_itens: 'sem itens medidos no período',
  nao_conciliado: 'itens não batem com o total dos pedidos',
  abaixo_piso: `cobertura de CMC abaixo de ${Math.round(PISO_COBERTURA_CMC * 100)}%`,
};

function CelulaSerie({ s, motivo }: { s: Serie | undefined; motivo?: MotivoMargem | null }) {
  if (!s) return <span className="text-muted-foreground">sem braço</span>;
  return (
    <div className="tabular-nums">
      <div>
        {s.base === null ? '—' : formatBRL(s.base)} → {s.piloto === null ? '—' : formatBRL(s.piloto)}
      </div>
      <div className="text-xs text-muted-foreground">
        {s.variacao !== null
          ? formatVariacao(s.variacao)
          : motivo
            ? TEXTO_MOTIVO[motivo]
            : s.piloto === null
              ? 'sem mês de piloto fechado'
              : 'base zero ou negativa — variação indefinida'}
      </div>
    </div>
  );
}

/** "87%" ou "sem itens" — cobertura ausente não é 0%. */
const pctCobertura = (c: number | null) => (c === null ? 'sem itens' : `${Math.floor(c * 100)}%`);

function FatosBraco({ nome, b }: { nome: string; b: ResumoBraco | null }) {
  if (!b) return <p className="text-sm text-muted-foreground">{nome}: ninguém registrado.</p>;
  return (
    <p className="text-sm">
      <span className="font-medium">{nome}:</span> {b.membros} cliente{b.membros === 1 ? '' : 's'}, {b.aderiram}{' '}
      com assinatura · {b.noComparativo} no comparativo (com o mês +1 fechado)
      {b.registradosAposConvite > 0 && (
        <span className="text-status-warning">
          {' '}
          · {b.registradosAposConvite} registrado{b.registradosAposConvite === 1 ? '' : 's'} depois do convite
        </span>
      )}
      <span className={margemConfiavel(b) ? 'text-muted-foreground' : 'text-status-warning'}>
        {b.motivoMargem === 'sem_permissao'
          ? ` · margem: ${TEXTO_MOTIVO.sem_permissao}`
          : ` · cobertura de CMC: base ${pctCobertura(b.coberturaCmc.base)}, piloto ${pctCobertura(b.coberturaCmc.piloto)}${
              b.motivoMargem ? ` (${TEXTO_MOTIVO[b.motivoMargem]})` : ''
            }`}
      </span>
    </p>
  );
}

function Painel({ temCoorte }: { temCoorte: boolean }) {
  const query = usePainelPiloto();
  const estado = estadoDeLeitura(query);
  const temDado = query.data !== undefined;
  const aviso = desatualizado(query, temDado);

  if (!temDado && naoConsegui(estado)) {
    return <AvisoLeituraFalhou oque="o painel do piloto" estado={estado} variante="bloco" />;
  }
  if (!temDado) return <PageSkeleton variant="list" />;

  const { resumo, cobertura, coberturaTruncada } = query.data;
  if (!resumo) {
    return temCoorte ? (
      <EmptyState
        icon={FlaskConical}
        tone="operational"
        title="Ainda sem mês de piloto fechado"
        description="A coorte está registrada. O comparativo começa quando o mês seguinte ao convite fechar."
      />
    ) : (
      <EmptyState
        icon={FlaskConical}
        tone="operational"
        title="Coorte vazia"
        description="Registre os clientes do piloto (oferta e controle pareado) ANTES do convite. O painel nasce da coorte."
      />
    );
  }

  const motivoDifMargem = resumo.oferta?.motivoMargem ?? resumo.controle?.motivoMargem ?? null;

  return (
    <div className="space-y-4" data-testid="prime-piloto-painel">
      {aviso && <AvisoLeituraFalhou oque="o painel do piloto (mostrando a última leitura)" estado={aviso} />}
      <p className="text-sm rounded-md border border-status-warning/40 bg-status-warning/5 p-3">
        <span className="font-medium">Margem bruta só sobre itens com custo real (CMC).</span> A diferença de margem só
        aparece com cobertura de CMC de pelo menos {Math.round(PISO_COBERTURA_CMC * 100)}% na base e no piloto dos dois
        braços, e com os itens batendo com o total dos pedidos; nunca é estimada para os itens sem custo. É a margem
        dos itens COBERTOS: se o mix migrar para itens sem CMC, ela muda sem mudança real — compare as coberturas
        abaixo. O custo é o CMC ATUAL do produto (não há CMC por data de
        venda). A afiação (Colacor SC) não tem custo no banco e segue como receita; os títulos são o valor de face e
        podem incluir a mensalidade do Prime, se ela for faturada pela SC.
      </p>

      <div className="overflow-x-auto">
        <table className="w-full text-sm">
          <thead className="text-left text-muted-foreground">
            <tr>
              <th className="py-2 pr-4 font-normal">
                Média por cliente-mês (base −6..−1 → piloto +1..+{resumo.horizonte})
              </th>
              <th className="py-2 pr-4 font-normal">Oferta</th>
              <th className="py-2 pr-4 font-normal">Controle</th>
              <th className="py-2 font-normal">Oferta − controle</th>
            </tr>
          </thead>
          <tbody>
            {(
              [
                ['Margem bruta Oben/Colacor (itens com CMC real)', 'margem', resumo.diferencaMargem],
                ['Receita de pedidos Oben/Colacor (data KPI)', 'pedidos', resumo.diferencaPedidos],
                ['Receita de títulos Colacor SC (emissão)', 'servicosSc', resumo.diferencaServicosSc],
              ] as const
            ).map(([rotulo, campo, dif]) => (
              <tr key={campo} className="border-t">
                <td className="py-2 pr-4">{rotulo}</td>
                <td className="py-2 pr-4">
                  <CelulaSerie
                    s={resumo.oferta?.[campo]}
                    motivo={campo === 'margem' ? resumo.oferta?.motivoMargem : null}
                  />
                </td>
                <td className="py-2 pr-4">
                  <CelulaSerie
                    s={resumo.controle?.[campo]}
                    motivo={campo === 'margem' ? resumo.controle?.motivoMargem : null}
                  />
                </td>
                <td className="py-2 tabular-nums" data-testid={`prime-piloto-dif-${campo}`}>
                  {dif !== null
                    ? formatPontos(dif)
                    : resumo.colisoesIdentidade > 0
                      ? 'suspenso (identidade)'
                      : campo === 'servicosSc' && resumo.scSemClienteValor > 0
                        ? 'parcial — títulos sem cliente'
                        : campo === 'margem' && motivoDifMargem
                          ? `suspenso — ${TEXTO_MOTIVO[motivoDifMargem]}`
                          : resumo.controle
                          ? '—'
                          : 'sem comparador'}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      <p className="text-xs text-muted-foreground">
        Régua externa (spec §6): inscritos {formatVariacao(REGUA_EXTERNA.oferta)} × não inscritos{' '}
        {formatVariacao(REGUA_EXTERNA.controle)}. O mês do convite (0) fica fora: mistura antes e depois. Quem
        recusou o convite segue na oferta; quem assinou por fora segue no controle.
      </p>

      <div className="space-y-1">
        {resumo.colisoesIdentidade > 0 && (
          <p className="text-sm text-status-error">
            {resumo.colisoesIdentidade} cliente{resumo.colisoesIdentidade === 1 ? '' : 's'} da coorte
            {resumo.colisoesIdentidade === 1 ? ' virou' : ' viraram'} o mesmo cadastro canônico depois do registro
            (alias ativado). Esses saem do comparativo e os deltas ficam suspensos até a reconciliação.
          </p>
        )}
        <FatosBraco nome="Oferta" b={resumo.oferta} />
        <FatosBraco nome="Controle" b={resumo.controle} />
        {resumo.scSemClienteValor > 0 && (
          <p className="text-sm text-status-warning">
            {formatBRL(resumo.scSemClienteValor)} em títulos da Colacor SC no período sem cliente identificado
            (fora de qualquer braço).
          </p>
        )}
        <p className="text-sm" data-testid="prime-piloto-cobertura">
          Extrato ≥ mensalidade:{' '}
          {cobertura
            ? `${cobertura.alcancou} de ${cobertura.total} meses-assinante fechados`
            : 'nenhum mês-assinante fechado ainda'}
          {coberturaTruncada && <span className="text-status-warning"> (amostra: passou do teto de leitura)</span>}
        </p>
      </div>
    </div>
  );
}

function IncluirMembro() {
  const [busca, setBusca] = useState('');
  const [aberto, setAberto] = useState(false);
  const [cliente, setCliente] = useState<ClienteResumo | null>(null);
  const [braco, setBraco] = useState<BracoPiloto>('oferta');
  const [par, setPar] = useState('');
  const [convidadoEm, setConvidadoEm] = useState(hojeSP());
  const [motivo, setMotivo] = useState('');
  const { data: clientes, isFetching } = useBuscarClientes(busca, { incluirNaoAprovados: true });
  const incluir = useIncluirNaCoorte();

  const enviar = () => {
    if (!cliente || !convidadoEm) return;
    incluir.mutate(
      { customer_user_id: cliente.user_id, braco, par: par.trim() || null, data_convite: convidadoEm, motivo: motivo.trim() || null },
      { onSuccess: () => { setCliente(null); setPar(''); setMotivo(''); } },
    );
  };

  return (
    <div className="grid gap-3 md:grid-cols-6 items-end">
      <div className="md:col-span-2 space-y-1">
        <Label>Cliente</Label>
        <Popover open={aberto} onOpenChange={setAberto}>
          <PopoverTrigger asChild>
            <Button type="button" variant="outline" role="combobox" aria-expanded={aberto} className="w-full justify-between font-normal">
              <span className="truncate">{cliente ? cliente.razao_social || cliente.name : 'Buscar cliente…'}</span>
              <ChevronsUpDown className="ml-2 h-4 w-4 shrink-0 opacity-50" />
            </Button>
          </PopoverTrigger>
          <PopoverContent className="w-[var(--radix-popover-trigger-width)] p-0" align="start">
            <Command shouldFilter={false}>
              <CommandInput placeholder="Nome, razão social ou documento" value={busca} onValueChange={setBusca} />
              <CommandList>
                <CommandEmpty>
                  {isFetching ? 'Buscando…' : busca.trim().length < 2 ? 'Digite pelo menos 2 caracteres' : 'Nenhum cliente encontrado'}
                </CommandEmpty>
                <CommandGroup>
                  {(clientes ?? []).map((c) => (
                    <CommandItem key={c.user_id} value={c.user_id} onSelect={() => { setCliente(c); setAberto(false); }}>
                      <Check className={cn('mr-2 h-4 w-4', cliente?.user_id === c.user_id ? 'opacity-100' : 'opacity-0')} />
                      <span className="truncate">
                        {c.name}
                        {c.razao_social && c.razao_social !== c.name && <span className="text-muted-foreground"> · {c.razao_social}</span>}
                      </span>
                    </CommandItem>
                  ))}
                </CommandGroup>
              </CommandList>
            </Command>
          </PopoverContent>
        </Popover>
      </div>
      <div className="space-y-1">
        <Label>Braço</Label>
        <div className="flex gap-1">
          {(['oferta', 'controle'] as const).map((b) => (
            <Button key={b} type="button" size="sm" variant={braco === b ? 'default' : 'outline'} onClick={() => setBraco(b)}>
              {ROTULO_BRACO[b]}
            </Button>
          ))}
        </div>
      </div>
      <div className="space-y-1">
        <Label htmlFor="piloto-par">Par</Label>
        <Input id="piloto-par" value={par} onChange={(e) => setPar(e.target.value)} placeholder="ex.: Divinópolis-1" />
      </div>
      <div className="space-y-1">
        <Label htmlFor="piloto-convite">Data do convite</Label>
        <Input id="piloto-convite" type="date" value={convidadoEm} onChange={(e) => setConvidadoEm(e.target.value)} />
      </div>
      <Button type="button" onClick={enviar} disabled={!cliente || !convidadoEm || incluir.isPending}>
        Incluir
      </Button>
      <div className="md:col-span-6 space-y-1">
        <Label htmlFor="piloto-motivo">Critério do pareamento (opcional)</Label>
        <Input id="piloto-motivo" value={motivo} onChange={(e) => setMotivo(e.target.value)} placeholder="cidade, segmento, ticket" />
      </div>
    </div>
  );
}

function Coorte() {
  const query = useCoortePiloto();
  const remover = useRemoverDaCoorte();
  const estado = estadoDeLeitura(query);
  if (query.data === undefined && naoConsegui(estado)) {
    return <AvisoLeituraFalhou oque="a coorte do piloto" estado={estado} variante="bloco" />;
  }
  if (query.data === undefined) return <PageSkeleton variant="list" />;
  if (query.data.length === 0) return <p className="text-sm text-muted-foreground">Nenhum cliente registrado.</p>;
  return (
    <ul className="divide-y text-sm" data-testid="prime-piloto-coorte">
      {query.data.map((m) => (
        <li key={m.customer_user_id} className="flex items-center gap-3 py-2">
          <Badge variant={m.braco === 'oferta' ? 'default' : 'secondary'}>{ROTULO_BRACO[m.braco]}</Badge>
          <span className="flex-1 truncate">{m.nome ?? 'cliente sem perfil'}</span>
          {m.par && <span className="text-muted-foreground">par {m.par}</span>}
          <span className="text-muted-foreground tabular-nums">convite {formatData(m.data_convite)}</span>
          <Button
            type="button"
            size="icon"
            variant="ghost"
            aria-label="Remover da coorte"
            disabled={remover.isPending}
            onClick={() => remover.mutate(m.customer_user_id)}
          >
            <Trash2 className="h-4 w-4" />
          </Button>
        </li>
      ))}
    </ul>
  );
}

export function PrimePilotoTab() {
  const coorte = useCoortePiloto();
  return (
    <div className="space-y-8">
      <section className="space-y-3">
        <h2 className="text-lg font-semibold">Painel</h2>
        <Painel temCoorte={(coorte.data?.length ?? 0) > 0} />
      </section>
      <section className="space-y-3">
        <h2 className="text-lg font-semibold">Coorte</h2>
        <p className="text-sm text-muted-foreground">
          Registre cada cliente com o braço e a data do convite antes de abordá-lo. Ninguém troca de braço; dá para
          remover só nas primeiras 24h do registro ou enquanto o convite estiver no futuro.
        </p>
        <IncluirMembro />
        <Coorte />
      </section>
    </div>
  );
}
