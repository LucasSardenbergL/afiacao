# Telefonia — Fase 6 "Qualidade, conciliação e KPIs" (plano próprio)

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. Passos em checkbox.

**Goal:** a Central mostra quanto a vendedora (e o time) atende, perde e fecha; cada ligação guarda como foi o áudio nos dois sentidos; e o `call_log` pode ser conferido contra o extrato da Nvoip.

**Origem:** plano-mãe `2026-12-11-telefonia-central-melhorias.md`, seção G (G2, G3, G5) e "Fases 3–7".

**Portão:** "critério de saída do piloto". O founder deu override para seguir sem esperar sinal (o sensor mede a partir de 26/12). A última ligação real em `call_log` é de 09/06/2026, então tudo aqui nasce **sem dado de prod para validar**: cada número degrada para "sem dado", e nenhum deles vira 0.

**Estado conferido em `origin/main` (`73c018ba5`, 2026-12-13):** `git grep "qualidade_audio\|calcularKpis\|calls/history/search"` vazio. Nenhum PR de telefonia aberto (`gh pr list --search telefonia`). O `call_log` já aceita `source='cdr'` no CHECK desde a criação (`20260523120000_call_log.sql`), mas nada escreve esse valor.

## Diagnóstico por item

| ID | O que acontece hoje | Causa |
|---|---|---|
| G2 | Não se sabe se a ligação teve áudio nos dois sentidos. Ramal mudo atrás de NAT (Fase 7) e áudio de um lado só ficam indistinguíveis de "cliente não falou". | Ninguém chama `RTCPeerConnection.getStats()` |
| G3 | O critério de saída do piloto pede que `call_log` bata com o extrato da Nvoip, e não há extrato no sistema. | Não há leitor do CDR |
| G5 | A Central só lista ligações. Atendidas, perdidas, duração e taxa de resultado não aparecem em lugar nenhum. | — |

## PR 6.1 — KPIs na Central e na aba Time (G5) — **esta sessão**

**Deploy:** só front → **Publish** (founder). Sem migration, sem edge.

- [ ] `src/lib/call-log/kpis.ts` (puro): `calcularKpis(linhas, { inicioResultado })` devolve, para a janela:
  - `atendidas` = `status='ended'` (feita ≥3s ou recebida atendida, a régua da 4.2);
  - `perdidas` = recebida `missed`; `naoAtendidas` = feita `missed|busy|rejected|canceled`;
  - `duracaoMediaSeg` = média de `duration_seconds` das atendidas **com duração > 0**. O default da coluna é 0, então 0 é ausência, não "durou zero";
  - `taxaResultado` = linhas elegíveis com `resultado_comercial` / elegíveis. Elegível = as mesmas que mostram o card na 5.4 (encerrada ≠ `failed`, fora a recebida perdida) **e** iniciada depois de `inicioResultado` (a 5.4 foi publicada em 13/12; antes não havia onde marcar, e contá-las deflacionaria a taxa).
  - Cada número é `number | null`. `null` quando o denominador é 0 → a tela escreve "sem dado".
- [ ] `src/hooks/useCallLogKpis.ts`: lê os últimos 7 dias, só as colunas do cálculo, paginado com `.range()` + ordem estável (`started_at`, `id`) até página curta. Teto de 20 páginas (1.000 linhas): estourou → `incompleto: true` e a tela avisa, nunca número parcial calado. Escopo `minhas` filtra `farmer_id = effectiveUserId` (lente: leitura); `time` não filtra (a RLS de time já recorta, como a aba). queryKey começa com `call_log` → o fim da ligação já invalida.
- [ ] `src/components/telefonia/KpisTelefonia.tsx`: faixa de 4 números acima do histórico. A aba `time` (só gestor) troca o escopo. Erro de leitura → "Não foi possível carregar os números", nunca zeros.
- [ ] Testes: `kpis.test.ts` (tabela de casos, incluindo ausência), `KpisTelefonia.test.tsx` (sem dado, erro, incompleto, escopo time). Falsificação: sabotar uma regra por vez (0 como ausência, denominador vazio, filtro de data da taxa, recebida perdida fora do elegível) com controle verde na mesma invocação.

## PR 6.2 — coluna `call_log.qualidade_audio` (G2, banco)

**Destino escolhido: coluna no `call_log`, não o ledger.** Por quê:
- qualidade é **propriedade da ligação** (1 valor por `sip_call_id`), e o ledger `analytics_ledger_registrar` é de jornada, com dedup por dia e allowlist de evento. Lá, 2 ligações no mesmo dia colidiriam;
- a coluna cruza direto com status, duração e resultado nos KPIs e no diagnóstico de NAT da Fase 7, sem join por id técnico;
- a retenção acompanha a linha (o expurgo de 90 dias não precisa saber dela: não há PII);
- o PostHog (`trackLigacao`) é censurável e bloqueado no founder, então não serve de fonte.

Formato: `qualidade_audio jsonb` com CHECK `jsonb_typeof = 'object'` e chave `v` (versão), mais `qualidade_registrada_em timestamptz`. **Um escritor só** (o contexto WebRTC, no fim da ligação), escrita única (`qualidade_audio IS NULL`), sem dinheiro → a regra "sinal money-path nunca em jsonb multi-writer" não se aplica, e o jsonb evita 10 colunas para um diagnóstico.

- [ ] Ritual `lovable-db-operator`: pré-voo psql-ro (colunas atuais, triggers e policies de `call_log`), migration com timestamp, prova PG17 com falsificação (não-objeto recusa com 23514; a própria vendedora grava; outra não). `db:aplicar` **só com autorização explícita do founder**.

## PR 6.3 — coletar e gravar a qualidade (G2, front)

- [ ] `src/lib/call/qualidade-audio.ts` (puro): `resumirStats(report)` lê `outbound-rtp`/`inbound-rtp` de áudio e o `remote-inbound-rtp` (o que o outro lado recebeu de nós). Devolve `{ v: 1, envio: { bytes, pacotes, perdidosRemoto, jitterRemotoMs }, recebimento: { bytes, pacotes, perdidos, jitterMs }, rttMs }`. Campo ausente no relatório = `null`, nunca 0.
- [ ] Coleta barata: o `SipClient` amostra `getStats()` a cada 10s enquanto `established` e guarda só a última amostra; no fim, uma última leitura **antes** do `terminate` (com o PC fechado o `getStats` rejeita). O fim remoto usa a última amostra.
- [ ] Gravação: `registrarQualidade(sipCallId, q)` em `record.ts`, filtro `sip_call_id` + `farmer_id` real + `qualidade_audio IS NULL`. Lente recusa na fonte. Falha **não** toasta (é diagnóstico, não registro da ligação): `track('telefonia.qualidade_falhou')` + logger.
- [ ] Merge só depois do 6.2 aplicado (sem a coluna o PostgREST devolve 42703 em toda ligação).

## G3 — conciliação com o CDR da Nvoip: **pausada (bloqueio documentado)**

**O que a API oferece** (doc oficial: coleção Postman "Nvoip API v3" publicada em `nvoip-api.docs.buildwithfern.com`, lida em 2026-12-13):
- v2 legada `GET /v2/calls/history?type=&date=`: `date` = `today`/`yesterday`/vazio (48h), `type` = `inbound`/`outbound`/vazio. É o que a edge `nvoip-calls` já usa (action `call_history`, OAuth com `NVOIP_NAPIKEY`/`NVOIP_NUMBERSIP`/`NVOIP_USER_TOKEN`/`NVOIP_OAUTH_BASIC`);
- v3 `GET /calls/history/search`: `startDate`/`endDate` (até 31 dias, até 365 dias atrás), `startTime`/`endTime`, `phone`, `type`, `originChannel`, `limit`, cursor opaco (`hasMore`/`nextCursor`). Usuário secundário precisa de permissão de CDR e só vê o próprio ramal. Recursos novos aceitam **só OAuth 2.0** (ou chave API v3 `X-Nvoip-Api-Key` com escopo `call:query`).

**Por que parar aqui:**
1. **O formato da linha não está documentado**: a resposta é `data: list of any`, sem exemplo preenchido. Desenhar o parser sem ver uma linha real é fabricar o contrato.
2. A doc diz que a consulta **"não expõe identificadores internos"**. A conciliação por `sip_call_id` provavelmente não existe, e sobra número + horário (com o risco do telefone compartilhado, 19% dos clientes, e de duas ligações próximas ao mesmo número).
3. Não se sabe se as ligações do **ramal SIP (WebRTC)** aparecem nesse histórico ou só as de API/click-to-call (`originChannel` lista `api,torpedo` no exemplo).
4. Não se sabe se o OAuth v2 que temos vale na v3, nem se o usuário do token tem permissão de CDR.

**Desbloqueio (1 passo, do founder):** uma consulta real e read-only de ontem pela edge que já existe (`nvoip-calls`, action `call_history`, `date=yesterday`) ou pelo painel da Nvoip, trazendo **só as chaves e os tipos de uma linha**, sem valores (telefone é PII). Com isso o desenho da edge `nvoip-cdr-conciliar` sai assim:
- `authorizeCronOrStaff`, registro de execução (`_shared/registro-execucao.ts`), os 6 gates de edge, deploy decidido por `bun run pendencias:deploy`;
- lê a janela, concilia por (`farmer` ← ramal) + número + início ±60s, e na falta de casamento único **não escolhe ao acaso** (marca `ambigua` e conta);
- grava `source='cdr'` só para a ligação que o app não registrou, e na linha do app grava `last_synced_at` + a duração do provedor numa coluna dedicada (migration à parte), nunca no `source_payload` multi-writer;
- cron diário com `timeout_milliseconds` explícito.

## Fora de escopo

- KPIs por vendedora numa tabela (a aba Time mostra o total do time).
- Alerta automático de áudio ruim (primeiro medir, Fase 7 decide com a coluna cheia).
- F2/F3 (Fase 7).
