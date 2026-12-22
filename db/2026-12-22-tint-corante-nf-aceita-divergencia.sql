-- ============================================================
-- Corante: NF aceita com divergência tem quantidade DESCONHECIDA no livro de entradas do WP
--
-- Problema: `tint_entrada_wp_nfs` credita os litros FATURADOS de toda NF efetivada cuja conferência bate. No
-- aceite de divergência (db/2026-12-22-recebimento-aceite-divergencia.sql) a conferência bate com a nota, mas o
-- Omie recebeu outra quantidade: o corante contaria litros que não entraram (ou deixaria de contar os que entraram).
--
-- O que muda: item de NF com `divergencia_aceita_em` sai com ml NULL e motivo `nf_aceita_com_divergencia`. Os
-- consumidores (livro, estimado, conciliação) já contam qualquer motivo fora de unidade em `nf_divergente`, e o WP
-- fica `desconhecido`, com o motivo público `nf_recebida_diverge` que a tela já traduz. Nenhum deles muda aqui.
--
-- Não muda: NF sem aceite (mesmo resultado linha a linha), assinatura, ACL, volatilidade.
-- Efeito esperado hoje: nenhum, enquanto não houver aceite. Pré-requisito de LIGAR a escrita no Omie.
--
-- Corpo vivo revisado: md5(prosrc) 165dd4eb21d5c4e0c2ba5aabdebbd84d (psql-ro, 2026-12-22).
-- Depende de: nfe_recebimentos.divergencia_aceita_em (recibo #2024).
-- Aplicação: `bun run db:aplicar db/2026-12-22-tint-corante-nf-aceita-divergencia.sql`
--   (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- Desfazer: reaplicar o corpo de supabase/migrations/20261205180000_tint_estoque_wp_estimador_corretiva.sql.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── TRAVA, antes de ler: ALTER sem efeito no objeto vivo que a PRE guarda e este arquivo recria ──
DO $trava$
BEGIN
  IF to_regprocedure('public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.tint_entrada_wp_nfs(text, uuid, timestamptz, timestamptz) STABLE;
  END IF;
END
$trava$;

DO $pre$
DECLARE
  v_md5 text;
BEGIN
  IF (SELECT format_type(a.atttypid, a.atttypmod) FROM pg_catalog.pg_attribute a
       WHERE a.attrelid = to_regclass('public.nfe_recebimentos') AND a.attname = 'divergencia_aceita_em'
         AND NOT a.attisdropped) IS DISTINCT FROM 'timestamp with time zone' THEN
    RAISE EXCEPTION 'PRE FALHOU: nfe_recebimentos.divergencia_aceita_em ausente: aplique antes a migration do aceite';
  END IF;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('165dd4eb21d5c4e0c2ba5aabdebbd84d', '56c7ed22699dca50d1ef0d3975279337') THEN
    RAISE EXCEPTION 'PRE FALHOU: corpo vivo de tint_entrada_wp_nfs (%) nao e o revisado nem o desta migration', coalesce(v_md5, 'ausente');
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.tint_entrada_wp_nfs(p_empresa text, p_tint_corante_id uuid, p_desde timestamp with time zone, p_agora timestamp with time zone)
 RETURNS TABLE(nfe_item_id uuid, ml numeric, conhecida_em timestamp with time zone, efetivado_em timestamp with time zone, emitida_em timestamp with time zone, desconhecido text)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT i.id,
         CASE WHEN d.motivo IS NULL THEN i.quantidade_nfe * 1000 END,
         -- O item inserido depois num cabeçalho antigo (reparo da importação) é conhecido quando entrou, não antes.
         greatest(nr.created_at, i.created_at),
         CASE WHEN nr.status = 'efetivado' THEN nr.efetivado_at END,
         -- A NF-e sai antes do transporte: a lata não chega antes do dia da emissão (início do dia, lado seguro).
         COALESCE(nr.data_emissao::timestamp AT TIME ZONE 'America/Sao_Paulo', '-infinity'::timestamptz),
         d.motivo
    FROM public.nfe_recebimento_itens i
    JOIN public.nfe_recebimentos nr ON nr.id = i.nfe_recebimento_id
    JOIN public.tint_estoque_deposito dep ON dep.empresa = p_empresa
    JOIN public.warehouses w ON w.id = nr.warehouse_id AND w.code = dep.warehouse_code
    JOIN public.tint_estoque_wp_catalogo(p_empresa) cat
      ON cat.sku_codigo_omie = i.produto_omie_id::text AND cat.tint_corante_id = p_tint_corante_id
    CROSS JOIN LATERAL (
      SELECT CASE
        -- Aceite de divergência (Recebimento, 2026-12-22): o Omie recebeu diferente do que o app pediu. A quantidade
        -- da nota não é a que entrou, e nenhuma outra leitura abaixo a salva: vem ANTES das demais.
        WHEN nr.divergencia_aceita_em IS NOT NULL THEN 'nf_aceita_com_divergencia'
        WHEN upper(btrim(COALESCE(i.unidade_nfe, ''))) <> 'L' OR i.quantidade_nfe IS NULL
             OR NOT (i.quantidade_nfe >= 0 AND i.quantidade_nfe < 'Infinity') THEN 'nf_unidade_desconhecida'
        WHEN i.status_item = 'divergencia' OR i.observacao_divergencia IS NOT NULL THEN 'nf_recebida_diverge'
        -- Conferido só vale se a conferida bater em LATAS (a tela conta 1 por lata). A igualdade em litros aceitava
        -- 81 conferidas = 81 L faturados com 100 QT na nota e 81 chegadas (3º Codex).
        WHEN i.status_item = 'conferido'
             AND (i.quantidade_conferida * cat.ml_por_embalagem) IS DISTINCT FROM (i.quantidade_nfe * 1000)
          THEN 'nf_recebida_diverge'
        -- Conferência começada e não concluída (unidades escaneadas, 'em_conferencia' ou estado desconhecido): o app
        -- sabe que a contagem física está em curso e pode diferir da faturada (P0-4 do Codex retroativo). O lote
        -- escaneado também é sinal: confirmUnit o grava ANTES de atualizar o item, noutra requisição (3º Codex).
        WHEN i.status_item IS DISTINCT FROM 'conferido'
             AND (i.status_item IS DISTINCT FROM 'pendente' OR i.quantidade_conferida IS DISTINCT FROM 0
                  OR EXISTS (SELECT 1 FROM public.nfe_lotes_escaneados le WHERE le.nfe_recebimento_item_id = i.id))
          THEN 'nf_conferencia_incompleta'
      END AS motivo) d
   WHERE nr.status IS DISTINCT FROM 'descartado'
     AND greatest(nr.created_at, i.created_at) <= p_agora
     AND COALESCE(nr.data_emissao::timestamp AT TIME ZONE 'America/Sao_Paulo', greatest(nr.created_at, i.created_at))
         >= p_desde
$function$;

DO $pos$
DECLARE
  r record;
  v_papel text;
BEGIN
  SELECT p.oid, md5(p.prosrc) AS corpo, p.provolatile, p.prosecdef INTO r
    FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.tint_entrada_wp_nfs(text,uuid,timestamptz,timestamptz)');
  IF r.corpo IS DISTINCT FROM '56c7ed22699dca50d1ef0d3975279337' THEN
    RAISE EXCEPTION 'POS FALHOU: corpo de tint_entrada_wp_nfs (%) nao e o desta migration', coalesce(r.corpo, 'ausente');
  END IF;
  IF r.provolatile IS DISTINCT FROM 's' OR r.prosecdef IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'POS FALHOU: tint_entrada_wp_nfs deixou de ser STABLE SECURITY INVOKER';
  END IF;
  -- Função interna: só o dono (e as SECURITY DEFINER dele) a chamam.
  FOREACH v_papel IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF has_function_privilege(v_papel, r.oid, 'EXECUTE') IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de % em tint_entrada_wp_nfs', v_papel;
    END IF;
  END LOOP;
  RAISE NOTICE 'corante: NF aceita com divergencia sai como desconhecida';
END
$pos$;
