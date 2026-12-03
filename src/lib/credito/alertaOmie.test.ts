import { describe, expect, it } from 'vitest';
import { lerClientesAlerta, lerPainelOmie, num, rotuloEnvio, taxa, verificacaoParada } from './alertaOmie';

const painelOk = {
  amarelo: { pvs: 3, grupos: 2, valor_brl: '1234.50' },
  vermelho: [
    {
      episodio_id: 'e1', grupo_user_id: 'g1', nome: 'Cliente A', aberto_em: '2026-12-02T10:00:00Z',
      pvs: 2, valor_brl: 500, vencido_brl: null, envio_status: 'sem_canal', envio_destino: 'vendedor',
      motivo_sem_canal: 'sem_assinatura_push', enfileirado_em: null, envio_aberto_em: null,
    },
    { episodio_id: null, grupo_user_id: 'g2' },
  ],
  sensor: { episodios: 1, envios_emitidos: 0, envios_sem_canal: 1 },
  resumo: null,
  rodada: { iniciado_em: '2026-12-02T10:07:00Z', terminado_em: '2026-12-02T10:07:01Z', status: 'ok', erros: 0 },
};

describe('num — ausente ≠ zero', () => {
  it('número e string numérica viram número', () => {
    expect(num(0)).toBe(0);
    expect(num('1234.50')).toBe(1234.5);
  });
  it('ausente, vazio, NaN e lixo viram null, nunca 0', () => {
    expect(num(undefined)).toBeNull();
    expect(num(null)).toBeNull();
    expect(num('')).toBeNull();
    expect(num('abc')).toBeNull();
    expect(num(Number.NaN)).toBeNull();
  });
});

describe('lerPainelOmie', () => {
  it('lê o formato do servidor e descarta episódio sem id', () => {
    const p = lerPainelOmie(painelOk);
    expect(p).not.toBeNull();
    expect(p?.amarelo).toEqual({ pvs: 3, grupos: 2, valor_brl: 1234.5 });
    expect(p?.vermelho).toHaveLength(1);
    expect(p?.vermelho[0].vencido_brl).toBeNull();
    expect(p?.vermelho[0].envio_status).toBe('sem_canal');
  });
  it('contador do sensor ausente fica null (não vira 0)', () => {
    expect(lerPainelOmie(painelOk)?.sensor.envios_abertos).toBeNull();
    expect(lerPainelOmie(painelOk)?.sensor.envios_emitidos).toBe(0);
  });
  it('total de raízes 🔴 vem do servidor; ausente fica null (não vira o tamanho da lista)', () => {
    expect(lerPainelOmie({ ...painelOk, vermelho_total: 51 })?.vermelho_total).toBe(51);
    expect(lerPainelOmie(painelOk)?.vermelho_total).toBeNull();
  });
  it('formato irreconhecível → null', () => {
    expect(lerPainelOmie(null)).toBeNull();
    expect(lerPainelOmie({ amarelo: {}, sensor: {} })).toBeNull();
    expect(lerPainelOmie([])).toBeNull();
  });
  it('status de envio desconhecido não é aceito', () => {
    const p = lerPainelOmie({ ...painelOk, vermelho: [{ ...painelOk.vermelho[0], envio_status: 'enviado' }] });
    expect(p?.vermelho[0].envio_status).toBeNull();
  });
});

describe('lerClientesAlerta', () => {
  it('lê a lista do lote e ignora item sem grupo', () => {
    expect(lerClientesAlerta([{ grupo_user_id: 'g1', nome: 'A', episodio_aberto: true, pvs: 1, valor_brl: 300 }, {}]))
      .toEqual([{ grupo_user_id: 'g1', nome: 'A', episodio_aberto: true, pvs: 1, valor_brl: 300, vencido_brl: null, atual: null }]);
  });
  it('distingue foto do aviso (atual=false) de valores de hoje', () => {
    expect(lerClientesAlerta([{ grupo_user_id: 'g1', atual: false }])?.[0].atual).toBe(false);
    expect(lerClientesAlerta([{ grupo_user_id: 'g1', atual: true }])?.[0].atual).toBe(true);
  });
  it('não-lista → null', () => {
    expect(lerClientesAlerta({})).toBeNull();
  });
});

describe('rotuloEnvio', () => {
  it('distingue avisado aberto, não aberto e sem canal', () => {
    expect(rotuloEnvio({ envio_status: 'enfileirado', envio_destino: 'vendedor', motivo_sem_canal: null, envio_aberto_em: 'x' }))
      .toBe('avisado (vendedor da carteira) · aberto');
    expect(rotuloEnvio({ envio_status: 'enfileirado', envio_destino: 'founder_sem_vendedor', motivo_sem_canal: null, envio_aberto_em: null }))
      .toBe('avisado (você (sem vendedor na carteira)) · não aberto');
    expect(rotuloEnvio({ envio_status: 'sem_canal', envio_destino: 'vendedor', motivo_sem_canal: 'sem_assinatura_push', envio_aberto_em: null }))
      .toBe('não avisado: destinatário sem notificação ativada');
    expect(rotuloEnvio({ envio_status: null, envio_destino: null, motivo_sem_canal: null, envio_aberto_em: null }))
      .toBe('sem aviso registrado');
  });
});

describe('taxa', () => {
  it('denominador zero ou ausente → null', () => {
    expect(taxa(0, 0)).toBeNull();
    expect(taxa(1, null)).toBeNull();
    expect(taxa(null, 3)).toBeNull();
    expect(taxa(1, 4)).toBe(0.25);
  });
});

describe('verificacaoParada', () => {
  const agora = new Date('2026-12-02T12:00:00Z');
  it('sem rodada ou rodada sem fim ⇒ parada', () => {
    expect(verificacaoParada(null, agora)).toBe(true);
    expect(verificacaoParada({ terminado_em: null }, agora)).toBe(true);
  });
  it('terminou há 20 min ⇒ ok; há 2 h ⇒ parada', () => {
    expect(verificacaoParada({ terminado_em: '2026-12-02T11:40:00Z' }, agora)).toBe(false);
    expect(verificacaoParada({ terminado_em: '2026-12-02T10:00:00Z' }, agora)).toBe(true);
  });
});
