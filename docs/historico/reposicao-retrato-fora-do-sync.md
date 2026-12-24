# Retrato de estoque fora do sync — e por que 4872/5076 não precisavam de escrita (2026-12-21)

Fecha os 2 itens restantes do roadmap de Pedidos de compra (Sayerlack→Oben): o "retrato congelado" e a issue #4701.

## O que se achava × o que era

**Hipótese de 20/12:** o `ListarPosEstoque` do Omie "deixou de devolver" ~97 SKUs ativos OBEN. O retrato velho
(`sku_estoque_atual.ultima_sincronizacao`) alargava a janela do `em_transito` do motor, e por isso os pedidos
4872/5076, cancelados no portal, seguiam contando 4 un a caminho do SKU 8689731064 e suprimiam a compra.

**Medido em 21/12 (psql-ro):**

- As 116 linhas OBEN com retrato mais de 24 h atrás do último sync são **todas de SKU não habilitado** na reposição
  automática. Os 381 habilitados e os 28 membros de grupo de equivalência estavam frescos.
- A causa é o **desenho** do `omie-sync-estoque`: ele só renova `habilitado_reposicao_automatica` ∪ membro de grupo, e
  o Omie não tem culpa. SKU desabilitado fica com a linha congelada.
- O 8689731064 teve pedido automático diário até 24/10 20:28:40, o mesmo segundo do último retrato, e então foi
  **desabilitado**. Os pedidos 4348, 4872 e 5076 são **imports do portal** (compra manual), não do motor.
- O motor só avalia habilitado, então o trânsito fantasma de 4872/5076 **não muda nenhuma decisão hoje**. O único SKU
  habilitado do 5076 (11896869440) tem retrato do dia, e o 5076 (09/12) já está fora da janela dele. Medido com o
  predicado exato da CTE de prod: `conta_em_transito = f` para ele.

## O buraco real e o conserto

O retrato congelado é inofensivo só enquanto ninguém o lê. Há dois leitores que o leem:

1. **Motor, na re-habilitação.** Se alguém re-habilita um SKU, o recálculo antes do próximo sync lê o número de
   outubro como estoque confirmado, com a janela do trânsito aberta pelo retrato velho. O mesmo vale para um membro
   que sumiu da listagem com linha antiga de outra origem: o insert-se-ausente da edge bate em conflito, a linha
   envelhece e o físico velho entra no `GREATEST` do grupo.
2. **Calendário (`calendario_antecipar_avaliacao`)**, que lê todo SKU ativo com fornecedor, habilitado ou não. Das 116
   linhas congeladas, 92 entravam na base e 62 recebiam "listado" ou "cobre" calculado com o físico de outubro.

**Regra única, "retrato fora do sync":** a linha cuja `ultima_sincronizacao` está mais de 24 h atrás do retrato mais
novo da empresa (`max`, com `fonte_sync LIKE 'ListarPosEstoque%'`) é tratada como desconhecida (ausente ≠ zero).

- **Motor** (`20261221190000`): suprime e loga, com os motivos `linha_retrato_fora_do_sync` e
  `grupo_membro_retrato_fora_do_sync`. Membro inativo no Omie não vota, e a decisão WP `estimado` fica isenta. Ter
  inventário não salva a linha, porque a linha isolada só lê o `sea`.
- **Calendário** (`20261221190100`): a linha velha vira "sem linha" no `LEFT JOIN`, e o ramo que já existia responde
  `sem_estoque`.
- **Tela de pedidos:** o alerta de suprimidos conta também "com retrato antigo (fora do sync)" (`contarSuprimidosPorMotivo`).

**Por que relativo e não absoluto:** se o sync inteiro parar, a referência envelhece junto e o gate não suprime tudo
de uma vez. Quem avisa nesse caso é o selo de frescor e o Sentinela. A sabotagem `relogio-absoluto` da prova fica
vermelha, o que confirma o comportamento.

**Decisões conscientes (precisão > recall):**

- ~~Uma linha velha com estoque ALTO não chega ao log~~: corrigido em 22/12, ver "Os 2 P2 da revisão" no fim.
- Um grupo cujo membro fica para sempre fora da listagem fica suprimido para sempre, mas **visível** (motivo próprio),
  em vez de inflar o estoque do grupo em silêncio como antes.

## Issue #4701 — sem escrita em prod

Não cancelei 4872/5076. O Codex já tinha rejeitado cancelar à mão (P1-7: há NFs efetivadas depois do retrato, então o
físico real é desconhecido) e excluir "portal 6 + encerrado" do trânsito (P1-9). Com o diagnóstico acima, a escrita
nem é necessária:

- hoje o efeito é nulo, porque o SKU não está habilitado;
- se ele for re-habilitado antes do sync, o gate novo suprime a linha;
- depois do sync, o retrato fresco põe o corte da janela em `hoje − 7`, que já exclui 01/12 e 09/12.

O trânsito fantasma morre sozinho no primeiro retrato fresco, sem tocar em pedido nenhum.

## Provas (PG17, com falsificação)

- `db/test-gate-estoque-nao-confirmado.sh`: R1–R6 (linha velha, 23 h, velha com inventário, grupo, membro inativo,
  sync parado) e 6 sabotagens novas vermelhas. 46 asserts.
- `db/test-calendario-operacao.sh`: bloco `ARETRATO*`. `--falsificar` deu 68/68 vermelhas, 6 delas `ret_*`. Passou em
  `C` e em `pt_BR.UTF-8`.
- `db/test-acaminho-relogio-unico.sh`: isola o gate num espelho com limiar de 10 anos, porque a prova espalha
  retratos por dias de propósito. O espelho exige 3 trocas exatas, para não virar no-op calado.

## Revisão

Codex sem cota até 26/12 (o servidor recusou): seguiu o Caminho B, com provas falsificáveis, autodesafio e revisor
independente. **REVISÃO INDEPENDENTE PENDENTE** (Codex retroativo quando a cota voltar).

Revisor independente (subagente, sem a minha conclusão no briefing): **0 P1**. Rodou as 3 provas e conferiu a
paridade e os md5. O que foi consertado no mesmo PR:

- **P2.** Um grupo com membro que saiu do Omie fica suprimido para sempre, e a tela mandava "Sincronizar", que não
  resolve: a edge não renova membro fora da listagem nem o inativa (`inativarNaoEncontrados` só olha habilitados).
  Agora a tela orienta a desativar o membro em Reposição → Embalagem econômica.
- **P3.** A POS-RF2 era cega a constraint ausente (`NULL LIKE`) e conferia 1 dos 2 motivos.
- **P3.** A POS-RF1 não conferia o predicado de grupo.
- **P3.** O ramo de data NULL não tinha dente. Agora há o caso R7 e a sabotagem `data-null-some`: sem o `COALESCE`,
  o suprimido vira NULL e a linha nem compra nem loga.

## Aplicação em prod (2026-12-22)

PR #4734 mergeado. No CI, o replay da cadeia (`db/lib/corpo-vivo.sh`) reprovou a PRE da `20261221190000` (a
cadeia chega com o motor da 20261118, md5 `48ae5fd1…`; a PRE exige o de prod, `f2a94b6d…`, da 20261205160000, que
já é `CV_FORA`). A recusa é a certa; a migration entrou em `CV_FORA` com a prova que a cobre.

Aplicadas por `bun run db:aplicar` (ensaio com ROLLBACK antes de cada uma), na ordem, sobre o commit `f1ef9b028`:

| migration | tentativa/recibo | md5 do corpo em prod (psql-ro, depois) |
|---|---|---|
| `20261221190000` motor | #2003 | `gerar_pedidos_sugeridos_ciclo` = `59c4740f74d83ddf779be171219aab93` |
| `20261221190100` calendário | #2005 | `calendario_antecipar_avaliacao` = `4d8e316868c617e7433d1e3fc6683823` |

Pré-voo: os dois corpos vivos eram os predecessores (`f2a94b6d…`, `3034f3fc…`). Depois: o CHECK do log tem os 4
motivos; ACLs iguais às de antes (`CREATE OR REPLACE` preserva); o motor segue VOLATILE.

**Contagem pós-correção (OBEN, ref = último ListarPosEstoque, 2026-12-22 09:40Z):**

- 116 de 513 linhas têm retrato com mais de 7 dias, as mesmas 116 que ficam mais de 24h atrás da ref.
- Habilitados: 0 de 381 nessa situação. Membros de equivalência ativos: 0 de 28.
- Logo, hoje o motor não suprime nada a mais. O gate passa a valer quando um desses SKUs for re-habilitado, ou quando
  um membro sair da listagem.
- O calendário passa a ver as 116 como `sem_estoque`. Esse efeito está provado pela prova PG17; não foi medido em prod,
  porque o papel `claude_ro` não tem EXECUTE na função (o ACL de prod só libera `authenticated`/`service_role`).
- SKU 8689731064: o retrato segue em 2026-10-24 20:28Z, porque o SKU não é habilitado e o sync não o renova. A partir
  de agora, conta como desconhecido em todo leitor.

**Execução real do motor novo:** o cron `gerar-pedidos-intraday-oben` das 09:15 (SP) de 2026-12-22 rodou sobre o
corpo `59c4740f…` sem erro (`cron.job_run_details` = succeeded). Resultado: 5 pedidos, 65 SKUs, 0 suprimidos, 33
capados, idêntico ao run das 07:15 com o corpo antigo. Era o esperado com 0 habilitados atrás da ref. Issue #4701
fechada com essa evidência, sem escrita em 4872/5076. Edge: nenhuma alterada (nada a atestar em `pendencias:deploy`).
Tela: o texto novo do alerta depende de Publish no Lovable.

## Os 2 P2 da revisão (2026-12-22, `20261222120000`)

A revisão independente do #4734 achou duas subcompras silenciosas que sobraram, reproduzidas em PG17. Em prod nenhuma
acontecia (0 habilitado e 0 membro com retrato velho), então o conserto é preventivo.

**P2-1, retrato velho ALTO.** O gatilho `estoque <= ponto` rodava com o número velho: um SKU re-habilitado com 90 un de
30 dias atrás não disparava e não ia ao log. Decisão: "acima do ponto" com número de outra época não prova nada. Toda
linha cuja decisão se apoia em retrato fora do sync entra na base, é suprimida e **vai ao log**, acima ou abaixo do
ponto. Ela nunca vira pedido e nunca vira estoque 0. Vale também para o grupo com membro ativo velho, mesmo quando os
outros membros já bastam: o aviso sobra, mas não some.

**P2-2, membro INATIVO velho.** Ele não votava no gate, mas somava o físico e o pendente congelados. Decisão: o inativo
vota quando **soma número velho**, e o grupo é suprimido e logado até alguém desativar o membro em Embalagem econômica.
Conta como número velho:

- o retrato fora do sync com contribuição diferente de zero (físico, posição, pendente ou pedido do app a caminho);
- a posição (`inventory_position`) sem data, ou lida mais de 24 h antes do último sync e maior que o físico do retrato, mesmo com o
  retrato fresco. Em prod há uma assim, parada em 06/10, com saldo 0, então hoje sem efeito.

Contribuição zero não vota: galão descontinuado sem saldo não trava o grupo para sempre (o medo original do Codex).
Inativo com leitura fresca segue somando.

**Alternativa descartada:** a primeira versão tirava o inativo velho da soma. A revisão independente mostrou que isso faz
do desconhecido um zero: compra a mais, sem log e sem rastro no item.

**2ª camada:** `skus_inseriveis` exige `estoque_efetivo <= ponto_pedido`. Hoje não muda nada; se o gatilho e a marca de
suprimido um dia divergirem (são duas expressões), a linha admitida só para o log não vira pedido.

**Limites aceitos:** inativo velho zerado mas com pedido antigo do app também trava, porque a janela do a caminho recua
com o retrato dele; fica no log e a saída é a mesma. membro ATIVO com retrato fresco e posição congelada mais alta ainda soma a posição (0 caso em prod).
Linha velha alta com oportunidade pendente do mesmo SKU não vai ao log, como já era abaixo do ponto. Linha de seed e
retrato velho ao mesmo tempo sai no log com o motivo do seed.

**Tela:** o alerta diz que o número antigo acima do ponto também não vale, dá os dois motivos de grupo travado (membro
saiu do Omie, ou quantidade que o sync não lê), e "com retrato antigo" virou parte do total, não uma terceira fatia.

**Prova:** `db/test-gate-estoque-nao-confirmado.sh`, blocos `V*`, `I*` e `W*` (WP estimado), com 14 sabotagens novas, cada
uma com controle verde na mesma invocação. Passou em `C` e em `pt_BR.UTF-8` (`LOCALE_TEST=`).

**Revisão:** o Codex recusou por cota até 26/12. Caminho B com revisor independente (0 P1, 2 P2 e 4 P3; os dois P2 e os
P3 de prova foram corrigidos). **REVISÃO INDEPENDENTE PENDENTE** (Codex retroativo quando a cota voltar).

**Aplicação em prod (2026-12-22, 14:50Z):** `bun run db:aplicar`, tentativa #2018 virou recibo. Conferido por psql-ro:
md5 `59c4740f…` → `ba3f14a7a831f4de1dc42e4708da4469`, VOLATILE, INVOKER, ACL preservado. Publish feito pelo founder e
conferido às 14:52Z no chunk servido (`AdminReposicaoPedidos`: "desse total, N com retrato antigo").

| Run (UTC) | Motor | Pedidos | SKUs | Valor | Suprimidos | Capados | Suspensas |
|---|---|---|---|---|---|---|---|
| 14:15, cron | antigo | 5 | 80 | R$ 90.662,03 | 0 | 34 | 6 |
| 15:19, botão | novo | 5 | 79 | R$ 90.662,03 | 0 | 34 | 6 |
| 16:15, cron | novo | 5 | 79 | R$ 90.662,03 | 0 | 34 | 6 |

Cron `gerar-pedidos-intraday-oben` das 16:15Z: `succeeded` e HTTP 200 (`ok: true`, resposta 43692 em `net._http_response`).

O SKU a menos não vem da correção: dos 116 retratos com mais de 24 h, 0 são de SKU habilitado e 0 de membro de grupo, e
nada foi suprimido. O provável é um item sem preço (o total não mudou e agora nenhum item está sem preço), mas **não
foi identificado**: cada run apaga e refaz os pedidos do dia. O primeiro clique, às 14:58Z, falhou no sync de estoque
(Omie `REDUNDANT`, pág. 55/75) e o botão não recalculou, como desenhado.

## Revisão retroativa com o Fable e a saída que faltava na tela (2026-12-22)

Revisão adversarial do motor inteiro pelo Fable, a pedido do founder, sem as conclusões anteriores no briefing: **0 P1,
1 P2 novo**, 1 P2 já aceito acima (membro ativo com posição congelada) e 6 P3. Nenhum caminho de compra a mais. Fable
também é Claude: a do Codex continua pendente.

**P2 novo, a tela mandava fazer o que ela não fazia.** O alerta dizia "desative o membro em Embalagem econômica", mas
nada no app escrevia em `sku_embalagem_equivalencia`: grupo travado só saía por SQL. Agora:
- Embalagem econômica marca o membro inativo ou com número velho e tem **Desativar no grupo**, com confirmação que mostra
  o último número lido (o motor deixa de contá-lo) e avisa se o catálogo ainda está ativo, caso em que o cron diário
  `reposicao-embalagem-cadastro-wp-daily` recoloca o membro. A menor embalagem do grupo (âncora) nunca ganha o botão.
- O alerta de Pedidos aponta **qual** embalagem tem o número velho e desde quando. A regra é
  `src/lib/reposicao/membro-embalagem-retrato.ts`, espelho do voto do motor: **mudou o voto, mude o espelho**.
- `inventory_position` só é lida por quem tem capacidade de custo; sem ela a posição congelada não aparece e o aviso diz isso.

Prova de que a saída destrava: bloco `S1` do harness do gate (desativou → compra 10; voltou → trava de novo).

**P3 abertos na época (tratados na seção de 2026-12-23, abaixo), 0 caso em prod:** estoque sem data e alto não loga
(`sku_estoque_atual.ultima_sincronizacao` NULL); com `v_retrato_ref` NULL a posição sem data de inativo ainda vota; seed
fresco e alto calado; data no futuro vira referência e suprime quase tudo; inativo zerado e velho com pedido recente do app
trava mesmo sem a janela recuar; o assert `suprimidos_n = log` é tautológico e a 2ª camada não tem prova isolada.

### O botão podia comprar em dobro (revisão do #4751 pelo Fable, 2026-12-22)

**P1, do próprio botão.** O motor só impede o galão de ser âncora enquanto ele é membro **ativo** do grupo (guarda `[P1-c]`).
Desativado, um galão vivo e habilitado (4 em prod: WP87, WP04, WP12, WP69) compra por conta própria, além do quartinho e
sem a conversão. Reproduzido em PG17: 10 QT + 8 GL, contra 8 QT com ele no grupo. Ninguém tinha desativado nada em prod.

**Regra:** só sai do grupo quem está inativo em `sku_status_omie` **e** em `omie_products`, e fora da reposição automática
(`impedimentoDesativar`). Não lido não libera, e a gravação relê antes do UPDATE. Para os demais a saída é o Omie. O
comentário do motor "hoje no-op: galões têm ponto/max NULL" está vencido: 13 dos 14 galões têm ponto e máximo.

Também: a confirmação diz quando a posição não foi lida (RLS de custo devolve vazio, não erro) e mostra pedidos recentes do
app; as desativadas ficam listadas com **Reativar** (antes só um toast de 4 s); o aviso de Pedidos diz a saída de cada
embalagem, inclusive no grupo que ficou só com a base.

**Aberto, sem efeito hoje:** `tint_estoque_wp_catalogo` lista o galão pela linha ativa do grupo. Com a política WP ligada
(hoje desligada), um galão desativado sai da estimativa de estoque WP: rever antes de ligar.

### Casos menores do motor (2026-12-23, migration 20261223210000, **NÃO aplicada**: espera o Codex)

0 ocorrência em prod (nenhuma linha sem data, com data no futuro ou de seed na OBEN). O PR fica em rascunho até o Codex
revisar (cota volta em 26/12 às 18:50); ele revisa junto o corpo da 20261222120000, que segue **REVISÃO INDEPENDENTE PENDENTE**.

- **Sem data = época desconhecida.** Estoque sem `ultima_sincronizacao` vale como o mais velho: suprime e loga. Muda o R7,
  que comprava quando o número era baixo. Linha ausente não muda.
- **Sem referência** (empresa sem nenhum retrato) a posição sem data de um inativo deixa de votar.
- **Seed alto** sem posição passa a ir ao log. Já não comprava.
- **Relógio adiantado:** data no futuro em minoria das linhas recentes é linha isolada, e a referência para em agora; em
  maioria é o relógio do sync, e vale o `max` cru. Duas versões caíram na revisão do Fable, as duas comprando com retrato
  velho: **descartar** as linhas do futuro, e **parar sempre em agora** (com tudo adiantado, 2 dias de atraso parecem frescos).
- **A própria linha com data no futuro** (3ª rodada do Fable) vale como sem data: suprime e loga, e o mesmo para a posição de um
  inativo. Há 1 h de folga: `now()` é o início da transação, e o sync pode gravar enquanto o motor espera a trava.
- **Resíduos da 4ª rodada do Fable** (0 caso em prod; 1, 2 e 4 são deste PR, 3 já existia; o Codex decide se a regra simplifica):
  1. Maioria adiantada **e** uma linha mais adiantada ainda: ela vira a referência, compra como fresca e suprime as outras
     (com log). A regra da linha futura só vale na minoria. Saída possível: ancorar na mediana das recentes, não no `max`.
  2. Na minoria a referência é `now()`, não o último sync: com o sync atrasado, até 24 h de rigor a mais (suprime e loga).
     Saída possível: `max` das linhas até `now()`, só nesse ramo.
  3. `inv_saldo` e o `cmc` da âncora ordenam por `synced_at DESC` sem o teto: posição futura de membro ATIVO ganha da sã e
     cala a compra **sem log**.
  4. Sync do estoque adiantado mais de ~22 h: a posição de um inativo, gravada com o relógio certo, vota (suprime e loga).
- **Prova:** `suprimidos_n` é comparado a uma contagem feita à mão, e a 2ª camada tem prova isolada.
- **Mantido:** inativo velho zerado com pedido recente do app ainda trava o grupo, suprimido e logado; membro ativo com
  posição congelada mais alta ainda soma calado (limite aceito acima).
- `diagnosticarMembro` e a referência da tela acompanham as duas regras.
- **Resíduo:** sync parado há mais de 24 h somado a uma linha no futuro suprime em massa, com log (já era assim).
- **Resíduos (0 caso em prod):** seed alto com posição divergente segue calado (já era assim); seed sem data e com posição
  passa a ser suprimido, com o motivo de retrato.
