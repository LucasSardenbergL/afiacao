-- ============================================================================================================
-- Tela Oportunidades fora do ar: v_otimizador_compras_insumos passava do limite de 8 s do papel authenticated (500, 3x).
--
-- Causa: v_sku_demanda_efetiva cruza venda x receita de produção. Com RLS o planejador subestima as linhas, escolhe laço
-- aninhado e relê venda_items_history inteira uma vez por par da receita (306), em 4 ramos da cadeia de parâmetros.
-- Correção: cada lado do cruzamento é lido UMA vez (MATERIALIZED). Mesmas linhas, mesmas colunas, mesma ordem de colunas.
-- Medido em cópia local com dado de prod, como authenticated: 8,0 s -> 2,2 s; 10.203 linhas de demanda e 333 de
-- parâmetros idênticas. O psql-ro tem BYPASSRLS e NÃO reproduz o defeito.
-- Prova: db/test-demanda-efetiva-sem-releitura.sh
-- ============================================================================================================
-- Com a view em uso, aborta em 2 s em vez de enfileirar as consultas do app atrás da trava; é só repetir.
SET LOCAL lock_timeout = '2s';
-- [TRAVA] ALTER sem mudança: segura a view até o COMMIT. (LOCK TABLE em view travaria também as tabelas de baixo.)
ALTER VIEW public.v_sku_demanda_efetiva SET (security_invoker = true);

DO $pre$
DECLARE v text; sp text := current_setting('search_path');
BEGIN
  PERFORM set_config('search_path', 'public, pg_temp', true);
  v := md5(pg_get_viewdef('public.v_sku_demanda_efetiva'::regclass));
  PERFORM set_config('search_path', sp, true);
  IF v NOT IN ('2ceb51701f722e50b41e3b37ffc53e37', '2ac89f3fd0d993bac954473fde51cf2b') THEN
    RAISE EXCEPTION 'PRE FALHOU: v_sku_demanda_efetiva viva (md5 %) nao e a revisada nem esta; reconcilie antes de aplicar', v;
  END IF;
END
$pre$;

CREATE OR REPLACE VIEW public.v_sku_demanda_efetiva WITH (security_invoker=true) AS
SELECT v_venda_items_history_efetivo.id,
    v_venda_items_history_efetivo.empresa,
    v_venda_items_history_efetivo.nfe_chave_acesso,
    v_venda_items_history_efetivo.nfe_numero,
    v_venda_items_history_efetivo.nfe_serie,
    v_venda_items_history_efetivo.data_emissao,
    v_venda_items_history_efetivo.cliente_codigo_omie,
    v_venda_items_history_efetivo.cliente_razao_social,
    v_venda_items_history_efetivo.cliente_cnpj_cpf,
    v_venda_items_history_efetivo.cliente_uf,
    v_venda_items_history_efetivo.cliente_cidade,
    v_venda_items_history_efetivo.sku_codigo_omie,
    v_venda_items_history_efetivo.sku_codigo,
    v_venda_items_history_efetivo.sku_descricao,
    v_venda_items_history_efetivo.sku_ncm,
    v_venda_items_history_efetivo.sku_unidade,
    v_venda_items_history_efetivo.quantidade,
    v_venda_items_history_efetivo.valor_unitario,
    v_venda_items_history_efetivo.valor_total,
    v_venda_items_history_efetivo.cfop,
    v_venda_items_history_efetivo.raw_data,
    v_venda_items_history_efetivo.created_at
   FROM v_venda_items_history_efetivo
UNION ALL
 ( WITH venda_pai AS MATERIALIZED (
         SELECT v.id, v.empresa, v.nfe_chave_acesso, v.nfe_numero, v.nfe_serie, v.data_emissao, v.cliente_codigo_omie,
                v.cliente_razao_social, v.cliente_cnpj_cpf, v.cliente_uf, v.cliente_cidade, v.sku_codigo_omie,
                v.quantidade, v.cfop, v.raw_data, v.created_at
           FROM v_venda_items_history_efetivo v
          WHERE v.empresa = 'OBEN'::text AND v.quantidade > 0::numeric AND (v.cfop = ANY (ARRAY['5101'::text, '5102'::text, '5107'::text, '5108'::text, '6101'::text, '6102'::text, '6107'::text, '6108'::text]))
        ),
 malha AS MATERIALIZED (
         SELECT m.pai_oben, m.comp_oben, m.quantidade
           FROM v_pcp_malha_oben m
        )
 SELECT md5((v.id::text || ':'::text) || mo.comp_oben::text)::uuid AS id,
    v.empresa,
    v.nfe_chave_acesso,
    v.nfe_numero,
    v.nfe_serie,
    v.data_emissao,
    v.cliente_codigo_omie,
    v.cliente_razao_social,
    v.cliente_cnpj_cpf,
    v.cliente_uf,
    v.cliente_cidade,
    mo.comp_oben AS sku_codigo_omie,
    ins.codigo AS sku_codigo,
    ins.descricao AS sku_descricao,
    ins.ncm AS sku_ncm,
    ins.unidade AS sku_unidade,
    v.quantidade * mo.quantidade AS quantidade,
    NULL::numeric AS valor_unitario,
    NULL::numeric AS valor_total,
    v.cfop,
    v.raw_data,
    v.created_at
   FROM venda_pai v
     JOIN malha mo ON mo.pai_oben = v.sku_codigo_omie
     JOIN omie_products ins ON ins.omie_codigo_produto = mo.comp_oben AND ins.account = 'oben'::text);

DO $post$
DECLARE v text; o text[]; sp text := current_setting('search_path');
BEGIN
  PERFORM set_config('search_path', 'public, pg_temp', true);
  v := md5(pg_get_viewdef('public.v_sku_demanda_efetiva'::regclass));
  PERFORM set_config('search_path', sp, true);
  IF v IS DISTINCT FROM '2ac89f3fd0d993bac954473fde51cf2b' THEN
    RAISE EXCEPTION 'POS FALHOU: definicao gravada (md5 %) nao e a desta migration', v;
  END IF;
  SELECT c.reloptions INTO o FROM pg_class c WHERE c.oid = 'public.v_sku_demanda_efetiva'::regclass;
  IF o IS NULL OR NOT ('security_invoker=true' = ANY (o)) THEN
    RAISE EXCEPTION 'POS FALHOU: view sem security_invoker leria como dono e furaria a RLS';
  END IF;
  IF NOT has_table_privilege('authenticated', 'public.v_sku_demanda_efetiva', 'SELECT') THEN
    RAISE EXCEPTION 'POS FALHOU: authenticated perdeu a leitura';
  END IF;
END
$post$;
