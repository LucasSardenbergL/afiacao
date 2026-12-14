-- ============================================================
-- FISPQ por SKU (Picking & Estoque, eixo I — item I1: FISPQ por QR)
-- Spec: docs/superpowers/specs/2026-12-13-picking-estoque-estado-da-arte-design.md (I1)
-- Desenho: docs/superpowers/specs/2026-12-13-i1-fispq-por-qr-design.md
--
-- Por que tabela própria (e não kb_documents/omie_product_spec_links): medido em prod via psql-ro
-- em 2026-12-13 — 0 de 297 kb_documents são 'msds' e omie_product_spec_links tem 0 linhas
-- (denominador: 2288 SKUs ativos colacor + 985 oben, 0 com FISPQ). Subir FISPQ como kb_document
-- dispararia a ingestão/extração paga de boletim. A FISPQ é só um PDF do fabricante, vigente por SKU.
--
-- Invariantes:
--   * 1 FISPQ VIGENTE por SKU (índice parcial). Trocar = substituir (append-only: a anterior ganha
--     substituido_em, nunca é apagada nem sobrescrita).
--   * Escrita só pelas RPCs master (fispq_registrar / fispq_desvincular); authenticated não escreve.
--   * Vínculo só com SKU que EXISTE em omie_products (mata vínculo-fantasma).
--   * O arquivo vive no bucket PRIVADO 'knowledge-base' sob 'fispq/' — o front abre por signed URL.
--   * Sensor de uso no servidor: fispq_consultar grava a consulta (com_fispq/sem_fispq) na MESMA
--     chamada que serve a FISPQ — o servidor prova que serviu, sem depender do PostHog.
--
-- Caminho de apply: SQL Editor (envolvido em BEGIN/COMMIT). Idempotente: re-colar é seguro.
-- ============================================================
BEGIN;

-- 1. Documento FISPQ (o PDF)
CREATE TABLE IF NOT EXISTS public.fispq_documentos (
  id           uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  arquivo_path text        NOT NULL CHECK (arquivo_path LIKE 'fispq/%' AND arquivo_path NOT LIKE '%..%'),
  produto_nome text        NOT NULL CHECK (length(btrim(produto_nome)) > 0),
  fabricante   text,
  revisao_em   date        NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  created_by   uuid        REFERENCES auth.users(id)
);

-- 2. Vínculo SKU -> FISPQ (append-only; vigente = substituido_em IS NULL)
CREATE TABLE IF NOT EXISTS public.produto_fispq (
  id                  uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  account             text        NOT NULL CHECK (account IN ('oben', 'colacor')),
  omie_codigo_produto bigint      NOT NULL,
  fispq_documento_id  uuid        NOT NULL REFERENCES public.fispq_documentos(id),
  vinculado_em        timestamptz NOT NULL DEFAULT now(),
  vinculado_por       uuid        REFERENCES auth.users(id),
  substituido_em      timestamptz,
  substituido_por     uuid        REFERENCES auth.users(id)
);

CREATE UNIQUE INDEX IF NOT EXISTS produto_fispq_uma_vigente
  ON public.produto_fispq (account, omie_codigo_produto) WHERE substituido_em IS NULL;
CREATE INDEX IF NOT EXISTS idx_produto_fispq_documento
  ON public.produto_fispq (fispq_documento_id);

-- 3. Ledger de consultas (sensor de uso, com denominador)
CREATE TABLE IF NOT EXISTS public.fispq_consultas (
  id                  bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id             uuid        NOT NULL,
  account             text        NOT NULL,
  omie_codigo_produto bigint      NOT NULL,
  origem              text        NOT NULL CHECK (origem IN ('qr', 'separacao', 'admin')),
  resultado           text        NOT NULL CHECK (resultado IN ('com_fispq', 'sem_fispq')),
  fispq_documento_id  uuid,
  em                  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_fispq_consultas_em ON public.fispq_consultas (em DESC);

-- 4. RLS (obrigatória). Leitura staff nas tabelas de domínio; o ledger tem titular -> só master lê.
ALTER TABLE public.fispq_documentos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.produto_fispq    ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.fispq_consultas  ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "fispq_documentos_select_staff" ON public.fispq_documentos;
CREATE POLICY "fispq_documentos_select_staff" ON public.fispq_documentos FOR SELECT
  USING (public.has_role(auth.uid(), 'employee'::public.app_role) OR public.has_role(auth.uid(), 'master'::public.app_role));

DROP POLICY IF EXISTS "produto_fispq_select_staff" ON public.produto_fispq;
CREATE POLICY "produto_fispq_select_staff" ON public.produto_fispq FOR SELECT
  USING (public.has_role(auth.uid(), 'employee'::public.app_role) OR public.has_role(auth.uid(), 'master'::public.app_role));

DROP POLICY IF EXISTS "fispq_consultas_select_master" ON public.fispq_consultas;
CREATE POLICY "fispq_consultas_select_master" ON public.fispq_consultas FOR SELECT
  USING (public.has_role(auth.uid(), 'master'::public.app_role));

REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.fispq_documentos, public.produto_fispq, public.fispq_consultas FROM PUBLIC, anon, authenticated;
REVOKE SELECT ON public.fispq_documentos, public.produto_fispq, public.fispq_consultas FROM anon;

-- 5. RPC: registrar FISPQ e vincular a N SKUs (master). Substitui a vigente de cada SKU.
CREATE OR REPLACE FUNCTION public.fispq_registrar(
  p_arquivo_path text,
  p_produto_nome text,
  p_fabricante   text,
  p_revisao_em   date,
  p_produtos     jsonb
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid  uuid := auth.uid();
  v_doc  uuid;
  v_item jsonb;
  v_conta text;
  v_prod bigint;
  v_n    integer := 0;
BEGIN
  IF v_uid IS NULL OR NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'fispq_registrar: apenas master' USING ERRCODE = '42501';
  END IF;
  IF p_produtos IS NULL OR jsonb_typeof(p_produtos) <> 'array' OR jsonb_array_length(p_produtos) = 0 THEN
    RAISE EXCEPTION 'fispq_registrar: informe ao menos um SKU' USING ERRCODE = '22023';
  END IF;
  IF p_revisao_em IS NULL OR p_revisao_em > (now() AT TIME ZONE 'America/Sao_Paulo')::date THEN
    RAISE EXCEPTION 'fispq_registrar: data de revisao invalida' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.fispq_documentos (arquivo_path, produto_nome, fabricante, revisao_em, created_by)
  VALUES (p_arquivo_path, btrim(p_produto_nome), nullif(btrim(coalesce(p_fabricante, '')), ''), p_revisao_em, v_uid)
  RETURNING id INTO v_doc;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_produtos) LOOP
    v_conta := v_item->>'account';
    v_prod  := (v_item->>'omie_codigo_produto')::bigint;
    IF v_conta NOT IN ('oben', 'colacor') OR v_prod IS NULL THEN
      RAISE EXCEPTION 'fispq_registrar: SKU invalido %', v_item USING ERRCODE = '22023';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.omie_products p WHERE p.account = v_conta AND p.omie_codigo_produto = v_prod) THEN
      RAISE EXCEPTION 'fispq_registrar: SKU % / % nao existe em omie_products', v_conta, v_prod USING ERRCODE = '23503';
    END IF;
    UPDATE public.produto_fispq
       SET substituido_em = now(), substituido_por = v_uid
     WHERE account = v_conta AND omie_codigo_produto = v_prod AND substituido_em IS NULL;
    INSERT INTO public.produto_fispq (account, omie_codigo_produto, fispq_documento_id, vinculado_por)
    VALUES (v_conta, v_prod, v_doc, v_uid);
    v_n := v_n + 1;
  END LOOP;

  RETURN jsonb_build_object('fispq_documento_id', v_doc, 'skus', v_n);
END;
$$;

-- 6. RPC: desvincular (master). Expected-id: só fecha o vínculo AINDA vigente.
CREATE OR REPLACE FUNCTION public.fispq_desvincular(p_vinculo_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL OR NOT public.has_role(v_uid, 'master'::public.app_role) THEN
    RAISE EXCEPTION 'fispq_desvincular: apenas master' USING ERRCODE = '42501';
  END IF;
  UPDATE public.produto_fispq
     SET substituido_em = now(), substituido_por = v_uid
   WHERE id = p_vinculo_id AND substituido_em IS NULL;
  RETURN FOUND;
END;
$$;

-- 7. RPC: consultar a FISPQ vigente de UM SKU (staff) + grava o sensor.
--    produto = null  -> SKU não existe (QR de outro lugar / código errado)
--    fispq   = null  -> SKU existe, sem FISPQ cadastrada
CREATE OR REPLACE FUNCTION public.fispq_consultar(p_account text, p_omie_codigo_produto bigint, p_origem text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid     uuid := auth.uid();
  v_produto jsonb;
  v_fispq   jsonb;
  v_doc     uuid;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'employee'::public.app_role) OR public.has_role(v_uid, 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'fispq_consultar: apenas staff' USING ERRCODE = '42501';
  END IF;
  IF p_origem NOT IN ('qr', 'separacao', 'admin') THEN
    RAISE EXCEPTION 'fispq_consultar: origem invalida %', p_origem USING ERRCODE = '22023';
  END IF;

  SELECT jsonb_build_object('codigo', p.codigo, 'descricao', p.descricao, 'ativo', p.ativo)
    INTO v_produto
    FROM public.omie_products p
   WHERE p.account = p_account AND p.omie_codigo_produto = p_omie_codigo_produto
   LIMIT 1;

  IF v_produto IS NULL THEN
    RETURN jsonb_build_object('produto', NULL, 'fispq', NULL);
  END IF;

  SELECT d.id,
         jsonb_build_object('id', d.id, 'vinculo_id', v.id, 'arquivo_path', d.arquivo_path, 'produto_nome', d.produto_nome,
                            'fabricante', d.fabricante, 'revisao_em', d.revisao_em, 'vinculado_em', v.vinculado_em)
    INTO v_doc, v_fispq
    FROM public.produto_fispq v
    JOIN public.fispq_documentos d ON d.id = v.fispq_documento_id
   WHERE v.account = p_account AND v.omie_codigo_produto = p_omie_codigo_produto AND v.substituido_em IS NULL;

  INSERT INTO public.fispq_consultas (user_id, account, omie_codigo_produto, origem, resultado, fispq_documento_id)
  VALUES (v_uid, p_account, p_omie_codigo_produto, p_origem,
          CASE WHEN v_fispq IS NULL THEN 'sem_fispq' ELSE 'com_fispq' END, v_doc);

  RETURN jsonb_build_object('produto', v_produto, 'fispq', v_fispq);
END;
$$;

-- 8. RPC: cobertura + uso por empresa (staff) — o denominador do supervisor.
CREATE OR REPLACE FUNCTION public.fispq_cobertura()
RETURNS TABLE (account text, skus_ativos bigint, skus_com_fispq bigint, consultas_30d bigint, consultas_sem_fispq_30d bigint)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT (public.has_role(auth.uid(), 'employee'::public.app_role) OR public.has_role(auth.uid(), 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'fispq_cobertura: apenas staff' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT c.conta,
         (SELECT count(*) FROM public.omie_products p WHERE p.account = c.conta AND p.ativo),
         (SELECT count(*) FROM public.produto_fispq v JOIN public.omie_products p
                   ON p.account = v.account AND p.omie_codigo_produto = v.omie_codigo_produto
           WHERE v.account = c.conta AND v.substituido_em IS NULL AND p.ativo),
         (SELECT count(*) FROM public.fispq_consultas q WHERE q.account = c.conta AND q.em >= now() - interval '30 days'),
         (SELECT count(*) FROM public.fispq_consultas q WHERE q.account = c.conta AND q.em >= now() - interval '30 days' AND q.resultado = 'sem_fispq')
    FROM (VALUES ('oben'), ('colacor')) AS c(conta);
END;
$$;

-- 9. RPC: vínculos vigentes com dados do SKU (staff) — lista de etiquetas e gestão.
CREATE OR REPLACE FUNCTION public.fispq_listar_vigentes()
RETURNS TABLE (vinculo_id uuid, account text, omie_codigo_produto bigint, codigo text, descricao text,
               fispq_documento_id uuid, produto_nome text, fabricante text, revisao_em date)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT (public.has_role(auth.uid(), 'employee'::public.app_role) OR public.has_role(auth.uid(), 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'fispq_listar_vigentes: apenas staff' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT v.id, v.account, v.omie_codigo_produto, p.codigo, p.descricao, d.id, d.produto_nome, d.fabricante, d.revisao_em
    FROM public.produto_fispq v
    JOIN public.fispq_documentos d ON d.id = v.fispq_documento_id
    LEFT JOIN public.omie_products p ON p.account = v.account AND p.omie_codigo_produto = v.omie_codigo_produto
   WHERE v.substituido_em IS NULL
   ORDER BY v.account, p.descricao NULLS LAST, v.omie_codigo_produto;
END;
$$;

-- 10. ACL das RPCs: fecha PUBLIC e anon (as DUAS pontas), abre authenticated (o gate é interno).
REVOKE ALL ON FUNCTION public.fispq_registrar(text, text, text, date, jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.fispq_desvincular(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.fispq_consultar(text, bigint, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.fispq_cobertura() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.fispq_listar_vigentes() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fispq_registrar(text, text, text, date, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fispq_desvincular(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fispq_consultar(text, bigint, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fispq_cobertura() TO authenticated;
GRANT EXECUTE ON FUNCTION public.fispq_listar_vigentes() TO authenticated;

COMMENT ON TABLE public.fispq_documentos IS 'FISPQ (PDF do fabricante, bucket knowledge-base/fispq/). I1 do Picking & Estoque.';
COMMENT ON TABLE public.produto_fispq IS 'SKU -> FISPQ vigente (append-only; vigente = substituido_em IS NULL). Escrita só via fispq_registrar/fispq_desvincular.';
COMMENT ON TABLE public.fispq_consultas IS 'Sensor de uso da FISPQ por QR: cada consulta servida por fispq_consultar (com_fispq/sem_fispq).';

-- 11. Postcondição: objetos existem E em estado suficiente.
DO $post$
DECLARE
  v_fn text;
  v_t  text;
BEGIN
  FOREACH v_t IN ARRAY ARRAY['fispq_documentos', 'produto_fispq', 'fispq_consultas'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND c.relname = v_t AND c.relrowsecurity) THEN
      RAISE EXCEPTION 'POSTCONDICAO FALHOU: tabela % ausente ou sem RLS', v_t;
    END IF;
    IF has_table_privilege('authenticated', 'public.' || v_t, 'INSERT')
       OR has_table_privilege('authenticated', 'public.' || v_t, 'UPDATE')
       OR has_table_privilege('authenticated', 'public.' || v_t, 'DELETE') THEN
      RAISE EXCEPTION 'POSTCONDICAO FALHOU: authenticated ainda escreve direto em %', v_t;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                  WHERE c.relname = 'produto_fispq_uma_vigente' AND i.indisunique AND i.indisvalid) THEN
    RAISE EXCEPTION 'POSTCONDICAO FALHOU: indice produto_fispq_uma_vigente ausente/invalido — 2 FISPQ vigentes por SKU seriam possiveis';
  END IF;
  FOREACH v_fn IN ARRAY ARRAY['public.fispq_registrar(text, text, text, date, jsonb)', 'public.fispq_desvincular(uuid)',
                              'public.fispq_consultar(text, bigint, text)', 'public.fispq_cobertura()', 'public.fispq_listar_vigentes()'] LOOP
    IF has_function_privilege('anon', v_fn, 'EXECUTE') OR has_function_privilege('public', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'POSTCONDICAO FALHOU: % executavel por anon/PUBLIC', v_fn;
    END IF;
    IF NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'POSTCONDICAO FALHOU: % sem EXECUTE para authenticated', v_fn;
    END IF;
  END LOOP;
END
$post$;

COMMIT;
