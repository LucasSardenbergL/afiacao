-- ============================================================================================================
-- Tela Oportunidades, 2a parte. A 20270101210000 sozinha nao bastou: em prod a consulta seguiu acima de 8 s (500, 3x).
--
-- Causa restante: v_pcp_malha_oben_cand juntava o produto final (cfin) por COALESCE(ec.novo, cob.omie) no mesmo bloco das
-- substituicoes. Com RLS o planejador cruzava tudo antes de filtrar: 59 mil combinacoes para 306 pares, catalogo varrido
-- 362 vezes, em 4 ramos. Correcao: resolve o par primeiro (MATERIALIZED) e so entao busca o produto, pelo indice unico.
-- Mesmas linhas e colunas. Copia local com dado de prod, como authenticated: 4,2 s -> 0,83 s, com 0 diferencas em 6.732
-- linhas da receita, 10.203 de demanda e 333 de parametros. Prod e cerca de 4,5x mais lenta que a copia.
-- Prova: db/test-demanda-efetiva-sem-releitura.sh
-- ============================================================================================================
-- Com a view em uso, aborta em 2 s em vez de enfileirar as consultas do app atrás da trava; é só repetir.
SET LOCAL lock_timeout = '2s';
-- [TRAVA] ALTER sem mudança: segura a view até o COMMIT. (LOCK TABLE em view travaria também as tabelas de baixo.)
ALTER VIEW public.v_pcp_malha_oben_cand SET (security_invoker = true);

DO $pre$
DECLARE v text; sp text := current_setting('search_path');
BEGIN
  PERFORM set_config('search_path', 'public, pg_temp', true);
  v := md5(pg_get_viewdef('public.v_pcp_malha_oben_cand'::regclass));
  PERFORM set_config('search_path', sp, true);
  IF v NOT IN ('7da84ee8cad1ab86f25661de51de38a4', '526660690c64a8c47ad32ec974bbcdd5') THEN
    RAISE EXCEPTION 'PRE FALHOU: v_pcp_malha_oben_cand viva (md5 %) nao e a revisada nem esta; reconcilie antes de aplicar', v;
  END IF;
END
$pre$;

CREATE OR REPLACE VIEW public.v_pcp_malha_oben_cand WITH (security_invoker=true) AS
 WITH oben_ativo AS (
         SELECT omie_products.codigo,
            count(*) AS n,
            min(omie_products.omie_codigo_produto) AS omie
           FROM omie_products
          WHERE omie_products.account = 'oben'::text AND omie_products.ativo AND omie_products.codigo IS NOT NULL AND btrim(omie_products.codigo) <> ''::text
          GROUP BY omie_products.codigo
        ), col AS (
         SELECT omie_products.omie_codigo_produto,
            omie_products.codigo
           FROM omie_products
          WHERE omie_products.account = 'colacor'::text AND omie_products.codigo IS NOT NULL AND btrim(omie_products.codigo) <> ''::text
        ), efetivo AS (
         SELECT sku_substituicao.sku_codigo_antigo::bigint AS antigo,
            sku_substituicao.sku_codigo_novo::bigint AS novo
           FROM sku_substituicao
          WHERE sku_substituicao.empresa = 'OBEN'::text AND sku_substituicao.status = 'aplicada'::text AND sku_substituicao.acao_parametros = 'consolidar_demanda'::text AND sku_substituicao.sku_codigo_novo ~ '^\d{1,18}$'::text AND sku_substituicao.sku_codigo_antigo ~ '^\d{1,18}$'::text
        ), par AS MATERIALIZED (
         SELECT m.pai_codigo,
            m.componente_codigo,
            m.quantidade,
            m.unidade AS un_ficha,
            COALESCE(m.perc_perda, 0::numeric) AS perc_perda,
            pob.n AS n_pai_oben,
            cob.n AS n_comp_oben,
            COALESCE(ep.novo, pob.omie) AS pai_oben,
            COALESCE(ec.novo, cob.omie) AS comp_oben,
            pcol.codigo AS pai_codigo_prd,
            ccol.codigo AS comp_codigo_prd
           FROM vw_pcp_malha_componentes m
             LEFT JOIN col pcol ON pcol.omie_codigo_produto = m.pai_codigo
             LEFT JOIN col ccol ON ccol.omie_codigo_produto = m.componente_codigo
             LEFT JOIN oben_ativo pob ON pob.codigo = pcol.codigo
             LEFT JOIN oben_ativo cob ON cob.codigo = ccol.codigo
             LEFT JOIN efetivo ep ON ep.antigo = pob.omie
             LEFT JOIN efetivo ec ON ec.antigo = cob.omie
        )
 SELECT p.pai_codigo,
    p.componente_codigo,
    p.quantidade,
    p.un_ficha,
    p.perc_perda,
    p.n_pai_oben,
    p.n_comp_oben,
    p.pai_oben,
    p.comp_oben,
    cfin.unidade AS un_estoque,
    cfin.ativo AS comp_ativo,
    p.pai_codigo_prd,
    p.comp_codigo_prd
   FROM par p
     LEFT JOIN omie_products cfin ON cfin.omie_codigo_produto = p.comp_oben AND cfin.account = 'oben'::text;

DO $post$
DECLARE v text; o text[]; sp text := current_setting('search_path');
BEGIN
  PERFORM set_config('search_path', 'public, pg_temp', true);
  v := md5(pg_get_viewdef('public.v_pcp_malha_oben_cand'::regclass));
  PERFORM set_config('search_path', sp, true);
  IF v IS DISTINCT FROM '526660690c64a8c47ad32ec974bbcdd5' THEN
    RAISE EXCEPTION 'POS FALHOU: definicao gravada (md5 %) nao e a desta migration', v;
  END IF;
  SELECT c.reloptions INTO o FROM pg_class c WHERE c.oid = 'public.v_pcp_malha_oben_cand'::regclass;
  IF o IS NULL OR NOT ('security_invoker=true' = ANY (o)) THEN
    RAISE EXCEPTION 'POS FALHOU: view sem security_invoker leria como dono e furaria a RLS';
  END IF;
  IF NOT has_table_privilege('authenticated', 'public.v_pcp_malha_oben_cand', 'SELECT') THEN
    RAISE EXCEPTION 'POS FALHOU: authenticated perdeu a leitura';
  END IF;
END
$post$;
