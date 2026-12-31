/**
 * authz-funcoes-fechadas.ts — allowlist CURADA do EXECUTE das funções sensíveis classificadas.
 * ============================================================================================
 *
 * Fonte de verdade única do gate estático (scripts/lib/authz-funcoes.ts → Parte E do
 * `authz:check`) e do audit de prod (db/audit-grants-funcoes-fechadas.ts). Irmã exata da
 * `AUTHZ_TABELAS_FECHADAS`, um nível abaixo: lá o objeto protegido é a TABELA, aqui é a FUNÇÃO.
 *
 * O VETOR, e ele não é teórico (§7.4 item 1 / §8.5 item 4 de
 * docs/historico/sentinela-authz-controle-nao-mencao.md): `CREATE OR REPLACE FUNCTION` PRESERVA o
 * ACL; o par `DROP FUNCTION` + `CREATE FUNCTION` **não** — a função renasce herdando o default
 * privilege do projeto. Antes desta entrega, o `authz:check` verificava o GATE no corpo (Partes
 * A/D) e os GRANTS de TABELA (Parte C), e **nada** verificava grant de FUNÇÃO.
 *
 * ⚠️ O DEFAULT PRIVILEGE FOI MEDIDO, não presumido (psql-ro, 2026-08-15, `pg_default_acl`):
 *     schema `public`, objtype `f` → {postgres=X, anon=X, authenticated=X, service_role=X, …}
 * Isto é, uma função nova em `public` nasce **executável por `anon` E `authenticated`** — o vetor
 * concede à role ANÔNIMA, não só à autenticada. E o schema `private` **não tem** default privilege
 * de função: lá a função nasce com `proacl` NULL, que é EXECUTE implícito a PUBLIC.
 *
 * ⚠️ O "pior ainda" que esta nota trazia na 1ª versão estava ERRADO no EFEITO, e a correção
 * importa para não se desenhar defesa contra o risco errado: `proacl` NULL e o default de
 * `public` deixam AMBOS o `anon` com EXECUTE. A diferença é de FORMA, e favorece `private` —
 * com `proacl` NULL um `REVOKE ... FROM PUBLIC` basta, enquanto em `public` é preciso revogar
 * de `anon`/`authenticated` POR NOME (a armadilha do CLAUDE.md).
 *
 * As 3 funções de `private` que estavam nesse estado (2 delas SECDEF) foram FECHADAS em
 * 20260818120000_authz_private_execute_fecho.sql e estão declaradas no fim desta allowlist. A
 * CAUSA-RAIZ segue de pé de propósito: um `ALTER DEFAULT PRIVILEGES IN SCHEMA private REVOKE
 * EXECUTE ON FUNCTIONS FROM PUBLIC` fecharia a classe para funções FUTURAS, mas só vale para
 * objetos criados pelo ROLE que o executa — cobertura parcial com aparência de total — e mudaria
 * a premissa medida deste cabeçalho (a Parte E emite [FUNCAO_DEFAULT_PRIVILEGE_ALTERADO] de
 * propósito). É entrega própria, com prova própria; o raciocínio completo está no cabeçalho
 * daquela migration.
 *
 * MEDIÇÃO QUE JUSTIFICA CADA ENTRADA (psql-ro, 2026-08-15, `has_function_privilege` +
 * `proacl` cru, nas então 40 funções de `AUTHZ_MANIFEST` ∪ `ACKNOWLEDGED_SENSITIVE`):
 *   · 40 de 40 presentes no banco, **0** com `proacl` NULL;
 *   · **`anon` não alcança NENHUMA** — reconfirma a medição de 2026-08-14 e é o que autoriza
 *     `permitido.anon = false` em todas (declarar sem medir fabricaria contrato falso, o erro que
 *     o cabeçalho de scripts/authz-manifest.ts adverte);
 *   · as 19 do `AUTHZ_MANIFEST` têm `authenticated=X` — é a definição delas: fecham por GATE NO
 *     CORPO, e o browser precisa alcançá-las;
 *   · 20 das 21 de `ACKNOWLEDGED_SENSITIVE` **não** têm — fecham por PRIVILÉGIO. A 21ª,
 *     `get_carteira_margem_faixa`, tem `authenticated=X` de propósito (fecha por gate de ESCOPO e
 *     PROJEÇÃO, não por privilégio) e era, na medição de 2026-08-15, a única exceção; ela está
 *     anotada abaixo.
 *
 * REMEDIÇÃO 2026-08-18 (após entrarem as 3 de `private`): o conjunto tem **43** funções (19
 * manifest + 24 ACK), 43 de 43 presentes. Enquanto o fecho não for colado no SQL Editor, a
 * medição de prod acusa **3** com `proacl` NULL e **3** alcançáveis por `anon` — são exatamente
 * as 3 novas, e `bun run authz:funcoes:prod` as reporta como `[FUNCAO_NAO_APLICADA]`. Depois do
 * apply o esperado volta a ser `proacl` NULL = 0, `anon` = 0 e `authenticated` = 20 (as 19 do
 * manifest + `get_carteira_margem_faixa`); hoje são 23 porque `proacl` NULL concede a PUBLIC.
 * Este parágrafo é o que impede o bloco acima de virar afirmação falsa — releia-o junto.
 *
 * REMEDIÇÃO 2026-09-06 (fecho do vetor banco→repo deixado aberto pela captura do #2251): entraram
 * **4** funções — `get_tint_price`, `get_tint_prices`, `farmer_recomendacoes_substituir` e
 * `farmer_bundle_recomendacoes_substituir`. O conjunto vai a **50** chaves (20 manifest + 26 ACK +
 * 4 ACL_ONLY_INTERNAL), `permitido.anon` segue **0** e `permitido.authenticated` sobe de 21 para
 * **25** (as 20 do manifest + `get_carteira_margem_faixa` + as 4 novas). ACL vivo das 4 MEDIDO por
 * psql-ro em 2026-09-06, idêntico entre elas e à 5ª da captura (`get_preco_cockpit`, que já estava
 * aqui): `postgres=X ; authenticated=X ; service_role=X ; sandbox_exec_*=X` — sem `anon`, sem
 * PUBLIC. As 4 são justamente as que o vetor documentado alcança: o #2251 trouxe o CORPO vivo
 * delas para o repo, mas o ACL continuava sem vigia, e um `DROP FUNCTION`+`CREATE` as devolveria
 * ao `anon` pelo default privilege de `public`.
 *
 * ⚠️ LIMITE do que a Parte E promete, MEDIDO em contraprova nesta mesma entrega (controle verde na
 * mesma invocação: `GRANT … TO anon` acusa FUNCAO_REABERTURA): um `GRANT EXECUTE … TO PUBLIC`
 * pós-âncora **não produz achado nenhum** — o motor casa nomes de role e `public` não está entre
 * as proibidas, embora privilégio a PUBLIC alcance `anon` na semântica do Postgres. O fecho aqui
 * cobre o vetor DROP+CREATE, que é a forma documentada neste repo; não cobre essa. Registrado para
 * entrega própria — quem for corrigir mexe em scripts/lib/authz-funcoes.ts, não nesta lista.
 *
 * `fechadaPor` é a ÂNCORA: a última migration do repo que estabelece o ACL declarado aqui. A
 * vigilância é dela **para a frente, INCLUSIVE** — diferente da Parte C de tabela, que olha só o
 * estritamente-posterior. A razão é medida: das 5 recriações de função do contrato no repo, **as
 * 5** fazem `DROP`+`CREATE`+`REVOKE` na PRÓPRIA migration-âncora. Excluí-la deixaria de fora
 * justamente a forma que o vetor tem neste repo.
 *
 * Como adicionar uma função: (1) MEÇA o EXECUTE em prod (`has_function_privilege` para `anon` e
 * `authenticated` + o `proacl` cru — `bun run authz:funcoes:prod` faz isso); (2) declare
 * `permitido` a partir do MEDIDO, não do desejado; (3) aponte `fechadaPor` para a migration que
 * estabelece esse ACL, ou `null` enquanto o fecho não estiver no repo (o gate avisa: FECHO_PENDENTE);
 * (4) CLASSIFIQUE-a num dos três catálogos de scripts/authz-manifest.ts — `AUTHZ_MANIFEST`,
 * `ACKNOWLEDGED_SENSITIVE` ou `ACL_ONLY_INTERNAL`. Este passo não é opcional nem cosmético: o teste
 * "não inventa função" reprova chave sem catálogo, e a escolha é DETERMINADA pela medição, não pelo
 * gosto — SECDEF não cabe em `ACL_ONLY_INTERNAL` (o discriminante dele exige INVOKER), INVOKER não
 * deve ir para `ACKNOWLEDGED_SENSITIVE` (lá é inerte hoje e suprime amanhã), e o `AUTHZ_MANIFEST`
 * exige um `requiredGate` de BLOQUEIO — que função fechando só por PROJEÇÃO não tem, e declarar um
 * fabricaria contrato falso.
 */

/** Roles vigiadas — as duas que o PostgREST expõe ao browser. */
export type RoleVigiada = 'anon' | 'authenticated';

export interface FuncaoFechada {
  /** Migration que estabelece o ACL declarado (âncora, nome do arquivo em supabase/migrations/).
   *  null = o fecho NÃO está no repo (aplicado à mão em prod, ou herdado do snapshot). */
  fechadaPor: string | null;
  /** A role pode ter EXECUTE? `false` = proibido (allowlist, fail-closed). Só há um privilégio
   *  de função, então é booleano — não a lista de privilégios que `TabelaFechada` precisa. */
  permitido: Record<RoleVigiada, boolean>;
  motivo: string;
}

/** fecha por GATE no corpo ⇒ o browser autenticado PRECISA alcançar; `anon`, nunca. */
const PORTA_GATE = { anon: false, authenticated: true } as const;
/** fecha por PRIVILÉGIO ⇒ nenhuma das duas roles do browser alcança; só service_role/cron/trigger. */
const PORTA_FECHADA = { anon: false, authenticated: false } as const;

export const AUTHZ_FUNCOES_FECHADAS: Record<string, FuncaoFechada> = {
  // ═══════════ AUTHZ_MANIFEST — fecham por GATE, `authenticated` alcança de propósito ═══════════
  // Para estas, o que a Parte E protege é o `anon`: um DROP+CREATE sem REVOKE devolve a RPC
  // gateada ao anônimo, e aí o gate no corpo é a ÚNICA tranca (auth.uid() NULL ⇒ has_role false
  // ⇒ hoje bloqueia, mas passa a depender de o gate ser fail-closed no uid NULL — e o próprio
  // manifesto documenta que `pedido_compra_split` NÃO é, por compatibilidade com cron).
  // 2026-09-06 — a RPC de aprovação. `authenticated` alcança DE PROPÓSITO (é o botão "Aprovar"
  // do comprador logado); o que a Parte E protege aqui é o `anon`, que a 20260906165706 (outra
  // sessão) já revogou e esta migration reafirma. Os DOIS overloads existem sob a mesma chave:
  // o de 3 args é SECURITY DEFINER com gate `cap_compras_ler`, o de 2 args é INVOKER com o
  // MESMO gate e delega ao de 3. A regra da casa colapsa por `schema.name` e é fail-closed —
  // aqui as duas assinaturas têm a mesma postura, então o colapso não esconde nada.
  'public.aprovar_pedido_sugerido': {
    fechadaPor: '20260906170000_reposicao_selo_aprovacao_m1_expandir.sql',
    permitido: PORTA_GATE,
    motivo: 'aprova pedido de compra e sela os itens; gate private.cap_compras_ler nos dois overloads',
  },
  'public.aprovar_pedido_conferido': {
    fechadaPor: '20261227234500_reposicao_retry_minimo_e_trava_promocao.sql',
    permitido: PORTA_GATE,
    motivo: 'confere os itens vistos na tela e aprova o pedido de compra; gate private.cap_compras_ler',
  },
  'public.aprovar_pedido_com_condicao': {
    fechadaPor: '20261231160000_reposicao_aprovar_pedido_com_condicao.sql',
    permitido: PORTA_GATE,
    motivo: 'confere a condição de pagamento com o pedido travado e delega a aprovar_pedido_conferido; gate private.cap_compras_ler',
  },
  'public.aprovar_pedido_do_lote': {
    fechadaPor: '20261231160000_reposicao_aprovar_pedido_com_condicao.sql',
    permitido: PORTA_GATE,
    motivo: 'recusa guardrail com o pedido travado e delega a aprovar_pedido_com_condicao; gate private.cap_compras_ler',
  },
  // 2026-09-06 — as 2 primitivas do SELO DE APROVAÇÃO do pedido Sayerlack (M1, #2187).
  // `authenticated` alcança DE PROPÓSITO: quem aprova é o comprador logado, e o gate no corpo é
  // `private.cap_compras_ler`. O que esta Parte E protege aqui é o `anon` — a migration nasce
  // com `REVOKE ALL … FROM PUBLIC` seguido de GRANT nomeado a authenticated/service_role.
  // ⚠️ Dívida declarada (P0-2 do challenge Codex, mesma nota do AUTHZ_MANIFEST): o grant a
  // `authenticated` em reposicao_selar_pedido permite selar direto e depois flipar o status,
  // contornando a autorização por ESTADO da M2. Quando for revogado, estas duas saem de
  // PORTA_GATE e passam a PORTA_FECHADA (e a entrada correspondente migra para ACKNOWLEDGED).
  //
  // ⚠️ ATÉ O APPLY MANUAL DA 20260906170000, `bun run authz:funcoes:prod` reporta as duas como
  // [FUNCAO_AUSENTE_EM_PROD] e o carimbo carrega o achado como ⚠️ (não ❌). Isso é CORRETO e não
  // é drift: elas não existem no banco porque a migration não foi colada — merge ≠ produção
  // (database.md §2). Não silencie o achado tirando a entrada: sem ela o `authz:check` estático
  // reprova a migration por SECDEF sensível não classificada, que é o gate que ela existe para
  // satisfazer. O achado some sozinho no primeiro carimbo depois do apply.
  'public.reposicao_selar_pedido': {
    fechadaPor: '20260906170000_reposicao_selo_aprovacao_m1_expandir.sql',
    permitido: PORTA_GATE,
    motivo: 'sela a aprovação do pedido (snapshot do de-para no item); gate private.cap_compras_ler',
  },
  'public.reposicao_conferir_envio': {
    fechadaPor: '20260906170000_reposicao_selo_aprovacao_m1_expandir.sql',
    permitido: PORTA_GATE,
    motivo: 'confere selo e de-para vivo antes do Browserless; gate private.cap_compras_ler',
  },
  'public.fin_estimar_estoque_omie': {
    fechadaPor: '20260528150000_fin_estoque_omie_feed.sql',
    permitido: PORTA_GATE,
    motivo: 'capital imobilizado a custo — cockpit financeiro; gate private.cap_custo_ler',
  },
  'public.medir_abaixo_piso_tier': {
    fechadaPor: '20260704120000_preco_por_tier.sql',
    permitido: PORTA_GATE,
    motivo: 'folga de margem vs piso de markup; gate private.cap_custo_ler',
  },
  // 2026-10-16 — Raio-X (PR 1 da fase B). ACL DECLARADO pela própria migration-âncora
  // (REVOKE PUBLIC, anon + GRANT authenticated), provado na prova PG17 por has_function_privilege;
  // medir em prod com `bun run authz:funcoes:prod` depois do apply.
  'public.raio_x_decidir': {
    fechadaPor: '20261016120000_raio_x_estoque_parado.sql',
    permitido: PORTA_GATE,
    motivo: 'decisão do Raio-X (foto de custo + tirar do motor); gate private.cap_custo_ler',
  },
  'public.raio_x_congelar_coorte': {
    fechadaPor: '20261031130000_raio_x_correcoes_pos_revisao.sql',
    permitido: PORTA_GATE,
    motivo: 'congela a coorte do Top 61 do Raio-X (foto de custo por SKU); gate private.cap_custo_ler',
  },
  'public.raio_x_planejar': {
    fechadaPor: '20261031180000_raio_x_plano_execucao.sql',
    permitido: PORTA_GATE,
    motivo: 'plano de execução da decisão do Raio-X (piso, canal, responsável, prazo); gate private.cap_custo_ler',
  },
  'public.raio_x_inequivoco': {
    fechadaPor: '20261101190000_raio_x_inequivoco_definer.sql',
    permitido: PORTA_GATE,
    motivo: 'veredito "liquidar só o inequívoco" do Raio-X (DEFINER desde 20261101190000); gate private.cap_custo_ler',
  },
  // 2026-11-01 — "segurar compra" escreve no motor (migration 20261101090000): gate cap_compras_ler (leituras) /
  // cap_compras_escrever (writer) INLINE; a foto interna fecha por PRIVILÉGIO (postcondição mede anon/authenticated).
  'public.reposicao_compra_suspensa_candidatos': {
    fechadaPor: '20261101090000_reposicao_compra_suspensa.sql',
    permitido: PORTA_GATE,
    motivo: 'coorte do lote "segurar compra" (saldo×cmc, fornecedor); gate private.cap_compras_ler',
  },
  'public.sayerlack_painel_portal': {
    fechadaPor: '20261109100000_sayerlack_painel_portal_v2.sql',
    permitido: PORTA_GATE,
    motivo: 'card "Pedidos do portal Sayerlack": pendências da varredura, importados e sem PO; gate private.cap_compras_ler',
  },
  'public.reposicao_compra_suspensa_listar': {
    fechadaPor: '20261101090000_reposicao_compra_suspensa.sql',
    permitido: PORTA_GATE,
    motivo: 'suspensões ativas com foto e situação ao vivo; gate private.cap_compras_ler',
  },
  'public.reposicao_compra_suspender': {
    fechadaPor: '20261101090000_reposicao_compra_suspensa.sql',
    permitido: PORTA_GATE,
    motivo: 'único writer de reposicao_compra_suspensa; gate private.cap_compras_escrever (master)',
  },
  'public._meta_potencial_estreias': {
    fechadaPor: '20261120230000_meta_potencial.sql',
    permitido: PORTA_FECHADA,
    motivo: 'meta por potencial: lê unit_price para o valor da estreia de família — só via _meta_potencial_calcular ← meta_potencial_mes (gate master); REVOKE de PUBLIC, anon e authenticated, medido em prod (anon=f, authenticated=f em 2026-11-20)',
  },
  'public.ajuste_lote_email_autorizar': {
    fechadaPor: '20261120190000_lote_minimo_email_crs.sql',
    permitido: PORTA_FECHADA,
    motivo: 'lote mínimo Fase 2a: publica a autorização do e-mail ao CRS (1 por pedido) — só a edge enviar-pedido-portal-sayerlack (service_role); REVOKE de PUBLIC, anon e authenticated + postcondição B3',
  },
  'public.ajuste_lote_email_reservar': {
    fechadaPor: '20261120190000_lote_minimo_email_crs.sql',
    permitido: PORTA_FECHADA,
    motivo: 'lote mínimo Fase 2a: reserva 1 pedido para o POST no Gmail — só a edge email-crs-ajuste-lote (service_role); REVOKE de PUBLIC, anon e authenticated + postcondição B3',
  },
  'public.ajuste_lote_email_confirmar': {
    fechadaPor: '20261120190000_lote_minimo_email_crs.sql',
    permitido: PORTA_FECHADA,
    motivo: 'lote mínimo Fase 2a: grava o envio aceito pelo Gmail (thread, message id) — só a edge email-crs-ajuste-lote (service_role); REVOKE de PUBLIC, anon e authenticated + postcondição B3',
  },
  'public.ajuste_lote_email_falhou': {
    fechadaPor: '20261120190000_lote_minimo_email_crs.sql',
    permitido: PORTA_FECHADA,
    motivo: 'lote mínimo Fase 2a: registra 4xx (libera) ou indeterminado (prende + alerta) — só a edge email-crs-ajuste-lote (service_role); REVOKE de PUBLIC, anon e authenticated + postcondição B3',
  },
  'public.sayerlack_senha_portal_promover': {
    fechadaPor: '20261120130000_sayerlack_senha_portal_vault.sql',
    permitido: PORTA_FECHADA,
    motivo: 'rotação da senha do portal Sayerlack: promove a senha no Vault e reenfileira os pedidos parados só pela senha — só a edge sayerlack-rotacionar-senha (service_role); REVOKE de PUBLIC/anon/authenticated',
  },
  'public._reposicao_compra_foto': {
    fechadaPor: '20261101090000_reposicao_compra_suspensa.sql',
    permitido: PORTA_FECHADA,
    motivo: 'foto interna (saldo×cmc, fornecedor, cobertura) só pelas RPCs gateadas — REVOKE de anon/authenticated',
  },
  'private.reposicao_po_a_baixar_registrar_episodios': {
    fechadaPor: '20261120100000_reposicao_po_a_baixar_pares_e_decisao.sql',
    permitido: PORTA_FECHADA,
    motivo: 'writer único dos episódios do sensor PO a baixar — só pg_cron e a RPC de decisão gateada; REVOKE de anon/authenticated',
  },
  'public.fin_estoque_giro_valor': {
    fechadaPor: '20261018200000_fin_ciclo_giro_sku.sql',
    permitido: PORTA_GATE,
    motivo: 'estoque de giro a custo (base do PME do fin-cashflow-engine); gate service_role OU private.cap_custo_ler',
  },
  'public.fin_ciclo_giro_sku': {
    fechadaPor: '20261018200000_fin_ciclo_giro_sku.sql',
    permitido: PORTA_GATE,
    motivo: 'giro por SKU a custo (aba Ciclo); gate _fin_ciclo_gate_master + fin_user_can_access',
  },
  // 2026-09-06 — a porta única do cancelamento pós-disparo. `authenticated` PRECISA executar (é
  // dela que a correção legítima sai); `anon` foi revogado nominalmente na própria migration que
  // a cria, junto com PUBLIC. O fecho por privilégio e o gate no corpo são complementares aqui:
  // sem o gate, qualquer authenticated (inclusive customer) corrigiria cancelamento de compra.
  'public.prime_painel_piloto': {
    // Recriada por DROP+CREATE (tipo de retorno mudou); a própria migration reemite REVOKE PUBLIC/anon + GRANT authenticated.
    fechadaPor: '20261212120000_prime_piloto_margem_cmc.sql',
    permitido: PORTA_GATE,
    motivo: 'painel do piloto Prime (PR-6) — staff no browser; gate has_role(employee|master); margem/custo mascarados sem cap_custo_ler',
  },
  'public.sayerlack_senha_portal_copiar': {
    fechadaPor: '20261120160000_sayerlack_senha_portal_copiar.sql',
    permitido: PORTA_GATE,
    motivo: 'botão Copiar senha do portal: senha ativa do Vault — só master no browser; gate has_role(master) no corpo, anon/PUBLIC/service_role revogados',
  },
  'public.sayerlack_aceitar_portal': {
    fechadaPor: '20261111180000_sayerlack_aceitar_portal.sql',
    permitido: PORTA_GATE,
    motivo: '5.2 fatia 2: aceitar o portal (pedido do app vira a leitura da divergência, custo re-provado, trilha antes/depois) — staff no browser; gate has_role(employee|master) + justificativa',
  },
  'public.corrigir_cancelamento_pos_disparo': {
    fechadaPor: '20260906152235_cancelamento_pos_disparo_trigger_e_rpc.sql',
    permitido: PORTA_GATE,
    motivo: 'correção de cancelamento de compra JÁ DISPARADA — staff no browser; gate has_role(employee|master) + evidência obrigatória',
  },
  'public.get_preco_cockpit': {
    fechadaPor: '20260615150000_cockpit_preco_fixes.sql',
    permitido: PORTA_GATE,
    motivo: 'cockpit de preços — staff no browser; gate has_role(employee|master)',
  },
  'public.get_defasagem_cliente': {
    fechadaPor: '20260627180100_get_defasagem_cliente.sql',
    permitido: PORTA_GATE,
    motivo: 'defasagem de preço por cliente vs custo — staff no browser',
  },
  'public.get_regua_preco': {
    // Recriada por DROP+CREATE nesta mesma migration, que restaura o fecho (REVOKE + GRANT).
    fechadaPor: '20260723150000_authz_custo_fu4f_fase2_regua.sql',
    permitido: PORTA_GATE,
    motivo: 'régua de preço da vendedora — mascara piso_mc por cap_custo_ler',
  },
  'public.get_regua_preco_customer360': {
    fechadaPor: '20260723150000_authz_custo_fu4f_fase2_regua.sql',
    permitido: PORTA_GATE,
    motivo: 'régua no customer 360 — repassa o pacote já mascarado da irmã',
  },
  'public.get_skus_margem_positiva': {
    fechadaPor: '20260725120000_authz_custo_fu4f_fase3_ranking_rpc.sql',
    permitido: PORTA_GATE,
    motivo: 'conjunto de SKUs com margem > 0 p/ os engines filtrarem — a vendedora precisa',
  },
  'public.registrar_exibicao_regua': {
    fechadaPor: '20260723150000_authz_custo_fu4f_fase2_regua.sql',
    permitido: PORTA_GATE,
    motivo: 'writer do log da régua; gate de ESCRITA private.cap_regua_log_escrever',
  },
  'public.registrar_aplicacao_regua': {
    fechadaPor: '20260723150000_authz_custo_fu4f_fase2_regua.sql',
    permitido: PORTA_GATE,
    motivo: 'fecha o outcome da régua; só o vendedor dono (UPDATE filtra por auth.uid())',
  },
  'public.get_ultimos_precos_cliente': {
    // A recriação MAIS instrutiva do repo: DROP + CREATE + `REVOKE EXECUTE … FROM anon, PUBLIC`,
    // sem GRANT a authenticated — que volta pelo default privilege. O autor sabia do vetor e
    // restaurou o fecho à mão; nada no CI exigia isso dele. É o buraco que a Parte E fecha.
    fechadaPor: '20260704120000_preco_por_tier.sql',
    permitido: PORTA_GATE,
    motivo: 'últimos preços praticados por cliente — staff no browser',
  },
  'public.melhoria_clientes_por_produto': {
    fechadaPor: '20260610130000_melhorias_canal.sql',
    permitido: PORTA_GATE,
    motivo: 'clientes por produto (preço/volume 12m) — staff no browser',
  },
  'public.atp_consultar': {
    fechadaPor: '20260806101417_atp_reserva_estoque_fase1.sql',
    permitido: PORTA_GATE,
    motivo: 'disponibilidade ATP p/ staff de venda; gate private.cap_estoque_reservar',
  },
  'public.reservar_estoque': {
    fechadaPor: '20260806101417_atp_reserva_estoque_fase1.sql',
    permitido: PORTA_GATE,
    motivo: 'writer único de estoque_reservas; gate private.cap_estoque_reservar',
  },
  'public.liberar_reserva_checkout': {
    fechadaPor: '20260806101417_atp_reserva_estoque_fase1.sql',
    permitido: PORTA_GATE,
    motivo: 'libera reservas de um checkout; gate private.cap_estoque_reservar',
  },
  'public.expirar_reservas_vencidas': {
    fechadaPor: '20260806225052_atp_reserva_estoque_fase1_1_hardening.sql',
    permitido: PORTA_GATE,
    motivo: 'RPC pública que delega na higiene sem gate de private/ — gate cap_estoque_reservar',
  },
  'public.reposicao_pos_candidatos': {
    // Âncora é a 20260814022626 — a MESMA migration que a Parte D baselina por reescrever a
    // definição VIVA. As duas partes olham coisas diferentes do mesmo arquivo: a D, o corpo que
    // o parser de CREATE não vê; a E, o `REVOKE ALL … FROM PUBLIC, anon` + `GRANT … TO
    // authenticated, service_role` que ele emite logo abaixo — esse é texto comum e auditável.
    fechadaPor: '20260814022626_reposicao_po_inexistente_antes_de.sql',
    permitido: PORTA_GATE,
    motivo: 'detector de PO sumido — protocolo/fornecedor/jsonb cru; gate private.cap_compras_ler',
  },
  'public.reposicao_pos_marcador': {
    fechadaPor: '20260814000125_reposicao_pos_frescor_marcador.sql',
    permitido: PORTA_GATE,
    motivo: 'marcador de frescor do detector de PO; mesmo cap_compras_ler da irmã',
  },
  'public.reposicao_po_a_baixar': {
    fechadaPor: '20261118150731_reposicao_po_a_baixar.sql',
    permitido: PORTA_GATE,
    motivo: 'fila PO a baixar no Omie — fornecedor/NF/POs sugeridos; gate private.cap_compras_ler',
  },
  'public.reposicao_po_a_baixar_v2': {
    fechadaPor: '20261120100000_reposicao_po_a_baixar_pares_e_decisao.sql',
    permitido: PORTA_GATE,
    motivo: 'fila PO a baixar v2 — pares item a item da sombra + decisão vigente; gate private.cap_compras_ler',
  },
  'public.reposicao_po_a_baixar_registrar_decisao': {
    fechadaPor: '20261120100000_reposicao_po_a_baixar_pares_e_decisao.sql',
    permitido: PORTA_GATE,
    motivo: 'writer único da declaração da equipe na fila PO a baixar (sensor); gate uid + private.cap_compras_ler',
  },
  'public.consolidar_demanda_sku': {
    // Fechada em produção (anon sem EXECUTE, medido em 2026-12-23) sem REVOKE nominal no repo.
    fechadaPor: null,
    permitido: PORTA_GATE,
    motivo: 'troca de SKU no motor de compras; gate private.cap_compras_escrever (master) ou service_role',
  },
  'public.promover_candidato_primeira_compra': {
    fechadaPor: '20260530210000_reposicao_candidatos_primeira_compra.sql',
    permitido: PORTA_GATE,
    motivo: 'liga um SKU na reposição automática; gate private.cap_compras_escrever (master)',
  },
  'public.converter_sugestao_em_campanha_flat': {
    // a 20261001083000 é DROP + CREATE (assinatura nova) + REVOKE de PUBLIC/anon: a âncora vigente
    fechadaPor: '20261001083000_converter_campanha_flat_colunas_reais.sql',
    permitido: PORTA_GATE,
    motivo: 'converte sugestão em campanha de desconto flat; gate private.cap_compras_escrever (master)',
  },
  'public.pedido_compra_split': {
    // ⚠️ O gate desta NÃO roda com uid NULL (idioma de compatibilidade com cron; ver o comentário
    // dela em scripts/authz-manifest.ts). O manifesto já declara que, se `anon` ganhasse EXECUTE,
    // ela viraria anônima — esta entrada é o que passa a IMPEDIR que isso aconteça por acidente.
    fechadaPor: '20260515161910_41c8e98a-7603-4e67-9984-d8dc711a3b08.sql',
    permitido: PORTA_GATE,
    motivo: 'divide pedido de compra aprovado em filhos — staff-only quando há JWT',
  },
  'public.reposicao_sincronizar_embalagem_wp': {
    // Mesmo idioma de gate da `pedido_compra_split` (uid NULL passa — cron): `anon` com EXECUTE a abriria.
    fechadaPor: '20261009194000_motor_unidades_concentrado_wp.sql',
    permitido: PORTA_GATE,
    motivo: 'cadastra grupos de embalagem WP que o motor de compra lê; só o master quando há JWT',
  },

  // ═══════ ACKNOWLEDGED_SENSITIVE — fecham por PRIVILÉGIO: nenhuma role do browser executa ═══════
  // Aqui a Parte E protege o fecho INTEIRO: sem o REVOKE, um DROP+CREATE devolve a função a
  // `anon` E `authenticated` de uma vez, e não há gate no corpo para segurar — é justamente por
  // isso que estas foram classificadas como ACK e não no manifesto.
  // 2026-09-08 — a função MAIS PODEROSA do banco, e por isso a que mais precisa estar aqui.
  // `aplicar_sql` é SECURITY DEFINER com dona `postgres`: quem a executa aplica DDL arbitrário
  // com os privilégios do dono dos 425 objetos de `public`. Ela existe porque a plataforma
  // recusa `GRANT postgres TO <papel>` (42501 — só quem tem ADMIN sobre `postgres` pode, e
  // isso é só o `supabase_admin`), então executar-como é o único caminho para automatizar o
  // apply de migration (decisão do founder, 2026-09-08; ver docs/historico/).
  //
  // Por que a entrada importa MAIS que as outras: antes dela, esta auditoria lia 57 funções de
  // allowlist e a `aplicar_sql` não era uma delas — a função com mais poder do banco era a
  // única INVISÍVEL ao sentinela que existe para vigiar EXECUTE. Verde por ausência de dado.
  // Com a entrada, qualquer GRANT futuro a `anon` ou `authenticated` (um DROP+CREATE sem
  // reemitir o REVOKE, por exemplo) vira VERMELHO em vez de passar batido.
  //
  // `fechadaPor: null` é honesto e não é dívida: o fecho não pode morar em
  // supabase/migrations/ porque o Lovable não aplica migration de nome custom — ele vive em
  // `db/claude-rw-bootstrap.sql`, colado à mão uma vez. O EXECUTE nominal é só do `claude_rw`,
  // papel NOINHERIT sem privilégio próprio cuja senha existe apenas na máquina do founder —
  // e `claude_rw` não é uma RoleVigiada justamente porque não é role de browser.
  'public.aplicar_sql': {
    fechadaPor: null,
    permitido: PORTA_FECHADA,
    motivo:
      'porta de escrita automatizada (SECURITY DEFINER = postgres, executa DDL arbitrário); ' +
      'EXECUTE nominal só para claude_rw — nenhuma role de browser pode alcançar, nunca',
  },
  'private.atp_disponivel': {
    fechadaPor: '20260808012000_atp_reconciliacao_fase3.sql',
    permitido: PORTA_FECHADA,
    motivo: 'cálculo interno saldo−reservas−segurança; chamada só pelas 4 RPCs gateadas',
  },
  'public.tint_politica_wp_fora_da_decisao': {
    fechadaPor: '20261206180000_tint_politica_wp_pre_piloto.sql',
    permitido: PORTA_FECHADA,
    motivo: 'régua interna do motor WP (testa presença de fornecedor_nome, devolve só o motivo) — chamada só pelo ligar e pelo alertar; REVOKE de PUBLIC/anon/authenticated/service_role medido na PÓS-3',
  },
  'public.venda_fechar_desfechos': {
    fechadaPor: '20261020174221_venda_cliente_espinha.sql',
    permitido: PORTA_FECHADA,
    motivo: 'job de desfecho da venda por cliente (lê unit_price/desconto) — só cron/service_role',
  },
  'public._reposicao_ruptura_saldo_oben': {
    fechadaPor: '20261031200000_reposicao_ruptura_sensor.sql',
    permitido: PORTA_FECHADA,
    motivo: 'helper do sensor de ruptura da Oben (lê inventory_position/sku_estoque_atual como DEFINER) — só o trigger de order_items e o cron da prateleira',
  },
  // 2026-11-12 — Venda por cliente, rodada 2, entrega 3: demonstrativo de contribuição (custo, margem, prazo).
  // A porta é só do master (cap_custo_ler E has_role master); o motor é do owner. ACL declarado e provado em
  // db/test-venda-contribuicao.sh (A-ACL + pós-condição POS 2/3).
  'public.venda_contribuicao': {
    fechadaPor: '20261113130000_venda_contribuicao_cliente.sql',
    permitido: PORTA_GATE,
    motivo: 'contribuição por cliente/pedido/SKU com custo e margem; gate private.cap_custo_ler + master',
  },
  'private.venda_contribuicao_linhas': {
    fechadaPor: '20261113130000_venda_contribuicao_cliente.sql',
    permitido: PORTA_FECHADA,
    motivo: 'motor da contribuição por linha (custo, margem, prazo) — sem gate de JWT, só o owner executa',
  },
  'private.margem_cliente_agregada': {
    fechadaPor: '20260726160000_margem_reconciliacao_universo_unico.sql',
    permitido: PORTA_FECHADA,
    motivo: 'helper compartilhado de margem por cliente — o REVOKE é o que fecha, não o schema',
  },
  'public._data_health_compute': {
    fechadaPor: '20260702212000_data_health_estoque_reposicao_fonte_dado.sql',
    permitido: PORTA_FECHADA,
    motivo: 'cômputo de saúde de dados — cron/service_role',
  },
  'public.tint_promote_sync_run': {
    fechadaPor: '20260726120000_tint_promote_error_details_completo.sql',
    permitido: PORTA_FECHADA,
    motivo: 'promoção do sync tintométrico — service_role',
  },
  'public.tint_calc_preco_final': {
    // Recriada por DROP+CREATE nesta migration, que emite o REVOKE de volta.
    fechadaPor: '20260611190000_tint_sync_codex_fixes.sql',
    permitido: PORTA_FECHADA,
    motivo: 'cálculo de preço tint chamado pelo sync — interno',
  },
  'public.tint_recalc_preco_oficial': {
    fechadaPor: '20260611190000_tint_sync_codex_fixes.sql',
    permitido: PORTA_FECHADA,
    motivo: 'recálculo de preço oficial tint — interno',
  },
  'public.aplicar_snapshot_pendente': {
    fechadaPor: '20260611195000_reposicao_aplicar_snapshot_pendente.sql',
    permitido: PORTA_FECHADA,
    motivo: 'aplica snapshot de reposição — cron/service_role',
  },
  'public.cmc_ledger_capture': {
    // Era a única das 40 sobre a qual NENHUMA migration emitia GRANT ou REVOKE — nem parcial: ela
    // nasce por `CREATE OR REPLACE` em 20260614170000_cmc_ledger.sql e herdava o default
    // privilege, e o fecho medido em prod ({postgres,service_role,sandbox_exec}, auth=NÃO,
    // anon=NÃO) vinha inteiramente de fora do repo. A âncora abaixo REGISTRA esse fecho (no-op em
    // prod, de propósito), que é o que a traz para dentro da vigilância estática da Parte E.
    fechadaPor: '20260818121919_authz_fecho_execute_registrado_3_funcoes.sql',
    permitido: PORTA_FECHADA,
    motivo: 'captura no ledger de cmc — trigger trg_cmc_ledger_capture em inventory_position',
  },
  'public.reposicao_cold_start_parametros': {
    fechadaPor: '20260627130000_reposicao_cold_start_fix_gate_cron.sql',
    permitido: PORTA_FECHADA,
    motivo: 'parâmetros cold-start da reposição — interno',
  },
  'public.get_customer_margin_summary': {
    fechadaPor: '20260726160000_margem_reconciliacao_universo_unico.sql',
    permitido: PORTA_FECHADA,
    motivo: 'margem agregada por cliente p/ o health score — edge calculate-scores via cron',
  },
  'public.get_carteira_margem_faixa': {
    // ⚠️ A EXCEÇÃO MEDIDA desta lista: ACK que `authenticated` alcança (auth=X em prod). Ela é a
    // "terceira categoria" do cabeçalho do manifesto — fecha por gate de ESCOPO
    // (carteira_visivel_para) e de PROJEÇÃO (CASE WHEN cap_custo_ler), nenhum deles um RAISE, e
    // por isso não cabe no AUTHZ_MANIFEST. Aqui ela cabe: o contrato desta lista é ACL, não gate.
    // O que a Parte E protege nela é o `anon` — que os dois gates NÃO seguram (sem auth.uid() o
    // escopo é vazio, mas a régua populacional e o `g` continuariam saindo).
    fechadaPor: '20260813234112_carteira_margem_faixa_motivo_gate_custo.sql',
    permitido: PORTA_GATE,
    motivo: 'margem por faixa na carteira — o vendedor no browser alcança; fecha por escopo+projeção',
  },
  // ⚠️ 2026-09-06 — as DUAS abaixo são o mesmo perfil da de cima, e é por isso que estão coladas
  // nela: SECDEF que `authenticated` alcança de propósito, fechando por PROJEÇÃO (`CASE WHEN
  // private.cap_custo_ler(auth.uid()) THEN custo ELSE NULL`), sem nenhum RAISE. A `get_carteira_
  // margem_faixa` deixou de ser exceção única — a fronteira é a mesma, a população é que cresceu.
  //
  // O QUE ELAS FECHAM, e o que NÃO fecham: o custo (`custoBase`/`custoCorantes`) sai NULL para
  // quem não tem cap; `precoFinal` sai para todo `authenticated`, INCLUSIVE customer — é o preço
  // do balcão. Revogar `authenticated` daqui não é "endurecer": é quebrar a venda. O que a Parte E
  // protege é o `anon`, que o gate de projeção NÃO segura (sem `auth.uid()` o custo já sai NULL,
  // mas o PREÇO continuaria saindo — para um anônimo, que não deveria ver tabela de preço alguma).
  //
  // Âncora: a captura do #2251, que trouxe para o repo o corpo VIVO das duas (o hardening de
  // `cap_custo_ler` só existia em prod) e, na mesma migration, reemitiu `REVOKE ALL … FROM PUBLIC,
  // anon` + `GRANT EXECUTE … TO authenticated, service_role`. É a forma que o cabeçalho descreve:
  // a migration-âncora é ela mesma uma recriação, e a vigilância vale dela para a frente INCLUSIVE.
  // ACL vivo MEDIDO por psql-ro em 2026-09-06, idêntico nas duas:
  //   `postgres=X/postgres ; authenticated=X/postgres ; service_role=X/postgres ; sandbox_exec_*=X`
  // — `anon` ausente, PUBLIC ausente. Foi o que autorizou `PORTA_GATE` aqui: medido, não desejado.
  'public.get_tint_price': {
    fechadaPor: '20260906164001_captura_authz_gate_custo_rpcs_preco.sql',
    permitido: PORTA_GATE,
    motivo:
      'preço de fórmula tintométrica no balcão — todo authenticated (inclusive customer) precisa ' +
      'do precoFinal; o custo é que sai NULL sem private.cap_custo_ler',
  },
  'public.get_tint_prices': {
    fechadaPor: '20260906164001_captura_authz_gate_custo_rpcs_preco.sql',
    permitido: PORTA_GATE,
    motivo:
      'versão em lote da irmã acima (uuid[]) — mesmo gate de projeção cap_custo_ler, mesma razão ' +
      'para authenticated alcançar: é o preço da lista do balcão',
  },
  // ⚠️ REVELADA pelo detector, e baselinada em vez de acomodada (§7 do histórico). Até
  // 20260818121919, a última migration a tocar o ACL desta era a 20260510235956 ("Fatia E3
  // Fase 1"), que revoga de `PUBLIC, anon` e **mantém `GRANT EXECUTE … TO authenticated`** — ou
  // seja, o repo AFIRMAVA que authenticated executa, enquanto prod dizia o contrário (medido
  // 2026-08-15 e reconfirmado 2026-08-18: auth=NÃO, ACL `{postgres,service_role,sandbox_exec}`).
  // A saída NÃO foi declarar `permitido.authenticated = true` para calar o gate — isso fabricaria
  // contrato falso na pior direção, AUTORIZANDO a role que hoje não alcança e deixando verde um
  // DROP+CREATE que a reabrisse. Foi REGISTRAR o fecho: a âncora abaixo revoga de `authenticated`
  // por NOME (revogar de PUBLIC não a tiraria), no-op em prod, e o gate estático passa a vigiar.
  'public.detectar_skus_sem_grupo': {
    fechadaPor: '20260818121919_authz_fecho_execute_registrado_3_funcoes.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'self-heal de SKU sem grupo — cron detectar-outliers-diario, que roda como postgres (superuser)',
  },
  'public.reposicao_alerta_pedido_minimo_tick': {
    fechadaPor: '20260615210000_reposicao_auto_aprovacao_v2.sql',
    permitido: PORTA_FECHADA,
    motivo: 'tick do alerta de pedido mínimo — cron reposicao-alerta-pedido-minimo',
  },
  'public.sayerlack_retry_orfaos': {
    fechadaPor: '20260528040000_sayerlack_retry_motor.sql',
    permitido: PORTA_FECHADA,
    motivo: 'retry de envios órfãos ao portal — cron sayerlack-retry-orfaos',
  },
  'public.reposicao_pedido_auto_aprovavel': {
    fechadaPor: '20260629140000_reposicao_preco_ausente_null.sql',
    permitido: PORTA_FECHADA,
    motivo: 'veredito de auto-aprovação — chamada só pelo tick, nunca direto',
  },
  'public.reposicao_aplicar_depara_sayerlack_auto': {
    fechadaPor: '20260626193000_reposicao_depara_sayerlack_auto.sql',
    permitido: PORTA_FECHADA,
    motivo: 'de-para automático do boletim Sayerlack — edge via cron, service_role',
  },
  'public.envio_portal_lock_candidatos': {
    fechadaPor: '20260530230000_fix_portal_lock_retry_blindspot.sql',
    permitido: PORTA_FECHADA,
    motivo: 'lock dos candidatos a envio — edge enviar-pedido-portal-sayerlack',
  },
  'public.sayerlack_aplicar_condicao_portal': {
    fechadaPor: '20261107140000_sayerlack_condicao_portal_onda2.sql',
    permitido: PORTA_FECHADA,
    motivo: 'condição REAL do portal no pedido do app antes do sucesso_portal (D-1; só sobre default_a_vista, sem PO) — edge enviar-pedido-portal-sayerlack, service_role',
  },
  'public.sayerlack_conferir_portal': {
    fechadaPor: '20261111150000_sayerlack_conferir_portal.sql',
    permitido: PORTA_FECHADA,
    motivo: '5.2: pedido do app × leitura do portal; escritor único do retrato, da divergência e do gate do claim — edge sayerlack-importar-pedido-portal e a RPC de importar, service_role',
  },
  'public.sayerlack__portal_leitura_conteudo': {
    fechadaPor: '20261111180000_sayerlack_aceitar_portal.sql',
    permitido: PORTA_FECHADA,
    motivo: '5.2 fatia 2: conteúdo comparável de uma leitura do portal (itens, total, condição) — só a porta sayerlack_conferir_portal usa',
  },
  'public.sayerlack_aplicar_custo_portal': {
    fechadaPor: '20261006120000_preco_exato_po_sayerlack_ipi.sql',
    permitido: PORTA_FECHADA,
    motivo: 'custo do portal em 1 transação (CAS omie IS NULL + pedido inteiro + IPI conferido contra ipi_aliquota_ncm + prova contra o total cobrado + decomposição sem IPI/IPI e custo com IPI) — edge enviar-pedido-portal-sayerlack, service_role',
  },
  'public.sayerlack_importar_pedido_portal': {
    fechadaPor: '20261014120000_sayerlack_importar_pedido_portal.sql',
    permitido: PORTA_FECHADA,
    motivo: 'importa pedido digitado direto no portal Sayerlack (de-para inverso + pedido + itens + custo pela RPC de custo, tudo-ou-nada, idempotente por protocolo) — edge sayerlack-importar-pedido-portal, service_role',
  },
  'public.sayerlack_ipi_itens': {
    fechadaPor: '20261006120000_preco_exato_po_sayerlack_ipi.sql',
    permitido: PORTA_FECHADA,
    motivo: 'alíquota de IPI por item (NCM do cadastro × ipi_aliquota_ncm) — edge enviar-pedido-portal-sayerlack e a RPC de custo, service_role',
  },
  'public.envio_portal_claim_ids': {
    fechadaPor: '20260604180000_envio_portal_claim_ids_lista_positiva.sql',
    permitido: PORTA_FECHADA,
    motivo: 'claim por lista positiva de ids — edges de disparo e envio ao portal',
  },
  'public.iniciar_envio_portal_pre_claim': {
    fechadaPor: '20260605140000_iniciar_envio_portal_pre_claim.sql',
    permitido: PORTA_FECHADA,
    motivo: 'pré-claim antes do disparo — edge disparar-pedidos-aprovados',
  },
  'public.reposicao_encerrar_recusas_definitivas': {
    fechadaPor: '20261011150000_reposicao_recusa_definitiva_portal_servidor.sql',
    permitido: PORTA_FECHADA,
    motivo: 'encerra recusa definitiva do portal após 3 dias (#3169) — cron reposicao-encerrar-recusas-definitivas',
  },
  'public.reposicao_regrupar_por_recusa_portal': {
    fechadaPor: '20261120100000_reposicao_regrupo_por_recusa_portal.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'regrupo Sayerlack por Prz Ent (#4505): corrige sku_grupo_producao e CANCELA o pedido recusado — edge enviar-pedido-portal-sayerlack v1.16, service_role. Aberta a authenticated, qualquer sessão cancelaria pedido aprovado e mudaria cadastro',
  },
  'public.reposicao_persistir_qtde_inteira': {
    fechadaPor: '20260606190000_reposicao_qtde_inteira_persist.sql',
    permitido: PORTA_FECHADA,
    motivo: 'arredonda/persiste qtde inteira do pedido — edge disparar-pedidos-aprovados',
  },
  'public.reposicao_po_observado_publicar': {
    fechadaPor: '20261005131331_reposicao_po_observado_pelo_motor.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'publica a observação do conjunto aberto que o motor contou (lê sku_estoque_atual só para conferir o pendente gravado) — edge omie-sync-estoque, service_role. Aberta a authenticated, qualquer sessão gravaria observação falsa que os PRs da baixa de PO leriam como "o que o motor contou".',
  },
  'public.sayerlack__incidente_pelo_pedido': {
    fechadaPor: '20261110120000_sayerlack_cancelado_com_compra_viva.sql',
    permitido: PORTA_FECHADA,
    motivo: 'trigger da 5.4 (RETURNS trigger, SECURITY DEFINER): abre o incidente de cancelado no portal com compra viva e o fecha só pela porta pós-disparo — o EXECUTE nem é o que o dispara; fechado como 2ª tranca',
  },
  'public.sayerlack__resolver_incidente_por_encerrado': {
    fechadaPor: '20261220161500_sayerlack_incidente_fecha_por_encerrado_omie.sql',
    permitido: PORTA_FECHADA,
    motivo: 'resolve incidente de cancelado com PO como encerrado_omie (SECURITY DEFINER, seta a GUC do só-resolve): aberta, qualquer sessão fecharia o alarme sem prova — só os triggers da publicação e da abertura chamam',
  },
  'public.sayerlack__incidente_fecha_pela_publicacao': {
    fechadaPor: '20261220161500_sayerlack_incidente_fecha_por_encerrado_omie.sql',
    permitido: PORTA_FECHADA,
    motivo: 'trigger (RETURNS trigger, SECURITY DEFINER) na publicação de encerrados que chama o resolvedor; fechado como 2ª tranca',
  },
  'public.sayerlack__incidente_fecha_na_abertura': {
    fechadaPor: '20261220161500_sayerlack_incidente_fecha_por_encerrado_omie.sql',
    permitido: PORTA_FECHADA,
    motivo: 'trigger (RETURNS trigger, SECURITY DEFINER) na abertura do incidente que chama o resolvedor; fechado como 2ª tranca',
  },
  'public.reposicao__condicao_padrao_do_fornecedor': {
    fechadaPor: '20261227200000_reposicao_condicao_padrao_e_aviso_fornecedor.sql',
    permitido: PORTA_FECHADA,
    motivo: 'trigger (RETURNS trigger, SECURITY DEFINER) no INSERT do pedido sugerido que aplica a condição padrão do fornecedor; fechado como 2ª tranca',
  },
  'public.sayerlack__incidente_pelo_espelho': {
    fechadaPor: '20261110120000_sayerlack_cancelado_com_compra_viva.sql',
    permitido: PORTA_FECHADA,
    motivo: 'trigger da 5.4 no espelho do Omie (RETURNS trigger, SECURITY DEFINER): PO que aparece depois de um encerramento da 5.3 vira incidente; fechado como 2ª tranca',
  },
  'public.sayerlack_cobertura_situacao_portal': {
    fechadaPor: '20261110120000_sayerlack_cancelado_com_compra_viva.sql',
    permitido: PORTA_FECHADA,
    motivo: 'cobertura da 5.4 (pedidos com PO não faturado, protocolo e leitura) — edge sayerlack-varrer-pedidos-portal e o compute do data_health, service_role; lê pedido e espelho do Omie como definer',
  },
  'public.reposicao_encerrar_disparo_sem_po': {
    fechadaPor: '20261224235500_reposicao_falha_recomprada_saidas.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'encerra a pendência de disparo com a negativa do Omie — edge disparar-pedidos-aprovados, service_role. Aberta a authenticated, qualquer sessão liberaria o cancelamento de um pedido que pode ter PO',
  },
  'public.reposicao_claim_disparo': {
    fechadaPor: '20260906190615_reposicao_claim_disparo_cenario_b.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'reivindica o pedido antes do IncluirPedCompra (Cenário B do TOCTOU) — edge disparar-pedidos-aprovados, service_role. Aberta a authenticated, qualquer sessão poderia abrir uma pendência e travar o cancelamento do pedido',
  },
  // ⚠️ Mesmo caso da `detectar_skus_sem_grupo` acima — mesma 20260510235956 concedendo a
  // authenticated, mesma âncora registrando o fecho. Sendo `RETURNS trigger`, o EXECUTE nem é o
  // que a faz rodar: Postgres não checa esse privilégio no disparo do trigger (provado em
  // db/test-authz-fecho-execute-registrado.sh), então aqui o fecho é 2ª tranca — vale contra a
  // chamada DIRETA por PostgREST, não contra o trigger.
  'public.set_status_envio_portal_on_disparo': {
    fechadaPor: '20260818121919_authz_fecho_execute_registrado_3_funcoes.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'RETURNS trigger em pedido_compra_sugerido (trg_set_status_envio_portal), sem rota PostgREST',
  },

  // ═══════════ schema `private` — as 3 que nasciam com `proacl` NULL (#1768 §9.1) ═══════════
  // MEDIDO (psql-ro, 2026-08-15, reconfirmado 2026-08-18): `pg_default_acl` não tem NENHUMA linha
  // para o schema `private` ⇒ função criada lá nasce com `proacl` NULL = EXECUTE implícito a
  // PUBLIC. E `private` concede USAGE a `anon` E `authenticated` (nspacl), então o schema não é
  // barreira de EXECUTE — só de ROTA (o PostgREST não o publica). Estas 3 eram as únicas de 23
  // nesse estado; as outras 20 já tinham ACL explícito.
  //
  // Nenhuma era explorável quando o fecho foi escrito — mas por razões que NÃO eram privilégio, e
  // é isso que o fecho corrige. Provado em db/test-authz-private-execute-fecho.sh (15 asserts,
  // 3 falsificações, verde em lc_messages C e pt_BR.UTF-8).
  'private.custo_canonico': {
    fechadaPor: '20260818120000_authz_private_execute_fecho.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'helper puro do custo canônico (SECURITY INVOKER, não lê tabela). Barrava anon só por ' +
      'ACIDENTE — chama private.regua_num_finito, que nega anon; F3 do harness abre o helper e ' +
      'mostra anon EXECUTANDO. Consumidor real: public.get_skus_margem_positiva (SECDEF, owner ' +
      'postgres), que segue chamando após o REVOKE (L8)',
  },
  'private.frec_sem_margem': {
    fechadaPor: '20260818120000_authz_private_execute_fecho.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'RETURNS trigger do scrub de margem do FU4-F fase 3 (nulifica m_ij/lie em ' +
      'farmer_recommendations). Chamada direta já morria em 0A000 no EXECUTOR, com ou sem ' +
      'EXECUTE (L3) — o REVOKE é 2ª tranca; disparar trigger não checa EXECUTE (L9)',
  },
  'private.fbrec_sem_margem': {
    fechadaPor: '20260818120000_authz_private_execute_fecho.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'irmã da acima em farmer_bundle_recommendations (nulifica m_bundle/lie_bundle e remove ' +
      'cost/margin do jsonb bundle_products). Mesma barreira de executor e mesma 2ª tranca (L10)',
  },

  // ═══════════ ACL_ONLY_INTERNAL — fechada por ACL, SECURITY INVOKER de propósito ═══════════
  // Classificada em `ACL_ONLY_INTERNAL` (scripts/authz-manifest.ts), não em ACK: não toca eixo
  // sensível e a Parte B só examina SECDEF. Registrada DEPOIS do apply em prod (ver a nota da irmã
  // `public.deploy_atestacoes` em scripts/authz-tabelas-fechadas.ts — mesma lição do #2199).
  'public.deploy_atestacoes_colher': {
    fechadaPor: '20260905183314_deploy_atestacoes_ledger_e_sonda_cron.sql',
    permitido: PORTA_FECHADA,
    motivo:
      'coletor do ledger de atestação de deploy (copia net._http_response → public.deploy_atestacoes). ' +
      'Só o cron deploy-atestacoes-colher (postgres) executa. SECURITY INVOKER de propósito: anon/' +
      'authenticated já morreriam no INSERT sem privilégio — o REVOKE (PUBLIC, anon e authenticated por ' +
      'NOME) é a 2ª tranca, e o que a Parte E vigia é um DROP+CREATE futuro devolvendo EXECUTE pelo ' +
      'default privilege de `public` (anon=X, authenticated=X). Medido por psql-ro 2026-09-05 22:41 UTC, ' +
      'após o apply: prosecdef=false, proacl={postgres,service_role,sandbox_exec_*}, anon=NAO, auth=NAO.',
  },

  // ⚠️ 2026-09-06 — as duas RPCs do farmer, também de `ACL_ONLY_INTERNAL`, mas pelo motivo
  // OPOSTO ao da vizinha acima: aquela é interna e `authenticated` não a alcança; estas são do
  // BROWSER e ele as alcança de propósito. O que as põe no mesmo catálogo é só o DISCRIMINANTE —
  // são SECURITY INVOKER (medido: prosecdef=false) e têm de continuar, porque ESCREVEM sob RLS.
  // A distinção importa aqui e não lá: `permitido` é ACL, e o ACL delas é `PORTA_GATE`, não
  // `PORTA_FECHADA`. Ler a categoria como se ditasse o ACL levaria a revogar `authenticated` e
  // matar o recálculo de recomendações no browser.
  // Gate no corpo (BLOQUEIO real, com RAISE — ≠ das RPCs de preço, que só projetam):
  // `p_farmer_id = auth.uid() OR private.cap_carteira_escrever(auth.uid())`, na forma `IS NOT TRUE`
  // que é fail-closed sob `auth.uid()` NULL. O que a Parte E acrescenta é a tranca de PRIVILÉGIO
  // contra `anon`: o gate de escopo já o barraria hoje, mas um DROP+CREATE sem REVOKE devolveria a
  // função ao anônimo e deixaria o gate no corpo como ÚNICA tranca de uma RPC de ESCRITA.
  // ACL vivo MEDIDO por psql-ro em 2026-09-06, idêntico nas duas:
  //   `postgres=X/postgres ; authenticated=X/postgres ; service_role=X/postgres ; sandbox_exec_*=X`
  'public.farmer_recomendacoes_substituir': {
    fechadaPor: '20260906164002_captura_authz_escopo_carteira_farmer.sql',
    permitido: PORTA_GATE,
    motivo:
      'substitui as recomendações do farmer (RPC de ESCRITA chamada do browser por useCrossSellEngine) ' +
      '— gate de escopo próprio-farmer OU private.cap_carteira_escrever, INVOKER sob RLS',
  },
  'public.farmer_bundle_recomendacoes_substituir': {
    fechadaPor: '20260906164002_captura_authz_escopo_carteira_farmer.sql',
    permitido: PORTA_GATE,
    motivo:
      'irmã da acima para os bundles (useBundleEngine) — mesmo gate de escopo, mesma assinatura de ' +
      '8 args, mesma exigência de continuar INVOKER',
  },
  // 2026-09-07 (#2363) — a invariante do agregado PEDIDO DE VENDA. As três fecham por
  // PRIVILÉGIO (PORTA_FECHADA), não por gate: nenhuma é chamável por usuário. Quem as invoca é
  // o executor de CONSTRAINT TRIGGER, que não reavalia EXECUTE do chamador a cada disparo — e
  // por isso `authenticated` também é `false`, coerente com a entrada em ACKNOWLEDGED_SENSITIVE.
  // O `REVOKE ALL … FROM PUBLIC, anon, authenticated` está na própria migration e a postcondição
  // do apply ABORTA medindo has_function_privilege nos 9 pares role/função.
  'public.pedido_venda_exigir_coerencia': {
    fechadaPor: '20260907220000_pedido_venda_coerencia_agregado.sql',
    permitido: PORTA_FECHADA,
    motivo: 'verificador do agregado pedido de venda; lê order_items.unit_price, RETURNS void, só levanta 23514',
  },
  'public.pedido_venda_coerencia_cab': {
    fechadaPor: '20260907220000_pedido_venda_coerencia_agregado.sql',
    permitido: PORTA_FECHADA,
    motivo: 'adaptador de CONSTRAINT TRIGGER em sales_orders; delega ao verificador do agregado',
  },
  'public.pedido_venda_coerencia_lin': {
    fechadaPor: '20260907220000_pedido_venda_coerencia_agregado.sql',
    permitido: PORTA_FECHADA,
    motivo: 'adaptador de CONSTRAINT TRIGGER em order_items; delega ao verificador do agregado',
  },
  'public.desconto_backfill_aplicar': {
    fechadaPor: '20260908220625_desconto_backfill_aplicar.sql',
    permitido: PORTA_FECHADA,
    motivo: 'escreve order_items.desconto_valor a partir do plano já conciliado; SECDEF, chamada só pela edge omie-desconto-backfill sob authorizeCronOrStaff',
  },
  'public.reposicao_aposentar_preco_portal': {
    fechadaPor: '20261227233000_preco_portal_situacao_e_condicao.sql',
    permitido: PORTA_FECHADA,
    motivo: 'tira de pedido pendente o preço lido em condição que mudou; SECDEF, só o gatilho da leitura e aprovar_pedido_conferido',
  },
  'public.reposicao_aplicar_preco_portal': {
    fechadaPor: '20261226233000_preco_portal_item_sem_preco.sql',
    permitido: PORTA_FECHADA,
    motivo: 'grava no item sem preço o preço lido no portal; SECDEF, só a edge sayerlack-captura-precos (service_role), o gatilho do item e o cron',
  },
  'public.reposicao_captura_portal_reservar': {
    fechadaPor: '20261226233000_preco_portal_item_sem_preco.sql',
    permitido: PORTA_FECHADA,
    motivo: 'reserva o rascunho do portal para uma leitura; SECDEF, só a edge sayerlack-captura-precos (service_role)',
  },
  // 2026-12-27: classe achada na revisão do #4874. VOLATILE + INVOKER, abertas a `anon` só pelo default privilege do
  // projeto; chamadas por tela logada, edge (service_role) e pg_cron (owner). A RLS segue valendo para a equipe.
  'public.aplicar_promocoes_no_ciclo': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.atualizar_campanha_datas_corte': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.atualizar_classificacao_skus': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.atualizar_descricao_sku_parametros': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.atualizar_estados_eventos_comerciais': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.atualizar_parametros_numericos_skus': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.ciclo_oportunidade_do_dia': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.classificar_sayerlack_grupo_default': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.detectar_outliers_empresa': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.expandir_promocao_item': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.fin_refresh_analise_dimensoes': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.gerar_pedidos_oportunidade_ciclo': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.gerar_pedidos_sugeridos_ciclo': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.marcar_alerta_notificado': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.preencher_parametros_faltantes_skus': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.processar_alertas_pendentes_notificacao': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.registrar_aumento_via_vision': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.registrar_polling_resultado': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.registrar_substituicao_sku': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.rodar_bateria_simulacao': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.simular_formula_estoque': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
  'public.validar_sku_para_aplicacao': {
    fechadaPor: '20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql',
    permitido: PORTA_GATE,
    motivo: 'grava sob a RLS de quem chama (INVOKER); nenhum chamador sem login',
  },
};
