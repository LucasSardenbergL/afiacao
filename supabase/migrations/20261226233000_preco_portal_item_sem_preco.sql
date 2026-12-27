-- Item da Sayerlack SEM PREÇO em pedido sugerido recebe o preço lido no portal, na condição de pagamento que o portal
-- já traz ao abrir o pedido.
--
-- Causa: o motor tira o preço do custo médio do Omie, senão da média das compras recebidas. Item nunca comprado não
-- tem nenhum dos dois e nasce NULL. A captura do portal só consultava os itens de grupo de embalagem.
--
-- Desenho:
--   · reposicao_sem_preco_portal_alvo  → UMA regra de quem pode ser buscado, com o motivo de quem não pode;
--   · reposicao_sem_preco_portal_skus  → o que a edge consulta (e o que o cron olha antes de chamar a edge);
--   · reposicao_aplicar_preco_portal   → leva o preço lido ao item. Só toca item com preço NULL;
--   · gatilho no INSERT de item        → o motor apaga e refaz os pedidos várias vezes ao dia: o preço já lido volta sozinho.
-- O motor NÃO muda. Item de grupo de embalagem fica fora: preço dele decide a troca de embalagem (captura mensal).
--
-- Preço do item = lido no portal (sem IPI, por embalagem do portal) × fator_conversao × (1 + IPI do NCM), porque
-- preco_unitario é custo COM IPI por unidade do Omie. Falta de IPI, fator ou condição = continua NULL, com motivo.
--
-- Ordem de deploy: esta migration → edge → ligar reposicao_preco_portal_automatico = 'true'. Nasce 'false' porque a edge
-- anterior não conhece o modo 'sem_preco' e o trataria como captura completa.

BEGIN;
SET LOCAL lock_timeout = '10s';

-- ── Rastro ───────────────────────────────────────────────────────────────────────────────────────────────────────
ALTER TABLE public.sku_preco_fornecedor_capturado
  ADD COLUMN IF NOT EXISTS condicao_portal text,
  ADD COLUMN IF NOT EXISTS sku_portal text;
COMMENT ON COLUMN public.sku_preco_fornecedor_capturado.condicao_portal IS
  'Condição de pagamento que estava selecionada no portal quando o preço foi lido (o preço de tabela muda com ela). NULL = não lida.';
COMMENT ON COLUMN public.sku_preco_fornecedor_capturado.sku_portal IS 'Código do portal consultado nesta leitura.';

ALTER TABLE public.sku_preco_captura_run_item ADD COLUMN IF NOT EXISTS condicao_portal text;

ALTER TABLE public.sku_preco_captura_run ADD COLUMN IF NOT EXISTS alvo_skus_portal text[];
COMMENT ON COLUMN public.sku_preco_captura_run.alvo_skus_portal IS
  'Códigos que esta rodada ia abrir no portal, gravados ANTES de abrir: é a prova de que uma linha esquecida no rascunho é nossa.';
ALTER TABLE public.sku_preco_captura_run DROP CONSTRAINT IF EXISTS sku_preco_captura_run_modo_check;
ALTER TABLE public.sku_preco_captura_run
  ADD CONSTRAINT sku_preco_captura_run_modo_check CHECK (modo = ANY (ARRAY['spike'::text, 'full'::text, 'sem_preco'::text]));

ALTER TABLE public.pedido_compra_item
  ADD COLUMN IF NOT EXISTS preco_portal_captura_id bigint,
  ADD COLUMN IF NOT EXISTS preco_portal_unitario numeric,
  ADD COLUMN IF NOT EXISTS preco_portal_lido_em timestamptz,
  ADD COLUMN IF NOT EXISTS preco_portal_condicao text,
  ADD COLUMN IF NOT EXISTS preco_portal_motivo text;
COMMENT ON COLUMN public.pedido_compra_item.preco_portal_unitario IS
  'Preço que reposicao_aplicar_preco_portal pôs neste item. Igual a preco_unitario = o preço ainda é o do portal; diferente = alguém ou o envio trocou depois.';
COMMENT ON COLUMN public.pedido_compra_item.preco_portal_motivo IS
  'Por que o item segue sem preço apesar da busca no portal. NULL = tem preço, ou a busca não se aplica.';

-- ── Quem pode ser buscado ────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.reposicao_sem_preco_portal_alvo(p_pedido_ids bigint[] DEFAULT NULL)
RETURNS TABLE(item_id bigint, pedido_id bigint, sku_codigo_omie text, sku_portal text, fator numeric, aliquota_pct numeric, impedimento text)
LANGUAGE sql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT i.id, i.pedido_id, i.sku_codigo_omie, d.sku_portal, d.fator, a.aliquota_pct,
         CASE
           WHEN g.em_grupo THEN 'o preço deste item vem da captura mensal de embalagens'
           WHEN COALESCE(d.n, 0) = 0 THEN 'falta o código do portal deste item'
           WHEN d.n > 1 THEN 'há mais de um código do portal ativo para este item'
           -- UMA guarda de finitude: NaN e Infinity ordenam acima de todo número em numeric.
           WHEN d.fator IS NULL OR NOT (d.fator > 0 AND d.fator < 1e9) THEN 'fator de conversão do portal inválido'
           -- Item em litro ou quilo no Omie com fator 1: o preço da embalagem viraria preço do litro.
           WHEN upper(btrim(op.unidade)) IN ('L', 'ML', 'KG', 'G') AND d.fator = 1
             THEN 'falta o fator de conversão: o Omie conta em ' || upper(btrim(op.unidade)) || ' e o portal em embalagem'
           WHEN op.ncm IS NULL THEN 'produto sem NCM no Omie: não dá para somar o IPI'
           WHEN a.aliquota_pct IS NULL THEN 'falta a alíquota de IPI do NCM ' || op.ncm
         END
    FROM public.pedido_compra_item i
    JOIN public.pedido_compra_sugerido p ON p.id = i.pedido_id
    LEFT JOIN LATERAL (
      SELECT count(DISTINCT upper(btrim(x.sku_portal))) AS n, min(upper(btrim(x.sku_portal))) AS sku_portal,
             CASE WHEN count(DISTINCT x.fator_conversao) = 1 AND bool_and(x.fator_conversao IS NOT NULL)
                  THEN min(x.fator_conversao) END AS fator
        FROM public.sku_fornecedor_externo x
       WHERE x.empresa = p.empresa AND x.fornecedor_nome = p.fornecedor_nome AND x.sku_omie = i.sku_codigo_omie
         AND x.ativo AND btrim(COALESCE(x.sku_portal, '')) <> ''
    ) d ON true
    LEFT JOIN LATERAL (
      SELECT o.unidade, NULLIF(regexp_replace(COALESCE(o.ncm, ''), '[^0-9]', '', 'g'), '') AS ncm
        FROM public.omie_products o
       WHERE o.omie_codigo_produto::text = i.sku_codigo_omie AND o.account = lower(p.empresa)
       LIMIT 1
    ) op ON true
    LEFT JOIN public.ipi_aliquota_ncm a ON a.ncm = op.ncm
    CROSS JOIN LATERAL (
      SELECT EXISTS (SELECT 1 FROM public.sku_embalagem_equivalencia e
                      WHERE e.empresa = lower(p.empresa) AND e.ativo AND e.sku_codigo_omie::text = i.sku_codigo_omie) AS em_grupo
    ) g
   WHERE i.preco_unitario IS NULL
     AND p.status IN ('pendente_aprovacao', 'bloqueado_guardrail')
     AND public.reposicao_pedido_e_portal(p.empresa, p.fornecedor_nome)
     AND (p_pedido_ids IS NULL OR p.id = ANY (p_pedido_ids));
$function$;

-- Leitura que vale: feita pela captura, com a prova da conta fechada ('portal_capturado_ok'), com a condição registrada,
-- do MESMO código do portal, e de no máximo 7 dias. Prazo curto de propósito: a condição padrão do portal muda.
CREATE OR REPLACE FUNCTION public.reposicao_preco_portal_valido(p_sku text, p_sku_portal text)
RETURNS TABLE(id bigint, preco numeric, capturado_em timestamptz, condicao_portal text)
LANGUAGE sql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT c.id, c.preco, c.capturado_em, c.condicao_portal
    FROM public.sku_preco_fornecedor_capturado c
   WHERE c.empresa = 'oben' AND c.sku_codigo_omie = p_sku AND c.sku_portal = p_sku_portal
     AND c.status = 'ok' AND c.fonte = 'portal_capturado_ok' AND c.preco_tipo = 'liquido' AND c.moeda = 'BRL'
     AND btrim(COALESCE(c.condicao_portal, '')) <> ''
     AND c.preco > 0 AND c.preco < 1e9
     AND c.capturado_em >= now() - interval '7 days' AND c.capturado_em <= now() + interval '5 minutes'
   ORDER BY c.capturado_em DESC, c.id DESC
   LIMIT 1;
$function$;

-- O que a edge abre no portal. Automático não insiste: item tentado nas últimas 20 h espera o dia seguinte.
CREATE OR REPLACE FUNCTION public.reposicao_sem_preco_portal_skus(p_automatico boolean DEFAULT true)
RETURNS TABLE(sku_codigo_omie text, sku_portal text)
LANGUAGE sql
STABLE
SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT DISTINCT t.sku_codigo_omie, t.sku_portal
    FROM public.reposicao_sem_preco_portal_alvo() t
   WHERE t.impedimento IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.reposicao_preco_portal_valido(t.sku_codigo_omie, t.sku_portal))
     AND (NOT p_automatico OR NOT EXISTS (
           SELECT 1 FROM public.sku_preco_captura_run_item r
            WHERE r.empresa = 'oben' AND r.sku_codigo_omie = t.sku_codigo_omie AND r.sku_portal = t.sku_portal
              AND r.criado_em > now() - interval '20 hours'));
$function$;

-- ── Leva o preço ao item ─────────────────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.reposicao_aplicar_preco_portal(p_pedido_ids bigint[] DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_pedidos bigint[];
  v_com int := 0;
  v_sem int := 0;
BEGIN
  -- Trava o cabeçalho ANTES de ler os itens (a mesma ordem da aprovação e do salvar da tela): pedido que mudou de estado
  -- enquanto esperávamos sai da conta no alvo abaixo, que relê o status.
  SELECT array_agg(x.id) INTO v_pedidos FROM (
    SELECT p.id FROM public.pedido_compra_sugerido p
     WHERE p.id IN (SELECT t.pedido_id FROM public.reposicao_sem_preco_portal_alvo(p_pedido_ids) t)
     ORDER BY p.id FOR UPDATE) x;
  IF v_pedidos IS NULL THEN
    RETURN jsonb_build_object('com_preco', 0, 'sem_preco', 0);
  END IF;

  WITH lido AS (
    SELECT t.item_id, c.id AS captura_id, c.capturado_em, c.condicao_portal,
           round(c.preco * t.fator * (1 + t.aliquota_pct / 100), 6) AS preco
      FROM public.reposicao_sem_preco_portal_alvo(v_pedidos) t
      CROSS JOIN LATERAL public.reposicao_preco_portal_valido(t.sku_codigo_omie, t.sku_portal) c
     WHERE t.impedimento IS NULL
  ), gravado AS (
    UPDATE public.pedido_compra_item i
       SET preco_unitario = l.preco,
           valor_linha = COALESCE(i.qtde_final, i.qtde_sugerida) * l.preco,
           preco_portal_captura_id = l.captura_id,
           preco_portal_unitario = l.preco,
           preco_portal_lido_em = l.capturado_em,
           preco_portal_condicao = l.condicao_portal,
           preco_portal_motivo = NULL
      FROM lido l
     WHERE i.id = l.item_id AND i.preco_unitario IS NULL AND l.preco > 0   -- preço existente ou digitado nunca é tocado
    RETURNING i.pedido_id, i.valor_linha
  ), soma AS (
    SELECT pedido_id, count(*) AS n, sum(COALESCE(valor_linha, 0)) AS valor FROM gravado GROUP BY pedido_id
  ), cabecalho AS (
    UPDATE public.pedido_compra_sugerido p
       SET valor_total = COALESCE(p.valor_total, 0) + s.valor, atualizado_em = now()
      FROM soma s WHERE p.id = s.pedido_id
    RETURNING s.n
  )
  SELECT COALESCE(sum(n), 0) INTO v_com FROM cabecalho;

  -- Quem continua sem preço diz por quê.
  UPDATE public.pedido_compra_item i
     SET preco_portal_motivo = m.motivo
    FROM (
      SELECT t.item_id,
             COALESCE(t.impedimento,
               CASE u.resultado
                 WHEN 'nao_encontrado' THEN 'o portal não mostrou este item em ' || u.dia
                 WHEN 'falha' THEN 'a leitura no portal falhou em ' || u.dia
                 WHEN 'ok' THEN 'o portal foi lido em ' || u.dia || ', mas o preço não pôde ser confirmado'
               END,
               'aguardando a busca no portal') AS motivo
        FROM public.reposicao_sem_preco_portal_alvo(v_pedidos) t
        LEFT JOIN LATERAL (
          SELECT r.resultado, to_char(r.criado_em AT TIME ZONE 'America/Sao_Paulo', 'DD/MM') AS dia
            FROM public.sku_preco_captura_run_item r
           WHERE r.empresa = 'oben' AND r.sku_codigo_omie = t.sku_codigo_omie AND r.sku_portal = t.sku_portal
             AND r.criado_em > now() - interval '7 days'
           ORDER BY r.criado_em DESC, r.id DESC LIMIT 1) u ON true
    ) m
   WHERE i.id = m.item_id AND i.preco_unitario IS NULL;
  GET DIAGNOSTICS v_sem = ROW_COUNT;

  RETURN jsonb_build_object('com_preco', v_com, 'sem_preco', v_sem);
END;
$function$;

-- Falha aqui nunca derruba a geração do pedido: o item fica sem preço, como antes desta migration.
CREATE OR REPLACE FUNCTION public.reposicao__item_novo_preco_portal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_ids bigint[];
BEGIN
  SELECT array_agg(DISTINCT n.pedido_id) INTO v_ids FROM novos n WHERE n.preco_unitario IS NULL;
  IF v_ids IS NOT NULL THEN
    BEGIN
      PERFORM public.reposicao_aplicar_preco_portal(v_ids);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'preco do portal nao aplicado aos pedidos %: % (%)', v_ids, SQLERRM, SQLSTATE;
    END;
  END IF;
  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS trg_item_novo_preco_portal ON public.pedido_compra_item;
CREATE TRIGGER trg_item_novo_preco_portal
  AFTER INSERT ON public.pedido_compra_item
  REFERENCING NEW TABLE AS novos
  FOR EACH STATEMENT EXECUTE FUNCTION public.reposicao__item_novo_preco_portal();

-- ── Permissões: só o servidor ────────────────────────────────────────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public.reposicao_sem_preco_portal_alvo(bigint[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.reposicao_preco_portal_valido(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.reposicao_sem_preco_portal_skus(boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.reposicao_aplicar_preco_portal(bigint[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.reposicao__item_novo_preco_portal() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reposicao_sem_preco_portal_alvo(bigint[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.reposicao_preco_portal_valido(text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.reposicao_sem_preco_portal_skus(boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.reposicao_aplicar_preco_portal(bigint[]) TO service_role;

-- ── Busca automática: 10 min depois de cada geração de pedidos, e só se houver item a buscar ─────────────────────
INSERT INTO public.company_config (key, value) VALUES ('reposicao_preco_portal_automatico', 'false')
ON CONFLICT (key) DO NOTHING;

SELECT cron.schedule('sayerlack-captura-sem-preco', '25 9,10,12,14,16,18,20 * * *', $cron$
  SELECT net.http_post(
    url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/sayerlack-captura-precos',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET' LIMIT 1)
    ),
    body := '{"modo":"sem_preco","empresa":"oben"}'::jsonb,
    timeout_milliseconds := 395000
  )
  WHERE EXISTS (SELECT 1 FROM public.company_config WHERE key = 'reposicao_preco_portal_automatico' AND lower(btrim(value)) = 'true')
    AND EXISTS (SELECT 1 FROM public.reposicao_sem_preco_portal_skus(true));
$cron$);

-- ── Postcondição ─────────────────────────────────────────────────────────────────────────────────────────────────
DO $pos$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.reposicao_sem_preco_portal_alvo(bigint[])', 'public.reposicao_preco_portal_valido(text,text)',
                           'public.reposicao_sem_preco_portal_skus(boolean)', 'public.reposicao_aplicar_preco_portal(bigint[])',
                           'public.reposicao__item_novo_preco_portal()'] LOOP
    IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: % executavel por usuario', f;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('service_role', 'public.reposicao_aplicar_preco_portal(bigint[])', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.reposicao_sem_preco_portal_skus(boolean)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: service_role sem EXECUTE';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_item_novo_preco_portal' AND tgenabled = 'O'
                   AND tgrelid = 'public.pedido_compra_item'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: gatilho ausente';
  END IF;
  IF (SELECT count(*) FROM cron.job WHERE jobname = 'sayerlack-captura-sem-preco' AND active) <> 1 THEN
    RAISE EXCEPTION 'POS FALHOU: cron ausente';
  END IF;
  -- Executa de verdade (plpgsql só falha rodando). Sem leitura nova no banco, só escreve o motivo nos itens de hoje.
  PERFORM public.reposicao_aplicar_preco_portal();
  PERFORM * FROM public.reposicao_sem_preco_portal_skus(true);
END
$pos$;

COMMIT;
