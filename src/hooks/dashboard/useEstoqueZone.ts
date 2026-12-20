import { useQuery } from '@tanstack/react-query';
import { useMemo } from 'react';
import { FileCheck } from 'lucide-react';
import { supabase } from '@/integrations/supabase/client';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import { useDashboardCompany } from '@/hooks/useDashboardCompany';
import { useCockpitChannel } from '@/hooks/dashboard/useCockpitChannel';
import { variantFromScore, type PriorityCandidate } from '@/lib/dashboard/priority-rules';
import { formatCount } from '@/lib/dashboard/format';

/**
 * Limiar da RPC do picking v2: com `ausente_rodadas >= 2` o servidor recusa pegar/ler/concluir.
 * Espelho de `AUSENCIAS_QUE_BLOQUEIAM` (`src/lib/picking/classificacao-fila.ts`) — local porque o
 * dashboard não importa de módulo de negócio (fronteiras F2).
 */
const AUSENCIAS_QUE_BLOQUEIAM = 2;
import type { KpiSpec } from '@/components/dashboard/cockpit/CockpitKpiRow';
import type { TopListItem } from '@/components/dashboard/cockpit/CockpitTopList';

export function useEstoqueZone() {
  const { companies, mode } = useDashboardCompany();
  const queryKey = ['dashboard', 'estoque', mode, companies.join(',')];

  const { isLive } = useCockpitChannel({
    zone: 'estoque',
    table: 'nfe_recebimentos',
    queryKeys: [queryKey],
  });

  const { data, isLoading, isError, refetch } = useQuery({
    queryKey,
    queryFn: async () => {
      const startOfDay = new Date();
      startOfDay.setHours(0, 0, 0, 0);
      const cutoff24h = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString();

      // `null` = a leitura FALHOU (≠ zero medido): o KPI mostra "—" e o cartão de prioridade não
      // dispara com base numa contagem que ninguém leu. O supabase-js DEVOLVE o erro (não lança),
      // então cada bloco lança o seu para o `catch` ver (ausente ≠ zero, mesma regra do lote 5 na
      // zona Sistema). `erros` guarda o porquê, por bloco.
      let nfPendentes: number | null = null;
      let nfPendentes24h: number | null = null;
      let pickingAbertos: number | null = null;
      let recebimentosHoje: number | null = null;
      const erros: Record<'nf' | 'picking' | 'recebimentos', string | null> = {
        nf: null,
        picking: null,
        recebimentos: null,
      };
      const topNf: TopListItem[] = [];

      const lerNfPendentes = async () => {
        try {
          const { data: nf, error } = await supabase
            .from('nfe_recebimentos')
            .select('id, razao_social_emitente, created_at, status')
            .eq('status', 'pendente');
          if (error) throw new Error(`nfe_recebimentos (NF pendentes): ${mensagemDeErro(error) ?? 'erro sem mensagem'}`);
          if (!nf) throw new Error('nfe_recebimentos (NF pendentes): data null sem error — malformada');
          nfPendentes = nf.length;
          nfPendentes24h = nf.filter((r) => r.created_at < cutoff24h).length;
          for (const r of nf.slice(0, 2)) {
            topNf.push({
              id: r.id,
              icon: FileCheck,
              title: r.razao_social_emitente ?? 'Fornecedor',
              subtitle: 'NF aguardando conferência',
              path: `/admin/estoque/recebimento`,
              itemType: 'nfe_pendente',
              badge: r.created_at < cutoff24h ? { label: '>24h', intent: 'error' } : undefined,
            });
          }
        } catch (e) {
          erros.nf = mensagemDeErro(e) ?? 'nfe_recebimentos (NF pendentes): falha sem mensagem';
        }
      };

      // Picking V2 (`picking_tarefas`): o v1 (`picking_tasks`/`picking_task_items`) tem 0 linhas em
      // prod e fazia o cockpit afirmar "0 picking abertos" (spec 2026-12-13 K7). Conta só o que está
      // NA OPERAÇÃO — a mesma regra de `classificacao-fila.ts`: ausentes ≥2× no Omie ficam fora (o
      // servidor recusa separá-las). FEFO saiu: o v2 não tem lote.
      const lerPicking = async () => {
        try {
          const contas = companies.filter((c) => c === 'oben' || c === 'colacor');
          // Empresa sem picking (Colacor SC): a pergunta não se aplica → "—", não "0".
          if (contas.length === 0) return;
          const { count, error } = await supabase
            .from('picking_tarefas')
            .select('id', { count: 'exact', head: true })
            .in('account', contas)
            .in('status', ['aguardando', 'em_separacao', 'aguardando_ajuste', 'suspensa_alteracao', 'bloqueado_dado'])
            .lt('ausente_rodadas', AUSENCIAS_QUE_BLOQUEIAM);
          if (error) throw new Error(`picking_tarefas (picking abertos): ${mensagemDeErro(error) ?? 'erro sem mensagem'}`);
          if (count == null) throw new Error('picking_tarefas (picking abertos): contagem ausente sem error — malformada');
          pickingAbertos = count;
        } catch (e) {
          erros.picking = mensagemDeErro(e) ?? 'picking_tarefas (picking abertos): falha sem mensagem';
        }
      };

      const lerRecebimentos = async () => {
        try {
          const { count, error } = await supabase
            .from('nfe_recebimentos')
            .select('id', { count: 'exact', head: true })
            .eq('status', 'conferido')
            .gte('updated_at', startOfDay.toISOString());
          if (error) throw new Error(`nfe_recebimentos (conferidas hoje): ${mensagemDeErro(error) ?? 'erro sem mensagem'}`);
          if (count == null) throw new Error('nfe_recebimentos (conferidas hoje): contagem ausente sem error — malformada');
          recebimentosHoje = count;
        } catch (e) {
          erros.recebimentos = mensagemDeErro(e) ?? 'nfe_recebimentos (conferidas hoje): falha sem mensagem';
        }
      };

      // Leituras independentes: saem juntas (plano v4, lote 10 — C2). Cada bloco degrada só o próprio
      // KPI, então o `Promise.all` nunca rejeita.
      await Promise.all([lerNfPendentes(), lerPicking(), lerRecebimentos()]);
      const topItems = [...topNf];
      // Topo que falhou: "Sem pendências" seria mentira.
      const erroTopo = erros.nf;

      return { nfPendentes, nfPendentes24h, pickingAbertos, recebimentosHoje, topItems, erros, erroTopo };
    },
    staleTime: 60_000,
    refetchInterval: 60_000,
  });

  const kpis: KpiSpec[] = useMemo(() => {
    if (!data) return [];
    return [
      { label: 'NF pendentes', value: data.nfPendentes === null ? '—' : formatCount(data.nfPendentes) },
      { label: 'Picking abertos', value: data.pickingAbertos === null ? '—' : formatCount(data.pickingAbertos) },
      // "Conferidas hoje" (status='conferido') é trabalho do conferente, NÃO entrada de
      // estoque efetiva — rótulo honesto pra não confundir com efetivação no Omie.
      { label: 'Conferidas hoje', value: data.recebimentosHoje === null ? '—' : formatCount(data.recebimentosHoje) },
    ];
  }, [data]);

  const priority: PriorityCandidate | null = useMemo(() => {
    if (!data) return null;
    if (data.nfPendentes24h !== null && data.nfPendentes24h > 0) {
      const score = 92;
      return {
        zone: 'estoque',
        score,
        item: {
          id: 'nfe_overdue',
          variant: variantFromScore(score),
          icon: FileCheck,
          title: `${data.nfPendentes24h} NF aguardando conferência há >24h`,
          description: 'Bloqueia entrada no estoque e fluxo financeiro. Conferir agora.',
          cta: { label: 'Conferir NF', path: '/admin/estoque/recebimento' },
          metadata: { source: 'estoque.nfe_overdue', count: data.nfPendentes24h },
        },
      };
    }
    return null;
  }, [data]);

  return {
    kpis,
    topItems: data?.topItems ?? [],
    priority,
    // Leitura do topo que falhou: a zona avisa no lugar de "Sem pendências de estoque.".
    erroTopo: data?.erroTopo ?? null,
    erros: data?.erros ?? null,
    isLoading,
    isError,
    refetch,
    isLive,
  };
}
