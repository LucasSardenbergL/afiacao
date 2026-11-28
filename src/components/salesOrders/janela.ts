// Janela de impressão/WhatsApp aberta NO CLIQUE (revisão /sales #47). O cupom e a mensagem esperam o
// detalhe e o desconto dos itens; um `window.open` depois desses `await`s já está fora do gesto do
// usuário, e o bloqueador de pop-up o barrava em silêncio — a ação terminava sem abrir nada.

const AGUARDE = '<!doctype html><meta charset="utf-8"><title>Preparando o pedido…</title>'
  + '<p style="font-family:system-ui,sans-serif;padding:24px;color:#555">Preparando o pedido…</p>';

/**
 * Abre a janela JÁ (chame antes do 1º `await` do handler do clique) com um "Preparando o pedido…", ou
 * devolve `null` quando o navegador a bloqueou — aí quem chama avisa e não segue.
 */
export function reservarJanela(): Window | null {
  let janela: Window | null = null;
  try {
    janela = window.open('', '_blank');
  } catch {
    return null;
  }
  if (!janela) return null;
  try {
    janela.document.write(AGUARDE);
    janela.document.close();
  } catch {
    // Janela de outra origem ou já fechada: o conteúdo final reescreve; nada a fazer aqui.
  }
  return janela;
}

/**
 * App instalado (PWA standalone, iOS): a janela aberta fica fora do controle do script e trocar o
 * `location` dela pode deixar uma aba em branco, sem WhatsApp. Ali o compartilhar segue como antes
 * (`window.open` direto do wa.me), sem reservar.
 */
export function ehAppInstalado(): boolean {
  try {
    return window.matchMedia?.('(display-mode: standalone)').matches === true
      || (navigator as Navigator & { standalone?: boolean }).standalone === true;
  } catch {
    return false;
  }
}

/** Fecha a janela reservada quando a ação desiste (recusa ou falha) — sem deixar aba em branco aberta. */
export function fecharJanela(janela: Window | null): void {
  try {
    if (janela && !janela.closed) janela.close();
  } catch {
    // já fechada pelo usuário
  }
}

export const AVISO_JANELA_BLOQUEADA = {
  titulo: 'O navegador bloqueou a janela',
  descricao: 'Permita pop-ups para este site e tente de novo.',
} as const;
