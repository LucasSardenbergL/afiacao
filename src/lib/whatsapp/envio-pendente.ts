/**
 * Envios de texto do WhatsApp que ainda pedem atenção, por aba (sessionStorage) e por usuário.
 *
 * A chave identifica a INTENÇÃO de envio: a edge só posta uma vez por chave, então repetir com a mesma chave é
 * seguro e repetir com outra não é. Ela é criada antes do primeiro IO e só some quando se sabe o que aconteceu;
 * por isso vive fora do cache da conversa (o refetch apaga a otimista) e sobrevive a F5 e à troca de conversa.
 */
export type SituacaoEnvio =
  | 'enviando'
  /** Ninguém sabe ainda: só dá para perguntar de novo, com a mesma chave. */
  | 'sem_resposta'
  /** O servidor nunca vai saber. Ele mesmo bloqueia o texto repetido, então o aviso pode ser dispensado. */
  | 'incerto'
  /** Saiu, mas não está no histórico. */
  | 'sem_historico'
  /** Provado que não saiu: o texto espera a pessoa decidir. */
  | 'nao_enviado';

export interface EnvioPendente {
  chave: string;
  usuarioId: string;
  conversationId: string;
  texto: string;
  situacao: SituacaoEnvio;
}

const CHAVE_STORAGE = 'whatsapp-envios-pendentes';
const SITUACOES: readonly string[] = ['enviando', 'sem_resposta', 'incerto', 'sem_historico', 'nao_enviado'];

function valido(e: unknown): e is EnvioPendente {
  const x = e as Partial<EnvioPendente> | null;
  return typeof x?.chave === 'string' && typeof x.usuarioId === 'string' && typeof x.conversationId === 'string' &&
    typeof x.texto === 'string' && typeof x.situacao === 'string' && SITUACOES.includes(x.situacao);
}

function ler(): EnvioPendente[] {
  try {
    const bruto: unknown = JSON.parse(sessionStorage.getItem(CHAVE_STORAGE) ?? '[]');
    if (!Array.isArray(bruto)) return [];
    // 'enviando' lido do storage é de uma página que já morreu: ninguém vai receber a resposta
    return bruto.filter(valido).map((e) => (e.situacao === 'enviando' ? { ...e, situacao: 'sem_resposta' } : e));
  } catch {
    return [];
  }
}

let envios: EnvioPendente[] = ler();
const ouvintes = new Set<() => void>();

function salvar(proximos: EnvioPendente[]): boolean {
  try {
    sessionStorage.setItem(CHAVE_STORAGE, JSON.stringify(proximos));
    return true;
  } catch {
    return false;
  }
}

function publicar(proximos: EnvioPendente[]) {
  envios = proximos;
  ouvintes.forEach((f) => f());
}

export function assinarEnvios(f: () => void): () => void {
  ouvintes.add(f);
  return () => { ouvintes.delete(f); };
}

/** Referência estável entre mudanças (useSyncExternalStore). */
export function lerEnvios(): EnvioPendente[] {
  return envios;
}

const achar = (usuarioId: string, conversationId: string, texto: string) =>
  envios.find((e) => e.usuarioId === usuarioId && e.conversationId === conversationId && e.texto === texto);

export function estaEnviando(usuarioId: string, conversationId: string, texto: string): boolean {
  return achar(usuarioId, conversationId, texto)?.situacao === 'enviando';
}

/**
 * Chave da intenção: a que já existe para este texto, ou uma nova se a anterior teve desfecho.
 * `null` = não deu para guardar a chave; sem ela um F5 duplicaria a mensagem, então não se envia.
 */
export function iniciarEnvio(usuarioId: string, conversationId: string, texto: string): string | null {
  const ja = achar(usuarioId, conversationId, texto);
  if (ja && ja.situacao !== 'nao_enviado' && ja.situacao !== 'sem_historico') {
    if (ja.situacao !== 'enviando') marcarEnvio(ja.chave, 'enviando');
    return ja.chave;
  }
  const chave = crypto.randomUUID();
  const novo: EnvioPendente = { chave, usuarioId, conversationId, texto, situacao: 'enviando' };
  const proximos = [...envios.filter((e) => e !== ja), novo];
  if (!salvar(proximos)) return null;
  publicar(proximos);
  return chave;
}

/** Guarda um texto que nem chegou a ser enviado (sem chave gravável). */
export function guardarNaoEnviado(usuarioId: string, conversationId: string, texto: string): void {
  const outros = envios.filter((e) => e !== achar(usuarioId, conversationId, texto));
  const proximos: EnvioPendente[] = [
    ...outros, { chave: crypto.randomUUID(), usuarioId, conversationId, texto, situacao: 'nao_enviado' },
  ];
  salvar(proximos);
  publicar(proximos);
}

export function marcarEnvio(chave: string, situacao: SituacaoEnvio): void {
  const proximos = envios.map((e) => (e.chave === chave ? { ...e, situacao } : e));
  salvar(proximos);
  publicar(proximos);
}

export function removerEnvio(chave: string): void {
  const proximos = envios.filter((e) => e.chave !== chave);
  salvar(proximos);
  publicar(proximos);
}

/** Só para testes: relê o storage como uma página recém-aberta. */
export function recarregarEnvios(): void {
  publicar(ler());
}
