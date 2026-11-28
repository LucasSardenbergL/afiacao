import { describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { RestoreDraftDialog } from '@/components/unified-order/RestoreDraftDialog';
import { decidirCliqueDescarte, type CheckoutEnvelope } from '@/services/orderSubmission/checkout-envelope';

// Ciclo ÚNICO envelope × rascunho (follow-up Codex do #4042): descartar com envio pendente
// pede confirmação explícita — o descarte zera o envelope e o próximo pedido vira NOVO.
function montar(envioPendente: boolean) {
  const onDiscard = vi.fn();
  const onRestore = vi.fn();
  render(
    <RestoreDraftDialog open savedAt={new Date().toISOString()} customerName="ACME" itemCount={2}
      onRestore={onRestore} onDiscard={onDiscard} envioPendente={envioPendente} />,
  );
  return { onDiscard, onRestore };
}

describe('RestoreDraftDialog — descarte com envio pendente', () => {
  it('sem envio pendente: Descartar descarta direto', () => {
    const { onDiscard } = montar(false);
    fireEvent.click(screen.getByRole('button', { name: /Descartar/ }));
    expect(onDiscard).toHaveBeenCalledTimes(1);
  });

  it('com envio pendente: Descartar NÃO descarta; pede confirmação', () => {
    const { onDiscard } = montar(true);
    fireEvent.click(screen.getByRole('button', { name: /Descartar/ }));
    expect(onDiscard).not.toHaveBeenCalled();
    expect(screen.getByText('Há um envio pendente para este pedido')).toBeTruthy();
  });

  it('com envio pendente: "Descartar mesmo assim" descarta; "Voltar" não', () => {
    const { onDiscard } = montar(true);
    fireEvent.click(screen.getByRole('button', { name: /Descartar/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Voltar' }));
    expect(onDiscard).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: /Descartar/ }));
    fireEvent.click(screen.getByRole('button', { name: /Descartar mesmo assim/ }));
    expect(onDiscard).toHaveBeenCalledTimes(1);
    expect(onDiscard).toHaveBeenCalledWith(true);
  });
});

// Revisão adversarial do #4324 (P1-B): o modo do diálogo é decidido no RENDER; outra aba pode
// comprometer um envio deste rascunho depois. O clique relê o disco (como `handleDiscardDraft`) e,
// com envelope comprometido sem confirmação, NÃO apaga — o diálogo vira confirmação e exige o 2º clique.
describe('RestoreDraftDialog — envio comprometido por OUTRA aba depois do render (P1-B)', () => {
  const envelope = { checkoutId: 'ck-1' } as unknown as CheckoutEnvelope;
  function montarComDisco() {
    const disco: { envelope: CheckoutEnvelope | null } = { envelope: null };
    const apagados: Array<CheckoutEnvelope | null> = [];
    const onDiscard = vi.fn((confirmado: boolean) => {
      // Espelha `handleDiscardDraft`: relê o disco NO CLIQUE.
      if (decidirCliqueDescarte(disco.envelope, confirmado) === 'pedirConfirmacao') return 'confirmar' as const;
      apagados.push(disco.envelope);
      disco.envelope = null;
      return 'descartado' as const;
    });
    render(
      <RestoreDraftDialog open savedAt={new Date().toISOString()} customerName="ACME" itemCount={2}
        onRestore={vi.fn()} onDiscard={onDiscard} envioPendente={false} />,
    );
    return { disco, apagados, onDiscard };
  }

  it('aba 2 comprometeu o envio: o 1º clique em "Descartar" NÃO apaga e mostra a confirmação', () => {
    const { disco, apagados } = montarComDisco();
    disco.envelope = envelope; // aba 2 enviou A com sucesso parcial — o render (envioPendente=false) não viu
    fireEvent.click(screen.getByRole('button', { name: /Descartar/ }));
    expect(apagados).toEqual([]);
    expect(disco.envelope).toBe(envelope);
    expect(screen.getByText('Há um envio pendente para este pedido')).toBeTruthy();
  });

  it('o 2º clique ("Descartar mesmo assim") apaga — com a confirmação vista', () => {
    const { disco, apagados, onDiscard } = montarComDisco();
    disco.envelope = envelope;
    fireEvent.click(screen.getByRole('button', { name: /Descartar/ }));
    fireEvent.click(screen.getByRole('button', { name: /Descartar mesmo assim/ }));
    expect(onDiscard.mock.calls.map(([c]) => c)).toEqual([false, true]);
    expect(apagados).toEqual([envelope]);
  });

  it('disco sem envelope: descarta no 1º clique, como sempre', () => {
    const { apagados, onDiscard } = montarComDisco();
    fireEvent.click(screen.getByRole('button', { name: /Descartar/ }));
    expect(onDiscard).toHaveBeenCalledWith(false);
    expect(apagados).toEqual([null]);
  });
});
