// @vitest-environment jsdom
import { beforeEach, describe, expect, it, vi } from 'vitest';

/**
 * Duas páginas da MESMA aba dividem o sessionStorage, mas cada uma tem a sua memória, e o botão Voltar devolve a
 * página com a memória de quando foi deixada. Este teste percorre TODAS as sequências de ações, até a profundidade
 * abaixo, a partir de um único texto digitado: seguindo só o que a tela oferece, ele nunca pode sair duas vezes.
 */
type Loja = typeof import('../envio-pendente');
interface Pagina { loja: Loja; voltar: () => void; congelado: string | null }

async function abrirPagina(): Promise<Pagina> {
  vi.resetModules();
  let voltar = () => undefined as void;
  const spy = vi.spyOn(window, 'addEventListener').mockImplementation((tipo, f) => {
    if (tipo === 'pageshow') voltar = f as () => void;
  });
  const loja = await import('../envio-pendente');
  spy.mockRestore();
  return { loja, voltar: () => voltar(), congelado: null };
}

const DESFECHOS = ['aceita', 'aceita_sem_resposta', 'nao_chegou', 'recusada', 'pagina_deixada'] as const;
type Desfecho = (typeof DESFECHOS)[number];
type Acao = 'trocar' | Desfecho;
const PROFUNDIDADE = 5;

describe('envio-pendente entre páginas da mesma aba', () => {
  let paginas: Pagina[];
  beforeEach(async () => { paginas = [await abrirPagina(), await abrirPagina()]; });

  /** Devolve quantos POSTs saíram, ou null se a sequência pede uma ação que a tela não oferece. */
  function rodar(seq: Acao[]): number | null {
    sessionStorage.clear();
    for (const p of paginas) { p.loja.recarregarEnvios(); p.congelado = null; }
    const servidor = new Map<string, 'saiu' | 'recusada'>();
    let posts = 0;
    let atual = 0;
    const trocar = () => {
      atual = 1 - atual;
      const p = paginas[atual];
      p.voltar();
      // o pedido que estava no ar quando a página foi deixada volta como queda de rede
      if (p.congelado) { p.loja.marcarEnvio(p.congelado, 'sem_resposta'); p.congelado = null; }
    };
    const enviar = (d: Desfecho) => {
      const { loja } = paginas[atual];
      const chave = loja.iniciarEnvio('u1', 'c1', 'oi');
      if (!chave) return;
      if (!servidor.has(chave) && d !== 'nao_chegou') {
        servidor.set(chave, d === 'recusada' ? 'recusada' : 'saiu');
        if (d !== 'recusada') posts++;
      }
      if (d === 'pagina_deixada') { paginas[atual].congelado = chave; trocar(); return; }
      if (d === 'nao_chegou' || d === 'aceita_sem_resposta') loja.marcarEnvio(chave, 'sem_resposta');
      else if (servidor.get(chave) === 'saiu') loja.removerEnvio(chave);
      else loja.marcarEnvio(chave, 'nao_enviado');
    };
    for (const [i, a] of seq.entries()) {
      if (a === 'trocar') { trocar(); continue; }
      if (i > 0) {
        const avisos = paginas[atual].loja.lerEnvios();
        expect(avisos.length).toBeLessThanOrEqual(1);
        const aviso = avisos[0];
        if (!aviso || aviso.situacao === 'enviando') return null; // nenhum botão para clicar
        if (aviso.situacao === 'nao_enviado') paginas[atual].loja.removerEnvio(aviso.chave); // Voltar para o campo
      }
      enviar(a);
    }
    return posts;
  }

  it('um texto digitado uma vez nunca sai duas vezes', () => {
    const ruins: string[] = [];
    let rodadas = 0;
    const percorrer = (seq: Acao[]) => {
      const posts = rodar(seq);
      if (posts === null) return;
      rodadas++;
      if (posts > 1) { ruins.push(seq.join(' > ')); return; }
      if (seq.length < PROFUNDIDADE) for (const a of ['trocar', ...DESFECHOS] as const) percorrer([...seq, a]);
    };
    for (const d of DESFECHOS) percorrer([d]);
    expect(ruins.slice(0, 5)).toEqual([]);
    expect(rodadas).toBeGreaterThan(500); // o percurso aconteceu de fato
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
    expect(sessionStorage.getItem('whatsapp-envios-pendentes')).not.toContain(k0);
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
    paginas[0].voltar();
    expect(a.estaEnviando('u1', 'c1', 'oi')).toBe(true);
  });

  it('mudança que não coube no storage não é desfeita pela releitura', () => {
    const [a] = zerar();
    const k = a.iniciarEnvio('u1', 'c1', 'oi')!;
    const real = sessionStorage;
    vi.stubGlobal('sessionStorage', { getItem: (c: string) => real.getItem(c), setItem: () => { throw new DOMException('x', 'QuotaExceededError'); } });
    try { a.marcarEnvio(k, 'sem_historico'); paginas[0].voltar(); } finally { vi.unstubAllGlobals(); }
    expect(situacoes(a)).toEqual(['sem_historico']);
  });
});
