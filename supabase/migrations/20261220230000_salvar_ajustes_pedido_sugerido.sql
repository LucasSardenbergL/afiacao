-- salvar_ajustes_pedido_sugerido — o "Salvar ajustes" do modal de detalhes em UMA transação.
--
-- Bug (revisão Codex, Alto): o front gravava item a item (N UPDATEs) e depois o valor_total do
-- cabeçalho. Uma falha no meio (CAS perdido no 3º item, rede, RLS) deixava o pedido MEIO alterado:
-- itens 1-2 gravados, total velho — e o "Aprovar e disparar" seguia em frente com o retrato torto.
--
-- Contrato:
--   p_ajustes = [{ item_id, qtde_esperada, qtde_final, preco_unitario? }, ...]
--   * qtde_esperada = o qtde_final que o modal CARREGOU (null = estava null). Compare-and-set por
--     item: se qualquer um mudou desde a leitura, NADA é gravado ({codigo:'conflito', itens:[ids]}).
--   * preco_unitario só vem quando o humano definiu o custo (custo de 1ª compra): > 0 e só onde o
--     custo do banco ainda é desconhecido (sob lock) — senão {codigo:'conflito'}.
--   * item_id inteiro positivo; quantidade em [0, 1e9); custo em (0, 1e9).
--   * valor_linha é calculado AQUI: qtd × preço; custo desconhecido (sem preço > 0) → NULL
--     (ausente ≠ zero — mesma regra do montarUpdateItem do front).
--   * valor_total do cabeçalho é recomputado AQUI a partir das linhas gravadas, com a MESMA fórmula
--     da remover_itens_pedido_sugerido (20260906105549) — um só jeito de somar o pedido.
-- Ordem: trava o PEDIDO (FOR NO KEY UPDATE, igual à remoção — serializa com remover/aprovar/disparo),
-- confere o status por ALLOWLIST, trava os ITENS e valida TUDO antes da 1ª escrita. Erro de
-- validação devolve jsonb {error, codigo} sem ter escrito nada; divergência depois de começar a
-- escrever é RAISE (a transação inteira volta).
-- Status: quantidade+preço em pendente_aprovacao/bloqueado_guardrail; em falha_envio só ajuste que
-- traz preço SEM mudar a quantidade aprovada (a tela só libera o custo ali — podeEditarPrecoPedido).
-- SECURITY INVOKER: a RLS de pedido_compra_sugerido/pedido_compra_item continua decidindo quem grava.
-- Prova: db/test-salvar-ajustes-pedido.sh (PG17 + falsificação).

BEGIN;

CREATE OR REPLACE FUNCTION public.salvar_ajustes_pedido_sugerido(
  p_pedido_id bigint, p_ajustes jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $$
DECLARE
  v_status    text;
  v_n         integer;
  v_distintos integer;
  v_achados   integer;
  v_conflitos bigint[];
  v_gravados  integer;
  v_total     numeric;
BEGIN
  IF p_ajustes IS NULL OR jsonb_typeof(p_ajustes) <> 'array' OR jsonb_array_length(p_ajustes) = 0 THEN
    RETURN jsonb_build_object('error', 'nenhum ajuste informado', 'codigo', 'sem_ajustes');
  END IF;

  SELECT s.status INTO v_status
    FROM pedido_compra_sugerido s
   WHERE s.id = p_pedido_id
     FOR NO KEY UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('error', 'pedido não encontrado', 'codigo', 'pedido_nao_encontrado');
  END IF;

  IF v_status NOT IN ('pendente_aprovacao', 'bloqueado_guardrail', 'falha_envio') THEN
    RETURN jsonb_build_object(
      'error', 'pedido não permite ajustes (status atual: ' || COALESCE(v_status, '(desconhecido)') || ')',
      'codigo', 'status_nao_editavel'
    );
  END IF;

  -- Forma: cada ajuste é objeto com item_id e qtde_final numéricos e a CHAVE qtde_esperada presente
  -- (null explícito é legítimo; chave ausente não — seria um CAS que não compara nada).
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_ajustes) e
     WHERE jsonb_typeof(e) <> 'object'
        OR NOT (e ? 'qtde_esperada')
        OR jsonb_typeof(e->'item_id') IS DISTINCT FROM 'number'
        OR (e->>'item_id') !~ '^[1-9][0-9]{0,17}$'
        OR jsonb_typeof(e->'qtde_final') IS DISTINCT FROM 'number'
        OR (e->'qtde_esperada' <> 'null'::jsonb AND jsonb_typeof(e->'qtde_esperada') <> 'number')
        OR (e ? 'preco_unitario' AND e->'preco_unitario' <> 'null'::jsonb
            AND jsonb_typeof(e->'preco_unitario') <> 'number')
  ) THEN
    RETURN jsonb_build_object('error', 'ajuste malformado', 'codigo', 'ajuste_invalido');
  END IF;

  SELECT count(*)::integer, count(DISTINCT a.item_id)::integer INTO v_n, v_distintos
    FROM jsonb_to_recordset(p_ajustes) AS a(item_id bigint);
  IF v_distintos <> v_n THEN
    RETURN jsonb_build_object('error', 'item repetido nos ajustes', 'codigo', 'ajuste_invalido');
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_ajustes) AS a(qtde_final numeric, preco_unitario numeric)
     WHERE a.qtde_final < 0 OR a.qtde_final >= 1e9
        OR (a.preco_unitario IS NOT NULL AND NOT (a.preco_unitario > 0 AND a.preco_unitario < 1e9))
  ) THEN
    RETURN jsonb_build_object('error', 'quantidade fora de [0, 1e9) ou custo fora de (0, 1e9)', 'codigo', 'ajuste_invalido');
  END IF;

  -- falha_envio: a compra já foi APROVADA; só o custo de 1ª compra pode ser definido, e a quantidade
  -- aprovada fica como está (sem isto um ajuste com preço + qtde 100 trocaria a compra sem nova
  -- aprovação — Codex P1-1).
  IF v_status = 'falha_envio' AND EXISTS (
    SELECT 1 FROM jsonb_to_recordset(p_ajustes) AS a(preco_unitario numeric, qtde_final numeric, qtde_esperada numeric)
     WHERE a.preco_unitario IS NULL OR a.qtde_final IS DISTINCT FROM a.qtde_esperada
  ) THEN
    RETURN jsonb_build_object(
      'error', 'em falha_envio só o custo pode ser definido; a quantidade aprovada não muda', 'codigo', 'status_nao_editavel'
    );
  END IF;

  -- Trava os itens e confere que TODOS são deste pedido.
  SELECT count(*)::integer INTO v_achados
    FROM (
      SELECT i.id
        FROM pedido_compra_item i
       WHERE i.pedido_id = p_pedido_id
         AND i.id IN (SELECT a.item_id FROM jsonb_to_recordset(p_ajustes) AS a(item_id bigint))
         FOR UPDATE
    ) t;
  IF v_achados <> v_n THEN
    RETURN jsonb_build_object('error', 'item não pertence ao pedido (ou saiu dele)', 'codigo', 'item_ausente');
  END IF;

  -- Compare-and-set: a quantidade que o modal leu ainda é a do banco?
  SELECT array_agg(i.id ORDER BY i.id) INTO v_conflitos
    FROM pedido_compra_item i
    JOIN jsonb_to_recordset(p_ajustes) AS a(item_id bigint, qtde_esperada numeric) ON a.item_id = i.id
   WHERE i.pedido_id = p_pedido_id
     AND i.qtde_final IS DISTINCT FROM a.qtde_esperada;
  IF v_conflitos IS NOT NULL THEN
    RETURN jsonb_build_object(
      'error', 'itens alterados por outra pessoa desde a leitura', 'codigo', 'conflito', 'itens', to_jsonb(v_conflitos)
    );
  END IF;

  -- Custo só se define onde ele ainda é DESCONHECIDO (custo de 1ª compra). Sem isto, duas abas que
  -- definem custos diferentes passariam as duas no CAS de quantidade e a 2ª apagaria a 1ª; e um preço
  -- já capturado (do portal, do motor) seria sobrescrito (Codex P1-2).
  SELECT array_agg(i.id ORDER BY i.id) INTO v_conflitos
    FROM pedido_compra_item i
    JOIN jsonb_to_recordset(p_ajustes) AS a(item_id bigint, preco_unitario numeric) ON a.item_id = i.id
   WHERE i.pedido_id = p_pedido_id
     AND a.preco_unitario IS NOT NULL
     AND i.preco_unitario > 0;
  IF v_conflitos IS NOT NULL THEN
    RETURN jsonb_build_object(
      'error', 'custo já definido por outra pessoa desde a leitura', 'codigo', 'conflito', 'itens', to_jsonb(v_conflitos)
    );
  END IF;

  -- Daqui em diante só escrita; qualquer divergência é RAISE (a transação inteira volta).
  UPDATE pedido_compra_item i
     SET qtde_final      = a.qtde_final,
         preco_unitario  = COALESCE(a.preco_unitario, i.preco_unitario),
         valor_linha     = CASE
                             WHEN a.preco_unitario IS NOT NULL THEN a.qtde_final * a.preco_unitario
                             WHEN i.preco_unitario > 0        THEN a.qtde_final * i.preco_unitario
                             ELSE NULL
                           END,
         ajustado_humano = true
    FROM jsonb_to_recordset(p_ajustes) AS a(item_id bigint, qtde_final numeric, preco_unitario numeric)
   WHERE i.id = a.item_id
     AND i.pedido_id = p_pedido_id;
  GET DIAGNOSTICS v_gravados = ROW_COUNT;
  IF v_gravados <> v_n THEN
    RAISE EXCEPTION 'salvar_ajustes_pedido_sugerido: gravou % de % itens — abortado sem gravar nada', v_gravados, v_n;
  END IF;

  SELECT COALESCE(SUM(COALESCE(qtde_final, qtde_sugerida, 0) * COALESCE(preco_unitario, 0)), 0)
    INTO v_total
    FROM pedido_compra_item
   WHERE pedido_id = p_pedido_id;

  UPDATE pedido_compra_sugerido
     SET valor_total = v_total,
         atualizado_em = NOW()
   WHERE id = p_pedido_id;
  GET DIAGNOSTICS v_gravados = ROW_COUNT;
  IF v_gravados <> 1 THEN
    RAISE EXCEPTION 'salvar_ajustes_pedido_sugerido: cabeçalho do pedido % não gravou — abortado sem gravar nada', p_pedido_id;
  END IF;

  RETURN jsonb_build_object('ok', true, 'itens_gravados', v_n, 'valor_total', v_total);
END;
$$;

REVOKE ALL ON FUNCTION public.salvar_ajustes_pedido_sugerido(bigint, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.salvar_ajustes_pedido_sugerido(bigint, jsonb) TO authenticated, service_role;

COMMENT ON FUNCTION public.salvar_ajustes_pedido_sugerido(bigint, jsonb) IS
  'Salvar ajustes do modal de pedido de compra em UMA transação: CAS por item (qtde_esperada), '
  'valor_linha e valor_total recomputados no servidor, lock do pedido + allowlist de status. '
  'INVOKER (RLS decide). Migration 20261220230000.';

-- Pós-condição: falha aqui = ROLLBACK de tudo.
DO $post$
DECLARE
  v_oid  oid := 'public.salvar_ajustes_pedido_sugerido(bigint, jsonb)'::regprocedure;
  v_src  text;
  v_resp jsonb;
BEGIN
  IF (SELECT prosecdef FROM pg_proc WHERE oid = v_oid) THEN
    RAISE EXCEPTION 'POST FALHOU [DEFINER]: a RPC virou SECURITY DEFINER -- bypassaria a RLS de pedido_compra_item';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = v_oid
                  AND array_to_string(proconfig, ',') LIKE '%search_path=public, pg_temp%') THEN
    RAISE EXCEPTION 'POST FALHOU [SEARCH-PATH]: search_path nao esta preso em (public, pg_temp)';
  END IF;
  IF NOT has_function_privilege('authenticated', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POST FALHOU [ACL-EXECUTE]: authenticated nao executa -- o Salvar ajustes morreria com permission denied';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POST FALHOU [ACL-ANON]: anon executa a RPC -- o REVOKE nao pegou';
  END IF;

  v_src := (SELECT prosrc FROM pg_proc WHERE oid = v_oid);
  IF strpos(v_src, 'FOR NO KEY UPDATE') = 0
     OR strpos(v_src, 'FOR NO KEY UPDATE') > strpos(v_src, 'UPDATE pedido_compra_item') THEN
    RAISE EXCEPTION 'POST FALHOU [LOCK]: o pedido nao e travado antes da 1a escrita nos itens';
  END IF;

  v_resp := public.salvar_ajustes_pedido_sugerido(NULL::bigint, '[{"item_id":-1,"qtde_esperada":null,"qtde_final":1}]'::jsonb);
  IF v_resp->>'codigo' IS DISTINCT FROM 'pedido_nao_encontrado' THEN
    RAISE EXCEPTION 'POST FALHOU [EXEC-LATE-BOUND]: a RPC nao executou o caminho de pedido ausente (devolveu %)', v_resp;
  END IF;

  RAISE NOTICE 'salvar_ajustes_pedido_sugerido: INVOKER, search_path preso, authenticated sim/anon nao, lock antes da escrita, e EXECUTOU (sonda id=NULL, nada tocado)';
END
$post$;

COMMIT;
