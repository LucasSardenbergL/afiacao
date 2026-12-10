import { useMemo, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import {
  CommandDialog,
  CommandEmpty,
  CommandGroup,
  CommandInput,
  CommandItem,
  CommandList,
  CommandSeparator,
} from '@/components/ui/command';
import {
  LayoutDashboard, ShoppingCart, Users, Wrench, Package, Truck,
  BarChart3, DollarSign, Palette, Settings, BookOpen, PlusCircle,
  ClipboardList, FileCheck, Boxes, Beaker, Shield, User, Beaker as Bottle,
  FileText, Loader2, Clock, X, Crown, CalendarDays, Droplets, ListChecks,
} from 'lucide-react';
import {
  useCommandsRegistry,
  useRegisterCommands,
  type Command,
} from './CommandsRegistry';
import { useRegisterShortcuts } from './ShortcutsRegistry';
import { useGlobalSearch, KIND_NA_SERIE, useSearchRecents, type SearchResult } from '@/hooks/useGlobalSearch';
import { track } from '@/lib/analytics';

/**
 * Palette aberta com Cmd+K / Ctrl+K (atalho registrado abaixo).
 * Mostra navegação para rotas + ações contextuais contribuídas pela página atual.
 */
export function CommandPalette() {
  const navigate = useNavigate();
  const { open, setOpen, commands: dynamicCommands } = useCommandsRegistry();
  const [query, setQuery] = useState('');
  const search = useGlobalSearch(query, open);
  const { recents, push: pushRecent, clear: clearRecents } = useSearchRecents();

  const close = () => {
    setOpen(false);
    setQuery('');
  };

  const goToResult = (r: SearchResult) => {
    // `KIND_NA_SERIE[...]` e não `r.kind` cru: o tipo é kebab-case (`'sales-order'`) e o payload
    // é snake_case. O literal está no CÓDIGO desde 2026-05-14, mas medido no PostHog em
    // 2026-08-23 nunca foi emitido — zero eventos, com o pipe vivo —, então normalizar não parte
    // histórico nenhum. `git log` data o CÓDIGO; só a query data a SÉRIE.
    track('cmdk.result_clicked', { kind: KIND_NA_SERIE[r.kind], has_subtitle: !!r.subtitle });
    pushRecent(r);
    navigate(r.path);
    close();
  };

  const iconForKind = (kind: SearchResult['kind']) =>
    kind === 'customer' ? User : kind === 'formula' ? Bottle : FileText;

  // Atalho global Cmd+K / Ctrl+K
  useRegisterShortcuts(
    useMemo(
      () => [
        {
          keys: 'mod+k',
          label: 'Buscar e navegar',
          group: 'Global',
          scope: 'global',
          allowInInput: true,
          handler: () => {
            setOpen((v) => {
              const next = !v;
              if (next) track('cmdk.opened', { trigger: 'shortcut' });
              return next;
            });
          },
        },
      ],
      [setOpen],
    ),
  );

  // Comandos estáticos de navegação — base do app
  const staticCommands: Command[] = useMemo(() => {
    const go = (path: string) => () => {
      navigate(path);
      close();
    };
    return [
      // Navegar — Principal
      { id: 'nav.dashboard', label: 'Ir para Dashboard', group: 'Navegar', icon: LayoutDashboard, perform: go('/') },
      { id: 'nav.clientes', label: 'Ir para Clientes', group: 'Navegar', icon: Users, keywords: ['CRM', 'carteira'], perform: go('/admin/customers') },
      { id: 'nav.prime', label: 'Prime Colacor', group: 'Navegar', icon: Crown, keywords: ['assinatura', 'fidelidade', 'franquia', 'dentes'], perform: go('/admin/prime') },
      // Vendas
      { id: 'nav.sales', label: 'Pedidos de venda', group: 'Vendas', icon: ShoppingCart, perform: go('/sales') },
      { id: 'action.new-order', label: 'Novo pedido', group: 'Vendas', icon: PlusCircle, hint: 'Criar pedido', perform: go('/sales/new') },
      { id: 'nav.quotes', label: 'Cotações', group: 'Vendas', icon: ClipboardList, perform: go('/sales/quotes') },
      // Estoque
      { id: 'nav.picking', label: 'Picking & Estoque', group: 'Estoque', icon: Package, perform: go('/admin/estoque/picking') },
      { id: 'nav.recebimento', label: 'Recebimento NF-e', group: 'Estoque', icon: FileCheck, perform: go('/recebimento') },
      { id: 'nav.estoque-recebimento', label: 'Recebimento (gestão)', group: 'Estoque', icon: Boxes, perform: go('/admin/estoque/recebimento') },
      // Reposição
            { id: 'nav.repo-pedidos', label: 'Pedidos de compra sugeridos', group: 'Reposição', icon: Truck, keywords: ['compras', 'comprador', 'cockpit'], perform: go('/admin/reposicao/pedidos') },
      { id: 'nav.repo-calendario', label: 'Calendário de operação', group: 'Reposição', icon: CalendarDays, keywords: ['recesso', 'feriado', 'emenda', 'dias fechados'], perform: go('/admin/reposicao/calendario') },
      { id: 'nav.repo-alertas', label: 'Alertas de reposição', group: 'Reposição', icon: BarChart3, perform: go('/admin/reposicao/alertas') },
      // Fila do Top 61 do Raio-X: abre a aba já em mercadoria + Top 61 + pendentes e o 1º item (meta de 25/11).
      { id: 'nav.repo-raio-x-top61', label: 'Raio-X: decidir Top 61', group: 'Reposição', icon: BarChart3, keywords: ['estoque parado', 'encalhe', 'liquidar', 'baixo giro'], perform: go('/admin/reposicao/baixo-giro?aba=raio-x&rxTop=1&rxStatus=pendente&rxFila=1') },
      { id: 'nav.repo-venda-perdida', label: 'Registrar venda perdida', group: 'Reposição', icon: BarChart3, keywords: ['faltou', 'sem estoque', 'ruptura'], perform: go('/admin/reposicao/venda-perdida') },
      // Financeiro
      { id: 'nav.fin-cockpit', label: 'Cockpit CFO', group: 'Financeiro', icon: Shield, keywords: ['CFO', 'caixa'], perform: go('/financeiro/cockpit') },
      { id: 'nav.fin-gestao', label: 'Gestão financeira', group: 'Financeiro', icon: DollarSign, perform: go('/financeiro/gestao') },
      { id: 'nav.credito-limites', label: 'Limites de crédito', group: 'Financeiro', icon: Shield, keywords: ['crédito', 'limite', 'aprovar', 'prazo'], perform: go('/credito/limites') },
      { id: 'nav.credito-fila', label: 'Fila de crédito', group: 'Financeiro', icon: Shield, keywords: ['crédito', 'aprovar', 'pedido', 'fila'], perform: go('/credito/fila') },
      { id: 'nav.cobranca', label: 'Cobrança', group: 'Financeiro', icon: ListChecks, keywords: ['cobrança', 'vencido', 'inadimplência', 'promessa', 'régua'], perform: go('/cobranca') },
      // Tintométrico
      { id: 'nav.tint-formulas', label: 'Buscar fórmula tintométrica', group: 'Tintométrico', icon: Beaker, keywords: ['cor', 'tinta', 'verniz', 'sayer'], perform: go('/tintometrico/formulas') },
      { id: 'nav.tint-catalogo', label: 'Catálogo tintométrico', group: 'Tintométrico', icon: Palette, perform: go('/tintometrico/catalogo') },
      { id: 'nav.tint-contagem', label: 'Contagem de corantes (balcão)', group: 'Tintométrico', icon: Droplets, keywords: ['wp', 'canister', 'recarga', 'estoque'], perform: go('/tintometrico/contagem') },
      // Documentação
      { id: 'nav.design-system', label: 'Design System', group: 'Documentação', icon: BookOpen, perform: go('/design-system') },
      { id: 'nav.settings', label: 'Configurações', group: 'Documentação', icon: Settings, perform: go('/settings') },
      // Ferramentas (cliente)
      { id: 'nav.tools', label: 'Minhas ferramentas', group: 'Afiação', icon: Wrench, perform: go('/tools') },
    ];
  }, [navigate]);

  // Registra os estáticos no registry para que o ShortcutsDialog/help possam listá-los se quiser
  useRegisterCommands(staticCommands);

  // Mescla estáticos + dinâmicos
  const allCommands = useMemo(() => {
    // dedupe por id (dinâmicos sobrescrevem estáticos com mesmo id)
    const map = new Map<string, Command>();
    [...staticCommands, ...dynamicCommands].forEach((c) => map.set(c.id, c));
    return Array.from(map.values());
  }, [staticCommands, dynamicCommands]);

  // Agrupa por `group`
  const groups = useMemo(() => {
    const m = new Map<string, Command[]>();
    for (const c of allCommands) {
      const g = c.group ?? 'Outros';
      if (!m.has(g)) m.set(g, []);
      m.get(g)!.push(c);
    }
    return Array.from(m.entries());
  }, [allCommands]);

  // cmdk by default filtra os items pelo input — desativamos via shouldFilter={false}
  // pra que comandos estáticos APAREÇAM sempre + nossa busca remota tome conta do filtro real.
  // Isso casa melhor com Linear/Raycast: você digita, vê resultados remotos imediatos.

  return (
    <CommandDialog open={open} onOpenChange={(v) => { setOpen(v); if (!v) setQuery(''); }}>
      <CommandInput
        placeholder="Buscar telas, clientes, fórmulas, pedidos..."
        value={query}
        onValueChange={setQuery}
      />
      <CommandList>
        <CommandEmpty>
          {search.isLoading ? (
            <span className="flex items-center justify-center gap-2 py-2 text-sm text-muted-foreground">
              <Loader2 className="w-3.5 h-3.5 animate-spin" />
              Buscando...
            </span>
          ) : query.trim().length >= 2 && search.erros.length > 0 ? (
            <span role="alert" className="text-status-error" data-testid="cmdk-erro-busca">
              Não consegui buscar {search.erros.join(', ')} agora. Tente de novo.
            </span>
          ) : query.trim().length >= 2 ? (
            'Nada encontrado para esta busca.'
          ) : (
            'Digite ao menos 2 caracteres para buscar clientes, fórmulas ou pedidos.'
          )}
        </CommandEmpty>

        {/* Falha PARCIAL (outra categoria achou algo): avisa em vez de parecer "não há clientes" */}
        {search.isActive && search.hasResults && search.erros.length > 0 && (
          <div role="alert" className="px-3 py-2 text-xs text-status-error" data-testid="cmdk-erro-parcial">
            Não consegui buscar {search.erros.join(', ')} agora.
          </div>
        )}

        {/* Resultados remotos — aparecem PRIMEIRO quando há query ativa */}
        {search.isActive && search.groups.map(({ heading, results }) => (
          <CommandGroup key={`remote-${heading}`} heading={heading}>
            {results.map((r) => {
              const Icon = iconForKind(r.kind);
              return (
                <CommandItem
                  key={`${r.kind}-${r.id}`}
                  value={`__remote__ ${r.title} ${r.subtitle ?? ''} ${r.kind}`}
                  onSelect={() => goToResult(r)}
                >
                  <Icon className="mr-2 h-4 w-4 shrink-0 text-muted-foreground" />
                  <span className="flex-1 truncate">{r.title}</span>
                  {r.subtitle && (
                    <span className="ml-2 text-xs text-muted-foreground font-tabular truncate max-w-[160px]">
                      {r.subtitle}
                    </span>
                  )}
                </CommandItem>
              );
            })}
          </CommandGroup>
        ))}

        {/* Recentes — aparecem só quando query vazia */}
        {!query.trim() && recents.length > 0 && (
          <>
            <CommandGroup heading="Recentes">
              {recents.map((r) => {
                return (
                  <CommandItem
                    key={`recent-${r.kind}-${r.id}`}
                    value={`__recent__ ${r.title} ${r.subtitle ?? ''}`}
                    onSelect={() => goToResult(r)}
                  >
                    <Clock className="mr-2 h-4 w-4 shrink-0 text-muted-foreground/60" />
                    <span className="flex-1 truncate">{r.title}</span>
                    {r.subtitle && (
                      <span className="ml-2 text-xs text-muted-foreground font-tabular truncate max-w-[160px]">
                        {r.subtitle}
                      </span>
                    )}
                  </CommandItem>
                );
              })}
              <CommandItem
                value="__clear-recents__"
                onSelect={() => clearRecents()}
                className="text-xs text-muted-foreground"
              >
                <X className="mr-2 h-3 w-3 shrink-0" />
                Limpar recentes
              </CommandItem>
            </CommandGroup>
            <CommandSeparator />
          </>
        )}

        {/* Comandos estáticos / dinâmicos — sempre visíveis */}
        {groups.map(([group, items]) => (
          <CommandGroup key={group} heading={group}>
            {items.map((cmd) => {
              const Icon = cmd.icon;
              return (
                <CommandItem
                  key={cmd.id}
                  value={[cmd.label, cmd.group, ...(cmd.keywords ?? [])].filter(Boolean).join(' ')}
                  onSelect={() => cmd.perform(close)}
                >
                  {Icon && <Icon className="mr-2 h-4 w-4 shrink-0 text-muted-foreground" />}
                  <span className="flex-1">{cmd.label}</span>
                  {cmd.hint && (
                    <span className="ml-2 text-xs text-muted-foreground">{cmd.hint}</span>
                  )}
                </CommandItem>
              );
            })}
          </CommandGroup>
        ))}
      </CommandList>
    </CommandDialog>
  );
}
