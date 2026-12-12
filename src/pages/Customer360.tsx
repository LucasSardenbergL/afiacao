import { useMemo, useState } from 'react';
import { useLocation, useNavigate, useParams } from 'react-router-dom';
import { AlertCircle, Mic } from 'lucide-react';
import { useAuth } from '@/contexts/AuthContext';
import { useDisplayAccess } from '@/hooks/useDisplayAccess';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { EmptyState } from '@/components/EmptyState';
import { TooltipProvider } from '@/components/ui/tooltip';
import { Button } from '@/components/ui/button';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { estadoDeLeitura, estadoDeRegistro, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { ehCnpjDocumento } from '@/lib/omie/documento-cliente';
import { useCustomerContacts } from '@/hooks/useCustomerContacts';
import { useSalespeople } from '@/hooks/useCoverage';
import { useFeatureFlag } from '@/hooks/useFeatureFlag';
import { useReguaPreco360 } from '@/hooks/useReguaPreco360';
import {
  useCustomerCore,
  useCustomerAddress,
  useCustomerMetrics,
  useCustomerScore,
  useCustomerPreferredItems,
  useCustomerOrders,
  useCustomerFaturamento12m,
  useCustomerInteractions,
} from '@/components/customer360/hooks';
import { EMPRESAS_TAREFA, useEmpresaDaTarefa } from '@/components/customer360/empresa-da-tarefa';
import { CustomerHero } from '@/components/customer360/CustomerHero';
import { CustomerKpiStrip } from '@/components/customer360/CustomerKpiStrip';
import { leituraDaQuery } from '@/components/customer360/kpi-rotulos';
import { IdentityColumn } from '@/components/customer360/IdentityColumn';
import { AcoesDaFicha } from '@/components/customer360/AcoesDaFicha';
import { ConsentimentoWhatsappCard } from '@/components/customer360/ConsentimentoWhatsappCard';
import { CriarTarefaDialog } from '@/components/tarefas/CriarTarefaDialog';
import { useTarefasAbertasDoCliente } from '@/hooks/useTarefas';
import { useCreditoDoCliente } from '@/hooks/useAlertaCreditoCliente';
import { ActivityColumn } from '@/components/customer360/ActivityColumn';
import { VozTarefaDialog } from '@/components/tarefas/VozTarefaDialog';
import { SeloSituacaoReceita } from '@/components/receita/SeloSituacaoReceita';
import { destinoDoVoltar } from '@/lib/nav/clientes';

export default function Customer360() {
  const { customerId } = useParams<{ customerId: string }>();
  const navigate = useNavigate();
  const location = useLocation();
  // Voltar devolve a ORIGEM: a fila da lista (busca/saúde/ordem + rolagem) ou a tela que abriu a 360
  // (Meu dia, agenda, telefonia, carteira, positivação — onda C). Sem origem, a lista crua.
  const volta = destinoDoVoltar(location.state);
  const voltarParaLista = () => navigate(volta.url, { state: volta.state });
  // Escrita/identidade: `useAuth()` REAL. Leitura e o que se MOSTRA: a persona da lente (onda C, item 5).
  const { user, isMaster, isGestorComercial } = useAuth();
  const { displayIsStaff, displayIsMaster, displayIsGestorComercial } = useDisplayAccess();
  const [abrirVozTarefa, setAbrirVozTarefa] = useState(false);
  const [abrirCriarTarefa, setAbrirCriarTarefa] = useState(false);
  // Onda 3: próxima ação (tarefas abertas visíveis) e crédito (vencido 60+ nas 3 empresas + aliases).
  // A RLS dos aliases só abre para gestor/master — os demais leem sem eles e a ficha avisa.
  const tarefasAbertas = useTarefasAbertasDoCliente(customerId);
  const credito = useCreditoDoCliente(customerId, { lerAliases: displayIsMaster || displayIsGestorComercial });

  const { data: customer, status: statusCore, fetchStatus: fetchCore, refetch: refetchCore } =
    useCustomerCore(customerId);
  const address = useCustomerAddress(customerId);
  const metrics = useCustomerMetrics(customerId);
  // O score é do CLIENTE (UNIQUE customer_user_id, onda B): o mesmo na lente e fora dela.
  const score = useCustomerScore(customerId);
  const preferred = useCustomerPreferredItems(customerId);
  const orders = useCustomerOrders(customerId);
  const faturamento12m = useCustomerFaturamento12m(customerId);
  const interactions = useCustomerInteractions(customerId);

  // Régua de Preço (readonly) nos itens preferidos — só Oben, só staff, atrás de flag (off).
  const [regua360Flag] = useFeatureFlag('regua_preco_360');
  const omieCodigosRegua = useMemo(
    () => (preferred.data ?? []).filter((it) => it.account === 'oben').map((it) => it.omie_codigo_produto),
    [preferred.data],
  );
  const { reguaByOmie } = useReguaPreco360(customerId, omieCodigosRegua, regua360Flag && displayIsStaff);

  // Contatos extras (PR-CONTACTS): múltiplos contatos por cliente (dono, gerente,
  // comprador, etc). Edição completa fica em /admin/customers detail tab — aqui
  // mostro só leitura compacta pra contexto operacional.
  const contacts = useCustomerContacts(customerId ?? null);
  const { data: salespeople = [] } = useSalespeople();
  // #9 (P0-B-bis PR-4): NÃO derivamos a empresa da tarefa do espelho omie_clientes — empresa_omie lá é
  // 100% 'colacor' (rótulo fabricado, nenhum writer o seta). Onda B: a prova é o mapa FRESCO
  // (`omie_customer_account_map_fresco`). Uma conta → ela; várias, nenhuma ou leitura falha → o
  // diálogo PERGUNTA (nunca grava chute).
  const empresaTarefa = useEmpresaDaTarefa(customerId);
  const empresaProvada = empresaTarefa.data?.tipo === 'unica' ? empresaTarefa.data.empresa : null;
  const opcoesEmpresa = empresaTarefa.data && empresaTarefa.data.tipo !== 'unica'
    ? empresaTarefa.data.opcoes
    : EMPRESAS_TAREFA;
  const motivoEmpresa = empresaTarefa.data?.tipo === 'ambigua'
    ? 'O cliente tem cadastro em mais de uma empresa.'
    : empresaTarefa.isError
      ? 'Não consegui ler as contas Omie do cliente.'
      : empresaTarefa.data?.tipo === 'sem_dado'
        ? 'Sem conta Omie comprovada para este cliente.'
        : undefined;

  // Faturamento 12m: query PRÓPRIA no universo de venda (ver useCustomerFaturamento12m). A lista
  // `orders` é só o feed "Pedidos recentes" — todo status, de propósito — e não é fonte de número.
  // As duas fontes da faixa passam pela MESMA ponte de estado: sem valor → o motivo; valor em mãos
  // cujo refetch falhou → o valor FICA, declarando a idade (nunca como recém-lido).
  const leitura12m = leituraDaQuery(faturamento12m);
  const leituraMetricas = leituraDaQuery(metrics);

  // `.maybeSingle()`: "não existe" é `null` em SUCESSO; erro e offline deixam `undefined`. Sem `error`
  // de propósito — aqui o PGRST116 seria MAIS de uma linha (zero é `null`), e "inexistente" mentiria.
  const estadoCore = estadoDeRegistro({ status: statusCore, fetchStatus: fetchCore }, customer != null);

  if (estadoCore === 'carregando') {
    return <PageSkeleton variant="detail" />;
  }

  // Sem o cliente em mãos, "não consegui ler" NÃO é "não existe": o `if (!core.data)` de antes fundia
  // os dois — e sem rede (`pending`+`paused`, `isLoading` FALSE) nem passava pelo esqueleto. Com o
  // cliente no cache, o refetch que falha não derruba a página.
  if (naoConsegui(estadoCore) && !customer) {
    return (
      <div className="mx-auto max-w-xl space-y-3 py-8">
        <AvisoLeituraFalhou
          oque="os dados deste cliente"
          estado={estadoCore}
          variante="bloco"
          testId="aviso-c360-cliente"
        />
        {estadoCore === 'sem-rede' && (
          <p className="text-2xs text-muted-foreground">A página abre sozinha quando a conexão voltar.</p>
        )}
        <div className="flex flex-wrap gap-2">
          {/* sem rede, tentar de novo só pausaria de novo — o react-query retoma sozinho com a rede */}
          {estadoCore === 'erro' && (
            <Button size="sm" variant="outline" onClick={() => refetchCore()}>
              Tentar de novo
            </Button>
          )}
          <Button size="sm" variant="ghost" onClick={voltarParaLista}>
            Voltar para {volta.rotulo}
          </Button>
        </div>
      </div>
    );
  }

  // Daqui em diante a leitura RESPONDEU (ou nem foi feita: sem id na URL) — `null` é "não existe".
  if (!customer) {
    return (
      <EmptyState
        icon={AlertCircle}
        title="Cliente não encontrado"
        description="Pode ter sido removido ou o link está errado. Volte pra lista e tente de novo."
        tone="operational"
        actionLabel={`Voltar para ${volta.rotulo}`}
        onAction={voltarParaLista}
      />
    );
  }

  const s = score.data;
  // Score que não foi lido (falha/sem rede, sem valor em mãos) FALA — `null` legítimo é "sem score".
  const estadoScore = estadoDeLeitura(score);
  const scoreSemLeitura = !s && naoConsegui(estadoScore) ? estadoScore : null;
  // PJ/PF é identidade: o servidor devolve `ehPj` mesmo com o documento mascarado fora da carteira.
  const isPj = customer.ehPj ?? ehCnpjDocumento(customer.document);
  // Criar tarefa é ESCRITA: decide o usuário real. A lente mostra o botão só se a persona também o veria.
  const podeCriarTarefaPorVoz = (isMaster || isGestorComercial) && (displayIsMaster || displayIsGestorComercial);

  return (
    <TooltipProvider delayDuration={150}>
      <div className="pb-12 space-y-6">
        <div className="relative">
          <CustomerHero
            customer={customer}
            score={s}
            scoreSemLeitura={scoreSemLeitura}
            isPj={isPj}
            onBack={voltarParaLista}
            rotuloVoltar={volta.rotulo}
          />
          {podeCriarTarefaPorVoz && (
            <div className="absolute top-3 right-3">
              <Button
                size="sm"
                variant="outline"
                onClick={() => setAbrirVozTarefa(true)}
                disabled={salespeople.length === 0}
                className="gap-1.5"
              >
                <Mic className="w-3.5 h-3.5" aria-hidden />
                Criar tarefa por voz
              </Button>
            </div>
          )}
        </div>

        {/* Situação na Receita (RFB) — só alerta; ausente/ativa não mostram nada */}
        <SeloSituacaoReceita customerUserId={customerId} superficie="ficha" />

        <CustomerKpiStrip faturamento12m={leitura12m} metricas={leituraMetricas} score={s} />

        {/* Onda 3: desfecho do contato, próxima ação e crédito — o que a vendedora faz a partir daqui */}
        {customerId && displayIsStaff && (
          <AcoesDaFicha
            customerId={customerId}
            tarefas={tarefasAbertas}
            credito={credito}
            onCriarTarefa={user ? () => setAbrirCriarTarefa(true) : undefined}
          />
        )}

        {/* Consentimento WhatsApp (fonte única): sem ele, nada sai pelo canal — registro/revogação no balcão */}
        {/* Consentimento é contato (telefone + evidência): mesma regra da coluna de identidade. Fora da
            carteira a RLS devolve zero linhas — o card afirmaria "nada vigente" e deixaria trocar o
            destino às cegas; então não monta. */}
        {customerId && displayIsStaff && customer.contatoVisivel !== false && (
          <ConsentimentoWhatsappCard key={customerId} customerId={customerId} telefoneCadastro={customer.phone ?? null} />
        )}

        {/* ─── Grid principal ─── */}
        <div className="grid grid-cols-1 lg:grid-cols-3 gap-4">
          <IdentityColumn
            customer={customer}
            isPj={isPj}
            customerId={customerId}
            contacts={contacts}
            address={address}
            score={s}
            scoreSemLeitura={scoreSemLeitura}
          />

          <ActivityColumn
            preferred={preferred}
            interactions={interactions}
            orders={orders}
            customer={customer}
            reguaByOmie={reguaByOmie}
          />
        </div>
      </div>

      {user && customerId && (
        <CriarTarefaDialog
          open={abrirCriarTarefa}
          onOpenChange={setAbrirCriarTarefa}
          cliente={{ customer_user_id: customerId, nome: customer.name ?? 'Cliente' }}
          assignedTo={user.id}
          // §#9 acima: empresa comprovada, ou o diálogo pergunta.
          empresa={empresaProvada}
          empresaOpcoes={opcoesEmpresa}
          empresaMotivo={motivoEmpresa}
        />
      )}

      {/* Dialog de criar tarefa por voz com cliente fixo */}
      {podeCriarTarefaPorVoz && customerId && (
        <VozTarefaDialog
          open={abrirVozTarefa}
          onOpenChange={setAbrirVozTarefa}
          vendedoras={salespeople.map((s) => ({ user_id: s.user_id, nome: s.name }))}
          // §#9 acima: empresa comprovada, ou o diálogo de voz pergunta (igual ao de tarefa).
          empresa={empresaProvada}
          empresaOpcoes={opcoesEmpresa}
          empresaMotivo={motivoEmpresa}
          clienteFixo={{
            customer_user_id: customerId,
            nome: customer.name ?? 'Cliente',
            empresa_omie: empresaProvada,
          }}
        />
      )}
    </TooltipProvider>
  );
}
