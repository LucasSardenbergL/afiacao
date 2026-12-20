# Recebimento 1.2: contagem como evento (R0.6, R0.7, D3)

> Plano: [`plans/2026-12-13-recebimento-estado-da-arte.md`](../superpowers/plans/2026-12-13-recebimento-estado-da-arte.md), Fase 1, PR 1.2.
> Migration: `db/2026-12-20-recebimento-1-2-contagem-evento.sql` · prova: `db/test-recebimento-1-2-contagem-evento.sh` (PG17).

## O problema

A conferência gravava a contagem com `UPDATE nfe_recebimento_itens SET quantidade_conferida = n+1` direto
do front: um toque = +1, sem identidade. Isso trazia três problemas:

- **Replay da fila offline:** reenviar o mesmo toque somava de novo.
- **Duas sessões no mesmo item:** a última escrita apagava a outra.
- **Sem rastro:** não ficava registrado quem contou quanto, nem de qual lote.

## O desenho (coluna materializada, edge intocada)

`quantidade_conferida` continua sendo **o** número lido pela finalização (`finalizar_conferencia`), pelo
congelamento (`nfe_conferencia_desfecho`) e pela edge `omie-nfe-recebimento`. A diferença é que agora ele
**é** `SUM(eventos)`, imposto nos dois sentidos. Por isso **a edge não muda**: nenhum deploy de edge
nem sonda.

- **`nfe_conferencia_eventos`:**
  - Imutável. UPDATE, DELETE e TRUNCATE são recusados por trigger com `REC28`.
  - Chave primária: `event_id`, um uuid gerado no **toque**, no cliente.
  - Colunas: item, NF, quantidade (≠0; o estorno é negativo), embalagens × unidades por embalagem, lote e
    datas opcionais, método (manual/ocr/scanner), conferente, `contado_em` e `registrado_em`.
  - As FKs são `RESTRICT`.
  - Segurança: RLS por armazém (`recebimento_pode_nfe`). O cliente só tem SELECT; nenhuma role tem
    INSERT direto, nem `service_role`.
- **Trigger `AFTER INSERT`:** materializa a soma e o `status_item`, venha a escrita de onde vier.
  - `conferido` só quando o total é igual ao esperado.
  - Excesso fica em `em_conferencia`.
  - Total 0 depois de eventos fica em `em_conferencia`, nunca `pendente`, por causa do estimador de WP.
  - Uma divergência já registrada é preservada.
- **Dois triggers `BEFORE` no item** (uma função, modo por argumento):
  - `coluna` (`UPDATE OF quantidade_conferida`): o cliente é recusado **sempre**, mesmo repetindo o
    valor atual. O dono e o `service_role` só gravam a coluna se ela for igual a `SUM`.
  - `item` (INSERT, `UPDATE OF status_item, id`): o item nasce com 0, o cliente só move `status_item`
    para `divergencia`, e o `id` é imutável para todo papel. As FKs são `ON UPDATE RESTRICT`.
  - Trocar o item de NF já era recusado pela `guarda_item` do 1.3 (`REC26`).
- **Lápides + `anular_evento_pendente`** (`SECURITY DEFINER`):
  - Pega a mesma trava do item que a guarda do evento pega antes de inserir.
  - Se o evento já existe, devolve `aplicado`.
  - Se não existe, grava uma lápide em `nfe_conferencia_eventos_anulados` (RLS, sem privilégio a cliente
    nem a edge) e devolve `anulado`. A partir daí, qualquer INSERT daquele `event_id` leva `REC31`.
  - Na PG17 estão provadas as duas corridas: a anulação espera a RPC em voo, e a RPC atrasada espera a
    anulação e é recusada.
  - Uma trava consultiva por `event_id` (`pg_advisory_xact_lock`) é pega na guarda do evento e na
    anulação. Isso mantém a decisão única por UUID mesmo que a anulação aponte outro item. A garantia
    supõe READ COMMITTED (a RPC); cliente e edges não inserem eventos.
- **RPC `registrar_contagem`** (`SECURITY DEFINER`):
  - Exige staff e `recebimento_pode_nfe`.
  - É idempotente: o replay de um `event_id` existente devolve `repetido`, inclusive com a NF congelada.
  - Trava ITEM e depois NF, e relê a autorização e o evento depois de travar.
  - Recusa replay com outro conteúdo ou outro conferente (`REC29`).
  - **Estorno amarrado ao total visto** (`p_total_visto`): se o total do item mudou desde que o conferente
    viu, a RPC recusa sob a trava do item (`REC32`). Assim, uma tela velha (outra aba, cache do service
    worker, consulta em voo) nunca tira de novo. O estorno também leva o **saldo do grupo** que o seletor
    mostrava (`p_saldo_visto`), porque total e lotes vêm de consultas de instantes diferentes. E a
    **revisão** vista (`p_revisao_vista`, nº de eventos do item, lida no mesmo snapshot do total): total e
    saldo podem voltar ao mesmo valor (−1 de um coletor, +1 legítimo), a revisão não volta. Se a revisão
    muda com o formulário aberto, ele fecha e avisa. O clique confere a revisão da abertura, e é essa que
    vai ao banco.
  - A decisão terminal (aplicado ou anulado) fica guardada no aparelho até o conferente tocar "Entendi". O
    aviso sobrevive a sair e voltar, e até lá estorno e finalizar ficam bloqueados. As decisões ficam numa
    lista por NF (uma nunca sobrescreve outra) e são relidas dentro da trava.
  - Recusa estorno que deixaria o saldo de um lote negativo (`REC30`).
  - Recusa NF congelada (`REC20`) e lock de efetivação vivo (`REC21`).
- **Lote:** viaja no evento. A view `nfe_conferencia_lotes` (`security_invoker=on`) agrega o saldo por
  lote. `nfe_lotes_escaneados` passa a recusar escrita de cliente.
- **Front:**
  - Tela "recebi N" por unidade ou por embalagem (3 × 12 = 36).
  - Estorno "Contei a mais?", só online. O grupo (lote ou sem lote) fica fixo a partir da abertura do
    formulário e nunca troca sozinho. Todo lote aparece escapado (JSON), sem colisão de rótulo.
  - Reserva, envio, resolução **e finalizar** passam pela mesma trava entre abas (Web Locks). A ocupação
    é marcada antes de pedir a trava, e o formulário fica desabilitado na espera. Sem a API não há estorno.
  - Se outro aparelho finalizar a NF com um estorno incerto aqui, um aviso com "Resolver estorno" aparece
    fora do item.
  - **Estorno de resultado incerto** (resposta perdida ou código indeterminado como `PGRST001`):
    - A pendência é gravada por NF no aparelho **antes** do envio, sobrevive a sair e voltar, e se
      sincroniza entre abas.
    - Enquanto ela existir, finalizar e novos estornos ficam bloqueados.
    - Ela **nunca é reenviada**: uma recusa `REC30` não deixa rastro, e o reenvio consumiria uma
      contagem posterior.
    - Também não se resolve por SELECT: sob READ COMMITTED, a RPC pode estar em voo.
    - "Resolver estorno" chama `anular_evento_pendente`, a decisão **terminal** (ver abaixo). A tela só
      libera depois de reler os saldos.
  - Só recusas levantadas antes de gravar (validação, regra de negócio, trava) encerram um estorno como
    "não aplicado".
  - O `eventId` nasce no toque e fica congelado nas variáveis da fila (kind
    `recebimento.contagem-evento`). O retry reenvia o mesmo id.
  - O contador mostra só o total que o banco devolveu.
- **Legado:** itens que ainda estejam na fila com o kind `recebimento.confirm-unit` são **descartados com
  evidência**: registro local, `track('recebimento.contagem_legada_descartada')` e um toast pedindo
  "reconte". Não há tradução para evento: um id determinístico fabricaria contagem em replay. É o mesmo
  precedente do picking v1.
- **Recusa definitiva na fila:** lote e datas são validados no toque, como espelho dos CHECKs. Se o banco
  ainda assim recusar de vez (`23514`, `23503`, `22007`/`22008`/`22P02`, `REC20`, `REC26`, `REC29`), o
  evento sai da fila com evidência (registro local + `track('recebimento.contagem_offline_recusada')` +
  aviso de recontagem). Erros transitórios continuam na fila com o mesmo id.

## Prova

- **PG17, 106 asserts verdes em `C` e em `pt_BR.UTF-8`:**
  - concorrência com 2 sessões e espera provada;
  - front antigo repetindo o mesmo número e status é recusado; o `id` do item é imutável;
  - replay duplicado mantém a soma;
  - congelada recusa evento novo;
  - finalização, congelamento e ledger veem o mesmo número que a `SUM`;
  - RLS sob `SET ROLE authenticated`;
  - PRE e PÓS da migration.
- **`--falsificar`:** 27 sabotagens ficam vermelhas, com o controle verde na mesma invocação. Por
  exemplo, remover a PK reprova o replay, tirar a releitura após a trava reprova a corrida, e uma policy
  aberta reprova o RLS. Duas sabotagens são redundantes por construção e ficaram documentadas no script:
  a guarda de congelamento no evento e a da RPC, porque a `guarda_item` do 1.3 já recusa o UPDATE da
  materialização com `REC20`.
- **Front:** os testes da tela (embalagem, `eventId` distinto por toque, offline não avança o contador)
  ficam vermelhos se o `eventId` for fixo ou se a quantidade enviada for 1. O teste do estorno sem
  resposta fica vermelho se finalizar não for bloqueado, se a pendência não persistir, se qualquer código
  encerrar o estorno, se a resolução não passar pelo banco ou se o grupo trocar sozinho.
- **Codex:** o desafio do desenho reprovou com 4 P0, todos incorporados. A 1ª revisão do código reprovou
  com 3 P0, 3 P1 e 2 P2. A 2ª e a 3ª reprovaram o tratamento do estorno incerto (reenvio, depois
  verificação por SELECT), e isso levou à decisão terminal no banco. A 4ª considerou o núcleo fechado e
  levou ao total visto (`REC32`), à trava por `event_id` e ao Web Locks entre abas. A 5ª levou ao saldo
  do grupo visto, a finalizar sob a trava e à recusa sem Web Locks. A 6ª levou à revisão monotônica, ao
  formulário bloqueado na espera e à resolução alcançável em NF finalizada. A 7ª levou à revisão congelada
  na abertura do formulário e à decisão comunicada antes de a pendência sair do aparelho. A 8ª levou à
  guarda da revisão no clique e à decisão guardada até a ciência. A 9ª levou à lista de decisões relida
  dentro da trava. A 10ª teve um único bloqueio, o "Entendi" fora da trava, corrigido como o Codex propôs
  (ele validou a correção em memória, 62/62).
- **Residuais P2 aceitos:** item com mais de 1.000 eventos tem a revisão truncada pelo PostgREST e o
  estorno é recusado (REC32), uma falha fechada. NF já finalizada não abre pela lista, só pela URL direta,
  para resolver um estorno incerto.
- **Residual aceito:** um INSERT multilinha direto do dono, concorrente com a RPC, pode dar deadlock. O
  Postgres aborta uma das transações, sem corrupção, e o app não tem esse caminho.

## Prod no dia (psql-ro, 2026-12-20)

529 itens, **nenhum** com `quantidade_conferida ≠ 0`, e `nfe_lotes_escaneados` vazia. Por isso não há
backfill: o PRE exige esse estado sob `LOCK`.

## No ar (2026-12-20)

- **PR:** #4697, mergeado por squash como `c67bde693` às 15:45 UTC.
- **Migration:** aplicada com `bun run db:aplicar`, recibo **#1957** (sha256 `de06bc31…`). Antes, o
  `--ensaio` rodou na prod e fez ROLLBACK; a PÓS saiu com o NOTICE "ok".
- **Segunda testemunha (psql-ro, outra conexão, depois do commit):**
  - os `md5(prosrc)` das 6 funções batem com os fixados no repo;
  - os 9 triggers estão habilitados (`O`);
  - RLS ligada em `nfe_conferencia_eventos` e nas lápides, e a view com `security_invoker=on`;
  - EXECUTE das duas RPCs só para `authenticated` (`PUBLIC` e `anon` sem);
  - as lápides não dão SELECT nem INSERT a `anon`, `authenticated` ou `service_role`;
  - a invariante coluna = soma dos eventos tem 0 itens divergentes, com 0 eventos.
- **Publish:** o vigia publicou. O `lovable-publish.sh --esperar` saiu com 6 porque o carimbo do build
  servido diz `dev`, o que significa "não consegui ler" e não "não publicou". A prova veio pelo
  conteúdo: o chunk servido de `RecebimentoConferencia` e o de `services/recebimento-contagem` contêm
  `p_revisao_vista`, `recebimento_estorno_decidido` e "Entendi", que só existem a partir do squash.
- **Edge:** sem mudança, então sem deploy nem sonda.
- **Sinal de uso (fase N+1):** 0 eventos no dia do apply. Para medir o 1º uso real, por exemplo
  `SELECT count(*), count(*) FILTER (WHERE quantidade < 0) FROM nfe_conferencia_eventos`.

## Pendências (fora do escopo)

- A divergência ainda é UPDATE direto do front (permitido pela guarda). Uma RPC transacional fica para
  depois.
- As recusas definitivas descartadas ficam só no aparelho (localStorage + telemetria). Ainda não há uma
  tela de revisão para elas.
