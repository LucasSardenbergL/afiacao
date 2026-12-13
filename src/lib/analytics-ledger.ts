import { supabase } from '@/integrations/supabase/client';
import type { Json } from '@/integrations/supabase/types';
import { canonicalizarRota } from '@/lib/analytics-rota-canonica';
import { isLensActive } from '@/lib/impersonation/lens-write-guard';
import { logger } from '@/lib/logger';
import { mensagemDeErro } from '@/lib/erro-mensagem';

/**
 * Ledger autenticado — o canal server-side para telemetria DECISÓRIA de jornada
 * que não muta o domínio.
 *
 * Por que existe: a telemetria client-side é CENSURADA por bloqueadores de
 * rastreador (PR #1984), e a censura correlaciona com perfil — quem bloqueia
 * tende a usar mais. Um evento que vai fundamentar decisão de produto não pode
 * nascer num cano que o navegador do usuário escolhe se entrega. Este caminho
 * escreve no Postgres (PostgREST), que a mesma medição mostrou entregando na
 * janela em que o PostHog estava mudo.
 *
 * ⚠️ É UM ledger, não 111 tabelas espelho. Interação puramente de UI
 * (`cmdk.opened`, `theme.changed`) continua no `track()` e assumidamente
 * censurável — a regra não é espelhar tudo, é que o sinal que DECIDE nasça
 * fora do cano censurável.
 *
 * ⚠️ Isto NÃO substitui o `track()`: é um segundo canal, com allowlist fechada
 * no banco. Chamar com um evento fora dela levanta 22023 do lado do Postgres.
 *
 * Spec: docs/superpowers/specs/2026-08-25-analytics-outbox-design.md
 */

/**
 * Eventos aceitos. Tem de casar com a allowlist da RPC
 * `analytics_ledger_registrar` — o banco é quem manda, este tipo só antecipa o
 * erro para o TypeScript.
 *
 * ⚠️ `servido`, não `visto`: o servidor prova que ENTREGOU a informação;
 * percepção humana ele não consegue provar, e um nome que afirma "visto" seria
 * uma garantia sem teste.
 */
export type EventoLedger =
  | 'carteira.mixgap_servido'
  /**
   * Uma rota canônica servida a um titular, UMA VEZ POR DIA (a janela de dedup
   * é da RPC). Responde "quais telas chegam a ser abertas" por um cano que o
   * navegador não escolhe entregar — a pergunta que o canal do PostHog não
   * consegue responder, medido em `docs/historico/proxy-posthog-reavaliado.md`.
   *
   * ⚠️ `servido`, não `visto`: prova que o app RENDERIZOU a rota. Aba aberta e
   * ignorada conta igual.
   */
  | 'navegacao.rota_servida'
  /**
   * O card "Crescimento na base comparável" ficou ≥50% visível, 1x por (empresa, comparação) e dia.
   * É o sinal que libera a fase seguinte do card (ranking normalizado) — e o PostHog é censurado no
   * Chrome do founder, o principal leitor (2026-10-12: boots em `telemetria_probes`, zero evento web).
   */
  | 'dashboard.crescimento_comparavel_servido'
  /**
   * Programa "Venda por cliente" (spec 2026-10-20 §7 Fase 5): a farmer abriu a ficha da ligação,
   * registrou o desfecho manual, tocou no telefone (`tel:` — o único rastro, a ligação sai do app),
   * o founder abriu o painel de adoção. Chave = comprador (ou a semana, no painel). A verdade do
   * desfecho é `venda_contato` — aqui fica o rastro de UI, imune ao bloqueador do PostHog.
   * (Sem ponto-e-vírgula neste bloco: o teste de paridade lê o tipo até o primeiro.)
   */
  | 'venda.ficha_aberta'
  | 'venda.contato_registrado'
  | 'venda.tel_clicado'
  | 'venda.painel_aberto'
  /**
   * A aba Ciclo (Capital de giro) montou, 1x por titular e dia (chave fixa `aba`). É o sinal que
   * libera a fase seguinte do ciclo financeiro (plano v3, decisão 3 do founder) — e o único leitor
   * da aba é o founder, cujo Chrome censura o PostHog. Um evento só: o sensor por seção foi cortado.
   */
  | 'financeiro.ciclo_aberto'
  /**
   * Giro de corante, Fase 1 (spec 2026-10-27 §11.3): a aba "Corantes" do baixo giro abriu com a
   * leitura pronta. Chave = a empresa (OBEN). A Fase 2 (consumo dosado no motor) é decidida por este
   * sinal com denominador, nunca por "ninguém reclamou".
   * (Sem ponto-e-vírgula neste bloco: o teste de paridade lê o tipo até o primeiro.)
   */
  | 'reposicao.corantes_aberta'
  /**
   * Raio-X do estoque parado (fase B): a aba abriu com a leitura pronta. Chave = a empresa (oben | colacor).
   * Hoje há 0 decisões no app e nenhum sinal de visita — este é o denominador da meta de 25/11.
   * (Sem ponto-e-vírgula neste bloco: o teste de paridade lê o tipo até o primeiro.)
   */
  | 'reposicao.raio_x_aberta'
  /**
   * Decisão GRAVADA no Raio-X (sucesso de `raio_x_decidir`), por origem do toque: `card` (Confirmar sugestão na
   * lista), `sheet` (painel aberto direto) ou `fila` (painel aberto pela fila do Top 61). Chave = empresa:sku:origem
   * → 1 linha por SKU, origem e dia. É o sensor do pacote de UX de 2026-11: qual atalho gera decisão de verdade.
   */
  | 'reposicao.raio_x_decisao'
  /**
   * A ficha de um lead do Radar abriu (RadarDetailSheet). Chave = CNPJ → 1 por titular, CNPJ e dia. O trigger
   * `private.radar_evento_abertura` copia para `radar_eventos` como 'abriu' COM o cnpj (a tela /radar servida segue
   * 'abriu' com cnpj NULL). É o que mede quais fichas são abertas — em especial as com selo de vínculo/sucessor.
   * (Sem ponto-e-vírgula neste bloco: o teste de paridade lê o tipo até o primeiro.)
   */
  | 'radar.ficha_aberta'
  /**
   * Um extrato bancário (Itaú) foi IMPORTADO com sucesso (`banco_extrato_registrar` → aceito). Chave = conta:arquivo →
   * 1 por titular, arquivo e dia. Mede a adoção da importação (F1): quem sobe extrato, e com que frequência.
   */
  | 'banco.extrato_importado'
  /**
   * Um dia do extrato foi marcado como CONFERIDO contra o Omie (`banco_extrato_marcar_conferido`). Chave = conta:dia →
   * 1 por titular, dia conferido e dia civil. É o sinal de que o extrato virou rotina de conferência, não só upload.
   */
  | 'banco.extrato_conferido'
  /**
   * Tela Clientes (/admin/customers): sensor de uso do programa #4027…#4065 (Priorizar contatos × A–Z, filtro
   * de saúde, busca, abrir cliente, carregar mais). Props só enums e inteiros — nenhum id, nome, documento ou
   * termo de busca (LGPD). Chaves e payload: src/lib/nav/sensor-clientes.ts. Leitura com
   * denominador: db/sensor-clientes-adocao.sql. É a régua da fase "Em risco" / "Primeira compra".
   * (Sem ponto-e-vírgula neste bloco: o teste de paridade lê o tipo até o primeiro.)
   */
  | 'clientes.lista_aberta'
  | 'clientes.modo_trocado'
  | 'clientes.filtro_saude'
  | 'clientes.busca_usada'
  | 'clientes.cliente_aberto'
  | 'clientes.pagina_carregada'
  | 'clientes.ficha_acao'
  /**
   * Funil do Novo Pedido (/sales/new), rodada 3 onda 2. Chave = jornada (uuid aleatório por pedido em
   * montagem) e, nos de envio, a tentativa (o checkout_id vai nas props). Props só enums e contagens.
   * Emissor: src/hooks/unifiedOrder/sensor-funil.ts. Leitura: db/sensor-novo-pedido-funil.sql.
   */
  | 'novo_pedido.iniciado'
  | 'novo_pedido.cliente_escolhido'
  | 'novo_pedido.primeiro_item'
  | 'novo_pedido.envio_tentado'
  | 'novo_pedido.envio_falhou'
  | 'novo_pedido.envio_confirmado'
  | 'novo_pedido.ia_analise_pedida'
  | 'novo_pedido.ia_itens_adicionados'
  | 'novo_pedido.ia_itens_descartados'
  | 'novo_pedido.rascunho_restaurado'
  | 'novo_pedido.rascunho_descartado'
  /**
   * Histórico da Central de Telefonia (Fase 3, aberta sem o sinal do portão — nasce medindo). Chave =
   * aba (servido) ou id da linha do call_log (associado/religar). Props só enums e contagens.
   * Emissor: src/lib/call-log/sensor-historico.ts. Leitura: db/sensor-telefonia-historico.sql.
   */
  | 'telefonia.historico_servido'
  | 'telefonia.cliente_associado'
  | 'telefonia.religar_clicado'
  | 'telefonia.prospect_cadastrado';

/**
 * Registra um evento decisório no ledger server-side.
 *
 * FAIL-OPEN por desenho: telemetria nunca pode quebrar a tela de quem está
 * trabalhando. A perda não é silenciosa, porém — ela aparece no `logger`, e a
 * fila do lado do banco tem a view `analytics_outbox_reconciliacao`.
 */
export async function registrarNoLedger(
  evento: EventoLedger,
  chave: string,
  props: { [chave: string]: Json | undefined } = {},
): Promise<void> {
  // ⚠️ Gate na FONTE, não no client embrulhado: sob a lente "Ver como" o
  // `auth.uid()` continua sendo o do MASTER, então o evento sairia atribuído a
  // quem está auditando, não a quem usa. Isso infla adoção com a própria
  // atividade de inspeção — o erro que `fase-sem-sinal.md` documenta como o
  // tipo que faz um denominador mentir para cima.
  if (isLensActive()) return;

  try {
    const { error } = await supabase.rpc('analytics_ledger_registrar', {
      p_evento: evento,
      p_chave: chave,
      p_props: props,
    });
    if (error) {
      logger.warn('Ledger de analytics não registrou', {
        evento,
        error: error.message,
      });
    }
  } catch (e) {
    logger.warn('Ledger de analytics falhou', {
      evento,
      error: mensagemDeErro(e) ?? '(sem mensagem)',
    });
  }
}

/**
 * Rotas já registradas NESTA aba, por dia UTC. Não é a fonte da verdade do
 * dedup — essa é o `chave_dedup` da RPC, que sobrevive a recarga, a outra aba e
 * a outro aparelho. Isto aqui só evita a viagem de rede que o banco descartaria
 * com `ON CONFLICT DO NOTHING`, e evita a chamada dupla do StrictMode em dev.
 *
 * O dia entra na chave porque uma aba aberta atravessa a meia-noite UTC: sem
 * ele, a sessão longa deixaria de registrar a partir do 2º dia — o dedup local
 * calaria um sinal que o banco aceitaria.
 */
const rotasDaSessao = new Set<string>();

/**
 * Registra que uma rota foi servida ao titular logado.
 *
 * Recebe `pathname` — nunca `pathname + search`; ver `canonicalizarRota`.
 *
 * ⚠️ Marca a rota como enviada ANTES de saber se a RPC deu certo. É troca
 * deliberada: sem isso, uma falha de rede vira uma tentativa por navegação até
 * a aba fechar. O custo é perder o registro daquela rota naquele dia naquela
 * aba — e a mesma rota volta amanhã, ou em outra aba hoje.
 */
export async function registrarNavegacaoNoLedger(pathname: string): Promise<void> {
  // Mesmo gate da fonte que `registrarNoLedger` aplica — repetido aqui para não
  // queimar a marca de sessão sob a lente: sem isto, sair da lente na mesma aba
  // deixaria as rotas já visitadas mudas pelo resto do dia.
  if (isLensActive()) return;

  const rota = canonicalizarRota(pathname);
  const diaUtc = new Date().toISOString().slice(0, 10);
  const marca = `${diaUtc}|${rota}`;
  if (rotasDaSessao.has(marca)) return;
  rotasDaSessao.add(marca);

  await registrarNoLedger('navegacao.rota_servida', rota, { rota });
}
