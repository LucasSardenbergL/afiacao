-- Fixture: objetos VIVOS da PROD que o C2b-i recria ou dos quais depende (psql-ro 2026-12-21,
-- pg_get_functiondef). md5(prosrc): claim 61e8f0f8 · registrar_intencao_efetivacao_nfe 38a82f07 ·
-- ler_estado d1e4024e · nfe_efetivacao_guarda_intencao b425c709 · importar 3b25058f ·
-- incrementar(uuid,timestamptz) 93ee8e32 · recebimento_resolver_conversao c36570d6 · recebimento_pode_nfe dbb3d9c5.
-- Usado por db/test-recebimento-1-5-c2b-i-coordenacao.sh. NÃO aplicar em banco nenhum.

-- produto_conversao_fornecedor como na prod (colunas e CHECKs; psql-ro 2026-12-21).
CREATE TABLE public.produto_conversao_fornecedor (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conta text NOT NULL CHECK (conta = ANY (ARRAY['OB'::text, 'CC'::text])),
  produto_omie_id bigint NOT NULL CHECK (produto_omie_id > 0),
  fornecedor_cnpj text NOT NULL CHECK (fornecedor_cnpj ~ '^[0-9]{14}$'),
  unidade_nfe text NOT NULL CHECK (unidade_nfe ~ '^[A-Z0-9]{1,10}$'),
  unidade_estoque text CHECK (unidade_estoque ~ '^[A-Z0-9]{1,10}$'),
  fator numeric CHECK (fator > 0 AND fator < 10000),
  suspensa boolean NOT NULL DEFAULT false,
  vigente_desde date NOT NULL,
  publicado_em timestamptz NOT NULL DEFAULT clock_timestamp(),
  origem text NOT NULL CHECK (origem = ANY (ARRAY['historico_omie'::text, 'manual'::text])),
  evidencia jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(evidencia) = 'object'),
  criado_por uuid,
  CONSTRAINT produto_conversao_fornecedor_versao_ou_suspensao CHECK (
    (suspensa AND fator IS NULL AND unidade_estoque IS NULL)
    OR (NOT suspensa AND fator IS NOT NULL AND unidade_estoque IS NOT NULL AND unidade_estoque <> unidade_nfe)),
  CONSTRAINT produto_conversao_fornecedor_versao_unica UNIQUE (conta, produto_omie_id, fornecedor_cnpj, unidade_nfe, vigente_desde, publicado_em)
);

CREATE OR REPLACE FUNCTION public.recebimento_resolver_conversao(p_conta text, p_produto_omie_id bigint, p_cnpj text, p_quantidade_nfe numeric, p_data_emissao date, p_evidencia jsonb)
 RETURNS TABLE(r_status text, r_unidade_estoque text, r_quantidade_convertida numeric, r_quantidade_esperada integer, r_conversao_id uuid, r_evidencia jsonb)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  -- Unidades em que 1 leitura = 1 objeto. L, KG, M, M2, LT, GL ficam FORA (LT/GL são ambíguas).
  c_contaveis constant text[] := ARRAY['UN', 'UNID', 'PC', 'PCA', 'PCT', 'CX', 'CJ', 'KIT', 'PAR', 'JG'];
  v_un_nf   text;
  v_un_est  text;
  v_q_omie  numeric;
  v_f_omie  numeric;
  v_ign     text;
  v_nmov    text;
  v_tol     numeric;
  v_qc      numeric;
  v_regra   public.produto_conversao_fornecedor%ROWTYPE;
  v_achou   boolean := false;
  v_status  text;
  v_motivo  text;
  v_ev      jsonb;
BEGIN
  IF p_evidencia IS NOT NULL AND jsonb_typeof(p_evidencia) = 'object' THEN
    v_un_nf  := nullif(upper(btrim(p_evidencia ->> 'unidade_nfe')), '');
    v_un_est := nullif(upper(btrim(p_evidencia ->> 'unidade_estoque')), '');
    v_q_omie := CASE WHEN jsonb_typeof(p_evidencia -> 'quantidade_recebida') = 'number'
                     THEN (p_evidencia ->> 'quantidade_recebida')::numeric END;
    v_f_omie := CASE WHEN jsonb_typeof(p_evidencia -> 'fator') = 'number'
                     THEN (p_evidencia ->> 'fator')::numeric END;
    v_ign    := upper(btrim(p_evidencia ->> 'ignorar_item'));
    v_nmov   := upper(btrim(p_evidencia ->> 'nao_movimenta'));
  END IF;
  -- Tolerância = erro demonstrável de representação: o Omie guarda o fator com 6 casas
  -- (0,055556 para 1/18), o que desloca no máximo 5e-7 por unidade da NF. 3 × 2,99 diverge.
  v_tol := 1e-6 * greatest(abs(coalesce(p_quantidade_nfe, 0)), 1);

  IF p_evidencia IS NULL OR jsonb_typeof(p_evidencia) <> 'object' THEN
    v_status := 'desconhecida'; v_motivo := 'sem_evidencia_omie';
  ELSIF v_ign = 'S' OR v_nmov = 'S' THEN
    v_status := 'nao_movimenta'; v_motivo := 'omie_ignora_ou_nao_movimenta';
  ELSIF v_ign IS DISTINCT FROM 'N' OR v_nmov IS DISTINCT FROM 'N' THEN
    v_status := 'desconhecida'; v_motivo := 'flags_omie_ilegiveis';
  ELSIF p_conta IS NULL OR p_conta NOT IN ('OB', 'CC') THEN
    v_status := 'desconhecida'; v_motivo := 'conta_indeterminada';
  ELSIF p_cnpj IS NULL OR p_cnpj !~ '^[0-9]{14}$' THEN
    v_status := 'desconhecida'; v_motivo := 'cnpj_emitente_ausente';
  ELSIF p_data_emissao IS NULL THEN
    v_status := 'desconhecida'; v_motivo := 'data_emissao_ausente';
  ELSIF p_quantidade_nfe IS NULL OR p_quantidade_nfe <= 0 THEN
    v_status := 'desconhecida'; v_motivo := 'quantidade_nfe_invalida';
  ELSIF v_un_nf IS NULL OR v_un_est IS NULL OR v_q_omie IS NULL THEN
    v_status := 'desconhecida'; v_motivo := 'evidencia_omie_incompleta';
  ELSIF NOT (v_un_est = ANY (c_contaveis)) THEN
    v_status := 'desconhecida'; v_motivo := 'unidade_estoque_nao_contavel';
  ELSE
    IF p_produto_omie_id IS NOT NULL THEN
      SELECT * INTO v_regra
        FROM public.produto_conversao_fornecedor AS c
       WHERE c.conta = p_conta AND c.produto_omie_id = p_produto_omie_id
         AND c.fornecedor_cnpj = p_cnpj AND c.unidade_nfe = v_un_nf
         AND c.vigente_desde <= p_data_emissao
       ORDER BY c.vigente_desde DESC, c.publicado_em DESC, c.id DESC
       LIMIT 1;
      v_achou := FOUND;
    END IF;

    IF v_achou AND v_regra.suspensa THEN
      v_status := 'desconhecida'; v_motivo := 'regra_suspensa';
    ELSIF v_achou THEN
      v_qc := p_quantidade_nfe / v_regra.fator;
      IF v_regra.unidade_estoque IS DISTINCT FROM v_un_est THEN
        v_status := 'divergente'; v_motivo := 'unidade_estoque_diverge_da_regra';
      ELSIF abs(v_qc - v_q_omie) > v_tol THEN
        v_status := 'divergente'; v_motivo := 'quantidade_omie_diverge_da_regra';
      ELSIF v_f_omie IS NOT NULL AND abs(p_quantidade_nfe * v_f_omie - v_qc) > v_tol THEN
        v_status := 'divergente'; v_motivo := 'fator_omie_diverge_da_regra';
      ELSIF abs(v_qc - round(v_qc)) > v_tol OR round(v_qc) < 1 THEN
        v_status := 'fracionada'; v_motivo := 'conversao_nao_inteira';
      ELSE
        v_status := 'conhecida'; v_motivo := 'regra_concorda_com_omie';
      END IF;
    ELSIF v_un_nf = v_un_est THEN
      IF abs(v_q_omie - p_quantidade_nfe) > v_tol THEN
        v_status := 'divergente'; v_motivo := 'mesma_unidade_quantidade_omie_diverge';
      ELSIF v_f_omie IS NOT NULL AND abs(v_f_omie - 1) > 1e-9 THEN
        v_status := 'divergente'; v_motivo := 'mesma_unidade_com_fator_omie';
      ELSIF abs(p_quantidade_nfe - round(p_quantidade_nfe)) > v_tol OR round(p_quantidade_nfe) < 1 THEN
        v_status := 'fracionada'; v_motivo := 'quantidade_nao_inteira';
      ELSE
        v_status := 'mesma_unidade'; v_motivo := 'mesma_unidade_explicita_no_omie';
      END IF;
    ELSE
      -- O Omie converteu e nós não temos regra: vira SUGESTÃO auditável, não expectativa.
      v_status := 'desconhecida'; v_motivo := 'sem_regra_para_conversao';
    END IF;
  END IF;

  v_ev := jsonb_build_object(
    'motivo', v_motivo,
    'omie', p_evidencia,
    'conta', p_conta,
    'regra_id', CASE WHEN v_achou THEN v_regra.id END,
    'regra_fator', CASE WHEN v_achou THEN v_regra.fator END,
    'regra_unidade_estoque', CASE WHEN v_achou THEN v_regra.unidade_estoque END,
    'tolerancia', v_tol,
    'resolvedor', 'conv-v1',
    'decidido_em', clock_timestamp()
  );

  IF v_status = 'conhecida' THEN
    RETURN QUERY SELECT v_status, v_un_est, round(v_qc)::numeric, round(v_qc)::integer, v_regra.id, v_ev;
  ELSIF v_status = 'mesma_unidade' THEN
    RETURN QUERY SELECT v_status, v_un_est, round(p_quantidade_nfe)::numeric, round(p_quantidade_nfe)::integer, NULL::uuid, v_ev;
  ELSE
    RETURN QUERY SELECT v_status, NULL::text, NULL::numeric, NULL::integer,
                        CASE WHEN v_achou THEN v_regra.id END, v_ev;
  END IF;
END
$function$
;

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
$function$
;

CREATE OR REPLACE FUNCTION public.claim_nfe_efetivacao_lock(p_nfe_id uuid, p_lock_ts timestamp with time zone, p_cutoff timestamp with time zone)
 RETURNS TABLE(id uuid)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  UPDATE public.nfe_recebimentos AS n
     SET efetivacao_lock_at = p_lock_ts
   WHERE n.id = p_nfe_id
     -- clock_timestamp(), não now(): now() é o início da TRANSAÇÃO (Codex código 1.5 P1.3).
     AND p_lock_ts BETWEEN clock_timestamp() - interval '60 seconds' AND clock_timestamp() + interval '60 seconds'
     AND (n.efetivacao_lock_at IS NULL
          OR n.efetivacao_lock_at < LEAST(p_cutoff, clock_timestamp() - interval '10 minutes'))
     AND n.status IS DISTINCT FROM 'descartado'
  RETURNING n.id;
$function$
;

CREATE OR REPLACE FUNCTION public.registrar_intencao_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamp with time zone, p_tentativa integer, p_operacao text, p_detalhe jsonb, p_execucao_id uuid, p_executado_por uuid, p_versao text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
 SET lock_timeout TO '5s'
AS $function$
BEGIN
  IF p_operacao IS NULL OR p_operacao NOT IN ('alterar_recebimento', 'alterar_etapa', 'concluir_recebimento') THEN
    RAISE EXCEPTION 'operação de escrita desconhecida: %', coalesce(p_operacao, '<null>') USING ERRCODE = '22023';
  END IF;
  IF p_detalhe IS NULL OR jsonb_typeof(p_detalhe) <> 'object' THEN
    RAISE EXCEPTION 'intenção sem detalhe (objeto) — o ledger é a prova do que foi pedido' USING ERRCODE = '22023';
  END IF;
  IF p_lock_ts IS NULL OR p_tentativa IS NULL THEN
    RAISE EXCEPTION 'lock e tentativa são obrigatórios' USING ERRCODE = '22023';
  END IF;
  -- Posse: a linha da NF trancada até o fim da transação — o claim concorrente espera, e ao
  -- seguir já encontra a intenção gravada.
  PERFORM 1 FROM public.nfe_recebimentos n
   WHERE n.id = p_nfe_id AND n.efetivacao_lock_at = p_lock_ts
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  -- Folga: com menos de 3 min até o TTL, a chamada ao Omie (teto 140 s) poderia terminar com o lock
  -- já tomado por outro. Não é dono "o bastante" → não grava, nada vai ao Omie. O relógio é lido
  -- DEPOIS do FOR UPDATE (clock_timestamp): a espera pela trava conta (Codex código 1.5 P1.3); o
  -- lock_timeout da função limita essa espera a 5 s.
  IF p_lock_ts < clock_timestamp() - interval '7 minutes' THEN
    RETURN false;
  END IF;
  INSERT INTO public.nfe_efetivacao_tentativas
    (nfe_recebimento_id, tentativa, operacao, sucesso, fase, detalhe, execucao_id, executado_por, versao)
  VALUES
    (p_nfe_id, p_tentativa, p_operacao, NULL, 'intencao', p_detalhe, p_execucao_id, p_executado_por, p_versao);
  RETURN true;
END;
$function$
;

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
                          'omie_recebida_vista', 'consulta_pendente', 'consulta_resolvida')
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
$function$
;

CREATE OR REPLACE FUNCTION public.incrementar_tentativa_efetivacao_nfe(p_nfe_id uuid, p_lock_ts timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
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
$function$
;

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
$function$
;

CREATE OR REPLACE FUNCTION public.recebimento_pode_nfe(p_nfe_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- NF inexistente → warehouse NULL → só master passa (e o INSERT falha na FK de qualquer jeito).
  SELECT public.recebimento_pode_armazem((SELECT n.warehouse_id FROM public.nfe_recebimentos n WHERE n.id = p_nfe_id))
$function$
;

CREATE TRIGGER trg_nfe_efetivacao_guarda_intencao BEFORE DELETE OR UPDATE ON public.nfe_efetivacao_tentativas
  FOR EACH ROW EXECUTE FUNCTION nfe_efetivacao_guarda_intencao();
