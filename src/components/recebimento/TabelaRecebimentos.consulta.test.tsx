import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent } from '@testing-library/react';
import { TabelaRecebimentos, type NfeDaLista } from './TabelaRecebimentos';

/**
 * PR 1.4 (Codex código P1.7): a aba Buscar é CONSULTA — nenhuma NF-e oferece Efetivar/Reprocessar
 * (que mandam `acao: "efetivar"`); toda NF-e não efetivada oferece "Já recebida no Omie?" (`reconciliar`).
 * Na lista normal os botões de escrita continuam (controle).
 */
const nf = (status: string): NfeDaLista => ({
  id: `nf-${status}`, numero_nfe: '000123', serie_nfe: '1', razao_social_emitente: 'Fornecedor', cnpj_emitente: '1',
  chave_acesso: '4'.repeat(44), data_emissao: '2026-12-10', valor_total: 10, status, omie_id_receb: 77,
  warehouse_id: 'w', efetivacao_erro: null, divergencia_aceita_em: null, nfe_recebimento_itens: [], cte_associados: [],
});
const STATUS = ['conferido', 'falha_efetivacao', 'efetivacao_parcial', 'pendente'];

function montar(somenteConsulta: boolean) {
  const onEfetivar = vi.fn();
  render(
    <TabelaRecebimentos
      nfes={STATUS.map(nf)} hoje="2026-12-15" efetivando={null} diagnosticando={null}
      onAbrir={() => {}} onEfetivar={onEfetivar} onDiagnosticar={() => {}} somenteConsulta={somenteConsulta}
    />,
  );
  return onEfetivar;
}

describe('TabelaRecebimentos — modo consulta (aba Buscar)', () => {
  it('nenhum Efetivar/Reprocessar; "Já recebida no Omie?" em toda NF-e não efetivada, e ele só reconcilia', () => {
    const onEfetivar = montar(true);
    expect(screen.queryByRole('button', { name: 'Efetivar' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Reprocessar' })).toBeNull();
    const reconciliar = screen.getAllByRole('button', { name: 'Já recebida no Omie?' });
    expect(reconciliar).toHaveLength(STATUS.length);
    for (const b of reconciliar) fireEvent.click(b);
    expect(onEfetivar.mock.calls.map((c) => c[1])).toEqual(STATUS.map(() => 'reconciliar'));
  });

  it('controle: fora do modo consulta, Efetivar e Reprocessar existem e mandam "efetivar"', () => {
    const onEfetivar = montar(false);
    fireEvent.click(screen.getByRole('button', { name: 'Efetivar' }));
    for (const b of screen.getAllByRole('button', { name: 'Reprocessar' })) fireEvent.click(b);
    expect(onEfetivar.mock.calls.map((c) => c[1])).toEqual(['efetivar', 'efetivar', 'efetivar']);
  });

  it('1.5 — na lista normal a NF-e conferido oferece "Já recebida no Omie?" (escrita do app desligada)', () => {
    const onEfetivar = vi.fn();
    render(
      <TabelaRecebimentos
        nfes={[nf('conferido')]} hoje="2026-12-15" efetivando={null} diagnosticando={null}
        onAbrir={() => {}} onEfetivar={onEfetivar} onDiagnosticar={() => {}} somenteConsulta={false}
      />,
    );
    fireEvent.click(screen.getByRole('button', { name: 'Já recebida no Omie?' }));
    expect(onEfetivar).toHaveBeenCalledWith('nf-conferido', 'reconciliar');
  });

  it('1.5-C2b-i P2.6 — motivo de prefixo reservado aparece SEM line-clamp; motivo comum continua cortado', () => {
    const aviso = 'concluir_recebimento: NÃO receba manualmente no Omie — o app pediu a conclusão desta NF; use "Já recebida no Omie?" para confirmar';
    render(
      <TabelaRecebimentos
        nfes={[{ ...nf('efetivacao_parcial'), efetivacao_erro: aviso }, { ...nf('falha_efetivacao'), efetivacao_erro: 'reconsulta: quantidade diverge' }]}
        hoje="2026-12-15" efetivando={null} diagnosticando={null}
        onAbrir={() => {}} onEfetivar={() => {}} onDiagnosticar={() => {}} somenteConsulta={false}
      />,
    );
    const [avisoEl, comumEl] = screen.getAllByTestId('motivo-efetivacao');
    expect(avisoEl.textContent).toBe(aviso);
    expect(avisoEl.className).not.toContain('line-clamp');
    expect(comumEl.className).toContain('line-clamp-2');
  });
});
