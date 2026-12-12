# Telefonia (WebRTC) — referência operacional

> Subsistema de chamadas. A guarda da lente "Ver como" sobre a ligação está em `docs/agent/impersonation.md`.

## WebRTC é o ÚNICO backend ativo (desde 2026-06-06)

- `useCallBackend()` (`src/hooks/useCallBackend.ts`) retorna WebRTC **incondicionalmente**; `useWebRTCCall` é só `return useWebRTCCallContext()`. O **Nvoip click-to-call foi descontinuado da UI** (`useNvoipCall`/`NvoipDialer` = **código morto**; não há mais toggle de backend em `/settings`). Doc/código que fale em "dois backends + toggle" é histórico.
- Vendedor liga **direto pelo navegador** (JsSIP + SIP over WebSocket), áudio bidirecional `localStream`/`remoteStream`.

## Estado de uso (piloto desde 2026-11-25)

- Congelada pelo M-41 de 2026-10-12 a 2026-11-25 (20 tentativas em `call_log` entre 28/05 e 09/06, 0 `farmer_calls`). **Descongelada só a telefonia** para piloto com 1 vendedora no único ramal de `vendor_sip_credentials`; WhatsApp/Rota seguem em `rotasCongeladas` do mesmo módulo no manifesto.
- **Critério de saída do piloto** (Codex): ela escolhe o discador em ≥8 dos últimos 10 contatos, com áudio bilateral, e `call_log`/`farmer_calls` batem com o extrato da Nvoip. Baixa adesão com telefonia funcionando → revisar o fluxo comercial; falha comprovada do provedor → comparar Zenvia/Twilio no mesmo roteiro.
- Riscos conhecidos antes de ampliar: só STUN público (sem TURN — ramal registra e fica mudo atrás de NAT simétrico); entrante só com aba aberta; **não há gravação de áudio**, só transcrição Deepgram no navegador. **Resolvido na Fase 2 (plano 2026-12-11):** a entrante segue a mesma regra da saída (desconhecido não grava; o switch do modal manda), a transcrição só liga depois do fim do aviso, o mudo corta também o canal da vendedora, e a transcrição tem fronteira por sessão (`sessao` no `useTranscription`).
- Staff sem ramal: o Provider monta, `nvoip-sip-creds` devolve 403 e o estado vai a `error` sem toast no boot; o `CallDialerView` mostra o estado de erro com a mensagem da edge ("peça ao master para cadastrar").

## Fonte ÚNICA da ligação

- `<Dialer/>` (`src/components/call/Dialer.tsx`) renderiza o `WebRTCDialer` (lazy). **Toda ligação passa por `WebRTCCallContext.makeCall`** (+ `acceptIncoming` p/ entrante) — todos os callsites passam por aqui (`AgendaTodayList`, `Telefonia`, `FarmerCalls`). UI compartilhada: `CallDialerView` (`src/components/call/CallDialerView.tsx`).
- ⚠️ **WebRTC NÃO passa pelo Supabase → fura o write-guard do client.** A lente "Ver como" guarda `makeCall`/`acceptIncoming` com `isLensActive()` **na fonte** (ver `docs/agent/impersonation.md`).

## Reconhecimento do número (decide gravar E registrar)

- **`call_log.recorded` = houve conteúdo transcrito** (não "o aviso tocou"): o insert nasce `false` e o `consumirSessao` marca `true` só quando persiste a sessão com turnos.
- **Quem decide gravar (aviso + transcrição): `forceRecord` explícito MANDA nos dois sentidos** — `record = opts?.forceRecord ?? shouldAutoRecord(kind)`. `false` = o cliente pediu para não gravar, **mesmo sendo cliente conhecido** (antes `false || auto` reacendia). Ausente → regra automática. Na Central o switch mora na **página** (`Telefonia.tsx`): discador, "religar" do histórico e "ligar de novo" do card seguem o mesmo valor, e ele re-arma (ligado) após cada discagem. Plano: `docs/superpowers/plans/2026-12-11-telefonia-central-melhorias.md`.
- **Ordem do `makeCall` (nada preso em `ringing`):** telefone → `SipClient.isRegistered()` → cunha atendimento → resolve número → **microfone** → só então `logCallStart` → aviso LGPD → INVITE. INVITE que lança depois do insert fecha a linha como `failed`. Toda escrita do `call_log` devolve `ResultadoRegistro` (supabase-js não lança) e passa por `registrar()` (`src/lib/call-log/aviso-falha.ts`: toast + `telefonia.historico_falhou`). Funil de diagnóstico em `trackLigacao` (`telemetria.ts`, allowlist sem telefone/nome); o sinal DECISIVO de uso é o próprio `call_log` (servidor).

- **Quem é o dono do número = RPC `resolver_cliente_por_telefone`** (via `resolveCustomerByPhone`, o ponto único — ligação feita, recebida e o modal de entrada). Compara **só dígitos** (sufixo de 8): `customer_contacts` antes de `profiles`, perfil de staff não conta, placeholder de dígito repetido (`99999999`) não identifica ninguém. O sufixo ignora o DDD de propósito: só 15 de 5.392 perfis guardam DDD. **Exceção deliberada da onda D (PII por carteira):** a RPC responde a QUALQUER staff, sem carteira — devolve só identidade (cliente; e nome+cargo da pessoa de contato quando o número é de `customer_contacts`), nunca telefone/e-mail/documento/endereço. Não estenda o retorno: PII sai pelas fontes mascaradas (`docs/historico/clientes-onda-d-pii-carteira.md` §4b). **Nunca** volte a casar telefone com `ILIKE` sobre o texto cru — o cadastro guarda `99999-9999` e o hífen derrubava 96% das carteiras (2026-10-10, `docs/historico/bugs-resolvidos.md`).
- **Telefone compartilhado é comum** (19% dos clientes): sem dono único na carteira de quem liga, o número segue `cliente` (grava) com `customerUserId` null — a vendedora associa em `/farmer/calls/pending-link`. Nunca escolha um cliente ao acaso.
- **`farmer_calls` nasce no fim da ligação gravada, CONECTADA e com conteúdo — pelo `endCall` OU pelo fim remoto.** A sessão é explícita (`sessaoRef`): nasce no `makeCall`/`acceptIncoming` com o próprio telefone/atendimento, vira `estabelecida` só ao conectar e é consumida UMA vez (`consumirSessao`; o `endCall` a consome ANTES do `hangUp`). Três invariantes, cada um com teste que falsifica: **(1)** sessão que não conectou não persiste — o `useTranscription` só zera os turns ao conectar, então antes disso o ref tem a conversa da ligação ANTERIOR; **(2)** uma ligação por vez — o `makeCall` recusa com outra em curso (entrante já é recusada pelo SipClient com 486); **(3)** o efeito terminal que persiste fica declarado DEPOIS do que sincroniza os turns, senão o último turno que chega junto com o BYE fica fora.
- **`call_log.farmer_call_id` (A9, PR 3.4):** gravado no `persistCallSession` logo depois do insert em `farmer_calls`, via `vincularFarmerCall(sipCallId, id)`, só em linha ainda sem vínculo, contando linhas (0 = `zero_linhas`, avisado por `registrar`). Guarda só o id: o conteúdo segue no `farmer_calls`, sob o expurgo de 90 dias de lá, e a FK `ON DELETE SET NULL` cobre a remoção. Sem backfill.

## Segredos & LGPD

- **Credenciais SIP NUNCA em `VITE_*`** (vazaria no bundle público) — servidas pela Edge Function **`nvoip-sip-creds`** (auth + role employee/master via `authorizeCronOrStaff`). **Ramal é POR VENDEDOR** (`vendor_sip_credentials`, master cadastra em `/admin/sip-credentials`): sem ramal próprio → 403. **Não existe ramal compartilhado** — o fallback para `NVOIP_SIP_USER`/`PASS` do env entregava a senha do ramal master a qualquer staff e foi removido no lote 2 do scanner (2026-11-14); env que sobra: `NVOIP_SIP_WSS`/`DOMAIN`.
- **Token OAuth da Nvoip** (edge `nvoip-calls`, click-to-call legado) mora em `nvoip_oauth_cache` (só service_role), **nunca** em `company_config` — que o staff lê pelo client. Uma CHECK em `company_config` barra a volta.
- **LGPD:** MP3 de aviso (`public/preroll/aviso-gravacao-lgpd.mp3`) é mixado no `localStream` via `mixPrerollWithMic` (Web Audio API); URL em `VITE_NVOIP_SIP_PREROLL_URL`.
- **Retenção do `call_log` (90 dias):** `display_name`, `phone_raw`, `phone_normalized` e `source_payload` são anulados pelo MESMO expurgo diário do M-36 (`private.expurgar_conteudo_conversas`, cron `lgpd-expurgo-conversas-diario` 04:40 UTC) — não crie função/cron paralelo; estenda essa (molde TRAVA→PRE→REPLACE→PÓS). Ficam o registro da ligação, `customer_user_id`/`matched_contact_id` e `caller_id_used` (número da empresa). **Agrupar/re-resolver por número só vale dentro dos 90 dias**; linha antiga não tem telefone nem nome — o front resolve pelo vínculo ou esconde o "religar".
- **Legal hold (call_log, farmer_calls, farmer_copilot_sessions, whatsapp_conversations):** só o **master** marca/libera, via RPC `public.definir_legal_hold(tabela, id, ativo, motivo)` (motivo obrigatório nos dois sentidos, trilha em `legal_hold_auditoria`). A guarda `private.guarda_legal_hold` barra o app (`authenticated`/`anon`) de gravar hold e de mexer na coluna-relógio do expurgo (42501). Provas: `db/test-retencao-lgpd-call-log.sh`, `db/test-legal-hold-so-master.sh`.

## Histórico da Central (`/telefonia`, Fase 3.2)

- **Paginado** (`useCallLog` = `useInfiniteQuery`, 50 por página): `.range()` com ordem `started_at desc, id desc` — sem o `id` de desempate duas ligações no mesmo instante trocam de lugar e uma cai entre páginas. Offset desliza quando entra ligação nova: `achatarPaginas` descarta o id repetido.
- **Erro nunca vira vazio:** 1ª página com erro → `EmptyState` "Não foi possível carregar" + tentar de novo; erro ao carregar mais mantém as linhas. `useMissedCount` lança no erro (e no `count` ausente) → o badge some, nunca "0".
- **Busca por dígitos** (`src/lib/call-log/busca-digitos.ts`) em `phone_normalized` via `ilikeContainsPattern`; ≥3 dígitos, tira o +55. **Fica FORA da URL** (telefone = PII); só a aba vai para `useUrlState` (`?aba=`). Linha expurgada pela retenção (sem número) não aparece na busca — esperado.
- O pending-link e o `AssociarClienteDialog` ainda buscam perfil por `ilikeOr(['phone'])` na view mascarada `v_perfil_contato`, que não tem coluna só-dígitos: migrar exige migration (coluna derivada na view). Residual em aberto.

## Histórico que resolve (Fase 3.3)

- **Baixa de perdida é POR ITEM** (`acknowledgeMissedIds`): ao religar (todas as perdidas daquele número no grupo) ou no botão "resolvida". Abrir a aba Perdidas **não** dá baixa em nada. A escrita usa `useAuth().user` e é recusada sob a lente; só linha da própria vendedora (RLS `call_log own update`). O UPDATE conta linhas com `.select('id')`: **0 linhas = falha** (`zero_linhas`, toast + `telefonia.historico_falhou`), porque a RLS recusa em silêncio.
- **Tentativas agrupadas** (`src/lib/call-log/agrupar-tentativas.ts`): chave = dia local + `farmer_id` + `phone_normalized`, dentro do separador de dia. Linha sem número (expurgada) nunca agrupa. Agrupa só o que já foi carregado; com página pendente, o último dia mostra "N+".
- **Aba Time:** "por <vendedora>" pela `v_perfil_equipe` (`useCallLogVendedoras`, só `user_id, name`). Leitura falhou → "vendedora não identificada", nunca o id cru.

## Cleanup crítico do microfone

- `useWebRTCCall` guarda `rawMicRef` (da `getUserMedia`) e `prerollCloseRef` **separados** do `localStream` mixado. Em `endCall`/unmount, ambos fecham **antes** de `SipClient.hangUp` → libera o microfone físico (red dot apaga na hora).
