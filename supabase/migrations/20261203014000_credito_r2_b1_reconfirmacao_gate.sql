-- ============================================================
-- Crédito-IA rodada 2 · B1 + gate dormente (revisão Codex retroativa, 2026-12-03).
-- Recria 2 funções a partir do corpo de PROD (pg_get_functiondef via psql-ro, 2026-12-03 01:3x UTC;
-- diff vazio contra o repo):
--   private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])
--        prod md5(prosrc) 6bc334a59473b2d573e0e86182a47388 → 95f3815c24c7931a509abe8963e33b0d
--   private.credito_avaliar_reservar(uuid,text,bigint,text,numeric,integer,text,uuid)
--        prod md5(prosrc) 379d2409022d5768020302c5400ed5a4 → a7c216aed76ddc99838e7e55c98092ec
--
--  B1 (APROVADO pelo founder em 2026-12-03 ~01:00 UTC) · o writer da reconfirmação NÃO renova a
--     frescura quando a ficha do dia tem `em_aberto_brl` nulo, ou `motivos_ausencia` com
--     `exposicao_indeterminada`, `valor_pago_indeterminado`, `prazo_honrado_indeterminado` ou
--     `faturamento_sem_cobertura` (motivo `ficha_indeterminada:<lista>`); `motivos_ausencia` ausente
--     ou fora do formato também não renova (`ficha_sem_chave:motivos_ausencia`). O vigente envelhece e
--     volta à IA e ao founder em vez de ser renovado às cegas. Fecha também o P1 aceito no #4424 (com
--     B4, um vigente `sem_evidencia` podia ser reconfirmado). Só o writer muda: o redutor
--     (private.credito_reduzir_limite) já entrega a ficha do dia INTEIRA (mesmo snapshot) e o motivo
--     da recusa chega à trilha em credito_reducao_verificacao.detalhes->'reconfirmacao'.
--  Gate dormente · private.credito_avaliar_reservar gravava `exposicao_titulos_brl = v_titulos` (soma
--     parcial) com `v_indet > 0` em credito_decisao_pedido (coluna NULLable). Agora NULL, na linha e
--     no retorno — mesma classe do B3 da sombra. Reservas: o gate lê credito_reserva (não há PV sem
--     reserva como na sombra) ⇒ sem equivalente a v_pv_indet. E a régua de `v_indet` passa a ser a da
--     sombra e do redutor (Codex diff P1): saldo ausente OU `PAGTO PARCIAL` sem saldo positivo — antes
--     o parcial zerado somava 0, o gate dava verde/dentro_limite e criava a reserva. Agora amarelo
--     `exposicao_indeterminada` (mais conservador; enforcement dormente, 0 linha).
--
-- Alcance medido em PROD (psql-ro 2026-12-03 01:3x UTC, superconjunto global): 0 título aberto com
-- saldo indeterminado, 0 parcela paga 365 d sem vencimento, 0 pontual sem emissão, CR das 3 empresas
-- dentro de 48 h; 0 linha em credito_decisao_pedido; 0 reconfirmação. Correção LATENTE.
--
-- Prova: db/test-credito-r2-b1.sh (PG17, cadeia real; falsificação uma camada por vez com controle
-- verde na mesma invocação; LC_ALL=C e pt_BR.UTF-8).
-- Reversão: re-aplicar os 2 corpos de prod (pg_get_functiondef de antes) SEM o bloco $guarda$.
-- ACL: CREATE OR REPLACE preserva (prod: os dois = só postgres).
-- Caminho: bun run db:aplicar (sem BEGIN/COMMIT — a transação é do executor).
-- ============================================================

DO $guarda$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])',      '6bc334a59473b2d573e0e86182a47388', '95f3815c24c7931a509abe8963e33b0d'),
      ('private.credito_avaliar_reservar(uuid,text,bigint,text,numeric,integer,text,uuid)',       '379d2409022d5768020302c5400ed5a4', 'a7c216aed76ddc99838e7e55c98092ec')
    ) v(fn, prod, novo) LOOP
    SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.fn);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.prod, r.novo) THEN
      RAISE EXCEPTION 'GUARDA credito-r2-b1: % ausente ou divergente do pré-flight (md5 %)', r.fn, v_md5;
    END IF;
  END LOOP;
END
$guarda$;

CREATE OR REPLACE FUNCTION private.credito_reconfirmar_limite(p_raiz uuid, p_l public.credito_limite, p_f jsonb, p_novos integer, p_avisos text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_fo jsonb;
  v_k text;
  v_em timestamptz;
  v_fresco timestamptz;
  v_indet text;
BEGIN
  IF p_raiz IS NULL OR p_l.grupo_user_id IS DISTINCT FROM p_raiz OR p_f IS NULL THEN
    RAISE EXCEPTION 'credito_reconfirmar_limite: argumentos inconsistentes' USING ERRCODE = '22023';
  END IF;
  -- o vigente lido pelo chamador ainda é o vigente (uma aprovação/redução no meio troca a versão)
  IF NOT EXISTS (SELECT 1 FROM public.credito_limite l WHERE l.grupo_user_id = p_raiz AND l.versao = p_l.versao) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'versao_mudou');
  END IF;
  v_fresco := private.credito_limite_fresco_em(p_raiz, p_l.versao, p_l.ficha_calculada_em);
  IF v_fresco >= now() - make_interval(days => 7 + private.credito_escalonamento(p_raiz, 4)) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ainda_fresco');
  END IF;
  -- teto absoluto desde a ficha que o founder aprovou: 60 + 0..9 d (mesmo hash do retorno à IA em
  -- 40 + 0..9 d ⇒ 20 d de antecedência por raiz; os vigentes de um mesmo dia não param juntos)
  IF p_l.ficha_calculada_em < now() - make_interval(days => 60 + private.credito_escalonamento(p_raiz, 10)) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'teto_60d_so_founder');
  END IF;
  IF private.credito_vigente_revisavel(p_raiz) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'vigente_revisavel');
  END IF;
  IF cardinality(COALESCE(p_avisos, ARRAY[]::text[])) > 0 THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'aviso:' || array_to_string(p_avisos, ','));
  END IF;
  IF p_novos IS DISTINCT FROM 0 THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'vencido_15d_novo');
  END IF;
  -- B1 (Codex retroativo, aprovado pelo founder 2026-12-03): ficha de HOJE com exposição ou histórico
  -- indeterminado não renova a frescura às cegas — o vigente envelhece e volta à IA e ao founder.
  -- motivos_ausencia ausente ou fora do formato = indeterminado (ausente ≠ zero).
  IF jsonb_typeof(p_f -> 'motivos_ausencia') IS DISTINCT FROM 'array' THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_sem_chave:motivos_ausencia');
  END IF;
  SELECT string_agg(x.m, ',' ORDER BY x.m) INTO v_indet
    FROM (SELECT 'em_aberto_brl'::text AS m WHERE (p_f ->> 'em_aberto_brl') IS NULL
          UNION
          SELECT e FROM jsonb_array_elements_text(p_f -> 'motivos_ausencia') e
           WHERE e IN ('exposicao_indeterminada','valor_pago_indeterminado',
                       'prazo_honrado_indeterminado','faturamento_sem_cobertura')) x;
  IF v_indet IS NOT NULL THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_indeterminada:' || v_indet);
  END IF;
  SELECT p.ficha INTO v_fo FROM public.credito_limite_proposta p
   WHERE p.id = p_l.origem_proposta_id AND p.status = 'aprovada' AND p.grupo_user_id = p_raiz;
  IF v_fo IS NULL THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'origem_nao_aprovada');
  END IF;
  -- o que o founder viu ao aprovar continua verdade — a chave tem de EXISTIR nos dois lados
  -- (ausente nos dois daria NULL IS DISTINCT FROM NULL = false, i.e. "igual")
  FOREACH v_k IN ARRAY ARRAY['piso_estado','estado_historico','risco_forcado','evidencia_suficiente','situacao_cadastral'] LOOP
    IF NOT (p_f ? v_k AND v_fo ? v_k) THEN
      RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_sem_chave:' || v_k);
    END IF;
    IF (p_f -> v_k) IS DISTINCT FROM (v_fo -> v_k) THEN
      RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_mudou:' || v_k);
    END IF;
  END LOOP;
  -- ->> IS NULL cobre chave ausente E valor JSON null, nos dois lados
  IF (p_f ->> 'n_titulos_vencidos_15d') IS NULL OR (v_fo ->> 'n_titulos_vencidos_15d') IS NULL
     OR (p_f ->> 'n_titulos_vencidos_15d')::integer > (v_fo ->> 'n_titulos_vencidos_15d')::integer THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'vencidos_15d_cresceu');
  END IF;
  -- o vigente cabe nos tetos de HOJE (teto ausente = não reconfirma: ausente ≠ zero)
  IF (p_f ->> 'teto_limite_brl') IS NULL OR p_l.limite_brl > (p_f ->> 'teto_limite_brl')::numeric THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'acima_do_teto_limite');
  END IF;
  IF (p_f ->> 'teto_prazo_dias') IS NULL OR p_l.prazo_max_dias > (p_f ->> 'teto_prazo_dias')::integer THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'acima_do_teto_prazo');
  END IF;
  v_em := (p_f ->> 'calculada_em')::timestamptz;
  IF v_em IS NULL OR v_em < now() - interval '30 minutes' OR v_em > now() + interval '5 minutes' THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_fora_da_janela');
  END IF;

  INSERT INTO public.credito_limite_reconfirmacao AS rc (raiz, versao, reconfirmada_em, ficha, origem_proposta_id, atualizado_em)
  VALUES (p_raiz, p_l.versao, v_em, p_f, p_l.origem_proposta_id, now())
  ON CONFLICT (raiz) DO UPDATE SET versao = EXCLUDED.versao, reconfirmada_em = EXCLUDED.reconfirmada_em,
                                   ficha = EXCLUDED.ficha, origem_proposta_id = EXCLUDED.origem_proposta_id,
                                   atualizado_em = EXCLUDED.atualizado_em;
  RETURN jsonb_build_object('reconfirmado', true, 'reconfirmada_em', v_em, 'versao', p_l.versao);
END;
$function$
;

CREATE OR REPLACE FUNCTION private.credito_avaliar_reservar(p_sales_order_id uuid, p_company text, p_codigo bigint, p_revisao text, p_valor numeric, p_prazo_dias integer, p_modo text, p_solicitante uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_corte date := ((now() AT TIME ZONE 'America/Sao_Paulo')::date - 60);
  v_piso jsonb;
  v_raiz jsonb;
  v_root uuid;
  v_assin text;
  v_lim public.credito_limite%ROWTYPE;
  v_tem_lim boolean := false;
  v_res public.credito_reserva%ROWTYPE;
  v_tem_res boolean := false;
  v_dec_res public.credito_decisao_pedido%ROWTYPE;
  v_lastro_limite boolean := false;  -- a reserva ativa veio do limite VIGENTE deste grupo
  v_lastro_aut boolean := false;     -- … ou de autorização ainda válida DESTA revisão
  v_reusa boolean := false;
  v_base numeric := 0;               -- quanto da reserva ativa já está aprovado pelo limite
  v_aut_id uuid;
  v_titulos numeric;
  v_indet integer;
  v_piso_indet integer;
  v_venc60 integer;
  v_venc60_fora_piso integer;
  v_reservas numeric;
  v_faixa text;
  v_motivo text;
  v_dec_id uuid := gen_random_uuid();
  v_res_id uuid;
  v_sol_id uuid;
BEGIN
  IF p_sales_order_id IS NULL OR p_company IS NULL OR p_revisao IS NULL OR btrim(p_revisao) = '' THEN
    RAISE EXCEPTION 'credito_avaliar_reservar: pedido, empresa e revisão são obrigatórios' USING ERRCODE = '22023';
  END IF;
  IF p_company NOT IN ('oben','colacor','colacor_sc') THEN
    RAISE EXCEPTION 'credito_avaliar_reservar: empresa inválida %', p_company USING ERRCODE = '22023';
  END IF;
  IF p_modo IS NULL OR p_modo NOT IN ('sombra','efetivo') THEN
    RAISE EXCEPTION 'credito_avaliar_reservar: modo sombra|efetivo obrigatório' USING ERRCODE = '22023';
  END IF;
  -- NaN/Infinity ordenam acima de tudo em numeric: o teto barra os dois (Codex diff P1-7)
  IF p_valor IS NULL OR p_valor <= 0 OR p_valor >= 1e12 THEN
    RAISE EXCEPTION 'credito_avaliar_reservar: valor do pedido ausente, não positivo ou não finito' USING ERRCODE = '22023';
  END IF;
  -- O lock só serializa se cada comando vê o commit do anterior (snapshot por comando).
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'credito_avaliar_reservar: exige READ COMMITTED (veio %)',
      current_setting('transaction_isolation') USING ERRCODE = '25000';
  END IF;

  -- 1) raiz → lock da fila do grupo → TUDO o mais é lido depois do lock (Codex diff P1-2)
  v_raiz := public.credito_grupo_raiz(p_company, p_codigo);
  v_root := (v_raiz ->> 'raiz')::uuid;
  IF v_root IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended('credito_grupo:' || v_root::text, 0));
    -- a composição pode ter mudado enquanto esperávamos: relê a raiz SOB o lock
    IF (public.credito_grupo_raiz(p_company, p_codigo) ->> 'raiz')::uuid IS DISTINCT FROM v_root THEN
      v_faixa := 'amarelo'; v_motivo := 'grupo_mudou';
    END IF;
    v_assin := public.credito_grupo_assinatura(v_root);
  END IF;

  -- piso do PR 1 (falha propaga: o chamador segura — fail-closed)
  v_piso := public.venda_gate_credito_grupo(p_sales_order_id, p_company, p_codigo);

  -- títulos abertos do par do pedido ∪ pares do grupo, deduplicados — mesmo SEM raiz.
  -- Vocabulário = OPEN_TITLE_STATUSES + 'PAGTO PARCIAL' (existe em prod e está aberto; o saldo
  -- dele é o valor cheio porque valor_recebido não é preenchido → superestima = lado seguro).
  WITH escopo AS (
    SELECT p_company AS company, p_codigo AS codigo
    UNION
    SELECT g.company, g.omie_codigo_cliente FROM public.credito_grupo_pares(v_root) g WHERE v_root IS NOT NULL
  )
  SELECT COALESCE(sum(f.saldo) FILTER (WHERE f.saldo > 0), 0),
         -- B1/gate (Codex diff P1): mesma régua da sombra e do redutor — saldo ausente, ou PAGTO PARCIAL
         -- sem saldo positivo (resíduo comprovado e não medido); antes só saldo IS NULL e o parcial
         -- zerado somava 0 e liberava verde
         count(*) FILTER (WHERE f.saldo IS NULL OR (f.status_titulo = 'PAGTO PARCIAL' AND NOT f.saldo > 0)),
         -- dívida possivelmente > 60 d que ninguém consegue medir (ausente ≠ zero)
         count(*) FILTER (WHERE (f.saldo IS NULL OR f.data_vencimento IS NULL)
                            AND (f.data_vencimento IS NULL OR f.data_vencimento <= v_corte)),
         -- 20261121200000: PAGTO PARCIAL vencido conta com QUALQUER saldo espelhado (Codex delta P1-1)
         count(*) FILTER (WHERE (f.saldo > 0 OR f.status_titulo = 'PAGTO PARCIAL') AND f.data_vencimento <= v_corte),
         -- vencido > 60 d comprovado num status que o piso do PR 1 não lê
         count(*) FILTER (WHERE (f.saldo > 0 OR f.status_titulo = 'PAGTO PARCIAL') AND f.data_vencimento <= v_corte
                            AND f.status_titulo NOT IN ('A VENCER','ATRASADO','VENCE HOJE','ABERTO','VENCIDO','PARCIAL'))
    INTO v_titulos, v_indet, v_piso_indet, v_venc60, v_venc60_fora_piso
    FROM escopo e
    JOIN public.fin_contas_receber f ON f.company = e.company AND f.omie_codigo_cliente = e.codigo
   WHERE e.codigo IS NOT NULL
     AND f.status_titulo IN ('A VENCER','ATRASADO','VENCE HOJE','ABERTO','VENCIDO','PARCIAL','PAGTO PARCIAL');

  IF ((v_piso ->> 'bloqueado')::boolean
       -- 20261121200000: piso que segura SÓ por título indeterminado não é vencido comprovado → amarelo
       -- abaixo; piso sem a chave (versão anterior) só segurava por vencido comprovado.
       AND COALESCE((v_piso ->> 'titulos_comprovados')::integer, 1) > 0)
     OR v_venc60_fora_piso > 0                                       -- a exceção do piso não viu isto
     OR (v_venc60 > 0 AND v_piso ->> 'motivo' <> 'excecao_valida')  -- piso lido antes de o título chegar
  THEN
    v_faixa := 'vermelho'; v_motivo := 'piso_vencido_60d';
  ELSIF v_piso_indet > 0
        OR (v_piso ->> 'bloqueado')::boolean  -- piso indeterminado que a releitura não viu: nunca libera
  THEN
    -- antes de QUALQUER liberação: nem reserva antiga nem autorização pulam isto
    v_faixa := 'amarelo'; v_motivo := 'piso_indeterminado';
  ELSIF v_root IS NULL THEN
    v_faixa := 'amarelo'; v_motivo := v_raiz ->> 'motivo';
  ELSIF v_motivo IS NOT NULL THEN
    NULL;  -- grupo_mudou sob o lock
  ELSE
    -- reservas ativas de OUTROS pedidos no MESMO modo: pelo PAR atual do grupo OU pela raiz que as
    -- gravou (troca de código Omie não pode sumir com a reserva — Codex diff P1-4)
    WITH escopo AS (
      SELECT p_company AS company, p_codigo AS codigo
      UNION
      SELECT g.company, g.omie_codigo_cliente FROM public.credito_grupo_pares(v_root) g
    )
    SELECT COALESCE(sum(r.valor_brl), 0) INTO v_reservas
      FROM public.credito_reserva r
     WHERE r.status = 'ativa' AND r.modo = p_modo
       AND (r.grupo_user_id = v_root
            OR EXISTS (SELECT 1 FROM escopo e WHERE e.company = r.company AND e.codigo = r.omie_codigo_cliente))
       AND NOT (r.sales_order_id = p_sales_order_id AND r.company = p_company);

    SELECT * INTO v_res FROM public.credito_reserva r
     WHERE r.sales_order_id = p_sales_order_id AND r.company = p_company
       AND r.modo = p_modo AND r.status = 'ativa';
    v_tem_res := FOUND;
    SELECT * INTO v_lim FROM public.credito_limite l WHERE l.grupo_user_id = v_root;
    v_tem_lim := FOUND;

    -- revisão já encerrada/superada não volta a reservar — salvo se ELA é a ativa (Codex diff P1-6)
    IF NOT (v_tem_res AND v_res.revisao = p_revisao)
       AND EXISTS (SELECT 1 FROM public.credito_reserva r
                    WHERE r.sales_order_id = p_sales_order_id AND r.company = p_company
                      AND r.modo = p_modo AND r.revisao = p_revisao AND r.status <> 'ativa') THEN
      RAISE EXCEPTION 'credito_avaliar_reservar: revisao_encerrada (% já foi substituída ou encerrada)', p_revisao
        USING ERRCODE = 'P0001';
    END IF;

    -- lastro da reserva ativa (Codex diff P1-5): do limite só se for o VIGENTE e do mesmo grupo;
    -- de autorização só para a MESMA revisão e enquanto vale. Só o lastro de limite vira "base".
    IF v_tem_res THEN
      SELECT * INTO v_dec_res FROM public.credito_decisao_pedido d WHERE d.id = v_res.decisao_id;
      v_lastro_limite := v_dec_res.motivo = 'dentro_limite' AND v_tem_lim
                         AND v_dec_res.limite_versao = v_lim.versao AND v_dec_res.grupo_user_id = v_root;
      v_lastro_aut := v_dec_res.motivo = 'autorizado' AND v_res.revisao = p_revisao
                      AND EXISTS (SELECT 1 FROM public.credito_autorizacao a
                                   WHERE a.id = v_dec_res.autorizacao_id AND a.valido_ate > now());
      v_reusa := v_res.revisao = p_revisao AND (v_lastro_limite OR v_lastro_aut);
      v_base := CASE WHEN v_lastro_limite THEN v_res.valor_brl ELSE 0 END;
    END IF;

    SELECT a.id INTO v_aut_id
      FROM public.credito_autorizacao a
      JOIN public.credito_solicitacao s ON s.id = a.solicitacao_id
     WHERE s.sales_order_id = p_sales_order_id AND s.company = p_company
       AND a.revisao = p_revisao AND a.autorizada AND a.valido_ate > now()
       AND p_valor <= a.valor_max_brl
       AND ((a.prazo_max_dias IS NULL AND p_prazo_dias IS NULL) OR p_prazo_dias <= a.prazo_max_dias)
     ORDER BY a.created_at DESC
     LIMIT 1;

    IF v_reusa THEN
      v_faixa := 'verde'; v_motivo := 'reserva_existente'; v_res_id := v_res.id;
    ELSIF v_aut_id IS NOT NULL THEN
      v_faixa := 'verde'; v_motivo := 'autorizado';
    ELSIF NOT v_tem_lim THEN
      v_faixa := 'amarelo'; v_motivo := 'sem_limite';
    ELSIF v_lim.grupo_assinatura IS DISTINCT FROM v_assin THEN
      v_faixa := 'amarelo'; v_motivo := 'grupo_mudou';
    -- rodada 2 PR 1: a frescura é a ficha aprovada OU a reconfirmação determinística da MESMA versão
    ELSIF private.credito_limite_fresco_em(v_lim.grupo_user_id, v_lim.versao, v_lim.ficha_calculada_em)
          < now() - interval '14 days' THEN
      v_faixa := 'amarelo'; v_motivo := 'limite_desatualizado';
    ELSIF v_lim.risco IN ('alto','sem_evidencia') THEN
      v_faixa := 'amarelo'; v_motivo := 'risco_' || v_lim.risco;
    ELSIF p_prazo_dias IS NULL THEN
      v_faixa := 'amarelo'; v_motivo := 'prazo_ilegivel';
    ELSIF p_prazo_dias > v_lim.prazo_max_dias THEN
      v_faixa := 'amarelo'; v_motivo := 'prazo_acima';
    ELSIF v_indet > 0 THEN
      v_faixa := 'amarelo'; v_motivo := 'exposicao_indeterminada';
    ELSIF p_valor > v_base AND v_titulos + v_reservas + p_valor > v_lim.limite_brl THEN
      -- só o ACRÉSCIMO sobre o que o limite vigente já cobria é cobrado
      v_faixa := 'amarelo'; v_motivo := 'estoura_limite';
    ELSE
      v_faixa := 'verde'; v_motivo := 'dentro_limite';
    END IF;
  END IF;

  -- 3) decisão (append-only) — antes da reserva/solicitação, que a referenciam
  PERFORM public.credito_portao(v_dec_id::text);
  INSERT INTO public.credito_decisao_pedido (
    id, sales_order_id, company, omie_codigo_cliente, modo, grupo_user_id, grupo_assinatura, revisao,
    valor_brl, prazo_dias, faixa, motivo, exposicao_titulos_brl, exposicao_reservas_brl,
    reserva_anterior_brl, limite_brl, prazo_max_dias, limite_versao, autorizacao_id, piso, solicitante)
  VALUES (
    v_dec_id, p_sales_order_id, p_company, p_codigo, p_modo, v_root, v_assin, p_revisao,
    -- gate dormente (mesma classe do B3 da sombra): com título de saldo indeterminado a soma é parcial,
    -- não a exposição — grava NULL (a faixa já é amarelo/exposicao_indeterminada ou anterior)
    p_valor, p_prazo_dias, v_faixa, v_motivo, CASE WHEN v_indet > 0 THEN NULL ELSE v_titulos END, v_reservas,
    CASE WHEN v_tem_res THEN v_res.valor_brl END,
    CASE WHEN v_tem_lim THEN v_lim.limite_brl END, CASE WHEN v_tem_lim THEN v_lim.prazo_max_dias END,
    CASE WHEN v_tem_lim THEN v_lim.versao END,
    CASE WHEN v_motivo = 'autorizado' THEN v_aut_id END, v_piso, p_solicitante);

  -- 4) reserva no 🟢 (a anterior vira 'substituida'; a nova cobre o MAIOR dos dois — redução só
  --    solta depois que o Omie confirmar, PR 5/6)
  IF v_faixa = 'verde' AND v_motivo <> 'reserva_existente' THEN
    IF v_tem_res THEN
      PERFORM public.credito_portao(v_res.id::text);
      UPDATE public.credito_reserva
         SET status = 'substituida', encerrada_em = now(), motivo_encerramento = 'reavaliada na revisão ' || p_revisao
       WHERE id = v_res.id AND status = 'ativa';
    END IF;
    v_res_id := gen_random_uuid();
    PERFORM public.credito_portao(v_res_id::text);
    INSERT INTO public.credito_reserva (id, decisao_id, sales_order_id, company, omie_codigo_cliente,
                                        modo, grupo_user_id, revisao, valor_brl)
    VALUES (v_res_id, v_dec_id, p_sales_order_id, p_company, p_codigo, p_modo, v_root, p_revisao,
            greatest(p_valor, CASE WHEN v_tem_res THEN v_res.valor_brl ELSE 0 END));
  END IF;

  -- 5) 🟡 efetivo resolvível pelo aprovador → solicitação (1 aberta por pedido+empresa+revisão).
  --    Pendência cadastral não vai à fila: aprovar não a resolveria.
  IF v_faixa = 'amarelo' AND p_modo = 'efetivo'
     AND v_motivo NOT IN ('sem_grupo','grupo_conflito','piso_indeterminado','grupo_mudou') THEN
    SELECT s.id INTO v_sol_id FROM public.credito_solicitacao s
     WHERE s.sales_order_id = p_sales_order_id AND s.company = p_company
       AND s.revisao = p_revisao AND s.status = 'aberta';
    IF v_sol_id IS NULL THEN
      v_sol_id := gen_random_uuid();
      PERFORM public.credito_portao(v_sol_id::text);
      INSERT INTO public.credito_solicitacao (id, decisao_id, sales_order_id, company, revisao,
                                              valor_brl, prazo_dias, motivo)
      VALUES (v_sol_id, v_dec_id, p_sales_order_id, p_company, p_revisao, p_valor, p_prazo_dias, v_motivo);
    END IF;
  END IF;
  PERFORM public.credito_portao(NULL);

  RETURN jsonb_build_object(
    'faixa', v_faixa, 'motivo', v_motivo, 'decisao_id', v_dec_id, 'reserva_id', v_res_id,
    'solicitacao_id', v_sol_id, 'grupo_user_id', v_root, 'modo', p_modo,
    'pendencia_cadastral', v_motivo IN ('sem_grupo','grupo_conflito','piso_indeterminado','grupo_mudou'),
    'exposicao_titulos_brl', CASE WHEN v_indet > 0 THEN NULL ELSE v_titulos END, 'exposicao_reservas_brl', v_reservas,
    'limite_brl', CASE WHEN v_tem_lim THEN v_lim.limite_brl END,
    'prazo_max_dias', CASE WHEN v_tem_lim THEN v_lim.prazo_max_dias END,
    'piso', v_piso);
END;
$function$
;

DO $pos$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])', '95f3815c24c7931a509abe8963e33b0d', ARRAY['postgres']),
      ('private.credito_avaliar_reservar(uuid,text,bigint,text,numeric,integer,text,uuid)',  'a7c216aed76ddc99838e7e55c98092ec', ARRAY['postgres'])
    ) v(fn, novo, quem) LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.fn)) IS DISTINCT FROM r.novo THEN
      RAISE EXCEPTION 'POS credito-r2-b1: corpo de % não é o desta migration', r.fn;
    END IF;
    IF (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure(r.fn)) IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'POS credito-r2-b1: % perdeu SECURITY DEFINER', r.fn;
    END IF;
    -- PUBLIC (grantee 0) e anon nunca executam; quem executa é exatamente o conjunto de prod
    IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                WHERE p.oid = to_regprocedure(r.fn) AND a.privilege_type = 'EXECUTE'
                  AND (a.grantee = 0 OR a.grantee = (SELECT oid FROM pg_roles WHERE rolname = 'anon')))
       OR has_function_privilege('anon', r.fn, 'EXECUTE')
       OR has_function_privilege('authenticated', r.fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS credito-r2-b1: % executável por PUBLIC/anon/authenticated', r.fn;
    END IF;
    IF (SELECT array_agg(DISTINCT pg_get_userbyid(a.grantee)::text ORDER BY pg_get_userbyid(a.grantee)::text)
          FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
         WHERE p.oid = to_regprocedure(r.fn) AND a.privilege_type = 'EXECUTE')
       IS DISTINCT FROM r.quem THEN
      RAISE EXCEPTION 'POS credito-r2-b1: ACL de % divergente da de prod', r.fn;
    END IF;
  END LOOP;
  RAISE NOTICE 'credito-r2-b1: reconfirmar e avaliar_reservar com os corpos novos, ACL de prod preservado';
END
$pos$;
