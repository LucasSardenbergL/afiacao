-- ============================================================
-- Crédito · alerta de pedido do Omie — resumo diário também por E-MAIL, com piso de R$ 500
--
-- Por quê: o alerta (20261202120000 / 20261202210000) roda a cada 15 min, mas só fala por push e o
-- app tem 0 assinaturas de push → o resumo diário sai `sem_canal` todo dia desde 05/12 e ninguém
-- recebe. O e-mail (fornecedor_alerta → edge dispatch-notifications, tipo 'outro') é o único canal
-- provado vivo. E sem piso o alerta é ruído: um grupo com R$ 114 vencidos gerou 42 alertas em 2
-- semanas. Decisão (Claude + 2ª opinião Fable, delegada pelo founder em 09/12): piso de R$ 500 de
-- vencido 60+ somado no grupo, SÓ na camada do e-mail — a decisão sombra continua gravando piso 0
-- (dá para re-medir qualquer corte) e a trava (venda_gate_credito_grupo) não muda.
--
-- O que muda em private.credito_alerta_omie_resumo_diario():
--   • tudo o que já fazia fica igual (colunas do resumo, push aos aprovadores, status do push);
--   • NOVO: se houver ≥ 1 grupo acima do piso OU com valor a confirmar, enfileira 1 e-mail ao dono:
--       1 linha por grupo (pedidos em aberto, valor, vencido, vencimento mais antigo), não por pedido;
--       seção "valor a confirmar" (valor_indeterminado ou sem decisão — ausente ≠ zero, nunca abaixo
--       do piso por falta de número); rodapé com nº de grupos abaixo do piso e o R$ somado;
--   • NOVO: policy RESTRICTIVE em fornecedor_alerta: a linha deste e-mail (tipo_alerta
--       'credito_omie_resumo') só é lida por quem vê a carteira completa (régua das tabelas de crédito);
--   • NOVO: credito_alerta_omie_resumo.email_alerta_id guarda o id do e-mail (sensor: dá para medir
--       entrega e, depois, ação por linha).
--
-- Caminho de apply: SQL Editor (este arquivo traz BEGIN/COMMIT) — postcondição no fim.
-- ============================================================
BEGIN;

-- TRAVA, antes de ler: ALTER sem efeito na função que a PRE guarda e que este arquivo recria.
DO $trava$
BEGIN
  IF to_regprocedure('private.credito_alerta_omie_resumo_diario()') IS NOT NULL THEN
    ALTER FUNCTION private.credito_alerta_omie_resumo_diario() VOLATILE;
  END IF;
END
$trava$;

-- PRE: o corpo vivo tem de ser o predecessor revisado (PROD em 09/12) ou este. Ausente ABORTA.
DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
                   WHERE p.oid = to_regprocedure('private.credito_alerta_omie_resumo_diario()'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('1da34c8ce2252f8d7847eef505493364', '84a90eac2ecc353aedbd594634f8c512') THEN
    RAISE EXCEPTION 'PRE FALHOU: credito_alerta_omie_resumo_diario vivo (md5 %) não é o predecessor revisado nem este — outra mudança entrou; reconciliar antes de aplicar', v_vivo;
  END IF;
END
$pre$;

ALTER TABLE public.credito_alerta_omie_resumo
  ADD COLUMN IF NOT EXISTS email_alerta_id bigint;

COMMENT ON COLUMN public.credito_alerta_omie_resumo.email_alerta_id IS
  'fornecedor_alerta.id do e-mail diário ao dono (NULL = não havia grupo acima do piso nem a confirmar).';

-- A lista nomeia devedores: em fornecedor_alerta (que todo employee lê) a linha deste e-mail fica
-- visível só a quem vê a carteira completa — a mesma régua das tabelas de crédito. RESTRICTIVE soma às
-- policies existentes sem mexer nelas; o despachante (service_role, BYPASSRLS) não é afetado.
DROP POLICY IF EXISTS "fornecedor_alerta_credito_so_gestor" ON public.fornecedor_alerta;
CREATE POLICY "fornecedor_alerta_credito_so_gestor" ON public.fornecedor_alerta
  AS RESTRICTIVE FOR SELECT
  USING (tipo_alerta IS DISTINCT FROM 'credito_omie_resumo'
         OR (SELECT private.pode_ver_carteira_completa((SELECT auth.uid()))));

CREATE OR REPLACE FUNCTION private.credito_alerta_omie_resumo_diario()
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_dia date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_id uuid := gen_random_uuid();
  v_piso constant numeric := 500;
  v_dest uuid[];
  v_canal text;
  v_status text;
  v_ab integer;
  v_novos integer;
  v_pvs integer;
  v_valor numeric;
  v_top jsonb;
  v_am record;
  v_rod record;
  v_em record;
  v_email_id bigint;
  v_msg text;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('credito.alerta_omie'));
  IF EXISTS (SELECT 1 FROM public.credito_alerta_omie_resumo WHERE dia = v_dia) THEN
    RETURN 'ja_existe';
  END IF;
  -- a ÚLTIMA rodada tem de ter terminado OK, sem erro, há ≤ 30 min: senão as tabelas podem não ter
  -- medido os PVs de hoje e o resumo selaria um zero fabricado. Nada é gravado: o cron tenta de novo.
  SELECT r.status, r.erros, r.terminado_em INTO v_rod
    FROM public.credito_alerta_omie_rodada r ORDER BY r.iniciado_em DESC LIMIT 1;
  IF NOT FOUND OR v_rod.status IS DISTINCT FROM 'ok' OR v_rod.erros IS DISTINCT FROM 0
     OR v_rod.terminado_em IS NULL OR v_rod.terminado_em < now() - interval '30 minutes' THEN
    RETURN 'sem_rodada_recente';
  END IF;

  WITH pend AS (
    SELECT ep.id, ep.grupo_user_id, count(*)::integer AS pvs, sum(p.valor_brl) AS valor
      FROM public.credito_alerta_omie_episodio ep
      JOIN public.credito_alerta_omie_pv p ON p.episodio_id = ep.id AND p.desfecho IS NULL
     WHERE ep.status = 'aberto'
     GROUP BY ep.id, ep.grupo_user_id
  )
  SELECT count(*)::integer, COALESCE(sum(pvs), 0)::integer, COALESCE(sum(valor), 0),
         COALESCE((SELECT jsonb_agg(t ORDER BY t.valor_brl DESC, t.grupo_user_id)
                     FROM (SELECT x.grupo_user_id, COALESCE(pr.razao_social, pr.name) AS nome,
                                  x.pvs, x.valor AS valor_brl
                             FROM pend x
                             LEFT JOIN public.profiles pr ON pr.user_id = x.grupo_user_id
                            ORDER BY x.valor DESC, x.grupo_user_id LIMIT 5) t), '[]'::jsonb)
    INTO v_ab, v_pvs, v_valor, v_top
    FROM pend;
  SELECT count(*)::integer INTO v_novos FROM public.credito_alerta_omie_episodio
   WHERE aberto_em > now() - interval '24 hours';
  SELECT * INTO v_am FROM private.credito_alerta_omie_amarelo();

  SELECT array_agg(x.user_id ORDER BY x.user_id) INTO v_dest FROM public.credito_aprovador x;
  v_canal := CASE
    WHEN v_dest IS NULL THEN 'sem_destinatario'
    WHEN NOT EXISTS (SELECT 1 FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET'
                      AND COALESCE(decrypted_secret, '') <> '') THEN 'sem_cron_secret'
    WHEN NOT EXISTS (SELECT 1 FROM public.push_subscriptions ps WHERE ps.user_id = ANY (v_dest)) THEN 'sem_assinatura_push'
  END;
  IF v_ab = 0 AND v_am.pvs = 0 THEN
    v_status := 'sem_conteudo'; v_canal := NULL;
  ELSIF v_canal IS NOT NULL THEN
    v_status := 'sem_canal';
  ELSE
    v_status := 'enfileirado';
    PERFORM public._push_enviar(v_dest, 'Crédito: resumo dos pedidos do Omie',
      format('🔴 %s cliente(s) com vencido > 60 d · R$ %s em pedidos abertos · 🟡 %s pedido(s) sem limite',
             v_ab, translate(to_char(v_valor, 'FM999,999,990.00'), ',.', '.,'), v_am.pvs),
      '/credito/fila?aba=omie', 'credito-omie-resumo');
  END IF;

  -- E-mail ao dono: 1 linha por grupo, só episódios que o tick hoje confirma 🔴 (mesmo filtro
  -- ultimo_motivo do envio do tick). O vencido vem da decisão 🔴 mais recente entre os PVs pendentes
  -- do episódio (mesma origem do tick), com a data dessa posição. Sem número → "a confirmar"
  -- (ausente ≠ zero: nunca cai abaixo do piso por falta de número). Entradas validadas com
  -- pg_input_is_valid: dado ruim degrada o texto, nunca derruba o resumo do dia.
  WITH pend AS (
    SELECT ep.grupo_user_id, min(ep.aberto_em) AS aberto_em, count(*)::integer AS pvs,
           sum(p.valor_brl) AS valor, array_agg(p.decisao_id) FILTER (WHERE p.decisao_id IS NOT NULL) AS decs
      FROM public.credito_alerta_omie_episodio ep
      JOIN public.credito_alerta_omie_pv p ON p.episodio_id = ep.id AND p.desfecho IS NULL
     WHERE ep.status = 'aberto' AND ep.ultimo_motivo = 'piso_vencido_60d'
     GROUP BY ep.grupo_user_id
  ), dec AS (
    SELECT DISTINCT ON (x.grupo_user_id) x.grupo_user_id, d.piso,
           (d.avaliado_em AT TIME ZONE 'America/Sao_Paulo')::date AS posicao
      FROM pend x
      JOIN public.credito_sombra_decisao d ON d.id = ANY (x.decs) AND d.motivo = 'piso_vencido_60d'
     ORDER BY x.grupo_user_id, d.avaliado_em DESC, d.id DESC
  ), cls AS (
    SELECT x.grupo_user_id, x.pvs, x.valor, x.aberto_em, d.posicao, (d.grupo_user_id IS NOT NULL) AS tem_dec,
           COALESCE(NULLIF(btrim(pr.razao_social), ''), NULLIF(btrim(pr.name), ''), 'cliente sem nome') AS nome,
           CASE WHEN pg_input_is_valid(d.piso ->> 'vencido', 'numeric')
                THEN (d.piso ->> 'vencido')::numeric END AS vencido,
           CASE WHEN pg_input_is_valid(d.piso ->> 'vencimento_mais_antigo', 'date')
                THEN (d.piso ->> 'vencimento_mais_antigo')::date END AS venc_antigo,
           (d.piso ->> 'valor_indeterminado') = 'true' AS indet
      FROM pend x
      LEFT JOIN dec d ON d.grupo_user_id = x.grupo_user_id
      LEFT JOIN public.profiles pr ON pr.user_id = x.grupo_user_id
  ), cls2 AS (
    SELECT c.*,
           CASE WHEN NOT c.tem_dec OR c.indet IS TRUE OR c.vencido IS NULL THEN 'confirmar'
                WHEN c.vencido >= v_piso THEN 'acima'
                ELSE 'abaixo' END AS classe,
           format('• %s%s — %s pedido(s) em aberto, %s',
                  c.nome,
                  CASE WHEN c.aberto_em > now() - interval '24 hours' THEN ' [novo]' ELSE '' END,
                  c.pvs,
                  COALESCE('R$ ' || translate(to_char(c.valor, 'FM999,999,990.00'), ',.', '.,'), 'valor a confirmar')) AS base,
           CASE WHEN c.posicao < v_dia THEN format(' (posição de %s)', to_char(c.posicao, 'DD/MM')) ELSE '' END AS pos
      FROM cls c
  )
  SELECT count(*) FILTER (WHERE classe = 'acima')::integer AS n_acima,
         count(*) FILTER (WHERE classe = 'confirmar')::integer AS n_conf,
         count(*) FILTER (WHERE classe = 'abaixo')::integer AS n_abaixo,
         COALESCE(sum(vencido) FILTER (WHERE classe = 'abaixo'), 0) AS v_abaixo,
         string_agg(base || format(' · vencido R$ %s desde %s',
                                   translate(to_char(vencido, 'FM999,999,990.00'), ',.', '.,'),
                                   COALESCE(to_char(venc_antigo, 'DD/MM/YYYY'), 'data a confirmar')) || pos,
                    E'\n' ORDER BY vencido DESC, valor DESC NULLS LAST, grupo_user_id) FILTER (WHERE classe = 'acima') AS l_acima,
         string_agg(base || CASE WHEN tem_dec
                                 THEN format(' · vencido comprovado desde %s, valor a confirmar',
                                             COALESCE(to_char(venc_antigo, 'DD/MM/YYYY'), 'data a confirmar')) || pos
                                 ELSE ' · sem posição de crédito registrada, conferir' END,
                    E'\n' ORDER BY valor DESC NULLS LAST, grupo_user_id) FILTER (WHERE classe = 'confirmar') AS l_conf
    INTO v_em
    FROM cls2;

  IF COALESCE(v_em.n_acima, 0) + COALESCE(v_em.n_conf, 0) > 0 THEN
    v_msg := format('Pedidos digitados no Omie, ainda em aberto, de clientes com título vencido há mais de '
                    '60 dias (dívida somada no grupo; lista a partir de R$ %s vencidos).',
                    translate(to_char(v_piso, 'FM999,999,990'), ',', '.'));
    IF v_em.n_acima > 0 THEN
      v_msg := v_msg || E'\n\n' || v_em.l_acima;
    END IF;
    IF v_em.n_conf > 0 THEN
      v_msg := v_msg || E'\n\nValor a confirmar:\n' || v_em.l_conf;
    END IF;
    IF v_em.n_abaixo > 0 THEN
      v_msg := v_msg || format(E'\n\nAbaixo do piso (não listados): %s cliente(s), R$ %s vencidos no total.',
                               v_em.n_abaixo, translate(to_char(v_em.v_abaixo, 'FM999,999,990.00'), ',.', '.,'));
    END IF;
    IF v_am.pvs > 0 THEN
      v_msg := v_msg || format(E'\n🟡 %s pedido(s) de clientes sem limite de crédito aprovado.', v_am.pvs);
    END IF;
    v_msg := v_msg || E'\n\nDetalhe no app: Crédito → Fila → aba Omie (/credito/fila?aba=omie).';

    INSERT INTO public.fornecedor_alerta (empresa, tipo, tipo_alerta, severidade, titulo, mensagem, status)
    VALUES ('grupo', 'outro', 'credito_omie_resumo', 'atencao',
            format('Crédito: %s cliente(s) devendo há 60+ dias com pedido em aberto (%s)',
                   v_em.n_acima + v_em.n_conf, to_char(v_dia, 'DD/MM')),
            v_msg, 'pendente_notificacao')
    RETURNING id INTO v_email_id;
  END IF;

  PERFORM public.credito_portao(v_id::text);
  INSERT INTO public.credito_alerta_omie_resumo
    (id, dia, episodios_abertos, episodios_novos_24h, pvs_pendentes, valor_pendente_brl, top5,
     amarelo_pvs, amarelo_grupos, amarelo_valor_brl, destinatarios, status, motivo_sem_canal,
     email_alerta_id)
  VALUES (v_id, v_dia, v_ab, v_novos, v_pvs, v_valor, v_top, v_am.pvs, v_am.grupos, v_am.valor_brl,
          COALESCE(v_dest, '{}'), v_status, v_canal, v_email_id);
  PERFORM public.credito_portao(NULL);
  RETURN v_status;
END;
$function$;

-- PÓS: corpo novo vivo, coluna presente, ACL preservado (REPLACE não reseta; conferimos mesmo assim).
DO $post$
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = to_regprocedure('private.credito_alerta_omie_resumo_diario()')) IS DISTINCT FROM '84a90eac2ecc353aedbd594634f8c512' THEN
    RAISE EXCEPTION 'PÓS FALHOU: credito_alerta_omie_resumo_diario não ficou com o corpo deste arquivo';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'credito_alerta_omie_resumo'
                    AND column_name = 'email_alerta_id' AND data_type = 'bigint') THEN
    RAISE EXCEPTION 'PÓS FALHOU: coluna credito_alerta_omie_resumo.email_alerta_id ausente';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policy pol
                  WHERE pol.polrelid = 'public.fornecedor_alerta'::regclass
                    AND pol.polname = 'fornecedor_alerta_credito_so_gestor'
                    AND NOT pol.polpermissive AND pol.polcmd = 'r') THEN
    RAISE EXCEPTION 'PÓS FALHOU: policy restritiva fornecedor_alerta_credito_so_gestor ausente';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.fornecedor_alerta'::regclass) THEN
    RAISE EXCEPTION 'PÓS FALHOU: RLS desligada em fornecedor_alerta — a policy restritiva não vale';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
              WHERE p.oid = to_regprocedure('private.credito_alerta_omie_resumo_diario()')
                AND (p.proacl IS NULL OR p.proacl::text <> '{postgres=X/postgres}')) THEN
    RAISE EXCEPTION 'PÓS FALHOU: ACL de credito_alerta_omie_resumo_diario mudou (esperado só postgres)';
  END IF;
END
$post$;

COMMIT;
