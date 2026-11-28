// Toolbar da listagem de pedidos: empresa + busca; status, período e ordem (as ações ficam em SalesOrdersAcoes).
// Extraída verbatim de src/pages/SalesOrders.tsx (god-component split).
import { useEffect, useRef, useState, type RefObject } from 'react';
import { useDebouncedValue } from '@/hooks/useDebouncedValue';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Tabs, TabsList, TabsTrigger } from '@/components/ui/tabs';
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from '@/components/ui/select';
import {
  DropdownMenu, DropdownMenuContent, DropdownMenuItem, DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import { Plus, Package, Printer, Search, Loader2, UserRound, MoreHorizontal } from 'lucide-react';
import { cn } from '@/lib/utils';
import { formatPrecoOuAusente } from '@/lib/format';
import { statusLabels, type Account } from './types';
import { statusDoFiltro, textoValorRecorte, type FiltroStatusFeed, type OrdemFeed, type PeriodoFeed, type ValorRecorte } from './feed';

/** Chips de status, na ordem da tela. "Rascunhos" vem em destaque: é o que ainda pede ação. */
const CHIPS_STATUS: readonly { valor: FiltroStatusFeed; rotulo: string; destaque?: boolean }[] = [
  { valor: 'todos', rotulo: 'Todos' },
  { valor: 'rascunhos', rotulo: 'Rascunhos', destaque: true },
  { valor: 'em_andamento', rotulo: 'Em andamento' },
  { valor: 'faturados', rotulo: 'Faturados' },
  { valor: 'cancelados', rotulo: 'Cancelados' },
];

/**
 * Dica do chip nas MESMAS palavras do card (revisão /sales #51): "Em andamento" junta "Enviado ao Omie" e
 * "Em separação", e "Importado"/"Orçamento" não entram em chip nenhum — só em "Todos".
 */
export function dicaDoChipStatus(valor: FiltroStatusFeed): string {
  if (valor === 'todos') return 'Todos os status, inclusive importados do Omie e orçamentos';
  const lista = statusDoFiltro(valor);
  const daVenda = lista.filter((s) => s in statusLabels).map((s) => statusLabels[s].label);
  const temAfiacao = lista.some((s) => !(s in statusLabels));
  return `Inclui: ${[...daVenda, ...(temAfiacao ? ['afiação em curso'] : [])].join(', ')}`;
}

const ROTULO_PERIODO: Record<PeriodoFeed, string> = {
  tudo: 'Todo o período',
  hoje: 'Hoje',
  '7d': 'Últimos 7 dias',
  '30d': 'Últimos 30 dias',
};

const ROTULO_ORDEM: Record<OrdemFeed, string> = {
  recentes: 'Mais recentes',
  valor: 'Maior valor',
};

interface SalesOrdersToolbarProps {
  accountFilter: Account;
  setAccountFilter: (a: Account) => void;
  statusFilter: FiltroStatusFeed;
  setStatusFilter: (s: FiltroStatusFeed) => void;
  periodo: PeriodoFeed;
  setPeriodo: (p: PeriodoFeed) => void;
  ordem: OrdemFeed;
  setOrdem: (o: OrdemFeed) => void;
  search: string;
  setSearch: (v: string) => void;
  /** Busca nova a caminho do servidor (a lista ainda mostra o resultado anterior). */
  buscando?: boolean;
  /** O atalho "/" da página foca a busca por aqui. */
  buscaRef?: RefObject<HTMLInputElement>;
  /** "Meus pedidos" (`?meus=1`). Sem o setter, o chip não aparece. */
  meus?: boolean;
  setMeus?: (ligado: boolean) => void;
  /**
   * Muda a cada "Limpar filtros". O rascunho da busca é apagado mesmo quando o termo na URL já era
   * vazio: senão uma digitação ainda no debounce subia DEPOIS da limpeza e a busca reaparecia
   * (revisão /sales #42).
   */
  limpeza?: number;
}

export const BUSCA_DEBOUNCE_MS = 300;

export function SalesOrdersToolbar({
  accountFilter,
  setAccountFilter,
  statusFilter,
  setStatusFilter,
  periodo,
  setPeriodo,
  ordem,
  setOrdem,
  search,
  setSearch,
  buscando = false,
  buscaRef,
  meus = false,
  setMeus,
  limpeza = 0,
}: SalesOrdersToolbarProps) {
  // O input é controlado por um rascunho LOCAL: cada tecla re-renderiza só a toolbar, e o termo
  // sobe (URL → query no servidor) quando a digitação pausa.
  const [rascunho, setRascunho] = useState(search);
  const atrasado = useDebouncedValue(rascunho, BUSCA_DEBOUNCE_MS);
  const atrasadoRef = useRef(atrasado);
  atrasadoRef.current = atrasado;
  useEffect(() => {
    if (atrasado !== search) setSearch(atrasado);
    // eslint-disable-next-line react-hooks/exhaustive-deps -- só a pausa da digitação sobe o termo
  }, [atrasado]);
  // Mudança de FORA (ex.: "Limpar filtros", voltar no histórico) reescreve o rascunho. A que nós
  // mesmos subimos chega igual ao `atrasado` e não mexe — senão apagaria o que foi digitado depois.
  useEffect(() => {
    if (search !== atrasadoRef.current) setRascunho(search);
  }, [search]);
  // "Limpar filtros" apaga também o que ainda não subiu (o termo na URL pode já ser vazio: aí o efeito
  // acima não roda). Com o rascunho vazio antes de o debounce vencer, nada sobe depois.
  const limpezaVista = useRef(limpeza);
  useEffect(() => {
    if (limpeza === limpezaVista.current) return;
    limpezaVista.current = limpeza;
    setRascunho('');
  }, [limpeza]);

  return (
    <div className="space-y-2">
    <div className="flex flex-col gap-2 md:flex-row md:items-center">
      {/* 3 empresas reais + Todos. Afiação foi unificada em Colacor SC (módulo, não empresa);
          a linha preserva a tag "Afiação" pra distinção visual. */}
      <Tabs value={accountFilter} onValueChange={(v) => setAccountFilter(v as Account)} className="shrink-0">
        <TabsList className="w-full justify-start overflow-x-auto md:w-auto">
          <TabsTrigger value="all">Todos</TabsTrigger>
          <TabsTrigger value="oben">Oben</TabsTrigger>
          <TabsTrigger value="colacor">Colacor</TabsTrigger>
          <TabsTrigger value="colacor_sc">Colacor SC</TabsTrigger>
        </TabsList>
      </Tabs>

      <div className="relative flex-1 md:max-w-md md:ml-auto">
        <Search className="absolute left-3 top-1/2 -translate-y-1/2 w-4 h-4 text-muted-foreground" />
        <Input
          ref={buscaRef}
          type="search"
          aria-label="Buscar pedidos"
          aria-keyshortcuts="/"
          placeholder="Buscar por cliente, nº pedido, item ou valor..."
          value={rascunho}
          onChange={(e) => setRascunho(e.target.value)}
          className="pl-9 pr-9"
        />
        {buscando && (
          <Loader2
            aria-label="Buscando"
            className="absolute right-3 top-1/2 -translate-y-1/2 w-4 h-4 animate-spin text-muted-foreground"
          />
        )}
      </div>
    </div>

    <div className="flex flex-col gap-2 md:flex-row md:items-center">
      <div role="group" aria-label="Filtrar por status" className="flex flex-wrap items-center gap-1.5">
        {CHIPS_STATUS.map((chip) => {
          const ativo = statusFilter === chip.valor;
          return (
            <button
              key={chip.valor}
              type="button"
              aria-pressed={ativo}
              title={dicaDoChipStatus(chip.valor)}
              onClick={() => setStatusFilter(chip.valor)}
              className={cn(
                'inline-flex h-7 items-center gap-1.5 rounded-full border px-3 text-xs transition-colors',
                ativo
                  ? 'border-foreground/20 bg-foreground text-background'
                  : 'bg-background text-muted-foreground hover:bg-muted hover:text-foreground',
                chip.destaque && !ativo && 'border-status-warning/40 text-status-warning hover:text-status-warning',
              )}
            >
              {chip.destaque && <span className="h-1.5 w-1.5 rounded-full bg-status-warning" aria-hidden />}
              {chip.rotulo}
            </button>
          );
        })}
        {setMeus && (
          <>
            <span className="mx-1 h-4 w-px bg-border" aria-hidden />
            <button
              type="button"
              aria-pressed={meus}
              onClick={() => setMeus(!meus)}
              title="Só os pedidos em que você é o vendedor no Omie. Afiação e pedidos sem vendedor identificado não entram."
              className={cn(
                'inline-flex h-7 items-center gap-1.5 rounded-full border px-3 text-xs transition-colors',
                meus
                  ? 'border-foreground/20 bg-foreground text-background'
                  : 'bg-background text-muted-foreground hover:bg-muted hover:text-foreground',
              )}
            >
              <UserRound className="h-3 w-3" aria-hidden />
              Meus pedidos
            </button>
          </>
        )}
      </div>

      <div className="flex items-center gap-2 md:ml-auto">
        <Select value={periodo} onValueChange={(v) => setPeriodo(v as PeriodoFeed)}>
          <SelectTrigger aria-label="Período" className="h-8 w-[9.5rem] text-xs">
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {(Object.keys(ROTULO_PERIODO) as PeriodoFeed[]).map((p) => (
              <SelectItem key={p} value={p}>{ROTULO_PERIODO[p]}</SelectItem>
            ))}
          </SelectContent>
        </Select>
        <Select value={ordem} onValueChange={(v) => setOrdem(v as OrdemFeed)}>
          <SelectTrigger aria-label="Ordenar por" className="h-8 w-[8.5rem] text-xs">
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {(Object.keys(ROTULO_ORDEM) as OrdemFeed[]).map((o) => (
              <SelectItem key={o} value={o}>{ROTULO_ORDEM[o]}</SelectItem>
            ))}
          </SelectContent>
        </Select>
      </div>
    </div>
    </div>
  );
}

/** Ações da página (cabeçalho): criar pedido é a principal; catálogo e impressão em lote, secundárias. */
export function SalesOrdersAcoes({ onNavigate }: { onNavigate: (path: string) => void }) {
  return (
    <div className="flex items-center gap-2">
      <Button variant="outline" size="sm" onClick={() => onNavigate('/sales/products')} className="hidden gap-1.5 md:inline-flex">
        <Package className="w-4 h-4" />
        Catálogo
      </Button>
      <Button variant="outline" size="sm" onClick={() => onNavigate('/sales/print')} className="hidden gap-1.5 md:inline-flex">
        <Printer className="w-4 h-4" />
        Imprimir
      </Button>
      {/* No celular as secundárias cabem num "⋯": o título não disputa a largura com dois botões. */}
      <DropdownMenu>
        <DropdownMenuTrigger asChild>
          <Button variant="outline" size="icon" className="h-8 w-8 md:hidden" aria-label="Mais ações de pedidos">
            <MoreHorizontal className="w-4 h-4" />
          </Button>
        </DropdownMenuTrigger>
        <DropdownMenuContent align="end">
          <DropdownMenuItem onSelect={() => onNavigate('/sales/products')}>
            <Package className="mr-2 h-3.5 w-3.5" /> Catálogo
          </DropdownMenuItem>
          <DropdownMenuItem onSelect={() => onNavigate('/sales/print')}>
            <Printer className="mr-2 h-3.5 w-3.5" /> Imprimir
          </DropdownMenuItem>
        </DropdownMenuContent>
      </DropdownMenu>
      {/* No celular o "Novo pedido" mora no botão fixo do rodapé (SalesOrders), ao alcance do polegar. */}
      <Button size="sm" onClick={() => onNavigate('/sales/new')} className="hidden gap-1.5 md:inline-flex" aria-keyshortcuts="n">
        <Plus className="w-4 h-4" />
        Novo pedido
      </Button>
    </div>
  );
}

/**
 * Valor do recorte: soma do `total` de TODOS os pedidos do filtro atual (não só os carregados),
 * calculada no servidor com os mesmos filtros da lista. Em "Todos" entram cancelados e rascunhos —
 * a linha diz isso, em vez de tirá-los só da soma (contagem e valor descreveriam conjuntos diferentes).
 */
export function ValorDoRecorte({ valor, statusTodos, meus }: { valor: ValorRecorte; statusTodos: boolean; meus: boolean }) {
  const { valor: texto, detalhe } = textoValorRecorte(valor, formatPrecoOuAusente);
  return (
    <div className="flex flex-wrap items-baseline gap-x-2 gap-y-0.5 text-xs text-muted-foreground" aria-live="polite">
      <span>Valor dos pedidos do filtro:</span>
      <span className="font-medium tabular-nums text-foreground" data-testid="valor-recorte">{texto}</span>
      {detalhe && <span>· {detalhe}</span>}
      {statusTodos && <span>· inclui cancelados e rascunhos</span>}
      {meus && <span>· só pedidos com você como vendedor no Omie (afiação e sem vendedor não entram)</span>}
    </div>
  );
}
