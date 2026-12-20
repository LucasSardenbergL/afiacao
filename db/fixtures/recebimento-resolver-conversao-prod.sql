-- recebimento_resolver_conversao da PROD (psql-ro 2026-12-20, md5(prosrc) c36570d601eee032fb61c6854ad8b296).
-- Fixture das provas db/test-recebimento-c-*.sh: o decisor REAL, não um stub.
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
