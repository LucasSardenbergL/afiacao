-- ============================================================================================================
-- Reposição: fora a Sayerlack, nenhum fornecedor recebe sugestão de compra no sábado nem no domingo (Lucas, 2026-12-27).
--
-- A 20261227230000 pausou todos a partir de sábado 12:00, a hora em que o portal da Sayerlack fecha. Os outros não atendem no
-- sábado inteiro: para eles a pausa começa sábado 00:00. A Sayerlack segue até 12:00; todos voltam segunda 06:00 (SP), e a
-- rodada das 06:15 recalcula. Só esta função muda; sayerlack_retry_orfaos só olha pedido da Sayerlack e não muda.
--
-- Prova: db/test-sayerlack-portal-fechado.sh (seção "sábado inteiro"). Idempotente; PRE anti-deriva → CREATE → PÓS.
-- ============================================================================================================
DO $pre$
DECLARE
  v_vivo text := (SELECT p.prosrc FROM pg_catalog.pg_proc p
                   WHERE p.oid = to_regprocedure('public.reposicao_portal_fechado_para(text, text, timestamptz)'));
BEGIN
  IF v_vivo IS NULL OR NOT (md5(v_vivo) = ANY (ARRAY['40b2dcc25dab18d0eb9c9c9d13a81f05', 'b5831d3c2247b5f919b31b1b25ecd1f7'])) THEN
    RAISE EXCEPTION 'PRE FALHOU: reposicao_portal_fechado_para viva (md5 %) não é a predecessora revisada nem esta', md5(v_vivo);
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.reposicao_portal_fechado_para(p_empresa text, p_fornecedor_nome text, p_momento timestamptz)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- Todo fornecedor da OBEN: sábado inteiro, menos a Sayerlack, que recebe até 12:00. dow: 0 domingo · 1 segunda · 6 sábado. NULL em qualquer entrada = não bloqueia, como na edge.
  SELECT COALESCE(p_empresa = 'OBEN' AND p_fornecedor_nome IS NOT NULL
                  AND CASE extract(dow FROM sp.t) WHEN 0 THEN true
                                                  WHEN 6 THEN p_fornecedor_nome NOT ILIKE '%SAYERLACK%' OR extract(hour FROM sp.t) >= 12
                                                  WHEN 1 THEN extract(hour FROM sp.t) < 6
                                                  ELSE false END, false)
    FROM (SELECT p_momento AT TIME ZONE 'America/Sao_Paulo' AS t) sp
$function$;
REVOKE ALL ON FUNCTION public.reposicao_portal_fechado_para(text, text, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reposicao_portal_fechado_para(text, text, timestamptz) TO authenticated, service_role;
COMMENT ON FUNCTION public.reposicao_portal_fechado_para(text, text, timestamptz) IS
  'true = os geradores não sugerem compra deste fornecedor da OBEN no momento dado: de sábado 00:00 (Sayerlack: 12:00, quando o portal fecha) a segunda 06:00, SP.';

DO $pos$
BEGIN
  IF has_function_privilege('anon', 'public.reposicao_portal_fechado_para(text, text, timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.reposicao_portal_fechado_para(text, text, timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.reposicao_portal_fechado_para(text, text, timestamptz)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-SI1 FALHOU: acesso errado em reposicao_portal_fechado_para';
  END IF;
  IF (SELECT string_agg(public.reposicao_portal_fechado_para('OBEN', f.forn, h.t::timestamptz)::text, ' ' ORDER BY f.n, h.n)
        FROM (VALUES (1, 'RENNER SAYERLACK S/A'), (2, 'MIRKA BRASIL LTDA')) AS f(n, forn)
       CROSS JOIN (VALUES (1, '2026-12-25 23:59:59-03'), (2, '2026-12-26 00:00:00-03'), (3, '2026-12-26 11:59:59-03'),
                          (4, '2026-12-26 12:00:00-03'), (5, '2026-12-28 05:59:59-03'), (6, '2026-12-28 06:00:00-03')) AS h(n, t))
     IS DISTINCT FROM 'false false false true true false false true true true true false' THEN
    RAISE EXCEPTION 'POS-SI2 FALHOU: a janela responde errado (sugere no fim de semana ou trava dia útil)';
  END IF;
  RAISE NOTICE 'SABADO-INTEIRO-SEM-COMPRA-OK';
END
$pos$;
