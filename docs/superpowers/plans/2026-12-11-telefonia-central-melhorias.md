# Central de Telefonia — compilação das auditorias e plano de implementação

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Tornar a Central de Telefonia (`/telefonia`) honesta (o histórico diz o que aconteceu), conforme à LGPD (só captura o que deve) e útil para a vendedora — e medir se ela é usada antes de investir na fase seguinte.

**Architecture:** Toda ligação passa por `WebRTCCallContext` (`makeCall`/`acceptIncoming`), que escreve `call_log` via `src/lib/call-log/record.ts` e, no fim da gravada, `farmer_calls`. A tela é `src/pages/Telefonia.tsx` + `src/components/telefonia/*`; o histórico lê `call_log` em `src/hooks/useCallLog.ts`. O plano corrige primeiro a escrita (record.ts + contexto), depois a captura (LGPD), depois a leitura (histórico), e só então amplia.

**Tech Stack:** React 18 + TS strict, react-query, JsSIP (`src/lib/sip/sip-client.ts`), Supabase (tabela `call_log`, `farmer_calls`, RPC `resolver_cliente_por_telefone`), Deepgram no navegador, vitest.

**Spec:** este documento (seção "Compilação") + `docs/agent/telefonia.md`. Fontes: auditoria Fable 5.2 (40 itens) e parecer Codex (40 itens), ambos de 2026-12-11. **Substitui as Tarefas 2–8** de `docs/superpowers/plans/2026-11-28-telefonia-nvoip-fase-1.md` (só a Tarefa 1 foi entregue, #4309).

## Estado medido em produção (psql-ro, 2026-12-11)

- `call_log`: **20 linhas no total**, todas `outbound`, de 28/05 a **09/06/2026**. Nenhuma desde o descongelamento do piloto (25/11). 0 com `customer_user_id`, 0 com `display_name`, 1 com `recorded`.
- `farmer_calls`: **0 linhas** desde sempre.
- `vendor_sip_credentials`: 1 ramal (atualizado 22/05).
- Cron `call-log-missed-backstop`: **`active = false`**.
- `call_log.duration_seconds` e `answered_at` existem e não são exibidos.

**Consequência:** pela regra "Fase N+1 exige sinal da fase N" (CLAUDE.md), as Fases 3+ só começam com sinal positivo de uso **com denominador**. A Fase 0 existe para obter esse sinal.

## Global Constraints

- Toda ligação continua passando por `WebRTCCallContext.makeCall`/`acceptIncoming`; nenhum callsite novo chama `SipClient` direto.
- Lente "Ver como": toda ação SIP nova guarda com `isLensActive()` **na fonte** (`docs/agent/impersonation.md`).
- Identificação do número **só** por `resolveCustomerByPhone` (RPC `resolver_cliente_por_telefone`); nunca `ILIKE` em telefone cru.
- Ausente ≠ zero: duração/nome desconhecidos aparecem como "—"/"Desconhecido", nunca `0`/inventados.
- Telemetria via `track('telefonia.<acao>', …)` de `@/lib/analytics`; **sem** telefone, nome ou texto de fala nas propriedades.
- Toast só `sonner`; textos ao usuário em pt-BR (nenhum "Call failed").
- Arquivo novo em `src/` precisa de dono em `src/lib/modulos/manifesto.ts`.
- Migration: ritual `lovable-db-operator` + `prove-sql-money-path`; nunca editar migration existente.
- Deploy: front = Publish (founder); migration = apply manual; registrar no PR `[migration · edge · Publish]`.

## Review Focus

1. **Escrita recusada pelo banco** (RLS/coluna) em qualquer etapa do `call_log` → a vendedora vê aviso e sai `track`, nunca silêncio. Teste na Tarefa 1.1.
2. **Vendedora desliga a gravação para cliente conhecido** → nada de aviso, transcrição ou `farmer_calls`. Teste na Tarefa 1.2.
3. **"Religar" um número desconhecido** → segue o switch de gravação da tela (ligado por padrão). Teste na Tarefa 1.2.
4. **Ramal não registrado ou microfone negado** → nenhuma linha em `call_log` fica `ringing`. Teste na Tarefa 1.3.
5. **Ligação feita e não atendida** → lida como "não atendida", nunca "perdida". Teste na Tarefa 1.4.

---

## Compilação (Fable + Codex, deduplicada)

Legenda — Fonte: **F** Fable · **C** Codex · **FC** ambos. Conf.: ✔ conferido por mim no código/banco · · não conferido (citação dos relatórios). Tipo: 🐞 bug · ✨ melhoria.

### A. Honestidade do histórico (escrita)
| ID | Item | Fonte | Conf. | Tipo | Fase |
|---|---|---|---|---|---|
| A1 | Erros de escrita do `call_log` somem (supabase-js não lança; `record.ts` só tem try/catch) | FC | ✔ | 🐞 | 1 |
| A2 | Falha antes do INVITE (ramal fora, mic negado) deixa linha presa em `ringing`; erro em inglês | FC | ✔ | 🐞 | 1 |
| A3 | Cron `call-log-missed-backstop` desligado | FC | ✔ prod | 🐞 | 1 |
| A4 | Saída não atendida grava `missed` e aparece "perdida" (mas fora da aba Perdidas) | FC | ✔ | 🐞 | 1 |
| A5 | Eventos de entrada (toque/aceite/fim/enriquecimento) chegam fora de ordem; cancelamento rápido atualiza 0 linhas | C | · | 🐞 | 4 |
| A6 | `ocupado`/`sem resposta`/`cancelada` nunca emitidos — tudo vira "Falhou" | FC | · | 🐞 | 4 |
| A7 | `recorded=true` significa "aviso tocou", não "há conteúdo" | FC | · | 🐞 | 2 |
| A8 | `call_log` e `farmer_calls` medem duração diferente sob o mesmo nome | C | · | 🐞 | 4 |
| A9 | Uma conversa pode gerar dois `farmer_calls`; `call_log.farmer_call_id` nunca é escrito | FC | · | 🐞 | 3 |
| A10 | Caixa postal conta como "encerrada"/atendida (`answered = duration > 0`) | F | · | ✨ | 4 |

### B. LGPD e captura
| ID | Item | Fonte | Conf. | Tipo | Fase |
|---|---|---|---|---|---|
| B1 | "Religar" ignora o switch de gravação (`Telefonia.tsx:101` sem `forceRecord`) | FC | ✔ | 🐞 | 1 |
| B2 | Switch desligado é ignorado para cliente conhecido (`forceRecord || shouldAutoRecord`) | C | ✔ | 🐞 | 1 |
| B3 | Entrante atendida sempre grava/transcreve, inclusive desconhecido | FC | · | 🐞 | 2 |
| B4 | Transcrição pode começar antes do fim do aviso LGPD | FC | · | 🐞 | 2 |
| B5 | Mute silencia a ligação mas continua transcrevendo a vendedora | C | · | 🐞 | 2 |
| B6 | Transcrição/análise pode atravessar de um cliente para outro (chamadas seguidas) | C | · | 🐞 | 2 |
| B7 | Expurgo do transcript pode preservar citações literais | C | · | 🐞 | 2 |
| B8 | `call_log` sem retenção (`phone_raw`, `display_name` para sempre) | F | · | ✨ | 2 |
| B9 | Desligar a gravação não registra quem/por quê | F | · | ✨ | 2 |
| B10 | Rótulo "Gravação da chamada" promete áudio que não existe (só transcrição) | FC | ✔ doc | 🐞 | 1 |
| B11 | Lente "Ver como" não cobre todas as ações SIP | C | · | 🐞 | 2 |

### C. Ciclo de vida da ligação e áudio
| ID | Item | Fonte | Conf. | Tipo | Fase |
|---|---|---|---|---|---|
| C1 | Áudio remoto só toca com o `CallDialerView` montado | FC | · | 🐞 | 4 |
| C2 | Faixa remota tardia pode nunca tocar | C | · | 🐞 | 4 |
| C3 | Modal de entrante segue aberto após o chamador desistir e pode atender outra sessão | C | · | 🐞 | 4 |
| C4 | Corrida saída × entrada durante a preparação da saída | C | · | 🐞 | 4 |
| C5 | Estados de registro (`registering`) viram "Conectando…" na tela | FC | ✔ | 🐞 | 4 |
| C6 | Card mostra interlocutor errado na entrante atendida em `/telefonia` | FC | · | 🐞 | 4 |
| C7 | Transcrição sem reconexão; últimas palavras podem sumir; "ao vivo" sem os dois canais | FC | · | 🐞 | 4 |
| C8 | Esc no modal de entrante recusa a chamada | F | · | 🐞 | 4 |
| C9 | Formulário Farmer pode operar sobre chamada que não iniciou | C | · | 🐞 | 4 |
| C10 | Rota estrita renderiza durante o carregamento do provider | C | · | 🐞 | 4 |
| C11 | Multi-aba / recarga muda o comportamento | FC | · | ✨ | 4 |

### D. Histórico (leitura e UX)
| ID | Item | Fonte | Conf. | Tipo | Fase |
|---|---|---|---|---|---|
| D1 | Sem duração (o dado existe) | FC | ✔ | ✨ | 1 |
| D2 | Lista não atualiza após a ligação (só invalida no ack) | F | ✔ | 🐞 | 1 |
| D3 | Nome congelado no momento da ligação; cliente por `profiles` vira "Cliente" | FC | ✔ | 🐞 | 3 |
| D4 | Vincular depois não corrige o histórico; sem "associar"/"cadastrar prospect" na linha | FC | · | ✨ | 3 |
| D5 | Sem agrupamento de tentativas repetidas | FC | — | ✨ | 3 |
| D6 | `limit(50)` sem paginação; sem busca/filtro/exportação | FC | ✔ | ✨ | 3 |
| D7 | Abrir "Perdidas" dá baixa em todas na hora | FC | · | 🐞 | 3 |
| D8 | Aba Time não mostra quem ligou | F | ✔ | ✨ | 3 |
| D9 | Falha de leitura vira ausência ou sucesso | C | · | 🐞 | 3 |
| D10 | Datas cruas; sem "há 5 min"/separador por dia | F | ✔ | ✨ | 3 |
| D11 | Busca do pending-link usa `ILIKE` em telefone cru | F | · | 🐞 | 3 |

### E. Discador
| ID | Item | Fonte | Conf. | Tipo | Fase |
|---|---|---|---|---|---|
| E1 | Texto técnico "backend: WEBRTC" | F | ✔ | ✨ | 1 |
| E2 | Discador aceita entradas que transforma silenciosamente | C | · | 🐞 | 5 |
| E3 | Teclado não envia DTMF durante a ligação | F | · | ✨ | 5 |
| E4 | Enter não disca; sem busca por nome nem prévia de quem é o número | F | · | ✨ | 5 |
| E5 | Sem indicador de ramal online/offline nem re-registro | FC | · | ✨ | 4 |
| E6 | Sem resultado comercial ao encerrar | FC | · | ✨ | 5 |
| E7 | "Religar" em 1 clique, título "Desconhecido" no card | F | ✔ | ✨ | 1 |

### F. Entrante e infraestrutura
| ID | Item | Fonte | Conf. | Tipo | Fase |
|---|---|---|---|---|---|
| F1 | Sem toque sonoro nem notificação do sistema | FC | · | ✨ | 4 |
| F2 | Entrante só com a aba aberta | FC | doc | ✨ | 7 |
| F3 | Só STUN, sem TURN | FC | doc | ✨ | 7 |

### G. Medição e produto
| ID | Item | Fonte | Conf. | Tipo | Fase |
|---|---|---|---|---|---|
| G1 | Um único evento de telemetria; jornada não medida | FC | · | ✨ | 0 |
| G2 | Sem `getStats()` (áudio bilateral) | FC | · | ✨ | 6 |
| G3 | Sem conciliação com extrato Nvoip (`source='cdr'` nunca escrito) | FC | · | ✨ | 6 |
| G4 | Adesão enviesada quando a superfície já escolheu o canal | C | · | ✨ | 0 |
| G5 | Sem KPIs na tela/gestor | F | · | ✨ | 6 |

---

## Fases (ordem e portões)

| Fase | Entrega | Portão para começar | Deploy |
|---|---|---|---|
| 0 | Sensor de jornada + conversa com a vendedora | — (já) | Publish |
| 1 | Histórico honesto + gravação obedece ao switch | — (já, paralelo à 0) | Publish + 1 apply (cron) |
| 2 | LGPD da captura | Fase 1 no ar | Publish + migration (retenção) |
| 3 | Histórico útil (nome, agrupamento, associar) | ≥10 ligações reais em 14 dias medidas pela Fase 0 | Publish (+ RPC se D3 for no servidor) |
| 4 | Robustez da ligação e da entrante | idem Fase 3 | Publish |
| 5 | Discador (DTMF, busca, resultado) | Fase 3 com uso | Publish |
| 6 | Qualidade e conciliação Nvoip | critério de saída do piloto | edge + migration |
| 7 | TURN / entrante com aba fechada | evidência de NAT mudo ou entrante perdida | infra + edge |

Fases 0, 1 e 2 têm tarefas detalhadas abaixo. **Fases 3–7 recebem plano próprio ao abrir o portão** (cada uma é um subsistema; a lista de itens acima é o escopo).

---

## Fase 0 — Sinal de uso (por que ninguém liga?)

### Tarefa 0.1: Sensor de jornada da ligação

**Files:**
- Create: `src/lib/call-log/telemetria.ts`
- Modify: `src/contexts/WebRTCCallContext.tsx` (makeCall, acceptIncoming, handlers de fim)
- Test: `src/lib/call-log/__tests__/telemetria.test.ts`

**Interfaces:**
- Produces: `trackLigacao(etapa: EtapaLigacao, props: { direcao: 'outbound' | 'inbound'; sessao: string; causa?: string; duracaoSeg?: number | null; origem?: string }): void` e `type EtapaLigacao = 'tentativa' | 'registro_ausente' | 'mic_negado' | 'invite' | 'atendida' | 'encerrada' | 'falhou'`.

- [ ] **Step 1: Teste** `trackLigacao('falhou', { direcao:'outbound', sessao:'s1', causa:'busy' })` chama `track('telefonia.ligacao_falhou', { direcao:'outbound', sessao:'s1', causa:'busy' })`; teste que nenhuma chave de props contém `phone`, `telefone`, `nome` ou `texto` (passar um objeto com `phone` extra deve ser descartado).
- [ ] **Step 2:** `heavy bun run test src/lib/call-log/__tests__/telemetria.test.ts` → FAIL (módulo inexistente).
- [ ] **Step 3:** Implementar com allowlist de chaves; registrar o arquivo no manifesto do módulo telefonia.
- [ ] **Step 4:** Chamar `trackLigacao` em: início de `makeCall` (`tentativa`, com `origem` = `opts.clienteOrigemId ? 'cliente360' : 'discador'`), cada saída antecipada da Tarefa 1.3, `established`, fim (`encerrada` com `duracaoSeg`) e `failed` (com a causa SIP).
- [ ] **Step 5:** Testes passam; `heavy bun run typecheck` exit 0.
- [ ] **Step 6:** Commit `feat(telefonia): sensor de jornada da ligação [só front · Publish]`.

### Tarefa 0.2 (founder, fora do código)

- [ ] Perguntar à vendedora do piloto por que não usou a central desde 25/11 (ramal? áudio? hábito do celular?). Registrar a resposta no PR da Fase 1. **Se a causa for o provedor/áudio, a Fase 4 e a 7 sobem de prioridade.**
- [ ] Query de acompanhamento (não recado): `select date_trunc('day', started_at), count(*) from call_log where started_at > now() - interval '14 days' group by 1;` — portão da Fase 3 = ≥10 linhas.

---

## Fase 1 — Histórico honesto + gravação obedece ao switch

### Tarefa 1.1: Escrita do `call_log` com erro visível (A1)

**Files:**
- Modify: `src/lib/call-log/record.ts` (todas as funções exportadas)
- Modify: `src/contexts/WebRTCCallContext.tsx` (callers)
- Test: `src/lib/call-log/__tests__/record.test.ts` (novo)

**Interfaces:**
- Produces: todas as funções de `record.ts` passam a retornar `Promise<ResultadoRegistro>`, com `type ResultadoRegistro = { ok: true } | { ok: false; etapa: 'inicio' | 'enriquecer' | 'atendida' | 'gravada' | 'fechar' | 'ack'; codigo: string }`. Exporta `avisarFalhaRegistro(r: ResultadoRegistro): void` (toast pt-BR uma vez por sessão + `track('telefonia.historico_falhou', { etapa, codigo })`).

- [ ] **Step 1: Teste** — com o client mockado devolvendo `{ data: null, error: { code: '42501', message: 'rls' } }`, `await logCallStart(args)` resolve `{ ok:false, etapa:'inicio', codigo:'42501' }`; com exceção lançada, `codigo:'excecao'`; com `{ error: null }`, `{ ok:true }`. Repetir para `logClosed` (`etapa:'fechar'`).
- [ ] **Step 2:** rodar → FAIL (retorno `undefined`).
- [ ] **Step 3:** Implementar: checar `{ error }` em cada chamada, manter o try/catch para exceção.
- [ ] **Step 4:** No contexto, passar o retorno de cada chamada para `avisarFalhaRegistro`.
- [ ] **Step 5:** Falsificar: remover a checagem de `error` em `logCallStart` → o teste do Step 1 fica vermelho na mesma invocação em que o de `logClosed` segue verde. Restaurar.
- [ ] **Step 6:** Commit.

### Tarefa 1.2: Gravação segue o switch, inclusive no "religar" (B1, B2, E7)

**Files:**
- Modify: `src/contexts/WebRTCCallContext.tsx:428`
- Modify: `src/pages/Telefonia.tsx` (estado do switch sobe para a página; `onCallBack`)
- Modify: `src/components/telefonia/DialPad.tsx` (switch controlado por props)
- Modify: `src/components/telefonia/CallHistoryRow.tsx:54`
- Test: `src/components/telefonia/__tests__/Telefonia.test.tsx`, teste de unidade do contexto se existir (`grep -l makeCall src/contexts/__tests__`)

**Interfaces:**
- Consumes: `makeCall(phone, opts?: { forceRecord?: boolean; clienteOrigemId?: string | null })` (mesma assinatura).
- Produces: semântica nova — `record = opts?.forceRecord ?? shouldAutoRecord(party.kind)`. `false` explícito **desliga**; ausente segue a regra automática. `DialPad` recebe `gravar: boolean` e `onGravarChange(v: boolean)`.

- [ ] **Step 1: Testes** — (a) `makeCall(tel, { forceRecord:false })` com `party.kind='cliente'` → `logCallStart` chamado com `recorded:false` e `mixPrerollWithMic` **não** chamado; (b) na página, com o switch ligado, clicar "religar" numa linha `Desconhecido` → `makeCall` recebe `{ forceRecord:true }`; com o switch desligado → `{ forceRecord:false }`; (c) "religar" de linha sem nome passa `name=''` (o card não mostra "Desconhecido" como título).
- [ ] **Step 2:** rodar → FAIL.
- [ ] **Step 3:** Implementar (subir o estado do switch para `Telefonia.tsx`; `onCallBack` passa `{ forceRecord: gravar }`).
- [ ] **Step 4:** Testes passam.
- [ ] **Step 5:** Atualizar `docs/agent/telefonia.md` (semântica do `forceRecord:false`).
- [ ] **Step 6:** Commit.

### Tarefa 1.3: Nenhuma linha presa em "tocando" (A2, A3)

**Files:**
- Modify: `src/contexts/WebRTCCallContext.tsx:424-455` (ordem das verificações)
- Modify: `src/lib/sip/sip-client.ts:120,153` (expor `isRegistered(): boolean`; mensagens pt-BR)
- Create: migration nova religando `call-log-missed-backstop` (via ritual `lovable-db-operator`, com `timeout_milliseconds` explícito se usar `net.http_post`)
- Test: teste do contexto (mock do `SipClient` e de `getUserMedia`)

**Interfaces:**
- Produces: `SipClient.isRegistered(): boolean`. Ordem do `makeCall`: validar telefone → `isRegistered()` → `getUserMedia` → só então `logCallStart`. Se algo falhar **depois** do insert, `logClosed(sipCallId, { answered:false, durationSeconds:0 })` com status `failed` (adicionar `failed?: boolean` às opts de `logClosed`).

- [ ] **Step 1: Testes** — (a) `isRegistered()=false` → `logCallStart` não chamado, toast "Ramal desconectado. Aguarde reconectar ou recarregue a página.", `trackLigacao('registro_ausente')`; (b) `getUserMedia` rejeita com `NotAllowedError` → `logCallStart` não chamado, toast "Permita o microfone para ligar."; (c) `SipClient.makeCall` lança depois do insert → `logClosed` chamado com `failed:true`.
- [ ] **Step 2:** rodar → FAIL.
- [ ] **Step 3:** Implementar; nenhuma string em inglês chega ao toast.
- [ ] **Step 4:** Migration: pré-voo `select jobname, active, schedule from cron.job where jobname='call-log-missed-backstop'` via psql-ro; migration idempotente `cron.alter_job(..., active := true)`; prova no PG17 local (`prove-sql-money-path`); PR marcado `[migration manual]`.
- [ ] **Step 5:** Testes + `heavy bun run typecheck` exit 0.
- [ ] **Step 6:** Commit.

### Tarefa 1.4: Linha do histórico diz o que aconteceu (A4, D1, D2, B10, E1)

**Files:**
- Modify: `src/components/telefonia/CallHistoryRow.tsx`
- Modify: `src/components/telefonia/DialPad.tsx:66` (rodapé) e o rótulo do switch
- Modify: `src/contexts/WebRTCCallContext.tsx` (invalidar `['call_log']` no fim) — ou `Telefonia.tsx` reagindo a `callState === 'finished'`
- Test: `src/components/telefonia/__tests__/CallHistoryRow.test.tsx` (novo)

**Interfaces:**
- Produces: `rotuloStatus(row: Pick<CallLogRow,'direction'|'status'>): string` exportada de `CallHistoryRow.tsx`; `formatarDuracao(seg: number | null): string`.

- [ ] **Step 1: Testes** — `rotuloStatus({direction:'outbound', status:'missed'})==='não atendida'`; `({direction:'inbound', status:'missed'})==='perdida'`; `formatarDuracao(null)==='—'`; `formatarDuracao(0)==='0s'`; `formatarDuracao(75)==='1min 15s'`; a linha renderiza a duração ao lado do status quando `status==='ended'`.
- [ ] **Step 2:** rodar → FAIL.
- [ ] **Step 3:** Implementar. Rótulo do switch: "Aviso e transcrição da chamada"; rodapé: "Aviso LGPD obrigatório — desligue só a pedido do cliente" (sem "backend: WEBRTC").
- [ ] **Step 4:** Invalidar `queryClient.invalidateQueries({ queryKey: ['call_log'] })` quando o estado vai a `finished`/`failed`; teste: após o fim, o hook refaz a query.
- [ ] **Step 5:** Testes passam; `heavy bun run test` e `bun lint` exit 0.
- [ ] **Step 6:** Commit; abrir PR da Fase 1 `[migration manual · sem edge · Publish]`.

---

## Fase 2 — LGPD da captura

Cada tarefa no ciclo teste → falha → implementação → verde → commit. Testes em `src/contexts/__tests__/` (ou ao lado do hook tocado).

### Tarefa 2.1: Entrante obedece à mesma regra da saída (B3)
- Modify: `WebRTCCallContext.tsx:562,570`. `acceptIncoming(opts?: { forceRecord?: boolean })` usa `opts?.forceRecord ?? shouldAutoRecord(party.kind)`; o `IncomingCallModal` mostra o switch (padrão = regra automática).
- Teste: entrante de desconhecido aceita sem opts → sem preroll, sem transcrição, `markRecorded` não chamado.

### Tarefa 2.2: Transcrição só depois do aviso (B4)
- Modify: `WebRTCCallContext.tsx:618-622` — ligar a transcrição no `ended` do preroll (`mix.play()` resolve ao fim), não em `established`.
- Teste: com preroll de 5s simulado, `useTranscription` só recebe `enabled=true` após a promessa do play resolver.

### Tarefa 2.3: Mute corta também a transcrição da vendedora (B5)
- Modify: onde o mute desabilita a faixa — aplicar também ao `rawMicRef` que alimenta o canal "vendedor".
- Teste: com `muted=true`, a faixa do stream de transcrição tem `enabled===false`.

### Tarefa 2.4: Fronteira entre ligações (B6)
- Modify: `useTranscription` — resetar turnos/stream por `sessao`/`atendimentoId`, não só por `enabled`; o contexto zera `remoteStream` no fim.
- Teste: ligação A com turnos → fim → ligação B estabelecida antes do áudio remoto → turnos de B começam vazios.

### Tarefa 2.5: `recorded` = conteúdo (A7) e motivo do desligamento (B9)
- `markRecorded` só quando houver ≥1 turno transcrito; switch desligado grava `track('telefonia.gravacao_desligada', { sessao })` (sem motivo em texto livre).
- Teste: ligação gravada sem turnos → `recorded` permanece `false`.

### Tarefa 2.6: Lente cobre todas as ações SIP (B11)
- Varredura (delegável a subagente Fable): listar todo método do contexto que chama `clientRef.current.*`; guardar cada um com `isLensActive()`.
- Teste: com a lente ativa, `hangup`, `sendDTMF`, `toggleMute`, `acceptIncoming` não chamam o `SipClient`.

### Tarefa 2.7: Retenção do `call_log` e expurgo do transcript (B7, B8)
- Migration nova (ritual `lovable-db-operator` + `prove-sql-money-path`): `phone_raw`/`display_name` anulados após o prazo já usado em `20261012205652_retencao_lgpd_conversas.sql`; revisar se o expurgo zera também campos derivados com citação literal (resumo/análise).
- Prova: PG17 local com linha velha e nova; só a velha é anulada; sabotar o `WHERE` e exigir vermelho.

---

## Fases 3–7 — escopo (plano próprio ao abrir o portão)

- **Fase 3 — Histórico útil:** D3 (nome resolvido na leitura: join com `profiles`/razão social + re-resolução de linhas sem dono via RPC, ou view `call_log_enriquecido` com `security_invoker=on`), D4 (ação "associar a cliente"/"cadastrar prospect" escrevendo `customer_user_id`; vínculo `farmer_call_id`), A9, D5 (agrupar por número+dia), D6 (`useInfiniteQuery` + filtros em `useUrlState`), D7 (ack por item ao religar/resolver), D8, D9 (erro de leitura em `EmptyState` de erro), D10, D11 (busca por dígitos via helper `@/lib/postgrest`).
- **Fase 4 — Robustez:** C1+C2 (`RemoteAudioGlobal` montado no provider), C3+C4 (slot de entrante com id e trava única), C5 (`registering → idle` + estado separado de ramal), C6, C7, C8, C9, C10, C11, A5 (upsert por `sip_call_id` com status monotônico), A6 (mapear causas JsSIP para `busy`/`noanswer`/`canceled`), A8, A10 (duração mínima), E5 (indicador de ramal + re-registro com backoff), F1 (toque + `Notification`).
- **Fase 5 — Discador:** E2, E3 (`sendDTMF` no teclado durante `established`), E4 (Enter disca; busca por nome via Cmd-K/`useRegisterCommands`; prévia `resolveCustomerByPhone` com debounce), E6 (resultado comercial ao encerrar).
- **Fase 6 — Qualidade e conciliação:** G2 (`getStats()` bytes/perda/jitter nos dois sentidos), G3 (edge de CDR Nvoip escrevendo `source='cdr'` + conciliação), G5 (KPIs na tela e aba Time).
- **Fase 7 — Infra:** F3 (TURN gerenciado, credencial temporária via edge), F2 (entrante com aba fechada: Service Worker + push, ou desvio para celular).

## Execução e coordenação

- Antes de cada fase: `git fetch && git grep <símbolo> origin/main` + `gh pr list` (arquivo quente: `WebRTCCallContext.tsx`).
- Fase 1 = **1 PR** (4 tarefas, mesmo arquivo quente). Fase 2 = 1 PR de front + 1 PR de migration.
- Cada PR registra no corpo a evidência positiva (`exit 0` colado de `bun run test`/`typecheck`/`lint`).
