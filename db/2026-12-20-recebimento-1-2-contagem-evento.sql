-- ============================================================
-- Recebimento Fase 1 · PR 1.2 — CONTAGEM COMO EVENTO (R0.6, R0.7, D3)
-- Plano: docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md (Fase 1, PR 1.2)
-- Histórico: docs/historico/recebimento-1-2-contagem-evento.md
-- Money-path (estoque/fiscal).
--
-- Antes: a tela gravava a contagem com UPDATE ABSOLUTO (`quantidade_conferida = n`), calculado sobre o
-- cache do aparelho. Dois coletores no mesmo item se sobrescreviam (o último vence), e o lote ia numa
-- escrita separada da unidade. Este arquivo faz da contagem um EVENTO:
--
--   1. `nfe_conferencia_eventos` — append-only, imutável, não some (FK RESTRICT: item ou NF contados não
--      são apagados). `event_id` (uuid) nasce no CLIENTE no toque e é a PK: reenviar o mesmo evento
--      (fila offline, retry, 2 abas) conta UMA vez. Quantidade em unidade de estoque (negativa =
--      estorno), embalagem declarada (N × M un.), lote/validade opcionais, conferente (auth.uid(), nunca
--      do payload) e horário.
--   2. `quantidade_conferida` do item continua sendo O número que finalização, desfecho e edge leem —
--      nenhum leitor muda, a edge não muda. Ela vira a SOMA MATERIALIZADA dos eventos, nos dois sentidos
--      (Codex desenho P0.1):
--      · todo evento inserido, por qualquer papel, materializa a soma no item (trigger AFTER INSERT);
--      · a coluna só muda para SUM(eventos), para todo papel; o cliente (authenticated/anon) não a
--        escreve NUNCA, nem com o mesmo valor, e só move o status do item para 'divergencia' (Codex P0.2:
--        o front antigo regravava o mesmo número com 'conferido' e apagava a divergência).
--      Invariante: coluna ≡ SUM(eventos), em todo commit (REC28).
--   3. RPC `registrar_contagem` — staff com vínculo ao armazém, idempotente por event_id: replay de um
--      evento já gravado devolve 'repetido' sem checar congelamento (a fila drena mesmo com a NF
--      congelada); mesmo id com outro conteúdo ou outro conferente = REC29, nunca sobrescreve. Evento NOVO
--      só com a NF editável e sem lock de efetivação (REC20/REC21, as regras do 1.3). Trava na ordem
--      ITEM → NF, a mesma do reporte de divergência e dos triggers do 1.3 (Codex P1.5: NF → item fechava
--      um ciclo com o UPDATE direto do item), e relê o evento DEPOIS das travas (Codex P1.6).
--   4. O lote viaja no EVENTO, na mesma transação da unidade (view `nfe_conferencia_lotes` agrega por
--      lote). `nfe_lotes_escaneados` deixa de ser escrita pelo app (REC28 para authenticated/anon).
--
-- Fora daqui: nenhuma função existente é substituída (finalizar_conferencia, desfecho, triggers do 1.3 e
-- do 1.1 e a edge seguem como estão e são pinados no PRE). A prod em 2026-12-20 não tem NENHUM item com
-- contagem ≠ 0 nem lote escaneado (o app nunca contou em prod): o PRE exige isso sob a trava, e não há
-- backfill. Reporte de divergência transacional (RPC) segue como follow-up do 1.7.
-- Aplicação: `bun run db:aplicar db/2026-12-20-recebimento-1-2-contagem-evento.sql`
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── 0. TRAVA → PRE ───────────────────────────────────────────────────
LOCK TABLE public.nfe_recebimentos, public.nfe_recebimento_itens, public.nfe_lotes_escaneados
  IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE
  v_md5 text;
  r record;
BEGIN
  -- As funções DESTE arquivo: ausentes (1ª aplicação) ou já estas (re-aplicação).
  FOR r IN SELECT x.assinatura, x.md5_este FROM (VALUES
      ('public.nfe_conferencia_guarda_evento()', '07bdf736e09b51d5dacc4909952e651d'),
      ('public.nfe_conferencia_materializa_evento()', '81cdce570f7ae4c93365d344149ae11b'),
      ('public.nfe_conferencia_item_por_evento()', 'a6237cb526a7170a8d7ceb10242cbef0'),
      ('public.nfe_lotes_so_por_evento()', '572a027d963d928633f6b5eb66d70f46'),
      ('public.registrar_contagem(uuid,uuid,uuid,integer,integer,integer,text,date,date,text,timestamp with time zone,integer,integer,integer)', '6dd145900fb7edf080a7302e2187f0bb'),
      ('public.anular_evento_pendente(uuid,uuid,uuid)', '8bc6e1b7edb72275c00991c2a73b2253')) x(assinatura, md5_este) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS NOT NULL AND v_md5 IS DISTINCT FROM r.md5_este THEN
      RAISE EXCEPTION 'PRE FALHOU: % já existe com outro corpo (md5 %) — investigar antes', r.assinatura, v_md5;
    END IF;
  END LOOP;
  -- O que este arquivo pressupõe, com o corpo da prod (psql-ro 2026-12-20): quem LÊ a coluna
  -- (finalização e desfecho) e as travas e helpers que o evento reusa.
  FOR r IN SELECT x.assinatura, x.md5_prod FROM (VALUES
      ('public.finalizar_conferencia(uuid,text)', 'e5a9c0fa9041cdcb1e530777c4d59188'),
      ('public.nfe_conferencia_desfecho(uuid)', 'e8ec0e87377659a56c5f00b75a8aa3cf'),
      ('public.nfe_conferencia_guarda_item()', 'aac9137600a17c5c48f23b233d81bd9d'),
      ('public.nfe_conferencia_guarda_nf()', 'fd723ed90fcb5d7740d5184279b1a99c'),
      ('public.nfe_recebimento_itens_guarda_conversao()', 'a56446aaed784f4fa769bd7347870df2'),
      ('public.recebimento_pode_nfe(uuid)', 'dbb3d9c57b8e7f45c87e992621deed61'),
      ('public.recebimento_pode_item(uuid)', '2647b7657bf7de77ced5e3142b4a4c08')) x(assinatura, md5_prod) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS DISTINCT FROM r.md5_prod THEN
      RAISE EXCEPTION 'PRE FALHOU: % ausente ou com outro corpo (md5 %) — este arquivo supõe o da prod', r.assinatura, coalesce(v_md5, '<ausente>');
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
              WHERE t.tgname IN ('trg_nfe_conferencia_guarda_evento', 'trg_nfe_conferencia_guarda_evento_truncate',
                                 'trg_nfe_conferencia_materializa_evento', 'trg_nfe_conferencia_item_por_evento',
                                 'trg_nfe_conferencia_item_coluna', 'trg_nfe_lotes_so_por_evento')
                AND t.tgfoid NOT IN (SELECT p.oid FROM pg_catalog.pg_proc p
                                      WHERE p.pronamespace = 'public'::regnamespace
                                        AND p.proname IN ('nfe_conferencia_guarda_evento', 'nfe_conferencia_materializa_evento',
                                                          'nfe_conferencia_item_por_evento', 'nfe_lotes_so_por_evento'))) THEN
    RAISE EXCEPTION 'PRE FALHOU: trigger com nome desta migration aponta para outra função — investigar antes';
  END IF;
  -- Sem backfill: a coluna só vira SUM(eventos) com segurança se, sem eventos, ela for 0 em todo item.
  -- Conferido SOB a trava (o instante da instalação, não o da leitura de hoje).
  IF to_regclass('public.nfe_conferencia_eventos') IS NULL THEN
    IF EXISTS (SELECT 1 FROM public.nfe_recebimento_itens WHERE quantidade_conferida <> 0) THEN
      RAISE EXCEPTION 'PRE FALHOU: há item com contagem ≠ 0 sem evento — precisa de backfill antes';
    END IF;
    IF EXISTS (SELECT 1 FROM public.nfe_lotes_escaneados) THEN
      RAISE EXCEPTION 'PRE FALHOU: há lote escaneado fora de evento — precisa de backfill antes';
    END IF;
  ELSIF EXISTS (SELECT 1 FROM public.nfe_recebimento_itens i
                 WHERE i.quantidade_conferida IS DISTINCT FROM
                       (SELECT coalesce(sum(e.quantidade), 0) FROM public.nfe_conferencia_eventos e
                         WHERE e.nfe_recebimento_item_id = i.id)) THEN
    RAISE EXCEPTION 'PRE FALHOU: item com contagem ≠ soma dos eventos — investigar antes';
  END IF;
END
$pre$;

-- ── 1. A tabela de eventos ───────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.nfe_conferencia_eventos (
  event_id uuid PRIMARY KEY,
  nfe_recebimento_id uuid NOT NULL REFERENCES public.nfe_recebimentos(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  nfe_recebimento_item_id uuid NOT NULL REFERENCES public.nfe_recebimento_itens(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  quantidade integer NOT NULL,
  embalagens integer,
  unidades_por_embalagem integer,
  lote text,
  data_fabricacao date,
  data_validade date,
  metodo_leitura text NOT NULL DEFAULT 'manual',
  conferente_id uuid NOT NULL,
  contado_em timestamptz,
  registrado_em timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT nfe_conferencia_eventos_quantidade_check CHECK (quantidade <> 0),
  -- Os dois ramos explícitos: um CHECK que dá NULL passa (Codex P1.9).
  CONSTRAINT nfe_conferencia_eventos_embalagem_check CHECK (
    (embalagens IS NULL AND unidades_por_embalagem IS NULL)
    OR (embalagens IS NOT NULL AND unidades_por_embalagem IS NOT NULL AND embalagens > 0 AND unidades_por_embalagem > 0
        AND abs(quantidade::bigint) = embalagens::bigint * unidades_por_embalagem::bigint)),
  CONSTRAINT nfe_conferencia_eventos_lote_check CHECK (
    lote IS NULL OR (length(lote) BETWEEN 1 AND 100 AND lote = btrim(lote))),
  CONSTRAINT nfe_conferencia_eventos_lote_datas_check CHECK (
    lote IS NOT NULL OR (data_fabricacao IS NULL AND data_validade IS NULL)),
  CONSTRAINT nfe_conferencia_eventos_metodo_check CHECK (metodo_leitura IN ('manual', 'ocr', 'scanner'))
);
CREATE INDEX IF NOT EXISTS nfe_conferencia_eventos_item_idx ON public.nfe_conferencia_eventos (nfe_recebimento_item_id);
CREATE INDEX IF NOT EXISTS nfe_conferencia_eventos_nfe_idx ON public.nfe_conferencia_eventos (nfe_recebimento_id);

ALTER TABLE public.nfe_conferencia_eventos ENABLE ROW LEVEL SECURITY;
-- Os default privileges do Supabase dão ALL a anon/authenticated/service_role: revoga TODOS e concede só
-- leitura. Escrita só pela RPC (dono).
REVOKE ALL ON public.nfe_conferencia_eventos FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.nfe_conferencia_eventos TO authenticated, service_role;
DROP POLICY IF EXISTS receb_armazem_eventos_select ON public.nfe_conferencia_eventos;
CREATE POLICY receb_armazem_eventos_select ON public.nfe_conferencia_eventos FOR SELECT TO authenticated
  USING (public.recebimento_pode_nfe(nfe_recebimento_id));
DROP POLICY IF EXISTS receb_eventos_service_select ON public.nfe_conferencia_eventos;
CREATE POLICY receb_eventos_service_select ON public.nfe_conferencia_eventos FOR SELECT TO service_role
  USING (true);

-- Saldo por lote (a tela). security_invoker: lê com a RLS de quem consulta (a policy por armazém acima).
CREATE OR REPLACE VIEW public.nfe_conferencia_lotes WITH (security_invoker = on) AS
SELECT e.nfe_recebimento_id, e.nfe_recebimento_item_id, e.lote,
       sum(e.quantidade)::bigint AS saldo,
       min(e.data_fabricacao) AS data_fabricacao,
       min(e.data_validade) AS data_validade,
       count(DISTINCT e.data_validade)::integer AS validades_distintas,
       max(e.registrado_em) AS ultimo_registro
  FROM public.nfe_conferencia_eventos e
 WHERE e.lote IS NOT NULL
 GROUP BY e.nfe_recebimento_id, e.nfe_recebimento_item_id, e.lote;
REVOKE ALL ON public.nfe_conferencia_lotes FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.nfe_conferencia_lotes TO authenticated, service_role;

-- ── 1b. Lápides: event_id que o conferente desistiu de esperar ──────
-- Estorno de resultado incerto (resposta perdida). "Não achei o evento" NÃO prova que ele não vai ser
-- gravado: a RPC pode estar em voo (READ COMMITTED). A anulação (anular_evento_pendente) é a decisão
-- TERMINAL: sob a trava do item, ou o evento já existe (aplicado), ou fica esta lápide e o evento nunca
-- mais entra (a guarda do evento recusa com REC31). Codex review 3, P0.
CREATE TABLE IF NOT EXISTS public.nfe_conferencia_eventos_anulados (
  event_id uuid NOT NULL,
  nfe_recebimento_id uuid NOT NULL,
  nfe_recebimento_item_id uuid NOT NULL,
  anulado_por uuid NOT NULL,
  anulado_em timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT nfe_conferencia_eventos_anulados_pkey PRIMARY KEY (event_id),
  CONSTRAINT nfe_conferencia_eventos_anulados_nfe_fkey FOREIGN KEY (nfe_recebimento_id)
    REFERENCES public.nfe_recebimentos(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT nfe_conferencia_eventos_anulados_item_fkey FOREIGN KEY (nfe_recebimento_item_id)
    REFERENCES public.nfe_recebimento_itens(id) ON DELETE RESTRICT ON UPDATE RESTRICT
);
ALTER TABLE public.nfe_conferencia_eventos_anulados ENABLE ROW LEVEL SECURITY;
-- Só a RPC (dono) escreve e lê: nenhuma policy, nenhum privilégio a papel de cliente nem às edges.
REVOKE ALL ON public.nfe_conferencia_eventos_anulados FROM PUBLIC, anon, authenticated, service_role;

-- ── 2. O evento: append-only, coerente e só com a conferência aberta ──
-- SECURITY DEFINER: o FOR SHARE da NF não depende do papel de quem insere (como o guarda_lote do 1.3).
CREATE OR REPLACE FUNCTION public.nfe_conferencia_guarda_evento()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_nfe_item uuid;
  v_status text;
  v_lock timestamptz;
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    RAISE EXCEPTION 'eventos de contagem nao sao truncados' USING ERRCODE = 'REC28';
  END IF;
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    RAISE EXCEPTION 'evento de contagem % e imutavel e nao some: corrija com um estorno', OLD.event_id USING ERRCODE = 'REC28';
  END IF;
  -- Ordem ITEM -> NF, a mesma da RPC e da materializacao (Codex review P2: INSERT direto do dono
  -- concorrente com a RPC travava NF -> item e fechava ciclo com ela).
  PERFORM 1 FROM public.nfe_recebimento_itens i WHERE i.id = NEW.nfe_recebimento_item_id FOR UPDATE;
  -- Trava por event_id, a mesma da anulação: a decisão é única por UUID mesmo que a anulação aponte
  -- outro item (Codex review 4). Isolamento suposto: READ COMMITTED (a RPC; cliente e edges não inserem).
  PERFORM pg_advisory_xact_lock(hashtextextended('nfe_conferencia_evento:' || NEW.event_id::text, 0));
  -- Depois das travas (o ponto de serialização com a anulação): evento anulado nunca entra.
  IF EXISTS (SELECT 1 FROM public.nfe_conferencia_eventos_anulados a WHERE a.event_id = NEW.event_id) THEN
    RAISE EXCEPTION 'evento % foi anulado pelo conferente e nao e mais aplicado', NEW.event_id USING ERRCODE = 'REC31';
  END IF;
  SELECT i.nfe_recebimento_id, n.status, n.efetivacao_lock_at INTO v_nfe_item, v_status, v_lock
    FROM public.nfe_recebimento_itens i
    JOIN public.nfe_recebimentos n ON n.id = i.nfe_recebimento_id
   WHERE i.id = NEW.nfe_recebimento_item_id
     FOR SHARE OF n;
  IF NOT FOUND OR v_nfe_item IS DISTINCT FROM NEW.nfe_recebimento_id THEN
    RAISE EXCEPTION 'evento com item % fora da NF %', NEW.nfe_recebimento_item_id, NEW.nfe_recebimento_id USING ERRCODE = 'REC26';
  END IF;
  IF v_status IS NULL OR v_status NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN
    RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e a contagem nao muda mais', coalesce(v_status, '<sem status>')
      USING ERRCODE = 'REC20';
  END IF;
  IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
    RAISE EXCEPTION 'efetivacao em andamento nesta NF: a contagem esta travada ate ela terminar'
      USING ERRCODE = 'REC21';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_conferencia_guarda_evento() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_nfe_conferencia_guarda_evento ON public.nfe_conferencia_eventos;
CREATE TRIGGER trg_nfe_conferencia_guarda_evento
  BEFORE INSERT OR UPDATE OR DELETE ON public.nfe_conferencia_eventos
  FOR EACH ROW EXECUTE FUNCTION public.nfe_conferencia_guarda_evento();
DROP TRIGGER IF EXISTS trg_nfe_conferencia_guarda_evento_truncate ON public.nfe_conferencia_eventos;
CREATE TRIGGER trg_nfe_conferencia_guarda_evento_truncate
  BEFORE TRUNCATE ON public.nfe_conferencia_eventos
  FOR EACH STATEMENT EXECUTE FUNCTION public.nfe_conferencia_guarda_evento();

-- ── 3. Todo evento materializa a soma no item (qualquer papel) ───────
-- SECURITY DEFINER do dono: a soma é sobre TODOS os eventos do item (sem RLS), e o UPDATE do item
-- passa pelo trigger da coluna como dono (que confere a igualdade com a soma).
-- Estorno nunca deixa o lote (NULL = o grupo sem lote) nem o item abaixo de zero. 'conferido' só com a
-- quantidade exata (a regra do desfecho do 1.3); divergência reportada não é apagada por contagem;
-- item que já teve evento nunca volta a 'pendente' (Codex P1.8: o estimador WP lê 'pendente' + 0 como
-- "conferência não começou").
CREATE OR REPLACE FUNCTION public.nfe_conferencia_materializa_evento()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_total bigint;
  v_lote_saldo bigint;
  v_esperada integer;
  v_status_item text;
  v_status_nf text;
BEGIN
  SELECT i.quantidade_esperada, i.status_item INTO v_esperada, v_status_item
    FROM public.nfe_recebimento_itens i WHERE i.id = NEW.nfe_recebimento_item_id FOR UPDATE;
  IF v_esperada IS NULL THEN
    RAISE EXCEPTION 'item % sem quantidade esperada (conversao desconhecida): nao pode ser contado no app', NEW.nfe_recebimento_item_id
      USING ERRCODE = 'REC11';
  END IF;
  SELECT coalesce(sum(e.quantidade), 0) INTO v_lote_saldo FROM public.nfe_conferencia_eventos e
   WHERE e.nfe_recebimento_item_id = NEW.nfe_recebimento_item_id AND e.lote IS NOT DISTINCT FROM NEW.lote;
  IF v_lote_saldo < 0 THEN
    RAISE EXCEPTION 'estorno maior que o contado %: o saldo ficaria %',
      CASE WHEN NEW.lote IS NULL THEN 'sem lote' ELSE 'no lote ' || NEW.lote END, v_lote_saldo
      USING ERRCODE = 'REC30';
  END IF;
  SELECT coalesce(sum(e.quantidade), 0) INTO v_total FROM public.nfe_conferencia_eventos e
   WHERE e.nfe_recebimento_item_id = NEW.nfe_recebimento_item_id;
  IF v_total < 0 OR v_total > 2147483647 THEN
    RAISE EXCEPTION 'contagem do item fora do intervalo: %', v_total USING ERRCODE = 'REC30';
  END IF;
  v_status_item := CASE
    WHEN v_status_item = 'divergencia' THEN 'divergencia'
    WHEN v_total = v_esperada THEN 'conferido'
    ELSE 'em_conferencia' END;
  UPDATE public.nfe_recebimento_itens
     SET quantidade_conferida = v_total::integer, status_item = v_status_item
   WHERE id = NEW.nfe_recebimento_item_id;
  SELECT n.status INTO v_status_nf FROM public.nfe_recebimentos n WHERE n.id = NEW.nfe_recebimento_id;
  IF v_status_nf = 'pendente' THEN
    UPDATE public.nfe_recebimentos SET status = 'em_conferencia' WHERE id = NEW.nfe_recebimento_id;
  END IF;
  RETURN NULL;
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_conferencia_materializa_evento() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_nfe_conferencia_materializa_evento ON public.nfe_conferencia_eventos;
CREATE TRIGGER trg_nfe_conferencia_materializa_evento
  AFTER INSERT ON public.nfe_conferencia_eventos
  FOR EACH ROW EXECUTE FUNCTION public.nfe_conferencia_materializa_evento();

-- ── 4. O item: a coluna é a soma, e o cliente não decide o status ────
-- SECURITY INVOKER: `current_user` é quem escreve. Dois triggers, uma função (TG_ARGV[0]):
--  'coluna' (UPDATE OF quantidade_conferida): o cliente (authenticated/anon) é recusado SEMPRE, mesmo
--     com o valor igual ao OLD (Codex review P0: o front antigo mandava `n/conferido` com o mesmo valor
--     que outro coletor já tinha materializado e recebia "sucesso" sem contar nada). Os demais papéis
--     (dono, service_role) só gravam a coluna igual à soma.
--  'item' (INSERT, UPDATE OF status_item, id): item nasce com 0; o cliente só move o status para
--     'divergencia'; o id é imutável para todo papel (Codex review P0: renumerar A->B e reinserir A no
--     mesmo comando trocava a soma de dono). Trocar o item de NF já é recusado pela guarda_item do 1.3
--     (REC26, md5 pinado no PRE).
CREATE OR REPLACE FUNCTION public.nfe_conferencia_item_por_evento()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_cliente boolean := current_user IN ('authenticated', 'anon');
  v_soma bigint;
BEGIN
  IF TG_ARGV[0] = 'coluna' THEN
    IF v_cliente THEN
      RAISE EXCEPTION 'a contagem so muda por evento (registrar_contagem) — atualize o app'
        USING ERRCODE = 'REC28';
    END IF;
    IF NEW.quantidade_conferida IS NOT DISTINCT FROM OLD.quantidade_conferida THEN
      RETURN NEW;
    END IF;
    SELECT coalesce(sum(e.quantidade), 0) INTO v_soma
      FROM public.nfe_conferencia_eventos e WHERE e.nfe_recebimento_item_id = NEW.id;
    IF NEW.quantidade_conferida IS DISTINCT FROM v_soma THEN
      RAISE EXCEPTION 'contagem do item % (%) difere da soma dos eventos (%)', NEW.id, NEW.quantidade_conferida, v_soma
        USING ERRCODE = 'REC28';
    END IF;
    RETURN NEW;
  END IF;
  IF TG_ARGV[0] IS DISTINCT FROM 'item' THEN
    RAISE EXCEPTION 'nfe_conferencia_item_por_evento: modo % desconhecido', coalesce(TG_ARGV[0], '<nulo>');
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.quantidade_conferida IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'item nasce com contagem 0: a contagem so vem de eventos (registrar_contagem)'
        USING ERRCODE = 'REC28';
    END IF;
    IF v_cliente AND NEW.status_item IS DISTINCT FROM 'pendente' THEN
      RAISE EXCEPTION 'item novo pelo app nasce pendente' USING ERRCODE = 'REC28';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'o id do item % e imutavel (a contagem e os eventos apontam para ele)', OLD.id
      USING ERRCODE = 'REC28';
  END IF;
  IF v_cliente AND NEW.status_item IS DISTINCT FROM OLD.status_item AND NEW.status_item IS DISTINCT FROM 'divergencia' THEN
    RAISE EXCEPTION 'o status do item vem da contagem (registrar_contagem); pela tela, so o reporte de divergencia — atualize o app'
      USING ERRCODE = 'REC28';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_conferencia_item_por_evento() FROM PUBLIC, anon, authenticated;

-- Quem só reporta divergência (status_item + observação) não lista a coluna, e não cai no 'coluna'.
DROP TRIGGER IF EXISTS trg_nfe_conferencia_item_por_evento ON public.nfe_recebimento_itens;
CREATE TRIGGER trg_nfe_conferencia_item_por_evento
  BEFORE INSERT OR UPDATE OF status_item, id ON public.nfe_recebimento_itens
  FOR EACH ROW EXECUTE FUNCTION public.nfe_conferencia_item_por_evento('item');
DROP TRIGGER IF EXISTS trg_nfe_conferencia_item_coluna ON public.nfe_recebimento_itens;
CREATE TRIGGER trg_nfe_conferencia_item_coluna
  BEFORE UPDATE OF quantidade_conferida ON public.nfe_recebimento_itens
  FOR EACH ROW EXECUTE FUNCTION public.nfe_conferencia_item_por_evento('coluna');

-- ── 5. Lote só pelo evento ───────────────────────────────────────────
-- O front antigo gravava o lote ANTES da unidade, em escritas separadas: com a unidade agora recusada
-- (REC28), sobraria lote órfão. A tabela fica para o histórico (vazia na prod).
CREATE OR REPLACE FUNCTION public.nfe_lotes_so_por_evento()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    RAISE EXCEPTION 'o lote agora viaja na contagem (registrar_contagem) — atualize o app'
      USING ERRCODE = 'REC28';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.nfe_lotes_so_por_evento() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_nfe_lotes_so_por_evento ON public.nfe_lotes_escaneados;
CREATE TRIGGER trg_nfe_lotes_so_por_evento
  BEFORE INSERT OR UPDATE ON public.nfe_lotes_escaneados
  FOR EACH ROW EXECUTE FUNCTION public.nfe_lotes_so_por_evento();

-- ── 6. A RPC ─────────────────────────────────────────────────────────
-- Devolve {resultado: 'registrado'|'repetido', event_id, quantidade_conferida, status_item, status_nf}.
CREATE OR REPLACE FUNCTION public.registrar_contagem(
  p_event_id uuid,
  p_nfe_id uuid,
  p_item_id uuid,
  p_quantidade integer,
  p_embalagens integer DEFAULT NULL,
  p_unidades_por_embalagem integer DEFAULT NULL,
  p_lote text DEFAULT NULL,
  p_fabricacao date DEFAULT NULL,
  p_validade date DEFAULT NULL,
  p_metodo text DEFAULT 'manual',
  p_contado_em timestamptz DEFAULT NULL,
  p_total_visto integer DEFAULT NULL,
  p_saldo_visto integer DEFAULT NULL,
  p_revisao_vista integer DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_lote text := nullif(btrim(p_lote), '');
  v_metodo text := coalesce(p_metodo, 'manual');
  v_ev public.nfe_conferencia_eventos%ROWTYPE;
  v_nfe uuid;
  v_status_nf text;
  v_lock timestamptz;
  v_total integer;
  v_status_item text;
  v_inseridos integer;
  v_tentativa integer := 0;
  v_total_agora integer;
  v_saldo_agora integer;
  v_revisao_agora integer;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'employee'::public.app_role) OR public.has_role(v_uid, 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'registrar contagem exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_event_id IS NULL OR p_nfe_id IS NULL OR p_item_id IS NULL OR p_quantidade IS NULL OR p_quantidade = 0 THEN
    RAISE EXCEPTION 'evento sem id, NF, item ou quantidade' USING ERRCODE = '22023';
  END IF;
  IF NOT public.recebimento_pode_nfe(p_nfe_id) THEN
    RAISE EXCEPTION 'registrar contagem exige vinculo com o armazem desta NF' USING ERRCODE = '42501';
  END IF;

  <<registro>>
  LOOP
    -- Idempotência ANTES de qualquer regra de estado: um evento já gravado é a verdade, e o replay
    -- (fila offline) tem de drenar mesmo com a NF já congelada ou com lock vivo. Só leitura.
    SELECT * INTO v_ev FROM public.nfe_conferencia_eventos WHERE event_id = p_event_id;
    EXIT registro WHEN FOUND;

    -- Ordem das travas: ITEM → NF (a mesma do UPDATE direto do item, cujo trigger pega a NF depois).
    SELECT i.nfe_recebimento_id, i.quantidade_conferida INTO v_nfe, v_total_agora
      FROM public.nfe_recebimento_itens i WHERE i.id = p_item_id FOR UPDATE;
    IF NOT FOUND OR v_nfe IS DISTINCT FROM p_nfe_id THEN
      RAISE EXCEPTION 'item % nao pertence a NF %', p_item_id, p_nfe_id USING ERRCODE = 'REC26';
    END IF;
    -- Serializa as contagens da NF entre si e com a finalização (FOR UPDATE): quem chega depois vê o
    -- estado de quem chegou antes. Os triggers pegam FOR SHARE da mesma NF (compatível na transação).
    SELECT n.status, n.efetivacao_lock_at INTO v_status_nf, v_lock
      FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id FOR NO KEY UPDATE;
    -- Depois de esperar as travas: o vínculo pode ter mudado, e o evento pode ter sido gravado por quem
    -- estava na frente (Codex P1.6/P1.10). Cada comando enxerga um snapshot novo (READ COMMITTED).
    IF NOT public.recebimento_pode_nfe(p_nfe_id) THEN
      RAISE EXCEPTION 'registrar contagem exige vinculo com o armazem desta NF' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_ev FROM public.nfe_conferencia_eventos WHERE event_id = p_event_id;
    EXIT registro WHEN FOUND;
    IF v_status_nf IS NULL OR v_status_nf NOT IN ('pendente', 'em_conferencia', 'divergencia') THEN
      RAISE EXCEPTION 'conferencia congelada: a NF esta em "%" e a contagem nao muda mais', coalesce(v_status_nf, '<sem status>')
        USING ERRCODE = 'REC20';
    END IF;
    IF v_lock IS NOT NULL AND v_lock > clock_timestamp() - interval '10 minutes' THEN
      RAISE EXCEPTION 'efetivacao em andamento nesta NF: a contagem esta travada ate ela terminar' USING ERRCODE = 'REC21';
    END IF;
    -- Estorno amarrado ao total que o conferente VIU (sob a trava do item): se o total mudou desde então
    -- (outro estorno, outra aba, tela servida de cache), o estorno é recusado e nada muda — tela velha
    -- nunca tira de novo (Codex review 4). Contagem positiva não precisa (só soma).
    IF p_quantidade < 0 AND (p_total_visto IS NULL OR p_total_visto IS DISTINCT FROM v_total_agora) THEN
      RAISE EXCEPTION 'o total do item mudou (agora %, visto %): confira e estorne de novo', v_total_agora, coalesce(p_total_visto::text, '<nao informado>')
        USING ERRCODE = 'REC32';
    END IF;
    -- E o saldo do GRUPO (lote ou sem lote) que o seletor mostrava: total e lotes vêm de consultas de
    -- instantes diferentes, e o total pode voltar ao mesmo valor por outro grupo (Codex review 5).
    IF p_quantidade < 0 THEN
      SELECT coalesce(sum(e.quantidade), 0) INTO v_saldo_agora FROM public.nfe_conferencia_eventos e
       WHERE e.nfe_recebimento_item_id = p_item_id AND e.lote IS NOT DISTINCT FROM v_lote;
      IF p_saldo_visto IS NULL OR p_saldo_visto IS DISTINCT FROM v_saldo_agora THEN
        RAISE EXCEPTION 'o saldo do grupo mudou (agora %, visto %): confira e estorne de novo', v_saldo_agora, coalesce(p_saldo_visto::text, '<nao informado>')
          USING ERRCODE = 'REC32';
      END IF;
      -- E a REVISÃO vista (nº de eventos do item, monotônica: eventos são imutáveis). Total e saldo podem
      -- voltar ao mesmo valor (−1 de outro coletor, +1 legítimo); a revisão não volta (Codex review 6).
      SELECT count(*)::integer INTO v_revisao_agora FROM public.nfe_conferencia_eventos e
       WHERE e.nfe_recebimento_item_id = p_item_id;
      IF p_revisao_vista IS NULL OR p_revisao_vista IS DISTINCT FROM v_revisao_agora THEN
        RAISE EXCEPTION 'a contagem do item mudou desde que voce viu (revisao agora %, vista %): confira e estorne de novo', v_revisao_agora, coalesce(p_revisao_vista::text, '<nao informada>')
          USING ERRCODE = 'REC32';
      END IF;
    END IF;
    INSERT INTO public.nfe_conferencia_eventos (event_id, nfe_recebimento_id, nfe_recebimento_item_id, quantidade,
        embalagens, unidades_por_embalagem, lote, data_fabricacao, data_validade, metodo_leitura, conferente_id, contado_em)
    VALUES (p_event_id, p_nfe_id, p_item_id, p_quantidade, p_embalagens, p_unidades_por_embalagem, v_lote,
        p_fabricacao, p_validade, v_metodo, v_uid, p_contado_em)
    ON CONFLICT (event_id) DO NOTHING;
    GET DIAGNOSTICS v_inseridos = ROW_COUNT;
    IF v_inseridos = 1 THEN
      -- O trigger AFTER INSERT já materializou a soma e o status.
      SELECT i.quantidade_conferida, i.status_item, n.status INTO v_total, v_status_item, v_status_nf
        FROM public.nfe_recebimento_itens i JOIN public.nfe_recebimentos n ON n.id = i.nfe_recebimento_id
       WHERE i.id = p_item_id;
      RETURN jsonb_build_object('resultado', 'registrado', 'event_id', p_event_id, 'quantidade_conferida', v_total,
                                'status_item', v_status_item, 'status_nf', v_status_nf,
                                'eventos_item', (SELECT count(*) FROM public.nfe_conferencia_eventos x WHERE x.nfe_recebimento_item_id = p_item_id));
    END IF;
    -- O mesmo event_id commitou noutra sessão de outro item/NF entre a releitura e o INSERT: relê.
    v_tentativa := v_tentativa + 1;
    IF v_tentativa > 2 THEN
      RAISE EXCEPTION 'evento % em conflito e invisivel — tente de novo', p_event_id USING ERRCODE = '40001';
    END IF;
  END LOOP;

  -- Replay: o conteúdo tem de ser o MESMO, do mesmo conferente; senão nada é contado de novo.
  IF v_ev.nfe_recebimento_id IS DISTINCT FROM p_nfe_id
     OR v_ev.nfe_recebimento_item_id IS DISTINCT FROM p_item_id
     OR v_ev.quantidade IS DISTINCT FROM p_quantidade
     OR v_ev.embalagens IS DISTINCT FROM p_embalagens
     OR v_ev.unidades_por_embalagem IS DISTINCT FROM p_unidades_por_embalagem
     OR v_ev.lote IS DISTINCT FROM v_lote
     OR v_ev.data_fabricacao IS DISTINCT FROM p_fabricacao
     OR v_ev.data_validade IS DISTINCT FROM p_validade
     OR v_ev.metodo_leitura IS DISTINCT FROM v_metodo
     OR v_ev.conferente_id IS DISTINCT FROM v_uid THEN
    RAISE EXCEPTION 'event_id % ja registrado com outro conteudo ou por outro conferente: nada foi contado de novo', p_event_id
      USING ERRCODE = 'REC29';
  END IF;
  SELECT i.quantidade_conferida, i.status_item, n.status INTO v_total, v_status_item, v_status_nf
    FROM public.nfe_recebimento_itens i JOIN public.nfe_recebimentos n ON n.id = i.nfe_recebimento_id
   WHERE i.id = p_item_id;
  RETURN jsonb_build_object('resultado', 'repetido', 'event_id', p_event_id, 'quantidade_conferida', v_total,
                            'status_item', v_status_item, 'status_nf', v_status_nf,
                            'eventos_item', (SELECT count(*) FROM public.nfe_conferencia_eventos x WHERE x.nfe_recebimento_item_id = p_item_id));
END
$function$;
REVOKE ALL ON FUNCTION public.registrar_contagem(uuid, uuid, uuid, integer, integer, integer, text, date, date, text, timestamptz, integer, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.registrar_contagem(uuid, uuid, uuid, integer, integer, integer, text, date, date, text, timestamptz, integer, integer, integer) TO authenticated;

-- ── 6b. Resolver um evento de resultado incerto (decisão terminal) ────
-- Sob a MESMA trava do item que o INSERT do evento pega (guarda_evento): quem estava em voo já terminou
-- (o evento existe → 'aplicado') ou ainda não chegou à trava (fica a lápide → 'anulado', e ele leva REC31).
-- Idempotente: anular de novo devolve 'anulado'; anular um evento aplicado devolve 'aplicado'.
CREATE OR REPLACE FUNCTION public.anular_evento_pendente(p_event_id uuid, p_nfe_id uuid, p_item_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_nfe uuid;
  v_ev public.nfe_conferencia_eventos%ROWTYPE;
  v_total integer;
  v_status_item text;
  v_status_nf text;
BEGIN
  IF v_uid IS NULL OR NOT (public.has_role(v_uid, 'employee'::public.app_role) OR public.has_role(v_uid, 'master'::public.app_role)) THEN
    RAISE EXCEPTION 'anular evento exige staff' USING ERRCODE = '42501';
  END IF;
  IF p_event_id IS NULL OR p_nfe_id IS NULL OR p_item_id IS NULL THEN
    RAISE EXCEPTION 'anulacao sem evento, NF ou item' USING ERRCODE = '22023';
  END IF;
  SELECT i.nfe_recebimento_id INTO v_nfe
    FROM public.nfe_recebimento_itens i WHERE i.id = p_item_id FOR UPDATE;
  IF NOT FOUND OR v_nfe IS DISTINCT FROM p_nfe_id THEN
    RAISE EXCEPTION 'item % nao pertence a NF %', p_item_id, p_nfe_id USING ERRCODE = 'REC26';
  END IF;
  IF NOT public.recebimento_pode_nfe(p_nfe_id) THEN
    RAISE EXCEPTION 'anular evento exige vinculo com o armazem desta NF' USING ERRCODE = '42501';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('nfe_conferencia_evento:' || p_event_id::text, 0));
  SELECT * INTO v_ev FROM public.nfe_conferencia_eventos WHERE event_id = p_event_id;
  IF FOUND THEN
    IF v_ev.nfe_recebimento_item_id IS DISTINCT FROM p_item_id THEN
      RAISE EXCEPTION 'evento % e de outro item', p_event_id USING ERRCODE = 'REC29';
    END IF;
    SELECT i.quantidade_conferida, i.status_item, n.status INTO v_total, v_status_item, v_status_nf
      FROM public.nfe_recebimento_itens i JOIN public.nfe_recebimentos n ON n.id = i.nfe_recebimento_id
     WHERE i.id = p_item_id;
    RETURN jsonb_build_object('resultado', 'aplicado', 'event_id', p_event_id, 'quantidade_conferida', v_total,
                              'status_item', v_status_item, 'status_nf', v_status_nf,
                              'eventos_item', (SELECT count(*) FROM public.nfe_conferencia_eventos x WHERE x.nfe_recebimento_item_id = p_item_id));
  END IF;
  INSERT INTO public.nfe_conferencia_eventos_anulados (event_id, nfe_recebimento_id, nfe_recebimento_item_id, anulado_por)
  VALUES (p_event_id, p_nfe_id, p_item_id, v_uid)
  ON CONFLICT (event_id) DO NOTHING;
  SELECT i.quantidade_conferida, i.status_item, n.status INTO v_total, v_status_item, v_status_nf
    FROM public.nfe_recebimento_itens i JOIN public.nfe_recebimentos n ON n.id = i.nfe_recebimento_id
   WHERE i.id = p_item_id;
  RETURN jsonb_build_object('resultado', 'anulado', 'event_id', p_event_id, 'quantidade_conferida', v_total,
                            'status_item', v_status_item, 'status_nf', v_status_nf,
                            'eventos_item', (SELECT count(*) FROM public.nfe_conferencia_eventos x WHERE x.nfe_recebimento_item_id = p_item_id));
END
$function$;
REVOKE ALL ON FUNCTION public.anular_evento_pendente(uuid, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.anular_evento_pendente(uuid, uuid, uuid) TO authenticated;

-- ── 7. PÓS ───────────────────────────────────────────────────────────
DO $pos$
DECLARE
  r record;
  v_md5 text;
  v_dono oid := (SELECT c.relowner FROM pg_catalog.pg_class c WHERE c.oid = 'public.nfe_recebimentos'::regclass);
  v_rpc constant text := 'public.registrar_contagem(uuid,uuid,uuid,integer,integer,integer,text,date,date,text,timestamp with time zone,integer,integer,integer)';
  v_anular constant text := 'public.anular_evento_pendente(uuid,uuid,uuid)';
BEGIN
  FOR r IN SELECT x.assinatura, x.md5_este, x.definer FROM (VALUES
      ('public.nfe_conferencia_guarda_evento()', '07bdf736e09b51d5dacc4909952e651d', true),
      ('public.nfe_conferencia_materializa_evento()', '81cdce570f7ae4c93365d344149ae11b', true),
      ('public.nfe_conferencia_item_por_evento()', 'a6237cb526a7170a8d7ceb10242cbef0', false),
      ('public.nfe_lotes_so_por_evento()', '572a027d963d928633f6b5eb66d70f46', false),
      (v_rpc, '6dd145900fb7edf080a7302e2187f0bb', true),
      (v_anular, '8bc6e1b7edb72275c00991c2a73b2253', true)) x(assinatura, md5_este, definer) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS DISTINCT FROM r.md5_este THEN
      RAISE EXCEPTION 'POS FALHOU: % com corpo inesperado (md5 %)', r.assinatura, coalesce(v_md5, '<ausente>');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                    WHERE p.oid = to_regprocedure(r.assinatura)
                      AND p.prosecdef = r.definer AND p.provolatile = 'v'
                      AND p.proconfig @> ARRAY['search_path=public']
                      AND (NOT r.definer OR p.proowner = v_dono)) THEN
      RAISE EXCEPTION 'POS FALHOU: % com SECURITY DEFINER/dono/volatilidade/search_path fora do esperado', r.assinatura;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure(v_rpc) AND p.proconfig @> ARRAY['lock_timeout=5s']) THEN
    RAISE EXCEPTION 'POS FALHOU: registrar_contagem sem lock_timeout';
  END IF;
  FOR r IN SELECT x.tabela, x.gatilho, x.funcao, x.def FROM (VALUES
      ('public.nfe_conferencia_eventos', 'trg_nfe_conferencia_guarda_evento', 'nfe_conferencia_guarda_evento', '%BEFORE INSERT OR DELETE OR UPDATE ON %FOR EACH ROW%'),
      ('public.nfe_conferencia_eventos', 'trg_nfe_conferencia_guarda_evento_truncate', 'nfe_conferencia_guarda_evento', '%BEFORE TRUNCATE ON %FOR EACH STATEMENT%'),
      ('public.nfe_conferencia_eventos', 'trg_nfe_conferencia_materializa_evento', 'nfe_conferencia_materializa_evento', '%AFTER INSERT ON %FOR EACH ROW%'),
      ('public.nfe_recebimento_itens', 'trg_nfe_conferencia_item_por_evento', 'nfe_conferencia_item_por_evento', '%BEFORE INSERT OR UPDATE OF status_item, id ON %FOR EACH ROW EXECUTE FUNCTION %nfe_conferencia_item_por_evento(''item'')'),
      ('public.nfe_recebimento_itens', 'trg_nfe_conferencia_item_coluna', 'nfe_conferencia_item_por_evento', '%BEFORE UPDATE OF quantidade_conferida ON %FOR EACH ROW EXECUTE FUNCTION %nfe_conferencia_item_por_evento(''coluna'')'),
      ('public.nfe_lotes_escaneados', 'trg_nfe_lotes_so_por_evento', 'nfe_lotes_so_por_evento', '%BEFORE INSERT OR UPDATE ON %FOR EACH ROW%')) x(tabela, gatilho, funcao, def) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                    WHERE t.tgrelid = r.tabela::regclass AND t.tgname = r.gatilho AND t.tgenabled = 'O'
                      AND t.tgqual IS NULL
                      AND t.tgfoid = to_regprocedure('public.' || r.funcao || '()')
                      AND pg_get_triggerdef(t.oid) LIKE r.def) THEN
      RAISE EXCEPTION 'POS FALHOU: trigger % ausente, desligado, com WHEN ou com eventos errados', r.gatilho;
    END IF;
  END LOOP;
  -- FKs RESTRICT (o histórico não some na cascata do item nem da NF).
  IF (SELECT count(*) FROM pg_catalog.pg_constraint c
       WHERE c.conrelid = 'public.nfe_conferencia_eventos'::regclass AND c.contype = 'f' AND c.confdeltype = 'r' AND c.confupdtype = 'r') IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS FALHOU: FKs de nfe_conferencia_eventos não são RESTRICT (delete e update)';
  END IF;
  -- RLS ligada; escrita direta fechada a todo papel do cliente e às edges; leitura de staff por armazém.
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.nfe_conferencia_eventos'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: nfe_conferencia_eventos sem RLS';
  END IF;
  FOR r IN SELECT p.papel, v.priv FROM (VALUES ('anon'), ('authenticated'), ('service_role')) p(papel)
             CROSS JOIN (VALUES ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')) v(priv) LOOP
    IF has_table_privilege(r.papel, 'public.nfe_conferencia_eventos', r.priv)
       OR has_table_privilege(r.papel, 'public.nfe_conferencia_lotes', r.priv) THEN
      RAISE EXCEPTION 'POS FALHOU: % com % em eventos/lotes de conferência', r.papel, r.priv;
    END IF;
  END LOOP;
  IF has_table_privilege('anon', 'public.nfe_conferencia_eventos', 'SELECT')
     OR has_table_privilege('anon', 'public.nfe_conferencia_lotes', 'SELECT') THEN
    RAISE EXCEPTION 'POS FALHOU: anon lê eventos/lotes de conferência';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_policies p
                  WHERE p.schemaname = 'public' AND p.tablename = 'nfe_conferencia_eventos'
                    AND p.policyname = 'receb_armazem_eventos_select' AND p.cmd = 'SELECT'
                    AND p.roles = '{authenticated}' AND p.qual = 'recebimento_pode_nfe(nfe_recebimento_id)')
     OR (SELECT count(*) FROM pg_catalog.pg_policies p
          WHERE p.schemaname = 'public' AND p.tablename = 'nfe_conferencia_eventos') IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS FALHOU: policies de nfe_conferencia_eventos fora do esperado';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c
                  WHERE c.oid = 'public.nfe_conferencia_lotes'::regclass
                    AND c.reloptions @> ARRAY['security_invoker=on']) THEN
    RAISE EXCEPTION 'POS FALHOU: view nfe_conferencia_lotes sem security_invoker (leria como dono, sem RLS)';
  END IF;
  FOR r IN SELECT x.papel, x.esperado FROM (VALUES ('anon', false), ('authenticated', true)) x(papel, esperado) LOOP
    IF has_function_privilege(r.papel, v_rpc, 'EXECUTE') IS DISTINCT FROM r.esperado
       OR has_function_privilege(r.papel, v_anular, 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de registrar_contagem/anular_evento_pendente para % (esperado %)', r.papel, r.esperado;
    END IF;
  END LOOP;
  -- Lápides: RLS ligada e nenhum privilégio a papel de cliente nem às edges (só a RPC, como dono).
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c WHERE c.oid = 'public.nfe_conferencia_eventos_anulados'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: nfe_conferencia_eventos_anulados sem RLS';
  END IF;
  FOR r IN SELECT p.papel, v.priv FROM (VALUES ('anon'), ('authenticated'), ('service_role')) p(papel)
             CROSS JOIN (VALUES ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE'), ('REFERENCES'), ('TRIGGER')) v(priv) LOOP
    IF has_table_privilege(r.papel, 'public.nfe_conferencia_eventos_anulados', r.priv) THEN
      RAISE EXCEPTION 'POS FALHOU: % com % nas lápides', r.papel, r.priv;
    END IF;
  END LOOP;
  -- A invariante, já no apply.
  IF EXISTS (SELECT 1 FROM public.nfe_recebimento_itens i
              WHERE i.quantidade_conferida IS DISTINCT FROM
                    (SELECT coalesce(sum(e.quantidade), 0) FROM public.nfe_conferencia_eventos e
                      WHERE e.nfe_recebimento_item_id = i.id)) THEN
    RAISE EXCEPTION 'POS FALHOU: item com contagem ≠ soma dos eventos';
  END IF;
  RAISE NOTICE 'recebimento 1.2: contagem como evento (tabela + lápides + view + 6 triggers + registrar_contagem + anular_evento_pendente) ok';
END
$pos$;
