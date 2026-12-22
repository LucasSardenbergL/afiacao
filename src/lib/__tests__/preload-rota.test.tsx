import { Component, Suspense, type ReactNode } from 'react';
import { readFileSync } from 'node:fs';
import { act, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Navigate, Outlet, Route, Routes, createRoutesFromElements } from 'react-router-dom';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  ATRASO_INTENCAO_MS,
  __resetarPreloadRota,
  lazyRota,
  prefetchComponente,
  prefetchRota,
  registrarRotas,
  instalarRecuperacaoDeChunk,
  liberarGuardasQuandoEstavel,
  marcarFalhaDeImportOpcional,
  PRAZO_APP_ESTAVEL_MS,
  usePrefetchRota,
} from '@/lib/preload-rota';
import { ProtectedRoute } from '@/components/ProtectedRoute';

const auth = vi.hoisted(() => ({
  estado: { user: null as { id: string } | null, loading: true, isApproved: false, refetchRole: () => {} },
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth.estado }));
vi.mock('@/components/shell/SaidaComFilaPendente', () => ({
  useSaidaComFilaPendente: () => ({ pedirSaida: () => {}, dialogoSaida: null }),
}));

const pagina = (texto: string) => () => Promise.resolve({ default: () => <p>{texto}</p> });

/** Imita o `__vitePreload` (5.4): dispara `vite:preloadError` com o erro em `payload`
 *  DENTRO da cadeia e rejeita com o MESMO objeto. */
const falhaComoVite = () =>
  Promise.resolve().then(() => {
    const erro = new TypeError('Failed to fetch dynamically imported module');
    window.dispatchEvent(Object.assign(new Event('vite:preloadError', { cancelable: true }), { payload: erro }));
    throw erro;
  });

const esvaziar = () => act(() => new Promise((r) => setTimeout(r, 0)));

class Fronteira extends Component<{ children: ReactNode }, { erro: boolean }> {
  state = { erro: false };
  static getDerivedStateFromError() {
    return { erro: true };
  }
  render() {
    return this.state.erro ? <p>quebrou</p> : this.props.children;
  }
}

beforeEach(() => {
  __resetarPreloadRota();
  sessionStorage.clear();
  auth.estado = { user: null, loading: true, isApproved: false, refetchRole: () => {} };
});
afterEach(() => vi.useRealTimers());

describe('loader único (F1): prefetch e lazy usam o MESMO carregador', () => {
  it('prefetch da rota chama o carregador do lazy e o render reusa o mesmo', async () => {
    const carregar = vi.fn(pagina('home'));
    const Home = lazyRota(carregar);
    registrarRotas(createRoutesFromElements(<Route path="/" element={<Home />} />));

    prefetchRota('/?aba=1');
    prefetchRota('/');
    expect(carregar).toHaveBeenCalledTimes(1);

    render(<Suspense fallback={null}><Home /></Suspense>);
    expect(await screen.findByText('home')).toBeTruthy();
    expect(carregar).toHaveBeenCalledTimes(2);
  });

  it('a árvore no formato do App.tsx (layout, guard, wrapper) acha só o carregador da folha', () => {
    const home = vi.fn(pagina('home'));
    const caca = vi.fn(pagina('caca'));
    const naoAchada = vi.fn(pagina('404'));
    const login = vi.fn(pagina('login'));
    const [Home, Caca, NaoAchada, Login] = [home, caca, naoAchada, login].map((c) => lazyRota(c));
    const Gate = ({ children }: { children?: ReactNode }) => <>{children ?? <Outlet />}</>;
    registrarRotas(
      createRoutesFromElements(
        <>
          <Route path="/auth" element={<Login />} />
          <Route element={<Gate><Outlet /></Gate>}>
            <Route element={<Gate />}>
              <Route index element={<Home />} />
              <Route path="caca" element={<Gate><Caca /></Gate>} />
            </Route>
          </Route>
          <Route path="*" element={<NaoAchada />} />
        </>,
      ),
    );

    prefetchRota('/');
    prefetchRota('/caca');
    expect(home).toHaveBeenCalledTimes(1);
    expect(caca).toHaveBeenCalledTimes(1);
    expect(login).not.toHaveBeenCalled();
    expect(naoAchada).not.toHaveBeenCalled();
  });

  it('o App.tsx declara cada import de página uma vez só, dentro de lazyRota (sem mapa paralelo)', () => {
    const app = readFileSync('src/App.tsx', 'utf8');
    const imports = [...app.matchAll(/import\("(\.\/pages\/[^"]+)"\)/g)].map((m) => m[1]);
    expect(imports.length).toBeGreaterThan(100);
    expect(new Set(imports).size).toBe(imports.length);
    expect([...app.matchAll(/lazyRota\(\(\) => import\("\.\/pages\//g)].length).toBe(imports.length);
    expect(app).not.toMatch(/\blazy\(/);
    expect(app).toMatch(/registrarRotas\(createRoutesFromElements\(arvoreDeRotas\)\)/);
    expect(app).toMatch(/<Routes>\{arvoreDeRotas\}<\/Routes>/);
  });
});

describe('falha de chunk: prefetch é silencioso, navegação real recarrega', () => {
  let recarregar: ReturnType<typeof vi.fn>;
  let remover: () => void;
  beforeEach(() => {
    recarregar = vi.fn();
    remover = instalarRecuperacaoDeChunk(recarregar);
  });
  afterEach(() => remover());

  const comFronteira = (no: ReactNode) => render(<Fronteira><Suspense fallback={<p>carregando</p>}>{no}</Suspense></Fronteira>);

  it('prefetch que rejeita NÃO recarrega; a navegação real dessa rota recarrega 1× antes de carregar', async () => {
    const carregar = vi.fn(falhaComoVite);
    const Pagina = lazyRota(carregar);
    registrarRotas(createRoutesFromElements(<Route path="/x" element={<Pagina />} />));

    prefetchRota('/x');
    await esvaziar();
    expect(carregar).toHaveBeenCalledTimes(1);
    expect(recarregar).not.toHaveBeenCalled();

    // controle na mesma invocação: o caminho real recarrega (o CSS visto pelo Vite não
    // geraria novo evento, então a recuperação não pode depender dele)
    comFronteira(<Pagina />);
    await esvaziar();
    expect(recarregar).toHaveBeenCalledTimes(1);
    expect(carregar).toHaveBeenCalledTimes(1);
    expect(screen.getByText('carregando')).toBeTruthy();
  });

  it('navegação que começa com o prefetch ainda em voo espera o desfecho dele (CSS pendente)', async () => {
    let falhar: () => void = () => {};
    const carregar = vi.fn(
      () =>
        new Promise<{ default: () => JSX.Element }>((_, rejeitar) => {
          falhar = () => {
            const erro = new Error('Unable to preload CSS for /assets/x.css');
            window.dispatchEvent(Object.assign(new Event('vite:preloadError', { cancelable: true }), { payload: erro }));
            rejeitar(erro);
          };
        }),
    );
    const Pagina = lazyRota(carregar);
    registrarRotas(createRoutesFromElements(<Route path="/x" element={<Pagina />} />));

    prefetchRota('/x');
    comFronteira(<Pagina />);
    await esvaziar();
    expect(carregar).toHaveBeenCalledTimes(1); // o real não disparou 2º carregamento por cima

    await act(async () => falhar());
    await esvaziar();
    expect(recarregar).toHaveBeenCalledTimes(1);
    expect(carregar).toHaveBeenCalledTimes(1);
  });

  it('prefetch que rejeita com payload primitivo também é silencioso', async () => {
    const carregar = vi.fn(() =>
      Promise.resolve().then(() => {
        window.dispatchEvent(Object.assign(new Event('vite:preloadError', { cancelable: true }), { payload: 'falhou' }));
        throw 'falhou';
      }),
    );
    const Pagina = lazyRota(carregar);
    registrarRotas(createRoutesFromElements(<Route path="/x" element={<Pagina />} />));
    prefetchRota('/x');
    await esvaziar();
    expect(carregar).toHaveBeenCalledTimes(1);
    expect(recarregar).not.toHaveBeenCalled();
  });

  it('navegação real que falha sem prefetch recarrega 1× pelo evento', async () => {
    const Pagina = lazyRota(vi.fn(falhaComoVite));
    const erroReact = vi.spyOn(console, 'error').mockImplementation(() => {});
    comFronteira(<Pagina />);
    expect(await screen.findByText('quebrou')).toBeTruthy();
    await esvaziar();
    expect(recarregar).toHaveBeenCalledTimes(1);
    erroReact.mockRestore();
  });

  it('prefetch de A falha com a navegação real de B saudável em voo: não recarrega', async () => {
    let liberarB: (m: { default: () => JSX.Element }) => void = () => {};
    const a = vi.fn(falhaComoVite);
    const b = vi.fn(() => new Promise<{ default: () => JSX.Element }>((r) => { liberarB = r; }));
    const [A, B] = [a, b].map((c) => lazyRota(c));
    registrarRotas(createRoutesFromElements(<Route path="/a" element={<A />} />));

    comFronteira(<B />);
    prefetchRota('/a');
    await esvaziar();
    expect(recarregar).not.toHaveBeenCalled();
    await act(async () => liberarB({ default: () => <p>pagina-b</p> }));
    expect(await screen.findByText('pagina-b')).toBeTruthy();
    expect(recarregar).not.toHaveBeenCalled();
  });

  it('import NÃO-rota falha com prefetch em voo: a recuperação recarrega', async () => {
    const a = vi.fn(() => new Promise<{ default: () => JSX.Element }>(() => {}));
    const A = lazyRota(a);
    registrarRotas(createRoutesFromElements(<Route path="/a" element={<A />} />));
    prefetchRota('/a');

    const evento = Object.assign(new Event('vite:preloadError', { cancelable: true }), { payload: new TypeError('outro') });
    window.dispatchEvent(evento);
    await esvaziar();
    expect(recarregar).toHaveBeenCalledTimes(1);
  });

  it('a guarda anti-loop segue valendo: 2ª falha real não recarrega e a rota tenta carregar', async () => {
    sessionStorage.setItem('__preload_error_reloaded__', '1');
    const carregar = vi.fn(falhaComoVite);
    const Pagina = lazyRota(carregar);
    registrarRotas(createRoutesFromElements(<Route path="/x" element={<Pagina />} />));
    prefetchRota('/x');
    await esvaziar();

    const erroReact = vi.spyOn(console, 'error').mockImplementation(() => {});
    comFronteira(<Pagina />);
    expect(await screen.findByText('quebrou')).toBeTruthy();
    await esvaziar();
    expect(carregar).toHaveBeenCalledTimes(2);
    expect(recarregar).not.toHaveBeenCalled();
    erroReact.mockRestore();
  });
});

describe('prefetchJunto (lote 6b): a rota pré-carrega também o carregador que ela indicar', () => {
  let recarregar: ReturnType<typeof vi.fn>;
  let remover: () => void;
  beforeEach(() => {
    recarregar = vi.fn();
    remover = instalarRecuperacaoDeChunk(recarregar);
  });
  afterEach(() => remover());

  it('baixa o junto 1× por documento, e o lazy do junto reusa o MESMO carregador', async () => {
    const carregarDash = vi.fn(pagina('cockpit'));
    const Dash = lazyRota(carregarDash);
    const junto = vi.fn(() => carregarDash);
    const carregarHome = vi.fn(pagina('home'));
    const Home = lazyRota(carregarHome, { prefetchJunto: junto });
    registrarRotas(createRoutesFromElements(<Route path="/" element={<Home />} />));

    prefetchRota('/');
    prefetchRota('/');
    expect(carregarHome).toHaveBeenCalledTimes(1);
    expect(junto).toHaveBeenCalledTimes(1);
    expect(carregarDash).toHaveBeenCalledTimes(1);

    render(<Suspense fallback={null}><Dash /></Suspense>);
    expect(await screen.findByText('cockpit')).toBeTruthy();
    expect(carregarDash).toHaveBeenCalledTimes(2);
    expect(recarregar).not.toHaveBeenCalled();
  });

  it('junto que devolve null (sem dica) só baixa a rota', () => {
    const carregarHome = vi.fn(pagina('home'));
    const Home = lazyRota(carregarHome, { prefetchJunto: () => null });
    registrarRotas(createRoutesFromElements(<Route path="/" element={<Home />} />));

    prefetchRota('/');
    expect(carregarHome).toHaveBeenCalledTimes(1);
  });

  it('junto que lança é engolido: a rota continua pré-carregada e o boot não quebra', () => {
    const carregarHome = vi.fn(pagina('home'));
    const Home = lazyRota(carregarHome, {
      prefetchJunto: () => {
        throw new Error('storage quebrado');
      },
    });
    registrarRotas(createRoutesFromElements(<Route path="/" element={<Home />} />));

    expect(() => prefetchRota('/')).not.toThrow();
    expect(carregarHome).toHaveBeenCalledTimes(1);
  });

  it('dica errada cujo chunk falha e nunca renderiza: não recarrega, e a rota renderiza', async () => {
    const carregarDash = vi.fn(falhaComoVite);
    lazyRota(carregarDash);
    const Home = lazyRota(pagina('home'), { prefetchJunto: () => carregarDash });
    registrarRotas(createRoutesFromElements(<Route path="/" element={<Home />} />));

    prefetchRota('/');
    await esvaziar();
    expect(carregarDash).toHaveBeenCalledTimes(1);

    render(<Suspense fallback={null}><Home /></Suspense>);
    expect(await screen.findByText('home')).toBeTruthy();
    await esvaziar();
    expect(recarregar).not.toHaveBeenCalled();
  });

  it('o junto que falhou e DEPOIS renderiza recarrega 1× (o mesmo contrato da rota)', async () => {
    const carregarDash = vi.fn(falhaComoVite);
    const Dash = lazyRota(carregarDash);
    const Home = lazyRota(pagina('home'), { prefetchJunto: () => carregarDash });
    registrarRotas(createRoutesFromElements(<Route path="/" element={<Home />} />));

    prefetchRota('/');
    await esvaziar();
    expect(recarregar).not.toHaveBeenCalled();

    render(<Suspense fallback={<p>carregando</p>}><Dash /></Suspense>);
    await esvaziar();
    expect(recarregar).toHaveBeenCalledTimes(1);
    expect(carregarDash).toHaveBeenCalledTimes(1);
  });

  it('render do junto com o prefetch dele em voo espera o desfecho', async () => {
    // uma promise só, como o módulo em cache do navegador
    let soltar: () => void = () => {};
    const modulo = new Promise<{ default: () => JSX.Element }>((ok) => {
      soltar = () => ok({ default: () => <p>cockpit</p> });
    });
    const carregarDash = vi.fn(() => modulo);
    const Dash = lazyRota(carregarDash);
    const Home = lazyRota(pagina('home'), { prefetchJunto: () => carregarDash });
    registrarRotas(createRoutesFromElements(<Route path="/" element={<Home />} />));

    prefetchRota('/');
    render(<Suspense fallback={<p>carregando</p>}><Dash /></Suspense>);
    await esvaziar();
    expect(carregarDash).toHaveBeenCalledTimes(1);
    expect(screen.getByText('carregando')).toBeTruthy();

    await act(async () => soltar());
    expect(await screen.findByText('cockpit')).toBeTruthy();
    expect(carregarDash).toHaveBeenCalledTimes(2);
    expect(recarregar).not.toHaveBeenCalled();
  });

  it('offline: nem a rota nem o junto baixam', () => {
    const online = vi.spyOn(navigator, 'onLine', 'get').mockReturnValue(false);
    const junto = vi.fn(() => null);
    const carregarHome = vi.fn(pagina('home'));
    const Home = lazyRota(carregarHome, { prefetchJunto: junto });
    registrarRotas(createRoutesFromElements(<Route path="/" element={<Home />} />));

    prefetchRota('/');
    expect(carregarHome).not.toHaveBeenCalled();
    expect(junto).not.toHaveBeenCalled();
    online.mockRestore();
  });
});

describe('redirects estáticos (F1): entrada por <Navigate> pré-carrega o destino', () => {
  it('segue o `to` absoluto (com query) e corta ciclo', () => {
    const novo = vi.fn(pagina('novo'));
    const Novo = lazyRota(novo);
    registrarRotas(
      createRoutesFromElements(
        <>
          <Route path="/velho" element={<Navigate to="/meio" replace />} />
          <Route path="/meio" element={<Navigate to="/novo?tab=x" replace />} />
          <Route path="/novo" element={<Novo />} />
          <Route path="/ciclo-a" element={<Navigate to="/ciclo-b" replace />} />
          <Route path="/ciclo-b" element={<Navigate to="/ciclo-a" replace />} />
        </>,
      ),
    );
    prefetchRota('/velho');
    expect(novo).toHaveBeenCalledTimes(1);
    expect(() => prefetchRota('/ciclo-a')).not.toThrow();
  });

  it('o teto de saltos vale: 3 redirects pré-carregam, 4 não', () => {
    // O ciclo sozinho não prova o teto: o decodePath do react-router engole o RangeError
    // do estouro de pilha. Quem prova é o alvo além do teto ficar sem prefetch.
    const tres = vi.fn(pagina('tres'));
    const quatro = vi.fn(pagina('quatro'));
    const [Tres, Quatro] = [tres, quatro].map((c) => lazyRota(c));
    registrarRotas(
      createRoutesFromElements(
        <>
          <Route path="/s1" element={<Navigate to="/s2" />} />
          <Route path="/s2" element={<Navigate to="/s3" />} />
          <Route path="/s3" element={<Navigate to="/alvo-tres" />} />
          <Route path="/alvo-tres" element={<Tres />} />
          <Route path="/q1" element={<Navigate to="/q2" />} />
          <Route path="/q2" element={<Navigate to="/q3" />} />
          <Route path="/q3" element={<Navigate to="/q4" />} />
          <Route path="/q4" element={<Navigate to="/alvo-quatro" />} />
          <Route path="/alvo-quatro" element={<Quatro />} />
        </>,
      ),
    );
    prefetchRota('/s1');
    prefetchRota('/q1');
    expect(tres).toHaveBeenCalledTimes(1);
    expect(quatro).not.toHaveBeenCalled();
  });
});

describe('autorização intacta (F1): baixar antes do auth sim, renderizar não', () => {
  it('a rota protegida não renderiza a página enquanto o auth carrega, mesmo com o chunk pronto', async () => {
    const carregar = vi.fn(pagina('conteudo-protegido'));
    const Home = lazyRota(carregar);
    const arvore = (
      <Route element={<ProtectedRoute><Outlet /></ProtectedRoute>}>
        <Route index element={<Home />} />
      </Route>
    );
    registrarRotas(createRoutesFromElements(arvore));
    prefetchRota('/');
    await esvaziar();
    expect(carregar).toHaveBeenCalledTimes(1);

    render(
      <MemoryRouter initialEntries={['/']}>
        <Suspense fallback={null}><Routes>{arvore}</Routes></Suspense>
      </MemoryRouter>,
    );
    await esvaziar();
    expect(screen.queryByText('conteudo-protegido')).toBeNull();
    expect(carregar).toHaveBeenCalledTimes(1);
  });

  it('com auth resolvido e aprovado, a página renderiza', async () => {
    const Home = lazyRota(pagina('conteudo-protegido'));
    auth.estado = { ...auth.estado, loading: false, user: { id: 'u' }, isApproved: true };
    render(
      <MemoryRouter initialEntries={['/']}>
        <Suspense fallback={null}>
          <Routes>
            <Route element={<ProtectedRoute><Outlet /></ProtectedRoute>}>
              <Route index element={<Home />} />
            </Route>
          </Routes>
        </Suspense>
      </MemoryRouter>,
    );
    expect(await screen.findByText('conteudo-protegido')).toBeTruthy();
  });
});

describe('usePrefetchRota (F5): intenção de ponteiro e foco', () => {
  function Item({ caminho }: { caminho: string }) {
    return <button {...usePrefetchRota(caminho)}>ir</button>;
  }

  it('apontar e sair antes do atraso não baixa; ficar baixa; focar baixa na hora', () => {
    vi.useFakeTimers();
    const a = vi.fn(pagina('a'));
    const b = vi.fn(pagina('b'));
    const [A, B] = [a, b].map((c) => lazyRota(c));
    registrarRotas(createRoutesFromElements(<><Route path="/a" element={<A />} /><Route path="/b" element={<B />} /></>));
    render(<><Item caminho="/a" /><Item caminho="/b" /></>);
    const [botaoA, botaoB] = screen.getAllByRole('button');

    fireEvent.pointerEnter(botaoA);
    vi.advanceTimersByTime(ATRASO_INTENCAO_MS - 1);
    fireEvent.pointerLeave(botaoA);
    vi.advanceTimersByTime(ATRASO_INTENCAO_MS);
    expect(a).not.toHaveBeenCalled();

    fireEvent.pointerEnter(botaoA);
    vi.advanceTimersByTime(ATRASO_INTENCAO_MS);
    expect(a).toHaveBeenCalledTimes(1);

    fireEvent.focus(botaoB);
    expect(b).toHaveBeenCalledTimes(1);
  });

  it('offline não dispara prefetch (falha de rede não envenena a navegação real)', () => {
    const carregar = vi.fn(pagina('a'));
    const A = lazyRota(carregar);
    registrarRotas(createRoutesFromElements(<Route path="/a" element={<A />} />));
    const onLine = vi.spyOn(navigator, 'onLine', 'get').mockReturnValue(false);
    prefetchRota('/a');
    expect(carregar).not.toHaveBeenCalled();
    onLine.mockRestore();
    prefetchRota('/a');
    expect(carregar).toHaveBeenCalledTimes(1);
  });
});

describe('guarda anti-loop sobrevive ao boot (Safari recarregando sem fim, 2026-11-22)', () => {
  const falhaDeChunk = () => {
    const erro = new TypeError('Failed to fetch dynamically imported module');
    window.dispatchEvent(Object.assign(new Event('vite:preloadError', { cancelable: true }), { payload: erro }));
  };

  it('falha persistente: recarrega 1× e, no boot seguinte, a 2ª falha NÃO recarrega', async () => {
    vi.useFakeTimers();
    const recarregar = vi.fn();
    const desinstalar = instalarRecuperacaoDeChunk(recarregar);
    // 1º carregamento: o boot arma a liberação e o chunk falha logo em seguida.
    liberarGuardasQuandoEstavel();
    falhaDeChunk();
    await vi.advanceTimersByTimeAsync(1);
    expect(recarregar).toHaveBeenCalledTimes(1);
    // 2º carregamento (mesma aba: sessionStorage persiste): boot de novo + mesma falha.
    liberarGuardasQuandoEstavel();
    falhaDeChunk();
    await vi.advanceTimersByTimeAsync(1);
    expect(recarregar).toHaveBeenCalledTimes(1);
    desinstalar();
  });

  it('app estável pelo prazo: a guarda é liberada e uma falha POSTERIOR volta a recuperar', async () => {
    vi.useFakeTimers();
    const recarregar = vi.fn();
    const desinstalar = instalarRecuperacaoDeChunk(recarregar);
    sessionStorage.setItem('__preload_error_reloaded__', '1');
    sessionStorage.setItem('__boot_recovery_attempted__', '1');
    liberarGuardasQuandoEstavel();
    await vi.advanceTimersByTimeAsync(PRAZO_APP_ESTAVEL_MS - 1);
    expect(sessionStorage.getItem('__preload_error_reloaded__')).toBe('1');
    await vi.advanceTimersByTimeAsync(1);
    expect(sessionStorage.getItem('__preload_error_reloaded__')).toBeNull();
    expect(sessionStorage.getItem('__boot_recovery_attempted__')).toBeNull();
    falhaDeChunk();
    await vi.advanceTimersByTimeAsync(1);
    expect(recarregar).toHaveBeenCalledTimes(1);
    desinstalar();
  });

  it('sessionStorage que lança: NÃO recarrega (sem guarda, seria recarga sem fim)', async () => {
    vi.useFakeTimers();
    const recarregar = vi.fn();
    const desinstalar = instalarRecuperacaoDeChunk(recarregar);
    // Como o Safari com armazenamento bloqueado: o próprio acesso a `sessionStorage` lança.
    const original = Object.getOwnPropertyDescriptor(window, 'sessionStorage')!;
    Object.defineProperty(window, 'sessionStorage', {
      configurable: true,
      get() {
        throw new DOMException('The operation is insecure.', 'SecurityError');
      },
    });
    try {
      falhaDeChunk();
      falhaDeChunk();
      await vi.advanceTimersByTimeAsync(1);
      expect(recarregar).not.toHaveBeenCalled();
    } finally {
      Object.defineProperty(window, 'sessionStorage', original);
      desinstalar();
    }
  });

  it('import opcional (analytics) que falha não recarrega; falha de chunk real ainda recarrega 1×', async () => {
    vi.useFakeTimers();
    const recarregar = vi.fn();
    const desinstalar = instalarRecuperacaoDeChunk(recarregar);
    // Como o preload do Vite: dispara o evento e rejeita com o MESMO erro; o `.catch` marca.
    const erroPosthog = new TypeError('Importing a module script failed.');
    window.dispatchEvent(Object.assign(new Event('vite:preloadError', { cancelable: true }), { payload: erroPosthog }));
    await Promise.reject(erroPosthog).catch((e: unknown) => marcarFalhaDeImportOpcional(e));
    await vi.advanceTimersByTimeAsync(1);
    expect(recarregar).not.toHaveBeenCalled();
    falhaDeChunk();
    await vi.advanceTimersByTimeAsync(1);
    expect(recarregar).toHaveBeenCalledTimes(1);
    desinstalar();
  });

  it('analytics.ts marca a falha do import do posthog como opcional', () => {
    const src = readFileSync('src/lib/analytics.ts', 'utf8');
    expect(src).toMatch(/\.catch\(\(e\) => \{\s*marcarFalhaDeImportOpcional\(e\);/);
  });

  it('main.tsx não apaga a guarda na hora do boot', () => {
    const main = readFileSync('src/main.tsx', 'utf8');
    expect(main).not.toContain('sessionStorage.removeItem("__preload_error_reloaded__")');
    expect(main).toContain('liberarGuardasQuandoEstavel();');
  });
});

describe('prefetchComponente (abas do Mercado)', () => {
  it('chama o carregador do lazyRota uma vez só; objeto desconhecido é ignorado', () => {
    const carregar = vi.fn(async () => ({ default: () => null }));
    const Aba = lazyRota(carregar);
    prefetchComponente({});
    expect(carregar).not.toHaveBeenCalled();
    prefetchComponente(Aba);
    prefetchComponente(Aba);
    expect(carregar).toHaveBeenCalledTimes(1);
  });

  it('chunk que falha na pré-carga não recarrega a página', async () => {
    const recarregar = vi.fn();
    const parar = instalarRecuperacaoDeChunk(recarregar);
    const erro = new Error('chunk ausente');
    prefetchComponente(lazyRota(() => Promise.reject(erro)));
    window.dispatchEvent(Object.assign(new Event('vite:preloadError'), { payload: erro }));
    await new Promise((r) => setTimeout(r, 10));
    expect(recarregar).not.toHaveBeenCalled();
    parar();
  });
});
