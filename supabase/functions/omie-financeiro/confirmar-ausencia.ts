// Confirmação DIRIGIDA de ausência (v1.32) — revisão Codex de 02/12 (P0 de baixa VIVA tratada como ausente).
//
// Até a v1.31 a ausência era INFERIDA da varredura paginada: ao completar o ciclo, toda linha da janela com
// `updated_at` anterior ao arranque ganhava a falta. Toda falha de COBERTURA da varredura virava ausência:
// a mesma nCodBaixa mudando de data para fora da janela, a sonda que salta uma página quando o total declarado
// cresce, uma inserção que desloca X para uma página já lida, `filtro_data_ate` manual numa retomada, o `desde`
// que recua no fim do mês, a virada de meia-noite, a última página `[]`, a página repetida, a data ilegível.
// Cada uma é um jeito diferente de NÃO VER — e não ver não prova ausência (ausente ≠ zero).
//
// Agora a varredura só ELEGE candidatas. Ausente é só a candidata que uma releitura INDEPENDENTE do seu
// título (`ListarMovimentos` filtrado por `nCodTitulo`, com a régua estrita de `lerTitulo`) confirma que o
// Omie não tem mais. A RPC marca/remove só as chaves confirmadas aqui (db/2026-12-02-fin-movimentos-ausencia-
// confirmada.sql). Nenhum dos caminhos acima confirma: a releitura por título não depende de página, janela,
// data nem cursor da varredura.
//
// Fail-closed (precisão > recall): candidata sem título, título com leitura incoerente/recusada, chave
// ilegível no título, falta de budget ⇒ NÃO confirmada (não marca neste ciclo; volta a
// ser candidata no próximo). Nunca lança.
//
// 2ª rodada Codex (02/12) — a marca JÁ tira a baixa da DRE-caixa (caixa-por-baixa.ts pula `ausente_omie_desde`),
// então a 1ª falta também é money-path:
// - o título é lido DUAS vezes e as duas leituras têm de devolver o MESMO conjunto de chaves (uma baixa que muda
//   de página entre p2 e p3 da mesma leitura passa por todas as contagens);
// - zero explícito na p1 ("título excluído") NÃO confirma — não há como distingui-lo de uma resposta degradada;
// - título com movimento que o gravador não grava (data ilegível) ou linha BANCÁRIA sem nCodBaixa é dúvida: a
//   baixa pode estar ali sob outra chave, que o caixa por baixa não lê;
// - candidata JÁ marcada que a releitura prova viva tem a marca limpa (senão segue fora do caixa).
//
// 3ª rodada Codex (02/12):
// - chave REPETIDA dentro de uma leitura (a mesma baixa em duas páginas fecha a contagem e esconde outra) torna
//   a leitura incoerente — o conjunto de chaves só vale com chaves únicas;
// - a dúvida é verificada nas DUAS leituras, e é lista BRANCA: movimento sem nCodBaixa só é aceito se for da
//   ótica do título ou de previsão (sem grupo, ou grupo bancário, sem id = dúvida);
// - a confirmação NÃO grava nada: um payload degradado (grupo/valor omitidos) regravado tiraria a baixa viva da
//   DRE sem marca. Data que mudou no Omie segue para o incremental/re-foto, como antes da v1.32;
// - prova positiva de vida vale de QUALQUER leitura coerente (a limpeza da marca é o lado seguro).
//
// 4ª rodada Codex (02/12): candidata pelo HASH (sem nCodBaixa, chave >= 0) NUNCA confirma — o hash muda com
// qualquer campo do payload (grupo omitido, ID que passa a vir), então "o hash sumiu" não prova que a baixa sumiu.
// Só a chave -nCodBaixa (identidade do Omie) é confirmável. Repetição conta QUALQUER chave do movimento; a lista
// branca é de grupos EXATOS; uma chave ilegível não apaga a prova de vida das outras linhas.
//
// 8ª rodada Codex + revisão Fable (02/12) — ÂNCORA DE VALOR. Remendar a coerência da paginação não converge: cada
// rodada achou outra mutação (linha do título que muda cStatus/valor entre páginas e reaparece no lugar da baixa
// viva; baixa com id que volta sem id; e a omissão COERENTE, em que o Omie devolve só a linha do título com
// contagens que fecham). A âncora não depende da paginação: cada leitura tem de trazer EXATAMENTE UMA linha do
// título (sem nCodBaixa, CONTA_A_RECEBER/CONTA_A_PAGAR) e o `nValLiquido` dela tem de fechar, NO CENTAVO, com a
// soma do `nValPago` das linhas COM nCodBaixa. Num estorno real o líquido do título cai e fecha com o que restou;
// com uma baixa viva escondida o título declara mais do que está visível ⇒ dúvida. Resíduo aceito: o Omie mentir o
// valor do próprio título. Medido no espelho (02/12): o `nValPago` do título é o PRINCIPAL (sem juros/multa, com
// desconto) e fecha só em ~85% dos títulos; o `nValLiquido` fecha em 481/484 (colacor), 191/191 (colacor_sc) e
// 1.300/1.312 (oben) — os poucos que não fecham são dúvida (precisão > recall). Igualdade exata em centavos: a
// tolerância de 0,01 deixava confirmar uma baixa viva de R$ 0,01 escondida (Fable), e a exata fecha os mesmos títulos.
// 9ª rodada Codex (a âncora sozinha não basta):
// - páginas de duas VERSÕES do título (p2 antes de um estorno+inclusão, p3 depois) somam o mesmo líquido e escondem
//   uma viva ⇒ as linhas COM nCodBaixa têm de vir numa ÚNICA página (uma resposta é um instante; em prod a p1 traz o
//   título e a p2 as baixas, 100 por página);
// - uma linha com id de OUTRO grupo (previsão, a ótica bancária do outro lado, o próprio título com id) pagava a
//   diferença ⇒ só soma a ótica bancária do título (CR → CONTA_CORRENTE_REC, CP → CONTA_CORRENTE_PAG); outro grupo
//   com id é dúvida. Medido no espelho: 100% das baixas seguem esse par;
// - `nValPago` negativo ou com fração de centavo (o arredondamento por linha compensa uma viva de centavos) é dúvida.
//   Medido: nenhum no espelho. Resíduo de fonte: um par +x/−x ESCONDIDO não é detectável pela âncora — aceito porque
//   o Omie não entrega baixa negativa (0 em ~69 mil) e a premissa é imposta no que é visto. Também aceito: uma baixa
//   viva de VALOR ZERO escondida confirma (não muda a soma) — o espelho grava `valor` 0 e a DRE-caixa filtra
//   `valor > 0`, efeito nulo no caixa;
// - uma chave vista viva em QUALQUER título relido no passe não é confirmada (o vínculo título↔baixa do espelho pode
//   estar defasado, e a RPC marca por empresa+chave); a marcada vista assim também tem a marca limpa. Resíduo: a baixa
//   que mudou de título e cujo título novo NÃO foi relido no passe (premissa não verificada: o Omie mover nCodBaixa).
// 10ª rodada Codex:
// - a candidata leva a sua ótica (`grupo`): CR e CP com o mesmo código não se confirmam um pelo outro;
// - a baixa somada tem de ter o tipo do gravador coerente com a ótica (natureza R numa PAG grava como entrada);
// - o veto e a limpeza usam também o id FROUXO (texto decimal) e as linhas de outro título recebidas;
// - folga de centavos = só o erro do double.
// Resíduos de FONTE declarados (não fecháveis pela âncora; mesma classe de "o Omie mentir"): (a) o Omie servir
// versões que OSCILAM (A→B→A→B) entre a p1 e a p2, idênticas nas duas leituras — com uma única mudança de estado a 2ª
// leitura vem inteira na versão nova e as assinaturas divergem; (b) o Omie MOVER um nCodBaixa de um título para
// outro (premissa não verificada) — inclusive o vínculo do espelho já defasado ANTES do passe com o destino instável na
// releitura (Codex 11ª); o veto do passe cobre só o destino lido de forma coerente.
// 3ª revisão Fable: a página entra na assinatura da linha (mesmo layout nas duas leituras) e linha PREVISAO_* na
// leitura do título é dúvida — fecham a sequência A→B→C→D de quatro estados honestos; só-marcados por hash vão ao fim.
// P1 do Fable: a prova de vida de uma leitura recusada/incoerente (`parciais`) limpa marca (nunca confirma), e as
// filas de títulos novos e só-marcados são intercaladas (um novo que trava ou 40+ novos não bloqueiam a limpeza).

import { mensagemDeErro } from "../_shared/erro-mensagem.ts";
import { type Leitura, type MovimentoOmie, SEM_TEMPO } from "./refoto-pagto-parcial.ts";

/** Teto de títulos relidos por fechamento de ciclo (medido: 1ª falta de 0–32 linhas por ciclo em 12/2026). */
const CONFIRMACAO_MAX_TITULOS = 40;

/** Linha do espelho que a varredura não viu no ciclo (mesmo predicado da RPC). */
export type Candidata = {
  /** `omie_ncodmov` como TEXTO (bigint: hash > 2^53 não cabe em number). */
  chave: string;
  /** `omie_codigo_lancamento` (nCodTitulo); null = sem título ⇒ não há releitura dirigida possível. */
  titulo: number | null;
  /** Já tinha a 1ª falta (candidata à remoção) — vai DEPOIS das novas na fila. */
  marcada: boolean;
  /** `categoria_descricao` da linha no espelho (a ótica bancária da baixa). Só confirma se for a ótica bancária do
   * título relido: CR e CP podem colidir no código (Codex 10ª rodada). Ausente = nunca confirma. */
  grupo?: string | null;
};

export type DepsConfirmacao<M extends MovimentoOmie> = {
  /** Todas as páginas de UM título pela régua estrita (`lerTitulo`). */
  lerTitulo: (codigo: number) => Promise<Leitura<M>>;
  /** Chaves pelas quais o espelho pode guardar o movimento (`chavesDoMovimentoOmie`); LANÇA se ilegível. */
  chavesDe: (mov: M) => string[];
  /** Identidade do movimento sem as datas (`identidadeSemDatas`); LANÇA = dúvida. */
  semDatasDe: (mov: M) => string;
  /** Por que o movimento relido impede negar ausência no título (null = nada). */
  duvida: (mov: M) => string | null;
  /** Limpa `ausente_omie_desde` das chaves marcadas que a releitura provou vivas; devolve quantas limpou. */
  limparMarcas: (chaves: string[]) => Promise<number>;
  /** true = não começar outro título (budget). */
  deveParar: () => boolean;
  log?: (msg: string) => void;
};

export type ResumoConfirmacao = {
  candidatas: number;
  titulos: number;
  titulos_relidos: number;
  /** Chaves que a releitura do título PROVOU ausentes — as únicas que a RPC pode marcar/remover. */
  confirmadas: string[];
  /** Título que o Omie declarou sem movimento (zero explícito na p1): NÃO confirma (degradado ≠ excluído). */
  titulos_sem_movimento: number;
  /** As duas leituras do título divergiram (o Omie mudou durante a releitura). */
  titulos_instaveis: number;
  /** Título com movimento não gravável, sem nCodBaixa fora da ótica do título, ou chave repetida na leitura. */
  titulos_duvidosos: number;
  /** Marcas limpas de candidatas provadas vivas. */
  marcas_limpas: number;
  /** Candidatas que a releitura encontrou VIVAS no Omie (a varredura falhou em vê-las). */
  vivas: number;
  sem_titulo: number;
  /** Candidata pelo hash (sem nCodBaixa): nunca confirmável. */
  so_hash: number;
  nao_conferidas: number;
  interrompido: boolean;
};

/** Só a identidade do Omie (-nCodBaixa) prova ausência; o hash legado muda com qualquer campo. */
function confirmavel(c: Candidata): boolean {
  return /^-[1-9]\d*$/.test(c.chave);
}

/** Rotação determinística pela semente (aleatória no index.ts): um título travado não fica sempre em 1º. */
function rotacionar<T>(lista: readonly T[], semente: number): T[] {
  if (lista.length === 0) return [];
  const k = ((Math.trunc(semente) % lista.length) + lista.length) % lista.length;
  return [...lista.slice(k), ...lista.slice(0, k)];
}

/**
 * Intercala duas filas (a, b, a, b, …; a sobra de uma vai ao fim). Fable P1-b: com a fila `[novos…, soMarcados…]`,
 * um título novo que trava (encerra o passe) ou 40+ novos impediam limpar as marcas dos só-marcados em TODO ciclo.
 */
function intercalar<T>(a: readonly T[], b: readonly T[]): T[] {
  const r: T[] = [];
  for (let k = 0; k < Math.max(a.length, b.length); k++) {
    if (k < a.length) r.push(a[k]);
    if (k < b.length) r.push(b[k]);
  }
  return r;
}

/**
 * Relê os títulos das candidatas e devolve as chaves PROVADAS ausentes. Títulos com candidata ainda sem
 * marca (1ª falta) vão primeiro; até `maxTitulos`, até `deveParar()` ou até a 1ª recusa/trava do Omie.
 */
export async function confirmarAusencias<M extends MovimentoOmie>(
  candidatas: readonly Candidata[],
  deps: DepsConfirmacao<M>,
  opcoes: { maxTitulos?: number; semente?: number } = {},
): Promise<ResumoConfirmacao> {
  const maxTitulos = opcoes.maxTitulos ?? CONFIRMACAO_MAX_TITULOS;
  const log = deps.log ?? (() => {});
  const resumo: ResumoConfirmacao = {
    candidatas: candidatas.length, titulos: 0, titulos_relidos: 0, confirmadas: [], titulos_sem_movimento: 0,
    titulos_instaveis: 0, titulos_duvidosos: 0, marcas_limpas: 0, vivas: 0, sem_titulo: 0, so_hash: 0, nao_conferidas: 0,
    interrompido: false,
  };

  const porTitulo = new Map<number, Candidata[]>();
  for (const c of candidatas) {
    if (c.titulo === null || !Number.isSafeInteger(c.titulo) || c.titulo <= 0) {
      resumo.sem_titulo++;
      continue;
    }
    if (!confirmavel(c) && !c.marcada) {
      // Hash sem marca: não confirmável e não há marca a limpar ⇒ não custa releitura.
      resumo.so_hash++;
      continue;
    }
    const g = porTitulo.get(c.titulo);
    if (g) g.push(c);
    else porTitulo.set(c.titulo, [c]);
  }
  resumo.titulos = porTitulo.size;

  const semente = opcoes.semente ?? 0;
  const novos = [...porTitulo.keys()].filter((t) => porTitulo.get(t)!.some((c) => !c.marcada));
  const todosMarcados = [...porTitulo.keys()].filter((t) => !porTitulo.get(t)!.some((c) => !c.marcada));
  // Só-marcado só por HASH nunca confirma (a marca sai só se o mesmo hash voltar): vai para o FIM, sem tomar metade
  // das vagas dos novos (revisão Fable 3ª, P2: 140 marcas hash em 72 títulos em 12/2026).
  const soMarcados = todosMarcados.filter((t) => porTitulo.get(t)!.some((c) => confirmavel(c)));
  const soHashMarcados = todosMarcados.filter((t) => !porTitulo.get(t)!.some((c) => confirmavel(c)));
  // O bit baixo da semente decide quem lidera (par = novos, ímpar = só-marcados); o RESTO dela, a rotação. Com a
  // mesma semente para os dois, numa fila par a paridade da rotação seria a da liderança e só existiriam duas
  // ordens — um novo que trava ficaria sempre à frente do mesmo só-marcado (revisão Fable da âncora, P1).
  const s = Math.abs(Math.trunc(semente));
  const rot = Math.floor(s / 2);
  const [primeira, segunda] = s % 2 === 0
    ? [rotacionar(novos, rot), rotacionar(soMarcados, rot)]
    : [rotacionar(soMarcados, rot), rotacionar(novos, rot)];
  const fila = [...intercalar(primeira, segunda), ...rotacionar(soHashMarcados, rot)];

  const vistasPasse = new Set<string>();
  const limpasNoPasse = new Set<string>();
  let i = 0;
  for (; i < fila.length; i++) {
    const titulo = fila[i];
    const doTitulo = porTitulo.get(titulo)!;
    if (i >= maxTitulos || deps.deveParar()) break;

    // Duas leituras completas e coerentes do título, com o MESMO conjunto de chaves.
    const leituras: { chaves: Set<string>; linhas: string; duvida: string | null; bancario: string | undefined }[] = [];
    // Ids lidos de forma FROUXA (número ou texto decimal) de qualquer linha recebida: só veto e limpeza de marca.
    const frouxas = new Set<string>();
    // Linhas de leituras recusadas/incoerentes: SÓ prova de vida (limpar marca), nunca confirmação (Fable P1-a).
    const vistasParciais = new Set<string>();
    let parar = false;
    let pular = false;
    for (let n = 0; n < 2; n++) {
      let leitura: Leitura<M>;
      try {
        leitura = await deps.lerTitulo(titulo);
      } catch (e) {
        log(`ausência: título ${titulo} — erro na releitura, não confirma: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
        resumo.interrompido = true;
        parar = true;
        break;
      }
      if (!leitura.ok) {
        for (const m of leitura.parciais ?? []) {
          const f = idFrouxo(m);
          if (f !== null) frouxas.add(f);
          try {
            for (const k of deps.chavesDe(m)) vistasParciais.add(k);
          } catch {
            // ilegível: não prova vida de ninguém
          }
        }
        if (leitura.motivo === SEM_TEMPO) {
          parar = true;
          break;
        }
        if (leitura.motivo === "sem_movimento") resumo.titulos_sem_movimento++;
        log(`ausência: título ${titulo} — releitura ${leitura.motivo}, não confirma`);
        if (leitura.travou) {
          resumo.interrompido = true;
          parar = true;
        } else pular = true;
        break;
      }
      // Chaves do que o Omie TEM no título. Ilegível = dúvida sobre o título; repetida = leitura incoerente.
      const chaves = new Set<string>();
      // Assinatura da leitura: o par (primária, legado) de CADA linha, ordenado (multiconjunto). A união das chaves
      // não basta: uma linha sem id que muda de data e se repete pode trocar qual hash é primário e qual é legado e
      // manter a mesma união, escondendo uma baixa viva pulada pela paginação (Codex 6ª rodada).
      const linhas: string[] = [];
      // Repetição: a mesma chave PRIMÁRIA duas vezes, ou o hash de uma linha SEM id igual ao de uma COM id (a
      // mesma linha nas duas formas). Duas baixas com ids distintos e o mesmo hash são legítimas (o colapso que a
      // chave por nCodBaixa desfez) — não são repetição (Codex 5ª rodada).
      const primarias = new Set<string>();
      const hashSemId = new Set<string>();
      const hashComId = new Set<string>();
      // Linha sem id que reaparece só com outra data: identidade sem datas repetida com ao menos uma ocorrência sem
      // id. Pode ser a mesma linha devolvida duas vezes porque mudou de data no meio da paginação, empurrando uma
      // baixa viva para fora — e oscilando igual nas duas leituras, as assinaturas batem (Codex 7ª rodada).
      const semDatas = new Map<string, { n: number; semId: boolean }>();
      let duvida: string | null = null;
      for (let k = 0; k < leitura.movimentos.length; k++) {
        const m = leitura.movimentos[k];
        const f = idFrouxo(m);
        if (f !== null) frouxas.add(f);
        let ks: string[];
        try {
          ks = deps.chavesDe(m);
        } catch (e) {
          // Ilegível: dúvida sobre o título, mas as outras linhas seguem valendo como prova de vida.
          duvida ??= `chave ilegível (${mensagemDeErro(e) ?? "erro sem mensagem"})`;
          continue;
        }
        const [primaria, hashLegado] = ks.length > 1 ? [ks[0], ks[1]] : [ks[0], null];
        const repetida = primarias.has(primaria) ||
          (hashLegado === null ? hashComId.has(primaria) : hashSemId.has(hashLegado));
        if (repetida) duvida ??= "chave repetida na mesma leitura";
        primarias.add(primaria);
        if (hashLegado === null) hashSemId.add(primaria);
        else hashComId.add(hashLegado);
        for (const k of ks) chaves.add(k);
        try {
          const ident = deps.semDatasDe(m);
          const v = semDatas.get(ident) ?? { n: 0, semId: false };
          v.n++;
          v.semId ||= hashLegado === null;
          semDatas.set(ident, v);
          if (v.n > 1 && v.semId) duvida ??= "linha sem nCodBaixa repetida com outra data na mesma leitura";
        } catch (e) {
          duvida ??= `identidade ilegível (${mensagemDeErro(e) ?? "erro sem mensagem"})`;
        }
        // A PÁGINA entra na assinatura: as duas leituras têm de ter o mesmo layout (uma linha que troca de página entre
        // chamadas abria espaço para esconder uma viva sem ressuscitar id — revisão Fable 3ª).
        linhas.push(`${primaria}|${hashLegado ?? ""}|p${leitura.paginaDe[k] ?? "?"}`);
        try {
          duvida ??= deps.duvida(m);
        } catch (e) {
          // A dúvida que LANÇA é dúvida — e não pode derrubar a prova de vida já obtida (Codex 5ª rodada).
          duvida ??= `movimento ilegível (${mensagemDeErro(e) ?? "erro sem mensagem"})`;
        }
      }
      // Âncora de valor: independente da paginação (8ª rodada Codex + Fable). Avaliada em CADA leitura.
      duvida ??= duvidaDaAncora(leitura.movimentos, leitura.paginaDe);
      leituras.push({ chaves, linhas: linhas.sort().join(","), duvida, bancario: bancarioDaLeitura(leitura.movimentos) });
    }

    // Prova POSITIVA de vida, de qualquer leitura coerente: a marca de quem apareceu sai (o lado seguro).
    const vistas = new Set<string>([...vistasParciais, ...frouxas]);
    for (const l of leituras) for (const k of l.chaves) vistas.add(k);
    for (const k of vistas) vistasPasse.add(k);
    const vivasMarcadas = doTitulo.filter((c) => c.marcada && vistas.has(c.chave)).map((c) => c.chave);
    for (const k of vivasMarcadas) limpasNoPasse.add(k);
    if (vivasMarcadas.length > 0) {
      try {
        resumo.marcas_limpas += await deps.limparMarcas(vivasMarcadas);
      } catch (e) {
        log(`ausência: título ${titulo} — limpar marca de viva falhou: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
      }
    }

    if (parar || pular || leituras.length < 2) {
      // A viva já vista conta como viva; o resto deste título não foi conferido.
      for (const c of doTitulo) {
        if (vistas.has(c.chave)) resumo.vivas++;
        else resumo.nao_conferidas++;
      }
      if (parar) {
        i++;
        break; // SEM_TEMPO, recusa ou erro: os títulos seguintes não conferem (contados abaixo)
      }
      continue;
    }
    resumo.titulos_relidos++;
    const [l1, l2] = leituras;
    // Multiconjunto igual ⇒ união das chaves igual (a comparação da união seria redundante).
    if (l1.linhas !== l2.linhas) {
      log(`ausência: título ${titulo} — as duas releituras divergem (o Omie mudou no meio), não confirma`);
      resumo.titulos_instaveis++;
      for (const c of doTitulo) {
        if (vistas.has(c.chave)) resumo.vivas++;
        else resumo.nao_conferidas++;
      }
      continue;
    }
    const duvida = l1.duvida ?? l2.duvida;
    if (duvida !== null) {
      log(`ausência: título ${titulo} — ${duvida} na releitura, não confirma`);
      resumo.titulos_duvidosos++;
      for (const c of doTitulo) {
        if (vistas.has(c.chave)) resumo.vivas++;
        else resumo.nao_conferidas++;
      }
      continue;
    }

    for (const c of doTitulo) {
      if (l2.chaves.has(c.chave)) resumo.vivas++;
      else if (confirmavel(c) && typeof c.grupo === "string" && c.grupo === l1.bancario && c.grupo === l2.bancario) {
        resumo.confirmadas.push(c.chave);
      } else if (confirmavel(c)) {
        log(`ausência: título ${titulo} — ${c.chave} é da ótica ${c.grupo ?? "?"}, a leitura é de ${l1.bancario ?? "?"}; não confirma`);
        resumo.nao_conferidas++;
      }
      else resumo.so_hash++;
    }
  }
  for (; i < fila.length; i++) resumo.nao_conferidas += porTitulo.get(fila[i])!.length;
  // Veto do passe: a chave que apareceu viva em OUTRO título relido não é ausente (Codex 9ª rodada, P0).
  const vetadas = resumo.confirmadas.filter((k) => vistasPasse.has(k));
  if (vetadas.length > 0) {
    log(`ausência: ${vetadas.length} chave(s) vistas vivas em outro título do passe — não confirmadas`);
    resumo.confirmadas = resumo.confirmadas.filter((k) => !vistasPasse.has(k));
    resumo.vivas += vetadas.length;
  }
  // Marcada vista viva em OUTRO título do passe: o veto impede confirmar e a marca também sai (revisão Fable 2ª).
  const vivasNoutroTitulo = [...new Set(candidatas.filter((c) => c.marcada && vistasPasse.has(c.chave) && !limpasNoPasse.has(c.chave)).map((c) => c.chave))];
  if (vivasNoutroTitulo.length > 0) {
    try {
      resumo.marcas_limpas += await deps.limparMarcas(vivasNoutroTitulo);
    } catch (e) {
      log(`ausência: limpar marca de viva vista em outro título falhou: ${mensagemDeErro(e) ?? "erro sem mensagem"}`);
    }
  }

  return resumo;
}

/** Grupos em que um movimento SEM nCodBaixa é esperado (a ótica do título e as previsões). Lista branca. */
const GRUPO_SEM_ID_ESPERADO = new Set(["CONTA_A_RECEBER", "CONTA_A_PAGAR", "PREVISAO_PEDIDO_VENDA", "PREVISAO_ORDEM_SERVICO"]);
/** A ótica do próprio título → a ótica bancária das suas baixas (a única que a âncora soma). */
const BANCARIO_DO_TITULO = new Map([["CONTA_A_RECEBER", "CONTA_CORRENTE_REC"], ["CONTA_A_PAGAR", "CONTA_CORRENTE_PAG"]]);

function semNCodBaixa(id: unknown): boolean {
  return id === undefined || id === null || id === 0 || id === "";
}

/** Valor do Omie em centavos inteiros: só `number` finito, ≥ 0 e sem fração de centavo (senão null, nunca zero).
 * A folga é só o erro de representação do double (0,1 × 100 = 10,000000000000002), relativa ao valor. */
function centavos(v: unknown): number | null {
  // Teto de R$ 10 bilhões: acima disso a folga do double chega a frações de centavo (Codex 11ª rodada, P1).
  if (typeof v !== "number" || !Number.isFinite(v) || v < 0 || v >= 1e10) return null;
  const c = Math.round(v * 100);
  if (!Number.isSafeInteger(c) || Math.abs(v * 100 - c) > Math.max(1, c) * 8 * Number.EPSILON) return null;
  return c;
}

/** nCodBaixa lido de forma FROUXA (inteiro positivo como número ou texto decimal) → "-id". Só para veto/limpeza:
 * um id em texto lança em `chavesDe` (dúvida), mas prova que a baixa existe (Codex 10ª rodada, P0). */
export function idFrouxo(mov: MovimentoOmie): string | null {
  const id = (mov?.detalhes as { nCodBaixa?: unknown } | null | undefined)?.nCodBaixa;
  if (typeof id === "number" && Number.isSafeInteger(id) && id > 0) return `-${id}`;
  // Texto decimal, inclusive com zeros de fração ("51.0"): grafia de inteiro (Codex 11ª rodada).
  const txt = typeof id === "string" ? /^\s*(\d+)(?:\.0+)?\s*$/.exec(id) : null;
  if (txt) {
    const n = BigInt(txt[1]);
    return n > 0n ? `-${n}` : null;
  }
  return null;
}

/** Tipo pela MESMA regra do gravador (`resolveMovementType` do index.ts): E se natureza R/E ou grupo de recebimento. */
function tipoDoGravador(d: { cNatureza?: unknown; cGrupo?: unknown }): "E" | "S" {
  const natureza = String(d.cNatureza || "").toUpperCase();
  const grupo = String(d.cGrupo || "").toUpperCase();
  return natureza.startsWith("R") || natureza.startsWith("E") || grupo.includes("_REC") || grupo.includes("RECEBER") ? "E" : "S";
}

/** Ótica bancária da leitura: a do ÚNICO título sem nCodBaixa (undefined se não houver exatamente um). */
function bancarioDaLeitura(movimentos: readonly MovimentoOmie[]): string | undefined {
  const oticas = movimentos
    .map((m) => (m?.detalhes ?? {}) as { cGrupo?: unknown; nCodBaixa?: unknown })
    .filter((d) => semNCodBaixa(d.nCodBaixa) && BANCARIO_DO_TITULO.has(String(d.cGrupo ?? "")))
    .map((d) => BANCARIO_DO_TITULO.get(String(d.cGrupo)));
  return oticas.length === 1 ? oticas[0] : undefined;
}

/**
 * Âncora de valor de UMA leitura do título (null = fecha). Exige EXATAMENTE UMA linha do título (sem nCodBaixa,
 * CONTA_A_RECEBER/CONTA_A_PAGAR) com `nValLiquido` legível, e todo `nValPago` das linhas COM nCodBaixa legível;
 * o líquido do título tem de ser IGUAL à soma, em centavos. Qualquer coisa não avaliável é dúvida.
 */
function duvidaDaAncora(movimentos: readonly MovimentoOmie[], paginaDe: readonly number[]): string | null {
  let linhasTitulo = 0;
  let liquidoTitulo: number | null = null;
  let bancario: string | undefined;
  const baixas: { grupo: string; tipo: "E" | "S"; pagina: number | undefined; pago: number | null }[] = [];
  for (let k = 0; k < movimentos.length; k++) {
    const m = movimentos[k];
    const d = (m?.detalhes ?? {}) as { cGrupo?: unknown; nCodBaixa?: unknown; cNatureza?: unknown };
    const r = ((m as { resumo?: unknown })?.resumo ?? {}) as { nValPago?: unknown; nValLiquido?: unknown };
    const grupo = String(d.cGrupo ?? "");
    if (semNCodBaixa(d.nCodBaixa)) {
      // Previsão na listagem do título: a única linha sem id que poderia sair e voltar idêntica e mudar o layout.
      // 0 casos no espelho (547 códigos de previsão, nenhum divide código com CR/CP) — dúvida (revisão Fable 3ª).
      if (grupo.startsWith("PREVISAO_")) return "âncora não avaliável: linha de previsão na leitura do título";
      if (BANCARIO_DO_TITULO.has(grupo)) {
        linhasTitulo++;
        liquidoTitulo = centavos(r.nValLiquido);
        bancario = BANCARIO_DO_TITULO.get(grupo);
      }
      continue;
    }
    baixas.push({ grupo, tipo: tipoDoGravador(d), pagina: paginaDe[k], pago: centavos(r.nValPago) });
  }
  if (linhasTitulo !== 1) return `âncora não avaliável: ${linhasTitulo} linhas do título sem nCodBaixa (exige exatamente 1)`;
  if (liquidoTitulo === null) return "âncora não avaliável: nValLiquido do título não numérico";
  let somaBaixas = 0;
  const paginas = new Set<number | undefined>();
  for (const b of baixas) {
    if (b.grupo !== bancario) return `âncora não avaliável: linha com nCodBaixa no grupo ${b.grupo} (esperado ${bancario})`;
    // O gravador classifica pela natureza ANTES do grupo: uma PAG com natureza R grava como entrada (Codex 10ª).
    if (b.tipo !== (bancario === "CONTA_CORRENTE_REC" ? "E" : "S")) return "âncora não avaliável: baixa com tipo do gravador incoerente com a ótica";
    if (b.pago === null) return "âncora não avaliável: baixa sem nValPago em centavos ≥ 0";
    if (b.pagina === undefined) return "âncora não avaliável: página da baixa desconhecida";
    paginas.add(b.pagina);
    somaBaixas += b.pago;
  }
  if (paginas.size > 1) return "âncora não avaliável: baixas espalhadas em mais de uma página (versões diferentes?)";
  if (liquidoTitulo !== somaBaixas) {
    return `âncora: o título declara ${liquidoTitulo / 100} baixado e as baixas lidas somam ${somaBaixas / 100}`;
  }
  return null;
}

/**
 * Dúvida que um movimento relido impõe ao título (null = nenhuma). `dataResolvivel` = o gravador conseguiu
 * montar a linha (sem data, ele a descarta e a baixa sumiria do espelho sem substituta).
 */
export function duvidaDoMovimento(mov: MovimentoOmie, dataResolvivel: boolean): string | null {
  if (!dataResolvivel) return "movimento sem data resolvível (o gravador o descarta)";
  const d = (mov?.detalhes ?? {}) as { cGrupo?: unknown; nCodBaixa?: unknown };
  const semId = semNCodBaixa(d.nCodBaixa);
  if (semId && !GRUPO_SEM_ID_ESPERADO.has(String(d.cGrupo ?? ""))) return "movimento sem nCodBaixa fora da ótica do título";
  return null;
}
