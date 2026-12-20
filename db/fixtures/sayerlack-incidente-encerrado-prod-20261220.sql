-- Corpos de PROD em 2026-12-20 (psql-ro, pg_get_functiondef): predecessores da 20261220161500.
-- painel md5(prosrc)=06bb2680a1ae531f7c00bed97693f780 · pelo_pedido md5(prosrc)=2efdb678e86fe7860b371ff39fc7db57
CREATE OR REPLACE FUNCTION public.sayerlack_painel_portal()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
$function$

;
CREATE OR REPLACE FUNCTION public.sayerlack__incidente_pelo_pedido()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_po text := NULLIF(NULLIF(btrim(COALESCE(NEW.omie_pedido_compra_id, '')), ''), '0');
BEGIN
  -- 6 sobre PO, PO sobre 6 — e 6 sobre PENDÊNCIA DE DISPARO aberta: a tentativa pode ter criado o PO no Omie com a
  -- resposta perdida; se uma leitura posterior trocar o 6 antes de a conciliação gravar o PO, o aviso já existe.
  IF NEW.empresa = 'OBEN' AND NEW.portal_situacao_codigo = '6' AND (v_po IS NOT NULL OR NEW.disparo_claim_em IS NOT NULL)
     AND btrim(COALESCE(NEW.portal_protocolo, '')) <> '' AND COALESCE(NEW.status, '') NOT LIKE 'cancelad%' THEN
    -- A MESMA ocorrência (pedido + PO + motivo) que um master já resolveu não reabre (Codex 5.4 rodada 2, P1: senão a
    -- resolução "reaberto/ajustado" seria impossível — qualquer UPDATE do pedido traria o incidente de volta).
    INSERT INTO public.sayerlack_incidente_cancelado_com_po (pedido_id, protocolo, po_omie, motivo)
    SELECT NEW.id, btrim(NEW.portal_protocolo), v_po, m.motivo
      FROM (SELECT CASE WHEN v_po IS NOT NULL THEN 'po_no_app' ELSE 'disparo_pendente' END AS motivo) m
     WHERE NOT EXISTS (SELECT 1 FROM public.sayerlack_incidente_cancelado_com_po r
                        WHERE r.pedido_id = NEW.id AND r.resolucao = 'humano' AND r.motivo = m.motivo
                          AND r.po_omie IS NOT DISTINCT FROM v_po)
    ON CONFLICT (pedido_id) WHERE resolvido_em IS NULL DO NOTHING;
  END IF;
  -- Fecha SÓ pela porta auditada do cancelamento pós-disparo (a GUC dela carrega o id deste pedido).
  IF TG_OP = 'UPDATE' AND COALESCE(NEW.status, '') LIKE 'cancelad%' AND COALESCE(OLD.status, '') NOT LIKE 'cancelad%'
     AND NULLIF(current_setting('app.correcao_cancelamento_pos_disparo', true), '') IS NOT DISTINCT FROM NEW.id::text THEN
    PERFORM set_config('app.sayerlack_incidente_resolver', i.id::text, true)
       FROM public.sayerlack_incidente_cancelado_com_po i WHERE i.pedido_id = NEW.id AND i.resolvido_em IS NULL;
    UPDATE public.sayerlack_incidente_cancelado_com_po
       SET resolvido_em = now(), resolucao = 'cancelado_pos_disparo',
           resolvido_por = COALESCE(NEW.cancelamento_pos_disparo_por, NEW.cancelado_por, 'corrigir_cancelamento_pos_disparo')
     WHERE pedido_id = NEW.id AND resolvido_em IS NULL;
    PERFORM set_config('app.sayerlack_incidente_resolver', '', true);
  END IF;
  RETURN NULL;
END;
$function$

;
