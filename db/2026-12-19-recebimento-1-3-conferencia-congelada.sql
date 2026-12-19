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
--      estado de quem chegou antes. O VÍNCULO item→NF e lote→item é imutável (Codex código P0.1: um
--      item trocado de NF escapava da trava) e o pai tem de existir em INSERT/UPDATE.
--   3. NF (trigger) — por papel:
--      · cliente (authenticated/anon): colunas de efetivação e identidade imutáveis; autoria da
--        conferência imutável depois de congelada; status só pendente/em_conferencia/divergencia →
--        em_conferencia/divergencia, ou → conferido COM o desfecho 'conferido'; nunca com lock vivo;
--        INSERT só nasce 'pendente' e limpo;
--      · edge (service_role): nunca devolve uma NF congelada à conferência e nunca grava 'conferido'
--        (Codex código P0.3); os resultados da efetivação e da reconciliação seguem livres;
--      · cliente e edge: DELETE só de NF editável, sem lock vivo e sem intenção de escrita no ledger
--        (Codex código P0.2: a cascata apagava contagem, lotes e a trilha que impede o 2º Concluir);
--      · dono (migration, RPC SECURITY DEFINER): passa — a RPC aplica as regras ela mesma.
--   4. Ledger: linha de INTENÇÃO de escrita (`fase='intencao'`) é imutável e não some, para todo papel.
--   5. RPC `finalizar_conferencia(nfe, desfecho_esperado)` — staff, FOR UPDATE, grava o desfecho do
--      banco e a trilha. Se a tela mostrou um desfecho e o banco chegou a outro, recusa (Codex código
--      P0.4: "Finalizar com Divergência" virava efetivação). Idempotente com revalidação.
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
-- A trava das tabelas vem ANTES da leitura do catálogo: ninguém recria um objeto no meio.
LOCK TABLE public.nfe_recebimentos, public.nfe_recebimento_itens, public.nfe_lotes_escaneados,
  public.nfe_efetivacao_tentativas IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE
  v_md5 text;
  r record;
BEGIN
  -- Cada função: ausente (1ª aplicação) ou já esta (re-aplicação). Outra versão = alguém a mudou.
  FOR r IN SELECT x.assinatura, x.md5_este FROM (VALUES
      ('public.nfe_conferencia_desfecho(uuid)', 'e8ec0e87377659a56c5f00b75a8aa3cf'),
      ('public.nfe_conferencia_guarda_item()', 'aac9137600a17c5c48f23b233d81bd9d'),
      ('public.nfe_conferencia_guarda_lote()', 'a14c9bb8af2e402ff1f8703c1d19c51e'),
      ('public.nfe_conferencia_guarda_nf()', 'fd723ed90fcb5d7740d5184279b1a99c'),
      ('public.nfe_efetivacao_guarda_intencao()', 'b425c7093995d2695916cd6c2adc61bb'),
      ('public.finalizar_conferencia(uuid,text)', '3382f9a8e273b14e67826fc426f94587')) x(assinatura, md5_este) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS NOT NULL AND v_md5 IS DISTINCT FROM r.md5_este THEN
      RAISE EXCEPTION 'PRE FALHOU: % já existe com outro corpo (md5 %) — investigar antes', r.assinatura, v_md5;
    END IF;
  END LOOP;
  -- Nenhum outro trigger com estes nomes noutra tabela (alguém criou à mão).
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
              WHERE t.tgname IN ('trg_nfe_conferencia_guarda_item', 'trg_nfe_conferencia_guarda_lote',
                                 'trg_nfe_conferencia_guarda_nf', 'trg_nfe_efetivacao_guarda_intencao')
                AND t.tgfoid NOT IN (SELECT p.oid FROM pg_catalog.pg_proc p
                                      WHERE p.pronamespace = 'public'::regnamespace
                                        AND p.proname IN ('nfe_conferencia_guarda_item', 'nfe_conferencia_guarda_lote',
                                                          'nfe_conferencia_guarda_nf', 'nfe_efetivacao_guarda_intencao'))) THEN
    RAISE EXCEPTION 'PRE FALHOU: trigger com nome desta migration aponta para outra função — investigar antes';
  END IF;
  -- O que este arquivo pressupõe da prod (psql-ro 2026-12-19).
  IF to_regprocedure('public.has_role(uuid,public.app_role)') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: has_role(uuid, app_role) ausente';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = 'nfe_recebimentos' AND column_name = 'efetivacao_lock_at') THEN
    RAISE EXCEPTION 'PRE FALHOU: nfe_recebimentos.efetivacao_lock_at ausente';
  END IF;
  -- Prod em 2026-12-19: nenhuma NF conferida com contagem que não feche (o idempotente revalida).
  IF EXISTS (SELECT 1 FROM public.nfe_recebimentos n
              WHERE n.status = 'conferido'
                AND (SELECT count(*) FROM public.nfe_recebimento_itens i
                      WHERE i.nfe_recebimento_id = n.id
                        AND NOT (i.status_item = 'conferido' AND i.quantidade_esperada IS NOT NULL
                                 AND i.quantidade_conferida = i.quantidade_esperada)) > 0) THEN
    RAISE EXCEPTION 'PRE FALHOU: há NF conferida com contagem que não fecha — tratar antes de congelar';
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
-- depende do papel de quem conta. Pai ausente só no DELETE (cascata da NF).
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
  IF TG_OP = 'UPDATE' AND NEW.nfe_recebimento_id IS DISTINCT FROM OLD.nfe_recebimento_id THEN
    RAISE EXCEPTION 'o item % pertence a uma NF e nao muda de NF', OLD.id USING ERRCODE = 'REC26';
  END IF;
  v_nfe := CASE WHEN TG_OP = 'DELETE' THEN OLD.nfe_recebimento_id ELSE NEW.nfe_recebimento_id END;
  SELECT n.status, n.efetivacao_lock_at INTO v_status, v_lock
    FROM public.nfe_recebimentos n WHERE n.id = v_nfe FOR SHARE;
  IF NOT FOUND THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'item sem NF (%): nada a conferir', coalesce(v_nfe::text, '<null>') USING ERRCODE = 'REC26';
  END IF;
  IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN
    RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e a contagem nao muda mais', coalesce(v_status, '<sem status>')
      USING ERRCODE = 'REC20';
  END IF;
  IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: a contagem esta travada ate ela terminar'
      USING ERRCODE = 'REC21';
  END IF;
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
  IF TG_OP = 'UPDATE' AND NEW.nfe_recebimento_item_id IS DISTINCT FROM OLD.nfe_recebimento_item_id THEN
    RAISE EXCEPTION 'o lote % pertence a um item e nao muda de item', OLD.id USING ERRCODE = 'REC26';
  END IF;
  v_item := CASE WHEN TG_OP = 'DELETE' THEN OLD.nfe_recebimento_item_id ELSE NEW.nfe_recebimento_item_id END;
  -- O vínculo item→NF é imutável (trigger do item), então travar a NF pelo item é travar a NF certa.
  SELECT n.status, n.efetivacao_lock_at INTO v_status, v_lock
    FROM public.nfe_recebimento_itens i
    JOIN public.nfe_recebimentos n ON n.id = i.nfe_recebimento_id
   WHERE i.id = v_item
     FOR SHARE OF n;
  IF NOT FOUND THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RAISE EXCEPTION 'lote sem item/NF (%): nada a conferir', coalesce(v_item::text, '<null>') USING ERRCODE = 'REC26';
  END IF;
  IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN
    RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e o lote nao muda mais', coalesce(v_status, '<sem status>')
      USING ERRCODE = 'REC20';
  END IF;
  IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: o lote esta travado ate ela terminar'
      USING ERRCODE = 'REC21';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_lote() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_lote() FROM anon;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_lote() FROM authenticated;

-- ── 3. NF por papel ──────────────────────────────────────────────────
-- SECURITY INVOKER de propósito: `current_user` é quem escreve. O dono (migration, RPC SECURITY
-- DEFINER) passa direto — a RPC aplica as mesmas regras ela mesma.
CREATE OR REPLACE FUNCTION public.nfe_conferencia_guarda_nf()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_cliente boolean := current_user IN ('authenticated', 'anon');
  v_desfecho text;
  v_editaveis constant text[] := ARRAY['pendente', 'em_conferencia', 'divergencia'];
BEGIN
  IF NOT v_cliente AND current_user <> 'service_role' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP = 'DELETE' THEN
    IF OLD.status IS NULL OR NOT (OLD.status = ANY (v_editaveis))
       OR (OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes')
       OR EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                   WHERE t.nfe_recebimento_id = OLD.id AND t.fase = 'intencao') THEN
      RAISE EXCEPTION 'NF em "%" com conferencia congelada, efetivacao em andamento ou intencao de escrita: nao e apagada', coalesce(OLD.status, '<sem status>')
        USING ERRCODE = 'REC26';
    END IF;
    RETURN OLD;
  END IF;

  IF NOT v_cliente THEN
    -- service_role: a efetivação e a reconciliação gravam os seus resultados; voltar à conferência
    -- ou se declarar conferida, nunca.
    IF TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status THEN
      IF NEW.status = 'conferido' THEN
        RAISE EXCEPTION 'conferido so pela finalizacao da conferencia' USING ERRCODE = 'REC22';
      END IF;
      IF NEW.status = ANY (v_editaveis) AND NOT (coalesce(OLD.status, '') = ANY (v_editaveis)) THEN
        RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e nao volta a conferencia', coalesce(OLD.status, '<sem status>')
          USING ERRCODE = 'REC20';
      END IF;
    END IF;
    -- Autoria congelada também para a edge (Codex re-verificação P2): nenhum escritor service grava
    -- conferente/data (o importador só os LÊ como sinal de uso).
    IF TG_OP = 'UPDATE'
       AND (NEW.conferente_id IS DISTINCT FROM OLD.conferente_id OR NEW.conferido_at IS DISTINCT FROM OLD.conferido_at)
       AND (NOT (coalesce(OLD.status, '') = ANY (v_editaveis))
            OR (OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes')) THEN
      RAISE EXCEPTION 'conferencia congelada: a autoria da conferencia nao muda pela edge'
        USING ERRCODE = 'REC20';
    END IF;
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
  -- Autoria da conferência congelada junto com ela (Codex código P1: o front antigo, repetindo a
  -- finalização direta, sobrescrevia conferente e data, inclusive com lock vivo).
  IF (NEW.conferente_id IS DISTINCT FROM OLD.conferente_id OR NEW.conferido_at IS DISTINCT FROM OLD.conferido_at)
     AND (NOT (coalesce(OLD.status, '') = ANY (v_editaveis))
          OR (OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes')) THEN
    RAISE EXCEPTION 'conferencia congelada: a autoria da conferencia nao muda mais'
      USING ERRCODE = 'REC20';
  END IF;
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  IF OLD.efetivacao_lock_at IS NOT NULL AND OLD.efetivacao_lock_at > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: o status nao muda ate ela terminar'
      USING ERRCODE = 'REC21';
  END IF;
  IF OLD.status IS NULL OR NOT (OLD.status = ANY (v_editaveis)) THEN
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

-- ── 4. Ledger: intenção não muda nem some ────────────────────────────
-- A intenção de escrita é a prova do que foi pedido ao Omie e o que impede o 2º Concluir
-- (`uq_nfe_concluir_intencao`). Apagá-la, direto ou pela cascata da NF, reabriria a porta.
CREATE OR REPLACE FUNCTION public.nfe_efetivacao_guarda_intencao()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF OLD.fase = 'intencao' THEN
    RAISE EXCEPTION 'intencao de escrita % no ledger e imutavel', OLD.id USING ERRCODE = 'REC27';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  IF NEW.fase = 'intencao' THEN
    RAISE EXCEPTION 'resultado % nao vira intencao', OLD.id USING ERRCODE = 'REC27';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_efetivacao_guarda_intencao() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.nfe_efetivacao_guarda_intencao() FROM anon;
REVOKE ALL ON FUNCTION public.nfe_efetivacao_guarda_intencao() FROM authenticated;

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
  BEFORE INSERT OR UPDATE OR DELETE ON public.nfe_recebimentos
  FOR EACH ROW EXECUTE FUNCTION public.nfe_conferencia_guarda_nf();
DROP TRIGGER IF EXISTS trg_nfe_efetivacao_guarda_intencao ON public.nfe_efetivacao_tentativas;
CREATE TRIGGER trg_nfe_efetivacao_guarda_intencao
  BEFORE UPDATE OR DELETE ON public.nfe_efetivacao_tentativas
  FOR EACH ROW EXECUTE FUNCTION public.nfe_efetivacao_guarda_intencao();

-- ── 5. A finalização ─────────────────────────────────────────────────
-- `p_desfecho_esperado`: o que a TELA mostrou ao conferente ('conferido' ou 'divergencia'). Se o banco
-- chegou a outro desfecho (outro conferente mexeu no meio), recusa: a ação apresentada como
-- "Finalizar com Divergência" nunca vira efetivação, nem o contrário.
CREATE OR REPLACE FUNCTION public.finalizar_conferencia(p_nfe_id uuid, p_desfecho_esperado text DEFAULT NULL)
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
  IF p_desfecho_esperado IS NOT NULL AND p_desfecho_esperado NOT IN ('conferido', 'divergencia') THEN
    RAISE EXCEPTION 'desfecho esperado invalido: %', p_desfecho_esperado USING ERRCODE = '22023';
  END IF;
  SELECT n.status, n.efetivacao_lock_at, n.efetivacao_tentativas INTO v_status, v_lock, v_tent
    FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'NF % nao encontrada', p_nfe_id USING ERRCODE = 'P0002';
  END IF;
  IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: aguarde ela terminar' USING ERRCODE = 'REC21';
  END IF;
  IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia', 'conferido') THEN
    RAISE EXCEPTION 'conferencia congelada: a NF esta em "%"', coalesce(v_status, '<sem status>') USING ERRCODE = 'REC20';
  END IF;
  v_desfecho := public.nfe_conferencia_desfecho(p_nfe_id);
  IF v_status = 'conferido' AND v_desfecho IS DISTINCT FROM 'conferido' THEN
    RAISE EXCEPTION 'NF ja conferida, mas a contagem nao fecha: %', coalesce(v_desfecho, '<sem desfecho>') USING ERRCODE = 'REC23';
  END IF;
  IF v_desfecho IS NULL OR v_desfecho NOT IN ('conferido', 'divergencia') THEN
    RAISE EXCEPTION 'conferencia nao finalizada: %', coalesce(v_desfecho, '<sem desfecho>') USING ERRCODE = 'REC23';
  END IF;
  IF p_desfecho_esperado IS NOT NULL AND p_desfecho_esperado <> v_desfecho THEN
    RAISE EXCEPTION 'a conferencia mudou: a tela mostrava "%", o banco tem "%" — revise antes de finalizar', p_desfecho_esperado, v_desfecho
      USING ERRCODE = 'REC24';
  END IF;
  IF v_status = 'conferido' THEN
    RETURN 'conferido';  -- idempotente (revalidado acima): o 2º clique não é erro, e nada muda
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
REVOKE ALL ON FUNCTION public.finalizar_conferencia(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.finalizar_conferencia(uuid, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.finalizar_conferencia(uuid, text) TO authenticated, service_role;

-- ── 6. PÓS ───────────────────────────────────────────────────────────
DO $pos$
DECLARE
  r record;
  v_md5 text;
  v_dono oid := (SELECT c.relowner FROM pg_catalog.pg_class c WHERE c.oid = 'public.nfe_recebimentos'::regclass);
BEGIN
  FOR r IN SELECT x.assinatura, x.md5_este, x.definer FROM (VALUES
      ('public.nfe_conferencia_desfecho(uuid)', 'e8ec0e87377659a56c5f00b75a8aa3cf', false),
      ('public.nfe_conferencia_guarda_item()', 'aac9137600a17c5c48f23b233d81bd9d', true),
      ('public.nfe_conferencia_guarda_lote()', 'a14c9bb8af2e402ff1f8703c1d19c51e', true),
      ('public.nfe_conferencia_guarda_nf()', 'fd723ed90fcb5d7740d5184279b1a99c', false),
      ('public.nfe_efetivacao_guarda_intencao()', 'b425c7093995d2695916cd6c2adc61bb', false),
      ('public.finalizar_conferencia(uuid,text)', '3382f9a8e273b14e67826fc426f94587', true)) x(assinatura, md5_este, definer) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS DISTINCT FROM r.md5_este THEN
      RAISE EXCEPTION 'POS FALHOU: % com corpo inesperado (md5 %)', r.assinatura, coalesce(v_md5, '<ausente>');
    END IF;
    -- SECURITY DEFINER do DONO das tabelas (senão a trava e a RLS mudam de dono).
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                    WHERE p.oid = to_regprocedure(r.assinatura)
                      AND p.prosecdef = r.definer AND p.provolatile = 'v'
                      AND p.proconfig @> ARRAY['search_path=public']
                      AND (NOT r.definer OR p.proowner = v_dono)) THEN
      RAISE EXCEPTION 'POS FALHOU: % com SECURITY DEFINER/dono/volatilidade/search_path fora do esperado', r.assinatura;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.finalizar_conferencia(uuid,text)')
                    AND p.proconfig @> ARRAY['lock_timeout=5s']) THEN
    RAISE EXCEPTION 'POS FALHOU: finalizar_conferencia sem lock_timeout';
  END IF;
  -- Os 4 triggers, ATIVOS, sem WHEN, nas tabelas e eventos certos.
  FOR r IN SELECT x.tabela, x.gatilho, x.funcao, x.eventos FROM (VALUES
      ('public.nfe_recebimento_itens', 'trg_nfe_conferencia_guarda_item', 'nfe_conferencia_guarda_item', 'INSERT OR DELETE OR UPDATE'),
      ('public.nfe_lotes_escaneados', 'trg_nfe_conferencia_guarda_lote', 'nfe_conferencia_guarda_lote', 'INSERT OR DELETE OR UPDATE'),
      ('public.nfe_recebimentos', 'trg_nfe_conferencia_guarda_nf', 'nfe_conferencia_guarda_nf', 'INSERT OR DELETE OR UPDATE'),
      ('public.nfe_efetivacao_tentativas', 'trg_nfe_efetivacao_guarda_intencao', 'nfe_efetivacao_guarda_intencao', 'DELETE OR UPDATE')) x(tabela, gatilho, funcao, eventos) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = r.tabela::regclass AND t.tgname = r.gatilho AND t.tgenabled = 'O'
                      AND t.tgqual IS NULL
                      AND t.tgfoid = to_regprocedure('public.' || r.funcao || '()')
                      AND pg_get_triggerdef(t.oid) LIKE '%BEFORE ' || r.eventos || ' ON %FOR EACH ROW%') THEN
      RAISE EXCEPTION 'POS FALHOU: trigger % ausente, desligado, com WHEN ou com eventos errados', r.gatilho;
    END IF;
  END LOOP;
  -- EXECUTE: a RPC é de staff logado (authenticated), nunca de anon; o desfecho idem.
  FOR r IN SELECT x.papel, x.esperado FROM (VALUES ('anon', false), ('authenticated', true), ('service_role', true)) x(papel, esperado) LOOP
    IF has_function_privilege(r.papel, 'public.finalizar_conferencia(uuid,text)', 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de finalizar_conferencia para % (esperado %)', r.papel, r.esperado;
    END IF;
    IF has_function_privilege(r.papel, 'public.nfe_conferencia_desfecho(uuid)', 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de nfe_conferencia_desfecho para % (esperado %)', r.papel, r.esperado;
    END IF;
  END LOOP;
  RAISE NOTICE 'recebimento 1.3: conferencia congelada (4 triggers) + finalizar_conferencia ok';
END
$pos$;
