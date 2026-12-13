# Telefonia — Fase 4 "Robustez" (plano próprio)

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. Passos em checkbox.

**Goal:** a ligação do piloto funciona e, quando falha, avisa — nada de áudio mudo porque a página mudou, entrante fantasma, "Conectando…" sem ligação, ramal offline invisível ou histórico que mente sobre o desfecho.

**Origem:** plano-mãe `2026-12-11-telefonia-central-melhorias.md`, seção "Fases 3–7" (itens C1-C11, A5, A6, A8, A10, E5, F1).

**Portão:** o plano-mãe pede ≥10 ligações em 14 dias. Medível só a partir de 26/12 (sensor `db/sensor-telefonia-historico.sql`); hoje dá 0. **O founder decidiu seguir assim mesmo** (2026-12-12). Por isso a ordem prioriza o que faz a ligação do piloto funcionar.

**Estado conferido em `origin/main` (`d67806cb`, 2026-12-12):** nenhum dos símbolos desta fase existe (`git grep RemoteAudioGlobal|reservarSlot|reconectarRamal` vazio); sem PR de telefonia aberto. As Fases 1-3 já mexeram em `WebRTCCallContext.tsx` (sessão explícita, `isRegistered()`, ordem do `makeCall`, regra de gravação da entrante, lente).

## Diagnóstico por item (lido no código)

| ID | O que acontece hoje | Causa |
|---|---|---|
| C1 | Áudio remoto só toca se um `CallDialerView` dono estiver montado; o modo `compact` ocioso e o card dispensado (X) não renderizam `<audio>`; a entrante atendida fora de `/telefonia` fica **muda** | `<audio>` mora no `CallDialerView` |
| C2 | Faixa remota que chega depois do `accepted`/`confirmed` nunca vira stream | `extractRemoteStream` roda uma vez e retorna sem faixas |
| C3 | Cliente desiste no toque → modal segue aberto; "Atender" lança ou atende OUTRA sessão | `incomingClosed` só grava o `call_log`, não limpa `incomingCall`; `SipClient.acceptIncoming` não confere o id |
| C4 | Entrante chega enquanto a saída se prepara (resolver, microfone, aviso) → modal + INVITE ao mesmo tempo | SipClient só vê sessão depois do `ua.call`; mutex do contexto não cobre o atender |
| C5 | Boot do ramal mostra card "Conectando…" na Central como se fosse ligação; falha de registro vira `error` com toast em inglês | `SIP_TO_PUBLIC` mapeia `registering → connecting`, `register_failed → error` |
| E5 | Ramal offline é invisível até tentar ligar; JsSIP não re-tenta depois de `registrationFailed` | sem estado de ramal, sem retry |
| A5 | Eventos da entrante fora de ordem; recusar dispara também o `incomingClosed` "perdida" | `rejectIncoming` zera o slot depois do `terminate` |
| A6 | Ocupado/sem resposta/cancelada viram "Falhou" | causas JsSIP não mapeadas |
| A8 | `call_log.duration_seconds` (desde o accept) ≠ duração do `farmer_calls` (desde o `makeCall`) | duas âncoras |
| A10 | Caixa postal conta como atendida | `answered = duration > 0` |
| F1 | Entrante sem toque nem notificação do sistema | — |

## PR 4.1 — áudio, entrante e ramal (C1-C5 + E5) — **esta sessão**

**Deploy:** só front → **Publish** (founder). Sem migration, sem edge.

- [ ] **C1+C2** `src/components/call/RemoteAudioGlobal.tsx` (novo, dono no manifesto): um único `<audio>` montado **no Provider**, `srcObject = remoteStream`, `play()` explícito; bloqueio de autoplay → toast com ação "Ativar áudio" (nunca silêncio). Sai o `<audio>` do `CallDialerView` (dois elementos tocariam o mesmo stream em dobro) e a prop `remoteStream` dele. `SipClient` observa `track` do `RTCPeerConnection` (atual e `peerconnection`) e re-emite `remoteStream` quando chega faixa nova.
- [ ] **C3** `incomingClosed` não atendida limpa o slot (`incomingCall`/`incomingPartyRef`) se for o mesmo `sipCallId` e avisa "Chamada perdida". `SipClient.acceptIncoming(stream, sipCallId)` recusa id diferente do pendente. O contexto reconfere o slot depois de cada `await` do atender. `rejectIncoming` zera o pendente ANTES do `terminate` (o `failed` local deixa de se passar por "perdida").
- [ ] **C4** trava única: `startingCallRef` cobre `makeCall` **e** `acceptIncoming`; `makeCall` recusa com entrante pendente; `SipClient.reservarSlot(true)` durante a preparação da saída faz a entrante receber 486 (como já acontece com ligação em curso).
- [ ] **C5** `registering`/`register_failed` → `idle` no estado da LIGAÇÃO; o ramal ganha estado próprio no contexto (`ramal.status: conectando | online | offline | sem_ramal`). Staff sem ramal (edge 403) mantém `callState='error'` com a mensagem da edge (comportamento documentado).
- [ ] **E5** `SipClient` emite `ramal` (online/offline/conectando + próxima tentativa); `registrationFailed` re-tenta `ua.register()` com backoff 2s→60s (para em erro de autenticação); `reconectar()` manual. Indicador `RamalIndicator` na Central com botão "Reconectar" (guardado pela lente). Sai o toast "SIP registration failed" (inglês, repetiria a cada tentativa).
- [ ] Testes: `sip-client.test.ts` (backoff, auth não re-tenta, faixa tardia, id da entrante, recusa não emite perdida, slot reservado → 486) e teste do contexto (modal some quando o cliente desiste; entrante recusada durante a preparação; mapeamento de estado; áudio global toca sem dialer montado).
- [ ] Falsificação com controle verde na MESMA invocação: sabotar uma camada por vez (limpeza do slot, conferência do id, backoff, RemoteAudioGlobal) e exigir vermelho só no teste dela.
- [ ] `heavy bun run typecheck`, `bun lint`, `bunx knip`, `heavy bun run test` com `exit 0` colado no PR.

## PR 4.2 — verdade do `call_log` (A5, A6, A8, A10)

- **A6** mapear `e.cause` do JsSIP (`Busy`, `No Answer`/`Request Timeout`/`Unavailable`, `Canceled`, `Rejected`) para `busy`/`noanswer`/`canceled` no estado público (já existem `busy`/`noanswer` em `WebRTCCallState`) e no `status` do `call_log`; erro em pt-BR no lugar de "Call failed: …".
- **A5** status monotônico: `logClosed`/`logAnswered` só avançam (`ringing → answered → ended|missed|…`), nunca regridem; terminal não é sobrescrito por terminal tardio. Avaliar se precisa de índice único em `sip_call_id`: **pré-voo de duplicatas na produção via psql-ro** antes; se precisar, migration pelo ritual `lovable-db-operator` + `db:aplicar` + validação. Upsert no `incomingCall` para o fim que chega antes do insert.
- **A8** uma âncora só: `call_log.duration_seconds` = conversa (accept→fim); `farmer_calls` passa a usar a mesma (ou o nome muda). Documentar em `telefonia.md`.
- **A10** `answered` exige duração mínima (ex.: ≥3s) **e** `accepted`; abaixo disso, `noanswer`. Constante nomeada, teste de borda.
- **Deploy:** Publish (+ migration se o índice for necessário).

## PR 4.3 — entrante e ciclo (F1 + C6-C11)

- **F1** toque (`<audio loop>` local, sem rede) + `Notification` quando a aba não está em foco (permissão pedida num clique, nunca no boot).
- **C6** card da entrante atendida em `/telefonia` mostra quem ligou (hoje mostra o último número discado).
- **C7** transcrição reconecta; não perde as últimas palavras; "ao vivo" só com os dois canais.
- **C8** Esc/fechar o modal **não** recusa (só o botão "Recusar").
- **C9** formulário Farmer não opera sobre ligação que não iniciou.
- **C10** rota estrita não renderiza durante o carregamento do Provider.
- **C11** multi-aba/recarga: uma aba dona do ramal (BroadcastChannel) ou aviso explícito.
- **Deploy:** Publish.

## Fora de escopo

F2/F3 (Fase 7), G* (Fase 6), E2-E4/E6 (Fase 5).
