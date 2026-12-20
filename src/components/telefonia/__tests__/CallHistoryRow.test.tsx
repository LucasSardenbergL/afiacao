import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';

const { sensor } = vi.hoisted(() => ({ sensor: vi.fn() }));
vi.mock('@/lib/call-log/sensor-historico', () => ({ registrarReligarClicado: sensor }));
import { CallHistoryRow, rotuloStatus, formatarDuracao } from '../CallHistoryRow';
import type { CallLogRow } from '@/types/call-log';
import type { NomeResolvido } from '@/lib/call-log/nome-historico';

const base: CallLogRow = {
  id: 'r1', farmer_id: 'u1', direction: 'outbound', status: 'ended', provider: 'nvoip_sip',
  provider_call_id: null, sip_call_id: 's1', customer_user_id: null, matched_contact_id: null,
  match_confidence: 'none', display_name: null, phone_normalized: '37999878190', phone_raw: '37999878190',
  caller_id_used: null, recorded: false, started_at: '2026-05-31T21:11:15Z', answered_at: null,
  ended_at: null, duration_seconds: 75, acknowledged_at: null, source: 'app', source_payload: null,
  last_synced_at: null, farmer_call_id: null, created_at: '2026-05-31T21:11:15Z',
};

describe('rotuloStatus — direção importa', () => {
  it('ligação feita não atendida → "não atendida" (não "perdida")', () => {
    expect(rotuloStatus({ direction: 'outbound', status: 'missed' })).toBe('não atendida');
  });
  it('ligação recebida não atendida → "perdida"', () => {
    expect(rotuloStatus({ direction: 'inbound', status: 'missed' })).toBe('perdida');
  });
  it('demais status seguem o rótulo comum', () => {
    expect(rotuloStatus({ direction: 'outbound', status: 'ended' })).toBe('encerrada');
  });
});

describe('formatarDuracao — ausente ≠ zero', () => {
  it('null → "—"', () => expect(formatarDuracao(null)).toBe('—'));
  it('0 → "0s"', () => expect(formatarDuracao(0)).toBe('0s'));
  it('75 → "1min 15s"', () => expect(formatarDuracao(75)).toBe('1min 15s'));
  it('3600 → "60min 0s"', () => expect(formatarDuracao(3600)).toBe('60min 0s'));
});

describe('CallHistoryRow', () => {
  const montar = (row: CallLogRow, onCallBack = vi.fn()) =>
    render(<MemoryRouter><CallHistoryRow row={row} onCallBack={onCallBack} /></MemoryRouter>);

  it('ligação encerrada mostra a duração', () => {
    montar(base);
    expect(screen.getByText(/1min 15s/)).toBeTruthy();
  });

  it('A9: com farmer_call_id a linha mostra que a conversa foi registrada', () => {
    montar({ ...base, farmer_call_id: 'fc-1' });
    expect(screen.getByRole('img', { name: 'Conversa registrada' })).toBeTruthy();
  });

  it('A9: sem farmer_call_id não inventa registro de conversa', () => {
    montar(base);
    expect(screen.queryByTestId('vinculo-conversa')).toBeNull();
  });

  it('ligação não atendida NÃO mostra duração (não fabrica 0s)', () => {
    montar({ ...base, status: 'missed', duration_seconds: 0 });
    expect(screen.queryByText(/0s/)).toBeNull();
    expect(screen.getByText('não atendida')).toBeTruthy();
  });

  it('religar de número sem nome não manda "Desconhecido" como nome', () => {
    const onCallBack = vi.fn();
    montar(base, onCallBack);
    fireEvent.click(screen.getByRole('button', { name: /religar/i }));
    expect(onCallBack).toHaveBeenCalledWith('37999878190', '');
  });

  const resolvido = (p: Partial<NomeResolvido>): NomeResolvido => ({
    rotulo: 'Marcenaria Um', fonte: 'cliente', customerUserId: 'c1', paraDiscagem: 'Marcenaria Um', semDono: true, ...p,
  });

  it('nome resolvido na leitura substitui o "Desconhecido" e vai para o religar', () => {
    const onCallBack = vi.fn();
    render(<MemoryRouter><CallHistoryRow row={base} nome={resolvido({})} onCallBack={onCallBack} /></MemoryRouter>);
    expect(screen.getByText('Marcenaria Um')).toBeTruthy();
    expect(screen.queryByText('Desconhecido')).toBeNull();
    expect(screen.getByRole('button', { name: /ver cliente/i })).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /religar/i }));
    expect(onCallBack).toHaveBeenCalledWith('37999878190', 'Marcenaria Um');
    expect(sensor).toHaveBeenCalledWith('r1', 'outbound', true);
  });

  it('número sem dono identificado + onAssociar → botão "associar" chama com a linha', () => {
    const onAssociar = vi.fn();
    render(<MemoryRouter><CallHistoryRow row={base} onCallBack={vi.fn()} onAssociar={onAssociar}
      nome={resolvido({ rotulo: 'Desconhecido', fonte: 'desconhecido', customerUserId: null, paraDiscagem: '' })} /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: /associar/i }));
    expect(onAssociar).toHaveBeenCalledWith(base);
  });

  it('dono já identificado, carregando, ou sem onAssociar (lente/time) → sem "associar"', () => {
    const { rerender } = render(<MemoryRouter><CallHistoryRow row={base} onCallBack={vi.fn()} onAssociar={vi.fn()} nome={resolvido({})} /></MemoryRouter>);
    expect(screen.queryByRole('button', { name: /associar/i })).toBeNull();
    rerender(<MemoryRouter><CallHistoryRow row={base} onCallBack={vi.fn()} onAssociar={vi.fn()}
      nome={resolvido({ rotulo: 'Identificando…', fonte: 'carregando', customerUserId: null })} /></MemoryRouter>);
    expect(screen.queryByRole('button', { name: /associar/i })).toBeNull();
    rerender(<MemoryRouter><CallHistoryRow row={base} onCallBack={vi.fn()}
      nome={resolvido({ rotulo: 'Desconhecido', fonte: 'desconhecido', customerUserId: null })} /></MemoryRouter>);
    expect(screen.queryByRole('button', { name: /associar/i })).toBeNull();
  });

  it('falha ao consultar o dono → "Não identificado", nunca "Desconhecido"', () => {
    render(<MemoryRouter><CallHistoryRow row={base} onCallBack={vi.fn()}
      nome={resolvido({ rotulo: 'Não identificado', fonte: 'erro', customerUserId: null, paraDiscagem: '' })} /></MemoryRouter>);
    expect(screen.getByText('Não identificado')).toBeTruthy();
    expect(screen.queryByText('Desconhecido')).toBeNull();
  });

  it('linha expurgada pela retenção (sem número) → sem "religar", mostra "sem número"', () => {
    montar({ ...base, phone_raw: null, phone_normalized: null });
    expect(screen.queryByRole('button', { name: /religar/i })).toBeNull();
    expect(screen.getByText('sem número')).toBeTruthy();
  });
});

describe('Fase 5.4 (E6) — o histórico mostra o resultado comercial', () => {
  const renderLinha = (row: CallLogRow) => render(<MemoryRouter><CallHistoryRow row={row} onCallBack={() => {}} /></MemoryRouter>);

  it('resultado gravado → mostra o rótulo do vocabulário único ("Vendeu")', () => {
    renderLinha({ ...base, resultado_comercial: 'venda_realizada', resultado_registrado_em: '2026-12-13T10:00:00Z' });
    expect(screen.getByText('Vendeu')).toBeTruthy();
  });

  it('valor desconhecido de outro writer volta CRU (nunca escondido)', () => {
    renderLinha({ ...base, resultado_comercial: 'valor_novo', resultado_registrado_em: '2026-12-13T10:00:00Z' });
    expect(screen.getByText('valor_novo')).toBeTruthy();
  });

  it('controle: sem resultado → nenhum rótulo de desfecho', () => {
    renderLinha({ ...base, resultado_comercial: null, resultado_registrado_em: null });
    expect(screen.queryByText('Vendeu')).toBeNull();
    expect(screen.queryByTestId('resultado-comercial-historico')).toBeNull();
  });
});
