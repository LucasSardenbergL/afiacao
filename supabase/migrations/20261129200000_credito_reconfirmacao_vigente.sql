-- ============================================================
-- Crédito-IA rodada 2 · PR 1 — os vigentes não vencem juntos: RECONFIRMAÇÃO determinística da
-- frescura + reavaliação pela IA escalonada (o founder segue sendo o único que aprova/sobe).
--
-- O problema (prod, psql-ro 2026-11-29): 511 dos 514 vigentes têm ficha_calculada_em em 26/11. Nada
-- renova essa data (só a aprovação do founder; a redução 5b a preserva de propósito) e o laço da IA
-- exclui vigente íntegro ⇒ em 10/12 os 511 viram 🟡 `limite_desatualizado` juntos no gate.
--
-- A regra dos 14 d continua (spec: "limite expira se a ficha ficar > 14 d SEM RECÁLCULO BEM-SUCEDIDO").
-- O que muda é o que conta como recálculo bem-sucedido:
--  * Reconfirmação (sem LLM, sem founder): o lote da redução (cron credito-reducao-auto, já recalcula a
--    ficha de TODO vigente a cada ~1,7 h, num snapshot único sob o lock do grupo) reconfirma o vigente
--    quando, nessa ficha de hoje: identidade íntegra; nenhum aviso (sync defasado, piso indeterminado,
--    exposição indeterminada); nenhum título cruzou 15 d de atraso depois da ficha aprovada; o que o
--    founder viu na ficha aprovada não mudou (piso_estado, estado_historico, risco_forcado,
--    evidencia_suficiente, situacao_cadastral); n_titulos_vencidos_15d não cresceu; o vigente cabe nos
--    tetos de hoje (limite e prazo); a origem é uma proposta APROVADA (vigente reduzido pela 5b fica fora:
--    só o founder o lava). Teto absoluto: só até 60 d desde a ficha que o founder aprovou.
--    Grava só em credito_limite_reconfirmacao (raiz, versao, reconfirmada_em). NÃO escreve em
--    credito_limite: valor, prazo, risco, versão, ficha_calculada_em e aprovado_por intactos (o writer
--    único e o trigger de lastro seguem valendo; reservas não perdem o lastro).
--  * Frescura no gate (v1 credito_avaliar_reservar e sombra credito_sombra_avaliar):
--    GREATEST(ficha_calculada_em, reconfirmada_em da MESMA versão) < now() − 14 d ⇒ 🟡. Aprovação ou
--    redução nova trocam a versão ⇒ a reconfirmação antiga deixa de valer sozinha.
--  * Escalonamento: reconfirma quando a frescura passa de 7–10 d (hash da raiz) ⇒ a onda de 26/11 se
--    espalha em 4 dias e não volta a sincronizar. Sem custo de LLM.
--  * IA (founder decide): o vigente íntegro volta ao laço credito-ia-avaliar quando (a) não se
--    reconfirmou e a frescura passou de 12 d (2 d antes do 🟡), ou (b) a ficha aprovada passou de
--    40–49 d (hash) — antes do teto de 60 d, espalhado em 10 dias (~51 raízes/dia; a edge faz ~48/h).
--    A proposta vai para /credito/limites como qualquer outra; nada sobe sem o founder.
--
-- Desenho: docs/historico/credito-rodada-2-2026-11.md (Codex sem cota até 02/12 — RÉGUA escrita e
-- conferida na sessão; Codex retroativo no diff quando a janela reabrir).
-- Prova: db/test-credito-reconfirmacao.sh (PG17, migration real, falsificação, 2 locales).
-- Reversão: re-aplicar os 5 corpos de prod (pre-flight md5 abaixo); a tabela fica como trilha.
-- ============================================================

-- ── 0. Guarda de drift: os 5 corpos substituídos são os da PROD (psql-ro 2026-11-29) ou já os desta
--     migration (re-aplicação). md5(prosrc).
DO $guarda$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('private.credito_avaliar_reservar(uuid,text,bigint,text,numeric,integer,text,uuid)', '3bd62a200492db72e810e107b7393ff6', '379d2409022d5768020302c5400ed5a4'),
      ('private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)',                  '10837e2d10752ab1776de3c3e869f278', 'c9e700abc0d56d2ed6b3e8ca0c681c6d'),
      ('private.credito_reduzir_limite(uuid)',                                              '10c189f29a44ec5b2d289901f3bf900b', '5200e492381bad5df39badcb3a75539f'),
      ('private.credito_raizes_elegiveis()',                                                '0f119a19be79d37f35f5b78dff4de7e6', '095d2ef85fc4b4c4641425affeec5d11'),
      ('public.credito_registrar_avaliacao(uuid,uuid,jsonb,text)',                          'fa7e30aef95f0488baeef8dc453b9949', '4366e188d0e0a0d10d21c41b6b3cbf5c')
    ) v(fn, prod, novo) LOOP
    SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.fn);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.prod, r.novo) THEN
      RAISE EXCEPTION 'GUARDA credito-reconfirmacao: % ausente ou divergente do pre-flight (md5 %)', r.fn, v_md5;
    END IF;
  END LOOP;
END
$guarda$;

-- ── 1. A trilha da reconfirmação (1 linha por raiz; 1 writer: private.credito_reconfirmar_limite) ──
CREATE TABLE IF NOT EXISTS public.credito_limite_reconfirmacao (
  raiz uuid PRIMARY KEY REFERENCES public.credito_limite(grupo_user_id) ON DELETE CASCADE,
  versao integer NOT NULL,
  reconfirmada_em timestamptz NOT NULL,       -- calculada_em da ficha que reconfirmou
  ficha jsonb NOT NULL,
  origem_proposta_id uuid NOT NULL,           -- a aprovação do founder cuja ficha foi reconferida
  atualizado_em timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.credito_limite_reconfirmacao ENABLE ROW LEVEL SECURITY;
COMMENT ON TABLE public.credito_limite_reconfirmacao IS
  'Crédito-IA rodada 2 PR 1: reconfirmação determinística da frescura do vigente (mesma versão). Writer único: private.credito_reconfirmar_limite (chamado pela redução automática).';

-- ── 2. Helpers ──────────────────────────────────────────────────────────────────────────────
-- dia do escalonamento (0..p_n-1) estável por raiz
CREATE OR REPLACE FUNCTION private.credito_escalonamento(p_raiz uuid, p_n integer)
RETURNS integer
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
  SELECT (((hashtextextended(p_raiz::text, 0) % p_n) + p_n) % p_n)::integer;
$$;

-- frescura do vigente: a ficha aprovada ou a reconfirmação DA MESMA VERSÃO (a de outra versão não vale)
CREATE OR REPLACE FUNCTION private.credito_limite_fresco_em(p_raiz uuid, p_versao integer, p_ficha_calculada_em timestamptz)
RETURNS timestamptz
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT GREATEST(p_ficha_calculada_em,
                  (SELECT rc.reconfirmada_em FROM public.credito_limite_reconfirmacao rc
                    WHERE rc.raiz = p_raiz AND rc.versao = p_versao));
$$;

-- vigente que volta à IA: o revisável da 5b, ou o íntegro que (a) não se reconfirmou a tempo ou
-- (b) está perto do teto de 60 d desde a ficha aprovada
CREATE OR REPLACE FUNCTION private.credito_vigente_reavaliavel(p_raiz uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT private.credito_vigente_revisavel(p_raiz)
      OR EXISTS (SELECT 1 FROM public.credito_limite l
                  WHERE l.grupo_user_id = p_raiz
                    AND (private.credito_limite_fresco_em(l.grupo_user_id, l.versao, l.ficha_calculada_em)
                           < now() - interval '12 days'
                         OR l.ficha_calculada_em
                           < now() - make_interval(days => 40 + private.credito_escalonamento(p_raiz, 10))));
$$;

-- ── 3. O writer da reconfirmação (só a redução chama, sob o lock do grupo e com a ficha do snapshot) ──
CREATE OR REPLACE FUNCTION private.credito_reconfirmar_limite(
  p_raiz uuid, p_l public.credito_limite, p_f jsonb, p_novos integer, p_avisos text[])
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_fo jsonb;
  v_k text;
  v_em timestamptz;
  v_fresco timestamptz;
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
  IF p_l.ficha_calculada_em < now() - interval '60 days' THEN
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
  SELECT p.ficha INTO v_fo FROM public.credito_limite_proposta p
   WHERE p.id = p_l.origem_proposta_id AND p.status = 'aprovada' AND p.grupo_user_id = p_raiz;
  IF v_fo IS NULL THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'origem_nao_aprovada');
  END IF;
  -- o que o founder viu ao aprovar continua verdade
  FOREACH v_k IN ARRAY ARRAY['piso_estado','estado_historico','risco_forcado','evidencia_suficiente','situacao_cadastral'] LOOP
    IF (p_f -> v_k) IS DISTINCT FROM (v_fo -> v_k) THEN
      RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_mudou:' || v_k);
    END IF;
  END LOOP;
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
$$;

-- ── 4. Corpos de prod + o delta (gerados do pg_get_functiondef de prod, trecho a trecho) ──────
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
         count(*) FILTER (WHERE f.saldo IS NULL),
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
    p_valor, p_prazo_dias, v_faixa, v_motivo, v_titulos, v_reservas,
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
    'exposicao_titulos_brl', v_titulos, 'exposicao_reservas_brl', v_reservas,
    'limite_brl', CASE WHEN v_tem_lim THEN v_lim.limite_brl END,
    'prazo_max_dias', CASE WHEN v_tem_lim THEN v_lim.prazo_max_dias END,
    'piso', v_piso);
END;
$function$;

CREATE OR REPLACE FUNCTION private.credito_sombra_avaliar(p_sales_order_id uuid, p_company text, p_codigo bigint, p_valor numeric, p_prazo_dias integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_corte date := ((now() AT TIME ZONE 'America/Sao_Paulo')::date - 60);
  v_raiz jsonb;
  v_root uuid;
  v_assin text;
  v_piso jsonb;
  v_numero_pv text;
  v_proprio numeric;          -- Σ títulos do próprio PV (NULL = vínculo não comprovável → nada sai da soma)
  v_titulos numeric;
  v_titulos_pv numeric;
  v_indet integer;
  v_piso_indet integer;
  v_venc60 integer;
  v_venc60_fora_piso integer;
  v_sync jsonb;
  v_reservas numeric := 0;
  v_pv_indet boolean := false;
  v_lim public.credito_limite%ROWTYPE;
  v_tem_lim boolean := false;
  v_pre_faixa text;           -- decisão tomada ANTES dos testes de prazo (NULL = seguir)
  v_pre_motivo text;
  v_faixa text; v_motivo text;           -- passa 1: a decisão (com prazo)
  v_faixa_sp text; v_motivo_sp text;     -- passa 2: sem os testes de prazo (calibração)
BEGIN
  IF p_sales_order_id IS NULL OR p_company IS NULL OR p_company NOT IN ('oben','colacor','colacor_sc') THEN
    RAISE EXCEPTION 'credito_sombra_avaliar: pedido/empresa inválidos' USING ERRCODE = '22023';
  END IF;
  IF p_valor IS NULL OR NOT (p_valor > 0 AND p_valor < 1e12) THEN
    RAISE EXCEPTION 'credito_sombra_avaliar: valor ausente, não positivo ou não finito' USING ERRCODE = '22023';
  END IF;

  v_raiz := public.credito_grupo_raiz(p_company, p_codigo);
  v_root := (v_raiz ->> 'raiz')::uuid;
  IF v_root IS NOT NULL THEN
    v_assin := public.credito_grupo_assinatura(v_root);
  END IF;

  v_piso := public.venda_gate_credito_grupo(p_sales_order_id, p_company, p_codigo);

  SELECT s.omie_numero_pedido INTO v_numero_pv
    FROM public.sales_orders s WHERE s.id = p_sales_order_id AND s.account = p_company;
  v_proprio := private.credito_sombra_titulos_pv(p_company, p_codigo, v_numero_pv);

  -- mesma leitura de títulos do núcleo vigente (20261124170000) + a parte do próprio PV
  WITH escopo AS (
    SELECT p_company AS company, p_codigo AS codigo
    UNION
    SELECT g.company, g.omie_codigo_cliente FROM public.credito_grupo_pares(v_root) g WHERE v_root IS NOT NULL
  )
  SELECT COALESCE(sum(f.saldo) FILTER (WHERE f.saldo > 0), 0),
         COALESCE(sum(f.saldo) FILTER (WHERE f.saldo > 0 AND v_proprio IS NOT NULL
                                          AND f.company = p_company AND f.omie_codigo_cliente = p_codigo
                                          AND f.numero_pedido = v_numero_pv), 0),
         -- saldo ausente, ou PAGTO PARCIAL sem saldo positivo (resíduo comprovado e não medido)
         count(*) FILTER (WHERE f.saldo IS NULL OR (f.status_titulo = 'PAGTO PARCIAL' AND NOT f.saldo > 0)),
         count(*) FILTER (WHERE (f.saldo IS NULL OR f.data_vencimento IS NULL)
                            AND (f.data_vencimento IS NULL OR f.data_vencimento <= v_corte)),
         count(*) FILTER (WHERE (f.saldo > 0 OR f.status_titulo = 'PAGTO PARCIAL') AND f.data_vencimento <= v_corte),
         count(*) FILTER (WHERE (f.saldo > 0 OR f.status_titulo = 'PAGTO PARCIAL') AND f.data_vencimento <= v_corte
                            AND f.status_titulo NOT IN ('A VENCER','ATRASADO','VENCE HOJE','ABERTO','VENCIDO','PARCIAL'))
    INTO v_titulos, v_titulos_pv, v_indet, v_piso_indet, v_venc60, v_venc60_fora_piso
    FROM escopo e
    JOIN public.fin_contas_receber f ON f.company = e.company AND f.omie_codigo_cliente = e.codigo
   WHERE e.codigo IS NOT NULL
     AND f.status_titulo IN ('A VENCER','ATRASADO','VENCE HOJE','ABERTO','VENCIDO','PARCIAL','PAGTO PARCIAL');
  -- só sai da soma o que o PV cobre; título próprio acima do valor avaliado continua exposição
  v_titulos := v_titulos - least(v_titulos_pv, p_valor);

  v_sync := private.credito_sombra_sync(ARRAY(
    SELECT p_company
    UNION
    SELECT g.company FROM public.credito_grupo_pares(v_root) g WHERE v_root IS NOT NULL
    ORDER BY 1));

  -- ordem: dívida comprovada → piso indeterminado → identidade → sync → limite → prazo → exposição
  IF ((v_piso ->> 'bloqueado')::boolean AND COALESCE((v_piso ->> 'titulos_comprovados')::integer, 1) > 0)
     OR v_venc60_fora_piso > 0
     OR (v_venc60 > 0 AND v_piso ->> 'motivo' <> 'excecao_valida') THEN
    v_pre_faixa := 'vermelho'; v_pre_motivo := 'piso_vencido_60d';
  ELSIF v_piso_indet > 0 OR (v_piso ->> 'bloqueado')::boolean THEN
    v_pre_faixa := 'amarelo'; v_pre_motivo := 'piso_indeterminado';
  ELSIF v_root IS NULL THEN
    v_pre_faixa := 'amarelo'; v_pre_motivo := v_raiz ->> 'motivo';
  ELSIF NOT COALESCE((v_sync ->> 'ok')::boolean, false) THEN
    v_pre_faixa := 'amarelo'; v_pre_motivo := 'sync_defasado';
  ELSE
    SELECT * INTO v_lim FROM public.credito_limite l WHERE l.grupo_user_id = v_root;
    v_tem_lim := FOUND;
    IF NOT v_tem_lim THEN
      v_pre_faixa := 'amarelo'; v_pre_motivo := 'sem_limite';
    ELSIF v_lim.grupo_assinatura IS DISTINCT FROM v_assin THEN
      v_pre_faixa := 'amarelo'; v_pre_motivo := 'grupo_mudou';
    -- rodada 2 PR 1: a frescura é a ficha aprovada OU a reconfirmação determinística da MESMA versão
    ELSIF private.credito_limite_fresco_em(v_lim.grupo_user_id, v_lim.versao, v_lim.ficha_calculada_em)
          < now() - interval '14 days' THEN
      v_pre_faixa := 'amarelo'; v_pre_motivo := 'limite_desatualizado';
    ELSIF v_lim.risco IN ('alto','sem_evidencia') THEN
      v_pre_faixa := 'amarelo'; v_pre_motivo := 'risco_' || v_lim.risco;
    END IF;
  END IF;

  IF v_root IS NOT NULL THEN
    -- reservas sombra de OUTROS PVs do grupo (par atual OU raiz gravada), pelo que ocupam HOJE:
    -- ativas, e transferidas recentes (título cancelado depois faz o residual voltar — Codex P1)
    WITH escopo AS (
      SELECT p_company AS company, p_codigo AS codigo
      UNION
      SELECT g.company, g.omie_codigo_cliente FROM public.credito_grupo_pares(v_root) g
    )
    SELECT COALESCE(sum(private.credito_sombra_residual(r.valor_brl, r.company, r.omie_codigo_cliente, r.sales_order_id)), 0)
      INTO v_reservas
      FROM public.credito_sombra_reserva r
      JOIN public.sales_orders s ON s.id = r.sales_order_id
     WHERE (r.status = 'ativa'
            OR (r.status = 'transferida' AND r.encerrada_em > now() - interval '120 days' AND s.status <> 'cancelado'))
       AND (r.grupo_user_id = v_root
            OR EXISTS (SELECT 1 FROM escopo e WHERE e.company = r.company AND e.codigo = r.omie_codigo_cliente))
       AND NOT (r.sales_order_id = p_sales_order_id AND r.company = p_company);
    -- exposição que ninguém mede (Codex P1): PV de venda do grupo (inclusive faturado e excluído no
    -- app) fora do histórico congelado, sem reserva da VERSÃO CORRENTE — ainda não avaliado, valor
    -- ilegível, ou mudou desde a reserva
    SELECT EXISTS (
      SELECT 1 FROM public.sales_orders s
        JOIN public.credito_grupo_pares(v_root) g ON g.user_id = s.customer_user_id AND g.company = s.account
        LEFT JOIN public.credito_sombra_carga k ON k.sales_order_id = s.id
       WHERE s.id <> p_sales_order_id
         AND s.status NOT IN ('cancelado','rascunho','pendente','orcamento')
         AND (k.sales_order_id IS NULL OR k.situacao <> 'historico')
         AND NOT EXISTS (
           SELECT 1 FROM public.credito_sombra_reserva r
             JOIN public.credito_sombra_decisao d ON d.id = r.decisao_id
            WHERE r.sales_order_id = s.id AND r.company = s.account
              AND r.status IN ('ativa','transferida')
              AND d.conteudo_md5 = private.credito_sombra_versao(s.id) ->> 'md5'))
      INTO v_pv_indet;
  END IF;

  FOR i IN 1..2 LOOP
    IF v_pre_faixa IS NOT NULL THEN
      v_faixa_sp := v_pre_faixa; v_motivo_sp := v_pre_motivo;
    ELSIF i = 1 AND p_prazo_dias IS NULL THEN
      v_faixa_sp := 'amarelo'; v_motivo_sp := 'prazo_ilegivel';
    ELSIF i = 1 AND p_prazo_dias > v_lim.prazo_max_dias THEN
      v_faixa_sp := 'amarelo'; v_motivo_sp := 'prazo_acima';
    ELSIF v_indet > 0 OR v_pv_indet THEN
      v_faixa_sp := 'amarelo'; v_motivo_sp := 'exposicao_indeterminada';
    ELSIF v_titulos + v_reservas + p_valor > v_lim.limite_brl THEN
      v_faixa_sp := 'amarelo'; v_motivo_sp := 'estoura_limite';
    ELSE
      v_faixa_sp := 'verde'; v_motivo_sp := 'dentro_limite';
    END IF;
    IF i = 1 THEN
      v_faixa := v_faixa_sp; v_motivo := v_motivo_sp;
    END IF;
  END LOOP;

  RETURN jsonb_build_object(
    'faixa', v_faixa, 'motivo', v_motivo,
    'faixa_sem_prazo', v_faixa_sp, 'motivo_sem_prazo', v_motivo_sp,
    'grupo_user_id', v_root, 'grupo_assinatura', v_assin,
    'exposicao_titulos_brl', v_titulos, 'exposicao_reservas_brl', v_reservas,
    'limite_brl', CASE WHEN v_tem_lim THEN v_lim.limite_brl END,
    'prazo_max_dias', CASE WHEN v_tem_lim THEN v_lim.prazo_max_dias END,
    'limite_versao', CASE WHEN v_tem_lim THEN v_lim.versao END,
    'piso', v_piso, 'sync', v_sync);
END;
$function$;

CREATE OR REPLACE FUNCTION private.credito_reduzir_limite(p_raiz uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_k bigint;
  v_l public.credito_limite%ROWTYPE;
  v_f jsonb;
  v_mudou boolean;
  v_hoje date;
  v_base date;
  v_lim numeric;
  v_prazo integer;
  v_risco text;
  v_travas jsonb := '[]'::jsonb;
  v_regras text[] := ARRAY[]::text[];
  v_avisos text[] := ARRAY[]::text[];
  v_sync_ok boolean;
  v_novos integer;
  v_titulos numeric;
  v_indet boolean;
  v_reservas numeric;
  v_corte numeric;
  v_id uuid;
  v_versao integer;
  v_reconf jsonb;
BEGIN
  IF p_raiz IS NULL THEN
    RAISE EXCEPTION 'credito_reduzir_limite: raiz obrigatória' USING ERRCODE = '22023';
  END IF;
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'credito_reduzir_limite: exige READ COMMITTED' USING ERRCODE = '25000';
  END IF;
  -- mesma chave da aprovação, do registro e do gate; TUDO o mais é lido depois do lock
  v_k := hashtextextended('credito_grupo:' || p_raiz::text, 0);
  PERFORM pg_advisory_lock(v_k);
  -- leitura SEM FOR UPDATE: todo writer do vigente toma este lock; um lock de linha aqui ficaria
  -- até o fim do lote e seguraria a aprovação
  SELECT * INTO v_l FROM public.credito_limite WHERE grupo_user_id = p_raiz;
  IF NOT FOUND THEN
    PERFORM pg_advisory_unlock(v_k);
    RETURN jsonb_build_object('resultado', 'sem_vigente');
  END IF;
  -- base = data SP da ÚLTIMA ficha aprovada pelo Lucas (o writer preserva ficha_calculada_em na
  -- redução; ler a ficha da origem perderia o título após o 1º corte — Codex desenho v2 P1-3)
  v_base := (v_l.ficha_calculada_em AT TIME ZONE 'America/Sao_Paulo')::date;

  -- UM snapshot (Codex diff P1-2): identidade, ficha (STABLE ⇒ o snapshot do comando que a chama),
  -- causador do E2, exposição e reservas vêm do MESMO comando — nada de combinar leituras de momentos
  -- diferentes. Identidade mudada ⇒ não corta pela ficha de outro grupo (o gate já dá 🟡).
  -- a ficha só é chamada com a identidade VÁLIDA (raiz que virou alias faria a ficha recusar — 22023 —
  -- e o lote registraria erro em vez de grupo_mudou; Codex diff r3 P2-4)
  SELECT m.mudou,
         CASE WHEN NOT m.mudou THEN public.credito_ficha(p_raiz) END,
         t.novos, t.titulos, t.indet, r.reservas
    INTO v_mudou, v_f, v_novos, v_titulos, v_indet, v_reservas
    FROM (SELECT (public.credito_grupo_assinatura(p_raiz) IS DISTINCT FROM v_l.grupo_assinatura
                  OR NOT EXISTS (SELECT 1 FROM public.credito_grupo_pares(p_raiz))
                  OR EXISTS (SELECT 1 FROM public.credito_grupo_pares(p_raiz) g
                              WHERE (public.credito_grupo_raiz(g.company, g.omie_codigo_cliente) ->> 'raiz')
                                    IS DISTINCT FROM p_raiz::text)) AS mudou) m,
         (SELECT count(*) FILTER (WHERE (f.saldo > 0 OR f.status_titulo = 'PAGTO PARCIAL')
                                    AND f.data_vencimento <= (now() AT TIME ZONE 'America/Sao_Paulo')::date - 15
                                    AND f.data_vencimento > v_base - 15) AS novos,
                 COALESCE(sum(f.saldo) FILTER (WHERE f.saldo > 0), 0) AS titulos,
                 -- mesma régua de valor desconhecido de credito_sinais_grupo
                 COALESCE(bool_or(f.saldo IS NULL OR (f.status_titulo = 'PAGTO PARCIAL' AND f.saldo <= 0)), false) AS indet
            FROM (SELECT DISTINCT g.company, g.omie_codigo_cliente FROM public.credito_grupo_pares(p_raiz) g) p
            JOIN public.fin_contas_receber f ON f.company = p.company AND f.omie_codigo_cliente = p.omie_codigo_cliente
           WHERE f.status_titulo IN ('A VENCER','ATRASADO','VENCE HOJE','ABERTO','VENCIDO','PARCIAL','PAGTO PARCIAL')) t,
         -- reservas efetivas ativas do grupo, cada uma uma vez: pelo par atual OU pela raiz que a gravou
         (SELECT COALESCE(sum(rr.valor_brl), 0) AS reservas
            FROM public.credito_reserva rr
           WHERE rr.status = 'ativa' AND rr.modo = 'efetivo'
             AND (rr.grupo_user_id = p_raiz
                  OR EXISTS (SELECT 1 FROM public.credito_grupo_pares(p_raiz) g
                              WHERE g.company = rr.company AND g.omie_codigo_cliente = rr.omie_codigo_cliente))) r;
  IF v_mudou OR v_f IS NULL THEN
    PERFORM pg_advisory_unlock(v_k);
    RETURN jsonb_build_object('resultado', 'grupo_mudou', 'versao', v_l.versao);
  END IF;

  v_hoje := (v_f ->> 'hoje_sp')::date;
  v_lim := v_l.limite_brl; v_prazo := v_l.prazo_max_dias; v_risco := v_l.risco;
  -- evidência FINANCEIRA (E1, E2) só com o espelho do CR em dia nas empresas do grupo: título pago no
  -- Omie e ainda aberto no espelho não pode virar corte permanente (Codex diff P1-1)
  v_sync_ok := NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_f -> 'motivos_ausencia') m
                            WHERE m LIKE 'sync_defasado:%');
  IF NOT v_sync_ok THEN
    v_avisos := v_avisos || 'sync_defasado'::text;
  END IF;

  -- E1 piso comprovado (vencido ≥ 60 d com saldo; mesma régua do piso) ⇒ 0 / 0 / alto
  IF v_sync_ok AND v_f ->> 'piso_estado' = 'comprovado' THEN
    IF v_lim > 0 OR v_prazo > 0 OR private.credito_risco_rank(v_risco) < 3 THEN
      v_travas := v_travas || jsonb_build_object('regra', 'E1_piso_comprovado', 'campo', 'piso_estado',
        'n_titulos_vencidos_60d', v_f -> 'n_titulos_vencidos_60d',
        'antes', jsonb_build_object('limite_brl', v_lim, 'prazo_max_dias', v_prazo, 'risco', v_risco),
        'depois', jsonb_build_object('limite_brl', 0, 'prazo_max_dias', 0, 'risco', 'alto'));
      v_regras := v_regras || 'E1_piso_comprovado'::text;
      v_lim := 0; v_prazo := 0; v_risco := 'alto';
    END IF;
  ELSIF v_f ->> 'piso_estado' = 'indeterminado' THEN
    v_avisos := v_avisos || 'piso_indeterminado'::text;   -- dado ausente: não corta (o gate segura)
  END IF;

  -- E2 título aberto que cruzou 15 d de atraso DEPOIS da ficha aprovada (régua ≥ 15 d de
  -- credito_sinais_grupo, a mesma da aprovação) ⇒ "nada novo": limite = títulos + reservas efetivas
  IF v_sync_ok AND v_novos > 0 AND v_lim > 0 THEN
    IF v_indet THEN
      v_avisos := v_avisos || 'exposicao_indeterminada'::text;   -- não fabrica exposição: não corta
    ELSE
      v_corte := floor((v_titulos + v_reservas) / 100) * 100;
      IF v_corte < v_lim THEN
        v_travas := v_travas || jsonb_build_object('regra', 'E2_vencido_15d_novo', 'campo', 'em_aberto_brl',
          'n_titulos_novos', v_novos, 'base_sp', v_base, 'titulos_brl', v_titulos, 'reservas_brl', v_reservas,
          'antes', jsonb_build_object('limite_brl', v_lim), 'depois', jsonb_build_object('limite_brl', v_corte));
        v_regras := v_regras || 'E2_vencido_15d_novo'::text;
        v_lim := v_corte;
      END IF;
    END IF;
  END IF;

  -- E3 cadastro irregular no lote publicado do Radar ⇒ risco alto (limite intacto)
  IF v_f ->> 'situacao_cadastral' = 'irregular' AND private.credito_risco_rank(v_risco) < 3 THEN
    v_travas := v_travas || jsonb_build_object('regra', 'E3_cadastro_irregular', 'campo', 'situacao_cadastral',
      'antes', jsonb_build_object('risco', v_risco), 'depois', jsonb_build_object('risco', 'alto'));
    v_regras := v_regras || 'E3_cadastro_irregular'::text;
    v_risco := 'alto';
  END IF;

  -- fecho: limite 0 ⇔ prazo 0 (o invariante do writer de proposta)
  IF v_lim = 0 AND v_prazo > 0 THEN
    v_prazo := 0;
  END IF;

  IF cardinality(v_regras) = 0 THEN
    -- rodada 2 PR 1: sem corte, a MESMA ficha (snapshot único, ainda sob o lock do grupo) decide se o
    -- vigente se reconfirma (só renova a frescura; nunca toca valor, versão nem ficha_calculada_em)
    v_reconf := private.credito_reconfirmar_limite(p_raiz, v_l, v_f, v_novos, v_avisos);
    PERFORM pg_advisory_unlock(v_k);
    RETURN jsonb_build_object('resultado', 'sem_mudanca', 'versao', v_l.versao, 'avisos', to_jsonb(v_avisos),
                              'reconfirmacao', v_reconf);
  END IF;

  -- vai escrever: o lock passa a ser da TRANSAÇÃO (re-entrante: já é nosso) e o de sessão sai
  PERFORM pg_advisory_xact_lock(v_k);
  PERFORM pg_advisory_unlock(v_k);

  -- trilha: a redução é uma linha de proposta já decidida (ficha de hoje, cortes antes/depois)
  v_id := gen_random_uuid();
  PERFORM public.credito_portao(v_id::text);
  INSERT INTO public.credito_limite_proposta (
    id, grupo_user_id, grupo_assinatura, limite_versao_base, limite_sugerido_brl, prazo_max_dias, risco,
    confianca, ficha, saida_ia, travas, modelo, versao_politica, ficha_calculada_em,
    status, decidido_por, decidido_em, motivo_decisao)
  VALUES (v_id, p_raiz, v_l.grupo_assinatura, v_l.versao, v_lim, v_prazo, v_risco,
          NULL, v_f, NULL, v_travas, NULL, 'reducao-auto-v1', (v_f ->> 'calculada_em')::timestamptz,
          'aplicada_auto_reducao', NULL, now(),
          'reducao_automatica: ' || array_to_string(v_regras, ','));
  PERFORM public.credito_portao(NULL);
  -- o writer relê o vigente FOR UPDATE e confere a versão: se ele mudou, recusa (nada sobrescreve)
  v_versao := private.credito_limite_gravar(v_id, NULL, v_l.versao);
  RETURN jsonb_build_object('resultado', 'reduzido', 'proposta_id', v_id, 'versao', v_versao,
    'regras', to_jsonb(v_regras), 'avisos', to_jsonb(v_avisos),
    'antes', jsonb_build_object('limite_brl', v_l.limite_brl, 'prazo_max_dias', v_l.prazo_max_dias, 'risco', v_l.risco),
    'depois', jsonb_build_object('limite_brl', v_lim, 'prazo_max_dias', v_prazo, 'risco', v_risco));
END;
$function$;

CREATE OR REPLACE FUNCTION private.credito_raizes_elegiveis()
 RETURNS TABLE(raiz uuid, ultima_proposta_em timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT c.raiz, a.ultima_proposta_em
    -- carteira ativa ∪ todo vigente: o vigente revisável de cliente fora da carteira (sem título em
    -- aberto e sem emissão em 180 d) também precisa voltar ao Lucas (Codex diff P1-4)
    FROM (SELECT ca.raiz FROM public.credito_carteira_ativa() ca
          UNION
          SELECT lv.grupo_user_id FROM public.credito_limite lv) c
    LEFT JOIN public.credito_avaliacao a ON a.raiz = c.raiz
    LEFT JOIN public.credito_limite l ON l.grupo_user_id = c.raiz
   WHERE (a.raiz IS NULL OR a.proxima_tentativa_em IS NULL OR a.proxima_tentativa_em <= now())
     AND CASE
           -- sem vigente: o laço do PR 4 (1ª leva + reavaliação semanal)
           WHEN l.grupo_user_id IS NULL THEN
             a.raiz IS NULL OR a.ultima_proposta_em IS NULL OR a.ultima_proposta_em < now() - interval '7 days'
           -- 5b: vigente REVISÁVEL (cortado pela redução, ou composição mudada) — a 1ª proposta da IA
           -- sobre a versão vigente sai já; depois, semanal. É o caminho de volta (só sobe pelo Lucas).
           WHEN private.credito_vigente_reavaliavel(c.raiz) THEN
             NOT EXISTS (SELECT 1 FROM public.credito_limite_proposta p
                          WHERE p.grupo_user_id = c.raiz AND p.limite_versao_base = l.versao
                            AND p.status <> 'aplicada_auto_reducao')
             OR a.ultima_proposta_em IS NULL OR a.ultima_proposta_em < now() - interval '7 days'
           -- vigente aprovado e íntegro: fora (a redução automática o vigia)
           ELSE false
         END;
$function$;

CREATE OR REPLACE FUNCTION public.credito_registrar_avaliacao(p_token uuid, p_raiz uuid, p_proposta jsonb, p_erro text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_a public.credito_avaliacao%ROWTYPE;
  v_f jsonb;
  v_lim numeric;
  v_prazo integer;
  v_risco text;
  v_em timestamptz;
  v_fr jsonb;
  v_old uuid;
  v_id uuid;
  v_vig public.credito_limite%ROWTYPE;
BEGIN
  IF p_token IS NULL OR p_raiz IS NULL THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: token e raiz obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- mesma fila da aprovação e do gate do grupo
  PERFORM pg_advisory_xact_lock(hashtextextended('credito_grupo:' || p_raiz::text, 0));
  SELECT * INTO v_a FROM public.credito_avaliacao WHERE raiz = p_raiz FOR UPDATE;
  IF NOT FOUND OR v_a.token IS DISTINCT FROM p_token OR v_a.reivindicada_ate < now() THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: reivindicacao_perdida (raiz %)', p_raiz USING ERRCODE = 'P0001';
  END IF;

  IF p_proposta IS NULL THEN
    -- falha: backoff persistido (15 min × 2^tentativas, teto 24 h); a raiz volta sozinha
    UPDATE public.credito_avaliacao
       SET tentativas = tentativas + 1,
           proxima_tentativa_em = now() + LEAST(interval '15 minutes' * power(2, LEAST(tentativas, 10)), interval '24 hours'),
           ultimo_erro = left(COALESCE(NULLIF(btrim(p_erro), ''), 'erro_nao_informado'), 500),
           ultima_avaliacao_em = now(), token = NULL, reivindicada_ate = NULL
     WHERE raiz = p_raiz;
    RETURN NULL;
  END IF;

  v_f := p_proposta -> 'ficha';
  IF v_f IS NULL OR jsonb_typeof(v_f) <> 'object' THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: ficha ausente' USING ERRCODE = '22023';
  END IF;
  IF (v_f ->> 'raiz') IS DISTINCT FROM p_raiz::text THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: ficha de outra raiz' USING ERRCODE = '22023';
  END IF;
  IF (v_f ->> 'assinatura') IS DISTINCT FROM public.credito_grupo_assinatura(p_raiz) THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: grupo_mudou desde a ficha' USING ERRCODE = 'P0001';
  END IF;
  v_em := (v_f ->> 'calculada_em')::timestamptz;
  IF v_em IS NULL OR v_em < now() - interval '30 minutes' OR v_em > now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: ficha fora da janela de 30 min' USING ERRCODE = 'P0001';
  END IF;
  -- escopo do PR 4 = grupo SEM vigente (o vigente é da sombra do PR 5). Cobre também a corrida
  -- "o Lucas aprovou a pendente anterior enquanto esta raiz estava reivindicada" (Codex diff P2-7).
  -- 5b: grupo COM vigente só entra quando o vigente é REVISÁVEL (cortado pela redução automática, ou
  -- com a composição do grupo mudada) e a ficha foi calculada sobre a versão vigente — reconferido sob
  -- o lock (Codex desenho 5b v2 P1-1). Fora disso continua o escopo do PR 4 (grupo SEM vigente).
  SELECT * INTO v_vig FROM public.credito_limite l WHERE l.grupo_user_id = p_raiz FOR UPDATE;
  IF FOUND AND NOT (private.credito_vigente_reavaliavel(p_raiz)
                    AND (v_f ->> 'limite_versao_base')::integer IS NOT DISTINCT FROM v_vig.versao) THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: grupo_com_limite_vigente' USING ERRCODE = 'P0001';
  END IF;
  -- a ficha enviada é conferida contra a RECALCULADA agora: tetos, piso, estado, evidência e risco
  -- forçado têm de bater, e nenhum vencido > 15 d novo (Codex diff P1-1 — a assinatura só cobre os pares)
  v_fr := public.credito_ficha(p_raiz);
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['piso_estado','estado_historico','teto_limite_brl','teto_prazo_dias',
                                        'risco_forcado','evidencia_suficiente']) k
              WHERE (v_fr -> k) IS DISTINCT FROM (v_f -> k))
     OR (v_fr ->> 'n_titulos_vencidos_15d')::integer > COALESCE((v_f ->> 'n_titulos_vencidos_15d')::integer, -1) THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: ficha_superada (a ficha enviada difere da recalculada)' USING ERRCODE = 'P0001';
  END IF;

  v_lim := (p_proposta ->> 'limite_brl')::numeric;
  v_prazo := (p_proposta ->> 'prazo_max_dias')::integer;
  v_risco := p_proposta ->> 'risco';
  -- invariantes da política (espelho das travas da edge; a ficha é a fonte dos tetos)
  IF v_lim IS NULL OR v_prazo IS NULL OR v_risco IS NULL
     OR (v_f ->> 'teto_limite_brl') IS NULL OR (v_f ->> 'teto_prazo_dias') IS NULL THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: trava_violada (campo nulo)' USING ERRCODE = '22023';
  END IF;
  IF v_lim < 0 OR v_lim % 100 <> 0 OR v_lim > (v_f ->> 'teto_limite_brl')::numeric THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: trava_violada (limite % > teto % ou fora do degrau de R$ 100)',
      v_lim, v_f ->> 'teto_limite_brl' USING ERRCODE = '22023';
  END IF;
  IF v_prazo > (v_f ->> 'teto_prazo_dias')::integer
     OR NOT (v_prazo = ANY (ARRAY[0,7,14,21,28,35,42,56,63,70,84,90,120])) THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: trava_violada (prazo % fora do teto %/degraus)',
      v_prazo, v_f ->> 'teto_prazo_dias' USING ERRCODE = '22023';
  END IF;
  IF (v_lim = 0) <> (v_prazo = 0) THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: trava_violada (limite 0 ⇔ prazo 0)' USING ERRCODE = '22023';
  END IF;
  IF (v_f ->> 'risco_forcado') IS NOT NULL AND v_risco IS DISTINCT FROM (v_f ->> 'risco_forcado') THEN
    RAISE EXCEPTION 'credito_registrar_avaliacao: trava_violada (risco % ≠ forçado %)',
      v_risco, v_f ->> 'risco_forcado' USING ERRCODE = '22023';
  END IF;

  -- a pendente anterior sai como EXPIRADA (≠ recusada: o sensor mede só decisão do Lucas)
  FOR v_old IN SELECT p.id FROM public.credito_limite_proposta p
                WHERE p.grupo_user_id = p_raiz AND p.status = 'pendente' FOR UPDATE LOOP
    PERFORM public.credito_portao(v_old::text);
    UPDATE public.credito_limite_proposta
       SET status = 'expirada', decidido_em = now(), motivo_decisao = 'substituida_por_reavaliacao'
     WHERE id = v_old AND status = 'pendente';
  END LOOP;
  PERFORM public.credito_portao(NULL);

  v_id := public.credito_propor_limite(
    p_raiz, v_lim, v_prazo, v_risco, (p_proposta ->> 'confianca')::numeric, v_f,
    p_proposta -> 'saida_ia', p_proposta -> 'travas', p_proposta ->> 'modelo',
    p_proposta ->> 'versao_politica', v_em, v_f ->> 'assinatura', (v_f ->> 'limite_versao_base')::integer);

  UPDATE public.credito_avaliacao
     SET tentativas = 0, proxima_tentativa_em = NULL, ultimo_erro = NULL,
         ultima_avaliacao_em = now(), ultima_proposta_em = now(), ultima_proposta_id = v_id,
         token = NULL, reivindicada_ate = NULL
   WHERE raiz = p_raiz;
  RETURN v_id;
END;
$function$;

-- ── 5. ACL: as 4 funções novas e a tabela FECHADAS a todo grantee que não seja o dono (o default
--     privilege do Supabase e o do builder Lovable sandbox_exec_* abrem objeto novo — database.md §4);
--     só o claude_ro lê a trilha. Funções substituídas: CREATE OR REPLACE preserva o ACL de prod.
DO $acl$
DECLARE
  f text;
  g record;
BEGIN
  FOREACH f IN ARRAY ARRAY['private.credito_escalonamento(uuid,integer)',
                           'private.credito_limite_fresco_em(uuid,integer,timestamptz)',
                           'private.credito_vigente_reavaliavel(uuid)',
                           'private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', f);
    FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
               FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid = to_regprocedure(f) AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f, g.papel);
    END LOOP;
  END LOOP;
  REVOKE ALL ON TABLE public.credito_limite_reconfirmacao FROM PUBLIC, anon, authenticated, service_role;
  FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
             FROM pg_class c CROSS JOIN LATERAL aclexplode(c.relacl) a
            WHERE c.oid = 'public.credito_limite_reconfirmacao'::regclass AND a.grantee <> 0 AND a.grantee <> c.relowner LOOP
    EXECUTE format('REVOKE ALL ON TABLE public.credito_limite_reconfirmacao FROM %s', g.papel);
  END LOOP;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'claude_ro') THEN
    GRANT SELECT ON TABLE public.credito_limite_reconfirmacao TO claude_ro;
  END IF;
END
$acl$;

-- ── 6. Pós-condição (aborta a transação se algo não ficou como devia) ────────────────────────
DO $pos$
DECLARE
  f text;
  g text;
BEGIN
  FOREACH f IN ARRAY ARRAY['private.credito_escalonamento(uuid,integer)',
                           'private.credito_limite_fresco_em(uuid,integer,timestamptz)',
                           'private.credito_vigente_reavaliavel(uuid)',
                           'private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'POS FALHOU: % ausente', f;
    END IF;
    FOREACH g IN ARRAY ARRAY['anon','authenticated','service_role']
                       || ARRAY(SELECT rolname::text FROM pg_roles WHERE rolname LIKE 'sandbox_exec%') LOOP
      IF has_function_privilege(g, to_regprocedure(f), 'EXECUTE') THEN
        RAISE EXCEPTION 'POS FALHOU: % executável por %', f, g;
      END IF;
    END LOOP;
  END LOOP;
  FOREACH g IN ARRAY ARRAY['anon','authenticated','service_role']
                     || ARRAY(SELECT rolname::text FROM pg_roles WHERE rolname LIKE 'sandbox_exec%') LOOP
    IF has_table_privilege(g, 'public.credito_limite_reconfirmacao', 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE') THEN
      RAISE EXCEPTION 'POS FALHOU: credito_limite_reconfirmacao acessível por %', g;
    END IF;
  END LOOP;
  IF position('credito_limite_fresco_em' IN (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('private.credito_avaliar_reservar(uuid,text,bigint,text,numeric,integer,text,uuid)'))) = 0
     OR position('credito_limite_fresco_em' IN (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)'))) = 0
     OR position('credito_reconfirmar_limite' IN (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('private.credito_reduzir_limite(uuid)'))) = 0
     OR position('credito_vigente_reavaliavel' IN (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('private.credito_raizes_elegiveis()'))) = 0
     OR position('credito_vigente_reavaliavel' IN (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('public.credito_registrar_avaliacao(uuid,uuid,jsonb,text)'))) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: algum corpo substituído não carrega o delta';
  END IF;
  -- writer único de credito_limite intocado: nenhuma função nova escreve nele
  IF (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])'))
       ~ '(INSERT INTO|UPDATE|DELETE FROM)\s+public\.credito_limite\M' THEN
    RAISE EXCEPTION 'POS FALHOU: a reconfirmação escreve em credito_limite';
  END IF;
  RAISE NOTICE 'credito-reconfirmacao: OK';
END
$pos$;
