# Rescan do scanner Lovable Security — lote 8 (2026-12-22)

Continuação do [lote 7](scanner-lovable-rescan-lote7.md). O painel, zerado em 2026-11-18, voltou com **21 achados** (5 críticos, 16 avisos). O painel não foi aberto por esta sessão: a triagem partiu dos títulos nos prints do founder, e a atribuição título → código é nossa. Os fatos de banco foram lidos na PROD via `psql-ro` em 2026-12-22.

## Decisões do founder (2026-12-22)

1. **Compras é só do master**: aprovar, disparar, conciliar, cancelar e alterar. Employee continua vendo.
2. **A lista da Caça é de quem abre a tela da Caça**: master, ou employee com papel comercial `hunter`, `master` ou `super_admin`.
3. **A página `/docs` sai do ar.** O texto ia no JavaScript público e estava defasado.
4. **O destino do pedido programado é só do master.** Employee continua criando e enviando.

## Os 21 achados

| Título no painel | Veredito | O que foi feito |
|---|---|---|
| Anyone can read the staff-only technical documentation (Crítico) | **Real** | `/docs` apagada |
| Any workspace member can submit approved supplier orders (Crítico) | **Real** | Gate de master em `enviar-pedido-portal-sayerlack` |
| Any workspace member can send approved purchase orders (Crítico) | **Real** | Gate de master em `disparar-pedidos-aprovados` + RLS (abaixo) |
| Employees can mark unverified portal orders as successful (Crítico) | **Real** | Gate de master em `conciliar-pedido-portal` |
| Any signed-in employee can see the Caça prospect list (Crítico) | **Real** | `private.cap_caca_ler` nas duas views |
| Admin actions can be run without an admin role (2 caminhos) | **Real** | Gate de master em `promocao-extrair-via-vision` |
| Any workspace member can expire purchase suggestions | **Real** | Gate de master em `disparar-pedidos-aprovados` e `gerar-pedidos-diario` |
| Staff can recalculate another farmer's customer score | **Real**, baixo | Gate de master em `visit-score-recalc-client` e `scoring-recalc-client`, e nos dois `-batch`, que contornavam o gate |
| Any staff member can rewrite order discounts | Falso no "rewrite": o valor vem do Omie. Endurecido | Gate de master em `omie-desconto-backfill` |
| Staff can route scheduled orders to caller-chosen Omie customers | Era desenho; decisão 4 | `pedidos_programados_config`: staff lê, master escreve |
| Any workspace member can publish unreviewed work guides | **Real**, tabela vazia | Policies de INSERT e UPDATE de `standard_processes` |
| Passwords or private data end up in logs (5 caminhos) | **Real** | Nome, texto livre e resposta bruta fora do log de 5 edges |
| Someone with a link can view supplier-price screenshots (30 dias) | **Real** | As edges gravam o path; a tela assina na hora |
| Anyone with the link can keep opening promotion files (1 h) | **Real**, baixo | Assina no clique, 60 s |
| Anyone with the link can keep opening supplier increase files (10 min) | Desenho; endurecido | 60 s |
| Staff can see internal database object names (2) | Resíduo real | `freshness_basis` e `last_error` só no diagnóstico completo; views de cron fora da API |
| Staff can analyze any customer's private process | **Desenho** | Nada: a RLS já dá a mesma leitura a todo staff |
| Any employee can upload files into another company's folder | **Desenho** | Nada: não existe segregação por empresa entre staff (`fin_user_can_access`) |
| Anyone with the link can keep opening product safety sheets (10 min) | **Desenho** | Nada: a FISPQ é pré-gerada com `staleTime` de 5 min |
| Anyone with the link can keep opening task evidence (1 min) | **Desenho** | Nada: 60 s já é o mínimo prático |

## A raiz que o painel não listou

`pedido_compra_sugerido` tinha RLS de **staff** em INSERT, UPDATE e DELETE. `aprovar_pedido_sugerido` e `pedido_compra_item` já eram master-only, mas um employee podia fazer `PATCH status='aprovado_aguardando_disparo'` direto na tabela, e o disparo seguinte virava pedido real. Fechar só as edges deixaria isso aberto. A escrita passou a `private.cap_compras_escrever`, e as três RPCs SECURITY DEFINER de compras com gate de staff (`corrigir_cancelamento_pos_disparo`, `pedido_compra_split`, `sayerlack_aceitar_portal`) passaram a master.

## O gate das edges

`_shared/gate-master.ts` (`recusarHumanoNaoMaster`) entra **depois** da sonda de versão e **antes** de qualquer leitura: cron e service_role seguem, humano só com papel master. Fica fora do `auth.ts` porque ~100 edges o importam, e mudar um byte ali mudaria o fingerprint de todas. As quatro irmãs que o painel não citou (`sayerlack-importar-pedido-portal`, `sayerlack-varrer-pedidos-portal`, `sayerlack-rotacionar-senha`, `sayerlack-captura-precos`) tinham o mesmo gate de staff e entraram junto.

## Prova

- **Banco:** `db/test-seg-lote8.sh`, sobre o snapshot + corpos vivos de produção. Os asserts "ANTES" reproduzem os furos; depois da migration, cada negação tem o controle do papel que deve passar. Reaplicação idempotente, 14 sabotagens (uma camada por vez) e a PRE contra corpo desconhecido, em `LC_ALL=C` **e** `pt_BR.UTF-8`.
- **Edges:** `_shared/gate-master_test.ts` executa os 14 handlers: employee → 403 com a marca do gate e zero chamada fora dele; master, cron e service_role não param no gate.

Lição do harness: o snapshot vem **sem os GRANTs de tabela**. Sem reproduzi-los, todo 42501 é do harness, e a suíte de negação fica verde sem provar nada. Quem pegou foram os asserts "ANTES", que exigem o furo aberto.

## Revisão

**REVISÃO INDEPENDENTE (Codex) PENDENTE:** a cota só reabre em 2026-12-26 18:50. No lugar dela rodou o Caminho B, um revisor adversarial em contexto separado: nenhum P0/P1. Dos P2, entraram os batches de score, o revisor forjável por UPDATE, o comentário nas views da Caça e os controles mais exigentes da prova. Ficaram fora, com o motivo:

**Revisão por Fable no lugar do Codex (2026-12-25, decisão do founder):** revisor adversarial em contexto separado, conferindo em produção. Nenhum P0/P1. P2 e P3 em [scanner-lovable-revisao-fable-lotes-8-a-11.md](scanner-lovable-revisao-fable-lotes-8-a-11.md).

- **(Tratado no [PR seguinte](seg-insumos-compras-so-master.md))** `portal_screenshots` gravável por employee (Storage): ele pode apagar ou sobrescrever a captura que prova o envio. É policy de `storage.objects`, fora desta migration.
- **(Tratado no [PR seguinte](seg-insumos-compras-so-master.md))** Insumos do motor de compras seguem de staff (`sku_estoque_atual`, `sku_parametros`, `fornecedor_promocao`). Hoje nada vira pedido sem o master. **Pré-requisito para ligar `reposicao_auto_aprovacao_ativa`:** fechar essas escritas antes.

## Produção (2026-12-23)

Merge do #4772 em `e7bef9f88`. O Publish já servia esse SHA às 11:14 BRT (veredito `JA_NO_AR` do vigia).

| Camada | Evidência |
|---|---|
| Migration `20261222233000` | Ensaio, depois tentativa #2055. Por fora, via `psql-ro`: md5 de `corrigir_cancelamento_pos_disparo`, `pedido_compra_split`, `sayerlack_aceitar_portal`, `get_carteira_saude` e das 2 views da Caça iguais aos esperados; escrita de `pedido_compra_sugerido` só por `private.cap_compras_escrever`; `anon` sem EXECUTE |
| Migration `20261222233100` | Ensaio, depois tentativa #2064. Por fora, via `psql-ro`: md5 de `get_data_health` igual ao esperado, `anon` sem EXECUTE, `authenticated` com EXECUTE |
| Leva 1 (14 edges) | Digest único de 276 arquivos conferido pelo agente antes de publicar. Sonda #2059: 12/12 **DEPLOY CONFIRMADO**. `generate-tactical-plan` e `omie-desconto-backfill` só aceitam o relé (OPTIONS), lido pelo cron `deploy-sonda-cron`: as 2 em `CONFERE` às 14:37Z |
| Leva 2 | `enviar-pedido-portal-sayerlack` e `sayerlack-rotacionar-senha`: **DEPLOY CONFIRMADO** |
| Levas 3 a 5 | `disparar-pedidos-aprovados`, `sayerlack-importar-pedido-portal` e `sayerlack-varrer-pedidos-portal`: **DEPLOY CONFIRMADO**, uma por leva. O 1º envio da leva 4 parou no digest: o #4776 tinha mergeado e mudado `_shared/sonda-fingerprints.ts` (linha de outra edge). Reenviada com o digest da main nova |
| Fila | `pendencias:deploy` às 15:14Z: as 19 em `CONFERE`. Nenhum commit do bot do Lovable na main entre `e7bef9f88` e `bd21eefb5` |

Não verificado: navegação no app com um usuário real de cada papel.

Dois pontos do gate `pendencias:pacote` nesta leva:

- **A cadeia da Sayerlack sai uma por vez** (`email-crs-ajuste-lote` → enviar → disparar → importar → varrer), com 10 min de assentamento entre elas. A prova da primeira tinha 787 h, contra um teto de 6 h, e pediu re-sonda.
- **`sayerlack-rotacionar-senha` nunca sai na colagem**: chama as RPCs por um helper (`rpc(db, fn)`) e o extrator declara a lista incompleta. As 9 RPCs foram conferidas à mão em produção, com EXECUTE para `service_role`. Uma edge assim na leva segura a colagem das outras: gere o pacote sem ela.
