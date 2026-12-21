# "Salvar ajustes" do pedido de compra em UMA transação (2026-12-20)

**Bug (revisão Codex, Alto):** o modal de detalhes de `/admin/reposicao/pedidos` gravava item a item
(N UPDATEs com compare-and-set em `qtde_final`) e depois o `valor_total` do cabeçalho. Uma falha no
meio deixava o pedido meio alterado, e o "Aprovar e disparar", que salva antes de disparar, seguia
com o retrato torto.

**Conserto:** RPC `salvar_ajustes_pedido_sugerido(p_pedido_id, p_ajustes)` (migration
`20261220230000`, **aplicada em prod pelo envelope MCP em 2026-12-20, validada por psql-ro**: md5 do
corpo = arquivo, INVOKER, `authenticated` executa, `anon`/`PUBLIC` não).
- trava o pedido (`FOR NO KEY UPDATE`, mesma ordem pai→itens da remoção/aprovação), allowlist de
  status, trava os itens, valida TUDO antes da 1ª escrita; divergência depois de escrever = RAISE;
- CAS por item (`qtde_esperada` = o que o modal leu); custo só onde o banco ainda não tem custo;
  em `falha_envio` só o custo, sem mudar a quantidade aprovada;
- `valor_linha` e `valor_total` saem do servidor (fórmula da `remover_itens_pedido_sugerido`).
- Front (`salvar-ajustes-pedido.ts`): item editado que sumiu ABORTA; conflito descarta a edição dos
  itens afetados (o 2º clique não sobrescreve quem gravou antes sem ver); o sucesso só limpa as
  edições gravadas com o mesmo valor; `itens_gravados` tem de bater com o enviado.
- Prova: `db/test-salvar-ajustes-pedido.sh` (PG17, 143 asserts, 11 sabotagens com controle).

**Mudança deliberada:** o total do cabeçalho passa a refletir as linhas do BANCO, não as exibidas.
Em linha legada fora do múltiplo da embalagem não editada, a tela mostra o canônico (40 L) e o banco
soma o cru (37 L); a aprovação já recusa quantidade fora do múltiplo (`20260906170000`), então o
efeito é recusa visível, não compra silenciosa.

**Pré-existente, fora desta entrega (achados do Codex):** janela entre salvar e aprovar (a aprovação
de 3 argumentos com `p_itens_vistos` existe e o modal passa `NULL`); inversão de lock itens→pai em
`reposicao_persistir_qtde_inteira` no disparador; a aprovação aceita resposta sem `status:'ok'`.
