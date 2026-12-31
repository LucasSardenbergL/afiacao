-- ============================================================================================================
-- Disparo sem desfecho no Omie segura a compra do item.
--
-- Quando o Omie recebe o pedido e a resposta se perde, o app grava falha_envio e mantém a marca disparo_claim_em. O motor
-- não conta falha_envio como a caminho, então recomprava o item na rodada seguinte = compra em dobro. Agora o item fica
-- bloqueado, no motor e na oportunidade, pela mesma função que já segura o envio incerto ao portal (regra do Lucas,
-- 2026-12-27: melhor faltar compra do que vir em dobro). Falha ANTES de chamar o Omie não tem marca e segue sendo recomprada.
--
-- A saída muda junto, senão não haveria nenhuma: encerrar a pendência exigia que o item JÁ estivesse recomprado, o que o
-- bloqueio impede. No lugar disso, o claim passa a carimbar a ÚLTIMA tentativa, e encerrar exige 15 min sem nenhuma.
--
-- Mais dois buracos do mesmo re-disparo (Codex, 2026-12-29): o claim não disputava a trava do motor, que podia estar no meio
-- da rodada e recomprar o item; e o pedido com mais de 7 dias, re-disparado, sumia do a caminho até o estoque ser relido.
--
-- Corpos = os vivos em prod (md5 na PRE) + os trechos acima. Só o banco: vale já com a edge v1.28.
-- Prova: db/test-disparo-sem-desfecho-segura-compra.sh
-- ============================================================================================================

DO $trava$
BEGIN
  IF to_regprocedure('public.reposicao_skus_em_envio(text)') IS NOT NULL THEN ALTER FUNCTION public.reposicao_skus_em_envio(text) STABLE; END IF;
  IF to_regprocedure('public.reposicao_claim_disparo(bigint, text)') IS NOT NULL THEN ALTER FUNCTION public.reposicao_claim_disparo(bigint, text) VOLATILE; END IF;
  IF to_regprocedure('public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text)') IS NOT NULL THEN ALTER FUNCTION public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text) VOLATILE; END IF;
END
$trava$;

-- ── PRE: corpo vivo ∈ {predecessor revisado, este}. Ausente ou outro ABORTA ──
DO $pre$
DECLARE r record; v text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.reposicao_skus_em_envio(text)', '769236e95462602c0d87ed7260b582d2', '46534825c5a4725cc0c90f08172e85ab'),
    ('public.reposicao_claim_disparo(bigint, text)', '29220979b99f9520183abb68d9ae5301', '81341bb38e0581d1f91fed3db0734fa4'),
    ('public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text)', '1ae38f591a8d24ae2423268cc215cea6', '7eb3592f77c99d91344d307cd7ab94f0')
  ) x(f, antes, depois) LOOP
    v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f));
    IF v IS NULL OR v NOT IN (r.antes, r.depois) THEN
      RAISE EXCEPTION 'PRE FALHOU: % viva (md5 %) não é a revisada nem esta — reconcilie antes de aplicar', r.f, v;
    END IF;
  END LOOP;
END
$pre$;

ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS disparo_claim_ultimo_em timestamptz;
COMMENT ON COLUMN public.pedido_compra_sugerido.disparo_claim_ultimo_em IS
  'Última vez que um disparo reivindicou o pedido para chamar o Omie (disparo_claim_em guarda a primeira). Escrita por reposicao_claim_disparo; reposicao_encerrar_disparo_sem_po exige 15 min desde ela.';
-- Pendência que já existe: o claim anterior não dizia quando foi a última tentativa, que pode estar em voo agora. Conta daqui.
UPDATE public.pedido_compra_sugerido SET disparo_claim_ultimo_em = clock_timestamp()
 WHERE disparo_claim_em IS NOT NULL AND disparo_claim_ultimo_em IS NULL;

CREATE OR REPLACE FUNCTION public.reposicao_skus_em_envio(p_empresa text)
 RETURNS TABLE(sku text)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  -- UNION (não ALL): cada SKU entra uma vez, então cadeia e ciclo de substituição terminam.
  WITH RECURSIVE alcance(sku) AS (
    SELECT i.sku_codigo_omie::text
      FROM public.pedido_compra_sugerido p
      JOIN public.pedido_compra_item i ON i.pedido_id = p.id
     WHERE p.empresa = p_empresa
       AND ((
       -- os dois últimos: a fábrica pode ter recebido e ninguém confirmou (regra do Lucas, 2026-12-27). Segura até
       -- conciliar (vira sucesso_portal com protocolo e conta como a caminho). cancelar_pedido_sugerido recusa este estado.
           p.status_envio_portal IN ('enviando_portal', 'indeterminado_requer_conciliacao', 'aceito_portal_sem_protocolo')
       AND p.status NOT IN ('cancelado', 'expirado_sem_aprovacao')
       -- com nº no Omie o portal já respondeu e o pedido está no pendente do Omie
       AND NULLIF(btrim(p.omie_pedido_compra_numero), '') IS NULL
       ) OR (
       -- [DISPARO SEM DESFECHO] a edge chamou (ou ia chamar) o Omie e a resposta não ficou registrada: o pedido de compra
       -- pode existir. Segura até registrar o PO, ou até o Omie negar e a pendência ser encerrada. O aprovado entra
       -- porque pode virar falha no meio da rodada do motor. Protocolo do portal não dispensa: o motor lê esta lista antes de
       -- somar o a caminho, e o PO registrado entre as duas leituras sumiria das duas.
           p.disparo_claim_em IS NOT NULL
       AND p.status IN ('aprovado_aguardando_disparo', 'falha_envio')
       AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_numero), ''), '0') = '0'
       AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_id), ''), '0') = '0'
       ) OR (
       -- [RE-DISPARADO FORA DA JANELA] o motor conta o disparado como a caminho por 7 dias do ciclo; depois disso confia no
       -- pendente do Omie, que só traz este PO quando o estoque do item for relido (1 h de folga: o sync lê antes de gravar).
       -- Sem prazo: sync parado não é prova de que a compra não existe.
           p.status IN ('disparado', 'disparado_simulado')
       AND p.data_ciclo <= (now() AT TIME ZONE 'America/Sao_Paulo')::date - 6
       AND NOT EXISTS (SELECT 1 FROM public.sku_estoque_atual e
                        WHERE e.empresa = p.empresa AND e.sku_codigo_omie = i.sku_codigo_omie::text
                          AND e.ultima_sincronizacao - interval '1 hour' > p.omie_registrado_em)
       ))
    UNION
    SELECT v.para
      FROM alcance a
      JOIN (
        -- o código antigo e o que o substituiu atendem a mesma demanda, nos dois sentidos
        SELECT btrim(s.sku_codigo_antigo) AS de, btrim(s.sku_codigo_novo) AS para
          FROM public.sku_substituicao s
         WHERE s.empresa = p_empresa AND s.status = 'aplicada' AND s.acao_parametros = 'consolidar_demanda'
        UNION ALL
        SELECT btrim(s.sku_codigo_novo), btrim(s.sku_codigo_antigo)
          FROM public.sku_substituicao s
         WHERE s.empresa = p_empresa AND s.status = 'aplicada' AND s.acao_parametros = 'consolidar_demanda'
        UNION ALL
        -- embalagens do mesmo grupo (inclui a política WP)
        SELECT meu.sku_codigo_omie::text, par.sku_codigo_omie::text
          FROM public.sku_embalagem_equivalencia meu
          JOIN public.sku_embalagem_equivalencia par ON par.empresa = meu.empresa AND par.grupo_id = meu.grupo_id AND par.ativo
         WHERE meu.empresa = lower(p_empresa) AND meu.ativo
      ) v ON v.de = a.sku
  )
  SELECT alcance.sku FROM alcance WHERE alcance.sku IS NOT NULL
$function$;

CREATE OR REPLACE FUNCTION public.reposicao_claim_disparo(p_pedido_id bigint, p_origem text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
 SET lock_timeout TO '3s'
AS $function$
DECLARE
  v_status text;
  v_desde  timestamptz;
  v_atual  text;
  v_cod    text;
  v_sprot  text;
  v_sem    timestamptz;
  v_claim  timestamptz;
  v_div    bigint;
  v_canc_ev timestamptz;
  v_proto_lock text;
  v_empresa text;
  v_novos bigint[];
BEGIN
  -- ⚠️ O guard e a escrita são UMA instrução. Não separe: o `status IN (…)`, o veto de cancelado no portal e o da
  -- divergência portal × app (5.2) presos a ESTE WHERE são o que faz o Postgres re-avaliá-los contra a linha
  -- recém-commitada (EvalPlanQual, READ COMMITTED). Movê-los para um SELECT acima reabre o Cenário B.
  -- `atualizado_em` NÃO é tocado.
  -- [CLAIM-LOCK-PROTOCOLO] Codex 2 (rodada 2, P1): a MESMA advisory lock da importação e da evidência "6", ANTES do
  -- UPDATE. Sem ela, um claim que espera a trava da LINHA reavalia só a linha (EvalPlanQual) e não enxerga a evidência
  -- que commitou nesse meio; com ela, o UPDATE abaixo começa depois de qualquer INSERT de "6" em voo — snapshot novo.
  -- [TRAVA DO MOTOR] vem primeiro (mesma ordem de sayerlack_importar_pedido_portal). O gerador lê o que está em envio no
  -- começo e compra no fim: sem ela, um claim no meio da rodada não era visto e as duas compras valiam.
  SELECT empresa INTO v_empresa FROM pedido_compra_sugerido WHERE id = p_pedido_id;
  IF v_empresa IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('gerar_pedidos_sugeridos_ciclo:' || lower(v_empresa)));
  END IF;
  -- Com a trava na mão, a recompra que a rodada anterior acabou de gravar já aparece.
  SELECT r.pedidos_novos INTO v_novos FROM public.reposicao_falha_recomprada(ARRAY[p_pedido_id]) r WHERE r.bloqueado;
  IF v_novos IS NOT NULL THEN
    SELECT status, disparo_claim_em INTO v_atual, v_claim FROM pedido_compra_sugerido WHERE id = p_pedido_id;
    RETURN jsonb_build_object('claimed', false, 'pedido_id', p_pedido_id, 'status', v_atual,
      'bloqueio', 'recomprado', 'pendente_desde', v_claim,
      'motivo', 'itens já recomprados no pedido #' || array_to_string(v_novos, ', #') || ': disparar este compraria em dobro');
  END IF;

  SELECT NULLIF(btrim(COALESCE(portal_protocolo, '')), '') INTO v_proto_lock FROM pedido_compra_sugerido WHERE id = p_pedido_id;
  IF v_proto_lock IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext('sayerlack_importar_pedido_portal:' || v_proto_lock));
  END IF;

  UPDATE pedido_compra_sugerido
     SET disparo_claim_em  = COALESCE(disparo_claim_em, NOW()),
         -- [ÚLTIMA TENTATIVA] a de cima guarda a PRIMEIRA. Sem esta, encerrar a pendência não veria quem reivindicou agora.
         -- clock_timestamp: a espera pela trava acima não pode envelhecer a marca.
         disparo_claim_ultimo_em = clock_timestamp(),
         disparo_claim_por = COALESCE(disparo_claim_por,
                                      left(COALESCE(NULLIF(btrim(p_origem), ''), 'edge'), 120))
   WHERE id = p_pedido_id
     AND status IN ('aprovado_aguardando_disparo', 'falha_envio')
     AND portal_situacao_codigo IS DISTINCT FROM '6'
     AND portal_divergencia_aberta_id IS NULL
     -- [CANCELADO-NA-EVIDENCIA] Codex 2 (rodada 1, P1-1): pedido importado e cancelado no portal por OUTRA leitura
     -- posterior à que o criou — o veto que o registrador da situação não conseguiu gravar (o pedido não existia).
     -- Importado (importado_portal_em) com marco NULL = edge ≤ v1.15 pelo wrapper: sem ordem possível, qualquer "6"
     -- registrado veta (Codex rodada 3, P1) — salvo re-aberto depois.
     AND NOT (importado_portal_em IS NOT NULL AND EXISTS (SELECT 1 FROM public.sayerlack_portal_evidencia e
                  WHERE e.protocolo = btrim(pedido_compra_sugerido.portal_protocolo)
                    AND e.situacao_codigo = '6'
                    AND (pedido_compra_sugerido.importado_portal_lido_de IS NULL
                         OR e.lido_ate > pedido_compra_sugerido.importado_portal_lido_de)
                    -- Re-aberto no portal (Codex rodada 2, P2): leitura POSTERIOR ao cancelamento com outra situação.
                    AND NOT EXISTS (SELECT 1 FROM public.sayerlack_portal_evidencia z
                                     WHERE z.protocolo = e.protocolo AND z.situacao_codigo IS DISTINCT FROM '6'
                                       AND z.situacao_codigo IS NOT NULL AND z.lido_de > e.lido_ate)))
  RETURNING status, disparo_claim_em INTO v_status, v_desde;

  IF v_status IS NOT NULL THEN
    RETURN jsonb_build_object('claimed', true, 'pedido_id', p_pedido_id,
                              'status', v_status, 'desde', v_desde);
  END IF;

  -- 0 linhas. A DECISÃO já foi tomada acima — esta leitura só MONTA A MENSAGEM.
  SELECT status, portal_situacao_codigo, portal_situacao_protocolo, portal_situacao_em, disparo_claim_em,
         portal_divergencia_aberta_id
    INTO v_atual, v_cod, v_sprot, v_sem, v_claim, v_div
    FROM pedido_compra_sugerido WHERE id = p_pedido_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('claimed', false, 'pedido_id', p_pedido_id,
                              'motivo', 'pedido não encontrado');
  END IF;

  SELECT max(e.lido_ate) INTO v_canc_ev
    FROM public.pedido_compra_sugerido p
    JOIN public.sayerlack_portal_evidencia e
      ON e.protocolo = btrim(p.portal_protocolo) AND e.situacao_codigo = '6'
     AND (p.importado_portal_lido_de IS NULL OR e.lido_ate > p.importado_portal_lido_de)
   WHERE p.id = p_pedido_id
     AND p.importado_portal_em IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.sayerlack_portal_evidencia z
                      WHERE z.protocolo = e.protocolo AND z.situacao_codigo IS DISTINCT FROM '6'
                        AND z.situacao_codigo IS NOT NULL AND z.lido_de > e.lido_ate);
  IF v_canc_ev IS NOT NULL AND v_atual IN ('aprovado_aguardando_disparo', 'falha_envio') THEN
    RETURN jsonb_build_object(
      'claimed', false, 'pedido_id', p_pedido_id, 'status', v_atual,
      'bloqueio', 'cancelado_no_portal', 'pendente_desde', v_claim, 'situacao_em', v_canc_ev,
      'motivo', 'pedido cancelado no portal Sayerlack (lido por outra leitura em ' ||
                to_char(v_canc_ev AT TIME ZONE 'America/Sao_Paulo', 'DD/MM HH24:MI') || ', depois da que o importou): disparo bloqueado'
    );
  END IF;

  IF v_cod = '6' AND v_atual IN ('aprovado_aguardando_disparo', 'falha_envio') THEN
    -- `pendente_desde` não nulo = uma tentativa anterior abriu a pendência e não chegou ao desfecho: pode haver
    -- PO no Omie com resposta perdida. A edge concilia SÓ POR CONSULTA (nunca IncluirPedCompra).
    RETURN jsonb_build_object(
      'claimed', false, 'pedido_id', p_pedido_id, 'status', v_atual,
      'bloqueio', 'cancelado_no_portal', 'pendente_desde', v_claim, 'situacao_em', v_sem,
      'motivo', 'pedido cancelado no portal Sayerlack (protocolo ' || COALESCE(v_sprot, '?') ||
                ', lido em ' || COALESCE(to_char(v_sem AT TIME ZONE 'America/Sao_Paulo', 'DD/MM HH24:MI'), '?') ||
                '): disparo bloqueado'
    );
  END IF;

  IF v_div IS NOT NULL AND v_atual IN ('aprovado_aguardando_disparo', 'falha_envio') THEN
    -- Idem: com pendência aberta (`pendente_desde`), a edge concilia SÓ POR CONSULTA — repetir o IncluirPedCompra
    -- mandaria ao Omie o pedido antigo que o portal já não tem.
    RETURN jsonb_build_object(
      'claimed', false, 'pedido_id', p_pedido_id, 'status', v_atual,
      'bloqueio', 'alterado_no_portal', 'pendente_desde', v_claim, 'divergencia_id', v_div,
      'motivo', 'pedido alterado no portal Sayerlack (divergência #' || v_div ||
                ' com o pedido do app): disparo bloqueado até aceitar o portal ou o portal voltar'
    );
  END IF;

  RETURN jsonb_build_object(
    'claimed', false, 'pedido_id', p_pedido_id, 'status', v_atual,
    'motivo', 'pedido não está mais disparável (status atual: '
              || COALESCE(v_atual, '(desconhecido)') || ')'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.reposicao_encerrar_disparo_sem_po(p_pedido_id bigint, p_pendente_desde timestamp with time zone, p_fault text)
 RETURNS boolean
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_n integer;
BEGIN
  IF NULLIF(btrim(p_fault), '') IS NULL OR p_pendente_desde IS NULL THEN
    RAISE EXCEPTION 'reposicao_encerrar_disparo_sem_po: falta a negativa do Omie ou o inicio da pendencia' USING ERRCODE = '22023';
  END IF;
  UPDATE public.pedido_compra_sugerido p
     SET disparo_claim_em = NULL,
         disparo_claim_por = NULL,
         resposta_canal = CASE WHEN jsonb_typeof(p.resposta_canal) = 'object' THEN p.resposta_canal ELSE '{}'::jsonb END
           || jsonb_build_object('disparo_encerrado_sem_po', jsonb_build_object(
                'pendente_desde', p.disparo_claim_em, 'por', p.disparo_claim_por, 'fault', left(p_fault, 2000), 'em', now()))
   WHERE p.id = p_pedido_id
     AND p.status = 'falha_envio'
     AND p.disparo_claim_em = p_pendente_desde
     -- Nenhuma execucao em voo pode criar o PO depois da consulta: toda chamada ao Omie passa antes pelo claim, que carimba
     -- disparo_claim_ultimo_em, e a edge vive no maximo 400 s. Quem reivindicar depois daqui abre pendencia nova.
     AND p.disparo_claim_em < now() - interval '15 minutes'
     AND COALESCE(p.disparo_claim_ultimo_em, p.disparo_claim_em) < now() - interval '15 minutes'
     AND p.atualizado_em < now() - interval '15 minutes'
     -- Compra que ja apareceu no portal ou no Omie nao se encerra por aqui.
     AND NULLIF(btrim(p.portal_protocolo), '') IS NULL
     AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_numero), ''), '0') = '0'
     AND COALESCE(NULLIF(btrim(p.omie_pedido_compra_id), ''), '0') = '0'
     AND COALESCE(p.status_envio_portal, 'nao_aplicavel') IN
         ('nao_aplicavel', 'pendente_envio_portal', 'erro_retentavel', 'erro_nao_retentavel', 'falha_envio_portal');
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n = 1;
END;
$function$;

COMMENT ON FUNCTION public.reposicao_skus_em_envio(text) IS
  'SKUs que não podem ser comprados agora: os do pedido que está sendo digitado no portal, cujo resultado lá é incerto ou cujo disparo ao Omie ficou sem desfecho (até conciliar), os códigos que os substituem (ou substituíram) e as embalagens do mesmo grupo. Lida pelos dois geradores.';

DO $pos$
DECLARE r record; v text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.reposicao_skus_em_envio(text)', '769236e95462602c0d87ed7260b582d2', '46534825c5a4725cc0c90f08172e85ab'),
    ('public.reposicao_claim_disparo(bigint, text)', '29220979b99f9520183abb68d9ae5301', '81341bb38e0581d1f91fed3db0734fa4'),
    ('public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text)', '1ae38f591a8d24ae2423268cc215cea6', '7eb3592f77c99d91344d307cd7ab94f0')
  ) x(f, antes, depois) LOOP
    v := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.f));
    IF v IS DISTINCT FROM r.depois THEN RAISE EXCEPTION 'POS-1 FALHOU: % ficou com md5 %', r.f, v; END IF;
    IF has_function_privilege('anon', r.f, 'EXECUTE') OR NOT has_function_privilege('service_role', r.f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS-2 FALHOU: acesso errado em %', r.f;
    END IF;
  END LOOP;
  IF has_function_privilege('authenticated', 'public.reposicao_encerrar_disparo_sem_po(bigint, timestamptz, text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.reposicao_claim_disparo(bigint, text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.reposicao_skus_em_envio(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS-3 FALHOU: reivindicar e encerrar são só do service_role; a lista de itens em envio é lida pelos geradores';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'pedido_compra_sugerido'
                  AND column_name = 'disparo_claim_ultimo_em' AND data_type = 'timestamp with time zone') THEN
    RAISE EXCEPTION 'POS-4 FALHOU: falta disparo_claim_ultimo_em';
  END IF;
  -- O disparo é em lote e sequencial: a espera pela trava não pode comer o tempo da edge. Estourou, o pedido não sai.
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc WHERE oid = to_regprocedure('public.reposicao_claim_disparo(bigint, text)') AND 'lock_timeout=3s' = ANY (proconfig)) THEN
    RAISE EXCEPTION 'POS-7 FALHOU: o claim ficou sem limite de espera pela trava';
  END IF;
  IF EXISTS (SELECT 1 FROM public.pedido_compra_sugerido WHERE disparo_claim_em IS NOT NULL AND disparo_claim_ultimo_em IS NULL) THEN
    RAISE EXCEPTION 'POS-5 FALHOU: pendência antiga sem a data da última tentativa';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(ARRAY['public.gerar_pedidos_sugeridos_ciclo(text,date)', 'public.gerar_pedidos_oportunidade_ciclo(text,date,text[])']) g(f)
              WHERE COALESCE(position('reposicao_skus_em_envio(p_empresa)' IN (SELECT prosrc FROM pg_catalog.pg_proc WHERE oid = to_regprocedure(g.f))), 0) = 0) THEN
    RAISE EXCEPTION 'POS-6 FALHOU: um dos geradores não lê a lista de itens em envio';
  END IF;
  RAISE NOTICE 'DISPARO-SEM-DESFECHO-OK';
END
$pos$;
