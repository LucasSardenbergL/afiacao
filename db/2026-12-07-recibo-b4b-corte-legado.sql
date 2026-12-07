-- ============================================================================================
-- B4b · CORTE DO LEGADO — atestação READ-ONLY, sem escrita (roda antes da migration da flag, portão a).
--
--   ~/.config/afiacao/psql-ro -v ON_ERROR_STOP=1 -F'|' -tA -f db/2026-12-07-recibo-b4b-corte-legado.sql
--
-- O desenho v2 §4 previa converter as `sales_orders` com checkout_id em rascunho+recibo "legado". O B4a tornou isso
-- desnecessário e PERIGOSO: `abrir_ou_retomar_rascunho` (B4A_LEGADO) já devolve 'legado' para todo checkout com
-- documento legado (sales_orders.checkout_id inclusive apagada, orders.id, afiacao_os_envio.order_id) — o envelope
-- começado no legado termina no legado. Criar o rascunho agora faria o `recibo_exigido` recusar esses documentos sem
-- recibo_id e o `abrir` cair em indeterminado/checkout_legado_e_rascunho. O corte vira PROVA de que a fronteira é limpa:
--   C1  nenhum checkout legado é também rascunho (id ou chave do comando) — senão é o caso "rascunho + legado";
--   C2  nenhuma reserva de OS legada em voo (afiacao_os_envio) e nenhum recibo/rascunho antes da virada;
--   C3  o inventário (esperado em 2026-12-07: 3 PVs Oben, 1 faturado e 2 apagados, todos com PV no Omie).
-- Nunca deleção ad-hoc: nada aqui escreve.
-- ============================================================================================

SELECT 'C3_inventario' AS secao, so.id, so.checkout_id, so.account, so.status,
       so.omie_numero_pedido IS NOT NULL AS tem_pv, so.deleted_at IS NOT NULL AS apagada, so.created_at::date AS criado
FROM public.sales_orders so WHERE so.checkout_id IS NOT NULL ORDER BY so.created_at;

SELECT 'C1_legado_e_rascunho' AS secao, count(*) AS colisoes
FROM public.sales_orders so
JOIN public.pedido_rascunho r ON r.id = so.checkout_id OR lower(r.chave_comando) = so.checkout_id::text
WHERE so.checkout_id IS NOT NULL;

SELECT 'C2_fronteira' AS secao,
       (SELECT count(*) FROM public.afiacao_os_envio) AS reservas_os_legadas,
       (SELECT count(*) FROM public.pedido_rascunho) AS rascunhos,
       (SELECT count(*) FROM public.pedido_recibo_conta) AS recibos;

SELECT CASE
  WHEN EXISTS (SELECT 1 FROM public.sales_orders so JOIN public.pedido_rascunho r
                 ON r.id = so.checkout_id OR lower(r.chave_comando) = so.checkout_id::text)
    THEN 'CORTE_BLOQUEADO: checkout legado que também é rascunho — pare e investigue'
  WHEN EXISTS (SELECT 1 FROM public.afiacao_os_envio)
    THEN 'CORTE_ATENCAO: reserva de OS legada em voo — confira cada uma antes da virada'
  ELSE 'CORTE_OK' END AS veredito;
