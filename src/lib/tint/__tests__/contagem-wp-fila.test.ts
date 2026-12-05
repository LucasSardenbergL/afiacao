/**
 * @vitest-environment jsdom
 *
 * `.ts` que toca `localStorage` (a fila offline): o docblock sobrepõe o project `node` só neste arquivo.
 *
 * A prova da fila: a contagem feita offline é reenviada com o MESMO payload (mesmo client_uuid, mesmo
 * contado_em) em toda tentativa — é isso que torna a RPC idempotente e faz o reenvio contar UMA vez.
 */
import { beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('@/lib/analytics', () => ({ track: vi.fn() }));
vi.mock('@/integrations/supabase/client', () => ({ supabase: {} }));

import { enqueue, flush, getQueuedByKind } from '@/lib/offline-queue';
import { KIND_CONTAGEM, KIND_RECARGA, type ContagemPayload, type RecargaPayload } from '@/lib/tint/contagem-wp';
import { registrarContagem, registrarRecarga } from '@/lib/tint/contagem-wp-rpc';

const DONO = 'user-balcao';
const cred = async () => ({ userId: DONO });

const contagem: ContagemPayload = {
  client_uuid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  empresa: 'OBEN',
  contado_em: '2026-12-05T11:00:00.000-03:00',
  itens: [
    {
      tint_corante_id: '11111111-1111-4111-8111-111111111111',
      latas_qt: 2,
      latas_gl: 1,
      sobra_quartos: 1,
      chegou_qt: 0,
      chegou_gl: 0,
      canisters: [{ account: 'oben', store_code: 'M01', altura_mm: 60 }],
    },
  ],
};

const recarga: RecargaPayload = {
  client_uuid: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  empresa: 'OBEN',
  tint_corante_id: '11111111-1111-4111-8111-111111111111',
  account: 'oben',
  store_code: 'M01',
  origem: 'lata_gl',
  latas: 1,
  ml_despejado: 3240,
  registrada_em: '2026-12-05T11:05:00.000-03:00',
};

/** Cliente falso: 1ª chamada cai por rede, as seguintes respondem como a RPC (resultado com o client_uuid). */
function clienteQueCaiUmaVez(resultado: (p: { client_uuid: string }) => Record<string, unknown>) {
  const chamadas: { fn: string; args: Record<string, unknown> }[] = [];
  const cliente = {
    rpc: vi.fn(async (fn: string, args: Record<string, unknown>) => {
      chamadas.push({ fn, args: structuredClone(args) });
      if (chamadas.length === 1) return { data: null, error: { message: 'TypeError: Failed to fetch' } };
      return { data: resultado(args.p_payload as { client_uuid: string }), error: null };
    }),
  };
  return { cliente: cliente as never, chamadas };
}

beforeEach(() => localStorage.clear());

describe('fila offline da contagem/recarga de WP', () => {
  it('contagem: a 1ª tentativa cai por rede, a 2ª sai com o MESMO payload e o item deixa a fila', async () => {
    await enqueue(KIND_CONTAGEM, contagem, DONO);
    const { cliente, chamadas } = clienteQueCaiUmaVez((p) => ({ contagem_id: 'c-1', client_uuid: p.client_uuid, itens: 1 }));
    const handler = async (m: { variables: unknown }) => {
      await registrarContagem(m.variables as ContagemPayload, cliente);
      return true;
    };

    const r1 = await flush(handler, cred);
    expect([r1.success, r1.failed]).toEqual([0, 1]);
    expect(getQueuedByKind(KIND_CONTAGEM, DONO)).toHaveLength(1);

    const r2 = await flush(handler, cred);
    expect([r2.success, r2.failed]).toEqual([1, 0]);
    expect(getQueuedByKind(KIND_CONTAGEM, DONO)).toHaveLength(0);

    expect(chamadas.map((c) => c.fn)).toEqual(['tint_contagem_registrar', 'tint_contagem_registrar']);
    // Mesmo conteúdo byte a byte nas duas tentativas (o md5 da RPC é sobre o jsonb inteiro).
    expect(chamadas[0].args).toEqual({ p_payload: contagem });
    expect(chamadas[1].args).toEqual({ p_payload: contagem });
  });

  it('recarga: idem, mesmo client_uuid no reenvio', async () => {
    await enqueue(KIND_RECARGA, recarga, DONO);
    const { cliente, chamadas } = clienteQueCaiUmaVez((p) => ({ recarga_id: 'r-1', client_uuid: p.client_uuid }));
    const handler = async (m: { variables: unknown }) => {
      await registrarRecarga(m.variables as RecargaPayload, cliente);
      return true;
    };
    await flush(handler, cred);
    await flush(handler, cred);
    expect(chamadas).toHaveLength(2);
    expect(chamadas.map((c) => (c.args.p_payload as RecargaPayload).client_uuid)).toEqual([recarga.client_uuid, recarga.client_uuid]);
    expect(chamadas[1].args).toEqual({ p_payload: recarga });
    expect(getQueuedByKind(KIND_RECARGA, DONO)).toHaveLength(0);
  });

  it('recusa da RPC (SQLSTATE) mantém o item na fila e não finge sucesso', async () => {
    await enqueue(KIND_CONTAGEM, contagem, DONO);
    const cliente = {
      rpc: vi.fn(async () => ({ data: null, error: { code: 'TC001', message: 'leitura fora da faixa' } })),
    } as never;
    const r = await flush(async (m) => {
      await registrarContagem(m.variables as ContagemPayload, cliente);
      return true;
    }, cred);
    expect([r.success, r.failed]).toEqual([0, 1]);
    expect(getQueuedByKind(KIND_CONTAGEM, DONO)).toHaveLength(1);
  });

  it('resposta de outro client_uuid não é aceita como sucesso', async () => {
    const cliente = {
      rpc: vi.fn(async () => ({ data: { contagem_id: 'c-9', client_uuid: 'outro', itens: 1 }, error: null })),
    } as never;
    await expect(registrarContagem(contagem, cliente)).rejects.toThrow('resposta de outro client_uuid');
  });
});
