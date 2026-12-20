# Telefonia — Fase 5 "Discador" (plano próprio)

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:executing-plans. Passos em checkbox.

**Goal:** o discador da Central disca exatamente o que a vendedora vê, opera a URA durante a ligação, acha o cliente pelo nome e fecha cada ligação com o resultado comercial.

**Origem:** plano-mãe `2026-12-11-telefonia-central-melhorias.md`, seção E (E2, E3, E4, E6) e "Fases 3–7".

**Portão:** o mesmo da Fase 4. O sensor só mede a partir de 26/12, e o founder deu override para seguir sem esperar sinal (2026-12-12). Ainda não houve ligação real do piloto desde a Fase 4.

**Estado conferido em `origin/main` (`4c6e8d5e2`, 2026-12-13):** nenhum símbolo desta fase existe (`git grep enviarDtmf|resultado_comercial|analisarDiscagem` vazio). Não há PR de telefonia aberto.

## Diagnóstico por item (lido no código)

| ID | O que acontece hoje | Causa |
|---|---|---|
| E2 | `*` e `#` entram no campo, e o `normalizeBrPhone` os apaga em silêncio. Letras e texto colado também somem. Com 12 dígitos ou mais, sem 55 ou 0 na frente, o botão fica habilitado e disca lixo. `011 3333-4444` vira `01133334444`, 11 dígitos, e é "válido". Com 8 ou 9 dígitos, entra o DDD 37 sem aviso. | `valid = normalized.length >= 10` e o campo aceita qualquer coisa |
| E3 | O teclado só edita o número. Durante a ligação não manda tom, e a URA do cliente ("digite 2") fica sem saída. | Não há `sendDTMF` genérico: só o `transferViaDtmf` do spike |
| E4 | Enter no campo não faz nada. Não há busca por nome. Só se sabe quem é o número depois de ligar. | — |
| E6 | Nada registra o resultado comercial. O `farmer_calls` só nasce em ligação gravada, conectada e com conteúdo, e usa outro vocabulário (`farmer_call_result`). | Não há coluna em `call_log` |

## PR 5.1 — discagem honesta, Enter e DTMF (E2, E3, E4-Enter) — **esta sessão**

**Deploy:** só front, então **Publish** (founder). Sem migration e sem edge.

- [ ] **E2** `src/lib/telefonia/analisar-discagem.ts` (novo e puro, com dono no manifesto). `analisarDiscagem(entrada)` devolve `vazio | incompleto | valido | invalido`, com `numero`, `motivo` e `avisos`.
  - Aceita só dígitos, espaço, `()`, `-`, `.` e `+` na frente. Qualquer outro caractere dá `invalido` e nomeia o caractere.
  - Tira `+55`/`55` e o `0` de longa distância **só com aviso**.
  - Exige 10 ou 11 dígitos e DDD de 11 a 99 sem zero.
  - Com 11 dígitos, o terceiro tem que ser `9`. Fixo de 10 dígitos começa de 2 a 5.
  - Com 8 ou 9 dígitos, aplica o DDD padrão e avisa: "DDD 37 aplicado".
  - O `DialPad` mostra o motivo e os avisos, e só habilita "Ligar" com `valido`.
  - Antes da ligação, `*` e `#` ficam desabilitados: não existem num número de telefone.
- [ ] **E4-Enter** Enter no campo disca quando a entrada é `valido` e não há ligação.
- [ ] **E3** `SipClient.enviarDtmf(tom)`:
  - aceita um tom só (`0-9`, `*` e `#`);
  - exige sessão `established`;
  - devolve boolean e nunca lança.

  `ctx.enviarDtmf(tom)` é guardado pela lente, **na fonte**. O `DialPad` recebe `emChamada` e `onDtmf`. Durante a ligação, o teclado vira "teclado da ligação" (`*` e `#` voltam), cada toque manda o tom e mostra o eco do que foi enviado, e o campo do número não muda.
- [ ] Testes: `analisar-discagem.test.ts` (tabela de casos), `DialPad.test.tsx` (Enter disca, inválido não disca, `*` desabilitado antes da ligação, tecla vira DTMF em ligação), `sip-client` (tom inválido e sem sessão recusam), contexto (`enviarDtmf` sob a lente não chama o `SipClient`).
- [ ] Falsificação com controle verde na MESMA invocação: sabotar uma camada por vez (regra do 9, guarda da lente, ramo DTMF do DialPad, Enter) e exigir vermelho só no teste dela.
- [ ] `heavy bun run typecheck:app`, `bun lint`, testes da telefonia e `manifesto.gate`, com `exit 0` colado no PR.

## PR 5.2 — prévia de quem é o número e busca por nome no Cmd-K (E4)

**Deploy:** Publish. Sem migration, a não ser que a fonte da carteira exija (decidir no pré-voo).

- **Prévia:** com a entrada `valido`, `resolveCustomerByPhone` roda com debounce de 400ms e mostra "Cliente: Nome", o contato, ou "Número desconhecido". Erro mostra "não consegui identificar", nunca "desconhecido" (D9: falha não vira ausência). A resposta velha é descartada se o número mudou.
- **Cmd-K:** `useRegisterCommands` registra "Ligar para <cliente>" para os contatos com telefone da carteira de quem está logado, só com a Central montada. O `perform` preenche o discador. **Não disca sozinho**: a vendedora confere e liga. A fonte da carteira e o teto de linhas (PostgREST capa em 1.000) se decidem no pré-voo, procurando o hook de carteira que já existe.
- O telefone não vai para a URL nem para o `track()` (PII).

## PR 5.3 — migration do resultado comercial (E6, banco)

**Por que precisa de migration:** o `call_log` não tem onde guardar. O `farmer_calls.call_result` cobre só a ligação gravada com conteúdo, e o vocabulário dele (`contato_sucesso`, `caixa_postal`…) não é comercial. Reaproveitar `notes`/jsonb fere a regra do sinal em coluna dedicada com um escritor só.

- Colunas `call_log.resultado_comercial text` com CHECK no vocabulário de `DESFECHOS` (`venda_realizada`, `interesse_futuro`, `sem_interesse`, `nao_atendeu`, `reagendado`, o mesmo do plano tático, sem domínio novo) e `resultado_registrado_em timestamptz`.
- Escrita pela própria vendedora na linha dela (RLS `call_log own update` já existe). Avaliar no pré-voo se a guarda do legal hold ou outro trigger barra a coluna.
- Ritual `lovable-db-operator`: migration com timestamp, pré-voo via psql-ro (`pg_get_functiondef` dos triggers de `call_log`, policies), prova PG17 com falsificação (valor fora do CHECK recusa com a SQLSTATE esperada, e outra vendedora não grava). `db:aplicar` **só com autorização explícita do founder**.
- **Deploy:** migration (founder autoriza o `db:aplicar`).

## PR 5.4 — resultado comercial ao encerrar (E6, front)

- O card da ligação encerrada mostra os 5 botões (`DESFECHOS`, um toque) e grava na linha do `call_log` pelo `sip_call_id`, contando linhas (0 = `zero_linhas` avisado por `registrar`). A gravação é guardada pela lente na fonte e emite `track('telefonia.resultado_registrado')` sem telefone nem nome.
- Também aparece em entrante atendida, e o histórico mostra o rótulo (`rotuloDoDesfecho`).
- Depende do PR 5.3 aplicado em produção: sem a coluna, o PostgREST devolve 42703, e o botão avisa a falha, nunca finge sucesso.
- **Deploy:** Publish, depois da migration.

## Fora de escopo

- DTMF pelo teclado físico (só clique/toque nesta fase).
- Validar o telefone dentro do `makeCall` para os callsites que leem do banco (agenda, farmer).
- G* (Fase 6), F2 e F3 (Fase 7).
