// Tela avulsa "Embalagem econômica" — consulta de compra MANUAL.
// Para itens comprados fora do ciclo automático de reposição (ex.: concentrados WP
// da Sayerlack, que existem em quart e galão): informa-se quanto precisa e o app
// recomenda o que comprar (uma embalagem ou a mistura) pelo custo total. É uma calculadora de
// decisão — a compra é feita no Omie; esta tela não fecha o ciclo (decisão de design,
// confirmada por consult Codex: não fingir automação que não existe).
// Spec: docs/superpowers/specs/2026-06-04-embalagem-economica-design.md
import { useMemo, useState } from 'react';
import { useMutation, useQueryClient } from '@tanstack/react-query';
import { toast } from 'sonner';
import { supabase } from '@/integrations/supabase/client';
import { exigirEscritaCompras, usePodeEscreverCompras } from '@/components/reposicao/escrita-compras';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Button } from '@/components/ui/button';
import { Badge } from '@/components/ui/badge';
import { Package, Info, RefreshCw, Download } from 'lucide-react';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { EmptyState } from '@/components/EmptyState';
import { descreverCompra, escolherEmbalagemEconomica } from '@/lib/reposicao/embalagem-helpers';
import { useEmbalagemConsulta, type GrupoEmbalagem } from '@/components/reposicao/embalagem/useEmbalagemConsulta';
import { EmbalagensDesativadas } from '@/components/reposicao/embalagem/EmbalagensDesativadas';
import { MembroRetratoAcoes } from '@/components/reposicao/embalagem/MembroRetratoAcoes';
import { useMembrosRetrato, type MembroRetrato } from '@/components/reposicao/embalagem/useMembrosRetrato';
import { PrecoEmbalagemDialog } from '@/components/reposicao/embalagem/PrecoEmbalagemDialog';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { AvisoDadosSoMaster } from '@/components/reposicao/AvisoSoMaster';

// Feature Oben-only por enquanto (sku_embalagem_equivalencia grava 'oben' minúsculo).
const EMPRESA = 'oben';

function formatBRL(v: number | null | undefined) {
  return new Intl.NumberFormat('pt-BR', { style: 'currency', currency: 'BRL' }).format(Number(v ?? 0));
}

const formatQtd = (v: number) => v.toLocaleString('pt-BR', { maximumFractionDigits: 2 });

function motivoSemSobra(g: GrupoEmbalagem) {
  if (!g.cm_disponivel) return 'Custo de capital da empresa não cadastrado';
  if (g.sem_giro_motivo === 'litragem') return 'Litragem das embalagens ausente ou incoerente no cadastro, então o giro não pode ser convertido';
  if (g.sem_giro_motivo === 'calculo_parado') return 'Nenhum giro foi recalculado nos últimos dias; o cálculo diário pode ter parado';
  return 'Sem giro recente de venda';
}

function GrupoCard({ grupo, limiar, retratos, podeAgir }: {
  grupo: GrupoEmbalagem;
  limiar: number;
  retratos: MembroRetrato[];
  podeAgir: boolean;
}) {
  const [necessidadeStr, setNecessidadeStr] = useState('1');
  const [dialogOpen, setDialogOpen] = useState(false);
  const necessidade = Number(necessidadeStr.replace(',', '.'));

  const descPorSku = useMemo(
    () => Object.fromEntries(grupo.membros.map((m) => [m.sku_codigo_omie, m.descricao])),
    [grupo.membros],
  );

  const inativas = useMemo(
    () => new Set(grupo.membros.filter((m) => m.inativa_no_omie).map((m) => m.sku_codigo_omie)),
    [grupo.membros],
  );

  const decisao = useMemo(
    () =>
      escolherEmbalagemEconomica({
        necessidade_base: Number.isFinite(necessidade) ? necessidade : 0,
        opcoes: grupo.membros.map((m) => ({
          sku_codigo_omie: m.sku_codigo_omie,
          fator_para_base: m.fator_para_base,
          preco: m.preco,
          preco_status: m.preco_status,
          inativa: inativas.has(m.sku_codigo_omie),
        })),
        params: {
          custo_capital_anual: grupo.custo_capital_anual,
          limiar_minimo_economia_rs: limiar,
          demanda_base_diaria: grupo.cm_disponivel ? grupo.demanda_base : null,
          estoque_base: grupo.estoque_base,
        },
      }),
    [grupo, necessidade, limiar, inativas],
  );

  const rotulo = (sku: string) => descPorSku[sku] ?? sku;

  return (
    <Card>
      <CardHeader className="py-3">
        <CardTitle className="text-base flex items-center gap-2">
          <Package className="h-4 w-4" /> {grupo.titulo}
        </CardTitle>
        <CardDescription>
          Unidade-base: {grupo.unidade_base} · {grupo.membros.length} embalagens
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-3">
        {/* Preços atuais por embalagem */}
        <div className="grid gap-2 sm:grid-cols-2">
          {grupo.membros.map((m) => (
            <div key={m.sku_codigo_omie} className="border rounded p-2 text-sm">
              <div className="font-medium">{m.descricao}</div>
              <div className="text-muted-foreground text-xs font-tabular">
                cód {m.sku_codigo_omie} · {m.fator_para_base} {grupo.unidade_base}/embalagem
              </div>
              <div className="mt-1">
                {m.preco != null ? (
                  <>
                    {formatBRL(m.preco)} <span className="text-muted-foreground text-xs">/ embalagem</span>
                  </>
                ) : (
                  <span className="text-status-warning">sem preço</span>
                )}
                {m.preco_status === 'stale' && <span className="text-status-warning text-xs"> · ⚠ desatualizado</span>}
              </div>
              {retratos.filter((r) => r.sku_codigo_omie === m.sku_codigo_omie).map((r) => (
                <MembroRetratoAcoes key={r.sku_codigo_omie} empresa={EMPRESA} membro={r} podeAgir={podeAgir} />
              ))}
            </div>
          ))}
        </div>

        {/* Necessidade + atualizar preços */}
        <div className="flex items-end gap-2 flex-wrap">
          <div className="flex-1 min-w-[160px] max-w-[220px]">
            <Label htmlFor={`nec-${grupo.grupo_id}`}>Quanto preciso? (em {grupo.unidade_base})</Label>
            <Input
              id={`nec-${grupo.grupo_id}`}
              type="text"
              inputMode="decimal"
              value={necessidadeStr}
              onChange={(e) => setNecessidadeStr(e.target.value)}
            />
          </div>
          <Button variant="outline" size="sm" onClick={() => setDialogOpen(true)}>
            Atualizar preços
          </Button>
        </div>

        {/* Recomendação */}
        {!grupo.situacao_omie_lida ? (
          <div className="text-status-warning text-sm">
            Não foi possível ler quais embalagens estão ativas no Omie, então não há indicação de compra. Recarregue a página.
          </div>
        ) : decisao.status === 'indisponivel' ? (
          <div className="text-muted-foreground text-sm">
            {decisao.flags.includes('necessidade_invalida')
              ? 'Informe uma quantidade maior que zero.'
              : decisao.flags.includes('todas_inativas')
                ? 'Todas as embalagens deste grupo estão inativas no Omie. Se reativar uma lá, ela volta para a conta na próxima atualização diária.'
                : inativas.size > 0
                  ? 'Informe o preço da embalagem ativa pra ver a recomendação.'
                  : 'Informe os preços das duas embalagens pra ver a recomendação.'}
          </div>
        ) : (
          <div className="rounded-md bg-muted/40 border p-3 text-sm space-y-1">
            <div className="font-medium">Compre {descreverCompra(decisao.compra, rotulo)}</div>
            <div className="text-muted-foreground">
              custo {formatBRL(decisao.custo_direto)}
              {decisao.economia_vs_alternativa > 0 && (
                <> · {decisao.flags.includes('economia_estimada')
                  ? `vantagem estimada de ${formatBRL(decisao.economia_vs_alternativa)} sobre a 2ª opção, contando a sobra e o capital parado`
                  : `${formatBRL(decisao.economia_vs_alternativa)} a menos que a 2ª opção`}</>
              )}
              {decisao.excedente_base > 0 && (
                <>
                  {' '}· sobra {formatQtd(decisao.excedente_base)} {grupo.unidade_base}
                  {decisao.dias_escoamento_sobra != null
                    ? ` — acaba em ~${Math.ceil(decisao.dias_escoamento_sobra)}d ${decisao.flags.includes('estoque_nao_lido') ? '(sem contar o estoque atual, que não foi lido)' : 'contando o estoque atual e esta compra'}`
                    : ''}
                </>
              )}
            </div>
            <div className="flex flex-wrap gap-2 pt-1">
              {decisao.planos.map((p) => (
                <Badge key={descreverCompra(p.itens, String)} variant={p.itens === decisao.compra ? 'default' : 'outline'}>
                  {descreverCompra(p.itens, rotulo)}: {formatBRL(p.custo_direto)}
                  {p.excedente_base > 0 ? ` · sobra ${formatQtd(p.excedente_base)}` : ''}
                </Badge>
              ))}
            </div>
            {decisao.status === 'marginal' && (
              <div className="text-status-warning text-xs">
                Quase empate — levar mais renderia menos que {formatBRL(limiar)}, então a indicação é a de menor sobra.
              </div>
            )}
            {decisao.flags.includes('preco_desatualizado') && (
              <div className="text-status-warning text-xs">Preço pode estar desatualizado — confira no portal e atualize.</div>
            )}
            {inativas.size > 0 && (
              <div className="text-muted-foreground text-xs">
                Fora da conta, por estar inativa no Omie: {[...inativas].map(rotulo).join(', ')}.
              </div>
            )}
            {decisao.planos.length > 1 && decisao.flags.includes('escoamento_nao_estimado') && (
              <div className="text-muted-foreground text-xs">
{motivoSemSobra(grupo)} — a sobra não entra na conta; a indicação é a compra de menor custo hoje.
              </div>
            )}
          </div>
        )}
      </CardContent>

      <PrecoEmbalagemDialog
        empresa={EMPRESA}
        skus={grupo.membros.map((m) => m.sku_codigo_omie)}
        open={dialogOpen}
        onOpenChange={setDialogOpen}
        labels={descPorSku}
      />
    </Card>
  );
}

export default function AdminReposicaoEmbalagem() {
  const { grupos, limiar, isLoading, isError } = useEmbalagemConsulta(EMPRESA);
  const { data: retratos, isError: retratosFalhou } = useMembrosRetrato(EMPRESA);
  // Preço, cadastro e membro de embalagem alimentam o motor de compras: só o master grava (RLS, RPC e edge recusam o resto).
  const podeEscrever = usePodeEscreverCompras();
  const queryClient = useQueryClient();

  const sincronizar = useMutation({
    mutationFn: async () => {
      exigirEscritaCompras(podeEscrever);
      //: a RPC ainda não está nos tipos gerados do Supabase (regenerados pós-deploy).
      const { data, error } = await supabase.rpc('reposicao_sincronizar_embalagem_wp', {
        p_empresa: EMPRESA,
      });
      if (error) throw error;
      return data as { cores_elegiveis: number; linhas_inseridas: number };
    },
    onSuccess: (r) => {
      queryClient.invalidateQueries({ queryKey: ['embalagem-consulta'] });
      queryClient.invalidateQueries({ queryKey: ['embalagem-membros-retrato'] });
      toast.success('Cadastro sincronizado', {
        description: `${r.cores_elegiveis} cores conferidas · ${r.linhas_inseridas} novas embalagens cadastradas.`,
      });
    },
    onError: (e) =>
      toast.error('Erro ao sincronizar cadastro', {
        description: e instanceof Error ? e.message : 'Tente novamente.',
      }),
  });

  // Dispara a edge de captura (disparo manual staff — roda mesmo com a automação
  // mensal desligada no kill-switch). A edge é síncrona e o full leva minutos;
  // se o fetch cair antes, a captura CONTINUA no servidor e o run-log registra.
  const capturarPortal = useMutation({
    mutationFn: async () => {
      const { data, error } = await supabase.functions.invoke('sayerlack-captura-precos', {
        body: { modo: 'full' },
      });
      if (error) throw error;
      const r = data as {
        ok: boolean;
        motivo?: string;
        status_run?: string;
        total_nao_encontrado?: number;
        total_falha?: number;
        precos_gravados?: number;
        erro?: string | null;
      };
      if (!r.ok) throw new Error(r.motivo ?? r.erro ?? 'captura não rodou');
      return r;
    },
    onSuccess: (r) => {
      queryClient.invalidateQueries({ queryKey: ['embalagem-consulta'] });
      const naoEnc = r.total_nao_encontrado ?? 0;
      const falhas = r.total_falha ?? 0;
      // run parcial NÃO é sucesso integral (achado Codex): toast honesto com os
      // números — o cron re-tenta nos dias seguintes do ciclo.
      if (r.status_run === 'parcial') {
        toast.warning('Captura parcial do portal', {
          description: `${r.precos_gravados ?? 0} preços gravados · ${naoEnc} não encontrado(s) · ${falhas} falha(s). A rotina re-tenta nos próximos dias do ciclo.`,
        });
        return;
      }
      toast.success('Preços capturados do portal', {
        description: `${r.precos_gravados ?? 0} preços gravados${naoEnc > 0 ? ` · ${naoEnc} não encontrado(s) no portal (pedir reativação?)` : ''}`,
      });
    },
    onError: (e) => {
      const msg = mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      if (msg === 'run_ativo') {
        toast.info('Já existe uma captura em andamento', { description: 'Aguarde alguns minutos e recarregue.' });
        return;
      }
      toast.error('Captura do portal não concluiu', {
        description: `${msg} — se foi timeout, a captura pode continuar em segundo plano; recarregue em alguns minutos.`,
      });
    },
  });

  return (
    <div className="space-y-4 p-4 max-w-3xl">
      <AvisoDadosSoMaster />
      <div className="flex items-start justify-between gap-3">
        <div>
          <h1 className="text-2xl font-display tracking-tight">Embalagem econômica</h1>
          <p className="text-muted-foreground text-sm">
            Compare embalagens (ex.: quart × galão) pelo custo total da compra, sozinhas ou misturadas. Para a compra manual dos concentrados,
            fora do ciclo automático de reposição.
          </p>
        </div>
        {podeEscrever && (
          <div className="flex gap-2 shrink-0">
            <Button
              variant="outline"
              size="sm"
              onClick={() => capturarPortal.mutate()}
              disabled={capturarPortal.isPending}
              title="Entra no portal Sayerlack e captura o preço líquido de todas as embalagens cadastradas (leva alguns minutos)"
            >
              <Download className={`w-4 h-4 mr-1.5 ${capturarPortal.isPending ? 'animate-pulse' : ''}`} />
              {capturarPortal.isPending ? 'Capturando…' : 'Atualizar do portal'}
            </Button>
            <Button
              variant="outline"
              size="sm"
              onClick={() => sincronizar.mutate()}
              disabled={sincronizar.isPending}
              title="Detecta no Omie os WP com quartinho e galão ativos e cadastra os pares que faltam"
            >
              <RefreshCw className={`w-4 h-4 mr-1.5 ${sincronizar.isPending ? 'animate-spin' : ''}`} />
              Sincronizar cadastro
            </Button>
          </div>
        )}
      </div>

      <div className="rounded-md border bg-status-info/5 p-3 text-sm flex gap-2">
        <Info className="h-4 w-4 mt-0.5 text-status-info shrink-0" />
        <div>
          Os preços vêm do <strong>portal Sayerlack</strong> — “Atualizar do portal” captura todos de uma vez; dá pra
          ajustar manualmente em cada grupo. A quantidade é sempre em <strong>unidade-base</strong> (a menor embalagem).
          A compra é feita no Omie; esta tela só recomenda <strong>o que comprar</strong>. O giro
          considera só notas de venda: o consumo da tintometria não entra.
        </div>
      </div>

      {isLoading ? (
        <PageSkeleton variant="list" />
      ) : isError ? (
        <div className="text-status-error text-sm">Erro ao carregar os grupos de embalagem. Tente recarregar a página.</div>
      ) : grupos.length === 0 ? (
        <EmptyState
          tone="operational"
          icon={Package}
          title="Nenhum grupo de embalagem cadastrado"
          description={podeEscrever
            ? 'Clique em Sincronizar cadastro para detectar os pares QT+GL ativos no Omie, ou confira se os produtos estão ativos lá.'
            : 'O master cadastra os pares em Sincronizar cadastro.'}
        />
      ) : (
        <div className="space-y-3">
          {retratosFalhou && (
            <div className="text-status-warning text-sm">
              Não foi possível ler o estoque e os pedidos das embalagens. Recarregue para ver as travadas e poder desativá-las.
            </div>
          )}
          {grupos.map((g) => (
            <GrupoCard
              key={g.grupo_id}
              grupo={g}
              limiar={limiar}
              retratos={(retratos?.ativos ?? []).filter((r) => r.grupo_id === g.grupo_id)}
              podeAgir={podeEscrever}
            />
          ))}
        </div>
      )}
      <EmbalagensDesativadas membros={retratos?.desativados ?? []} podeAgir={podeEscrever} />
    </div>
  );
}
