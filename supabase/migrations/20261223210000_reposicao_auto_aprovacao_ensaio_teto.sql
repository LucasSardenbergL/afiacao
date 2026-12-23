-- ============================================================================
-- Autoaprovação de compras com teto: ENSAIO, só registra (2026-12-23)
-- ============================================================================
-- Decisão do founder (2026-12-23): antes de qualquer compra automática, registrar por ~3 semanas o que a regra
-- aprovaria com teto de R$ 3 mil e comparar com o que ele comprou de fato.
--
-- NÃO aprova, não dispara, não escreve em pedido nenhum. reposicao_alerta_pedido_minimo_tick e a chave
-- reposicao_auto_aprovacao_ativa ficam como estão. A régua de elegibilidade é a MESMA do piloto
-- (reposicao_pedido_auto_aprovavel, chamada com piso 0) mais as guardas do tick (WP, zumbi, suspensão) e o teto.
--
-- O pedido pendente é apagado e recriado a cada rodada (outro id): a chave é (empresa, fornecedor, grupo, ciclo), a
-- foto dos itens fica AQUI e pedido_id é só rastro, sem FK.
-- Desligar: company_config.reposicao_auto_aprovacao_ensaio_ativo = 'false'.
-- Transação é do `bun run db:aplicar`.

CREATE TABLE IF NOT EXISTS public.reposicao_auto_aprovacao_ensaio (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  empresa text NOT NULL,
  fornecedor_nome text NOT NULL,
  grupo_codigo text NOT NULL DEFAULT '',
  data_ciclo date NOT NULL,
  primeira_avaliacao_em timestamptz NOT NULL DEFAULT now(),
  ultima_avaliacao_em timestamptz NOT NULL DEFAULT now(),
  avaliacoes integer NOT NULL DEFAULT 1,
  ultimo_motivo text,
  aprovaria_em timestamptz,
  aprovaria_pedido_id bigint,
  aprovaria_valor numeric,
  aprovaria_mediana numeric,
  aprovaria_teto numeric,
  aprovaria_itens jsonb,
  CONSTRAINT reposicao_auto_aprovacao_ensaio_uk UNIQUE (empresa, fornecedor_nome, grupo_codigo, data_ciclo),
  CONSTRAINT reposicao_auto_aprovacao_ensaio_foto_ck CHECK (
    (aprovaria_em IS NULL AND aprovaria_valor IS NULL AND aprovaria_itens IS NULL)
    OR (aprovaria_em IS NOT NULL AND aprovaria_valor > 0 AND aprovaria_teto > 0 AND aprovaria_itens IS NOT NULL
        AND jsonb_typeof(aprovaria_itens) = 'array'))
);
COMMENT ON TABLE public.reposicao_auto_aprovacao_ensaio IS
  'Ensaio da autoaprovação de compras com teto: o que a regra APROVARIA, sem aprovar nada. Resultado em v_reposicao_auto_aprovacao_ensaio.';

ALTER TABLE public.reposicao_auto_aprovacao_ensaio ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reposicao_auto_aprovacao_ensaio FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.reposicao_auto_aprovacao_ensaio TO authenticated;
DROP POLICY IF EXISTS reposicao_auto_aprovacao_ensaio_sel ON public.reposicao_auto_aprovacao_ensaio;
CREATE POLICY reposicao_auto_aprovacao_ensaio_sel ON public.reposicao_auto_aprovacao_ensaio
  FOR SELECT TO authenticated USING ((SELECT private.cap_compras_ler((SELECT auth.uid()))));

INSERT INTO public.company_config (key, value) VALUES
  ('reposicao_auto_aprovacao_ensaio_ativo', 'true'),
  ('reposicao_auto_aprovacao_ensaio_teto', '3000')
ON CONFLICT (key) DO NOTHING;

CREATE OR REPLACE FUNCTION public.reposicao_auto_aprovacao_ensaio_tick()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET lock_timeout TO '3s'
AS $function$
DECLARE
  c_num CONSTANT text := '^[0-9]+(\.[0-9]+)?$';
  v_cfg jsonb;
  v_fornecedor text;
  v_teto numeric;
  v_delta numeric;
  v_cooldown numeric;
  v_suspenso boolean;
  v_valor numeric;
  v_motivo text;
  v_elig jsonb;
  v_itens jsonb;
  v_n integer := 0;
  r record;
BEGIN
  SELECT jsonb_object_agg(key, value) INTO v_cfg FROM public.company_config
   WHERE key IN ('reposicao_auto_aprovacao_ensaio_ativo', 'reposicao_auto_aprovacao_ensaio_teto',
                 'reposicao_alerta_pedido_fornecedor_ilike', 'reposicao_auto_aprovacao_delta_max',
                 'reposicao_auto_aprovacao_cooldown_falha_horas');
  IF COALESCE(v_cfg->>'reposicao_auto_aprovacao_ensaio_ativo', '') <> 'true' THEN
    RETURN 0;
  END IF;

  v_fornecedor := NULLIF(btrim(v_cfg->>'reposicao_alerta_pedido_fornecedor_ilike'), '');
  IF v_cfg->>'reposicao_auto_aprovacao_ensaio_teto' ~ c_num THEN
    v_teto := (v_cfg->>'reposicao_auto_aprovacao_ensaio_teto')::numeric;
  END IF;
  IF v_cfg->>'reposicao_auto_aprovacao_delta_max' ~ c_num THEN
    v_delta := (v_cfg->>'reposicao_auto_aprovacao_delta_max')::numeric;
  END IF;
  IF v_cfg->>'reposicao_auto_aprovacao_cooldown_falha_horas' ~ c_num THEN
    v_cooldown := (v_cfg->>'reposicao_auto_aprovacao_cooldown_falha_horas')::numeric;
  END IF;
  -- Ligado com parâmetro inválido GRITA (cron vermelho): voltar 0 calado viraria "a regra não aprovaria nada".
  -- Mesmas faixas do tick real: delta em (0, 0.30], cooldown >= 1.
  IF v_fornecedor IS NULL OR v_teto IS NULL OR v_teto <= 0
     OR v_delta IS NULL OR v_delta <= 0 OR v_delta > 0.30 OR v_cooldown IS NULL OR v_cooldown < 1 THEN
    RAISE EXCEPTION 'ensaio da autoaprovação ligado com configuração inválida (fornecedor=%, teto=%, delta=%, cooldown=%)',
      v_fornecedor, v_teto, v_delta, v_cooldown USING ERRCODE = '22023';
  END IF;

  -- Mesma suspensão do tick real: com o vigia acusando problema no domínio, a autonomia não rodaria.
  v_suspenso := EXISTS (
    SELECT 1 FROM public.fin_alertas fa
     WHERE fa.dismissed_at IS NULL
       AND fa.tipo IN ('data_health_reposicao_disparo', 'data_health_reposicao_portal_pipeline',
                       'data_health_reposicao_portal_humano', 'data_health_reposicao_sugestoes'));

  FOR r IN
    SELECT p.empresa, p.fornecedor_nome, COALESCE(p.grupo_codigo, '') AS grupo, max(p.data_ciclo) AS ciclo,
           max(p.id) AS pedido_id, count(*) AS pendentes
      FROM public.pedido_compra_sugerido p
     WHERE p.status = 'pendente_aprovacao' AND p.empresa = 'OBEN' AND p.fornecedor_nome ILIKE v_fornecedor
     GROUP BY 1, 2, 3
  LOOP
    v_elig := NULL;
    v_itens := NULL;
    -- Soma e foto saem da MESMA leitura; um item sem preço válido deixa v_valor NULL (ausente, nunca zero).
    SELECT CASE WHEN bool_and(COALESCE(i.preco_unitario > 0 AND i.preco_unitario < 'Infinity'::numeric
                                   AND i.qtde_final > 0 AND i.qtde_final < 'Infinity'::numeric, false))
                THEN sum(i.qtde_final * i.preco_unitario) END,
           jsonb_agg(jsonb_build_object('sku', i.sku_codigo_omie, 'descricao', i.sku_descricao,
                                        'qtde', i.qtde_final, 'preco', i.preco_unitario) ORDER BY i.id)
      INTO v_valor, v_itens
      FROM public.pedido_compra_item i WHERE i.pedido_id = r.pedido_id;

    v_motivo := CASE
      WHEN v_suspenso THEN 'suspenso: vigia acusa problema em reposição'
      WHEN r.pendentes > 1 THEN 'mais de um pedido pendente no grupo'
      WHEN v_valor IS NULL THEN 'item com preço/qtde inválido'
      WHEN v_valor > v_teto THEN 'acima do teto'
      WHEN EXISTS (SELECT 1 FROM public.pedido_compra_item w
                    WHERE w.pedido_id = r.pedido_id AND w.politica_wp_id IS NOT NULL) THEN 'item decidido pela política WP'
    END;
    IF v_motivo IS NULL THEN
      v_elig := public.reposicao_pedido_auto_aprovavel(r.pedido_id, 0, v_delta, v_cooldown);
      IF NOT COALESCE((v_elig->>'elegivel')::boolean, false) THEN
        v_motivo := COALESCE(v_elig->>'motivo', 'regra não respondeu');
      END IF;
    END IF;

    INSERT INTO public.reposicao_auto_aprovacao_ensaio AS e
      (empresa, fornecedor_nome, grupo_codigo, data_ciclo, ultimo_motivo,
       aprovaria_em, aprovaria_pedido_id, aprovaria_valor, aprovaria_mediana, aprovaria_teto, aprovaria_itens)
    VALUES (r.empresa, r.fornecedor_nome, r.grupo, r.ciclo, v_motivo,
       CASE WHEN v_motivo IS NULL THEN now() END,
       CASE WHEN v_motivo IS NULL THEN r.pedido_id END,
       CASE WHEN v_motivo IS NULL THEN v_valor END,
       CASE WHEN v_motivo IS NULL THEN (v_elig->>'valor_anterior')::numeric END,
       CASE WHEN v_motivo IS NULL THEN v_teto END,
       CASE WHEN v_motivo IS NULL THEN v_itens END)
    ON CONFLICT (empresa, fornecedor_nome, grupo_codigo, data_ciclo) DO UPDATE
      SET ultima_avaliacao_em = now(),
          avaliacoes = e.avaliacoes + 1,
          ultimo_motivo = EXCLUDED.ultimo_motivo,
          -- a PRIMEIRA aprovação do dia congela: é nela que o tick real teria comprado
          aprovaria_em        = CASE WHEN e.aprovaria_em IS NULL THEN EXCLUDED.aprovaria_em        ELSE e.aprovaria_em END,
          aprovaria_pedido_id = CASE WHEN e.aprovaria_em IS NULL THEN EXCLUDED.aprovaria_pedido_id ELSE e.aprovaria_pedido_id END,
          aprovaria_valor     = CASE WHEN e.aprovaria_em IS NULL THEN EXCLUDED.aprovaria_valor     ELSE e.aprovaria_valor END,
          aprovaria_mediana   = CASE WHEN e.aprovaria_em IS NULL THEN EXCLUDED.aprovaria_mediana   ELSE e.aprovaria_mediana END,
          aprovaria_teto      = CASE WHEN e.aprovaria_em IS NULL THEN EXCLUDED.aprovaria_teto      ELSE e.aprovaria_teto END,
          aprovaria_itens     = CASE WHEN e.aprovaria_em IS NULL THEN EXCLUDED.aprovaria_itens     ELSE e.aprovaria_itens END;
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END $function$;
REVOKE ALL ON FUNCTION public.reposicao_auto_aprovacao_ensaio_tick() FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.reposicao_auto_aprovacao_ensaio_tick() IS
  'Ensaio da autoaprovação com teto: avalia os pedidos pendentes e REGISTRA. Nunca escreve em pedido. Cron reposicao-auto-aprovacao-ensaio.';

-- Resultado: o que a regra aprovaria × o que foi comprado dos MESMOS SKUs, nos 7 dias seguintes.
-- `repetida`: a necessidade já estava numa aprovação simulada anterior ainda sem compra. No real o primeiro pedido já
-- estaria a caminho e o motor não pediria de novo; somar as repetidas contaria a mesma compra várias vezes.
CREATE OR REPLACE VIEW public.v_reposicao_auto_aprovacao_ensaio WITH (security_invoker = on) AS
WITH a AS (
  SELECT e.*, ARRAY(SELECT DISTINCT x->>'sku' FROM jsonb_array_elements(e.aprovaria_itens) x) AS skus
    FROM public.reposicao_auto_aprovacao_ensaio e WHERE e.aprovaria_em IS NOT NULL
), compra AS (
  SELECT p.empresa, p.fornecedor_nome, p.aprovado_em, i.sku_codigo_omie AS sku, i.qtde_final * i.preco_unitario AS valor
    FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id
   WHERE p.status IN ('disparado', 'concluido_recebido') AND p.aprovado_em IS NOT NULL AND p.cancelamento_pos_disparo_em IS NULL
), m AS (
  SELECT a.*, cardinality(a.skus) AS n_skus, c.n AS n_comprados, c.quando, c.valor AS comprado,
         now() >= a.aprovaria_em + interval '7 days' AS fechada
    FROM a CROSS JOIN LATERAL (
      SELECT count(DISTINCT k.sku) AS n, min(k.aprovado_em) AS quando, sum(k.valor) AS valor
        FROM compra k
       WHERE k.empresa = a.empresa AND k.fornecedor_nome = a.fornecedor_nome AND k.sku = ANY (a.skus)
         AND k.aprovado_em >= a.aprovaria_em AND k.aprovado_em < a.aprovaria_em + interval '7 days') c
)
SELECT m.id, m.data_ciclo, m.fornecedor_nome, m.grupo_codigo, m.aprovaria_em, m.aprovaria_valor, m.aprovaria_mediana,
       m.aprovaria_teto, m.n_skus AS skus, m.n_comprados AS skus_comprados_7d, m.quando AS primeira_compra_em,
       m.comprado AS valor_comprado_7d, m.fechada AS janela_fechada,
       CASE WHEN m.n_comprados = m.n_skus THEN 'comprou'
            WHEN NOT m.fechada THEN 'em aberto'
            WHEN m.n_comprados > 0 THEN 'comprou em parte'
            ELSE 'não comprou' END AS desfecho,
       EXISTS (SELECT 1 FROM m ant
                WHERE ant.empresa = m.empresa AND ant.fornecedor_nome = m.fornecedor_nome AND ant.grupo_codigo = m.grupo_codigo
                  AND ant.aprovaria_em < m.aprovaria_em AND ant.aprovaria_em > m.aprovaria_em - interval '7 days'
                  AND ant.skus && m.skus AND (ant.quando IS NULL OR ant.quando >= m.aprovaria_em)) AS repetida
  FROM m;
REVOKE ALL ON public.v_reposicao_auto_aprovacao_ensaio FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.v_reposicao_auto_aprovacao_ensaio TO authenticated;

-- A geração roda aos :15; aos :20 e :50 o ensaio vê o pedido recém-criado.
SELECT cron.schedule('reposicao-auto-aprovacao-ensaio', '20,50 * * * *',
  $cron$SELECT public.reposicao_auto_aprovacao_ensaio_tick()$cron$);

DO $post$
DECLARE v_fn oid := to_regprocedure('public.reposicao_auto_aprovacao_ensaio_tick()');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = 'public.reposicao_auto_aprovacao_ensaio'::regclass AND relrowsecurity)
     OR has_table_privilege('anon', 'public.reposicao_auto_aprovacao_ensaio', 'SELECT')
     OR has_table_privilege('authenticated', 'public.reposicao_auto_aprovacao_ensaio', 'INSERT,UPDATE,DELETE,TRUNCATE') THEN
    RAISE EXCEPTION 'A1 FALHOU: tabela do ensaio sem RLS ou com grant a mais';
  END IF;
  IF v_fn IS NULL OR has_function_privilege('anon', v_fn, 'EXECUTE') OR has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'A2 FALHOU: tick do ensaio ausente ou executável pelo navegador';
  END IF;
  IF (SELECT prosrc FROM pg_proc WHERE oid = v_fn) ~* '(update|delete\s+from|insert\s+into)\s+public\.pedido_compra' THEN
    RAISE EXCEPTION 'A3 FALHOU: o ensaio escreve em pedido';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = 'public.v_reposicao_auto_aprovacao_ensaio'::regclass
                  AND 'security_invoker=on' = ANY (reloptions)) THEN
    RAISE EXCEPTION 'A4 FALHOU: view sem security_invoker';
  END IF;
  IF (SELECT count(*) FROM cron.job WHERE jobname = 'reposicao-auto-aprovacao-ensaio' AND active) <> 1 THEN
    RAISE EXCEPTION 'A5 FALHOU: cron do ensaio ausente ou inativo';
  END IF;
  IF EXISTS (SELECT 1 FROM public.company_config WHERE key = 'reposicao_auto_aprovacao_ativa' AND value = 'true') THEN
    RAISE EXCEPTION 'A6 FALHOU: a autoaprovação REAL está ligada; o ensaio pressupõe desligada';
  END IF;
END $post$;
