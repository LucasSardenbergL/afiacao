import { useState, useEffect, useMemo, useRef, useCallback } from 'react';
import { useNavigate } from 'react-router-dom';

import { Button } from '@/components/ui/button';
import { supabase } from '@/integrations/supabase/client';
import { clientePorDocumento, comContatoMascarado } from '@/lib/contato-cliente';
import { Constants } from '@/integrations/supabase/types';
import { ilikeContainsPattern } from '@/lib/postgrest';
import { normalizarDocumento } from '@/lib/omie/cnpj-alfanumerico';
import { useAuth } from '@/contexts/AuthContext';
import { toast } from 'sonner';
import { useFarmerScoring, type AgendaItem } from '@/hooks/useFarmerScoring';
import { TranscriptionPanel } from '@/components/call/TranscriptionPanel';
import type { NvoipCallState } from '@/hooks/useNvoipCall';
import { useCallBackendOpcional } from '@/hooks/useCallBackend';
import { useWebRTCCallOpcional } from '@/hooks/useWebRTCCall';
import { Plus } from 'lucide-react';
import { PageSkeleton } from '@/components/ui/page-skeleton';
import { type Customer, type CallLog } from '@/components/farmer/calls/types';
import { TodayStatsCards } from '@/components/farmer/calls/TodayStatsCards';
import { AgendaQueueCard } from '@/components/farmer/calls/AgendaQueueCard';
import { CallListPanel } from '@/components/farmer/calls/CallListPanel';
import { NewCallDialog } from '@/components/farmer/calls/NewCallDialog';
import { useMyPositivacao } from '@/hooks/useMyPositivacao';
import { useSinalPositivacao } from '@/hooks/useSinalPositivacao';
import { estadoDeLeitura, naoConsegui } from '@/lib/leitura/estado-de-leitura';
import { AvisoLeituraFalhou } from '@/components/leitura/AvisoLeituraFalhou';
import { useMyCommercialRole } from '@/hooks/useMyCommercialRole';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { PositivacaoHero } from '@/components/farmer/PositivacaoHero';
import { ClientesAPositivarCard } from '@/components/farmer/ClientesAPositivarCard';
import { MixGapCard } from '@/components/farmer/MixGapCard';

/* ─── Main Page ─── */
const FarmerCalls = () => {
  const navigate = useNavigate();
  const { user, isStaff, loading: authLoading } = useAuth();
  // `erro` desestruturado de propósito: sem ele `agenda === []` por falha de leitura caía no
  // empty state de SUCESSO do AgendaQueueCard — "Nenhuma ligação pendente. Bom trabalho!" com
  // check verde. Elogio FABRICADO por falha de transporte, na tela que É a fila de ligações.
  const { agenda, clientScores, loading: agendaLoading, erro: erroAgenda, recalculate } =
    useFarmerScoring();
  // `error` desestruturado de propósito: sem ele o `positivacao &&` lá embaixo esconderia
  // o bloco inteiro — MixGapCard incluso — quando a RPC falhasse, e como as duas saem pelo
  // MESMO PostgREST a falha correlacionada é o caso COMUM. A correção dos três estados do
  // #1859 ficava inacessível justamente na situação que a motivou (revisão retroativa,
  // docs/historico/fase-sem-sinal.md).
  const qPositivacao = useMyPositivacao();
  const { data: positivacao } = qPositivacao;
  const estadoPositivacao = estadoDeLeitura(qPositivacao);
  // `isHunter` aqui é só DESENHO (a copy do hero muda). O SENSOR não recebe mais este booleano:
  // enquanto o papel não resolve, `commercialRole === 'hunter'` é `false` FABRICADO — e offline as
  // duas leituras pausam juntas, então isso era determinístico, não corrida. O rótulo da série
  // mora dentro do `useSinalPositivacao`, onde nenhum host pode inventá-lo (revisão retroativa do
  // #1896, `docs/historico/fase-sem-sinal.md`).
  // `estado` junto do `data`: sob falha — ou PAUSADA, offline, com `isLoading` false —
  // `commercialRole` é null e `=== 'hunter'` dá `false` FABRICADO. A tela afirmava "você é
  // farmer" e mostrava ao hunter os 7 KPIs de retenção/penetração que a spec decidiu NÃO
  // mostrar a ele (os cards que "vazam de farmer", decisão Codex registrada no PositivacaoHero).
  //
  // ⚠️ A correção é a DECLARAÇÃO, não um guard em `isHunter`. Gatear o booleano em
  // `estado === 'pronta'` seria INERTE e foi medido como tal: `data` já é `null` exatamente
  // quando a leitura não está pronta, então `null === 'hunter'` é `false` nos dois casos — a
  // sabotagem que removia o guard ficou VERDE na falsificação. Irmã numérica do aviso do §2 do
  // money-path ("antes de trocar `?? 0` por `?? null`, MEÇA se a ausência chega como null").
  // O que muda a tela é o aviso abaixo: o placar de farmer continua (é o fallback com mais
  // informação), mas deixa de se passar por um fato sobre quem está olhando.
  const { data: commercialRole, estado: estadoPapel } = useMyCommercialRole();
  const isHunter = commercialRole === 'hunter';
  // Sensor: emite `carteira.positivacao_vista` em TODO desfecho (o #1886 consertou o que a
  // tela mostra no erro; o que ela mede continuava só no ramo de sucesso).
  useSinalPositivacao();
  const { isImpersonating, effectiveUserId } = useImpersonation();

  // Real Nvoip call integration for the dialog timer
  const {
    callState: nvoipState,
    callDuration: nvoipDuration,
    makeCall: nvoipMakeCall,
    endCall: nvoipEndCall,
    isActive: nvoipIsActive,
    isConnecting: nvoipIsConnecting,
    isRinging: nvoipIsRinging,
    isEstablished: nvoipIsEstablished,
    error: nvoipError,
    backend: callBackend,
  } = useCallBackendOpcional();

  // Acesso direto ao WebRTCCallContext pra transcrição (só faz sentido em backend WebRTC)
  const webrtc = useWebRTCCallOpcional();
  const [transcriptionPanelOpen, setTranscriptionPanelOpen] = useState(true);



  const [isCallActive, setIsCallActive] = useState(false);
  const [isFollowUpActive, setIsFollowUpActive] = useState(false);
  const [callSeconds, setCallSeconds] = useState(0);
  const [followUpSeconds, setFollowUpSeconds] = useState(0);
  const callTimerRef = useRef<number | null>(null);
  const followUpTimerRef = useRef<number | null>(null);
  const callStartRef = useRef<Date | null>(null);

  const [showNewCall, setShowNewCall] = useState(false);
  const [selectedCustomer, setSelectedCustomer] = useState<Customer | null>(null);
  const [callType, setCallType] = useState<string>('follow_up');
  const [callResult, setCallResult] = useState<string>('contato_sucesso');
  const [attemptNumber, setAttemptNumber] = useState(1);
  const [notes, setNotes] = useState('');
  const [revenue, setRevenue] = useState('');
  const [margin, setMargin] = useState('');
  const [saving, setSaving] = useState(false);

  const [customerSearch, setCustomerSearch] = useState('');
  const [customers, setCustomers] = useState<Customer[]>([]);
  const [searchLoading, setSearchLoading] = useState(false);

  const [callLogs, setCallLogs] = useState<CallLog[]>([]);
  const [loadingLogs, setLoadingLogs] = useState(true);
  const [selectedCall, setSelectedCall] = useState<CallLog | null>(null);
  const [filterType, setFilterType] = useState<string>('all');

  useEffect(() => {
    if (!authLoading && !isStaff) navigate('/', { replace: true });
  }, [authLoading, isStaff, navigate]);

  useEffect(() => {
    if (isStaff) loadCallLogs();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [isStaff, effectiveUserId]);

  useEffect(() => {
    return () => {
      if (callTimerRef.current) clearInterval(callTimerRef.current);
      if (followUpTimerRef.current) clearInterval(followUpTimerRef.current);
    };
  }, []);

  // Mirror real Nvoip call duration into the form's call timer
  useEffect(() => {
    if (nvoipIsActive || nvoipIsEstablished) {
      setCallSeconds(nvoipDuration);
    }
  }, [nvoipDuration, nvoipIsActive, nvoipIsEstablished]);

  // When Nvoip call ends, stop the active flag and pre-fill result
  useEffect(() => {
    const terminal: NvoipCallState[] = ['finished', 'noanswer', 'busy', 'failed', 'error'];
    if (terminal.includes(nvoipState) && isCallActive) {
      setIsCallActive(false);
      const map: Record<string, string> = {
        finished: 'contato_sucesso',
        noanswer: 'sem_resposta',
        busy: 'ocupado',
        failed: 'sem_resposta',
        error: 'numero_invalido',
      };
      if (map[nvoipState]) setCallResult(map[nvoipState]);
      setCallSeconds(nvoipDuration);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [nvoipState]);

  const loadCallLogs = async () => {
    // Lente "Ver como": lista as ligações do ALVO (effectiveUserId), não as do master.
    if (!effectiveUserId) return;
    try {
      const { data } = await supabase
        .from('farmer_calls')
        .select('*')
        .eq('farmer_id', effectiveUserId)
        .order('created_at', { ascending: false })
        .limit(100);

      if (data) {
        const customerIds = [...new Set(data.map((c) => c.customer_user_id).filter((id): id is string => Boolean(id)))];
        const { data: profiles } = await supabase
          .from('profiles')
          .select('user_id, name')
          .in('user_id', customerIds);
        const nameMap = new Map(profiles?.map((p: { user_id: string; name: string | null }) => [p.user_id, p.name]) || []);
        setCallLogs(
          (data as CallLog[]).map(c => ({ ...c, customer_name: nameMap.get(c.customer_user_id) || 'Cliente' }))
        );
      }
    } catch (error) {
      console.error('Error loading call logs:', error);
    } finally {
      setLoadingLogs(false);
    }
  };

  // Guard de corrida: a resposta de uma busca ANTIGA (o Omie leva 1-3s) não
  // pode sobrescrever a lista da busca atual nem apagar o loading dela.
  const searchSeqRef = useRef(0);
  const searchCustomers = useCallback(async (query: string) => {
    if (query.length < 2) {
      // Invalida QUALQUER busca em voo (senão a resposta atrasada do Omie
      // passaria no guard e repovoaria a lista que o usuário acabou de limpar).
      searchSeqRef.current++;
      setCustomers([]);
      setSearchLoading(false);
      return;
    }
    const seq = ++searchSeqRef.current;
    setSearchLoading(true);
    try {
      // Local e Omie em PARALELO. Antes a cadeia era serial (Omie → mapping →
      // profiles): os perfis locais, instantâneos, ficavam presos atrás da
      // roundtrip ao ERP — agora aparecem assim que chegam e o merge com o
      // Omie completa depois.
      const namePat = ilikeContainsPattern(query);
      const localPromise = namePat
        ? supabase
            .from('profiles')
            .select('user_id, name')
            .ilike('name', namePat)
            .limit(10)
        : null;
      const omiePromise = supabase.functions.invoke('omie-vendas-sync', {
        body: { action: 'listar_clientes', search: query },
      });

      const { data: localProfiles } = localPromise ? await localPromise : { data: null };
      // Telefone/e-mail pela view MASCARADA (onda D).
      const local: Customer[] = (await comContatoMascarado(localProfiles || [])).map(p => ({
        user_id: p.user_id,
        name: p.name,
        email: p.email,
        phone: p.phone,
      }));
      if (seq === searchSeqRef.current && local.length > 0) setCustomers(local);

      const { data: omieData } = await omiePromise;
      const omieClientes = (omieData?.clientes || []) as Array<{
        codigo_cliente: number;
        razao_social?: string;
        nome_fantasia?: string;
        email?: string | null;
        telefone?: string | null;
        cnpj_cpf?: string | null;
      }>;

      // Resolve local user_id mappings in batch
      let mappingByCode: Record<number, string> = {};
      if (omieClientes.length > 0) {
        const codigos = omieClientes.map(c => c.codigo_cliente);
        // Fatia 3 (épico-drop): resolve o código OBEN -> user_id pela proof fresca account-correta
        // (account='oben'), não pelo espelho poluído. UNIQUE(código,account) → sem colisão cross-conta.
        // Miss (sem vínculo fresco) → sem mapa → resolve on save via documento.
        const { data: mappings } = await supabase
          .from('omie_customer_account_map_fresco')
          .select('user_id, omie_codigo_cliente')
          .eq('account', 'oben')
          .in('omie_codigo_cliente', codigos);
        mappingByCode = Object.fromEntries((mappings || []).map(m => [m.omie_codigo_cliente, m.user_id]));
      }

      const omieMapped: Customer[] = omieClientes.map(c => ({
        user_id: mappingByCode[c.codigo_cliente] || '', // resolved on save if empty
        name: c.nome_fantasia || c.razao_social || 'Cliente',
        email: c.email || null,
        phone: c.telefone || null,
        omie_codigo_cliente: c.codigo_cliente,
        document: c.cnpj_cpf || null,
      }));

      // Merge dedupe: prefer Omie entries (richer), avoid duplicate user_ids
      const seenUserIds = new Set(omieMapped.filter(c => c.user_id).map(c => c.user_id));
      const merged = [
        ...omieMapped,
        ...local.filter(p => !seenUserIds.has(p.user_id)),
      ];

      if (seq === searchSeqRef.current) setCustomers(merged);
    } catch (error) {
      console.error('Customer search failed', error);
    } finally {
      if (seq === searchSeqRef.current) setSearchLoading(false);
    }
  }, []);

  useEffect(() => {
    const debounce = setTimeout(() => searchCustomers(customerSearch), 300);
    return () => clearTimeout(debounce);
  }, [customerSearch, searchCustomers]);

  const startCallTimer = async () => {
    // If we have a customer with phone, trigger real Nvoip call
    // Telefonia indisponível (módulo congelado): o telefone existe, mas a discagem não.
    const phone = callBackend === 'webrtc' ? selectedCustomer?.phone : undefined;
    if (phone) {
      callStartRef.current = new Date();
      setIsCallActive(true);
      setCallSeconds(0);
      // C9 (PR 4.3): makeCall recusado (lente, ramal fora, microfone negado...) → nenhuma ligação começou.
      // Antes o formulário ficava "em ligação" e o efeito de fim nunca disparava (o estado nem saiu de idle).
      const saiu = await nvoipMakeCall(phone);
      if (!saiu) {
        setIsCallActive(false);
        callStartRef.current = null;
      }
      return;
    }
    // Fallback: manual stopwatch only
    setIsCallActive(true);
    callStartRef.current = new Date();
    callTimerRef.current = window.setInterval(() => setCallSeconds(s => s + 1), 1000);
  };
  const stopCallTimer = async () => {
    setIsCallActive(false);
    if (callTimerRef.current) { clearInterval(callTimerRef.current); callTimerRef.current = null; }
    // Hang up real Nvoip call if active
    if (nvoipIsActive) {
      await nvoipEndCall();
    }
  };
  const startFollowUpTimer = () => {
    setIsFollowUpActive(true);
    followUpTimerRef.current = window.setInterval(() => setFollowUpSeconds(s => s + 1), 1000);
  };
  const stopFollowUpTimer = () => {
    setIsFollowUpActive(false);
    if (followUpTimerRef.current) { clearInterval(followUpTimerRef.current); followUpTimerRef.current = null; }
  };

  const resetForm = () => {
    setSelectedCustomer(null); setCallType('follow_up'); setCallResult('contato_sucesso');
    setAttemptNumber(1); setNotes(''); setRevenue(''); setMargin('');
    setCallSeconds(0); setFollowUpSeconds(0); setIsCallActive(false); setIsFollowUpActive(false);
    setCustomerSearch(''); setCustomers([]); callStartRef.current = null;
    if (callTimerRef.current) clearInterval(callTimerRef.current);
    if (followUpTimerRef.current) clearInterval(followUpTimerRef.current);
  };

  const handleSaveCall = async () => {
    if (!selectedCustomer || !user) return;
    setSaving(true);
    try {
      stopCallTimer(); stopFollowUpTimer();

      // Resolve local user_id when the customer came from Omie without a mapping yet
      let customerUserId = selectedCustomer.user_id;
      if (!customerUserId && selectedCustomer.document) {
        const docClean = normalizarDocumento(selectedCustomer.document);
        // Onda D fatia 3: o vínculo por documento sai pela RPC de identidade (erro LANÇA).
        customerUserId = (await clientePorDocumento([docClean, selectedCustomer.document])) ?? customerUserId;
      }
      if (!customerUserId && selectedCustomer.omie_codigo_cliente) {
        // Fatia 3 (épico-drop): o código veio da busca OBEN — resolve pela proof fresca account-correta
        // (account='oben'). UNIQUE(código,account) → sem colisão. Miss → null → cai no aviso abaixo.
        const { data: mapping } = await supabase
          .from('omie_customer_account_map_fresco')
          .select('user_id')
          .eq('omie_codigo_cliente', selectedCustomer.omie_codigo_cliente)
          .eq('account', 'oben')
          .maybeSingle();
        if (mapping?.user_id) customerUserId = mapping.user_id;
      }
      if (!customerUserId) {
        toast.error('Cliente sem cadastro local', {
          description: 'Esse cliente Omie ainda não tem perfil no app. Crie um pedido primeiro para vinculá-lo.',
        });
        setSaving(false);
        return;
      }

      // `call_type`/`call_result` são enums no banco; o diálogo os guarda como texto. Confere o
      // vocabulário aqui, na fronteira do insert (antes um cast mandava o que viesse).
      const tipoLigacao = Constants.public.Enums.farmer_call_type.find((t) => t === callType);
      const resultadoLigacao = Constants.public.Enums.farmer_call_result.find((r) => r === callResult);
      if (!tipoLigacao || !resultadoLigacao) {
        throw new Error(`Tipo/resultado de ligação fora do vocabulário (${callType}/${callResult})`);
      }

      const { error } = await supabase.from('farmer_calls').insert({
        farmer_id: user.id, customer_user_id: customerUserId,
        call_type: tipoLigacao,
        call_result: resultadoLigacao,
        started_at: callStartRef.current?.toISOString() || new Date().toISOString(),
        ended_at: new Date().toISOString(),
        duration_seconds: callSeconds, follow_up_duration_seconds: followUpSeconds,
        attempt_number: attemptNumber, notes: notes || null,
        revenue_generated: parseFloat(revenue) || 0, margin_generated: parseFloat(margin) || 0,
      });
      if (error) throw error;

      const rev = parseFloat(revenue) || 0;
      const noContactResults = ['sem_resposta', 'ocupado', 'caixa_postal', 'numero_invalido'];

      if (noContactResults.includes(callResult)) {
        toast.success('Registrado — tente novamente', {
          description: `Tentativa ${attemptNumber} anotada. Reagende para manter o contato ativo.`,
        });
      } else if (rev > 0) {
        toast.success(`🎯 Boa! ${rev.toLocaleString('pt-BR', { style: 'currency', currency: 'BRL' })} gerados`, {
          description: 'Receita registrada com sucesso.',
        });
      } else {
        toast.success('Ligação registrada com sucesso');
      }

      resetForm(); setShowNewCall(false); loadCallLogs();
    } catch (error) {
      toast.error('Erro ao salvar ligação');
    } finally { setSaving(false); }
  };

  // Prefill the call form from an agenda item after a Dialer call ends
  const handleAgendaCallEnd = (
    item: AgendaItem,
    phone: string,
    data: { duration: number; state: string; audioLink: string | null },
  ) => {
    // Map Nvoip state to call_result
    const resultMap: Record<string, string> = {
      finished: 'contato_sucesso',
      noanswer: 'sem_resposta',
      busy: 'ocupado',
      failed: 'sem_resposta',
    };
    // Pre-fill the call form with Nvoip data
    const agendaCallType = item.agendaType === 'risco' ? 'reativacao' : item.agendaType === 'expansao' ? 'cross_sell' : 'follow_up';
    resetForm();
    setSelectedCustomer({ user_id: item.customer_user_id, name: item.customer_name, email: null, phone });
    setCallType(agendaCallType);
    setCallResult(resultMap[data.state] || 'contato_sucesso');
    setCallSeconds(data.duration);
    callStartRef.current = new Date(Date.now() - data.duration * 1000);
    setShowNewCall(true);
  };

  // Open the call form for an agenda item ("Registrar" button)
  const handleAgendaRegister = (item: AgendaItem, phone: string | null | undefined) => {
    const agendaCallType = item.agendaType === 'risco' ? 'reativacao' : item.agendaType === 'expansao' ? 'cross_sell' : 'follow_up';
    resetForm();
    setSelectedCustomer({ user_id: item.customer_user_id, name: item.customer_name, email: null, phone: phone || null });
    setCallType(agendaCallType);
    setShowNewCall(true);
  };

  // Stats
  const todayCalls = callLogs.filter(c => {
    const d = new Date(c.created_at);
    const now = new Date();
    return d.toDateString() === now.toDateString();
  });
  const todayRevenue = todayCalls.reduce((s, c) => s + Number(c.revenue_generated), 0);
  const avgDuration = todayCalls.length > 0 ? Math.round(todayCalls.reduce((s, c) => s + c.duration_seconds, 0) / todayCalls.length) : 0;

  // Memoizado: durante chamada ativa a página re-renderiza a 1Hz (cronômetro/nvoip).
  // Referência estável aqui + React.memo no CallListPanel blindam a lista de 100+
  // ligações desse tick — sem isto ela re-renderizava inteira a cada segundo.
  const filteredLogs = useMemo(
    () => (filterType === 'all' ? callLogs : callLogs.filter(c => c.call_type === filterType)),
    [callLogs, filterType],
  );

  if (authLoading) {
    // PageSkeleton (não Loader2 full-page): o Suspense da rota já mostrou um
    // skeleton — regredir pra spinner vazio fazia o layout sumir e voltar.
    return <PageSkeleton variant="cockpit" />;
  }

  return (
    <>
    <div className="space-y-4">
        {/* Header */}
        <div className="flex items-center justify-between">
          <div>
            <h1 className="text-xl font-semibold">Ligações</h1>
            <p className="text-sm text-muted-foreground">Registre e analise suas ligações</p>
          </div>
          <Button
            className="gap-1.5"
            onClick={() => { resetForm(); setShowNewCall(true); }}
            disabled={isImpersonating}
            title={isImpersonating ? 'Indisponível em modo Ver como' : undefined}
          >
            <Plus className="w-4 h-4" /> Nova ligação
          </Button>
        </div>

        {/* ─── Positivação da carteira (hero principal) ─── */}
        <div className="space-y-3">
          {naoConsegui(estadoPositivacao) && (
            /* `testId` próprio: esta página tem DUAS leituras que podem falhar (positivação e
               mixgap), e um id compartilhado deixaria o guard de uma passar verde pelo aviso
               da outra — o falso verde por âncora frouxa é a classe do #1896. */
            <AvisoLeituraFalhou
              oque="a positivação da sua carteira"
              estado={estadoPositivacao}
              testId="aviso-positivacao"
            />
          )}
          {naoConsegui(estadoPapel) && (
            /* `testId` próprio: esta página já tem avisos de positivação e de agenda, e âncora
               compartilhada deixa o guard de um passar verde pelo aviso do outro (#1896). */
            <AvisoLeituraFalhou
              oque="o seu papel comercial — o placar abaixo é o de farmer, mesmo que o seu não seja"
              estado={estadoPapel}
              testId="aviso-papel"
            />
          )}
          {positivacao && (
            <>
              <PositivacaoHero kpis={positivacao} isHunter={isHunter} />
              <ClientesAPositivarCard clientes={positivacao.aPositivar} total={positivacao.aPositivarTotal} />
            </>
          )}
          {/* FORA do `&&`: o card já distingue erro, zero e sem-acesso sozinho (#1859), e
              pendurá-lo na query irmã fazia ele nem montar quando ela falhava. */}
          <MixGapCard />
        </div>

        {/* Atividade de hoje (secundário) */}
        <div className="space-y-1.5">
          <h2 className="text-2xs font-medium uppercase tracking-wide text-muted-foreground">Atividade de hoje</h2>
          <TodayStatsCards count={todayCalls.length} revenue={todayRevenue} avgDuration={avgDuration} />
        </div>

        {/* ─── Agenda Queue ─── */}
        <AgendaQueueCard
          agenda={agenda}
          clientScores={clientScores}
          agendaLoading={agendaLoading}
          erro={erroAgenda}
          onRetry={recalculate}
          onCallEnd={handleAgendaCallEnd}
          onRegister={handleAgendaRegister}
        />

        {/* Call list + detail (Gong split) */}
        <CallListPanel
          filterType={filterType}
          setFilterType={setFilterType}
          filteredLogs={filteredLogs}
          loadingLogs={loadingLogs}
          selectedCall={selectedCall}
          setSelectedCall={setSelectedCall}
        />
      </div>

      {/* New Call Dialog */}
      <NewCallDialog
        open={showNewCall}
        onOpenChange={setShowNewCall}
        selectedCustomer={selectedCustomer}
        setSelectedCustomer={setSelectedCustomer}
        customerSearch={customerSearch}
        setCustomerSearch={setCustomerSearch}
        customers={customers}
        setCustomers={setCustomers}
        searchLoading={searchLoading}
        callType={callType}
        setCallType={setCallType}
        callResult={callResult}
        setCallResult={setCallResult}
        attemptNumber={attemptNumber}
        setAttemptNumber={setAttemptNumber}
        notes={notes}
        setNotes={setNotes}
        revenue={revenue}
        setRevenue={setRevenue}
        margin={margin}
        setMargin={setMargin}
        callSeconds={callSeconds}
        followUpSeconds={followUpSeconds}
        isCallActive={isCallActive}
        isFollowUpActive={isFollowUpActive}
        nvoipIsConnecting={nvoipIsConnecting}
        nvoipIsRinging={nvoipIsRinging}
        nvoipIsEstablished={nvoipIsEstablished}
        nvoipIsActive={nvoipIsActive}
        nvoipError={nvoipError}
        callBackend={callBackend}
        saving={saving}
        onStartCall={startCallTimer}
        onStopCall={stopCallTimer}
        onStartFollowUp={startFollowUpTimer}
        onStopFollowUp={stopFollowUpTimer}
        onSave={handleSaveCall}
      />

      {/* Painel lateral de transcrição ao vivo — só renderiza em chamadas WebRTC ativas */}
      {callBackend === 'webrtc' && webrtc?.callState === 'established' && (
        <TranscriptionPanel
          status={webrtc.transcriptionStatus}
          turns={webrtc.transcriptionTurns}
          error={webrtc.transcriptionError}
          open={transcriptionPanelOpen}
          onClose={() => setTranscriptionPanelOpen(false)}
          spinStatus={webrtc.spinAnalysisStatus}
          spinAnalysis={webrtc.spinAnalysis}
          spinError={webrtc.spinAnalysisError}
        />
      )}

      {/* Botão pra reabrir o painel se vendedor fechou acidentalmente */}
      {callBackend === 'webrtc' && webrtc?.callState === 'established' && !transcriptionPanelOpen && (
        <Button
          size="sm"
          variant="outline"
          className="fixed right-[calc(1rem+env(safe-area-inset-right))] top-[calc(theme(spacing.topo-conteudo)+2rem)] z-30 gap-1.5"
          onClick={() => setTranscriptionPanelOpen(true)}
        >
          Mostrar transcrição
        </Button>
      )}
    </>
  );
};

export default FarmerCalls;
