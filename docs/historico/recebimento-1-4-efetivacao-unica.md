# Recebimento · Fase 1 · PR 1.4 — efetivação única (2026-12-15)

> Plano: `docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md`, linha 1.4 (D2, D4, R0.8).
> Camadas: **migration** `db/2026-12-15-recebimento-efetivacao-ledger-intencao.sql` (aditiva) ·
> **edges** `omie-nfe-recebimento` v2.0 + `process-nfe` v3.0 (desligada) · **Publish** (front).

## O problema

Havia **dois** caminhos que escreviam NF-e no Omie (Alterar → Etapa 40 → Concluir = entrada de estoque e
fiscal, desfazer é manual):

1. o botão Efetivar da lista → `omie-nfe-recebimento`;
2. a aba **Manual** → `process-nfe`, que efetivava **por número de NF**, sem contagem física, sem a regra de
   conversão do 1.1, sem lote, com **credencial Oben por padrão** — 0 execuções medidas desde 2026-10-21.

E o caminho 1 tinha os defeitos do R0.8: updates sem checagem de erro, `efetivacao_parcial` sem retomada,
"reconciliar" numa NF aberta virava `falha_efetivacao`, `cCancelada` ignorado, chave da NF não exigida na
resposta do Omie.

## O que mudou

- **Um caminho só.** `process-nfe` responde **410** e não chama o Omie (auth → sonda → 410). A aba Manual
  virou **Buscar**: a mesma lista com busca em todos os status (menos descartado), importação pela chave,
  abrir conferência e "Já recebida no Omie?". Nenhuma escrita.
- **Escrever exige `acao: "efetivar"` explícita.** Sem acao (ou `reconciliar`) a edge só consulta o Omie e
  fecha a NF se ela já foi recebida lá; NF aberta no Omie responde `aberta_no_omie` **sem mudar o status**.
- **Regras puras** em `omie-nfe-recebimento/regras.ts`; fluxo testável com deps injetadas em `fluxo.ts`
  (36 testes Deno com Omie simulado com estado; 18 sabotagens vermelhas com controle verde na mesma invocação).
- **Credencial por armazém, sem default:** OB → `OMIE_OBEN_*`, CC → `OMIE_COLACOR_SC_*`; outro código ou
  secret vazio → recusa, nada enviado.
- **Identidade positiva:** a consulta exige `nIdReceb` e a chave de 44 dígitos dos dois lados (as duas
  grafias `cChaveNfe`/`cChaveNFe`; valores conflitantes reprovam).
- **`cCancelada`** → recusa sem escrita. Etapa 80 sem `cRecebido=S` → recusa (requer ação no Omie).
- **Quantidade só com o 1.1 de acordo:** todo item precisa de `conversao_status` `conhecida`/`mesma_unidade`,
  `quantidade_esperada > 0`, conferida = esperada, mesmo produto, mesma unidade de estoque, `nQtdeNFe` do
  Omie = `quantidade_nfe` do app, pré-preenchimento do Omie ≈ esperada (tolerância `min(1e-6×qtd, 1e-3)`),
  conjunto de itens ativos igual. **Item legado (status NULL) só reconcilia** — mais estrito que "regra antiga".
- **Ledger de intenção → resultado:** antes de cada escrita grava `fase='intencao'` (`sucesso NULL`, detalhe
  com método/conta/nIdReceb/chave/itens); se a intenção não grava, **não escreve**. Escrita indeterminada
  (timeout) liga `efeitoPossivel` → `efetivacao_parcial`, nunca `falha`.
- **Concluir nunca é reenviado:** qualquer linha de `concluir_recebimento` no ledger (intenção, sucesso cuja
  flag não gravou, timeout que voltou como faultstring desconhecida) bloqueia; fica parcial até o Omie mostrar
  recebida. Com intenção no ledger, uma recusa posterior é parcial (efeito anterior conta), nunca "falha".
- **Reconciliação idempotente:** "o app escreveu" é prova no ledger, não as flags (a reconciliação liga as 3
  flags sem escrever); NF já `efetivado` + Omie recebida → `reconciliado` sem UPDATE.
- **Unidade da NF e etapa 40:** `unidade_nfe` do app tem de bater com `cUnidadeNfe` do Omie;
  `mesma_unidade` exige NF = estoque; quantidade só de número de verdade (`asNum` estrito — `Number(true)===1`);
  antes do Concluir a revalidação exige `cEtapa === "40"`.
- **Concluir sem desfecho não é reenviado.** Antes do Concluir, revalidação por consulta. Depois, reconsulta
  única após a trégua REDUNDANT (61 s); sem confirmação → `efetivacao_parcial` "confirmação pendente".
- **Retomada** de parcial/falha exige a **mesma intenção** (itens pretendidos idênticos).
- **"Recebida" no Omie com escrita anterior do app** só vira `efetivado` se bater com a intenção persistida.
- **Updates condicionados ao lock** (`.eq("efetivacao_lock_at", lockTs)`, exatamente 1 linha) e posse do
  lock checada antes de cada passo (perdeu → 409 `lock_perdido`, nada enviado).
- **Front:** os botões mandam `acao`; o motivo da última recusa (`efetivacao_erro`) aparece sob o status;
  `conferido` passou a contar na fila aberta (card "Não efetivadas") — uma recusa não muda o status, e antes
  a NF conferida sumia da fila (Codex P1.1).
- **Funil** (`db/consultas/recebimento-funil.sql`): `sucesso IS TRUE` (a intenção é NULL), `divergente` →
  `divergencia`, `efetivacao_parcial` nas abertas. Sensor novo: `db/consultas/recebimento-efetivacao-intencoes-orfas.sql`.

## Desvios assumidos do briefing (decididos pelo challenge do Codex)

1. A aba Manual **não** chama a `omie-nfe-recebimento` para escrever: escrever sem contagem é o defeito.
2. Item legado só reconcilia (não "segue a regra antiga").
3. Escrever exige `acao: "efetivar"` explícita.
4. A conta `colacor` (matriz, sem armazém) perde a aba Manual — não há armazém para efetivar.
5. O rateio de departamento que a `process-nfe` fazia foi removido junto.

## Limites conhecidos (fora do 1.4)

- A conferência não fica congelada durante a efetivação (1.2/1.3).
- `handleFinalize` da conferência ignora o erro do UPDATE de status (escopo do 1.3).
- Permissões RLS amplas de staff nas flags de efetivação (1.7).
- Posse do lock × envio ao Omie não é atômica (verifica → grava intenção → envia), e o TTL é 10 min aqui e
  5 min no `omie-nfe-reconcile` (Codex código P1.3) — RPC atômica de intenção+posse no 1.2.
- **Até o 1.5, nenhuma escrita é alcançável pela UI**: a trava de lote barra. O 1.4 é pré-requisito do 1.5.

## Provas

- Deno: `omie-nfe-recebimento/` 46 testes; falsificação **26** camadas vermelhas + controle verde (script fora do repo).
- PG17: `db/test-recebimento-efetivacao-ledger-intencao.sh` 12 asserts, `--falsificar` 7 sabotagens vermelhas
  (as 3 da CHECK desligam também o PÓS exato; a 7ª prova que o PÓS exato pega a CHECK unilateral).
- Vitest: `TabelaRecebimentos.consulta.test.tsx` (aba Buscar sem escrita, com controle).
- Pinos vitest reapontados e sabotados: `efetivacao-resposta.test` (nenhum 2xx com `success:false`),
  `omie-cliente-gate` fiação (indeterminada liga `efeitoPossivel`).
- Codex: desenho = REPROVADO (6 P0) → redesenho; código = REPROVADO (2 P0 de reenvio do Concluir, 7 P1, 3 P2)
  → corrigidos P0.1/P0.2/P1.1/P1.2/P1.5/P1.6/P1.7/P2.2/P2.3; P1.3/P1.4/P2.1 ficam no 1.2/1.3 (acima).

## Lição

**Dois escritores do mesmo efeito irreversível são um defeito mesmo quando um deles "não é usado".** O caminho
sem uso medido é o que ninguém revisa: aqui ele tinha credencial Oben por padrão e efetivava sem contagem.
Desligar com 410 (e um EFEITO de sonda que diz quem efetiva agora) é mais barato que manter duas cópias certas.
