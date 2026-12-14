# Picking v2 — exceções do piloto (C4 · K6)

> Procedimento de exceção exigido **antes** do piloto da Fase 1 (plano `docs/superpowers/plans/2026-12-13-picking-estoque-estado-da-arte.md`, itens C4 e K6 da spec `…-design.md`).
> **Parte 1** é a folha para imprimir e deixar com o supervisor e o separador. **Parte 2** é a técnica: o que o sistema faz hoje, com evidência, e as lacunas.
> Medido em produção em **2026-12-13** (leitura `psql-ro`; queries na Parte 2 §5).

---

## Parte 1 — Folha do piloto (imprimir)

**Quem é quem no piloto**

| Papel | Nome | Como chamar |
| --- | --- | --- |
| Separador (Oben) | ____________ | ____________ |
| Supervisor do piloto | ____________ | ____________ |
| Founder (escala) | Lucas | ____________ |

**Telas**

- Separador: **Separação** no Zebra (`/admin/estoque/picking/mobile`).
- Supervisor: **Estoque → Picking**, aba do painel do supervisor (desktop). Tem a tabela da fila e o card **"Coleta do Omie (últimas 24 h)"**.

**Regra de ouro:** o app **não fatura** nada. O pedido só sai da empresa depois que alguém fatura no Omie. Na dúvida, **segure o volume separado** e não entregue para faturar até o supervisor confirmar.

### ⛔ Antes de começar cada turno (supervisor, 2 minutos)

1. Abra o painel e olhe o card **"Coleta do Omie"**: a **"Última coleta completa"** tem que ser de **menos de 15 minutos** atrás (das 08h às 19h, de segunda a sábado). Se não for, vá para a exceção **E3**.
2. **Até a edge `picking-fila-omie` v0.9 estar no ar** (correção da L1: pedido cancelado sai da fila sozinho; confirme com `bun run pendencias:deploy`): antes de liberar uma tarefa para o separador, abra o pedido no Omie e confira que **não está cancelado**. Antes da v0.9, 3 em cada 4 tarefas "Separável" eram de pedido cancelado. Depois dela, a conferência só é necessária quando o card mostrar "sem listagem completa" (ver E2).

### Exceções

| # | O que aparece | Separador faz | Supervisor faz | Chama o founder quando |
| --- | --- | --- | --- | --- |
| **E1** · Pedido alterado durante a separação | No meio da tarefa: faixa **"Separação parada"**. Na fila: selo **"Pedido alterado — reconferir"**. | Para de bipar. **Não** fecha nem libera o volume. Avisa o supervisor. | Abre o pedido no Omie e compara com o que já está no volume. Tira do volume o que saiu do pedido ou mudou de quantidade. Só então marca **"Conferi fisicamente o que já está no volume"** e toca **Retomar**. As linhas alteradas recomeçam do zero. | O pedido muda de novo depois de retomado, ou a mesma tarefa é suspensa 3 vezes. |
| **E2** · Pedido cancelado no Omie | **Com a v0.9:** em até 1 coleta completa (~6 min), a tarefa some da fila. Se estava **em separação**, a tela mostra **"Separação parada"** e a tarefa sai da fila; no painel do supervisor ela vai para a vista **"Interrompidas no Omie"** (L9 resolvida no #4675), com "Estava: Em separação" e o aviso de peça no volume. Tarefa já **separada** não muda (fica para a conferência). **Antes da v0.9:** o app não avisa nada (L1). | Se a tela parar no meio, para e avisa o supervisor com o nº do pedido. Não conclui e não estorna. | Confirma no Omie. Manda devolver as peças do volume para o estoque (a vista "Interrompidas no Omie" lista quem estava em separação) e anota no caderno do piloto. Se o card mostrar "sem listagem completa", o cancelado continua "Separável" até a próxima coleta completa: confere no Omie antes de liberar. | Sempre que um cancelado chegar a ser **concluído** (separado), ou se reaparecer na fila depois de sumir. |
| **E3** · Coleta atrasada (Omie lento, fora do ar ou edge falhando) | No painel: **"Última coleta completa"** há mais de 15 min, ou erros no card. **O separador não vê nada** (lacuna L4). | Só fica sabendo pelo supervisor. Segue as ordens abaixo. | **15 a 30 min:** deixa terminar as tarefas que já estão em andamento e não libera tarefa nova. **Mais de 30 min:** não começa nada novo. Antes de concluir uma tarefa em andamento, confere o pedido no Omie (alteração ou cancelamento). | Mais de **60 min** sem coleta completa em horário de trabalho, ou o card mostra erro em todas as últimas execuções. |
| **E4** · Omie fora do ar (nem o site abre) | Igual à E3, e o supervisor não consegue abrir o pedido no Omie. | Termina só a tarefa que está na mão. Separa o volume com etiqueta manual "AGUARDANDO OMIE". | Não libera tarefa nova. Os volumes ficam **segurados** até o Omie voltar e cada pedido ser conferido. Ninguém fatura com o Omie fora mesmo, então nada sai errado sem querer. | Omie fora por mais de 1 hora em horário de expedição. |
| **E5** · Fora do horário da coleta (antes das 08h, depois das 19h, domingo) | Nada muda na tela. A fila está **congelada** desde a última rodada (lacuna L5). | Não separa fora do horário durante o piloto. | Não escala turno fora de 08h–19h no piloto. | Se for preciso separar fora do horário: decidir antes. |
| **E6** · Tarefa "fora da listagem do Omie (não separar)" que estava **em separação** | A tarefa some da fila de trabalho e vai para a seção recolhida, com o volume pela metade. | Para. Não conclui (o app recusa). Avisa. | Olha no Omie: se o pedido foi **faturado** por fora, o volume vai junto com a nota. Se foi **cancelado**, devolve as peças ao estoque. Anota no caderno: a tarefa fica na tela (lacuna L3). | Sempre: no piloto, isso não deveria acontecer. |
| **E7** · Leitura recusada pelo servidor | Aviso **"RECUSADAS pelo servidor — tire do volume"**. | Tira do volume as peças das leituras recusadas. Bipa de novo só depois de ver a tarefa voltar a "em separação". | Se repetir na mesma tarefa, olha se ela foi suspensa (E1) ou ficou fora da listagem (E6). | Recusas repetidas sem suspensão nem ausência (pode ser bug). |
| **E8** · Tarefa "Bloqueada por dado" (ex.: pedido sem itens) | Selo **"Bloqueada por dado"**. | Não pega. | Corrige o pedido no Omie (quem cadastrou). A coleta seguinte libera a tarefa sozinha. | O dado no Omie está certo e a tarefa continua bloqueada. |

**Caderno do piloto:** toda exceção E2, E4 e E6 vai para o caderno com data, hora, nº do pedido e o que foi feito. É o dado que decide as correções L1–L4.

---

## Parte 2 — Técnica: o que o sistema faz hoje e as lacunas

### 1. A coleta (K6)

- **Edge `picking-fila-omie`** (modo `sincronizar`, uma conta por chamada) lista `ListarPedidos{etapa:'10'}` desde a janela (`supabase/functions/picking-fila-omie/coleta.ts`, `janelaDaListagem`: hoje − 30 dias, ou a inclusão da tarefa aberta mais antiga que **não** está ausente ≥ 2×). Ela pagina até a página vazia (teto de 40 páginas × 50) e grava com uma única chamada a `picking_sincronizar_fila` (`supabase/functions/picking-fila-omie/index.ts`, `sincronizarConta`).
- **Crons** `jobid 199` (oben) e `200` (colacor): `1-59/6 11-21 * * 1-6`, ou seja, a cada 6 min das 08:01 às 18:55 BRT, de segunda a sábado, com `timeout_milliseconds := 150000` (medido em `cron.job`).
- **Erro:** qualquer página com erro aborta a rodada e nada vai ao banco (`supabase/functions/picking-fila-omie/coleta.ts`, `paginar`; `supabase/functions/picking-fila-omie/index.ts`). Só o fault de concorrência é repetido, após 5, 10 e 20 s (C19, `retentativas_concorrente`). REDUNDANT, timeout e 5xx esperam o próximo cron.
- **Registro:** `acoes_execucoes`, slugs `picking_fila.sincronizar_<conta>` (`comRegistro`). Em `picking_coleta_estado` (só `service_role`), o `aplicada_em` só anda quando a sync aplica. Erro não deixa rastro ali.
- **O que o operador vê:** nada. O supervisor vê o card "Coleta do Omie (últimas 24 h)" (`src/components/picking/PainelSupervisor.tsx`, `CardSaudeColeta`; fonte `acoes_execucoes` via `src/lib/picking/saude-coleta.ts`), **só em texto**: sem limiar, sem cor, sem alerta.
- **Monitores:** nenhum (`_data_health_compute`, `data_health_watchdog`, Sentinela) cobre a coleta do picking. A sonda de cron prova só o deploy e a versão.

**Medido (últimos 30 dias, `acoes_execucoes`, só rodadas com sucesso):**

| Conta | Rodadas ok | Intervalo p50 | p95 | Maior buraco no mesmo dia | Duração p95 / máx |
| --- | --- | --- | --- | --- | --- |
| colacor | 2.668 | 6 min 00 s | 6 min 31 s | **3 h 24 min** (07/12, 15:49→19:13 UTC) | 15,5 s / 23 s |
| oben | 2.708 | 6 min 00 s | 6 min 19 s | **3 h 24 min** (07/12, mesma janela) | 19,8 s / 38,7 s |

- **Erros por semana:** colacor tinha 4 a 22 por semana até novembro e teve **46/660** na semana de 07/12. Oben teve **33/660** na mesma semana, depois do deploy da v0.8 (atestada em 06/12 15:20). A v0.8 não zerou os erros.
- **Causas:** "Consumo redundante detectado (REDUNDANT)", ≥ 59 ocorrências; "Já existe uma requisição desse método", ≥ 52 (contadas só nas 8 mensagens mais frequentes); "Uncaught Error", 61. Os erros de colacor caem às **hh:01 de horas ímpares UTC** (11, 15, 17, 19): é o chamador concorrente já descrito no C19.
- **O apagão de 07/12:** 33 erros seguidos nas duas contas (REDUNDANT) e **nenhum alerta**. Só seria visível para quem abrisse o card.
- **Rodadas abandonadas:** zero (nenhuma linha `executando` órfã). Também zero rodadas puladas por reserva. Listagens incompletas: colacor 4, oben 15.
- **`net._http_response`:** guarda só ~6 h (17:10→23:10 UTC de hoje, domingo, sem cron de picking). **Não serve de série histórica** para esta edge. A fonte de verdade é `acoes_execucoes`, que a edge grava server-side.

**🧭 Defasagem máxima aceitável (proposta ao founder):** **15 min**. O normal é 6 min, e uma rodada perdida dá 12 min. Acima de 15 min, só tarefas já em andamento seguem. Acima de 30 min, conferência no Omie antes de concluir. Acima de 60 min, escala ao founder. São as faixas da E3. Hoje o limiar é **humano** (o supervisor lê o card). Transformar isso em selo ou alerta é sensor novo, e pela regra do CLAUDE.md só entra com incidente citado; o apagão de 07/12 é candidato, mas a decisão é do founder.

### 2. Pedido editado (C4)

- **Detecção** por hash físico (item, produto, quantidade, unidade, EAN), não por data (`M2:199-200`, `M1:319-321`). Mudança só de preço ou imposto não suspende.
- **Hash mudou:** as linhas mudadas ganham `revisao+1`, as removidas viram `ativa=false` e a tarefa ganha `revisao+1`/`estado_seq+1`. O status vira `suspensa_alteracao` se a tarefa já foi pega (`pega_em IS NOT NULL`, o que inclui `separado`); senão continua `aguardando`. O evento gravado é `linha_revisada` (`M2:276-311`).
- **Retomada:** `picking_retomar(..., p_reconciliacao_fisica)` exige `true` e aceita **qualquer staff** (`M2:728-741`). As leituras das linhas não alteradas continuam valendo; as das linhas alteradas param de contar. A reconciliação é **só declarada**: o sistema não diz o que tirar do volume.
- **No chão:** a tarefa é relida a cada 30 s (`src/hooks/picking/useSeparacao.ts`, `refetchInterval: 30_000`). Suspensa no meio da separação, o operador vê "Separação parada: Tarefa não está em separação" (`src/pages/picking/SeparacaoV2.tsx`, bloco `sep.bloqueio`), um texto que **não menciona** a edição no Omie. Na fila aparecem o selo "Pedido alterado — reconferir", o checkbox e o botão Retomar.
- **Medido:** **335 das 1.017 tarefas (33 %)** já tiveram linha revisada (oben 247, colacor 88; 607 eventos `linha_revisada`), todas em `aguardando`. **Zero** suspensões até hoje, porque nenhuma tarefa foi pega (zero leituras de operador). O caminho de suspensão nunca rodou em prod: o piloto será o 1º uso, e com 1/3 dos pedidos editados ele **vai** acontecer.

### 3. Pedido cancelado ou faturado por fora (C4)

- A edge **não lê** `infoCadastro.cancelado` (nenhuma ocorrência em `supabase/functions/picking-fila-omie/index.ts` nem em `supabase/functions/picking-fila-omie/coleta.ts`). O único sinal dela é estar ou não na listagem da etapa 10.
- Só que o Omie **mantém o pedido cancelado na etapa dele** (`cancelado='S'` em qualquer etapa; cânone em `supabase/functions/sync-reprocess/versao.ts` (nota da v1.22) e `supabase/functions/omie-vendas-sync/index.ts` (`omieStatusDoPedido`)). Então o cancelado continua presente na listagem e a tarefa continua **"Separável"**.
- Os ramos `interrompida_externa`/`saiu_da_etapa` (`M2:330-347`) só disparam por `p_confirmados_fora`, que a edge manda sempre vazio (`supabase/functions/picking-fila-omie/coleta.ts`, `p_confirmados_fora: []`). Hoje são código morto.
- O pedido que **sai** da etapa 10 (faturado, ou movido) ganha `ausente_rodadas+1` por rodada completa. Com ≥ 2, as RPCs pegar, ler, retomar e concluir recusam com `ausente_do_omie` (`M2:428,555,728,817`). O status não muda e não há evento.

### 4. Lacunas (por gravidade)

| # | Lacuna | Evidência | Silenciosa? | Bloqueia o piloto? |
| --- | --- | --- | --- | --- |
| **L1** | **Pedido cancelado no Omie aparece "Separável".** | Cruzamento com `sales_orders.status` (fonte: `omie-vendas-sync`, `cancelado='S'`): das tarefas **presentes** na etapa 10, **105 de 137 (oben)** e **73 de 95 (colacor)** são de pedido **cancelado**, ou ~77 % da fila operacional. Esses pedidos têm `sales_orders.updated_at` entre 02/12 e 13/12 e incluídos entre 14/09 e 10/12. | Sim | **Corrigida na edge v0.9** (este PR; vale depois do deploy). Antes dela, era bloqueante: 3 em cada 4 tarefas eram pedido morto. |
| **L2** | **Ausente ≥ 2× nunca encerra.** Faturado e cancelado viram "ausente" igual, sem evento, e a tarefa fica no status antigo para sempre. | **786 tarefas** (oben 590, colacor 196) estão ausentes desde **13/10**, com `ausente_rodadas` ≈ 5.700. Pelo `sales_orders`: 618 faturadas, 122 canceladas e o resto sem par. O contador "aguardando" do banco (1.017) é ~77 % fantasma; a tela já recolhe essas tarefas (`src/lib/picking/classificacao-fila.ts`). | Parcial: aparece recolhida, sem desfecho | Não (no piloto, a E6 cobre o caso). |
| **L3** | Não há RPC nem tela para **encerrar** uma tarefa (cancelada, ausente, separada por engano). | Não existe RPC de suspender, cancelar ou arquivar (mapa das RPCs, `M2`). | Não (fica visível) | Não. Fica anotada no caderno. |
| **L4** | **Coleta parada não chega a ninguém.** O operador não vê nada; o supervisor só vê se abrir o card, sem limiar. | Apagão de 3 h 24 min em 07/12 sem alerta. Nenhum monitor cobre `picking_fila.*`. | **Sim** | Não, com a checagem de turno e a E3. Sensor só com decisão do founder (regra de máquina meta). |
| **L5** | Fora de 08h–19h e no domingo, a fila fica congelada sem aviso. | Cron `11-21 * * 1-6`. | Sim | Não: o piloto roda no horário. |
| **L6** | Listagem suspeita persistente impede a ausência de contar, e um pedido que saiu nunca bloqueia. | `M2:189-191,323`; 19 incompletas em 30 dias. | Sim (só "N sem listagem completa") | Não. |
| **L7** | Mensagem de suspensão genérica, e a reconciliação física só declarada. | `src/pages/picking/SeparacaoV2.tsx` (bloco `sep.bloqueio`), `M2:734`. | Parcial | Não: a E1 instrui o que fazer. |
| **L8** | `picking_marcar_falta` não checa `ausente_rodadas`. | `M1:968-985`, não recriada em `M2`. | Sim | Não (efeito só local). |
| **L9** | ~~Tarefa `interrompida_externa` (cancelada no meio da separação) **some** do painel do supervisor e da fila.~~ **Resolvida no #4675** (só front; vale após o Publish): vista **"Interrompidas no Omie (N)"** no painel do supervisor (`?sup_vista=interrompidas`), com contagem por conta, pedido, cliente, status anterior ("Estava", do evento `interrompida_externa`), separador e quando. Query própria: não entra na fila nem nos KPIs. Leitura que falha mostra erro e "(—)", nunca "0". Sensor `picking.interrompidas_vistas`. **Continua:** as RPCs recusam até o estorno e as peças bipadas ficam no volume sem pendência registrada (a E2 segue valendo). | `src/components/picking/PainelSupervisor.tsx`, `src/lib/picking/interrompidas.ts`. | Não (agora visível) | Não. |

### 5. Correção da L1 — edge `picking-fila-omie` v0.9 (sem migration)

**O que muda.** Em cada rodada, o pedido da listagem com `infoCadastro.cancelado = 'S'` sai de `p_presentes`/`p_pedidos`, e o total desce pelo mesmo número de ocorrências. Assim a igualdade `cardinality(p_presentes) = p_total_de_registros`, que é a completude da RPC, vale depois se e só se valia antes. Se a tarefa é acompanhada, o código vai em `p_confirmados_fora`, e a RPC existente leva a tarefa a `interrompida_externa` com evento. A regra do cancelado é a canônica de `supabase/functions/_shared/omie-pedido.ts`: só o `'S'` exato, a mesma do `omie-vendas-sync`. Não há chamada extra ao Omie, porque o `infoCadastro` já vem na listagem.

**Proteções (revisão Codex):**
- Tarefa já `separado` não é tirada. Na RPC ela viraria `saiu_da_etapa`, o fim normal, e isso esconderia um volume pronto de pedido morto.
- Logo antes de aplicar, a edge relê o status dos cancelados e tira os que viraram `separado` durante a paginação.
- Tarefa `interrompida_externa` só volta à fila com `cancelado = 'N'` explícito. Um payload sem o campo não ressuscita os mortos.

**Riscos residuais (aceitos para o piloto, com follow-up):**
- ~~**Corrida curta:** uma tarefa concluída entre a releitura e o lock da RPC (milissegundos) ainda vira `saiu_da_etapa`.~~ **Fechada no #PRNUM** (migration `20261214180000_picking_sync_cancelado_ja_separado.sql`, sem mudança na edge; vale depois do apply). A RPC decide pelo status relido **sob o lock da tarefa**: se a tarefa está `separado` e o pedido foi cancelado (`p_confirmados_fora`), ela **não muda**, como a edge já faz com os separados. Não vira `saiu_da_etapa` nem é rebaixada. O resumo da rodada ganha `cancelados_ja_separados`, e `saidas_da_etapa` passa a ficar sempre em 0. Prova: `db/test-picking-sync-cancelado-separado.sh`, no núcleo do CI, com a corrida real em 2 sessões, o corpo antigo reproduzindo o bug, 4 sabotagens e os locales C e pt_BR. Parecer Codex: nenhum P0/P1.
- **Ausência artificial pela releitura da edge** (P2 do Codex, comportamento anterior a este PR): se a releitura de antes de aplicar tira o pedido de `p_confirmados_fora` sem devolvê-lo a `p_presentes`, a RPC conta uma ausência comum. Com `ausente_rodadas` já em 1, a tarefa recém-separada fica 1 rodada (~6 min) com `ausente_do_omie`, e a próxima coleta limpa. **Follow-up:** com a migration no ar, a releitura fica redundante e pode sair da edge. O deploy é edge **depois** do banco.
- **Listagem incompleta** (19 em 30 dias) adia a interrupção até a próxima coleta completa. Nessa rodada, o cancelado acompanhado continua "Separável". A E2 cobre o caso.
- **Desaparece do supervisor:** L9, resolvida no #4675 (vista "Interrompidas no Omie").

**Na 1ª rodada após o deploy, espere** ~105 eventos `interrompida_externa` na oben e ~73 na colacor, de uma vez, e nenhum nas rodadas seguintes. Confira em `acoes_execucoes`, nos campos `detalhes.resultado.interrompidas` e `detalhes.resultado.saidas_da_etapa` (este tem que ficar em 0 para os cancelados), além de `detalhes.cancelados_tirados` e `detalhes.confirmados_fora`.

### 6. Queries usadas (reproduzíveis, `psql-ro -v ON_ERROR_STOP=1`)

```sql
-- defasagem (30 d)
WITH s AS (SELECT acao, iniciado_em t FROM acoes_execucoes
           WHERE acao LIKE 'picking_fila.sincronizar_%' AND status='sucesso' AND iniciado_em > now()-interval '30 days'),
g AS (SELECT acao, t, t - lag(t) OVER (PARTITION BY acao ORDER BY t) gap FROM s)
SELECT acao, percentile_cont(0.5) WITHIN GROUP (ORDER BY gap), percentile_cont(0.95) WITHIN GROUP (ORDER BY gap),
       max(gap) FILTER (WHERE t::date=(t-gap)::date) FROM g GROUP BY 1;
-- suspensões e edições
SELECT account, tipo, de_status, para_status, count(*) FROM picking_eventos GROUP BY 1,2,3,4;
-- L1/L2: tarefa × status do pedido
SELECT t.account, CASE WHEN t.ausente_rodadas>=2 THEN 'ausente>=2' WHEN t.ausente_rodadas=1 THEN 'ausente1' ELSE 'presente' END,
       coalesce(s.status,'(sem sales_orders)'), count(*)
FROM picking_tarefas t LEFT JOIN LATERAL (SELECT status FROM sales_orders s
  WHERE s.omie_pedido_id::text=t.omie_codigo_pedido::text AND s.account=t.account
  ORDER BY s.updated_at DESC NULLS LAST LIMIT 1) s ON true GROUP BY 1,2,3;
```
