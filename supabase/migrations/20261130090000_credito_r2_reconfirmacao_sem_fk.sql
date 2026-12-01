-- ============================================================
-- Crédito-IA rodada 2 · CORRETIVA da 20261129200000 (reconfirmação do vigente). Aplicar LOGO DEPOIS
-- dela, na mesma ida ao SQL Editor — antes de 03/12. Não depende das 210000/220000/230000.
--
-- Achados da revisão (Fable, 2026-11-29), corrigidos aqui (a 200000 é imutável: o repo é DR):
--  1. A FK `credito_limite_reconfirmacao.raiz REFERENCES credito_limite` faz o UPSERT da reconfirmação
--     tomar FOR KEY SHARE na linha do vigente ATÉ O FIM da transação do lote da redução
--     (credito_reducao_lote reconfirma raiz a raiz numa transação só). A aprovação do founder
--     (credito_limite_gravar: SELECT … FOR UPDATE) espera atrás do lote e estoura os 8 s do
--     authenticated. Sem a FK não há lock de linha no vigente. O que o CASCADE garantia (reconfirmação
--     não sobrevive ao vigente) passa a ser garantido na LEITURA: a frescura só aceita a reconfirmação
--     da MESMA versão E da MESMA aprovação de origem do vigente (um vigente recriado reinicia a versão
--     em 1 — sem o casamento pela origem, a linha órfã valeria para ele).
--  2. A comparação "o que o founder viu" (piso_estado, estado_historico, risco_forcado,
--     evidencia_suficiente, situacao_cadastral) exige a CHAVE presente nos dois lados: ausente nos dois
--     é NULL IS DISTINCT FROM NULL = false — passava como "igual" (ausente ≠ igual).
--  3. Teto de 60 d desde a ficha aprovada ESCALONADO por raiz (60 + 0..9 d, o MESMO hash do retorno à
--     IA em 40 + 0..9 d): cada raiz tem 20 d entre a proposta da IA e o fim da reconfirmação, e os 513
--     vigentes de 26/11 deixam de parar juntos em 25/01. Explícito: depois do teto, a frescura é a da
--     última reconfirmação (feita até ~10 d antes do teto) ⇒ sem nova aprovação do founder o 🟡
--     `limite_desatualizado` chega entre ~64 e ~84 d desde a aprovação, espalhado.
--
-- Não muda: tabela (colunas), writer único, gates (v1/sombra chamam credito_limite_fresco_em com a
-- mesma assinatura), ACL (CREATE OR REPLACE preserva o ACL; a pós-condição re-confere).
-- Prova: db/test-credito-reconfirmacao.sh (PG17, migrations reais 200000 + esta, assert de
-- concorrência com 2 sessões, falsificação uma camada por vez, 2 locales).
-- ⚠️ NUNCA re-aplicar a 200000 sozinha depois desta: ela recria os 2 corpos antigos em silêncio (a guarda
-- dela aceita o próprio corpo novo). Depois de tudo aplicado, conferir md5(prosrc) dos corpos desta
-- corretiva (deriva:corpo:prod).
-- Reversão: re-aplicar os 2 corpos da 200000; a FK volta com
--   ALTER TABLE public.credito_limite_reconfirmacao ADD FOREIGN KEY (raiz) REFERENCES public.credito_limite(grupo_user_id) ON DELETE CASCADE;
-- ============================================================

-- ── 0. Guarda: os 2 corpos são os da 200000 (ou já os desta corretiva). md5(prosrc). ──
DO $guarda$
DECLARE
  r record;
  v_md5 text;
BEGIN
  IF to_regclass('public.credito_limite_reconfirmacao') IS NULL THEN
    RAISE EXCEPTION 'GUARDA credito-reconfirmacao-sem-fk: aplique antes a 20261129200000';
  END IF;
  FOR r IN SELECT * FROM (VALUES
      ('private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])', 'a1cc3ddf79cf9b8e075b4810c4e8d8ed', '6bc334a59473b2d573e0e86182a47388'),
      ('private.credito_limite_fresco_em(uuid,integer,timestamp with time zone)',            '9a69e1055b82fdb847f8ab3eb1dc511a', 'ba04f6960b2a3544735446f1fa2dc39a')
    ) v(fn, base, novo) LOOP
    SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.fn);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.base, r.novo) THEN
      RAISE EXCEPTION 'GUARDA credito-reconfirmacao-sem-fk: % ausente ou divergente da 200000 (md5 %)', r.fn, v_md5;
    END IF;
  END LOOP;
END
$guarda$;

-- ── 1. Sem FK (qualquer FK desta tabela: o nome gerado não é contrato) ──
-- O DROP da FK pede ACCESS EXCLUSIVE também em credito_limite: com o lote da redução ou um gate lendo o
-- vigente, o DDL espera e enfileira toda leitura nova atrás dele. lock_timeout curto ⇒ falha rápido e
-- o founder re-roda (a migration é idempotente).
SET lock_timeout = '4s';
DO $fk$
DECLARE
  c record;
BEGIN
  FOR c IN SELECT conname FROM pg_constraint
            WHERE conrelid = 'public.credito_limite_reconfirmacao'::regclass AND contype = 'f' LOOP
    EXECUTE format('ALTER TABLE public.credito_limite_reconfirmacao DROP CONSTRAINT %I', c.conname);
  END LOOP;
END
$fk$;
RESET lock_timeout;
COMMENT ON TABLE public.credito_limite_reconfirmacao IS
  'Crédito-IA rodada 2 PR 1: reconfirmação determinística da frescura do vigente (mesma versão e mesma aprovação de origem). Writer único: private.credito_reconfirmar_limite (chamado pela redução automática). SEM FK de propósito: a FK tomava FOR KEY SHARE no vigente até o fim do lote e travava a aprovação (corretiva 20261130090000).';

-- ── 2. Frescura: a reconfirmação só vale para a MESMA versão E a MESMA aprovação de origem ──
CREATE OR REPLACE FUNCTION private.credito_limite_fresco_em(p_raiz uuid, p_versao integer, p_ficha_calculada_em timestamptz)
RETURNS timestamptz
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT GREATEST(p_ficha_calculada_em,
                  (SELECT rc.reconfirmada_em
                     FROM public.credito_limite_reconfirmacao rc
                     JOIN public.credito_limite l ON l.grupo_user_id = rc.raiz
                                                 AND l.versao = rc.versao
                                                 AND l.origem_proposta_id = rc.origem_proposta_id
                    WHERE rc.raiz = p_raiz AND rc.versao = p_versao));
$$;

-- ── 3. O writer: chave presente nos dois lados + teto escalonado ──
CREATE OR REPLACE FUNCTION private.credito_reconfirmar_limite(
  p_raiz uuid, p_l public.credito_limite, p_f jsonb, p_novos integer, p_avisos text[])
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_fo jsonb;
  v_k text;
  v_em timestamptz;
  v_fresco timestamptz;
BEGIN
  IF p_raiz IS NULL OR p_l.grupo_user_id IS DISTINCT FROM p_raiz OR p_f IS NULL THEN
    RAISE EXCEPTION 'credito_reconfirmar_limite: argumentos inconsistentes' USING ERRCODE = '22023';
  END IF;
  -- o vigente lido pelo chamador ainda é o vigente (uma aprovação/redução no meio troca a versão)
  IF NOT EXISTS (SELECT 1 FROM public.credito_limite l WHERE l.grupo_user_id = p_raiz AND l.versao = p_l.versao) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'versao_mudou');
  END IF;
  v_fresco := private.credito_limite_fresco_em(p_raiz, p_l.versao, p_l.ficha_calculada_em);
  IF v_fresco >= now() - make_interval(days => 7 + private.credito_escalonamento(p_raiz, 4)) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ainda_fresco');
  END IF;
  -- teto absoluto desde a ficha que o founder aprovou: 60 + 0..9 d (mesmo hash do retorno à IA em
  -- 40 + 0..9 d ⇒ 20 d de antecedência por raiz; os vigentes de um mesmo dia não param juntos)
  IF p_l.ficha_calculada_em < now() - make_interval(days => 60 + private.credito_escalonamento(p_raiz, 10)) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'teto_60d_so_founder');
  END IF;
  IF private.credito_vigente_revisavel(p_raiz) THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'vigente_revisavel');
  END IF;
  IF cardinality(COALESCE(p_avisos, ARRAY[]::text[])) > 0 THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'aviso:' || array_to_string(p_avisos, ','));
  END IF;
  IF p_novos IS DISTINCT FROM 0 THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'vencido_15d_novo');
  END IF;
  SELECT p.ficha INTO v_fo FROM public.credito_limite_proposta p
   WHERE p.id = p_l.origem_proposta_id AND p.status = 'aprovada' AND p.grupo_user_id = p_raiz;
  IF v_fo IS NULL THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'origem_nao_aprovada');
  END IF;
  -- o que o founder viu ao aprovar continua verdade — a chave tem de EXISTIR nos dois lados
  -- (ausente nos dois daria NULL IS DISTINCT FROM NULL = false, i.e. "igual")
  FOREACH v_k IN ARRAY ARRAY['piso_estado','estado_historico','risco_forcado','evidencia_suficiente','situacao_cadastral'] LOOP
    IF NOT (p_f ? v_k AND v_fo ? v_k) THEN
      RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_sem_chave:' || v_k);
    END IF;
    IF (p_f -> v_k) IS DISTINCT FROM (v_fo -> v_k) THEN
      RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_mudou:' || v_k);
    END IF;
  END LOOP;
  -- ->> IS NULL cobre chave ausente E valor JSON null, nos dois lados
  IF (p_f ->> 'n_titulos_vencidos_15d') IS NULL OR (v_fo ->> 'n_titulos_vencidos_15d') IS NULL
     OR (p_f ->> 'n_titulos_vencidos_15d')::integer > (v_fo ->> 'n_titulos_vencidos_15d')::integer THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'vencidos_15d_cresceu');
  END IF;
  -- o vigente cabe nos tetos de HOJE (teto ausente = não reconfirma: ausente ≠ zero)
  IF (p_f ->> 'teto_limite_brl') IS NULL OR p_l.limite_brl > (p_f ->> 'teto_limite_brl')::numeric THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'acima_do_teto_limite');
  END IF;
  IF (p_f ->> 'teto_prazo_dias') IS NULL OR p_l.prazo_max_dias > (p_f ->> 'teto_prazo_dias')::integer THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'acima_do_teto_prazo');
  END IF;
  v_em := (p_f ->> 'calculada_em')::timestamptz;
  IF v_em IS NULL OR v_em < now() - interval '30 minutes' OR v_em > now() + interval '5 minutes' THEN
    RETURN jsonb_build_object('reconfirmado', false, 'motivo', 'ficha_fora_da_janela');
  END IF;

  INSERT INTO public.credito_limite_reconfirmacao AS rc (raiz, versao, reconfirmada_em, ficha, origem_proposta_id, atualizado_em)
  VALUES (p_raiz, p_l.versao, v_em, p_f, p_l.origem_proposta_id, now())
  ON CONFLICT (raiz) DO UPDATE SET versao = EXCLUDED.versao, reconfirmada_em = EXCLUDED.reconfirmada_em,
                                   ficha = EXCLUDED.ficha, origem_proposta_id = EXCLUDED.origem_proposta_id,
                                   atualizado_em = EXCLUDED.atualizado_em;
  RETURN jsonb_build_object('reconfirmado', true, 'reconfirmada_em', v_em, 'versao', p_l.versao);
END;
$$;

-- ── 4. Pós-condição ──
DO $pos$
DECLARE
  g text;
  f text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_constraint
              WHERE conrelid = 'public.credito_limite_reconfirmacao'::regclass AND contype = 'f') THEN
    RAISE EXCEPTION 'POS FALHOU: credito_limite_reconfirmacao ainda tem FK (lock de linha no vigente)';
  END IF;
  IF position('60 + private.credito_escalonamento(p_raiz, 10)' IN (SELECT prosrc FROM pg_proc
       WHERE oid = to_regprocedure('private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])'))) = 0
     OR position('p_f ? v_k AND v_fo ? v_k' IN (SELECT prosrc FROM pg_proc
       WHERE oid = to_regprocedure('private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])'))) = 0
     OR position('l.origem_proposta_id = rc.origem_proposta_id' IN (SELECT prosrc FROM pg_proc
       WHERE oid = to_regprocedure('private.credito_limite_fresco_em(uuid,integer,timestamp with time zone)'))) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: algum corpo não carrega o delta da corretiva';
  END IF;
  -- CREATE OR REPLACE preserva o ACL da 200000; re-confere
  FOREACH f IN ARRAY ARRAY['private.credito_reconfirmar_limite(uuid,public.credito_limite,jsonb,integer,text[])',
                           'private.credito_limite_fresco_em(uuid,integer,timestamp with time zone)'] LOOP
    FOREACH g IN ARRAY ARRAY['anon','authenticated','service_role']
                       || ARRAY(SELECT rolname::text FROM pg_roles WHERE rolname LIKE 'sandbox_exec%') LOOP
      IF has_function_privilege(g, f, 'EXECUTE') THEN
        RAISE EXCEPTION 'POS FALHOU: % executável por %', f, g;
      END IF;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'credito-reconfirmacao-sem-fk: OK';
END
$pos$;
