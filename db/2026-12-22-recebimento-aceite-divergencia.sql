-- ============================================================
-- Recebimento Fase 1 · correção antes do D — aceite de divergência com registro
-- Desenho: docs/superpowers/specs/2026-12-22-recebimento-aceite-divergencia-design.md. Money-path (estoque/fiscal).
-- Idempotente; a transação é do executor (`bun run db:aplicar`). Aplicar DEPOIS de
-- db/2026-12-22-recebimento-ledger-sem-insert-sandbox.sql (a evidência do aceite mora no ledger).
--
--   1. `nfe_recebimentos.divergencia_aceita_em`: a marca viaja na linha; status final 'efetivado'.
--   2. `nfe_divergencia_aceita`: quem, quando, por quê e, por item, pedido x lido. Uma por NF, imutável.
--   3. `nfe_confrontar_itens_recebimento`: régua única (também do resolver do C2b-ii); separa diferença
--      provada de leitura inconclusiva. Sem EXECUTE para papel do app.
--   4. `aceitar_divergencia_recebimento_nfe`: só service_role, e só com autor master. RCB25 autor · RCB26 status ·
--      RCB27 sem pedido do app ou pedido há < 30 min · RCB28 sem leitura desta chamada · RCB29 inconclusiva ou
--      identidade contraditória · RCB33 bate com o pedido. NULL = posse perdida.
--   5. Guardas: aceite só pela RPC, imutável; NF aceita não ganha `reconciliado` com sucesso nem sai de 'efetivado'.
-- Não escreve no Omie nem liga a escrita. PRÉ por md5: aborta se alguém recriou uma destas funções depois.
-- ============================================================
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.nfe_recebimentos, public.nfe_efetivacao_tentativas IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE r record; v_md5 text; v_papel text;
BEGIN
  IF to_regclass('public.nfe_concluir_decisao') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: aplique antes db/2026-12-21-recebimento-1-5-c2b-i-coordenacao.sql';
  END IF;
  FOR v_papel IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname ~ '^sandbox_exec' LOOP
    IF has_any_column_privilege(v_papel, 'public.nfe_efetivacao_tentativas', 'INSERT') THEN
      RAISE EXCEPTION 'PRE FALHOU: % ainda insere no ledger — aplique antes db/2026-12-22-recebimento-ledger-sem-insert-sandbox.sql', v_papel;
    END IF;
  END LOOP;
  FOR r IN SELECT * FROM (VALUES
      ('public.nfe_efetivacao_guarda_insert()', 'f85ed4ad62dffc77e517892d41797881', '7c1ea6a5a930a1166e59aa8d687efb1d'),
      ('public.nfe_efetivacao_guarda_intencao()', 'e0f1f26c8883823ca5274a30842d0d08', '7cf9de6ad15f14445af3be2e063c0241'),
      ('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', '31147166fb54b513fb534a5f5115992e', 'a1fe1059feea29a21ce92cbabea47dad'),
      ('public.nfe_conferencia_guarda_nf()', 'fd723ed90fcb5d7740d5184279b1a99c', '93127706710d65fc83ec8d205bfe6dad')
    ) AS t(assinatura, predecessor, propria)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.predecessor, r.propria) THEN
      RAISE EXCEPTION 'PRE FALHOU: corpo vivo de % (%) não é o predecessor revisado nem o desta migration', r.assinatura, coalesce(v_md5, 'ausente');
    END IF;
  END LOOP;
END
$pre$;

-- ── 1. Marca na NF ──
ALTER TABLE public.nfe_recebimentos ADD COLUMN IF NOT EXISTS divergencia_aceita_em timestamptz;
COMMENT ON COLUMN public.nfe_recebimentos.divergencia_aceita_em IS
  'NF efetivada por ACEITE de divergência (nfe_divergencia_aceita), não por confirmação que bateu. Só a RPC grava.';

-- ── 2. Registro do aceite ──
CREATE TABLE IF NOT EXISTS public.nfe_divergencia_aceita (
  nfe_recebimento_id    uuid PRIMARY KEY REFERENCES public.nfe_recebimentos(id) ON DELETE RESTRICT,
  aceito_por            uuid NOT NULL,
  aceito_em             timestamptz NOT NULL,
  justificativa         text NOT NULL CHECK (length(btrim(justificativa)) >= 15),
  execucao_id           uuid NOT NULL,
  epoca                 bigint NOT NULL CHECK (epoca >= 1),
  intencao_id           uuid NOT NULL REFERENCES public.nfe_efetivacao_tentativas(id) ON DELETE RESTRICT,
  evidencia_id          uuid NOT NULL REFERENCES public.nfe_efetivacao_tentativas(id) ON DELETE RESTRICT,
  impressao             text NOT NULL CHECK (impressao ~ '^[0-9a-f]{64}$'),
  impressao_versao      integer NOT NULL,
  itens                 jsonb NOT NULL CHECK (jsonb_typeof(itens) = 'array' AND itens <> '[]'::jsonb),
  retomada_encerrada    boolean NOT NULL,
  concluir_sem_desfecho boolean NOT NULL,
  versao                text NOT NULL
);
COMMENT ON TABLE public.nfe_divergencia_aceita IS
  'Aceite do master para NF recebida no Omie diferente do pedido do app. itens = [{nSequencia,pedido,lido,diferencas,inconclusivos}]; lado ausente = null, nunca zero.';
ALTER TABLE public.nfe_divergencia_aceita ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS select_nfe_divergencia_aceita_por_armazem ON public.nfe_divergencia_aceita;
CREATE POLICY select_nfe_divergencia_aceita_por_armazem ON public.nfe_divergencia_aceita
  FOR SELECT TO authenticated USING (public.recebimento_pode_nfe(nfe_recebimento_id));

-- ACL por allowlist: tira tudo de todos (o default ACL de public concede a vários papéis) e devolve só SELECT.
DO $acl$
DECLARE v_papel text;
BEGIN
  REVOKE ALL ON public.nfe_divergencia_aceita FROM PUBLIC;
  FOR v_papel IN SELECT DISTINCT a.grantee::regrole::text FROM pg_catalog.pg_class c, LATERAL aclexplode(c.relacl) a
                  WHERE c.oid = 'public.nfe_divergencia_aceita'::regclass AND a.grantee <> 0 AND a.grantee <> c.relowner LOOP
    EXECUTE 'REVOKE ALL ON public.nfe_divergencia_aceita FROM ' || v_papel;
  END LOOP;
  GRANT SELECT ON public.nfe_divergencia_aceita TO authenticated, service_role;
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'claude_ro') THEN
    GRANT SELECT ON public.nfe_divergencia_aceita TO claude_ro;
  END IF;
END
$acl$;

CREATE OR REPLACE FUNCTION public.nfe_divergencia_aceita_imutavel()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  RAISE EXCEPTION 'aceite de divergência é imutável (%)', TG_OP USING ERRCODE = 'RCB10';
END
$function$;
DROP TRIGGER IF EXISTS trg_nfe_divergencia_aceita_imutavel ON public.nfe_divergencia_aceita;
CREATE TRIGGER trg_nfe_divergencia_aceita_imutavel BEFORE UPDATE OR DELETE ON public.nfe_divergencia_aceita
  FOR EACH ROW EXECUTE FUNCTION public.nfe_divergencia_aceita_imutavel();
DROP TRIGGER IF EXISTS trg_nfe_divergencia_aceita_recusa_truncate ON public.nfe_divergencia_aceita;
CREATE TRIGGER trg_nfe_divergencia_aceita_recusa_truncate BEFORE TRUNCATE ON public.nfe_divergencia_aceita
  FOR EACH STATEMENT EXECUTE FUNCTION public.nfe_efetivacao_recusa_truncate();

-- ── 3. Régua única ──
CREATE OR REPLACE FUNCTION public.nfe_confrontar_itens_recebimento(p_pedido jsonb, p_lido jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
DECLARE
  -- campo do pedido, campo da leitura, tipo ('n' número com tolerância, 'i' identificador, 't' unidade), rótulo
  c_campos constant text[] := ARRAY[
    'nIdProduto|nIdProduto|i|produto', 'nQtdeRecebida|nQtdeRecebida|n|qtd recebida',
    'unidade_estoque|cUnidadeEstoque|t|unidade de estoque', 'unidade_nfe|cUnidadeNfe|t|unidade da NF',
    'quantidade_nfe|nQtdeNFe|n|qtd da NF', 'codigo_local_estoque|codigoLocalEstoque|i|local de estoque'];
  c_eps constant double precision := 1e-9;  -- mesma aritmética da edge: em numeric a borda decidia diferente e prendia a NF
  v_el jsonb; v_ped jsonb := '{}'; v_lid jsonb := '{}';
  v_p jsonb; v_l jsonb; v_seq text; v_campo text; v_c text[];
  v_inc text[] := '{}'; v_dif text[] := '{}'; v_i text[]; v_d text[];
  v_itens jsonb := '[]'; v_integro boolean := true; v_a text; v_b text; v_igual boolean;
BEGIN
  -- Pedido: a intenção é imutável e já validada. Só o que `registrar_intencao_escrita_nfe` recusa (RCB15) é erro;
  -- unidade em branco ele aceita, e aqui é inconclusão.
  IF jsonb_typeof(p_pedido) IS DISTINCT FROM 'array' OR jsonb_array_length(p_pedido) = 0 THEN
    RAISE EXCEPTION 'pedido sem itens' USING ERRCODE = '22023';
  END IF;
  FOR v_el IN SELECT e.el FROM jsonb_array_elements(p_pedido) AS e(el) LOOP
    IF jsonb_typeof(v_el) IS DISTINCT FROM 'object' OR jsonb_typeof(v_el -> 'nSequencia') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'pedido com item malformado' USING ERRCODE = '22023';
    END IF;
    v_seq := trim_scale((v_el ->> 'nSequencia')::numeric)::text;
    IF v_ped ? v_seq OR (v_el ->> 'nSequencia')::numeric < 1 OR v_seq ~ '[.]' THEN
      RAISE EXCEPTION 'pedido com sequência inválida ou repetida: %', v_seq USING ERRCODE = '22023';
    END IF;
    FOREACH v_campo IN ARRAY c_campos LOOP
      v_c := string_to_array(v_campo, '|');
      IF jsonb_typeof(v_el -> v_c[1]) IS DISTINCT FROM (CASE v_c[3] WHEN 't' THEN 'string' ELSE 'number' END) THEN
        RAISE EXCEPTION 'pedido: item % sem % válido', v_seq, v_c[4] USING ERRCODE = '22023';
      END IF;
    END LOOP;
    v_ped := v_ped || jsonb_build_object(v_seq, v_el);
  END LOOP;

  -- Leitura: conjunto íntegro ou nada conta.
  IF jsonb_typeof(p_lido) IS DISTINCT FROM 'array' THEN
    v_integro := false; v_inc := v_inc || 'o Omie não devolveu a lista de itens'::text;
  ELSE
    FOR v_el IN SELECT e.el FROM jsonb_array_elements(p_lido) AS e(el) LOOP
      IF jsonb_typeof(v_el) IS DISTINCT FROM 'object' OR jsonb_typeof(v_el -> 'nSequencia') IS DISTINCT FROM 'number' THEN
        v_integro := false; v_inc := v_inc || 'item do Omie sem sequência válida'::text; CONTINUE;
      END IF;
      v_seq := trim_scale((v_el ->> 'nSequencia')::numeric)::text;
      IF (v_el ->> 'nSequencia')::numeric < 1 OR v_seq ~ '[.]' THEN
        v_integro := false; v_inc := v_inc || 'item do Omie sem sequência válida'::text; CONTINUE;
      END IF;
      IF jsonb_typeof(v_el -> 'cIgnorarItem') IS DISTINCT FROM 'string' OR v_el ->> 'cIgnorarItem' NOT IN ('S', 'N') THEN
        v_integro := false; v_inc := v_inc || format('seq %s: cIgnorarItem ausente', v_seq); CONTINUE;
      END IF;
      CONTINUE WHEN v_el ->> 'cIgnorarItem' = 'S';
      IF v_lid ? v_seq THEN
        v_integro := false; v_inc := v_inc || format('seq %s repetida no Omie', v_seq); CONTINUE;
      END IF;
      v_lid := v_lid || jsonb_build_object(v_seq, v_el);
    END LOOP;
    IF v_integro AND v_lid = '{}'::jsonb THEN
      v_integro := false; v_inc := v_inc || 'o Omie não devolveu itens ativos'::text;
    END IF;
  END IF;
  IF NOT v_integro THEN
    RETURN jsonb_build_object('integro', false, 'diferencas', '[]'::jsonb, 'inconclusivos', to_jsonb(v_inc), 'itens', '[]'::jsonb);
  END IF;

  FOR v_seq IN
    SELECT k FROM (SELECT jsonb_object_keys(v_ped) AS k UNION SELECT jsonb_object_keys(v_lid)) u ORDER BY k::numeric
  LOOP
    v_p := v_ped -> v_seq; v_l := v_lid -> v_seq; v_i := '{}'; v_d := '{}';
    IF v_l IS NULL THEN
      v_d := v_d || format('seq %s: ausente ou ignorado no Omie', v_seq);
    ELSE
      IF v_p IS NULL THEN
        v_d := v_d || format('seq %s: item ativo no Omie fora do pedido do app', v_seq);
      END IF;
      FOREACH v_campo IN ARRAY c_campos LOOP
        v_c := string_to_array(v_campo, '|');
        IF jsonb_typeof(v_l -> v_c[2]) IS DISTINCT FROM (CASE v_c[3] WHEN 't' THEN 'string' ELSE 'number' END)
           OR btrim(v_l ->> v_c[2]) = '' THEN
          v_i := v_i || format('seq %s: %s ausente no Omie', v_seq, v_c[4]);
        ELSIF v_p IS NOT NULL AND btrim(v_p ->> v_c[1]) = '' THEN
          v_i := v_i || format('seq %s: %s em branco no pedido', v_seq, v_c[4]);
        ELSIF v_p IS NOT NULL THEN
          v_a := v_l ->> v_c[2]; v_b := v_p ->> v_c[1];
          v_igual := CASE v_c[3]
            WHEN 't' THEN upper(btrim(v_a)) = upper(btrim(v_b))
            WHEN 'n' THEN abs(v_a::double precision - v_b::double precision) <= c_eps
            ELSE v_a::numeric = v_b::numeric END;
          IF NOT coalesce(v_igual, false) THEN
            v_d := v_d || format('seq %s: %s %s ≠ %s', v_seq, v_c[4], v_a, v_b);
          END IF;
        END IF;
      END LOOP;
      IF jsonb_typeof(v_l -> 'cNaoGerarMovEstoque') IS DISTINCT FROM 'string'
         OR v_l ->> 'cNaoGerarMovEstoque' NOT IN ('S', 'N') THEN
        v_i := v_i || format('seq %s: movimento de estoque ausente no Omie', v_seq);
      ELSIF v_l ->> 'cNaoGerarMovEstoque' = 'S' THEN
        v_d := v_d || format('seq %s: o item não movimentou estoque no Omie', v_seq);
      END IF;
    END IF;
    v_itens := v_itens || jsonb_build_array(jsonb_build_object('nSequencia', v_seq::numeric,
      'pedido', v_p, 'lido', v_l, 'diferencas', to_jsonb(v_d), 'inconclusivos', to_jsonb(v_i)));
    v_dif := v_dif || v_d; v_inc := v_inc || v_i;
  END LOOP;
  RETURN jsonb_build_object('integro', true, 'diferencas', to_jsonb(v_dif), 'inconclusivos', to_jsonb(v_inc), 'itens', v_itens);
END;
$function$;
COMMENT ON FUNCTION public.nfe_confrontar_itens_recebimento(jsonb,jsonb) IS
  'Régua única do recebimento: itens da intenção x itens lidos do Omie. {integro, diferencas, inconclusivos, itens}. Conjunto não íntegro não prova diferença.';

-- ── 4. Aceite ──
CREATE OR REPLACE FUNCTION public.aceitar_divergencia_recebimento_nfe(
  p_nfe_id uuid, p_lock_ts timestamptz, p_epoca bigint, p_execucao_id uuid, p_tentativa integer,
  p_justificativa text, p_impressao text, p_impressao_versao integer, p_lido jsonb,
  p_executado_por uuid, p_versao text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_nfe public.nfe_recebimentos%ROWTYPE;
  v_code text;
  v_ref record;
  v_evid uuid;
  v_conf jsonb;
  v_encerrada boolean;
  v_sem_desfecho boolean;
  v_agora timestamptz;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_epoca IS NULL OR p_execucao_id IS NULL OR p_tentativa IS NULL
     OR p_executado_por IS NULL OR p_versao IS NULL OR p_impressao_versao IS NULL
     OR NOT coalesce(p_impressao ~ '^[0-9a-f]{64}$', false) OR length(btrim(coalesce(p_justificativa, ''))) < 15 THEN
    RAISE EXCEPTION 'nfe, posse, execução, tentativa, autor, versão, impressão e justificativa (>= 15 caracteres) são obrigatórios'
      USING ERRCODE = '22023';
  END IF;
  -- 1. Posse: lock E época, a linha trancada até o COMMIT. Quem envia ao Omie segura este lock.
  SELECT * INTO v_nfe FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts AND n.efetivacao_epoca = p_epoca
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN NULL;
  END IF;
  -- 2. Só master, conferido no banco além do gate da edge.
  IF NOT EXISTS (SELECT 1 FROM public.user_roles u WHERE u.user_id = p_executado_por AND u.role = 'master'::public.app_role) THEN
    RAISE EXCEPTION 'só master aceita divergência de recebimento' USING ERRCODE = 'RCB25';
  END IF;
  -- 3. Status retomável e sem aceite anterior.
  IF v_nfe.divergencia_aceita_em IS NOT NULL
     OR v_nfe.status IS NULL OR v_nfe.status NOT IN ('efetivacao_parcial', 'falha_efetivacao') THEN
    RAISE EXCEPTION 'NF em "%" não recebe aceite de divergência', coalesce(v_nfe.status, '<null>') USING ERRCODE = 'RCB26';
  END IF;
  -- 4. Pedido do app: Concluir mais recente; senão, o último Alterar.
  SELECT t.id, t.detalhe INTO v_ref FROM public.nfe_efetivacao_tentativas t
   WHERE t.nfe_recebimento_id = p_nfe_id AND t.fase = 'intencao'
     AND t.operacao IN ('concluir_recebimento', 'alterar_recebimento')
   ORDER BY (t.operacao = 'concluir_recebimento') DESC, t.created_at DESC, t.id DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'o app não pediu nada nesta NF: reconcilie com "Já recebida no Omie?"' USING ERRCODE = 'RCB27';
  END IF;
  v_encerrada := EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                          WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'retomada_encerrada');
  -- Sem encerramento, a mesma espera dele: cobre a execução que morreu depois de enviar.
  IF NOT v_encerrada AND EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
                                  WHERE t.nfe_recebimento_id = p_nfe_id AND t.fase = 'intencao'
                                    AND t.created_at > clock_timestamp() - interval '30 minutes') THEN
    RAISE EXCEPTION 'o último pedido do app ao Omie tem menos de 30 min: espere' USING ERRCODE = 'RCB27';
  END IF;
  -- 5. Toda intenção é desta conta, recebimento e chave: histórico contraditório não vira aceite.
  SELECT w.code INTO v_code FROM public.warehouses w WHERE w.id = v_nfe.warehouse_id;
  IF EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas t
              WHERE t.nfe_recebimento_id = p_nfe_id AND t.fase = 'intencao'
                AND NOT coalesce(t.detalhe ->> 'conta' = upper(v_code) AND t.detalhe ->> 'chave' = v_nfe.chave_acesso
                                 AND t.detalhe ->> 'nIdReceb' = v_nfe.omie_id_receb::text, false)) THEN
    RAISE EXCEPTION 'o histórico tem pedido de outra conta, recebimento ou chave' USING ERRCODE = 'RCB29';
  END IF;
  -- 6. O Omie foi lido como recebido NESTA execução, com estes números.
  SELECT t.id INTO v_evid FROM public.nfe_efetivacao_tentativas t
   WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'omie_recebida_vista' AND t.sucesso IS TRUE
     AND t.execucao_id = p_execucao_id AND t.epoca = p_epoca AND t.detalhe ->> 'impressao' = p_impressao
   ORDER BY t.created_at DESC, t.id DESC LIMIT 1;
  IF v_evid IS NULL THEN
    RAISE EXCEPTION 'o Omie não foi lido como recebido nesta chamada com estes números' USING ERRCODE = 'RCB28';
  END IF;
  -- 7. Régua única: leitura inconclusiva não vira aceite; sem diferença, é reconciliação.
  v_conf := public.nfe_confrontar_itens_recebimento(v_ref.detalhe -> 'itens', p_lido);
  IF NOT (v_conf ->> 'integro')::boolean OR jsonb_array_length(v_conf -> 'inconclusivos') > 0 THEN
    RAISE EXCEPTION 'leitura do Omie inconclusiva: %', left(v_conf ->> 'inconclusivos', 300) USING ERRCODE = 'RCB29';
  END IF;
  IF jsonb_array_length(v_conf -> 'diferencas') = 0 THEN
    RAISE EXCEPTION 'o Omie bate com o pedido: reconcilie com "Já recebida no Omie?"' USING ERRCODE = 'RCB33';
  END IF;
  v_sem_desfecho := EXISTS (
    SELECT 1 FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao'
       AND NOT EXISTS (SELECT 1 FROM public.nfe_concluir_decisao d WHERE d.intencao_id = t.id AND d.decisao = 'nao_enviado')
       AND NOT EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas r
                        WHERE r.nfe_recebimento_id = p_nfe_id AND r.operacao = 'concluir_recebimento' AND r.fase = 'resultado'
                          AND r.detalhe ->> 'intencao_id' = t.id::text
                          AND (r.sucesso IS TRUE OR r.detalhe ->> 'benigno' = 'true')));
  -- 8. Aceite, estado final e ledger, com um só relógio.
  v_agora := clock_timestamp();
  INSERT INTO public.nfe_divergencia_aceita
    (nfe_recebimento_id, aceito_por, aceito_em, justificativa, execucao_id, epoca, intencao_id, evidencia_id,
     impressao, impressao_versao, itens, retomada_encerrada, concluir_sem_desfecho, versao)
  VALUES
    (p_nfe_id, p_executado_por, v_agora, btrim(p_justificativa), p_execucao_id, p_epoca, v_ref.id, v_evid,
     p_impressao, p_impressao_versao, v_conf -> 'itens', v_encerrada, v_sem_desfecho, p_versao);
  UPDATE public.nfe_recebimentos
     SET status = 'efetivado', efetivado_at = v_agora, divergencia_aceita_em = v_agora, efetivacao_erro = NULL
   WHERE id = p_nfe_id;
  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao, epoca)
  VALUES
    (p_nfe_id, p_tentativa, 'divergencia_aceita', true, 'resultado',
     jsonb_build_object('execucao', p_execucao_id::text, 'epoca', p_epoca, 'impressao', p_impressao,
                        'impressao_versao', p_impressao_versao, 'lido', p_lido, 'diferencas', v_conf -> 'diferencas'),
     p_execucao_id, p_executado_por, p_versao, p_epoca);
  RETURN jsonb_build_object('status', 'efetivado', 'aceito_em', v_agora, 'diferencas', v_conf -> 'diferencas',
                            'concluir_sem_desfecho', v_sem_desfecho);
END;
$function$;
COMMENT ON FUNCTION public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text) IS
  'Aceite de divergência com registro (só master). Grava nfe_divergencia_aceita, efetivado e divergencia_aceita no ledger numa transação. NULL = posse perdida.';

-- ── 5. Funções recriadas a partir do corpo vivo da prod (2026-12-22) ──
CREATE OR REPLACE FUNCTION public.nfe_efetivacao_guarda_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  c_uuid constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_int record;
  v_pend record;
BEGIN
  IF current_user = 'postgres' THEN
    RETURN NEW;
  END IF;
  IF NEW.fase = 'intencao' THEN
    RAISE EXCEPTION 'intenção de escrita só pela RPC registrar_intencao_escrita_nfe' USING ERRCODE = 'RCB05';
  END IF;
  IF NEW.operacao = 'retomada_encerrada' THEN
    RAISE EXCEPTION 'encerramento da retomada só pela RPC do dono' USING ERRCODE = 'RCB05';
  END IF;
  -- Aceite de divergência: só a RPC grava; e NF aceita nunca ganha confirmação que bateu.
  IF NEW.operacao = 'divergencia_aceita' THEN
    RAISE EXCEPTION 'aceite de divergência só pela RPC aceitar_divergencia_recebimento_nfe' USING ERRCODE = 'RCB05';
  END IF;
  IF NEW.operacao = 'reconciliado' AND NEW.sucesso IS TRUE
     AND EXISTS (SELECT 1 FROM public.nfe_recebimentos n
                  WHERE n.id = NEW.nfe_recebimento_id AND n.divergencia_aceita_em IS NOT NULL) THEN
    RAISE EXCEPTION 'NF com divergência aceita não é confirmação que bateu' USING ERRCODE = 'RCB33';
  END IF;
  IF NEW.operacao IN ('consulta_pendente', 'consulta_resolvida')
     AND NOT coalesce(NEW.execucao_id IS NOT NULL AND NEW.detalhe ->> 'execucao' = NEW.execucao_id::text, false) THEN
    RAISE EXCEPTION '% sem a execução na coluna e no detalhe', NEW.operacao USING ERRCODE = 'RCB05';
  END IF;
  IF NEW.operacao = 'consulta_resolvida' THEN
    SELECT t.epoca INTO v_pend FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = NEW.nfe_recebimento_id AND t.operacao = 'consulta_pendente'
       AND t.execucao_id = NEW.execucao_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'consulta_resolvida sem a pendência da mesma execução' USING ERRCODE = 'RCB05';
    END IF;
    IF v_pend.epoca IS NOT NULL AND NEW.epoca IS DISTINCT FROM v_pend.epoca THEN
      RAISE EXCEPTION 'consulta_resolvida de outra época que a pendência' USING ERRCODE = 'RCB05';
    END IF;
  END IF;
  IF NEW.operacao = 'concluir_recebimento' THEN
    -- Só a RPC de não envio produz a prova; o transporte que não enviou grava nao_enviado_transporte.
    IF NEW.detalhe ?| ARRAY['nao_enviado', 'decisao'] THEN
      RAISE EXCEPTION 'prova de não envio do Concluir só pela RPC' USING ERRCODE = 'RCB05';
    END IF;
    IF NOT coalesce(NEW.detalhe ->> 'intencao_id' ~ c_uuid, false) THEN
      RAISE EXCEPTION 'resultado de Concluir sem o vínculo com a intenção' USING ERRCODE = 'RCB05';
    END IF;
    SELECT t.execucao_id, t.epoca INTO v_int FROM public.nfe_efetivacao_tentativas t
     WHERE t.id = (NEW.detalhe ->> 'intencao_id')::uuid
       AND t.nfe_recebimento_id = NEW.nfe_recebimento_id
       AND t.operacao = 'concluir_recebimento' AND t.fase = 'intencao';
    IF NOT FOUND OR v_int.execucao_id IS DISTINCT FROM NEW.execucao_id OR v_int.epoca IS DISTINCT FROM NEW.epoca THEN
      RAISE EXCEPTION 'resultado de Concluir não corresponde à intenção desta NF, execução e época' USING ERRCODE = 'RCB05';
    END IF;
  END IF;
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION public.nfe_efetivacao_guarda_intencao()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  c_imutaveis constant text[] := ARRAY['concluir_recebimento', 'omie_recebida_vista', 'reconciliado',
    'leitura_regressiva', 'consulta_pendente', 'consulta_resolvida', 'retomada_encerrada',
    'divergencia_aceita'];
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.fase = 'intencao' OR OLD.operacao = ANY (c_imutaveis) THEN
      -- Cascata: a NF já saiu (só sai sem intenção — REC26) e leva o seu ledger.
      IF NOT EXISTS (SELECT 1 FROM public.nfe_recebimentos n WHERE n.id = OLD.nfe_recebimento_id) THEN
        RETURN OLD;
      END IF;
      RAISE EXCEPTION 'linha % (%) do ledger e imutavel', OLD.id, OLD.operacao USING ERRCODE = 'REC27';
    END IF;
    RETURN OLD;
  END IF;
  IF OLD.fase = 'intencao' OR NEW.fase = 'intencao'
     OR OLD.operacao = ANY (c_imutaveis) OR NEW.operacao = ANY (c_imutaveis) THEN
    RAISE EXCEPTION 'linha % (%) do ledger e imutavel', OLD.id, OLD.operacao USING ERRCODE = 'REC27';
  END IF;
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION public.ler_estado_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamp with time zone, p_execucao_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_nfe jsonb;
  v_hist jsonb;
  v_total integer;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL OR p_execucao_id IS NULL THEN
    RAISE EXCEPTION 'nfe, lock e execução são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- Posse: só quem tem o lock lê o estado para decidir.
  SELECT jsonb_build_object(
           'id', n.id,
           'numero_nfe', n.numero_nfe,
           'status', n.status,
           'omie_id_receb', n.omie_id_receb,
           'chave_acesso', n.chave_acesso,
           'efetivacao_tentativas', n.efetivacao_tentativas,
           'alterar_recebimento_ok', n.alterar_recebimento_ok,
           'alterar_etapa_ok', n.alterar_etapa_ok,
           'concluir_recebimento_ok', n.concluir_recebimento_ok,
           'efetivacao_erro', n.efetivacao_erro,
           'armazem', w.code)
    INTO v_nfe
    FROM public.nfe_recebimentos n
    LEFT JOIN public.warehouses w ON w.id = n.warehouse_id
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts;
  IF v_nfe IS NULL THEN
    RAISE EXCEPTION 'lock da NF não é desta execução' USING ERRCODE = 'RCB01';
  END IF;
  -- Testemunha de leitura atual (a mesma do B): a pendência desta execução já está gravada.
  IF NOT EXISTS (
    SELECT 1 FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao = 'consulta_pendente'
       AND t.detalhe->>'execucao' = p_execucao_id::text
  ) THEN
    RAISE EXCEPTION 'a pendência desta execução não está no ledger' USING ERRCODE = 'RCB02';
  END IF;
  -- Conjunto: escrita, evidência e pendência; sem os pares pendente/resolvida da MESMA execução.
  WITH resolvidas AS (
    SELECT DISTINCT t.detalhe->>'execucao' AS execucao
      FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao = 'consulta_resolvida'
       -- Só UUID VÁLIDO (minúsculo, como a edge grava) pareia — comparação exata (Codex código C1 2ª P1.1).
       AND t.detalhe->>'execucao' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  ), pendentes AS (
    SELECT DISTINCT t.detalhe->>'execucao' AS execucao
      FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao = 'consulta_pendente'
       -- Só UUID VÁLIDO (minúsculo, como a edge grava) pareia — comparação exata (Codex código C1 2ª P1.1).
       AND t.detalhe->>'execucao' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  ), pares AS (
    SELECT r.execucao FROM resolvidas r JOIN pendentes p USING (execucao)
     WHERE r.execucao IS DISTINCT FROM p_execucao_id::text
  ), conjunto AS (
    SELECT t.id, t.operacao, t.fase, t.sucesso, t.detalhe, t.created_at
      FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id
       AND t.operacao IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento', 'reconciliado',
                          'omie_recebida_vista', 'consulta_pendente', 'consulta_resolvida',
                          -- Recebimento 1.5-C2b-i: o encerramento manual da retomada (§7) entra no estado.
                          'retomada_encerrada',
                          -- O aceite de divergência leva o recebido aceito, para a edge comparar depois.
                          'divergencia_aceita')
       -- NOT EXISTS (não NOT IN): pendência sem execução legível FICA no conjunto (trava a edge).
       AND NOT (t.operacao IN ('consulta_pendente', 'consulta_resolvida')
                AND EXISTS (SELECT 1 FROM pares pr WHERE pr.execucao = t.detalhe->>'execucao'))
  )
  SELECT count(*)::integer,
         coalesce(jsonb_agg(jsonb_build_object(
           'id', c.id, 'operacao', c.operacao, 'fase', c.fase, 'sucesso', c.sucesso,
           'detalhe', c.detalhe, 'created_at', c.created_at)
           ORDER BY c.created_at DESC, c.id DESC), '[]'::jsonb)
    INTO v_total, v_hist
    FROM conjunto c;
  IF v_total >= 1000 THEN
    RAISE EXCEPTION 'histórico da NF acima do teto (% linhas)', v_total USING ERRCODE = 'RCB03';
  END IF;
  RETURN jsonb_build_object('nfe', v_nfe, 'historico', v_hist, 'total', v_total);
END;
$function$;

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

  -- Aceite de divergência: a marca só muda pela RPC (roda como o dono), e a NF aceita não sai do estado final.
  IF (TG_OP = 'INSERT' AND NEW.divergencia_aceita_em IS NOT NULL)
     OR (TG_OP = 'UPDATE' AND NEW.divergencia_aceita_em IS DISTINCT FROM OLD.divergencia_aceita_em)
     OR (TG_OP = 'UPDATE' AND OLD.divergencia_aceita_em IS NOT NULL
         AND (NEW.status IS DISTINCT FROM OLD.status OR NEW.efetivado_at IS DISTINCT FROM OLD.efetivado_at)) THEN
    RAISE EXCEPTION 'divergencia aceita: a marca e o estado final so mudam pela RPC do aceite'
      USING ERRCODE = 'REC25';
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

-- ── 6. EXECUTE por allowlist ──
DO $acl$
DECLARE r record; v_papel text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text)', true),
      ('public.nfe_confrontar_itens_recebimento(jsonb,jsonb)', false),
      ('public.nfe_divergencia_aceita_imutavel()', false)
    ) AS t(assinatura, service_role)
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', r.assinatura);
    FOR v_papel IN SELECT DISTINCT a.grantee::regrole::text FROM pg_catalog.pg_proc p, LATERAL aclexplode(p.proacl) a
                    WHERE p.oid = to_regprocedure(r.assinatura) AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', r.assinatura, v_papel);
    END LOOP;
    IF r.service_role THEN EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', r.assinatura); END IF;
  END LOOP;
END
$acl$;

DO $pos$
DECLARE r record; v_fora text; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('public.nfe_efetivacao_guarda_insert()', '7c1ea6a5a930a1166e59aa8d687efb1d'),
      ('public.nfe_efetivacao_guarda_intencao()', '7cf9de6ad15f14445af3be2e063c0241'),
      ('public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', 'a1fe1059feea29a21ce92cbabea47dad'),
      ('public.nfe_conferencia_guarda_nf()', '93127706710d65fc83ec8d205bfe6dad'),
      ('public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text)', 'fe3bdcce53f83c9f349af3fe4c5f3d4a'),
      ('public.nfe_confrontar_itens_recebimento(jsonb,jsonb)', 'bd2cc111444a11e449c40501bec2eceb')
    ) AS t(assinatura, md5)
  LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assinatura);
    IF v_md5 IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'POS FALHOU: corpo de % é %, esperado %', r.assinatura, coalesce(v_md5, 'ausente'), r.md5;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute WHERE attrelid = 'public.nfe_recebimentos'::regclass
                    AND attname = 'divergencia_aceita_em' AND atttypid = 'timestamptz'::regtype AND NOT attisdropped) THEN
    RAISE EXCEPTION 'POS FALHOU: nfe_recebimentos.divergencia_aceita_em ausente';
  END IF;
  IF (SELECT relrowsecurity FROM pg_catalog.pg_class WHERE oid = 'public.nfe_divergencia_aceita'::regclass) IS DISTINCT FROM true
     OR (SELECT count(*) FROM pg_catalog.pg_policy WHERE polrelid = 'public.nfe_divergencia_aceita'::regclass) IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'POS FALHOU: RLS ou policy de nfe_divergencia_aceita';
  END IF;
  -- A RPC grava no ledger, e a guarda do ledger só aceita a linha se o dono dela for `postgres` (RCB05).
  IF (SELECT pg_get_userbyid(p.proowner) FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(
        'public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text)')) IS DISTINCT FROM 'postgres' THEN
    RAISE EXCEPTION 'POS FALHOU: a RPC do aceite não é do postgres, e todo aceite seria recusado pela guarda do ledger';
  END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgrelid = 'public.nfe_divergencia_aceita'::regclass
         AND NOT tgisinternal AND tgenabled = 'O') IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'POS FALHOU: triggers de imutabilidade do aceite';
  END IF;
  -- Tabela: só SELECT, só para a allowlist.
  SELECT string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END || '=' || a.privilege_type, ',')
    INTO v_fora
    FROM pg_catalog.pg_class c, LATERAL aclexplode(c.relacl) a
   WHERE c.oid = 'public.nfe_divergencia_aceita'::regclass AND a.grantee <> c.relowner
     AND NOT (a.privilege_type = 'SELECT' AND a.grantee <> 0
              AND a.grantee::regrole::text IN ('authenticated', 'service_role', 'claude_ro'));
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: privilégio fora da allowlist em nfe_divergencia_aceita: %', v_fora;
  END IF;
  IF NOT has_table_privilege('authenticated', 'public.nfe_divergencia_aceita', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.nfe_divergencia_aceita', 'SELECT') THEN
    RAISE EXCEPTION 'POS FALHOU: authenticated ou service_role sem leitura do aceite';
  END IF;
  -- Funções novas: EXECUTE só do dono e, na RPC, de service_role.
  SELECT string_agg(p.proname || '→' || CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END, ',')
    INTO v_fora
    FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
   WHERE p.oid IN (to_regprocedure('public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text)'),
                   to_regprocedure('public.nfe_confrontar_itens_recebimento(jsonb,jsonb)'),
                   to_regprocedure('public.nfe_divergencia_aceita_imutavel()'))
     AND a.grantee <> p.proowner
     AND NOT (p.proname = 'aceitar_divergencia_recebimento_nfe' AND a.grantee = 'service_role'::regrole);
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: EXECUTE fora da allowlist: %', v_fora;
  END IF;
  IF NOT has_function_privilege('service_role', 'public.aceitar_divergencia_recebimento_nfe(uuid,timestamptz,bigint,uuid,integer,text,text,integer,jsonb,uuid,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.ler_estado_efetivacao_nfe(uuid,timestamptz,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: service_role sem EXECUTE no aceite ou na leitura do estado';
  END IF;
  RAISE NOTICE 'aceite de divergência: marca, registro, régua, RPC, guardas e ACL ok';
END
$pos$;
