// Marcador de versão da edge `omie-financeiro`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Escreve sete tabelas do financeiro no nosso banco — regra da terceira leva (#1767).
//
// Custo do bundle PRÉ-sensor ignorando `probe`: BAIXO, e isso é propriedade do desenho dela, não
// sorte. Ela roteia por `action`, e um corpo sem `action` conhecida cai no default `400 "Ação
// desconhecida"` ANTES de qualquer escrita ou chamada ao Omie — o mesmo formato inócuo que tornou
// barata a sonda da `omie-analytics-sync` (docs/historico/deploy-no-op-por-desenho.md). Logo o
// veredito é limpo dos dois lados:
//     {ok,probe:true,versao,edge}   → bundle COM sensor
//     400 "Ação desconhecida"       → bundle PRÉ-sensor, o deploy não subiu
//
// O gate normal é `validateCaller(req, supabase)`, que ACEITA `x-cron-secret` mas EXIGE o client —
// e o client nasce depois do ponto onde a sonda tem de responder. Por isso a sonda traz gate
// PRÓPRIO (`authorizeCronOrStaff`), antes do `createClient`, e a edge está em GATE_PROPRIO. Sem
// isso a alternativa seria descer a sonda para depois do client, que é exatamente o que o gate
// estrutural proíbe.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("omie-financeiro");

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
// v1.12 (2026-11-20, crédito-IA PR 1): título de CR sem valor_documento legível não é gravado como R$ 0.
// v1.13 (2026-11-22, DRE mapa próprio): linha `nao_resultado` (patrimonial definitivo, sem pendência) no detalhamento.
// v1.14 (2026-11-22, Placar do CEO entrega 3): DRE grava cmv_heuristica + cmv_heuristica_pct (colunas dedicadas).
// v1.15 (2026-11-24): regime tributário da DRE por (empresa, competência) — colacor Simples até 2022-12, Presumido desde 2023-01.
// v1.17 (2026-11-27): sinal por NATUREZA da linha (CR em linha devedora subtrai — devolução de compra
//   reduz o CMV) + `detalhamento.composicao_cmv` versionada (cmv-v1) + heurística CR "devol…compra" → cmv.
// v1.18 (2026-11-28): extrato sem título (EXTP/EXTR) na DRE, com mapa exato, dobra e teto.
// v1.19 (2026-11-28, item 6): `detalhamento.cmv_gerencial` = Σ qtd faturada × CMC do mês
//   (RPC fin_cmv_gerencial_mes, contrato cmv-gerencial-v1); NULL sem snapshot/cobertura, nunca 0.
// v1.20 (2026-11-28): RPC do CMV gerencial chamada por nome LITERAL (o pré-flight de RPCs do pacote de deploy não lê constante); comportamento igual.
// v1.21 (2026-11-28, item 7): ação `conferir_saldo_omie` — grava o nSaldoAnterior do ListarExtrato no 1º de cada mês fechado em `fin_saldo_omie_leitura` (7ª tabela; escritor único). A conferência N1/N2 é a RPC `fin_conferencia_saldo_mes`.
// v1.22 (2026-11-29): movimento que o Omie deixou de devolver (baixa estornada/refeita) — ciclo COMPLETO do
//   ListarMovimentos marca a 1ª falta e, na 2ª seguida, a RPC `fin_movimentacoes_marcar_ausencia` arquiva a linha
//   em `fin_movimentacoes_ausentes` e a remove (cursor `ciclo_iniciado_em`; db/2026-11-29-fin-movimentos-ausentes-omie.sql).
// v1.23 (2026-11-29): `sync_contas_pagar` reconcilia exclusões ao fim do ciclo full (cp-reconciliacao.ts +
//   RPCs fin_cp_marcar_ausentes/fin_cp_marcar_excluidos_confirmados): CP aberto ausente em 2 ciclos e provado
//   ausente na listagem do fornecedor vira CANCELADO atestado (excluido_omie_em + registro), nunca DELETE.
// v1.24 (2026-11-29): títulos 'PAGTO PARCIAL' gravam o pago ATESTADO (valor_pago/valor_recebido = documento −
//   aberto da foto de fin_movimentacoes, regra da A1 em _shared/pagto-parcial.ts) em vez de 0 — o saldo gerado
//   deixa de sair cheio. Sem foto ≤ 7 dias ou aberto fora de (0, documento) → null (indeterminado), contado em
//   results.<empresa>.pagto_parcial. O status segue 'PAGTO PARCIAL' (a trava de crédito decide por ele).
// v1.25 (2026-12-01): DRE CAIXA por BAIXA — a parte já paga do 'PAGTO PARCIAL' entra no mês da baixa
// bancária (CC com nCodBaixa) quando casa com o pago atestado; liquidado com ≥ 2 baixas entra por baixa e
// o mês final só pelo restante (sem dupla contagem). Degradações contadas em detalhamento.caixa_por_baixa.
// v1.26 (2026-12-01): `sync_movimentacoes` relê do Omie, por `nCodTitulo`, os 'PAGTO PARCIAL' (CP/CR) cuja foto
//   vigente tem > 2 dias SP — os que o incremental de 3 meses não alcança e cuja foto venceria em 7 dias
//   (refoto-pagto-parcial.ts). Só no início de ciclo novo e incremental; mesmo caminho de gravação; nunca lança.
//   Desfecho em results.<empresa>.pagto_parcial_refoto.
// v1.27 (2026-12-01): título liquidado de 1 baixa com a ótica do título LIQUIDADA volta ao caminho de antes
// (documento) — o que falta é baixa sem nCodBaixa, não atraso. Na v1.25 entrava só o observado (CP oben 31,7%).
// v1.28 (2026-12-01): 1 baixa + ótica liquidada com a data derivada num mês POSTERIOR ao da baixa bancária
// (parcial + resto quitado fora do caixa) não volta ao documento cheio: baixa no mês dela, resto no mês da
// quitação. Revisão Fable P2-1 (dobra da parcial em mês congelado).
// v1.29 (2026-12-02): a re-foto dos PAGTO PARCIAL passa para o FIM do ciclo incremental (invocação que fecha,
// depois do cursor) e para na 1ª falha. No início, a trava do Omie depois das páginas vazias da re-foto
// derrubou a 1ª chamada do incremental (REDUNDANT, colacor_sc 02/12 03:36Z).
// v1.30 (2026-12-02): a re-foto para no FIM DECLARADO do título (`nPagina = nTotPaginas`, contagem coerente,
// fail-closed) sem pedir a página vazia, que trava o `ListarMovimentos` por 20–30 s (medido). A vazia do
// método passa a ser reconhecida (`nTotRegistros: 0`) e o resfriamento dele sobe para 35 s — a v1.29 relia 0.
// v1.31 (2026-12-02, item 7): passada por DATA DE INCLUSÃO no fim do ciclo incremental de movimentos
// (`inclusao-movimentos.ts`): `ListarMovimentos` com dDtIncDe/dDtIncAte desde o último dia coberto
// (sync_state fin_mov_inclusao_ok), grava sem cortar por data_movimento — as baixas retroativas que a janela
// de 3 meses descartava (3 de agosto incluídas em 29/11–02/12). Nunca marca ausência; marcador só avança com a
// janela lida por inteiro. Desfecho em results.<empresa>.inclusao.
// v1.32 (2026-12-02, revisão Codex P0 da ausência): a varredura só ELEGE candidatas; ausente é só a que a releitura
//   do título (`ListarMovimentos` por `nCodTitulo`, régua estrita de `lerTitulo`) confirma — confirmar-ausencia.ts. A
//   RPC v2 `fin_movimentacoes_marcar_ausencia(…, p_confirmadas)` marca só essas (db/2026-12-02-fin-movimentos-ausencia-
//   confirmada.sql). Marca só com o cursor do fechamento GRAVADO; `filtro_data_ate` manual anula o ciclo também na retomada.
// v1.33 (2026-12-03): `lerTitulo` aceita a PARCELA IRMÃ do mesmo parcelamento (outro `nCodTitulo` com `nCodTitRepet` =
//   código pedido): o filtro `nCodTitulo` casa o grupo (medido na colacor, CR 4751581844, 03/12). Conta na conferência,
//   nunca é gravada nem confirmada — antes era `filtro_ignorado` em todo passe e a foto do título vencia.
// v1.34 (2026-12-03): a foto SEM nCodBaixa do título (CONTA_A_*) e da previsão (PREVISAO_*) sai da eleição de candidatas
//   à ausência (`elegivelParaAusencia`). O `cStatus` e os valores entram no hash legado: a virada de status muda a chave e a
//   antiga parecia ausente (127 das 140 marcas da v1). Ela nunca confirmava (só -nCodBaixa confirma). Agora também não custa
//   releitura nem infla `so_hash`; a contagem sai em `confirmacao.fotos_fora_da_eleicao`.
// v1.35 (2026-12-04): action `reler_titulos`, SÓ LEITURA (releitura-titulos.ts) — relê por `nCodTitulo` uma lista curta
//   de títulos de UMA empresa, sob o lease da conta e fora do `logSync`, e classifica cada chave arquivada como viva,
//   apagada ou inconclusiva com as linhas cruas como evidência. Não grava espelho, marca nem log. Sync inalterado.
// v1.37 (2026-12-27): parcela de empréstimo casada com o Endividamento abre em juros e principal (docs/historico/dre-juros-pelo-endividamento.md).
// v1.38 (2026-12-29): entrada do extrato sem título não vira receita de venda; imposto conferido contra o período da guia (docs/historico/dre-pix-sem-titulo-e-conferencia-imposto.md).
export const VERSAO = "v1.38-pix-sem-titulo-e-periodo-da-guia";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge sincroniza o financeiro do Omie e escreve fin_contas_receber, fin_contas_pagar, " +
  "fin_movimentacoes (inclusive REMOVENDO o que o Omie não devolve mais), fin_categorias, fin_contas_correntes e fin_dre_snapshots — as tabelas que " +
  "alimentam DRE e fluxo de caixa; um run não pedido reescreve saldo e snapshot de DRE com a " +
  "janela de datas que ele resolver sozinho";
