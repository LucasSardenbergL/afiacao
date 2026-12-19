-- ============================================================
-- Recebimento Fase 1 · PR 1.3 + P0.1 — finalização transacional e CONFERÊNCIA CONGELADA
-- Plano: docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md (Fase 1, PR 1.3)
-- Pré-requisito P0.1 de docs/historico/recebimento-1-5-lote-nao-bloqueante.md ("Pré-requisitos
-- para LIGAR a escrita"): a conferência não pode mudar durante a efetivação no Omie.
-- Histórico: docs/historico/recebimento-1-3-conferencia-congelada.md
-- Money-path (estoque/fiscal).
--
-- Hoje a conferência grava DIRETO nas tabelas (front, front antigo em cache do SW e fila offline).
-- Uma unidade contada ou uma divergência gravada no meio da efetivação mudaria o que o app manda ao
-- Omie depois de o app ter decidido. Este arquivo põe a regra no BANCO, para qualquer escritor:
--
--   1. `nfe_conferencia_desfecho(nfe)` — a completude, num lugar só: 'conferido' (todo item conferido
--      com contada = esperada), 'divergencia' (algum item em divergência) ou 'incompleta: …'.
--   2. Itens e lotes CONGELADOS (trigger, todo papel): só mudam com a NF em pendente/em_conferencia/
--      divergencia E sem lock de efetivação vivo (10 min, o TTL do claim). O trigger trava a NF com
--      FOR SHARE: a finalização (UPDATE da NF) e a contagem se serializam — quem chega depois vê o
--      estado de quem chegou antes.
--   3. NF pelo CLIENTE (authenticated/anon; edges e RPCs SECURITY DEFINER não passam aqui):
--      colunas de efetivação imutáveis; status só pendente/em_conferencia/divergencia →
--      em_conferencia/divergencia, ou → conferido COM o desfecho 'conferido'; nunca com lock vivo;
--      nunca saindo de um status congelado. INSERT só nasce 'pendente' e limpo.
--   4. RPC `finalizar_conferencia(nfe)` — staff, FOR UPDATE, grava o desfecho e a trilha no ledger
--      (`operacao='finalizar_conferencia'`, fora da lista de escrita que a edge lê). Idempotente:
--      NF já conferida devolve 'conferido' sem mudar nada.
--
-- Status fora da lista editável (conferido, falha_efetivacao, efetivacao_parcial, efetivado,
-- descartado e qualquer status novo) é CONGELADO por omissão: fail-closed.
-- Reabrir conferência não entra aqui: nenhuma tela reabre hoje, e a resolução de intenção (P1-C)
-- decide quando uma NF pode voltar.
-- Aplicação: `bun run db:aplicar db/2026-12-19-recebimento-1-3-conferencia-congelada.sql`
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── 0. TRAVA → PRE ───────────────────────────────────────────────────
-- A trava das 3 tabelas vem ANTES da leitura do catálogo: ninguém recria um objeto no meio.
LOCK TABLE public.nfe_recebimentos, public.nfe_recebimento_itens, public.nfe_lotes_escaneados IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE
  v_md5 text;
  r record;
BEGIN
  -- Cada função: ausente (1ª aplicação) ou já esta (re-aplicação). Outra versão = alguém a mudou.
  FOR r IN SELECT x.assinatura, x.md5_este FROM (VALUES
      ('public.nfe_conferencia_desfecho(uuid)', 'e8ec0e87377659a56c5f00b75a8aa3cf'),
      ('public.nfe_conferencia_guarda_item()', '5a19ccd8dbac6cdf27ca04e8e4f2fb7e'),
      ('public.nfe_conferencia_guarda_lote()', 'a429cb50f001f7829add806ca94bbcdf'),
      ('public.nfe_conferencia_guarda_nf()', 'de43fc0c919dbd662ae220414b93c078'),
      ('public.finalizar_conferencia(uuid)', '4055c95d52537ca98a291a6661d49a82')) x(assinatura, md5_este) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS NOT NULL AND v_md5 IS DISTINCT FROM r.md5_este THEN
      RAISE EXCEPTION 'PRE FALHOU: % já existe com outro corpo (md5 %) — investigar antes', r.assinatura, v_md5;
    END IF;
  END LOOP;
  -- O que este arquivo pressupõe da prod (psql-ro 2026-12-19).
  IF to_regprocedure('public.has_role(uuid,public.app_role)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: has_role(uuid, app_role) ausente';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'nfe_recebimentos' AND column_name = 'efetivacao_lock_at') THEN
    RAISE EXCEPTION 'PRE FALHOU: nfe_recebimentos.efetivacao_lock_at ausente';
  END IF;
END
$pre$;

-- ── 1. Completude ────────────────────────────────────────────────────
-- SECURITY INVOKER de propósito: chamada pelo trigger da NF como o próprio staff (RLS de staff lê
-- todos os itens) e pela RPC como dono. VOLATILE: snapshot novo a cada chamada — depois de esperar a
-- trava da NF, ela enxerga a contagem que acabou de ser gravada.
CREATE OR REPLACE FUNCTION public.nfe_conferencia_desfecho(p_nfe_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 VOLATILE
 SET search_path TO 'public'
AS $function$
DECLARE
  v_total integer;
  v_div integer;
  v_ok integer;
BEGIN
  SELECT count(*),
         count(*) FILTER (WHERE i.status_item = 'divergencia'),
         count(*) FILTER (WHERE i.status_item = 'conferido'
                            AND i.quantidade_esperada IS NOT NULL
                            AND i.quantidade_conferida = i.quantidade_esperada)
    INTO v_total, v_div, v_ok
    FROM public.nfe_recebimento_itens i
   WHERE i.nfe_recebimento_id = p_nfe_id;
  IF v_total = 0 THEN
    RETURN 'incompleta: NF sem itens';
  END IF;
  IF v_div > 0 THEN
    RETURN 'divergencia';
  END IF;
  IF v_ok = v_total THEN
    RETURN 'conferido';
  END IF;
  RETURN format('incompleta: %s de %s itens conferidos com a quantidade esperada', v_ok, v_total);
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_conferencia_desfecho(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nfe_conferencia_desfecho(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.nfe_conferencia_desfecho(uuid) TO authenticated, service_role;

-- ── 2. Itens e lotes congelados (todo papel) ─────────────────────────
-- SECURITY DEFINER: o FOR SHARE exige privilégio de UPDATE e passa pela RLS; como dono, a trava não
-- depende do papel de quem conta. NF ausente (delete em cascata) não tem o que congelar.
CREATE OR REPLACE FUNCTION public.nfe_conferencia_guarda_item()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_nfe uuid;
  v_status text;
  v_lock timestamptz;
BEGIN
  FOR v_nfe IN SELECT DISTINCT x FROM unnest(ARRAY[
      CASE WHEN TG_OP <> 'INSERT' THEN OLD.nfe_recebimento_id END,
      CASE WHEN TG_OP <> 'DELETE' THEN NEW.nfe_recebimento_id END]) AS x WHERE x IS NOT NULL LOOP
    SELECT n.status, n.efetivacao_lock_at INTO v_status, v_lock
      FROM public.nfe_recebimentos n WHERE n.id = v_nfe FOR SHARE;
    CONTINUE WHEN NOT FOUND;
    IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN
      RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e a contagem nao muda mais', coalesce(v_status, '<sem status>')
        USING ERRCODE = 'REC20';
    END IF;
    IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
      RAISE EXCEPTION 'efetivacao em andamento nesta NF: a contagem esta travada ate ela terminar'
        USING ERRCODE = 'REC21';
    END IF;
  END LOOP;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_item() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_item() FROM anon;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_item() FROM authenticated;

CREATE OR REPLACE FUNCTION public.nfe_conferencia_guarda_lote()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_item uuid;
  v_status text;
  v_lock timestamptz;
BEGIN
  FOR v_item IN SELECT DISTINCT x FROM unnest(ARRAY[
      CASE WHEN TG_OP <> 'INSERT' THEN OLD.nfe_recebimento_item_id END,
      CASE WHEN TG_OP <> 'DELETE' THEN NEW.nfe_recebimento_item_id END]) AS x WHERE x IS NOT NULL LOOP
    SELECT n.status, n.efetivacao_lock_at INTO v_status, v_lock
      FROM public.nfe_recebimento_itens i
      JOIN public.nfe_recebimentos n ON n.id = i.nfe_recebimento_id
     WHERE i.id = v_item
       FOR SHARE OF n;
    CONTINUE WHEN NOT FOUND;
    IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN
      RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e o lote nao muda mais', coalesce(v_status, '<sem status>')
        USING ERRCODE = 'REC20';
    END IF;
    IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
      RAISE EXCEPTION 'efetivacao em andamento nesta NF: o lote esta travado ate ela terminar'
        USING ERRCODE = 'REC21';
    END IF;
  END LOOP;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_lote() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_lote() FROM anon;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_lote() FROM authenticated;

-- ── 3. NF pelo cliente ───────────────────────────────────────────────
-- SECURITY INVOKER de propósito: `current_user` é quem escreve. Edge (service_role) e RPC SECURITY
-- DEFINER (dono) passam direto — a RPC aplica as mesmas regras ela mesma.
CREATE OR REPLACE FUNCTION public.nfe_conferencia_guarda_nf()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_desfecho text;
BEGIN
  IF current_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF coalesce(NEW.status, 'pendente') <> 'pendente'
       OR NEW.efetivacao_lock_at IS NOT NULL OR NEW.efetivado_at IS NOT NULL
       OR coalesce(NEW.alterar_recebimento_ok, false) OR coalesce(NEW.alterar_etapa_ok, false)
       OR coalesce(NEW.concluir_recebimento_ok, false) OR coalesce(NEW.efetivacao_tentativas, 0) <> 0 THEN
      RAISE EXCEPTION 'NF nova pelo app nasce pendente e sem estado de efetivacao'
        USING ERRCODE = 'REC25';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.efetivacao_lock_at IS DISTINCT FROM OLD.efetivacao_lock_at
     OR NEW.alterar_recebimento_ok IS DISTINCT FROM OLD.alterar_recebimento_ok
     OR NEW.alterar_etapa_ok IS DISTINCT FROM OLD.alterar_etapa_ok
     OR NEW.concluir_recebimento_ok IS DISTINCT FROM OLD.concluir_recebimento_ok
     OR NEW.efetivacao_tentativas IS DISTINCT FROM OLD.efetivacao_tentativas
     OR NEW.efetivado_at IS DISTINCT FROM OLD.efetivado_at
     OR NEW.efetivacao_erro IS DISTINCT FROM OLD.efetivacao_erro
     OR NEW.omie_id_receb IS DISTINCT FROM OLD.omie_id_receb
     OR NEW.omie_nfe_id IS DISTINCT FROM OLD.omie_nfe_id
     OR NEW.chave_acesso IS DISTINCT FROM OLD.chave_acesso
     OR NEW.warehouse_id IS DISTINCT FROM OLD.warehouse_id THEN
    RAISE EXCEPTION 'estado de efetivacao e identidade da NF so mudam pela efetivacao, nunca pelo app'
      USING ERRCODE = 'REC25';
  END IF;
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  IF OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: o status nao muda ate ela terminar'
      USING ERRCODE = 'REC21';
  END IF;
  IF OLD.status IS NULL OR OLD.status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN
    RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e nao volta pela tela', coalesce(OLD.status, '<sem status>')
      USING ERRCODE = 'REC20';
  END IF;
  IF NEW.status IN ('em_conferencia', 'divergencia') THEN
    RETURN NEW;
  END IF;
  IF NEW.status = 'conferido' THEN
    v_desfecho := public.nfe_conferencia_desfecho(NEW.id);
    IF v_desfecho IS DISTINCT FROM 'conferido' THEN
      RAISE EXCEPTION 'conferencia nao finalizada: %', coalesce(v_desfecho, '<sem desfecho>')
        USING ERRCODE = 'REC23';
    END IF;
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'status "%" nao e gravado pela tela', coalesce(NEW.status, '<null>')
    USING ERRCODE = 'REC22';
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_nf() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_nf() FROM anon;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_nf() FROM authenticated;

DROP TRIGGER IF EXISTS trg_nfe_conferencia_guarda_item ON public.nfe_recebimento_itens;
CREATE TRIGGER trg_nfe_conferencia_guarda_item
  BEFORE INSERT OR UPDATE OR DELETE ON public.nfe_recebimento_itens
  FOR EACH ROW EXECUTE FUNCTION public.nfe_conferencia_guarda_item();
DROP TRIGGER IF EXISTS trg_nfe_conferencia_guarda_lote ON public.nfe_lotes_escaneados;
CREATE TRIGGER trg_nfe_conferencia_guarda_lote
  BEFORE INSERT OR UPDATE OR DELETE ON public.nfe_lotes_escaneados
  FOR EACH ROW EXECUTE FUNCTION public.nfe_conferencia_guarda_lote();
DROP TRIGGER IF EXISTS trg_nfe_conferencia_guarda_nf ON public.nfe_recebimentos;
CREATE TRIGGER trg_nfe_conferencia_guarda_nf
  BEFORE INSERT OR UPDATE ON public.nfe_recebimentos
  FOR EACH ROW EXECUTE FUNCTION public.nfe_conferencia_guarda_nf();

-- ── 4. A finalização ─────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.finalizar_conferencia(p_nfe_id uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_status text;
  v_lock timestamptz;
  v_tent integer;
  v_desfecho text;
  v_itens integer;
  v_unid bigint;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'employee'::public.app_role) OR public.has_role(v_uid, 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'finalizar conferencia exige staff' USING ERRCODE = '42501';
  END IF;
  SELECT n.status, n.efetivacao_lock_at, n.efetivacao_tentativas INTO v_status, v_lock, v_tent
    FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'NF % nao encontrada', p_nfe_id USING ERRCODE = 'P0002';
  END IF;
  IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: aguarde ela terminar' USING ERRCODE = 'REC21';
  END IF;
  IF v_status = 'conferido' THEN
    RETURN 'conferido';  -- idempotente: o 2º clique não é erro, e nada muda
  END IF;
  IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN
    RAISE EXCEPTION 'conferencia congelada: a NF esta em "%"', coalesce(v_status, '<sem status>') USING ERRCODE = 'REC20';
  END IF;
  v_desfecho := public.nfe_conferencia_desfecho(p_nfe_id);
  IF v_desfecho IS NULL OR v_desfecho NOT IN ('conferido', 'divergencia') THEN
    RAISE EXCEPTION 'conferencia nao finalizada: %', coalesce(v_desfecho, '<sem desfecho>') USING ERRCODE = 'REC23';
  END IF;
  SELECT count(*), coalesce(sum(i.quantidade_conferida), 0) INTO v_itens, v_unid
    FROM public.nfe_recebimento_itens i WHERE i.nfe_recebimento_id = p_nfe_id;
  UPDATE public.nfe_recebimentos
     SET status = v_desfecho, conferente_id = v_uid, conferido_at = clock_timestamp()
   WHERE id = p_nfe_id;
  INSERT INTO public.nfe_efetivacao_tentativas (nfe_recebimento_id, tentativa, operacao, sucesso, fase, executado_por, versao, detalhe)
  VALUES (p_nfe_id, coalesce(v_tent, 0), 'finalizar_conferencia', true, 'resultado', v_uid, 'db-1.3',
          jsonb_build_object('status_anterior', v_status, 'desfecho', v_desfecho, 'itens', v_itens, 'unidades', v_unid));
  RETURN v_desfecho;
END
$function$;
REVOKE ALL ON FUNCTION public.finalizar_conferencia(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.finalizar_conferencia(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.finalizar_conferencia(uuid) TO authenticated, service_role;

-- ── 5. PÓS ───────────────────────────────────────────────────────────
DO $pos$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT x.assinatura, x.md5_este, x.definer FROM (VALUES
      ('public.nfe_conferencia_desfecho(uuid)', 'e8ec0e87377659a56c5f00b75a8aa3cf', false),
      ('public.nfe_conferencia_guarda_item()', '5a19ccd8dbac6cdf27ca04e8e4f2fb7e', true),
      ('public.nfe_conferencia_guarda_lote()', 'a429cb50f001f7829add806ca94bbcdf', true),
      ('public.nfe_conferencia_guarda_nf()', 'de43fc0c919dbd662ae220414b93c078', false),
      ('public.finalizar_conferencia(uuid)', '4055c95d52537ca98a291a6661d49a82', true)) x(assinatura, md5_este, definer) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS DISTINCT FROM r.md5_este THEN
      RAISE EXCEPTION 'POS FALHOU: % com corpo inesperado (md5 %)', r.assinatura, coalesce(v_md5, '<ausente>');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                    WHERE p.oid = to_regprocedure(r.assinatura)
                      AND p.prosecdef = r.definer AND p.provolatile = 'v'
                      AND p.proconfig @> ARRAY['search_path=public']) THEN
      RAISE EXCEPTION 'POS FALHOU: % com SECURITY DEFINER/volatilidade/search_path fora do esperado', r.assinatura;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.finalizar_conferencia(uuid)')
                    AND p.proconfig @> ARRAY['lock_timeout=5s']) THEN
    RAISE EXCEPTION 'POS FALHOU: finalizar_conferencia sem lock_timeout';
  END IF;
  -- Os 3 triggers, ATIVOS, nas tabelas e eventos certos.
  FOR r IN SELECT x.tabela, x.gatilho, x.funcao, x.eventos FROM (VALUES
      ('public.nfe_recebimento_itens', 'trg_nfe_conferencia_guarda_item', 'nfe_conferencia_guarda_item', 'INSERT OR DELETE OR UPDATE'),
      ('public.nfe_lotes_escaneados', 'trg_nfe_conferencia_guarda_lote', 'nfe_conferencia_guarda_lote', 'INSERT OR DELETE OR UPDATE'),
      ('public.nfe_recebimentos', 'trg_nfe_conferencia_guarda_nf', 'nfe_conferencia_guarda_nf', 'INSERT OR UPDATE')) x(tabela, gatilho, funcao, eventos) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = r.tabela::regclass AND t.tgname = r.gatilho AND t.tgenabled = 'O'
                      AND t.tgfoid = to_regprocedure('public.' || r.funcao || '()')
                      AND pg_get_triggerdef(t.oid) LIKE '%BEFORE ' || r.eventos || ' ON %FOR EACH ROW%') THEN
      RAISE EXCEPTION 'POS FALHOU: trigger % ausente, desligado ou com eventos errados', r.gatilho;
    END IF;
  END LOOP;
  -- EXECUTE: a RPC é de staff logado (authenticated), nunca de anon; o desfecho idem.
  FOR r IN SELECT x.papel, x.esperado FROM (VALUES ('anon', false), ('authenticated', true), ('service_role', true)) x(papel, esperado) LOOP
    IF has_function_privilege(r.papel, 'public.finalizar_conferencia(uuid)', 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de finalizar_conferencia para % (esperado %)', r.papel, r.esperado;
    END IF;
    IF has_function_privilege(r.papel, 'public.nfe_conferencia_desfecho(uuid)', 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de nfe_conferencia_desfecho para % (esperado %)', r.papel, r.esperado;
    END IF;
  END LOOP;
  RAISE NOTICE 'recebimento 1.3: conferencia congelada (3 triggers) + finalizar_conferencia ok';
END
$pos$;
