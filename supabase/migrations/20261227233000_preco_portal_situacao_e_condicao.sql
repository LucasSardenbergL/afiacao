-- Preço do portal para item sem preço: três correções da revisão do Codex de 27/12/2026.
--
-- 1. SITUAÇÃO DA RODADA (`sku_preco_captura_run.situacao`), escrita pela edge ao fechar. Substitui a leitura do texto do erro:
--      queda_limpa: nada ficou no portal → item NÃO lido volta em 90 min;
--      recusa:      senha, cliente, rascunho de alguém ou limpeza sem prova → o automático INTEIRO para por 20 h, e não só os
--                   itens daquela rodada (o 13º item, ou um pedido novo, tentava a mesma senha uma hora depois);
--      incerta:     o transporte caiu e o navegador remoto pode seguir aberto → portal reservado por 8 min, como na rodada viva.
--    Rodada antiga ou edge antiga: NULL → 20 h por item, como sempre foi.
-- 2. CONDIÇÃO DE PAGAMENTO: preço já posto em pedido PENDENTE sai quando uma leitura mais nova traz outra condição, e o item
--    volta à fila. Preço digitado, ou mudado por pessoa, não é tocado. Só a condição aposenta: idade, não (o preço some e o
--    portal pode estar fora).
-- 3. Índice das tentativas por item: a fila olha o histórico a cada geração.
--
-- Ordem: esta migration ANTES da edge v2.2. Sem BEGIN/COMMIT: a transação é do executor.

DO $pre$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('ddl:reposicao_sem_preco_portal_skus'));
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure('public.reposicao_sem_preco_portal_skus(boolean,bigint[])')
                   AND (prosrc LIKE '%interval ''90 minutes''%'))
     OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = to_regprocedure('public.reposicao_captura_portal_reservar(text,text,integer,text,text)')
                   AND prosrc LIKE '%interval ''20 minutes''%')
     OR to_regprocedure('public.reposicao__envio_espera_leitura_portal()') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: funções do preço no portal ausentes ou diferentes das esperadas';
  END IF;
END
$pre$;

ALTER TABLE public.sku_preco_captura_run ADD COLUMN IF NOT EXISTS situacao text;
ALTER TABLE public.sku_preco_captura_run DROP CONSTRAINT IF EXISTS sku_preco_captura_run_situacao_check;
ALTER TABLE public.sku_preco_captura_run ADD CONSTRAINT sku_preco_captura_run_situacao_check
  CHECK (situacao IN ('queda_limpa', 'recusa', 'incerta'));
COMMENT ON COLUMN public.sku_preco_captura_run.situacao IS
  'O que a rodada deixou no portal: queda_limpa, recusa ou incerta. NULL = nada a declarar. Escrita só pela edge de captura.';

CREATE INDEX IF NOT EXISTS idx_sku_preco_captura_run_item_tentativa
  ON public.sku_preco_captura_run_item (empresa, sku_codigo_omie, sku_portal, criado_em DESC);

-- `>=`: duas condições gravadas no mesmo instante não dizem qual vale; nenhuma vale.
CREATE OR REPLACE FUNCTION public.reposicao_preco_portal_valido(p_sku text, p_sku_portal text)
RETURNS TABLE(id bigint, preco numeric, capturado_em timestamptz, condicao_portal text)
LANGUAGE sql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT c.id, c.preco, c.capturado_em, c.condicao_portal
    FROM public.sku_preco_fornecedor_capturado c
   WHERE c.empresa = 'oben' AND c.sku_codigo_omie = p_sku AND c.sku_portal = p_sku_portal
     AND c.status = 'item_avulso' AND c.fonte = 'portal_capturado_ok' AND c.preco_tipo = 'liquido' AND c.moeda = 'BRL'
     AND btrim(COALESCE(c.condicao_portal, '')) <> ''
     AND c.preco > 0 AND c.preco < 1e9
     AND c.capturado_em >= now() - interval '7 days' AND c.capturado_em <= now() + interval '5 minutes'
     AND NOT EXISTS (SELECT 1 FROM public.sku_preco_fornecedor_capturado d
                      WHERE d.empresa = 'oben' AND d.capturado_em >= c.capturado_em AND d.condicao_portal <> c.condicao_portal)
   ORDER BY c.capturado_em DESC, c.id DESC
   LIMIT 1;
$function$;

-- Não gasta a tentativa do item: (a) queda limpa antes de lê-lo; (b) leitura boa que outra condição aposentou.
CREATE OR REPLACE FUNCTION public.reposicao_sem_preco_portal_skus(p_automatico boolean DEFAULT true, p_pedido_ids bigint[] DEFAULT NULL)
RETURNS TABLE(sku_codigo_omie text, sku_portal text)
LANGUAGE sql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT t.sku_codigo_omie, t.sku_portal
    FROM public.reposicao_sem_preco_portal_alvo(p_pedido_ids) t
    LEFT JOIN LATERAL (
      SELECT max(r.criado_em) AS em,
             max(r.criado_em) FILTER (WHERE NOT (
                   (r.resultado = 'falha'
                    AND (COALESCE(r.detalhe, '') LIKE 'sem retorno do browser%' OR COALESCE(r.detalhe, '') LIKE 'não processado%')
                    AND EXISTS (SELECT 1 FROM public.sku_preco_captura_run c WHERE c.id = r.run_id AND c.situacao = 'queda_limpa'))
                OR (r.resultado = 'ok'
                    AND EXISTS (SELECT 1 FROM public.sku_preco_fornecedor_capturado d
                                 WHERE d.empresa = 'oben' AND d.capturado_em > r.criado_em AND d.condicao_portal <> r.condicao_portal))
             )) AS em_item
        FROM public.sku_preco_captura_run_item r
       WHERE r.empresa = 'oben' AND r.sku_codigo_omie = t.sku_codigo_omie AND r.sku_portal = t.sku_portal) u ON true
   WHERE t.impedimento IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.reposicao_preco_portal_valido(t.sku_codigo_omie, t.sku_portal))
     AND (NOT p_automatico OR (
           (u.em IS NULL OR u.em <= now() - interval '90 minutes')
       AND (u.em_item IS NULL OR u.em_item <= now() - interval '20 hours')))
   GROUP BY t.sku_codigo_omie, t.sku_portal, u.em
   ORDER BY u.em NULLS FIRST, t.sku_portal;
$function$;

-- Tira de pedido pendente o preço lido em condição que já não é a do portal. Mesma ordem de trava da aplicação do preço.
CREATE OR REPLACE FUNCTION public.reposicao_aposentar_preco_portal(p_pedido bigint DEFAULT NULL)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_pedidos bigint[];
  v_n int := 0;
BEGIN
  -- Um pedido só (a aprovação): trava ANTES de procurar o preço. Quem o está gravando agora segura o cabeçalho, e a busca abaixo,
  -- por ser outro comando, já enxerga o que ele gravou.
  IF p_pedido IS NOT NULL THEN
    PERFORM 1 FROM public.pedido_compra_sugerido WHERE id = p_pedido FOR UPDATE;
  END IF;
  SELECT array_agg(x.id) INTO v_pedidos FROM (
    SELECT p.id FROM public.pedido_compra_sugerido p
     WHERE p.status IN ('pendente_aprovacao', 'bloqueado_guardrail')
       AND (p_pedido IS NULL OR p.id = p_pedido)
       AND EXISTS (SELECT 1 FROM public.pedido_compra_item i WHERE i.pedido_id = p.id AND i.preco_portal_captura_id IS NOT NULL)
     ORDER BY p.id FOR UPDATE) x;
  IF v_pedidos IS NULL THEN RETURN 0; END IF;

  WITH velho AS (
    SELECT i.id, i.pedido_id, COALESCE(i.valor_linha, 0) AS valor
      FROM public.pedido_compra_item i
     WHERE i.pedido_id = ANY (v_pedidos)
       AND i.preco_portal_captura_id IS NOT NULL
       AND i.preco_unitario = i.preco_portal_unitario   -- mudado por pessoa ou por outra regra: fica
       AND EXISTS (SELECT 1 FROM public.sku_preco_fornecedor_capturado d
                    WHERE d.empresa = 'oben' AND d.capturado_em > i.preco_portal_lido_em
                      AND btrim(d.condicao_portal) <> '' AND d.condicao_portal <> i.preco_portal_condicao)
  ), tirado AS (
    UPDATE public.pedido_compra_item i
       SET preco_unitario = NULL, valor_linha = NULL, preco_portal_captura_id = NULL, preco_portal_unitario = NULL,
           preco_portal_lido_em = NULL, preco_portal_condicao = NULL,
           preco_portal_motivo = 'a condição de pagamento do portal mudou: aguardando nova leitura'
      FROM velho v WHERE i.id = v.id
    RETURNING v.pedido_id, v.valor
  ), soma AS (
    SELECT pedido_id, count(*) AS n, sum(valor) AS valor FROM tirado GROUP BY pedido_id
  ), cabecalho AS (
    UPDATE public.pedido_compra_sugerido p
       SET valor_total = COALESCE(p.valor_total, 0) - s.valor, atualizado_em = now()
      FROM soma s WHERE p.id = s.pedido_id
    RETURNING s.n
  )
  SELECT COALESCE(sum(n), 0) INTO v_n FROM cabecalho;
  RETURN v_n;
END;
$function$;
REVOKE ALL ON FUNCTION public.reposicao_aposentar_preco_portal(bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reposicao_aposentar_preco_portal(bigint) TO service_role;

-- Na MESMA transação que grava a leitura, em qualquer modo de captura: entre gravar e aposentar não sobra janela para alguém
-- aprovar o preço que acabou de vencer (a aprovação compara os itens, e eles já terão mudado).
CREATE OR REPLACE FUNCTION public.reposicao__leitura_aposenta_preco_portal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  PERFORM public.reposicao_aposentar_preco_portal();
  RETURN NULL;
END;
$function$;
REVOKE ALL ON FUNCTION public.reposicao__leitura_aposenta_preco_portal() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_leitura_aposenta_preco_portal ON public.sku_preco_fornecedor_capturado;
CREATE TRIGGER trg_leitura_aposenta_preco_portal AFTER INSERT ON public.sku_preco_fornecedor_capturado
  FOR EACH STATEMENT EXECUTE FUNCTION public.reposicao__leitura_aposenta_preco_portal();

CREATE OR REPLACE FUNCTION public.reposicao_captura_portal_reservar(p_modo text, p_disparo text, p_total int, p_criado_por text, p_empresa text DEFAULT 'oben')
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_id uuid;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('sayerlack:rascunho_portal'));
  IF EXISTS (SELECT 1 FROM public.pedido_compra_sugerido WHERE status_envio_portal = 'enviando_portal') THEN
    RETURN jsonb_build_object('motivo', 'envio_em_curso');
  END IF;
  IF EXISTS (SELECT 1 FROM public.sku_preco_captura_run
              WHERE (status = 'running' AND iniciado_em > now() - interval '20 minutes')
                 -- falha sem situação = edge de antes desta migration: ela não diz se o navegador parou
                 OR ((situacao = 'incerta' OR (situacao IS NULL AND status = 'falha')) AND iniciado_em > now() - interval '8 minutes')) THEN
    RETURN jsonb_build_object('motivo', 'run_ativo');
  END IF;
  -- Recusa é da CONTA, não do item. Uma rodada que terminou bem depois dela (o botão no pedido serve) libera antes.
  -- Vale para todo disparo automático (item sem preço, captura mensal, reajuste); o botão não espera.
  IF p_disparo <> 'manual'
     AND EXISTS (SELECT 1 FROM public.sku_preco_captura_run r
                  WHERE r.situacao = 'recusa' AND r.iniciado_em > now() - interval '20 hours'
                    AND NOT EXISTS (SELECT 1 FROM public.sku_preco_captura_run b
                                     WHERE b.iniciado_em > r.iniciado_em AND b.status IN ('ok', 'parcial')
                                       AND b.situacao IS DISTINCT FROM 'recusa')) THEN
    RETURN jsonb_build_object('motivo', 'pausa_apos_recusa');
  END IF;
  INSERT INTO public.sku_preco_captura_run (empresa, disparo, modo, status, total_alvo, criado_por)
  VALUES (p_empresa, p_disparo, p_modo, 'running', p_total, p_criado_por) RETURNING id INTO v_id;
  RETURN jsonb_build_object('run_id', v_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.reposicao__envio_espera_leitura_portal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('sayerlack:rascunho_portal'));
  IF EXISTS (SELECT 1 FROM public.sku_preco_captura_run
              WHERE (status = 'running' OR situacao = 'incerta' OR (situacao IS NULL AND status = 'falha')) AND iniciado_em > now() - interval '8 minutes') THEN
    RETURN NULL;
  END IF;
  RETURN NEW;
END;
$function$;

DO $post$
DECLARE
  v_f text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.sku_preco_fornecedor_capturado'::regclass
                    AND tgname = 'trg_leitura_aposenta_preco_portal' AND tgenabled = 'O') THEN
    RAISE EXCEPTION 'POST FALHOU: gatilho da leitura ausente';
  END IF;
  FOREACH v_f IN ARRAY ARRAY['reposicao_sem_preco_portal_skus(boolean,bigint[])', 'reposicao_aposentar_preco_portal(bigint)',
                             'reposicao_captura_portal_reservar(text,text,integer,text,text)', 'reposicao_preco_portal_valido(text,text)'] LOOP
    IF has_function_privilege('anon', 'public.' || v_f, 'EXECUTE') IS DISTINCT FROM false
       OR has_function_privilege('authenticated', 'public.' || v_f, 'EXECUTE') IS DISTINCT FROM false
       OR has_function_privilege('service_role', 'public.' || v_f, 'EXECUTE') IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'POST FALHOU: % executavel por usuario, ou fechada para o servico', v_f;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'sku_preco_captura_run_situacao_check' AND convalidated) THEN
    RAISE EXCEPTION 'POST FALHOU: situacao sem CHECK';
  END IF;
  PERFORM count(*) FROM public.reposicao_sem_preco_portal_skus(true);  -- corpo executa
END
$post$;
