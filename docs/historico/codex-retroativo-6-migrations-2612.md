# Revisão retroativa do Codex sobre as 6 migrations de 25 e 26/12 (2026-12-26)

Seis migrations de segurança e money-path foram aplicadas em produção em 25 e 26/12 com revisão só por Fable (Caminho B), porque o Codex estava sem cota. Em 26/12 às 20:15 o Codex revisou a `main` em `b4751280f`: nenhum P0, 2 P1 e 5 P2. Custo: 346 s, 116.142 tokens, 1 tentativa (gpt-6.3-astra, reasoning max).

## Os 2 P1: reais, corrigidos, sem dano em produção

| P1 | O que acontecia | Medido em produção (psql-ro, 26/12) | Correção (`20261226205000`) |
|---|---|---|---|
| 1. Recancelamento mistura dois acontecimentos | `cancelar_pedido_sugerido` aceitava pedido em `cancelado`. Desde o gatilho de carimbo (`20261226030100`), o pedido virava `cancelado_humano` com autor e data do primeiro cancelamento e a justificativa do segundo | 17 pedidos em `cancelado`; nenhum recancelado depois do gatilho; a tela não oferece cancelar nesse status | Todo status `cancelad%` é tratado como já cancelado: nada é gravado e a RPC devolve quem cancelou e quando |
| 2. Correção pós-disparo com dois autores | `corrigir_cancelamento_pos_disparo` gravava o texto do navegador em `cancelamento_pos_disparo_por` e na trilha, enquanto o gatilho gravava o e-mail real em `cancelado_por`; a trilha guardava o nome informado ao lado do uid real | 2 correções, as duas do servidor (sem usuário), com os três autores iguais; nenhuma tela chama a RPC; só master passa no gate | O autor é resolvido uma vez no servidor (e-mail de quem está logado; sem e-mail, o id) e usado nos três lugares. Sem usuário, vale o rótulo do sistema, como antes |

Relação com o que já estava anotado: o P1-1 é o limite "b" do cabeçalho da `20261225131000` ("pedido em `cancelado` continua aceitando o cancelamento humano"), que deixou de ser inofensivo quando o gatilho passou a congelar autor e data. O P1-2 é a parte da pendência 1 de [seg-p2-revisao-retroativa-2512.md](seg-p2-revisao-retroativa-2512.md) que passa pela RPC oficial; o UPDATE direto das mesmas colunas continua pendente lá.

Prova: `db/test-pedido-sugerido-cancelamento-um-acontecimento.sh` (24, nos dois locales). Cada sabotagem declara a saída exata dos casos que devem divergir, e os outros têm de ficar iguais ao verde; nenhuma rodada aceita erro inesperado como acerto.

Aplicada em produção em 27/12 por `bun run db:aplicar` (ensaio antes, aprovação do founder), recibo #2193, PR #4869. Validada depois por `psql-ro`: md5 dos dois corpos igual ao provado, `anon` sem EXECUTE, gatilho de carimbo ativo, contagens intactas (17 `cancelado`, 71 `cancelado_humano`, 2 linhas na trilha).

### Segunda rodada: o Codex revisou a correção

Antes do PR o Codex revisou a correção (832 s, 100.240 tokens): sem P0, P1-1 fechado, e um P1 residual no P1-2. A RPC lia o e-mail antes de travar o pedido e o gatilho lia de novo durante o UPDATE; se o e-mail do master mudasse nesse intervalo, os autores ainda divergiam. Corrigido no mesmo PR: a RPC confere o que ficou gravado (`RETURNING`) e aborta tudo com `[CANCEL-POS-DISPARO-AUTOR]` se os dois campos não forem o mesmo autor. A prova simula a divergência com um gatilho que carimba outro autor (sem duas sessões). A reconferência do delta (817 s, 49.924 tokens) veio sem P0/P1 e deixou três P3 de prova não corrigidos: comparar `ctid` além dos valores na recusa, uma variante da S9 que troque os dois autores juntos, e uma sabotagem `FOR EACH STATEMENT`.

Também entraram, do mesmo parecer: a PÓS exige o gatilho de carimbo por linha, em todo INSERT e UPDATE, sem `WHEN` e sem lista de colunas (o md5 do corpo do gatilho fica de fora de propósito, porque é contrato da migration que o cria); a TRAVA deixou de mexer em `SECURITY DEFINER` e a PRE confere esse atributo; a prova ganhou um status `cancelad%` que só o prefixo reconhece, a comparação da linha inteira antes e depois da recusa, e a igualdade das três datas.

Vizinho da mesma classe, não corrigido: `remover_itens_pedido_sugerido` grava o `p_usuario` do navegador em `pedido_sugerido_evento.usuario`, ao lado do `auth_uid` real.

## Os 5 P2: registrados, não corrigidos

| # | Ponto | Onde | Observação do parecer |
|---|---|---|---|
| 3 | Fechamento de mês concorrente sem prova | `20261226030000_fin_period_lock_insert_eventual_e_estoque.sql` ~93-118; `db/test-fin-period-lock-insert-eventual-estoque.sh` | A prova usa fechamentos já existentes e desfaz cada escrita; não mostra duas sessões com commits reais. Zero fechamentos em produção hoje, então sem dano corrente |
| 4 | Recorrente retroativo fica preso | mesma migration ~9-13 e ~81-85 | Aluguel com início em mês fechado pode ser cadastrado, mas a alteração posterior de valor é recusada. Comportamento anterior à migration; a saída sugerida é nova vigência prospectiva |
| 5 | Pós-condições não validam a matriz inteira | as PÓS das migrations de 25 e 26/12 | Misturam contagem global, presença parcial de evento e existência de policy; falta conferir tabela × evento × papel × operação |
| 6 | Sabotagens aceitam `QUEBROU` por motivo errado | `db/test-fin-period-lock-insert-eventual-estoque.sh` ~98-107 e ~172-180; `db/test-seg-historico-so-insercao.sh` ~173-184 e ~274-281 | Só os nomes dos casos divergentes são comparados. Dois casos fracos em `test-seg-historico-so-insercao.sh`: ~216 (`ai_equipe_le` consulta uma constante) e ~227 (`envio_apaga` apaga um item) |
| 7 | Auditoria de margem parcial | `supabase/functions/algorithm-a-audit/index.ts` ~330-375 | Com mais de 500 registros, falha no segundo lote deixa os 500 primeiros gravados com o carimbo da execução. Risco anterior às migrations |

Os itens 3 e 4 tocam a trava de mês fechado, que é assunto de outra sessão ("DRE: mês fechado só muda se reabrir").

P3 do parecer: os md5 dos corpos conferem com a cadeia declarada; nenhuma mudança acidental de ACL, `SECURITY DEFINER` ou `search_path` nas seis migrations.

## Os P2 3 e 4, conferidos em 28/12

**P2-3 (fechamento concorrente): era brecha de produto, não só de prova.** A 20261226200000 pôs trava consultiva por empresa na aprovação, no DRE e nos eventos recorrentes, mas não na trava geral. Com duas conexões e commit de verdade, um lançamento gravado enquanto a aprovação ainda não tinha commitado entrava no mês já fechado, nas seis tabelas (contas a pagar e a receber, movimentações, orçamento, eventos eventuais, estoque). O DRE aprovado não mudava. A `20261228140000_fin_period_lock_espera_o_fechamento.sql` faz o lançamento esperar a aprovação, e a aprovação esperar o lançamento. O sync do Omie (`service_role`) continua isento e não espera. Prova: `db/test-fin-period-lock-corrida.sh`.

O Codex revisou (238 s, 40.422 tokens): sem P0/P1. Corrigidos no mesmo PR: a liberação de emergência que vence durante a espera (`clock_timestamp()` no lugar de `now()`), a PÓS que aceitava gatilho com `WHEN (false)` e aprovação com outra chave, e a prova, que aceitava erro operacional como divergência e não cobria DELETE nem saída do mês. Aceitos e escritos na migration: deadlock entre transações que cruzam empresas em ordem oposta (uma aborta, nada fica gravado), espera indireta do sync quando disputa a mesma linha de um lançamento manual, e a garantia valer em READ COMMITTED, o isolamento do PostgREST. A versão corrigida não voltou ao Codex.

**P2-4 (recorrente retroativo preso): já resolvido pela 20261226200000.** A trava do recorrente compara as ocorrências antes e depois, recusa só o que mudaria mês fechado, e a mensagem diz a saída: encerrar o atual no fim do último mês fechado e criar outro a partir do dia seguinte. Casos `rec_encerra_no_ultimo_fechado` e `rec_troca_em_duas_etapas` em `db/test-fin-mes-fechado-resultado.sh`.
