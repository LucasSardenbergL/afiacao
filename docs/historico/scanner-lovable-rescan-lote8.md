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

- **`portal_screenshots` gravável por employee** (Storage): ele pode apagar ou sobrescrever a captura que prova o envio. É policy de `storage.objects`, fora desta migration.
- **Insumos do motor de compras seguem de staff** (`sku_estoque_atual`, `sku_parametros`, `fornecedor_promocao`). Hoje nada vira pedido sem o master. **Pré-requisito para ligar `reposicao_auto_aprovacao_ativa`:** fechar essas escritas antes.
