// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

/**
 * Duas páginas da MESMA aba dividem o sessionStorage, mas cada uma tem a sua memória e o seu campo de texto, e o
 * botão Voltar devolve a página como foi deixada. Este teste percorre TODOS os estados alcançáveis a partir de um
 * único texto digitado (sem limite de passos: para quando não surge estado novo): seguindo só o que a tela oferece,
 * ele nunca pode sair duas vezes.
 */
type Loja = typeof import('../envio-pendente');
interface Pagina { loja: Loja; voltar: () => void; reler: () => void; rascunho: string; congelado: string | null; recarregou: boolean; visitada: boolean; falhou: boolean }

async function abrirPagina(): Promise<Pagina> {
  vi.resetModules();
  const ouvintes: ((e: { persisted: boolean }) => void)[] = [];
  const spy = vi.spyOn(window, 'addEventListener').mockImplementation((tipo, f) => {
    if (tipo === 'pageshow') ouvintes.push(f as unknown as (e: { persisted: boolean }) => void);
  });
  const loja = await import('../envio-pendente');
  const p: Pagina = { loja, voltar: () => ouvintes.forEach((f) => f({ persisted: true })), reler: () => ouvintes.forEach((f) => f({ persisted: false })), rascunho: '', congelado: null, recarregou: false, visitada: false, falhou: false };
  // o que o inbox faz ao montar; recarregar = memória e campo novos, e as respostas do pedido antigo se perdem
  loja.recarregarAoRestaurar(() => { loja.recarregarEnvios(); p.rascunho = ''; p.congelado = null; p.recarregou = true; });
  spy.mockRestore();
  return p;
}

const DESFECHOS = ['aceita', 'aceita_sem_resposta', 'nao_chegou', 'recusada', 'pagina_deixada'] as const;
type Desfecho = (typeof DESFECHOS)[number];
type Acao = 'trocar' | 'digitar' | 'voltar_ao_campo' | 'texto_grande' | `enviar:${Desfecho}` | `conferir:${Desfecho}`;
const ACOES: Acao[] = ['trocar', 'digitar', 'voltar_ao_campo', 'texto_grande',
  ...DESFECHOS.map((d) => `enviar:${d}` as const), ...DESFECHOS.map((d) => `conferir:${d}` as const)];
const GUARDADO = 'whatsapp-envios-pendentes';
const GRANDE = 'x'.repeat(5000);

describe('envio-pendente entre páginas da mesma aba', () => {
  let paginas: Pagina[];
  let atual = 0;
  let limite = Infinity;
  let guardado: string | null = null;
  beforeEach(async () => {
    paginas = [await abrirPagina(), await abrirPagina()];
    limite = Infinity; guardado = null; atual = 0;
    vi.stubGlobal('sessionStorage', {
      getItem: () => guardado,
      setItem: (_: string, v: string) => {
        paginas[atual].falhou = v.length > limite;
        if (v.length > limite) throw new DOMException('x', 'QuotaExceededError');
        guardado = v;
      },
      clear: () => { guardado = null; },
    });
  });
  afterEach(() => { vi.unstubAllGlobals(); });

  /** Devolve quantos POSTs saíram e o estado final, ou null se a sequência pede uma ação que a tela não oferece. */
  function rodar(seq: Acao[]): { posts: number; estado: string } | null {
    guardado = null; atual = 0;
    for (const p of paginas) { p.loja.recarregarEnvios(); Object.assign(p, { rascunho: '', congelado: null, recarregou: false, visitada: false, falhou: false }); }
    paginas[0].rascunho = 'oi';
    paginas[0].visitada = true;
    const servidor = new Map<string, 'saiu' | 'recusada'>();
    let posts = 0;
    const trocar = () => {
      atual = 1 - atual;
      const p = paginas[atual];
      if (!p.visitada) { p.visitada = true; p.loja.recarregarEnvios(); return; } // primeira vez: página aberta do zero
      p.recarregou = false;
      p.voltar();
      if (!p.recarregou && p.congelado) { p.loja.marcarEnvio(p.congelado, 'sem_resposta'); p.congelado = null; }
    };
    const postar = (d: Desfecho) => {
      const { loja } = paginas[atual];
      const chave = loja.iniciarEnvio('u1', 'c1', 'oi');
      if (!chave) { loja.guardarNaoEnviado('u1', 'c1', 'oi'); return; }
      if (!servidor.has(chave) && d !== 'nao_chegou') {
        servidor.set(chave, d === 'recusada' ? 'recusada' : 'saiu');
        if (d !== 'recusada') posts++;
      }
      if (d === 'pagina_deixada') { paginas[atual].congelado = chave; trocar(); return; }
      if (d === 'nao_chegou' || d === 'aceita_sem_resposta') loja.marcarEnvio(chave, 'sem_resposta');
      else if (servidor.get(chave) === 'saiu') loja.removerEnvio(chave);
      else loja.marcarEnvio(chave, 'nao_enviado');
    };
    for (const a of seq) {
      const p = paginas[atual];
      const avisos = p.loja.lerEnvios().filter((e) => e.texto === 'oi');
      expect(avisos.length).toBeLessThanOrEqual(1);
      const aviso = avisos[0];
      if (a === 'trocar') trocar();
      else if (a === 'digitar') {
        // redigitar só é a mesma intenção enquanto a tela diz que o texto está sem desfecho
        if (p.rascunho || (aviso?.situacao !== 'sem_resposta' && aviso?.situacao !== 'nao_enviado')) return null;
        p.rascunho = 'oi';
      } else if (a === 'voltar_ao_campo') {
        if (p.rascunho || aviso?.situacao !== 'nao_enviado') return null;
        p.rascunho = aviso.texto;
        p.loja.removerEnvio(aviso.chave);
      } else if (a === 'texto_grande') {
        if (limite === Infinity || p.loja.lerEnvios().some((e) => e.texto === GRANDE)) return null;
        if (p.loja.iniciarEnvio('u1', 'c1', GRANDE)) throw new Error('o texto grande deveria não caber');
        p.loja.guardarNaoEnviado('u1', 'c1', GRANDE);
      } else {
        const [acao, d] = a.split(':') as ['enviar' | 'conferir', Desfecho];
        if (acao === 'conferir' ? aviso?.situacao !== 'sem_resposta' : !p.rascunho) return null;
        p.rascunho = '';
        if (acao === 'enviar' && p.loja.estaEnviando('u1', 'c1', 'oi')) continue;
        postar(d);
      }
    }
    const vivo = JSON.stringify([guardado, atual, posts,
      paginas.map((p) => [p.loja.lerEnvios(), p.rascunho, p.congelado, p.visitada, p.falhou])]);
    const nomes = new Map<string, string>();
    const estado = vivo.split(GRANDE).join('G').replace(/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/g, (k) => {
      if (!nomes.has(k)) nomes.set(k, `k${nomes.size}=${servidor.get(k) ?? 'nunca'}`);
      return nomes.get(k)!;
    });
    return { posts, estado };
  }

  // Espaço para um registro 'enviando', mas não para o mesmo registro com situação mais longa.
  const justo = JSON.stringify([{ chave: crypto.randomUUID(), usuarioId: 'u1', conversationId: 'c1', texto: 'oi', situacao: 'enviando' }]).length;
  it.each([['com espaço', Infinity], ['quase cheio', justo], ['cheio para textos grandes', 1000]])(
    'um texto digitado uma vez nunca sai duas vezes (armazenamento %s)', (_n, l) => {
      limite = l;
      const ruins: string[] = [];
      const vistos = new Set<string>();
      let fila: Acao[][] = [[]];
      while (fila.length && ruins.length < 5) {
        const proxima: Acao[][] = [];
        for (const seq of fila) for (const a of ACOES) {
          const r = rodar([...seq, a]);
          if (!r || vistos.has(r.estado)) continue;
          vistos.add(r.estado);
          if (r.posts > 1) ruins.push([...seq, a].join(' > ')); else proxima.push([...seq, a]);
        }
        fila = proxima;
      }
      expect(ruins).toEqual([]);
      expect(vistos.size).toBeGreaterThan(20); // o percurso aconteceu de fato
    });

  it('o que outra página resolveu some daqui, e gravar não o ressuscita', () => {
    const [a, b] = paginas;
    sessionStorage.clear(); a.loja.recarregarEnvios(); b.loja.recarregarEnvios();
    const k0 = a.loja.iniciarEnvio('u1', 'c1', 'oi')!;
    a.loja.marcarEnvio(k0, 'nao_enviado');
    b.voltar();
    b.loja.removerEnvio(k0);
    a.loja.iniciarEnvio('u1', 'c1', 'outro');
    expect(a.loja.lerEnvios().map((e) => e.texto)).toEqual(['outro']);
    expect(sessionStorage.getItem(GUARDADO)).not.toContain(k0);
  });

  const zerar = () => { sessionStorage.clear(); for (const p of paginas) p.loja.recarregarEnvios(); return paginas.map((p) => p.loja); };
  const situacoes = (l: Loja) => l.lerEnvios().map((e) => e.situacao);

  it('desfecho descoberto em outra página aparece aqui ao voltar', () => {
    const [a, b] = zerar();
    const k = a.iniciarEnvio('u1', 'c1', 'oi')!;
    a.marcarEnvio(k, 'sem_resposta');
    paginas[1].voltar();
    b.marcarEnvio(k, 'incerto');
    paginas[0].voltar();
    expect(situacoes(a)).toEqual(['incerto']);
  });

  it('pedido ainda no ar continua como enviando depois de reler', () => {
    const [a] = zerar();
    a.iniciarEnvio('u1', 'c1', 'oi');
    paginas[0].reler();
    expect(a.estaEnviando('u1', 'c1', 'oi')).toBe(true);
  });

  it('mudança que não coube no storage não é desfeita pela releitura', () => {
    const [a] = zerar();
    const k = a.iniciarEnvio('u1', 'c1', 'oi')!;
    const real = sessionStorage;
    vi.stubGlobal('sessionStorage', { getItem: (c: string) => real.getItem(c), setItem: () => { throw new DOMException('x', 'QuotaExceededError'); } });
    try { a.marcarEnvio(k, 'sem_historico'); paginas[0].reler(); } finally { vi.unstubAllGlobals(); }
    expect(situacoes(a)).toEqual(['sem_historico']);
  });

  it('restaurada pelo Voltar: até a recarga terminar, não lê, não grava e não envia', async () => {
    const ouvintes: ((e: unknown) => void)[] = [];
    vi.resetModules();
    const spy = vi.spyOn(window, 'addEventListener').mockImplementation((_t, f) => { ouvintes.push(f as (e: unknown) => void); });
    const loja = await import('../envio-pendente');
    const recarregar = vi.fn();
    loja.recarregarAoRestaurar(recarregar);
    spy.mockRestore();
    const abrir = (persisted: boolean) => ouvintes.forEach((f) => f({ persisted }));
    abrir(false);
    expect(recarregar).not.toHaveBeenCalled();
    const k = loja.iniciarEnvio('u1', 'c1', 'oi')!;
    loja.marcarEnvio(k, 'sem_resposta');
    const antes = guardado;
    abrir(true);
    expect(recarregar).toHaveBeenCalledTimes(1);
    expect(loja.iniciarEnvio('u1', 'c1', 'oi')).toBeNull();
    expect(loja.iniciarEnvio('u1', 'c1', 'outro')).toBeNull();
    loja.removerEnvio(k);
    expect(guardado).toBe(antes);
  });

  it('restaurada fora do inbox: não recarrega, mas esquece o que só estava na memória', async () => {
    vi.resetModules();
    const ouvintes: ((e: unknown) => void)[] = [];
    const spy = vi.spyOn(window, 'addEventListener').mockImplementation((_t, f) => { ouvintes.push(f as (e: unknown) => void); });
    const loja = await import('../envio-pendente');
    spy.mockRestore();
    const k = loja.iniciarEnvio('u1', 'c1', 'oi')!;
    loja.marcarEnvio(k, 'sem_resposta');
    guardado = guardado!.replace('sem_resposta', 'incerto'); // outra página conferiu
    ouvintes.forEach((f) => f({ persisted: true }));
    expect(loja.lerEnvios()).toMatchObject([{ chave: k, situacao: 'incerto' }]);
    limite = 0;
    loja.marcarEnvio(k, 'nao_enviado');
    guardado = '[]';
    ouvintes.forEach((f) => f({ persisted: true }));
    expect(loja.lerEnvios()).toEqual([]);
  });
});
