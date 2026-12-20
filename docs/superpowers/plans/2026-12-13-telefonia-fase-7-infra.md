# Telefonia — Fase 7 "Infra: TURN e entrante com a aba fechada" (plano próprio)

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. Passos em checkbox.

**Goal:** a ligação pelo navegador tem áudio também em rede que bloqueia UDP ou faz NAT hostil (F3), e a decisão sobre a chamada que entra com a aba fechada fica tomada e documentada (F2).

**Origem:** plano-mãe `2026-12-11-telefonia-central-melhorias.md`, seção F (F2, F3) e "Fases 3–7". Última fase do plano-mãe.

**Portão:** "evidência de NAT mudo ou entrante perdida". O founder deu override para seguir sem esse sinal. A última ligação real em `call_log` é de 09/06/2026, então nada aqui tem dado de prod para validar. Por isso o PR 7.1 instala o **sensor** que diz, por ligação, se a mídia passou direto ou pelo relay.

**Estado conferido em `origin/main` (`47a915622`, 2026-12-13):** `git grep "turn:\|telefonia-turn\|rotaIce"` vazio. O ICE nasce só no `SipClient` (`src/lib/sip/sip-client.ts`, `makeCall` e `acceptIncoming`): `pcConfig.iceServers = config.iceServers ?? [stun:stun.l.google.com:19302]`. Nenhum chamador passa `iceServers` (o `WebRTCCallContext` monta `new SipClient(creds)` com o retorno da `nvoip-sip-creds`, que não tem esse campo). Não há variável `VITE_*` de STUN/TURN. Web Push **já existe** (`push_subscriptions`, edge `enviar-push`, `public/push-sw.js`, VAPID público em `src/lib/push/vapid.ts`, privado em secret).

## Diagnóstico

| ID | O que acontece hoje | Causa |
|---|---|---|
| F3 | Em rede que bloqueia UDP de saída (Wi-Fi corporativo, alguns 4G com CGNAT agressivo), o ramal **registra** (o SIP vai por WSS/TCP 443) mas a mídia não sobe: ligação muda. | Só STUN público do Google; sem relay TURN, e nenhum TURN por TCP/TLS 443 |
| F2 | Com a aba fechada, a ligação para o ramal não toca em lugar nenhum e não deixa rastro no `call_log` (quem grava a entrante é o próprio navegador). | O REGISTER some com a aba; o INVITE da Nvoip não tem para onde ir |

**Correção do diagnóstico do plano-mãe (F3):** "NAT simétrico" do lado da vendedora, sozinho, raramente deixa a ligação muda, porque o outro lado da mídia é o gateway WebRTC da Nvoip, com IP público: o navegador manda primeiro e o servidor aprende o par (peer-reflexive). O caso real de ligação muda é **UDP bloqueado** ou firewall que só deixa 443/TCP. O que resolve esse caso é TURN sobre **TCP/TLS 443**, não só TURN/UDP. Isso é mecanismo (ICE peer-reflexive, RFC 8445), **não medição**: IP público não garante UDP aberto, e TLS 443 também falha atrás de proxy HTTP obrigatório ou com inspeção TLS. A prova é a homologação do PR 7.2 com UDP bloqueado.

## Decisão F3 — provedor de TURN

| | Cloudflare Realtime TURN | Twilio NTS | Metered | Nvoip |
|---|---|---|---|---|
| Preço | US$ 0,05/GB, **1.000 GB/mês grátis** | US$ 0,80/GB em São Paulo | planos (US$ 99/150 GB; free 50 GB); ~US$ 0,80/GB na América do Sul (fonte secundária) | não documentado |
| Latência no Brasil | anycast, PoPs em São Paulo/Rio/Fortaleza e outros | relay em São Paulo | região América do Sul (sem rate card próprio) | — |
| Credencial efêmera | `POST rtc.live.cloudflare.com/v1/turn/keys/{key_id}/credentials/generate-ice-servers` com `Bearer` e `{ttl}`, devolve `iceServers` pronto | `Tokens.create` (TTL padrão 24h) | REST de credencial por usuário | — |
| TCP/TLS 443 | sim (`turns:...:443?transport=tcp`) | sim | sim | — |

**Volume esperado:** Opus ~50 kbit/s por sentido, ~0,75 MB por minuto de ligação nos dois sentidos se tudo for relay. 1 vendedora × 3 h/dia × 22 dias ≈ 3 GB/mês no pior caso. Cabe na franquia grátis da Cloudflare com folga até centenas de ramais.

**Recomendação: Cloudflare Realtime TURN.** Grátis na escala do piloto e da expansão, presença no Brasil, API de credencial de uma chamada que já devolve o formato `RTCIceServer[]`. Twilio custa 16× por GB (US$ 0,80 contra 0,05) e o Metered cobra por pacote mensal (US$ 99 por 150 GB, entrada e saída somadas). Nenhum dos dois traz algo que falte. Os 3 GB/mês são estimativa, sem overhead nem o codec de fato negociado; anycast não garante a menor latência até a Nvoip, então o RTT real sai do sensor (`rttMs` com `rota.local='relay'`). TURN da Nvoip: sem documentação pública. Vale perguntar ao suporte, mas não bloquear nisso.

## Decisão F3 — arquitetura

- **Edge nova `telefonia-turn-creds`**, separada da `nvoip-sip-creds`. Motivos: (1) falha do TURN não pode derrubar a credencial SIP, que é o que registra o ramal; (2) ciclos de vida diferentes (o SIP é lido uma vez no boot, o TURN expira e renova); (3) a `nvoip-sip-creds` entrega segredo do ramal e fica mais fácil de auditar sem mudança.
- **Gate:** `authorizeCronOrStaff` (o cron da sonda alcança pelo `x-cron-secret`); a sonda responde **antes** de qualquer chamada à Cloudflare; credencial só com `userId` (cron sem usuário → 403, como na `nvoip-sip-creds`) **e com ramal próprio em `vendor_sip_credentials`** (staff sem ramal → 403: não liga, não precisa de relay; Codex). Falha na leitura do ramal → 500, nunca credencial. Resposta com `Cache-Control: no-store`. Sem a chave cadastrada → **503 `turn_nao_configurado`** (a edge pode ir ao ar dormente).
- **Secrets (founder):** `CLOUDFLARE_TURN_KEY_ID` e `CLOUDFLARE_TURN_KEY_API_TOKEN`. Nunca em `VITE_*`, nunca no chat.
- **TTL: 12 h, renovação abaixo de 3 h.** A Cloudflare **desconecta a alocação quando a credencial expira**, e renovar o cache não troca a credencial de uma ligação em curso (Codex, bloqueador 1). Então a credencial usada para ligar precisa durar a ligação inteira: a margem mínima na hora de ligar/atender é `MARGEM_LIGACAO_MS = 3 h`, acima de qualquer ligação comercial. Ligação mais longa que isso cai quando a credencial vence; ICE restart com credencial nova (`setConfiguration` + re-INVITE) fica fora deste PR. O custo do TTL longo: credencial vazada vale até 12 h, só para relay de mídia (não dá acesso a nada nosso).
- **Resposta:** só `{ iceServers, expiraEm }`. A edge filtra o que a Cloudflare devolver: mantém só URLs `stun:`/`turn:`/`turns:` cujo host termina em `.cloudflare.com`, exige `username`/`credential` nas entradas TURN e pelo menos um `turns:` na 443; senão `resposta_invalida` (502). A credencial efêmera é feita para ir ao navegador.
- **Gathering (Codex, bloqueador 2):** o JsSIP espera o fim da coleta de candidatos antes de mandar o SDP. Com UDP bloqueado, a coleta pode atrasar o INVITE e o 200 OK. O timeout de 1,5 s limita só a busca da credencial, não isso. Não antecipamos o `ready()` (sem trickle ICE interoperável com a Nvoip). O tempo até o áudio entra na homologação; se passar de ~3 s, o próximo passo é limitar a coleta pelo evento `icecandidate` do JsSIP.
- **Front:** `CacheIce` puro (`src/lib/call/ice-servidores.ts`) guarda a lista e a validade. Busca no boot do Provider (em paralelo à `nvoip-sip-creds`, sem bloquear o registro), ao chegar uma entrante, ao voltar a aba para o foco, e antes de cada `makeCall`/`acceptIncoming` **só se** faltar menos de 3 h para expirar, com timeout de 1,5 s. Buscas simultâneas viram uma só; a credencial ainda válida nunca é descartada por uma busca que falhou. Falhou ou estourou → segue com STUN (lista padrão do `SipClient`), `track('telefonia.turn_indisponivel', { codigo })` uma vez por sessão de página. Nunca bloqueia a ligação. O `SipClient` ganha `definirIceServers(lista | null)`.
- **Lente "Ver como":** a busca de credencial é leitura e não altera nada; quem guarda a ligação continua sendo `makeCall`/`acceptIncoming` com `isLensActive()` na fonte. Sob a lente não há ligação, então não há busca na hora de ligar (o boot busca igual, inofensivo).

## Decisão F2 — entrante com a aba fechada

**(a) Service Worker + Web Push.** A peça de push existe e funciona. O problema é o que acordar: o INVITE chega na Nvoip, não no nosso servidor. Para mandar push seria preciso um webhook da Nvoip "chamada entrando para o ramal X" (não documentado), e mesmo com ele a vendedora clicaria na notificação, a aba abriria, buscaria credencial, registraria o ramal e só então poderia receber um INVITE. A Nvoip já teria desistido ou mandado para a caixa postal antes disso (o INVITE original não é reenviado a um registro novo). Um Service Worker não segura WebSocket SIP nem `RTCPeerConnection`: o SW é encerrado pelo navegador em segundos sem evento e não tem `RTCPeerConnection`. Resultado prático de (a): no máximo uma notificação de **chamada perdida**, e só se a Nvoip tiver o webhook.

**(b) Desvio na Nvoip para o celular da vendedora quando o ramal não está registrado** (ou não atende em N segundos). Zero código, o cliente é atendido de verdade, e funciona com o computador desligado.

**Decisão do founder (2026-12-13): (b), e Cloudflare para o TURN.** Passo a passo do painel em `docs/agent/telefonia.md` §"Entrante com a aba fechada". **Recomendação: (b).** Configurar também o desvio por **não atendimento** (ex.: 20 s), não só por "não registrado": a aba fechada de forma abrupta pode deixar um REGISTER aparentemente válido até expirar. Atender por push exigiria o provedor segurar o INVITE enquanto o app acorda (RFC 8599), o que a Nvoip não documenta. Trade-off: a ligação desviada não passa pelo navegador, então não tem aviso LGPD, transcrição, nem linha no `call_log`. A conciliação com o extrato da Nvoip (G3, bloqueada esperando o formato do histórico) é quem pode trazer essas ligações para o histórico depois. O custo da perna de desvio para celular é da tarifa Nvoip (o founder confere no painel). (a) fica para quando houver webhook de entrante, e como "chamada perdida", não como atender.

**O que entra em código sem decisão do founder:** o `RamalIndicator` passa a dizer, no estado offline, que as ligações não tocam neste navegador enquanto o ramal estiver offline. Texto neutro: não promete desvio que ainda não existe.

## 2ª opinião (Codex, 2026-12-13, gpt-6.3-astra, 77 s)

Concordou: Cloudflare, edge separada, desvio na Nvoip. Ajustes incorporados acima: corrigir a comparação de preço do Metered; exigir ramal próprio e `no-store` na edge; validar host e `turns:` 443; TTL que cobre a ligação inteira (a Cloudflare corta a alocação quando a credencial expira); o gathering do JsSIP atrasa o SDP com UDP bloqueado; o sensor de rota prova uso, não necessidade; desvio também por não atendimento. Exigência para dar o F3 por resolvido: chamada real bidirecional com UDP bloqueado.

## PRs

### PR 7.1 — sensor de rota da mídia + aviso do ramal offline (F3/F2) — `[sem migration · sem edge · Publish]`

- [ ] `resumirStats` lê o par de candidatos ativo (`transport.selectedCandidatePairId`, com recuo para `candidate-pair` `nominated` + `state='succeeded'`) e devolve `rota: { local: 'host'|'srflx'|'prflx'|'relay'|null, remoto: idem, protocolo: 'udp'|'tcp'|null, relayProtocolo: 'udp'|'tcp'|'tls'|null }`. Sem par → `rota: null` (ausente ≠ zero). `v` passa a 2. O CHECK do banco só exige `v` presente e ≤2 KB: **sem migration**.
- [ ] Testes em `qualidade-audio.test.ts`: par selecionado por `transport`; recuo pelo `nominated`; sem par → `null`; candidateType desconhecido → `null`. Falsificar: trocar `local` por `remoto` na leitura → vermelho com controle verde na mesma invocação.
- [ ] `RamalIndicator` offline/sem ramal: linha de ajuda "Com o ramal offline, ligações para ele não tocam neste navegador." Teste do componente.
- [ ] Doc: `docs/agent/telefonia.md` §Qualidade (campo `rota`, v2) e correção do risco "NAT simétrico" no §Estado de uso.
- **Sinal de uso (denominador):** `select qualidade_audio->'rota'->>'local', count(*) from call_log where qualidade_audio->>'v' = '2' group by 1;`. `relay` prova que o relay foi **usado**, não que era necessário; e 0 byte recebido sem relay não prova que o TURN resolveria (Codex). Limite conhecido: a amostra só existe para ligação atendida com ≥5 s em `established` (Fase 6), então a ligação que nem conecta fica de fora. Quem cobre essa é o `track` de ICE falho do PR 7.2.

### PR 7.2 — edge `telefonia-turn-creds` + front com degradação para STUN (F3) — `[sem migration · edge nova · Publish]`

- [x] `supabase/functions/telefonia-turn-creds/{index.ts,versao.ts,nucleo.ts,nucleo_test.ts}`. `nucleo.ts` puro: `filtrarIceServers(resposta)` e `montarPedidoCloudflare(keyId, ttl)`. Testes Deno: URL fora de `stun:/turn:/turns:` cai; entrada sem `urls` cai; lista vazia → erro `resposta_invalida`.
- [x] Registro nos 6 gates: `sonda-versao-contrato_test.ts` (mapa), `sonda-fingerprints.ts` (`bun run sonda:fingerprint -- --write`), `edges:typecheck` (lock se pedir), `edges:sintaxe`, `test:edges`, `sonda:bump`/`sonda:nova`.
- [x] Teste vitest que lê a edge como texto: a sonda vem antes do `fetch` para a Cloudflare; não há `console.log` do token; sem secret → 503 `turn_nao_configurado`. **Feito de outro jeito:** a prova é COMPORTAMENTAL, em Deno (`index_test.ts`: sonda com ZERO fetch; sem secret → 503 `turn_nao_configurado`), mais forte que ler a fonte como texto. A edge só loga `status`/`codigo`, nunca o token.
- [x] `src/lib/call/ice-servidores.ts` (`CacheIce`: `precisaRenovar(agora)`, `guardar(lista, expiraEm)`, `lista()`), `buscarIceServers(invoke, timeoutMs)` que devolve `{ ok: true, iceServers, expiraEm } | { ok: false, codigo }` e nunca lança. Testes: timeout → `{ok:false, codigo:'timeout'}`; erro da edge → código; lista vazia → `resposta_invalida`; renovação só abaixo de 10 min. **Feito de outro jeito:** a API ficou `paraLigar(agora)`/`garantir(agora)`, e a régua é a vida restante ≥ 3 h (`MARGEM_LIGACAO_MS`), não 10 min: a Cloudflare corta a alocação no vencimento e a ligação em curso não troca de credencial (Codex).
- [x] `SipClient.definirIceServers(lista | null)`; teste em `sip-client.test.ts` de que o `pcConfig` do `ua.call` usa a lista definida e volta ao STUN padrão com `null`. Testes em `sip-client.turn.test.ts` (arquivo novo, fora do ímã de conflito).
- [x] `WebRTCCallContext`: busca no boot (paralela, não bloqueia o registro) e antes de ligar/atender quando `precisaRenovar`. Falha → `track('telefonia.turn_indisponivel', { codigo })` uma vez por página. Testes no `WebRTCCallContext.test.tsx`: edge falha → `makeCall` segue e o `track` sai uma vez; edge ok → `definirIceServers` recebe a lista. Testes em `WebRTCCallContext.turn.test.tsx`.
- [x] `SipClient`: `iceconnectionstatechange` = `failed` → evento `iceFalhou`; o contexto manda `track('telefonia.ice_falhou', { direcao, turn: boolean })`. Cobre a ligação que não chega a ter amostra de qualidade.
- [x] Manifesto: `ice-servidores.ts` + teste no módulo telefonia.
- Entregue no PR 7.2 (2026-12-14). Falsificação: 8 sabotagens (margem 3 h, dedup do `emVoo`, edge sem check de ramal, filtro com host livre, SipClient ignorando a lista, `iceFalhou` sem dedup, contexto sem esperar a credencial, `track` sem dedup), todas vermelhas com controle verde na mesma invocação.
- [ ] Deploy: edge **dormente** até o founder cadastrar os secrets; `pendencias:deploy` decide; founder autoriza.
- [ ] **Homologação antes de dar por resolvido (Codex):** ligação real feita e recebida com UDP bloqueado na máquina da vendedora (ou em teste com `iceTransportPolicy: 'relay'` e só o `turns:` na 443), áudio nos dois sentidos, e uma ligação com credencial de TTL curto forçado para ver o fim previsto. Produção segue com `iceTransportPolicy: 'all'`.

### Fora de PR (founder)

- [ ] **TURN:** criar conta/app Cloudflare Realtime TURN, gerar a chave e cadastrar `CLOUDFLARE_TURN_KEY_ID` e `CLOUDFLARE_TURN_KEY_API_TOKEN` nos secrets do Supabase. Depois: deploy da `telefonia-turn-creds` e sonda.
- [ ] **F2:** no painel Nvoip, regra de desvio do ramal da vendedora para o celular dela quando não registrado (e, se quiser, quando não atende em 20 s). Perguntar ao suporte se existe webhook de chamada entrante (abre o (a) como "chamada perdida") e se a Nvoip oferece TURN próprio.
- [ ] **Publish** de 7.1 e 7.2.
- [ ] **VAPID:** nada a fazer. O par já existe desde 2026-06-10 (`enviar-push`). Só volta a ser pendência se o (a) for aberto.
