-- 22 funções de reposição e financeiro deixam de ser chamáveis por quem não está logado.
--
-- Origem: revisão do #4874 achou `gerar_pedidos_sugeridos_ciclo` executável por `anon`. Medido em produção em
-- 2026-12-27: ela é uma de 22 funções VOLATILE, SECURITY INVOKER, de `public`, com o mesmo ACL (EXECUTE para PUBLIC
-- e, pelo default privilege do Supabase, NOMINAL para anon). A anon key está no bundle público do front.
--
-- Alcance: como são INVOKER, a RLS das tabelas ainda vale para o anônimo; isto fecha a porta, não troca a RLS.
-- Chamadores medidos: tela (authenticated), edges (service_role) e pg_cron (postgres, dono). Nenhum anônimo.
--
-- As duas pontas são necessárias: tirar só de PUBLIC deixa o grant nominal, tirar só de anon deixa a herança.
-- O GRANT repete o que produção já tem: num banco reconstruído, authenticated/service_role podem depender de PUBLIC.
-- Só mexe em permissão: nenhum corpo de função é recriado. Idempotente. Transação e envelope: `bun run db:aplicar`.

SET LOCAL lock_timeout = '5s';

REVOKE EXECUTE ON FUNCTION
  public.aplicar_promocoes_no_ciclo(text,date),
  public.atualizar_campanha_datas_corte(bigint,date,date),
  public.atualizar_classificacao_skus(text),
  public.atualizar_descricao_sku_parametros(text),
  public.atualizar_estados_eventos_comerciais(),
  public.atualizar_parametros_numericos_skus(text,uuid),
  public.ciclo_oportunidade_do_dia(text,date),
  public.classificar_sayerlack_grupo_default(),
  public.detectar_outliers_empresa(text),
  public.expandir_promocao_item(bigint,numeric),
  public.fin_refresh_analise_dimensoes(),
  public.gerar_pedidos_oportunidade_ciclo(text,date,text[]),
  public.gerar_pedidos_sugeridos_ciclo(text,date),
  public.marcar_alerta_notificado(bigint,boolean,text),
  public.preencher_parametros_faltantes_skus(text),
  public.processar_alertas_pendentes_notificacao(text),
  public.registrar_aumento_via_vision(text,text,text,date,date,jsonb,text,text,text,text,timestamp with time zone,numeric,text,text),
  public.registrar_polling_resultado(bigint,integer,integer,integer,integer,integer,integer,text,text,jsonb),
  public.registrar_substituicao_sku(text,text,text,text,text,text),
  public.rodar_bateria_simulacao(text,integer),
  public.simular_formula_estoque(text,text,text,integer),
  public.validar_sku_para_aplicacao(text,text)
FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION
  public.aplicar_promocoes_no_ciclo(text,date),
  public.atualizar_campanha_datas_corte(bigint,date,date),
  public.atualizar_classificacao_skus(text),
  public.atualizar_descricao_sku_parametros(text),
  public.atualizar_estados_eventos_comerciais(),
  public.atualizar_parametros_numericos_skus(text,uuid),
  public.ciclo_oportunidade_do_dia(text,date),
  public.classificar_sayerlack_grupo_default(),
  public.detectar_outliers_empresa(text),
  public.expandir_promocao_item(bigint,numeric),
  public.fin_refresh_analise_dimensoes(),
  public.gerar_pedidos_oportunidade_ciclo(text,date,text[]),
  public.gerar_pedidos_sugeridos_ciclo(text,date),
  public.marcar_alerta_notificado(bigint,boolean,text),
  public.preencher_parametros_faltantes_skus(text),
  public.processar_alertas_pendentes_notificacao(text),
  public.registrar_aumento_via_vision(text,text,text,date,date,jsonb,text,text,text,text,timestamp with time zone,numeric,text,text),
  public.registrar_polling_resultado(bigint,integer,integer,integer,integer,integer,integer,text,text,jsonb),
  public.registrar_substituicao_sku(text,text,text,text,text,text),
  public.rodar_bateria_simulacao(text,integer),
  public.simular_formula_estoque(text,text,text,integer),
  public.validar_sku_para_aplicacao(text,text)
TO authenticated, service_role;

DO $post$
DECLARE
  v_ruins text;
BEGIN
  SELECT string_agg(f || ' [' || papel || ']', ', ' ORDER BY f, papel)
    INTO v_ruins
    FROM unnest(ARRAY[
    'public.aplicar_promocoes_no_ciclo(text,date)',
    'public.atualizar_campanha_datas_corte(bigint,date,date)',
    'public.atualizar_classificacao_skus(text)',
    'public.atualizar_descricao_sku_parametros(text)',
    'public.atualizar_estados_eventos_comerciais()',
    'public.atualizar_parametros_numericos_skus(text,uuid)',
    'public.ciclo_oportunidade_do_dia(text,date)',
    'public.classificar_sayerlack_grupo_default()',
    'public.detectar_outliers_empresa(text)',
    'public.expandir_promocao_item(bigint,numeric)',
    'public.fin_refresh_analise_dimensoes()',
    'public.gerar_pedidos_oportunidade_ciclo(text,date,text[])',
    'public.gerar_pedidos_sugeridos_ciclo(text,date)',
    'public.marcar_alerta_notificado(bigint,boolean,text)',
    'public.preencher_parametros_faltantes_skus(text)',
    'public.processar_alertas_pendentes_notificacao(text)',
    'public.registrar_aumento_via_vision(text,text,text,date,date,jsonb,text,text,text,text,timestamp with time zone,numeric,text,text)',
    'public.registrar_polling_resultado(bigint,integer,integer,integer,integer,integer,integer,text,text,jsonb)',
    'public.registrar_substituicao_sku(text,text,text,text,text,text)',
    'public.rodar_bateria_simulacao(text,integer)',
    'public.simular_formula_estoque(text,text,text,integer)',
    'public.validar_sku_para_aplicacao(text,text)'
    ]) AS f
   CROSS JOIN (VALUES ('anon', false), ('authenticated', true), ('service_role', true)) AS e(papel, deve)
   WHERE has_function_privilege(papel, f::regprocedure, 'EXECUTE') IS DISTINCT FROM deve;

  IF v_ruins IS NOT NULL THEN
    RAISE EXCEPTION 'POS: permissao diferente da esperada em: %', v_ruins;
  END IF;
END
$post$;
