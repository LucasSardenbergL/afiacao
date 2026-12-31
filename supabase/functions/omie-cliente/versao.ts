// Marcador de versão da edge `omie-cliente`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito desta edge — e é o mais caro das cinco desta leva, por um motivo que não é volume:
// no `sync_all_clients`/`criar_perfil_local` ela CRIA usuário em `auth.users` com e-mail
// `omie_<codigo>@placeholder.local` (`auth.admin.createUser`) e, na sequência, INSERE o
// `profiles` dele — além de `insert`/`update` em `addresses`. (`user_roles` e
// `omie_customer_account_map` ela só LÊ; verificado no código, não deduzido do nome.)
//
// ⚠️ POR QUE ISSO É FRONTEIRA, NÃO NÚMERO: a AUSÊNCIA de `profiles` é o discriminante que separa
// os ~1.633 aliases fiscais `@placeholder.local` (cadastros Omie legítimos do grupo — Colacor SC
// em `servicos` e Oben em `vendas`, CNPJs distintos por vantagem fiscal) do que seria lixo de
// import. Ver CLAUDE.md §Armadilhas e `docs/agent/database.md` §5. Um run de bundle errado que
// crie `profiles` sobre essa população não erra um total: apaga a fronteira que distingue as duas
// coisas — e desfazer não é opção, porque deleção ad-hoc em `auth.users` tem CASCADE de só 14
// tabelas (pedidos/endereços/scores sobram como uuid pendurado).
//
// ⚠️ Gate: esta edge NÃO tem um gate único. Ele é POR AÇÃO dentro do switch —
// `buscar_por_documento` é PÚBLICA (fluxo de pré-cadastro, só rate-limit por IP), as demais
// exigem JWT, e sete delas exigem staff. Nenhum desses caminhos aceita `x-cron-secret`, que é
// como o founder invoca a sonda pelo SQL Editor. Por isso a sonda tem gate PRÓPRIO
// (`authorizeCronOrStaff`) e responde antes do dispatch; ver o comentário no `index.ts`.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("omie-cliente");

/**
 * BUMP #1889/#1901 (paginação). O marcador anterior era `v1.0-sensor-inicial` — a MESMA string que já
 * respondia em produção. Marcador igual dos dois lados responde idêntico tendo o deploy acontecido
 * ou não, e o #1889 é no-op por DESENHO (enquanto o `max-rows` de prod for 1000, bundle novo e
 * velho devolvem os mesmos bytes), então NENHUMA canária de comportamento consegue discriminar
 * este deploy. O bump é PRÉ-REQUISITO da viagem, não consequência dela.
 * → `docs/historico/deploy-no-op-por-desenho.md`
 *
 * `v1.1-paginacao-eof-e-cursor` nomeia os dois fixes que esta fatia carrega até a edge: EOF por
 * página VAZIA (não mais página curta, #1889) e cursor comparado à PRIMEIRA linha da página
 * (#1901). Nenhum bundle anterior a esta fatia pode responder esta string.
 *
 * `v1.6-import-no-servidor` (2026-11-01): ação `continuar_import_clientes` (cron + lease da
 * `clientes_import_rodada`) e `sync_all_clients` direto recusado com 410.
 *
 * `v1.7-perfil-placeholder-com-origem` (2026-11-05, C7 do plano v7): o profile que nasce com o
 * placeholder (import e `criar_perfil_local`) sai com `prospect_source = 'omie_import'` — fora da
 * fila de aprovações e do KPI da home. O profile real reaproveitado por documento não muda.
 *
 * `v1.8-pre-cadastro-sem-cpf` (2026-11-10): `buscar_por_documento`, chamado antes do login, devolve a
 * razão social com o CPF do titular de MEI mascarado (`_shared/razao-fiscal.ts`, migration 20261113090000).
 *
 * `v1.9-busca-staff-sem-cpf` (2026-11-11): `pesquisar_clientes` e `consultar_cliente` devolvem a razão e o
 * fantasia com o CPF de MEI mascarado (busca do staff, M1 da revisão do Fable).
 *
 * `v1.12-vinculo-conferido` (2026-11-16, residual do b339bb5b): o vínculo NOVO do employee só vale com o
 * código conferido NA OMIE pelo servidor (ConsultarCliente com a credencial da conta) e admitido pela
 * `admitir_vinculo_conferido` (migration 20261116180000). `criar_perfil_local` usa o documento e os dados
 * da Omie, não os do body; ação nova `vincular_aprovado` (tela de aprovações). Sem resposta da Omie, nada
 * é gravado.
 *
 * `v1.13-pii-carteira` (2026-11-26, onda D 4b-2): `pesquisar_clientes` e `consultar_cliente` devolvem
 * documento, e-mail, telefone, endereço e IE só do cliente na carteira/cobertura do chamador (ou para a
 * gestão); fora dela, `null` e `contato_visivel: false` (`pii-carteira.ts`). A impressão do pedido abre
 * pela `contato_cliente_operacional` (ledger) quando o documento do pedido casa com o da Omie.
 *
 * `v1.14-pii-carteira-shared` (2026-11-27, onda D 4b-3): sem mudança de comportamento. A regra da carteira
 * (`pii-carteira.ts`, com a leitura de gestão/mapa fresco/`v_perfil_contato`) foi para `_shared/`, para a
 * omie-vendas-sync usar a MESMA na busca do Novo Pedido.
 *
 * `v1.16-nao-existem-registros` (2026-12-14): "o Omie não achou" passa a reconhecer o EOF do
 * `ListarClientes` filtrado (`ERROR: Não existem registros para a página [1]!`, classe `fim_de_pagina`
 * de `_shared/omie-falha.ts`) — `nao-encontrado.ts`. Antes, todo documento fora do Omie da Colacor SC
 * virava 500 no `buscar_por_documento` e o cadastro de cliente novo travava na 1ª etapa; a
 * `pesquisar_clientes` sem resultado também dava 500 em vez de lista vazia.
 */
// v1.18: só anotações de tipo (erros do build-errors.log do Lovable). O JavaScript gerado do index.ts é idêntico ao da anterior.
export const VERSAO = "v1.18-so-tipos";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge CRIA usuário em auth.users (omie_<codigo>@placeholder.local) e INSERE o profiles " +
  "dele, além de escrever addresses — e a ausência de profiles é justamente o discriminante dos " +
  "~1.633 aliases fiscais, então um run errado apaga essa fronteira em vez de errar um número; " +
  "deleção ad-hoc em auth.users não desfaz (CASCADE cobre só 14 tabelas)";
