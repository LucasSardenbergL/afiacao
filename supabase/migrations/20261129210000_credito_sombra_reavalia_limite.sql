-- ============================================================
-- Crédito-IA rodada 2 · PR 2 — a sombra reavalia o PV quando o LIMITE do grupo muda.
--
-- O problema (prod, psql-ro 2026-11-29): o lote da sombra só re-observa um PV quando a VERSÃO DO
-- CONTEÚDO muda (private.credito_sombra_versao: devedor + total + itens). A versão do limite não entra.
-- Os PVs avaliados em 26/11 como `sem_limite` (e `piso_vencido_60d`) ficaram assim mesmo depois que o
-- founder aprovou os 514 limites: 57 dos 69 `sem_limite` já têm limite e não foram reavaliados — a
-- sombra mede concordância sobre um gate que não existe mais.
--
-- Por que NÃO pôr a versão do limite no md5: o md5 também casa a reserva da sombra com a versão
-- corrente do PV (credito_sombra_avaliar: "sem reserva da VERSÃO CORRENTE" ⇒ PV indeterminado). Com o
-- limite no md5, toda aprovação/redução tornaria indeterminados os outros PVs do grupo até o próximo
-- lote, e o md5 deixaria de ser "o conteúdo do pedido".
--
-- O que muda: o candidato do lote também entra quando a ÚLTIMA observação do PV é uma decisão com o
-- MESMO conteúdo e o limite vigente do grupo da decisão tem versão diferente da que ela usou
-- (inclusive "não havia limite" → "há"). Só PV do Omie, não faturado, sem reserva transferida/liberada:
-- reavaliar um faturado cuja reserva já virou título criaria reserva nova (exposição contada 2×).
-- O teto de 3 erros por conteúdo segue valendo; a reavaliação grava a decisão nova (versão omie:N+1),
-- então o PV sai da lista sozinho.
--
-- Prova: db/test-credito-sombra-limite.sh (PG17, migration real, falsificação, 2 locales).
-- Reversão: re-aplicar o corpo de prod de private.credito_sombra_lote (md5 prosrc abaixo).
-- ============================================================

DO $guarda$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure('private.credito_sombra_lote(integer,integer)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('596f27be11bf79818b163b36fd0c29e6', '6b8c2610194a50ba3b4952591a1fc6e1') THEN
    RAISE EXCEPTION 'GUARDA credito-sombra-limite: credito_sombra_lote ausente ou divergente do pre-flight (md5 %)', v_md5;
  END IF;
END
$guarda$;

-- a última observação do PV é uma decisão do MESMO conteúdo cujo limite de grupo já não é o vigente
CREATE OR REPLACE FUNCTION private.credito_sombra_limite_mudou(p_sales_order_id uuid, p_company text, p_md5 text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE((
    SELECT o.decisao AND o.md5 = p_md5 AND o.grupo IS NOT NULL
           AND o.limite_versao IS DISTINCT FROM (SELECT l.versao FROM public.credito_limite l WHERE l.grupo_user_id = o.grupo)
      FROM (SELECT true AS decisao, d.conteudo_md5 AS md5, d.avaliado_em AS em, d.grupo_user_id AS grupo, d.limite_versao
              FROM public.credito_sombra_decisao d
             WHERE d.sales_order_id = p_sales_order_id AND d.company = p_company
            UNION ALL
            SELECT false, t.conteudo_md5, t.criada_em, NULL::uuid, NULL::integer
              FROM public.credito_sombra_tentativa t
             WHERE t.sales_order_id = p_sales_order_id AND t.company = p_company AND t.resultado <> 'erro') o
     ORDER BY o.em DESC
     LIMIT 1), false);
$$;

CREATE OR REPLACE FUNCTION private.credito_sombra_lote(p_max integer DEFAULT 100, p_orcamento_seg integer DEFAULT 45)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_inicio timestamptz := clock_timestamp();
  v_lote uuid := gen_random_uuid();
  v_av integer := 0; v_er integer := 0; v_pu integer := 0; v_lib integer := 0; v_tr integer := 0;
  v_pend integer := 0;
  v_n integer := 0;
  c record;
  r record;
  v_dec jsonb;
  v_dec_id uuid;
  v_id uuid;
  v_valor_ok text;
  v_versao text;
  v_estado text;
  v_det text;
  v_codigo bigint;
  v_valor numeric;
  v_reserva numeric;
  v_prazo integer;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'credito_sombra_lote: exige READ COMMITTED' USING ERRCODE = '25000';
  END IF;
  IF NOT pg_try_advisory_xact_lock(hashtextextended('credito_sombra_lote', 0)) THEN
    RETURN jsonb_build_object('status', 'ocupado');
  END IF;
  PERFORM public.credito_portao(v_lote::text);
  INSERT INTO public.credito_sombra_lote (id) VALUES (v_lote);

  -- (a) conciliação ANTES de avaliar (Codex P1): só fatos do Omie encerram reserva. O(reservas ativas).
  FOR r IN SELECT rs.id, rs.valor_brl, rs.company, rs.omie_codigo_cliente, rs.sales_order_id,
                  s.status AS st, s.omie_numero_pedido AS num
             FROM public.credito_sombra_reserva rs
             LEFT JOIN public.sales_orders s ON s.id = rs.sales_order_id
            WHERE rs.status = 'ativa' LOOP
    IF r.st = 'cancelado' THEN
      PERFORM public.credito_portao(r.id::text);
      UPDATE public.credito_sombra_reserva SET status = 'liberada', encerrada_em = now(),
             motivo_encerramento = 'pedido cancelado no Omie' WHERE id = r.id AND status = 'ativa';
      v_lib := v_lib + 1;
    ELSIF r.st = 'faturado'
          AND private.credito_sombra_titulos_pv(r.company, r.omie_codigo_cliente, r.num) >= r.valor_brl THEN
      PERFORM public.credito_portao(r.id::text);
      UPDATE public.credito_sombra_reserva SET status = 'transferida', encerrada_em = now(),
             motivo_encerramento = 'títulos do PV cobrem o compromisso' WHERE id = r.id AND status = 'ativa';
      v_tr := v_tr + 1;
    END IF;
  END LOOP;

  -- (b) candidatos: PV de venda cuja versão corrente difere da última OBSERVAÇÃO (decisão ou tentativa
  --     não-erro — Codex P1: A → B ilegível → A é transição) e que não falhou 3× nesta versão
  FOR c IN
    WITH base AS (
      SELECT s.id, s.account AS company, s.status, s.total, s.items, s.created_at, s.customer_user_id,
             (k.situacao = 'aberto') AS carga,
             private.credito_sombra_versao(s.id) AS ver
        FROM public.sales_orders s
        LEFT JOIN public.credito_sombra_carga k ON k.sales_order_id = s.id
       WHERE s.account IN ('oben','colacor')
         AND s.status NOT IN ('cancelado','rascunho','pendente','orcamento')
         AND (k.sales_order_id IS NULL OR k.situacao <> 'historico')
    ), cand AS (
      SELECT b.*, b.ver ->> 'origem' AS origem, b.ver ->> 'md5' AS md5, (b.ver ->> 'rev_id')::uuid AS rev_id
        FROM base b
    )
    SELECT x.*, rv.valor_brl AS rev_valor, rv.prazo_dias AS rev_prazo, rv.omie_codigo_cliente AS rev_codigo
      FROM cand x
      LEFT JOIN public.credito_operacao_revisao rv ON rv.id = x.rev_id
     WHERE (x.md5 IS DISTINCT FROM (
             SELECT o.md5 FROM (
               SELECT d.conteudo_md5 AS md5, d.avaliado_em AS em FROM public.credito_sombra_decisao d
                WHERE d.sales_order_id = x.id AND d.company = x.company
               UNION ALL
               SELECT t.conteudo_md5, t.criada_em FROM public.credito_sombra_tentativa t
                WHERE t.sales_order_id = x.id AND t.company = x.company AND t.resultado <> 'erro') o
              ORDER BY o.em DESC LIMIT 1)
            -- rodada 2 PR 2: o LIMITE do grupo mudou desde a última decisão (aprovação, redução ou o
            -- limite que não existia). Só PV do Omie ainda não faturado e sem reserva encerrada: reavaliar
            -- um faturado cuja reserva já foi transferida ao título criaria reserva NOVA (exposição 2×)
            OR (x.origem = 'omie' AND x.status <> 'faturado'
                AND NOT EXISTS (SELECT 1 FROM public.credito_sombra_reserva rs
                                 WHERE rs.sales_order_id = x.id AND rs.company = x.company
                                   AND rs.status IN ('transferida','liberada'))
                AND private.credito_sombra_limite_mudou(x.id, x.company, x.md5)))
       AND (SELECT count(*) FROM public.credito_sombra_tentativa t
             WHERE t.sales_order_id = x.id AND t.company = x.company AND t.conteudo_md5 = x.md5
               AND t.resultado = 'erro') < 3
     ORDER BY x.created_at, x.id
     LIMIT p_max + 1
  LOOP
    IF v_n >= p_max OR clock_timestamp() - v_inicio > make_interval(secs => p_orcamento_seg) THEN
      v_pend := 1;
      EXIT;
    END IF;
    v_n := v_n + 1;
    v_valor_ok := CASE WHEN c.origem = 'app_sem_revisao' THEN 'revisao_ausente'
                       WHEN c.origem = 'app'
                       THEN CASE WHEN c.rev_valor > 0 AND c.rev_valor < 1e12 THEN 'ok' ELSE 'valor_ausente' END
                       ELSE private.credito_sombra_valor(c.total, c.items) END;
    IF v_valor_ok <> 'ok' THEN
      v_id := gen_random_uuid();
      PERFORM public.credito_portao(v_id::text);
      INSERT INTO public.credito_sombra_tentativa (id, lote_id, sales_order_id, company, conteudo_md5, resultado)
      VALUES (v_id, v_lote, c.id, c.company, c.md5, v_valor_ok);
      v_pu := v_pu + 1;
      CONTINUE;
    END IF;
    BEGIN
      v_valor := CASE WHEN c.origem = 'app' THEN c.rev_valor ELSE c.total END;
      v_prazo := CASE WHEN c.origem = 'app' THEN c.rev_prazo END;   -- importado: prazo desconhecido
      IF c.origem = 'app' THEN
        v_codigo := c.rev_codigo;                                     -- devedor congelado na revisão
      ELSE
        SELECT CASE WHEN count(*) = 1 THEN min(m.omie_codigo_cliente) END INTO v_codigo
          FROM public.omie_customer_account_map m
         WHERE m.user_id = c.customer_user_id AND m.account = c.company;
      END IF;
      v_dec := private.credito_sombra_avaliar(c.id, c.company, v_codigo, v_valor, v_prazo);
      v_versao := CASE WHEN c.origem = 'app' THEN c.rev_id::text
                       ELSE 'omie:' || (1 + (SELECT count(*) FROM public.credito_sombra_decisao d
                                              WHERE d.sales_order_id = c.id AND d.company = c.company))::text END;
      v_dec_id := gen_random_uuid();
      PERFORM public.credito_portao(v_dec_id::text);
      INSERT INTO public.credito_sombra_decisao (
        id, lote_id, sales_order_id, company, origem, versao, conteudo_md5, omie_codigo_cliente,
        grupo_user_id, grupo_assinatura, valor_brl, prazo_dias, faixa, motivo, faixa_sem_prazo, motivo_sem_prazo,
        exposicao_titulos_brl, exposicao_reservas_brl, limite_brl, prazo_max_dias, limite_versao,
        piso, sync, carga_inicial, status_pedido, pedido_data_comercial)
      VALUES (
        v_dec_id, v_lote, c.id, c.company, c.origem, v_versao, c.md5, v_codigo,
        (v_dec ->> 'grupo_user_id')::uuid, v_dec ->> 'grupo_assinatura', v_valor, v_prazo,
        v_dec ->> 'faixa', v_dec ->> 'motivo', v_dec ->> 'faixa_sem_prazo', v_dec ->> 'motivo_sem_prazo',
        (v_dec ->> 'exposicao_titulos_brl')::numeric, (v_dec ->> 'exposicao_reservas_brl')::numeric,
        (v_dec ->> 'limite_brl')::numeric, (v_dec ->> 'prazo_max_dias')::integer, (v_dec ->> 'limite_versao')::integer,
        v_dec -> 'piso', v_dec -> 'sync', COALESCE(c.carga, false), c.status,
        (c.created_at AT TIME ZONE 'America/Sao_Paulo')::date);

      -- versão nova substitui a reserva anterior; o PV é real → reserva em QUALQUER faixa. App: a
      -- revisão nasce ANTES do envio, então nunca reduz a reserva antes de o Omie confirmar (Codex P1)
      v_reserva := v_valor;
      FOR r IN SELECT rs.id, rs.valor_brl FROM public.credito_sombra_reserva rs
                WHERE rs.sales_order_id = c.id AND rs.company = c.company AND rs.status = 'ativa' LOOP
        IF c.origem = 'app' THEN
          v_reserva := greatest(v_reserva, r.valor_brl);
        END IF;
        PERFORM public.credito_portao(r.id::text);
        UPDATE public.credito_sombra_reserva SET status = 'substituida', encerrada_em = now(),
               motivo_encerramento = 'nova versão ' || v_versao WHERE id = r.id AND status = 'ativa';
      END LOOP;
      -- faturado também reserva: até o título chegar, o compromisso só existe aqui (a conciliação do
      -- próximo lote o transfere); sem par resolvido não há onde ancorar a reserva
      IF v_codigo IS NOT NULL THEN
        v_id := gen_random_uuid();
        PERFORM public.credito_portao(v_id::text);
        INSERT INTO public.credito_sombra_reserva (id, decisao_id, sales_order_id, company, omie_codigo_cliente,
                                                   grupo_user_id, valor_brl)
        VALUES (v_id, v_dec_id, c.id, c.company, v_codigo, (v_dec ->> 'grupo_user_id')::uuid, v_reserva);
      END IF;
      v_av := v_av + 1;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_estado = RETURNED_SQLSTATE, v_det = MESSAGE_TEXT;
      v_id := gen_random_uuid();
      PERFORM public.credito_portao(v_id::text);
      INSERT INTO public.credito_sombra_tentativa (id, lote_id, sales_order_id, company, conteudo_md5, resultado, detalhe)
      VALUES (v_id, v_lote, c.id, c.company, c.md5, 'erro', v_estado || ': ' || left(v_det, 300));
      v_er := v_er + 1;
    END;
  END LOOP;

  PERFORM public.credito_portao(v_lote::text);
  UPDATE public.credito_sombra_lote
     SET terminado_em = clock_timestamp(), avaliados = v_av, erros = v_er, pulados = v_pu,
         liberadas = v_lib, transferidas = v_tr, pendentes = v_pend, status = 'ok'
   WHERE id = v_lote;
  PERFORM public.credito_portao(NULL);
  RETURN jsonb_build_object('status', 'ok', 'lote_id', v_lote, 'avaliados', v_av, 'erros', v_er,
                            'pulados', v_pu, 'liberadas', v_lib, 'transferidas', v_tr, 'pendentes', v_pend);
END;
$function$;

-- ACL: a função nova fechada a todo grantee que não seja o dono
DO $acl$
DECLARE
  g record;
BEGIN
  REVOKE ALL ON FUNCTION private.credito_sombra_limite_mudou(uuid, text, text) FROM PUBLIC, anon, authenticated, service_role;
  FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
             FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
            WHERE p.oid = to_regprocedure('private.credito_sombra_limite_mudou(uuid,text,text)')
              AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION private.credito_sombra_limite_mudou(uuid, text, text) FROM %s', g.papel);
  END LOOP;
END
$acl$;

DO $pos$
DECLARE
  g text;
BEGIN
  FOREACH g IN ARRAY ARRAY['anon','authenticated','service_role']
                     || ARRAY(SELECT rolname::text FROM pg_roles WHERE rolname LIKE 'sandbox_exec%') LOOP
    IF has_function_privilege(g, 'private.credito_sombra_limite_mudou(uuid,text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: credito_sombra_limite_mudou executável por %', g;
    END IF;
  END LOOP;
  IF position('credito_sombra_limite_mudou' IN (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('private.credito_sombra_lote(integer,integer)'))) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: credito_sombra_lote sem o ramo do limite';
  END IF;
  RAISE NOTICE 'credito-sombra-limite: OK';
END
$pos$;
