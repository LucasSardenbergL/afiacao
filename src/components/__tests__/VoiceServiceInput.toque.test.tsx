import { describe, it, expect, vi } from 'vitest';
import { render, screen } from '@testing-library/react';
import { VoiceServiceInput } from '../VoiceServiceInput';

// Celular (2026-12-26): o microfone tem 44px no toque + 12 de margem = 56px; o campo reservava 48.
describe('VoiceServiceInput — o microfone não cobre o texto no toque', () => {
  it('reserva 64px à direita com ponteiro grosso', () => {
    const ferramenta = { id: 't1', quantity: 1, tool_categories: { name: 'Serra' } };
    render(<VoiceServiceInput userTools={[ferramenta] as never} onItemsIdentified={vi.fn()} isLoading={false} />);
    expect(screen.getByRole('textbox').classList.contains('[@media(pointer:coarse)]:pr-16')).toBe(true);
  });
});
