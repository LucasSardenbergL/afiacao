#!/usr/bin/env bash
# corpo-vivo.sh — monta, num PG17 descartável, o schema que PRODUÇÃO executa para os objetos que uma
# prova assevera: snapshot + o ACL MEDIDO em prod + a cadeia DINÂMICA das migrations que o snapshot ainda
# não absorveu e que tocam objeto guardado.
# ================================================================================================
# NÃO é executável: é `source`-ado pela prova DEPOIS de ela definir REPO_ROOT, `P` (psql no banco que vai
# receber o schema) e as listas CV_FUNCOES / CV_TABELAS (os objetos que ELA assevera). Usado por
# db/test-whatsapp-hsm.sh, db/test-whatsapp-funil.sh, db/test-whatsapp-proposta.sh,
# db/test-melhorias-rpcs.sh e db/test-fornecedores-classificacao.sh. O trio de
# data-health tem a lib dele (db/lib/data-health-vivo.sh: MV, ACL e cadeia do trio); o cv_sabotar abaixo é
# o mesmo idioma do dhv_sabotar.
#
# ## Por que ela existe (docs/historico/provas-db-mortas-fora-do-nucleo.md)
#
# As provas do canal WhatsApp re-aplicavam as migrations da SUA fase (07-13) sobre o snapshot. O re-dump
# que as absorveu matou as três no setup (`CREATE POLICY` não é idempotente), e uma delas nasceu morta.
# Pior que morrer: elas davam `GRANT ALL ON ALL TABLES` a anon/authenticated, um ACL que prod não tem — e
# com esse ACL de mentira nenhuma delas podia ver que o funil do canal dá `permission denied` para todo
# staff em prod (medido em 2026-09-30; docs/historico/provas-canal-revividas.md).
#
# ## O que "versão viva" quer dizer aqui — MEDIDO, não presumido
#
# Em 2026-09-30, `md5(pg_get_functiondef())` via psql-ro × o banco montado por esta lib: as funções sob
# teste das provas do canal (get_whatsapp_funil, get_whatsapp_proposta_cotacao) são IGUAIS às do
# snapshot, e nenhuma migration ≥ CV_INICIO toca os objetos guardados — a cadeia sai vazia, e isso é
# legítimo (diferente do dhv, onde a cadeia vazia é sinal de defeito). Tabelas guardadas: policies,
# constraints, triggers e RLS iguais às de prod no mesmo diff de catálogo.
#
# ## A cadeia é DINÂMICA de propósito
#
# Toda migration ≥ CV_INICIO que faz DDL sobre um objeto guardado entra sozinha: a PRÓXIMA reescrita da
# RPC (ou policy nova numa tabela guardada) é exercitada pela prova no próprio PR que a traz — que é o
# ponto de a prova estar no núcleo. A migration que não aplicar sobre o snapshot (pré-requisito fora da
# cadeia, ACL que a pós-condição dela exige e o fixture não tem) REPROVA a prova: sinal real, a versão
# nova ficou sem cobertura. Limite declarado (o mesmo do dhv): a seleção é TEXTUAL, então substituição
# programática (`EXECUTE replace(pg_get_functiondef(...))`) escapa dela.
#
# ## Ao re-dumpar o snapshot
#
# Avance CV_INICIO para a 1ª migration que o novo dump NÃO absorveu. Senão a cadeia re-aplica o que o
# snapshot já tem, e DDL não-idempotente (CREATE POLICY) derruba a prova — que é exatamente como as
# provas do canal morreram. Ela fica VERMELHA no PR do re-dump (está no núcleo), não apodrece calada.
# Limite declarado: o corte é por VERSÃO, e versão ≠ ordem de chegada — a migration de versão antiga
# mergeada DEPOIS do dump (branch escrita antes) fica fora da cadeia para sempre. Medido em 2026-09-30:
# 5 assim (20260830122701, 0830122702, 0830214547, 0904232555, 0904233000), nenhuma com DDL sobre objeto
# guardado; a 0830122702 tira de profiles um trigger que o snapshot ainda tem. No re-dump, meça o
# início contra prod em vez de presumi-lo pela data.
#
# ## Uma migration = uma transação (como o envelope e o SQL Editor aplicam)
#
# A cadeia aplica cada arquivo com --single-transaction. Migration nova escrita para o envelope
# (`bun run db:aplicar`) supõe a transação inteira: a 20261001014100 (#2726) cria a tabela de retrato da
# PRE com `CREATE TEMP TABLE … ON COMMIT DROP` e a lê nos blocos seguintes — em autocommit a tabela morre
# no fim do próprio CREATE, e a cadeia reprovava a migration que a prod aplica sem erro (a main ficou
# vermelha em 2026-10-01). Os arquivos que já trazem BEGIN/COMMIT seguem iguais (o psql só avisa da
# transação aninhada; o aviso fica preso e só aparece se a migration falhar).
#
# ## O predecessor que a cadeia não alcança: cv_antes_da_cadeia
#
# Migration grande com PRE estrito (md5 do predecessor de prod) exige TODOS os seus alvos na versão de
# prod — inclusive os que a prova não guarda. Quando o alvo só chega lá por migrations cujo PRE o snapshot
# reprova (ele perdeu barras de literais de regex), a cadeia não tem como levá-lo: a prova define
# `cv_antes_da_cadeia` e carrega o predecessor de um fixture VERBATIM de prod (cv_predecessora_view, com
# o md5 conferido), entre o ACL e a cadeia.
#
# ## O que o snapshot não carrega e produção tem: o ACL
#
# O dump é `--no-privileges`: sem fixture, toda tabela nasce sem GRANT nenhum (authenticated levaria
# "permission denied" no lugar da RLS) e toda função nasce executável por PUBLIC. O
# db/lib/corpo-vivo-acl.sql reproduz o ACL MEDIDO em prod (tabela, coluna e função) dos objetos que as
# provas leem e escrevem, e o DEFAULT PRIVILEGES de prod, ANTES da cadeia — então a pós-condição de uma
# migration da cadeia mede o que ela faz com o ACL de prod (CREATE OR REPLACE preserva; DROP+CREATE
# volta ao default de PROD, que dá EXECUTE explícito ao anon — não ao default do PG, que só tem PUBLIC).

# Re-dump de 2026-10-08 (461f2725d): MEDIDO contra prod em 2026-10-09 que ele absorveu TODAS as migrations do
# repo — as 21 ≥ 20260930 pela auditoria (🟡 aplicado) e as 4 que ela não rastreia (ALTER/GRANT/cron) pelo
# catálogo: default de route_visits, attacl de sales_orders, colunas de sku_items_sync_controle, schedule do
# omie-sync-estoque-diario. Sem migration fora do dump, o início é a MAIS NOVA do repo (20261008010000), que
# está em prod e só mexe em cron — não toca objeto guardado, então não entra na cadeia e a cadeia sai vazia.
# Não pode ser uma versão-sentinela: `cv_cadeia` exige que o início EXISTA em supabase/migrations (guarda
# contra typo; medido — 20261008010001 abortou as duas provas). Legítimo aqui (ver acima), ao contrário do dhv, cujo início NÃO
# foi avançado: lá a cadeia vazia é defeito e as provas dele seguiram verdes sobre o snapshot novo.
# Antes: 20260905090000 — e com ela a cadeia re-aplicava a 20260929000234 sobre um snapshot que já tinha a
# 20260930220148, e o PRE da 0929 derrubava fornecedores-classificacao e melhorias-rpcs no PR do re-dump.
# Re-dump de 2026-10-15 (#3096): medido pelo audit contra prod — das 54 migrations >= 20261008010000,
# 53 aplicadas; a única ❌ (20261013180000, cron do tint) não toca objeto guardado. A cadeia antiga
# re-aplicava a 20261009194000, cujo PRE estrito barrou o motor já na versão da 20261010210000.
CV_INICIO=20261015120100

# _cv_alternativas <nome…> — "a|b|c" para o regex; vazio se a lista for vazia (o chamador pula o ramo:
# alternação vazia casaria qualquer migration).
_cv_alternativas() { local IFS='|'; printf '%s' "$*"; }

# cv_cadeia <dir de migrations> — imprime, em ordem de versão, as migrations com versão ≥ CV_INICIO que
# fazem DDL sobre função de CV_FUNCOES ou tabela de CV_TABELAS. O texto é lido SEM comentários de linha
# e com as quebras de linha achatadas (DDL multi-linha: `CREATE POLICY x\n  ON public.t`). Fail-CLOSED:
# diretório sem migrations, versão fora do formato, grep que não leu (exit 2), CV_INICIO ausente e as
# duas listas vazias abortam com exit 1. Cadeia vazia é resultado legítimo — o snapshot já é a versão viva.
cv_cadeia() {
  local dir="$1" f base v rc corpo fns tabs sp='[[:space:]]' fim='([^a-z0-9_"]|$)' padrao='' achou_inicio=0
  fns="$(_cv_alternativas "${CV_FUNCOES[@]+"${CV_FUNCOES[@]}"}")"
  tabs="$(_cv_alternativas "${CV_TABELAS[@]+"${CV_TABELAS[@]}"}")"
  [ -n "$fns$tabs" ] || { echo "cv_cadeia: CV_FUNCOES e CV_TABELAS vazias — nada a guardar" >&2; return 1; }
  # Função: CREATE/ALTER/DROP (com ou sem a assinatura — `DROP FUNCTION f;` também) e GRANT/REVOKE
  # ON FUNCTION (o ACL da RPC é o que os asserts de anon medem). Tabela: CREATE/ALTER/DROP TABLE, policy,
  # índice, trigger (inclusive CREATE OR REPLACE) e GRANT/REVOKE em qualquer ponto da lista do ON.
  if [ -n "$fns" ]; then
    padrao="((create${sp}+(or${sp}+replace${sp}+)?|alter${sp}+|drop${sp}+)function${sp}+(if${sp}+exists${sp}+)?|(grant|revoke)[^;]*${sp}on${sp}+function${sp}([^;]*[^a-z0-9_\"])?)(\"?(public|private)\"?\.)?\"?(${fns})\"?${sp}*(\(|;|,)"
  fi
  if [ -n "$tabs" ]; then
    [ -z "$padrao" ] || padrao="$padrao|"
    padrao="$padrao(create${sp}+table${sp}+(if${sp}+not${sp}+exists${sp}+)?|alter${sp}+table${sp}+(if${sp}+exists${sp}+)?(only${sp}+)?|drop${sp}+table${sp}+(if${sp}+exists${sp}+)?|(create|alter|drop)${sp}+policy[^;]*${sp}on${sp}+|create${sp}+(unique${sp}+)?index[^;]*${sp}on${sp}+(only${sp}+)?|(create(${sp}+or${sp}+replace)?|drop)${sp}+(constraint${sp}+)?trigger[^;]*${sp}on${sp}+|(grant|revoke)[^;]*${sp}on${sp}([^;]*[^a-z0-9_\"])?)(\"?public\"?\.)?\"?(${tabs})\"?${fim}"
  fi
  for f in "$dir"/*.sql; do
    [ -f "$f" ] || { echo "cv_cadeia: nenhuma migration em $dir" >&2; return 1; }
    base="${f##*/}"; v="${base%%_*}"
    [[ "$v" =~ ^[0-9]{14}$ ]] || { echo "cv_cadeia: versão fora do formato: $base" >&2; return 1; }
    [ "$v" = "$CV_INICIO" ] && achou_inicio=1
    [ "$v" -lt "$CV_INICIO" ] && continue
    _cv_fora "$base" && continue
    # Corpo capturado ANTES do veredito: `sed | tr | grep -q` sob pipefail troca o "achou" do grep pelo
    # SIGPIPE (141) do tr quando o casamento vem antes do fim (docs/historico/evidencia-positiva-shell.md).
    corpo="$(sed -E 's/--.*$//' "$f" | tr '\n' ' ')" || { echo "cv_cadeia: sed não leu $base" >&2; return 1; }
    if grep -qiE "$padrao" <<<"$corpo"; then
      printf '%s\n' "$f"
    else
      rc=$?
      [ "$rc" -eq 1 ] || { echo "cv_cadeia: grep não leu $base (exit $rc)" >&2; return 1; }
    fi
  done
  [ "$achou_inicio" -eq 1 ] || { echo "cv_cadeia: a migration de início $CV_INICIO sumiu de $dir" >&2; return 1; }
}

# CV_PREDECESSORAS — "<migration da cadeia>:<migration que leva um alvo dela ao predecessor de prod>". Para a
# migration da cadeia cujo PRE (md5 estrito) exige a versão de prod de um objeto que NENHUMA prova guarda — a
# cadeia não o alcança. Vale para TODA prova cuja cadeia contenha a 1ª: é aplicada logo antes dela (a 2ª, que tem
# o próprio PRE, é a fonte da versão, não um fixture). Sai quando um re-dump absorver as duas (avançar CV_INICIO).
#   · 20261010210000 (o motor desconta o comprometido) entra na cadeia de quem guarda sales_orders pelo GRANT de
#     uma coluna; o PRE dela exige o motor d3f55…, que só a 20261009194000 (unidades WP) produz sobre o snapshot.
#   · 20261014120100 (fecho da coluna gross_margin_pct, FU4-F) entra na cadeia de quem guarda farmer_client_scores
#     pelo REVOKE/GRANT de tabela; o PRE dela exige a RPC get_scores_margem, que só a 20261014120000 cria — e esta
#     não faz DDL sobre objeto guardado (só LÊ a tabela), então a seleção textual não a leva sozinha.
#   · 20261018160000 (fecho da ESCRITA default em fcs/ftp) entra pelo REVOKE em farmer_client_scores; o PRE dela
#     exige a B da fcs (sem SELECT de tabela para authenticated), que ficou ABAIXO do CV_INICIO e que o snapshot
#     de 2026-10-15 não absorveu (a B foi aplicada em 2026-10-18) — e a B do ftp, que só entra na cadeia de quem
#     guarda farmer_tactical_plans. Predecessoras NA ORDEM de prod: A e B da fcs (a B exige get_scores_margem) e a
#     B do ftp (a A dela, get_planos_margem, o snapshot de 2026-10-15 já traz). Pares com a mesma chave rodam na
#     ordem desta lista. Re-aplicar a B do ftp numa cadeia que já a tem é no-op (idempotente).
#   · 20261212092015 (legal hold só master) entra na cadeia de quem guarda whatsapp_conversations pelo CREATE TRIGGER
#     da guarda; o PRE dela exige o expurgo LGPD 535c0…, que só a 20261211184357 (retenção do call_log) produz — e
#     esta só faz CREATE OR REPLACE de função e DDL no call_log, sem DDL sobre objeto guardado. A PÓS da
#     20261211184357 exige o job `lgpd-expurgo-conversas-diario`, que o dump não traz (linhas de cron.job não vão no
#     snapshot): a M-36 (20261012205652, idempotente) roda antes e o agenda.
#   · 20261121220000 (dias/gasto NULL, #4088) entra na cadeia de quem guarda farmer_client_scores pelo DROP DEFAULT;
#     o PRE dela exige o apply_score_updates do churn (3507b…), que só a 20261121150000 produz — e esta, como a
#     20261120210001 (priority) antes dela, só faz CREATE OR REPLACE de função, sem DDL sobre objeto guardado.
CV_PREDECESSORAS=(
  "20261010210000_motor_desconta_comprometido.sql:20261009194000_motor_unidades_concentrado_wp.sql"
  "20261014120100_fcs_margem_fecha_coluna.sql:20261014120000_fcs_margem_rpc_projecao.sql"
  "20261018160000_fcs_ftp_fecha_escrita_default.sql:20261014120000_fcs_margem_rpc_projecao.sql"
  "20261018160000_fcs_ftp_fecha_escrita_default.sql:20261014120100_fcs_margem_fecha_coluna.sql"
  "20261018160000_fcs_ftp_fecha_escrita_default.sql:20261015120100_tactical_plans_margem_fecha_coluna.sql"
  "20261121220000_base_vendas_nula_sem_historico.sql:20261120210001_priority_score_nula_sem_historico.sql"
  "20261121220000_base_vendas_nula_sem_historico.sql:20261121150000_churn_risk_nulo_sem_historico.sql"
  "20261212092015_legal_hold_so_master.sql:20261012205652_retencao_lgpd_conversas.sql"
  "20261212092015_legal_hold_so_master.sql:20261211184357_retencao_lgpd_call_log.sql"
)

# CV_FORA — migrations que tocam objeto guardado mas NÃO cabem em nenhuma cadeia montada sobre este snapshot: dependem
# de objetos que o snapshot não tem e que nenhum objeto guardado puxa (nem CV_PREDECESSORAS resolve sem levar junto a
# cadeia inteira de outro domínio). A cadeia as pula e diz isso na saída. Cada entrada leva o motivo e a prova que cobre
# o comportamento dela. Sai quando um re-dump a absorver (avançar CV_INICIO).
#   · 20261111100000 (Radar pacote G) recria radar_atendimento_expira_em (proteção da posse pelo retorno marcado), mas
#     a TRAVA/corpo exigem as tabelas do e-mail semanal (20261106181000/20261107230000), radar_contato_do_lead
#     (20261109140000) e radar_empresas.prospeccao_contato_id (20261031111000) — nada disso está no snapshot de 10-15.
#     Nas provas que guardam a posse, sem retorno_em a proteção é NULL e o vencimento é o mesmo; o comportamento novo é
#     provado em db/test-radar-acompanhamento-g.sh sobre os corpos vivos da PROD.
#   · 20261111134000 (Radar pacote L) recria radar_atendimento_expira_em, registrar_contato_radar e desfazer_contato_radar
#     (posse pelo contato, vencimento cronológico) e a TRAVA exige o pacote G (fora, acima). Prova que cobre:
#     db/test-radar-posse-l.sh (sobre os corpos vivos da PROD de 2026-11-08, com --falsificar).
#   · 20261113090000 (CPF de MEI no nome do cliente) põe trigger em profiles, mas a PRE exige a
#     private.radar_razao_mascarada do formato livre (20261112100000) e as edges novas em deploy_atestacoes; nada disso
#     está no snapshot de 10-15. O trigger só reescreve o name. Prova que cobre:
#     db/test-clientes-mei-cpf-mascarado.sh (com --falsificar, nos dois locales).
#   · 20261113110200 (venda R2 · resumo por e-mail + grupo controle) recria private._venda_sugestoes_json e põe trigger
#     e policy em venda_sugestao, mas a PRE exige também o corpo de prod de venda_painel e venda_marcar_mostrada, e a
#     PÓS exige cron.job e as tabelas novas — fora do snapshot de 10-15 e de toda cadeia guardada. Prova que cobre:
#     db/test-venda-resumo-email.sh (corpos de prod com md5 conferido, --falsificar, nos dois locales).
#   · 20261113213317 (venda R2 · falta completar o sistema) recria venda_gerar_lista, venda_fechar_desfechos e
#     private._venda_sugestoes_json, mas a PRE exige o corpo de prod da 20261113110200 (fora, acima) e de
#     private.venda_resumo_bloco, e a PÓS exige as tabelas novas e o venda_config da Entrega 1. Prova que cobre:
#     db/test-venda-sistema.sh (corpos de prod com md5 conferido, --falsificar, nos dois locales).
#   · 20261126170000 (onda D 4a-2 · snapshot de pedido e contatos do cliente fecham pela API) entra pelo REVOKE de
#     coluna em sales_orders, mas a PÓS exige v_pedido_snapshot_proprio (20261126160000) e v_cliente_contatos (fatia 2,
#     20261124180000, que traz o contrato de carteira inteiro da onda D) — nada disso está no snapshot de 10-15. Prova
#     que cobre: db/test-clientes-pii-fatia4a-corte.sh (ACL de prod medido, 23 sabotagens, nos dois locales).
#   · 20261127214433 (leva 3 /sales PR B · order_feed com origem_omie, fim do período, busca_base gerada e a
#     recuperação da exclusão) entra pela coluna gerada de sales_orders, mas a PRE exige o corpo de PROD da view
#     order_feed (md5 dee24dde…, de 20261102160821). O snapshot de 10-15 traz essa view pelo dump, com as barras do
#     literal de regex perdidas (md5 083e23c3…), e a 20261102160821 está antes de CV_INICIO. Prova que cobre:
#     db/test-order-feed-leva3-b.sh (corpo de prod com md5 conferido, 15 sabotagens, nos dois locales).
#   · 20261205160000 (giro de corante, Fase 2, PR 5 · política WP no motor) entra pelas colunas de rastro em
#     pedido_compra_item e pela recriação do motor/tick/oportunidade, mas as tabelas e funções da política leem o
#     estimador do PR 2 (tint_estoque_deposito e o livro WP, 20261205110000) e o domínio tint da Fase 1 — nada disso
#     está no snapshot de 10-15 nem em cadeia guardada. Desligada (chave global ausente), o motor é idêntico ao de
#     antes. Prova que cobre: db/test-tint-politica-wp-motor.sh (motor de prod da 20261118 + estimador, paridade por
#     EXCEPT ALL, 14 sabotagens, nos dois locales).
#   · 20261205200000 (recibo por conta, PR-B1a · leitura registrada, cancelamento observado, edição e exclusão) entra
#     pelo trigger BEFORE DELETE em sales_orders, mas a PRE exige confirmar_recibo/resolver_recibo do PR-A
#     (20261203230000, com md5 de prod), a posse da edição (pedido_edicao_omie_tentativa) e o ATP — nada disso está no
#     snapshot de 10-15. A flag do recibo segue desligada e não há recibos em prod. Prova que cobre:
#     db/test-recibo-b1a.sh (PR-A real, 38 asserts, 19 sabotagens, nos dois locales).
#   · 20261208230000 (recibo por conta, B8 · conflito do envelope sem 2º PV) entra pelo trigger BEFORE UPDATE em
#     sales_orders, mas a 1ª linha trava abrir_ou_retomar_rascunho (B1c/B5) e a PRE exige o md5 de prod dela, o
#     atp_confirmar_pv e pedido_recibo_despacho — nada disso está no snapshot de 10-15. Prova que cobre:
#     db/test-recibo-b8.sh (B1a→B6 reais, 34 asserts, 15 sabotagens, nos dois locales).
#   · 20261213120000 (Canal WhatsApp PR-6 · motor de disparo por rota, dormente) entra pelo DDL em
#     whatsapp_conversations/whatsapp_template_sends, mas a PRE exige a LINHA do template colacor_proposta_recompra
#     (seed de dados do PR-1) e o md5 dos corpos que ela mesma cria — o snapshot traz schema, não dados. Prova que
#     cobre: db/test-whatsapp-disparo-rota.sh (portão, consentimento, tier e ACL reais, com sabotagens, nos dois locales).
#   · 20261221190000 (reposição · retrato fora do sync no motor) recria gerar_pedidos_sugeridos_ciclo, mas a PRE exige o
#     corpo de prod da 20261205160000 (md5 f2a94b6d…), que está FORA (acima) — a cadeia chega com o da 20261118
#     (48ae5fd1…) e a PRE recusa, como deve. Prova que cobre: db/test-gate-estoque-nao-confirmado.sh (fixture viva =
#     esta migration do CREATE ao fim, 49 asserts, 12 sabotagens) e as irmãs que carregam db/embalagem-motor-rpc.sql.
#   · 20261222120000 (reposição · retrato velho alto e membro inativo no motor) recria a MESMA função e a PRE exige o
#     corpo de prod da 20261221190000 (md5 59c4740f…), que está FORA (acima). Prova que cobre:
#     db/test-gate-estoque-nao-confirmado.sh (fixture viva = esta migration do CREATE ao fim; blocos V* e I*).
#   · 20261223210000 (reposição · estoque sem data, seed alto e relógio adiantado no motor) recria a MESMA função e a PRE
#     exige o corpo de prod da 20261222120000 (md5 ba3f14a7…), que está FORA (acima). Prova que cobre:
#     db/test-gate-estoque-nao-confirmado.sh (fixture viva = esta migration do CREATE ao fim; blocos Z*, T* e N*).
#   · 20261224210000 (reposição · saldo do código antigo no motor) recria a MESMA função e a PRE exige o corpo de prod da
#     20261223210000 (md5 983733de…), que está FORA (acima). Prova que cobre: db/test-motor-residual-codigo-antigo.sh
#     (25 asserts, 16 sabotagens, nos dois locales).
#   · 20261225220000 (reposição · nota emitida sem PC conta como a caminho) recria a MESMA função e a PRE exige o corpo de
#     prod da 20261224210000 (md5 53f94a13…), que está FORA (acima). Prova que cobre: db/test-motor-nota-a-caminho.sh
#     (21 asserts, 15 sabotagens, nos dois locales).
#   · 20261226000000 (reposição · pedido em envio no portal conta como a caminho, e as reservas recusam o recomprado) recria
#     o mesmo motor e a PRE exige o corpo de prod da 20261225220000 (md5 51cd2fe7…), que está FORA (acima). Prova que
#     cobre: db/test-portal-em-envio-recompra.sh (snapshot + reservas de prod por md5, 10 sabotagens, nos dois locales).
#   · 20261226010000 (reposição · nota já recebida não conta como a caminho) recria a MESMA função; a PRE exige o corpo da
#     20261226000000 (md5 d0fb9299…), que está FORA (acima). Prova: db/test-motor-nota-a-caminho.sh, 24 asserts, 17 sabotagens, 2 PÓS.
#   · 20261226040000 (reposição · nada novo do item enquanto o pedido dele está em envio no portal) recria a MESMA função; a
#     PRE exige o corpo da 20261226010000 (md5 dd258be0…), que está FORA (acima). Prova: db/test-bloqueio-em-envio.sh, 70
#     asserts, 13 sabotagens com controle, 1 PRE e 2 PÓS, nos dois locales.
#   · 20261227200000 (reposição · Sayerlack sem sugestão com o portal fechado) recria a MESMA função; a PRE exige o corpo da
#     20261226040000 (md5 0d8550be…), que está FORA (acima). Prova: db/test-sayerlack-portal-fechado.sh, 34 asserts.
#   · 20261228030000 (reposição · o mínimo forçado desconta a fila) recria a MESMA função; a PRE exige o corpo da
#     20261227200000 (md5 de2e4a5b…), que está FORA (acima). Prova: db/test-minimo-forcado-fila.sh, 50 asserts.
#   · 20261231210000 (reposição · a fila do código antigo abate também sem mínimo) recria a MESMA função; a PRE exige o corpo
#     da 20261228030000 (md5 e5a69d08…), que está FORA (acima). Prova: db/test-fila-codigo-antigo-sem-minimo.sh, 19 asserts.
CV_FORA=(
  "20261111100000_radar_acompanhamento_pacote_g.sql"
  "20261111134000_radar_posse_pacote_l.sql"
  "20261113090000_clientes_mei_cpf_mascarado.sql"
  "20261113110200_venda_resumo_email_controle.sql"
  "20261113213317_venda_sistema_completo.sql"
  "20261126170000_clientes_pii_fatia4a_corte.sql"
  "20261127214433_order_feed_origem_fim_busca_exclusao.sql"
  "20261205160000_tint_politica_wp_motor.sql"
  "20261205200000_recibo_b1a_edicao_cancelamento_exclusao.sql"
  "20261208230000_recibo_b8_conflito_sem_segundo_pv.sql"
  "20261213120000_whatsapp_disparo_rota.sql"
  "20261221190000_reposicao_motor_retrato_fora_do_sync.sql"
  "20261222120000_reposicao_motor_retrato_velho_alto_e_inativo.sql"
  "20261223210000_reposicao_motor_estoque_sem_data_seed_e_relogio.sql"
  "20261224210000_reposicao_motor_soma_saldo_codigo_antigo.sql"
  "20261225220000_reposicao_motor_conta_nota_a_caminho.sql"
  "20261226000000_reposicao_portal_em_envio_conta_a_caminho.sql"
  "20261226010000_reposicao_motor_nota_recebida_nao_conta.sql"
  "20261226040000_reposicao_bloqueio_item_em_envio.sql"
  "20261227200000_reposicao_sayerlack_portal_fechado.sql"
  "20261228030000_reposicao_minimo_forcado_desconta_fila.sql"
  "20261231210000_reposicao_fila_codigo_antigo_sem_minimo.sql"
)
_cv_fora() {
  local x
  for x in "${CV_FORA[@]}"; do
    [ "$x" = "$1" ] && { echo "    (fora da cadeia por CV_FORA: $1)" >&2; return 0; }
  done
  return 1
}

# cv_aplicar_cadeia <dir de migrations> — aplica a cadeia no banco de `P`, em ordem, e conta.
cv_aplicar_cadeia() {
  local dir="$1" lista f n=0 err par pred
  lista="$(cv_cadeia "$dir")" || return 1
  if [ -z "$lista" ]; then
    echo "    (nenhuma migration ≥ $CV_INICIO toca os objetos guardados — o snapshot já é a versão viva)"
    return 0
  fi
  err="$(mktemp "${TMPDIR:-/tmp}/cv-cadeia-err.XXXXXX")"
  while IFS= read -r f; do
    for par in "${CV_PREDECESSORAS[@]}"; do
      [ "${par%%:*}" = "$(basename "$f")" ] || continue
      pred="$dir/${par#*:}"
      [ -f "$pred" ] || { echo "cv_aplicar_cadeia: predecessora ausente: ${par#*:}" >&2; rm -f "$err"; return 1; }
      P --single-transaction -v ON_ERROR_STOP=1 -q -f "$pred" > /dev/null 2> "$err" || {
        cat "$err" >&2; rm -f "$err"
        echo "cv_aplicar_cadeia: a predecessora ${par#*:} (de $(basename "$f")) não aplicou" >&2
        return 1
      }
      echo "    · ${par#*:} (predecessora de $(basename "$f"))"
    done
    P --single-transaction -v ON_ERROR_STOP=1 -q -f "$f" > /dev/null 2> "$err" || {
      cat "$err" >&2; rm -f "$err"
      echo "cv_aplicar_cadeia: não aplicou $(basename "$f") — se o snapshot já a absorveu, avance CV_INICIO;" \
           "se a pós-condição dela exige ACL, meça-o em prod e acrescente a db/lib/corpo-vivo-acl.sql;" \
           "se o PRE dela exige o predecessor de um objeto que a cadeia não alcança, carregue-o em cv_antes_da_cadeia" >&2
      return 1
    }
    echo "    · $(basename "$f")"
    n=$((n + 1))
  done <<< "$lista"
  rm -f "$err"
  echo "    ($n migration(s) — a versão viva dos objetos guardados)"
}

# cv_montar — snapshot + o ACL de prod + auth.uid() fiel ao Supabase + o helper de SQLSTATE + a cadeia
# viva, no banco de `P`.
cv_montar() {
  local rr
  rr="$(mktemp "${TMPDIR:-/tmp}/snap-cv.XXXXXX")"
  sed -E 's/^(CREATE SCHEMA public;)/-- \1/' "$REPO_ROOT/supabase/schema-snapshot.sql" \
    | grep -vE '^\\(un)?restrict ' > "$rr"
  P -v ON_ERROR_STOP=1 -q -f "$REPO_ROOT/db/stubs-supabase.sql"
  P -v ON_ERROR_STOP=1 -q -f "$REPO_ROOT/supabase/schema-extensions-prelude.sql"
  P --single-transaction -v ON_ERROR_STOP=1 -q -f "$rr"
  rm -f "$rr"
  P -v ON_ERROR_STOP=1 -q -f "$REPO_ROOT/db/lib/corpo-vivo-acl.sql"
  P -v ON_ERROR_STOP=1 -q <<'SQL'
-- auth.uid()/auth.role() como os do Supabase: leem o JWT da sessão (o stub devolve NULL fixo). A prova
-- fixa `request.jwt.claims` na MESMA sessão em que faz SET ROLE — é assim que o PostgREST chega ao banco.
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $f$
  SELECT coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid
$f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$
  SELECT coalesce(nullif(current_setting('request.jwt.claim.role', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role')
$f$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
-- Pré-requisitos das 20261223230000 e 20261224150000 (entram na cadeia por tocar tabela guardada), todos
-- posteriores ao snapshot; saem no re-dump. As duas funções têm o corpo vivo de 2026-12-24 (quem as cria é a
-- 20261104192942); a 20261127120000 (tabela de desligamentos e desligar_funcionario) entra inteira, abaixo.
CREATE FUNCTION private.carteira_ve_tudo() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $f$
  SELECT (SELECT auth.uid()) IS NOT NULL AND COALESCE(public.has_role((SELECT auth.uid()), 'master'::public.app_role), false)
$f$;
CREATE FUNCTION private.carteira_clientes_visiveis() RETURNS SETOF uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $f$
  SELECT a.customer_user_id FROM public.carteira_assignments a WHERE a.owner_user_id = (SELECT auth.uid()) AND a.eligible IS TRUE
  UNION
  SELECT a.customer_user_id FROM public.carteira_assignments a JOIN public.carteira_coverage c ON c.covered_user_id = a.owner_user_id
   WHERE c.covering_user_id = (SELECT auth.uid()) AND a.eligible IS TRUE AND c.active AND (c.valid_until IS NULL OR c.valid_until > now())
$f$;
GRANT EXECUTE ON FUNCTION private.carteira_ve_tudo(), private.carteira_clientes_visiveis() TO authenticated;
-- prova.sqlstate(sql): executa como QUEM CHAMA (invoker) e devolve 'OK' ou a SQLSTATE, com a CAMADA que
-- negou quando é 42501 — GRANT de função, de tabela/coluna ou de schema, ou a policy: todas dão 42501,
-- e sabotar UMA camada tem de mudar o veredito (o anon, barrado no EXECUTE da RPC, ainda bateria no
-- SELECT da tabela — sem nomear o objeto, abrir o EXECUTE ficaria verde). O servidor sobe com
-- --locale=C, então SQLERRM é inglês em qualquer LC_ALL do cliente. Não é `WHEN OTHERS THEN 'OK'`: o
-- código volta e o assert o compara EXATO.
CREATE SCHEMA prova;
GRANT USAGE ON SCHEMA prova TO anon, authenticated, service_role;
CREATE FUNCTION prova.sqlstate(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN
  -- ...e o OBJETO que negou: um /acl-tabela vindo da subconsulta de uma policy em OUTRA tabela não pode
  -- passar pelo assert que espera a negação desta.
  RETURN SQLSTATE || CASE
    WHEN SQLSTATE <> '42501' THEN ''
    WHEN SQLERRM LIKE 'permission denied for function %' THEN
      '/acl-funcao:' || coalesce(substring(SQLERRM from 'for function "?([A-Za-z0-9_.]+)'), '?')
    WHEN SQLERRM LIKE 'permission denied for table %' THEN
      '/acl-tabela:' || coalesce(substring(SQLERRM from 'for table "?([A-Za-z0-9_.]+)'), '?')
    WHEN SQLERRM LIKE 'permission denied for schema %' THEN
      '/acl-schema:' || coalesce(substring(SQLERRM from 'for schema "?([A-Za-z0-9_.]+)'), '?')
    WHEN SQLERRM LIKE '%row-level security%' THEN
      '/rls:' || coalesce(substring(SQLERRM from 'for table "?([A-Za-z0-9_.]+)'), '?')
    ELSE '/?' END;
END $f$;
SQL
  P --single-transaction -v ON_ERROR_STOP=1 -q -f "$REPO_ROOT/supabase/migrations/20261127120000_desligamento_funcionario.sql"
  # pg_cron não roda no PG local, e o stubs-supabase.sql só cria as TABELAS de cron. Migration da cadeia
  # que agenda job (a 20261012205652, retenção LGPD, faz DDL em whatsapp_conversations e agenda o expurgo)
  # precisa das funções — mesma assinatura do pg_cron, gravando em cron.job, para a pós-condição dela medir.
  P -v ON_ERROR_STOP=1 -q <<'SQL'
CREATE OR REPLACE FUNCTION cron.schedule(job_name text, schedule text, command text)
RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  SELECT j.jobid INTO v_id FROM cron.job j WHERE j.jobname = job_name;
  IF v_id IS NULL THEN
    SELECT coalesce(max(j.jobid), 0) + 1 INTO v_id FROM cron.job j;
    -- pg_cron grava o dono (a role que chamou) e o banco; a pós-condição de migration de cron mede
    -- `username = 'postgres'` (ex.: 20261031200000, P8) — sem isto o stub devolvia NULL e reprovava.
    INSERT INTO cron.job (jobid, jobname, schedule, command, active, username, database)
    VALUES (v_id, job_name, schedule, command, true, current_user, current_database());
  ELSE
    -- $2/$3: `cron.schedule.schedule` não resolve (42P01) — reagendar job existente morria aqui.
    UPDATE cron.job j SET schedule = $2, command = $3, active = true
     WHERE j.jobid = v_id;
  END IF;
  RETURN v_id;
END $f$;
CREATE OR REPLACE FUNCTION cron.unschedule(job_name text)
RETURNS boolean LANGUAGE plpgsql AS $f$
BEGIN
  DELETE FROM cron.job j WHERE j.jobname = job_name;
  RETURN FOUND;
END $f$;
CREATE OR REPLACE FUNCTION cron.alter_job(job_id bigint, schedule text DEFAULT NULL, command text DEFAULT NULL,
  database text DEFAULT NULL, username text DEFAULT NULL, active boolean DEFAULT NULL)
RETURNS void LANGUAGE sql AS $f$
  UPDATE cron.job j SET schedule = coalesce(alter_job.schedule, j.schedule),
                        command  = coalesce(alter_job.command, j.command),
                        active   = coalesce(alter_job.active, j.active)
   WHERE j.jobid = job_id;
$f$;
SQL
  if declare -F cv_antes_da_cadeia > /dev/null; then
    echo "  → predecessores que a cadeia não alcança (cv_antes_da_cadeia):"
    cv_antes_da_cadeia || { echo "cv_montar: cv_antes_da_cadeia falhou" >&2; return 1; }
  fi
  echo "  → cadeia viva (≥ $CV_INICIO que toca objeto guardado):"
  cv_aplicar_cadeia "$REPO_ROOT/supabase/migrations"
}

# cv_predecessora_view <fixture relativo ao repo> <schema.view> <md5> — carrega, de um fixture VERBATIM de
# prod (db/fixtures/*-predecessoras-prod-*.sql), o `CREATE OR REPLACE VIEW <schema.view> …` até a 1ª linha
# terminada em ';', e confere md5(pg_get_viewdef(oid, true)) = <md5> (o anotado no fixture, medido em prod).
# Fail-CLOSED: bloco não achado, não aplicado ou md5 diferente → exit ≠ 0. Por arquivo temporário, não -c:
# o texto de prod tem barras invertidas (regex) que não podem passar por interpolação nenhuma.
cv_predecessora_view() {
  local fix="$REPO_ROOT/$1" obj="$2" md5="$3" sql tmp obtido
  [ -f "$fix" ] || { echo "cv_predecessora_view: fixture ausente: $1" >&2; return 1; }
  sql="$(awk -v cab="CREATE OR REPLACE VIEW $obj " 'index($0, cab) == 1 { p = 1 } p { print } p && /;[[:space:]]*$/ { exit }' "$fix")"
  case "$sql" in
    "CREATE OR REPLACE VIEW $obj "*';') ;;
    *) echo "cv_predecessora_view: $obj não extraído de $1" >&2; return 1 ;;
  esac
  tmp="$(mktemp "${TMPDIR:-/tmp}/cv-pred.XXXXXX")"
  printf '%s\n' "$sql" > "$tmp"
  if ! P -v ON_ERROR_STOP=1 -q -f "$tmp" > /dev/null; then rm -f "$tmp"; echo "cv_predecessora_view: $obj não aplicou" >&2; return 1; fi
  rm -f "$tmp"
  obtido="$(P -tA -v ON_ERROR_STOP=1 -c "SELECT md5(pg_get_viewdef('$obj'::regclass, true))")" || return 1
  [ "$obtido" = "$md5" ] || { echo "cv_predecessora_view: md5 de $obj = $obtido, o fixture diz $md5" >&2; return 1; }
  echo "    · $obj = prod ($(printf '%s' "$md5" | cut -c1-8)…, de $1)"
}

# cv_sabotar <regprocedure> <âncora> <troca> — troca a âncora por <troca> no corpo VIVO da função e o
# recria. A âncora tem de ocorrer EXATAMENTE uma vez e o md5 do corpo tem de mudar: sabotagem que não
# pegou é erro (exit ≠ 0), nunca "a suíte ficou verde, então o assert não tem dente".
cv_sabotar() {
  P -v ON_ERROR_STOP=1 -q -v fn="$1" -v ancora="$2" -v troca="$3" > /dev/null <<'SQL'
SELECT set_config('cv.fn', :'fn', false), set_config('cv.ancora', :'ancora', false),
       set_config('cv.troca', :'troca', false);
DO $sab$
DECLARE
  v_fn  regprocedure := current_setting('cv.fn')::regprocedure;
  v_anc text := current_setting('cv.ancora');
  v_def text := pg_get_functiondef(current_setting('cv.fn')::regprocedure);
  v_n   int;
BEGIN
  v_n := (length(v_def) - length(replace(v_def, v_anc, ''))) / length(v_anc);
  IF v_n IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'SABOTAGEM SEM ANCORA UNICA: % ocorrencia(s) em %', v_n, v_fn;
  END IF;
  EXECUTE replace(v_def, v_anc, current_setting('cv.troca'));
  IF md5(pg_get_functiondef(v_fn)) = md5(v_def) THEN
    RAISE EXCEPTION 'SABOTAGEM NAO MUDOU O CORPO de %', v_fn;
  END IF;
END $sab$;
SQL
}

# cv_migracao_nova_sql <sql> — escreve uma migration NOVA (versão 29991231235959) com <sql> e reaplica a
# cadeia a partir de um diretório que a contém. É a falsificação da cadeia DINÂMICA: a regressão que chega
# pela PRÓXIMA migration (policy aberta numa tabela guardada, RPC reescrita). Se a seleção não pegar a
# migration nova, a sabotagem não chega ao banco, a suíte fica verde e o recibo acusa o dente que falta.
cv_migracao_nova_sql() {
  local dir nova lista
  dir="$(mktemp -d "${TMPDIR:-/tmp}/cv-migracoes.XXXXXX")"
  ln -s "$REPO_ROOT"/supabase/migrations/*.sql "$dir"/
  nova="$dir/29991231235959_sabotagem_regride_corpo_vivo.sql"
  printf '%s\n' "$1" > "$nova"
  if ! lista="$(cv_cadeia "$dir")"; then rm -rf "$dir"; return 1; fi
  case "$lista" in
    *"$nova"*) ;;
    *) echo "cv_migracao_nova_sql: a seleção dinâmica NÃO pegou a migration nova" >&2; rm -rf "$dir"; return 1 ;;
  esac
  # A rodada é clone da base, que JÁ tem a cadeia: aplica só a nova. Re-aplicar a cadeia inteira
  # derrubaria a sabotagem no 1º DDL não-idempotente dela (CREATE POLICY), não no assert.
  if ! P --single-transaction -v ON_ERROR_STOP=1 -q -f "$nova" > /dev/null; then
    echo "cv_migracao_nova_sql: a migration nova não aplicou" >&2; rm -rf "$dir"; return 1
  fi
  rm -rf "$dir"
}

# cv_migracao_nova <regprocedure> <âncora> <troca> [sql depois] — a mesma, com o corpo VIVO da função
# sabotado (âncora única, como no cv_sabotar). <troca> pode trazer mais de um comando (ex.: DROP + CREATE);
# [sql depois] vem após o corpo (ex.: o REVOKE … FROM PUBLIC que esquece o anon).
cv_migracao_nova() {
  local corpo extra=''
  [ -z "${4:-}" ] || extra=$'\n'"$4"
  if ! corpo="$(P -X -v ON_ERROR_STOP=1 -q -tA -v fn="$1" -v ancora="$2" -v troca="$3" <<'SQL'
SELECT CASE WHEN (length(d) - length(replace(d, :'ancora', ''))) / length(:'ancora') = 1
            THEN replace(d, :'ancora', :'troca') ELSE 'SABOTAGEM SEM ANCORA UNICA' END
  FROM (SELECT pg_get_functiondef(:'fn'::regprocedure) AS d) s;
SQL
)"; then
    return 1
  fi
  case "$corpo" in
    ''|'SABOTAGEM SEM ANCORA UNICA') echo "cv_migracao_nova: âncora não é única em $1" >&2; return 1 ;;
  esac
  cv_migracao_nova_sql "$corpo;$extra"
}
