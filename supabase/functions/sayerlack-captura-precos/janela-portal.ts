// CÓPIA de `portalSayerlackFechado` (disparar-pedidos-aprovados/janela-portal.ts): nenhuma edge importa a pasta de
// outra. `janela-portal_test.ts` prova a paridade hora a hora.

const FMT_SP = new Intl.DateTimeFormat("en-US", {
  timeZone: "America/Sao_Paulo",
  weekday: "short",
  hour: "2-digit",
  hourCycle: "h23",
});

/** Portal fora do ar: sábado 12:00 → segunda 06:00, hora de SP. */
export function portalSayerlackFechado(agora: Date): boolean {
  const partes = FMT_SP.formatToParts(agora);
  const dia = partes.find((p) => p.type === "weekday")?.value;
  const hora = Number(partes.find((p) => p.type === "hour")?.value);
  if (!dia || !Number.isFinite(hora)) return false; // sem leitura do relógio: não bloqueia
  if (dia === "Sun") return true;
  if (dia === "Sat") return hora >= 12;
  if (dia === "Mon") return hora < 6;
  return false;
}
