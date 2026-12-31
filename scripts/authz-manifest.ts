/**
 * authz-manifest.ts — contrato de autorização das RPCs SECURITY DEFINER sensíveis.
 * ============================================================================================
 *
 * Fonte de verdade CURADA do check anti-regressão de gate (scripts/authz-gate-check.ts).
 * Cada função SECDEF que toca o eixo sensível — custo/preço/estoque **ou** comercial de compras
 * (`SENSITIVE_*` em scripts/lib/authz-contract.ts) — e é EXECUTÁVEL por `authenticated` DEVE estar
 * aqui, com o gate de bloqueio esperado. O check garante que nenhuma migration recrie a função
 * sem esse gate (Parte A) e que nenhuma SECDEF sensível nova fique sem classificação (Parte B).
 *
 * ⚠️ A fronteira MANIFEST vs ACKNOWLEDGED é uma medição, não um julgamento de estilo:
 * `AUTHZ_MANIFEST` = alcançável por `authenticated`/`anon`, fecha por GATE NO CORPO;
 * `ACKNOWLEDGED_SENSITIVE` = fecha por PRIVILÉGIO (sem EXECUTE para essas roles).
 * Decidir sem medir `has_function_privilege` em prod fabrica um contrato falso — e contrato falso
 * é pior que lacuna, porque o CI passa a AFIRMAR cobertura que não existe.
 *
 * Ao adicionar/gatear uma função SECDEF sensível: classifique-a aqui (o CI falha até você fazê-lo).
 * Ao MUDAR o gate de uma função (decisão de política): atualize o requiredGate aqui — é o ponto
 * de revisão consciente. Chave = `schema.name` (sem assinatura: overloads compartilham o gate).
 *
 * Semeado 2026-07-09 a partir do inventário PROD (psql-ro) — todas gateadas na criação do check.
 */
import type { RequiredGate } from './lib/authz-contract';

export interface AuthzEntry {
  sensitive: true;
  requiredGate: RequiredGate;
  motivo: string;
}

export const AUTHZ_MANIFEST: Record<string, AuthzEntry> = {
  'public.prime_painel_piloto': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'painel do piloto Prime (PR-6): margem bruta agregada por braço×mês sobre product_costs.cmc — bloqueia staff; receita_itens_cmc/margem_cmc/média saem NULL sem private.cap_custo_ler (mascaramento de campo, fora do alcance do requiredGate). Provado em db/test-prime-piloto-margem.sh',
  },
  // E2/FU4 (2026-07-18): estas duas leem CUSTO, e o gate único `pode_ver_carteira_completa`
  // as concedia ao papel gerencial operacional junto com preço e crédito. Passaram a exigir
  // `private.cap_custo_ler` — master + estrategico + super_admin. Mudança de POLÍTICA revisada
  // conscientemente aqui, como manda o cabeçalho deste arquivo.
  'public.fin_estimar_estoque_omie': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_custo_ler' }] },
    motivo: 'capital imobilizado em estoque a custo (Σ saldo×cmc) — PR #1264; E2/FU4 estreitou p/ estrategico+',
  },
  'public.medir_abaixo_piso_tier': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_custo_ler' }] },
    motivo: 'folga negativa de margem vs piso de markup — cockpit financeiro; E2/FU4 estreitou p/ estrategico+',
  },
  // 2026-10-16 — Raio-X do estoque parado (PR 1 da fase B): grava a foto saldo×cmc lida de
  // inventory_position como DEFINER e desliga o SKU no motor (sku_parametros). Mesmo gate de quem
  // já lê inventory_position em prod (policy cap_custo_ler) — employee comum recebe 42501.
  // 2026-11-12 — Venda por cliente, rodada 2, entrega 3: demonstrativo de contribuição (receita líquida,
  // custo, margem, custo do prazo). Lê custo como DEFINER; só do founder: cap_custo_ler E has_role master
  // (cap_custo_ler sozinha admite employee estratégico). Prova: db/test-venda-contribuicao.sh (A-GATE).
  'public.venda_contribuicao': {
    sensitive: true,
    requiredGate: { allOf: [{ call: 'cap_custo_ler' }, { call: 'has_role', roles: ['master'] }] },
    motivo: 'contribuição por cliente/pedido/SKU: custo, margem e custo do prazo — só o master',
  },
  'public.raio_x_decidir': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_custo_ler' }] },
    motivo: 'decisão do Raio-X: foto de custo (saldo×cmc) + tirar/restaurar o SKU no motor de compras',
  },
  // 2026-10-31 — coorte do Top 61 do Raio-X: grava uma vez por empresa o valor (saldo×cmc) lido de
  // inventory_position como DEFINER. Mesmo gate de custo do raio_x_decidir.
  'public.raio_x_congelar_coorte': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_custo_ler' }] },
    motivo: 'congelamento da coorte do Top 61 do Raio-X: foto de custo (saldo×cmc) por SKU',
  },
  // 2026-10-31 — plano de execução do Raio-X (pacote 2): piso/canal, responsável, prazo e executado
  // sobre a decisão existente. Grava em raio_x_decisao (custo) como DEFINER; mesmo gate do raio_x_decidir.
  'public.raio_x_planejar': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_custo_ler' }] },
    motivo: 'plano de execução da decisão do Raio-X (preço piso, canal, responsável, prazo, executado)',
  },
  // 2026-11-01 — veredito "inequívoco" do Raio-X (20261101190000): nasceu INVOKER e dava 403 em prod (chama o helper
  // interno _fin_estoque_classe, fechado para authenticated); virou DEFINER com o mesmo gate de custo do raio_x_decidir.
  'public.raio_x_inequivoco': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_custo_ler' }] },
    motivo: 'veredito "liquidar só o inequívoco" do Raio-X (cobertura, entradas, qtd liquidável por SKU)',
  },
  // 2026-11-01 — "segurar compra" escreve no motor (Frente C PME/PMR, migration 20261101090000). Lê
  // inventory_position (saldo×cmc) e fornecedor como DEFINER para a foto da decisão e a coorte; o lote em massa
  // (envelope, sessão direta sem JWT) passa pelo mesmo corpo. Gate = cap_compras_ler (leituras) /
  // cap_compras_escrever (writers, master-only). Prova de papel: db/test-compra-suspensa-motor.sh R2.
  'public.reposicao_compra_suspensa_candidatos': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'coorte "cobertura ≥ N dias" com saldo×cmc e fornecedor por SKU (lote do segurar compra)',
  },
  // 2026-11 — card "Varredura do portal" em Gerir pedidos: pendências do cron, importados e importados sem PO.
  'public.sayerlack_painel_portal': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'pedidos do portal Sayerlack importados (protocolo, PO, valor) e falhas da varredura — leitura de compras',
  },
  'public.reposicao_compra_suspensa_listar': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'suspensões ativas com foto e situação ao vivo (saldo×cmc, fornecedor, compra evitada)',
  },
  'public.reposicao_compra_suspender': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_escrever' }] },
    motivo: 'o ÚNICO writer de reposicao_compra_suspensa: grava a foto (saldo×cmc) e conta pedidos pendentes do SKU',
  },
  // 2026-10-18 — giro de estoque por SKU (aba Ciclo, frente 3). Mesmo gate de custo do
  // fin_estimar_estoque_omie que ela substitui no engine/diálogo (service_role OU cap_custo_ler).
  'public.fin_estoque_giro_valor': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_custo_ler' }] },
    motivo: 'estoque de giro a custo (Σ saldo×cmc por classe SPED) — base do PME do fin-cashflow-engine',
  },
  // Master-only via `PERFORM _fin_ciclo_gate_master()` (o helper RAISE por dentro — forma que
  // blocksOnCall não enxerga); o bloqueio verificável no corpo é o da empresa, logo em seguida.
  'public.fin_ciclo_giro_sku': {
    sensitive: true,
    requiredGate: { allOf: [{ call: 'fin_user_can_access' }] },
    motivo: 'giro por SKU a custo (saldo×cmc, candidatos a liquidar/segurar compra) — aba Ciclo, master-only',
  },
  // 2026-08-15 — a alternativa `pode_ver_carteira_completa` SAIU do anyOf destas duas. Dívida de
  // contrato medida no PR #1751 (§8.1 de docs/historico/sentinela-authz-controle-nao-mencao.md) e
  // reconfirmada por psql-ro no corpo VIVO: em prod nenhuma das duas a CHAMA (na
  // get_defasagem_cliente ela sobrou só como MENÇÃO em comentário) — o E2/FU4 trocou o `v_pode_num`
  // delas para `private.cap_custo_ler`. Quem bloqueia, no repo E em prod, é `has_role(employee|master)`.
  // E ela nunca foi bloqueio AQUI: no corpo ela é `v_pode_num := pode_ver_carteira_completa(…)`,
  // mascaramento de campo — a forma que o §LIMITE abaixo diz não ser expressável em requiredGate.
  // Listá-la no anyOf afirmava um caminho de bloqueio alternativo inexistente: como `anyOf` fecha na
  // primeira cláusula que BLOQUEIA, ela nunca era avaliada, e no único cenário em que importaria (se
  // has_role sumisse) cairia em `weak` e falharia igual. Contrato enxuto > contrato que descreve o
  // que não existe. Nenhum buraco foi aberto nem fechado aqui: o gate efetivo é o mesmo de antes.
  // 2026-09-06 — a porta ÚNICA do cancelamento pós-disparo (migration 20260906152235). É
  // SECURITY DEFINER por DESENHO, e não por descuido: ela grava a trilha
  // `reposicao_cancelamento_pos_disparo_audit`, que é inforjável justamente porque
  // `authenticated` NÃO tem INSERT nela (RLS sem policy de escrita + REVOKE nominal). Uma versão
  // INVOKER não conseguiria auditar, e sem trilha a correção não deve acontecer.
  // O gate de entrada é o mesmo dos vizinhos — staff decide cancelamento —, e o COALESCE em volta
  // dele é o que impede o fail-OPEN de `NOT NULL` ser NULL.
  // 5.2 fatia 2 (2026-11-09): "aceitar o portal" — reescreve itens/custo/condição do pedido sem PO a partir da
  // leitura da divergência aberta e solta o gate do claim. SECURITY DEFINER por desenho: escreve pela porta única
  // `sayerlack_conferir_portal` (fechada para authenticated) e grava a trilha em acoes_execucoes. Staff decide.
  // Botão "Copiar senha do portal" (20261120160000): devolve a senha ATIVA do portal Sayerlack (Vault) e audita
  // quem leu. Só o master. Prova: db/test-sayerlack-senha-portal.sh (K1-K8, sabotagem gate_master_aberto).
  'public.sayerlack_senha_portal_copiar': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['master'] }] },
    motivo: 'senha ativa do portal Sayerlack (Vault) para o master colar no Chrome — leitura auditada em sayerlack_senha_portal_leituras',
  },
  'public.sayerlack_aceitar_portal': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'aceitar o pedido alterado no portal Sayerlack: reescreve itens, custo (prova do IPI) e condição do pedido sem PO e re-libera o disparo — trilha antes/depois',
  },
  'public.corrigir_cancelamento_pos_disparo': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'porta única do cancelamento de compra JÁ DISPARADA (o PO existe no Omie) — exige evidência e grava trilha; DEFINER porque a trilha é inforjável por authenticated',
  },
  'public.get_preco_cockpit': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'cockpit de preços — bloqueia staff (employee|master); o numérico é mascarado por cap_custo_ler, fora do alcance do requiredGate',
  },
  'public.get_defasagem_cliente': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'defasagem de preço por cliente vs custo — mesmo gate de entrada; os absolutos são mascarados por cap_custo_ler',
  },
  // FU4-F fase 2 (2026-07-20): as duas continuam com gate de ENTRADA `has_role(employee|master)`
  // DE PROPÓSITO — a vendedora precisa do SINAL ("abaixo do piso"). O que mudou é interno: elas
  // pararam de emitir `cmc`/`aliquota_venda` e passaram a mascarar `piso_mc`/`piso_gap_pct` atrás
  // de `v_pode_num := private.cap_custo_ler(...)`, no padrão do get_preco_cockpit.
  //
  // ⚠️ LIMITE DESTE CHECK, declarado para quem vier depois: `requiredGate` só sabe verificar gate
  // em FORMA DE BLOQUEIO (`IF NOT gate() THEN RAISE`). Mascaramento de CAMPO não é expressável
  // aqui — pôr cap_custo_ler no requiredGate exigiria um RAISE e bloquearia a vendedora inteira,
  // matando a régua. A anti-regressão do mascaramento é o assert estrutural A4 da migration
  // 20260723150000 + db/test-authz-custo-fu4f-fase2-regua.sh (A10-A14). Mesma situação do
  // get_preco_cockpit, cujo `v_pode_num` também não aparece aqui.
  'public.get_regua_preco': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'régua de preço a partir do cmc; desde FU4-F/2 devolve SINAL (abaixo_piso) e mascara piso_mc por cap_custo_ler',
  },
  'public.get_regua_preco_customer360': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'régua de preço no customer 360 — repassa o pacote já mascarado da get_regua_preco',
  },
  // FU4-F fase 3 (#1520). Toca product_costs com privilégio, mas NÃO devolve custo: responde
  // só "este SKU tem margem > 0?" para os engines de recomendação filtrarem candidatos. O
  // ranqueamento ficou no cliente, por afinidade — nada que toque custo.
  //
  // Gate é `employee OR master`, NÃO cap_custo_ler, e isso é deliberado: a vendedora PRECISA
  // do conjunto (é o filtro da feature dela), e usar a capability de custo aqui a excluiria —
  // exatamente o "fechar e deixar degradar" que apagaria cross-sell e bundles (§5 do spec).
  // A capability continua governando o dado BRUTO, na policy de product_costs.
  //
  // ⚠️ LIMITE, no mesmo espírito do bloco acima: este check não expressa "quanto vaza pela
  // resposta". O resíduo aceito é 1 bit por SKU POR SNAPSHOT, acumulável no tempo — e ele NÃO
  // está fechado enquanto `omie_products.valor_unitario` (o limiar da comparação) for
  // escrevível por employee, o que hoje é o caso. Follow-up no corpo do #1520; a
  // anti-regressão desta função é db/test-authz-custo-fu4f-fase3-ranking.sh.
  'public.get_skus_margem_positiva': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'conjunto de SKUs vendáveis (margem > 0) p/ os engines filtrarem candidatos sem ler custo; sem parâmetro, para não virar oráculo ajustável',
  },
  // Writer do closed-loop da régua. Gate de ESCRITA próprio (`private.cap_regua_log_escrever`,
  // employee|master) — NUNCA cap_custo_ler: o §4.2 do spec de 2026-07-18 proíbe reusar a função de
  // leitura em escrita, e reusá-la deixaria estrategico/super_admin registrar em nome de outro
  // vendedor (bloqueador P1 do Codex na fase 1). Toca inventory_position.cmc porque apura o custo
  // do log NO SERVIDOR — o cliente não o recebe mais e não teria como informá-lo.
  'public.registrar_exibicao_regua': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_regua_log_escrever' }] },
    motivo: 'grava exibição da régua com piso_mc/cmc_usado apurados server-side; salesperson_id fixado em auth.uid()',
  },
  // Fecha o loop do log. Não toca custo (por isso a Parte B do check não a exigia), mas é SECDEF
  // que ESCREVE no log de custo — classificar torna o par writer/updater visível na auditoria em
  // vez de deixar metade dele fora do inventário. Gate de escrita + predicado de ownership
  // (`salesperson_id = auth.uid()` no UPDATE), para staff não fechar o outcome alheio.
  'public.registrar_aplicacao_regua': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_regua_log_escrever' }] },
    motivo: 'fecha o outcome da régua; só o vendedor DONO do registro (UPDATE filtra por auth.uid())',
  },
  'public.get_ultimos_precos_cliente': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'últimos preços praticados por cliente',
  },
  'public.melhoria_clientes_por_produto': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'clientes por produto (preço/volume 12m)',
  },
  // ATP fase 1 (2026-08-06, programa Cabreúva Pista B): as 4 RPCs de reserva de estoque leem
  // disponibilidade derivada de inventory_position (via private.atp_disponivel) e escrevem
  // estoque_reservas. Gate único private.cap_estoque_reservar = staff (employee/master) OU
  // service_role (engines/reconciliação fase 3). Custo (cmc) NUNCA atravessa o retorno.
  'public.atp_consultar': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_estoque_reservar' }] },
    motivo: 'disponibilidade ATP (saldo−reservas−segurança) p/ staff de venda — sem custo',
  },
  'public.reservar_estoque': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_estoque_reservar' }] },
    motivo: 'cria reserva de estoque (writer único de estoque_reservas)',
  },
  'public.liberar_reserva_checkout': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_estoque_reservar' }] },
    motivo: 'libera reservas ativas de um checkout (cancelamento/abandono)',
  },
  'public.expirar_reservas_vencidas': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_estoque_reservar' }] },
    motivo: 'higiene de reservas vencidas (cron da fase 3 via service_role)',
  },
  // 2026-08-14 — a RPC do card "pedido sem PO no Omie". SECDEF com GRANT EXECUTE a `authenticated`,
  // devolve protocolo do portal, fornecedor e a `resposta_canal` jsonb CRUA. Gate master-only
  // `private.cap_compras_ler` (FU4-G: "compras não é carteira" — o gate anterior,
  // `pode_ver_carteira_completa`, liberava o papel gerencial).
  //
  // ⚠️ POR QUE ESTAVA FORA — e a lição, que vale para toda RPC nova: a Parte B só EXIGE
  // classificação de SECDEF que toca o eixo custo/preço/estoque (SENSITIVE_* em
  // scripts/lib/authz-contract.ts). Esta não toca nenhum desses tokens; o que ela vaza é dado
  // COMERCIAL de compras. Ou seja: a cobertura automática não a alcançava, e sem esta entrada
  // nenhuma recriação futura era vigiada — a defesa era um bloco `DO $pos$` de regex que rodou
  // UMA vez, na própria migration 20260813195914, e não protege a PRÓXIMA (o FU4-G já reescreveu
  // esta função uma vez, por regexp_replace). Registrar aqui troca "uma vez" por "toda recriação",
  // via last-writer + fail-closed da Parte A.
  //
  // ⚠️ Registrá-la exigiu ANTES consertar `blocksOnCall`: a forma real
  // `(SELECT private.cap_compras_ler((SELECT auth.uid()))) IS NOT TRUE` era lida como gate
  // DECORATIVO (medido em 2026-08-14). O detector estava calibrado só na forma canônica — e é
  // por isso que o eixo nunca foi tentado. Detector cego não é ausência de risco.
  //
  // O limite desta entrada, declarado: ela prova que a CHAMADA governa um ramo alcançável que
  // levanta exceção. NÃO prova que a exceção acontece para quem deve — isso é asserção
  // EXECUTADA, em db/test-pos-candidatos-guard-temporal.sh (D1/D4 + falsificações N1/N2/N3).
  // 2026-09-06 — a RPC de aprovação virou SECURITY DEFINER no MESMO PR que fechou o P0-2 do
  // challenge Codex, e por isso passou a exigir classificação. A troca não é cosmética: com as
  // primitivas do selo fora do alcance de `authenticated`, alguém tem de poder executá-las, e a
  // escolha foi concentrar isso na ÚNICA porta — a RPC — em vez de espalhar GRANTs.
  // DEFINER bypassa a RLS de `pedido_compra_sugerido`, então o gate no corpo (`cap_compras_ler`)
  // não é decoração: é o que substitui a policy.
  // ⚠️ Vale só para o overload de 3 args. O de 2 args continua INVOKER de propósito — a
  // postcondição da 20260906151715 (outra sessão) exige `prosecdef=false` nele, e é a assinatura
  // que a UI velha chama. Os dois convivem porque o de 2 args é wrapper BEGIN ATOMIC do de 3.
  'public.aprovar_pedido_sugerido': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'aprova pedido de compra e sela os itens (money-path); DEFINER desde a M1 do selo, gate private.cap_compras_ler',
  },
  // 2026-12-27 — a aprovação que a tela chama. DEFINER porque aposenta o preço de condição vencida antes de comparar
  // (`reposicao_aposentar_preco_portal`, fechada para `authenticated`); o gate vem antes de qualquer leitura.
  'public.aprovar_pedido_conferido': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'confere os itens vistos na tela e aprova o pedido de compra (money-path); gate private.cap_compras_ler',
  },
  'public.aprovar_pedido_com_condicao': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'confere a condição de pagamento com o pedido travado e delega a aprovar_pedido_conferido (money-path); gate private.cap_compras_ler',
  },
  'public.aprovar_pedido_do_lote': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'recusa guardrail com o pedido travado e delega a aprovar_pedido_com_condicao (money-path); gate private.cap_compras_ler',
  },
  // 2026-09-06 — as duas primitivas do SELO DE APROVAÇÃO do pedido Sayerlack
  // (migration 20260906170000, spec docs/superpowers/specs/2026-09-05-selo-aprovacao-…).
  // SECDEF por DESENHO, não por conveniência: como INVOKER, um aprovador sem SELECT em
  // `sku_fornecedor_externo` veria 0 linhas de de-para e o pedido seria recusado por SA006
  // pela razão ERRADA (achado P0-1 do challenge Codex sobre o desenho). O gate explícito
  // `private.cap_compras_ler` substitui a RLS que o DEFINER bypassa.
  //
  // ⚠️ DÍVIDA DECLARADA, não esquecida: o challenge Codex sobre a M1 (P0-2) mostrou que o
  // `GRANT EXECUTE … TO authenticated` de `reposicao_selar_pedido` fura a autorização por
  // ESTADO planejada para a M2 — quem tem capacidade de compras pode selar direto e depois
  // flipar o status por UPDATE, e o trigger da M2 veria "selo bate com os itens" e aceitaria.
  // Quando isso for corrigido (revogar `authenticated`; a RPC pública de aprovação passa a
  // SECURITY DEFINER com gate próprio), esta entrada MUDA de AUTHZ_MANIFEST para
  // ACKNOWLEDGED_SENSITIVE — deixa de ser "alcançável com gate" e passa a ser "fechada por
  // privilégio". Enquanto o grant existir, o lugar honesto dela é AQUI.
  'public.reposicao_selar_pedido': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'sela a aprovação do pedido: lê fornecedor/de-para e grava o snapshot no item — money-path de compras (M1 do selo)',
  },
  'public.reposicao_conferir_envio': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'confere selo e de-para vivo antes do Browserless; devolve fornecedor/código do portal — money-path de compras (M1 do selo)',
  },
  'public.reposicao_pos_candidatos': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo:
      'detector de PO sumido — protocolo/fornecedor/jsonb cru p/ authenticated; master-only pelo FU4-G',
  },

  // ════════ eixo COMERCIAL DE COMPRAS — o follow-up 1 fechado (2026-08-14) ════════
  // A entrada acima entrou À MÃO justamente porque a Parte B não a alcançava. Este bloco fecha a
  // CLASSE: `SENSITIVE_*` ganhou `pedido_compra_sugerido`/`purchase_orders_tracking`/
  // `fornecedor_nome`/`portal_protocolo`, o que revelou 12 SECDEF sem classificação (`authz:check`
  // exit 1, 12 erros — medido antes de classificar, para provar que o eixo tem dente).
  //
  // Cada uma das 12 foi classificada por MEDIÇÃO em prod (psql-ro, 2026-08-14), nunca por leitura
  // do corpo: `has_function_privilege(<role>, <oid>, 'EXECUTE')` para `authenticated` E `anon`,
  // mais o `proacl` cru. Resultado: **2 são alcançáveis por `authenticated`** e entram AQUI, com o
  // gate que de fato têm; as outras 10 têm `auth=NAO, anon=NAO, svc=SIM` (ACL explícito, sem
  // `authenticated`) e fecham por PRIVILÉGIO → ACKNOWLEDGED_SENSITIVE, abaixo. `anon` não alcança
  // NENHUMA das 12.
  //
  // Antes de registrar, o detector foi rodado contra o corpo REAL de cada uma (lição §3 do
  // histórico: "um detector calibrado só na forma canônica não vigia o código que existe") —
  // `blocksOnCall` = true nas duas, então nenhuma entra aqui só para deixar o CI vermelho.
  // E o corpo do repo é byte-idêntico ao de prod nas duas (md5 do `prosrc` normalizado): não há
  // drift de apply manual escondido atrás desta entrada.

  // md5 a2ea61e7… (repo == prod). Gate FAIL-CLOSED também no uid NULL:
  //   `IF auth.uid() IS NULL OR NOT (has_role(employee) OR has_role(master)) THEN RAISE 42501`.
  // Escreve `promocao_campanha`/`promocao_item` (o `fornecedor_nome` que o detector pega é o
  // literal 'RENNER SAYERLACK S/A' da campanha) e fecha a sugestão de negociação.
  // 2026-12-23 — escrevem nos dados que o motor de compras lê (20261223190000). Prova: db/test-seg-insumos-compras.sh.
  'public.consolidar_demanda_sku': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_escrever' }] },
    motivo: 'troca de SKU: move a demanda do antigo para o novo e desliga o antigo no motor; só o master ou service_role',
  },
  'public.promover_candidato_primeira_compra': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_escrever' }] },
    motivo: 'liga um SKU na reposição automática (passa a gerar compra); só o master',
  },
  'public.converter_sugestao_em_campanha_flat': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_escrever' }] },
    motivo: 'converte sugestão de negociação em campanha de desconto flat — cria condição comercial com fornecedor; só o master (20261223190000)',
  },
  // md5 9ccb9dd5… (repo == prod). Divide um pedido de compra aprovado em pedidos-filho.
  // ⚠️ A FORMA do gate é diferente da irmã acima e o limite precisa ficar escrito:
  //   `IF auth.uid() IS NOT NULL THEN IF NOT (has_role(employee) OR has_role(master)) THEN RAISE`.
  // Com uid NULL o gate NÃO roda — idioma de compatibilidade com cron/service_role (mesma família
  // do `private.expirar_reservas_vencidas_job` comentado no fim deste manifesto). Aqui isso não
  // abre buraco de browser, e a razão é MEDIDA, não presumida: `anon` não tem EXECUTE (anon=NAO),
  // então o único caminho de uid NULL é service_role/postgres. Se um dia `anon` ganhar EXECUTE,
  // esta função vira anônima — o gate a deixaria passar. Quem conceder, reescreve o gate antes.
  'public.pedido_compra_split': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'has_role', roles: ['employee', 'master'] }] },
    motivo: 'divide pedido de compra aprovado em filhos (fornecedor/condição de pagamento herdados); staff-only quando há JWT',
  },
  // #2849 (migration 20261009194000): o cadastro de grupos WP (QT↔GL) era SECDEF viva aplicada FORA de
  // supabase/migrations/ (db/embalagem-auto-cadastro-wp.sql), por isso o check nunca a viu; a migration a recria
  // com o MESMO gate. Forma igual à de `pedido_compra_split` (uid NULL não roda o gate — cron), e o limite é o
  // mesmo, MEDIDO (psql-ro 2026-10-09): anon_exec=f, authenticated_exec=t. Se `anon` ganhar EXECUTE, reescreva o gate.
  'public.reposicao_sincronizar_embalagem_wp': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_escrever' }] },
    motivo: 'cadastra grupos de embalagem WP (fornecedor, fator, unidades Omie) que o motor de compra lê; só o master quando há JWT, cron passa (20261223190000)',
  },
  // md5 99ebc805… (repo == prod). RPC irmã do detector de PO, mesma migration 20260814000125.
  // Este é o **follow-up 2** do mesmo histórico, e ele NÃO foi revelado pela ampliação do eixo:
  // o corpo lê `reposicao_pedidos_compra_run` e não cita nenhum dos tokens novos. Está aqui por
  // registro MANUAL — a mesma rota pela qual a `reposicao_pos_candidatos` entrou, e a prova de
  // que ampliar o eixo reduz o ponto cego sem eliminá-lo. Gate idêntico ao da irmã, na forma
  // initplan `(SELECT gate(…)) IS NOT TRUE` que só passou a ser reconhecida com `unwrapSelectScalar`.
  'public.reposicao_pos_marcador': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'marcador de frescor do detector de PO (run_id/seq/finalizado_em) p/ authenticated; master-only pelo mesmo cap_compras_ler da irmã',
  },
  // Fila "PO a baixar no Omie" (spec baixa-pedido-compra §19): lê espelho de POs (fornecedor/NF) + conjunto
  // observado pelo motor + sombra da associação. Mesmo gate initplan das irmãs acima.
  'public.reposicao_po_a_baixar': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'fila PO a baixar — fornecedor/NF/POs sugeridos p/ authenticated; mesmo cap_compras_ler das irmãs do detector de PO',
  },
  // Entrega A da fila (20261120100000): a v2 (= v1 + pares item a item da sombra, proposta_versao, decisão vigente) e
  // o writer ÚNICO da declaração da equipe (sensor). A de decisão nega uid NULL (cron não decide), ≠ da leitura.
  'public.reposicao_po_a_baixar_v2': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'fila PO a baixar v2 — fornecedor/NF/POs/pares item a item p/ authenticated; mesmo cap_compras_ler da v1',
  },
  'public.reposicao_po_a_baixar_registrar_decisao': {
    sensitive: true,
    requiredGate: { anyOf: [{ call: 'cap_compras_ler' }] },
    motivo: 'grava a declaração da equipe (associei/encerrei/parcial/não se aplica) no ledger do sensor; cap_compras_ler e uid obrigatório',
  },
  // ⚠️ ATP fase 1.1 (migration 20260806225052): existe uma 5ª função que ESCREVE em
  // estoque_reservas e NÃO tem gate — `private.expirar_reservas_vencidas_job()`. É
  // DE PROPÓSITO e não é furo: pg_cron nativo roda SEM JWT, então auth.role() e
  // auth.uid() são NULL e cap_estoque_reservar devolve false — com o gate, a higiene
  // era INAGENDÁVEL (42501; medido em prod antes do fix). A defesa dela não é gate de
  // papel, é PRIVILÉGIO: vive em `private`, com REVOKE de PUBLIC/anon/authenticated,
  // então só o owner (postgres, que é quem o pg_cron usa) a executa. A RPC pública
  // acima segue gateada e agora apenas DELEGA nela — 1 writer da lógica. Não entra no
  // manifesto porque o manifesto cataloga superfície ALCANÇÁVEL por anon/authenticated,
  // e esta não é; se um dia ganhar GRANT para authenticated, ela PRECISA de gate.
};

/**
 * SECDEF que tocam dado sensível mas NÃO precisam de gate customer-facing — baseline 2026-07-09.
 * Cada entrada é uma decisão consciente: a função não é executável por `authenticated` (só
 * service_role/cron/staff-internal) OU o "toque" é falso-positivo do parser (menção em string
 * já mascarada / coluna homônima). Justificativa por linha. Semeado a partir do inventário PROD
 * (psql-ro: 20 SECDEF tocam sensível, 8 expostas a authenticated = o AUTHZ_MANIFEST acima).
 * v2: auditar cada uma individualmente e cruzar com os grants reais.
 */
export const ACKNOWLEDGED_SENSITIVE = new Set<string>([
  // Meta por potencial (2026-11-20, migration 20261120230000): helper que lê unit_price para o valor da estreia de
  // família. Chamada SÓ por _meta_potencial_calcular ← _meta_potencial_mes_em ← meta_potencial_mes (gate master).
  // Fecha por PRIVILÉGIO: REVOKE de PUBLIC, anon e authenticated, medido em prod via has_function_privilege
  // (anon=f, authenticated=f em 2026-11-20); prova em db/test-meta-potencial.sh (ACL).
  'public._meta_potencial_estreias',
  // Lote mínimo Sayerlack Fase 2a (2026-11-20, migration 20261120190000): trilha do e-mail ao CRS. Chamadas SÓ pelas
  // edges enviar-pedido-portal-sayerlack (autorizar) e email-crs-ajuste-lote (reservar/confirmar/falhou), ambas
  // service_role. Fecha por PRIVILÉGIO: REVOKE de PUBLIC, anon e authenticated + postcondição B3 que ABORTA se
  // anon/authenticated executarem; prova no harness db/test-lote-minimo-email-crs.sh (G1 + sabotagem authenticated_executa).
  'public.ajuste_lote_email_autorizar',
  'public.ajuste_lote_email_reservar',
  'public.ajuste_lote_email_confirmar',
  'public.ajuste_lote_email_falhou',
  // Rotação da senha do portal Sayerlack (2026-11-20, migration 20261120130000): `promover` reenfileira os pedidos
  // parados só pela senha (CAS em pedido_compra_sugerido, só sem portal_protocolo). Chamada SÓ pela edge
  // sayerlack-rotacionar-senha (service_role). Fecha por PRIVILÉGIO: REVOKE de PUBLIC, anon e authenticated e
  // postcondição A3 que ABORTA se anon/authenticated executarem; prova no harness db/test-sayerlack-senha-portal.sh.
  'public.sayerlack_senha_portal_promover',
  // "Segurar compra" (2026-11-01, migration 20261101090000): foto interna (saldo×cmc, fornecedor, cobertura)
  // chamada SÓ pelas RPCs gateadas acima e pelo envelope como postgres. NÃO é exposta ao app: fecha por
  // PRIVILÉGIO — `REVOKE ALL … FROM PUBLIC, anon, authenticated` na migration e postcondição que ABORTA se
  // anon/authenticated executarem; prova no harness (`authenticated NAO executa a foto interna`). Se um dia
  // ganhar GRANT para authenticated, PRECISA de gate e sai daqui.
  'public._reposicao_compra_foto',
  // Fila "PO a baixar no Omie" — writer ÚNICO dos episódios do sensor (2026-11-18, migration 20261120100000). Lê o
  // espelho de POs (fornecedor/NF) pela lógica da fila e grava `reposicao_po_a_baixar_episodio`. NÃO é exposta ao
  // app: só o pg_cron (`reposicao-po-a-baixar-episodios`, como postgres) e a RPC gateada
  // `reposicao_po_a_baixar_registrar_decisao` a chamam. Fecha por PRIVILÉGIO — `REVOKE ALL … FROM PUBLIC, anon,
  // authenticated` + postcondição que ABORTA se anon/authenticated executarem + prova E5 em
  // db/test-reposicao-po-a-baixar-decisao.sh (sabotagem `pc_writer_publico`). Ganhou GRANT? Precisa de gate e sai daqui.
  'private.reposicao_po_a_baixar_registrar_episodios',
  // Venda por cliente — job de desfecho (2026-10-20, migration 20261020174221). Lê
  // `order_items.unit_price`/`desconto_valor` para decidir se a sugestão `tipo=preco` bateu o alvo
  // e somar `valor_realizado`, mas NÃO é customer-facing: só o cron (`venda-fechar-desfechos`,
  // pg_cron como postgres) e service_role a chamam. Fecha por PRIVILÉGIO — `REVOKE ALL ... FROM
  // PUBLIC, anon, authenticated` na migration, postcondição A3 e prova T9/T9b em
  // db/test-venda-espinha.sh; medido em prod 2026-10-20: anon/authenticated/public = false.
  // Se um dia ganhar GRANT para authenticated, PRECISA de gate de papel e sai daqui.
  'public.venda_fechar_desfechos',
  // Invariante do agregado pedido de venda (2026-09-07, #2363 — migration 20260907220000).
  // Lê `order_items.unit_price` para comparar os dois espelhos do pedido (jsonb x relacional),
  // mas NÃO é customer-facing e NÃO projeta dado: RETURNS void, só levanta 23514. Quem a invoca
  // é o executor de CONSTRAINT TRIGGER, que não reavalia EXECUTE do chamador a cada disparo —
  // por isso fecha por PRIVILÉGIO com `REVOKE ALL ... FROM PUBLIC, anon, authenticated` na
  // própria migration, e a postcondição do apply ABORTA medindo has_function_privilege nos 9
  // pares role/funcao (não declara: mede). Assert espelho no harness: B7 de
  // db/test-pedido-venda-coerencia.sh.
  'public.pedido_venda_exigir_coerencia',
  'public.pedido_venda_coerencia_cab',
  'public.pedido_venda_coerencia_lin',
  // Backfill do desconto de item (2026-09-08, migration 20260908220625). Lê e escreve
  // `order_items` — inclusive `unit_price`, que ela usa como PRECONDIÇÃO (`IS NOT DISTINCT FROM`)
  // para recusar linha cuja base econômica mudou desde a leitura que montou o plano. Não é
  // customer-facing e não projeta dado: devolve só contagens (pedidas/aplicadas/recusadas).
  // Fecha por PRIVILÉGIO — `REVOKE ALL` de PUBLIC, anon e authenticated na própria migration, com
  // `GRANT EXECUTE` só a service_role, e a postcondição do apply ABORTA medindo
  // `has_function_privilege` nas quatro pontas (não declara: mede). O gate de quem chama está na
  // FRONTEIRA, no `authorizeCronOrStaff` da edge `omie-desconto-backfill`. Asserts espelho: G1-G4
  // de db/test-desconto-backfill-aplicar.sh.
  'public.desconto_backfill_aplicar',
  // ATP fase 1 (2026-08-06): cálculo interno disponivel = saldo−reservas−segurança. Lê
  // inventory_position mas NÃO é executável por authenticated/anon (REVOKE ALL na própria
  // migration; GRANT só service_role) — chamada exclusivamente pelas 4 RPCs gateadas acima.
  'private.atp_disponivel',
  // Giro de corante, corretiva pré-piloto (2026-12-06): régua interna do motor. Lê
  // sku_parametros.fornecedor_nome só para testar presença (devolve o MOTIVO da recusa, texto fixo,
  // nunca o dado). Fecha por PRIVILÉGIO: `REVOKE ALL` de PUBLIC, anon, authenticated e service_role
  // na própria migration, e a PÓS-3 ABORTA medindo `has_function_privilege`. Só o `ligar` e o
  // `alertar` (SECDEF, do mesmo dono) a chamam. Asserts: L.legado_*_TP005, L.alerta_fora_da_decisao.
  'public.tint_politica_wp_fora_da_decisao',
  // Baseline 2026-07-09: as 7 SECDEF abaixo tocam custo/preço/estoque mas NÃO são executáveis por
  // authenticated nem anon (confirmado psql-ro: auth_exec=f, anon_exec=f) — service_role/cron/
  // trigger/interno, não customer-facing. Vazamento customer-facing exige EXECUTE p/ authenticated.
  'public._data_health_compute', // cômputo de saúde de dados (cron/service_role)
  'public.tint_promote_sync_run', // sync tintométrico → promoção (service_role)
  'public.tint_calc_preco_final', // cálculo de preço tint, chamado pelo sync (interno)
  'public.tint_recalc_preco_oficial', // recálculo de preço oficial tint (interno)
  'public.aplicar_snapshot_pendente', // aplica snapshot de reposição (cron/service_role)
  'public.cmc_ledger_capture', // captura no ledger de cmc (trigger/service_role)
  'public.reposicao_cold_start_parametros', // parâmetros cold-start da reposição (interno)
  // 2026-07-21 (#1495): margem bruta por cliente p/ o health score do farmer. Lê product_costs, mas
  // a própria migration a fecha por PRIVILÉGIO — REVOKE ALL de PUBLIC/anon/authenticated + GRANT
  // EXECUTE só a service_role (a edge calculate-scores, via cron). Só a margem AGREGADA por cliente
  // atravessa; o custo unitário não sai do banco. Mesmo perfil da irmã get_customer_sales_summary
  // (confirmado psql-ro: auth_exec=f, anon_exec=f, svc_exec=t). Reconfirmar após o apply em prod.
  'public.get_customer_margin_summary',

  // 2026-07-21 — helper COMPARTILHADO de margem por cliente (PR #1519). Fecha por PRIVILÉGIO,
  // não por gate no corpo, e é por isso que entra aqui e não no AUTHZ_MANIFEST:
  //   · o REVOKE é o que fecha: de PUBLIC + anon + authenticated (função nova nasce com
  //     proacl NULL = EXECUTE implícito a PUBLIC, e o default privilege do Supabase concede às
  //     roles nomeadas — revogar dos dois jeitos), GRANT só a service_role;
  //   · `private` fecha a rota HTTP (o PostgREST só publica os schemas configurados), mas
  //     ⚠️ NÃO é barreira de EXECUTE: medido em prod, `private` concede USAGE a authenticated E
  //     anon (`nspacl = {…,authenticated=U/postgres,anon=U/postgres,…}`). Quem depender do schema
  //     como se fosse trava está enganado — é o REVOKE, e só ele;
  //   · os consumidores é que carregam o gate: `get_carteira_margem_faixa` (FU4-F fase 3) aplica
  //     cap_custo_ler na PROJEÇÃO do número e cap_carteira_ler/carteira_visivel_para no ESCOPO;
  //     `get_customer_margin_summary` (#1495, acima) passa a DERIVAR deste helper em vez de ter
  //     cálculo próprio — as duas discordavam em 28,5% dos clientes na faixa.
  // Provado em db/test-margem-cliente-helper-compartilhado.sh (L1-L5): anon/authenticated/PUBLIC
  // com has_function_privilege=f, service_role=t, e a função residindo em `private`.
  'private.margem_cliente_agregada',

  // 2026-11-12 — Venda por cliente, rodada 2, entrega 3: o MOTOR da contribuição (custo × receita × prazo
  // por linha) mora em `private`, sem gate de JWT por desenho (roda na pós-condição, sem sessão). Quem fecha
  // é o REVOKE (PUBLIC, anon, authenticated) e a única porta é `public.venda_contribuicao` (cap_custo_ler +
  // master). Provado em db/test-venda-contribuicao.sh (AACL) e na pós-condição POS 2.
  'private.venda_contribuicao_linhas',

  // 2026-07-22 — FU4-F fase 3. TERCEIRA CATEGORIA (gate de FILTRO/PROJEÇÃO; ver cabeçalho).
  // ⚠️ O parser não a flagou sozinha: o corpo não cita `product_costs`/`cost_price`, porque ela
  // deriva de `private.margem_cliente_agregada()`. É um PONTO CEGO do detector — função
  // cost-derived VIA HELPER passa despercebida —, então está aqui por registro manual, não por
  // varredura. Ela É sensível (margem por cliente ⇒ custo agregado) e É executável por
  // `authenticated` (o vendedor no browser). O gate é duplo e nenhum dos dois é RAISE:
  //   · ESCOPO (quais linhas): `WHERE v_cap_todo OR carteira_visivel_para(cid, uid)` — espelha a
  //     policy `fcs_select_carteira` de farmer_client_scores; sem carteira ⇒ zero linhas;
  //   · PROJEÇÃO (qual campo): `CASE WHEN v_pode_num THEN b.pct END` — sem `cap_custo_ler` o
  //     NÚMERO vem NULL, mas a FAIXA e o `g` saem sempre ("o número fecha, o sinal fica").
  // Ambos provados em db/test-fu4f-fase3-carteira-margem-faixa.sh (32 asserts): E1-E5b
  // (escopo), F1-F5 (projeção), G1-G4 (classificação), H1-H5 (a régua populacional e o `g`
  // NULL≠0), I1-I4 (ACL). Fail-closed sem `auth.uid()` em E5/E5b.
  // As falsificações K1-K5 sabotam a migration por `sed` cirúrgico e exigem o VERMELHO do
  // assert que cada uma mira — K1 o fail-closed (E5b), K2 o CASE de projeção (F2), K3 a régua
  // populacional (H1), K4 o WHERE de escopo (E1), K5 o `g` NULL virando 0 (H5); K6 é o canário
  // que prova que a migration íntegra voltou. `sed` que não casa nada FALHA o harness, em vez
  // de deixá-lo verde com uma sabotagem que nunca aconteceu.
  //
  // 2026-08-13 — fase 3b: o gate de PROJEÇÃO só vale se o LIMIAR não for escrevível por quem ele
  // barra. `v_piso`/`v_meta` vêm de `public.farmer_algorithm_config` (keys `margem_faixa_*`), e
  // essa tabela era escrita por QUALQUER staff (policy FOR ALL master OR employee + DML de
  // `authenticated`): mover o piso e reler a FAIXA é uma comparação por chamada, e ~13 delas
  // reconstroem a margem por busca binária — o número saía pelo canal lateral que o `CASE WHEN
  // v_pode_num` fechava. Corrigido por 3 policies RESTRICTIVE (INSERT/UPDATE/DELETE) em
  // `farmer_algorithm_config` gateadas pelo MESMO `private.cap_custo_ler` — quem já lê o número
  // não ganha nada movendo o limiar, então esse é o corte exato (e não `has_role(master)`, que
  // criaria um segundo eixo de autorização divergente deste). O SELECT fica aberto de propósito.
  // ⚠️ Lição transferível: um gate de PROJEÇÃO é derrotado por qualquer entrada ESCREVÍVEL que
  // mude o veredito exposto. Ao fechar um número atrás de um cap, feche também os PARÂMETROS que
  // decidem o sinal que continua saindo.
  // ⚠️ TRUNCATE não passa por RLS — policy nenhuma o vê. `authenticated` o tinha nesta tabela
  // (o `D` do `arwdDxtm` default do Supabase), e truncar apagaria os limiares devolvendo a RPC
  // ao COALESCE default: as 3 policies viravam decoração sem serem violadas. Revogado por NOME
  // na mesma migration. Ao fechar escrita por RLS, cheque TRUNCATE — a RLS não o cobre.
  // (Não era alcançável pelo browser: o PostgREST não tem verbo de TRUNCATE.)
  // Provado em db/test-farmer-config-limiar-faixa.sh (22 asserts): aplica a RPC real do #1543,
  // exerce o ataque ponta-a-ponta (M3) e traz a CONTRAPROVA (M2 — o master move o limiar e a
  // faixa VIRA amarelo), sem a qual M3 passaria por vacuidade. 4 sabotagens exigem o vermelho
  // exato, incluindo "UPDATE sem USING" (S2), que prova que o USING não é decorativo: só com
  // WITH CHECK, `SET key='outra' WHERE key='margem_faixa_piso_pct'` some com a key protegida e
  // devolve o limiar ao default.
  //
  // 2026-08-13 — fase 3c: `motivo` entra no gate de PROJEÇÃO, junto de `margem_pct`. A revisão
  // adversarial do #1723 (Codex gpt-5.6-sol) achou um vazamento de LEITURA pior que o oráculo de
  // ESCRITA que a fase 3b fechou — este não precisa escrever nada e resolve numa ÚNICA resposta.
  // Mecanismo: `g` é AFIM na margem (`margem_pct = A + B*g`, A=100*p10, B=100*max(p90-p10,0.01)),
  // e `motivo` dava as duas ÂNCORAS ABSOLUTAS que faltavam ('abaixo_do_piso' ⇒ margem<30,
  // 'abaixo_da_meta' ⇒ 30≤margem<50). Tomando o MAIOR `g` de cada motivo, o atacante resolve
  // B=(50-30)/(g50-g30) e A=30-B*g30 e inverte a carteira inteira.
  // MEDIDO em prod (read-only, 2026-08-13): A_est=29,4560 vs 29,4260 real (erro 0,03 pp) e
  // B_est=45,7780 vs 45,7780 (erro ZERO); 859 dos 1.075 clientes com margem reconstruídos com
  // erro MÁXIMO de 0,03 pp. Não era risco teórico.
  // ⚠️ Lição transferível (irmã da fase 3b): lá o gate de projeção caía por uma entrada
  // ESCREVÍVEL; aqui cai por um rótulo LEGÍVEL que ancora a escala. Um campo derivado que é
  // transformação MONÓTONA do número protegido só resiste enquanto ninguém publicar dois pontos
  // conhecidos da curva — e um vocabulário categórico com limiares FIXOS é exatamente isso.
  // Ao gatear um número, enumere o que mais na MESMA resposta permite reconstruí-lo.
  // ⚠️ O que NÃO foi feito, e por quê: `g` continua saindo sem gate. Gateá-lo fecharia o eixo,
  // mas `calcularHealthScore` renormaliza os pesos com `g` null, então o score de quem não tem
  // cap MUDARIA — produto embutido em entrega de autorização (o que o #1543 evitou). O custo foi
  // MEDIDO antes de descartar (harness `scripts/impacto-gate-g.ts`): 640 visões de cliente
  // mudariam de score nos 2 farmers sem cap (Δ médio 5,88/6,02; máx 14,5), 91 mudariam de classe,
  // AGENDA idêntica. Decisão do founder (2026-08-13): fechar a âncora, preservar o score.
  // ⚠️ Limite honesto da defesa: ela depende de `p10 > 0` (hoje 29,43%). A fronteira 'vermelho'
  // (margem<0) só não é 2ª âncora porque está SATURADA (todo pct<p10 tem g=0). Se a população
  // ganhar margem negativa relevante, p10 cai e aquela fronteira devolve a âncora sozinha. E a
  // ORDENAÇÃO por margem segue exposta por construção. Quem mexer na régua revisita isto.
  // Provado em db/test-carteira-margem-faixa-motivo-gate.sh (24 asserts): A1-A4 (com cap nada
  // regride), B1-B3 (sem cap a âncora some), C1-C3 (faixa e `g` PRESERVADOS — a prova de que não
  // houve mudança de produto), D1-D5 (escopo/ACL/idempotência), E1-E3 (a calibração não fecha, e
  // o master legítimo AINDA calibra — sem E3 os E1/E2 passariam por vacuidade). Falsificações
  // K1-K3 exigem o vermelho exato (K2 sabota gateando `g`, que é o assert que protege o produto)
  // e K4/K4b são o canário do restore.
  'public.get_carteira_margem_faixa',

  // ══════ eixo COMERCIAL DE COMPRAS — as 10 que fecham por PRIVILÉGIO (2026-08-14) ══════
  // Reveladas pela ampliação de `SENSITIVE_*` (follow-up 1 do #1729). TODAS medidas em prod no
  // mesmo run (psql-ro, `has_function_privilege` + `proacl` cru):
  //   `auth=NAO · anon=NAO · svc=SIM`, ACL explícito `postgres=X # service_role=X # sandbox_exec=X`
  // — isto é, o EXECUTE de `authenticated` não está lá, e não está por omissão: nenhuma delas tem
  // `proacl` NULL (que valeria EXECUTE implícito a PUBLIC). Elas fecham como a `private.atp_disponivel`
  // do topo desta lista: por privilégio, não por gate no corpo. Por isso ACK e não AUTHZ_MANIFEST —
  // pôr gate de papel numa função de cron/edge a tornaria INAGENDÁVEL (pg_cron roda sem JWT ⇒
  // auth.uid() NULL ⇒ has_role false), que é a armadilha já documentada no fim do AUTHZ_MANIFEST.
  //
  // O consumidor de cada uma também foi verificado (cron.job / pg_trigger / grep nas edges), porque
  // "não é executável por authenticated" responde QUEM não chama, e a justificativa precisa dizer
  // quem CHAMA:
  'public.detectar_skus_sem_grupo', // self-heal de SKU sem grupo — cron `detectar-outliers-diario`
  'public.reposicao_alerta_pedido_minimo_tick', // tick do alerta de pedido mínimo — cron `reposicao-alerta-pedido-minimo`
  'public.sayerlack_retry_orfaos', // retry de envios órfãos ao portal — cron `sayerlack-retry-orfaos`
  'public.reposicao_pedido_auto_aprovavel', // veredito de auto-aprovação; chamada SÓ pelo tick acima (medido em pg_proc.prosrc), nunca direto
  'public.reposicao_aplicar_depara_sayerlack_auto', // de-para automático do boletim Sayerlack — edge `reposicao-depara-sayerlack-auto` (cron → edge, service_role)
  'public.envio_portal_lock_candidatos', // lock dos candidatos a envio — edge `enviar-pedido-portal-sayerlack`
  'public.sayerlack_importar_pedido_portal', // importa pedido digitado direto no portal (pedido+itens+custo tudo-ou-nada) — edge `sayerlack-importar-pedido-portal`, service_role
  'public.sayerlack_aplicar_condicao_portal', // condição REAL do portal no pedido do app antes do PO (D-1) — edge `enviar-pedido-portal-sayerlack`, service_role; REVOKE PUBLIC/anon/authenticated
  'public.sayerlack_conferir_portal', // 5.2: pedido do app × leitura do portal; escritor único do retrato/divergência/gate do claim — edge `sayerlack-importar-pedido-portal` e a RPC de importar, service_role; REVOKE PUBLIC/anon/authenticated
  'public.sayerlack__portal_leitura_conteudo', // 5.2 fatia 2: conteúdo comparável de uma leitura do portal — só a porta `sayerlack_conferir_portal` usa; REVOKE PUBLIC/anon/authenticated
  'public.sayerlack_aplicar_custo_portal', // custo do portal em 1 transação (CAS omie IS NULL + itens tudo-ou-nada) — edge `enviar-pedido-portal-sayerlack`, service_role
  'public.envio_portal_claim_ids', // claim por lista positiva de ids — edges `disparar-pedidos-aprovados` e `enviar-pedido-portal-sayerlack`
  'public.iniciar_envio_portal_pre_claim', // pré-claim antes do disparo — edge `disparar-pedidos-aprovados`
  'public.reposicao_encerrar_recusas_definitivas', // encerra recusa definitiva do portal após 3 dias (#3169) — cron `reposicao-encerrar-recusas-definitivas`; REVOKE PUBLIC/anon/authenticated + postcondição has_function_privilege na migration 20261011150000
  'public.reposicao_regrupar_por_recusa_portal', // regrupo Sayerlack por Prz Ent (#4505): corrige sku_grupo_producao e cancela o pedido recusado (fail-closed) — edge `enviar-pedido-portal-sayerlack` v1.16, service_role; ACL por allowlist + postcondição aclexplode (20261120100000)
  'public.reposicao_persistir_qtde_inteira', // arredonda/persiste qtde inteira do pedido — edge `disparar-pedidos-aprovados`
  'public.reposicao_claim_disparo', // claim antes do IncluirPedCompra (Cenário B do TOCTOU) — edge `disparar-pedidos-aprovados`, service_role
  'public.sayerlack__incidente_pelo_pedido', // trigger da 5.4 (RETURNS trigger): abre/fecha o incidente de cancelado com PO no estado do pedido; REVOKE PUBLIC/anon/authenticated (20261110120000)
  'public.sayerlack__resolver_incidente_por_encerrado', // fecha incidente po_no_app cujo PO está na publicação de encerrados fresca+habilitada (resolucao encerrado_omie) — só pelos 2 triggers abaixo; REVOKE PUBLIC/anon/authenticated (20261220161500)
  'public.sayerlack__incidente_fecha_pela_publicacao', // trigger (RETURNS trigger) na publicação de encerrados: chama o resolvedor, fail-open; REVOKE PUBLIC/anon/authenticated (20261220161500)
  'public.sayerlack__incidente_fecha_na_abertura', // trigger (RETURNS trigger) na abertura do incidente: PO já encerrado fecha na hora, fail-open; REVOKE PUBLIC/anon/authenticated (20261220161500)
  'public.reposicao__condicao_padrao_do_fornecedor', // trigger (RETURNS trigger) no INSERT do pedido sugerido: lê fornecedor_nome para aplicar a condição padrão; REVOKE PUBLIC/anon/authenticated, medido em prod em 2026-12-27 (20261227200000)
  'public.sayerlack__incidente_pelo_espelho', // trigger da 5.4 no espelho (RETURNS trigger): PO que aparece depois de um encerramento da 5.3 vira incidente; fail-open para o sync; REVOKE PUBLIC/anon/authenticated (20261110120000)
  'public.sayerlack_cobertura_situacao_portal', // cobertura da 5.4 (pedidos com PO não faturado) — edge `sayerlack-varrer-pedidos-portal` e o compute do data_health, service_role; REVOKE PUBLIC/anon/authenticated (20261110120000)
  // Observação do conjunto aberto (PR0 da baixa de PO, migration 20261005131331): lê
  // `sku_estoque_atual.estoque_pendente_entrada` só para CONFERIR, na mesma transação, que o pendente
  // gravado bate com o que a observação contou (grava `skus_divergentes`); não projeta dado — devolve a
  // contagem de itens. Fecha por PRIVILÉGIO (REVOKE de PUBLIC, anon e authenticated; GRANT só a
  // service_role) e a postcondição do apply ABORTA medindo has_function_privilege. Quem chama: edge
  // `omie-sync-estoque` (cron → edge, service_role; gate `authorizeCronOrStaff` na fronteira). Asserts
  // espelho: X1-X3 e P1/P2/P7 de db/test-reposicao-po-observado.sh.
  'public.reposicao_po_observado_publicar',
  // Esta é a única que não é nem RPC nem chamada por edge: `RETURNS trigger`, disparada por
  // `trg_set_status_envio_portal` em `pedido_compra_sugerido` (medido em pg_trigger). Função de
  // trigger não tem rota PostgREST — o fecho por privilégio é a segunda tranca, não a primeira.
  'public.set_status_envio_portal_on_disparo',

  // ─────────── 2026-08-18 — as 3 de `private` que nasciam com `proacl` NULL (#1768 §9.1) ───────────
  // MEDIDO: `pg_default_acl` não tem linha para o schema `private`, então função criada lá nasce
  // com `proacl` NULL = EXECUTE implícito a PUBLIC (e `private` dá USAGE a anon E authenticated —
  // o schema nega ROTA, não EXECUTE). Fechadas por privilégio em
  // 20260818120000_authz_private_execute_fecho.sql; ACL vigiado pela Parte E dali em diante.
  //
  // ⚠️ Nenhuma das 3 foi flagrada pela Parte B, e a razão é a MESMA do ponto cego já anotado em
  // `get_carteira_margem_faixa` acima, numa 2ª forma: o detector é LÉXICO sobre o corpo, e estes
  // corpos falam o jargão do modelo (`m_ij`, `lie`, `m_bundle`) em vez dos tokens de
  // SENSITIVE_COLUMNS. Some-se que `custo_canonico` nem chega à Parte B (ela só examina SECDEF) e
  // que `p_cost_price` não casa `\bcost_price\b` (o `_` antes não é fronteira de palavra).
  // Registro manual, como lá — ampliar o dicionário não resolveria: `m_ij` como token sensível
  // teria recall absurdo.
  //
  // ⚠️ `private.custo_canonico` foi tirada DAQUI e posta em `ACL_ONLY_INTERNAL` (abaixo) depois
  // da revisão adversária do Codex, que achou o modo de falha que eu não vi: este Set não é
  // documentação, é a lista que faz a Parte B PULAR. Hoje a entrada seria inerte (a função é
  // INVOKER e a Parte B só examina SECDEF), mas no dia em que ela renascesse SECDEF — a
  // regressão que o gate existe para pegar — a entrada preexistente a SUPRIMIRIA em silêncio.
  'private.frec_sem_margem',
  'private.fbrec_sem_margem',
  //
  // ─────────── 2026-09-06 — as 2 RPCs de preço do balcão (captura do #2251) ───────────
  // MEDIDO em prod (psql-ro, 2026-09-06): as duas são SECURITY DEFINER, STABLE, e o ACL vivo é
  // `postgres=X ; authenticated=X ; service_role=X ; sandbox_exec_*=X` — sem `anon`, sem PUBLIC.
  // `authenticated` alcança de PROPÓSITO: são a MESMA exceção medida de `get_carteira_margem_faixa`
  // no topo desta lista — fecham por PROJEÇÃO, não por privilégio. No corpo VIVO (capturado em
  // 20260906164001_captura_authz_gate_custo_rpcs_preco.sql) o gate é
  // `v_is_staff := private.cap_custo_ler(auth.uid())` usado só em
  // `'custoBase', CASE WHEN v_is_staff THEN v_custo_base ELSE NULL END`: quem não passa recebe
  // custo NULL, e NADA bloqueia a execução. Por isso NÃO cabem no AUTHZ_MANIFEST — declarar um
  // `requiredGate` afirmaria um caminho de BLOQUEIO inexistente (o §LIMITE do cabeçalho: mascarar
  // campo não é expressável em requiredGate), e contrato falso é pior que lacuna.
  // ⚠️ REVOGAR `authenticated` QUEBRA A VENDA: o customer PRECISA executar para ver `precoFinal`
  // no balcão — o que ele não vê é o CUSTO. Quem chegar aqui achando que "fechar" é tirar o
  // EXECUTE está lendo o gate errado. Provado por asserção EXECUTADA em db/test-tint-get-price.sh,
  // db/test-tint-get-prices.sh e db/test-tint-gate-custo-staff.sh.
  // ⚠️ Por que a Parte B não as flagrou — o ponto cego LÉXICO já anotado 2× acima, numa 3ª forma:
  // o corpo delas não cita nenhum token de SENSITIVE_* (fala `valor_unitario`, `volume_total_ml`,
  // `custoBase`), então `touchesSensitive` volta VAZIO mesmo sendo SECDEF que lê custo. Registro
  // MANUAL, como a `reposicao_pos_marcador`.
  // O que esta entrada COMPRA: elas passam a existir na allowlist de EXECUTE
  // (scripts/authz-funcoes-fechadas.ts), e um DROP+CREATE futuro sem REVOKE — que as devolveria ao
  // `anon` pelo default privilege de `public` — vira ERRO da Parte E. Era o vetor banco→repo que
  // a captura do #2251 deixou aberto: o corpo foi capturado, o ACL não estava vigiado.
  // ⚠️ O que esta entrada CUSTA, e é preciso saber para não se enganar depois: este Set faz a
  // Parte B PULAR. Se um dia o corpo delas passar a citar `cmc`/`product_costs`, a classificação
  // preexistente suprime o alarme. O que segura a projeção nesse dia não é este catálogo — são as
  // asserções executadas acima, e é lá que quem mexer no gate tem de provar.
  'public.get_tint_price',
  'public.get_tint_prices',
  //
  // ⚠️ O fecho por privilégio é estado de PROD, e é a **Parte E** do `authz:check` que o vigia
  // desde 2026-08-15 (scripts/authz-funcoes-fechadas.ts + scripts/lib/authz-funcoes.ts; §9 de
  // docs/historico/sentinela-authz-controle-nao-mencao.md). Toda função desta lista e do
  // AUTHZ_MANIFEST TEM de estar na allowlist de lá — há teste que falha se faltar.
  // O vetor que ela fecha: `CREATE OR REPLACE` preserva o ACL, mas `DROP FUNCTION` +
  // `CREATE FUNCTION` o RESETA, e a função renasce com o default privilege do projeto — que,
  // MEDIDO em `pg_default_acl`, concede EXECUTE a `anon` E `authenticated` no schema `public`.
  // Limite que continua valendo: o estático prova o que o REPO declara; grant colado à mão em
  // prod só aparece em `bun run authz:funcoes:prod`.
  // A PORTA de escrita do canal `db:aplicar` (2026-09-07/08, #2394 — db/claude-rw-bootstrap.sql).
  // É a função mais poderosa do banco: recebe SQL arbitrário e o EXECUTA como `postgres`. Está
  // aqui, e não no AUTHZ_MANIFEST, porque o manifesto cataloga superfície ALCANÇÁVEL por
  // anon/authenticated e esta não é — o bootstrap faz `REVOKE ALL ... FROM PUBLIC, anon,
  // authenticated` e concede EXECUTE só a `claude_rw`. E não pode entrar em ACL_ONLY_INTERNAL:
  // aquele Set discrimina SECURITY INVOKER, e esta é SECDEF de propósito (é o único mecanismo
  // que a plataforma deixa — no PG16+ um papel não tem ADMIN sobre si mesmo, então `GRANT
  // postgres TO claude_rw` é recusado com 42501 em produção; medido).
  // O que a fecha, além do ACL: só aceita corpo cujo sha256 CASE com uma tentativa `tentativa`
  // aberta no ledger `public.db_aplicacoes` (RLS ligada) — recusa id já fechado ou de outro corpo.
  // ⚠️ Ela nasce por COLAGEM MANUAL no SQL Editor, não por migration do repo. Por isso o fecho
  // NÃO está no repo (`fechadaPor: null`) e o gate estático não a vigia: quem a vigia é
  // `bun run authz:funcoes:prod`, que MEDE o EXECUTE real de prod. Ver
  // docs/historico/db-aplicar-colagem-manual-vira-comando.md.
  'public.aplicar_sql',
  // Sensor de ruptura da Oben (2026-10-31, migration 20261031200000). Lê `inventory_position`
  // ('vendas') e `sku_estoque_atual` ('OBEN') como DEFINER para dizer se o item do PV importado
  // do Omie era atendível no instante da importação. NÃO é customer-facing nem staff-facing: só o
  // trigger de `order_items` (AFTER INSERT, fail-open) e a função da prateleira diária (pg_cron
  // como postgres) a chamam. Fecha por PRIVILÉGIO — `REVOKE ALL ... FROM PUBLIC, anon,
  // authenticated, service_role` na migration, postcondição P5 e sabotagem na prova
  // db/test-reposicao-ruptura-sensor.sh; medido em prod 2026-10-31 (psql-ro): anon/authenticated/
  // service_role/public = false, owner postgres. Se um dia ganhar GRANT, PRECISA de gate.
  'public._reposicao_ruptura_saldo_oben',
  // Preço do portal para item sem preço: só a edge `sayerlack-captura-precos` (service_role), o gatilho do INSERT do item
  // e o cron (owner) chamam. Sem GRANT a anon/authenticated: a postcondição da migration aborta se houver, e
  // db/test-preco-portal-item-sem-preco.sh prova a recusa 42501. Fecho: 20261226233000_preco_portal_item_sem_preco.sql.
  'public.reposicao_aplicar_preco_portal',
  // Tira de pedido pendente o preço lido em condição que mudou. Só o gatilho da leitura e `aprovar_pedido_conferido` a chamam:
  // `REVOKE ALL ... FROM PUBLIC, anon, authenticated` na 20261227233000, com sabotagem `acl_aposenta` na prova.
  'public.reposicao_aposentar_preco_portal',
  // Reserva do rascunho do portal: só a mesma edge, com o mesmo fecho.
  'public.reposicao_captura_portal_reservar',
]);

/**
 * Helpers INTERNOS fechados por ACL — categoria distinta de `ACKNOWLEDGED_SENSITIVE`, criada em
 * 2026-08-18 a partir da revisão adversária do Codex (gpt-5.6-sol xhigh) sobre o fecho das 3
 * funções de `private`.
 *
 * A DIFERENÇA QUE JUSTIFICA A CATEGORIA, e ela é de modo de falha, não de gosto:
 *   · `ACKNOWLEDGED_SENSITIVE` é consultado pela Parte B para **PULAR** uma SECDEF sensível já
 *     classificada. Pôr aqui uma função INVOKER seria inerte HOJE e perigoso AMANHÃ: se ela
 *     renascesse SECDEF, a entrada preexistente suprimiria justamente a regressão que o gate
 *     existe para pegar.
 *   · Este Set NÃO suprime nada. Ele só declara "é helper interno, fechado por privilégio, e
 *     pertence ao universo admissível de `AUTHZ_FUNCOES_FECHADAS`" — e vem com um DISCRIMINANTE
 *     OBRIGATÓRIO: entrada daqui tem de continuar SECURITY INVOKER. Virar SECDEF é ERRO da
 *     Parte B (não aviso), com a instrução de reclassificar.
 *
 * Ou seja: não é o teste "não inventa função" afrouxado para ficar verde — é ele partido em duas
 * afirmações mais fortes, cada uma com a checagem que a sustenta.
 *
 * ⚠️ AMPLIAÇÃO 2026-09-06 — o nome diz "INTERNOS", mas o que este Set discrimina é SECURITY
 * INVOKER, e é isso que ele vigia. Entraram duas RPCs chamadas pelo BROWSER (as
 * `farmer_*_recomendacoes_substituir`), que de interno não têm nada: `authenticated` as executa de
 * propósito. Elas estão aqui porque o discriminante é exatamente o alarme que se quer armado —
 * são INVOKER e TÊM de continuar sendo, já que ESCREVEM sob RLS. Ler "interno" como requisito de
 * entrada faria perder o caso em que o Set é mais útil; o requisito é o INVOKER, e o `motivo` de
 * cada linha diz quem chama.
 */
export const ACL_ONLY_INTERNAL = new Set<string>([
  // Encerra a pendência de disparo com a negativa do Omie — só a edge `disparar-pedidos-aprovados` (service_role). INVOKER de
  // propósito: escreve com o privilégio do chamador. Fecho: 20261224235500_reposicao_falha_recomprada_saidas.sql.
  'public.reposicao_encerrar_disparo_sem_po',
  // Helper puro do custo canônico (cost_final → cost_price, finito e > 0, senão NULL). Não lê
  // tabela: recebe dois numerics do próprio chamador e devolve um deles — não revela custo que o
  // chamador já não tenha. Fechada por SUPERFÍCIE MÍNIMA, não por sensibilidade de capacidade.
  // Consumidor real medido: `public.get_skus_margem_positiva()` (SECDEF, owner postgres), que a
  // alcança como owner mesmo após o REVOKE. Fecho: 20260818120000_authz_private_execute_fecho.sql.
  'private.custo_canonico',
  // Coletor do ledger de atestação de deploy (net._http_response → public.deploy_atestacoes).
  // SECURITY INVOKER de propósito: quem roda é o cron `deploy-atestacoes-colher` como postgres,
  // dono da tabela; anon/authenticated já morreriam no INSERT sem privilégio — o REVOKE é a 2ª
  // tranca. Não toca eixo sensível (é instrumento de deploy, não de custo/preço/estoque). Se um dia
  // virar SECDEF, a Parte B acusa e a entrada tem de ser reclassificada, não removida.
  // Fecho: 20260905183314_deploy_atestacoes_ledger_e_sonda_cron.sql (registrada após o apply).
  'public.deploy_atestacoes_colher',
  // ─────── 2026-09-06 — as 2 RPCs de recomendação do farmer (captura do #2251) ───────
  // ⚠️ Estas duas NÃO são helper interno: são RPCs do BROWSER, chamadas por `authenticated` em
  // src/hooks/useCrossSellEngine.ts e src/hooks/useBundleEngine.ts. Entram pelo DISCRIMINANTE, que
  // é o que este Set tem de próprio: MEDIDO em prod (psql-ro, 2026-09-06) `prosecdef = false`, e
  // TÊM de continuar INVOKER — elas ESCREVEM em farmer_recommendations /
  // farmer_bundle_recommendations, e uma versão SECDEF passaria por cima da RLS dessas tabelas
  // levando junto o gate de escopo. Recriar SECDEF é ERRO da Parte B, com instrução de
  // reclassificar: é precisamente o alarme que se quer.
  // ⚠️ LIMITE MEDIDO desse alarme (contraprova 2026-09-06, apontada pelo Codex gpt-6-astra e
  // confirmada aqui): a Parte B lê DEFINIÇÕES extraídas de `CREATE` — `ALTER FUNCTION … SECURITY
  // DEFINER` não é lido por ninguém (`grep -c 'ALTER FUNCTION'` = 0 em authz-contract.ts e em
  // authz-gate-check.ts). O discriminante pega a recriação, que é a forma que este repo usa; não
  // pega o ALTER isolado. Prometer "tem de continuar INVOKER" sem essa ressalva seria contrato
  // falso — e contrato falso é o erro que este arquivo inteiro existe para não cometer.
  // Por que não `ACKNOWLEDGED_SENSITIVE`: seria o modo de falha que o cabeçalho acima documenta —
  // INVOKER lá é inerte hoje e SUPRIME amanhã a regressão que o gate existe para pegar.
  // Por que não `AUTHZ_MANIFEST`: ele cataloga SECDEF, e a Parte A mede o gate na definição.
  // ACL vivo MEDIDO (2026-09-06): `postgres=X ; authenticated=X ; service_role=X ; sandbox_exec_*=X`
  // — sem `anon`, sem PUBLIC. O fecho por ACL aqui é contra `anon`/PUBLIC, não contra
  // `authenticated`; o REVOKE nominal está em
  // 20260906164002_captura_authz_escopo_carteira_farmer.sql, a mesma que capturou o corpo vivo.
  // O gate no corpo é de ESCOPO e BLOQUEIA de verdade (≠ das irmãs de preço, que só projetam):
  //   `IF (p_farmer_id = auth.uid() OR coalesce(private.cap_carteira_escrever(auth.uid()), false))
  //    IS NOT TRUE THEN RAISE EXCEPTION` — `IS NOT TRUE` e não `NOT (...)`: sem JWT `auth.uid()` é
  //   NULL, a disjunção vira NULL, e `NOT (NULL)` deixaria passar. Provado em
  //   db/test-farmer-escopo-carteira.sh.
  'public.farmer_recomendacoes_substituir',
  'public.farmer_bundle_recomendacoes_substituir',
  // Alíquota de IPI por item do pedido (NCM do omie_products na conta lower(empresa) × ipi_aliquota_ncm).
  // SECURITY INVOKER de propósito: quem chama é a edge `enviar-pedido-portal-sayerlack` (service_role) e a RPC
  // `sayerlack_aplicar_custo_portal` (SECDEF, owner postgres) — ambas com SELECT nas tabelas. anon/authenticated
  // morreriam no SELECT de ipi_aliquota_ncm (REVOKE ALL + RLS sem policy) — o REVOKE do EXECUTE é a 2ª tranca,
  // e cada camada é falsificada sozinha em db/test-sayerlack-ipi-po.sh. Fecho: 20261006120000_preco_exato_po_sayerlack_ipi.sql.
  'public.sayerlack_ipi_itens',
  // Gravam sob a RLS de quem chama; se virarem SECDEF, a RLS some e o alarme daqui tem de tocar.
  // Fecho do `anon`: 20261227180000_seg_funcoes_que_gravam_sem_anonimo.sql.
  'public.aplicar_promocoes_no_ciclo',
  'public.atualizar_campanha_datas_corte',
  'public.atualizar_classificacao_skus',
  'public.atualizar_descricao_sku_parametros',
  'public.atualizar_estados_eventos_comerciais',
  'public.atualizar_parametros_numericos_skus',
  'public.ciclo_oportunidade_do_dia',
  'public.classificar_sayerlack_grupo_default',
  'public.detectar_outliers_empresa',
  'public.expandir_promocao_item',
  'public.fin_refresh_analise_dimensoes',
  'public.gerar_pedidos_oportunidade_ciclo',
  'public.gerar_pedidos_sugeridos_ciclo',
  'public.marcar_alerta_notificado',
  'public.preencher_parametros_faltantes_skus',
  'public.processar_alertas_pendentes_notificacao',
  'public.registrar_aumento_via_vision',
  'public.registrar_polling_resultado',
  'public.registrar_substituicao_sku',
  'public.rodar_bateria_simulacao',
  'public.simular_formula_estoque',
  'public.validar_sku_para_aplicacao',
]);

/** chave de lookup a partir de schema+name (case-insensitive, sem assinatura) */
export function manifestKey(schema: string, name: string): string {
  return `${schema}.${name}`.toLowerCase();
}
