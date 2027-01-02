import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import { comContatoMascarado } from '@/lib/contato-cliente';
import { fetchAllPagesComMensagem } from '@/lib/postgrest';
import { resolvePrepForWorkday } from '@/lib/whatsapp/route-schedule';
import type { RouteScheduleRow, RouteOverrideRow } from '@/lib/whatsapp/route-schedule';
import { buildContactList } from '@/lib/whatsapp/contact-list';
import type { ScoredCandidate } from '@/lib/whatsapp/contact-list';
import {
  configDaLista, filtrarCandidatosPorCidade, logsDeContatoPorCliente, montarCandidatosRota,
  type ContactLogRow, type MetricRow, type RouteConfigRow, type VisitScoreRow,
} from '@/lib/whatsapp/fila-rota';
import { spBusinessDate } from '@/lib/time/sp-day';
import { derivarSinaisContato, type ContatoLog, type SinaisContato } from '@/lib/route/route-outcome';
import { classificarFilaVazia, type MotivoFilaVazia } from '@/lib/route/telemetria-fila';
import { logger } from '@/lib/logger';
import { useImpersonation } from '@/contexts/ImpersonationContext';
import { mensagemDeErro } from '@/lib/erro-mensagem';

interface ProfileRow {
  user_id: string;
  name: string | null;
  razao_social: string | null;
  phone: string | null;
}

export interface RouteContactItem extends ScoredCandidate {
  name: string;
  phone: string | null;
  farmerName: string | null;
  // sinais de contato p/ badges (derivados de route_contact_log)
  ultimoContatoRealHaDias: number | null;
  semRespostaRecenteN: number;
  cadenciaBloqueadaPor: 'real' | 'sem_resposta_esgotada' | null;
  jaConvertidoNaRota: boolean;
}
interface DailyStats { ligados: number; atenderam: number; fecharam: number; }
export interface RouteContactListData {
  callQueue: RouteContactItem[];
  whatsappQueue: RouteContactItem[];
  resolvidosQueue: RouteContactItem[];   // convertidos na rota (saíram da callQueue por fechou_hoje)
  excluidos: ScoredCandidate[];
  routeDate: string | null;
  dailyOnly: boolean;
  /** Amanhã ninguém entrega, nem nas cidades diárias: dia cancelado no calendário ou fim de semana. */
  semEntregaAmanha: boolean;
  cidades: string[];
  dailyStats: DailyStats;
  cadenciaIndisponivel: boolean;          // true se a leitura do log falhou (fail-open)
  // POR QUE a fila saiu vazia — declarado no ponto que sabe, nunca inferido pela
  // UI: capacidade 0 e "nenhum candidato" produzem o mesmo `excluidos: []`, e
  // confundir os dois é fabricar diagnóstico. null = fila não está vazia.
  motivoFilaVazia: MotivoFilaVazia | null;
}

const PAGE = 1000;
const IN_CHUNK = 200;
/** Blocos de ids lidos ao mesmo tempo, por tabela: um por vez levava ~30 s com a base inteira; todos juntos pesa no banco. */
const BLOCOS_EM_PARALELO = 4;

/** Lê `ids` em blocos de IN_CHUNK, com concorrência limitada. Devolve na ordem dos blocos; qualquer falha derruba a leitura. */
async function lerEmBlocos<T>(ids: string[], ler: (bloco: string[]) => Promise<T[]>): Promise<T[]> {
  const blocos: string[][] = [];
  for (let i = 0; i < ids.length; i += IN_CHUNK) blocos.push(ids.slice(i, i + IN_CHUNK));
  const partes: T[][] = new Array<T[]>(blocos.length);
  let proximo = 0;
  let falhou = false;
  const trabalhar = async () => {
    while (!falhou && proximo < blocos.length) {
      const i = proximo++;
      try {
        partes[i] = await ler(blocos[i]);
      } catch (e) {
        falhou = true; // os outros param no bloco em que estão
        throw e;
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(BLOCOS_EM_PARALELO, blocos.length) }, trabalhar));
  return partes.flat();
}

// route_* estão no types.ts. `status` é texto livre e nullable em route_contact_log (sem CHECK na
// prod): só os 4 desfechos que a cadência lê entram (`logsDeContatoPorCliente`); NULL e status legados
// ('enviado') ficam fora — o derivarSinaisContato já não reagia a eles.
const LOG_SEL = 'customer_user_id, status, created_at, data_rota';

/**
 * Pagina uma query de route_contact_log pelo canônico (re-monta o builder por página). Página com
 * error ou `data: null` sem error LANÇA — tratá-la como fim encerrava o log parcial SEM ligar o
 * fail-open do chamador (que só dispara no throw) e a cadência saía de histórico incompleto — e a
 * página perdida é medida pela fonte.
 */
async function paginarLog(
  build: (de: number, ate: number) => PromiseLike<{ data: ContactLogRow[] | null; error: unknown }>,
  fonte: string,
  sink: ContactLogRow[],
): Promise<void> {
  sink.push(...(await fetchAllPagesComMensagem(build, fonte, 'route_contact_log')));
}

/**
 * Lê route_contact_log dos clientes da fila (canal 'ligacao') em 2 queries PAGINADAS — evita `.or()`
 * com template (regra anti-injeção do lint) E o cap de 1000 do PostgREST: (A) opt_out FULL-history
 * (sticky) + (B) cadência na janela 90d. Filtra canal='ligacao' (exclui WhatsApp/status legado do
 * PR2b). NÃO é "todos os logs" — só os clientes da fila. Lança em erro de DB (chamador faz fail-open).
 */
async function fetchContactLog(ids: string[]): Promise<Map<string, ContatoLog[]>> {
  const cutoff90 = new Date(Date.now() - 90 * 86_400_000).toISOString();
  const rows = await lerEmBlocos(ids, async (chunk) => {
    const doBloco: ContactLogRow[] = [];
    // Os 2 ramos (opt_out full-history + cadência 90d) são independentes →
    // PARALELOS por chunk (eram seriais). O sink compartilhado é seguro
    // (single-thread) e o derivarSinaisContato não depende da ordem global
    // (já era intercalada por ramo na versão serial); o dedupe abaixo cobre.
    await Promise.all([
      // `created_at` não é único → desempate por `id` (PK): sem ordem total o offset pula/duplica.
      paginarLog((de, ate) => supabase.from('route_contact_log').select(LOG_SEL).eq('canal', 'ligacao')
        .in('customer_user_id', chunk).eq('status', 'opt_out')
        .order('created_at', { ascending: true }).order('id', { ascending: true })
        .range(de, ate), 'route_contact_log/fila-opt-out', doBloco),
      paginarLog((de, ate) => supabase.from('route_contact_log').select(LOG_SEL).eq('canal', 'ligacao')
        .in('customer_user_id', chunk).gte('created_at', cutoff90)
        .order('created_at', { ascending: true }).order('id', { ascending: true })
        .range(de, ate), 'route_contact_log/fila-cadencia', doBloco),
    ]);
    return doBloco;
  });
  // dedup + só os 4 desfechos — composição pura compartilhada com o motor (fila-rota.ts)
  return logsDeContatoPorCliente(rows);
}

/**
 * #16-full: candidatos das cidades-alvo filtrados NO SERVIDOR pela coluna
 * persistida city_norm (migration 20260611150000 — generated column que
 * espelha a parte-cidade do normalizeCityKey; paridade TS×SQL provada pelo
 * harness db/test-city-norm-paridade.sh sobre as 221 cidades reais de prod +
 * shadow em produção com faltando_no_novo=0). É a FONTE da fila: o filtro
 * server é um SUPERSET seguro (só cidade, NUNCA UF) e quem julga a UF segue
 * sendo o cityKeyEquals no client — semântica assimétrica deliberada (cadastro
 * sem UF casa por cidade; DIVINOPOLIS/TO é excluída no client).
 * A 1ª página traz o count exato e as DEMAIS saem em PARALELO.
 */
async function fetchVisitScoresByCityNorm(cityNorms: string[], farmerId: string | null): Promise<VisitScoreRow[]> {
  const baseSelect = (withCount: boolean) => {
    let q = supabase
      .from('customer_visit_scores')
      .select('customer_user_id, farmer_id, city, visit_score', withCount ? { count: 'exact' } : undefined)
      .in('city_norm', cityNorms);
    // Lente "Ver como": escopa à carteira do ALVO NO SERVIDOR. O master lê
    // customer_visit_scores sem o filtro de RLS → sem isto a rota traria TODAS
    // as carteiras (infiel ao alvo). Fora da lente farmerId=null → a RLS escopa
    // a vendedora real, comportamento INALTERADO.
    if (farmerId) q = q.eq('farmer_id', farmerId);
    return q.order('customer_user_id', { ascending: true });
  };

  const first = await baseSelect(true).range(0, PAGE - 1);
  if (first.error) throw first.error;
  // data null SEM error = malformada (classe #1338→#1564): o `?? []` sumia com até 1.000
  // candidatos por página e ninguém conferia out.length × total.
  if (first.data == null) throw new Error('customer_visit_scores: data null sem error — malformada, não é fim');
  const out: VisitScoreRow[] = [...(first.data as VisitScoreRow[])];
  const total = first.count ?? out.length;
  if (total > PAGE) {
    const ranges: Array<[number, number]> = [];
    for (let from = PAGE; from < total; from += PAGE) ranges.push([from, from + PAGE - 1]);
    const pages = await Promise.all(ranges.map(([f, t]) => baseSelect(false).range(f, t)));
    for (const p of pages) {
      if (p.error) throw p.error;
      if (p.data == null) throw new Error('customer_visit_scores: data null sem error — malformada, não é fim');
      out.push(...(p.data as VisitScoreRow[]));
    }
  }
  return out;
}

async function fetchMetrics(ids: string[]): Promise<MetricRow[]> {
  return lerEmBlocos(ids, async (bloco) => {
    const { data, error } = await supabase
      .from('customer_metrics_mv')
      .select('customer_user_id, ticket_medio_90d, intervalo_medio_dias, dias_desde_ultima_compra, is_cold_start')
      .in('customer_user_id', bloco);
    if (error) throw error;
    return (data ?? []) as MetricRow[];
  });
}

async function fetchProfiles(ids: string[]): Promise<ProfileRow[]> {
  return lerEmBlocos(ids, async (bloco) => {
    const { data, error } = await supabase
      .from('profiles')
      .select('user_id, name, razao_social')
      .in('user_id', bloco);
    if (error) throw error;
    // Telefone pela view MASCARADA (onda D: a lista de contato é da carteira).
    return (await comContatoMascarado(data ?? [])) as ProfileRow[];
  });
}

interface OpcoesDaFila {
  enabled?: boolean;
  /**
   * Sem entrega amanhã, devolve a fila vazia sem ler os clientes. Só para quem não mostra fila nesse dia
   * (propostas); a lista de ligações continua trabalhando na véspera de dia sem entrega.
   */
  pararSemEntrega?: boolean;
}

export function useRouteContactList(workdayIso: string, { enabled = true, pararSemEntrega = false }: OpcoesDaFila = {}) {
  const { isImpersonating, effectiveUserId } = useImpersonation();
  // Na lente "Ver como", escopa a fila à carteira do ALVO (ver fetchVisitScoresByCityNorm).
  // Fora da lente: null → a RLS escopa a vendedora real, comportamento INALTERADO.
  const lensFarmerId = isImpersonating && effectiveUserId ? effectiveUserId : null;
  return useQuery<RouteContactListData>({
    queryKey: ['route-contact-list', workdayIso, lensFarmerId, pararSemEntrega],
    enabled,
    staleTime: 60_000,
    queryFn: async () => {
      // 1) agenda + override + config → cidades D-1
      const [schedRes, ovrRes, cfgRes] = await Promise.all([
        supabase.from('route_schedule').select('weekday, city, uf, is_daily, ativo'),
        supabase.from('route_calendar_override').select('data, cancela_rota'),
        supabase.from('route_disparo_config')
          .select('win_back_reserva_pct, cold_start_piso_dia, capacidade_ligacoes_dia, cadencia_min_dias')
          .eq('id', true).maybeSingle(),
      ]);
      // Agenda vazia é um estado LEGÍTIMO ("hoje não tem rota") — e é exatamente por isso
      // que a falha não pode se disfarçar dela: sem esta checagem, um erro de RLS/timeout
      // fazia `resolvePrepForWorkday` devolver zero cidade e a vendedora abria a fila de
      // ligações VAZIA, indistinguível de um dia sem rota programada.
      if (schedRes.error) throw schedRes.error;
      if (ovrRes.error) throw ovrRes.error;
      if (cfgRes.error) throw cfgRes.error;
      const sched: RouteScheduleRow[] = schedRes.data ?? [];
      const ovr: RouteOverrideRow[] = ovrRes.data ?? [];
      const cfgRow: RouteConfigRow | null = cfgRes.data;

      const prep = resolvePrepForWorkday(workdayIso, sched, ovr);
      const vazia = (motivoFilaVazia: MotivoFilaVazia): RouteContactListData => ({
        callQueue: [], whatsappQueue: [], resolvidosQueue: [], excluidos: [],
        routeDate: prep.routeDate, dailyOnly: prep.dailyOnly, semEntregaAmanha: prep.semEntregaAmanha, cidades: prep.cities.map(c => c.city),
        dailyStats: { ligados: 0, atenderam: 0, fecharam: 0 }, cadenciaIndisponivel: false,
        motivoFilaVazia,
      });
      if (prep.cities.length === 0) return vazia('sem_cidade');
      if (pararSemEntrega && prep.semEntregaAmanha) return vazia('sem_entrega_amanha');

      // 2) candidatos das cidades-alvo — filtrados NO SERVIDOR por city_norm
      // (#16-full; ver fetchVisitScoresByCityNorm). O cityKeyEquals no client
      // abaixo é PERMANENTE: é ele que julga a UF (superset server → exato).
      const cityNorms = [...new Set(prep.cities.map(c => c.city))];
      const scores = await fetchVisitScoresByCityNorm(cityNorms, lensFarmerId);
      // filtro de UF + dedupe por cliente — composição pura compartilhada com o motor (fila-rota.ts)
      const cands0 = filtrarCandidatosPorCidade(scores, prep.cities);

      if (cands0.length === 0) return vazia('sem_candidato');

      // 3) métricas econômicas + log de contato em lote
      const userIds = [...new Set(cands0.map(c => c.customer_user_id))];

      // Métricas + log de contato dependem SÓ de userIds → 1 rodada PARALELA.
      // O fail-open do log (erro → defaults, NÃO esconde cliente) é preservado
      // pelo catch inline — falha do log não derruba as métricas.
      const hoje = spBusinessDate(new Date());
      // mesmo fallback da UI (RotaListaLigacao grava data_rota = routeDate ?? workday) — senão em dia
      // de diária (routeDate null) o convertido gravado com workday nunca casaria → some de "Resolvidos".
      const dataRotaFila = prep.routeDate ?? workdayIso;
      let cadenciaIndisponivel = false;
      const [metrics, logByCustomer] = await Promise.all([
        fetchMetrics(userIds),
        fetchContactLog(userIds).catch((e) => {
          cadenciaIndisponivel = true;
          logger.warn('Leitura de route_contact_log falhou — cadência ao vivo indisponível', { error: mensagemDeErro(e) ?? '(sem mensagem)' });
          return new Map<string, ContatoLog[]>();
        }),
      ]);
      const sinaisByCustomer = new Map<string, SinaisContato>();
      for (const id of userIds) {
        sinaisByCustomer.set(id, derivarSinaisContato(logByCustomer.get(id) ?? [], hoje, dataRotaFila));
      }

      const cfg = configDaLista(cfgRow);
      const candidates = montarCandidatosRota(cands0, metrics, sinaisByCustomer);

      const result = buildContactList(candidates, cfg);
      const convertidos = result.excluidos.filter(s => s.fechouHoje);

      // 4) nome/telefone só de quem aparece nas filas (e da vendedora de cada um): perfil não decide
      // quem entra, e ler o de todos os candidatos era a maior parte da espera.
      const naTela = [...result.callQueue, ...result.whatsappQueue, ...convertidos];
      const profiles = await fetchProfiles([...new Set(
        naTela.flatMap(s => [s.customerUserId, s.farmerId]).filter((x): x is string => !!x),
      )]);
      const pByUser = new Map(profiles.map(p => [p.user_id, p]));
      const enrich = (s: ScoredCandidate): RouteContactItem => {
        const p = pByUser.get(s.customerUserId);
        const farmer = s.farmerId ? pByUser.get(s.farmerId) : undefined;
        const sinais = sinaisByCustomer.get(s.customerUserId);
        return {
          ...s,
          name: p?.razao_social || p?.name || s.customerUserId,
          phone: p?.phone ?? null,
          farmerName: farmer?.name ?? farmer?.razao_social ?? null,
          ultimoContatoRealHaDias: sinais?.ultimoContatoRealHaDias ?? null,
          semRespostaRecenteN: sinais?.semRespostaRecenteN ?? 0,
          cadenciaBloqueadaPor: sinais?.cadenciaBloqueadaPor ?? null,
          jaConvertidoNaRota: sinais?.jaConvertidoNaRota ?? false,
        };
      };

      // convertidos na rota → seção "Resolvidos hoje". Filtra pelo SINAL fechouHoje (não pelo motivoGate:
      // convertido+opt_out cai em 'opt_out' na ordem do gate, mas ainda fechou na rota — Codex).
      const resolvidosQueue = convertidos.map(enrich);

      // métrica do dia (turno do vendedor): clientes da fila contatados HOJE (dataNegocio === hoje)
      let ligados = 0, atenderam = 0, fecharam = 0;
      for (const logs of logByCustomer.values()) {
        const hojeRegs = logs.filter(l => l.dataNegocio === hoje);
        if (hojeRegs.length === 0) continue;
        ligados++;
        if (hojeRegs.some(l => l.status === 'respondido' || l.status === 'convertido')) atenderam++;
        if (hojeRegs.some(l => l.status === 'convertido')) fecharam++;
      }

      return {
        callQueue: result.callQueue.map(enrich),
        whatsappQueue: result.whatsappQueue.map(enrich),
        resolvidosQueue,
        excluidos: result.excluidos,
        routeDate: prep.routeDate,
        dailyOnly: prep.dailyOnly,
        semEntregaAmanha: prep.semEntregaAmanha,
        cidades: prep.cities.map(c => c.city),
        dailyStats: { ligados, atenderam, fecharam },
        cadenciaIndisponivel,
        // "vivos" = candidatos que sobreviveram aos gates. Separa "todos caíram
        // num gate" de "passaram e a fila AINDA saiu vazia" (capacidade 0).
        motivoFilaVazia: classificarFilaVazia({
          nCidades: prep.cities.length,
          nCandidatos: candidates.length,
          nVivos: candidates.length - result.excluidos.length,
          nFila: result.callQueue.length,
        }),
      };
    },
  });
}
