-- Crédito-IA — alerta dos pedidos do Omie: correções da revisão Codex retroativa (2026-12-02).
-- Base: 20261202120000_credito_alerta_omie.sql (aplicada em 2026-12-02 por db:aplicar).
-- Parecer: docs/historico/credito-memo-pedidos-omie-2026-11.md §"Revisão Codex retroativa".
-- Prova: db/test-credito-alerta-omie-codex.sh (PG17, C e pt_BR.UTF-8, sombra REAL, falsificação por camada).
--
-- O que muda (achado Codex → correção):
--   * P1-1  destinatário pela carteira com ALIAS resolvido (customer_canonical_alias ativo) — a carteira
--           atribuída ao 2º cadastro fiscal do grupo não cai mais no founder. Helper único:
--           private.credito_alerta_omie_destino(raiz), usado no envio, no push e na abertura.
--   * P1-2  transferência de carteira: o envio NÃO emitido é re-endereçado ao dono ATUAL antes do push;
--           quem abre um aviso antigo e já não é o dono vê a FOTO do aviso, não os valores de hoje.
--   * P1-3  🔴 da reconferência só conta na MESMA raiz do episódio (raiz divergente = "raiz_divergente":
--           nem fecha, nem confirma, nem envia).
--   * P1-4  entrada e 🟡 só com PV de origem Omie e com a decisão VIGENTE (sem tentativa não-erro mais
--           nova — a mesma régua de credito_sombra_pv_atual).
--   * P1-6  push só de episódio reconferido NO PRÓPRIO tick; envio prestes a sair (dono com assinatura)
--           entra na reconferência do tick.
--   * P1-8  PV faturado com exceção de crédito do PRÓPRIO pedido = "faturado_com_excecao" (não conta como
--           alerta ignorado no sensor da fase B).
--   * P1-9  resumo diário só depois de uma rodada OK, sem erro, de ≤ 30 min; senão "sem_rodada_recente"
--           (nada gravado: o cron tenta de novo de hora em hora até 14:00 UTC). Nunca sela R$ 0 sem medir.
--   * P1-10 entrada e 🟡 sem o corte de 60 d pela idade da decisão (PV aberto não some do contador).
--   * P2-1  re-alerta "PV novo" compara com o ENFILEIRAMENTO do último aviso, não com a criação.
--   * P2-4  policies de leitura pelo helper private.pode_ver_carteira_completa (o wrapper public não tem
--           EXECUTE para authenticated em prod: SELECT direto dava 42501).
--   * P2-5  painel devolve o total de raízes 🔴 antes do LIMIT 50.
-- Fora (documentado no histórico): P1-5 foto do valor por PV; P1-7 sync parcial; P2-2 ordem
-- faturado×pagamento; P2-3 resumo com só 🟡. Bloco B (rodada 2) fica para a continuação.
-- Sem BEGIN/COMMIT: a transação é do `bun run db:aplicar`.

-- ── 0. pré-condições + guardas de drift ────────────────────────────────────────────────────────
DO $pre$
DECLARE
  f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['private.pode_ver_carteira_completa(uuid)', 'public.credito_portao(text)',
                           'public.credito_guarda_escrita()', 'public._push_enviar(uuid[],text,text,text,text)'] LOOP
    IF to_regprocedure(f) IS NULL THEN
      RAISE EXCEPTION 'PRE credito-alerta-omie-codex: % não existe', f;
    END IF;
  END LOOP;
  FOREACH f IN ARRAY ARRAY['public.customer_canonical_alias', 'public.credito_sombra_tentativa',
                           'public.venda_excecao_credito', 'public.credito_alerta_omie_envio'] LOOP
    IF to_regclass(f) IS NULL THEN
      RAISE EXCEPTION 'PRE credito-alerta-omie-codex: % não existe', f;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'credito_sombra_decisao' AND column_name = 'origem') <> 1
     OR (SELECT count(*) FROM information_schema.columns
          WHERE table_schema = 'public' AND table_name = 'venda_excecao_credito'
            AND column_name IN ('sales_order_id','company','valido_ate')) <> 3 THEN
    RAISE EXCEPTION 'PRE credito-alerta-omie-codex: colunas lidas ausentes';
  END IF;
END
$pre$;

-- Os 5 corpos da 120000 como estão em PROD (psql-ro 2026-12-02 20:5x) + o contrato da sombra.
-- Qualquer diferença = alguém mexeu depois da conferência → aborta antes de sobrescrever.
DO $guarda$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('private.credito_alerta_omie_amarelo()',       'd8b79f95a0939406c206d1f0c0b4dc5c'),
      ('private.credito_alerta_omie_tick()',          'f0f2d525c64abf8a5b41f9ba43a8388b'),
      ('private.credito_alerta_omie_resumo_diario()', '06c6d7960dc8c69ae153f5a6e8c1ba73'),
      ('public.credito_alerta_omie_painel()',         '16ad2f9140d10c633d3b544c254b6867'),
      ('public.credito_alerta_omie_abrir(uuid)',      'ed914b7a98b1c16ce623a5c591ab76e8'),
      ('private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)', 'c9e700abc0d56d2ed6b3e8ca0c681c6d')
    ) v(sig, corpo) LOOP
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) IS DISTINCT FROM r.corpo THEN
      -- re-aplicação desta migration: o corpo já é o NOVO (conferido pela pós-condição da 1ª vez)
      IF r.sig LIKE '%credito_alerta_omie%' AND to_regprocedure('private.credito_alerta_omie_destino(uuid)') IS NOT NULL THEN
        CONTINUE;
      END IF;
      RAISE EXCEPTION 'GUARDA credito-alerta-omie-codex: corpo de % diverge do conferido', r.sig;
    END IF;
  END LOOP;
END
$guarda$;

CREATE TEMP TABLE _alerta_codex_antes ON COMMIT DROP AS
  SELECT v.sig, md5(p.prosrc) AS corpo
    FROM (VALUES ('private.credito_sombra_avaliar(uuid,text,bigint,numeric,integer)'),
                 ('private.credito_sombra_lote(integer,integer)'),
                 ('private.credito_fila_alertar()'),
                 ('public._push_enviar(uuid[],text,text,text,text)'),
                 ('public.pode_ver_carteira_completa(uuid)'),
                 ('private.pode_ver_carteira_completa(uuid)')) v(sig)
    JOIN pg_proc p ON p.oid = to_regprocedure(v.sig);

-- ── 1. Esquema: desfecho novo + envio re-endereçável enquanto não emitido ──────────────────────
ALTER TABLE public.credito_alerta_omie_pv DROP CONSTRAINT IF EXISTS credito_alerta_omie_pv_desfecho_check;
ALTER TABLE public.credito_alerta_omie_pv ADD CONSTRAINT credito_alerta_omie_pv_desfecho_check
  CHECK (desfecho IN ('faturado_com_episodio_aberto','faturado_piso_nao_confirmado','faturado_com_excecao',
                      'faturado_apos_regularizar','segurado_ate_regularizar','cancelado','excluido'));

DO $rls$
DECLARE
  t text;
BEGIN
  -- destino/destinatarios mutáveis (só o job, pelo portão): o re-endereçamento do P1-2
  EXECUTE 'DROP TRIGGER IF EXISTS credito_alerta_guarda_linha ON public.credito_alerta_omie_envio';
  EXECUTE format('CREATE TRIGGER credito_alerta_guarda_linha BEFORE INSERT OR UPDATE OR DELETE ON public.credito_alerta_omie_envio '
                 'FOR EACH ROW EXECUTE FUNCTION public.credito_guarda_escrita(%s)',
                 concat_ws(', ', quote_literal('id'),
                   quote_literal('status,motivo_sem_canal,tentativas,ultima_tentativa_em,enfileirado_em,push_lote_id,aberto_em,aberto_por,destino,destinatarios'),
                   quote_literal(NULL::text)));
  -- policies pelo helper PRIVATE (P2-4)
  FOREACH t IN ARRAY ARRAY['credito_alerta_omie_rodada','credito_alerta_omie_episodio','credito_alerta_omie_pv',
                           'credito_alerta_omie_envio','credito_alerta_omie_resumo'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_select_gestor', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated '
                   'USING ((SELECT private.pode_ver_carteira_completa((SELECT auth.uid()))))',
                   t || '_select_gestor', t);
  END LOOP;
END
$rls$;

-- ── 2. Destinatário: dono da carteira da raiz, com alias resolvido ───────────────────────────────
-- Donos elegíveis com papel de staff de qualquer cadastro cujo canônico ATIVO é a raiz (ou a própria raiz).
-- Mais de um dono distinto → todos (cada um é vendedor de um cadastro do grupo). Nenhum → aprovadores.
CREATE OR REPLACE FUNCTION private.credito_alerta_omie_destino(p_raiz uuid)
RETURNS TABLE (destino text, destinatarios uuid[])
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH donos AS (
    SELECT DISTINCT a.owner_user_id AS u
      FROM public.carteira_assignments a
      LEFT JOIN public.customer_canonical_alias ca
             ON ca.alias_user_id = a.customer_user_id AND ca.status = 'active'
     WHERE COALESCE(ca.canonical_user_id, a.customer_user_id) = p_raiz
       AND a.eligible AND a.owner_user_id IS NOT NULL
       AND EXISTS (SELECT 1 FROM public.user_roles ur
                    WHERE ur.user_id = a.owner_user_id AND ur.role::text IN ('employee','master'))
  )
  SELECT CASE WHEN EXISTS (SELECT 1 FROM donos) THEN 'vendedor' ELSE 'founder_sem_vendedor' END,
         CASE WHEN EXISTS (SELECT 1 FROM donos) THEN (SELECT array_agg(u ORDER BY u) FROM donos)
              ELSE COALESCE((SELECT array_agg(x.user_id ORDER BY x.user_id) FROM public.credito_aprovador x),
                            '{}'::uuid[]) END;
$$;

-- ── 3. 🟡 sem_limite: PV Omie ABERTO cuja decisão VIGENTE é sem_limite (sem corte de 60 d) ───────
CREATE OR REPLACE FUNCTION private.credito_alerta_omie_amarelo()
RETURNS TABLE (pvs integer, grupos integer, valor_brl numeric)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH ult AS (
    SELECT DISTINCT ON (d.sales_order_id, d.company)
           d.sales_order_id, d.company, d.motivo, d.origem, d.grupo_user_id, d.valor_brl AS valor, d.avaliado_em
      FROM public.credito_sombra_decisao d
      JOIN public.sales_orders s ON s.id = d.sales_order_id
     WHERE s.status NOT IN ('faturado','cancelado') AND s.deleted_at IS NULL
     ORDER BY d.sales_order_id, d.company, d.avaliado_em DESC, d.id DESC
  )
  SELECT count(*)::integer, count(DISTINCT u.grupo_user_id)::integer, COALESCE(sum(u.valor), 0)
    FROM ult u
   WHERE u.motivo = 'sem_limite' AND u.origem = 'omie'
     AND NOT EXISTS (SELECT 1 FROM public.credito_sombra_tentativa t
                      WHERE t.sales_order_id = u.sales_order_id AND t.company = u.company
                        AND t.resultado <> 'erro' AND t.criada_em > u.avaliado_em);
$$;

-- ── 4. O job (cron 15 min) ─────────────────────────────────────────────────────────────────
-- Ordem: entrada → reconferência → desfecho → envio → re-endereçamento → push (só reconferidos no tick).
CREATE OR REPLACE FUNCTION private.credito_alerta_omie_tick()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  c_motivo constant text := 'piso_vencido_60d';
  -- estágios DEPOIS do piso e do sync na cadeia da sombra: só eles provam que a dívida sumiu
  c_pos_sync constant text[] := ARRAY['sem_limite','grupo_mudou','limite_desatualizado','risco_alto',
    'risco_sem_evidencia','prazo_ilegivel','prazo_acima','exposicao_indeterminada','estoura_limite','dentro_limite'];
  v_rodada uuid := gen_random_uuid();
  v_reconf uuid[] := '{}';                 -- episódios reavaliados NESTE tick
  v_vermelho uuid[] := '{}';               -- ... cujo resultado foi 🔴 piso de novo, na MESMA raiz
  r record;
  e record;
  g record;
  v_ult record;
  v_id uuid;
  v_ep uuid;
  v_res jsonb;
  v_motivo text;
  v_raiz_ok boolean;
  v_dest uuid[];
  v_destino text;
  v_gatilho text;
  v_canal text;
  v_lote uuid;
  v_valor numeric;
  v_desf text;
  n_desf integer := 0;
  n_fech integer := 0;
  n_ep integer := 0;
  n_pv integer := 0;
  n_env integer := 0;
  n_push integer := 0;
  n_sem integer := 0;
  n_err integer := 0;
BEGIN
  -- um tick por vez: o 2º espera e enxerga o que o 1º gravou
  PERFORM pg_advisory_xact_lock(hashtext('credito.alerta_omie'));
  PERFORM public.credito_portao(v_rodada::text);
  INSERT INTO public.credito_alerta_omie_rodada (id) VALUES (v_rodada);
  PERFORM public.credito_portao(NULL);

  -- 1. entrada: PV Omie ABERTO cuja decisão VIGENTE é 🔴 piso, posterior ao último fechamento da raiz.
  --    Vigente = a mais nova, sem tentativa não-erro depois dela (régua de credito_sombra_pv_atual).
  --    Limite conhecido: PV que ficou "segurado" num episódio fechado não entra no episódio NOVO da mesma
  --    raiz até a sombra reavaliá-lo (perda de recall, nunca de precisão).
  FOR r IN
    WITH ult AS (
      SELECT DISTINCT ON (d.sales_order_id, d.company)
             d.id, d.sales_order_id, d.company, d.motivo, d.origem, d.grupo_user_id, d.valor_brl, d.avaliado_em
        FROM public.credito_sombra_decisao d
        JOIN public.sales_orders s ON s.id = d.sales_order_id
       WHERE s.status NOT IN ('faturado','cancelado') AND s.deleted_at IS NULL
       ORDER BY d.sales_order_id, d.company, d.avaliado_em DESC, d.id DESC
    )
    SELECT u.* FROM ult u
     WHERE u.motivo = c_motivo AND u.grupo_user_id IS NOT NULL AND u.origem = 'omie'
       AND NOT EXISTS (SELECT 1 FROM public.credito_sombra_tentativa t
                        WHERE t.sales_order_id = u.sales_order_id AND t.company = u.company
                          AND t.resultado <> 'erro' AND t.criada_em > u.avaliado_em)
       AND u.avaliado_em > COALESCE((SELECT max(x.fechado_em) FROM public.credito_alerta_omie_episodio x
                                      WHERE x.grupo_user_id = u.grupo_user_id AND x.motivo = c_motivo),
                                    '-infinity'::timestamptz)
       AND NOT EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p
                         JOIN public.credito_alerta_omie_episodio x ON x.id = p.episodio_id
                        WHERE x.status = 'aberto' AND p.sales_order_id = u.sales_order_id AND p.company = u.company)
     ORDER BY u.avaliado_em, u.id
  LOOP
    BEGIN
      SELECT x.id INTO v_ep FROM public.credito_alerta_omie_episodio x
       WHERE x.grupo_user_id = r.grupo_user_id AND x.motivo = c_motivo AND x.status = 'aberto';
      IF NOT FOUND THEN
        v_ep := gen_random_uuid();
        PERFORM public.credito_portao(v_ep::text);
        INSERT INTO public.credito_alerta_omie_episodio (id, grupo_user_id, motivo)
        VALUES (v_ep, r.grupo_user_id, c_motivo);
        n_ep := n_ep + 1;
      END IF;
      v_id := gen_random_uuid();
      PERFORM public.credito_portao(v_id::text);
      INSERT INTO public.credito_alerta_omie_pv (id, episodio_id, sales_order_id, company, decisao_id, valor_brl)
      VALUES (v_id, v_ep, r.sales_order_id, r.company, r.id, r.valor_brl);
      n_pv := n_pv + 1;
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] entrada do PV %: % (%)', r.sales_order_id, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 2. reconferência: a avaliação da sombra, reexecutada. Entra quem nunca foi reconferido, quem não é
  --    há 1 h, quem tem PV que acabou de sair, e quem tem envio NÃO emitido cujo dono atual tem assinatura
  --    (o push só sai de episódio reconferido NESTE tick).
  FOR e IN SELECT ep.id, ep.grupo_user_id, d.sales_order_id, d.company, d.omie_codigo_cliente,
                  d.valor_brl, d.prazo_dias
             FROM public.credito_alerta_omie_episodio ep
             CROSS JOIN LATERAL (
               SELECT dd.* FROM public.credito_alerta_omie_pv p
                 JOIN public.credito_sombra_decisao dd ON dd.id = p.decisao_id
                WHERE p.episodio_id = ep.id
                ORDER BY dd.avaliado_em DESC, dd.id DESC LIMIT 1) d
             CROSS JOIN LATERAL (
               SELECT EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p
                                LEFT JOIN public.sales_orders s ON s.id = p.sales_order_id
                               WHERE p.episodio_id = ep.id AND p.desfecho IS NULL
                                 AND (s.id IS NULL OR s.deleted_at IS NOT NULL
                                      OR s.status IN ('faturado','cancelado'))) AS saiu,
                      EXISTS (SELECT 1 FROM public.credito_alerta_omie_envio v
                               CROSS JOIN LATERAL private.credito_alerta_omie_destino(ep.grupo_user_id) dn
                              WHERE v.episodio_id = ep.id AND v.status <> 'enfileirado'
                                AND EXISTS (SELECT 1 FROM public.push_subscriptions ps
                                             WHERE ps.user_id = ANY (dn.destinatarios))) AS vai_sair) sx
            WHERE ep.status = 'aberto'
              AND (sx.saiu OR sx.vai_sair OR ep.reconferido_em IS NULL OR ep.reconferido_em < now() - interval '1 hour')
            ORDER BY sx.saiu DESC, sx.vai_sair DESC, ep.reconferido_em NULLS FIRST, ep.id
            LIMIT 60 LOOP
    BEGIN
      v_res := private.credito_sombra_avaliar(e.sales_order_id, e.company, e.omie_codigo_cliente,
                                              e.valor_brl, e.prazo_dias);
      v_motivo := v_res ->> 'motivo';
      v_raiz_ok := (v_res ->> 'grupo_user_id') IS NOT NULL AND (v_res ->> 'grupo_user_id')::uuid = e.grupo_user_id;
      PERFORM public.credito_portao(e.id::text);
      -- fecha só com EVIDÊNCIA: estágio posterior ao sync, mesma raiz, e o piso limpo por PAGAMENTO —
      -- exceção de crédito de UM pedido (excecao_id/excecao_valida) não prova que a dívida sumiu
      IF v_motivo = ANY (c_pos_sync)
         AND v_raiz_ok
         AND (v_res -> 'piso' ->> 'excecao_id') IS NULL
         AND (v_res -> 'piso' ->> 'motivo') IS DISTINCT FROM 'excecao_valida' THEN
        UPDATE public.credito_alerta_omie_episodio
           SET status = 'fechado', fechado_em = now(), motivo_fechamento = 'piso_regularizado',
               reconferido_em = now(), ultimo_motivo = v_motivo
         WHERE id = e.id AND status = 'aberto';
        FOR r IN SELECT p.id, s.status, (s.id IS NULL OR s.deleted_at IS NOT NULL) AS excluido
                   FROM public.credito_alerta_omie_pv p
                   LEFT JOIN public.sales_orders s ON s.id = p.sales_order_id
                  WHERE p.episodio_id = e.id AND p.desfecho IS NULL LOOP
          PERFORM public.credito_portao(r.id::text);
          UPDATE public.credito_alerta_omie_pv p
             SET desfecho = CASE WHEN r.status = 'faturado' THEN 'faturado_apos_regularizar'
                                 WHEN r.excluido THEN 'excluido'
                                 WHEN r.status = 'cancelado' THEN 'cancelado'
                                 ELSE 'segurado_ate_regularizar' END,
                 desfecho_em = now(),
                 alertado_antes = EXISTS (SELECT 1 FROM public.credito_alerta_omie_envio v
                                           WHERE v.episodio_id = e.id AND v.status = 'enfileirado')
           WHERE p.id = r.id AND p.desfecho IS NULL;
        END LOOP;
        n_fech := n_fech + 1;
      ELSE
        -- 🔴 de OUTRA raiz não confirma este episódio (P1-3): fica visível como raiz_divergente
        UPDATE public.credito_alerta_omie_episodio
           SET reconferido_em = now(), ultimo_motivo = CASE WHEN v_raiz_ok THEN v_motivo ELSE 'raiz_divergente' END
         WHERE id = e.id AND status = 'aberto';
        IF v_motivo = c_motivo AND v_raiz_ok THEN
          v_vermelho := v_vermelho || e.id;
        END IF;
      END IF;
      v_reconf := v_reconf || e.id;
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] reconferir episódio %: % (%)', e.id, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 3. desfecho dos PVs que saíram, em episódios ainda abertos E reconferidos neste tick.
  --    Faturado com exceção de crédito do PRÓPRIO pedido, válida depois da entrada = autorizado (P1-8).
  FOR r IN SELECT p.id, p.episodio_id, s.status, (s.id IS NULL OR s.deleted_at IS NOT NULL) AS excluido,
                  EXISTS (SELECT 1 FROM public.venda_excecao_credito x
                           WHERE x.sales_order_id = p.sales_order_id AND x.company = p.company
                             AND x.valido_ate > p.entrou_em) AS com_excecao
             FROM public.credito_alerta_omie_pv p
             JOIN public.credito_alerta_omie_episodio ep ON ep.id = p.episodio_id AND ep.status = 'aberto'
             LEFT JOIN public.sales_orders s ON s.id = p.sales_order_id
            WHERE p.desfecho IS NULL AND p.episodio_id = ANY (v_reconf)
              AND (s.id IS NULL OR s.deleted_at IS NOT NULL OR s.status IN ('faturado','cancelado')) LOOP
    v_desf := CASE
      WHEN r.status = 'faturado' AND r.com_excecao THEN 'faturado_com_excecao'
      WHEN r.status = 'faturado' AND r.episodio_id = ANY (v_vermelho) THEN 'faturado_com_episodio_aberto'
      WHEN r.status = 'faturado' THEN 'faturado_piso_nao_confirmado'
      WHEN r.excluido THEN 'excluido'
      ELSE 'cancelado' END;
    PERFORM public.credito_portao(r.id::text);
    UPDATE public.credito_alerta_omie_pv p
       SET desfecho = v_desf, desfecho_em = now(),
           alertado_antes = EXISTS (SELECT 1 FROM public.credito_alerta_omie_envio v
                                     WHERE v.episodio_id = r.episodio_id AND v.status = 'enfileirado')
     WHERE p.id = r.id AND p.desfecho IS NULL;
    n_desf := n_desf + 1;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 4. envios: episódio aberto, com PV pendente, cuja ÚLTIMA reconferência deu 🔴 piso na mesma raiz
  FOR e IN SELECT ep.id, ep.grupo_user_id,
                  (SELECT count(*) FROM public.credito_alerta_omie_pv p
                    WHERE p.episodio_id = ep.id AND p.desfecho IS NULL)::integer AS pvs,
                  (SELECT sum(p.valor_brl) FROM public.credito_alerta_omie_pv p
                    WHERE p.episodio_id = ep.id AND p.desfecho IS NULL) AS valor,
                  (SELECT max(p.entrou_em) FROM public.credito_alerta_omie_pv p WHERE p.episodio_id = ep.id) AS ult_entrada,
                  (SELECT (dd.piso ->> 'vencido')::numeric
                     FROM public.credito_alerta_omie_pv p JOIN public.credito_sombra_decisao dd ON dd.id = p.decisao_id
                    WHERE p.episodio_id = ep.id ORDER BY dd.avaliado_em DESC, dd.id DESC LIMIT 1) AS vencido
             FROM public.credito_alerta_omie_episodio ep
            WHERE ep.status = 'aberto' AND ep.ultimo_motivo = c_motivo
              AND EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p WHERE p.episodio_id = ep.id AND p.desfecho IS NULL)
            ORDER BY ep.aberto_em, ep.id LOOP
    BEGIN
      SELECT v.status, v.criado_em, v.enfileirado_em INTO v_ult
        FROM public.credito_alerta_omie_envio v
       WHERE v.episodio_id = e.id ORDER BY v.criado_em DESC, v.id DESC LIMIT 1;
      IF NOT FOUND THEN
        v_gatilho := 'abertura';
      ELSIF v_ult.status <> 'enfileirado' OR v_ult.enfileirado_em > now() - interval '7 days' THEN
        v_gatilho := NULL;                      -- envio em retry, ou avisado há menos de 7 d
      ELSIF NOT EXISTS (SELECT 1 FROM public.credito_alerta_omie_envio v
                         WHERE v.episodio_id = e.id AND v.aberto_em >= v_ult.enfileirado_em) THEN
        -- abertura conta por EPISÓDIO: abrir o link de um aviso antigo depois do último também vale
        v_gatilho := 'sem_acao_7d';
      ELSIF e.ult_entrada > v_ult.enfileirado_em THEN
        -- PV novo depois que o último aviso SAIU (não depois de ele ter sido criado sem canal) — P2-1
        v_gatilho := 'pv_novo_7d';
      ELSE
        v_gatilho := NULL;
      END IF;
      CONTINUE WHEN v_gatilho IS NULL;

      SELECT dn.destino, dn.destinatarios INTO v_destino, v_dest
        FROM private.credito_alerta_omie_destino(e.grupo_user_id) dn;

      v_id := gen_random_uuid();
      PERFORM public.credito_portao(v_id::text);
      INSERT INTO public.credito_alerta_omie_envio
        (id, episodio_id, gatilho, destino, destinatarios, pvs, valor_brl, vencido_brl)
      VALUES (v_id, e.id, v_gatilho, v_destino, COALESCE(v_dest, '{}'), e.pvs, e.valor, e.vencido);
      n_env := n_env + 1;
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] envio do episódio %: % (%)', e.id, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 4b. re-endereçamento (P1-2): envio NÃO emitido vai ao dono ATUAL da carteira, nunca ao de quando nasceu
  FOR r IN SELECT v.id, dn.destino, dn.destinatarios
             FROM public.credito_alerta_omie_envio v
             JOIN public.credito_alerta_omie_episodio ep ON ep.id = v.episodio_id
             CROSS JOIN LATERAL private.credito_alerta_omie_destino(ep.grupo_user_id) dn
            WHERE v.status <> 'enfileirado'
              AND (v.destino IS DISTINCT FROM dn.destino OR v.destinatarios IS DISTINCT FROM dn.destinatarios) LOOP
    BEGIN
      PERFORM public.credito_portao(r.id::text);
      UPDATE public.credito_alerta_omie_envio
         SET destino = r.destino, destinatarios = r.destinatarios
       WHERE id = r.id AND status <> 'enfileirado';
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] re-endereçar envio %: % (%)', r.id, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  -- 5. push AGRUPADO por destinatário: envios não emitidos de episódios com PV pendente, 🔴 reconfirmado
  --    NESTE tick (P1-6). Canal medido ANTES (sem segredo ou sem assinatura, _push_enviar volta em silêncio).
  FOR g IN SELECT v.destinatarios, array_agg(v.id ORDER BY v.id) AS ids,
                  array_agg(DISTINCT v.episodio_id) AS eps
             FROM public.credito_alerta_omie_envio v
             JOIN public.credito_alerta_omie_episodio ep ON ep.id = v.episodio_id AND ep.status = 'aberto'
                                                         AND ep.ultimo_motivo = 'piso_vencido_60d'
            WHERE v.status IN ('pendente','sem_canal')
              AND ep.id = ANY (v_vermelho)
              AND EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p WHERE p.episodio_id = ep.id AND p.desfecho IS NULL)
            GROUP BY v.destinatarios LOOP
    BEGIN
      v_canal := CASE
        WHEN cardinality(g.destinatarios) = 0 THEN 'sem_destinatario'
        WHEN NOT EXISTS (SELECT 1 FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET'
                          AND COALESCE(decrypted_secret, '') <> '') THEN 'sem_cron_secret'
        WHEN NOT EXISTS (SELECT 1 FROM public.push_subscriptions ps
                          WHERE ps.user_id = ANY (g.destinatarios)) THEN 'sem_assinatura_push'
      END;
      v_lote := NULL;
      IF v_canal IS NULL THEN
        v_lote := gen_random_uuid();
        SELECT sum(p.valor_brl) INTO v_valor FROM public.credito_alerta_omie_pv p
         WHERE p.episodio_id = ANY (g.eps) AND p.desfecho IS NULL;
        -- sem nome de cliente na tela bloqueada; separadores fixos (to_char G/D seguem lc_numeric)
        PERFORM public._push_enviar(g.destinatarios, 'Crédito: título vencido há mais de 60 dias',
          format('%s cliente(s) com pedido aberto no Omie · R$ %s', cardinality(g.eps),
                 translate(to_char(v_valor, 'FM999,999,990.00'), ',.', '.,')),
          '/credito/alerta/abrir/' || v_lote::text, 'credito-omie-' || v_lote::text);
        n_push := n_push + 1;
      END IF;
      FOREACH v_id IN ARRAY g.ids LOOP
        PERFORM public.credito_portao(v_id::text);
        IF v_canal IS NULL THEN
          UPDATE public.credito_alerta_omie_envio
             SET status = 'enfileirado', motivo_sem_canal = NULL, enfileirado_em = now(), push_lote_id = v_lote,
                 tentativas = tentativas + 1, ultima_tentativa_em = now()
           WHERE id = v_id AND status <> 'enfileirado';
        ELSE
          UPDATE public.credito_alerta_omie_envio
             SET status = 'sem_canal', motivo_sem_canal = v_canal,
                 tentativas = tentativas + 1, ultima_tentativa_em = now()
           WHERE id = v_id AND status <> 'enfileirado';
          n_sem := n_sem + 1;
        END IF;
      END LOOP;
      PERFORM public.credito_portao(NULL);
    EXCEPTION WHEN OTHERS THEN
      n_err := n_err + 1;
      RAISE WARNING '[credito_alerta_omie] push para %: % (%)', g.destinatarios, SQLERRM, SQLSTATE;
    END;
  END LOOP;
  PERFORM public.credito_portao(NULL);

  PERFORM public.credito_portao(v_rodada::text);
  UPDATE public.credito_alerta_omie_rodada
     SET status = 'ok', terminado_em = clock_timestamp(), erros = n_err,
         contagens = jsonb_build_object('desfechos', n_desf, 'fechados', n_fech, 'episodios_novos', n_ep,
                       'pvs_novos', n_pv, 'envios_novos', n_env, 'pushes', n_push, 'sem_canal', n_sem)
   WHERE id = v_rodada;
  PERFORM public.credito_portao(NULL);
  RETURN jsonb_build_object('rodada', v_rodada, 'erros', n_err, 'desfechos', n_desf, 'fechados', n_fech,
           'episodios_novos', n_ep, 'pvs_novos', n_pv, 'envios_novos', n_env, 'pushes', n_push, 'sem_canal', n_sem);
END;
$$;

-- ── 5. Resumo diário do founder — só depois de uma rodada medida (P1-9) ──────────────────────────
CREATE OR REPLACE FUNCTION private.credito_alerta_omie_resumo_diario()
RETURNS text
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_dia date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_id uuid := gen_random_uuid();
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

  PERFORM public.credito_portao(v_id::text);
  INSERT INTO public.credito_alerta_omie_resumo
    (id, dia, episodios_abertos, episodios_novos_24h, pvs_pendentes, valor_pendente_brl, top5,
     amarelo_pvs, amarelo_grupos, amarelo_valor_brl, destinatarios, status, motivo_sem_canal)
  VALUES (v_id, v_dia, v_ab, v_novos, v_pvs, v_valor, v_top, v_am.pvs, v_am.grupos, v_am.valor_brl,
          COALESCE(v_dest, '{}'), v_status, v_canal);
  PERFORM public.credito_portao(NULL);
  RETURN v_status;
END;
$$;

-- ── 6. Leitura do gestor (/credito/fila, aba Omie) — com o total antes do LIMIT (P2-5) ─────────────
CREATE OR REPLACE FUNCTION public.credito_alerta_omie_painel()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_am record;
BEGIN
  IF NOT COALESCE(public.pode_ver_carteira_completa(auth.uid()), false) THEN
    RAISE EXCEPTION 'credito_alerta_omie_painel: sem permissão' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_am FROM private.credito_alerta_omie_amarelo();
  RETURN jsonb_build_object(
    'amarelo', jsonb_build_object('pvs', v_am.pvs, 'grupos', v_am.grupos, 'valor_brl', v_am.valor_brl),
    'vermelho_total', (SELECT count(*) FROM public.credito_alerta_omie_episodio ep
                        WHERE ep.status = 'aberto'
                          AND EXISTS (SELECT 1 FROM public.credito_alerta_omie_pv p
                                       WHERE p.episodio_id = ep.id AND p.desfecho IS NULL)),
    'vermelho', COALESCE((
      SELECT jsonb_agg(x ORDER BY x.valor_brl DESC, x.episodio_id)
        FROM (SELECT ep.id AS episodio_id, ep.grupo_user_id, COALESCE(pr.razao_social, pr.name) AS nome,
                     ep.aberto_em, ep.ultimo_motivo, ep.reconferido_em, pp.pvs, pp.valor_brl, ue.vencido_brl,
                     ue.status AS envio_status, ue.destino AS envio_destino, ue.motivo_sem_canal,
                     ue.enfileirado_em, ue.aberto_em AS envio_aberto_em
                FROM public.credito_alerta_omie_episodio ep
                CROSS JOIN LATERAL (SELECT count(*)::integer AS pvs, sum(p.valor_brl) AS valor_brl
                                      FROM public.credito_alerta_omie_pv p
                                     WHERE p.episodio_id = ep.id AND p.desfecho IS NULL) pp
                LEFT JOIN LATERAL (SELECT v.* FROM public.credito_alerta_omie_envio v
                                    WHERE v.episodio_id = ep.id ORDER BY v.criado_em DESC, v.id DESC LIMIT 1) ue ON true
                LEFT JOIN public.profiles pr ON pr.user_id = ep.grupo_user_id
               WHERE ep.status = 'aberto' AND pp.pvs > 0
               ORDER BY pp.valor_brl DESC, ep.id
               LIMIT 50) x), '[]'::jsonb),
    'sensor', (SELECT jsonb_build_object(
        'episodios', (SELECT count(*) FROM public.credito_alerta_omie_episodio),
        'episodios_regularizados', (SELECT count(*) FROM public.credito_alerta_omie_episodio
                                     WHERE motivo_fechamento = 'piso_regularizado'),
        'envios_emitidos', (SELECT count(*) FROM public.credito_alerta_omie_envio WHERE status = 'enfileirado'),
        'envios_sem_canal', (SELECT count(*) FROM public.credito_alerta_omie_envio WHERE status = 'sem_canal'),
        'envios_abertos', (SELECT count(*) FROM public.credito_alerta_omie_envio WHERE aberto_em IS NOT NULL),
        'pv_faturado_com_episodio_aberto', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                             WHERE desfecho = 'faturado_com_episodio_aberto'),
        'pv_faturado_apos_alerta', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                     WHERE desfecho = 'faturado_com_episodio_aberto' AND alertado_antes),
        -- segurado só conta se houve aviso emitido antes (fechar no mesmo tick da entrada não é "segurado")
        'pv_segurado', (SELECT count(*) FROM public.credito_alerta_omie_pv
                         WHERE desfecho = 'segurado_ate_regularizar' AND alertado_antes),
        'pv_faturado_piso_nao_confirmado', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                             WHERE desfecho = 'faturado_piso_nao_confirmado'),
        'pv_faturado_com_excecao', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                     WHERE desfecho = 'faturado_com_excecao'),
        'pv_faturado_apos_regularizar', (SELECT count(*) FROM public.credito_alerta_omie_pv
                                          WHERE desfecho = 'faturado_apos_regularizar'),
        'pv_excluido', (SELECT count(*) FROM public.credito_alerta_omie_pv WHERE desfecho = 'excluido'),
        'pv_cancelado', (SELECT count(*) FROM public.credito_alerta_omie_pv WHERE desfecho = 'cancelado'),
        'pv_pendente', (SELECT count(*) FROM public.credito_alerta_omie_pv WHERE desfecho IS NULL))),
    'resumo', (SELECT to_jsonb(r) FROM public.credito_alerta_omie_resumo r ORDER BY r.dia DESC LIMIT 1),
    'rodada', (SELECT jsonb_build_object('iniciado_em', r.iniciado_em, 'terminado_em', r.terminado_em,
                                         'status', r.status, 'erros', r.erros)
                 FROM public.credito_alerta_omie_rodada r ORDER BY r.iniciado_em DESC LIMIT 1));
END;
$$;

-- ── 7. Abertura do alerta — valores de HOJE só para o dono atual ou gestor (P1-2) ─────────────────
-- Só um DESTINATÁRIO daquele lote abre (grava em nome de quem clicou, nunca de outro). Quem recebeu o aviso
-- e já não é o dono da carteira vê a FOTO do aviso (pvs/valor de quando ele saiu), nunca PV posterior.
CREATE OR REPLACE FUNCTION public.credito_alerta_omie_abrir(p_lote uuid)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_gestor boolean;
  r record;
BEGIN
  IF v_uid IS NULL OR p_lote IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.credito_alerta_omie_envio v
        WHERE v.push_lote_id = p_lote AND v_uid = ANY (v.destinatarios)) THEN
    RAISE EXCEPTION 'credito_alerta_omie_abrir: alerta inexistente ou de outro destinatário' USING ERRCODE = '42501';
  END IF;
  v_gestor := COALESCE(private.pode_ver_carteira_completa(v_uid), false);
  FOR r IN SELECT v.id FROM public.credito_alerta_omie_envio v
            WHERE v.push_lote_id = p_lote AND v.aberto_em IS NULL
            ORDER BY v.id FOR UPDATE LOOP
    PERFORM public.credito_portao(r.id::text);
    UPDATE public.credito_alerta_omie_envio SET aberto_em = now(), aberto_por = v_uid
     WHERE id = r.id AND aberto_em IS NULL;
  END LOOP;
  PERFORM public.credito_portao(NULL);
  RETURN COALESCE((
    SELECT jsonb_agg(x ORDER BY x.valor_brl DESC NULLS LAST, x.grupo_user_id)
      FROM (SELECT ep.grupo_user_id, COALESCE(pr.razao_social, pr.name) AS nome,
                   ep.status = 'aberto' AS episodio_aberto,
                   CASE WHEN at.atual THEN pp.pvs ELSE v.pvs END AS pvs,
                   CASE WHEN at.atual THEN pp.valor_brl ELSE v.valor_brl END AS valor_brl,
                   v.vencido_brl, at.atual
              FROM public.credito_alerta_omie_envio v
              JOIN public.credito_alerta_omie_episodio ep ON ep.id = v.episodio_id
              CROSS JOIN LATERAL (SELECT v_gestor OR v_uid = ANY (dn.destinatarios) AS atual
                                    FROM private.credito_alerta_omie_destino(ep.grupo_user_id) dn) at
              CROSS JOIN LATERAL (SELECT count(*)::integer AS pvs, sum(p.valor_brl) AS valor_brl
                                    FROM public.credito_alerta_omie_pv p
                                   WHERE p.episodio_id = ep.id AND p.desfecho IS NULL) pp
              LEFT JOIN public.profiles pr ON pr.user_id = ep.grupo_user_id
             WHERE v.push_lote_id = p_lote) x), '[]'::jsonb);
END;
$$;

-- ── 8. Grants (fecho por allowlist) ─────────────────────────────────────────────────────────
DO $grants$
DECLARE
  f record;
  g record;
BEGIN
  FOR f IN SELECT p.oid::regprocedure::text AS sig
             FROM pg_proc p
            WHERE p.oid IN ('private.credito_alerta_omie_destino(uuid)'::regprocedure,
                            'private.credito_alerta_omie_amarelo()'::regprocedure,
                            'private.credito_alerta_omie_tick()'::regprocedure,
                            'private.credito_alerta_omie_resumo_diario()'::regprocedure,
                            'public.credito_alerta_omie_painel()'::regprocedure,
                            'public.credito_alerta_omie_abrir(uuid)'::regprocedure) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', f.sig);
    FOR g IN SELECT DISTINCT a.grantee::regrole::text AS papel
               FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
              WHERE p.oid = f.sig::regprocedure AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', f.sig, g.papel);
    END LOOP;
  END LOOP;
END
$grants$;
REVOKE ALL ON FUNCTION public.credito_alerta_omie_painel() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.credito_alerta_omie_abrir(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.credito_alerta_omie_painel() TO authenticated;
GRANT EXECUTE ON FUNCTION public.credito_alerta_omie_abrir(uuid) TO authenticated;

-- ── 9. Cron do resumo: de hora em hora das 08:00 às 11:00 de SP (o 1º que achar rodada medida grava) ──
DO $cron$
BEGIN
  IF to_regnamespace('cron') IS NULL OR to_regprocedure('cron.schedule(text,text,text)') IS NULL THEN
    RAISE NOTICE 'pg_cron ausente: job do resumo não re-agendado';
    RETURN;
  END IF;
  PERFORM cron.unschedule(j.jobid) FROM cron.job j WHERE j.jobname = 'credito-alerta-omie-resumo';
  PERFORM cron.schedule('credito-alerta-omie-resumo', '0 11-14 * * *', 'SELECT private.credito_alerta_omie_resumo_diario();');
END
$cron$;

-- ── 10. Pós-condição ───────────────────────────────────────────────────────────────────────
DO $pos$
DECLARE
  t text;
  f text;
  v_ruim text;
BEGIN
  FOREACH t IN ARRAY ARRAY['credito_alerta_omie_rodada','credito_alerta_omie_episodio','credito_alerta_omie_pv',
                           'credito_alerta_omie_envio','credito_alerta_omie_resumo'] LOOP
    IF NOT (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid = ('public.' || t)::regclass) THEN
      RAISE EXCEPTION 'POS credito-alerta-omie-codex: % sem RLS', t;
    END IF;
    IF (SELECT count(*) FROM pg_policy WHERE polrelid = ('public.' || t)::regclass) <> 1
       OR NOT EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = ('public.' || t)::regclass
                        AND pg_get_expr(polqual, polrelid) LIKE '%private.pode_ver_carteira_completa%') THEN
      RAISE EXCEPTION 'POS credito-alerta-omie-codex: policy de % não usa o helper private', t;
    END IF;
    IF has_table_privilege('anon', 'public.' || t, 'SELECT')
       OR has_table_privilege('authenticated', 'public.' || t, 'INSERT')
       OR has_table_privilege('authenticated', 'public.' || t, 'UPDATE')
       OR has_table_privilege('authenticated', 'public.' || t, 'DELETE') THEN
      RAISE EXCEPTION 'POS credito-alerta-omie-codex: % com privilégio aberto', t;
    END IF;
    IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = ('public.' || t)::regclass
          AND tgname IN ('credito_alerta_guarda_linha','credito_alerta_guarda_truncate') AND NOT tgisinternal) <> 2 THEN
      RAISE EXCEPTION 'POS credito-alerta-omie-codex: % sem as guardas de escrita', t;
    END IF;
  END LOOP;
  IF has_function_privilege('authenticated', 'private.pode_ver_carteira_completa(uuid)', 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'POS credito-alerta-omie-codex: authenticated não executa o helper da policy';
  END IF;

  -- ACL: ninguém por PUBLIC; anon nunca; authenticated só nas duas públicas
  FOREACH f IN ARRAY ARRAY['private.credito_alerta_omie_destino(uuid)', 'private.credito_alerta_omie_amarelo()',
                           'private.credito_alerta_omie_tick()', 'private.credito_alerta_omie_resumo_diario()',
                           'public.credito_alerta_omie_painel()', 'public.credito_alerta_omie_abrir(uuid)'] LOOP
    IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                WHERE p.oid = f::regprocedure AND a.grantee = 0) THEN
      RAISE EXCEPTION 'POS credito-alerta-omie-codex: % executável por PUBLIC', f;
    END IF;
    IF has_function_privilege('anon', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'POS credito-alerta-omie-codex: % executável por anon', f;
    END IF;
    IF has_function_privilege('authenticated', f, 'EXECUTE') <> (f LIKE 'public.%') THEN
      RAISE EXCEPTION 'POS credito-alerta-omie-codex: ACL de authenticated errada em %', f;
    END IF;
  END LOOP;

  -- nada fora do escopo mudou (sombra, fila, push, gate da carteira)
  SELECT string_agg(a.sig, ', ') INTO v_ruim
    FROM _alerta_codex_antes a
    LEFT JOIN pg_proc p ON p.oid = to_regprocedure(a.sig)
   WHERE p.oid IS NULL OR md5(p.prosrc) IS DISTINCT FROM a.corpo;
  IF v_ruim IS NOT NULL OR (SELECT count(*) FROM _alerta_codex_antes) <> 6 THEN
    RAISE EXCEPTION 'POS credito-alerta-omie-codex: corpo fora do escopo mudou: %', COALESCE(v_ruim, 'contagem');
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'credito_alerta_omie_pv_desfecho_check'
                   AND pg_get_constraintdef(oid) LIKE '%faturado_com_excecao%') THEN
    RAISE EXCEPTION 'POS credito-alerta-omie-codex: desfecho faturado_com_excecao ausente';
  END IF;

  IF to_regnamespace('cron') IS NOT NULL AND (
       (SELECT count(*) FROM cron.job WHERE jobname = 'credito-alerta-omie'
           AND command = 'SELECT private.credito_alerta_omie_tick();' AND active) <> 1
    OR (SELECT count(*) FROM cron.job WHERE jobname = 'credito-alerta-omie-resumo' AND schedule = '0 11-14 * * *'
           AND command = 'SELECT private.credito_alerta_omie_resumo_diario();' AND active) <> 1
    OR EXISTS (SELECT 1 FROM cron.job WHERE jobname LIKE 'credito-alerta-omie%' AND username <> 'postgres')) THEN
    RAISE EXCEPTION 'POS credito-alerta-omie-codex: cron ausente, duplicado ou com dono errado';
  END IF;
END
$pos$;
