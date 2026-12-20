import { useQuery } from '@tanstack/react-query';
import { formatDistance } from 'date-fns';
import { ptBR } from 'date-fns/locale';
import { AlertTriangle } from 'lucide-react';
import { supabase } from '@/integrations/supabase/client';
import { Tooltip, TooltipContent, TooltipTrigger } from '@/components/ui/tooltip';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';

/** Tentativas a partir das quais a sync estaciona a NF-e (TENTATIVAS_PARA_ESTACIONAR da edge). */
const TENTATIVAS_PARA_ESTACIONAR = 3;
/** Quantas estacionadas a dica lista (o total vem do count exato). */
const LISTA_ESTACIONADAS = 10;

type Estacionada = { chave_acesso: string; erro: string; tentativas: number; ultima_em: string };

/**
 * Painel de saúde da importação (Recebimento Fase 0 · PR 0.5): quando entrou a última NF-e desta
 * empresa e quantas estão ESTACIONADAS em `nfe_importacao_falhas` (≥3 falhas: a sync não tenta mais
 * — só o "Importar NF-e" manual). A última execução da sync em si é a caption `<UltimaExecucao>`.
 * Leitura que falha mostra "—" (ausente ≠ 0), nunca "nenhuma".
 */
/**
 * CT-e (modelo 57 nas posições 21–22 da chave) é FRETE, sem itens: a sync o pula de propósito desde
 * #2821. As falhas de CT-e que ficaram de antes disso (3 em 2026-12, "lote sem itens") não são NF-e
 * travada — contá-las acendia um alarme permanente e falso. LIKE: 20 curingas de 1 caractere + '57'.
 */
const PADRAO_CHAVE_CTE = `${'_'.repeat(20)}57%`;

export function SaudeRecebimento({ warehouseId }: { warehouseId: string }) {
  const ultimaQuery = useQuery({
    queryKey: ['recebimento_saude_ultima', warehouseId],
    queryFn: async (): Promise<string | null> => {
      // A mais recente por created_at (+ id, ordem estável): 1 linha é a pergunta inteira.
      const { data, error } = await supabase
        .from('nfe_recebimentos')
        .select('created_at')
        .eq('warehouse_id', warehouseId)
        .order('created_at', { ascending: false })
        .order('id', { ascending: false })
        .range(0, 0);
      if (error) throw error;
      if (!data) throw new Error('última importação: resposta sem linhas');
      return data[0]?.created_at ?? null;
    },
  });

  const estacionadasQuery = useQuery({
    queryKey: ['recebimento_saude_estacionadas', warehouseId],
    queryFn: async (): Promise<{ total: number; amostra: Estacionada[] }> => {
      const { data, error, count } = await supabase
        .from('nfe_importacao_falhas')
        .select('chave_acesso, erro, tentativas, ultima_em', { count: 'exact' })
        .eq('warehouse_id', warehouseId)
        .gte('tentativas', TENTATIVAS_PARA_ESTACIONAR)
        .not('chave_acesso', 'like', PADRAO_CHAVE_CTE)
        .order('ultima_em', { ascending: false })
        .order('chave_acesso', { ascending: true })
        .range(0, LISTA_ESTACIONADAS - 1);
      if (error) throw error;
      // Sem a contagem exata não há total a afirmar: ausente ≠ 0.
      if (!data || typeof count !== 'number') throw new Error('NF-es estacionadas: resposta sem contagem');
      return { total: count, amostra: data as Estacionada[] };
    },
  });

  const estadoUltima = estadoDeLeitura(ultimaQuery);
  const estadoEstacionadas = estadoDeLeitura(estacionadasQuery);
  const ultima = ultimaQuery.data;
  const estacionadas = estacionadasQuery.data;

  const textoUltima = naoConsegui(estadoUltima)
    ? '—'
    : estadoUltima !== 'pronta'
      ? '…'
      : ultima
        ? formatDistance(new Date(ultima), new Date(), { addSuffix: true, locale: ptBR })
        : 'nenhuma ainda';

  return (
    <div
      className="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-muted-foreground"
      data-testid="saude-recebimento"
    >
      <span title={naoConsegui(estadoUltima) ? 'Não consegui ler a última importação' : undefined}>
        Última NF-e importada: <span className="text-foreground">{textoUltima}</span>
      </span>
      {naoConsegui(estadoEstacionadas) ? (
        <span title="Não consegui ler nfe_importacao_falhas" data-testid="saude-estacionadas">
          Estacionadas: <span className="text-foreground">—</span>
        </span>
      ) : estacionadas && estacionadas.total > 0 ? (
        <Tooltip>
          <TooltipTrigger asChild>
            <span
              className="inline-flex items-center gap-1 text-status-warning cursor-help"
              data-testid="saude-estacionadas"
            >
              <AlertTriangle className="h-3 w-3" aria-hidden />
              {estacionadas.total} NF-e(s) estacionada(s) — a sync não tenta mais
            </span>
          </TooltipTrigger>
          <TooltipContent side="bottom" className="max-w-sm text-xs space-y-1">
            <p>Falharam {TENTATIVAS_PARA_ESTACIONAR}+ vezes na importação. Reprocesse pelo “Importar NF-e” com a chave.</p>
            {estacionadas.amostra.map((e) => (
              <p key={e.chave_acesso} className="font-mono break-all">
                {e.chave_acesso} — {e.erro.slice(0, 80)}
              </p>
            ))}
          </TooltipContent>
        </Tooltip>
      ) : estacionadas ? (
        <span data-testid="saude-estacionadas">Estacionadas: <span className="text-foreground">0</span></span>
      ) : null}
    </div>
  );
}
