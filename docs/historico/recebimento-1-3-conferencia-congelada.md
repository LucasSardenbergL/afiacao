# Recebimento · Fase 1 · PR 1.3 + P0.1 — conferência congelada (2026-12-19)

> Plano: `docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md`, linha 1.3 (D5, R13.5).
> Pré-requisito **P0.1** para ligar a escrita no Omie (`docs/historico/recebimento-1-5-lote-nao-bloqueante.md`,
> "Pré-requisitos para LIGAR a escrita"). Programa "ligar a escrita, piloto OB" (autorizado pelo founder em 2026-12-19).
> Camadas: **migration** `db/2026-12-19-recebimento-1-3-conferencia-congelada.sql` · **Publish** (front). Sem edge.

## O problema

A conferência gravava direto nas tabelas: `nfe_recebimento_itens` (contagem, divergência), `nfe_lotes_escaneados` e o
status de `nfe_recebimentos`. Os escritores eram a tela, o front antigo em cache do Service Worker (que só troca de
build quando o usuário clica) e o replay da fila offline. O fim da conferência era um UPDATE com o status que a TELA
calculava sobre o cache. Nada impedia uma unidade contada, um lote ou uma divergência de chegar **depois** de a NF
estar conferida, ou no meio da efetivação. Com a escrita no Omie ligada, o app mandaria ao Omie uma contagem diferente
da que decidiu.

## O que mudou

- **Regra no banco, para qualquer escritor** (trigger, não só RPC). O front antigo e a fila offline caem na mesma regra
  sem depender do Publish.
- `nfe_conferencia_desfecho(nfe)`: a completude num lugar só. `conferido` exige **todo** item conferido com
  contada = esperada (esperada desconhecida nunca completa); algum item em divergência dá `divergencia`; o resto é
  `incompleta: …`.
- **Itens e lotes congelados** (`trg_nfe_conferencia_guarda_item` / `_lote`, todo papel, inclusive service_role): só
  mudam com a NF em `pendente`/`em_conferencia`/`divergencia` **e** sem lock de efetivação vivo (10 min, o TTL do
  claim). O trigger trava a NF com `FOR SHARE`, então contagem e finalização se serializam.
- **NF pelo cliente** (`trg_nfe_conferencia_guarda_nf`, só `authenticated`/`anon`; edge e RPC SECURITY DEFINER passam):
  colunas de efetivação e identidade imutáveis (lock, flags de passo, tentativas, `efetivado_at`, erro, `omie_id_receb`,
  chave, armazém); status só da conferência para a conferência; `conferido` só com o desfecho `conferido`; nada com
  lock vivo; NF congelada não volta pela tela; INSERT só nasce `pendente` e limpo.
- **RPC `finalizar_conferencia(nfe)`**: staff, `FOR UPDATE`, grava o desfecho do banco, conferente e a trilha no ledger
  (`operacao='finalizar_conferencia'`, fora da lista de escrita que a edge lê). Idempotente: o 2º clique devolve
  `conferido` sem mudar nada. O `handleFinalize` usa a RPC (`src/services/recebimento-finalizar.ts`) e só chama a
  efetivação com o desfecho `conferido` vindo do banco.
- Status fora da lista editável é congelado **por omissão**. Um status novo (ex.: `aguardando_confirmacao`, PR C) já
  nasce congelado.

## Decisões

- **P0.1 = o 1.3, no mesmo PR.** O congelamento só fecha a corrida se a finalização for transacional, e a finalização
  sem congelamento não protege nada.
- **O 1.2 (contagem como evento) fica fora.** O trigger já barra a escrita direta, inclusive o replay offline.
- **Reabrir conferência fica fora.** Nenhuma tela reabre hoje. Quando uma NF pode voltar é decisão da resolução de
  intenção (P1-C, com época).
- **Fila offline:** o aparelho que finaliza recusa enquanto houver contagem da mesma NF na SUA fila. A fila de OUTRO
  aparelho, que o front não vê, cai no banco: falha no flush com `REC20` e **fica** na fila
  (contador visível, `attempts++`), sem gravar nada. É o comportamento seguro. Descartar com evidência fica para
  quando houver sinal de que acontece.

## Codex REPROVOU a 1ª versão (e o que mudou)

A 1ª versão (42 asserts) voltou com 4 P0, todos reproduzidos no PG17 antes de corrigir:

- **P0.1 — troca de vínculo escapava da trava.** Um `UPDATE` que move o lote ou o item para outra NF era conferido
  só contra a NF de DESTINO. Agora o vínculo item→NF e lote→item é **imutável** (`REC26`).
- **P0.2 — DELETE em cascata apagava conferência e ledger.** O trigger da NF passou a cobrir `DELETE`: só some NF
  editável, sem lock e sem intenção no ledger. E a linha `fase='intencao'` do ledger é **imutável**
  (`trg_nfe_efetivacao_guarda_intencao`, `REC27`). Na prod nenhum cron, edge ou script apaga NF ou ledger (conferido).
- **P0.3 — a edge (service_role) podia reabrir NF congelada.** Agora o service_role tem a sua máquina de transições:
  não volta para status editável (`REC20`) e não grava `conferido` (`REC22`, só a RPC grava).
- **P0.4 — "Finalizar com divergência" podia mandar efetivar.** Se a última contagem fechasse entre a tela e o clique,
  o banco devolvia `conferido` e o front efetivava uma NF que o conferente viu como divergente. A RPC recebe
  `p_desfecho_esperado` (o que a tela mostrou) e recusa com `REC24` se o desfecho do banco for outro.
- P1/P2 tratados: o front recusa finalizar com contagem da MESMA NF parada na fila offline; autoria imutável em NF
  congelada; o caminho idempotente revalida a contagem (`REC23`); `55P03` (lock_timeout de 5 s) vira frase; a fixture
  reproduz as policies da prod **por operação**; provas de lote concorrente com a espera **provada** (`ESPERA=1`); a
  falsificação exige o **fragmento do resultado errado**, não só o vermelho; o PÓS confere `tgqual IS NULL` e o dono.
- **Re-verificação (Codex, 437 s · 111k tokens): os 4 P0 fechados; REPROVOU por 2 P1 + 2 P2, corrigidos:**
  a guarda offline via só a fila do usuário logado (A enfileira, B finaliza no mesmo coletor → a leitura de A
  recusada para sempre) e dependia de `getUser()`, que falhando devolvia zero. Agora conta a fila de **qualquer dono**
  deste aparelho (`getQueuedByKindDeQualquerDono`, só para guarda) e não consulta o usuário. A autoria congelada
  passou a valer também para a edge (S4; nenhum escritor service grava conferente/data). A sabotagem do DELETE com
  intenção agora exige o texto do `REC27` da cascata, não o "esperava REC26" que qualquer falha produz.
- **Confirmação (2 rodadas curtas):** a 1ª achou a fila legada `offline_queue_v1` (sem dono) fora da guarda → a
  leitura passou a usar `lerTudo()` (v2 + v1), com teste falsificado. A 2ª: **APROVADO**.
- **Aceitos como fora de escopo:** atomicidade da unidade física entre dois aparelhos (é o 1.2, contagem como evento) e
  o lock da migration não serializar funções que não dependem umas das outras.

## Provas

- PG17 `db/test-recebimento-1-3-conferencia-congelada.sh`: **68 asserts** em `C` e em `pt_BR.UTF-8`, incluindo cinco
  provas de duas sessões sincronizadas pela aquisição, cada uma com a espera provada (contagem → finalização vê a
  divergência; finalização → contagem encontra a NF congelada; o mesmo pela finalização direta do front antigo; lote em
  voo × finalização nos dois sentidos).
- `--falsificar`: **34 sabotagens vermelhas / 0 falhas**, com controle verde na mesma invocação e o fragmento do
  resultado errado conferido em cada uma. Uma sabotagem saiu: tirar o ramo "item sem NF" do trigger fica vermelho pela
  **FK** (`23503`), não pelo trigger — o ramo é defesa redundante, e o V3 ficou sem sabotagem própria (anotado no
  teste). Na 1ª versão, o primeiro laço teve
  3 falhas que eram do TESTE: `rpc_sem_for_update` apontava para o assert errado (sem o `FOR UPDATE`, o próprio UPDATE
  da RPC ainda espera; quem expõe o buraco é o desfecho calculado antes da trava, T1), e a mensagem do PÓS era cortada
  pelos NOTICEs do `DROP TRIGGER IF EXISTS` antes do recorte de 300 caracteres.
- Vitest `src/services/__tests__/recebimento-finalizar.test.ts` (nome da RPC e dos 2 argumentos, `REC24`, `55P03` e
  demais SQLSTATE → frase, resposta fora do contrato não é sucesso, pendências offline só da mesma NF) + os testes da tela de conferência.

## No ar (2026-12-19)

- Merge do #4687 às 16:05 UTC (`8661e4f67`).
- Migration pelo envelope: `bun run db:aplicar db/2026-12-19-recebimento-1-3-conferencia-congelada.sql`, tentativa
  **#1946** virou recibo, sha256 `65334b5c…`.
- Conferido por fora (psql-ro, outra conexão):
  - os 6 `md5(prosrc)` batem com os pinados no PRE/PÓS;
  - `finalizar_conferencia`, `guarda_item` e `guarda_lote` são SECURITY DEFINER, os demais INVOKER;
  - os 4 triggers estão em `O` (habilitados);
  - `finalizar_conferencia(uuid,text)` tem EXECUTE para `authenticated` e `service_role`, e não para `anon`.
- A query de validação do corpo do PR usava `md5(pg_get_functiondef)`, que é outra base de cálculo. O pin é sobre
  `prosrc`.
- `deriva:corpo:prod` e `authz:carimbo` saíram com exit 0, sem achado novo.
- Publish feito pelo vigia, só depois do recibo: `lovable-publish.sh --esperar` → `NO_AR=8661e4f6…`. A ordem
  migration → Publish ficou garantida pela retenção do vigia.
