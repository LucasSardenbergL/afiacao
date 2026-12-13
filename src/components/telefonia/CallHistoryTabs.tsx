// src/components/telefonia/CallHistoryTabs.tsx
import { useMemo, useEffect, useState } from 'react';
import { Phone, AlertTriangle, Search, ChevronDown, ChevronRight } from 'lucide-react';
import { Tabs, TabsList, TabsTrigger, TabsContent } from '@/components/ui/tabs';
import { Input } from '@/components/ui/input';
import { Button } from '@/components/ui/button';
import { useCallLog, useAcknowledgeMissed, achatarPaginas, perdidaNaoLida, type CallLogTab } from '@/hooks/useCallLog';
import { useCallLogVendedoras } from '@/hooks/useCallLogVendedoras';
import { useCallLogNomes } from '@/hooks/useCallLogNomes';
import { useInfiniteScroll } from '@/hooks/useInfiniteScroll';
import { useDebouncedValue } from '@/hooks/useDebouncedValue';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { useAuth } from '@/contexts/AuthContext';
import { registrarHistoricoServido } from '@/lib/call-log/sensor-historico';
import { digitosDeBusca, MIN_DIGITOS_BUSCA } from '@/lib/call-log/busca-digitos';
import { agruparPorDia } from '@/lib/call-log/datas-historico';
import { agruparTentativas, marcarBorda, rotuloDoGrupo } from '@/lib/call-log/agrupar-tentativas';
import type { CallLogRow } from '@/types/call-log';
import type { NomeResolvido } from '@/lib/call-log/nome-historico';
import { CallHistoryRow } from './CallHistoryRow';
import { AssociarClienteDialog, type AlvoAssociar } from './AssociarClienteDialog';
import { CadastrarProspectDialog, type AlvoProspect } from './CadastrarProspectDialog';
import { contarCandidatasProspect } from '@/lib/call-log/nome-historico';
import { EmptyState } from '@/components/EmptyState';

const TABS: { id: CallLogTab; label: string }[] = [
  { id: 'recentes', label: 'Recentes' },
  { id: 'recebidas', label: 'Recebidas' },
  { id: 'perdidas', label: 'Perdidas' },
  { id: 'feitas', label: 'Feitas' },
];

/** Relógio da tela: "há 5 min" e "Hoje/Ontem" andam sozinhos sem refetch. */
function useAgora(intervaloMs = 60_000): Date {
  const [agora, setAgora] = useState(() => new Date());
  useEffect(() => {
    const id = setInterval(() => setAgora(new Date()), intervaloMs);
    return () => clearInterval(id);
  }, [intervaloMs]);
  return agora;
}

/** Props de cada linha que dependem de quem vê (baixa, associar, vendedora). */
type PropsDaLinha = (r: CallLogRow, grupo: readonly CallLogRow[]) => {
  onCallBack: (phone: string, name?: string) => void;
  onResolver?: () => void;
  onAssociar?: (row: CallLogRow) => void;
  onCadastrarProspect?: (row: CallLogRow) => void;
  naoLida: boolean;
  vendedora?: string;
};

/** Grupo de tentativas (D5): a mais recente em cima, as demais ao expandir. */
function GrupoTentativas({
  linhas, podeContinuar, nomes, agora, props,
}: {
  linhas: CallLogRow[]; podeContinuar: boolean; nomes: Map<string, NomeResolvido>; agora: Date; props: PropsDaLinha;
}) {
  const [aberto, setAberto] = useState(false);
  const [topo, ...resto] = linhas;
  const Chevron = aberto ? ChevronDown : ChevronRight;
  return (
    <div data-testid="grupo-tentativas">
      <CallHistoryRow row={topo} nome={nomes.get(topo.id)} agora={agora} {...props(topo, linhas)}
        extra={(
          <button type="button" aria-expanded={aberto} onClick={() => setAberto((v) => !v)}
            className="inline-flex shrink-0 items-center gap-0.5 rounded bg-muted px-1.5 text-2xs font-medium text-muted-foreground hover:text-foreground">
            <Chevron className="h-3 w-3" />{rotuloDoGrupo(linhas, podeContinuar)}
          </button>
        )} />
      {aberto && (
        <div className="ml-3 border-l border-border pl-3">
          {resto.map((r) => (
            <CallHistoryRow key={r.id} row={r} nome={nomes.get(r.id)} agora={agora} {...props(r, [r])} />
          ))}
        </div>
      )}
    </div>
  );
}

export function CallHistoryTabs({
  userId, tab, onTabChange, onCallBack, isManager,
}: {
  userId: string | undefined; tab: CallLogTab; onTabChange: (t: CallLogTab) => void;
  onCallBack: (phone: string, name?: string) => void; isManager: boolean;
}) {
  const { isImpersonating } = useImpersonation();
  // Escrita (associar) usa SEMPRE o usuário REAL — nunca o id do alvo da lente.
  const { user } = useAuth();
  // Busca em estado LOCAL, de propósito fora da URL: é telefone (PII) — na query string iria parar no
  // histórico do navegador e em logs (aviso do próprio useUrlState). A aba, sim, mora na URL (página).
  const [busca, setBusca] = useState('');
  const buscaDebounced = useDebouncedValue(busca, 300);
  const buscando = digitosDeBusca(buscaDebounced) !== null;
  const buscaCurta = busca.trim() !== '' && digitosDeBusca(busca) === null;

  const historico = useCallLog(tab, userId, buscaDebounced);
  const {
    data, isPending, isError, isSuccess, refetch,
    fetchNextPage, hasNextPage, isFetchingNextPage, isFetchNextPageError, isRefetchError,
  } = historico;
  const rows = useMemo(() => achatarPaginas(data?.pages), [data]);
  const nomes = useCallLogNomes(rows);
  const ack = useAcknowledgeMissed();
  const farmerIds = useMemo(() => rows.map((r) => r.farmer_id), [rows]);
  const vendedoras = useCallLogVendedoras(farmerIds, tab === 'time');
  const [alvo, setAlvo] = useState<AlvoAssociar | null>(null);
  const [alvoProspect, setAlvoProspect] = useState<AlvoProspect | null>(null);
  const agora = useAgora();
  const grupos = useMemo(() => agruparPorDia(rows, agora), [rows, agora]);

  // Auto-load só sem erro de página: com erro, o sentinela pararia de disparar e o botão assume.
  const sentinelaRef = useInfiniteScroll(
    () => { void fetchNextPage(); },
    !!hasNextPage && !isFetchingNextPage && !isFetchNextPageError,
  );

  // Baixa de perdidas é POR ITEM (D7): ao religar ou em "resolvida" — abrir a aba Perdidas não dá
  // baixa em nada. Só linhas da PRÓPRIA vendedora (RLS `call_log own update`) e nunca na lente.
  const podeDarBaixa = !isImpersonating && !!user;
  const idsParaBaixa = (linhas: readonly CallLogRow[]) =>
    linhas.filter((r) => r.farmer_id === user?.id && perdidaNaoLida(r)).map((r) => r.id);
  const darBaixa = (linhas: readonly CallLogRow[]) => {
    const ids = idsParaBaixa(linhas);
    if (podeDarBaixa && ids.length > 0) ack.mutate(ids);
  };

  // Residual do Codex (Fase 2): perdeu o papel de gestor com a aba Time aberta → volta para Recentes.
  // Sem isto a aba some da lista mas o conteúdo dela (RLS de time) continuaria na tela.
  useEffect(() => { if (tab === 'time' && !isManager) onTabChange('recentes'); }, [tab, isManager, onTabChange]);

  // Sensor da Fase 3: a lista foi SERVIDA (1ª página carregou sem erro). Dedup diária por aba no ledger.
  // Conta só a 1ª página: rolar (páginas seguintes) não é um novo "servido". `busca` = enum (sim/não),
  // nunca o termo.
  // Fase 3.5: `elegiveis_prospect` = denominador do "cadastrar prospect" (candidatas da 1ª página).
  const primeiraPagina = data?.pages[0];
  const linhasPrimeiraPagina = primeiraPagina?.length;
  const elegiveisProspect = primeiraPagina && user ? contarCandidatasProspect(primeiraPagina, user.id) : undefined;
  useEffect(() => {
    if (isSuccess && linhasPrimeiraPagina !== undefined) {
      registrarHistoricoServido(tab, linhasPrimeiraPagina, buscando, elegiveisProspect);
    }
  }, [isSuccess, tab, linhasPrimeiraPagina, buscando, elegiveisProspect]);

  const allTabs = useMemo(() => isManager ? [...TABS, { id: 'time' as CallLogTab, label: 'Time' }] : TABS, [isManager]);

  const podeAssociar = !isImpersonating && !!user;

  const propsDaLinha: PropsDaLinha = (r, grupo) => {
    const pendentes = podeDarBaixa ? idsParaBaixa(grupo) : [];
    return {
      // Religar resolve as perdidas daquele número (o grupo todo, na linha do topo).
      onCallBack: (phone, name) => { darBaixa(grupo); onCallBack(phone, name); },
      onResolver: pendentes.length > 0 && !ack.isPending ? () => darBaixa(grupo) : undefined,
      naoLida: grupo.some(perdidaNaoLida),
      // Só a linha da PRÓPRIA vendedora: a RLS `call_log own update` recusaria a do time.
      onAssociar: podeAssociar && r.farmer_id === user?.id
        ? (row) => setAlvo({ callId: row.id, phoneNormalized: row.phone_normalized, prospectId: row.prospect_id ?? null })
        : undefined,
      // Fase 3.5: mesma fronteira do associar (linha própria, fora da lente). A RPC confere de novo no servidor.
      onCadastrarProspect: podeAssociar && r.farmer_id === user?.id
        ? (row) => setAlvoProspect({ callId: row.id, phoneNormalized: row.phone_normalized })
        : undefined,
      vendedora: tab !== 'time' ? undefined
        : vendedoras.nomes.get(r.farmer_id) ?? (vendedoras.estado === 'carregando' ? undefined : 'vendedora não identificada'),
    };
  };

  const conteudo = () => {
    // Erro da 1ª página: nunca vazio nem "Sem chamadas" — é falta de dado, não ausência de ligação (D9).
    if (isError && rows.length === 0) {
      return (
        <EmptyState tone="operational" icon={AlertTriangle} title="Não foi possível carregar as chamadas"
          description="A consulta ao histórico falhou. Nada foi apagado: tente de novo."
          actionLabel="Tentar de novo" onAction={() => { void refetch(); }} />
      );
    }
    if (isPending) return <p className="text-sm text-muted-foreground py-6 text-center">Carregando…</p>;
    if (rows.length === 0) {
      return buscando
        ? <EmptyState tone="operational" icon={Search} title="Nenhuma chamada com esse número"
            description="Ligações com mais de 90 dias ficam sem número (LGPD) e não aparecem na busca." />
        : <EmptyState tone="operational" icon={Phone} title="Sem chamadas" description="Nada por aqui ainda." />;
    }
    return (
      <>
        {/* Atualização falhou com a lista em cache: mantém o que já tinha, mas avisa que pode estar velha. */}
        {isRefetchError && (
          <div className="flex items-center justify-center gap-2 py-2 text-xs text-status-warning" role="alert">
            Não foi possível atualizar; a lista pode estar desatualizada.
            <Button size="sm" variant="outline" className="h-7 text-xs" onClick={() => { void refetch(); }}>
              Tentar de novo
            </Button>
          </div>
        )}
        {grupos.map((g, i) => {
          // D5: agrupa DENTRO do dia; só o último dia carregado pode continuar na próxima página.
          const ultimoDia = i === grupos.length - 1;
          const itens = marcarBorda(agruparTentativas(g.linhas), g.linhas[g.linhas.length - 1], ultimoDia && !!hasNextPage);
          return (
            <section key={`${g.chave}-${i}`} aria-label={g.rotulo}>
              <h3 className="sticky top-0 z-10 bg-card pt-3 pb-1 text-2xs font-medium uppercase tracking-wide text-muted-foreground">
                {g.rotulo}
              </h3>
              {itens.map((it) => it.tipo === 'grupo'
                ? <GrupoTentativas key={it.chave} linhas={it.linhas} podeContinuar={it.podeContinuar}
                    nomes={nomes} agora={agora} props={propsDaLinha} />
                : <CallHistoryRow key={it.chave} row={it.linha} nome={nomes.get(it.linha.id)} agora={agora}
                    {...propsDaLinha(it.linha, [it.linha])} />)}
            </section>
          );
        })}
        {isFetchNextPageError ? (
          <div className="flex items-center justify-center gap-2 py-3 text-xs text-status-error" role="alert">
            Falha ao carregar mais chamadas.
            <Button size="sm" variant="outline" className="h-7 text-xs" onClick={() => { void fetchNextPage(); }}>
              Tentar de novo
            </Button>
          </div>
        ) : hasNextPage ? (
          <div ref={sentinelaRef} className="py-3 text-center text-xs text-muted-foreground">
            {isFetchingNextPage ? 'Carregando mais…' : (
              <Button size="sm" variant="ghost" className="h-7 text-xs" onClick={() => { void fetchNextPage(); }}>
                Carregar mais
              </Button>
            )}
          </div>
        ) : null}
      </>
    );
  };

  return (
    <>
      <Tabs value={tab} onValueChange={(v) => onTabChange(v as CallLogTab)}>
        <div className="flex flex-wrap items-center gap-2">
          <TabsList>{allTabs.map((t) => <TabsTrigger key={t.id} value={t.id}>{t.label}</TabsTrigger>)}</TabsList>
          <div className="relative ml-auto w-full sm:w-56">
            <Search className="pointer-events-none absolute left-2 top-1/2 h-3.5 w-3.5 -translate-y-1/2 text-muted-foreground" />
            <Input value={busca} onChange={(e) => setBusca(e.target.value)} inputMode="tel"
              placeholder="Buscar por número" aria-label="Buscar chamadas por número" className="h-8 pl-7 text-sm" />
          </div>
        </div>
        {buscaCurta && (
          <p className="mt-1 text-2xs text-muted-foreground">Digite ao menos {MIN_DIGITOS_BUSCA} dígitos do número.</p>
        )}
        <TabsContent value={tab} className="mt-1">{conteudo()}</TabsContent>
      </Tabs>
      {user && <AssociarClienteDialog alvo={alvo} farmerId={user.id} onClose={() => setAlvo(null)} />}
      {user && !isImpersonating && <CadastrarProspectDialog alvo={alvoProspect} onClose={() => setAlvoProspect(null)} />}
    </>
  );
}
