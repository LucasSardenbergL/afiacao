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
- **Não edite uma prova bash enquanto ela roda.** O bash lê o script aos pedaços: preencher os vermelhos esperados no
  meio da rodada `--falsificar` deslocou os bytes e matou a execução com `exit 127` (`command not found` num pedaço de
  linha). Rode as sabotagens numa CÓPIA, com `REPO_ROOT` fixo; o filtro `FALS_SO` serve só para depurar e sai com
  `exit 3` (parcial não vale como evidência).
