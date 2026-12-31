// PortalDrawer:
//  (a) a captura do portal é assinada SOB DEMANDA (path novo ou URL legada → só o path é aproveitado);
//      a URL legada de 30 dias nunca vai para o DOM;
//  (b) conciliar / cancelar / forçar reenvio são do master — funcionário vê o drawer, sem os botões.
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import type { PedidoSugerido } from '../types';

const auth: { isMaster?: boolean; user: { id: string } } = { isMaster: true, user: { id: 'u1' } };
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => auth }));

const createSignedUrl = vi.fn();
const storageFrom = vi.fn((_bucket: string) => ({ createSignedUrl }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: {
    storage: { from: (b: string) => storageFrom(b) },
    from: vi.fn(),
    rpc: vi.fn(),
    functions: { invoke: vi.fn() },
  },
}));
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), info: vi.fn() } }));
vi.mock('../CancelarModal', () => ({ CancelarModal: () => null }));

import { PortalDrawer } from '../PortalDrawer';

const HOST = 'abcd1234.supabase.co';
const LEGADA = `https://${HOST}/storage/v1/object/sign/portal_screenshots/pedido_9_1700000000000.png?token=TOKEN_DE_30_DIAS`;
const ASSINADA = `https://${HOST}/storage/v1/object/sign/portal_screenshots/x.png?token=CURTO`;

const ped = (over: Partial<PedidoSugerido>) =>
  ({
    id: 9, fornecedor_nome: 'RENNER SAYERLACK', status: 'aprovado_aguardando_disparo',
    status_envio_portal: 'sucesso_portal', portal_protocolo: '123456', enviado_portal_em: null,
    portal_tentativas: 1, portal_proximo_retry_em: null, portal_erro: null, portal_resposta: null,
    portal_screenshot_url: null,
    ...over,
  }) as unknown as PedidoSugerido;

function abrir(pedido: PedidoSugerido, open = true) {
  const qc = new QueryClient({ defaultOptions: { queries: { retry: false, gcTime: 0 } } });
  return render(
    <QueryClientProvider client={qc}>
      <PortalDrawer pedido={pedido} open={open} onOpenChange={() => {}} />
    </QueryClientProvider>,
  );
}

beforeEach(() => {
  auth.isMaster = true;
  createSignedUrl.mockReset().mockResolvedValue({ data: { signedUrl: ASSINADA }, error: null });
  storageFrom.mockClear();
  vi.stubEnv('VITE_SUPABASE_URL', `https://${HOST}`);
});
afterEach(() => vi.unstubAllEnvs());

describe('PortalDrawer — captura do portal assinada sob demanda', () => {
  it('formato novo (PATH): assina no bucket portal_screenshots com prazo curto e mostra a imagem', async () => {
    abrir(ped({ portal_screenshot_url: 'pedido_9_1766400000000.png' }));
    const img = (await screen.findByAltText('Confirmação do portal')) as HTMLImageElement;
    expect(storageFrom).toHaveBeenCalledWith('portal_screenshots');
    expect(createSignedUrl).toHaveBeenCalledTimes(1);
    const [path, validade] = createSignedUrl.mock.calls[0];
    expect(path).toBe('pedido_9_1766400000000.png');
    expect(validade).toBeGreaterThan(0);
    expect(validade).toBeLessThanOrEqual(600);
    expect(img.getAttribute('src')).toBe(ASSINADA);
    expect(img.closest('a')?.getAttribute('href')).toBe(ASSINADA);
  });

  it('formato legado (URL de 30 dias): reassina pelo PATH e a URL legada não aparece no DOM', async () => {
    abrir(ped({ portal_screenshot_url: LEGADA }));
    await screen.findByAltText('Confirmação do portal');
    expect(createSignedUrl.mock.calls[0][0]).toBe('pedido_9_1700000000000.png');
    expect(document.body.innerHTML).not.toContain('TOKEN_DE_30_DIAS');
  });

  it.each([
    ['URL de outro host', 'https://evil.example.com/storage/v1/object/sign/portal_screenshots/p.png?token=TOKEN_DE_30_DIAS'],
    ['outro bucket', `https://${HOST}/storage/v1/object/sign/promocoes/p.png?token=TOKEN_DE_30_DIAS`],
    ['lixo', 'javascript:alert(1)'],
  ])('valor irreconhecível (%s): "Captura indisponível", sem assinar e sem usar o valor', async (_n, valor) => {
    abrir(ped({ portal_screenshot_url: valor }));
    expect(await screen.findByText('Captura indisponível.')).toBeTruthy();
    expect(createSignedUrl).not.toHaveBeenCalled();
    expect(screen.queryByAltText('Confirmação do portal')).toBeNull();
    expect(document.body.innerHTML).not.toContain('TOKEN_DE_30_DIAS');
    expect(document.body.innerHTML).not.toContain('javascript:');
  });

  it('erro de assinatura: "Captura indisponível" — nunca cai na URL legada', async () => {
    createSignedUrl.mockResolvedValue({ data: null, error: { message: 'Object not found' } });
    abrir(ped({ portal_screenshot_url: LEGADA }));
    expect(await screen.findByText('Captura indisponível.', {}, { timeout: 4000 })).toBeTruthy();
    expect(document.body.innerHTML).not.toContain('TOKEN_DE_30_DIAS');
    expect(screen.queryByAltText('Confirmação do portal')).toBeNull();
  });

  it('sem captura gravada: a seção nem aparece', () => {
    abrir(ped({ portal_screenshot_url: null }));
    expect(screen.queryByTestId('portal-screenshot')).toBeNull();
    expect(createSignedUrl).not.toHaveBeenCalled();
  });

  it('drawer fechado não assina nada', async () => {
    abrir(ped({ portal_screenshot_url: 'pedido_9_1.png' }), false);
    await new Promise((r) => setTimeout(r, 20));
    expect(createSignedUrl).not.toHaveBeenCalled();
  });
});

describe('PortalDrawer — ações de compra são do master', () => {
  const conciliavel = () => ped({ status_envio_portal: 'indeterminado_requer_conciliacao' });
  const reenviavel = () => ped({ status_envio_portal: 'falha_envio_portal', portal_protocolo: null });
  const recusado = () => ped({ status_envio_portal: 'erro_nao_retentavel', status: 'aprovado_aguardando_disparo' });
  const btn = (nome: RegExp) => screen.queryByRole('button', { name: nome });

  it('com protocolo a fábrica já tem o pedido: nem o master vê Forçar reenvio', async () => {
    abrir(ped({ status_envio_portal: 'falha_envio_portal', portal_protocolo: '123456' }));
    await waitFor(() => expect(screen.getAllByText(/123456/).length).toBeGreaterThan(0));
    expect(btn(/Forçar reenvio ao portal/)).toBeNull();
  });

  it('master: Conciliar, Forçar reenvio e Cancelar aparecem nos estados certos, sem aviso', async () => {
    const a = abrir(conciliavel());
    await waitFor(() => expect(btn(/Conciliar manualmente/)).not.toBeNull());
    expect(screen.queryByTestId('aviso-so-master')).toBeNull();
    a.unmount();

    const b = abrir(reenviavel());
    await waitFor(() => expect(btn(/Forçar reenvio ao portal/)).not.toBeNull());
    b.unmount();

    abrir(recusado());
    await waitFor(() => expect(btn(/Cancelar pedido/)).not.toBeNull());
  });

  it.each([
    ['conciliar', conciliavel, /Conciliar manualmente/],
    ['forçar reenvio', reenviavel, /Forçar reenvio ao portal/],
    ['cancelar por recusa definitiva', recusado, /Cancelar pedido/],
  ] as const)('funcionário: sem botão de %s, com a explicação; continua vendo o drawer', async (_n, fixture, rotulo) => {
    auth.isMaster = false;
    abrir(fixture());
    expect(await screen.findByText('Detalhes do envio ao portal')).toBeTruthy();
    expect(btn(rotulo)).toBeNull();
    expect(screen.getByTestId('aviso-so-master').textContent).toContain('Só o master aprova e dispara compras');
    expect(btn(/Fechar/)).not.toBeNull();
  });

  it('funcionário em estado sem ação pendente: sem aviso (não há botão escondido)', async () => {
    auth.isMaster = false;
    abrir(ped({ status_envio_portal: 'sucesso_portal' }));
    expect(await screen.findByText('Detalhes do envio ao portal')).toBeTruthy();
    expect(screen.queryByTestId('aviso-so-master')).toBeNull();
  });
});
