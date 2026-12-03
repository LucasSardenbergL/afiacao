-- ============================================================================
-- fin_movimentacoes_marcar_ausencia v2 — marca/remove SÓ o que a edge CONFIRMOU ausente
--
-- Revisão Codex retroativa (2026-12-02, P0): a v1 marcava TODA linha da janela com `updated_at` anterior ao
-- ciclo. Qualquer falha de cobertura da varredura paginada (data que muda para fora da janela, página saltada,
-- deslocamento entre páginas, filtro manual numa retomada, `desde` que recua, página degradada) virava falta
-- de uma baixa VIVA. Na edge v1.32 (omie-financeiro, confirmar-ausencia.ts) a varredura só ELEGE candidatas;
-- cada uma é relida pelo seu título (`ListarMovimentos` por `nCodTitulo`) e só a que o Omie não tem mais entra
-- em `p_confirmadas`. Aqui a 1ª falta, a contagem de retidas/pendentes e a remoção exigem a chave nessa lista.
--
-- Assinatura NOVA (5º argumento). A v1 (4 argumentos) é REMOVIDA: a edge antiga que ainda a chamar recebe
-- erro → `erro_rpc` no resultado, sem marcar (fail-closed) até o deploy da v1.32.
-- A remoção CONTINUA SUSPENSA (`v_teto := 0`, PR #4410): religar é decisão do founder, em arquivo próprio.
-- Ordem de deploy: ESTE arquivo primeiro, depois a edge v1.32.
-- ============================================================================

-- TRAVA, antes de ler: ALTER sem efeito nos objetos que a PRE guarda e este arquivo troca.
DO $trava$
BEGIN
  IF to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)') IS NOT NULL THEN
    ALTER FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date) VOLATILE;
  END IF;
  IF to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date,text[])') IS NOT NULL THEN
    ALTER FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date, text[]) VOLATILE;
  END IF;
END
$trava$;

-- PRE anti-deriva: ou a v1 SUSPENSA viva (recibo #1683) e nenhuma v2, ou já a v2 deste arquivo (reaplicação).
DO $pre$
DECLARE
  v_v1 text;
  v_v2 text;
BEGIN
  SELECT md5(p.prosrc) INTO v_v1 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)');
  SELECT md5(p.prosrc) INTO v_v2 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date,text[])');
  -- IS NOT TRUE (não NOT): com v1 e v2 ausentes a expressão é NULL e o RAISE seria pulado (Codex P2).
  IF ((v_v1 = 'cfb4bf11d32c5685bb8e3f899f39e6ca' AND v_v2 IS NULL)              -- v1 suspensa (prod 2026-12-02)
      OR (v_v1 IS NULL AND v_v2 = '1cdd70d7f10feac9058c5bcddf991879')) IS NOT TRUE THEN                       -- este arquivo (medido em PG17)
    RAISE EXCEPTION 'PRE FALHOU: estado vivo inesperado (v1 md5 %, v2 md5 %) — releia a prod', v_v1, v_v2;
  END IF;
END
$pre$;

DROP FUNCTION IF EXISTS public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date);

CREATE OR REPLACE FUNCTION public.fin_movimentacoes_marcar_ausencia(
  p_company text,
  p_ciclo_iniciado_em timestamptz,
  p_desde date,
  p_ate date,
  p_confirmadas text[]
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'public'
AS $fn$
DECLARE
  v_universo bigint;
  v_vistas bigint;
  v_removidas bigint := 0;
  v_retidas bigint := 0;
  v_teto bigint;
  v_pendentes bigint := 0;
  v_fechado_ate date;
  v_removidas_fechado bigint := 0;
  v_novas bigint := 0;
  v_revividas bigint := 0;
BEGIN
  IF p_company IS NULL OR p_ciclo_iniciado_em IS NULL OR p_desde IS NULL OR p_ate IS NULL OR p_confirmadas IS NULL THEN
    RAISE EXCEPTION 'AUSENCIA_ARGUMENTO_NULO' USING ERRCODE = '22004';
  END IF;
  IF p_desde > p_ate THEN
    RAISE EXCEPTION 'AUSENCIA_JANELA_INVERTIDA % > %', p_desde, p_ate USING ERRCODE = '22023';
  END IF;
  IF p_ciclo_iniciado_em > now() + interval '5 minutes' THEN
    RAISE EXCEPTION 'AUSENCIA_CICLO_NO_FUTURO %', p_ciclo_iniciado_em USING ERRCODE = '22023';
  END IF;

  SELECT count(*), count(*) FILTER (WHERE updated_at >= p_ciclo_iniciado_em)
    INTO v_universo, v_vistas
    FROM fin_movimentacoes
   WHERE company = p_company AND data_movimento BETWEEN p_desde AND p_ate;

  -- Ciclo que viu menos da metade do que o espelho já tem na janela não prova nada.
  IF v_universo = 0 OR v_vistas * 2 < v_universo THEN
    RETURN jsonb_build_object('contrato', 'ausencia-v2', 'marcou', false, 'motivo', 'ciclo_suspeito',
                              'universo', v_universo, 'vistas', v_vistas,
                              'confirmadas_recebidas', cardinality(p_confirmadas));
  END IF;

  -- Vista no ciclo ⇒ não está ausente (o upsert já limpa; aqui é a rede).
  UPDATE fin_movimentacoes
     SET ausente_omie_desde = NULL
   WHERE company = p_company AND data_movimento BETWEEN p_desde AND p_ate
     AND updated_at >= p_ciclo_iniciado_em
     AND ausente_omie_desde IS NOT NULL;
  GET DIAGNOSTICS v_revividas = ROW_COUNT;

  -- Já faltava num ciclo ANTERIOR, faltou de novo E a releitura confirmou ⇒ arquiva e remove (menos a da conciliação).
  SELECT count(*) INTO v_retidas
    FROM fin_movimentacoes m
   WHERE m.company = p_company AND m.data_movimento BETWEEN p_desde AND p_ate
     AND m.updated_at < p_ciclo_iniciado_em
     AND m.omie_ncodmov::text = ANY (p_confirmadas)
     AND m.ausente_omie_desde IS NOT NULL AND m.ausente_omie_desde < p_ciclo_iniciado_em
     AND EXISTS (SELECT 1 FROM fin_conciliacao c WHERE c.mov_id = m.id);

  -- Teto por ciclo. SUSPENSO desde 2026-12-02 (PR #4410); religar é decisão do founder, em arquivo próprio.
  v_teto := 0;  -- Original: greatest(20, floor(v_universo * 0.02))

  -- Último mês FECHADO e aprovado (mesma regra do fin_period_lock_trigger): remoção nele é contada à parte.
  SELECT (make_date(f.ano, f.mes, 1) + interval '1 month - 1 day')::date INTO v_fechado_ate
    FROM fin_fechamentos f
   WHERE f.company = p_company AND f.status = 'fechado' AND f.aprovado_em IS NOT NULL
   ORDER BY f.ano DESC, f.mes DESC LIMIT 1;

  WITH cand AS (
    SELECT m.id
      FROM fin_movimentacoes m
     WHERE m.company = p_company AND m.data_movimento BETWEEN p_desde AND p_ate
       AND m.updated_at < p_ciclo_iniciado_em
       AND m.omie_ncodmov::text = ANY (p_confirmadas)
       AND m.ausente_omie_desde IS NOT NULL AND m.ausente_omie_desde < p_ciclo_iniciado_em
       AND NOT EXISTS (SELECT 1 FROM fin_conciliacao c WHERE c.mov_id = m.id)
     ORDER BY m.ausente_omie_desde, m.id
     LIMIT v_teto
  ), alvo AS (
    DELETE FROM fin_movimentacoes m
     USING cand
     WHERE m.id = cand.id
    RETURNING m.*
  ), arq AS (
    INSERT INTO fin_movimentacoes_ausentes
      (id, company, omie_ncodmov, data_movimento, categoria_descricao, natureza, valor,
       ausente_omie_desde, ciclo_iniciado_em, linha)
    SELECT a.id, a.company, a.omie_ncodmov, a.data_movimento, a.categoria_descricao, a.natureza, a.valor,
           a.ausente_omie_desde, p_ciclo_iniciado_em, to_jsonb(a)
      FROM alvo a
    ON CONFLICT (id) DO NOTHING
    RETURNING id
  )
  SELECT count(*), count(*) FILTER (WHERE v_fechado_ate IS NOT NULL AND a.data_movimento <= v_fechado_ate)
    INTO v_removidas, v_removidas_fechado
    FROM arq JOIN alvo a ON a.id = arq.id;

  SELECT count(*) INTO v_pendentes
    FROM fin_movimentacoes m
   WHERE m.company = p_company AND m.data_movimento BETWEEN p_desde AND p_ate
     AND m.updated_at < p_ciclo_iniciado_em
     AND m.omie_ncodmov::text = ANY (p_confirmadas)
     AND m.ausente_omie_desde IS NOT NULL AND m.ausente_omie_desde < p_ciclo_iniciado_em
     AND NOT EXISTS (SELECT 1 FROM fin_conciliacao c WHERE c.mov_id = m.id);

  -- 1ª falta: só a candidata que a releitura do título confirmou ausente.
  UPDATE fin_movimentacoes
     SET ausente_omie_desde = now()
   WHERE company = p_company AND data_movimento BETWEEN p_desde AND p_ate
     AND updated_at < p_ciclo_iniciado_em
     AND omie_ncodmov::text = ANY (p_confirmadas)
     AND ausente_omie_desde IS NULL;
  GET DIAGNOSTICS v_novas = ROW_COUNT;

  RETURN jsonb_build_object('contrato', 'ausencia-v2', 'marcou', true,
                            'universo', v_universo, 'vistas', v_vistas, 'revividas', v_revividas,
                            'confirmadas_recebidas', cardinality(p_confirmadas),
                            'primeira_falta', v_novas, 'removidas', v_removidas, 'retidas_conciliacao', v_retidas,
                            'teto_remocao', v_teto, 'pendentes_remocao', v_pendentes,
                            'removidas_periodo_fechado', v_removidas_fechado, 'fechado_ate', v_fechado_ate);
END
$fn$;

REVOKE ALL ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date, text[]) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date, text[]) FROM anon;
REVOKE ALL ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date, text[]) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.fin_movimentacoes_marcar_ausencia(text, timestamptz, date, date, text[]) TO service_role;

DO $post$
DECLARE
  v_src text;
  f text := 'public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date,text[])';
BEGIN
  IF to_regprocedure('public.fin_movimentacoes_marcar_ausencia(text,timestamptz,date,date)') IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU [V1]: a RPC de 4 argumentos (marca sem confirmacao) continua viva';
  END IF;
  SELECT p.prosrc INTO v_src FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(f);
  IF md5(v_src) IS DISTINCT FROM '1cdd70d7f10feac9058c5bcddf991879' THEN  -- v2 ausente (NULL) também falha
    RAISE EXCEPTION 'POS FALHOU [CORPO]: v2 ausente ou corpo diferente deste arquivo (md5 %)', md5(v_src);
  END IF;
  IF position('v_teto := 0;' in v_src) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU [TETO]: a remocao deixou de estar suspensa';
  END IF;
  IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE')
     OR NOT has_function_privilege('service_role', f, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU [ACL]: EXECUTE fora de service_role-only';
  END IF;
END
$post$;
