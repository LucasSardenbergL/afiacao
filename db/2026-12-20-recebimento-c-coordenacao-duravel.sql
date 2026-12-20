-- ============================================================
-- Recebimento · PR C do piloto de escrita no Omie (OB) — coordenação DURÁVEL entre execuções, no banco
-- Histórico: docs/historico/recebimento-c-coordenacao-duravel.md
-- Money-path (estoque/fiscal). A escrita no Omie continua DESLIGADA (ARMAZENS_COM_ESCRITA vazia na edge);
-- ligar é o PR D. Decisão do founder: coordenação entre execuções vai para SQL transacional; a edge só
-- chama as RPCs.
--
--   1. ÉPOCA = fencing token da efetivação: reservar_efetivacao_nfe toma o lock E sobe a época numa só
--      instrução, e devolve a época; toda intenção exige a época da reserva (uma execução cujo lock venceu e
--      foi retomado por outra tem época velha e não grava — também quando os dois lockTs empatam no mesmo
--      milissegundo, Codex 1.5-B 7ª rodada). Trigger: a época só sobe de 1 em 1 e só pela porta da reserva.
--      Intenção sem época/execução é impossível na tabela (CHECK).
--   2. registrar_intencao_escrita_nfe — numa transação, com a NF trancada: posse do lock + época + usuário com
--      vínculo ao armazém da NF + status que escreve + identidade (conta, recebimento, chave; recebimento sem
--      gêmeo) + conjunto INTEGRAL de itens conferidos com a quantidade enviada + conversão revalidada (tabela de
--      regras trancada em SHARE: publicação/suspensão esperam o commit) + Concluir vinculado ao último Alterar
--      + trégua do método no Omie + INSERT da intenção + (Concluir) estado durável "aguardando confirmação".
--      A RPC antiga (registrar_intencao_efetivacao_nfe) passa a RECUSAR.
--   3. REDUNDANT coordenado: omie_chamada_tregua (conta, método) com reserva por execução.
--   4. Estado durável: aguardando_confirmacao_desde (escrito só pela RPC de intenção; limpo por trigger quando a
--      NF vira efetivado) + cron que pede `reconciliar` com backoff e sem empurrar a NF para o teto de 1.000
--      linhas do histórico da edge.
--
-- FORA (Codex desenho PR C, P0): a reabertura de época para um 2º Concluir. O índice uq_nfe_concluir_intencao
-- (UM Concluir por NF na vida inteira) fica de pé; a prova de "não enviado" ainda nasce de texto do transporte.
-- Aplicação: `bun run db:aplicar db/2026-12-20-recebimento-c-coordenacao-duravel.sql`
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── 0. TRAVA → PRE ───────────────────────────────────────────────────
DO $trava$
BEGIN
  IF to_regprocedure('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)') IS NOT NULL THEN
    ALTER FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) VOLATILE;
  END IF;
END
$trava$;
LOCK TABLE public.nfe_efetivacao_tentativas IN SHARE ROW EXCLUSIVE MODE;

DO $pre$
DECLARE
  v_vivo text;
  r record;
BEGIN
  -- A RPC antiga: o corpo revisado do 1.5 (psql-ro 2026-12-20) ou a recusa deste arquivo.
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('38a82f07a1692a379009cf037367e08b', '08fcfd3213d0faf79afec7cfd7039331') THEN
    RAISE EXCEPTION 'PRE FALHOU: registrar_intencao_efetivacao_nfe vivo (md5 %) não é o do 1.5 nem a recusa deste arquivo', coalesce(v_vivo, '<ausente>');
  END IF;
  -- O claim e o decisor de conversão que este arquivo espelha/chama — os corpos revisados.
  FOR r IN SELECT x.assin, x.md5 FROM (VALUES
      ('public.claim_nfe_efetivacao_lock(uuid,timestamptz,timestamptz)', '61e8f0f84683720be85eee6d379a55d4'),
      ('public.recebimento_resolver_conversao(text,bigint,text,numeric,date,jsonb)', 'c36570d601eee032fb61c6854ad8b296'),
      ('public.recebimento_pode_armazem(uuid)', '08492a8fc690e81926f86d845f462dcf')) x(assin, md5) LOOP
    SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assin);
    IF v_vivo IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'PRE FALHOU: % vivo (md5 %) não é o revisado', r.assin, coalesce(v_vivo, '<ausente>');
    END IF;
  END LOOP;
  -- As funções novas: ausentes (1ª aplicação) ou já estas (re-aplicação).
  FOR r IN SELECT x.assin, x.md5 FROM (VALUES
      ('public.registrar_intencao_escrita_nfe(uuid,timestamptz,integer,integer,text,jsonb,uuid,uuid,text)', '113f420ea94e2bc03d7e9dc7e2b67d78'),
      ('public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)', '25a0629c181cad99d23abaf532194aa0'),
      ('public.omie_tregua_reservar(text,text,uuid)', '644678686d7a68028b73f3925217220a'),
      ('public.omie_tregua_liberar(text,text,uuid)', '1c6f29f63561ba69b97f7ce8c1a09016'),
      ('public.recebimento_pode_nfe_usuario(uuid,uuid)', 'dca9afa4fabe4917b6263e6987f5d8d3'),
      ('public.nfe_recebimentos_epoca_guarda()', 'c43eeafda2215d73d28becf29f95d114'),
      ('private.recebimento_confirmacao_job()', '8cf4bbd1cda04b2b899d53f56c1fe93f')) x(assin, md5) LOOP
    IF to_regnamespace(split_part(r.assin, '.', 1)) IS NOT NULL THEN
      SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assin);
      IF v_vivo IS NOT NULL AND v_vivo IS DISTINCT FROM r.md5 THEN
        RAISE EXCEPTION 'PRE FALHOU: % já existe com outro corpo (md5 %)', r.assin, v_vivo;
      END IF;
    END IF;
  END LOOP;
  IF to_regclass('public.nfe_recebimentos') IS NULL OR to_regclass('public.nfe_efetivacao_tentativas') IS NULL
     OR to_regclass('public.nfe_recebimento_itens') IS NULL OR to_regclass('public.produto_conversao_fornecedor') IS NULL
     OR to_regclass('public.warehouses') IS NULL OR to_regclass('public.recebimento_staff_armazens') IS NULL
     OR to_regclass('public.uq_nfe_concluir_intencao') IS NULL OR to_regnamespace('private') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: tabela/índice/esquema do recebimento ausente';
  END IF;
  -- Intenção sem época seria órfã do fencing (e o CHECK abaixo não validaria): só vale com o ledger sem intenção
  -- anterior a este arquivo (prod 2026-12-20: 0 intenções). Na re-aplicação a coluna já existe e o CHECK já vale.
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                    AND table_name = 'nfe_efetivacao_tentativas' AND column_name = 'epoca')
     AND EXISTS (SELECT 1 FROM public.nfe_efetivacao_tentativas WHERE fase = 'intencao') THEN
    RAISE EXCEPTION 'PRE FALHOU: já há intenção de escrita no ledger sem época — a época teria de ser derivada dela';
  END IF;
END
$pre$;

-- ── 1. Colunas e CHECK ───────────────────────────────────────────────
ALTER TABLE public.nfe_recebimentos
  ADD COLUMN IF NOT EXISTS efetivacao_epoca integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS aguardando_confirmacao_desde timestamptz,
  ADD COLUMN IF NOT EXISTS confirmacao_proxima_em timestamptz,
  ADD COLUMN IF NOT EXISTS confirmacao_verificacoes integer NOT NULL DEFAULT 0;
ALTER TABLE public.nfe_efetivacao_tentativas ADD COLUMN IF NOT EXISTS epoca integer;
DO $ck$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'nfe_recebimentos_efetivacao_epoca_check'
                    AND conrelid = 'public.nfe_recebimentos'::regclass) THEN
    ALTER TABLE public.nfe_recebimentos ADD CONSTRAINT nfe_recebimentos_efetivacao_epoca_check CHECK (efetivacao_epoca >= 0);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'nfe_efetivacao_tentativas_intencao_epoca_check'
                    AND conrelid = 'public.nfe_efetivacao_tentativas'::regclass) THEN
    ALTER TABLE public.nfe_efetivacao_tentativas ADD CONSTRAINT nfe_efetivacao_tentativas_intencao_epoca_check
      CHECK (fase <> 'intencao' OR (epoca IS NOT NULL AND epoca >= 1 AND execucao_id IS NOT NULL));
  END IF;
END
$ck$;
COMMENT ON COLUMN public.nfe_recebimentos.efetivacao_epoca IS
  'PR C: fencing token da efetivação. Sobe de 1 em 1 a cada reservar_efetivacao_nfe; toda intenção de escrita exige a época da reserva.';
COMMENT ON COLUMN public.nfe_recebimentos.aguardando_confirmacao_desde IS
  'PR C: Concluir pedido ao Omie e ainda não confirmado. Escrito SÓ por registrar_intencao_escrita_nfe; limpo quando a NF vira efetivado (trigger).';
COMMENT ON COLUMN public.nfe_recebimentos.confirmacao_proxima_em IS
  'PR C: quando o cron de confirmação pode pedir reconciliar de novo (backoff). Escrito pela RPC de intenção (início) e pelo job.';

-- ── 2. Trégua do Omie por (conta, método) ────────────────────────────
CREATE TABLE IF NOT EXISTS public.omie_chamada_tregua (
  conta text NOT NULL,
  metodo text NOT NULL,
  execucao_id uuid NOT NULL,
  livre_em timestamptz NOT NULL,
  atualizado_em timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (conta, metodo)
);
ALTER TABLE public.omie_chamada_tregua ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.omie_chamada_tregua FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.omie_chamada_tregua TO service_role;
COMMENT ON TABLE public.omie_chamada_tregua IS
  'PR C: a trava anti-redundância do Omie (~60s por método+conta) coordenada entre execuções da edge omie-nfe-recebimento. Só as RPCs escrevem.';

-- 0 = reservado; >0 = ms até a outra execução liberar. Provisório de 201 s (140 s de teto da chamada + 61 s de
-- trégua) até a dona liberar — se a edge morrer, a conta destrava sozinha.
CREATE OR REPLACE FUNCTION public.omie_tregua_reservar(p_conta text, p_metodo text, p_execucao_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_conta text := upper(btrim(p_conta));
  v_livre timestamptz;
BEGIN
  IF v_conta IS NULL OR v_conta = '' OR p_execucao_id IS NULL
     OR p_metodo IS NULL OR p_metodo NOT IN ('ConsultarRecebimento', 'AlterarRecebimento', 'AlterarEtapaRecebimento', 'ConcluirRecebimento') THEN
    RAISE EXCEPTION 'trégua: conta, método do recebimento e execução são obrigatórios' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.omie_chamada_tregua AS t (conta, metodo, execucao_id, livre_em, atualizado_em)
  VALUES (v_conta, p_metodo, p_execucao_id, clock_timestamp() + interval '201 seconds', clock_timestamp())
  ON CONFLICT (conta, metodo) DO UPDATE
     SET execucao_id = EXCLUDED.execucao_id, livre_em = EXCLUDED.livre_em, atualizado_em = EXCLUDED.atualizado_em
   WHERE t.execucao_id = EXCLUDED.execucao_id OR t.livre_em <= clock_timestamp();
  IF FOUND THEN
    RETURN 0;
  END IF;
  SELECT t.livre_em INTO v_livre FROM public.omie_chamada_tregua t WHERE t.conta = v_conta AND t.metodo = p_metodo;
  RETURN greatest(1, ceil(extract(epoch FROM (v_livre - clock_timestamp())) * 1000))::integer;
END;
$function$;

CREATE OR REPLACE FUNCTION public.omie_tregua_liberar(p_conta text, p_metodo text, p_execucao_id uuid)
 RETURNS boolean
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.omie_chamada_tregua t
     SET livre_em = clock_timestamp() + interval '61 seconds', atualizado_em = clock_timestamp()
   WHERE t.conta = upper(btrim(p_conta)) AND t.metodo = p_metodo AND t.execucao_id = p_execucao_id
  RETURNING true;
$function$;

-- ── 3. Reserva da efetivação: lock + época numa instrução ────────────
-- As MESMAS condições do claim_nfe_efetivacao_lock (md5 61e8f0f8…, 1.5): TTL único de 10 min, token a ±60 s do
-- relógio do banco, NF não descartada. Devolve a época nova; NULL = não tomou.
CREATE OR REPLACE FUNCTION public.reservar_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamptz, p_cutoff timestamptz)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_epoca integer;
BEGIN
  PERFORM set_config('recebimento.epoca_porta', coalesce(p_nfe_id::text, ''), true);
  UPDATE public.nfe_recebimentos AS n
     SET efetivacao_lock_at = p_lock_ts, efetivacao_epoca = n.efetivacao_epoca + 1
   WHERE n.id = p_nfe_id
     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.efetivacao_epoca INTO v_epoca;
  PERFORM set_config('recebimento.epoca_porta', '', true);
  RETURN v_epoca;
END;
$function$;

-- ── 4. Vínculo do USUÁRIO com o armazém da NF (espelho de recebimento_pode_armazem por parâmetro) ──
CREATE OR REPLACE FUNCTION public.recebimento_pode_nfe_usuario(p_user uuid, p_nfe_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT p_user IS NOT NULL AND EXISTS (SELECT 1 FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id) AND (
    public.has_role(p_user, 'master'::public.app_role)
    OR (public.has_role(p_user, 'employee'::public.app_role)
        AND EXISTS (SELECT 1 FROM public.nfe_recebimentos n
                      JOIN public.recebimento_staff_armazens v ON v.warehouse_id = n.warehouse_id
                     WHERE n.id = p_nfe_id AND v.user_id = p_user)))
$function$;

-- ── 5. Intenção de escrita: tudo numa transação ──────────────────────
CREATE OR REPLACE FUNCTION public.registrar_intencao_escrita_nfe(
  p_nfe_id uuid,
  p_lock_ts timestamptz,
  p_epoca integer,
  p_tentativa integer,
  p_operacao text,
  p_detalhe jsonb,
  p_execucao_id uuid,
  p_executado_por uuid,
  p_versao text
)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
  v_nfe public.nfe_recebimentos%ROWTYPE;
  v_conta text;
  v_cnpj text;
  v_metodo text;
  v_espera integer;
  v_item public.nfe_recebimento_itens%ROWTYPE;
  v_dec record;
  v_e jsonb;
  v_seq integer;
  v_seqs integer[] := ARRAY[]::integer[];
  v_qtd_itens integer;
  v_alterar jsonb;
  v_recusa text;
BEGIN
  IF p_operacao IS NULL OR p_operacao NOT IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento') THEN
    RAISE EXCEPTION 'operação de escrita desconhecida: %', coalesce(p_operacao, '<null>') USING ERRCODE = '22023';
  END IF;
  IF p_detalhe IS NULL OR jsonb_typeof(p_detalhe) <> 'object' THEN
    RAISE EXCEPTION 'intenção sem detalhe (objeto) — o ledger é a prova do que foi pedido' USING ERRCODE = '22023';
  END IF;
  IF p_lock_ts IS NULL OR p_tentativa IS NULL OR p_epoca IS NULL OR p_execucao_id IS NULL THEN
    RAISE EXCEPTION 'lock, época, tentativa e execução são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- O cron (sem usuário) NUNCA escreve no Omie.
  IF p_executado_por IS NULL THEN
    RAISE EXCEPTION 'escrita no Omie exige o usuário que a pede' USING ERRCODE = '22023';
  END IF;
  IF p_operacao IN ('alterar_recebimento', 'concluir_recebimento')
     AND (jsonb_typeof(p_detalhe -> 'itens') IS DISTINCT FROM 'array' OR jsonb_array_length(p_detalhe -> 'itens') = 0) THEN
    RAISE EXCEPTION '% sem itens pretendidos no detalhe — a conversão não teria o que revalidar', p_operacao USING ERRCODE = '22023';
  END IF;
  v_metodo := CASE p_operacao WHEN 'alterar_recebimento' THEN 'AlterarRecebimento'
                              WHEN 'alterar_etapa' THEN 'AlterarEtapaRecebimento'
                              ELSE 'ConcluirRecebimento' END;

  -- Posse: a NF trancada até o fim da transação; folga de 3 min até o TTL de 10 (o relógio lido DEPOIS da trava).
  SELECT n.* INTO v_nfe FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts
   FOR UPDATE;
  IF NOT FOUND OR p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'lock');
  END IF;
  -- Fencing: a época da MINHA reserva. Outra reserva depois da minha (mesmo com lockTs igual) = não sou eu.
  IF v_nfe.efetivacao_epoca IS DISTINCT FROM p_epoca THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'epoca');
  END IF;
  IF public.recebimento_pode_nfe_usuario(p_executado_por, p_nfe_id) IS NOT TRUE THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'armazem');
  END IF;
  IF v_nfe.status IS NULL OR v_nfe.status NOT IN ('conferido', 'falha_efetivacao', 'efetivacao_parcial') THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'status');
  END IF;
  SELECT upper(btrim(w.code)) INTO v_conta FROM public.warehouses w WHERE w.id = v_nfe.warehouse_id;
  -- Identidade: o que vai ao Omie é desta NF, e nenhuma outra NF viva aponta para o mesmo recebimento.
  IF v_conta IS NULL OR v_conta = '' OR v_nfe.omie_id_receb IS NULL OR v_nfe.chave_acesso IS NULL
     OR (p_detalhe ->> 'conta') IS DISTINCT FROM v_conta
     OR (p_detalhe ->> 'nIdReceb') IS DISTINCT FROM v_nfe.omie_id_receb::text
     OR (p_detalhe ->> 'chave') IS DISTINCT FROM v_nfe.chave_acesso::text
     OR EXISTS (SELECT 1 FROM public.nfe_recebimentos o
                 WHERE o.id <> p_nfe_id AND o.omie_id_receb = v_nfe.omie_id_receb
                   AND o.warehouse_id IS NOT DISTINCT FROM v_nfe.warehouse_id AND o.status IS DISTINCT FROM 'descartado') THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'identidade');
  END IF;

  IF p_operacao IN ('alterar_recebimento', 'concluir_recebimento') THEN
    -- Publicação e suspensão de regra (INSERT na tabela append-only) esperam o commit desta intenção. O decisor
    -- roda em comando POSTERIOR à trava (READ COMMITTED: snapshot novo — enxerga o que commitou antes dela).
    LOCK TABLE public.produto_conversao_fornecedor IN SHARE MODE;
    v_cnpj := nullif(regexp_replace(coalesce(v_nfe.cnpj_emitente, ''), '[^0-9]', '', 'g'), '');
    FOR v_e IN SELECT x FROM jsonb_array_elements(p_detalhe -> 'itens') AS x LOOP
      v_recusa := NULL;
      IF jsonb_typeof(v_e -> 'nSequencia') IS DISTINCT FROM 'number' OR jsonb_typeof(v_e -> 'nQtdeRecebida') IS DISTINCT FROM 'number' THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'itens', 'erro', 'item pretendido sem nSequencia/nQtdeRecebida numéricos');
      END IF;
      v_seq := (v_e ->> 'nSequencia')::integer;
      IF v_seq = ANY (v_seqs) THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'itens', 'erro', format('seq %s repetida', v_seq));
      END IF;
      v_seqs := v_seqs || v_seq;
      SELECT i.* INTO v_item FROM public.nfe_recebimento_itens i WHERE i.nfe_recebimento_id = p_nfe_id AND i.sequencia = v_seq;
      IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'itens', 'erro', format('seq %s não existe na NF', v_seq));
      END IF;
      -- O pretendido é o item gravado e conferido: produto, unidade, status de conversão e quantidade enviada =
      -- conferida = esperada (a conferência congelada do PR A é relida AQUI, na mesma transação).
      IF (v_e ->> 'nIdProduto') IS DISTINCT FROM v_item.produto_omie_id::text
         OR upper(btrim(coalesce(v_e ->> 'unidade_estoque', ''))) IS DISTINCT FROM upper(btrim(coalesce(v_item.unidade_estoque, '')))
         OR (v_e ->> 'conversao_status') IS DISTINCT FROM v_item.conversao_status
         OR v_item.status_item IS DISTINCT FROM 'conferido'
         OR v_item.quantidade_esperada IS NULL OR v_item.quantidade_esperada <= 0
         OR v_item.quantidade_conferida IS DISTINCT FROM v_item.quantidade_esperada
         OR (v_e ->> 'nQtdeRecebida')::numeric IS DISTINCT FROM v_item.quantidade_esperada::numeric THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'itens', 'erro', format('seq %s: o pretendido não é o item gravado e conferido', v_seq));
      END IF;
      IF jsonb_typeof(v_item.conversao_evidencia -> 'omie') IS DISTINCT FROM 'object' THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'conversao', 'erro', format('seq %s: sem a evidência da decisão de conversão', v_seq));
      END IF;
      SELECT count(*) OVER () AS n, r.* INTO v_dec
        FROM public.recebimento_resolver_conversao(v_conta, v_item.produto_omie_id, v_cnpj, v_item.quantidade_nfe,
                                                   v_nfe.data_emissao, v_item.conversao_evidencia -> 'omie') r;
      IF NOT FOUND OR v_dec.n <> 1
         OR v_dec.r_status IS DISTINCT FROM v_item.conversao_status
         OR v_dec.r_conversao_id IS DISTINCT FROM v_item.conversao_id
         OR v_dec.r_quantidade_esperada IS DISTINCT FROM v_item.quantidade_esperada
         OR nullif(upper(btrim(v_dec.r_unidade_estoque)), '') IS NULL
         OR upper(btrim(v_dec.r_unidade_estoque)) IS DISTINCT FROM upper(btrim(coalesce(v_item.unidade_estoque, ''))) THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'conversao', 'erro', format('seq %s: a regra de conversão de hoje não é a conferida', v_seq));
      END IF;
    END LOOP;
    -- Conjunto INTEGRAL: todo item da NF, nenhum a menos.
    SELECT count(*) INTO v_qtd_itens FROM public.nfe_recebimento_itens i WHERE i.nfe_recebimento_id = p_nfe_id;
    IF v_qtd_itens IS DISTINCT FROM cardinality(v_seqs) THEN
      RETURN jsonb_build_object('ok', false, 'motivo', 'itens', 'erro', format('%s itens pretendidos para %s na NF', cardinality(v_seqs), v_qtd_itens));
    END IF;
  END IF;

  -- O Concluir conclui o que o ÚLTIMO Alterar pediu (seq, produto, quantidade) — sem Alterar no ledger, recusa.
  IF p_operacao = 'concluir_recebimento' THEN
    SELECT t.detalhe -> 'itens' INTO v_alterar FROM public.nfe_efetivacao_tentativas t
     WHERE t.nfe_recebimento_id = p_nfe_id AND t.operacao = 'alterar_recebimento' AND t.fase = 'intencao'
     ORDER BY t.created_at DESC, t.id DESC LIMIT 1;
    IF v_alterar IS NULL OR jsonb_typeof(v_alterar) IS DISTINCT FROM 'array'
       OR (SELECT coalesce(jsonb_agg(jsonb_build_array(x -> 'nSequencia', x -> 'nIdProduto', (x ->> 'nQtdeRecebida')::numeric) ORDER BY (x ->> 'nSequencia')::numeric), '[]'::jsonb)
             FROM jsonb_array_elements(v_alterar) x)
          IS DISTINCT FROM
          (SELECT coalesce(jsonb_agg(jsonb_build_array(x -> 'nSequencia', x -> 'nIdProduto', (x ->> 'nQtdeRecebida')::numeric) ORDER BY (x ->> 'nSequencia')::numeric), '[]'::jsonb)
             FROM jsonb_array_elements(p_detalhe -> 'itens') x) THEN
      RETURN jsonb_build_object('ok', false, 'motivo', 'concluir_sem_alterar');
    END IF;
  END IF;

  -- Trégua do método por conta (por último: a reserva só fica se a intenção grava).
  v_espera := public.omie_tregua_reservar(v_conta, v_metodo, p_execucao_id);
  IF v_espera > 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'tregua', 'espera_ms', v_espera);
  END IF;

  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao, epoca)
  VALUES
    (p_nfe_id, p_tentativa, p_operacao, NULL, 'intencao', p_detalhe, p_execucao_id, p_executado_por, p_versao, p_epoca);

  IF p_operacao = 'concluir_recebimento' THEN
    UPDATE public.nfe_recebimentos
       SET aguardando_confirmacao_desde = clock_timestamp(),
           confirmacao_proxima_em = clock_timestamp() + interval '2 minutes',
           confirmacao_verificacoes = 0
     WHERE id = p_nfe_id;
  END IF;
  RETURN jsonb_build_object('ok', true, 'epoca', p_epoca);
END;
$function$;

-- ── 6. Trigger: época só pela porta; "aguardando" some quando a NF vira efetivado ──
CREATE OR REPLACE FUNCTION public.nfe_recebimentos_epoca_guarda()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NEW.efetivacao_epoca IS DISTINCT FROM OLD.efetivacao_epoca THEN
    IF NEW.efetivacao_epoca IS DISTINCT FROM OLD.efetivacao_epoca + 1
       OR coalesce(current_setting('recebimento.epoca_porta', true), '') IS DISTINCT FROM OLD.id::text THEN
      RAISE EXCEPTION 'efetivacao_epoca só sobe de 1 em 1, por reservar_efetivacao_nfe' USING ERRCODE = 'REC20';
    END IF;
  END IF;
  IF NEW.status = 'efetivado' AND OLD.status IS DISTINCT FROM 'efetivado' THEN
    NEW.aguardando_confirmacao_desde := NULL;
    NEW.confirmacao_proxima_em := NULL;
  END IF;
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS trg_nfe_recebimentos_epoca_guarda ON public.nfe_recebimentos;
CREATE TRIGGER trg_nfe_recebimentos_epoca_guarda
  BEFORE UPDATE ON public.nfe_recebimentos
  FOR EACH ROW EXECUTE FUNCTION public.nfe_recebimentos_epoca_guarda();

-- ── 7. A RPC antiga RECUSA (só a edge v2.2 a chama, e a escrita está desligada) ──
CREATE OR REPLACE FUNCTION public.registrar_intencao_efetivacao_nfe(
  p_nfe_id uuid,
  p_lock_ts timestamptz,
  p_tentativa integer,
  p_operacao text,
  p_detalhe jsonb,
  p_execucao_id uuid,
  p_executado_por uuid,
  p_versao text
)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
BEGIN
  RAISE EXCEPTION 'registrar_intencao_efetivacao_nfe aposentada pelo PR C — use registrar_intencao_escrita_nfe (época, armazém, itens, conversão e trégua)'
    USING ERRCODE = '0A000';
END;
$function$;

-- ── 8. Grants: as DUAS pontas fechadas, service_role aberto onde a edge chama ──
REVOKE ALL ON FUNCTION public.omie_tregua_reservar(text, text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.omie_tregua_liberar(text, text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.reservar_efetivacao_nfe(uuid, timestamptz, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.recebimento_pode_nfe_usuario(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.registrar_intencao_escrita_nfe(uuid, timestamptz, integer, integer, text, jsonb, uuid, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.nfe_recebimentos_epoca_guarda() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.omie_tregua_reservar(text, text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.omie_tregua_liberar(text, text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.reservar_efetivacao_nfe(uuid, timestamptz, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.recebimento_pode_nfe_usuario(uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.registrar_intencao_escrita_nfe(uuid, timestamptz, integer, integer, text, jsonb, uuid, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.registrar_intencao_efetivacao_nfe(uuid, timestamptz, integer, text, jsonb, uuid, uuid, text) TO service_role;

-- ── 9. Cron de confirmação: pede `reconciliar` (só consulta no Omie) com backoff ──
-- Só NF parcial com Concluir pedido; uma por conta por rodada (a trava do Omie é por método+conta); backoff
-- 10 min·2^k até 6 h; não despacha NF com 800+ linhas de ledger (a edge recusa em 1.000 — o cron não pode ser o
-- que a empurra até lá) nem com lock vivo. A edge revalida a elegibilidade DEPOIS de tomar o lock.
CREATE OR REPLACE FUNCTION private.recebimento_confirmacao_job()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  r record;
  v_n integer := 0;
BEGIN
  FOR r IN
    SELECT DISTINCT ON (upper(btrim(w.code))) n.id, n.confirmacao_verificacoes
      FROM public.nfe_recebimentos n
      JOIN public.warehouses w ON w.id = n.warehouse_id
     WHERE n.aguardando_confirmacao_desde IS NOT NULL
       AND n.status = 'efetivacao_parcial'
       AND coalesce(n.confirmacao_proxima_em, '-infinity'::timestamptz) <= clock_timestamp()
       AND (n.efetivacao_lock_at IS NULL OR n.efetivacao_lock_at < clock_timestamp() - interval '10 minutes')
       AND (SELECT count(*) FROM public.nfe_efetivacao_tentativas t WHERE t.nfe_recebimento_id = n.id) < 800
     ORDER BY upper(btrim(w.code)), n.confirmacao_proxima_em NULLS FIRST, n.id
  LOOP
    UPDATE public.nfe_recebimentos
       SET confirmacao_verificacoes = r.confirmacao_verificacoes + 1,
           confirmacao_proxima_em = clock_timestamp() + least(interval '6 hours', interval '10 minutes' * power(2, least(r.confirmacao_verificacoes, 10)))
     WHERE id = r.id;
    PERFORM net.http_post(
      url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/omie-nfe-recebimento',
      body := jsonb_build_object('nfe_recebimento_id', r.id, 'acao', 'reconciliar'),
      headers := jsonb_build_object('Content-Type', 'application/json',
                                    'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1)),
      timeout_milliseconds := 150000);
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END;
$function$;
REVOKE ALL ON FUNCTION private.recebimento_confirmacao_job() FROM PUBLIC, anon, authenticated, service_role;

SELECT cron.unschedule('recebimento-confirmacao')
 WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'recebimento-confirmacao');
SELECT cron.schedule('recebimento-confirmacao', '*/10 10-23 * * 1-6', $cron$ SELECT private.recebimento_confirmacao_job(); $cron$);

-- ── 10. PÓS ──────────────────────────────────────────────────────────
DO $pos$
DECLARE
  v_md5 text;
  v_def text;
  r record;
BEGIN
  FOR r IN SELECT x.assin, x.md5 FROM (VALUES
      ('public.registrar_intencao_escrita_nfe(uuid,timestamptz,integer,integer,text,jsonb,uuid,uuid,text)', '113f420ea94e2bc03d7e9dc7e2b67d78'),
      ('public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)', '25a0629c181cad99d23abaf532194aa0'),
      ('public.registrar_intencao_efetivacao_nfe(uuid,timestamptz,integer,text,jsonb,uuid,uuid,text)', '08fcfd3213d0faf79afec7cfd7039331'),
      ('public.omie_tregua_reservar(text,text,uuid)', '644678686d7a68028b73f3925217220a'),
      ('public.omie_tregua_liberar(text,text,uuid)', '1c6f29f63561ba69b97f7ce8c1a09016'),
      ('public.recebimento_pode_nfe_usuario(uuid,uuid)', 'dca9afa4fabe4917b6263e6987f5d8d3'),
      ('public.nfe_recebimentos_epoca_guarda()', 'c43eeafda2215d73d28becf29f95d114'),
      ('private.recebimento_confirmacao_job()', '8cf4bbd1cda04b2b899d53f56c1fe93f')) x(assin, md5) LOOP
    SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assin);
    IF v_md5 IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'POS FALHOU: % com corpo inesperado (md5 %)', r.assin, coalesce(v_md5, '<ausente>');
    END IF;
  END LOOP;
  -- SECURITY DEFINER + search_path (+ lock_timeout onde há trava).
  FOR r IN SELECT x.assin, x.cfg FROM (VALUES
      ('public.registrar_intencao_escrita_nfe(uuid,timestamptz,integer,integer,text,jsonb,uuid,uuid,text)', ARRAY['search_path=public', 'lock_timeout=5s']),
      ('public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)', ARRAY['search_path=public', 'lock_timeout=5s']),
      ('public.omie_tregua_reservar(text,text,uuid)', ARRAY['search_path=public', 'lock_timeout=5s']),
      ('public.omie_tregua_liberar(text,text,uuid)', ARRAY['search_path=public']),
      ('public.recebimento_pode_nfe_usuario(uuid,uuid)', ARRAY['search_path=public']),
      ('private.recebimento_confirmacao_job()', ARRAY['search_path=public'])) x(assin, cfg) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid = to_regprocedure(r.assin) AND p.prosecdef AND p.proconfig @> r.cfg) THEN
      RAISE EXCEPTION 'POS FALHOU: % sem SECURITY DEFINER ou sem %', r.assin, r.cfg;
    END IF;
  END LOOP;
  -- As DUAS pontas fechadas (PUBLIC herdado por anon/authenticated); service_role aberto onde a edge chama.
  FOR r IN SELECT f.assin, x.papel, (x.papel = 'service_role' AND f.edge) AS esperado FROM (VALUES
      ('public.registrar_intencao_escrita_nfe(uuid,timestamptz,integer,integer,text,jsonb,uuid,uuid,text)', true),
      ('public.reservar_efetivacao_nfe(uuid,timestamptz,timestamptz)', true),
      ('public.omie_tregua_reservar(text,text,uuid)', true),
      ('public.omie_tregua_liberar(text,text,uuid)', true),
      ('public.recebimento_pode_nfe_usuario(uuid,uuid)', true),
      ('public.nfe_recebimentos_epoca_guarda()', false),
      ('private.recebimento_confirmacao_job()', false)) f(assin, edge)
      CROSS JOIN (VALUES ('anon'), ('authenticated'), ('service_role')) x(papel) LOOP
    IF has_function_privilege(r.papel, r.assin, 'EXECUTE') IS DISTINCT FROM r.esperado THEN
      RAISE EXCEPTION 'POS FALHOU: EXECUTE de % em % = % (esperado %)', r.papel, r.assin, NOT r.esperado, r.esperado;
    END IF;
  END LOOP;
  IF has_table_privilege('anon', 'public.omie_chamada_tregua', 'SELECT') OR has_table_privilege('authenticated', 'public.omie_chamada_tregua', 'SELECT')
     OR (SELECT c.relrowsecurity FROM pg_class c WHERE c.oid = 'public.omie_chamada_tregua'::regclass) IS NOT TRUE THEN
    RAISE EXCEPTION 'POS FALHOU: omie_chamada_tregua sem RLS ou legível por anon/authenticated';
  END IF;
  SELECT pg_get_constraintdef(c.oid) INTO v_def FROM pg_constraint c
   WHERE c.conname = 'nfe_efetivacao_tentativas_intencao_epoca_check' AND c.conrelid = 'public.nfe_efetivacao_tentativas'::regclass AND c.convalidated;
  IF v_def IS DISTINCT FROM 'CHECK (((fase <> ''intencao''::text) OR ((epoca IS NOT NULL) AND (epoca >= 1) AND (execucao_id IS NOT NULL))))' THEN
    RAISE EXCEPTION 'POS FALHOU: CHECK de época da intenção ausente, não validado ou outro (atual: %)', coalesce(v_def, '<nenhum>');
  END IF;
  -- O índice da vida inteira continua de pé (a reabertura de época ficou fora deste PR).
  SELECT pg_get_indexdef(i.indexrelid) INTO v_def FROM pg_catalog.pg_index i
   WHERE i.indexrelid = to_regclass('public.uq_nfe_concluir_intencao') AND i.indisunique AND i.indisvalid;
  IF v_def IS DISTINCT FROM
     'CREATE UNIQUE INDEX uq_nfe_concluir_intencao ON public.nfe_efetivacao_tentativas USING btree (nfe_recebimento_id) WHERE ((operacao = ''concluir_recebimento''::text) AND (fase = ''intencao''::text))' THEN
    RAISE EXCEPTION 'POS FALHOU: índice único de Concluir (vida inteira) ausente ou alterado (atual: %)', coalesce(v_def, '<nenhum>');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgrelid = 'public.nfe_recebimentos'::regclass
                    AND t.tgname = 'trg_nfe_recebimentos_epoca_guarda' AND t.tgenabled = 'O') THEN
    RAISE EXCEPTION 'POS FALHOU: trigger da época ausente ou desabilitado';
  END IF;
  IF (SELECT count(*) FROM cron.job j WHERE j.jobname = 'recebimento-confirmacao' AND j.active
         AND j.schedule = '*/10 10-23 * * 1-6' AND j.command LIKE '%private.recebimento_confirmacao_job()%') <> 1 THEN
    RAISE EXCEPTION 'POS FALHOU: cron recebimento-confirmacao ausente, inativo ou com outro agendamento';
  END IF;
  RAISE NOTICE 'recebimento PR C: época (fencing), intenção transacional, trégua, estado durável e cron ok';
END
$pos$;
