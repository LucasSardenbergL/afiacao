import { describe, it, expect, onTestFailed } from 'vitest';
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { resolve, join } from 'node:path';
import { contarPulsos, descreverPulsos, emFatias, type Pulsos } from '@/test/loop-livre';
import { acharColapsos, contarAutoOcultacao, contarAutoOcultacaoEm, contarRetornoAfirmativo, contarRetornoAfirmativoEm, type SitioColapso } from '@/lib/gates/erro-colapsado-em-vazio';

// GATE — "erro colapsado em vazio": a leitura que falha e vira silêncio afirmativo.
//
// A CLASSE (docs/historico/fase-sem-sinal.md; #1859 e a revisão retroativa de 2026-08-22):
// um hook react-query que LANÇA no erro deixa `data === undefined`, que é a MESMA condição
// de "vazio" e de "nunca carregou". Um componente que faz `if (!data) return null` sem ler
// `error` colapsa esses estados numa tela em branco só — e quando a tela é um ALERTA ou um
// painel de SAÚDE, a ausência AFIRMA segurança: "não consegui ler" chega como "está tudo bem".
//
// SÃO DUAS FORMAS FISCALIZADAS, com baselines SEPARADAS:
//   1. auto-ocultação TOTAL (`return null`/ternário guardado pela leitura) — apaga o
//      componente sem deixar rastro. Gateada em 2026-08-22.
//   2. `return-afirmativo` (`return <JSX com texto>` sob a mesma guarda) — em vez de sumir,
//      MENTE com especificidade. Gateada em 2026-09-06
//      (docs/historico/o-check-verde-que-a-falha-acende.md).
//
// A forma `jsx-&&` fica de fora de propósito, e o argumento é ARITMÉTICO: 93 sítios, idioma
// legítimo na maioria, 21 deles INERTES (o hook engole o erro) — a baseline cresceria por
// motivo benigno, que é como um gate morre. A forma 2 são 13 sítios e 13/13 alcançáveis.
// O porquê completo está no cabeçalho de `@/lib/gates/erro-colapsado-em-vazio`.
//
// Por que AST e não texto: a pergunta "o componente trata o erro?" respondida por grep de
// `error` dá FALSO NEGATIVO justamente nos piores casos — `text-status-error` do Tailwind
// casa e o arquivo passa. A pergunta certa é se a DESESTRUTURAÇÃO liga `error`, e só o
// parser responde. De brinde, comentário não é código para o parser: a prosa que DESCREVE o
// defeito (há bastante, nos arquivos corrigidos) não dispara o fiscal — o problema que o
// stripper compartilhado existe para resolver nos gates textuais aqui não existe.

const RAIZ = resolve(__dirname, '../..');
const DIRS = ['src'];
const EXT = /\.(ts|tsx)$/;
const IGNORAR = /(\.test\.|_test\.|\.d\.ts$|__tests__|\.stories\.)/;

function listarFontes(dir: string, acc: string[] = []): string[] {
  for (const nome of readdirSync(resolve(RAIZ, dir))) {
    const rel = join(dir, nome);
    const abs = resolve(RAIZ, rel);
    const st = statSync(abs);
    if (st.isDirectory()) {
      if (nome === 'node_modules' || nome === '.git') continue;
      listarFontes(rel, acc);
    } else if (EXT.test(nome) && !IGNORAR.test(rel)) {
      acc.push(rel);
    }
  }
  return acc;
}

// BASELINE POR CONTAGEM, não por caminho (mesma decisão do gate de paginação artesanal):
// baseline por arquivo aceitaria um 2º sítio no mesmo arquivo em silêncio. A lista só
// ENCOLHE, e encolhe registrada — diminuir também reprova, pedindo a atualização.
//
// DÍVIDA (2026-09-07): estes 36 sítios de auto-ocultação (+ 9 de retorno afirmativo, na
// baseline de baixo) são a classe medida, não sítios aprovados. A fatia
// de maior dano saiu nesta leva (banner de saúde de dados, alertas de fluxo de caixa,
// painel de saúde da carteira) porque neles a ausência AFIRMA segurança e o dano estava
// medido em prod. O resto sai por domínio, e a ordem é por dano — não por facilidade.
//
// QUITADO nesta leva — o IRMÃO da classe: ausente degradado para VAZIO, em vez de erro
// virando silêncio. Os dois consumidores de `useMyActiveCoverage` que faziam
// `(coverage ?? [])` sem ler `error` passaram a usar `useCarteirasQueEuCubro()`, que
// devolve os ids E o estado da leitura. O gatilho não era dano em prod — `carteira_coverage`
// tem 0 linhas (psql-ro, 2026-08-22) — e sim o PRIMEIRO cadastro de cobertura, a partir do
// qual a carteira coberta sumiria calada de sugestões, scores, plano tático e copilot.
//
// QUITADA em 2026-08-23 — a fatia dos CARDS DE DASHBOARD (5 sítios, 5 arquivos): Radar,
// placar MTD do closer, breakdown de visitas, resumo 360 do cliente e badge de tier.
// A ordem saiu do denominador medido em prod (psql-ro), não da severidade herdada do
// briefing — que apontava o ClosersMtdHero como o pior por ser "a linha do defeito
// original" e errou o alvo, exatamente como o ranking herdado do CoveragePanel errara em
// 2026-08-22:
//   · RadarKpis            → `radar_empresas` com 526.176 empresas, 523.180 `a_contatar`,
//                            lote 2026-05 `complete`. ÚNICO com dano VIVO: apagava, sem
//                            rastro, o resumo de meio milhão de prospects — com a lista
//                            ainda na tela, o que faz o painel parecer só "sem números".
//   · TierClienteBadge     → `cliente_tier_preco` 0 linhas. Dano hoje zero, mas a forma é
//                            a mais cara: AFIRMAVA "Definir tier" e deixava sobrescrever,
//                            por upsert, o tier que não conseguiu ler (preço de partida).
//   · ClosersMtdHero, MinhasVisitasResultadoCard → `route_visits` 0 linhas.
//   · CustomerProfile360Summary                  → `farmer_calls` 0 linhas.
// Os quatro de denominador zero seguem o critério do `useMyActiveCoverage`: o gatilho é o
// PRIMEIRO registro, e o custo de corrigir agora é uma fração do de descobrir depois.
//
// Achado que sobrevive à leva: em `RadarKpis` a ausência de ACESSO chegava como EXCEÇÃO,
// não como NULL — a RPC `radar_kpis` faz `RAISE 'forbidden'` para quem não é gestor/master
// e a rota `/radar` só exige `RequireStaff`. Corrigir a classe sem ver isso teria trocado
// um silêncio por um alarme FABRICADO para todo staff não-gestor. O gate de acesso foi
// para o `enabled` do hook, onde a negativa vira `desabilitada` — estado que `naoConsegui`
// exclui de propósito — em vez de virar aviso.
//
// CRESCEU EM 2026-09-07 (+7 arquivos, +8 sítios) e o crescimento é ACHADO, não regressão: o
// detector passou a seguir o resultado do hook por UMA indireção (`const q = useQuery(...)` e,
// adiante, `q.data` ou `const { data } = q`). Antes disso a forma por alias era INVISÍVEL — e o
// buraco não era teórico: mover a desestruturação para o statement seguinte derrubava a
// contagem com a linha de silêncio INTACTA, produzindo o MESMO delta do conserto legítimo. O
// gate aprovava a cegueira e o conserto pelo mesmo número
// (docs/historico/a-forma-que-some-e-a-forma-que-mente.md; medido no #2283).
//
// Denominador da fatia, medido ANTES de mexer: 1.266 declarações `const x = use…()` sem
// desestruturação, 123 lendo `x.data`, 100 sem NENHUMA chave de `CHAVES_DE_ERRO`. Não era ~0 —
// por isso endurecer ganhou de só registrar a limitação.
//
// LEIA ANTES DE QUITAR UM DESTES: nem todo sítio novo é auto-ocultação de COMPONENTE.
// `ApprovalQueueSection` e `PosicaoAtualTab` apagam ou mentem na tela; `RadarMapa`,
// `useSinalPositivacao` e o `handleExtrair` da fila são `return` PELADO dentro de effect ou
// handler — que o detector conta como silêncio desde 2026-08-22, semântica pré-existente e não
// classe nova. São a classe MEDIDA, não sítios aprovados.
const BASELINE = new Map<string, number>([
  ["src/components/adminPrime/PrimePlanosTab.tsx", 1],
  ["src/components/customerDashboard/RecomendacoesCliente.tsx", 1],
  ["src/components/dashboard/FollowupsSugeridosCard.tsx", 1],
  ["src/components/des/checkinQualitativo/useCheckinQualitativo.ts", 1],
  // 2→1 (v6 lote 3b, 2026-11-05): o "faltam p/ próxima faixa" passou a sair da posição derivada
  // (posicao-ao-vivo.ts), e a posição desconhecida bloqueia a aba antes — sem `posQuery.data` cru.
  ["src/components/des/simulador/useSimuladorData.ts", 1],
  ["src/components/farmer/ChamadasPendentesNudge.tsx", 1],
  ["src/components/farmer/copilot/OfertaCruaCard.tsx", 1],
  ["src/components/financeiro/cashflow/EventosOnboarding.tsx", 1],
  ["src/components/knowledge-base/ApprovalQueueSection.tsx", 1],
  ["src/components/knowledge-base/RendimentoCalculator.tsx", 1],
  ["src/components/knowledge-base/VersionHistory.tsx", 1],
  // QUITADO (radar frente 4, #3414): o sítio era o `return` pelado do effect de marcadores. Ele saiu da
  // medição porque o effect deixou de ler `q.data` direto (alias perdido: isso sozinho seria CEGAR). O
  // conserto de verdade é o render: falha da camada Leads agora mostra "Não foi possível carregar os
  // leads do mapa", e a de Penetração mostra a sua (prova: `q.isError`/`pen.isError` no JSX de RadarMapa).
  ["src/components/reposicao/cadeiaLogistica/useCadeiaLogistica.ts", 1],
  ["src/components/reposicao/pedidos/useDetalhesModal.ts", 1],
  ["src/components/reposicao/slaFornecedor/useSlaFornecedor.ts", 1],
  ["src/components/skuMapeamento/useSkuMapeamento.ts", 2],
  ["src/components/tarefas/MinhasTarefasCard.tsx", 1],
  ["src/components/tarefas/RecorrentesHojeCard.tsx", 1],
  ["src/components/tintColorSelect/useTintColorSelect.ts", 1],
  ["src/components/unified-order/ExcecaoCreditoDialog.tsx", 1],
  ["src/hooks/useSinalPositivacao.ts", 1],
  // 2→4 (#4413, Codex r2 do PR 2): o `return` da trava do ENVIO NOVO (`linhasComPrecoDesatualizado` sobre o
  // `getProductPrice`, que deriva de `tierPorConta`/`multConfig`). Falso positivo da forma: é bloqueio
  // fail-CLOSED do envio, não auto-ocultação; a falha do tier já tem fallback de propósito (tabela).
  ["src/hooks/useUnifiedOrder.ts", 4],
  ["src/pages/AdminReposicaoAlertas.tsx", 1],
  // 2→1 (fatia #2 do inventário `{data && <X/>}`, 2026-09-06): a query do CICLO passou a
  // desestruturar `status`/`fetchStatus` — chave de CHAVES_DE_ERRO — para alimentar
  // `estadoDeLeitura` + <AvisoLeituraFalhou> nos alertas de pré-disparo. O sítio que sobra é o
  // da fila `atencao`, ainda cega. ⚠️ Este delta de 1 seria IDÊNTICO se eu tivesse trocado a
  // desestruturação por `const q = useQuery(…)`: aí o sítio some porque o detector perde o
  // alias de `data`, sem uma linha de silêncio corrigida (medido no caminho deste PR). O gate
  // não distingue "consertado" de "cegado" — quem encolhe a baseline precisa provar qual dos
  // dois é, e a prova é o `temErro` do sítio.
  // QUITADO (Gerir pedidos vira tela única, pós-#3058): a fila `atencao` desestrutura `isError` e o
  // "Tudo em dia" só aparece com a leitura OK — falha vira "Não consegui checar a fila de atenção"
  // + retry (prova: `atencaoFalhou` no render, e o teste `AdminReposicaoPedidos.alertas-erro-honesto`).
  ["src/pages/FinanceiroMapping.tsx", 1],
  ["src/pages/GovernanceMathParams.tsx", 1],
  ["src/pages/GovernancePermissions.tsx", 1],
  // QUITADO (revisão /sales leva 3 A2, L2-d): 6→4 na leva 2 tinha sido MUDANÇA DE FORMA; o 4→0 agora é
  // CONSERTO. As 4 leituras que o detector via (formas, contato, nomes, endereços Omie), a dos códigos Omie
  // e as duas do dia (vendas, OS) ligam `isError`/`error` e RENDERIZAM a falha: aviso com "Tentar de novo",
  // e nome/contato que não leram travam a impressão. Prova: SalesPrintDashboard.leituras.test.tsx, um caso
  // por leitura, com controle verde. Resíduo honesto: a queryFn de FORMAS degrada conta a conta e não lança
  // — o `isError` dela só cobre exceção inesperada; a falha real já chegava como `contasDegradadas`.
  ["src/pages/Training.tsx", 2],
]);

// BASELINE PRÓPRIA da 2ª forma gateada (`return-afirmativo`), medida em 2026-09-06 sobre
// 1.472 fontes: **13 sítios em 13 arquivos** — e 13/13 ALCANÇÁVEIS (todos os hooks fazem
// `if (error) throw error`). Não há a fatia inerte que faria a baseline virar ruído, que é
// o que manteve `jsx-&&` fora do gate.
//
// UNIDADE DIFERENTE DA DE CIMA, de propósito — os dois números NÃO são comparáveis, não
// some nem subtraia: `contarAutoOcultacao` conta BINDINGS de hook que colapsam
// (`Training.tsx` = 2 porque DOIS hooks distintos guardam o mesmo ternário da linha 150);
// `contarRetornoAfirmativo` conta LINHAS distintas, porque um mesmo `return` é taintado por
// N hooks do componente e contar por hook inflaria (`ToolHistory:174` é UM sítio, não dois).
//
// DÍVIDA, em ordem de dano MEDIDO em prod (o doc traz os denominadores):
//   1. `CompletudeSection` — QUITADO: era o ÚNICO urgente (116 pendências reais viravam ✓
//      verde de "tudo completo" quando `kb_product_specs` não lia — afirmação positiva em
//      superfície de saúde). Hoje ramifica por `estadoDeLeitura` ANTES do loading, com o
//      binding ligando `status` de propósito para o detector SEGUIR vigiando o arquivo.
//   2. os 3 de `.single()` (`kb_documents` 297, `nfe_recebimentos` 47, `promocao_campanha`
//      17) — QUITADOS (#2293): "não encontrado" cobria também "o banco caiu"; hoje
//      ramificam por `PGRST116`.
//   3. os 3 de ferramenta (`user_tools` = 4) — o ÚNICO grupo que ainda resta na baseline
//      (`ToolHistory`, `ToolReports`; `ToolPublicHistory` já saiu). O hook JÁ devolve
//      `null` vs `undefined`; o componente só precisa parar de descartar a distinção, e o
//      resíduo está explicado na nota logo abaixo.
//   4. os 6 de fonte ZERADA — QUITADOS (#2317), antes da primeira linha, como pedia a
//      medição. `ProvasParaAuditar` era o mais perigoso quando enchesse: "Nenhuma prova
//      aguardando auditoria" é afirmação de CONTROLE, e a auditoria sumiria no dia em que
//      a leitura falhasse.
//
// A lista acima foi conferida contra a BASELINE_AFIRMATIVO nesta data — um mapa de dívida
// que lista grupo já quitado é a mesma falha que este gate persegue, só que no comentário.
//
// Dois eixos vizinhos foram medidos junto e vieram ZERO — medido, não presumido:
// `<EmptyState title="…"/>` (texto por ATRIBUTO, sem JsxText) = 0; ternário cujo ramo do
// colapso é afirmativo = 0 (o único candidato, `Training.tsx:150`, tem ramo `null` — é
// `ternario-null`, JÁ na baseline de cima; contá-lo aqui seria contar o mesmo sítio duas
// vezes). O critério estrito não esconde fatia nenhuma.
//
// CRESCEU EM 2026-09-07 (+2) pelo MESMO endurecimento da baseline de cima — a forma por alias
// passou a ser visível. `PosicaoAtualTab` diz "Nenhum dado disponível para <empresa> ·
// T<trimestre>/<ano>" e `ApprovalQueueSection` acende o ✓ VERDE com "Nada pra aprovar" — as
// duas afirmam com especificidade o que a leitura falhada não sabe.
const BASELINE_AFIRMATIVO = new Map<string, number>([
  ["src/components/des/PosicaoAtualTab.tsx", 1],
  ["src/components/knowledge-base/ApprovalQueueSection.tsx", 1],
  // Resíduo MEDIDO, não fix pela metade: a leitura de `user_tools` já ramifica
  // (`estadoDeRegistro`), mas o guard é `!tool || !healthMetrics` e `healthMetrics` deriva
  // de `useToolEvents` — a query IRMÃ, que ainda engole o erro no default `= []` do binding.
  // `tool_events` é uma das fontes ZERADAS (0 linhas) que a medição de 2026-09-06 separou
  // para depois; quando ela for tratada, estes dois zeram e saem daqui.
  ["src/pages/ToolHistory.tsx", 1],
  ["src/pages/ToolReports.tsx", 1],
]);

describe('gate: erro colapsado em vazio', () => {
  const fontes = listarFontes(DIRS[0]);

  // ORÇAMENTO DA VARREDURA — medido 2026-09-07 nesta M2 8GB (issue #2311).
  //
  // Os dois `it` que varrem as fontes são o 1º e o 2º testes MAIS LENTOS da suíte inteira
  // (8.134 testes): 12.643ms e 10.263ms. O 3º colocado fica em 9.820ms e NENHUM outro teste
  // do repo passa de 15s. Medido para o pior deles, do mais limpo ao mais real:
  //   2,05 ms/fonte fora do runner (bun/JSC e node/V8 concordam) · 3,32 ms/fonte no vitest
  //   isolado · 8,58 ms/fonte no vitest sob a suíte COMPLETA (contenção entre workers).
  // Contra o `testTimeout: 20000` global sobra 1,58× — folga fina demais para a variância de
  // uma máquina de dev saturada, e foi ela que estourou em 2026-09-06 (21.754ms). O teto
  // global não é orçamento desta classe: nasceu no #271 dimensionado para cold-start de
  // RENDER, com 195 arquivos de teste no repo (hoje 786).
  //
  // O teto é POR FONTE e não um número fixo, porque a causa que aperta sozinha é o repo
  // crescer: assim ele acompanha o denominador sem afrouxar o custo UNITÁRIO, que é o que
  // denuncia regressão do detector. O piso mantém o orçamento SEMPRE acima do global —
  // teto abaixo do global ENCURTARIA a folga em vez de ampliá-la, que é exatamente como o
  // `it(..., 15000)` removido em docs/historico/flaky-sob-carga-teto-e-custo.md criava
  // falsa leitura de folga.
  //
  // Em 2026-09-26 o custo por fonte caiu ~62% no vitest isolado (o Proxy de interop do `typescript`
  // saiu do laço quente, e a fonte sem hook nem `data` sai no atalho do detector, sem parse):
  // docs/historico/proxy-de-interop-no-laco-quente.md. O teto fica onde está — é teto, não
  // orçamento a gastar, e agora com folga ainda maior.
  const MS_POR_FONTE_TETO = 40; // 4,7× o pior medido sob contenção (8,58 ms/fonte)
  const ORCAMENTO_VARREDURA_MS = Math.max(20_000, fontes.length * MS_POR_FONTE_TETO);

  // UM parse por fonte, dividido pelos dois `it` de varredura: os dois contam formas diferentes
  // sobre o MESMO `acharColapsos`, e cada um refazia o AST de todas as fontes do zero — no CI,
  // 3,3–5,6s o primeiro e 2,5–4,1s o segundo (8 execuções, 2026-09-25). Preguiçoso de propósito: quem roda
  // primeiro paga o parse inteiro e o outro lê o memo; rodar só um deles (`-t`) continua pagando.
  // Por isso o orçamento acima fica nos DOIS: ele é do custo do parse, não de qual `it` o paga.
  const sitiosPorFonte = new Map<string, SitioColapso[]>();
  function sitiosDe(rel: string): SitioColapso[] {
    let sitios = sitiosPorFonte.get(rel);
    if (sitios === undefined) {
      sitios = acharColapsos(readFileSync(resolve(RAIZ, rel), 'utf8'), rel);
      sitiosPorFonte.set(rel, sitios);
    }
    return sitios;
  }

  // O parse enche o memo CEDENDO o event loop entre as fontes. Num `it` síncrono ele era UM
  // bloqueio — 3,5s sob carga em 2026-10-05, 63–70s sob thrashing em 2026-09-25 (antes do memo e do
  // atalho) —, e acima de 60s o RPC do vitest estoura: `test` rc=1 sem teste falhando
  // (src/test/loop-livre.ts). Memoizado como PROMISE: o primeiro `it` que chegar dispara, os outros
  // esperam a mesma — e o pulso dela é o que a guarda lê, seja qual for a ordem.
  let varredura: Promise<Pulsos<void>> | undefined;
  const varrerFontes = () =>
    (varredura ??= contarPulsos(async () => {
      for await (const rel of emFatias(fontes)) sitiosDe(rel);
    }));

  // `Test timed out in Nms` não nomeia causa nenhuma — e teto maior só ajuda se PRESERVA o
  // diagnóstico (mesma lição do doc acima). Isto imprime, na falha, o discriminante das três
  // hipóteses que a #2311 deixou abertas: carga, crescimento do repo, ou custo do detector.
  function armarDiagnosticoDeVarredura(): void {
    const inicio = performance.now();
    const jaVarridas = sitiosPorFonte.size;
    onTestFailed(() => {
      const ms = performance.now() - inicio;
      // Só as fontes varridas NESTE `it` medem o detector — as do memo, o outro `it` já pagou.
      // VARRIDAS, não parseadas: a que o atalho do detector descarta entra no memo sem parse.
      const varridas = sitiosPorFonte.size - jaVarridas;
      if (varridas === 0) {
        console.error(
          `\n[#2311] varredura: as ${fontes.length} fontes vieram do memo (o outro \`it\` de varredura ` +
            `pagou a varredura) — o tempo deste \`it\` não mede o detector.`,
        );
        return;
      }
      const porFonte = ms / varridas;
      console.error(
        `\n[#2311] varredura: ${varridas} de ${fontes.length} fontes varridas neste \`it\` em ${Math.round(ms)}ms = ` +
          `${porFonte.toFixed(2)} ms/fonte (orçamento ${ORCAMENTO_VARREDURA_MS}ms a ${MS_POR_FONTE_TETO} ms/fonte).\n` +
          `  Referência por fonte VARRIDA (~1/3 é parseada), medida 2026-09-26 num container de 4 vCPU:\n` +
          `  0,7 fora do runner · 0,75 no vitest isolado. Sob a suíte completa, só ESTIMADA: ~2, pela razão\n` +
          `  suíte÷isolado de 2,6× medida na M2 em 2026-09-07. As referências daquela data mediam o detector\n` +
          `  de ANTES (Proxy de interop no laço, sem atalho): não compare com elas.\n` +
          `  ms/fonte DENTRO da referência  → foi CARGA da máquina; o detector está íntegro.\n` +
          `  ms/fonte ACIMA da referência   → é o DETECTOR (acharColapsos), e teto maior só esconde.\n` +
          `  fontes muito acima de 1.489    → o REPO cresceu; suba MS_POR_FONTE_TETO apenas se o\n` +
          `                                   custo unitário continuar dentro da referência.`,
      );
    });
  }

  it('o walker enxerga o repo — varredura vazia seria verde por CEGUEIRA', () => {
    expect(fontes.length, 'walker listou fontes de menos — glob/recursão quebrada').toBeGreaterThan(1000);
    expect(fontes, 'o alvo corrigido sumiu da varredura').toContain('src/components/dataHealth/DataHealthBanner.tsx');
    expect(fontes, 'a raiz de páginas sumiu da varredura').toContain('src/pages/FarmerCalls.tsx');
  });

  it('a varredura cede o event loop do worker — o pulso bate DURANTE o parse das fontes', async () => {
    const p = await varrerFontes();
    expect(p.batidas, descreverPulsos(p)).toBeGreaterThanOrEqual(2);
  }, ORCAMENTO_VARREDURA_MS);

  it('nenhum sítio NOVO de auto-ocultação, e a baseline não encolhe sem registro', async () => {
    armarDiagnosticoDeVarredura();
    await varrerFontes();
    const medido = new Map<string, number>();
    for (const rel of fontes) {
      const n = contarAutoOcultacaoEm(sitiosDe(rel));
      if (n > 0) medido.set(rel, n);
    }

    const reintroducoes: string[] = [];
    for (const [arquivo, n] of medido) {
      const base = BASELINE.get(arquivo) ?? 0;
      if (n > base) reintroducoes.push(`${arquivo} (${base}→${n})`);
    }
    const quitados: string[] = [];
    for (const [arquivo, base] of BASELINE) {
      const n = medido.get(arquivo) ?? 0;
      if (n < base) quitados.push(`${arquivo} (${base}→${n})`);
    }

    expect(
      reintroducoes,
      'Hook cujo `data` é lido SEM o `error` do mesmo hook e vira `return null`: o erro ' +
      'de leitura fica indistinguível do vazio, e numa tela de alerta/saúde a ausência ' +
      'AFIRMA segurança. Use `estadoDeLeitura`/`naoConsegui` de @/lib/leitura e mostre ' +
      '<AvisoLeituraFalhou> nos estados `erro`/`sem-rede`. ' +
      `Arquivos (baseline→medido): ${reintroducoes.join(', ')}`,
    ).toEqual([]);

    expect(
      quitados,
      'Sítio da classe foi corrigido — ATUALIZE a BASELINE deste gate (a lista só ' +
      `encolhe registrada). Arquivos (baseline→medido): ${quitados.join(', ')}`,
    ).toEqual([]);
  }, ORCAMENTO_VARREDURA_MS);

  it('calibração: a assinatura casa o controle PRÉ-fix do #1859', () => {
    // Verbatim do MixGapCard antes do #1859 (git show 588aa2ad8~1) — reduzido ao miolo.
    const preFix = `
      export function MixGapCard() {
        const { data } = useMyMixGap();
        const totalComGap = data?.totalComGap ?? 0;
        useEffect(() => { if (totalComGap > 0) track('carteira.mixgap_visto', { totalComGap }); }, [totalComGap]);
        if (!data || data.totalComGap === 0) return null;
        return <Card>{data.totalComGap}</Card>;
      }`;
    expect(contarAutoOcultacao(preFix, 'MixGapCard.tsx'), 'a assinatura deixou de casar o defeito original').toBe(1);
  });

  it('calibração: a assinatura NÃO casa o controle PÓS-fix — senão é varredura teatro', () => {
    const posFix = `
      export function MixGapCard() {
        const { data, error, isLoading } = useMyMixGap();
        const semAcesso = !isLoading && !error && data == null;
        if (semAcesso) return null;
        if (error) return <Erro />;
        return <Card>{data!.totalComGap}</Card>;
      }`;
    expect(contarAutoOcultacao(posFix, 'MixGapCard.tsx'), 'falso positivo: o pós-fix lê `error` e ainda assim casou').toBe(0);
  });

  it('o gate lê CÓDIGO, não prosa — o defeito descrito em comentário não conta', () => {
    const soComentario = `
      /**
       * Isto aqui é a descrição do defeito:
       *   const { data } = useMyMixGap();
       *   if (!data) return null;
       */
      export function Card() {
        const { data, error } = useMyMixGap();
        if (error) return <Erro />;
        return <div>{data?.n}</div>;
      }`;
    expect(contarAutoOcultacao(soComentario, 'Card.tsx'), 'o fiscal casou PROSA — trocaram o AST por regex?').toBe(0);
  });

  it('o atalho do detector NÃO cega: nome escrito com escape unicode ainda é parseado', () => {
    // `acharColapsos` pula, sem parsear, a fonte sem `use[A-Z]` ou sem `data` no texto CRU. O `.text`
    // do identificador sai do escape já decodificado, então callee e `data` escritos com escape só
    // chegam ao parser pela cláusula `\u` do atalho — e só estas fixtures a fiscalizam: nenhum sítio
    // do repo usa escape, e a baseline não perceberia a cláusula sumir.
    // A barra vem de `fromCharCode` para que nenhuma camada (editor, ferramenta de escrita,
    // transpilador) decodifique o escape ANTES do parser do TS: com a sequência literal aqui, a
    // fixture pode chegar cozida e provar o caso comum em vez do escape (aconteceu ao escrevê-la).
    const B = String.fromCharCode(92);
    const calleeEscapado = `
      export function Painel() {
        const { data } = ${B}u0075seAlgo();
        if (!data) return null;
        return <div>{data.total}</div>;
      }`;
    const dataEscapado = `
      export function Painel() {
        const q = useAlgo();
        if (!q.d${B}u0061ta) return null;
        return <div>ok</div>;
      }`;
    expect(/use[A-Z]/.test(calleeEscapado), 'fixture cozida: o callee perdeu o escape').toBe(false);
    expect(dataEscapado.includes('data'), 'fixture cozida: o `data` perdeu o escape').toBe(false);
    expect(contarAutoOcultacao(calleeEscapado, 'Painel.tsx'), 'callee com escape sumiu — a cláusula `\\u` do atalho caiu?').toBe(1);
    expect(contarAutoOcultacao(dataEscapado, 'Painel.tsx'), '`data` com escape sumiu — a cláusula `\\u` do atalho caiu?').toBe(1);
  });

  it('a derivada não escapa: o silêncio pendurado em `const x = data?.find(...)` conta', () => {
    // Foi assim que o DataHealthBanner escapou da 1ª versão da varredura.
    const derivada = `
      export function Banner({ source }: { source: string }) {
        const { data } = useDataHealth();
        const check = data?.find(c => c.source === source);
        if (!check || check.status === 'ok') return null;
        return <div>{check.message}</div>;
      }`;
    expect(contarAutoOcultacao(derivada, 'Banner.tsx'), 'a propagação por derivada regrediu').toBe(1);
  });

  it('`...rest` pode carregar o error — não afirmar o colapso (precisão > recall)', () => {
    const comRest = `
      export function Card() {
        const { data, ...resto } = useX();
        if (!data) return null;
        return <div>{resto.isError}</div>;
      }`;
    expect(contarAutoOcultacao(comRest, 'Card.tsx')).toBe(0);
  });

  it('o card do #1859 não volta para dentro do && de uma query IRMÃ (FarmerCalls)', () => {
    // A revisão retroativa achou o defeito principal FORA do componente: `<MixGapCard />`
    // morava dentro de `{positivacao && (…)}`, e como as duas RPCs saem pelo MESMO
    // PostgREST a falha correlacionada é o caso COMUM — os três estados novos ficavam
    // inacessíveis justamente na situação que os motivou. A lição que isto gateia: um
    // teste de componente ISOLADO não prova o estado que o HOST decide.
    const fonte = readFileSync(resolve(RAIZ, 'src/pages/FarmerCalls.tsx'), 'utf8');
    const presos = acharColapsos(fonte, 'src/pages/FarmerCalls.tsx')
      .filter((s) => s.colapsos.length > 0);
    expect(
      presos.map((s) => `${s.hook}(${s.aliasData}) → ${s.colapsos.map((x) => x.forma).join(',')}`),
      'uma leitura sem `error` voltou a esconder bloco em FarmerCalls — o MixGapCard pode ' +
      'estar preso de novo no && de uma query irmã',
    ).toEqual([]);
  });

  // ─────────────────────────────────────────────────────────────────────────────────────
  // 2ª FORMA GATEADA: `return-afirmativo` — o colapso que MENTE em vez de sumir.
  // ─────────────────────────────────────────────────────────────────────────────────────

  it('nenhum sítio NOVO de `return` afirmativo, e a baseline não encolhe sem registro', async () => {
    armarDiagnosticoDeVarredura();
    await varrerFontes();
    const medido = new Map<string, number>();
    for (const rel of fontes) {
      const n = contarRetornoAfirmativoEm(sitiosDe(rel));
      if (n > 0) medido.set(rel, n);
    }

    const reintroducoes: string[] = [];
    for (const [arquivo, n] of medido) {
      const base = BASELINE_AFIRMATIVO.get(arquivo) ?? 0;
      if (n > base) reintroducoes.push(`${arquivo} (${base}→${n})`);
    }
    const quitados: string[] = [];
    for (const [arquivo, base] of BASELINE_AFIRMATIVO) {
      const n = medido.get(arquivo) ?? 0;
      if (n < base) quitados.push(`${arquivo} (${base}→${n})`);
    }

    expect(
      reintroducoes,
      'Hook cujo `data` é lido SEM o `error` do mesmo hook e vira `return <texto>`: a falha ' +
      'de leitura não some — ela AFIRMA. "Não encontrado"/"tudo completo" é o que o usuário ' +
      'lê quando o banco caiu. Leia o `error` do hook e ramifique: `data === null` (não ' +
      'achei ESTE id) ≠ `undefined` + erro (não consegui ler). Use `estadoDeLeitura` de ' +
      `@/lib/leitura e <AvisoLeituraFalhou>. Arquivos (baseline→medido): ${reintroducoes.join(', ')}`,
    ).toEqual([]);

    expect(
      quitados,
      'Sítio da 3ª forma foi corrigido — ATUALIZE a BASELINE_AFIRMATIVO (a lista só encolhe ' +
      `registrada). Arquivos (baseline→medido): ${quitados.join(', ')}`,
    ).toEqual([]);
  }, ORCAMENTO_VARREDURA_MS);

  it('calibração: casa o pior sítio medido — o ✓ VERDE que a falha acende', () => {
    // Verbatim reduzido de src/components/knowledge-base/CompletudeSection.tsx:24.
    // `useCompletude` faz `if (error) throw error` sobre `kb_product_specs`: quando a leitura
    // falha, `isLoading` é false, `data` é undefined, e a tela afirma saúde com semáforo
    // verde. Medido em prod (2026-09-06): 119 fichas aprovadas, 116 com campo faltando.
    const verdeNaFalha = `
      export function CompletudeSection() {
        const { data, isLoading } = useCompletude();
        if (isLoading) return <Loader2 className="animate-spin" />;
        if (!data || data.length === 0) return (
          <Card>
            <CheckCircle2 className="text-status-success" />
            Todas as fichas aprovadas estão completas nos dados importantes.
          </Card>
        );
        return <ul>{data.map(f => <li key={f.id}>{f.nome}</li>)}</ul>;
      }`;
    expect(
      contarRetornoAfirmativo(verdeNaFalha, 'CompletudeSection.tsx'),
      'a assinatura deixou de casar o pior sítio da classe',
    ).toBe(1);
  });

  it('calibração: NÃO casa o pós-fix que LÊ o erro — senão é varredura teatro', () => {
    const posFix = `
      export function CompletudeSection() {
        const { data, error, isLoading } = useCompletude();
        if (isLoading) return <Loader2 className="animate-spin" />;
        if (error) return <AvisoLeituraFalhou />;
        if (!data || data.length === 0) return <Card>Todas as fichas estão completas.</Card>;
        return <ul>{data.map(f => <li key={f.id}>{f.nome}</li>)}</ul>;
      }`;
    expect(
      contarRetornoAfirmativo(posFix, 'CompletudeSection.tsx'),
      'falso positivo: o pós-fix lê `error` e ainda assim casou',
    ).toBe(0);
  });

  it('o recorte NÃO é "todo return com texto": sem texto visível não conta', () => {
    // A guarda existe para não transformar loading/estrutura legítimos em achado. Um
    // `return <Skeleton/>` sob a mesma condição não AFIRMA nada — não há frase para mentir.
    const semTexto = `
      export function Card() {
        const { data } = useX();
        if (!data) return <PageSkeleton variant="lista" />;
        return <div>{data.n}</div>;
      }`;
    expect(
      contarRetornoAfirmativo(semTexto, 'Card.tsx'),
      'o gate passou a casar JSX sem texto — o recorte virou "todo return", que pega ' +
      'skeleton e empty state legítimo',
    ).toBe(0);
  });

  it('DEDUP por linha: um mesmo `return` taintado por 2 hooks é UM sítio, não dois', () => {
    // Foi a armadilha de contagem da medição: contar por hook inflaria `ToolHistory:174`
    // para 2. A unidade desta baseline é (arquivo, linha) — e é por isso que ela NÃO é
    // comparável com a de auto-ocultação, que conta BINDINGS.
    const doisHooks = `
      export function ToolHistory() {
        const { data: tool } = useUserToolDetail(id);
        const { data: healthMetrics } = useToolHealth(id);
        if (!tool || !healthMetrics) return (<div><p>Ferramenta não encontrada</p></div>);
        return <div>{tool.nome}</div>;
      }`;
    expect(
      contarRetornoAfirmativo(doisHooks, 'ToolHistory.tsx'),
      'a dedup por (arquivo, linha) regrediu — a baseline vai inflar por hook',
    ).toBe(1);
    expect(
      acharColapsos(doisHooks, 'ToolHistory.tsx')
        .flatMap((s) => s.colapsos.filter((c) => c.forma === 'return-afirmativo')).length,
      'o detector precisa CONTINUAR vendo o sítio por cada hook — a dedup é do CONTADOR, ' +
      'não do walker (quem investiga quer saber quais hooks tocam a guarda)',
    ).toBe(2);
  });

  it('as duas baselines são independentes — a forma nova não contamina a antiga', () => {
    const soAfirmativo = `
      export function Card() {
        const { data } = useX();
        if (!data) return <p>Nada encontrado</p>;
        return <div>{data.n}</div>;
      }`;
    expect(contarAutoOcultacao(soAfirmativo, 'Card.tsx'), 'return afirmativo vazou para a baseline de auto-ocultação').toBe(0);
    expect(contarRetornoAfirmativo(soAfirmativo, 'Card.tsx')).toBe(1);

    const soNull = `
      export function Card() {
        const { data } = useX();
        if (!data) return null;
        return <div>{data.n}</div>;
      }`;
    expect(contarAutoOcultacao(soNull, 'Card.tsx')).toBe(1);
    expect(contarRetornoAfirmativo(soNull, 'Card.tsx'), 'auto-ocultação vazou para a baseline afirmativa').toBe(0);
  });

  // ── A INDIREÇÃO DO ALIAS (2026-09-07) ───────────────────────────────────────────────
  // O buraco medido no #2283: o detector só reconhecia o sítio quando a desestruturação
  // acontecia NA PRÓPRIA CHAMADA. Mover para o statement seguinte fazia a contagem CAIR com
  // a linha de silêncio intacta — e o delta era IDÊNTICO ao do conserto legítimo, então a
  // baseline aprovava a cegueira e o conserto pelo mesmo número.
  const SILENCIO = 'if (!pedidos) return null;';

  it('refactor SEM desestruturação não derruba a contagem — o buraco do #2283', () => {
    const direto = `
      export function Painel() {
        const { data: pedidos } = usePedidos();
        ${SILENCIO}
        return <div>{pedidos.length}</div>;
      }`;
    const porAlias = `
      export function Painel() {
        const q = usePedidos();
        const { data: pedidos } = q;
        ${SILENCIO}
        return <div>{pedidos.length}</div>;
      }`;
    const semDesestruturar = `
      export function Painel() {
        const q = usePedidos();
        if (!q.data) return null;
        return <div>{q.data.length}</div>;
      }`;

    expect(contarAutoOcultacao(direto, 'Painel.tsx'), 'controle: a forma direta precisa contar 1').toBe(1);
    expect(
      contarAutoOcultacao(porAlias, 'Painel.tsx'),
      'mover a desestruturação para o statement seguinte NÃO pode zerar o sítio — a linha de ' +
      'silêncio continua lá, e o gate estaria aprovando cegueira com o delta do conserto',
    ).toBe(1);
    expect(
      contarAutoOcultacao(semDesestruturar, 'Painel.tsx'),
      'ler `q.data` direto, sem desestruturar em lugar nenhum, é o mesmo sítio',
    ).toBe(1);
  });

  it('a regra de CHAVES_DE_ERRO vale pelo alias: ler `q.error`/`q.status` ABSOLVE', () => {
    const porPropriedade = `
      export function Painel() {
        const q = usePedidos();
        if (q.error) return <Erro/>;
        if (!q.data) return null;
        return <div>{q.data.length}</div>;
      }`;
    const porDesestruturacao = `
      export function Painel() {
        const q = usePedidos();
        const { data: pedidos, status } = q;
        ${SILENCIO}
        return <div>{pedidos.length}</div>;
      }`;
    expect(contarAutoOcultacao(porPropriedade, 'Painel.tsx'), '`q.error` prova acesso ao estado de falha').toBe(0);
    expect(contarAutoOcultacao(porDesestruturacao, 'Painel.tsx'), '`status` está em CHAVES_DE_ERRO — absolve igual').toBe(0);
  });

  it('o análogo do `...rest` pelo alias: passar `q` adiante não afirma o colapso', () => {
    const rest = `
      export function Painel() {
        const q = usePedidos();
        const { data: pedidos, ...resto } = q;
        ${SILENCIO}
        return <div>{pedidos.length}</div>;
      }`;
    const repassado = `
      export function Painel() {
        const q = usePedidos();
        if (!q.data) return null;
        return <Filho q={q}/>;
      }`;
    expect(contarAutoOcultacao(rest, 'Painel.tsx'), '`...resto` pode carregar o error — precisão > recall').toBe(0);
    expect(
      contarAutoOcultacao(repassado, 'Painel.tsx'),
      'entregar `q` inteiro torna as chaves não-enumeráveis AQUI — mesma regra do `...rest`',
    ).toBe(0);
  });

  it('a derivada continua propagando pelo alias, e OUTRA FONTE não contamina', () => {
    const derivada = `
      export function Painel() {
        const q = usePedidos();
        const check = q.data?.find((p) => p.urgente);
        if (!check) return null;
        return <div>{check.id}</div>;
      }`;
    expect(contarAutoOcultacao(derivada, 'Painel.tsx'), 'o ponto fixo precisa enxergar `q.data` como raiz').toBe(1);

    // `outraQ` é uma query NOVA, com error PRÓPRIO — não é derivada do data de `q`. Sem esta
    // regra, `if (outraQ.isLoading) return null` (guarda de CARREGAMENTO) virava colapso de
    // leitura: 4 sítios falsos em `useExcecoesGestor.ts`, por colisão do nome `data`.
    const outraFonte = `
      export function Painel() {
        const q = usePedidos();
        const outraQ = usePerfis({ chave: q.data });
        if (outraQ.isLoading) return null;
        return <div>{q.data?.length}</div>;
      }`;
    expect(
      contarAutoOcultacao(outraFonte, 'Painel.tsx'),
      'guarda sobre o ESTADO de outra query não é colapso da leitura desta — baseline que ' +
      'cresce por motivo benigno é como um gate morre',
    ).toBe(0);
  });

  it('a forma `jsx-&&` é detectada mas NÃO gateada — a distinção é deliberada', () => {
    const host = `
      export function Page() {
        const { data: positivacao } = useMyPositivacao();
        return <div>{positivacao && (<MixGapCard />)}</div>;
      }`;
    expect(contarAutoOcultacao(host, 'Page.tsx'), 'jsx-&& não pode entrar na baseline gateada').toBe(0);
    expect(
      acharColapsos(host, 'Page.tsx')[0]?.colapsos[0]?.forma,
      'o detector precisa CONTINUAR enxergando a forma jsx-&& (ela é o segundo front, medido)',
    ).toBe('jsx-&&');
  });
});
