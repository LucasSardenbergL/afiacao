# Changelog do `VERSAO` — edge `disparar-pedidos-aprovados`

Movido de `supabase/functions/disparar-pedidos-aprovados/versao.ts` em 2026-11-07 (o gate `limpeza-fonte` acusou 5 linhas de
código em 62). Cada bump novo acrescenta aqui, não no arquivo da edge.

```text
Marcador de versão servido pela edge. **Atualize a cada mudança relevante de comportamento** —
é ele que distingue um bundle novo de um velho em produção.

`v1.3-email-implantado-sayerlack` = pedido do founder (2026-09-25): o resumo "Pedidos disparados"
deixou de sair em todo run. Em produção só sai (a) o e-mail "Pedido implantado na Sayerlack — nº
<protocolo>", no run que registra no Omie um pedido que o portal já aceitou, e (b) o resumo, com
assunto de problema, quando o run tem desfecho que exige ação (barrado pelo mínimo não conta).
dry_run segue com o resumo de sempre. Régua em `email-politica.ts`; o resultado de cada pedido
passou a carregar `protocolo_portal` (vai também para o `sync_reprocess_log`).

`v1.2-claim-disparo` = fecho do Cenário B do TOCTOU: a edge REIVINDICA a linha
(`reposicao_claim_disparo`, migration 20260906190615) imediatamente antes de `IncluirPedCompra`,
e a pendência criada aí veta o cancelamento até o desfecho registrado. Junto: o `{error}` da
gravação final deixou de ser ignorado (`disparado_sem_registro` quando o PO existe e o banco não
gravou), a escrita de `falha_envio` ganhou allowlist de status e NÃO limpa a pendência, e o
resumo/`sync_reprocess_log` passaram a contar sucesso por allowlist.

`v1.1-marco-causal` = o guard temporal lê `omie_po_inexistente_antes_de` (marco causal do relógio
do BANCO, lido ANTES do IncluirPedCompra) em vez de `omie_registrado_em`. Ver #1739 / 654f8576.

⚠️ O sensor só prova versões a partir de si mesmo: um bundle que tenha o marco causal mas seja
ANTERIOR ao #1747 não responde `versao` nenhuma. Ausência do campo = bundle pré-sensor.

v1.4 (2026-10-01) — o dia de SP (classe ii do fuso, fase 3): o dDtPrevisao do IncluirPedCompra sem data
do portal (hoje + lead time em dias úteis, `./previsao.ts`), o yymmdd do número do pedido e o
`dataCiclo` padrão saíam do dia UTC do servidor — o pedido aprovado (= disparado) das 21:00 às 23:59 BRT
ia ao Omie com a previsão um dia útil adiante. O ramo do portal não muda. Nenhuma pré-condição de banco.

v1.5 (2026-10-06) — preço exato no PO Sayerlack: o item do IncluirPedCompra sai de `./produto-po.ts`; com a
decomposição provada pelo portal (preco_unitario_sem_ipi_portal + valor_ipi_portal) vai nValUnit sem IPI +
nValorIpi, sem ela o PO de sempre. A leitura dos itens passou a `select("*")` — sem a migration 20261006120000 as
colunas só não vêm. Nenhuma pré-condição de banco para o comportamento de hoje.

v1.7 (2026-10-11) — recusa definitiva do portal não reenvia (#3169): pedido com
status_envio_portal='erro_nao_retentavel' devolve `portal_recusa_definitiva` (contado em
`portal_recusa_definitiva` na resposta), sem write e sem pré-claim. Antes o pré-claim o rebaixava a
pendente e a edge respondia "envio iniciado". Nenhuma pré-condição de banco (a migration
20261011150000 fecha a mesma porta na RPC, de forma independente).
v1.9 (2026-10-14) — pedido Sayerlack COM protocolo (ex.: importado do portal) não é dividido em lotes de 20.
v1.11 (2026-11-07, pontos cegos Onda 2 / D-1) — pedido do app com protocolo do portal ainda em `default_a_vista`
(condição real não resolvida) NÃO vira PO: lança antes do Omie com o texto lido. Pré-condição de banco: migration
20261107140000 (colunas `condicao_portal_lida`) e a edge de envio v1.13 deployadas ANTES desta.
v1.12 (2026-11-08, pontos cegos Onda 5A fatia 1) — pedido CANCELADO no portal (situação 6 gravada) com pendência
de disparo aberta é conciliado SÓ POR CONSULTA (ConsultarPedCompra AFI-<id>, nunca IncluirPedCompra), antes das
validações de criação: PO confirmado ⇒ registra o vínculo e avisa que o PO existe com o pedido cancelado; não achou ⇒
nada muda. Sem pendência, o claim (migration 20261108120000) recusa e nada vai ao Omie.
v1.13 (2026-11-08, revisão 2, 7.3) — o cObs do PO Sayerlack/OBEN ganha "Transportadora (portal Sayerlack): <nome>",
lida da evidência mais recente e legível do protocolo (`sayerlack_portal_evidencia.itens_brutos.data_pedido`, 7.2).
Fail-open com prazo de 3 s: sem evidência ou sem nome, a linha não entra (nunca inventada). Frete não entra.
v1.14 (2026-11-09, revisão 2, 5.2 fatia 1) — o claim (migration 20261111150000) recusa pedido com divergência portal ×
app aberta (`bloqueio: alterado_no_portal`). Com pendência de disparo aberta, a régua é a do cancelado no portal:
conciliação SÓ POR CONSULTA (PO confirmado ⇒ registra e avisa que o PO saiu com o pedido antigo; não achou ⇒ nada
muda). Sem pendência, nada vai ao Omie.
v1.16 (2026-11-16) — a espera entre FILHOS de split Sayerlack/OBEN (PR8/PR10, até 90 s cada) ganha orçamento SOMADO de
100 s por execução (`espera-split.ts`); esgotado, o próximo filho segue sem esperar o portal. Dois filhos (split #4421 →
#4425/#4426) estouravam o IDLE_TIMEOUT de 150 s: o disparo concluía, mas a tela recebia 504. Sem pré-condição de banco.
      DEPLOY CONFIRMADO 2026-11-16 ~11:50Z (pacote d1fbba86d893 @ 60c11a3b2, 18/18 hashes; sensor SEM_EDICAO;
      sonda db/sonda-disparar-v116-20261116.sql, fingerprint 58c79158…).
v1.17 (2026-11-18, calendário de operação etapa 1) — os dias úteis do dDtPrevisao passam a ser os do FORNECEDOR
(`calendario_somar_dias_uteis_fornecedor`: fim de semana, feriado nacional, recesso cadastrado); o dDtPrevisao segue
sendo a promessa dele. A data em que a empresa recebe (`calendario_proximo_dia_recebimento`, 1º dia aberto ≥ promessa)
vai para `data_recebimento_prevista`/`recebimento_ajustado_calendario` no mesmo update do desfecho. RPC com erro/null
⇒ resultado inteiro legado (colunas null). PRÉ-CONDIÇÃO DE BANCO, NESTA ORDEM, ANTES do deploy: migration
20261119100000 → migration 20261119120000 → carga `db/carga-calendario-operacao-2025-2030.sql` (NOTICE
`POST carga calendario OK`) → edge v1.17 → Publish. Edge antes da CARGA não quebra, mas grava "sem ajuste" falso
(`recebimento_ajustado_calendario=false` com data sem recesso) em pedido de dezembro.

`v1.18-resposta-desfechos` (2026-12-19, revisão Fable+Codex de Pedidos de compra): a resposta HTTP passa a
levar `nao_disparados` e `disparados_sem_registro`, que até aqui só iam ao `sync_reprocess_log`. Sem eles o
caller via disparados=0/falhas=0 → toast "nada a disparar" (tom info, que o lote conta como disparado) num PO
REAL criado no Omie sem registro local. Consumidores: `interpretarRespostaDisparo` (front) e
`conciliar-pedido-portal` v1.1 (veredito pelo corpo). Só acrescenta campos — sem pré-condição de banco.

`v1.19-po-manual-no-omie` (2026-12-20, pedido #4955): com o protocolo do portal em mãos, ANTES do
`IncluirPedCompra`, procura no espelho (`purchase_orders_tracking`) PO vivo cujo contrato tem o protocolo como
token exato e que não seja o `AFI-<id>` do próprio pedido. Achou ⇒ desfecho `po_manual_no_omie`, SEM write e sem
PO novo (o "Re-disparar" da fila de atenção criaria a mesma compra duas vezes — o #4955 tinha o PO 1358 lançado à
mão e recebido). Roda em QUALQUER modo e antes das validações de criação. Sem prova (linha não relida, espelho
parado > 2 h, leitura falhou) ⇒ `nao_disparado` sem write (fail-closed, transitório). Resposta/log ganham `po_manual_no_omie`; o e-mail o trata
como problema. Régua: `./po-manual-existente.ts` (puro, com teste). Sem pré-condição de banco.

`v1.21-falha-recomprada` (2026-12-24): reenviar pedido em `falha_envio` cujos SKUs já estão em pedido mais novo ativo
(inclusive pendente de aprovação, decisão do Lucas) é recusado com o desfecho `recomprado_em_outro_pedido`, SEM write, antes
do mínimo de faturamento, do split e do portal. O motor não conta `falha_envio` como a caminho e recompra o SKU na rodada
seguinte; os dois pedidos disparados eram compra em dobro. Vale para o override do mínimo e para o retry automático. A regra é
a RPC `reposicao_falha_recomprada`; sem resposta dela ⇒ `nao_disparado` (fail-closed). ⚠️ PRÉ-CONDIÇÃO DE BANCO: migration
20261224190000 ANTES desta edge, senão todo reenvio de `falha_envio` é recusado. Resposta/log ganham `recomprado_em_outro_pedido`.

`v1.22-recomprada-so-consulta` (2026-12-24): a trava da v1.21 passa a valer também para o pedido com disparo sem desfecho
(`disparo_claim_em` preenchido), que a RPC isentava. Reenviar recupera o PO que o Omie criou sem responder; mas, se a tentativa
não criou nada, comprava em dobro. Agora, recomprado + pendência ⇒ SÓ `ConsultarPedCompra` por `AFI-<id>`: achou, registra o PO
e avisa que os itens também estão no pedido novo; não achou ou erro, `nao_disparado`, nada criado e pendência aberta. Sem
recompra, a recuperação por `IncluirPedCompra` segue igual. Resposta ganha `recompra_com_disparo_pendente`. Banco: migration
20261224233000 (sem ela a RPC responde "livre" e o comportamento é o da v1.21; com ela e a edge v1.21, recusa sem consultar).

`v1.23-recomprada-encerra-sem-po` (2026-12-24): na consulta do recomprado, a negativa do Omie que cita este `AFI-<id>` encerra a
pendência por `reposicao_encerrar_disparo_sem_po` e o desfecho vira `recomprado_em_outro_pedido` (dá para cancelar). O banco recusa
o encerramento se houve atividade nos últimos 15 min (`recompra_aguarda_prazo`). Corpo ganha `so_consulta`, do botão "Conferir no
Omie": exige `pedido_id`, nunca chega ao `IncluirPedCompra` e alcança a recusa definitiva do portal; sem recompra responde
`consulta_sem_recompra`. Banco: migration 20261224235500 (sem ela a RPC não existe e a pendência só continua aberta).

`v1.24-recompra-rechecada` (2026-12-25): a trava da recompra rodava só no início do run, e a recompra podia nascer nos minutos até
o envio (pedidos anteriores, espera do portal). `barrarRecomprado` roda de novo colada no envio ao portal e no claim que antecede o
`IncluirPedCompra`; barrado ali, nada é criado e nenhuma pendência fica aberta. Sobra a janela entre essa pergunta e o efeito:
instantes no Omie, mas dezenas de segundos no portal Sayerlack, cujo envio roda em background depois da pergunta. Resposta ganha `recompra_liberacao_falhou` (o Omie negou, a RPC deu erro), antes
confundido com consulta sem resposta. "Conferir no Omie" sem desfecho não gera mais e-mail de problema. Sem migration.

`v1.25-recompra-status-do-banco` (2026-12-25): as perguntas coladas no portal e no Omie pulavam o pedido lido como aprovado no
início do run; se outro disparo o levasse a `falha_envio` no meio e o motor recomprasse, passava. Agora quem diz o status é o banco:
uma pergunta a mais por pedido aprovado, e sem resposta não envia. Barrado no meio do run, o log mantém o canal real (portal,
simulação), e o PO achado na consulta guarda quem liberou o mínimo. Sem migration.

`v1.26-so-o-reservado-foi-enviado` (2026-12-26, achado do Codex no #4849): o 202 do portal valia como "envio iniciado" mesmo com a
lista de reservados vazia (já em voo, ou recomprado depois da última pergunta). Agora só com o próprio id em `pedido_ids`; sem ele,
a trava da recompra é refeita e o desfecho é `recomprado_em_outro_pedido` ou `nao_disparado`, sem gravar nada. O pré-claim perdido
segue o mesmo caminho. Se outro disparo reservou primeiro, o envio está em curso: `aguardando_portal_sayerlack`, sem e-mail de problema
e sem gravar (gravar renovava o relógio do watchdog). Funciona com a edge do portal nova ou anterior.

`v1.27-disparo-nao-renova-o-relogio` (2026-12-27, revisão do #4870): "Disparar" num pedido com resultado incerto regravava
`atualizado_em` e reiniciava os 15 min que "a fábrica não recebeu" espera. A linha segue registrando o motivo, sem o carimbo.
A resposta ganhou `motivos_nao_disparados`, para a tela dizer por que não saiu, e
`portal_requer_conciliacao`, que antes aparecia como "nada a disparar".

`v1.28-fim-de-semana-so-sayerlack` (2026-12-27, pedido do founder): fora a Sayerlack, nenhum fornecedor atende no fim de semana. Pedido
da OBEN de outro fornecedor não sai de sábado 0h a segunda 6h: `fim_de_semana`, sem gravar nada, em qualquer modo (o dry_run também cria PO real). Não há
reenvio automático; quem dispara na segunda é o founder. Também somado em `nao_disparados`, para a tela anterior avisar.

`v1.29-conferir-sem-recompra` (2026-12-29): o banco passou a segurar a compra do item enquanto o disparo está sem desfecho
(`20261229170000`), então a falha deixou de ser recomprada e "Conferir no Omie" precisava valer sem recompra. `so_consulta` em
`falha_envio` com `disparo_claim_em`: o Omie tem o PO ⇒ registra; nega ⇒ encerra a pendência (`disparo_encerrado_sem_po`); sem
veredito ⇒ nada muda (`disparo_sem_desfecho`). Nunca chama `IncluirPedCompra`.
```

Ainda na v1.29, da 3ª revisão do Codex (2026-12-30), antes do deploy:

- **A conferência apagava o aviso ao fornecedor.** Gravava `resposta_canal` só pelo id. Um re-disparo concorrente que já tivesse registrado
  o PO e avisado o fornecedor perdia essa prova, e a tela mandava avisar de novo. Agora grava só se `disparo_claim_em` ainda é o que ela leu;
  zero linhas com o mesmo PO na releitura conta como registrado.
- **"Re-disparar não duplica" era falso com o portal divergente.** Protocolo + `erro_retentavel` (ex.: depois de "Forçar reenvio") abria outro
  envio à fábrica. Protocolo preenchido prova que ela já tem o pedido: a edge fecha o estado (`sucesso_portal`, condicional ao lido) e segue
  só para o Omie. O drawer não oferece "Forçar reenvio" com protocolo.

Da 4ª revisão, ainda antes do deploy:

- **A guarda não pode depender de `disparo_claim_em`.** A primeira versão exigia protocolo E marca; a conferência limpa a marca no meio de um
  re-disparo, e a porta reabria. Regra: a prova é o fato permanente (o protocolo), nunca a marca temporária que outro fluxo apaga.
- **Releitura que falha não lança:** o tratamento de falha gravaria a linha e renovaria `atualizado_em`, o relógio do watchdog.
- **A reconciliação por duplicata** tinha o mesmo defeito da conferência (apagava o aviso ao fornecedor) e ganhou a mesma condição. Só vale depois do claim deste run (5ª
  revisão): erro anterior com "já cadastrado" no texto gravaria sem condição.
- **Aprovado com disparo interrompido** segurava os itens sem aparecer na fila de atenção. Agora aparece depois de 15 min.

`v1.30-divisao-recusada-nao-envia` (2026-12-31): pedido grande da Sayerlack com disparo anterior sem resposta era dividido, e os lotes
saem com códigos `AFI-<id>` novos: o PO que o Omie talvez já tivesse criado virava compra em dobro. O banco passou a recusar a divisão
(`SA011` pendente, `SA012` com PO ou protocolo), e a edge parou de mandar o pedido inteiro quando a divisão falha:

- `SA011` só consulta o Omie. Negou: encerra a pendência, e o próximo disparo divide. Achou o PO: não envia e pede conferência na fábrica, sem
  marcar `disparado` (sem protocolo não há prova de que ela recebeu).
- `SA013`, o item já está em pedido mais novo: não divide e manda cancelar. A trava da recompra passou a valer também para o aprovado que ficou
  mais de 7 dias parado, porque o motor deixa de contá-lo e compra de novo (Codex, P0 desta revisão).
- Lote que não veio na leitura depois da divisão era esquecido sem aviso. Agora nenhum sai, com o motivo.
- `SA012`, selo divergente, contagem ou outro erro: não sai naquele run, com o motivo na tela e no e-mail.
- `SA009` (portal já tocado) e re-disparo de `falha_envio` seguem inteiros, como antes: os dois têm trava própria.
