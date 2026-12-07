# Giro de corante — Fase 2 (compra dos WP pelo consumo dosado)

Spec: `docs/superpowers/specs/2026-12-05-giro-corante-fase2-design.md` (desenho no #4487, aprovado pelo founder).

## PR 2 — estimador do estoque total de cada WP (#4492)

- Migration `20261205110000_tint_estoque_wp_estimador.sql`. Só objetos novos:
  - depósito e origem semeados;
  - tabela altura → ml do canister, vazia até o founder medir;
  - contagem, recarga, livro de entradas e estimador.
  - Ninguém lê ainda; o motor só passa a ler no PR 5.
- A 1ª versão tomou **4 P0 do Codex**: posição ALTA em NF anterior a pedido, pedido vencido, PO do Omie convertido 2×
  e recebimento divergente. Também levou P1 e P2. Tudo foi corrigido antes de aplicar (spec §4.3, 2ª emenda, e §15):
  - livro em replay cronológico, com identidade conferida (`inconsistente`);
  - vencido confirmável;
  - contribuição do último retrato completo;
  - divergência conta como desconhecida;
  - trava por empresa, com o limite calculado sobre todas as contagens;
  - leitura `SECURITY DEFINER` com gate, porque a RLS de compras é master-only;
  - janela de origem guardada;
  - fuso obrigatório, `NaN`/`Infinity` recusados.
- Prova PG17 (C e pt_BR.UTF-8):
  - 21 cenários e 150 asserts;
  - 17 sabotagens com vermelho exato;
  - no CI roda só o controle.
- **Aplicada em prod** em 2026-12-05 por `db:aplicar` a partir do commit da main `521234a61`: recibo **#1771**, sha256 `5fce5bac…`, depois de um `--ensaio` verde do mesmo sha. 2ª testemunha por psql-ro:
  - 9 tabelas com RLS;
  - RPCs DEFINER só para `authenticated`;
  - wrappers DEFINER para `authenticated` e `service_role`;
  - internas INVOKER só do dono;
  - nenhuma função para `anon`;
  - `tint_entrada_wp_nf_estado`/`_saldo` ausentes;
  - seed OBEN/OB e oben/M01;
  - contagem e conversão vazias.
  `deriva:corpo:prod`, `authz:grants:prod`, `authz:funcoes:prod` e o carimbo passaram. O `authz:rls:prod` divergiu fora do tint (carteira, farmer, `sales_orders`, aberto desde 20/11).
- 2º Codex recusado pelo guard local (exit 79, cota em 85%). Saiu pelo **Caminho B**: prova falsificável mais auto-desafio,
  com `REVISÃO INDEPENDENTE PENDENTE` no PR. Codex retroativo quando a janela reabrir (10/12).

## PR 4 — sensor contado × estimado (banco + aba)

- Migration `20261205140000_tint_contagem_conciliacao.sql`, só objetos novos. Não recria nada do PR 2; só chama o livro,
  o catálogo e as constantes dele. O motor não lê o sensor (§9: pede conciliação, não decide compra).
- **Calculado no instante, nunca gravado.** `tint_contagem_conciliacao_em(p_empresa, p_agora)` devolve um par por
  (contagem C2, WP) com a contagem anterior C1 do mesmo WP. Assim o par se reavalia sozinho quando a extração do trecho
  completa (`completa_em ≤ p_agora`) ou quando entra uma contagem offline intermediária: o par vira C1→Cmeio e Cmeio→C2.
  Um `nao_medido` gravado no instante da contagem ficaria permanente.
- Entradas = `incorporado(t2) − incorporado(t1)` do livro do PR 2, no mesmo horizonte. O incorporado em t2 já tem a NF
  pendente vista em C2 e o "chegou" sem NF, então a lata que chega entre as contagens entra nas duas pontas.
- Estados: `primeira_contagem` · `desconhecido` (NF sem litros ou divergente, livro inconsistente, canister sem
  leitura) · `nao_medido` (trecho sem cobertura de alguma origem) · `coerente` · `exige_conciliacao` com o lado. Nos três
  primeiros o desvio é NULL. Tolerância das DUAS leituras: `max(50 + 405·[sobra C1] + 405·[sobra C2] + Σ resolução C1 e
  C2, 10 % × |retirada|)`.
- Agregado por contagem (`_agregado_em`, com `p_declarados` opcional para o piloto do PR 5; NULL = catálogo inteiro)
  com a precedência do §9: exige → reprova; declarado sem par medido → `nao_medido`; < 5 WP com retirada ≥ 0,5 L →
  `nao_medido`; razão dosado ÷ retirado em [0,90, 1,10] → passa.
- Leitura `SECURITY DEFINER` com gate (staff ou `service_role`), `REVOKE` de `PUBLIC` e `anon`; internas só do dono.
  Views `tint_contagem_conciliacao` e `_agregado` com `security_invoker = on`, conferido no PÓS.
- Prova PG17 `db/test-tint-contagem-conciliacao.sh`: 11 cenários e 86 asserts, 13 sabotagens com vermelho exato,
  em `C` e `pt_BR.UTF-8`, com controle verde na mesma invocação. As três falsificações do §9 são cenários cujo
  vermelho é o veredito: feed zerado, dosado × 1,95 e cinco coerentes + um com −3 L (com lacuna no sexto: `nao_medido`).
  A sabotagem que tira a precedência (2) transforma esse último caso em `passa` e a prova acusa.
- Aba Corantes: seção "Contado × estimado", com o aviso agregado da última contagem e o último par de cada WP. WP sem
  par mostra "Sem contagem". Falha de leitura mostra um aviso próprio e o giro segue na tela. O uso é medido pelo sensor
  `reposicao.corantes_aberta` que a aba já tem no ledger.
- `db/consultas/reconciliacao-corante-fase2.sql` aposentada, com nota apontando para cá.
- Codex sem cota até ~10/12: **Caminho B** (prova falsificável) e `REVISÃO INDEPENDENTE PENDENTE` no PR.
- **Aplicada em prod** em 2026-12-05 por `db:aplicar` a partir do commit de merge do #4497 na main (`1f6e232a2`):
  recibo **#1773**, sha256 `7603c78a…`, depois de um `--ensaio` verde do mesmo sha. 2ª testemunha por psql-ro:
  - as 5 funções existem;
  - wrappers DEFINER executáveis por `authenticated` e `service_role`;
  - internas INVOKER sem EXECUTE para nenhuma role de cliente;
  - nenhuma função para `anon` ou `PUBLIC`;
  - as 2 views têm `{security_invoker=on}`, SELECT para `authenticated` e nada para `anon`.

  `deriva:corpo:prod` (727 identidades), `authz:funcoes:prod` e `authz:grants:prod` passaram. É este o "sensor já em
  produção" que o §7.5 exige antes de ligar qualquer WP. A seção da aba depende do Publish do founder.

## PR 4b — corretiva do sensor pela revisão do Codex

- Codex forçado em 2026-12-05, com a cota em 89% (autorizado pelo founder): gpt-6.2-astra, max. Resultado: 0 P0, 8 P1
  (caminhos de "coerente" ou "passa" falsos) e 6 P2.
- Migration `20261205203000_tint_contagem_conciliacao_codex.sql`. Recria SÓ as duas internas, com assinatura igual; os
  wrappers, as views e o ACL ficam como estavam. Correções no sensor:
  - cobertura decidida por **contenção** (faltar só o instante t2 dava lacuna 0, com a dose de t2 fora da soma);
  - estados novos de `desconhecido`: `dose_sem_corante`, `contagens_mesmo_instante`, `antes_do_livro`,
    `entrada_negativa` e `sem_origem`;
  - no agregado, `p_declarados` parte do próprio array: um WP fora do catálogo continua declarado, pelo uuid;
  - a faixa da razão passou a comparar as **somas inteiras** (0,89996 arredondava para 0,9000 e passava).
- Em prod, 0 de 1.907 doses válidas dos últimos 60 dias vieram sem corante vinculado. Por isso a guarda do
  `dose_sem_corante` não deixa os pares em `desconhecido` à toa.
- Dois P1 caem no livro do PR 2 e foram repassados à sessão da corretiva do estimador (local_86ad4fbc):
  - uma confirmação de chegada alocada à contagem que sincronizou primeiro, não à primeira contagem física;
  - o retrato do Omie, que muda entre t1 e t2 e reclassifica a mesma NF.

  No sensor fica só a guarda: entrada negativa vira `desconhecido`.
- Borda TS e aba:
  - leitura **paginada** pelo `fetchAllPagesComMensagem` canônico (`.order` estável + `.range`; na 72ª contagem de 14 WP, a leitura passaria de 1.000 linhas);
  - o "mais recente" sai da ordem do banco `(contado_em, contagem_id)`, não do `Date` (que perde microssegundos e
    empatava contagens distintas);
  - agregado com veredito incoerente com o motivo LANÇA (antes, "Passa" aparecia com "Dosado ÷ retirado = —").
- Prova reforçada:
  - S12–S19, um cenário por achado (a entrada negativa é injetada no livro);
  - paridade de papéis nos dois sentidos, também no agregado;
  - a sabotagem do PÓS exige a guarda específica (`APPLY.POS_VIEW`), não qualquer falha de aplicação;
  - 114 asserts e 23 sabotagens com vermelho exato, em `C` e `pt_BR.UTF-8`.
- P2 que ficaram como estão:
  - com dois depósitos, o funcionário lê os dois; o vínculo usuário–empresa não existe no PR 2 e é desenho de lá;
  - com `p_declarados` NULL, o conjunto é o catálogo vigente; não há fonte independente dos "14 esperados".
- **Aplicada em prod** em 2026-12-06 por `db:aplicar` a partir do commit de merge do #4505 na main (`98ced848f`):
  recibo **#1777**, sha256 `d883bcb7…`, depois de um `--ensaio` verde do mesmo sha. 2ª testemunha por psql-ro:
  - as 2 internas são INVOKER, sem EXECUTE para `anon`, `authenticated` ou `service_role`, e o corpo novo está lá
    (`contagens_mesmo_instante`, `dose_sem_corante`, `na_faixa`);
  - os wrappers continuam DEFINER, sem `anon`;
  - as 2 views seguem com `{security_invoker=on}`.

  `deriva:corpo:prod` (736 identidades), `authz:funcoes:prod` e `authz:grants:prod` passaram. A aba nova (paginação e
  desempate pela ordem do banco) depende do Publish do founder.

## PR 5 — política WP + motor + tick (banco, nasce desligado)

- **Aplicada em prod (#4499, merge 219215ffd):** `bun run db:aplicar` a partir do commit da main, depois de um
  `--ensaio` com ROLLBACK. Recibo **#1775**, sha256 `bb30f5d8…`. A 2ª testemunha por psql-ro conferiu:
  - md5 do motor `f2a94b6d…`, do tick `fbf2f58a…` e da oportunidade `8da9fd08…`;
  - RLS nas 2 tabelas;
  - 14 WP configurados e **0 ativos**; chave global ausente;
  - cron `tint-politica-wp-recalcular` ativo;
  - nada executável por anon/PUBLIC; as 4 colunas de rastro presentes.

  Ainda não há versões: a 1ª sai no cron das 09:10 UTC. Nenhum Publish nem edge.
- Migration `20261205160000_tint_politica_wp_motor.sql`. O timestamp 20261205140000 colidia com o do sensor (#4497),
  por isso o renome. Objetos novos: `tint_politica_wp` (append-only, uma linha por versão) e `tint_politica_wp_config`
  (os 14 WP desligados). Funções: `tint_politica_wp_serie_em`, `_recalcular(p_agora)` (escritor único, cron
  `tint-politica-wp-recalcular` às 09:10 UTC, entre o `omie-sync-estoque` e o motor), `_aceitar`, `_ligar`, `_desligar`
  e `_decisao_em`. O desligador global `reposicao_politica_wp_oben_ativo` fica ausente, o que equivale a desligado.
- **Recriadas, no molde TRAVA → PRE → CREATE → PÓS** (md5 conferido antes e depois; ACL re-emitido nomeando as roles):
  - `gerar_pedidos_sugeridos_ciclo` → `f2a94b6d…`;
  - o tick de auto-aprovação `reposicao_alerta_pedido_minimo_tick` → `fbf2f58a…`, com veto para pedido com item de política WP;
  - `gerar_pedidos_oportunidade_ciclo` → `8da9fd08…`, com reserva por GRUPO (QT+GL) nos dois sentidos.

  Desligado, o motor não chama a decisão e os três seguem iguais ao de antes: a paridade por duas execuções com EXCEPT
  ALL nos dois sentidos prova isso.
- Regra `wp-v1` (spec §7.1/§7.2 emendadas): `pp = max(P99_W + maior dia, d·W, maior dose)`, `E` = 8, `R` = 7, lote
  mínimo de 1 QT e fusível de 1,5×. A primeira versão sempre exige aceite. Com feed parado (≥ 4 dias), a versão nova sai
  inválida e o motor mantém a aplicada. Estimativa ausente, ou WP sem contagem, deixa o WP fora da política, e o gate
  registra o motivo. Ausente nunca vira zero.
- Replay (`scripts/replay-politica-wp.ts`, série em `db/consultas/replay-politica-wp-serie.sql`): 1 falta em 72
  ciclos (98,6%), com prazo planejado e também com 4 dias de aprovação; caixa médio de ~R$ 5,0 mil nos 14 WP. A falta
  é o WP02, com dois picos dentro do mesmo prazo de entrega. Nos lentos (WP42, WP71, WP88), a condição "lata ≤ 365 dias"
  não se fecha.
- Prova PG17 `db/test-tint-politica-wp-motor.sh`: 13 cenários, 102 asserts e 14 sabotagens com vermelho exato. Passou
  em `LC_ALL=C` e em `pt_BR.UTF-8`. Entra no núcleo do CI com `falsificar=fora-do-ci`. Sete provas irmãs do motor
  seguiram a fixture nova; duas âncoras foram renomeadas e ganharam a guarda de sabotagem no-op (`cmp -s`).
- Codex sem cota: **Caminho B** e `REVISÃO INDEPENDENTE PENDENTE` no PR. Follow-ups:
  - alerta de feed parado no canal de alertas de reposição (§7.4);
  - UI do rastro e do aceite;
  - PO 1337 (contagem dupla depois do dedup_app de 7 dias).

## Corretiva do estimador — P0s do 2º Codex (retroativo)

- Migration **nova** `20261205180000_tint_estoque_wp_estimador_corretiva.sql`. A `…110000` (recibo #1771) não foi
  editada. A PRE confere o md5 do `prosrc` de prod das 7 funções recriadas (pré-voo: as 12 do estimador eram
  byte-idênticas ao repo). Assinaturas e colunas lidas pelo motor (PR 5) e pelo sensor (PR 4) foram preservadas;
  o `CREATE OR REPLACE` mantém o ACL.
- O que fecha (tudo deixa a posição útil + a caminho mais BAIXA, ou `desconhecido`):
  - **P0 NF casada cadastrada depois da contagem:** a absorção ambígua vale para a parte livre de QUALQUER NF emitida
    antes de uma contagem e conhecida depois, não só para a avulsa.
  - **P0 PO manual datado pelo 1º retrato:** passa a valer o último retrato completo ANTERIOR ao 1º que o viu, ou
    `-infinity`.
  - **P0 reparo de cabeçalho retrodatando o item:** a NF é conhecida em `greatest(cabeçalho.created_at, item.created_at)`.
  - **P0 recebimento sem conferência:** conferência parcial (`em_conferencia`, ou `pendente` com escaneado > 0) vira
    `desconhecido`. O item intocado (`pendente`, 0 escaneado) segue valendo a faturada; esse limite já está documentado no
    spec §4.3.
  - **P0 volume morto de origem ativada depois da contagem:** a conversão é buscada pela vigente em `p_agora`. Volume
    morto ausente com líquido no canister vira `desconhecido` (`canister_sem_calibracao`), nunca zero. A desativação
    depois da contagem tira o líquido da máquina: o descartado sai do total e o transferido vai para a sobra. A
    semântica foi alinhada com a sessão M02 (PR 6).
  - **P1 identidade pública** usa `s_orfao`, não `v_orfao`.
  - **P1 offline confirmando a mesma lata 2×** (pela NF e pelo pedido): a absorção da lata confirmada sem NF vem antes da
    parte vista. A leitura histórica (`em_interno`) vê todas as contagens gravadas; a RPC de contagem calcula o a caminho
    só com as contagens até o próprio instante.
  - **P1 edição de dose:** tabela nova `tint_consumo_dose_maxima` (RLS, nenhum privilégio), com gatilho AFTER em
    `tint_consumo_corante` que só sobe o valor. O dosado é `greatest(itens atuais, máximo já visto)`, inclusive para
    preparação rejeitada depois. Um UPDATE NULL→Y do PR 6 dispara o gatilho; X→Y deixa X baixo (lado seguro).
  - **P2:** a regex de fuso exige a hora.
- **Prova sem falso verde:**
  - `_t_livro_fecha` recalcula a identidade por fora;
  - `_t_posicao` lê útil + a caminho;
  - O1, K1 e A1 ganharam asserts que mordem.
  - 8 cenários novos com valores contados à mão: M1, O2, RC, D2, MV, DS, DE, K2.
  - Resultado: **29 cenários, 189 asserts, 31 sabotagens com vermelho exato** (17 antigas re-ancoradas na corretiva + 14 novas).
  - As provas do motor e do sensor aplicam a corretiva por cima.
- 3º Codex (06/12, com a reserva liberada pelo founder): **bloqueou o apply** com 3 P0 novos e brechas que ficaram
  abertas. Como a migration não tinha sido aplicada, as correções entraram NELA MESMA (o md5 da PRE não muda: confere
  a base). Cada contraexemplo virou um cenário contado à mão que fica VERMELHO com a versão anterior desta corretiva:
  - **P0 órfão/bolsão × vista** (OV: 2.430 para 1.620): a nota casa com pedido aberto pelos litros INTEIROS (absorver
    não devolve o pedido). A `avulsa_ml` da linha `saldo` passou a ser líquida e pode ficar < 0; as parcelas por NF
    continuam ≥ 0.
  - **P0 vista futura** (VF: 1.620 para 810): a parte vista numa contagem posterior a `p_ate` não credita a NF. O
    "chegou" das posteriores continua valendo (K1), porque só baixa o a caminho.
  - **P0 destino NULL** (DN: 1.810 para 810): a CHECK da base aceita NULL; agora NULL é descartado.
  - **PO manual** (O3: 1.620 para 810): o envio é datado pelo INÍCIO do retrato completo anterior. Fica como limite a
    contagem que inclui a lata antes do 1º retrato que vê o PO.
  - **Corrida de visibilidade** (CV: 1.620 para 810): a absorção ambígua vale até 15 min depois de a NF ser conhecida.
    A RPC escolhe as NFs do "chegou" ANTES de gravar o próprio item.
  - **Lote escaneado** sem o UPDATE do item e **`em_conferencia` com 0 escaneado** (D2) viram `desconhecido`.
  - **Unidade ambígua** (D3): `conferido` só vale se bater em latas.
  - **Descarte depois da contagem** (DS, inclusive com a recarga omitida) deixa o WP `desconhecido` até recontar. O
    transferido segue calculando (TR: canister positivo vai para a sobra).
  - **Dose com data mudada** (DT, com doses semeadas no template ANTES da corretiva): `tint_consumo_dose_maxima` guarda
    também `data_min`/`data_max`, e a dose entra na janela se qualquer data vista cai nela (650 para 550 úteis).
  - Prova: `_t_posicao` lê a posição como o motor (`negativo` vale 0, `desconhecido` vale NULL); helper `_t_parcelas`;
    asserts separados de útil e a caminho no K1; H1 com avulsa e ambíguo; K3 (o par do K2 com duas latas distintas); A1
    com o útil exato de 1.850; RC lido antes do reparo. As sabotagens C3 e C4 foram separadas por camada.
  - Resultado, com `--falsificar` em `LC_ALL=C` e em `pt_BR.UTF-8`, no mesmo controle verde de cada invocação:
    - estimador: 38 cenários, 239 asserts e 48 sabotagens com vermelho exato;
    - motor com a corretiva por cima: 102 asserts e 14 sabotagens;
    - sensor com a corretiva por cima: 114 asserts e 23 sabotagens.
    A F1 do sensor foi re-mirada. Com a vista creditada por `p_ate`, cortar as contagens do livro de t2 virou
    no-op; agora ela recria o livro da corretiva com a vista da C2 fora. A F7 do estimador deixou de morder em O1/O2:
    com `_t_posicao` lendo o estado como o motor (`negativo` = 0), a posição sabotada coincide com a esperada.
  - Não procede: `lock_timeout` no gatilho, porque o único writer é a promoção, que é serializada. O sensor com
    contagens fora de ordem fica com o dono do sensor. O O1 com `id_item` NULL→ID é P2 e está registrado.
  - **Revisão independente:** sem cota para o 4º Codex, o founder decidiu que o Fable revisaria a versão final antes
    do apply. O parecer sobre o head 7b2a3e026 foi **APLICAR**: nenhum P0 demonstrado, e os 9 P0 do 3º Codex fechados,
    cada um testado por variação. Registrados sem mudar a migration:
    - **P1:** a absorção ambígua pega quase toda NF em dia de contagem, porque `emitida_em` é 00:00 e `conhecida_em`
      é o fim do dia. Fica do lado seguro, mas o motor pode recomprar uma NF em trânsito. **Decisão de produto
      antes de ligar qualquer WP no motor.** → **Decidido em 07/12: fica como está.** O motivo está em
      "Decisão do P1 da absorção ambígua", mais abaixo.
    - P2: falta o bloco TRAVA antes da PRE nas 7 funções. Mitigado pelo apply serializado e pela conferência
      feita na hora: nenhuma outra migration as recria e não havia PR de tint aberto.
    - P2: dose redatada para depois da desativação da origem some do dosado.
    - P2: a NF absorvida pelo bolsão fecha outro pedido aberto.
    - P2: `avulsa_ml` pode sair negativa no wrapper público, o que é esperado pela identidade, mas fica exposto.
    - P2: a PÓS cobre pouco com 0 contagens.
  - **Aplicada em prod** em 06/12, às 20:10:55Z: `bun run db:aplicar` a partir da main (a4d1fa72b), depois de um
    `--ensaio` com ROLLBACK. Recibo `db_aplicacoes` **#1796**, estado `aplicada`, sha256 `732229da…2395`.
    2ª testemunha por psql-ro:
    - md5 de `tint_estoque_wp_estimado_em_interno` = `ed7c989c3f5898bf320f5874f9e59305`, que é a PRE do delta
      do PR 6;
    - `tint_consumo_dose_maxima` com RLS, 9.293 linhas (igual à agregação esperada) e `data_min`/`data_max` NOT NULL;
    - gatilho habilitado;
    - internas sem EXECUTE para `anon`/`authenticated`.
    Nenhum WP ligado no motor.
- Follow-ups:
  - o sensor do PR 4 ainda calcula o dosado pelo consumo bruto, não pela dose máxima;
  - depois do apply, a tabela nova entra em `scripts/authz-tabelas-fechadas.ts` (padrão do #4501);
  - a CHECK `tint_estoque_origem_destino` aceita `desativada_em` com destino NULL, e o runbook da M02 diz o contrário.
    O estimador já trata NULL como descartado; falta fechar na fonte (`destino_canister IS NOT NULL` quando desativada)
    ou corrigir o runbook.

## PR 6 — prontidão para a 2ª máquina (M02), parte banco

- Migration `20261205200000_tint_prontidao_m02.sql`. Nenhuma M02 nasce: ela entra só como **capacidade** e, nas provas,
  como fixture. O que muda:
  - modo `preparations_only` no enum `tint_integration_mode`;
  - índice único parcial em `sync_token`, porque a edge passa a achar o agente pelo token;
  - `tint_corante_origem`: mapa (account, store_code, id local) → `tint_corantes`, todo validado, com a M01 semeada pela
    ponte atual (`validado_via = 'ponte_catalogo'`);
  - `tint_corante_origem_recomposicao`: o recibo de cada validação.
- **Promoção pelo trio.** `tint_promote_preparacoes` resolve o WP pelo mapa da origem. A ponte da conta
  (`tint_corantes.id_corante_sayersystem`) só vale para a origem **dona do catálogo** (`automatic_primary`): a M01
  segue igual, inclusive para um corante novo no catálogo dela. A M02 resolve só pelo mapa. O PU é **conhecido fora do
  escopo**: aponta para a linha PU de `tint_corantes`, que não é WP. O id sem mapa fica NULL (desconhecido).
- **`tint_corante_origem_validar`** (master pelo app, ou a sessão `postgres` do envelope): grava o mapa e **recompõe** os
  fatos NULL daquela origem. É um passo explícito e auditado, porque o recibo do run impede reaplicar o lote. Trocar um
  WP já validado é recusado (`TM002`), e corante de outra conta também (`TM003`). A validação e a promoção da mesma
  origem não se cruzam: a validação toma a trava exclusiva, a promoção a compartilhada. Sem a trava, um lote promovido
  no meio da validação ficava NULL para sempre (sabotagem F4).
- **Giro da Fase 1 por depósito.** `tint_corante_cobertura_deposito_em(p_empresa, p_agora)`: um dia só é coberto se toda
  origem esperada naquele dia estiver coberta, e a janela é a ilha mais recente. `coberto_ate` é a menor fronteira entre
  as origens esperadas agora. `tint_corante_consumo_diario_em` e `tint_corante_giro_em` ganharam versões com
  `p_empresa`, que somam as origens do depósito (cada dose dentro da janela ativa da sua origem). As versões de 1
  argumento, lidas pelas views, delegam para `'OBEN'`. O estado `mais_de_uma_loja` deixou de existir.
- **O estimador ficou de fora (dividido em 2026-12-06).** A corretiva `20261205180000` (#4507, em draft até o 3º Codex)
  também recria `tint_estoque_wp_estimado_em_interno`, e essa é a única função em comum. Para não prender o resto, esta
  migration saiu sem o estimador. O delta do PR 6 entra numa migration própria, por cima da corretiva:
  - desativação formal depois da contagem: `descartado` sai do total e `transferido` vai para a sobra, sem volume morto;
  - taxa emprestada de outra origem (menos de 30 dias cobertos) marca `projetada`, com motivo `taxa_de_outra_origem`.
  As 8 asserções e as 4 sabotagens desse delta (F13–F16) estão no commit `8a8af6c8c` do harness. Até lá nenhuma M02 existe,
  então o estimador vivo não encontra o caso.
- **Recriadas no molde TRAVA → PRE → CREATE → PÓS.** Os predecessores foram medidos na prod (o template da prova
  confere os mesmos md5). Os novos corpos:
  - `tint_promote_preparacoes` `36eca085…` → `e2da2792…`;
  - diário (1 arg) `21db89fd…` → `34722614…`;
  - giro (1 arg) `d674c7c2…` → `5534354a…`.
- Prova PG17 `db/test-tint-prontidao-m02.sh`: 12 cenários, 85 asserts, 12 sabotagens com vermelho exato, em `LC_ALL=C`
  e em `pt_BR.UTF-8`. Cobre o §11 item 6, menos o delta do estimador:
  - mesmo id local → WP diferentes com o mesmo `preparacao_id` e reenvio, pela promoção real;
  - 400 + 600 ml → 1 L no dia (diário, série da política e estimador);
  - lacrado contado uma vez;
  - a empresa isola;
  - M02 parada → cobertura parcial com a M01 saudável;
  - M02 desativada: doses anteriores preservadas, sem exigência futura na cobertura (o destino do canister no estimador
    vem com o delta);
  - plano real → lote → `promovido` em `preparations_only`;
  - **paridade** com a M01 sozinha: estimador (intacto), diário e giro iguais às cópias das funções vivas (EXCEPT ALL nos dois
    sentidos).
- **Limite conhecido:** a conciliação do PR 4 não conhece o destino do canister. Um descarte entre duas contagens
  aparece nela como deriva negativa, explicada pelo destino registrado.
- Sem RPC de cadastro ou desativação de origem: as constraints da tabela já exigem o destino junto com a data. A
  sequência para ligar uma M02 real está no PR da edge.
- **Aplicada em 2026-12-06** (#4516, `e23b25e53`): `db:aplicar` com ensaio antes, **recibo #1786** (`aplicada`, sha256
  `b83d7cf9…`). 2ª testemunha via psql-ro:
  - md5 dos três corpos = os da PÓS;
  - enum com `preparations_only`, índice do token presente, RLS ligada nas duas tabelas;
  - mapa da M01 com 26 linhas `ponte_catalogo`, e nenhuma ponte da conta sem mapa;
  - zero lojas `preparations_only`; a única origem é `oben/M01`.
- **Regressão achada na testemunha, e consertada.** A delegação 1 arg → 2 args fechou a leitura de diagnóstico de
  `v_corante_consumo_diario`: a view dá SELECT ao `claude_ro`, mas a função de 2 argumentos não lhe dava EXECUTE, e sob
  psql-ro a view passou a responder `permission denied`. O app (`authenticated`) e o `service_role` não foram afetados.
  Conserto: `20261206170000_tint_giro_deposito_leitura_claude_ro` (GRANT condicionado ao papel, como em
  `20261125230000`), **recibo #1788**. Depois dele, sob psql-ro, `v_corante_consumo_diario` devolve 2520 linhas e
  `tint_corante_cobertura_deposito_em('OBEN', now())` roda na prod. `v_corante_giro` **segue ilegível ao `claude_ro`, e
  sempre foi**: o portão de staff dela (`auth.uid()`) existe desde `20261028100100`, e o `claude_ro` não alcança o schema
  `auth`. Não é regressão. **Lição:** delegar uma função de leitura para outra com ACL mais fechada muda quem
  lê a VIEW que usa a primeira. A prova PG17 não modela os papéis da prod (`claude_ro`, `sandbox_exec_*`), então confira
  a leitura sob psql-ro logo depois do apply.
- **Conector 0.3.3 publicado** (run `sayersync-release` 47639075286, aprovado pelo founder): `ESTADO=PUBLICADO`, manifest
  servido 0.3.3, exe com sha256 `e4963638…` e assinatura Ed25519 conferidos.

### PR 6, A2 — estimador com taxa emprestada (`20261206200000`)

- Feito depois que a corretiva `20261205180000` (#4507) foi aplicada (**recibo #1796**). O 3º Codex mudou o corpo do
  estimador em relação ao que o PR 6 tinha em `8a8af6c8c`, e **o destino do canister já entrou por ela**:
  - descartado sai do total;
  - destino NULL conta como descartado;
  - descarte depois da contagem deixa o WP `desconhecido` até recontar;
  - transferido vai para a sobra.

  A A2 ficou só com a taxa emprestada: uma origem com menos de 30 dias cobertos projeta com a média das outras, e
  agora marca `projetada` com o motivo `taxa_de_outra_origem`.
- A migration recria só `tint_estoque_wp_estimado_em_interno`, com o corpo da corretiva e três acréscimos
  (`v_proprias`, o agregado das taxas próprias e o `IF` da marcação).
  - PRE: md5 vivo ∈ {`ed7c989c…` (prod depois do #1796, conferido via psql-ro), `d16fc9b3…` (este)}.
  - PÓS: corpo, atributos (`STABLE`, `search_path`, não definer) e ACL (nenhum papel de API executa) preservados; o
    estimador roda.
  - O md5 do prosrc foi calculado direto do texto entre `$$`, e o mesmo cálculo sobre o corpo da corretiva reproduz o
    `ed7c989c…` da prod.
- Harness `db/test-tint-prontidao-m02.sh`:
  - a corretiva entra no template, e a A2 é aplicada depois da A1;
  - M6/M6T/M9 recuperaram as asserções do estimador. O M6 descartado agora espera `desconhecido` +
    `canister_descartado`, a regra da corretiva; antes esperava `ok`;
  - o M8 compara os canisters inteiros (o corte de `destino`/`descartado_ml`/`transferido_ml` existia porque o
    estimador antigo não tinha esses campos);
  - F13–F16 sabotam a A2: F13–F15 o destino que ela carrega, F16 o delta.
- Runbook `giro-corante-ligar-m02.md`: o aviso "não desative antes do delta" saiu, porque a corretiva já cobre. Entrou a
  orientação de recontar depois de descartar, e a explicação do `projetada` dos primeiros 30 dias.
- Prova: `db/test-tint-prontidao-m02.sh --falsificar`, exit 0 em `C` e em `pt_BR.UTF-8`, com 94 asserts e 16 falsificações
  com vermelho exato. Mergeado no #4527 (`e45c33f76`).
- **Aplicada em 2026-12-06** com `db:aplicar` (ensaio antes, exit 0): **recibo #1802** (`aplicada`, sha256 `ca516861…`).
  2ª testemunha via psql-ro:
  - md5 do corpo = `d16fc9b3…` (o da PÓS);
  - `STABLE`, `search_path` preservado, não definer;
  - nenhum EXECUTE para anon, authenticated ou service_role;
  - `deriva:corpo:prod` não acusa o estimador.

  O `claude_ro` não executa o estimador interno (a ACL é só do dono, desde antes): quem provou a execução na prod foi a
  PÓS, dentro da transação do apply.

### PR 6, A3 — cobertura e taxa desde a ativação da M02 (`20261206233000`)

- Origem: revisão independente da A1/A2 feita pelo **Fable** (o Codex estava sem cota). Nenhum P0 nem achado de
  segurança, mas dois P1 que só apareceriam no dia em que a M02 fosse ligada. Conferi os dois no código antes de
  corrigir.
  - **Cobertura do depósito (A1).** Cada origem só cobria a partir da 1ª dose DELA (`tint_consumo_cobertura_em`).
    Com a M02 ativada numa segunda e a 1ª dose na quinta, segunda a quarta ficavam "esperadas e não cobertas", e a
    ilha do depósito recomeçava na quinta: giro em `cobertura_insuficiente` por cerca de 60 dias no go-live. O mesmo
    acontecia numa desativação no meio do dia.
  - **Taxa do estimador (A2).** A cobertura da taxa não era recortada pela ativação. A carga desde o piso de 400 dias
    dava à M02 nova 90 dias "cobertos" e uma taxa própria diluída: 10 dias a 90 ml/dia viravam 10 ml/dia, sem
    `projetada`, e o estoque estimado ficava alto.
- **Correção.**
  - Na cobertura, a origem cobre o trecho ATIVO dela no dia, de `max(início do dia, ativa_desde)` a
    `min(fim do dia, desativada_em)`. A trava contra a pré-história deixa de ser a 1ª dose de cada origem e passa a ser
    a 1ª dose do DEPÓSITO: a menor, entre as origens, do maior entre a 1ª dose e o dia da ativação. Origem sem extração
    segue sem cobrir (ausente ≠ zero).
  - Na taxa, a cobertura é multiplicada por `[ativa_desde, desativada_em)`. O resto do estimador é o da A2, byte a
    byte.
  - Com uma origem só, nada muda. A M01 da prod está ativa desde 26/01 à meia-noite de SP, com a 1ª dose no mesmo dia
    (conferido via psql-ro). Paridade M8.
- Molde TRAVA → PRE → CREATE → PÓS, nas duas funções.
  - PRE: md5 vivo ∈ {predecessor medido na prod via psql-ro, este}. Cobertura: `d6889635…` → `b052e6e5…`.
    Estimador: `d16fc9b3…` → `b83a04e6…`. O método de md5 reproduz os dois predecessores da prod.
  - PÓS: corpo, atributos e ACL (a cobertura executável por authenticated e não por anon; o estimador interno por
    nenhum papel de API), e executa a cobertura, o giro e o estimador.
- Harness `db/test-tint-prontidao-m02.sh`: a A3 é aplicada depois da A2.
  - Cenários novos de go-live realista:
    - **M11**: ativação às 14h, 1ª dose 4 dias depois, carga desde o piso;
    - **M12**: ativação e desativação no meio do dia;
    - **M13**: M02 sem extração, que tem de falhar fechada.
  - F7, F8 e F13–F16 passaram a sabotar a A3, que é o corpo vivo. A sabotagem da A1/A2 nesses corpos só derrubaria a
    PRE da A3.
  - F17–F21 sabotam o delta: a trava por origem, os dois recortes de dia parcial, a trava do depósito e o recorte da
    taxa.
- **Revisão do Fable da A3:** fecha os dois P1, sem P0 nem P1 novo. Achou três pontos, corrigidos antes do PR:
  - a trava "sem dose nenhuma, nada coberto" era código morto, porque `greatest` ignora NULL e uma origem sem dose
    devolvia o dia da ativação. Agora é `FILTER (WHERE primeira IS NOT NULL)`, com o cenário **M15** e a sabotagem
    F22;
  - o `greatest` com o dia da ativação não tinha dente: entrou o cenário **M14**, com uma dose de bancada antes do
    go-live, e a sabotagem F23;
  - o teto `desativada_em` da taxa não tinha dente: entrou o cenário **M16** e a sabotagem F24.
- Prova: `db/test-tint-prontidao-m02.sh --falsificar`, **exit 0** em `C` e em `pt_BR.UTF-8`, com 111 asserts e 24
  falsificações com vermelho exato. Parecer final do Fable: **APLICAR**, sobre o sha256 `17696c89…`. Mergeado no
  #4534 (`5c782c47c`).
- **Aplicada em 2026-12-07** com `db:aplicar` a partir da main (ensaio antes, exit 0): **recibo #1808** (`aplicada`,
  sha256 `17696c89…`). 2ª testemunha via psql-ro:
  - md5: cobertura `b052e6e5…` e estimador `b83a04e6…` (os da PÓS);
  - `STABLE`, `search_path` preservado, não definer;
  - ACL: a cobertura sem anon e com authenticated; o estimador interno sem nenhum papel de API;
  - a cobertura do depósito na prod segue idêntica à de antes do apply (26/01 a 04/12, `coberto_ate` 05/12 08:52):
    paridade com a M01 sozinha;
  - o diário do giro roda pela cobertura nova;
  - `authz:claude-ro:prod` dá exit 0, e `deriva:corpo:prod` não acusa nenhuma função `tint_`.

## PR 5b — corretiva pré-piloto da política WP (banco + texto da razão)

- Migration `20261206180000_tint_politica_wp_pre_piloto.sql`. Ela fecha os achados da revisão retroativa do PR 5 e o
  buraco de prova do sensor antes de o piloto ser ligado. **Nada liga:** os 14 WP seguem desligados e a PÓS-7 confere
  isso. Recria `_skus_piloto`, `_aceitar` e `_ligar` no molde TRAVA → PRE → CREATE → PÓS (predecessores = corpos da
  20261205160000, md5 lido da prod). Cria `_fora_da_decisao` (régua interna), `_alertar` e a guarda de TRUNCATE.
- **Alerta da política congelada (§7.4):** `tint_politica_wp_alertar(p_agora)`, com cron próprio
  `tint-politica-wp-alertar` às 09:20 UTC. Escreve no canal `fornecedor_alerta` (tipo `outro`), que já sai por e-mail e
  já é vigiado pelo Sentinela. Há quatro motivos, e só para WP **ligado**:
  - `recalculo_parado`: a versão mais nova passa de 48 h;
  - `congelada`: a mais nova é inválida;
  - `aceite_pendente`: o fusível segura há 3 dias ou mais;
  - `fora_da_decisao`: a âncora saiu da régua do motor depois do ligar.

  Um alerta aberto por WP e motivo, relembrado a cada 7 dias.
- **Ligar/aceitar endurecidos:**
  - só a versão mais nova (TP006);
  - a política não pode estar congelada nem ter mais de 48 h (TP007);
  - a âncora precisa cair na decisão do motor (TP005). A régua `tint_politica_wp_fora_da_decisao` espelha o WHERE de
    `gerar_pedidos_sugeridos_ciclo` sobre a âncora: equivalência ativa e não galão, habilitado, automático, com
    fornecedor, família comprada, ativo, não 450/405 ml, não tipo 04;
  - contagem com data futura não precisa de guarda no TP003: o `tint_contagem_registrar` já a recusa (a prova
    tropeçou nisso ao tentar cobrir o P2-2 do revisor).
- **Gate do `skus_piloto`:** ligado, ele exige `service_role` ou a capacidade de compras. **Sem JWT, passa**, porque o
  pg_cron `afiacao_ciclo_oportunidade_diario` chega à função sem claims. Travar esse caminho quebraria a oportunidade
  no dia do piloto: achado meu, pego antes da prova. A `service_role` ficou só com SELECT nas duas tabelas da política.
- Prova PG17 `db/test-tint-politica-wp-motor.sh`: 17 cenários, 160 asserts e 40 sabotagens com vermelho exato, em `LC_ALL=C` e em `pt_BR.UTF-8` (antes: 13, 102 e 14). O núcleo do CI segue com `falsificar=fora-do-ci`. Os cenários novos são FU (salto 2× → fusível; o motor segue
  na aplicada), DS (desconhecido → físico do Omie + a caminho do livro uma vez), NG (negativo → físico 0), AL (alerta) e
  PERF (só com `MEDIR=1`). Sensor `db/test-tint-contagem-conciliacao.sh`: o cenário S20 (razão 1,15) e a sabotagem F24
  (sem `s_dos <= razao_max * s_ret`).
- Custo medido (PERF, volume pessimista): o custo é do estimador do catálogo inteiro
  (`tint_estoque_wp_estimado_em_interno`), que a decisão chama. No volume pessimista (6 WP × 4 doses/dia + uma
  extração por dia, 7.536 doses), a decisão leva 34,5–38,6 s e o motor ligado, ~35 s (desligado: 10 ms). Projetado
  para os 14 WP de prod (× 14/6), dá ~81–90 s: **abaixo do timeout de 120 s, mas acima da margem de 60 s que a prova
  pedia de início**. O assert ficou no limite duro (120 s), e a margem perdida é achado deste PR. Com volume parecido
  com o de prod (2 doses/dia/WP, extração semanal; a prod tem 9,3 mil doses em 14 WP e 52 extrações), a decisão cai
  para 8,9 s (~21 s projetado). A prod não deu para medir: o `claude_ro` não executa o estimador. Follow-up: otimizar
  o estimador antes de o volume crescer (a série vai a até 400 dias).
- Front: na aba de conciliação, a razão vai a até 4 casas. Na borda arredondada e reprovada aparece "logo abaixo de
  0,90" / "logo acima de 1,10". **Publish necessário.**
- Codex sem cota (100% até 10/12): **Caminho B** e `REVISÃO INDEPENDENTE PENDENTE` no PR. O revisor adversarial Fable
  pegou o `_t_feed` não idempotente (o 2º feed abortava metade do L), a régua do TP005 mais curta que o motor, o WP ligado
  que sai da régua sem aviso e asserts de dedup sem dente. Todos corrigidos aqui.
- Follow-ups:
  - diluição M02;
  - §7.3 morto;
  - cobertura com 2 máquinas (A1);
  - demais P2 do sensor;
  - `sync_token` legível pelo `claude_ro`;
  - lock comum entre recalcular e ligar;
  - alerta agregado por empresa (hoje é um e-mail por WP);
  - UI do aceite/ligar. Sem ela, ligar pelo envelope exige fixar `request.jwt.claims` com o `sub` de um master.
  - otimizar o estimador do catálogo (~5,7 s/WP no pessimista): a margem de 60 s não fecha projetada para 14 WP.
- Falso-positivo do hook `migration-collision-guard`: ele olha o checkout principal (HEAD antigo, sem o PR 5) e disse
  "EM VOO". O `wt-preflight-migration` a partir do worktree disse 🟡 "já no histórico".

### PR 5b — recibo e pré-requisitos de ligar

- **Parecer do Fable** (head 5044f2317, migration sha256 `05ff7f17a9f6e473…`): **APLICAR**, sem P0. A PRE bate com a
  prod. Com o piloto desligado, o motor não muda.
- **Aplicada** em 2026-12-07 pelo `db:aplicar`. Recibo **#1804**: `aplicada`, sha256 `05ff7f17…` (o revisado), commit
  `263b97ed9`, ator `claude_rw`. O ensaio com ROLLBACK passou, e o pré-voo foi 🟢 (predecessores
  `1a69dc6a`/`318b3e68`/`ddd5ca75`).
- **2ª testemunha** (psql-ro, depois do commit):
  - md5 = este nas cinco funções (skus `7a972912`, aceitar `435eb5d2`, ligar `ed2510c4`, alertar `6bc8317d`,
    fora `70257195`);
  - `fora_da_decisao` e `alertar` sem EXECUTE para anon, authenticated e service_role;
  - `service_role` só com SELECT nas duas tabelas;
  - cron `tint-politica-wp-alertar` às `20 9 * * *`, ativo;
  - guarda de TRUNCATE presente;
  - **0 WP ativo e global desligado**.
- **Publish:** no ar pelo vigia (`steu.lovable.app` serve `c21dcc53a`, que contém o merge `c893041d`).
- O carimbo de authz foi regravado depois do apply. Ele limpa o `FUNCAO_AUSENTE_EM_PROD` da `fora_da_decisao`, que o
  PR tinha gravado de propósito antes do apply.
- **Pré-requisitos ANTES DE LIGAR** (do parecer; não de aplicar):
  - **P1 — custo:** a `decisao_em` foi medida com o estimador antigo (a prova encadeia a 110000 e a 180000), e a prod
    roda a `20261206200000` (md5 `d16fc9b3`). A projeção deu 81–90 s contra o teto de 120 s. Incluir a 200000 na
    cadeia da prova e medir na prod antes do 1º ligar.
  - **P2 — prova sem dente:**
    - o fusível só foi provado para cima: uma queda de 50% auto-aplicada passaria, e um limiar entre 1,5 e 2 também;
    - em `aceite_pendente`, trocar min por max e remover `pw.id > a.id` passariam; falta cenário com 3 ou mais
      recálculos pendentes em dias seguidos;
    - os ramos da régua do legado estão sem assert.
  - **P2 — operação:**
    - os papéis `sandbox_exec_*` ficam com EXECUTE nas duas funções novas, e a PÓS não mede esses papéis;
    - a `service_role` mantém MAINTAIN;
    - a PÓS-7 aborta a re-aplicação com algum WP ligado;
    - corrida entre aceitar e recalcular.

## Sensor com o dosado do estimador (máximo visto) — #4531

- Migration `20261206220000_tint_contagem_conciliacao_dosado_maximo.sql`. Recria SÓ `tint_contagem_conciliacao_em_interno`,
  com a mesma assinatura. PRE: md5 do corpo vivo do sensor (`6a7e6578…`) e do helper `tint_estoque_wp_doses` (`0e992ad9…`),
  lidos em prod por psql-ro. O PÓS EXECUTA pares e agregado em toda empresa com depósito; prod tem 0 contagens, então o
  laço por par só é exercitado no PG17.
- O dosado é o MESMO do estimador desde a corretiva #4507: o helper e o filtro `v_jan @> data AND v_cob @> data`,
  palavra por palavra.
  - A dose editada para baixo conta pelo máximo.
  - A dose rejeitada ou apagada na origem, que já teve máximo, continua contando.
  - A data testada na cobertura é a do helper. Num par medido a cobertura contém o trecho inteiro, então essa data não
    muda a soma.
- Guarda nova `dose_redatada_na_borda` (→ `desconhecido`, sem dosado nem desvio). Dispara quando o intervalo [menor,
  maior] das datas já vistas, com a do cabeçalho, toca (t1, t2] sem caber nele.
  - O estimador conta essa dose em cada trecho que ela toca. Medir assim fabricaria coerência: a dose contada nos dois
    vizinhos esconde uma perda do mesmo tamanho num deles.
  - O `desconhecido` por borda é PERMANENTE: `data_min` e `data_max` só alargam (P2-3 do Fable).
  - Antes de usar o agregado como portão, meça a taxa de redatação: `tint_consumo_dose_maxima` com
    `data_min <> data_max`. Em 06/12 eram 0 de 9.293.
- Prova:
  - S21: dose editada e dose rejeitada, contadas à mão. Pelo bruto, a rejeitada saía "coerente", a coerência que o motor
    NÃO tem.
  - S22: dose redatada dentro do trecho, cruzando t2 (os DOIS pares ficam desconhecidos), cruzando t1, e rejeitada
    depois de redatada.
  - S23: as bordas exatas (vista em t1 → desconhecido; até t2 → conta uma vez e não volta no par seguinte) e o cabeçalho
    redatado sem item reinserido.
  - Sabotagens F25–F30; as da interna dos pares reapontadas para a migration nova; `fals` aborta sem as 3 migrations.
  - Com o S20/F24 do 5b: 150 asserts e 30 sabotagens com vermelho exato, em `C` e `pt_BR.UTF-8`. Estimador (239) e motor (102) seguem verdes.
- 2ª opinião: Fable (decisão do founder, sem cota do Codex), sobre o head 92002a7e3. Veredito APLICAR, 0 P0 e 0 P1; os
  P2-1 e P2-2 foram fechados na prova, sem tocar a migration (sha256 `880d7b63…`).
- **Aplicada em prod** em 2026-12-07 por `db:aplicar` a partir do commit de merge do #4531 na main (`c21dcc53a`):
  recibo **#1806**, sha256 `880d7b63…`, o mesmo do parecer do Fable, depois de um `--ensaio` verde. O `wt:preflight --full`
  deu 🟡 (a mesma função recriada antes, em migrations já commitadas; evolução serial). 2ª testemunha por psql-ro:
  - o md5 vivo da interna (`e746727d…`) é igual ao do corpo no repo;
  - a interna é INVOKER, sem EXECUTE para `anon`, `authenticated` ou `service_role`; ela lê `tint_estoque_wp_doses` e tem
    a guarda `dose_redatada_na_borda`;
  - o helper continua intocado (`0e992ad9…`), e as 2 views seguem com `security_invoker=on`.

  Prova da versão integrada (com o S20/F24 do 5b): 150 asserts e 30 sabotagens com vermelho exato, em `C` e
  `pt_BR.UTF-8`. Sem edge. O rótulo novo da aba (`dose_redatada_na_borda`) depende do Publish; sem ele, o motivo aparece
  cru.

## P2 do Fable sobre a corretiva (`20261207090000`)

- Os 5 P2 que o parecer do Fable registrou sobre a corretiva `20261205180000` (recibo #1796), mais o O1 (`id_item`
  NULL→ID). Esperaram a A2 (#1802), que recriou o estimador. A migration **não recria o estimador**: as correções estão
  nos helpers que ele lê, e o sensor herda a do dosado. Recria 4 funções:
  - **P2-1, dose redatada depois da desativação** (`tint_estoque_wp_doses`). A janela da origem desativada é aberta em
    `desativada_em`, e o clamp `least(greatest(atual, máx), p_ate)` punha a dose exatamente nessa borda: o dosado a
    perdia (DD: 1.000 para 800 reais). A data passa a ser a mais tardia entre {atual, maior vista, menor vista} que cai
    em `[p_desde, p_ate]`; o clamp fica só como fallback. **Limite:** quando o intervalo visto atravessa a janela de
    ponta a ponta, o fallback ainda cai na borda; resolver exigiria uma data intermediária que a tabela não guarda.
    Prod: 0 doses redatadas.
  - **P2-2, a NF absorvida fechava outro pedido** (`tint_entrada_wp_livro`). A parte absorvida só fecha pedido enviado
    até o fim do dia da emissão: a nota não precede o pedido. A não absorvida casa como antes. Emissão desconhecida
    casa com todos. Com todos os pedidos elegíveis, é o FIFO de antes, e o OV não muda. Resultado: BP WP08 de 810 para
    1.620 reais. O caso ambíguo (B enviado antes da emissão) segue fechando B, do lado seguro.
  - **P2-3, `avulsa_ml` negativa no wrapper** (`tint_entrada_wp_em`): **grampeada em 0 na fronteira**. O interno segue
    líquido, para fechar a identidade. Ninguém lê a coluna do wrapper (nem `src/`, nem as edges), e o `inconsistente`
    já vem pronto. O `COMMENT ON FUNCTION` avisa para não recalcular a identidade por fora.
  - **P2-5, O1 `id_item` NULL→ID: ainda mordia** (`tint_entrada_wp_pedidos`), com a caminho em dobro (lado alto). O
    1º retrato que viu o item é agora o 1º que viu o PO com o mesmo SKU, qualquer que seja a identidade da linha (O4:
    1.620 para 810, nos dois sentidos). Prod: 0 itens com `id_item` NULL.
  - **P2-4, PÓS com contagem.** Num subbloco desfeito pela sentinela `TPOS0` (só ela é engolida), a PÓS semeia uma
    tabela de conversão e uma contagem do 1º WP; prod tem 0 das duas. Depois executa:
    - o estimador em c, com valores exatos;
    - o estimador agora, com o total fechando com as parcelas;
    - a identidade do livro, recalculada por fora;
    - o wrapper como `service_role`, igual ao interno grampeado.

    Confere ainda que nada ficou gravado.
  - **P2-6, molde TRAVA → PRE → CREATE → PÓS.** A PRE aceita md5 ∈ {prod, este}. Os de prod foram lidos via psql-ro em
    06/12: doses `0e992ad9…`, pedidos `386d2554…`, livro `be718b76…`, wrapper `2dfecc28…`. Corpos novos: doses
    `8db3589a…`, pedidos `2c9631f5…`, livro `e85d2e98…`, wrapper `928285fa…`.
- Prova: `db/test-tint-estoque-wp-estimador.sh` passou a aplicar a pilha da prod, corretiva → A2 → P2s, cada uma na sua
  transação. Cada sabotagem antiga mira o arquivo com o corpo VIVO da função (corretiva, A2 ou P2s), com a régua de md5
  da PÓS desarmada quando ela cai na A2 ou nos P2s. Re-ancoradas: C12 (o casamento agora tem duas passadas) e C20. As
  provas do motor e do sensor aplicam a pilha inteira no template.
  - Cenários novos BP, DD e O4, e mais 2 asserts no OV.
  - 10 sabotagens novas: BP1–3, DD1–2, O4, W1, e PA/PC/PE para a PÓS. A PC quebra o livro só no ramo da contagem: com
    0 contagens ele nunca roda, e só a PÓS nova o pega.
  - Resultado no commit `c6ce6156c`, com `--falsificar`, `EXIT=0` em `C` e em `pt_BR.UTF-8`:
    - estimador: 262 asserts e 60 sabotagens com vermelho exato (entram as negativas NEG.pre/NEG.acl e as sabotagens NP/NA);
    - sensor: 150 asserts e 30 sabotagens;
    - motor: 160 asserts e 40 sabotagens.
  - A 1ª rodada do motor em `C` atravessou a meia-noite (23:58→00:43). `_t_dia()` é `now()` em São Paulo, e o F1 ganhou
    um vermelho a mais (`AD3.expirada_libera_gl`). Rerodada longe da borda, deu exato nos dois locales. A fragilidade é
    da prova do motor e já existia.
- Coordenação: o #4531 (sensor, `20261206220000`) mergeou antes e tem PRE EXATA no md5 de `tint_estoque_wp_doses`
  (`0e992ad9…`, o da corretiva). Logo, a **ordem de apply na prod é obrigatória**: `20261206220000` primeiro, depois
  esta (a PRE desta aceita {`0e992ad9…`, `8db3589a…`}). As provas do motor e do sensor aplicam a pilha nessa ordem:
  A2 no template, depois do catálogo; no sensor, os P2 entram na suite DEPOIS das três migrations dele (rótulo
  `APPLY.P2`), para o sensor ser provado com o dosado que vai rodar em prod.
- Ordem real na prod: o sensor foi aplicado no recibo #1806 e a A3 (`20261206233000`, #4534) no #1808. A A3 recria o
  `estimado_em_interno` e o `cobertura_deposito_em`, e esta recria `doses`, `pedidos`, `livro` e `entrada_wp_em`. São
  conjuntos disjuntos e nenhuma PRE cruza.
- A interação com a A3 foi provada no harness DELA (`test-tint-prontidao-m02.sh`), com esta migration aplicada por cima
  (A2 → A3 → P2): `PASS=111 FAIL=0`, `EXIT=0`, em `C` e em `pt_BR.UTF-8`. Nessa prova, a PÓS executou o estimador da A3
  com contagem.
- Parecer do Fable: **APLICAR**, sem P0 nem P1, sobre o sha256 `b1d5b490…`.
  - O P2-2 dele foi fechado só na prova: NEG.pre (corpo estranho no `doses` → `PRE FALHOU`), NEG.acl (EXECUTE do anon no
    wrapper → `POS FALHOU`) e as sabotagens NP e NA.
  - A rodada achou mais um ponto: a F1 do sensor sabotava o livro da corretiva, e a PRE dos P2 passou a recusá-la. Agora
    ela sabota o livro vivo, aplicado por cima dos P2.
  - Ficam registrados, sem bloquear:
    - P2-3: a regra nova não alcança a taxa emprestada quando a dose é redatada depois da desativação. É
      pré-existente, e a prod tem 0 doses redatadas.
    - P2-4: borda de igualdade de timestamp no `doses`.
    - P2-5: o sensor não tem cenário próprio de dose redatada, e o comentário "cortada no fim do trecho" ficou velho.
    - P2-6: a PÓS consome 1 valor da identity de `tint_canister_conversao`.
- **Aplicada na prod em 07/12, recibo #1812** (`bun run db:aplicar` da main `f0a11971c`, sha256 `b1d5b490…`, PR #4538).
  - Antes: `wt:preflight --full` 🟡, só a evolução serial das próprias predecessoras e nenhuma concorrente. Os 4 md5 vivos
    eram os prod da PRE. O `--ensaio` rodou inteiro, com a PÓS executando o estimador da A3 na prod, e fez ROLLBACK.
  - 2ª testemunha (psql-ro, `ON_ERROR_STOP` e marcador de fim):
    - recibo `aplicada`;
    - as 4 funções com o md5 desta migration, STABLE e `search_path` fixo;
    - ACL: as internas sem EXECUTE para ninguém; o wrapper SECURITY DEFINER sem anon, com authenticated e service_role;
    - o estimador da A3 intacto (`b83a04e6…`);
    - o cenário da PÓS não persistiu: 0 contagens futuras e 0 conversões de canister nas últimas 24 h.

## Decisão do P1 da absorção ambígua (07/12) — fica como está

Pergunta do Fable: no dia de uma contagem, uma NF emitida antes dela e conhecida depois conta como "já absorvida pela
contagem" ou como "a caminho"? Hoje vale "absorvida", que deixa a posição mais baixa. As opções avaliadas foram três:
1. manter a regra;
2. exigir um prazo mínimo de trânsito entre a emissão e a contagem;
3. comparar com a hora real da emissão.

**Medição em prod** (psql-ro, 07/12): NFs da Renner Sayerlack no depósito OB, de 2026, contando os dias corridos entre a
`data_emissao` e a conferência do recebimento (`conferido_at`, ou `efetivado_at` na falta dela). Foram 66 NFs, todas sem
lote escaneado:

| dias | 0 | 1 | 2 | 3 a 6 | mais |
|---|---|---|---|---|---|
| NFs | 2 | 9 | 10 | 26 | 19 |

A conferência é um limite SUPERIOR da chegada física. Portanto há entrega no mesmo dia da emissão, e o prazo mínimo de
trânsito é 0.

**Por que não a opção 2:** com N ≥ 1 dia, a NF de entrega rápida já contada é somada de novo como "a caminho". A posição
fica alta e o motor deixa de sugerir a compra, ou seja, falha ABERTA. Esse erro não aparece para o aprovador, porque a
sugestão nunca chega à tela dele.

**Por que não a opção 3:** o banco guarda só a `data_emissao` (`date`). As 69 NFs Sayerlack do ano estão sem
`xml_completo`, então não há `dhEmi`.

**Por que a opção 1 basta:** o erro dela é sugerir comprar uma NF que ainda está a caminho. Toda sugestão do motor
passa por aprovação humana (confirmado pelo founder), e quem aprova pode recusar. **Gatilho para revisitar:** se o
recebimento passar a gravar o XML com `dhEmi`, a opção 3 vira uma melhoria exata, sem o risco da opção 2.

## Decisão do P2 da taxa `projetada` (07/12) — fica como está

Achado do Fable no A2: com a taxa emprestada de outra origem (menos de 30 dias cobertos), o WP sai `projetada` e o
motor compra pelo mesmo total útil que um `ok`, sem cautela adicional. **Decisão do founder: manter.** O argumento é o
mesmo da NF ambígua: toda sugestão passa por aprovação humana, que pode recusar. Hoje isso não acontece, porque só há
uma origem (M01) e a M02 não está cadastrada. **Gatilho para revisitar:** o cadastro da M02, ou o fim da aprovação
humana obrigatória.

## Custo do motor medido na prod (07/12) — piso, não o número final

O P1 "medir o custo da `decisao_em` na prod antes do 1º ligar" (PR 5b) foi medido pelo envelope em **ensaio**
(`bun run db:aplicar db/consultas/medir-custo-estimador-wp.sql --ensaio`: roda e faz ROLLBACK, não grava nada). O
`claude_ro` não executa o estimador, e a `decisao_em` sai em ~10 ms com a chave global desligada. Por isso a consulta
chama direto o custo dominante, `tint_estoque_wp_estimado_em_interno('OBEN', now())`, sem ligar nada, nem dentro da
transação.

| rodada | linhas | ms |
|---|---|---|
| 1 (fria) | 14 | 565 / 371 |
| 2 (quente) | 14 | 279 / 302 |

(duas invocações do ensaio)

**Não é o número final.** Os 14 WP saem `sem_contagem` (0 contagens na prod), e sem contagem o estimador não
percorre as doses. O número representativo só existe depois da 1ª contagem real, que já é pré-requisito de ligar.
**Quando medir de novo:** depois da 1ª contagem e antes do 1º `tint_politica_wp_ligar`, rode o mesmo ensaio. O
representativo é a linha `MEDICAO_ESTADO` com `com_contagem > 0`. A referência local com volume parecido com o da
prod é ~21 s projetados para 14 WP; o pessimista, 81–90 s. O teto é 120 s.

## Contagem com o ml lido na máquina (`20261207210000`, 07/12)

A spec (§5.2) previa medir a ALTURA do canister com régua e converter por tabela (`tint_canister_conversao` +
`_ponto`), que ficou com 0 linhas e travava a contagem (e, com ela, o ligar dos WP). O founder informou que o software
da tintométrica já mostra quantos ml há em cada canister, e decidiu ajustar tela e banco em vez de cadastrar uma tabela
1:1 de gambiarra.

**Fatos do founder** (perguntados antes de fixar número):
- canister de 2,3 L (já era a `capacidade_canister_ml` dos 14 WP: 2300, confirmada);
- o ml da tela é o TOTAL no canister;
- a máquina avisa para abastecer em 500 ml; abaixo de 350 ml a bomba puxa AR (com 400 ml, uma dose de 100 ml sai com
  ar ao longo da dosagem) → **volume morto = 350 ml**, igual em toda máquina do mesmo modelo. A 1ª resposta ("para em
  100 ml") foi corrigida por ele para esta regra exata;
- a tela mostra casa decimal → **resolução = 1 ml** (entra na tolerância do §9).

**Desenho:**
- a calibração ganha `modo` (`altura` | `ml_maquina`, default `altura`); uma `ml_maquina` não tem marcações e carrega
  o volume morto e a resolução;
- a leitura ganha `fonte`; `altura_mm` fica NULL só na leitura em ml (CHECK de coerência); `conversao_id` segue NOT
  NULL. Por isso o estimador e o sensor contado × estimado, que já leem morto e resolução pela `conversao_id`, **não
  foram recriados**;
- `tint_contagem_registrar`: a calibração VIGENTE da máquina decide o que se lê:
  - `ml_maquina` exige `ml` como número JSON, com 0 ≤ ml ≤ a capacidade do canister do corante (quando cadastrada), e
    recusa `altura_mm`;
  - `altura` segue o caminho antigo, que fica preservado para quem cadastrar tabela, e recusa `ml`;
  - sem calibração: TC002; máquina ativa sem leitura: TC003, como antes;
- seed: cada origem ativa sem NENHUMA calibração ganha a `ml_maquina` do modelo (morto 350, resolução 1), vigente
  desde a ativação. Em prod, só a M01. **A M02, quando entrar em `tint_estoque_origem`, precisa da linha dela**; até
  lá a contagem recusa com TC002 (falha fechada).

**Prova:** `db/test-tint-contagem-canister-ml.sh`, em PG17:
- controle de 49 asserts e 19 sabotagens com o vermelho exato, em `LC_ALL=C` e em `pt_BR.UTF-8`;
- a A3 (`20261206233000`) fica fora da pilha local, como nas provas vizinhas, porque exige a cadeia da prontidão M02
  e só muda a taxa da projeção;
- a versão viva foi exercitada pela PÓS no `db:aplicar --ensaio` contra a prod: a RPC gravou a leitura em ml, o
  estimador a leu (`POS EXERCITADA … contado 543.5 ml`) e tudo foi desfeito no ROLLBACK;
- as três provas vizinhas seguiram verdes (estimador 262, conciliação 150, motor 160).

**Revisão independente PENDENTE:** Codex sem cota até 10/12 07:40, por isso foi pelo Caminho B (PG17 falsificável e
auto-desafio).

**Aplicada (07/12, #4552 → main `5204c16fc`): recibo #1832.** `db:aplicar` pela main, sha256 `6d9dd8bb…` (os mesmos
bytes do ensaio); a PÓS registrou `POS EXERCITADA` e o COMMIT veio. **2ª testemunha (psql-ro):**
- RPC com md5 `fe6a2899…`, DEFINER, e ACL igual ao de antes (authenticated executa, anon não);
- `modo`/`fonte` NOT NULL com default `altura`, `altura_mm` anulável, as 2 CHECKs presentes;
- uma calibração: M01, do modelo, `ml_maquina`, morto 350, resolução 1, vigente desde 26/01, 0 marcações;
- 0 contagens (a da PÓS foi desfeita).

**Pendências do founder:**
- Publish no Lovable, porque a tela mudou;
- a contagem física na tela: latas QT/GL, sobra e o ml de cada canister.

Ligar os WP fica para outra sessão; reavalie WP02/WP08, que têm pedido a caminho.

## Lições

- **Casar por produto sem vínculo de documento exige o TEMPO no casamento.** Um `max(pedido, nf)` ou um FIFO sem relógio
  deixa uma NF antiga consumir um pedido futuro, e a chegada real fica sem como ser confirmada (posição alta). O replay
  em ordem de evento, com a identidade `pedido + avulsa + órfão = incorporado + a caminho + vencido + ambíguo` conferida
  em cada saída, transforma a falha num `desconhecido` visível.
- **Leitura `INVOKER` sobre tabela com RLS de outro domínio mente para o papel menor.** O funcionário via "zero a
  caminho" porque `pedido_compra_item` é master-only. O caminho é uma leitura `DEFINER` com gate na fronteira e as
  funções internas só do dono. A prova de paridade de papéis precisa ter pedido, NF e dose, senão as duas leituras dão
  zero e "batem".
- **Contagem offline é um evento do passado gravado no presente.** O limite do que ela pode confirmar precisa considerar
  todas as contagens já gravadas, inclusive as posteriores a ela, e precisa da trava. Sem isso, duas contagens
  confirmam a mesma lata.
- **Série diária por join de intervalo explode sem materializar o lado pequeno.** O join das doses do WP × trechos de
  cobertura × dias levou 35 s por WP na prova (578 mil linhas intermediárias). Filtrar as doses do corante primeiro numa
  CTE `MATERIALIZED`, e só depois casar com o trecho, levou a 0,45 s por WP em prod. O cron roda 14 WP numa transação.
- **Timestamp de migration é recurso compartilhado entre sessões.** Duas sessões paralelas escolheram 20261205140000. O
  `wt:preflight` olha OBJETO, não nome de arquivo; quem confere o nome é o `git fetch` + `ls supabase/migrations` logo
  antes do PR. A prova que referencia o arquivo pelo nome precisa ser renomeada junto (harness, fixture, cabeçalhos).
- **O estimador projeta mesmo com o feed em dia.** Entre o fim da última extração e o instante da decisão passam
  minutos, e a projeção desconta essa fração de dia. Uma contagem exatamente no limiar arredonda o litro para BAIXO e
  muda a quantidade. Seed de prova perto de limiar precisa de folga explícita (100,3 mm, não 100 mm), e o comentário do
  seed precisa dizer o porquê.
- **Não edite uma prova bash enquanto ela roda.** O bash lê o script aos pedaços: preencher os vermelhos esperados no
  meio da rodada `--falsificar` deslocou os bytes e matou a execução com `exit 127` (`command not found` num pedaço de
  linha). Rode as sabotagens numa CÓPIA, com `REPO_ROOT` fixo; o filtro `FALS_SO` serve só para depurar e sai com
  `exit 3` (parcial não vale como evidência).
