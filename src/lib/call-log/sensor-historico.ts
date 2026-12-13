// src/lib/call-log/sensor-historico.ts
import { registrarNoLedger } from '@/lib/analytics-ledger';
import type { CallDirection } from '@/types/call-log';

/**
 * Sensor de uso do histórico da Central (Fase 3). A fase foi aberta sem o sinal do portão (0 ligações em
 * 14 dias em 2026-12-12), então nasce medindo — no LEDGER server-side, não no PostHog (censurável).
 * Props só enums e contagens: nunca telefone, nome ou id de cliente. A lente "Ver como" não emite (gate
 * na fonte do `registrarNoLedger`). Leitura com denominador: db/sensor-telefonia-historico.sql.
 */

/**
 * A 1ª página da lista CARREGOU sem erro (servido, não "visto"). Dedup diária por aba (a RPC fecha a
 * janela). `busca` = a lista estava filtrada por número (D11) — só o booleano, nunca o termo. A busca
 * dedupa numa chave própria (`aba|busca`): senão o 1º "servido" do dia (sempre sem busca) engoliria o
 * uso da busca e o sensor nunca a veria.
 */
export function registrarHistoricoServido(aba: string, linhas: number, busca = false, elegiveisProspect?: number): void {
  // `elegiveis_prospect` (Fase 3.5) = denominador do "cadastrar prospect": linhas próprias com número, sem
  // cliente nem prospect. Ausente (undefined) = não medido — a query lê "sem dado", nunca 0.
  const props = elegiveisProspect === undefined
    ? { aba, linhas, busca }
    : { aba, linhas, busca, elegiveis_prospect: elegiveisProspect };
  void registrarNoLedger('telefonia.historico_servido', busca ? `${aba}|busca` : aba, props);
}

/** O UPDATE de associar gravou ≥1 linha. */
export function registrarClienteAssociado(callId: string, linhas: number): void {
  void registrarNoLedger('telefonia.cliente_associado', callId, { linhas });
}

/** Clique em "religar" no histórico. */
export function registrarReligarClicado(callId: string, direcao: CallDirection, identificado: boolean): void {
  void registrarNoLedger('telefonia.religar_clicado', callId, { direcao, identificado });
}

/** A RPC de "cadastrar prospect" gravou (Fase 3.5). Só booleano e contagem — nunca nome, telefone ou id. */
export function registrarProspectCadastrado(callId: string, novo: boolean, linhas: number): void {
  void registrarNoLedger('telefonia.prospect_cadastrado', callId, { novo, linhas });
}
