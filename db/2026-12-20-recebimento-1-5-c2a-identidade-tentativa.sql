-- ============================================================
-- Recebimento Fase 1 · PR 1.5-C2a — identidade da NF no Omie e tentativa contada no primário
-- Histórico: docs/historico/recebimento-1-5-c2a-identidade-tentativa.md
-- Money-path (estoque/fiscal). O erro caro é a 2ª entrada de estoque (2º ConcluirRecebimento).
--
--   1. Índice único `uq_nfe_recebimentos_armazem_receb (warehouse_id, omie_id_receb)` — um recebimento
--      do Omie pertence a UMA NF por armazém (armazém = conta Omie: OB → Oben, CC → Colacor SC). Sem
--      ele, duas NFs com chaves diferentes e o mesmo recebimento teriam locks independentes na edge de
--      efetivação (NF gêmea, residual do C1). Prod 2026-12-20: 118 NFs, 0 duplicatas (a PRE re-mede).
--   2. `importar_nfe_recebimento` recriada a partir do `pg_get_functiondef` da PROD (md5 b71d7cc6…),
--      com UMA mudança: a violação DESSE índice, no INSERT ou no reparo de metadados, vira NFE04 com a
--      NF que já tem o recebimento. As edges de import (`_shared/nfe-importacao.ts`) já tratam todo
--      SQLSTATE `NFE*` como erro de DADO: 4xx legível + registro durável em `nfe_importacao_falhas`.
--      Sem isto, o 23505 cru seria classificado como infra (repetível, sem registro).
--   3. `incrementar_tentativa_efetivacao_nfe(p_nfe_id, p_lock_ts)` (nova) — o contador de tentativas
--      sobe com `+ 1` NO PRIMÁRIO, sob o lock, e devolve o valor gravado e o motivo persistido. Antes a
--      edge somava 1 ao valor do GET, que pode vir de réplica atrasada e REGREDIR (Codex C1 P2.4).
--
-- Grants por ALLOWLIST (docs/historico/aplicar-sql-acl-allowlist.md) na função NOVA; a recriada
-- (`CREATE OR REPLACE`) preserva a ACL viva. A escrita no Omie continua DESLIGADA na edge.
-- Aplicação: `bun run db:aplicar db/2026-12-20-recebimento-1-5-c2a-identidade-tentativa.sql`
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

SET LOCAL lock_timeout = '5s';

-- ── TRAVA, antes de ler: ALTER sem efeito no objeto vivo que a PRE guarda e este arquivo recria ──
DO $trava$
BEGIN
  IF to_regprocedure('public.importar_nfe_recebimento(jsonb,jsonb,text)') IS NOT NULL THEN
    ALTER FUNCTION public.importar_nfe_recebimento(jsonb, jsonb, text) VOLATILE;
  END IF;
  IF to_regprocedure('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)') IS NOT NULL THEN
    ALTER FUNCTION public.incrementar_tentativa_efetivacao_nfe(uuid, timestamptz) VOLATILE;
  END IF;
END
$trava$;

-- ── 0. PRE ─────────────────────────────────────────────────────────────
DO $pre$
DECLARE
  v_vivo text;
  v_dup integer;
BEGIN
  IF to_regclass('public.nfe_recebimentos') IS NULL OR to_regclass('public.nfe_importacao_falhas') IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: tabelas do recebimento ausentes';
  END IF;
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.importar_nfe_recebimento(jsonb,jsonb,text)');
  IF v_vivo IS NULL OR v_vivo NOT IN ('b71d7cc6641b31a317188dba30c01f28', '3b25058ff56aac2d42d1623e51d34870') THEN
    RAISE EXCEPTION 'PRE FALHOU: importar_nfe_recebimento vivo (md5 %) não é o predecessor revisado nem este', coalesce(v_vivo, '<ausente>');
  END IF;
  SELECT md5(p.prosrc) INTO v_vivo FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)');
  IF v_vivo IS NOT NULL AND v_vivo IS DISTINCT FROM '93ee8e32d87f0129663a4f1778745a26' THEN
    RAISE EXCEPTION 'PRE FALHOU: incrementar_tentativa_efetivacao_nfe já existe com outro corpo (md5 %)', v_vivo;
  END IF;
  -- O índice: ausente (1ª aplicação) ou já este. Outro de mesmo nome = alguém o fez diferente.
  IF to_regclass('public.uq_nfe_recebimentos_armazem_receb') IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_index i
     WHERE i.indexrelid = to_regclass('public.uq_nfe_recebimentos_armazem_receb')
       AND pg_catalog.pg_get_indexdef(i.indexrelid) = 'CREATE UNIQUE INDEX uq_nfe_recebimentos_armazem_receb ON public.nfe_recebimentos USING btree (warehouse_id, omie_id_receb) WHERE (omie_id_receb IS NOT NULL)'
  ) THEN
    RAISE EXCEPTION 'PRE FALHOU: uq_nfe_recebimentos_armazem_receb existe com outra definição';
  END IF;
  -- Duplicata pré-existente derrubaria o CREATE UNIQUE INDEX com um 23505 cru: aborta legível.
  SELECT count(*) INTO v_dup FROM (
    SELECT 1 FROM public.nfe_recebimentos
     WHERE omie_id_receb IS NOT NULL
     GROUP BY warehouse_id, omie_id_receb HAVING count(*) > 1) d;
  IF v_dup > 0 THEN
    RAISE EXCEPTION 'PRE FALHOU: % recebimento(s) do Omie em mais de uma NF do mesmo armazém — decidir antes do índice', v_dup;
  END IF;
END
$pre$;

-- ── 1. Identidade: um recebimento do Omie, uma NF por armazém ──
CREATE UNIQUE INDEX IF NOT EXISTS uq_nfe_recebimentos_armazem_receb
  ON public.nfe_recebimentos (warehouse_id, omie_id_receb)
  WHERE omie_id_receb IS NOT NULL;

-- ── 2. Import: a NF gêmea vira NFE04 (dado), nunca 23505 (infra) ──
CREATE OR REPLACE FUNCTION public.importar_nfe_recebimento(p_cabecalho jsonb, p_itens jsonb, p_origem text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_chave       text;
  v_n           integer;
  v_sem_seq     integer;
  v_repetidas   integer;
  v_cab         public.nfe_recebimentos%ROWTYPE;
  v_novo        public.nfe_recebimentos%ROWTYPE;
  v_id          uuid;
  v_existentes  integer;
  v_diferentes  integer;
  v_resultado   text;
  v_inserir     boolean := false;
  v_motivo      text;
  v_conta       text;
  v_cnpj        text;
  v_emissao     date;
  v_restricao   text;
  v_outra       text;
BEGIN
  -- Entrada inválida é NFE01: determinístico, reenviar o MESMO payload não conserta. A edge responde
  -- 4xx com o motivo e registra em nfe_importacao_falhas (o Omie tenta 3× e manda à DLQ por 5 dias
  -- em QUALQUER não-2xx — o registro durável é nosso, não dele).
  IF p_origem IS NULL OR p_origem NOT IN ('webhook', 'sync', 'importacao_chave') THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: origem invalida (%)', coalesce(p_origem, 'NULL')
      USING ERRCODE = 'NFE01';
  END IF;
  IF p_cabecalho IS NULL OR jsonb_typeof(p_cabecalho) <> 'object' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: cabecalho precisa ser um objeto JSON'
      USING ERRCODE = 'NFE01';
  END IF;
  v_chave := p_cabecalho ->> 'chave_acesso';
  IF v_chave IS NULL OR v_chave !~ '^[0-9]{44}$' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: chave_acesso invalida — sao 44 digitos'
      USING ERRCODE = 'NFE01';
  END IF;
  -- NULL SQL e `null` JSON valem "sem itens"; qualquer outra coisa que não seja array é NFE01.
  IF p_itens IS NULL OR jsonb_typeof(p_itens) = 'null' THEN
    p_itens := '[]'::jsonb;
  END IF;
  IF jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: itens precisa ser um array JSON'
      USING ERRCODE = 'NFE01';
  END IF;
  v_n := jsonb_array_length(p_itens);
  -- Lote vazio NÃO materializa nem CERTIFICA recebimento: cabeçalho sem itens é NF-e invisível para a
  -- conferência, e 2xx diria ao Omie "pode descartar o evento". Vale para chave nova E existente
  -- (parecer adversarial: "já importada" com payload vazio era a exceção ao certificado por conjunto).
  IF v_n = 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: lote sem itens nao materializa nem certifica recebimento'
      USING ERRCODE = 'NFE03';
  END IF;

  -- Sequência: obrigatória em cada item e ÚNICA no payload. (`e ->> 'sequencia'` ausente é NULL: o
  -- coalesce é o que faz "ausente" contar como inválida. Número em string — "3", como o nItem do
  -- XML — vale, e "01" é o MESMO 1: a comparação é numérica.) Repetida é NFE02 — não se fabrica
  -- sequência (ocorrência/posição) para caber na UNIQUE: quem decide é quem olha a NF-e.
  SELECT count(*) FILTER (WHERE coalesce(e ->> 'sequencia', '') !~ '^[0-9]+$')
    INTO v_sem_seq
    FROM jsonb_array_elements(p_itens) AS e;
  IF v_sem_seq > 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: item sem sequencia numerica' USING ERRCODE = 'NFE01';
  END IF;
  SELECT count(*) - count(DISTINCT (e ->> 'sequencia')::bigint)
    INTO v_repetidas
    FROM jsonb_array_elements(p_itens) AS e;
  IF v_repetidas > 0 THEN
    RAISE EXCEPTION 'importar_nfe_recebimento: sequencia repetida no payload (% repeticoes)', v_repetidas
      USING ERRCODE = 'NFE02';
  END IF;

  -- Serializa TODOS os writers desta chave — inclusive quando o cabeçalho ainda não existe (aí não há
  -- linha para o FOR UPDATE prender). Namespace próprio para não colidir com outros usos consultivos.
  PERFORM pg_advisory_xact_lock(hashtext('nfe_recebimento'), hashtext(v_chave));

  -- FOR UPDATE: o reconcile (UPDATE … WHERE status='pendente') espera o nosso commit; se ele commitou
  -- antes, lemos a versão promovida (READ COMMITTED relê a tupla ao travar) e caímos em `bloqueada`.
  SELECT * INTO v_cab FROM public.nfe_recebimentos WHERE chave_acesso = v_chave FOR UPDATE;

  IF NOT FOUND THEN
    BEGIN
      INSERT INTO public.nfe_recebimentos (
        warehouse_id, numero_nfe, serie_nfe, chave_acesso, cnpj_emitente, razao_social_emitente,
        data_emissao, valor_total, xml_completo, status, omie_nfe_id, omie_id_receb, origem
      )
      SELECT c.warehouse_id, c.numero_nfe, c.serie_nfe, v_chave, c.cnpj_emitente, c.razao_social_emitente,
             c.data_emissao, c.valor_total, c.xml_completo, 'pendente', c.omie_nfe_id, c.omie_id_receb, p_origem
        FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho) AS c
      RETURNING id INTO v_id;
    EXCEPTION WHEN unique_violation THEN
      -- Recebimento 1.5-C2a: o mesmo recebimento do Omie em OUTRA chave deste armazém (NF gêmea) é
      -- erro de DADO (NFE04, registrado em nfe_importacao_falhas), nunca infra. Outra unicidade relança.
      GET STACKED DIAGNOSTICS v_restricao = CONSTRAINT_NAME;
      IF v_restricao IS DISTINCT FROM 'uq_nfe_recebimentos_armazem_receb' THEN
        RAISE;
      END IF;
      SELECT * INTO v_novo FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho);
      SELECT n.numero_nfe || ' (chave ' || n.chave_acesso || ')' INTO v_outra
        FROM public.nfe_recebimentos n
       WHERE n.warehouse_id = coalesce(v_cab.warehouse_id, v_novo.warehouse_id)
         AND n.omie_id_receb = coalesce(v_cab.omie_id_receb, v_novo.omie_id_receb)
         AND n.chave_acesso <> v_chave
       LIMIT 1;
      RAISE EXCEPTION 'importar_nfe_recebimento: o recebimento % do Omie ja esta na NF % deste armazem — duas chaves para o mesmo recebimento; confira no Omie qual chave vale',
        coalesce(v_cab.omie_id_receb, v_novo.omie_id_receb), coalesce(v_outra, '<outra>')
        USING ERRCODE = 'NFE04';
    END;
    v_resultado := 'importada';
    v_inserir   := true;
  ELSE
    v_id := v_cab.id;
    SELECT count(*) INTO v_existentes FROM public.nfe_recebimento_itens WHERE nfe_recebimento_id = v_id;
    -- O payload fala do MESMO recebimento? Armazém e id do recebimento no Omie compatíveis (NULL de um
    -- lado é metadado ausente, não conflito). Vale ANTES de qualquer sucesso — reparo OU certificado:
    -- conjunto igual com cabeçalho de outro armazém não é "já importada". Conflito é divergência.
    SELECT * INTO v_novo FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho);
    IF (v_novo.warehouse_id IS NOT NULL AND v_novo.warehouse_id IS DISTINCT FROM v_cab.warehouse_id)
       OR (v_novo.omie_id_receb IS NOT NULL AND v_cab.omie_id_receb IS NOT NULL
           AND v_novo.omie_id_receb IS DISTINCT FROM v_cab.omie_id_receb) THEN
      RETURN jsonb_build_object('resultado', 'divergente', 'id', v_id, 'itens', v_existentes, 'esperados', v_n,
                                'motivo', 'cabecalho de outro armazem ou outro recebimento do Omie');
    END IF;
    IF v_existentes = 0 THEN
      -- Reparável = ainda não entrou na conferência/efetivação e ninguém o tocou (os 4 sinais NULL).
      IF NOT (v_cab.status = 'pendente'
              AND v_cab.conferente_id IS NULL AND v_cab.conferido_at IS NULL
              AND v_cab.efetivado_at IS NULL AND v_cab.efetivacao_lock_at IS NULL) THEN
        v_motivo := CASE WHEN v_cab.status IS DISTINCT FROM 'pendente' THEN 'status ' || v_cab.status
                         ELSE 'em uso (conferencia ou efetivacao em curso)' END;
        RETURN jsonb_build_object('resultado', 'bloqueada', 'id', v_id, 'itens', 0, 'motivo', v_motivo);
      END IF;
      -- Metadados AUSENTES no cabeçalho são preenchidos pelo payload (procedência: o mesmo lock e o
      -- mesmo Omie); os presentes não mudam.
      BEGIN
        UPDATE public.nfe_recebimentos
           SET omie_id_receb   = coalesce(omie_id_receb, v_novo.omie_id_receb),
               omie_nfe_id     = coalesce(omie_nfe_id, v_novo.omie_nfe_id),
               xml_completo    = coalesce(xml_completo, v_novo.xml_completo),
               reparada_origem = p_origem,
               reparada_em     = now()
         WHERE id = v_id;
      EXCEPTION WHEN unique_violation THEN
        -- Recebimento 1.5-C2a: o mesmo recebimento do Omie em OUTRA chave deste armazém (NF gêmea) é
        -- erro de DADO (NFE04, registrado em nfe_importacao_falhas), nunca infra. Outra unicidade relança.
        GET STACKED DIAGNOSTICS v_restricao = CONSTRAINT_NAME;
        IF v_restricao IS DISTINCT FROM 'uq_nfe_recebimentos_armazem_receb' THEN
          RAISE;
        END IF;
        SELECT * INTO v_novo FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho);
        SELECT n.numero_nfe || ' (chave ' || n.chave_acesso || ')' INTO v_outra
          FROM public.nfe_recebimentos n
         WHERE n.warehouse_id = coalesce(v_cab.warehouse_id, v_novo.warehouse_id)
           AND n.omie_id_receb = coalesce(v_cab.omie_id_receb, v_novo.omie_id_receb)
           AND n.chave_acesso <> v_chave
         LIMIT 1;
        RAISE EXCEPTION 'importar_nfe_recebimento: o recebimento % do Omie ja esta na NF % deste armazem — duas chaves para o mesmo recebimento; confira no Omie qual chave vale',
          coalesce(v_cab.omie_id_receb, v_novo.omie_id_receb), coalesce(v_outra, '<outra>')
          USING ERRCODE = 'NFE04';
      END;
      v_resultado := 'reparada';
      v_inserir   := true;
    ELSE
      -- Com itens gravados, "já importada" exige o MESMO CONJUNTO (sequência, código do produto,
      -- quantidade da NF-e) — cardinalidade igual com conteúdo diferente é outra obrigação de
      -- conferência. Diferença em qualquer direção é `divergente`: não apaga, não completa, não
      -- certifica.
      WITH payload AS (
        SELECT r.sequencia, btrim(coalesce(r.codigo_produto, '')) AS codigo, r.quantidade_nfe
          FROM jsonb_populate_recordset(NULL::public.nfe_recebimento_itens, p_itens) AS r
      ), banco AS (
        SELECT i.sequencia, btrim(coalesce(i.codigo_produto, '')) AS codigo, i.quantidade_nfe
          FROM public.nfe_recebimento_itens AS i
         WHERE i.nfe_recebimento_id = v_id
      )
      SELECT count(*) INTO v_diferentes
        FROM ((TABLE payload EXCEPT TABLE banco) UNION ALL (TABLE banco EXCEPT TABLE payload)) AS d;
      IF v_existentes IS DISTINCT FROM v_n OR v_diferentes > 0 THEN
        RETURN jsonb_build_object('resultado', 'divergente', 'id', v_id, 'itens', v_existentes, 'esperados', v_n,
                                  'motivo', CASE WHEN v_existentes IS DISTINCT FROM v_n THEN 'cardinalidade' ELSE 'conteudo dos itens' END);
      END IF;
      RETURN jsonb_build_object('resultado', 'ja_importada', 'id', v_id, 'itens', v_existentes);
    END IF;
  END IF;

  IF v_inserir THEN
    -- Conversão (Recebimento 1.1, db/2026-12-14-recebimento-conversao-versionada.sql): a RPC DECIDE
    -- unidade_estoque/quantidade_convertida/quantidade_esperada pelo resolvedor — o que o payload
    -- trouxer nessas colunas é IGNORADO (a edge antiga ainda manda o smartRound legado). A evidência
    -- do Omie vem crua em `evidencia_omie` de cada item (chave que o recordset não conhece).
    SELECT w.code, nullif(regexp_replace(coalesce(r.cnpj_emitente, ''), '[^0-9]', '', 'g'), ''), r.data_emissao
      INTO v_conta, v_cnpj, v_emissao
      FROM public.nfe_recebimentos AS r
      LEFT JOIN public.warehouses AS w ON w.id = r.warehouse_id
     WHERE r.id = v_id;
    -- Colunas explícitas: chave desconhecida no JSON (id, nfe_recebimento_id, …) é ignorada; o `id`
    -- vem do default. Conferência nasce zerada e pendente — o payload não manda nisso. Tipo que não
    -- cabe (ncm > 8, descricao NULL) aborta a transação INTEIRA: nunca cabeçalho sem itens.
    INSERT INTO public.nfe_recebimento_itens (
      nfe_recebimento_id, sequencia, codigo_produto, descricao, ncm, ean, unidade_nfe, quantidade_nfe,
      valor_unitario, valor_total, unidade_estoque, quantidade_convertida, quantidade_conferida,
      quantidade_esperada, status_item, produto_omie_id, conversao_status, conversao_id, conversao_evidencia
    )
    SELECT v_id, r.sequencia, r.codigo_produto, r.descricao, r.ncm, r.ean, r.unidade_nfe, r.quantidade_nfe,
           r.valor_unitario, r.valor_total, d.r_unidade_estoque, d.r_quantidade_convertida, 0,
           d.r_quantidade_esperada, 'pendente', r.produto_omie_id, d.r_status, d.r_conversao_id, d.r_evidencia
      FROM jsonb_array_elements(p_itens) AS e(el)
      CROSS JOIN LATERAL jsonb_populate_record(NULL::public.nfe_recebimento_itens, e.el) AS r
      CROSS JOIN LATERAL public.recebimento_resolver_conversao(
        v_conta, r.produto_omie_id, v_cnpj, r.quantidade_nfe, v_emissao, e.el -> 'evidencia_omie') AS d;
    -- A chave importou: o registro de falha (se houver) sai na MESMA transação.
    DELETE FROM public.nfe_importacao_falhas WHERE chave_acesso = v_chave;
  END IF;

  RETURN jsonb_build_object('resultado', v_resultado, 'id', v_id, 'itens', v_n);
END
$function$;

-- ── 3. Tentativa contada no primário, sob o lock ──
CREATE OR REPLACE FUNCTION public.incrementar_tentativa_efetivacao_nfe(
  p_nfe_id uuid,
  p_lock_ts timestamptz
)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tentativa integer;
  v_erro text;
BEGIN
  IF p_nfe_id IS NULL OR p_lock_ts IS NULL THEN
    RAISE EXCEPTION 'nfe e lock são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- `+ 1` sobre o valor da LINHA (o UPDATE trava a tupla e relê a versão confirmada), nunca sobre o
  -- que o chamador leu antes. Só o dono do lock conta.
  UPDATE public.nfe_recebimentos
     SET efetivacao_tentativas = efetivacao_tentativas + 1
   WHERE id = p_nfe_id AND efetivacao_lock_at = p_lock_ts
  RETURNING efetivacao_tentativas, efetivacao_erro INTO v_tentativa, v_erro;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'lock da NF não é desta execução' USING ERRCODE = 'RCB01';
  END IF;
  RETURN jsonb_build_object('tentativa', v_tentativa, 'efetivacao_erro', v_erro);
END;
$function$;

COMMENT ON FUNCTION public.incrementar_tentativa_efetivacao_nfe(uuid, timestamptz) IS
  'Recebimento 1.5-C2a: efetivacao_tentativas + 1 no primário, só para o dono do lock; devolve {tentativa, efetivacao_erro} gravados. RCB01 lock alheio.';

-- ALLOWLIST: fora o dono e o service_role, ninguém executa (inclui PUBLIC = grantee 0).
DO $acl$
DECLARE
  r record;
  v_dono oid;
BEGIN
  SELECT p.proowner INTO v_dono FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)');
  REVOKE ALL ON FUNCTION public.incrementar_tentativa_efetivacao_nfe(uuid, timestamptz) FROM PUBLIC;
  FOR r IN
    SELECT DISTINCT a.grantee
      FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     WHERE p.oid = to_regprocedure('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)')
       AND a.grantee <> 0 AND a.grantee <> v_dono
       AND a.grantee <> 'service_role'::regrole
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.incrementar_tentativa_efetivacao_nfe(uuid, timestamptz) FROM %I', r.grantee::regrole::text);
  END LOOP;
END
$acl$;
GRANT EXECUTE ON FUNCTION public.incrementar_tentativa_efetivacao_nfe(uuid, timestamptz) TO service_role;

-- ── 4. PÓS ───────────────────────────────────────────────────────────
DO $pos$
DECLARE
  v_md5 text;
  v_fora text;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_index i
     WHERE i.indexrelid = to_regclass('public.uq_nfe_recebimentos_armazem_receb')
       AND i.indisunique AND i.indisvalid AND i.indisready
       AND pg_catalog.pg_get_indexdef(i.indexrelid) = 'CREATE UNIQUE INDEX uq_nfe_recebimentos_armazem_receb ON public.nfe_recebimentos USING btree (warehouse_id, omie_id_receb) WHERE (omie_id_receb IS NOT NULL)'
  ) THEN
    RAISE EXCEPTION 'POS FALHOU: uq_nfe_recebimentos_armazem_receb ausente, inválido ou com outra definição';
  END IF;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.importar_nfe_recebimento(jsonb,jsonb,text)');
  IF v_md5 IS DISTINCT FROM '3b25058ff56aac2d42d1623e51d34870' THEN
    RAISE EXCEPTION 'POS FALHOU: importar_nfe_recebimento com corpo inesperado (md5 %)', coalesce(v_md5, '<ausente>');
  END IF;
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)');
  IF v_md5 IS DISTINCT FROM '93ee8e32d87f0129663a4f1778745a26' THEN
    RAISE EXCEPTION 'POS FALHOU: incrementar_tentativa_efetivacao_nfe com corpo inesperado (md5 %)', coalesce(v_md5, '<ausente>');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
     WHERE p.oid = to_regprocedure('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)')
       AND p.prosecdef AND p.proconfig @> ARRAY['search_path=public'] AND p.provolatile = 'v'
  ) THEN
    RAISE EXCEPTION 'POS FALHOU: incrementar_tentativa_efetivacao_nfe sem SECURITY DEFINER, sem search_path ou não VOLATILE';
  END IF;
  -- Allowlist provada pela ACL viva: só dono e service_role; PUBLIC ausente.
  SELECT string_agg(CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END, ',')
    INTO v_fora
    FROM pg_catalog.pg_proc p, LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
   WHERE p.oid = to_regprocedure('public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)')
     AND a.privilege_type = 'EXECUTE'
     AND a.grantee <> p.proowner
     AND a.grantee <> 'service_role'::regrole;
  IF v_fora IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU: EXECUTE de incrementar_tentativa_efetivacao_nfe fora da allowlist: %', v_fora;
  END IF;
  -- 2ª testemunha, pelo caminho que o banco usa de fato (herança de papel incluída).
  FOR v_md5 IN SELECT rolname FROM pg_catalog.pg_roles
                WHERE rolname IN ('anon', 'authenticated', 'sandbox_exec', 'sandbox_exec_fzvklzpomgnyikkfkzai', 'claude_ro')
  LOOP
    IF has_function_privilege(v_md5, 'public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: % executa incrementar_tentativa_efetivacao_nfe', v_md5;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('service_role', 'public.incrementar_tentativa_efetivacao_nfe(uuid,timestamptz)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: service_role sem EXECUTE em incrementar_tentativa_efetivacao_nfe';
  END IF;
  -- O import continua executável pelo service_role (as edges de import o chamam assim).
  IF NOT has_function_privilege('service_role', 'public.importar_nfe_recebimento(jsonb,jsonb,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU: service_role sem EXECUTE em importar_nfe_recebimento';
  END IF;
  RAISE NOTICE 'recebimento 1.5-C2a: índice, import NFE04 e tentativa no primário ok';
END
$pos$;
