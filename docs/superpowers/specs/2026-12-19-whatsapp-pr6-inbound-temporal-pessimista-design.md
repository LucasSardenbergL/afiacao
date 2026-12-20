# PR-6 (#4598) — núcleo temporal PESSIMISTA do inbound (decisão B, 2026-12-19)

> Substitui a parte temporal de `whatsapp_inbound_registrar` (migration `20261213120000_whatsapp_disparo_rota.sql`)
> e a admissão temporal da edge `whatsapp-inbound`. Spec-mãe do PR: `2026-12-11-whatsapp-pr6-motor-disparo-rota-design.md`.
> Contrato em produção que **não muda**: `20261212090435_whatsapp_consentimento_unico.sql` (tabela única, triggers, `vigente`).
> Revisão Codex do desenho: D1 REPROVAR (7 P0 + 7 P1, núcleo sem contraexemplo em 1.680 intercalações) → esta versão (D2).

## 0. Por que (o diagnóstico)

Nove rodadas Codex (r7..r15) sem convergir; na r15 duas correções viraram regressões. Raiz: o inbound tentava
**reconstruir autorização positiva** (VOLTAR antes do OFERTAS, PARAR antes do aceite) a partir de um histórico cuja
ordem é incerta — dois relógios (provedor e banco), entrega fora de ordem, reentrega, lotes recusados.

**Princípio:** na dúvida temporal, **exigir nova manifestação do cliente**. Troca-se complexidade por perda deliberada
de alcance (precisão > recall, money-path). Decisão tomada por Claude + Codex (founder delegou).

## 1. Vocabulário e hipóteses

| Símbolo | Definição | Onde mora |
|---|---|---|
| **L** | a LINHA do telefone: as variantes com/sem o 9 da chave BR (`whatsapp_consentimento_variantes`); estrangeiro = só a própria chave | — |
| **st** | status da linha antes da mensagem: `opt_out` se QUALQUER conversa da linha está em `opt_out`; senão o da própria conversa (conversa nova nasce `unknown`) | `whatsapp_conversations` |
| **rec(m)** | **primeira gravação** da mensagem = `now()` da transação que a registrou = `whatsapp_messages.created_at` | `whatsapp_messages` |
| **ts(m)** | horário do provedor, **decodificável**: segundos Unix inteiros em `[2010-01-01, 9999-12-31]`, **inclusive futuro**; fora disso NULL | `whatsapp_messages.wa_timestamp` |
| **m̂(m)** | instante CONSERVADOR da manifestação = `ts − δ`, com **δ = 5 s** | — |
| **d(e)** | instante da DECISÃO de `e` = `clock_timestamp()` depois das travas | — |
| **S(L)** | **corte de parada** = `GREATEST(max evento_em dos fatos 'inbound_parar' da linha (qualquer finalidade), max(GREATEST(ts, created_at)) das mensagens de parada das conversas da linha)`; NULL se não houve parada | fatos + mensagens (`whatsapp_inbound_linha`) |
| **R(L)** | **reabertura** = `max(reabertura_em)` das mensagens das conversas da linha | `whatsapp_messages.reabertura_em` (coluna nova) |
| **admitir** | a edge diz se a mensagem pode transicionar positivamente: `false` em lote com mensagem ilegível (422) | parâmetro obrigatório `p_admitir` |

**Hipóteses** (a garantia da §4 vale sob elas, e só sob elas):
- **H1 — relógio do provedor:** o carimbo da Meta não está ADIANTADO mais de δ = 5 s em relação ao instante real
  (servidores sincronizados por NTP; o carimbo é truncado ao segundo, o que só o ATRASA). Adiantamento observável
  (`ts > rec`) é recusado; o não observável até δ é absorvido por `m̂ = ts − δ`.
- **H2 — relógio do banco:** `now()`/`clock_timestamp()` não regridem no intervalo considerado.
- **H3 — evidência visível:** toda parada que chegou ao banco está em `whatsapp_messages` ou num fato (garantido pela
  edge nova; a janela da edge antiga é fechada pelo gate de prontidão, §6).

Propriedade-chave: **todo PARAR grava `evento_em = GREATEST(ts, d)` ≥ sua decisão**. Logo `S(L) ≥ d(P)` para todo PARAR
já processado, e "posterior a S" já implica "posterior à decisão do PARAR" — sem comparar dois relógios.

## 2. As seis regras

1. **Primeira gravação imutável.** Toda mensagem é registrada na primeira vez que a RPC a vê, **inclusive positivos de um
   lote recusado (422)** — gravados SEM transição. Reentrega é `duplicata`: nunca re-transiciona. Nenhuma fonte nova de
   consentimento. A evidência não se apaga pelo app: conversa com mensagem inbound não é excluída por client (gatilho
   novo; a retenção LGPD só anula conteúdo e preserva a linha). Fronteira declarada: protege-se desde a primeira
   GRAVAÇÃO (dois lotes diferentes com o mesmo id: vale o primeiro gravado — seguro pelo teorema, porque toda parada
   identificável do outro lote também vira fato, regra 2).
2. **PARAR sempre vence.** Texto ou legenda; em qualquer lote (inclusive 422). Linha inteira → `opt_out`. BR: dois fatos
   duráveis idempotentes (`ON CONFLICT (wa_message_id, finalidade)`) com `evento_em = GREATEST(ts, d)`. Reentrega completa
   o fato faltante (com o `d` de agora — pode divergir do primeiro; mais conservador) e não toca o que já está completo.
   **Parada ilegível mas identificável** (remetente válido + palavra de parada em `text.body` ou em qualquer legenda,
   num objeto que o parser recusa — sem `id`, tipo trocado, timestamp ruim) também vira fato, com `wa_message_id`
   = o `id` dela se for texto válido, senão `sem-id:<sha256 do objeto>` (idempotente na reentrega). Remetente
   ilegível: não há linha a bloquear — limite declarado, e o lote segue 422.
3. **VOLTAR só reabre.** Qualifica se: texto exato, `admitir`, `ts ≠ NULL`, `ts ≤ rec`, e `S = NULL ou m̂ > S`. Ao
   qualificar: grava `reabertura_em = d` na própria mensagem (R) e, se `st = opt_out`, reabre as conversas da linha cujo
   cliente o último PARAR durável cobriu (opção B, inalterada). VOLTAR **nunca** é consentimento.
4. **OFERTAS exige manifestação nova.** Aceite só se: texto exato, `admitir`, BR, conversa terminando em `opt_in`,
   `ts ≠ NULL`, `ts ≤ rec`, e **(S = NULL) ou (R > S e m̂ > R)**. `aceito_em = m̂`. Já existe aceite vigente do telefone
   ⇒ nada (o anterior fica). Os demais cortes são do contrato: o trigger `aceite_antes` recusa aceite com
   `evento_em ≥ aceito_em` que alcance telefone OU cliente (PARAR de outro telefone do cliente, revogação de staff).
   **O opt-out que exige VOLTAR é o da LINHA**; o do cliente é cronológico (OFERTAS em A depois de PARAR em B é nova
   manifestação; a proposta continua vetada por `opt_out_cliente` enquanto a conversa de B ligada a ele seguir em opt_out).
5. **Identidade e concorrência.** UM helper `whatsapp_vinculos_largos(chave)` = união de cadastro, contato comprador,
   conversas da linha e o conjunto do contrato, cada telefone lido pela chave do PR-6, pela leitura com `+` e pelas
   variantes (`whatsapp_phone_candidates` — pega `'(37) 9888-7777 (whats)'`). Três consumidores: descoberta do cliente da
   revogação, ambiguidade do titular, veto `telefone_compartilhado`. Prova POSITIVA de titular só pela chave estrita do
   contrato. Depois de gravar o fato de 'ofertas', a RPC **confere** se a coluna foi desperdiçada enquanto existe cliente
   descoberto sem cobertura (vínculo editado entre a leitura e o congelamento do trigger) ⇒ `40001` (a edge devolve 503,
   a Meta reentrega). 2+ descobertos sem conversa: só 1 cabe na coluna — o omitido pode receber marketing em OUTRO
   telefone apesar do PARAR (limite já aceito, consequência declarada).
6. **Prontidão e reserva.** (a) Gate `whatsapp_inbound_pendencia(chave)` em TODA reserva de template pago (topo da
   reserva comum, todas as origens) e no destino do motor: `inbound_nao_reconciliado` enquanto o marco é NULL;
   `parada_sem_fato` (mensagem de parada da linha sem os 2 fatos); `linha_incoerente` (há S, não há `R > S` e alguma
   conversa da linha não está em opt_out — escrita tardia da edge antiga). (b) Reserva final do motor reexecuta
   `whatsapp_disparo_rota_elegibilidade` inteira com `p_ignorar_dedupe` = a própria dedupe (sends e ledger; inclusive
   retries), depois das travas e com a configuração relida.

**Eliminado:** as duas buscas históricas de VOLTAR, a extensão condicional `v_evento_of`, a comparação independente dos
dois relógios.

**Integridade de `whatsapp_messages`** (gatilho novo, BEFORE INSERT OR UPDATE): `wa_message_id`, `conversation_id`,
`direction`, `type`, `wa_timestamp`, `created_at` e `reabertura_em` são imutáveis no UPDATE (status e expurgo de conteúdo
seguem livres); `reabertura_em` só nasce pelo dono de `whatsapp_inbound_registrar` (SECURITY DEFINER), em mensagem
`in`/`text` com `wa_timestamp ≤ created_at ≤ reabertura_em`.

## 3. Tabela de transições

Precedência (exclusiva, nesta ordem): **duplicata → PARAR → admitir = false → VOLTAR qualificado → st = opt_out → demais.**

| # | Entrada | Conversa(s) | Fatos (BR) | R | Aceite | `last_inbound_at` |
|---|---|---|---|---|---|---|
| D1 | reentrega, payload PARAR, BR com < 2 fatos dela | todas da linha → `opt_out` | completa o faltante, `GREATEST(ts, d)` | — | — | não |
| D2 | reentrega, demais | nada | — | — | — | não |
| T1 | PARAR (texto/legenda/ilegível identificável), qualquer `admitir` | todas da linha → `opt_out` | 2 fatos `GREATEST(ts, d)`; trigger revoga `aceito_em ≤ evento_em` | — | — | sim |
| T2 | não-parada, `admitir = false` | nada (conversa nova: `unknown`, ou `opt_out` herdado da linha) | — | — | não | sim, exceto `system` |
| T3 | VOLTAR qualificado (regra 3), `st = opt_out` | reabre as cobertas (opção B) | — | `d` | não | sim |
| T4 | VOLTAR qualificado, `st ≠ opt_out` | promoção `unknown → opt_in` | — | `d` | não | sim |
| T5 | qualquer outra mensagem, `st = opt_out` (VOLTAR não qualificado, OFERTAS, texto, áudio, imagem, system) | nada | — | — | não | sim, exceto `system` |
| T6 | OFERTAS, `st ≠ opt_out`, regra 4 OK, sem aceite vigente do telefone | promoção | — | — | **cria** (titular estrito ou sem titular) | sim |
| T7 | OFERTAS, `st ≠ opt_out`, regra 4 falha ou já há aceite vigente | promoção | — | — | não cria | sim |
| T8 | texto/áudio/imagem (inclusive VOLTAR não qualificado), `st ≠ opt_out` | promoção | — | — | não | sim |
| T9 | `system` sem parada, `st ≠ opt_out` | nada | — | — | não | não |

Positivo temporalmente inválido (sem ts, `ts > rec`, antes do corte) ainda PROMOVE `unknown` (é texto real) — só não
transiciona consentimento nem reabre. `last_inbound_at` abre a janela de 24h: no motor ela só VETA; na edge de texto
livre (`whatsapp-send`) ela autoriza atendimento — mensagem real do cliente abre a janela de serviço da Meta mesmo num
lote 422; `system` (reação etc.) não abre.

## 4. Prova de segurança (contra a ordem VERDADEIRA dos fatos)

`m(e)` = instante real da manifestação; `a(e)` = chegada física. Físico: `m(e) ≤ a(e) ≤ rec(e) ≤ d(e)` (H2). H1:
`m(e) ≥ ts(e) − δ = m̂(e)`.

**Teorema.** Sob H1–H3, se ao fim de qualquer sequência de entregas (ordem, duplicatas, lotes 422, concorrência entre
as variantes) existe aceite `inbound_palavra` vigente de um OFERTAS `O` na linha L, então: (i) nenhum PARAR `P` da linha
tem `m(P) ≥ m(O)`; e (ii) para todo PARAR `P` com `m(P) < m(O)` existe VOLTAR `V` com `m(P) < m(V) < m(O)`.

*Prova.* A trava da LINHA serializa as decisões dos eventos da linha. Seja `P` um PARAR da linha.
- `P` decidido DEPOIS de `O`: `evento(P) ≥ d(P) ≥ d(O) ≥ rec(O) ≥ m(O) ≥ m̂(O) = aceito_em` ⇒ o trigger revoga o aceite.
  Contradição; logo todo `P` foi decidido ANTES de `O`.
- `P` decidido antes de `O` ⇒ `S ≥ d(P) ≥ m(P)` na decisão de `O`. A regra 4 exige `R > S` e `m̂(O) > R`.
  (i) `m(O) ≥ m̂(O) > R > S ≥ m(P)`.
  (ii) Seja `V` o VOLTAR que gravou R: `d(V) = R > S ≥ d(P)` ⇒ `V` decidido depois de `P` (serialização + H2); quando
  `V` qualificou, `S` já incluía `P`, então `m(V) ≥ m̂(V) > d(P) ≥ m(P)`; e `m(V) ≤ rec(V) ≤ d(V) = R < m̂(O) ≤ m(O)`. ∎

Duplicata não transiciona (D1/D2), lote 422 não admite positivo (T2): nenhum dos dois cria R nem aceite. H3 é
garantida pela edge nova (toda parada identificável vira fato, inclusive ilegível) e, na janela da edge antiga, pelo
gate de prontidão (§6). Concorrência com OUTRA linha do mesmo cliente e com o staff: o contrato (travas telefone →
cliente, trigger `aceite_antes`) dá o corte cronológico; o teorema é da LINHA (regra 4).

Estrangeiro: sem fatos (o contrato só aceita chave BR) e sem marketing; S vem só das mensagens de parada; VOLTAR
reabre pela regra 3.

## 5. Perdas aceitas (deliberadas — vão no corpo do PR)

| # | Perda |
|---|---|
| P1 | VOLTAR/OFERTAS manifestado antes da DECISÃO do PARAR (+ δ) é recusado — inclusive espera pelas travas e empate no mesmo segundo |
| P2 | VOLTAR entregue antes do PARAR não tem efeito (não havia o que reabrir) |
| P3 | OFERTAS manifestado antes da DECISÃO do VOLTAR (+ δ) é recusado (~metade dos aceites legítimos fora de ordem); um 2º VOLTAR qualificado avança R e invalida OFERTAS entre os dois VOLTAR entregue depois |
| P4 | PARAR atrasado derruba aceite POSTERIOR legítimo — `status_pedido` de staff, ofertas de outros telefones alcançados pelo fato e fichas lançadas depois com `aceito_em` anterior ao corte (controles V4/X5 mudam) |
| P5 | positivo num lote 422 nunca é admitido (protegido desde a primeira gravação) |
| P6 | relógio do provedor adiantado e OBSERVÁVEL (`ts > rec`) ⇒ positivo recusado; `aceito_em` é `ts − 5 s` |
| P7 | PARAR com ts absurdo no futuro trava o telefone e os clientes alcançados (inclusive re-consentimento de staff, pelo contrato) até esse instante |
| P8 | a retenção LGPD anula o corpo: a parada de ESTRANGEIRO some do corte S depois do expurgo (BR: os fatos ficam; R fica) |
| P9 | transação abortada (5xx) não deixa gravação: a reentrega é a primeira (nada foi decidido na abortada); um 503 de lote pode coexistir com mensagens já confirmadas |
| P10 | antes da prontidão nenhum template pago reserva; o aviso de pedido recusado (`409 vaga_recusada`) vira `falhou` terminal no PR-5 — irrelevante hoje (0 consentimentos de status em prod), declarado |
| P11 | parada com remetente ilegível não tem linha a bloquear (o lote segue 422) |

Limites já aceitos (inalterados): 2+ descobertos na linha ⇒ só 1 no fato durável (o omitido pode receber marketing em
outro telefone); ciclo de 3 transações → 40P01 (aborta inteira; edge 503; a Meta reentrega).

## 6. Prontidão — a janela de deploy (r15 P0-4, D1 P0-1/2/3)

A edge antiga (até o Publish da nova) grava mensagem e `opt_out` SEM fatos, descarta legenda, ignora erro do bruto e
responde 200 antes de gravar — uma parada pode sumir sem evidência. Nenhuma consulta ao banco recupera o que não chegou
a ele: a fronteira verificável é **não ter havido tráfego na troca**.

`whatsapp_disparo_rota_config.inbound_desde` = instante em que a migration criou a linha de config (a edge antiga só
pode ter gravado sem fato a partir daí — antes não havia aceite a proteger: produção tem 0 consentimentos).

`public.whatsapp_inbound_reconciliar(p_edge_publicada_em timestamptz)` — SECURITY DEFINER, ninguém do app executa
(founder, SQL Editor). **Só confere e marca**, não reaplica nada:
1. recusa se `p_edge_publicada_em` é NULL, futuro, anterior a `inbound_desde`, ou mais recente que 15 min (teto de
   wall-clock das edges pagas = 400 s);
2. `trafego_na_troca` = mensagens inbound gravadas e brutos com mensagens recebidos em `[inbound_desde, p_edge_publicada_em)`;
3. `paradas_sem_fato` = mensagens de parada BR (em qualquer época) sem os 2 fatos + paradas BR do bruto sem os 2 fatos
   (estrangeiro não exige fato);
4. `linhas_incoerentes` = linhas com S, sem `R > S`, com conversa fora de opt_out;
5. tudo zero ⇒ `inbound_reconciliado_em = clock_timestamp()`. Devolve os contadores e `pronto`.
Com tráfego na troca o marco não liga: o founder confere as entregas no provedor e decide à mão (o SQL Editor escreve a
config) — o caminho é manual de propósito.

Produção em 19/12 (psql-ro): 0 mensagens inbound, 0 conversas, 0 consentimentos; 1 bruto (30/05, um texto comum, nem
parada nem positivo) — antes de `inbound_desde`, logo fora da janela.

## 7. Prova exigida (PG17, C e pt_BR)

- **Permutação**: {PARAR, VOLTAR, OFERTAS} × as 6 ordens verdadeiras × as intercalações válidas de manifestar/entregar
  (marca real de relógio por `\gset`; manifestar = marca, entregar = RPC com `ts` = marca + δ de folga), base limpa por
  cenário; variantes: reentrega de tudo ao fim, positivo em lote 422, PARAR sem ts, PARAR com ts futuro.
  **Oráculo independente** (ordem verdadeira): aceite vigente ⇒ verdade permite (teorema); e separadamente: com PARAR
  sem VOLTAR posterior na verdade, a linha termina em opt_out e a reserva recusa.
- **Controles verdes na MESMA invocação**: verdade PARAR → VOLTAR → OFERTAS entregue em tempo real (com δ de espera)
  TEM de aceitar e reservar; sem PARAR, OFERTAS aceita.
- Contraexemplos da D1 como casos: parada ilegível identificável (edge real via Deno + RPC), exclusão de conversa pelo
  client, contato editado entre a leitura e o fato (40001), escrita tardia (`linha_incoerente`), corte de staff,
  prontidão com estrangeiro e com tráfego na troca, R forjado por `service_role` (gatilho recusa).
- **Sabotagens** (uma camada por vez, controle verde na mesma invocação): sem `ts ≤ rec`; sem `R > S`; sem `m̂ > R`; sem
  δ; `evento_em` sem `d`; sem o ts futuro no corte; admitir ignorado; R em VOLTAR não qualificado; helper sem as
  variantes; conferência pós-fato desligada; gate aberto (cada motivo); reserva final sem a elegibilidade; gatilho de
  integridade/exclusão desligado.

## 8. Revisão D3 (resposta ao parecer D2 — esta seção SUBSTITUI os itens citados acima)

Codex D2: REPROVAR com o núcleo íntegro (34.650 intercalações, zero aceite indevido sob as hipóteses fortalecidas;
sem δ, 34 contraexemplos). Respostas:

1. **Identidade da parada sem id (D2 P0-1)** — substitui a regra 2: o id sintético é por OCORRÊNCIA,
   `sem-id:<whatsapp_webhook_events.id>:<posição>`. Dois PARAR idênticos são duas paradas; a reentrega de uma parada
   ilegível revoga de novo (perda **P12**: pode derrubar um aceite legítimo posterior). A edge grava o bruto ANTES de
   processar e responde 503 se ele falhar.
2. **Hipótese temporal (D2 P0-2/P0-3)** — substitui H1/H2. Seja `B(t)` o relógio do banco no instante físico `t`
   (monotônico). **H1′:** `ts(e) − δ ≤ B(p(e))`, onde `p(e)` é o EVENTO no provedor (o `messages[].timestamp` da Meta é
   o disparo do webhook, não o gesto humano); δ = 5 s absorve o desvio Meta↔banco e o erro do banco. Na escala B:
   `B(p(e)) ≤ B(a(e)) ≤ rec(e) ≤ d(e)`, e a prova da §4 vale trocando `m` por `p`. **A garantia é na ordem dos eventos
   do provedor.** Limite declarado **L-δ**: gesto humano que vira evento no provedor com atraso > δ E fora da ordem
   dos demais eventos do mesmo usuário (um dispositivo entrega em FIFO — o caso é multi-dispositivo/reordenação na
   Meta) não é coberto. **ACEITO pelo founder em 2026-12-19 ("Aceito o limite"), sem prova causal.**
3. **Fronteira de deploy (D2 P0-4)** — substitui §6: `whatsapp_inbound_reconciliar(p_edge_publicada_em,
   p_canal_conferido)` exige o ATESTADO do founder de que o provedor não mostra mensagem recebida no número até o
   Publish + drenagem (15 min). Zero no banco é necessário, não suficiente; a janela contada inclui a drenagem.
   Parada perdida ANTES de `inbound_desde`: coberta pelo mesmo atestado (produção nunca teve mensagem recebida
   gravada; 1 bruto, texto comum).
4. **Cobertura durante falha (D2 P0-5)** — o BRUTO é a pendência negativa durável: `parada_sem_fato` também quando há
   parada BR no bruto sem 2 finalidades de fato `inbound_parar` na linha com `evento_em ≥ received_at`; e
   `parada_sem_fato_cliente` quando a linha descoberta (bruto ou mensagem) tem o cliente entre os vínculos largos —
   checada no destino do motor e, sob as travas, nos ramos de proposta (1-toque) e de aviso de pedido.
5. **Conferência pós-fato (D2 P0-6)** — substitui a da regra 5: sobre a cobertura CONGELADA, `N` = clientes da linha
   sem conversa e fora de `clientes_alcancados`; `N ≠ ∅` ⇒ a coluna tem de pertencer a `N`; `N = ∅` ⇒ a coluna não fica
   desperdiçada havendo descoberto. Falha ⇒ 40001. Só para o fato gravado agora (fato antigo reencontrado não vira
   40001 permanente). Converge: na reentrega o cálculo lê o vínculo já editado.
6. **BSUID (D2 P0-7)** — parada no bruto SEM telefone (`from_user_id` sem `from`, ou remetente ilegível) ⇒
   `parada_sem_telefone`: NENHUM template reserva até o founder resolver à mão (perda **P11′**, substitui P11).
7. **Vínculo da conversa (D2 P1-8)** — o gatilho de evidência também recusa, para não-servidor, trocar o
   `customer_user_id` de conversa em `opt_out` (ela sustenta o veto `opt_out_cliente`).
8. **Staff registrando o OFERTAS recusado (D2 P1-9)** — o teorema é de `origem = 'inbound_palavra'`; o aceite de staff
   é política do contrato (em produção, imutável neste PR). Limite declarado + follow-up (exigir referência a
   manifestação admitida).
9. **Tabela (D2 P1-10)** — T8 é residual SEM OFERTAS (OFERTAS só em T6/T7). A herança do veto vale antes de qualquer
   transição (st da linha). `linha_incoerente` só conta conversa `opt_in` (a `unknown` criada pelo send-template não).
10. **Janela (D2 P1-11)** — mensagem humana = tipo `text/audio/image`, OU corpo/legenda, OU mídia (vídeo/documento
    chegam como `system` com mídia); reação (`system` sem corpo nem mídia) não abre. Âncora = a recepção: veto mais
    longo no motor (conservador); no texto livre a Meta recusa fora da janela real (follow-up: `whatsapp-send` não
    confere opt_in — pré-existente).
11. **Estrangeiro (D2 P1-12)** — a reaplicação r15 segue: reentrega de parada estrangeira cujo corpo gravado não era
    parada põe a linha em opt_out. O reconciliar conta parada estrangeira do bruto com a linha fora de opt_out.
12. **Perdas (D2 §13)** — P1/P3: o corte é `ts − δ > S` / `ts − δ > R` (positivo até δ depois da decisão pode
    qualificar com carimbo adiantado dentro de H1′); P3 sem a estimativa "~metade". P2: VOLTAR anterior ao PARAR pode
    promover e gravar R — só não supera um PARAR decidido depois. P4: + empate no corte. P5: a cópia limpa gravada
    primeiro vence a do lote 422. P8: estrangeiro expurgado — VOLTAR inédito antigo pode reabrir (sem S). P9: + envio
    possível entre o 503 e a reentrega só se o bruto também falhou (aí a edge já devolveu 503 sem processar); reentregas
    esgotadas no provedor = perda. **P13:** aceite vigente sem titular bloqueia o registro de um novo OFERTAS com titular.

## 9. Revisão D4 — a pendência de parada MATERIALIZADA (resposta ao parecer D3; SUBSTITUI §8.4, §8.6 e o §6.3)

Codex D3: REPROVAR com o núcleo temporal íntegro (L-δ aceito para a revisão) e 5 P0, todos na pendência derivada
relendo o bruto a cada reserva — perde identidade (achados 2/6), recalcula alcance com vínculos ATUAIS (3), quebra em
webhook só de `statuses` (5), diverge do classificador da edge (1), é O(histórico) sob a trava (10). A D4 materializa.

1. **Tabela `whatsapp_inbound_paradas`** (RLS on, sem policy, REVOKE de PUBLIC/anon/authenticated/service_role):
   `ocorrencia text PK` · `evento_id uuid` · `posicao int` · `chave text` (NULL = sem telefone) · `alcance uuid[]`
   (congelado) · `recebido_em` · `resolvida_em` (NULL = aberta). Índices: `(chave, resolvida_em)` e GIN parcial em
   `alcance` das abertas. Não é expurgada pela retenção (evidência de revogação; base legal do opt-out).
2. **Escritor = trigger AFTER INSERT em `whatsapp_webhook_events`** (SECURITY DEFINER), ATÔMICO com o bruto — a edge já
   grava o bruto antes de processar e devolve 503 se falhar; trigger que falha derruba o bruto (503, a Meta reentrega).
   - **Caminhada tipada** `whatsapp_inbound_itens(payload)`: objeto → `entry` lista → objeto → `changes` lista → objeto →
     `value` objeto → `messages` lista; membro ausente ou de outro tipo = nada (nenhum jsonpath; webhook só com
     `statuses`, ou misto, não quebra). `posicao` = índice global (0-based) do item na MESMA ordem e com os MESMOS saltos de
     `mensagensDoPayload` da edge.
   - **Classificador** `whatsapp_inbound_eh_parada(msg)`: `wa_is_stop_keyword` em CADA candidato string (`text.body`,
     `caption` de `image`/`video`/`document`) com OR — o mesmo da edge (`paradasIlegiveis` usa `find`; a mensagem válida só
     pode ter o campo do próprio tipo, logo `textoDaMensagem` = o OR).
   - **Ocorrência** = `msg.id` se `whatsapp_inbound_msg_valida(msg)` (espelho de `mensagemValida`), senão
     `sem-id:<evento_id>:<posicao>` — EXATAMENTE o `p_wa_message_id` que a edge passa ao registrar. Para a paridade ser
     verificável, o id válido passa a ser `^[\x21-\x7e]{1,200}$` nos dois lados (some o `trim()` Unicode e o `length`
     UTF-16 do JS; o wamid da Meta é ASCII). Prova: um arquivo-ouro de payloads (`db/fixtures/`) conferido pelo vitest
     (`ocorrenciasDeParada`, espelho do que a edge registra) E pelo PG17 (o trigger) — o mesmo oráculo dos dois lados.
   - **`alcance`** = `whatsapp_vinculos_largos(chave)` NO INSTANTE do bruto (achado 3).
   - **`ON CONFLICT (ocorrencia) DO NOTHING`**: a reentrega da MESMA mensagem identificada não reabre (achado 6); a de
     uma ilegível é outra ocorrência (`sem-id` do novo bruto, perda P12 inalterada).
3. **Resolução pela identidade** (achado 2): o registrar marca `resolvida_em = clock_timestamp()` SÓ na linha
   `ocorrencia = p_wa_message_id`, e só quando a parada desta chamada está coberta — BR: os 2 fatos `inbound_parar` com
   ESTE `wa_message_id`; estrangeiro: a linha acabou de ir a `opt_out`. Também no caminho `duplicata` (a reentrega de uma
   ocorrência aberta resolve sem re-transicionar). Fatos de OUTRA ocorrência nunca resolvem esta.
4. **Alcance no fato** (achado 3, além do gate): o registrar soma o `alcance` congelado da ocorrência aos vínculos largos
   atuais no cálculo da coluna do fato de `ofertas` e na conferência pós-fato `N` — o cliente desvinculado durante o 503
   ainda é revogado (limite de 2+ descobertos inalterado).
5. **Gate** (substitui §8.4/§8.6): `whatsapp_inbound_pendencia(chave)` = `inbound_nao_reconciliado` → aberta com chave
   NULL ⇒ `parada_sem_telefone` → `pendencia_linha`. `pendencia_linha` = aberta com chave ∈ linha (BR ou estrangeira) OU
   mensagem de parada BR legada sem os 2 fatos ⇒ `parada_sem_fato`; `linha_incoerente` como antes.
   `pendencia_cliente(C)` = aberta com `C ∈ alcance` (congelado) OU `C ∈ vinculos_largos(chave)` (atual) ⇒
   `parada_sem_fato_cliente`. Custo: só as ABERTAS (índices parciais), nunca o histórico (achado 10). Mensagem BR de parada
   sem fato só nasce fora do registrar (edge antiga, pré-marco — o reconciliar exige zero); segue vigiada por linha.
6. **Reserva comum, P0-4**: DEPOIS das travas, nos ramos proposta E aviso de pedido, uma vez:
   `v_pend := COALESCE(whatsapp_inbound_pendencia(v_chave), whatsapp_inbound_pendencia_cliente(v_cliente))` ⇒ `WT431`
   (o BSUID confirmado durante a espera recusa; antes o ramo só relia a do cliente, que excluía chave NULL).
7. **Reconciliar**: tráfego = brutos com ≥1 item pela caminhada tipada (sem jsonpath strict) + mensagens recebidas;
   `paradas_sem_fato` = ABERTAS (qualquer chave, inclusive NULL) + mensagens BR legadas sem os 2 fatos. A parada
   estrangeira RESOLVIDA não conta mesmo com reabertura legítima posterior (achado 9). Brutos gravados entre a migration e
   o Publish (edge antiga, sem registrar) ficam ABERTOS: o marco não liga e o founder resolve à mão
   (procedimento individual da §9-r2.5, depois de conferir no provedor) — caminho manual de propósito.
   Brutos anteriores à migration: cobertos pelo atestado (§8.3); a migration não os reprocessa.
8. **Corte S** (achado 9): `whatsapp_inbound_corte` soma `max(resolvida_em)` das ocorrências RESOLVIDAS da linha
   (`resolvida_em` ≥ a decisão do PARAR). Só aumenta S (mais conservador); dá ao estrangeiro um corte que sobrevive ao
   expurgo do corpo (P8 melhora) e à reaplicação em conversa antiga.
9. **Reaplicação com `v_dup`** (achado 9): garante a conversa CANÔNICA da chave (`INSERT … ON CONFLICT DO NOTHING`) e a
   põe em `opt_out` junto das demais da linha e da conversa antiga.
10. **Pós-fato** (achado 8): `INSERT … RETURNING` — a conferência `N` roda só se ESTA execução inseriu o fato de
    `ofertas` (igualdade temporal não prova autoria).
11. **Janela** (achado 7): a edge e os espelhos transportam o id de mídia de `video`/`document`; reação segue `system`
    sem corpo nem mídia (não abre).

Perdas/limites novos: **P14** parada válida cujo remetente casa `REMETENTE` mas a chave é ilegível (DDD inexistente) ⇒
aberta com chave NULL ⇒ `parada_sem_telefone` global até o founder (o registrar recusa o telefone; a edge segue 503).
**P15** id válido fora de `^[\x21-\x7e]{1,200}$` passa a ser mensagem inválida (422; a parada vira `sem-id`).
Inalterados: 2+ descobertos ⇒ 1 no fato, ciclo de 3 transações ⇒ 40P01.

**L-δ — ACEITO pelo founder (2026-12-19, "Aceito o limite"; sem prova causal).** A garantia da §4 vale na ordem dos
EVENTOS da Meta, com tolerância δ = 5 s entre o relógio da Meta e o do banco. Fica FORA da garantia: um OFERTAS anterior
ao VOLTAR que chegue à Meta com mais de 5 s de atraso E fora da ordem dos demais eventos do mesmo usuário (vários
aparelhos ou reordenação na Meta).

### 9-r2. Revisão D4, rodada 2 (resposta ao parecer D4: REPROVAR com 2 P0)

1. **Releitura final num ÚNICO snapshot (D4 #1, P0).** Em READ COMMITTED cada consulta de uma função VOLATILE vê as
   confirmações até ela: pendência, vigência e vetos em consultas separadas compunham uma autorização que nunca valeu
   (PARAR novo depois da leitura da pendência + VOLTAR antes da leitura do `opt_out`). Agora, depois das travas, a proposta
   e o aviso chamam UMA vez `whatsapp_reserva_veto_final(finalidade, conversa, chave, cliente, motor)` (STABLE: lê com o
   snapshot da consulta que a chama) — conversa relida, vigência, pendência (global ∪ linha ∪ cliente), `opt_out` da
   linha, `opt_out_cliente` (proposta) e, no motor, as leituras do destino. O destino do motor
   (`whatsapp_disparo_rota_destino`, VOLATILE por causa das travas) devolve `whatsapp_disparo_rota_destino_leitura(...)`
   (STABLE) numa só consulta. Tudo o que elas chamam é STABLE/IMMUTABLE (conferido na prova: D4.N1).
2. **Mesmo id em linhas diferentes (D4 #2, P0 condicionado).** O trigger insere a ocorrência pelo id; se o id já existe
   para OUTRA linha (`whatsapp_inbound_mesma_linha`: mesma chave ou variante BR do 9), grava ocorrência própria
   `conflito:<evento>:<posição>` — ABERTA até o founder (nenhuma chamada do registrar a resolve). A leitura do conflito
   é DEPOIS do `INSERT … ON CONFLICT DO NOTHING` (comando novo, snapshot novo: o concorrente que confirmou o mesmo id é
   visto). O registrar confere a LINHA em tudo: fatos da duplicata e da resolução final (`r.phone_key ∈ variantes`),
   ocorrência resolvida (`p.chave ∈ variantes`) e alcance congelado. Perda **P16**: o id reaproveitado por outro remetente
   veta a linha (e os clientes alcançados) dele até resolução manual.
3. **Parada sintética com falha transitória (D4 #3, P1).** A reentrega de uma parada `sem-id` é OUTRA ocorrência
   (P12); a do bruto que falhou fica aberta para sempre. Perda **P17** (declarada): uma falha transitória (40001/503) numa
   parada sem id deixa veto permanente na linha até resolução manual. Reprocessamento por `evento_id`+posição fica como
   follow-up. Recuperação: o procedimento individual do item 5, depois de conferir que a reentrega gravou os 2 fatos da
   linha. **Nunca** resolver em massa por telefone ou igualdade de conteúdo.
4. **Estrangeiro (D4 #4).** "Já processado" = a ocorrência JÁ RESOLVIDA na chave canônica de agora (o corpo legado ou
   expurgado não prova que a conversa canônica foi a `opt_out`). Aberta ⇒ a reaplicação (`v_dup`) garante a canônica em
   `opt_out` e só então resolve; resolvida ⇒ duplicata (a reabertura posterior não é desfeita).
5. **Resolução manual INDIVIDUAL (D4 #5).** Substitui o `UPDATE` em massa do item 7:
   `UPDATE whatsapp_inbound_paradas SET resolvida_em = now() WHERE ocorrencia = '<id>' AND evento_id = '<evento>' AND
   resolvida_em IS NULL RETURNING ocorrencia, chave;` — uma ocorrência, a aberta, depois de comprovar a cobertura no
   provedor. Não toca as resolvidas (o corte S delas não se desloca).
6. **Origens adicionais (D4 #6).** O gate do topo da reserva comum confere também a pendência dos CLIENTES alcançados
   (o da conversa e os vínculos largos da linha), numa só consulta — `manual`/`rota` não passam pela releitura das travas.
7. **Custo (D4 #7).** `alcance @> ARRAY[cliente]` (operador do GIN), índice parcial de `chave` das abertas e os vínculos
   atuais calculados uma vez por chave aberta distinta.

### 9-r3. Revisão D4, rodada 3 (resposta ao parecer D4-r2: REPROVAR com 6 P0)

1. **Alcance do bruto num snapshot (r2 #1).** O `FOR` do trigger projeta `whatsapp_vinculos_largos(chave) AS alcance` na
   própria consulta (o cursor lê com o snapshot de quando abriu); os dois `INSERT` usam `x.alcance`. A leitura do
   conflito segue DEPOIS do `INSERT` (identidade da linha). Prova: D4.K1 (correção cadastral concorrente Y→X durante a
   espera no `ON CONFLICT`).
2. **Gate comum no veto final (r2 #2).** `whatsapp_reserva_gate_destino(chave, conversa, extra, opt_out)` (STABLE) é o
   gate do topo E a pendência do veto final: global ∪ linha ∪ TODOS os clientes alcançados (vínculos largos da linha,
   cliente da conversa, cliente efetivo da proposta/pedido), deduplicados. Prova: D4.W5.
3. **Autorização inteira num snapshot (r2 #3).** Proposta (1-toque e motor): veto final, teto e contagem do tier numa
   única consulta, depois das travas. Aviso de pedido: o veto final na MESMA consulta da releitura do pedido (o
   cancelamento e o VOLTAR concorrentes não compõem). **Limite declarado L-motor:** os predicados OPERACIONAIS do master
   no motor (chave, piloto, template ativo, janela, agenda, cidade, elegibilidade, cap do dia) são lidos em consultas
   sucessivas sob as travas — mudar dois deles em sentidos opostos durante os milissegundos de uma reserva pode compor;
   não são consentimento nem veto do cliente (esses estão no snapshot único).
4. **Recuperação de P17 (r2 #4).** O procedimento manual da §9-r2.5 só resolve a ocorrência se, ALÉM da cobertura da
   linha, o fato de `ofertas` usado como comprovação cobre o alcance CONGELADO dela — cada cliente de `alcance` está em
   `customer_user_id` ou `clientes_alcancados` do fato, ou tem fato próprio posterior ao `recebido_em` da ocorrência:
   `SELECT u FROM unnest((SELECT alcance FROM whatsapp_inbound_paradas WHERE ocorrencia = '<id>')) u WHERE NOT EXISTS
   (SELECT 1 FROM whatsapp_consentimento_revogacoes r WHERE r.finalidade = 'ofertas' AND r.evento_em >= <recebido_em>
   AND (r.customer_user_id = u OR u = ANY (r.clientes_alcancados)))` tem de voltar VAZIO. Senão a ocorrência fica aberta.
5. **Prefixos reservados (r2 #5).** Id externo com `sem-id:` ou `conflito:` é inválido nos três validadores (SQL
   `whatsapp_inbound_msg_valida`, edge, espelho TS — ouro com 3 casos novos); a parada vira sintética. O registrar
   nunca resolve uma ocorrência `conflito:` (nos dois UPDATEs). Prova: D4.E9/E9b, P1.
6. **`manual`/`rota` (r2 #6).** O gate do topo dessas origens confere também o `opt_out` da linha (mesma consulta).
   Prova: D4.M2.
7. **P16 sem tocar a linha original (r2 #7).** O registrar desvia ANTES da duplicata: se a ocorrência primária do id é de
   OUTRA linha, só a PRÓPRIA linha vai a `opt_out` (canônica garantida) e devolve `duplicata` — não reaplica na conversa
   achada pelo id nem ocupa os fatos únicos do id. Prova: D4.E3b, E4, E5 (a linha original registra e resolve a sua).
8. **N1 (r2 #8).** `count(*)/count(*) FILTER (WHERE provolatile = 'v')` sobre 16 funções = `16/0` (a consulta que falha
   não casa mais com o esperado).
9. **Custo (r2 #9).** `WITH … AS MATERIALIZED (SELECT DISTINCT chave …)` antes de `whatsapp_vinculos_largos`; o gate
   deduplica os clientes.

### 9-r4. Revisão D4, rodada 4 (resposta ao parecer D4-r3: REPROVAR com 3 P0 e 4 P1)

1. **A autorização INTEIRA numa consulta final (r3 #1, #2 e L-motor).** `whatsapp_template_reservar` decide numa ÚNICA
   consulta, depois de TODAS as travas: a vaga do motor relida (`whatsapp_disparo_rota_vaga_leitura`, STABLE —
   configuração, janela de disparo, agenda, cidade, destino, conversa, elegibilidade com a janela humana do CLIENTE e o
   teto do dia), o veto final, o pedido do aviso relido (`whatsapp_reserva_pedido_cliente`, STABLE), a proposta incerta
   em voo, o tier Meta (proposta e `rota`) e a configuração do teto diário que o UPSERT do contador usa. As leituras
   anteriores ficaram só como recusa CEDO (proposta incerta, teto, gate da proposta/aviso antes das travas). `manual` e
   `rota` não esperam trava nenhuma: o gate deles é SÓ o da consulta final (com o opt_out). **L-motor (§9-r3.3) deixa de
   existir** — nenhum predicado da reserva fica fora do snapshot da decisão. Prova: D4.W6 (envio anterior vira incerto na
   espera), W7 (teto baixado na espera), W9 (janela humana do cliente aberta em outra linha na espera, motor); SB15,
   SB50, SB52, SB53, SB57–SB59; N1 com 22 funções (inclui as 3 que o parecer listou e as 3 novas da árvore).
2. **P17 com o corte da própria parada (r3 #3).** O procedimento manual (§9-r2.5 + §9-r3.4) usa como limite inferior do
   fato comprovante `GREATEST(recebido_em, horário do provedor da mensagem no bruto)` — não só `recebido_em`. Sem fato
   que cubra cada cliente congelado a partir desse instante, a ocorrência fica aberta.
3. **Conflito aberto não reabre (r3 #4).** Enquanto houver ocorrência `conflito:` aberta da linha, VOLTAR não reabre e
   OFERTAS não vira aceite (o conflito não tem fato nem corte). Prova: D4.E10, SB60. A trava do aceite é defensiva (a
   linha conflitante está em opt_out desde o desvio).
4. **Canônica do conflito por UPSERT (r3 #5).** O desvio (e a reaplicação da duplicata) põem a canônica em opt_out no
   próprio `INSERT … ON CONFLICT DO UPDATE` (a linha fica travada; a exclusão concorrente não passa entre INSERT e UPDATE).
5. **Comparador NULL (r3 #6).** O desvio usa `whatsapp_inbound_mesma_linha(...) IS NOT TRUE`: a primária de chave NULL
   (P14) também é outra linha. Prova: D4.E11, SB61. SB39 segue aposentada (justificativa corrigida no script).
6. **Mensagem original não-parada (r3 #7).** Na duplicata pelo id, a conversa da mensagem só entra na reaplicação se for
   da MESMA linha ou de chave não-BR (o reparo da chave legada, D3 P1-9); senão a canônica desta linha assume. Prova:
   D4.E12, SB62.
7. **Prova (r3, "conferir").** E9/E9b não abortam a rodada quando a sabotagem tira o conflito; SB52 aponta para
   `check_p0_tier_comum`.

### 9-r5. Revisão D4, rodada 5 (resposta ao parecer D4-r4: REPROVAR com 2 P0, 2 P1, 1 P2)

1. **Um instante de referência (r4 #1 e #2).** `v_ref := clock_timestamp()` é tomado depois de TODAS as travas e
   imediatamente antes da consulta final; é o ÚNICO relógio da decisão: `whatsapp_disparo_rota_vaga_leitura` (janela de
   disparo, rota de amanhã, elegibilidade, teto do dia), `whatsapp_disparo_rota_destino_leitura` (janela humana da
   linha), `whatsapp_tier_24h` e a proposta incerta recebem `p_ref`; o dia contábil do contador diário é o de `v_ref`
   (o mesmo do tier). O snapshot da consulta é posterior a `v_ref` sem trava entre os dois: todo predicado que vence com o
   tempo (janela humana, cadência, supressão, tier 24 h) é avaliado num instante ≤ o do estado lido — conservador. Os
   chamadores antigos (`whatsapp_disparo_rota_destino`, `whatsapp_disparo_rota_reservar`) passam `now()` (inalterados).
   Prova estrutural: D4.N2 (nenhum relógio próprio na árvore), SB63/SB64.
2. **S, R e conflito numa leitura (r4 #3).** O registrar lê corte S, reabertura R e conflito aberto na MESMA consulta.
3. **Duplicata estrangeira (r4 #4).** A conversa da mensagem só entra na reaplicação se for da MESMA linha ou a chave
   legada reconhecida (os dígitos sem '+', D3 P1-9) — para qualquer `v_br`. Prova: D4.E13, SB62.
4. **Precedência do motor (r4 #5).** A recusa cedo por proposta incerta é só do 1-toque; no motor, os motivos da vaga
   precedem (o classificador do lote depende de `chave_desligada` & cia.). Prova: D4.W10, SB65.
5. **Prova (r4, "conferir").** Consulta final sem cliente/chave resolvidos recusa (nunca erro fora do WT431) — S72 não
   aborta mais a rodada; S98 sabota as duas conferências do pedido; P0-5k cobre `rota` no tier (SB52).

### 9-r6. Revisão D4, rodada 6 (resposta ao parecer D4-r5: REPROVAR com 1 P0, 2 P1)

1. **v_ref sem espera (r5 #1).** Entre `v_ref` e o snapshot da consulta final pode haver espera (trava de plano/relação,
   PG17 adquire as travas do plano antes do snapshot do SPI). Se a consulta final termina mais de 1 s depois de `v_ref`,
   a reserva recusa com 40001 retentável ("decisão demorou — tente de novo"; a transação inteira desfaz, a edge
   responde 500 sem POST). Sem espera, a distância entre o instante e o estado é de microssegundos sem alteração
   concorrente observável — o caso que o parecer declarou não bloqueante (`v_contado`, corte da janela, virada do dia).
   Prova: D4.W11 (ACCESS EXCLUSIVE em `route_disparo_config` durante a reserva), SB66.
2. **Prazo pelo dia de v_ref (r5 #2).** O intervalo `[hoje, hoje+60]` da proposta é reconferido na consulta final com o
   dia (SP) de `v_ref`; a conferência cedo com o dia do início fica como recusa antecipada.
3. **Legado só sem E.164 que o desminta (r5 #3).** A conversa da mensagem entra pela equivalência legada (phone_key = dígitos
   do remetente) só se o `phone_e164` gravado, normalizado, for esses mesmos dígitos (ou estiver vazio, X2/X5). Prova:
   D4.E14 (`+55 33 98765-4321` × francês `+33987654321`), SB67.
4. **N2 (conferir).** `whatsapp_consentimento_vigente` (migration de consentimento, prod) compara `aceito_em <= now()`:
   exceção declarada — `now()` é o início da transação, ANTERIOR a `v_ref`; um aceite gravado na espera fica de fora
   (recusa transitória conservadora, nunca autorização a mais).
5. **S108 aposentada.** A leitura da vaga do motor é só a da consulta final, depois da trava da proposta (as mesmas
   travas, reentrantes); a trava própria do motor ficou só pela ordem tel→cli antes do destino. U11 segue coberto (SB59).

### 9-r7. Revisão D4, rodada 7 (resposta ao parecer D4-r6: REPROVAR com 1 P0, 1 P1, 1 P2)

1. **Travas antes de v_ref, sem guarda de duração (r6 #1 e #2).** A guarda de 1 s da §9-r6.1 SAI (o 40001 dela seria
   terminal para o motor e o PR-5, r6 #2). No lugar: as travas de relação da consulta final — as do PLANO, que o PG17
   adquire antes do snapshot do SPI (`route_disparo_config`, `company_config`, `whatsapp_conversations`,
   `whatsapp_template_sends`) — são tomadas por um `PERFORM … LIMIT 0` IMEDIATAMENTE antes de `v_ref` (ficam até o fim
   da transação). Entre `v_ref` e o snapshot não sobra espera; as leituras aninhadas (funções STABLE) usam o snapshot já
   tomado, então uma espera nelas não descasa estado e instante (o par lido é o de ≈`v_ref`). Resta a distância de
   microssegundos sem espera — a ressalva que o parecer r5 aceitou. Prova: D4.W11 (ACCESS EXCLUSIVE em
   `route_disparo_config` durante a reserva ⇒ `reservado` com `reservado_em` (= `v_ref`) ≥ 1,2 s depois do claim: a
   espera ficou ANTES do instante), SB66.
2. **E.164 vazio (r6 #3).** `NULLIF(btrim(phone_e164), '')` antes da comparação legada. Prova: D4.X2b, SB68.
3. **EXECUTE com o log (r7 #1 e #2).** As travas antes de `v_ref` são de um `EXECUTE` de SQL constante (replanejado a
   cada chamada: o planejador abre e trava também os índices — o plano em cache do `PERFORM` dispensaria o índice e
   deixaria a espera do `REINDEX` para depois de `v_ref`), incluindo `whatsapp_disparo_rota_log` (o `%ROWTYPE` de
   `v_vaga` é revalidado na preparação da consulta final). Exatamente a correção mínima do parecer r7.

### 9-r8. Revisão D4, rodada 8 (resposta ao parecer D4-r8: REPROVAR — esperas de catálogo/índice entre v_ref e o snapshot)

> **Quem decidiu:** a troca de desenho abaixo (de "travar mais antes de decidir" para "reconferir contra `v_fim` depois da
> consulta final", e depois gravar o limite superior) é decisão DESTA sessão após a 8ª rodada do Codex — **sem aceite do
> founder**. Está na lista de limites e decisões do corpo do PR para ele aceitar ou não antes do merge. (O L-δ, ao
> contrário, foi aceito pelo founder.)

1. **A garantia deixa de depender de "não esperar".** O parecer mostrou que nenhuma pré-trava cobre todas as esperas
   possíveis entre `v_ref` e o snapshot (índice criado na pré-consulta, `pg_statistic`, VACUUM). Em vez de perseguir cada
   uma (ou repetir a decisão até dois snapshots coincidirem, que não termina sob carga), as fronteiras em que o instante
   ANTERIOR é permissivo são reconferidas contra `v_fim := clock_timestamp()` tomado DEPOIS da consulta final (≥ o
   instante do snapshot), em cálculo PURO sobre o que a consulta leu — nenhuma leitura nova de estado, logo nenhuma
   composição:
   - **tier** — `whatsapp_tier_24h` devolve também `contado_ate` (até quando a inclusão do PRÓPRIO destino vale); vencida
     até `v_fim`, o destino deixa de ser dispensado e o total lido (que ainda o conta) decide — conservador;
   - **corte da janela de disparo** (motor) — `v_fim` além do `disparo_corte` lido ⇒ `fora_da_janela`;
   - **virada do dia** (SP) na proposta (prazo, rota de amanhã) ⇒ `prazo_divergente`.
   Os demais predicados temporais, avaliados em `v_ref` ≤ instante do estado, só recusam a mais (janela humana,
   cadência, supressão, total do tier, proposta incerta, consentimento com `now()`). A pré-trava por `EXECUTE` (§9-r7)
   fica como redução de espera, não como garantia. Prova: D4.W12/W12b (inclusão do destino que vence DURANTE uma espera
   aninhada depois de `v_ref` ⇒ `cap_meta`; controle sem espera ⇒ `reservado`), SB69; corte do motor D4.W13/W13b e virada do dia D4.W14/W14b,
   EXECUTANDO (espera pós-`v_ref` injetada por `pg_sleep` na reserva instalada; a virada com um fuso de teste em
   `INTERVAL` só na linha da reconferência), SB70/SB71.
2. **Releitura do estado depois das travas (revisão do PR-6).** Consentimento (PARAR do próprio destino, conversa em
   `opt_out`) e supressão por compra recente mudados DURANTE a espera são relidos pela consulta final, depois de todas as
   travas: D4.W15 (`parada_sem_fato`), D4.W16 (`opt_out`), D4.W17 motor (`comprou_recente`); SB72 (sem o veto final da
   proposta) e SB73 (sem a releitura da vaga do motor) derrubam cada um pelo seu próprio check, com controle na mesma
   invocação.

### 9-r9. Revisão D4, rodada 9 (resposta ao parecer D4-r9: REPROVAR — o que se grava usava o limite inferior)

1. **O que se GRAVA é o limite superior.** `reservado_em` e o dia do contador passam a ser `v_fim` (≥ o instante do
   snapshot): a contagem do tier, a proposta incerta e a cadência das decisões SEGUINTES contam até mais tarde
   (conservador), e a virada do dia durante a espera debita o dia NOVO em toda origem (r9 #2 — `rota`, `manual`,
   `status_pedido`; a proposta continua recusando por `prazo_divergente`).
2. **A dispensa do próprio destino usa o limite inferior.** `whatsapp_tier_24h.contado_ate` sai de `created_at`
   (≤ `v_ref` na reserva nova; num retry é mais velho — dispensa mais curta, só gasta uma vaga), não de `reservado_em`.
3. Prova: D4.W18 (`reservado_em` = `v_fim` com espera pós-`v_ref`), D4.W19 (retry recente sobre 1ª reserva quase
   vencida ⇒ `cap_meta`), SB74/SB75.
4. **Fora do escopo (P2 do parecer, não bloqueante):** a aritmética de dias civis da cadência depende do `TimeZone` da
   sessão (correta em UTC, a configuração do projeto) — follow-up.

### 9-r10. Revisão D4, rodada 10 (resposta ao parecer D4-r10: REPROVAR)

1. **Portão do motor (r10 #1).** `whatsapp_disparo_rota_reservar` lê `contado_ate` e aplica a MESMA reconferência da
   reserva comum (inclusão vencida até o fim da leitura não dispensa). Prova D4.W21/W21b, SB77.
2. **Virada do dia fora da proposta (r10 #2).** Mudança de data (SP) entre `v_ref` e `v_fim` em `rota`/`manual`/
   `status_pedido` recusa RETENTÁVEL (`WT429` ⇒ `teto_excedido`, o savepoint desfaz o claim; o classificador do PR-5
   trata o 429 como retentável) — nunca `40001` nem terminal. A proposta segue em `prazo_divergente`. Prova
   D4.W20/W20b, SB76.

### 9-r11. Revisão D4, rodada 11 (resposta ao parecer D4-r11: REPROVAR)

1. **Portão do motor num só snapshot (r11 #1).** `meta_tier_cap` e a contagem do tier (`total`, `contado`,
   `contado_ate`) num MESMO `SELECT` — nunca o limite de um estado com a ocupação de outro. Prova D4.W23 (contagem
   instrumentada com espera; o master baixa o tier e um envio vira recusa provada durante ela ⇒ `cap_meta`), SB79.
2. **Limite superior também no ledger (r11 #2).** `whatsapp_disparo_rota_log.decidido_ate` (novo; a tabela nasce nesta
   migration — ausente em prod, conferido via psql-ro) = `clock_timestamp()` no INSERT do portão, depois de todas as
   leituras: conta a vaga no tier (`em` e filtro de `voo`) e na cadência; `criado_em` fica como limite inferior
   (dispensa). Prova D4.W22/W22b, SB78.

### 9-r12. Revisão D4, rodada 12 (resposta ao parecer D4-r12: REPROVAR)

1. **A vaga em voo não empresta inclusão (r12 #1, fecha a FAMÍLIA do portão).** Em vez de reescrever o portão como uma
   única leitura decisória, cortou-se o único canal pelo qual uma vaga indevida dele prejudicava outra decisão: a vaga
   do ledger sem envio OCUPA o tier (`em` = `decidido_ate`), mas nunca DISPENSA outra dedupe (`em_inf` NULL). O portão
   passa a ser pré-filtro de várias leituras; a autorização é a reserva comum (um snapshot, reconfere a própria
   tentativa). Uma vaga indevida só tira capacidade dos demais (conservador). Custo: outra dedupe do mesmo destino com
   vaga em voo gasta uma vaga do tier. Prova D4.W24/W24b, SB80.
2. **Mesmo dia contábil no portão (r12 #2).** Antes do INSERT, `v_fim_portao := clock_timestamp()`; recusa
   `data_divergente` se o dia SP de `now()` (o de `criado_em`, que o `cap_dia` conta) divergir do de `v_fim_portao`, ou se
   `p_data_rota` não for o amanhã desse dia; `decidido_ate = v_fim_portao`. A reserva comum exige amanhã: a vaga não
   atravessa a meia-noite. Prova D4.W25, SB81.

### 9-r13/r14. APROVAR na D4-r13; ajuste por camada (D4-r14)

1. **Codex D4-r13: APROVAR** (sobre c26d0c28d). P2 não bloqueante: `data_divergente` não interrompe o lote vencido na
   edge do motor — follow-up.
2. **Uma camada por vez.** `whatsapp_tier_24h.contado` sai de `contado_ate` (uma fonte; S34 numa camada); S48
   aposentada (a janela em `v_ref` é implicada pela reconferência em `v_fim`, SB70).
3. **As duas janelas do prazo ficam (D4-r14).** A remoção da janela CEDO (dia do início) abria a virada do dia e um
   `40001` sob contenção; restaurada. Cada camada decide um lado da virada entre o início e `v_ref`: CEDO recusa
   hoje+61 do início (D4.W26b, S86); FINAL recusa "hoje do início" que virou ontem (D4.W27b, SB82) — espera injetada
   ANTES de `v_ref` e fuso de teste só nas duas janelas.

