// Marcador de versão da edge `omie-nfe-recebimento`.
// Classificador da sonda (money-path, compartilhado): `_shared/sonda-versao.ts`.
//
// Efeito irreversível desta edge: ela EFETIVA a NF-e no Omie em três passos encadeados —
// `AlterarRecebimento` (reescreve as quantidades dos itens), `AlterarEtapaRecebimento` com
// `cEtapa: "40"` e `ConcluirRecebimento`. O resultado é entrada de estoque e lançamento fiscal
// no ERP, não um registro nosso: desfazer é trabalho manual do escritório contábil. No caminho
// ela ainda toma o lock (`claim_nfe_efetivacao_lock`) e consome uma `efetivacao_tentativas`.
//
// Desde o PR 1.4 (v2.0) ela é o ÚNICO caminho de escrita de NF-e no Omie (a `process-nfe` foi
// desligada) e só escreve com `acao: "efetivar"` explícita; sem acao, ou com "reconciliar", só
// consulta o Omie e fecha a NF que já foi recebida lá.
//
// PR 1.5 (v2.1): o lote escaneado no app deixou de travar; quem bloqueia é o cadastro do Omie
// (`ConsultarProduto`, só `produto_lote="N"` passa). E a ESCRITA ficou desligada por armazém
// (`ARMAZENS_COM_ESCRITA` vazia em regras.ts) até os pré-requisitos do Codex fecharem: com
// `acao:"efetivar"` a edge responde `escrita_desligada` sem chamar escrita nenhuma no Omie.
//
// PR 1.5-B (v2.2): edge DEFENSIVA, com a escrita ainda desligada. Sucesso de escrita só com cCodStatus
// "0" explícito e o nIdReceb ecoado (200 com `{}` = indeterminada; código `null` presente = malformado).
// Contrato "cadastro nesta chamada" (founder, 2026-12-19): UMA rodada de ConsultarProduto por chamada, e
// a consulta DECISORA do recebimento (a última leitura antes de cada escrita) começa depois dela — a
// consulta inicial nunca decide. SETs numa chamada, Concluir na retomada. Toda consulta que vê a NF
// recebida grava `omie_recebida_vista` antes de qualquer outra gravação (falhou → nada segue, e a marca
// vai durável no `efetivacao_erro`). Sem juiz final no caminho síncrono: o Concluir aceito deixa a NF
// parcial "aguardando confirmação".
//
// PR 1.5-C1 (v2.3): a leitura DECISÓRIA (NF + histórico) vem de UMA RPC no primário, sob o lock
// (`ler_estado_efetivacao_nfe`, db/2026-12-20-recebimento-1-5-c1-leitura-primario.sql), depois da pendência e
// antes da 1ª consulta ao Omie. O GET inicial (réplica) só falha cedo; nenhuma decisão o usa. As orientações
// de "não receba" têm precedência global e um gravador único com compare-and-update pelo motivo observado no
// primário. EXIGE a migration aplicada ANTES do deploy (sem ela toda execução recusa em `ler_ledger`).
//
// PR 1.5-C2a (v2.4): gate de ARMAZÉM na fronteira (`recebimento_pode_nfe` com o JWT de quem chama, antes de
// qualquer leitura no Omie, diagnóstico incluído; fail-closed) e a tentativa contada no PRIMÁRIO
// (`incrementar_tentativa_efetivacao_nfe`, `+ 1` sobre a linha sob o lock — o GET da réplica podia regredir).
// EXIGE a migration do C2a aplicada ANTES do deploy (sem ela toda execução recusa ao contar a tentativa).
//
// PR 1.5-C2b-i (v2.5): coordenação da escrita. Época (fencing) reservada com o lock e exigida em todo UPDATE,
// no liberar e em toda RPC que escreve; intenção pela RPC nova (prova quantitativa, conversão sob SHARE lock,
// status/motivo de retomada atômicos) devolvendo o `intencao_id`; Concluir com decisão privada
// (`autorizar_envio_concluir_nfe` como último portão + portão síncrono final; não envio só pela RPC, antes da
// autorização); retomada exclusiva desde a 1ª intenção (sem `aberta_no_omie` nem "receba no Omie");
// retomada do Concluir sem SET; trégua no banco por (conta, método, parâmetro). EXIGE a migration do C2b-i
// aplicada ANTES do deploy (sem ela a reserva do lock falha e nada é consultado nem enviado).
//
// ⚠️ O modo `{"diagnostico":true}` desta edge é read-only DE VERDADE (confirmado no código: só
// lê `nfe_recebimentos` + `ConsultarRecebimento` e retorna) — mas ele não responde "qual bundle
// está no ar", e custa 1 chamada ao Omie. A sonda responde isso sem tocar em nada.

export { classificarSonda, erroSondaAmbigua } from "../_shared/sonda-versao.ts";
import { criarRespostaSonda } from "../_shared/sonda-versao.ts";

/** Resposta da sonda desta edge, com a identidade embutida (ver `criarRespostaSonda`). */
export const respostaSonda = criarRespostaSonda("omie-nfe-recebimento");

// PR 1.5-C2b-ii (v2.7): confirmação durável. Autorizar o Concluir arma a NF no banco, e daí em diante só a RPC
// `resolver_confirmacao_nfe` a promove (a guarda RCB31 recusa o UPDATE direto). Modo cron (`origem:"cron"`, só com
// `x-cron-secret`) em confirmacao.ts: consulta o Omie e chama o juiz; não escreve no Omie nem faz UPDATE na NF.
// EXIGE db/2026-12-23-recebimento-1-5-c2b-ii-confirmacao.sql aplicada ANTES do deploy (sem ela toda execução recusa).
// v2.8 (saída para NF travada): NF cancelada no Omie ganha `encerrar_cancelada`, e a recebida com leitura INCOMPLETA
// ganha aceite com ciência; as duas só depois de o Omie repetir a mesma coisa por 60 min. O clique e o cron passam a
// gravar `omie_cancelada_vista`, e o cron grava `consultar`. Não escreve no Omie.
// EXIGE, nesta ordem e ANTES do deploy, db/2026-12-24-tint-corante-nf-cancelada-encerrada.sql e
// db/2026-12-24-recebimento-saida-nf-travada.sql (sem elas o aceite falha: a RPC não tem `p_ciente_incompleta`).
// PR D (v2.9): ESCRITA LIGADA para o armazém OB (`ARMAZENS_COM_ESCRITA = ["OB"]`); os demais seguem em
// `escrita_desligada`. No piloto, só a NF de `NFS_COM_ESCRITA` escreve; as outras do OB também seguem em
// `escrita_desligada`. Deployar esta versão É ligar a escrita dessa NF: finalizar ajusta, e o "Reprocessar" conclui. Runbook: docs/historico/recebimento-ligar-escrita-ob.md.
// DESLIGAMENTO (v2.10): `ARMAZENS_COM_ESCRITA` volta a `[]`; nenhuma NF escreve no Omie. A confirmação pelo cron e
// "Já recebida no Omie?" continuam, porque só leem. Não desfaz o que já foi gravado no Omie.

/** Atualize a cada mudança relevante de comportamento — é o que distingue bundle novo de velho. */
export const VERSAO = "v2.10-escrita-desligada";

/** Efeito caro citado no 400 de `probe` ambíguo. */
export const EFEITO =
  "esta edge EFETIVA a NF-e no Omie (AlterarRecebimento + AlterarEtapaRecebimento etapa 40 + " +
  "ConcluirRecebimento) quando chamada com acao \"efetivar\" numa NF com escrita liberada (nenhuma na v2.10) — dá entrada de estoque e fiscal no ERP, " +
  "toma o lock de efetivação e queima uma tentativa; sem acao (ou \"reconciliar\") ainda toma o lock, " +
  "queima uma tentativa e consulta o Omie, e pode marcar a NF efetivada se o Omie já a recebeu";
