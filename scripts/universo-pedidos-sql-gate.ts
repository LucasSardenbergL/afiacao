#!/usr/bin/env bun
/**
 * universo-pedidos-sql-gate.ts — fiscal da classe "objeto SQL que lê public.sales_orders com OUTRO
 * universo de pedidos" (docs/historico/universo-pedidos-classe-sql.md). Não executa SQL.
 *
 *   bun scripts/universo-pedidos-sql-gate.ts      # exit 0 limpo · 1 violação · 2 não consegui medir
 *
 * Roda no CI pelo vitest (`universo-pedidos-sql-gate.test.ts`). O núcleo puro mora em
 * scripts/lib/universo-pedidos-sql.ts (o cabeçalho de lá traz a regra e os LIMITES DECLARADOS).
 *
 * A regra, curta: toda função/view/MV cuja ÚLTIMA definição nas migrations lê sales_orders ou aplica,
 * em CADA leitura, o par canônico — `status NOT IN (STATUS_NAO_VENDA)` + `deleted_at IS NULL`, com a
 * lista lida de src/lib/farmer/universo-pedidos.ts — ou está no REGISTRO abaixo, com tipo e motivo.
 * O registro é a lista dos que NÃO são universo de venda de propósito; ele só encolhe (entrada que
 * virou canônica, ou cujo objeto sumiu, reprova).
 */
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { type EntradaRegistro, julgar, lerAutoridade, modelarPassos } from './lib/universo-pedidos-sql';
import { drenar, type Passos } from '@/lib/gates/passos';

/**
 * Os leitores de sales_orders que NÃO aplicam o universo de VENDA, e por quê. Medido em 2026-10-01
 * (prod e repo: 38 objetos leem a tabela; 17 canônicos, estes 21 fora de propósito).
 *   · lookup — lê o pedido por id/ids (ou pela reserva/item que aponta para ele): a pergunta não é
 *     "isto foi venda?", é "qual é este pedido?";
 *   · escritor — sincronização/edição: escreve o pedido, inclusive o cancelado;
 *   · proposito — mostra ou opera TODO status por desenho (feed, self-service, picking, funil, export);
 *   · canonico_por_parametro — recebe a denylist do chamador e a VALIDA contra a autoridade.
 */
export const REGISTRO_UNIVERSO_PEDIDOS: Readonly<Record<string, EntradaRegistro>> = {
  // ── lookup ──────────────────────────────────────────────────────────────────────────────────
  'public.contato_cliente_operacional': { tipo: 'lookup', motivo: 'Onda D: contato do cliente pelo OBJETO — pedido por id (inclusive orçamento/cancelado que se imprime/detalha) e o pedido da tarefa de picking' },
  'public.whatsapp_status_pedido_reivindicar': { tipo: 'lookup', motivo: 'PR-5 Canal WhatsApp: relê UM pedido Omie por (conta, omie_pedido_id) somando os gêmeos — a pergunta é "este PV ainda está no estado avisado?", em QUALQUER status (cancelado ⇒ não avisa), não "isto foi venda?"' },
  'public.whatsapp_reserva_pedido_cliente': { tipo: 'lookup', motivo: 'PR-6 Canal WhatsApp (Codex r7 P0-3; leitura extraída de whatsapp_template_reservar na D4-r4): o aviso de pedido relê UM pedido Omie pela chave (conta + id) e exige TODAS as linhas vivas com cliente único e status faturado — filtrar estado antes da unicidade esconderia um gêmeo divergente.' },
  'private.atp_disponivel': { tipo: 'lookup', motivo: 'ATP: confere se o pedido da RESERVA já existe no Omie (por id)' },
  'private.atp_canonico_da_reserva': { tipo: 'lookup', motivo: 'ATP 3.1: acha a canônica de UMA reserva pelo par próprio (conta, omie_pedido_id) ou pelo vínculo (por id da reserva)' },
  'private.atp_pedido_canonico': { tipo: 'lookup', motivo: 'ATP: acha o gêmeo canônico de um pedido empurrado (por id/omie_pedido_id)' },
  'private.expirar_reservas_vencidas_job': { tipo: 'lookup', motivo: 'ATP: expira reserva cujo pedido não virou Omie (por id)' },
  'public.credito_registrar_revisao': { tipo: 'lookup', motivo: 'Crédito-IA PR 3: confere a conta de UM pedido (por id) antes de registrar a revisão da operação' },
  'public.credito_gate_v2_efetivo': { tipo: 'lookup', motivo: 'Crédito-IA PR 6a: lê a conta de UM pedido (por id) — a conta autoritativa escolhe o flag de enforcement; pedido cancelado/apagado não entra aqui (a edge só chama no envio)' },
  'public.credito_fila_v': { tipo: 'lookup', motivo: 'Crédito-IA PR 6a: fila de crédito junta o pedido de CADA solicitação/decisão (por id) para exibir número/cliente e marcar cancelado/apagado como superado — não é universo de pedidos' },
  'public.credito_painel_resumo': { tipo: 'lookup', aliases: ['g'], motivo: 'Crédito-IA PR 8: status do GÊMEO importado de UM pedido do app (por id) — gêmeo cancelado no Omie = pedido não liberado' },
  'public.pedido_por_checkout': { tipo: 'lookup', motivo: 'Checkout: acha a linha do par idempotente (checkout_id, account) para decidir insert/reuse/skip' },
  'public.pedidos_vendedor': { tipo: 'lookup', motivo: 'Meu dia do CEO: vendedor de um lote de pedidos que o front JÁ leu no universo canônico (por ids)' },
  'public.liberar_reserva_checkout': { tipo: 'lookup', motivo: 'ATP 3.2: preserva a reserva cujo pedido já virou PV no Omie (por id)' },
  'public.reservar_estoque': { tipo: 'lookup', motivo: 'ATP 3.2: recusa substituir reserva cujo pedido já virou PV no Omie (por id)' },
  'public.atp_gate_pedido': { tipo: 'lookup', motivo: 'ATP: gate de UM pedido (por id)' },
  'public.sales_order_reivindicar_envio_conferido': { tipo: 'lookup', motivo: 'claim conferido do envio: relê UM pedido (por id) para dizer por que o claim não carimbou (ausente/excluído/alterado)' },
  'public.abrir_ou_retomar_rascunho': { tipo: 'lookup', motivo: 'recibo por conta (2.2 B4a): o checkout já tem documento legado? QUALQUER linha (inclusive apagada/cancelada) prende o envelope ao legado' },
  'public.recibo_exigido': { tipo: 'lookup', motivo: 'recibo por conta (2.2 B4a): UM pedido (por id) nasceu de rascunho? vínculo, não universo — apagado/cancelado também só sai pelo recibo' },
  'public.preparar_envio': { tipo: 'lookup', motivo: 'recibo por conta (2.2): relê UM pedido (por id) para conferir o vínculo do recibo com o checkout do rascunho' },
  'public.resolver_recibo': { tipo: 'lookup', motivo: 'recibo por conta (2.2): relê UM pedido (por id) — PID já vinculado na linha local impede liberar a tentativa como sem efeito; o excluído também conta' },
  'public.iniciar_leitura_recibo': { tipo: 'lookup', motivo: 'recibo por conta B1a: lê a versão (updated_at) de UM pedido (por id) ao registrar a leitura do ERP; o excluído também conta (sem linha = versão NULL)' },
  'public.confirmar_recibo': { tipo: 'lookup', motivo: 'recibo por conta (2.2): trava e relê UM pedido (por id) — PID tardio e total observado; o excluído também conta (a exclusão em voo não pode virar confirmação)' },
  // Posse durável da edição (leva 1 PR 2, migration 20261127120100): todas leem UM pedido por id (e o gêmeo pelo hash).
  'public.pedido_edicao_omie_reivindicar': { tipo: 'lookup', motivo: 'posse da edição: trava UM pedido (por id) e confere versão/exclusão/PV antes de reivindicar' },
  'public.pedido_edicao_omie_despachar': { tipo: 'lookup', motivo: 'despacho da edição: trava UM pedido (por id) e relê o gêmeo do mesmo PV pelo hash antes de mover a versão' },
  'public.pedido_edicao_omie_estado': { tipo: 'lookup', motivo: 'estado da posse para a tela: lê conta e PV de UM pedido (por id)' },
  'public.pedido_edicao_omie_encerrar_envio': { tipo: 'lookup', motivo: 'encerrar o envio da tela: lê conta e PV de UM pedido (por id) para a lápide do token' },
  'public.pedido_edicao_omie_resolver_com_recibo': { tipo: 'lookup', motivo: 'liberar a divergência: trava UM pedido (por id), confere a tentativa do token e grava o recibo relido do PV' },
  'public.sales_order_excluir_conferido': { tipo: 'lookup', motivo: 'exclusão conferida: trava UM pedido (por id), confere conta/PV/gêmeo e o apaga' },
  'public.atp_reservas_pendentes': { tipo: 'lookup', motivo: 'ATP: lista reservas ativas com o status do pedido vinculado (por id da reserva)' },
  'public.order_items_herdar_created_at_omie': { tipo: 'lookup', motivo: 'gatilho: o item herda a data do SEU pedido (por id)' },
  'public.pedido_total_liquido_classificar': { tipo: 'lookup', motivo: 'conversão de total líquido: classifica pedidos Omie por id' },
  'public.pedido_venda_exigir_coerencia': { tipo: 'lookup', motivo: 'coerência itens×payload de UM pedido (por id)' },
  'public.sales_orders_gemeo_app_derivar': {
    tipo: 'lookup',
    motivo: 'gatilho dos gêmeos push/pull (20261001100001): acha a importada do MESMO pedido Omie por (conta, hash canônico), em QUALQUER status — a gêmea cancelada também tira a linha do app do universo',
  },
  'public.staff_get_sales_order_payload': { tipo: 'lookup', motivo: 'payload de pedidos pedidos por ids' },
  'public.staff_get_sales_order_impressao': { tipo: 'lookup', motivo: 'payload + condição de pagamento do cupom, de pedidos pedidos por ids (leva 10)' },
  'public.venda_prazo_decisao_registrar': {
    tipo: 'lookup',
    motivo: 'aviso de prazo no pedido (20261031200000): confere autoria/conta/cliente de UM pedido (por id) para registrar a decisão da vendedora — em QUALQUER status: a decisão é da tentativa de envio, não do universo de venda',
  },
  'private.vendas_sync_falhos_pendentes': {
    tipo: 'lookup',
    motivo: 'backfill de pedidos (20261015221700): PROVA de que cada pedido pré-registrado foi gravado, por (conta, hash) + ≥1 item — em QUALQUER status: o importado que depois foi cancelado também foi importado',
  },
  'public.tint_gate_revalida': { tipo: 'lookup', motivo: 'tint: revalida o preço de UM pedido no submit (por id)' },
  'public._data_health_compute': {
    tipo: 'lookup',
    aliases: ['t'],
    motivo: 'sensor de gêmeos push/pull (20261001011500): o EXISTS busca o gêmeo IMPORTADO por (conta, omie_pedido_id) — identidade, não venda; a leitura principal (alias a) segue julgada e é canônica',
  },
  // ── escritor ────────────────────────────────────────────────────────────────────────────────
  // Reconciliação de PV excluído no Omie (20261124120000): a pergunta é "este PID ainda existe no Omie?", e TODO
  // status entra de propósito — faturado/cancelado é justamente a contradição a detectar; a baixa é ESCRITA.
  'private.omie_pv_banco_na_janela': { tipo: 'proposito', motivo: 'PV excluído no Omie: PIDs vivos do banco numa janela de inclusão, todo status (faturado/cancelado viram contradição)' },
  'public.omie_pv_triagem_registrar': { tipo: 'proposito', motivo: 'PV excluído no Omie: compara o conjunto do Omie com o do banco e marca contradição em linha terminal (todo status)' },
  'public.omie_pv_presenca_registrar': { tipo: 'lookup', motivo: 'PV excluído no Omie: confere se algum PID listado é conhecido da conta (identidade da credencial)' },
  'public.omie_pv_proxima_consulta': { tipo: 'lookup', motivo: 'PV excluído no Omie: claim de envio das linhas do PID candidato (por conta, PID)' },
  'public.omie_pv_consulta_registrar': { tipo: 'lookup', motivo: 'PV excluído no Omie: releitura do sync (omie_reconciliado_em) das linhas do PID consultado' },
  'private.omie_pv_aplicar_baixa': { tipo: 'escritor', motivo: 'PV excluído no Omie: a BAIXA — trava e oculta (deleted_at) TODAS as linhas do PID, inclusive terminal para recusar' },
  'private.sales_orders_exclusao_recuperar': { tipo: 'escritor', motivo: 'Leva 3 /sales #19: devolve à lista (deleted_at → NULL) o pedido OCULTO cuja marca de exclusão do usuário ficou para trás — lê justamente os ocultos, por id da marca' },
  'public.aplicar_edicao_pedido_omie': { tipo: 'escritor', motivo: 'edição de UM pedido (lê e regrava por id)' },
  'public.criar_pedidos_com_itens': { tipo: 'escritor', motivo: 'importador Omie: insere/deduplica por hash' },
  'public.sales_orders_registrar_vendedor_omie': { tipo: 'escritor', motivo: 'atribuição: grava o codVend em TODO importado da conta, cancelado inclusive (quem vendeu não depende do status)' },
  'public.sales_orders_registrar_condicao_omie': { tipo: 'escritor', motivo: 'grava a condição de pagamento em TODO importado da conta, cancelado inclusive (o cupom de qualquer status lê dela) — leva 10' },
  'public.pedido_total_liquido_converter': { tipo: 'escritor', motivo: 'conversão de total líquido: regrava pedidos por id' },
  'public.reconciliar_pedidos_omie': { tipo: 'escritor', motivo: 'sincronização Omie: reconcilia TODO status, cancelado inclusive' },
  // ── propósito ───────────────────────────────────────────────────────────────────────────────
  'public.order_feed': { tipo: 'proposito', motivo: 'feed de pedidos da equipe: mostra todo status (orçamento, rascunho, cancelado); só esconde o apagado' },
  'public.agente_pedido_sombra_pedido': { tipo: 'proposito', motivo: 'mede o agente de pedido: aplica a denylist canônica, mas DEPOIS de juntar a linha do envio com a gêmea da sincronização — antes, o envio (que segue `enviado`) ressuscitaria o pedido cancelado (db/test-agente-pedido-sombra.sh)' },
  'public.pedidos_ids_do_vendedor': { tipo: 'proposito', motivo: '"Meus pedidos" do /sales: ids do vendedor no MESMO universo do order_feed (todo status, só esconde o apagado) — cruzado com a view' },
  'public.selfservice_meus_pedidos': { tipo: 'proposito', motivo: 'self-service: o cliente vê os próprios pedidos em todo status (view-gate)' },
  'public.v_pedido_snapshot_proprio': { tipo: 'proposito', motivo: 'lookup por id do snapshot de contato do PRÓPRIO pedido (onda D 4a): o universo é o do detalhe que pediu o id, não de venda' },
  'public.get_whatsapp_funil': { tipo: 'proposito', motivo: 'funil de propostas: conta toda proposta, orçamento inclusive (0 pedidos com conversa em 2026-10-01)' },
  'public.cockpit_itens_snapshot': { tipo: 'proposito', motivo: 'export: devolve status/deleted_at por linha e o universo é do CONSUMIDOR (fin-valor-cockpit — metade TS da classe)' },
  'public.gerar_pedidos_sugeridos_ciclo': {
    tipo: 'proposito',
    motivo:
      'motor de compras: universo OPERACIONAL do vendido AINDA NÃO FATURADO (allowlist importado/separacao/enviado, ' +
      'só a importada canônica relida em 36 h, deleted_at IS NULL); o alias s2 só procura IRMÃO de mesmo número ' +
      '(faturamento parcial) e conta qualquer status/deletado de propósito — 20261010210000',
  },
  // ── canônico por parâmetro ──────────────────────────────────────────────────────────────────
  'public.apriori_universo_snapshot': { tipo: 'canonico_por_parametro', motivo: 'recebe p_status_nao_venda e o VALIDA contra STATUS_NAO_VENDA antes de ler' },
  // ── crédito-IA PR 5 (sombra) — exposição de crédito NÃO é universo de venda ─────────────
  'private.credito_sombra_versao': { tipo: 'lookup', motivo: 'Crédito-IA PR 5: versão corrente de UM pedido (por id) — app = revisão, importado = conteúdo' },
  'private.credito_sombra_titulos_pv': { tipo: 'lookup', motivo: 'Crédito-IA PR 5: unicidade do número do PV na empresa (vínculo PV→título); duplicata = vínculo não comprovável' },
  'private.credito_sombra_residual': { tipo: 'lookup', motivo: 'Crédito-IA PR 5: número do PV de UMA reserva (por id), para derivar o residual' },
  'private.credito_sombra_avaliar': { tipo: 'proposito', motivo: 'Crédito-IA PR 5: exposição do grupo — PV excluído no app (deleted_at) segue exposição até o Omie cancelar (Codex P1); a denylist de venda é aplicada, o deleted_at não por desenho' },
  'private.credito_sombra_lote': { tipo: 'proposito', motivo: 'Crédito-IA PR 5: candidatos e conciliação da sombra — avalia PV excluído no app (ausente ≠ cancelado) e libera reserva só pelo status cancelado do Omie' },
  'public.credito_sombra_saude': { tipo: 'proposito', motivo: 'Crédito-IA PR 5: sensor — conta carga pendente e reserva ativa de PV excluído no app (justamente o que o universo de venda esconde)' },
  'private.credito_alerta_omie_tick': { tipo: 'proposito', motivo: 'Crédito-IA opção A (alerta Omie): PV ainda ABERTO (não faturado/cancelado) de UMA decisão da sombra, e o desfecho do PV que saiu — faturado, cancelado E excluído no app são justamente o sensor' },
  'private.credito_alerta_omie_amarelo': { tipo: 'proposito', motivo: 'Crédito-IA opção A (alerta Omie): contador 🟡 de PV ainda ABERTO (em trânsito) cuja última decisão da sombra é sem_limite — faturado sai do contador por desenho' },
};

export function lerMigrations(raiz: string): Array<{ nome: string; sql: string }> {
  const dir = join(raiz, 'supabase', 'migrations');
  return readdirSync(dir)
    .filter((f) => f.endsWith('.sql'))
    .sort()
    .map((f) => ({ nome: f, sql: readFileSync(join(dir, f), 'utf8') }));
}

export function rodarGate(raiz: string) {
  return drenar(rodarGatePassos(raiz));
}

/** O gate como gerador: as cessões são as do `modelarPassos`, uma por migration — o teste drena
 *  cedendo o event loop do worker do vitest. */
export function* rodarGatePassos(
  raiz: string,
): Passos<{ migrations: number; objetos: number } & ReturnType<typeof julgar>> {
  const migrations = lerMigrations(raiz);
  const autoridade = lerAutoridade(readFileSync(join(raiz, 'src', 'lib', 'farmer', 'universo-pedidos.ts'), 'utf8'));
  const modelo = yield* modelarPassos(migrations);
  return { migrations: migrations.length, objetos: modelo.size, ...julgar(modelo, REGISTRO_UNIVERSO_PEDIDOS, autoridade) };
}

if (import.meta.main) {
  const raiz = join(import.meta.dir, '..');
  let r: ReturnType<typeof rodarGate>;
  try {
    r = rodarGate(raiz);
  } catch (e) {
    console.error(`universo-pedidos-sql: não consegui medir — ${(e as Error).message}`);
    process.exit(2);
  }
  // denominador: zero migration ou zero leitor é leitura quebrada, nunca "repo limpo"
  if (r.migrations === 0 || r.leitores.length === 0) {
    console.error(`universo-pedidos-sql: não consegui medir — ${r.migrations} migrations, ${r.leitores.length} leitores`);
    process.exit(2);
  }
  for (const v of r.violacoes) console.error(`❌ ${v.objeto} (${v.migration}): ${v.motivo}`);
  console.log(`universo-pedidos-sql: ${r.migrations} migrations · ${r.leitores.length} objetos leem sales_orders · ${Object.keys(REGISTRO_UNIVERSO_PEDIDOS).length} registrados · ${r.violacoes.length} violação(ões)`);
  process.exit(r.violacoes.length ? 1 : 0);
}
