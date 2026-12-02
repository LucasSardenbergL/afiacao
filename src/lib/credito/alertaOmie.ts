// Alerta dos pedidos que nascem no Omie (crédito-IA, opção A do memo de 2026-12-01) — núcleo puro.
// O servidor (credito_alerta_omie_painel / _abrir) devolve jsonb; aqui ele vira tipo SEM fabricar número:
// campo ausente ou ilegível vira null (ausente ≠ zero), e a tela mostra "—", nunca "0".

interface AmareloOmie {
  pvs: number | null;
  grupos: number | null;
  valor_brl: number | null;
}

type EnvioStatus = 'pendente' | 'sem_canal' | 'enfileirado';

export interface EpisodioOmie {
  episodio_id: string;
  grupo_user_id: string;
  nome: string | null;
  aberto_em: string | null;
  /** motivo da última reconferência; ≠ piso_vencido_60d = episódio sem 🔴 confirmado (não re-avisa). */
  ultimo_motivo: string | null;
  pvs: number | null;
  valor_brl: number | null;
  vencido_brl: number | null;
  envio_status: EnvioStatus | null;
  envio_destino: 'vendedor' | 'founder_sem_vendedor' | null;
  motivo_sem_canal: string | null;
  enfileirado_em: string | null;
  envio_aberto_em: string | null;
}

interface SensorOmie {
  episodios: number | null;
  episodios_regularizados: number | null;
  envios_emitidos: number | null;
  envios_sem_canal: number | null;
  envios_abertos: number | null;
  pv_faturado_com_episodio_aberto: number | null;
  pv_faturado_apos_alerta: number | null;
  pv_segurado: number | null;
  pv_cancelado: number | null;
  pv_pendente: number | null;
  pv_faturado_piso_nao_confirmado: number | null;
  pv_faturado_apos_regularizar: number | null;
  pv_excluido: number | null;
  /** faturado com exceção de crédito do próprio PV: autorizado, não é "alerta ignorado" */
  pv_faturado_com_excecao: number | null;
}

interface ResumoOmie {
  dia: string;
  status: string;
  motivo_sem_canal: string | null;
  episodios_abertos: number | null;
  valor_pendente_brl: number | null;
  amarelo_pvs: number | null;
}

interface RodadaOmie {
  iniciado_em: string | null;
  terminado_em: string | null;
  status: string | null;
  erros: number | null;
}

export interface PainelOmie {
  amarelo: AmareloOmie;
  vermelho: EpisodioOmie[];
  /** total de raízes 🔴 ANTES do limite de 50 da lista; null = servidor antigo (não sei) */
  vermelho_total: number | null;
  sensor: SensorOmie;
  resumo: ResumoOmie | null;
  rodada: RodadaOmie | null;
}

export interface ClienteAlerta {
  grupo_user_id: string;
  nome: string | null;
  episodio_aberto: boolean | null;
  pvs: number | null;
  valor_brl: number | null;
  vencido_brl: number | null;
  /** true = valores de hoje; false = foto do aviso (quem abre já não é o dono da carteira); null = não sei */
  atual: boolean | null;
}

type Obj = Record<string, unknown>;

function obj(v: unknown): Obj | null {
  return v !== null && typeof v === 'object' && !Array.isArray(v) ? (v as Obj) : null;
}

/** Número finito ou null — NUNCA 0 por ausência. O jsonb do Postgres pode chegar como string em numeric grande. */
export function num(v: unknown): number | null {
  if (typeof v === 'number') return Number.isFinite(v) ? v : null;
  if (typeof v === 'string' && v.trim() !== '') {
    const n = Number(v);
    return Number.isFinite(n) ? n : null;
  }
  return null;
}

function str(v: unknown): string | null {
  return typeof v === 'string' && v !== '' ? v : null;
}

function bool(v: unknown): boolean | null {
  return typeof v === 'boolean' ? v : null;
}

const STATUS_ENVIO: readonly EnvioStatus[] = ['pendente', 'sem_canal', 'enfileirado'];

function episodio(v: unknown): EpisodioOmie | null {
  const o = obj(v);
  const id = str(o?.episodio_id);
  const grupo = str(o?.grupo_user_id);
  if (!o || !id || !grupo) return null;
  const st = str(o.envio_status);
  const destino = str(o.envio_destino);
  return {
    episodio_id: id,
    grupo_user_id: grupo,
    nome: str(o.nome),
    aberto_em: str(o.aberto_em),
    ultimo_motivo: str(o.ultimo_motivo),
    pvs: num(o.pvs),
    valor_brl: num(o.valor_brl),
    vencido_brl: num(o.vencido_brl),
    envio_status: st && (STATUS_ENVIO as readonly string[]).includes(st) ? (st as EnvioStatus) : null,
    envio_destino: destino === 'vendedor' || destino === 'founder_sem_vendedor' ? destino : null,
    motivo_sem_canal: str(o.motivo_sem_canal),
    enfileirado_em: str(o.enfileirado_em),
    envio_aberto_em: str(o.envio_aberto_em),
  };
}

/** Lê o jsonb do painel. Formato irreconhecível → null (a tela diz "não consegui ler", não "zero"). */
export function lerPainelOmie(raw: unknown): PainelOmie | null {
  const o = obj(raw);
  if (!o) return null;
  const am = obj(o.amarelo);
  const se = obj(o.sensor);
  if (!am || !se || !Array.isArray(o.vermelho)) return null;
  const re = obj(o.resumo);
  const ro = obj(o.rodada);
  return {
    amarelo: { pvs: num(am.pvs), grupos: num(am.grupos), valor_brl: num(am.valor_brl) },
    vermelho: o.vermelho.map(episodio).filter((e): e is EpisodioOmie => e !== null),
    vermelho_total: num(o.vermelho_total),
    sensor: {
      episodios: num(se.episodios),
      episodios_regularizados: num(se.episodios_regularizados),
      envios_emitidos: num(se.envios_emitidos),
      envios_sem_canal: num(se.envios_sem_canal),
      envios_abertos: num(se.envios_abertos),
      pv_faturado_com_episodio_aberto: num(se.pv_faturado_com_episodio_aberto),
      pv_faturado_apos_alerta: num(se.pv_faturado_apos_alerta),
      pv_segurado: num(se.pv_segurado),
      pv_cancelado: num(se.pv_cancelado),
      pv_pendente: num(se.pv_pendente),
      pv_faturado_piso_nao_confirmado: num(se.pv_faturado_piso_nao_confirmado),
      pv_faturado_apos_regularizar: num(se.pv_faturado_apos_regularizar),
      pv_excluido: num(se.pv_excluido),
      pv_faturado_com_excecao: num(se.pv_faturado_com_excecao),
    },
    resumo: re && str(re.dia) && str(re.status)
      ? {
          dia: str(re.dia) as string,
          status: str(re.status) as string,
          motivo_sem_canal: str(re.motivo_sem_canal),
          episodios_abertos: num(re.episodios_abertos),
          valor_pendente_brl: num(re.valor_pendente_brl),
          amarelo_pvs: num(re.amarelo_pvs),
        }
      : null,
    rodada: ro
      ? { iniciado_em: str(ro.iniciado_em), terminado_em: str(ro.terminado_em), status: str(ro.status), erros: num(ro.erros) }
      : null,
  };
}

export function lerClientesAlerta(raw: unknown): ClienteAlerta[] | null {
  if (!Array.isArray(raw)) return null;
  return raw.flatMap((v) => {
    const o = obj(v);
    const grupo = str(o?.grupo_user_id);
    if (!o || !grupo) return [];
    return [{
      grupo_user_id: grupo,
      nome: str(o.nome),
      episodio_aberto: bool(o.episodio_aberto),
      pvs: num(o.pvs),
      valor_brl: num(o.valor_brl),
      vencido_brl: num(o.vencido_brl),
      atual: bool(o.atual),
    }];
  });
}

const MOTIVO_SEM_CANAL: Record<string, string> = {
  sem_assinatura_push: 'destinatário sem notificação ativada',
  sem_cron_secret: 'canal de push sem segredo configurado',
  sem_destinatario: 'sem destinatário',
};

/** Como a tela descreve o último envio do episódio. */
export function rotuloEnvio(e: Pick<EpisodioOmie, 'envio_status' | 'envio_destino' | 'motivo_sem_canal' | 'envio_aberto_em'>): string {
  const quem = e.envio_destino === 'founder_sem_vendedor' ? 'você (sem vendedor na carteira)' : 'vendedor da carteira';
  if (e.envio_status === 'enfileirado') return e.envio_aberto_em ? `avisado (${quem}) · aberto` : `avisado (${quem}) · não aberto`;
  if (e.envio_status === 'sem_canal') {
    return `não avisado: ${(e.motivo_sem_canal && MOTIVO_SEM_CANAL[e.motivo_sem_canal]) || 'sem canal'}`;
  }
  if (e.envio_status === 'pendente') return 'aviso na fila';
  return 'sem aviso registrado';
}

/** Taxa com denominador explícito; denominador ausente ou zero → null (nunca 0% fabricado). */
export function taxa(parte: number | null, total: number | null): number | null {
  if (parte === null || total === null || total <= 0) return null;
  return parte / total;
}

/** A verificação roda a cada 15 min; sem rodada terminada há mais de 1 h = parada (falha inteira não deixa linha). */
export function verificacaoParada(r: Pick<RodadaOmie, 'terminado_em'> | null, agora: Date = new Date()): boolean {
  if (!r?.terminado_em) return true;
  const t = Date.parse(r.terminado_em);
  return !Number.isFinite(t) || agora.getTime() - t > 60 * 60 * 1000;
}
