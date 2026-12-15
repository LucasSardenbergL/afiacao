# Recebimento · Fase 1 · PR 1.5 — lote não bloqueante (2026-12-15)

> Plano: `docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md`, linha 1.5 (R0.4) e o bloco
> "⚠️ Ordem é obrigatória". Antecessor: `docs/historico/recebimento-1-4-efetivacao-unica.md`.
> Camadas: **migration** `db/2026-12-16-recebimento-1-5-intencao-atomica.sql` · **edge**
> `omie-nfe-recebimento` v2.1 · **Publish** (front), nesta ordem.

## O problema

A conferência era um beco sem saída (D1): a tela exigia lote + validade em **toda** unidade contada, e a edge
recusava escrever qualquer NF com lote escaneado. O challenge do 1.4 mostrou que essa trava era, na prática, a
**única** coisa entre a UI e uma escrita no Omie. Soltá-la tornava a escrita alcançável.

## O que mudou

- **Conferência (front).** Lote e validade são obrigatórios só para a **categoria** de produto que controla lote
  no cadastro (`omie_products.metadata.produto_lote = "S"`, conta da NF; `src/lib/recebimento/politica-lote.ts`).
  Nas demais categorias são opcionais, e há o botão "Confirmar unidade sem lote". Contar sem lote não grava
  linha em `nfe_lotes_escaneados`. Validade sem lote é recusada (não tem a que se ligar). Enquanto o cache
  carrega, nada é confirmado. O "mesmo lote" vale só para o item em que foi lido. O cache é **só UX**.
- **Gate da edge por política.** O lote escaneado no app não bloqueia mais, porque não vai ao Omie antes da
  Fase 5. Quem bloqueia é o cadastro do Omie **ao vivo**: `ConsultarProduto` por produto distinto, com a
  credencial da NF. Só `produto_lote = "N"` explícito passa. `"S"`, flag ausente, outro produto na resposta ou
  erro recusam. `REDUNDANT` vira `throttle`. A evidência vai para o ledger (`politica_lote`) e para a intenção.
- **Escrita no Omie DESLIGADA na edge** (`ARMAZENS_COM_ESCRITA = []`, `regras.ts`). Com `acao:"efetivar"`
  a edge responde `escrita_desligada` sem chamar o Omie para escrever e sem mudar o status.
  Reconciliação ("Já recebida no Omie?") e diagnóstico seguem funcionando. Ligar um armazém é um PR com deploy
  e sonda, depois dos pré-requisitos abaixo.
- **Guardas estruturais, fechadas agora porque a prod tem zero intenções de escrita:**
  - transporte: `ConcluirRecebimento` em **1** tentativa (o núcleo repetia 429);
  - P1-F: a intenção carrega `unidade_nfe`, `quantidade_nfe` e `codigo_local_estoque`, e a revalidação, a
    reconsulta e a reconciliação conferem os três;
  - P2-A: conclusão anterior no ledger é reconhecida **antes** de gates e itens; recusa com intenção anterior
    vira `efetivacao_parcial`, nunca o status "limpo";
  - P1.6: interromper nunca produz `efetivado` (só a confirmação do Omie);
  - P0.3: local de estoque do Omie na intenção e no confronto; ausente recusa;
  - P0.4: a retomada e a reconciliação exigem a mesma conta, `nIdReceb` e chave da intenção;
  - P0.6: `mesma_unidade` exige NF inteira e esperada igual, sem tolerância;
  - migration: `claim_nfe_efetivacao_lock` com **TTL único de 10 min no banco** (o cron de 5 min não rouba
    lock vivo) e token a ±60 s do relógio do banco; RPC `registrar_intencao_efetivacao_nfe` com **posse e
    intenção numa transação** (só com o lock com menos de 7 min); índice único `uq_nfe_concluir_intencao`,
    no máximo **uma** intenção de Concluir por NF na vida dela.

## Desvio do briefing (Codex challenge do desenho = REPROVADO)

O briefing pedia o 1.5 como "o PR que torna a escrita alcançável", com os pré-requisitos do 1.4 fechados antes.
O challenge (gpt-6.3-astra high, 255 s) achou **8 P0** a mais. O principal: a conferência pode mudar durante
a efetivação. E a edge nova sozinha já abriria a escrita para o front antigo, então o Publish não é o instante
de risco. Seguindo a recomendação dele, a escrita ficou **desligada na edge**. O que é estrutural e barato entrou
aqui; o resto virou condição para ligar.

## Pré-requisitos para LIGAR a escrita (`ARMAZENS_COM_ESCRITA`)

- **P0.1** conferência congelada durante a efetivação: finalização transacional e exclusão mútua com a
  contagem, a divergência e a fila offline (parte do 1.3).
- **P0.2/P0.8** posse operacional da NF no Omie: ninguém edita ou conclui a NF no Omie durante a efetivação
  pelo app. Reconsultar antes do 1º SET se a checagem de produtos demorar.
- **P0.5** piloto por conta, começando só por OB, com validação própria. CC não tem cache nem medição de lote.
- **P0.7** 2ª `ConsultarProduto` antes do Concluir, respeitando a trégua.
- **P1-C** resolução de intenção rejeitada numa RPC transacional, com época numerada. Nunca libera uma NF
  que já teve intenção de Concluir.
- **P1-D / P1.7** a revalidação antes do Concluir espera a trégua desde a última consulta, e a confirmação fica
  **durável no servidor**: estado "aguardando confirmação" e reconciliação que confronta a intenção.
- **P1.8** REDUNDANT entre execuções, coordenado por conta e método.
- **P1.9** classificador de resposta por escrita: `{}` com 200 não é sucesso.
- **P1.10** regra de conversão suspensa revalidada antes de escrever.
- Medir no diagnóstico o nome real do campo de local (`codigo_local_estoque` × `nCodLocalEstoque`) em
  `ConsultarRecebimento`. Sem ele, toda escrita recusa (fail-closed).

## Provas

- Deno `omie-nfe-recebimento/`: 71 testes. Falsificação: **15 sabotagens vermelhas** com controle verde na
  mesma invocação. Sabotagem roda com `--no-check`, e um teste-alvo que não rodou é INFRA. A 1ª versão do
  laço leu um type-check quebrado ("nenhum teste rodou") como verde em 3 sabotagens.
- PG17 `db/test-recebimento-1-5-intencao-atomica.sh`: 25 asserts em `C` e em `pt_BR.UTF-8`. `--falsificar`:
  **10 sabotagens vermelhas / 0 falhas**.
- Vitest: `politica-lote.test.ts`, `recebimento-confirm.test.ts` (sem lote não grava linha); 271 testes dos
  módulos de recebimento verdes.

## Lição

**Soltar uma trava que "não é de segurança" pode ser o que solta o dinheiro.** A trava de lote existia por
outro motivo (fluxo de lote não automatizado), mas era a única barreira da escrita. Ao removê-la, a pergunta
certa não é "o lote está resolvido?". É "o que mais segurava isto, e o que passa a ser alcançável?". A resposta
segura foi separar as duas coisas: o produto (conferir sem lote) entra, e a escrita ganha um interruptor
próprio, desligado e auditável.
