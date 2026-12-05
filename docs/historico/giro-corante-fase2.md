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
