// Sensor B2 — adoção do picking v2 POR COORTE (spec 2026-12-13 §3 B2). Puro; o gêmeo SQL versionado
// é `db/queries/picking-adocao.sql` (mesma definição, para medir em prod sem a tela).
//
// Definição:
// - Coorte = tarefas com evento `criada` em `picking_eventos` na semana (seg–dom, horário local).
// - Desfecho = ≥1 evento `concluir` com `para_status = 'separado'` (concluir bem-sucedido), contando
//   TAREFAS DISTINTAS — reabertura apaga `separado_em`, então a coluna não serve; o evento fica.
// - À parte (fora do denominador, publicadas): ausentes ≥2× e bloqueadas por dado que NÃO
//   concluíram (o servidor recusa separá-las), e as admitidas fora do corte de 30 dias (inclusão no
//   Omie > 30 d antes da criação — a coleta não deveria admiti-las; contadas para que apareçam).
// - Taxa = concluídas / denominador; denominador 0 ou tarefa da coorte sem estado lido → `null`
//   ("—"), nunca 0% nem uma taxa sobre denominador incompleto.
import { AUSENCIAS_QUE_BLOQUEIAM } from "./classificacao-fila";

export const CORTE_ADMISSAO_DIAS = 30;
const DIA_MS = 86_400_000;

export interface EventoAdocao {
  tarefa_id: string;
  tipo: string;
  para_status: string | null;
  criado_em: string;
}

export interface TarefaAdocao {
  id: string;
  status: string;
  ausente_rodadas: number;
  incluido_em: string | null;
}

export interface CoorteSemana {
  /** Segunda-feira 00:00 local da semana, `YYYY-MM-DD`. */
  semana: string;
  admitidas: number;
  concluidas: number;
  denominador: number;
  /** `null` quando o denominador é 0 ou incompleto (`semEstado > 0`) — ausência de medida, não 0%. */
  taxa: number | null;
  ausentesBloqueadas: number;
  bloqueadasDado: number;
  foraDoCorte: number;
  /** Tarefa da coorte que não veio na leitura de tarefas (leitura incompleta → não fabricar). */
  semEstado: number;
}

function inicioDaSemana(iso: string): string {
  const d = new Date(iso);
  const dow = (d.getDay() + 6) % 7; // seg = 0
  d.setHours(0, 0, 0, 0);
  d.setDate(d.getDate() - dow);
  const p = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}`;
}

export function coortesDeAdocao(eventos: readonly EventoAdocao[], tarefas: readonly TarefaAdocao[]): CoorteSemana[] {
  const porId = new Map(tarefas.map((t) => [t.id, t]));
  const criadaEm = new Map<string, string>();
  const concluiu = new Set<string>();
  for (const e of eventos) {
    if (e.tipo === "criada") {
      const atual = criadaEm.get(e.tarefa_id);
      if (!atual || e.criado_em < atual) criadaEm.set(e.tarefa_id, e.criado_em);
    } else if (e.tipo === "concluir" && e.para_status === "separado") {
      concluiu.add(e.tarefa_id);
    }
  }

  const semanas = new Map<string, CoorteSemana>();
  for (const [id, criado] of criadaEm) {
    const semana = inicioDaSemana(criado);
    let c = semanas.get(semana);
    if (!c) {
      c = { semana, admitidas: 0, concluidas: 0, denominador: 0, taxa: null, ausentesBloqueadas: 0, bloqueadasDado: 0, foraDoCorte: 0, semEstado: 0 };
      semanas.set(semana, c);
    }
    c.admitidas += 1;
    if (concluiu.has(id)) {
      c.concluidas += 1;
      c.denominador += 1;
      continue;
    }
    const t = porId.get(id);
    if (!t) {
      c.semEstado += 1;
      continue;
    }
    const inc = t.incluido_em ? Date.parse(t.incluido_em) : NaN;
    if (Number.isFinite(inc) && Date.parse(criado) - inc > CORTE_ADMISSAO_DIAS * DIA_MS) c.foraDoCorte += 1;
    else if (t.ausente_rodadas >= AUSENCIAS_QUE_BLOQUEIAM) c.ausentesBloqueadas += 1;
    else if (t.status === "bloqueado_dado") c.bloqueadasDado += 1;
    else c.denominador += 1;
  }

  return [...semanas.values()]
    .map((c) => ({ ...c, taxa: c.denominador > 0 && c.semEstado === 0 ? c.concluidas / c.denominador : null }))
    .sort((a, b) => (a.semana < b.semana ? 1 : -1));
}
