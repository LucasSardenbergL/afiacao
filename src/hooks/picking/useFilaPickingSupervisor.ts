// Leituras do painel do supervisor do picking v2 (spec 2026-12-13 PR 0.1). Cada bloco é uma query
// própria: uma leitura que falha degrada SÓ o seu card para "—" (ausente ≠ zero), e o painel avisa.
// Tudo paginado (`fetchAllPagesComMensagem`: `.range()` + ordem estável com chave total) — a fila
// e os eventos passam da capa silenciosa de 1.000 linhas do PostgREST.
import { useQuery } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { fetchAllPagesComMensagem } from "@/lib/postgrest";
import { paraTarefaV2, type Conta, type TarefaV2 } from "@/lib/picking/borda-rpc";
import { coortesDeAdocao, type CoorteSemana } from "@/lib/picking/adocao-coorte";
import { JANELA_SAUDE_MS, saudeDaColeta, slugColeta, type SaudeColeta } from "@/lib/picking/saude-coleta";
import { montarInterrompidas, type TarefaInterrompida } from "@/lib/picking/interrompidas";

/** Seletor da página (`OBEN`/`COLACOR`) → conta do v2. NÃO é a conta do estoque (`vendas`…). */
export function contaPickingV2(seletor: string): Conta | null {
  const c = seletor.trim().toLowerCase();
  return c === "oben" || c === "colacor" ? c : null;
}

export interface TarefaSupervisor extends TarefaV2 {
  pega_em: string | null;
  atualizado_em: string;
  ausente_desde: string | null;
  operador_nome: string | null;
}

const COLUNAS =
  "id, account, omie_codigo_pedido, numero_pedido, cliente_nome, status, revisao, estado_seq, operador_id, atribuicao_id, motivo_bloqueio, ausente_rodadas, incluido_em, pega_em, atualizado_em, ausente_desde";

const STATUS_ABERTOS = ["aguardando", "em_separacao", "aguardando_ajuste", "suspensa_alteracao", "bloqueado_dado"];
const SEMANAS_ADOCAO = 8;

async function lerFilaSupervisor(conta: Conta): Promise<TarefaSupervisor[]> {
  const linhas = await fetchAllPagesComMensagem(
    (de, ate) =>
      supabase
        .from("picking_tarefas")
        .select(COLUNAS)
        .eq("account", conta)
        .in("status", STATUS_ABERTOS)
        .order("incluido_em", { ascending: true, nullsFirst: false })
        .order("id", { ascending: true })
        .range(de, ate),
    "picking_tarefas/supervisor-v2",
    "picking_tarefas",
  );
  const ids = [...new Set(linhas.map((l) => l.operador_id).filter((v): v is string => !!v))];
  const nomes = new Map<string, string>();
  if (ids.length) {
    const { data, error } = await supabase.from("profiles").select("user_id, name").in("user_id", ids);
    if (error) throw new Error(`profiles (separadores): ${error.message}`);
    for (const p of data ?? []) if (p.name) nomes.set(p.user_id, p.name);
  }
  return linhas.map((l) => ({
    ...paraTarefaV2(l),
    pega_em: l.pega_em,
    atualizado_em: l.atualizado_em,
    ausente_desde: l.ausente_desde,
    operador_nome: l.operador_id ? (nomes.get(l.operador_id) ?? null) : null,
  }));
}

async function contarSeparadasHoje(conta: Conta): Promise<number> {
  const inicio = new Date();
  inicio.setHours(0, 0, 0, 0);
  const { count, error } = await supabase
    .from("picking_tarefas")
    .select("id", { count: "exact", head: true })
    .eq("account", conta)
    .eq("status", "separado")
    .gte("separado_em", inicio.toISOString());
  if (error) throw new Error(`picking_tarefas (separadas hoje): ${error.message}`);
  if (count == null) throw new Error("picking_tarefas (separadas hoje): contagem ausente sem error");
  return count;
}

async function lerSaudeColeta(conta: Conta): Promise<SaudeColeta> {
  const acao = slugColeta(conta);
  const desde = new Date(Date.now() - JANELA_SAUDE_MS).toISOString();
  // Só os campos usados do jsonb: `detalhes` inteiro carrega a lista de ausentes (centenas de ids).
  const colunas =
    "id, status, iniciado_em, completa:detalhes->resultado->>listagem_completa, aplicada:detalhes->resultado->>aplicada";
  const janela = await fetchAllPagesComMensagem(
    (de, ate) =>
      supabase
        .from("acoes_execucoes")
        .select(colunas)
        .eq("acao", acao)
        .gte("iniciado_em", desde)
        .order("iniciado_em", { ascending: false })
        .order("id", { ascending: true })
        .range(de, ate),
    "acoes_execucoes/saude-coleta-picking",
    "acoes_execucoes",
  );
  const { data: ult, error } = await supabase
    .from("acoes_execucoes")
    .select("iniciado_em")
    .eq("acao", acao)
    .eq("status", "sucesso")
    .eq("detalhes->resultado->>listagem_completa", "true")
    .eq("detalhes->resultado->>aplicada", "true")
    .order("iniciado_em", { ascending: false })
    .limit(1)
    .maybeSingle();
  if (error) throw new Error(`acoes_execucoes (última coleta completa): ${error.message}`);
  const saude = saudeDaColeta(
    janela.map((e) => ({
      status: String(e.status),
      iniciado_em: String(e.iniciado_em),
      completa: e.completa == null ? null : String(e.completa),
      aplicada: e.aplicada == null ? null : String(e.aplicada),
    })),
    ult ? { iniciado_em: String(ult.iniciado_em) } : null,
  );
  if (!saude) throw new Error("acoes_execucoes (saúde da coleta): janela não lida");
  return saude;
}

async function lerAdocao(conta: Conta): Promise<CoorteSemana[]> {
  const desde = new Date(Date.now() - SEMANAS_ADOCAO * 7 * 86_400_000).toISOString();
  const eventos = await fetchAllPagesComMensagem(
    (de, ate) =>
      supabase
        .from("picking_eventos")
        .select("id, tarefa_id, tipo, para_status, criado_em")
        .eq("account", conta)
        .in("tipo", ["criada", "concluir"])
        .gte("criado_em", desde)
        .order("criado_em", { ascending: true })
        .order("id", { ascending: true })
        .range(de, ate),
    "picking_eventos/adocao-v2",
    "picking_eventos",
  );
  // Estado atual das tarefas da janela (ausência/bloqueio/inclusão) — sem filtro de status. Folga de
  // 1 dia: `criado_em` da tarefa (now() da transação) precede o do evento (clock_timestamp()); sem a
  // folga, a tarefa da borda viraria `semEstado` e anularia a taxa da semana mais antiga.
  const desdeTarefas = new Date(Date.parse(desde) - 86_400_000).toISOString();
  const tarefas = await fetchAllPagesComMensagem(
    (de, ate) =>
      supabase
        .from("picking_tarefas")
        .select("id, status, ausente_rodadas, incluido_em")
        .eq("account", conta)
        .gte("criado_em", desdeTarefas)
        .order("id", { ascending: true })
        .range(de, ate),
    "picking_tarefas/adocao-v2",
    "picking_tarefas",
  );
  return coortesDeAdocao(eventos, tarefas);
}

// L9: interrompidas das DUAS contas numa leitura só (contagem por conta), FORA da fila — os KPIs
// (`kpisDaFila`) leem `lerFilaSupervisor`, que só traz STATUS_ABERTOS. Qualquer uma das leituras
// falhando derruba a seção inteira (erro visível), nunca vira lista vazia/"0".
async function lerInterrompidas(): Promise<TarefaInterrompida[]> {
  const contas: Conta[] = ["oben", "colacor"];
  const linhas = await fetchAllPagesComMensagem(
    (de, ate) =>
      supabase
        .from("picking_tarefas")
        .select(COLUNAS)
        .in("account", contas)
        .eq("status", "interrompida_externa")
        .order("id", { ascending: true })
        .range(de, ate),
    "picking_tarefas/interrompidas-v2",
    "picking_tarefas",
  );
  const eventos = await fetchAllPagesComMensagem(
    (de, ate) =>
      supabase
        .from("picking_eventos")
        .select("id, tarefa_id, criado_em, de_status")
        .in("account", contas)
        .eq("tipo", "interrompida_externa")
        .order("criado_em", { ascending: true })
        .order("id", { ascending: true })
        .range(de, ate),
    "picking_eventos/interrompidas-v2",
    "picking_eventos",
  );
  const ids = [...new Set(linhas.map((l) => l.operador_id).filter((v): v is string => !!v))];
  const nomes = new Map<string, string>();
  if (ids.length) {
    const { data, error } = await supabase.from("profiles").select("user_id, name").in("user_id", ids);
    if (error) throw new Error(`profiles (separadores das interrompidas): ${error.message}`);
    for (const p of data ?? []) if (p.name) nomes.set(p.user_id, p.name);
  }
  const tarefas = linhas.map((l) => {
    const t = paraTarefaV2(l);
    return {
      id: t.id,
      account: t.account,
      numero_pedido: t.numero_pedido,
      omie_codigo_pedido: t.omie_codigo_pedido,
      cliente_nome: t.cliente_nome,
      operador_id: t.operador_id,
      operador_nome: t.operador_id ? (nomes.get(t.operador_id) ?? null) : null,
    };
  });
  return montarInterrompidas(tarefas, eventos);
}

export function useInterrompidasPicking(habilitado: boolean) {
  return useQuery({
    queryKey: ["picking-v2-supervisor", "interrompidas"],
    queryFn: lerInterrompidas,
    enabled: habilitado,
    refetchInterval: 120_000,
  });
}

export function useFilaPickingSupervisor(seletor: string) {
  const conta = contaPickingV2(seletor);
  const habilitado = conta !== null;
  const fila = useQuery({
    queryKey: ["picking-v2-supervisor", "fila", conta],
    queryFn: () => lerFilaSupervisor(conta as Conta),
    enabled: habilitado,
    refetchInterval: 60_000,
  });
  const separadasHoje = useQuery({
    queryKey: ["picking-v2-supervisor", "separadas-hoje", conta],
    queryFn: () => contarSeparadasHoje(conta as Conta),
    enabled: habilitado,
    refetchInterval: 60_000,
  });
  return { conta, fila, separadasHoje };
}

export function useSaudeColetaPicking(conta: Conta | null) {
  return useQuery({
    queryKey: ["picking-v2-supervisor", "saude-coleta", conta],
    queryFn: () => lerSaudeColeta(conta as Conta),
    enabled: conta !== null,
    refetchInterval: 120_000,
  });
}

export function useAdocaoPicking(conta: Conta | null) {
  return useQuery({
    queryKey: ["picking-v2-supervisor", "adocao", conta],
    queryFn: () => lerAdocao(conta as Conta),
    enabled: conta !== null,
    staleTime: 5 * 60_000,
  });
}
