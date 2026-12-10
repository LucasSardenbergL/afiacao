import React, { lazy, Suspense, useState, useEffect } from 'react';
import { ImpersonationBanner } from '@/components/impersonation/ImpersonationBanner';
import { useLocation, useNavigate } from 'react-router-dom';
import { BookOpen, Lock, Calculator, Palette, LayoutDashboard, Users, ShoppingCart, Phone, BarChart3, Settings, ChevronLeft, ChevronRight, Bell, User, LogOut, Package, TrendingUp, Target, Menu, X, PlusCircle, Shield, Wrench, Award, Crown, DollarSign, UserCheck, FileCheck, Factory, Percent, Database, Library, Crosshair, ListChecks, Landmark, Banknote, UserX, ShieldCheck, MessageCircle, MessageSquareText, ClipboardList, Lightbulb, Radar, AlertTriangle, CalendarDays } from 'lucide-react';
import { cn } from '@/lib/utils';
import { useAuth } from '@/contexts/AuthContext';
import { AppShellProvider } from '@/contexts/AppShellContext';
import { Button } from '@/components/ui/button';
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from '@/components/ui/dropdown-menu';
import {
  Tooltip,
  TooltipContent,
  TooltipTrigger,
} from '@/components/ui/tooltip';
import { HelpDrawer } from '@/components/help/HelpDrawer';
import { useMelhoriasBadge } from '@/hooks/useMelhorias';
import { useAlertasCriticos } from '@/hooks/useAlertasCriticos';
import { useFinanceiroAlertas } from '@/hooks/useFinanceiroAlertas';
import { useContagemFilaCredito } from '@/components/shell/useContagemFilaCredito';
import { useTintAlertas } from '@/hooks/useTintAlertas';
import { useOportunidadesAtivasCount } from '@/hooks/useReposicaoSessao';
import { ShortcutsRegistryProvider } from '@/components/shell/ShortcutsRegistry';
import { ShortcutsDialog } from '@/components/shell/ShortcutsDialog';
import { CommandsRegistryProvider } from '@/components/shell/CommandsRegistry';
import { CommandPalette } from '@/components/shell/CommandPalette';
import { CommandPaletteTrigger } from '@/components/shell/CommandPaletteTrigger';
import { CompanySwitcher } from '@/components/shell/CompanySwitcher';
import { NetworkStatusIndicator } from '@/components/shell/NetworkStatusIndicator';
import { useSaidaComFilaPendente } from '@/components/shell/SaidaComFilaPendente';
import { DataHealthBadge } from '@/components/shell/DataHealthBadge';
import { BadgeIndisponivel } from '@/components/shell/BadgeDeContagem';
import { faceDoBadge, motivoDoBadgeIndisponivel, primitivosDoBadge } from '@/components/shell/badge-de-contagem';
import {
  useAumentosAtivosBadge,
  useNegociacaoNovasBadge,
  useNotificacoesPendentesBadge,
  usePedidosPendentesBadge,
} from '@/components/shell/useContagensDoShell';
import { ThemeToggle } from '@/components/shell/ThemeToggle';
import { VersaoDoApp } from '@/components/shell/VersaoDoApp';
import { NotificacoesDoMenu } from '@/components/push/NotificacoesDoMenu';
import { IndicadorAtualizacao } from '@/components/shell/IndicadorAtualizacao';
import { ExigenciaDeVersao } from '@/components/shell/ExigenciaDeVersao';
import { PageViewTracker } from '@/components/shell/PageViewTracker';
import { AnalyticsIdentify } from '@/components/shell/AnalyticsIdentify';
import { GlobalBreadcrumbs } from "@/components/shell/GlobalBreadcrumbs";
import { useFeatureFlagBodyClass } from '@/hooks/useFeatureFlag';
import { useSidebarFavorites } from '@/hooks/useSidebarFavorites';

/**
 * Chips/badges cross-módulo do header em lazy (mesmo racional do CallCopilotHud
 * no AppShellLayout): importados estáticos, arrastavam o grafo dos módulos
 * financeiro/farmer/governança pro entry — medido em 2026-07-08 pelo
 * `bun scripts/bundle-modulos.ts` (~48KB fonte de módulos de negócio no eager,
 * F4 da modularização). Lazy tira do caminho crítico do boot; o chip aparece
 * no idle pós-boot (fallback null — elemento inline pequeno, sem layout shift
 * perceptível). Os HOOKS do sino (useFinanceiroAlertas etc.) seguem eager —
 * refactor deles é PR dedicado (ver docs/historico/modularizacao.md).
 */
const ActiveOverrideBadge = lazy(() =>
  import('@/components/financeiro/ActiveOverrideBadge').then((m) => ({ default: m.ActiveOverrideBadge }))
);
const PersonaSwitcherChip = lazy(() =>
  import('@/components/dashboard/PersonaSwitcherChip').then((m) => ({ default: m.PersonaSwitcherChip }))
);
const MelhoriasPopover = lazy(() =>
  import('@/components/melhorias/MelhoriasPopover').then((m) => ({ default: m.MelhoriasPopover }))
);
import { useSalesOnlyRestriction } from '@/hooks/useSalesOnlyRestriction';
import { useDisplayAccess } from '@/hooks/useDisplayAccess';
import { itemVisivelParaSalesOnly, SECAO_VENDAS } from '@/lib/nav/home-por-persona';
import { podeProspectarRadar } from '@/lib/nav/acesso-radar';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { useRouteTracker } from '@/lib/dashboard/route-tracker';
import { useOfflineFlush } from '@/hooks/useOfflineFlush';
import { registerAllOfflineHandlers } from '@/lib/offline-handlers';
import { useMissedCount } from '@/hooks/useCallLog';
import { useMinhasTarefas } from '@/hooks/useTarefas';
import { useWhatsappSlaBadge } from '@/queries/useWhatsappSla';
import { Droplets, Filter, Star } from 'lucide-react';
import { MODULOS } from '@/lib/modulos/manifesto';
import { rotaCongelada } from '@/lib/modulos/congelamento';
import { usePrefetchRota } from '@/lib/preload-rota';
import { itemNavAtivo } from '@/lib/item-nav-ativo';

/* ─── Navigation config ─── */
interface NavItem {
  icon: React.ElementType;
  label: string;
  path: string;
  badge?: number;
  badgeVariant?: 'default' | 'destructive';
  /** A contagem do badge NÃO pôde ser lida — desenha "?" com este motivo (BadgeDeContagem). */
  badgeIndisponivel?: string;
  /** Visível a QUALQUER staff (employee/master). Era `managerOnly` — nome mentiroso. */
  staffOnly?: boolean;
  masterOnly?: boolean;
  /** Visível apenas a gestor comercial (gerencial/estrategico/super_admin) OU master. */
  gestorComercialOuMaster?: boolean;
  /** Visível a quem prospecta no Radar: gestor comercial, master ou vendedor (`podeProspectarRadar`). */
  radarProspectar?: boolean;
}

const unifiedNavSections: { title: string; items: NavItem[] }[] = [
  {
    title: 'Principal',
    items: [
      { icon: LayoutDashboard, label: 'Dashboard', path: '/' },
      { icon: Target, label: 'Meu dia', path: '/meu-dia' },
      { icon: Users, label: 'Clientes', path: '/admin/customers' },
    ],
  },
  {
    title: 'Afiação',
    items: [
      { icon: Wrench, label: 'Ferramentas', path: '/tools' },
      { icon: Award, label: 'Gamificação', path: '/gamification' },
      { icon: Crown, label: 'Prime', path: '/prime' },
    ],
  },
  {
    title: SECAO_VENDAS,
    // Ordem = fluxo do dia da vendedora: ligar (rota D-1) → responder (WhatsApp) →
    // vender (novo pedido) → acompanhar (pedidos). Secundários (telefone/hub) depois.
    // Enxugado p/ a vendedora não se perder (decisão Lucas, 2026-06-11):
    //  • "Lista de ligação" → "Quem ligar hoje" (nome auto-explicativo do trabalho do dia).
    //  • "Chamadas pendentes" SAIU daqui → virou nudge no Meu Dia, que também saiu em
    //    2026-10-20 (telefonia congelada pelo M-41; call_log parado desde 2026-06-09).
    //  • "Preview propostas" é tela TÉCNICA de inspeção das propostas que a IA gera
    //    no WhatsApp → restrita a gestor/master (a vendedora não a usa).
    items: [
      { icon: ListChecks, label: 'Quem ligar hoje', path: '/rota/ligacoes', staffOnly: true },
      { icon: MessageCircle, label: 'WhatsApp', path: '/whatsapp', staffOnly: true },
      { icon: PlusCircle, label: 'Novo pedido', path: '/sales/new' },
      { icon: ShoppingCart, label: 'Pedidos', path: '/sales' },
      { icon: Phone, label: 'Telefonia', path: '/telefonia' },
      { icon: Wrench, label: 'Ferramentas de venda', path: '/vendas/ferramentas' },
      // Prospecção é trabalho de VENDA: o vendedor sales-only só vê esta seção (migration 20261029201200).
      { icon: Radar, label: 'Radar de Clientes', path: '/radar', radarProspectar: true },
      // Funil do lead empurrado (pacote H): uso de cada vendedor — só gestor/master (a RPC confere de novo).
      { icon: Filter, label: 'Funil do Radar', path: '/radar/funil', gestorComercialOuMaster: true },
      { icon: ClipboardList, label: 'Tarefas', path: '/tarefas', gestorComercialOuMaster: true },
      { icon: ListChecks, label: 'Tarefas recorrentes', path: '/tarefas/templates', gestorComercialOuMaster: true },
      { icon: MessageSquareText, label: 'Preview propostas', path: '/rota/propostas', gestorComercialOuMaster: true },
    ],
  },
  {
    title: 'Estoque',
    items: [
      { icon: FileCheck, label: 'Recebimento', path: '/admin/estoque/recebimento' },
      { icon: Package, label: 'Picking & Estoque', path: '/admin/estoque/picking' },
    ],
  },
  {
    title: 'Reposição',
    items: [
      { icon: LayoutDashboard, label: 'Pedidos de compra', path: '/admin/reposicao/pedidos', staffOnly: true },
      { icon: TrendingUp, label: 'Mercado', path: '/admin/reposicao/sessao/mercado', staffOnly: true },
      { icon: Settings, label: 'Parâmetros', path: '/admin/reposicao/sessao/parametros', staffOnly: true },
      { icon: Database, label: 'Cadastros', path: '/admin/reposicao/cadastros', staffOnly: true },
      { icon: Package, label: 'Embalagem econômica', path: '/admin/reposicao/embalagem', staffOnly: true },
      { icon: AlertTriangle, label: 'Baixo giro', path: '/admin/reposicao/baixo-giro', staffOnly: true },
      { icon: CalendarDays, label: 'Calendário de operação', path: '/admin/reposicao/calendario', staffOnly: true },
    ],
  },
  {
    title: 'Produção',
    items: [
      { icon: Wrench, label: 'Ordens de Produção', path: '/producao' },
    ],
  },
  {
    title: 'Performance',
    items: [
      { icon: BarChart3, label: 'Performance', path: '/performance' },
      { icon: Users, label: 'Venda por cliente', path: '/admin/venda-cliente', masterOnly: true },
    ],
  },
  {
    title: 'Inteligência',
    items: [
      { icon: BarChart3, label: 'Dashboard Intel', path: '/intelligence' },
      { icon: Target, label: 'AI Ops', path: '/ai-ops' },
    ],
  },
  {
    title: 'Financeiro',
    items: [
      { icon: Shield, label: 'Cockpit CFO', path: '/financeiro/cockpit', staffOnly: true },
      { icon: Shield, label: 'Limites de crédito', path: '/credito/limites', staffOnly: true },
      { icon: DollarSign, label: 'Gestão Financeira', path: '/financeiro/gestao', staffOnly: true },
      { icon: BarChart3, label: 'Análise e Config', path: '/financeiro/analise', staffOnly: true },
      { icon: Target, label: 'Orçamento', path: '/financeiro/orcamento', staffOnly: true },
      { icon: TrendingUp, label: 'Retorno & Valor', path: '/financeiro/valor', masterOnly: true },
      { icon: Percent, label: 'Regime Tributário', path: '/financeiro/regime-tributario', masterOnly: true },
      { icon: Landmark, label: 'Extrato Bancário', path: '/financeiro/extrato-bancario', staffOnly: true },
      { icon: Landmark, label: 'Custo de Funding', path: '/financeiro/funding', masterOnly: true },
      { icon: Banknote, label: 'Antecipação', path: '/financeiro/antecipacao', masterOnly: true },
      { icon: ShieldCheck, label: 'Fila de crédito', path: '/credito/fila', staffOnly: true },
      { icon: ListChecks, label: 'Cobrança', path: '/cobranca', staffOnly: true },
      { icon: Crosshair, label: 'Cockpit de Valor', path: '/financeiro/valor-cockpit', gestorComercialOuMaster: true },
      { icon: ListChecks, label: 'Próxima Ação', path: '/financeiro/proxima-acao', gestorComercialOuMaster: true },
    ],
  },
  {
    title: 'Tintométrico',
    items: [
      { icon: BarChart3, label: 'Dashboard', path: '/tintometrico', staffOnly: true },
      { icon: Palette, label: 'Catálogo e Preços', path: '/tintometrico/catalogo', staffOnly: true },
      { icon: Droplets, label: 'Contagem de corantes', path: '/tintometrico/contagem', staffOnly: true },
      { icon: Settings, label: 'Integração e Sync', path: '/tintometrico/integracao', staffOnly: true },
    ],
  },
  {
    title: 'Automação',
    items: [
      { icon: Bell, label: 'Notificações', path: '/admin/notificacoes', staffOnly: true },
    ],
  },
  {
    title: 'Gestão',
    items: [
      { icon: UserCheck, label: 'Liberar Acessos', path: '/admin/approvals', staffOnly: true },
      { icon: Users, label: 'Departamentos', path: '/admin/departments', staffOnly: true },
      { icon: UserX, label: 'Clientes não-vinculados', path: '/admin/clientes-nao-vinculados', gestorComercialOuMaster: true },
      { icon: Users, label: 'Grupos de Cliente', path: '/gestao/grupos-cliente', gestorComercialOuMaster: true },
      { icon: Library, label: 'Base de conhecimento', path: '/admin/knowledge-base', staffOnly: true },
      { icon: Calculator, label: 'Calculadora de rendimento', path: '/admin/calculadora' },
      { icon: Factory, label: 'Processos padrão', path: '/admin/standard-processes' },
      { icon: Shield, label: 'Admin & Relatórios', path: '/gestao/admin', staffOnly: true },
      { icon: Lock, label: 'Governança', path: '/gestao/governanca', staffOnly: true },
      { icon: ShieldCheck, label: 'Saúde de Dados', path: '/gestao/saude-dados', gestorComercialOuMaster: true },
      { icon: MessageCircle, label: 'SLA WhatsApp', path: '/whatsapp/sla', gestorComercialOuMaster: true },
      { icon: Lightbulb, label: 'Melhorias (fila)', path: '/gestao/melhorias', masterOnly: true },
    ],
  },
];

const docNavSection: { title: string; items: NavItem[] } = {
  title: 'Documentação',
  items: [
    { icon: BookOpen, label: 'Ajuda', path: '/admin/ajuda' },
    { icon: BookOpen, label: 'Design System', path: '/design-system' },
    { icon: BookOpen, label: 'UX Rules', path: '/ux-rules' },
  ],
};

/** M-41: item de módulo congelado some da navegação (a rota já redireciona no GuardModuloCongelado). */
const navSections = [...unifiedNavSections, docNavSection]
  .map((s) => ({ ...s, items: s.items.filter((it) => !rotaCongelada(it.path, MODULOS)) }))
  .filter((s) => s.items.length > 0);
/** Todos os paths do menu — o item ativo é o de prefixo mais longo (`/sales/new` não acende `/sales`). */
const TODOS_PATHS_NAV = navSections.flatMap((s) => s.items.map((it) => it.path));

// Badges de módulo congelado não fazem poll: o item sumiu da navegação e a tabela não tem uso.
const TELEFONIA_CONGELADA = rotaCongelada('/telefonia', MODULOS) !== null;
const WHATSAPP_CONGELADO = rotaCongelada('/whatsapp', MODULOS) !== null;
const TAREFAS_CONGELADAS = rotaCongelada('/tarefas', MODULOS) !== null;

/* ─── Sidebar — seções secundárias colapsadas por padrão ─── */
const SECONDARY_SECTIONS = ['Performance', 'Inteligência', 'Automação', 'Documentação'];

function SidebarSection({
  title,
  collapsed,
  defaultOpen,
  isActive,
  navigate,
  items,
  onToggleFavorite,
  isFavorite,
}: {
  title: string;
  collapsed: boolean;
  defaultOpen: boolean;
  isActive: (path: string) => boolean;
  navigate: (path: string) => void;
  items: NavItem[];
  onToggleFavorite?: (path: string) => void;
  isFavorite?: (path: string) => boolean;
}) {
  // Persistência localStorage do estado de cada seção pra preservar entre sessões
  const storageKey = `sidebar-section-${title}`;
  const [open, setOpen] = React.useState<boolean>(() => {
    if (typeof window === 'undefined') return defaultOpen;
    const stored = window.localStorage.getItem(storageKey);
    return stored === null ? defaultOpen : stored === '1';
  });

  React.useEffect(() => {
    if (typeof window !== 'undefined') {
      window.localStorage.setItem(storageKey, open ? '1' : '0');
    }
  }, [open, storageKey]);

  // Em modo collapsed, mostra todos sem agrupador (tooltip dá o nome)
  if (collapsed) {
    return (
      <div className="mb-1">
        <div className="my-1 mx-2 border-t border-sidebar-border/50" />
        {items.map((item) => (
          <SidebarItem
            key={item.path}
            item={item}
            active={isActive(item.path)}
            navigate={navigate}
            collapsed
          />
        ))}
      </div>
    );
  }

  return (
    <div className="mb-1">
      <button
        type="button"
        onClick={() => setOpen((v) => !v)}
        className="w-full flex items-center justify-between px-3 py-1.5 group"
      >
        <span className="text-2xs font-medium uppercase tracking-wider text-sidebar-muted group-hover:text-sidebar-foreground transition-colors">
          {title}
        </span>
        <ChevronRight
          className={cn(
            'w-3 h-3 text-sidebar-muted transition-transform group-hover:text-sidebar-foreground',
            open && 'rotate-90',
          )}
        />
      </button>
      {open && (
        // stagger-children dá fade-in cascateado quando a seção expande
        <div className="stagger-children">
          {items.map((item) => (
            <SidebarItem
              key={item.path}
              item={item}
              active={isActive(item.path)}
              navigate={navigate}
              collapsed={false}
              onToggleFavorite={onToggleFavorite}
              isFavorite={isFavorite?.(item.path)}
            />
          ))}
        </div>
      )}
    </div>
  );
}

// memo (plano v4, lote 10 — C8): cada navegação re-renderizava TODOS os itens visíveis da nav; com
// props estáveis (`item` do useMemo de badges, `navigate` estável do AppSidebar) só os 2 itens cujo
// `active` muda re-renderizam.
const SidebarItem = React.memo(function SidebarItem({
  item,
  active,
  navigate,
  collapsed,
  onToggleFavorite,
  isFavorite,
}: {
  item: NavItem;
  active: boolean;
  navigate: (path: string) => void;
  collapsed: boolean;
  onToggleFavorite?: (path: string) => void;
  isFavorite?: boolean;
}) {
  const Icon = item.icon;
  const showStar = !collapsed && onToggleFavorite;
  // F5 (plano v5): apontar/focar o item já baixa o chunk da rota; o clique só navega.
  const prefetch = usePrefetchRota(item.path);
  const button = (
    <div
      className={cn(
        'group/item relative flex items-center w-full',
        collapsed ? 'justify-center mx-1' : 'mx-2',
      )}
    >
      <button
        onClick={() => navigate(item.path)}
        {...prefetch}
        className={cn(
          'flex items-center gap-2.5 w-full rounded-md text-sm font-medium transition-colors',
          collapsed ? 'justify-center px-2 py-2' : 'px-3 py-1.5',
          active
            ? 'bg-sidebar-accent text-sidebar-accent-foreground'
            : 'text-sidebar-foreground hover:bg-sidebar-accent/60 hover:text-sidebar-accent-foreground'
        )}
      >
        <Icon className={cn('shrink-0', collapsed ? 'w-5 h-5' : 'w-4 h-4')} />
        {!collapsed && <span className="truncate">{item.label}</span>}
        {!collapsed && item.badgeIndisponivel && <BadgeIndisponivel motivo={item.badgeIndisponivel} />}
        {!collapsed && !item.badgeIndisponivel && item.badge && item.badge > 0 && (
          <span className={cn(
            'ml-auto text-2xs rounded-full px-1.5 py-0.5 min-w-[18px] text-center tabular-nums',
            item.badgeVariant === 'destructive'
              ? 'bg-destructive text-destructive-foreground'
              : 'bg-primary text-primary-foreground'
          )}>
            {item.badge}
          </span>
        )}
      </button>
      {showStar && (
        <button
          type="button"
          onClick={(e) => { e.stopPropagation(); onToggleFavorite!(item.path); }}
          className={cn(
            'absolute right-1.5 top-1/2 -translate-y-1/2 p-1 rounded-md transition-opacity',
            isFavorite
              ? 'opacity-100 text-status-warning-bold'
              : 'opacity-0 group-hover/item:opacity-60 hover:opacity-100 text-sidebar-muted',
          )}
          aria-label={isFavorite ? 'Remover dos favoritos' : 'Adicionar aos favoritos'}
        >
          <Star className={cn('w-3 h-3', isFavorite && 'fill-current')} />
        </button>
      )}
    </div>
  );

  if (collapsed) {
    return (
      <Tooltip delayDuration={0}>
        <TooltipTrigger asChild>{button}</TooltipTrigger>
        <TooltipContent side="right" className="font-medium">
          {item.label}
        </TooltipContent>
      </Tooltip>
    );
  }
  return button;
});

// memo: com props estáveis (onToggle é useCallback no AppShell), re-renders do
// shell (mobileOpen, lente, contexts) não re-renderizam os 80+ itens da nav.
// Navegação e badges continuam re-renderizando por dentro (useLocation/queries).
const AppSidebar = React.memo(function AppSidebar({ collapsed, onToggle }: { collapsed: boolean; onToggle: () => void }) {
  const location = useLocation();
  // `useNavigate` troca de identidade a cada rota (react-router 6): passado direto aos itens,
  // derrubaria o memo do SidebarItem justamente na navegação. A ref guarda o atual; `irPara` é estável.
  const navigate = useNavigate();
  const navigateRef = React.useRef(navigate);
  React.useLayoutEffect(() => {
    navigateRef.current = navigate;
  });
  const irPara = React.useCallback((path: string) => navigateRef.current(path), []);
  const { isStaff, isMaster, user } = useAuth();
  const isSalesOnly = useSalesOnlyRestriction();
  const { displayRole, displayCommercialRole, displayIsStaff, displayIsMaster, displayIsGestorComercial, displayIsSalesOnly, displayLoading } = useDisplayAccess();
  const displayRadar = podeProspectarRadar({ role: displayRole, commercialRole: displayCommercialRole });
  const { isImpersonating, effectiveUserId } = useImpersonation();
  const { favorites, isFavorite, toggle: toggleFavorite } = useSidebarFavorites();

  // Gate único de TODOS os polls de badge do shell (Reposição, outliers,
  // financeiro, tint): cliente final e vendedor sales-only não acessam essas
  // telas — sem o gate eles polavam tabelas que a RLS nega a cada 30-60s
  // (com retry 2 = até 9 req/min desperdiçados por usuário em idle).
  // `refetchIntervalInBackground: false` (default do React Query) já pausa
  // polls quando o tab está hidden — explicitado abaixo pra deixar a intenção
  // clara e evitar mudança silenciosa se algum dia alguém ligar pra true.
  const enableStaffPolls = isStaff && !isSalesOnly;

  // Contador de alertas de outlier pendentes (críticos + atenção) — UMA query alimenta os dois
  // badges (/alertas e o destrutivo de /sessao/parametros); erro → null esconde o badge.
  const { data: alertasCriticos } = useAlertasCriticos(enableStaffPolls);

  // Contadores de pedidos pendentes, aumentos ativos, negociação paralela e notificações:
  // contrato de 3 faces (plano v8, C14 — o mesmo do C11): número / oculto / "?" quando a
  // leitura falhou. Os hooks LANÇAM no erro (antes `return count ?? 0` sumia com a falha).
  const pedidosPendentesBadge = primitivosDoBadge(
    faceDoBadge(usePedidosPendentesBadge(enableStaffPolls)),
    'os pedidos pendentes de aprovação',
  );
  const aumentosAtivosBadge = primitivosDoBadge(
    faceDoBadge(useAumentosAtivosBadge(enableStaffPolls)),
    'os aumentos ativos',
  );
  const negociacaoNovasBadge = primitivosDoBadge(
    faceDoBadge(useNegociacaoNovasBadge(enableStaffPolls)),
    'as sugestões de negociação',
  );
  const notificacoesPendentesBadge = primitivosDoBadge(
    faceDoBadge(useNotificacoesPendentesBadge(enableStaffPolls)),
    'as notificações pendentes',
  );
  // Primitivos para o useMemo abaixo (plano v4, lote 10 — C8).
  const pedidosPendentes = pedidosPendentesBadge.valor;
  const pedidosPendentesIndisponivel = pedidosPendentesBadge.indisponivel;
  const aumentosAtivos = aumentosAtivosBadge.valor;
  const aumentosAtivosIndisponivel = aumentosAtivosBadge.indisponivel;
  const negociacaoNovasCount = negociacaoNovasBadge.valor;
  const negociacaoNovasIndisponivel = negociacaoNovasBadge.indisponivel;
  const notificacoesPendentes = notificacoesPendentesBadge.valor;
  const notificacoesPendentesIndisponivel = notificacoesPendentesBadge.indisponivel;

  // Contador de oportunidades econômicas ativas hoje (OBEN) — hook único com queryKey
  // estável (1 request/60s na view cara). Degrada honesto p/ null em erro →
  // badge oculto, não fabrica "0". Detalhe em useReposicaoSessao.ts.
  const { data: oportunidadesAtivas } = useOportunidadesAtivasCount({ enabled: enableStaffPolls });

  const { data: financeiroAtrasados } = useFinanceiroAlertas(enableStaffPolls);
  const { data: tintErros } = useTintAlertas(enableStaffPolls);

  // Badge de perdidas não-lidas na Central de Telefonia (refetch a cada 30s).
  // Na lente "Ver como", conta as do ALVO (effectiveUserId) — coerente com o
  // histórico da própria tela; fora da lente é o próprio usuário.
  const { data: missedCallsCount } = useMissedCount(TELEFONIA_CONGELADA ? undefined : (effectiveUserId ?? undefined));

  // Badge de tarefas abertas da vendedora (reusa useMinhasTarefas → mesmo
  // cache do card de "Meu dia": 1 request, 2 consumidores; refetch 60s +
  // invalidação nas mutations do módulo mantêm badge e card sempre iguais).
  const { data: minhasTarefas } = useMinhasTarefas({ enabled: !TAREFAS_CONGELADAS });
  const tarefasCount = minhasTarefas?.length ?? 0;

  // Badge vermelho de WhatsApp: clientes MEUS com SLA vencido (vermelho).
  // Compartilha a queryKey/cache do useWhatsappSla (dado consistente com o
  // card/inbox; realtime das telas ricas atualiza o badge). Gate `isStaff`
  // SEM o !isSalesOnly do enableStaffPolls: a vendedora sales-only VÊ o item
  // /whatsapp (allowlist) e é justamente o público-alvo do SLA (#587) — o
  // poll dela é 1 view/60s que ela já paga ao abrir o inbox.
  const { data: waSlaMeusVermelhos } = useWhatsappSlaBadge(user?.id, isStaff && !WHATSAPP_CONGELADO);

  // Badge de melhorias abertas: a fila é master-only (item de nav masterOnly),
  // então o poll só roda pro master REAL — um employee polando contaria só os
  // PRÓPRIOS abertos (RLS) e mostraria badge errado.
  // Contrato de 3 faces (plano v7, C11): número / oculto / "?" quando a leitura falhou.
  const melhoriasQuery = useMelhoriasBadge(enableStaffPolls && isMaster);
  // Fila de crédito: solicitações EFETIVAS abertas (RLS: só gestor/master conta). Erro → badge some.
  const { data: filaCreditoAbertas } = useContagemFilaCredito(enableStaffPolls);

  const melhoriasFace = faceDoBadge(melhoriasQuery);
  // Primitivos para o useMemo abaixo: o objeto da face é novo a cada render e invalidaria o memo
  // dos itens da nav (plano v4, lote 10 — C8).
  const melhoriasAbertas = melhoriasFace.tipo === 'numero' ? melhoriasFace.valor : undefined;
  const melhoriasIndisponivel =
    melhoriasFace.tipo === 'indisponivel'
      ? motivoDoBadgeIndisponivel('as melhorias abertas', melhoriasFace.estado, melhoriasFace.ultimo)
      : undefined;

  const sectionsWithBadges = React.useMemo(
    () => navSections.map((s) => ({
      ...s,
      items: s.items.map((it) => {
        if (isImpersonating) return it; // na lente, sem badges (refletiriam dado do master)
        if (it.path === '/admin/reposicao/alertas' && alertasCriticos) {
          return { ...it, badge: alertasCriticos };
        }
        if (it.path === '/admin/reposicao/pedidos' && pedidosPendentesIndisponivel) {
          return { ...it, badgeIndisponivel: pedidosPendentesIndisponivel };
        }
        if (it.path === '/admin/reposicao/pedidos' && pedidosPendentes) {
          return { ...it, badge: pedidosPendentes };
        }
        if (it.path === '/admin/reposicao/aumentos' && aumentosAtivosIndisponivel) {
          return { ...it, badgeIndisponivel: aumentosAtivosIndisponivel };
        }
        if (it.path === '/admin/reposicao/aumentos' && aumentosAtivos) {
          return { ...it, badge: aumentosAtivos };
        }
        if (it.path === '/admin/reposicao/oportunidades' && oportunidadesAtivas) {
          return { ...it, badge: oportunidadesAtivas };
        }
        if (it.path === '/admin/reposicao/negociacao-paralela' && negociacaoNovasIndisponivel) {
          return { ...it, badgeIndisponivel: negociacaoNovasIndisponivel };
        }
        if (it.path === '/admin/reposicao/negociacao-paralela' && negociacaoNovasCount) {
          return { ...it, badge: negociacaoNovasCount };
        }
        if (it.path === '/admin/notificacoes' && notificacoesPendentesIndisponivel) {
          return { ...it, badgeIndisponivel: notificacoesPendentesIndisponivel };
        }
        if (it.path === '/admin/notificacoes' && notificacoesPendentes) {
          return { ...it, badge: notificacoesPendentes, badgeVariant: 'destructive' as const };
        }
        if (it.path === '/admin/reposicao/sessao/parametros' && alertasCriticos && alertasCriticos > 0) {
          return { ...it, badge: alertasCriticos, badgeVariant: 'destructive' as const };
        }
        if (it.path === '/financeiro/gestao' && financeiroAtrasados && financeiroAtrasados > 0) {
          return { ...it, badge: financeiroAtrasados, badgeVariant: 'destructive' as const };
        }
        if (it.path === '/tintometrico' && tintErros && tintErros > 0) {
          return { ...it, badge: tintErros, badgeVariant: 'destructive' as const };
        }
        if (it.path === '/telefonia' && missedCallsCount && missedCallsCount > 0) {
          return { ...it, badge: missedCallsCount, badgeVariant: 'destructive' as const };
        }
        if (it.path === '/meu-dia' && tarefasCount > 0) {
          return { ...it, badge: tarefasCount };
        }
        if (it.path === '/whatsapp' && waSlaMeusVermelhos && waSlaMeusVermelhos > 0) {
          return { ...it, badge: waSlaMeusVermelhos, badgeVariant: 'destructive' as const };
        }
        if (it.path === '/credito/fila' && filaCreditoAbertas && filaCreditoAbertas > 0) {
          return { ...it, badge: filaCreditoAbertas, badgeVariant: 'destructive' as const };
        }
        if (it.path === '/gestao/melhorias' && melhoriasIndisponivel) {
          return { ...it, badgeIndisponivel: melhoriasIndisponivel };
        }
        if (it.path === '/gestao/melhorias' && melhoriasAbertas) {
          return { ...it, badge: melhoriasAbertas };
        }
        return it;
      }),
    })),
    [pedidosPendentes, pedidosPendentesIndisponivel, aumentosAtivos, aumentosAtivosIndisponivel, oportunidadesAtivas, negociacaoNovasCount, negociacaoNovasIndisponivel, notificacoesPendentes, notificacoesPendentesIndisponivel, alertasCriticos, financeiroAtrasados, tintErros, missedCallsCount, tarefasCount, waSlaMeusVermelhos, melhoriasAbertas, melhoriasIndisponivel, filaCreditoAbertas, isImpersonating],
  );

  const isActive = (path: string) => itemNavAtivo(location.pathname, path, TODOS_PATHS_NAV);

  return (
    <aside
      className={cn(
        'fixed left-0 bottom-0 z-40 flex flex-col overflow-hidden bg-sidebar border-r border-sidebar-border transition-all duration-200',
        isImpersonating ? 'faixa-ver-como-top' : 'top-0',
        collapsed ? 'w-sidebar-collapsed' : 'w-sidebar'
      )}
    >
      {/* Logo — wordmark "Colacor" refinado: peso 500 + tracking -0.045em + underline gradient
         O underline é a "spine" visual do app — gradient sutil que distingue Colacor de
         qualquer template Vercel genérico. Aparece só na sidebar expandida. */}
      <div className={cn(
        'flex items-center border-b border-sidebar-border px-3',
        // Alinha com a topbar: com a faixa "Ver como" a área segura já ficou na faixa.
        isImpersonating ? 'h-12' : 'h-topbar pt-[env(safe-area-inset-top)]',
        collapsed ? 'justify-center' : 'justify-between'
      )}>
        {!collapsed && (
          <div className="flex items-baseline gap-0.5 group">
            <span
              className="text-foreground text-base"
              style={{ fontWeight: 500, letterSpacing: '-0.045em' }}
            >
              Colacor
            </span>
            <span
              aria-hidden
              className="ml-0.5 inline-block w-1 h-1 rounded-full bg-gradient-to-br from-foreground to-status-info self-end mb-1.5 group-hover:scale-125 transition-transform"
            />
          </div>
        )}
        {collapsed && (
          <div className="w-7 h-7 rounded-md bg-foreground text-background flex items-center justify-center text-sm" style={{ fontWeight: 500, letterSpacing: '-0.04em' }}>
            C
          </div>
        )}
        {!collapsed && (
          <button
            onClick={onToggle}
            className="p-1.5 rounded-md text-sidebar-muted hover:text-sidebar-foreground hover:bg-sidebar-accent transition-colors"
            aria-label="Recolher menu"
          >
            <ChevronLeft className="w-4 h-4" />
          </button>
        )}
      </div>

      {/* Navigation — Favoritos no topo (se houver) + seções secundárias colapsadas por padrão */}
      <nav className="flex-1 min-h-0 overflow-y-auto py-2">
        {/* Lente carregando o perfil do alvo: placeholder em vez de menu parcial
            (sem isso, durante o load apareceriam itens sem gate por um instante). */}
        {displayLoading ? (
          <div className="px-3 py-2">
            <span className="text-2xs font-medium uppercase tracking-wider text-sidebar-muted animate-pulse">
              {collapsed ? '…' : 'Carregando visão…'}
            </span>
          </div>
        ) : (
          <>
        {/* Favoritos pinados — coletados de todas as seções pelo path */}
        {!displayIsSalesOnly && favorites.length > 0 && !collapsed && (
          <SidebarSection
            title="Favoritos"
            collapsed={false}
            defaultOpen={true}
            isActive={isActive}
            navigate={irPara}
            items={
              sectionsWithBadges
                .flatMap((s) => s.items)
                .filter((item) => favorites.includes(item.path))
                .filter((item) => (!item.staffOnly || displayIsStaff) && (!item.masterOnly || displayIsMaster) && (!item.gestorComercialOuMaster || displayIsMaster || displayIsGestorComercial) && (!item.radarProspectar || displayRadar))
            }
            onToggleFavorite={toggleFavorite}
            isFavorite={isFavorite}
          />
        )}

        {sectionsWithBadges.map((section) => {
          // Sales-only filtra por ITEM (allowlist: seção Vendas + Meu dia + Clientes),
          // não mais por título de seção — senão o Meu Dia ficava inalcançável.
          const visibleItems = section.items.filter(item =>
            (!displayIsSalesOnly || itemVisivelParaSalesOnly(section.title, item.path)) &&
            (!item.staffOnly || displayIsStaff) && (!item.masterOnly || displayIsMaster) && (!item.gestorComercialOuMaster || displayIsMaster || displayIsGestorComercial) && (!item.radarProspectar || displayRadar));
          if (visibleItems.length === 0) return null;

          const isSecondary = SECONDARY_SECTIONS.includes(section.title);

          return (
            <SidebarSection
              key={section.title}
              title={section.title}
              collapsed={collapsed}
              defaultOpen={!isSecondary}
              isActive={isActive}
              navigate={irPara}
              items={visibleItems}
              onToggleFavorite={toggleFavorite}
              isFavorite={isFavorite}
            />
          );
        })}
          </>
        )}
      </nav>

      {/* Collapse trigger at bottom when collapsed */}
      {collapsed && (
        <div className="border-t border-sidebar-border p-2">
          <button
            onClick={onToggle}
            className="w-full p-1.5 rounded-md text-sidebar-muted hover:text-sidebar-foreground hover:bg-sidebar-accent transition-colors flex justify-center"
            aria-label="Expandir menu"
          >
            <ChevronRight className="w-4 h-4" />
          </button>
        </div>
      )}
    </aside>
  );
});

/* ─── Topbar ─── */
const AppTopbar = React.memo(function AppTopbar({ sidebarCollapsed, onMobileMenuToggle }: { sidebarCollapsed: boolean; onMobileMenuToggle: () => void }) {
  const navigate = useNavigate();
  const { pedirSaida, dialogoSaida } = useSaidaComFilaPendente();
  const { isImpersonating } = useImpersonation();
  const { displayIsStaff } = useDisplayAccess();
  // Poll de 30 s do override: identidade REAL (como os polls de badge do shell), porque a RLS
  // só deixa staff ler. Sem o gate, todo cliente polava a tabela para receber vazio (lab F11).
  const { isStaff } = useAuth();

  return (
    <header
      className={cn(
        'fixed right-0 z-30 border-b border-border bg-card/80 backdrop-blur-sm flex items-center justify-between transition-all duration-200',
        // viewport-fit=cover: conteúdo abaixo da barra de status e fora do notch no paisagem.
        'pl-[calc(1rem+env(safe-area-inset-left))] pr-[calc(1rem+env(safe-area-inset-right))]',
        'left-0 lg:left-sidebar',
        // Com a faixa "Ver como", É ELA que cobre a barra de status: a topbar fica com 48px logo
        // abaixo (senão a área segura entraria duas vezes — Codex P2).
        isImpersonating ? 'faixa-ver-como-top h-12' : 'top-0 h-topbar pt-[env(safe-area-inset-top)]',
        sidebarCollapsed && 'lg:left-sidebar-collapsed'
      )}
    >
      {/* Mobile menu */}
      <button
        onClick={onMobileMenuToggle}
        className="lg:hidden p-1.5 rounded-md text-muted-foreground hover:text-foreground hover:bg-muted transition-colors"
        aria-label="Menu"
      >
        <Menu className="w-5 h-5" />
      </button>

      {/* Centro: trigger do command palette (descoberta visual do Cmd+K) */}
      <div className="flex-1 flex items-center justify-center px-4">
        <CommandPaletteTrigger />
      </div>

      <div className="flex items-center gap-1">
        <Suspense fallback={null}>
          <ActiveOverrideBadge habilitado={isStaff} />
          <PersonaSwitcherChip />
        </Suspense>
        <CompanySwitcher />
        <NetworkStatusIndicator />
        <IndicadorAtualizacao />
        <DataHealthBadge />
        <ThemeToggle />
        {displayIsStaff && (
          <Suspense fallback={null}>
            <MelhoriasPopover />
          </Suspense>
        )}
        <HelpDrawer />

        <DropdownMenu>
          <DropdownMenuTrigger asChild>
            <Button variant="ghost" size="icon" className="h-8 w-8 text-muted-foreground" aria-label="Menu da conta">
              <User className="w-4 h-4" />
            </Button>
          </DropdownMenuTrigger>
          <DropdownMenuContent align="end" className="w-60">
            <DropdownMenuItem onClick={() => navigate('/profile')}>
              <User className="w-4 h-4 mr-2" /> Meu perfil
            </DropdownMenuItem>
            <NotificacoesDoMenu />
            <VersaoDoApp />
            <DropdownMenuSeparator />
            <DropdownMenuItem onClick={pedirSaida} className="text-destructive">
              <LogOut className="w-4 h-4 mr-2" /> Sair
            </DropdownMenuItem>
          </DropdownMenuContent>
        </DropdownMenu>
      </div>
      {dialogoSaida}
    </header>
  );
});

/* ─── Mobile overlay ─── */
const MobileNav = React.memo(function MobileNav({ open, onClose }: { open: boolean; onClose: () => void }) {
  const location = useLocation();
  const navigate = useNavigate();
  const { displayRole, displayCommercialRole, displayIsStaff: isStaff, displayIsMaster: isMaster, displayIsGestorComercial: isGestorComercial, displayIsSalesOnly: isSalesOnly, displayLoading } = useDisplayAccess();
  const podeRadar = podeProspectarRadar({ role: displayRole, commercialRole: displayCommercialRole });

  if (!open) return null;

  return (
    <>
      <div className="fixed inset-0 z-50 bg-black/50 lg:hidden" onClick={onClose} />
      <div className="fixed left-0 top-0 bottom-0 z-50 flex w-[calc(16rem+env(safe-area-inset-left))] pl-[env(safe-area-inset-left)] pb-[env(safe-area-inset-bottom)] flex-col overflow-hidden bg-sidebar border-r border-sidebar-border lg:hidden animate-slide-in-right">
        <div className="flex items-center justify-between h-topbar pt-[env(safe-area-inset-top)] border-b border-sidebar-border px-3">
          <div className="flex items-baseline gap-0.5">
            <span
              className="text-foreground text-base"
              style={{ fontWeight: 500, letterSpacing: '-0.045em' }}
            >
              Colacor
            </span>
            <span
              aria-hidden
              className="ml-0.5 inline-block w-1 h-1 rounded-full bg-gradient-to-br from-foreground to-status-info self-end mb-1.5"
            />
          </div>
          <button onClick={onClose} className="p-1.5 rounded-md text-sidebar-muted hover:text-sidebar-foreground">
            <X className="w-4 h-4" />
          </button>
        </div>
        <nav className="flex-1 min-h-0 overflow-y-auto py-2">
          {displayLoading ? (
            <div className="px-3 py-2">
              <span className="text-2xs font-medium uppercase tracking-wider text-sidebar-muted animate-pulse">
                Carregando visão…
              </span>
            </div>
          ) : (
          navSections.map((section) => {
            // Espelha o filtro do desktop: sales-only por ITEM (allowlist), não por seção.
            const visibleItems = section.items.filter(item =>
              (!isSalesOnly || itemVisivelParaSalesOnly(section.title, item.path)) &&
              (!item.staffOnly || isStaff) && (!item.masterOnly || isMaster) && (!item.gestorComercialOuMaster || isMaster || isGestorComercial) && (!item.radarProspectar || podeRadar));
            if (visibleItems.length === 0) return null;
            return (
              <div key={section.title} className="mb-1">
                <div className="px-3 py-1.5">
                  <span className="text-2xs font-medium uppercase tracking-wider text-sidebar-muted">
                    {section.title}
                  </span>
                </div>
                {visibleItems.map((item) => {
                  const active = itemNavAtivo(location.pathname, item.path, TODOS_PATHS_NAV);
                  const Icon = item.icon;
                  return (
                    <button
                      key={item.path}
                      onClick={() => { navigate(item.path); onClose(); }}
                      className={cn(
                        'flex min-h-11 items-center gap-2.5 w-full px-3 py-2.5 mx-2 rounded-md text-sm font-medium transition-colors',
                        active
                          ? 'bg-sidebar-accent text-sidebar-accent-foreground'
                          : 'text-sidebar-foreground hover:bg-sidebar-accent/60'
                      )}
                    >
                      <Icon className="w-4 h-4 shrink-0" />
                      <span>{item.label}</span>
                    </button>
                  );
                })}
              </div>
            );
          }))}
        </nav>
      </div>
    </>
  );
});

/* ─── Main Shell ─── */
export function AppShell({ children }: { children: React.ReactNode }) {
  useRouteTracker();
  // Registra os handlers de flush ANTES do useOfflineFlush (que pode disparar flush no mount).
  useEffect(() => registerAllOfflineHandlers(), []);
  useOfflineFlush();
  const [collapsed, setCollapsed] = useState(false);
  const [mobileOpen, setMobileOpen] = useState(false);
  const { isImpersonating } = useImpersonation();
  // Handlers estáveis: pré-condição dos React.memo de AppSidebar/AppTopbar/MobileNav.
  const toggleSidebar = React.useCallback(() => setCollapsed((c) => !c), []);
  const openMobileNav = React.useCallback(() => setMobileOpen(true), []);
  const closeMobileNav = React.useCallback(() => setMobileOpen(false), []);

  // Aplica .legacy-visual no <html> quando feature flag newVisual = false
  useFeatureFlagBodyClass('newVisual', 'legacy-visual', /* invert */ true);

  return (
    <AppShellProvider>
      <ShortcutsRegistryProvider>
        <CommandsRegistryProvider>
          {/* Faixa (1.75rem + área segura) + topbar de 48px = 1.75rem + pt-topbar (que já tem a área segura).
              `--faixa-ver-como` alimenta o token `topo-conteudo` (sticky/fixed/alturas das páginas). */}
          <div className={cn('min-h-screen bg-background density-compact', isImpersonating && 'pt-7 [--faixa-ver-como:1.75rem]')}>
            <ImpersonationBanner />
            {/* Desktop sidebar */}
            <div className="hidden lg:block">
              <AppSidebar collapsed={collapsed} onToggle={toggleSidebar} />
            </div>

            {/* Mobile nav */}
            <MobileNav open={mobileOpen} onClose={closeMobileNav} />

            {/* Topbar */}
            <AppTopbar sidebarCollapsed={collapsed} onMobileMenuToggle={openMobileNav} />

            {/* Main content */}
            <main
              className={cn(
                // Sob a lente o wrapper já tem pt-7: o mínimo desconta a faixa (senão sobra rolagem de 1.75rem — Codex).
                // `svh`, não `dvh`: no celular o `dvh` muda a cada vez que a barra do navegador
                // some/volta ao rolar — o mínimo da página inteira mudava junto (e animava, com o
                // `transition-all`), a altura do documento oscilava e a tela PISCAVA. `svh` é fixo.
                // A transição fica só na margem (é ela que anima o recolher da sidebar no desktop).
                'pt-topbar min-h-[calc(100svh-var(--faixa-ver-como,0px))] transition-[margin] duration-200',
                'lg:ml-sidebar',
                collapsed && 'lg:ml-sidebar-collapsed'
              )}
            >
              {/* viewport-fit=cover: o conteúdo respeita notch (paisagem) e indicador de início. */}
              <div className="p-4 lg:p-6 pl-[calc(1rem+env(safe-area-inset-left))] pr-[calc(1rem+env(safe-area-inset-right))] pb-[calc(1rem+env(safe-area-inset-bottom))] lg:pl-[calc(1.5rem+env(safe-area-inset-left))] lg:pr-[calc(1.5rem+env(safe-area-inset-right))] lg:pb-[calc(1.5rem+env(safe-area-inset-bottom))]">
                <ExigenciaDeVersao />
                <GlobalBreadcrumbs />
                {children}
              </div>
            </main>

            {/* Overlays globais */}
            <CommandPalette />
            <ShortcutsDialog />

            {/* Telemetria — sem render visual, monta uma vez */}
            <PageViewTracker />
            <AnalyticsIdentify />
          </div>
        </CommandsRegistryProvider>
      </ShortcutsRegistryProvider>
    </AppShellProvider>
  );
}
