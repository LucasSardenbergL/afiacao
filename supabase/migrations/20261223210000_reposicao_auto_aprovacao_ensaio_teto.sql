-- ============================================================================
-- Autoaprovação de compras com teto: ENSAIO, só registra (2026-12-23)
-- ============================================================================
-- Decisão do founder (2026-12-23): antes de qualquer compra automática, registrar por ~3 semanas o que a regra
-- aprovaria com teto de R$ 3 mil e comparar com o que ele comprou de fato.
--
-- NÃO aprova, não dispara, não escreve em pedido nenhum. reposicao_alerta_pedido_minimo_tick e a chave
-- reposicao_auto_aprovacao_ativa ficam como estão. A régua de elegibilidade é a MESMA do piloto
-- (reposicao_pedido_auto_aprovavel, chamada com piso 0) mais as guardas do tick (WP, zumbi, suspensão).
--
-- O pedido pendente é apagado e recriado a cada rodada (outro id): pedido_id é só rastro, sem FK, e a foto fica AQUI,
-- por SKU. Registra o que a regra aprovaria em QUALQUER valor e marca o que cabe no teto: o teto pode ser relido depois.
-- Desligar: company_config.reposicao_auto_aprovacao_ensaio_ativo = 'false'.
-- Transação é do `bun run db:aplicar`.

-- Denominador: uma linha por grupo e ciclo, inclusive quando a regra recusa.
CREATE TABLE IF NOT EXISTS public.reposicao_auto_aprovacao_ensaio (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  empresa text NOT NULL,
  fornecedor_nome text NOT NULL,
  grupo_codigo text NOT NULL DEFAULT '',
  data_ciclo date NOT NULL,
  primeira_avaliacao_em timestamptz NOT NULL DEFAULT now(),
  ultima_avaliacao_em timestamptz NOT NULL DEFAULT now(),
  avaliacoes integer NOT NULL DEFAULT 1,
  aprovaria integer NOT NULL DEFAULT 0,
  ultimo_motivo text,
  menor_valor numeric,
  maior_valor numeric,
  CONSTRAINT reposicao_auto_aprovacao_ensaio_uk UNIQUE (empresa, fornecedor_nome, grupo_codigo, data_ciclo)
);
COMMENT ON TABLE public.reposicao_auto_aprovacao_ensaio IS
  'Ensaio da autoaprovação de compras: avaliações por grupo e ciclo (denominador). Só registra, nunca aprova.';

-- O que a regra aprovaria, por SKU.
CREATE TABLE IF NOT EXISTS public.reposicao_auto_aprovacao_ensaio_item (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  aprovaria_em timestamptz NOT NULL DEFAULT now(),
  empresa text NOT NULL,
  fornecedor_nome text NOT NULL,
  grupo_codigo text NOT NULL DEFAULT '',
  data_ciclo date NOT NULL,
  pedido_id bigint NOT NULL,
  pedido_valor numeric NOT NULL CHECK (pedido_valor > 0),
  mediana numeric,
  teto numeric NOT NULL CHECK (teto > 0),
  dentro_do_teto boolean GENERATED ALWAYS AS (pedido_valor <= teto) STORED,
  sku text NOT NULL,
  descricao text,
  qtde numeric NOT NULL CHECK (qtde > 0),
  preco numeric NOT NULL CHECK (preco > 0)
);
CREATE INDEX IF NOT EXISTS idx_reposicao_auto_aprovacao_ensaio_item_sku
  ON public.reposicao_auto_aprovacao_ensaio_item (empresa, fornecedor_nome, sku, aprovaria_em);
COMMENT ON TABLE public.reposicao_auto_aprovacao_ensaio_item IS
  'Ensaio da autoaprovação de compras: itens que a regra APROVARIA, sem aprovar nada. Resultado em v_reposicao_auto_aprovacao_ensaio.';

ALTER TABLE public.reposicao_auto_aprovacao_ensaio ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reposicao_auto_aprovacao_ensaio_item ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reposicao_auto_aprovacao_ensaio, public.reposicao_auto_aprovacao_ensaio_item FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.reposicao_auto_aprovacao_ensaio, public.reposicao_auto_aprovacao_ensaio_item TO authenticated;
DROP POLICY IF EXISTS reposicao_auto_aprovacao_ensaio_sel ON public.reposicao_auto_aprovacao_ensaio;
CREATE POLICY reposicao_auto_aprovacao_ensaio_sel ON public.reposicao_auto_aprovacao_ensaio
  FOR SELECT TO authenticated USING ((SELECT private.cap_compras_ler((SELECT auth.uid()))));
DROP POLICY IF EXISTS reposicao_auto_aprovacao_ensaio_item_sel ON public.reposicao_auto_aprovacao_ensaio_item;
CREATE POLICY reposicao_auto_aprovacao_ensaio_item_sel ON public.reposicao_auto_aprovacao_ensaio_item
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
 SET lock_timeout TO '1s'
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
    -- Um item sem preço válido deixa v_valor NULL (ausente, nunca zero).
    SELECT CASE WHEN bool_and(COALESCE(i.preco_unitario > 0 AND i.preco_unitario < 'Infinity'::numeric
                                   AND i.qtde_final > 0 AND i.qtde_final < 'Infinity'::numeric, false))
                THEN sum(i.qtde_final * i.preco_unitario) END
      INTO v_valor
      FROM public.pedido_compra_item i WHERE i.pedido_id = r.pedido_id;

    v_motivo := CASE
      WHEN v_suspenso THEN 'suspenso: vigia acusa problema em reposição'
      WHEN r.pendentes > 1 THEN 'mais de um pedido pendente no grupo'
      WHEN v_valor IS NULL THEN 'item com preço/qtde inválido'
      WHEN EXISTS (SELECT 1 FROM public.pedido_compra_item w
                    WHERE w.pedido_id = r.pedido_id AND w.politica_wp_id IS NOT NULL) THEN 'item decidido pela política WP'
    END;
    IF v_motivo IS NULL THEN
      -- A régua trava a linha do pedido (FOR UPDATE). O ensaio não vai aprovar, então desfaz a subtransação para SOLTAR a
      -- trava na hora: aprovação humana e geração nunca esperam por ele. A variável sobrevive ao rollback.
      BEGIN
        v_elig := public.reposicao_pedido_auto_aprovavel(r.pedido_id, 0, v_delta, v_cooldown);
        RAISE EXCEPTION 'solta a trava' USING ERRCODE = 'ZR900';
      EXCEPTION
        WHEN SQLSTATE 'ZR900' THEN NULL;
        WHEN lock_not_available OR deadlock_detected THEN
          v_motivo := 'pedido em uso por outra operação';
      END;
      IF v_motivo IS NULL AND NOT COALESCE((v_elig->>'elegivel')::boolean, false) THEN
        v_motivo := COALESCE(v_elig->>'motivo', 'regra não respondeu');
      END IF;
    END IF;

    IF v_motivo IS NULL THEN
      -- Só o SKU que ainda não está numa aprovação simulada em aberto (7 dias, enquanto a compra real não a cobrir): no real, o
      -- primeiro pedido já estaria a caminho e o motor não pediria de novo. Dentro e fora do teto são ensaios separados,
      -- senão um pedido grande esconderia o pequeno que cabe no teto.
      INSERT INTO public.reposicao_auto_aprovacao_ensaio_item
        (empresa, fornecedor_nome, grupo_codigo, data_ciclo, pedido_id, pedido_valor, mediana, teto, sku, descricao, qtde, preco)
      SELECT r.empresa, r.fornecedor_nome, r.grupo, r.ciclo, r.pedido_id, v_valor, (v_elig->>'valor_anterior')::numeric, v_teto,
             i.sku_codigo_omie, max(i.sku_descricao), sum(i.qtde_final), sum(i.qtde_final * i.preco_unitario) / sum(i.qtde_final)
        FROM public.pedido_compra_item i
       WHERE i.pedido_id = r.pedido_id
         AND NOT EXISTS (
           SELECT 1 FROM public.reposicao_auto_aprovacao_ensaio_item a
            WHERE a.empresa = r.empresa AND a.fornecedor_nome = r.fornecedor_nome AND a.sku = i.sku_codigo_omie
              AND a.dentro_do_teto = (v_valor <= v_teto) AND a.aprovaria_em > now() - interval '7 days'
              AND a.qtde > (
                SELECT COALESCE(sum(ci.qtde_final), 0)
                  FROM public.pedido_compra_sugerido c JOIN public.pedido_compra_item ci ON ci.pedido_id = c.id
                 WHERE c.empresa = a.empresa AND c.fornecedor_nome = a.fornecedor_nome AND ci.sku_codigo_omie = a.sku
                   AND c.status IN ('disparado', 'concluido_recebido') AND c.cancelamento_pos_disparo_em IS NULL
                   AND c.aprovado_em >= a.aprovaria_em))
       GROUP BY i.sku_codigo_omie;
      IF v_valor > v_teto THEN
        v_motivo := 'a regra aprovaria, acima do teto';
      END IF;
    END IF;

    INSERT INTO public.reposicao_auto_aprovacao_ensaio AS e
      (empresa, fornecedor_nome, grupo_codigo, data_ciclo, aprovaria, ultimo_motivo, menor_valor, maior_valor)
    VALUES (r.empresa, r.fornecedor_nome, r.grupo, r.ciclo, (v_motivo IS NULL)::int, v_motivo, v_valor, v_valor)
    ON CONFLICT (empresa, fornecedor_nome, grupo_codigo, data_ciclo) DO UPDATE
      SET ultima_avaliacao_em = now(),
          avaliacoes = e.avaliacoes + 1,
          aprovaria = e.aprovaria + EXCLUDED.aprovaria,
          ultimo_motivo = EXCLUDED.ultimo_motivo,
          menor_valor = LEAST(e.menor_valor, EXCLUDED.menor_valor),
          maior_valor = GREATEST(e.maior_valor, EXCLUDED.maior_valor);
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END $function$;
REVOKE ALL ON FUNCTION public.reposicao_auto_aprovacao_ensaio_tick() FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.reposicao_auto_aprovacao_ensaio_tick() IS
  'Ensaio da autoaprovação com teto: avalia os pedidos pendentes e REGISTRA. Nunca escreve em pedido. Cron reposicao-auto-aprovacao-ensaio.';

-- Resultado por item: o que a regra aprovaria × a QUANTIDADE comprada do mesmo SKU nos 7 dias seguintes.
-- Compra importada do portal fica à parte: o aprovado_em dela é a hora da IMPORTAÇÃO. A compra pode ter sido feita antes da
-- aprovação simulada, e aí a regra compraria em dobro. Não conta como acerto: é para conferir.
CREATE OR REPLACE VIEW public.v_reposicao_auto_aprovacao_ensaio WITH (security_invoker = on) AS
WITH m AS (
  SELECT a.*, now() >= a.aprovaria_em + interval '7 days' AS janela_fechada,
         LEAST(c.app, a.qtde) AS qtde_app, LEAST(c.portal, a.qtde - LEAST(c.app, a.qtde)) AS qtde_portal
    FROM public.reposicao_auto_aprovacao_ensaio_item a
   CROSS JOIN LATERAL (
     SELECT COALESCE(sum(i.qtde_final) FILTER (WHERE p.importado_portal_em IS NULL), 0) AS app,
            COALESCE(sum(i.qtde_final) FILTER (WHERE p.importado_portal_em IS NOT NULL), 0) AS portal
       FROM public.pedido_compra_sugerido p JOIN public.pedido_compra_item i ON i.pedido_id = p.id
      WHERE p.empresa = a.empresa AND p.fornecedor_nome = a.fornecedor_nome AND i.sku_codigo_omie = a.sku
        AND p.status IN ('disparado', 'concluido_recebido') AND p.cancelamento_pos_disparo_em IS NULL
        AND p.aprovado_em >= a.aprovaria_em AND p.aprovado_em < a.aprovaria_em + interval '7 days') c
)
SELECT m.id, m.aprovaria_em, m.data_ciclo, m.fornecedor_nome, m.grupo_codigo, m.pedido_id, m.pedido_valor, m.teto,
       m.dentro_do_teto, m.sku, m.descricao, m.qtde, m.preco, m.qtde * m.preco AS valor,
       m.qtde_app, m.qtde_portal, m.qtde_app * m.preco AS valor_comprado_app, m.qtde_portal * m.preco AS valor_conferir_portal,
       (m.qtde - m.qtde_app - m.qtde_portal) * m.preco AS valor_nao_comprado, m.janela_fechada,
       CASE WHEN m.qtde_app = m.qtde THEN 'comprou'
            WHEN NOT m.janela_fechada THEN 'em aberto'
            WHEN m.qtde_portal > 0 THEN 'conferir: comprado no portal'
            WHEN m.qtde_app > 0 THEN 'comprou em parte'
            ELSE 'não comprou' END AS desfecho
  FROM m;
REVOKE ALL ON public.v_reposicao_auto_aprovacao_ensaio FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.v_reposicao_auto_aprovacao_ensaio TO authenticated;

-- A geração roda aos :15; aos :20 e :50 o ensaio vê o pedido recém-criado.
SELECT cron.schedule('reposicao-auto-aprovacao-ensaio', '20,50 * * * *',
  $cron$SELECT public.reposicao_auto_aprovacao_ensaio_tick()$cron$);

DO $post$
DECLARE v_fn oid := to_regprocedure('public.reposicao_auto_aprovacao_ensaio_tick()');
BEGIN
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['public.reposicao_auto_aprovacao_ensaio', 'public.reposicao_auto_aprovacao_ensaio_item']::regclass[]) t(o)
              WHERE NOT (SELECT relrowsecurity FROM pg_class WHERE oid = t.o) OR has_table_privilege('anon', t.o, 'SELECT')
                 OR has_table_privilege('authenticated', t.o, 'INSERT,UPDATE,DELETE,TRUNCATE')) THEN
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
