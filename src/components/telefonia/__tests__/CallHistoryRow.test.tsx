import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';
import { CallHistoryRow, rotuloStatus, formatarDuracao } from '../CallHistoryRow';
import type { CallLogRow } from '@/types/call-log';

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
});
