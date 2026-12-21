-- salvar_mapeamento_aumento — o "Salvar" do diálogo de mapeamento (aumento → família/SKU Omie) em UMA transação.
--
-- Bug (auditoria Codex + Fable da página Mercado, 2026-12): o front (aumentoDetail/MapeamentoDialog)
-- fazia DELETE de todos os mapeamentos do item e, numa 2ª chamada, o INSERT dos novos. Se o INSERT
-- falhasse (rede, RLS, UNIQUE), o item ficava SEM mapeamento nenhum — e o aumento deixava de chegar
-- aos SKUs (v_sku_aumento_vigente → v_oportunidade_economica_hoje) sem aviso.
--
-- Contrato:
--   p_linhas = [{ familia_omie: text, sku_codigo_omie_especifico: bigint | null }, ...]
--   * familia_omie: texto não vazio (após trim).
--   * sku_codigo_omie_especifico: null = a família INTEIRA; senão inteiro positivo.
--   * Uma família não mistura "inteira" (null) com SKUs específicos — é ambíguo, recusa.
--   * Lista vazia é legítima: o item passa a não ter mapeamento (o "remover tudo" do diálogo).
--   * Linhas repetidas são deduplicadas.
-- Ordem: trava o ITEM do aumento (FOR NO KEY UPDATE — serializa dois "Salvar" simultâneos), valida
-- TUDO antes da 1ª escrita, apaga e insere. Qualquer erro é RAISE: a transação inteira volta e o
-- mapeamento anterior fica intacto.
-- SECURITY INVOKER: a RLS de categoria_aumento_familia_mapeamento (master escreve) continua decidindo.
-- Devolve jsonb { gravados: n }.

BEGIN;

CREATE OR REPLACE FUNCTION public.salvar_mapeamento_aumento(p_aumento_item_id bigint, p_linhas jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'public', 'pg_temp'
AS $fn$
DECLARE
  v_el jsonb;
  v_familia text;
  v_sku_txt text;
  v_familias text[] := '{}';
  v_skus bigint[] := '{}';
  v_esperado integer;
  v_gravados integer;
BEGIN
  IF p_aumento_item_id IS NULL THEN
    RAISE EXCEPTION 'salvar_mapeamento_aumento: p_aumento_item_id é obrigatório' USING ERRCODE = '22023';
  END IF;
  IF p_linhas IS NULL OR jsonb_typeof(p_linhas) <> 'array' THEN
    RAISE EXCEPTION 'salvar_mapeamento_aumento: p_linhas deve ser uma lista' USING ERRCODE = '22023';
  END IF;

  -- Trava o item ANTES de qualquer leitura/escrita do mapeamento. Item inexistente (ou invisível pela
  -- RLS) não é "nada a fazer": recusa, senão o DELETE abaixo passaria em silêncio com 0 linhas.
  PERFORM 1 FROM public.fornecedor_aumento_item WHERE id = p_aumento_item_id FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    -- Sob RLS, o FOR NO KEY UPDATE também filtra o item para quem não pode EDITAR (staff não-master):
    -- a mensagem cobre os dois casos, sem afirmar que o item não existe.
    RAISE EXCEPTION 'salvar_mapeamento_aumento: item de aumento % não encontrado ou sem permissão para editar', p_aumento_item_id
      USING ERRCODE = 'P0002';
  END IF;

  -- Valida TUDO antes da 1ª escrita (acumula em arrays paralelos — sem tabela temporária, que
  -- exigiria o privilégio TEMP do papel authenticated).

  FOR v_el IN SELECT e FROM jsonb_array_elements(p_linhas) AS e LOOP
    IF jsonb_typeof(v_el) <> 'object' THEN
      RAISE EXCEPTION 'salvar_mapeamento_aumento: cada linha deve ser um objeto' USING ERRCODE = '22023';
    END IF;
    IF jsonb_typeof(v_el -> 'familia_omie') IS DISTINCT FROM 'string'
       OR btrim(v_el ->> 'familia_omie') = '' THEN
      RAISE EXCEPTION 'salvar_mapeamento_aumento: familia_omie vazia ou ausente' USING ERRCODE = '22023';
    END IF;
    v_familia := btrim(v_el ->> 'familia_omie');

    IF v_el -> 'sku_codigo_omie_especifico' IS NULL OR jsonb_typeof(v_el -> 'sku_codigo_omie_especifico') = 'null' THEN
      v_familias := v_familias || v_familia;
      v_skus := v_skus || NULL::bigint;
    ELSE
      v_sku_txt := v_el ->> 'sku_codigo_omie_especifico';
      IF jsonb_typeof(v_el -> 'sku_codigo_omie_especifico') <> 'number'
         OR v_sku_txt !~ '^[0-9]{1,18}$' OR v_sku_txt::bigint <= 0 THEN
        RAISE EXCEPTION 'salvar_mapeamento_aumento: sku_codigo_omie_especifico inválido (%) na família %', v_sku_txt, v_familia
          USING ERRCODE = '22023';
      END IF;
      v_familias := v_familias || v_familia;
      v_skus := v_skus || v_sku_txt::bigint;
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1 FROM unnest(v_familias, v_skus) AS n(familia_omie, sku)
    GROUP BY familia_omie
    HAVING bool_or(sku IS NULL) AND bool_or(sku IS NOT NULL)
  ) THEN
    RAISE EXCEPTION 'salvar_mapeamento_aumento: uma família não pode ser "inteira" e ter SKUs específicos ao mesmo tempo'
      USING ERRCODE = '22023';
  END IF;

  SELECT count(*) INTO v_esperado
  FROM (SELECT DISTINCT familia_omie, sku FROM unnest(v_familias, v_skus) AS n(familia_omie, sku)) d;

  DELETE FROM public.categoria_aumento_familia_mapeamento WHERE aumento_item_id = p_aumento_item_id;

  INSERT INTO public.categoria_aumento_familia_mapeamento (aumento_item_id, familia_omie, sku_codigo_omie_especifico)
  SELECT DISTINCT p_aumento_item_id, n.familia_omie, n.sku FROM unnest(v_familias, v_skus) AS n(familia_omie, sku);
  GET DIAGNOSTICS v_gravados = ROW_COUNT;

  -- Postcondição por execução: o que ficou no banco é EXATAMENTE o pedido (RLS que filtrasse a
  -- escrita, ou um DELETE parcial, apareceria aqui e desfaria tudo).
  IF v_gravados <> v_esperado
     OR (SELECT count(*) FROM public.categoria_aumento_familia_mapeamento WHERE aumento_item_id = p_aumento_item_id) <> v_esperado THEN
    RAISE EXCEPTION 'salvar_mapeamento_aumento: gravou % de % linhas — abortado sem alterar nada', v_gravados, v_esperado;
  END IF;

  RETURN jsonb_build_object('gravados', v_gravados);
END
$fn$;

REVOKE ALL ON FUNCTION public.salvar_mapeamento_aumento(bigint, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.salvar_mapeamento_aumento(bigint, jsonb) TO authenticated, service_role;

COMMENT ON FUNCTION public.salvar_mapeamento_aumento(bigint, jsonb) IS
  'Substitui o mapeamento família/SKU de um item de aumento numa única transação (DELETE+INSERT atômicos). INVOKER: a RLS decide quem grava.';

DO $post$
DECLARE
  v_resp text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.salvar_mapeamento_aumento(bigint, jsonb)'::regprocedure AND NOT prosecdef) THEN
    RAISE EXCEPTION 'POST FALHOU [DEFINER]: a RPC virou SECURITY DEFINER -- bypassaria a RLS do mapeamento';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.salvar_mapeamento_aumento(bigint, jsonb)'::regprocedure
                  AND array_to_string(proconfig, ',') LIKE '%search_path=public, pg_temp%') THEN
    RAISE EXCEPTION 'POST FALHOU [SEARCH-PATH]: search_path nao esta preso em (public, pg_temp)';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.salvar_mapeamento_aumento(bigint, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POST FALHOU [ACL-EXECUTE]: authenticated nao executa -- o Salvar do mapeamento morreria com permission denied';
  END IF;
  IF has_function_privilege('anon', 'public.salvar_mapeamento_aumento(bigint, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POST FALHOU [ACL-ANON]: anon executa a RPC -- o REVOKE nao pegou';
  END IF;
  -- Late-bound: EXECUTA o caminho de item inexistente (não escreve nada) — prova que o corpo compila.
  BEGIN
    PERFORM public.salvar_mapeamento_aumento(-1, '[]'::jsonb);
    v_resp := 'sem erro';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN
    v_resp := 'P0002';
  END;
  IF v_resp <> 'P0002' THEN
    RAISE EXCEPTION 'POST FALHOU [EXEC-LATE-BOUND]: item inexistente deveria dar P0002, deu %', v_resp;
  END IF;
  RAISE NOTICE 'salvar_mapeamento_aumento: INVOKER, search_path preso, authenticated sim/anon nao, e EXECUTOU (item inexistente -> P0002)';
END
$post$;

COMMIT;
