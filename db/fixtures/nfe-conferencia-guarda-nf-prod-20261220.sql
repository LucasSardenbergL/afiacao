-- pg_get_functiondef da PROD (psql-ro 2026-12-20) — guarda do 1.3, usada como fixture do 1.5-C2a.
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
