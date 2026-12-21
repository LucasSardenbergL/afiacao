-- pg_get_functiondef da PROD (psql-ro 2026-12-20), md5(prosrc) b71d7cc6641b31a317188dba30c01f28 — predecessora do 1.5-C2a.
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
    INSERT INTO public.nfe_recebimentos (
      warehouse_id, numero_nfe, serie_nfe, chave_acesso, cnpj_emitente, razao_social_emitente,
      data_emissao, valor_total, xml_completo, status, omie_nfe_id, omie_id_receb, origem
    )
    SELECT c.warehouse_id, c.numero_nfe, c.serie_nfe, v_chave, c.cnpj_emitente, c.razao_social_emitente,
           c.data_emissao, c.valor_total, c.xml_completo, 'pendente', c.omie_nfe_id, c.omie_id_receb, p_origem
      FROM jsonb_populate_record(NULL::public.nfe_recebimentos, p_cabecalho) AS c
    RETURNING id INTO v_id;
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
      UPDATE public.nfe_recebimentos
         SET omie_id_receb   = coalesce(omie_id_receb, v_novo.omie_id_receb),
             omie_nfe_id     = coalesce(omie_nfe_id, v_novo.omie_nfe_id),
             xml_completo    = coalesce(xml_completo, v_novo.xml_completo),
             reparada_origem = p_origem,
             reparada_em     = now()
       WHERE id = v_id;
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
