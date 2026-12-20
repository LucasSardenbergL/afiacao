-- ============================================================================================
-- Incidente "cancelado no portal com PC no Omie" FECHA SOZINHO quando o Omie prova o PC ENCERRADO
-- ============================================================================================
-- O BURACO (medido por psql-ro em 2026-12-20): os incidentes `po_no_app` (20261110120000) só fechavam por duas portas —
-- `corrigir_cancelamento_pos_disparo` (que a varredura do portal só chama com a guarda de NF órfã, e a Sayerlack sempre
-- tem NF órfã recente: 10 em 1332/1340/1352) ou a mão de um master. E a varredura não roda de sábado 12h a segunda 6h.
-- 1332, 1340 e 1352 estavam ENCERRADOS no Omie desde 02/12 (publicação de encerrados fresca e habilitada) e mesmo assim
-- os incidentes 25/27/29 seguiram abertos até o founder clicar Resolver um a um (20/12 13:50Z).
--
-- O QUE MUDA:
--   A) resolução nova `encerrado_omie` (CHECK) — distinta de `humano`, com trilha da prova em `justificativa`.
--   B) `sayerlack__resolver_incidente_por_encerrado(p_incidente_id)`: fecha os `po_no_app` ABERTOS cujo PO está no
--      conjunto PROTEGIDO da última publicação de encerrados (`reposicao_encerrados_omie_publicacao.ids` — a coluna
--      `encerrado_omie_em` é editável por staff, a publicação não), e só com publicação `publicado` + `habilitado` +
--      fresca (≤ 26 h, o mesmo limiar da varredura). Sinal POSITIVO do Omie; ausente/sync falho/velho NÃO fecha.
--   C) dois gatilhos chamam o resolvedor: a cada publicação (INSERT/UPDATE da linha publicada) e na ABERTURA de um
--      incidente (o PO pode já estar encerrado quando o portal mostra o cancelamento — caso 1332). Fail-open com
--      WARNING: o resolvedor nunca derruba a publicação de encerrados nem a gravação da situação do portal.
--   D) `sayerlack__incidente_pelo_pedido`: a ocorrência resolvida por `encerrado_omie` não reabre no MESMO episódio
--      (régua do painel: resolvida depois de o 6 ser visto) — senão cada leitura 6→6 recriaria o incidente.
-- Codex (xhigh, 2026-12-20, 3 P1 + 4 P2) entrou: vínculo pedido↔PC no espelho, pedido recente (≤10 d, ainda
-- `em_transito` no motor) fica com o humano, trava consultiva do R59 (abstém com tentativa em voo), SKIP LOCKED +
-- lock_timeout, ACL só do dono, reabertura por episódio. Fica: publicação e abertura concorrentes podem deixar o
-- incidente aberto até a próxima publicação (≤ 1 dia) — atraso, nunca fechamento sem prova.
--   E) `sayerlack_painel_portal()` v2.2: a linha vermelha some também com resolução `encerrado_omie` do episódio
--      atual (mesma régua de #4691). Contrato `versao` 2 inalterado.
-- NÃO muda o status do pedido: sair de `disparado` para `cancelado_humano` declara "a compra morreu SEM mercadoria",
-- e isso segue exclusivo da porta auditada com a guarda de NF órfã (decisão registrada no diário).
-- Escopo: só `po_no_app`. `po_no_espelho_apos_encerrar` reabre pelo trigger do espelho (outra régua) — fora daqui.
--
-- Molde TRAVA → PRE → CREATE → PÓS. SQL Editor/MCP: o BEGIN/COMMIT abaixo é obrigatório (trava + PRE na mesma tx).
-- Prova: db/test-sayerlack-incidente-fecha-por-encerrado.sh (PG17, com falsificação).

BEGIN;

-- TRAVA, antes de ler: ALTERs sem efeito prendem as funções vivas até o COMMIT; a tabela trava pelo ALTER TABLE abaixo.
DO $trava$
BEGIN
  IF to_regprocedure('public.sayerlack_painel_portal()') IS NOT NULL THEN
    ALTER FUNCTION public.sayerlack_painel_portal() STABLE;
  END IF;
  IF to_regprocedure('public.sayerlack__incidente_pelo_pedido()') IS NOT NULL THEN
    ALTER FUNCTION public.sayerlack__incidente_pelo_pedido() VOLATILE;
  END IF;
END
$trava$;
LOCK TABLE public.sayerlack_incidente_cancelado_com_po IN SHARE ROW EXCLUSIVE MODE;

-- PRE: os corpos vivos são os predecessores revisados (prod 2026-12-20, psql-ro) ou já são estes. Outro ABORTA.
DO $pre$
DECLARE
  v_painel text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.sayerlack_painel_portal()'));
  v_pedido text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure('public.sayerlack__incidente_pelo_pedido()'));
BEGIN
  IF v_painel IS NULL OR v_painel NOT IN ('06bb2680a1ae531f7c00bed97693f780', 'bd88c98ab34921313ab5c2851411bdb0') THEN
    RAISE EXCEPTION 'PRE FALHOU: sayerlack_painel_portal vivo (md5 %) não é o predecessor revisado nem este — reveja antes de recriar', v_painel;
  END IF;
  IF v_pedido IS NULL OR v_pedido NOT IN ('2efdb678e86fe7860b371ff39fc7db57', '8fbde602b4eadb09766b9e00372aa996') THEN
    RAISE EXCEPTION 'PRE FALHOU: sayerlack__incidente_pelo_pedido vivo (md5 %) não é o predecessor revisado nem este — reveja antes de recriar', v_pedido;
  END IF;
  IF to_regclass('public.reposicao_encerrados_omie_publicacao') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: reposicao_encerrados_omie_publicacao ausente (R59, 20261018092000) — aplique antes';
  END IF;
END
$pre$;

-- ── A. resolução nova ─────────────────────────────────────────────────────────────────────────────
ALTER TABLE public.sayerlack_incidente_cancelado_com_po DROP CONSTRAINT IF EXISTS sayerlack_incidente_resolucao_check;
ALTER TABLE public.sayerlack_incidente_cancelado_com_po ADD CONSTRAINT sayerlack_incidente_resolucao_check CHECK (
  (resolvido_em IS NULL AND resolucao IS NULL AND resolvido_por IS NULL)
  OR (resolvido_em IS NOT NULL AND resolucao IN ('cancelado_pos_disparo', 'humano', 'encerrado_omie') AND resolvido_por IS NOT NULL));

-- ── B. o resolvedor ───────────────────────────────────────────────────────────────────────────────
-- p_incidente_id NULL = todos os abertos; senão só aquele. Devolve quantos fechou.
CREATE OR REPLACE FUNCTION public.sayerlack__resolver_incidente_por_encerrado(p_incidente_id bigint DEFAULT NULL)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
SET lock_timeout TO '2s'
AS $$
DECLARE
  v_pub record;
  v_inc record;
  v_n integer := 0;
BEGIN
  -- Codex P1-3: serializa com os escritores da publicação (R59: pg_advisory_xact_lock na mesma chave). Tentativa em
  -- voo (ainda não comitada) ⇒ abstém; a próxima publicação fecha. Quem publica já segura a chave (mesma sessão).
  IF NOT pg_try_advisory_xact_lock_shared(hashtext('reposicao_registrar_encerrados_omie:OBEN')) THEN
    RETURN 0;
  END IF;
  SELECT p.seq, p.publicado_em, p.coletado_em, p.ids INTO v_pub
    FROM public.reposicao_encerrados_omie_publicacao p
   WHERE p.empresa::text = 'OBEN' AND p.status = 'publicado' AND p.habilitado IS TRUE
     AND p.publicado_em IS NOT NULL AND p.publicado_em <= now() AND p.publicado_em >= now() - interval '26 hours';
  IF NOT FOUND THEN
    RETURN 0;  -- sem publicação válida e fresca não há prova: nada fecha
  END IF;
  FOR v_inc IN
    SELECT i.id, i.po_omie, p.portal_situacao_em
      FROM public.sayerlack_incidente_cancelado_com_po i
      JOIN public.pedido_compra_sugerido p ON p.id = i.pedido_id
     WHERE i.resolvido_em IS NULL AND i.motivo = 'po_no_app'
       AND (p_incidente_id IS NULL OR i.id = p_incidente_id)
       AND (CASE WHEN i.po_omie ~ '^[0-9]{1,18}$' THEN i.po_omie::bigint END) = ANY (v_pub.ids)
       -- Codex P1-2 (2 rodadas): enquanto o motor conta o pedido como `em_transito` (20261205160000, CTE em_transito),
       -- fechar o alarme esconderia uma subcompra — fica com o humano. Réplica dos DOIS ramos do motor, com 1 dia a
       -- mais de folga: (a) status do 1º ramo com data_ciclo >= LEAST(hoje SP, dia SP do retrato − 1 h) − 7 em QUALQUER
       -- SKU do pedido (retrato velho estende a janela); (b) portal aceito sem nº Omie, sem limite de idade. E um
       -- piso simples de 10 dias por cima.
       AND p.data_ciclo < (now() AT TIME ZONE 'America/Sao_Paulo')::date - 10
       -- `IS NOT TRUE`, não `NOT`: negação é NULL-blind (status_envio_portal nulo sumiria com a linha — ou, no outro
       -- sentido, a deixaria passar)
       AND (p.status_envio_portal IN ('sucesso_portal', 'enviado_portal') AND p.omie_pedido_compra_numero IS NULL) IS NOT TRUE
       AND NOT (p.status IN ('aprovado_aguardando_disparo', 'disparado', 'disparado_simulado', 'concluido_recebido')
                AND EXISTS (SELECT 1 FROM public.pedido_compra_item pci
                              LEFT JOIN public.sku_estoque_atual sea
                                     ON sea.empresa = p.empresa AND sea.sku_codigo_omie = pci.sku_codigo_omie::text
                             WHERE pci.pedido_id = p.id
                               AND p.data_ciclo >= LEAST((now() AT TIME ZONE 'America/Sao_Paulo')::date,
                                                         ((sea.ultima_sincronizacao - interval '1 hour')
                                                            AT TIME ZONE 'America/Sao_Paulo')::date) - 8))
       -- Codex P1-1: o PO do pedido é editável por staff; o PC encerrado tem de ser DESTE pedido no espelho do Omie
       -- (código de integração AFI-<pedido> ou o protocolo entre os contratos do fornecedor). Sem vínculo ⇒ não fecha.
       AND EXISTS (SELECT 1 FROM public.purchase_orders_tracking t
                    WHERE t.empresa::text = 'OBEN' AND t.omie_codigo_pedido = (CASE WHEN i.po_omie ~ '^[0-9]{1,18}$' THEN i.po_omie::bigint END)
                      AND (btrim(COALESCE(t.omie_codigo_integracao, '')) = 'AFI-' || i.pedido_id
                           -- 2ª rodada P1-1: contrato só vale sem AFI- de OUTRO pedido (vínculo contraditório ⇒ não fecha,
                           -- a mesma recusa `po_de_outro_pedido` de sayerlack_vincular_po_manual)
                           OR (btrim(COALESCE(t.omie_codigo_integracao, '')) NOT LIKE 'AFI-%'
                               AND i.protocolo IN (SELECT btrim(cn.n)
                                                     FROM unnest(string_to_array(t.numero_contrato_fornecedor, '/')) AS cn(n)))))
     ORDER BY i.id
     FOR UPDATE OF i SKIP LOCKED  -- Codex P2-6: linha presa por resolução humana concorrente fica para a próxima
  LOOP
    PERFORM set_config('app.sayerlack_incidente_resolver', v_inc.id::text, true);
    UPDATE public.sayerlack_incidente_cancelado_com_po
       -- resolvido DEPOIS do episódio visto (régua do painel e do não-reabrir), mesmo com `portal_situacao_em` gravado
       -- nesta transação ou com relógio da edge à frente do banco.
       SET resolvido_em = GREATEST(clock_timestamp(), v_inc.portal_situacao_em), resolucao = 'encerrado_omie', resolvido_por = 'sistema:encerrados_omie',
           justificativa = format('PO %s ENCERRADO no Omie — publicação de encerrados seq %s (coletada %s, publicada %s)',
                                  v_inc.po_omie, v_pub.seq, v_pub.coletado_em, v_pub.publicado_em)
     WHERE id = v_inc.id AND resolvido_em IS NULL;
    PERFORM set_config('app.sayerlack_incidente_resolver', '', true);
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END;
$$;
REVOKE ALL ON FUNCTION public.sayerlack__resolver_incidente_por_encerrado(bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.sayerlack__resolver_incidente_por_encerrado(bigint) FROM anon;
REVOKE ALL ON FUNCTION public.sayerlack__resolver_incidente_por_encerrado(bigint) FROM authenticated;
-- Codex P2-7: só o dono executa (os triggers são SECURITY DEFINER do mesmo dono). Revoga de TODO outro grantee
-- nominal que os default privileges deram (service_role, sandbox_exec_*…).
DO $acl$
DECLARE r record;
BEGIN
  FOR r IN SELECT DISTINCT g.rolname
             FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a JOIN pg_roles g ON g.oid = a.grantee
            WHERE p.oid = 'public.sayerlack__resolver_incidente_por_encerrado(bigint)'::regprocedure
              AND a.grantee <> p.proowner LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.sayerlack__resolver_incidente_por_encerrado(bigint) FROM %I', r.rolname);
  END LOOP;
END
$acl$;

-- ── C. os gatilhos (fail-open: nunca derrubam quem grava) ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.sayerlack__incidente_fecha_pela_publicacao()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  IF NEW.empresa::text = 'OBEN' AND NEW.status = 'publicado' AND NEW.habilitado IS TRUE THEN
    BEGIN
      PERFORM public.sayerlack__resolver_incidente_por_encerrado(NULL);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'sayerlack__incidente_fecha_pela_publicacao: incidentes não fechados (%: %)', SQLSTATE, SQLERRM;
    END;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_fecha_pela_publicacao() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_fecha_pela_publicacao() FROM anon;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_fecha_pela_publicacao() FROM authenticated;
DROP TRIGGER IF EXISTS trg_incidente_fecha_pela_publicacao ON public.reposicao_encerrados_omie_publicacao;
CREATE TRIGGER trg_incidente_fecha_pela_publicacao
  AFTER INSERT OR UPDATE ON public.reposicao_encerrados_omie_publicacao
  FOR EACH ROW EXECUTE FUNCTION public.sayerlack__incidente_fecha_pela_publicacao();

CREATE OR REPLACE FUNCTION public.sayerlack__incidente_fecha_na_abertura()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $$
BEGIN
  IF NEW.motivo = 'po_no_app' AND NEW.resolvido_em IS NULL THEN
    BEGIN
      PERFORM public.sayerlack__resolver_incidente_por_encerrado(NEW.id);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'sayerlack__incidente_fecha_na_abertura: incidente % não fechado (%: %)', NEW.id, SQLSTATE, SQLERRM;
    END;
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_fecha_na_abertura() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_fecha_na_abertura() FROM anon;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_fecha_na_abertura() FROM authenticated;
DROP TRIGGER IF EXISTS trg_incidente_fecha_na_abertura ON public.sayerlack_incidente_cancelado_com_po;
CREATE TRIGGER trg_incidente_fecha_na_abertura
  AFTER INSERT ON public.sayerlack_incidente_cancelado_com_po
  FOR EACH ROW EXECUTE FUNCTION public.sayerlack__incidente_fecha_na_abertura();

-- ── D. a ocorrência fechada pelo Omie não reabre (corpo de PROD 2026-12-20 + `encerrado_omie` na régua) ──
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
    -- 20261220161500: a resolvida por `encerrado_omie` não reabre no MESMO episódio (resolvida depois de o 6 ser visto:
    -- 6→6 preserva `portal_situacao_em`, 1→6 renova) — um 2º cancelamento reabre (Codex P2-4, régua do painel).
    -- A MESMA ocorrência (pedido + PO + motivo) que um master já resolveu não reabre (Codex 5.4 rodada 2, P1: senão a
    -- resolução "reaberto/ajustado" seria impossível — qualquer UPDATE do pedido traria o incidente de volta).
    INSERT INTO public.sayerlack_incidente_cancelado_com_po (pedido_id, protocolo, po_omie, motivo)
    SELECT NEW.id, btrim(NEW.portal_protocolo), v_po, m.motivo
      FROM (SELECT CASE WHEN v_po IS NOT NULL THEN 'po_no_app' ELSE 'disparo_pendente' END AS motivo) m
     WHERE NOT EXISTS (SELECT 1 FROM public.sayerlack_incidente_cancelado_com_po r
                        WHERE r.pedido_id = NEW.id AND (r.resolucao = 'humano' OR (r.resolucao = 'encerrado_omie' AND r.resolvido_em >= NEW.portal_situacao_em))
                          AND r.motivo = m.motivo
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
$function$;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_pelo_pedido() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_pelo_pedido() FROM anon;
REVOKE ALL ON FUNCTION public.sayerlack__incidente_pelo_pedido() FROM authenticated;

-- ── E. painel v2.2 (corpo de PROD 2026-12-20 = 20261219211623; só a régua aceita `encerrado_omie`) ──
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
    -- v2.2 (20261220161500): resolução `encerrado_omie` (PO encerrado no Omie, publicação fresca) vale como a humana.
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
                                AND r.resolucao IN ('humano', 'encerrado_omie') AND r.motivo = 'po_no_app'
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

-- ── F. o que já está provado hoje fecha agora (idempotente: só abertos `po_no_app` com PO na publicação fresca) ──
SELECT public.sayerlack__resolver_incidente_por_encerrado(NULL) AS incidentes_fechados_agora;

-- ── PÓS ───────────────────────────────────────────────────────────────────────────────────────────
DO $pos$
DECLARE
  v_fn text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint
                  WHERE conrelid = 'public.sayerlack_incidente_cancelado_com_po'::regclass
                    AND conname = 'sayerlack_incidente_resolucao_check' AND convalidated
                    AND pg_get_constraintdef(oid) LIKE '%encerrado_omie%') THEN
    RAISE EXCEPTION 'P1 FALHOU: CHECK de resolução sem encerrado_omie — o resolvedor quebraria';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.sayerlack_painel_portal()'::regprocedure) <> 'bd88c98ab34921313ab5c2851411bdb0' THEN
    RAISE EXCEPTION 'P2 FALHOU: painel do portal não é o v2.2 desta migration';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.sayerlack__incidente_pelo_pedido()'::regprocedure) <> '8fbde602b4eadb09766b9e00372aa996' THEN
    RAISE EXCEPTION 'P3 FALHOU: trigger do pedido não é o desta migration (a ocorrência fechada pelo Omie reabriria)';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_incidente_fecha_pela_publicacao' AND NOT tgisinternal
                    AND tgenabled = 'O' AND tgrelid = 'public.reposicao_encerrados_omie_publicacao'::regclass) THEN
    RAISE EXCEPTION 'P4 FALHOU: gatilho da publicação ausente/desligado';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_incidente_fecha_na_abertura' AND NOT tgisinternal
                    AND tgenabled = 'O' AND tgrelid = 'public.sayerlack_incidente_cancelado_com_po'::regclass) THEN
    RAISE EXCEPTION 'P5 FALHOU: gatilho da abertura ausente/desligado';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_incidente_so_resolve' AND NOT tgisinternal AND tgenabled = 'O'
                    AND tgrelid = 'public.sayerlack_incidente_cancelado_com_po'::regclass)
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_incidente_cancelado_com_po' AND NOT tgisinternal AND tgenabled = 'O'
                    AND tgrelid = 'public.pedido_compra_sugerido'::regclass) THEN
    RAISE EXCEPTION 'P8 FALHOU: trigger só-resolve ou trigger do pedido ausente/desligado — o incidente não teria as portas';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
              WHERE p.oid = 'public.sayerlack__resolver_incidente_por_encerrado(bigint)'::regprocedure
                AND a.grantee <> p.proowner AND a.privilege_type = 'EXECUTE') THEN
    RAISE EXCEPTION 'P9 FALHOU: resolvedor executável por alguém além do dono';
  END IF;
  FOREACH v_fn IN ARRAY ARRAY['public.sayerlack__resolver_incidente_por_encerrado(bigint)',
                              'public.sayerlack__incidente_fecha_pela_publicacao()',
                              'public.sayerlack__incidente_fecha_na_abertura()',
                              'public.sayerlack__incidente_pelo_pedido()'] LOOP
    IF has_function_privilege('anon', v_fn, 'EXECUTE') OR has_function_privilege('authenticated', v_fn, 'EXECUTE')
       OR EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                   WHERE p.oid = v_fn::regprocedure AND a.grantee = 0 AND a.privilege_type = 'EXECUTE') THEN
      RAISE EXCEPTION 'P6 FALHOU: % executável por PUBLIC/anon/authenticated', v_fn;
    END IF;
  END LOOP;
  IF has_function_privilege('anon', 'public.sayerlack_painel_portal()', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.sayerlack_painel_portal()', 'EXECUTE') THEN
    RAISE EXCEPTION 'P7 FALHOU: ACL do painel mudou (anon não pode, authenticated tem de poder)';
  END IF;
  -- PL/pgSQL é late-bound: o resolvedor EXECUTA (sem publicação válida devolve 0; com, fecha só o que é prova).
  PERFORM public.sayerlack__resolver_incidente_por_encerrado(-1);
END
$pos$;

COMMIT;
