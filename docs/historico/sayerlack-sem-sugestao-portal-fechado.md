# Sayerlack sem sugestão com o portal fechado (2026-12-27)

**Pedido do Lucas:** não faz sentido sugerir pedido da Sayerlack quando o portal não funciona, porque não dá para subir.

**Medido em prod (60 dias):** nenhuma sugestão da Sayerlack nascida entre sábado 12h e segunda 6h foi enviada.

**O que mudou** (`20261227200000_reposicao_sayerlack_portal_fechado.sql`)
- Motor e oportunidade pulam a Sayerlack na janela. Os outros fornecedores seguem.
- O log de compra evitada por suspensão não conta a Sayerlack na janela: ela não sairia de qualquer modo.
- `sayerlack_retry_orfaos` espera o primeiro cálculo depois da reabertura para reenviar pedido em `falha_envio`.
- A tela diz quando a Sayerlack volta ao cálculo, pela hora do último cálculo.

**Revisão do Codex**
- Aceito: o reenvio às 06:00 de segunda sairia com a quantidade velha antes do motor das 06:15 (o pendente de domingo, que o
  bloqueava, deixou de existir). Zero casos em prod no dia; fechado porque o buraco nasceria desta mudança.
- Aceito: o log da suspensão e o texto que prometia "sugestões voltam" (pode não haver necessidade).
- Recusado: aprovar no sábado entre 12:00 e 13:15 (o pedido espera segunda, como antes) e o cálculo que atravessa o meio-dia
  (a rodada seguinte limpa).

**Lição:** regra que depende do relógio muda as provas vizinhas que rodam na hora do CI. Sete provas do motor usavam a
Sayerlack como fornecedor de teste e só ficariam vermelhas no fim de semana. Apareceu porque rodaram num domingo.
