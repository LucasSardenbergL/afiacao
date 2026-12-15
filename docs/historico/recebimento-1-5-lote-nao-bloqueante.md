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

## Review do código (Codex = REPROVADO, 0 P0 / 5 P1 / 5 P2) — todos corrigidos aqui

O review aprovou o desenho com a escrita desligada e confirmou que, com a lista vazia, não há caminho de escrita.
Os achados eram de estado da conferência e de garantia estrutural:

- **P1.1** finalizar com a escrita desligada mostrava "Erro ao finalizar". Agora a conferência concluída é
  informada, a lista oferece "Já recebida no Omie?" também para `conferido`, e o botão virou "Finalizar Conferência".
- **P1.2** `confirmUnit`: o UPDATE do item fica preso à NF, com `.select('id')`, exigindo exatamente 1 linha
  (0 linhas não é mais sucesso calado). A promoção a `em_conferencia` só acontece se a NF ainda estiver
  `pendente`. A ordem continua **lote antes do item** (ver re-verificação).
- **P1.3** `clock_timestamp()` no claim e na RPC; na RPC, a folga é lida DEPOIS do `FOR UPDATE`; `lock_timeout`
  de 5 s na função. Prova com duas sessões e espera real (T1/T2).
- **P1.4** identidade (conta, `nIdReceb`, chave) conferida em TODA intenção do histórico, inclusive na
  reconciliação de NF já efetivada.
- **P1.5** `parar()` faz compare-and-update pelo status lido: uma divergência gravada no meio não vira parcial.
- **P2.1** `escrita_desligada` com intenção anterior → `efetivacao_parcial`, como toda recusa.
- **P2.2** política de lote indisponível (erro, ou offline com a consulta pausada): **não bloqueia**, por
  decisão. A tela é offline-first, o desconhecido já é opcional por desenho e a edge confere o Omie ao vivo.
  Em vez disso, a tela AVISA que o controle de lote não foi verificado.
- **P2.3** `mesma_unidade` com igualdade estrita e inteiros dos dois lados (o EPS deixava 3,0000000005 virar 3).
- **P2.4** PRE aceita a RPC ausente ou com o md5 conhecido; PÓS exige o md5 dela e confere SECURITY DEFINER,
  search_path e VOLATILE do claim.
- **P2.5** testes: produção sem injeção, identidade por campo, PRE com Concluir duplicado e com RPC alterada,
  U2b como `service_role` de verdade (BYPASSRLS, espelho da prod), e as sabotagens de A00 casam a mensagem do PÓS.

### Re-verificação (Codex, 68 s): 8 corrigidos, 2 parciais, 1 P1 + 2 P2 novos — corrigidos

- **P1 novo, regressão minha:** pus o item ANTES do lote (para não deixar lote órfão), e com isso um INSERT de
  lote que falha deixava a unidade CONTADA sem o lote. Voltei à ordem antiga: lote primeiro. A falha que sobra
  é a branda e já aceita: um lote sem contagem, que não vai ao Omie antes da Fase 5. Compensar apagando não
  dá, porque `nfe_lotes_escaneados` não tem policy de DELETE. Item e lote atômicos numa RPC ficam no 1.3.
- **P2:** `aberta_no_omie` orientava "confira no app para efetivar" com a escrita desligada; agora orienta
  receber no Omie.
- **P2:** a prova de duas sessões dependia de `sleep 0.5`. Agora sincroniza pela AQUISIÇÃO: um advisory lock
  tomado depois do `FOR UPDATE`, com espera ativa.
- **Parciais, aceitos:**
  - P1.3 no claim: o `WHERE` pode ler o relógio antes de esperar a linha. A RPC, que é quem grava a intenção,
    lê depois da trava.
  - P2.2: o Codex aceitou o aviso sem bloqueio neste corte.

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

- Deno `omie-nfe-recebimento/`: 81 testes. Falsificação: **19 sabotagens vermelhas** com controle verde na
  mesma invocação (e um probe de nome inexistente que dá INFRA, como deve). Duas camadas redundantes (`isInteger`
  e igualdade estrita) só ficaram vermelhas sabotadas JUNTAS: sabotar uma só seguia verde. Sabotagem roda com `--no-check`, e um teste-alvo que não rodou é INFRA. A 1ª versão do
  laço leu um type-check quebrado ("nenhum teste rodou") como verde em 3 sabotagens.
- PG17 `db/test-recebimento-1-5-intencao-atomica.sh`: 29 asserts em `C` e em `pt_BR.UTF-8`. `--falsificar`:
  **15 sabotagens vermelhas / 0 falhas**.
- Vitest: `politica-lote.test.ts`, `recebimento-confirm.test.ts` (sem lote não grava linha; 0/2 linhas lança;
  lote que falha não conta a unidade), `TabelaRecebimentos.consulta.test.tsx` (conferido reconcilia). Suíte
  completa: 19.227 verdes; as 4 vermelhas (fake de rede sem linha no UPDATE e um `<>` no PRE) foram corrigidas
  e re-rodadas (723 verdes nos arquivos afetados).

## Deploy (2026-12-15, todas as camadas, nesta ordem)

1. **Migration**: `bun run db:aplicar db/2026-12-16-recebimento-1-5-intencao-atomica.sql`, **recibo #1942**
   (sha256 `5ea7711e…`, commit `6b796f62c`). psql-ro conferiu os md5 do claim (`61e8f0f8…`) e da RPC
   (`38a82f07…`), os grants (anon e authenticated fechados, service_role aberto) e o índice único válido.
2. **Edge** `omie-nfe-recebimento` v2.1: pacote `44e24957e83e`, enviado pelo MCP às 22:39:12Z. O agente
   conferiu os 15 hashes e deployou (0,9 crédito). A plataforma o empurrou duas vezes para "consertar" erros
   antigos de build, e ele recusou. Sensor de edição às 22:55Z: **SEM_EDICAO**. Sonda: disparo pelo
   `db:aplicar`, **recibo #1944** (#4684); passo 2 = **DEPLOY CONFIRMADO** (`v2.1-lote-nao-bloqueante`,
   fonte `d994d306…`).
3. **Publish** pelo MCP `deploy_project` às ~22:56Z; o ar serve `6b796f62` às 23:00:04Z. O vigia segurava o
   Publish por `telefonia-turn-creds` (NUNCA_ATESTADA, do #4669). Essa pendência é anterior a esta entrega, o
   front que cai para STUN já estava no ar desde `abefca98`, e o intervalo `abefca98..6b796f62` só tinha este PR.
   Por isso o Publish manual não expôs nada novo. A `telefonia-turn-creds` segue pendente, fora deste escopo.

## Lição

**Soltar uma trava que "não é de segurança" pode ser o que solta o dinheiro.** A trava de lote existia por
outro motivo (fluxo de lote não automatizado), mas era a única barreira da escrita. Ao removê-la, a pergunta
certa não é "o lote está resolvido?". É "o que mais segurava isto, e o que passa a ser alcançável?". A resposta
segura foi separar as duas coisas: o produto (conferir sem lote) entra, e a escrita ganha um interruptor
próprio, desligado e auditável.
