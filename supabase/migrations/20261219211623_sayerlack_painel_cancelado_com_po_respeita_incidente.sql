-- Pedidos de compra · P0 da revisão 2026-12-19 (Fable 5.2 + Codex): a seção vermelha "Cancelado no portal, mas com
-- pedido de compra no Omie" não tinha saída. A CTE `cancelado_com_po` olhava só `situacao 6` + PO e ignorava o
-- incidente persistido `sayerlack_incidente_cancelado_com_po` (20261110120000) — a resolução humana dele (RPC
-- `sayerlack_resolver_incidente_cancelado_com_po`, master + justificativa) não tirava a linha da tela.
-- Medido 2026-12-19: 11 pedidos na seção, todos com incidente `po_no_app` ABERTO desde 18/12, nenhum resolvido.
--
-- Recria public.sayerlack_painel_portal() a partir do corpo de PROD (pré-voo 2026-12-19: prosrc de prod idêntico ao
-- de 20261112090000, md5 722d90a453137cbbc23e676cf4c57eb5). Contrato segue `versao` 2 e só ACRESCENTA chaves:
--   cancelado_com_po[].incidente_id  (o incidente ABERTO, ou null) → o card oferece "Resolver" na linha.
--   cancelado_com_po[].valor_total   (o valor do pedido)          → o card mostra o R$ em risco.
-- Regra nova: a linha some SÓ quando não há incidente aberto E existe resolução HUMANA do episódio ATUAL (motivo
-- po_no_app, mesmo PO, resolvida depois de o cancelamento ser visto). Sem incidente, sem data, ou com resolução de
-- outro motivo/PO/episódio, fica (ausência de prova ≠ resolvido). O botão só vale para o aberto po_no_app do PO atual.
-- Limite conhecido (fora daqui): o trigger não reabre a MESMA ocorrência já resolvida — um 2º cancelamento do mesmo
-- PO fica VISÍVEL (esta regra) mas sem incidente/botão até o trigger ganhar a mesma régua de episódio.
--
-- Molde TRAVA → PRE → CREATE → PÓS. SQL Editor/MCP: o BEGIN/COMMIT abaixo é obrigatório (trava + PRE na mesma tx).
-- Prova: db/test-painel-cancelado-com-po-incidente.sh (PG17, com falsificação).

BEGIN;

-- TRAVA, antes de ler: ALTER sem efeito (a volatilidade VIVA é STABLE) prende a função até o COMMIT.
DO $trava$
BEGIN
  IF to_regprocedure('public.sayerlack_painel_portal()') IS NOT NULL THEN
    ALTER FUNCTION public.sayerlack_painel_portal() STABLE;
  END IF;
END
$trava$;

-- PRE: o corpo vivo é o predecessor revisado (prod 2026-12-19) ou já é este. Ausente ou outro ABORTA.
DO $pre$
DECLARE
  v_vivo text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
                   WHERE p.oid = to_regprocedure('public.sayerlack_painel_portal()'));
BEGIN
  IF v_vivo IS NULL OR v_vivo NOT IN ('722d90a453137cbbc23e676cf4c57eb5', '06bb2680a1ae531f7c00bed97693f780') THEN
    RAISE EXCEPTION 'PRE FALHOU: sayerlack_painel_portal vivo (md5 %) não é o predecessor revisado nem este — outra mudança entrou; reveja antes de recriar', v_vivo;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.sayerlack_painel_portal()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $painel$
DECLARE
  v_sp timestamp := now() AT TIME ZONE 'America/Sao_Paulo';
  v_exigida timestamptz;
  v_efetiva jsonb;
  v_ultima jsonb;
  v_ef_em timestamptz;
BEGIN
  -- Gate de capacidade de compras (o mesmo das RPCs de leitura de reposição; ver scripts/authz-manifest.ts).
  IF auth.uid() IS NULL OR NOT private.cap_compras_ler(auth.uid()) THEN
    RAISE EXCEPTION 'Acesso negado: requer capacidade de compras' USING ERRCODE = '42501';
  END IF;

  -- Mesma régua do vigia (20261107220000): seg–sex a partir das 14:00 exige rodada de hoje; antes disso e no fim de
  -- semana, do dia útil anterior.
  v_exigida := (CASE WHEN extract(isodow FROM v_sp) BETWEEN 1 AND 5 AND v_sp::time >= time '14:00' THEN v_sp::date
                     WHEN extract(isodow FROM v_sp) = 1 THEN v_sp::date - 3
                     WHEN extract(isodow FROM v_sp) = 7 THEN v_sp::date - 2
                     ELSE v_sp::date - 1 END)::timestamp AT TIME ZONE 'America/Sao_Paulo';

  -- Contagem de lista no resumo: lista → tamanho; ausente/não-lista → null (ausente ≠ zero).
  SELECT COALESCE(ae.finalizado_em, ae.iniciado_em),
         jsonb_build_object(
           'id', ae.id,
           'em', COALESCE(ae.finalizado_em, ae.iniciado_em),
           'status', ae.status,
           'lidos', CASE WHEN jsonb_typeof(ae.detalhes -> 'lidos') = 'number' THEN (ae.detalhes ->> 'lidos')::numeric END,
           'importados', CASE WHEN jsonb_typeof(ae.detalhes -> 'importados') = 'array' THEN jsonb_array_length(ae.detalhes -> 'importados') END,
           'falhas', CASE WHEN jsonb_typeof(ae.detalhes -> 'falhas') = 'array' THEN jsonb_array_length(ae.detalhes -> 'falhas') END,
           'adiados', CASE WHEN jsonb_typeof(ae.detalhes -> 'adiados') = 'array' THEN jsonb_array_length(ae.detalhes -> 'adiados') END,
           'indeterminados', CASE WHEN jsonb_typeof(ae.detalhes -> 'indeterminados') = 'array' THEN jsonb_array_length(ae.detalhes -> 'indeterminados') END,
           'carencia_presa', CASE WHEN jsonb_typeof(ae.detalhes -> 'carencia_presa') = 'array' THEN jsonb_array_length(ae.detalhes -> 'carencia_presa') END,
           'carencia', CASE WHEN jsonb_typeof(ae.detalhes -> 'contagem') = 'object' THEN
               (CASE WHEN jsonb_typeof(ae.detalhes -> 'contagem' -> 'carencia_primeira_vista') = 'number'
                     THEN (ae.detalhes -> 'contagem' ->> 'carencia_primeira_vista')::numeric ELSE 0 END)
             + (CASE WHEN jsonb_typeof(ae.detalhes -> 'contagem' -> 'carencia_aguarda_sync') = 'number'
                     THEN (ae.detalhes -> 'contagem' ->> 'carencia_aguarda_sync')::numeric ELSE 0 END)
             END
         )
    INTO v_ef_em, v_efetiva
    FROM public.acoes_execucoes ae
   WHERE ae.acao = 'reposicao.varrer_portal_sayerlack'
     AND COALESCE(ae.detalhes ->> 'modo', 'importar') = 'importar'
     AND (ae.detalhes ->> 'prova_leitura' = 'ok'
          OR (ae.detalhes ->> 'prova_leitura' IS NULL AND ae.status = 'sucesso'
              AND ae.detalhes ->> 'pulado' IS NULL
              AND COALESCE(ae.detalhes ->> 'lidos', '') ~ '^[0-9]+$'
              AND (ae.detalhes ->> 'lidos')::bigint > 0))
   ORDER BY COALESCE(ae.finalizado_em, ae.iniciado_em) DESC, ae.iniciado_em DESC
   LIMIT 1;

  -- Última rodada do modo importar com desfecho (sucesso/erro), inclusive pulada: o card diz "a última falhou".
  SELECT jsonb_build_object(
           'id', d.id,
           'em', COALESCE(d.finalizado_em, d.iniciado_em),
           'status', d.status,
           'pulado', d.detalhes ->> 'pulado',
           'prova_leitura', d.detalhes ->> 'prova_leitura',
           'causa', d.detalhes ->> 'causa_pre_protocolo',
           'erro', left(d.detalhes ->> 'erro', 300))
    INTO v_ultima
    FROM public.acoes_execucoes d
   WHERE d.acao = 'reposicao.varrer_portal_sayerlack'
     AND COALESCE(d.detalhes ->> 'modo', 'importar') = 'importar'
     AND d.status IN ('sucesso', 'erro')
   ORDER BY d.iniciado_em DESC
   LIMIT 1;

  RETURN (
    WITH base AS (
      -- Pedido do portal (importado OU originado no app) com protocolo e sem pedido de compra no Omie.
      SELECT p.id, p.portal_protocolo AS protocolo, p.status, p.importado_portal_em, p.enviado_portal_em,
             COALESCE(p.importado_portal_em, p.enviado_portal_em) AS desde,
             p.portal_situacao_codigo AS situacao_codigo, p.portal_situacao_texto AS situacao_texto,
             p.portal_situacao_em AS situacao_em, p.omie_pedido_compra_numero AS omie_numero,
             (p.omie_pedido_compra_id IS NULL OR btrim(p.omie_pedido_compra_id::text) IN ('', '0')) AS sem_po,
             p.portal_divergencia_aberta_id AS divergencia_id,
             -- v2.1 (2026-12-19): o PO normalizado como o trigger do incidente o grava, e o valor do pedido.
             NULLIF(NULLIF(btrim(COALESCE(p.omie_pedido_compra_id::text, '')), ''), '0') AS po_id,
             p.valor_total
        FROM public.pedido_compra_sugerido p
       WHERE p.portal_protocolo IS NOT NULL
         AND p.status NOT IN ('cancelado', 'rejeitado', 'expirado_sem_aprovacao', 'cancelado_humano')
    ),
    sem_po AS (
      SELECT b.* FROM base b
       WHERE b.sem_po AND b.situacao_codigo IS DISTINCT FROM '6'
         AND (b.desde IS NULL OR b.desde < now() - interval '1 hour')
    ),
    aguardando AS (
      SELECT b.* FROM base b
       WHERE b.sem_po AND b.situacao_codigo IS DISTINCT FROM '6' AND b.desde >= now() - interval '1 hour'
    ),
    cancelado_sem_po AS (SELECT b.* FROM base b WHERE b.sem_po AND b.situacao_codigo = '6'),
    -- v2.1 (2026-12-19): respeita o incidente persistido (20261110120000). Antes a linha só saía quando o status do
    -- pedido mudava — a resolução humana do incidente ("o fornecedor reabriu", "o PO segue vivo") não a tirava da
    -- tela. Some SÓ quando não há incidente ABERTO e há resolução HUMANA do EPISÓDIO ATUAL: motivo `po_no_app`, o
    -- MESMO PO, resolvida DEPOIS de o cancelamento ser visto (`situacao_em`: 6→6 preserva, 1→6 renova — 20261108120000).
    -- Um 2º cancelamento do mesmo PO depois de uma reabertura NÃO é escondido pela resolução do 1º (Codex, P1).
    -- Sem data, sem incidente ou com resolução de outro motivo/PO, fica (ausência de prova ≠ resolvido).
    -- `incidente_id` (o botão "Resolver") só para o aberto que é ESTE episódio: `po_no_app` do PO atual. Um
    -- `disparo_pendente` (PO nulo) que a conciliação deixou aberto fica visível, sem botão (Codex, P2).
    cancelado_com_po AS (
      SELECT b.*,
             CASE WHEN ia.motivo = 'po_no_app' AND ia.po_omie IS NOT DISTINCT FROM b.po_id THEN ia.id END AS incidente_id
        FROM base b
        LEFT JOIN public.sayerlack_incidente_cancelado_com_po ia ON ia.pedido_id = b.id AND ia.resolvido_em IS NULL
       WHERE NOT b.sem_po AND b.situacao_codigo = '6'
         AND (ia.id IS NOT NULL
              OR NOT EXISTS (SELECT 1 FROM public.sayerlack_incidente_cancelado_com_po r
                              WHERE r.pedido_id = b.id AND r.resolvido_em IS NOT NULL
                                AND r.resolucao = 'humano' AND r.motivo = 'po_no_app'
                                AND r.po_omie IS NOT DISTINCT FROM b.po_id
                                AND b.situacao_em IS NOT NULL AND r.resolvido_em >= b.situacao_em))
    ),
    -- 6.11: divergência portal × app ABERTA (a 5.2 grava; o JOIN exige a linha ainda sem resolução).
    alterado AS (
      SELECT b.*, d.detectada_em, d.diferencas
        FROM base b
        JOIN public.sayerlack_portal_divergencia d ON d.id = b.divergencia_id AND d.resolvida_em IS NULL
    ),
    falhas AS (SELECT f.* FROM public.sayerlack_varredura_falha f WHERE f.resolvido_em IS NULL),
    -- Protocolos que já aparecem numa linha de pedido: a pendência deles vai DENTRO da linha (6.4).
    com_linha AS (
      SELECT protocolo FROM sem_po UNION SELECT protocolo FROM aguardando
      UNION SELECT protocolo FROM cancelado_sem_po UNION SELECT protocolo FROM cancelado_com_po
      UNION SELECT protocolo FROM alterado
    ),
    pend AS (SELECT f.* FROM falhas f WHERE f.protocolo NOT IN (SELECT protocolo FROM com_linha)),
    importados AS (
      SELECT p.* FROM public.pedido_compra_sugerido p WHERE p.importado_portal_em >= now() - interval '14 days'
    ),
    aliq AS (
      SELECT count(DISTINCT s.id) AS skus,
             COALESCE(jsonb_agg(DISTINCT regexp_replace(op.ncm, '[^0-9]', '', 'g')) FILTER (WHERE op.ncm IS NOT NULL), '[]'::jsonb) AS ncms
        FROM public.sku_fornecedor_externo s
        JOIN public.omie_products op ON op.omie_codigo_produto::text = s.sku_omie AND op.account = lower(s.empresa)
        LEFT JOIN public.ipi_aliquota_ncm a ON a.ncm = regexp_replace(op.ncm, '[^0-9]', '', 'g')
       WHERE s.ativo AND s.empresa = 'OBEN' AND s.fornecedor_nome ILIKE '%sayer%' AND a.ncm IS NULL
    )
    SELECT jsonb_build_object(
      'versao', 2,
      'consultado_em', now(),
      'rodada', jsonb_build_object(
        'ultima_efetiva', v_efetiva,
        'ultima', v_ultima,
        'exigida_desde', v_exigida,
        'em_dia', (v_ef_em IS NOT NULL AND v_ef_em >= v_exigida)),
      'pendencias', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('protocolo', x.protocolo, 'mensagem', x.mensagem, 'tentativas', x.tentativas,
                                            'primeira_em', x.primeira_em, 'ultima_em', x.ultima_em) ORDER BY x.ultima_em DESC)
          FROM (SELECT * FROM pend ORDER BY ultima_em DESC LIMIT 50) x), '[]'::jsonb),
      'total_pendencias', (SELECT count(*) FROM pend),
      'sem_po', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('pedido_id', x.id, 'protocolo', x.protocolo, 'status', x.status,
                                            'importado_em', x.importado_portal_em, 'desde', x.desde,
                                            'origem', CASE WHEN x.importado_portal_em IS NOT NULL THEN 'importado' ELSE 'app' END,
                                            'pendencia_mensagem', f.mensagem, 'pendencia_tentativas', f.tentativas,
                                            'divergencia_aberta', EXISTS (SELECT 1 FROM alterado a WHERE a.id = x.id))
                         ORDER BY x.desde DESC NULLS LAST, x.id DESC)
          FROM (SELECT * FROM sem_po ORDER BY desde DESC NULLS LAST, id DESC LIMIT 50) x
          LEFT JOIN falhas f ON f.protocolo = x.protocolo), '[]'::jsonb),
      'total_sem_po', (SELECT count(*) FROM sem_po),
      'aguardando_disparo', jsonb_build_object(
        'total', (SELECT count(*) FROM aguardando),
        'mais_antigo_em', (SELECT min(desde) FROM aguardando)),
      'cancelado_sem_po', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('pedido_id', x.id, 'protocolo', x.protocolo, 'status', x.status,
                                            'situacao_texto', x.situacao_texto, 'situacao_em', x.situacao_em)
                         ORDER BY x.situacao_em DESC NULLS LAST, x.id DESC)
          FROM (SELECT * FROM cancelado_sem_po ORDER BY situacao_em DESC NULLS LAST, id DESC LIMIT 50) x), '[]'::jsonb),
      'total_cancelado_sem_po', (SELECT count(*) FROM cancelado_sem_po),
      'cancelado_com_po', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('pedido_id', x.id, 'protocolo', x.protocolo, 'status', x.status,
                                            'omie_numero', x.omie_numero, 'situacao_texto', x.situacao_texto,
                                            'situacao_em', x.situacao_em, 'incidente_id', x.incidente_id,
                                            'valor_total', x.valor_total)
                         ORDER BY x.situacao_em DESC NULLS LAST, x.id DESC)
          FROM (SELECT * FROM cancelado_com_po ORDER BY situacao_em DESC NULLS LAST, id DESC LIMIT 50) x), '[]'::jsonb),
      'total_cancelado_com_po', (SELECT count(*) FROM cancelado_com_po),
      'alterado_portal', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('pedido_id', x.id, 'protocolo', x.protocolo, 'status', x.status,
                                            'omie_numero', CASE WHEN x.sem_po THEN NULL ELSE x.omie_numero END,
                                            'sem_po', x.sem_po, 'detectada_em', x.detectada_em,
                                            'diferencas', x.diferencas,
                                            'pendencia_mensagem', f.mensagem, 'pendencia_tentativas', f.tentativas)
                         ORDER BY x.detectada_em DESC, x.id DESC)
          FROM (SELECT * FROM alterado ORDER BY detectada_em DESC, id DESC LIMIT 50) x
          LEFT JOIN falhas f ON f.protocolo = x.protocolo), '[]'::jsonb),
      'total_alterado_portal', (SELECT count(*) FROM alterado),
      'pendentes_unicos', (
        SELECT count(DISTINCT protocolo) FROM (
          SELECT protocolo FROM pend UNION ALL SELECT protocolo FROM sem_po
          UNION ALL SELECT protocolo FROM cancelado_sem_po UNION ALL SELECT protocolo FROM cancelado_com_po
          UNION ALL SELECT protocolo FROM alterado) u),
      'importados', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('pedido_id', x.id, 'protocolo', x.portal_protocolo, 'omie_numero', x.omie_pedido_compra_numero,
                                            'valor_total', x.valor_total, 'importado_em', x.importado_portal_em,
                                            'origem', CASE WHEN x.importado_portal_por IS NULL THEN 'cron' ELSE 'botao' END)
                         ORDER BY x.importado_portal_em DESC)
          FROM (SELECT * FROM importados ORDER BY importado_portal_em DESC LIMIT 50) x), '[]'::jsonb),
      'total_importados', (SELECT count(*) FROM importados),
      'sem_aliquota', (SELECT jsonb_build_object('skus', a.skus, 'ncms', a.ncms) FROM aliq a)
    )
  );
END;
$painel$;

REVOKE ALL ON FUNCTION public.sayerlack_painel_portal() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.sayerlack_painel_portal() FROM anon;
GRANT EXECUTE ON FUNCTION public.sayerlack_painel_portal() TO authenticated, service_role;

-- Postcondição: fechada para anon/PUBLIC, aberta para authenticated, e o corpo VIVO executa (PL/pgSQL é late-bound)
-- devolvendo o contrato v2 com as chaves do v1.
DO $post$
DECLARE
  v_uid uuid;
  v_r jsonb;
  v_chave text;
BEGIN
  IF has_function_privilege('anon', 'public.sayerlack_painel_portal()', 'EXECUTE') THEN
    RAISE EXCEPTION 'P1 FALHOU: painel do portal executável por anon';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(p.proacl) a
              WHERE p.oid = 'public.sayerlack_painel_portal()'::regprocedure AND a.grantee = 0 AND a.privilege_type = 'EXECUTE') THEN
    RAISE EXCEPTION 'P2 FALHOU: painel do portal executável por PUBLIC';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.sayerlack_painel_portal()', 'EXECUTE') THEN
    RAISE EXCEPTION 'P3 FALHOU: authenticated sem EXECUTE — o card não leria';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'public.sayerlack_painel_portal()'::regprocedure) THEN
    RAISE EXCEPTION 'P4 FALHOU: painel deixou de ser SECURITY DEFINER';
  END IF;
  -- Executa como alguém de compras (se houver) para provar o corpo e o contrato.
  SELECT ur.user_id INTO v_uid FROM public.user_roles ur
   WHERE private.cap_compras_ler(ur.user_id) ORDER BY ur.user_id LIMIT 1;
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'P5 FALHOU: nenhum usuário com cap_compras_ler para executar a prova do corpo';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', v_uid::text, true);
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', v_uid, 'role', 'authenticated')::text, true);
  PERFORM set_config('test.uid', v_uid::text, true);
  v_r := public.sayerlack_painel_portal();
  FOREACH v_chave IN ARRAY ARRAY['versao', 'consultado_em', 'rodada', 'pendencias', 'total_pendencias', 'sem_po',
                                  'total_sem_po', 'aguardando_disparo', 'cancelado_sem_po', 'total_cancelado_sem_po',
                                  'cancelado_com_po', 'total_cancelado_com_po', 'pendentes_unicos', 'importados',
                                  'total_importados', 'sem_aliquota', 'alterado_portal', 'total_alterado_portal'] LOOP
    IF NOT v_r ? v_chave THEN
      RAISE EXCEPTION 'P6 FALHOU: contrato v2 sem a chave %', v_chave;
    END IF;
  END LOOP;
  IF (v_r ->> 'versao') <> '2' OR jsonb_typeof(v_r -> 'pendencias') <> 'array' OR jsonb_typeof(v_r -> 'sem_po') <> 'array'
     OR jsonb_typeof(v_r -> 'importados') <> 'array' OR jsonb_typeof(v_r -> 'alterado_portal') <> 'array'
     OR NOT (v_r -> 'rodada') ? 'em_dia' THEN
    RAISE EXCEPTION 'P7 FALHOU: forma do contrato v2 inesperada: %', left(v_r::text, 300);
  END IF;
  -- v2.1: toda linha do cancelado_com_po traz as chaves novas (valor pode ser null; a CHAVE não).
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_r -> 'cancelado_com_po') e
              WHERE NOT (e ? 'incidente_id' AND e ? 'valor_total')) THEN
    RAISE EXCEPTION 'P8 FALHOU: cancelado_com_po sem incidente_id/valor_total';
  END IF;
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
       WHERE p.oid = 'public.sayerlack_painel_portal()'::regprocedure) IS DISTINCT FROM '06bb2680a1ae531f7c00bed97693f780' THEN
    RAISE EXCEPTION 'P9 FALHOU: o corpo vivo não é o desta migration';
  END IF;
  RAISE NOTICE 'sayerlack_painel_portal v2.1 (cancelado_com_po respeita incidente) OK';
END
$post$;

COMMIT;
