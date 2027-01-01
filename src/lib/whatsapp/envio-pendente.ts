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

function interpretar(bruto: string | null): EnvioPendente[] {
  try {
    const lista: unknown = JSON.parse(bruto ?? '[]');
    if (!Array.isArray(lista)) return [];
    // 'enviando' lido do storage é de uma página que já morreu: ninguém vai receber a resposta
    return lista.filter(valido).map((e) => (e.situacao === 'enviando' ? { ...e, situacao: 'sem_resposta' } : e));
  } catch {
    return [];
  }
}

let envios: EnvioPendente[] = [];
const ouvintes = new Set<() => void>();

/** Chaves cuja última mudança não coube no storage: só nelas a memória vale mais que o guardado. */
const naoGravados = new Set<string>();

/** Página antiga devolvida pelo botão Voltar, à espera da recarga: não lê, não grava e não envia nada. */
let obsoleta = false;

/**
 * O storage manda; a memória é cópia. Roda antes de toda decisão e de toda gravação, porque a cópia pode estar velha:
 * o botão Voltar restaura a página inteira como estava, e outra página da aba pode ter enviado, ou resolvido, no meio.
 * `false` = o navegador não deixou ler. Isso não é lista vazia: pode haver envio sem desfecho ali.
 */
function sincronizar(): boolean {
  if (obsoleta) return false;
  let bruto: string | null;
  try {
    bruto = sessionStorage.getItem(CHAVE_STORAGE);
  } catch {
    return false;
  }
  const guardados = interpretar(bruto).map((g) => {
    const m = envios.find((e) => e.chave === g.chave);
    // 'enviando' guardado é lido como sem resposta; se o pedido é desta página, ele ainda está no ar
    const noAr = m?.situacao === 'enviando' && g.situacao === 'sem_resposta';
    return m && (noAr || naoGravados.has(m.chave)) ? m : g;
  });
  // Mesmo texto com outra chave: vale a guardada. Dois registros seriam duas chaves para uma intenção só.
  const mesmo = (a: EnvioPendente, b: EnvioPendente) => a.chave === b.chave ||
    (a.usuarioId === b.usuarioId && a.conversationId === b.conversationId && a.texto === b.texto);
  const locais = envios.filter((e) => naoGravados.has(e.chave) && !guardados.some((g) => mesmo(g, e)));
  const proximos = [...guardados, ...locais];
  if (JSON.stringify(proximos) !== JSON.stringify(envios)) publicar(proximos);
  return true;
}

function salvar(proximos: EnvioPendente[]): boolean {
  try {
    sessionStorage.setItem(CHAVE_STORAGE, JSON.stringify(proximos));
    naoGravados.clear();
    return true;
  } catch {
    return false;
  }
}

/** Aplica a mudança sobre a lista atualizada. Sem conseguir ler, muda só a memória: gravar apagaria o que não vimos. */
function mudar(f: (atuais: EnvioPendente[]) => EnvioPendente[]) {
  const leu = sincronizar();
  const antes = envios;
  const proximos = f(antes);
  if (!leu || !salvar(proximos)) proximos.filter((e) => !antes.includes(e)).forEach((e) => naoGravados.add(e.chave));
  publicar(proximos);
}

function publicar(proximos: EnvioPendente[]) {
  envios = proximos;
  ouvintes.forEach((f) => f());
}

sincronizar();
window.addEventListener('pageshow', (e) => {
  // página restaurada: o que só existia na memória dela pode ter sido resolvido por outra página da aba
  if (e.persisted) naoGravados.clear();
  sincronizar();
});

/**
 * O Voltar do navegador pode devolver o inbox exatamente como foi deixado, com avisos e texto no campo que outra
 * página da aba já enviou. Conferir peça por peça deixou passar casos; recarregar descarta tudo de uma vez, ao preço
 * do texto não enviado. Até a recarga acontecer, nada sai desta página. Devolve a função que desliga.
 */
export function recarregarAoRestaurar(recarregar: () => void = () => window.location.reload()): () => void {
  const aoVoltar = (e: PageTransitionEvent) => {
    if (!e.persisted) return;
    obsoleta = true;
    recarregar();
  };
  window.addEventListener('pageshow', aoVoltar);
  return () => { window.removeEventListener('pageshow', aoVoltar); };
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
 * `null` = não deu para ler as pendências ou guardar a chave nova; um F5 duplicaria a mensagem, então não se envia.
 * Retomar não exige regravar: a chave já está guardada desde a criação.
 */
export function iniciarEnvio(usuarioId: string, conversationId: string, texto: string): string | null {
  if (!sincronizar()) return null;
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

/** Guarda um texto que nem chegou a ser enviado. Nunca por cima de um aviso que prova (ou não sabe) que ele já saiu. */
export function guardarNaoEnviado(usuarioId: string, conversationId: string, texto: string): void {
  sincronizar();
  const ja = achar(usuarioId, conversationId, texto);
  if (ja && ja.situacao !== 'nao_enviado') return;
  const novo: EnvioPendente = { chave: crypto.randomUUID(), usuarioId, conversationId, texto, situacao: 'nao_enviado' };
  mudar((atuais) => [...atuais.filter((e) => e !== ja), novo]);
}

export function marcarEnvio(chave: string, situacao: SituacaoEnvio): void {
  mudar((atuais) => atuais.map((e) => (e.chave === chave ? { ...e, situacao } : e)));
}

export function removerEnvio(chave: string): void {
  mudar((atuais) => atuais.filter((e) => e.chave !== chave));
}

/** Só para testes: relê o storage como uma página recém-aberta. */
export function recarregarEnvios(): void {
  obsoleta = false;
  naoGravados.clear();
  publicar([]);
  sincronizar();
}

/**
 * O banco aceita o mesmo UUID em várias grafias (maiúsculas, sem hífens, entre chaves) e a intenção é guardada pelo id
 * da conversa: sem uma grafia só, a mesma conversa teria duas chaves. O que não é UUID volta como veio, e o banco recusa.
 */
export function idCanonico(id: string): string {
  const limpo = id.trim();
  const semChaves = /^\{.*\}$/.test(limpo) ? limpo.slice(1, -1) : limpo;
  if (!/^[0-9a-f]{4}(-?[0-9a-f]{4}){7}$/i.test(semChaves)) return limpo;
  return semChaves.toLowerCase().replace(/-/g, '').replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, '$1-$2-$3-$4-$5');
}
