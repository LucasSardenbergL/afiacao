# Memo — crédito IA × pedidos que nascem no Omie (decisão do founder, 2026-11-29)

> Crédito-IA rodada 2, item 4. **Só opções, nada implementado.** O enforcement continua dormente atrás da sua flag.

## O fato

O gate de crédito só age quando o pedido **sai do app para o Omie**. É ali que `credito_gate_v2_efetivo` roda, dentro do fluxo de envio. Os pedidos que nascem direto no Omie entram no app pelo `omie-vendas-sync` e passam só pela **sombra**, que avalia e grava mas não segura nada.

Medido em prod (psql-ro, 2026-11-29):

- Em 14 dias foram 176 PVs (R$ 213 mil, 106 clientes), **todos nascidos no Omie**. Em 120 dias, o app criou 2 pedidos.
- Ligar o enforcement hoje, do jeito que está, **não tocaria em nenhum pedido real**.
- A sombra tem 167 PVs decididos:
  - 78 🔴 `piso_vencido_60d` (R$ 67 mil);
  - 69 🟡 `sem_limite` (R$ 69 mil), avaliados antes da 1ª leva de limites. O PR 2 da rodada os reavalia.
- `sales_orders` não tem data de faturamento, só `status` e `updated_at`. Ainda não se sabe quanto tempo existe entre a importação e o faturamento, e é essa janela que decide se as opções B e C chegam a tempo. Medir antes de escolher é barato: uma query sobre o histórico do `status`, se existir, ou um campo novo.

## As opções

### A — Alerta (sem bloqueio)

A decisão 🔴/🟡 da sombra num PV do Omie vira aviso para quem pode agir, pelo mesmo push que a fila já usa (`credito_fila_alertar` e `enviar-push`), ou por um contador em `/credito/fila`. Quem recebe: o vendedor do cliente, você, ou os dois.

- **Bom:** chega a 100% dos pedidos reais. Não depende do Omie, não arrisca parar faturamento e desliga com um clique.
- **Ruim:** é aviso, não trava. A eficácia depende de alguém ler. O sensor de uso (alerta lido → pedido segurado) nasce junto.
- **Esforço:** pequeno. A sombra e o canal de push já existem: falta a regra de quem recebe o quê e a deduplicação.

### B — Bloqueio de faturamento no Omie (por cliente)

O cadastro do cliente no Omie tem `bloquear_faturamento` (S/N); o campo já é lido em `omie-cliente-trocar-vendedor`. O sistema marcaria o cliente quando a decisão for 🔴, por exemplo piso vencido > 60 d comprovado, e desmarcaria quando sair.

- **Bom:** trava de verdade, no lugar onde o faturamento acontece. Vale para **todos** os pedidos do cliente, inclusive os criados por outros canais.
- **Ruim:**
  - o efeito é **por cliente**, não por pedido: segura todos os pedidos dele, até o pequeno à vista;
  - é escrita no ERP: um erro de dado (sync defasado, título baixado no Omie e ainda aberto no espelho) **para faturamento real**;
  - exige o mesmo rigor da redução 5b: só evidência comprovada, um escritor só, trilha, desfazer automático e um "liberar" manual auditado;
  - um grupo de 2 cadastros (Colacor SC + Oben) teria de ser marcado nos dois.
- **Esforço:** médio a grande. Edge nova que escreve no Omie, sonda, ledger de quem marcou o quê, e a política de quando desmarcar.

### C — Etiqueta no Omie (visível, sem trava)

O sistema grava uma tag no cliente (o Omie tem `tags`; o sync já as lê) ou uma observação no pedido, por exemplo `CRÉDITO: CONSULTAR`. Quem fatura vê a etiqueta no Omie e decide.

- **Bom:** chega a quem fatura sem trocar de tela. Não para nada sozinho e é reversível.
- **Ruim:** é aviso, como a A, só que dentro do Omie. Também é escrita no ERP (menos grave que a B). A tag fica velha se o "tirar" falhar.
- **Esforço:** médio. Edge que escreve tag ou observação, com sonda e ledger.

## Como comparar

| | Alcança pedido do Omie | Trava | Risco de parar venda boa | Escreve no ERP | Reversível | Esforço |
|---|---|---|---|---|---|---|
| A — alerta | sim | não | nenhum | não | trivial | pequeno |
| B — bloqueio no cliente | sim | **sim** | **alto** (por cliente) | **sim** | com rotina de desfazer | médio–grande |
| C — etiqueta | sim | não | baixo | sim (leve) | com rotina de tirar | médio |

Uma sequência possível, que fica para você decidir: **A primeiro, com sensor**. Ela mostra quantos 🔴 reais aparecem por semana e quanto deles vira atraso. Esse é o sinal de fase N que a regra da casa exige antes da fase N+1. A **B** entra depois, só para o caso 🔴 piso comprovado e com o desfazer automático provado. A **C** só se quem fatura não usa o app.

## O que preciso de você

1. Qual opção (ou sequência) seguir.
2. Para A ou C: quem recebe o aviso (vendedor, você, quem fatura).
3. Para B: aceita travar **o cliente inteiro** (todos os pedidos) no 🔴 comprovado?

## Decisão (2026-12-01 — founder delegou: "pode decidir junto com o fable")

Decidido por Claude (Opus) + 2ª opinião independente do Fable, que convergiram.

1. **Sequência: A agora → B só com sinal → C só se quem fatura não abre o app.**
   - **Quem recebe:** 🔴 `piso_vencido_60d` → push ao **vendedor da carteira** (sem vendedor mapeado → founder). Founder recebe **resumo diário** (contagem, R$, top 5), não push por PV (~5 🔴/dia viraria ruído). 🟡 `sem_limite` → só contador em `/credito/fila`, sem push.
   - **Dedup:** 1 alerta por **(raiz do grupo, motivo) por episódio aberto** — chave na raiz, não no cadastro (Colacor SC + Oben = 1 cliente). PV novo no mesmo episódio só incrementa. Re-alerta só se o motivo mudar, o episódio fechar e reabrir, ou 7 d sem ação.
   - **Sensor no ledger, nasce junto:** emitido → aberto → desfecho (faturado mesmo assim / segurado / título pago), denominador = 🔴 emitidos. É o sinal de fase N que libera discutir a B.
   - **Janela importação→faturamento:** segue desconhecida. `sales_orders` não tem data de faturamento; `updated_at − created_at` dos faturados em 30 d (p50 ~254 h, p80 ~495 h) é só **teto** (sync posterior toca `updated_at`). A A não depende dela; B/C dependem.
   - **Muda a decisão se:** janela de minutos/faturamento automático (A não segura nada → C); alertas lidos e faturados mesmo assim virando atraso (→ B restrita ao piso comprovado, desfazer provado); falso-positivo relevante por espelho defasado (→ consertar a fonte antes de alertar).
2. **Arredondamento (trava da edge, `credito-ia-avaliar/politica.ts`): piso de UM degrau, só no 1º degrau.** Proposta pós-teto em **[R$ 50, R$ 100)**, com teto ≥ 100 e prazo > 0 → **R$ 100**, com trava nomeada (`piso_degrau_100`). Abaixo de 50 continua 0; acima de 100 o `floor` continua. Exposição extra ≤ R$ 50/grupo, nunca acima do teto determinístico, e **toda proposta passa pela aprovação do founder** (o único caminho automático, a redução, só diminui). Acompanhar a inadimplência da coorte de limite 100 à parte.

## Implementação da opção A (2026-12-02)

Migration `20261202120000_credito_alerta_omie.sql` + prova `db/test-credito-alerta-omie.sh` (sombra real, C e pt_BR, 74 asserts de controle, 21 sabotagens). Front: aba **Pedidos do Omie** em `/credito/fila` e `/credito/alerta/abrir/:lote`.

- **Job próprio** (cron `credito-alerta-omie`, 7-59/15) que só LÊ `credito_sombra_decisao`; não toca sombra, gate efetivo nem push (md5 conferido na pós-condição). Ordem do tick: entrada → reconferência → desfecho → envio → push.
- **Episódio** = (raiz, `piso_vencido_60d`). Fecha só com evidência: o `credito_sombra_avaliar` reexecutado passa do piso **e** do sync, na mesma raiz, sem exceção de crédito. Piso indeterminado, sync defasado ou exceção de um pedido não fecham.
- **Envio** só com 🔴 reconfirmado na última reconferência. Vai ao dono da carteira (`carteira_assignments`, papel staff), ou ao founder se não houver. O push é agrupado por destinatário e não leva nome de cliente. Re-envio: 7 dias sem abrir (a abertura conta por episódio), ou 7 dias com PV novo.
- **Sensor** (denominador = envios emitidos) → aberto → desfecho por PV. Desfechos possíveis:
  - `faturado_com_episodio_aberto`: só com 🔴 confirmado no mesmo tick;
  - `faturado_piso_nao_confirmado`;
  - `faturado_apos_regularizar`;
  - `segurado_ate_regularizar`: no painel, só conta quando houve aviso antes;
  - `cancelado`;
  - `excluido`.
- **Resumo diário** ao founder às 08:00 BRT (`credito-alerta-omie-resumo`). 🟡 `sem_limite` aparece só como contador.
- **Limite conhecido:** um PV que ficou "segurado" num episódio fechado não entra no episódio novo da mesma raiz até a sombra reavaliá-lo. Perde recall, nunca precisão.
- **Canal em 2026-12-02:** nem o vendedor de 39 das 41 raízes com alguma decisão 🔴 nem o founder têm `push_subscriptions`. Os envios nascem `sem_canal` e são reenviados a cada tick até alguém ativar a notificação. O contador na fila é o canal visível até lá.
- **Revisão:** Codex sem cota (exit 75 até 10:54). Foi feita a revisão adversária independente (Caminho B), que achou 2 P1 e 7 P2, todos corrigidos e provados, exceto P2-5 (recall) e P2-6 (nota). Codex retroativo feito em 2026-12-02: ver §"Revisão Codex retroativa" abaixo.
- **Quando medir a fase B (query, não recado):** `SELECT * FROM public.credito_alerta_omie_painel()` como gestor, ou `psql-ro` nas tabelas `credito_alerta_omie_*`. Sinal de fase N = envios emitidos > 0 com `envios_abertos / envios_emitidos` e `pv_faturado_apos_alerta` (alertado e faturado com 🔴 confirmado).
- **No ar (2026-12-02):** PR #4398 (squash `5d612f2d9`). Migration aplicada por `db:aplicar` (ensaio antes; recibo #1662, sha256 `fc21a3aa…`). Conferido por psql-ro:
  - 5 tabelas com RLS e 5 funções;
  - md5 do `credito_sombra_avaliar` inalterado;
  - 2 crons ativos com dono `postgres`;
  - 0 EXECUTE para PUBLIC/anon.
- **1ª rodada (11:37 UTC):** `ok`, 0 erros. Abriu 15 episódios (24 PVs), todos reconferidos 🔴. Gerou 15 envios ao vendedor, todos `sem_canal / sem_assinatura_push`.
  - O universo de 15 raízes e 24 PVs bate com a contagem independente: PV vivo, não faturado nem cancelado, com última decisão 🔴.
  - O "41" do pré-voo contava qualquer decisão 🔴, inclusive de PV já faturado ou cancelado.
- **Falta para o canal funcionar:** Publish do front (founder) e ativar as notificações no app (vendedor e founder).

## Revisão Codex retroativa (2026-12-02)

`Codex: código=gpt-6.2-astra·max · 805 s · 359.410 tokens · extra=retroativo (Caminho B na entrega)`. O prompt cobriu
a migration do alerta, a prova, o front e os diffs dos 6 PRs da rodada 2. O parecer integral está nas notas da sessão
(`side-session-notes/…/codex-retroativo-credito-2026-12-02.md`). Veredito do Codex: **reprovado**, com 0 P0, 17 P1 e 7 P2.
Cada achado foi conferido no código e em prod (psql-ro) antes de entrar.

**Corrigidos** na migration `20261202210000_credito_alerta_omie_codex.sql`, provada por `db/test-credito-alerta-omie-codex.sh`:

| Achado | Correção | Alcance em prod (02/12) |
|---|---|---|
| P1-1 carteira no alias cai no founder | `private.credito_alerta_omie_destino(raiz)` resolve `customer_canonical_alias` ativo | latente: 0 de 120 raízes só por alias |
| P1-2 transferência de carteira | envio não emitido é re-endereçado ao dono atual; ex-dono que abre aviso antigo vê a FOTO (`atual=false`) | latente |
| P1-3 🔴 de outra raiz confirma | 🔴 só conta na mesma raiz; senão `ultimo_motivo = raiz_divergente` | latente |
| P1-4 PV do app / decisão superada | entrada e 🟡 só com `origem = 'omie'` e decisão vigente (régua de `credito_sombra_pv_atual`) | latente: 682 decisões, todas `omie` |
| P1-6 push com 🔴 de até 1 h | push só de episódio reconferido no tick; envio prestes a sair entra na reconferência | real: os 20 `sem_canal` do vendedor sairiam assim quando ele ativar |
| P1-8 exceção do próprio PV conta como ignorado | desfecho `faturado_com_excecao` | latente: 0 exceções |
| P1-9 resumo sela R$ 0 sem rodada medida | resumo exige a última rodada OK, 0 erro, ≤ 30 min; senão `sem_rodada_recente` e o cron tenta de hora em hora (11–14 UTC) | real como classe |
| P1-10 🟡 some no 61º dia | sem corte de 60 d (só PVs abertos) | latente até 25/01 |
| P2-1 re-alerta comparava com a criação do aviso | compara com o enfileiramento | latente |
| P2-4 policies dão 42501 ao gestor | policies pelo `private.pode_ver_carteira_completa` (o wrapper `public` não tem EXECUTE para `authenticated`) | real; o front usa só as RPCs, então ninguém viu |
| P2-5 contador da aba parava em 50 | `vermelho_total` no painel | latente |
| P2-6 menu marcava "ativas" com o reparo falhando | `usePushSubscription` espera o `upsert_push_subscription` | real como classe |

**Fora, documentados:**
- P1-5: o valor por PV fica congelado na entrada. É a foto do aviso, não fabricação.
- P1-7: fechar no meio de um sync paginado. Não se reproduz, porque o título que causa o 🔴 já está no espelho antes do sync, então não há título vencido há 60 dias "inserido depois".
- P2-2: ordem entre faturado e pago quando os dois aparecem na mesma leitura (nuance do sensor).
- P2-3: o resumo também sai quando só há 🟡. É a contagem que o desenho pede.

A prova reproduz o P2-4 sobre a migration antiga, com a ACL de prod (`PR0`: gestor → 42501).

**No ar (2026-12-02):** PR #4421 (squash `85aade98`), mergeado às 22:13 UTC. Migration aplicada por `db:aplicar` com autorização do founder. Houve ensaio antes; o recibo é #1701 (sha256 `647863d9…`), concluído às 23:28:03 UTC. Conferido por psql-ro:
- os 5 corpos novos + `credito_alerta_omie_destino`;
- 0 EXECUTE para anon; `authenticated` executa só `painel`/`abrir`;
- 5 policies pelo `private.pode_ver_carteira_completa`;
- cron do resumo `0 11-14 * * *` com dono `postgres`;
- `credito_sombra_avaliar` inalterado (`c9e700ab…`).

1º tick com o corpo novo (23:37 UTC): `ok`, 0 erros. As tentativas `sem_canal` por tick caíram de 19 para 1, porque agora só se tenta o push de episódio reconferido no tick. 21 episódios abertos, 21 envios ao vendedor `sem_canal`. Falta o Publish do front (founder).

**Leitura de 03/12 (11:05 UTC, psql-ro):**
- **1º resumo diário:** dia 03/12, gerado às 11:00:01 pelo cron `credito-alerta-omie-resumo` (`succeeded`), status
  **`enfileirado`**, como esperado. Trouxe 19 episódios abertos, 21 novos nas últimas 24h e 31 PVs pendentes, somando
  R$ 21.255,84. No amarelo foram 6 PVs de 6 grupos, somando R$ 695,95. Houve 1 destinatário.
- **Envios ao vendedor:** continuam 21 `sem_canal`/`sem_assinatura_push`. O último foi em 02/12 22:22, sem envio novo.
  O vendedor precisa ativar as notificações para sair de `sem_canal`.
- **Sinal da fase B:** ainda não há denominador (0 envios emitidos ao vendedor). Medir de novo depois do Publish e da
  ativação do push.

