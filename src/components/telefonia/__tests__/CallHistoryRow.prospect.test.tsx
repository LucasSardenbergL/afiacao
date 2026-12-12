import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { MemoryRouter } from 'react-router-dom';

vi.mock('@/lib/call-log/sensor-historico', () => ({ registrarReligarClicado: vi.fn() }));
import { CallHistoryRow } from '../CallHistoryRow';
import type { CallLogRow } from '@/types/call-log';
import type { NomeResolvido } from '@/lib/call-log/nome-historico';

const base: CallLogRow = {
  id: 'r1', farmer_id: 'u1', direction: 'inbound', status: 'missed', provider: 'nvoip_sip',
  provider_call_id: null, sip_call_id: 's1', customer_user_id: null, matched_contact_id: null,
  match_confidence: 'none', display_name: null, phone_normalized: '37999878190', phone_raw: '37999878190',
  caller_id_used: null, recorded: false, started_at: '2026-05-31T21:11:15Z', answered_at: null,
  ended_at: null, duration_seconds: 0, acknowledged_at: null, source: 'app', source_payload: null,
  last_synced_at: null, farmer_call_id: null, prospect_id: null, created_at: '2026-05-31T21:11:15Z',
};
const nome = (fonte: NomeResolvido['fonte']): NomeResolvido =>
  ({ rotulo: 'x', fonte, customerUserId: null, paraDiscagem: '', semDono: true });

const montar = (row: CallLogRow, n: NomeResolvido, onCadastrarProspect?: (r: CallLogRow) => void) =>
  render(<MemoryRouter><CallHistoryRow row={row} nome={n} onCallBack={vi.fn()} onCadastrarProspect={onCadastrarProspect} /></MemoryRouter>);

describe('CallHistoryRow — botão "cadastrar prospect" (3.5)', () => {
  it('número desconhecido, linha própria → mostra e chama com a linha', () => {
    const cb = vi.fn();
    montar(base, nome('desconhecido'), cb);
    fireEvent.click(screen.getByRole('button', { name: 'cadastrar prospect' }));
    expect(cb).toHaveBeenCalledWith(base);
  });

  it('sem o handler (lente ou linha de outra vendedora) → não mostra', () => {
    montar(base, nome('desconhecido'));
    expect(screen.queryByRole('button', { name: 'cadastrar prospect' })).toBeNull();
  });

  it('ambíguo → não mostra (o caminho é associar)', () => {
    montar(base, nome('ambiguo'), vi.fn());
    expect(screen.queryByRole('button', { name: 'cadastrar prospect' })).toBeNull();
  });

  it('linha expurgada (sem número) → não mostra', () => {
    montar({ ...base, phone_normalized: null, phone_raw: null }, nome('desconhecido'), vi.fn());
    expect(screen.queryByRole('button', { name: 'cadastrar prospect' })).toBeNull();
  });
});
