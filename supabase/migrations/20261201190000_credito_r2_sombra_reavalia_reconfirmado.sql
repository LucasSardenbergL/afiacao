-- ============================================================
-- Crédito-IA rodada 2 · CORRETIVA da 20261130091000 (P2-1 da 2ª opinião pós-apply, Fable 2026-12-01).
--
-- O defeito: a sombra grava a decisão do PV com motivo `limite_desatualizado` e limite_versao = N
-- quando o vigente passa de 14 d sem frescura (`credito_limite_fresco_em`). Depois o lote da redução
-- RECONFIRMA o vigente — grava em `credito_limite_reconfirmacao` sem mudar `credito_limite.versao`
-- nem `vigente_desde`. O ramo (a) de `private.credito_sombra_limite_mudou` só compara a versão: N = N
-- ⇒ false ⇒ a decisão fica congelada em `limite_desatualizado`, embora o gate já veja o limite fresco.
-- Alcance: só a calibração da sombra (enforcement dormente). Prod (psql-ro 2026-12-01): 0
-- reconfirmações e 0 decisões `limite_desatualizado` — o caso nasce a partir de ~10/12.
--
-- Regra acrescentada ao ramo (a): a decisão `limite_desatualizado` sobre a versão N também "mudou" se o
-- vigente (N, pois a 1ª metade do ramo é false) está FRESCO hoje pelo MESMO predicado do gate:
-- `credito_limite_fresco_em(...) >= now() - 14 d` (complemento exato do `< now() - 14 d` que grava o
-- motivo). O casamento raiz + versão + origem_proposta_id é o da própria fresco_em (C1: órfã não conta).
-- Sem laço: a reavaliação roda o gate com o mesmo predicado ⇒ a decisão nova NÃO é `limite_desatualizado`
-- ⇒ a cláusula fica false para ela. Sem relógio: comparar `atualizado_em > avaliado_em` (1ª versão desta
-- corretiva) congelava a decisão quando a transação da redução começava antes e commitava depois da sombra
-- (2ª opinião Fable, P3) — o predicado do gate não depende de quem commitou primeiro.
-- ⚠️ NUNCA re-aplicar a 210000 ou a 091000 sozinha depois desta: recriam o helper sem a regra (a guarda
-- desta falha fechado na re-aplicação, mas o helper antigo fica no ar até lá).
--
-- Prova: db/test-credito-sombra-limite.sh (PG17, cadeia real 200000 → 210000 → 090000 → 091000 → esta;
-- R1-R4 + R1b (corrida) + sabotagens próprias; LC_ALL=C e pt_BR.UTF-8).
-- Reversão: re-aplicar o corpo do helper da 20261130091000 sem o bloco $guarda$.
-- ============================================================

DO $guarda$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure('private.credito_sombra_limite_mudou(uuid,text,text)');
  -- base = corpo da 20261130091000 (prod, psql-ro 2026-12-01) · novo = esta (re-aplicação idempotente)
  IF v_md5 IS NULL OR v_md5 NOT IN ('07bfa8932e19e33f567e762906757342', '8a04a1e142e1184b286d3b95702a55d5') THEN
    RAISE EXCEPTION 'GUARDA credito-sombra-reconfirmado: credito_sombra_limite_mudou ausente ou divergente da 091000 (md5 %)', v_md5;
  END IF;
  IF to_regclass('public.credito_limite_reconfirmacao') IS NULL THEN
    RAISE EXCEPTION 'GUARDA credito-sombra-reconfirmado: public.credito_limite_reconfirmacao ausente (aplicar a 20261129200000 antes)';
  END IF;
END
$guarda$;

CREATE OR REPLACE FUNCTION private.credito_sombra_limite_mudou(p_sales_order_id uuid, p_company text, p_md5 text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE((
    SELECT o.decisao AND o.md5 = p_md5 AND o.grupo IS NOT NULL
           AND CASE
                 -- (a) usou um limite e ele já não é o vigente (outra versão, ou não há mais vigente) —
                 -- ou a decisão foi `limite_desatualizado` e o vigente se RECONFIRMOU depois dela
                 -- (mesma raiz + versão + origem; a decisão nova nasce depois ⇒ para, sem laço)
                 WHEN o.limite_versao IS NOT NULL THEN
                   o.limite_versao IS DISTINCT FROM (SELECT l.versao FROM public.credito_limite l WHERE l.grupo_user_id = o.grupo)
                   OR (o.motivo = 'limite_desatualizado'
                       AND EXISTS (SELECT 1 FROM public.credito_limite l
                                    WHERE l.grupo_user_id = o.grupo
                                      AND private.credito_limite_fresco_em(l.grupo_user_id, l.versao, l.ficha_calculada_em)
                                          >= now() - interval '14 days'))
                 -- (b) a decisão não usou limite: reavalia se agora há limite e ela era `sem_limite`, ou se o
                 -- vigente ganhou versão DEPOIS dela (vigente_desde: o writer grava now() a cada versão) —
                 -- NULL por piso/sync não é "não havia limite", mas uma versão nova merece UMA reavaliação;
                 -- a decisão nova nasce depois de vigente_desde ⇒ para (sem laço)
                 ELSE EXISTS (SELECT 1 FROM public.credito_limite l
                               WHERE l.grupo_user_id = o.grupo
                                 AND (o.motivo = 'sem_limite' OR l.vigente_desde > o.em))
               END
      FROM (SELECT true AS decisao, d.conteudo_md5 AS md5, d.avaliado_em AS em, d.grupo_user_id AS grupo,
                   d.limite_versao, d.motivo
              FROM public.credito_sombra_decisao d
             WHERE d.sales_order_id = p_sales_order_id AND d.company = p_company
            UNION ALL
            SELECT false, t.conteudo_md5, t.criada_em, NULL::uuid, NULL::integer, NULL::text
              FROM public.credito_sombra_tentativa t
             WHERE t.sales_order_id = p_sales_order_id AND t.company = p_company AND t.resultado <> 'erro') o
     ORDER BY o.em DESC
     LIMIT 1), false);
$$;

DO $pos$
DECLARE
  g text;
  v_src text;
BEGIN
  -- CREATE OR REPLACE preserva o ACL; re-confere as duas pontas + service_role + sandbox
  FOREACH g IN ARRAY ARRAY['anon','authenticated','service_role']
                     || ARRAY(SELECT rolname::text FROM pg_roles WHERE rolname LIKE 'sandbox_exec%') LOOP
    IF has_function_privilege(g, 'private.credito_sombra_limite_mudou(uuid,text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: credito_sombra_limite_mudou executável por %', g;
    END IF;
  END LOOP;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = to_regprocedure('private.credito_sombra_limite_mudou(uuid,text,text)');
  IF position('o.motivo = ''sem_limite''' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: credito_sombra_limite_mudou perdeu a regra do motivo (091000)';
  END IF;
  IF position('o.motivo = ''limite_desatualizado''' IN v_src) = 0
     OR position('private.credito_limite_fresco_em(l.grupo_user_id, l.versao, l.ficha_calculada_em)' IN v_src) = 0
     OR position('>= now() - interval ''14 days''' IN v_src) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: credito_sombra_limite_mudou sem a regra da reconfirmação';
  END IF;
  RAISE NOTICE 'credito-sombra-reconfirmado: OK';
END
$pos$;
