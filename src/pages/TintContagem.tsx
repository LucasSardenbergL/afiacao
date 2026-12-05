import { Droplets } from 'lucide-react';
import { EmptyState } from '@/components/EmptyState';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { FormContagem } from '@/components/tint/contagem/FormContagem';
import { FormRecarga } from '@/components/tint/contagem/FormRecarga';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { Tabs, TabsContent, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { useAuth } from '@/contexts/AuthContext';
import { useContextoContagemWp, usePendentesContagemWp } from '@/hooks/useTintContagemWp';
import { useUrlState } from '@/hooks/useUrlState';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';

/**
 * Balcão: contagem e recarga dos 14 corantes WP (Giro de corante, Fase 2, PR 3).
 * Spec: docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md §5 e §6.
 */
export default function TintContagem() {
  const [{ aba }, setUrl] = useUrlState({ aba: 'contagem' });
  // Dono dos itens da fila = identidade REAL (a lente "Ver como" nunca escreve, e a fila é de quem fez).
  const { user } = useAuth();
  const pendentes = usePendentesContagemWp(user?.id ?? null);
  const q = useContextoContagemWp();
  const estado = estadoDeLeitura(q);
  const totalPendente = pendentes.contagens + pendentes.recargas;

  return (
    <div className="space-y-6 pb-24">
      <div>
        <h1 className="font-display text-3xl">Contagem de corantes</h1>
        <p className="text-sm text-muted-foreground">
          Latas lacradas, sobra de lata aberta e nível do canister dos WP — e cada recarga da máquina.
        </p>
      </div>

      {totalPendente > 0 && (
        <p className="rounded-md border border-border p-3 text-sm text-status-warning" data-testid="pendentes-no-aparelho">
          {pendentes.contagens} contagem(ns) e {pendentes.recargas} recarga(s) salvas neste aparelho, aguardando envio
          {pendentes.maxTentativas > 0 ? ` (já tentei reenviar ${pendentes.maxTentativas}×)` : ''}. Elas saem sozinhas
          quando a conexão voltar.
        </p>
      )}

      {naoConsegui(estado) ? (
        <AvisoLeituraFalhou
          oque="os corantes, as máquinas e as tabelas dos canisters (sem isso não dá para contar)"
          estado={estado}
          variante="bloco"
          testId="aviso-leitura-contexto"
        />
      ) : estado !== 'pronta' || !q.data ? (
        <PageSkeleton variant="form" />
      ) : q.data.catalogo.length === 0 ? (
        <EmptyState
          tone="operational"
          icon={Droplets}
          title="Nenhum corante WP no depósito"
          description="O catálogo de WP do depósito OBEN veio vazio — confira o cadastro dos corantes no Omie."
        />
      ) : (
        <Tabs value={aba} onValueChange={(v) => setUrl({ aba: v })}>
          <TabsList>
            <TabsTrigger value="contagem" className="min-h-11 px-6">
              Contagem
            </TabsTrigger>
            <TabsTrigger value="recarga" className="min-h-11 px-6">
              Recarga
            </TabsTrigger>
          </TabsList>
          {q.data.aCaminhoFalhou && (
            <p className="mt-3 text-sm text-status-warning">
              Não consegui ler o que está a caminho: a tela vai perguntar, em cada WP, quantas latas já chegaram.
            </p>
          )}
          <TabsContent value="contagem" className="mt-4">
            <FormContagem ctx={q.data} />
          </TabsContent>
          <TabsContent value="recarga" className="mt-4">
            <FormRecarga ctx={q.data} />
          </TabsContent>
        </Tabs>
      )}
    </div>
  );
}
