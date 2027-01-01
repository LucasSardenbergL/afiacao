/**
 * Envios de texto do WhatsApp ainda sem desfecho conhecido, por aba (sessionStorage).
 *
 * A chave identifica a INTENÇÃO de envio: a edge só posta uma vez por chave, então repetir com a mesma chave é
 * seguro e repetir com outra não é. Ela é criada antes do primeiro IO e só some quando se sabe o que aconteceu;
 * por isso vive fora do cache da conversa (o refetch apaga a otimista) e sobrevive a F5 e à troca de conversa.
 */
export type SituacaoEnvio = 'enviando' | 'sem_resposta' | 'incerto';

export interface EnvioPendente {
  chave: string;
  conversationId: string;
  texto: string;
  situacao: SituacaoEnvio;
}

const CHAVE_STORAGE = 'whatsapp-envios-pendentes';
const SITUACOES: readonly string[] = ['enviando', 'sem_resposta', 'incerto'];

function valido(e: unknown): e is EnvioPendente {
  const x = e as Partial<EnvioPendente> | null;
  return typeof x?.chave === 'string' && typeof x.conversationId === 'string' && typeof x.texto === 'string' &&
    typeof x.situacao === 'string' && SITUACOES.includes(x.situacao);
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

function gravar(proximos: EnvioPendente[]) {
  envios = proximos;
  try {
    sessionStorage.setItem(CHAVE_STORAGE, JSON.stringify(proximos));
  } catch { /* sem storage a chave vale só enquanto a página viver */ }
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

const achar = (conversationId: string, texto: string) =>
  envios.find((e) => e.conversationId === conversationId && e.texto === texto);

export function estaEnviando(conversationId: string, texto: string): boolean {
  return achar(conversationId, texto)?.situacao === 'enviando';
}

/** Chave da intenção: a já existente para este texto nesta conversa, ou uma nova. */
export function iniciarEnvio(conversationId: string, texto: string): string {
  const ja = achar(conversationId, texto);
  if (ja) {
    if (ja.situacao !== 'enviando') marcarEnvio(ja.chave, 'enviando');
    return ja.chave;
  }
  const chave = crypto.randomUUID();
  gravar([...envios, { chave, conversationId, texto, situacao: 'enviando' }]);
  return chave;
}

export function marcarEnvio(chave: string, situacao: SituacaoEnvio): void {
  gravar(envios.map((e) => (e.chave === chave ? { ...e, situacao } : e)));
}

export function removerEnvio(chave: string): void {
  gravar(envios.filter((e) => e.chave !== chave));
}

/** Só para testes: relê o storage como uma página recém-aberta. */
export function recarregarEnvios(): void {
  envios = ler();
  ouvintes.forEach((f) => f());
}
