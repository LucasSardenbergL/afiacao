-- ============================================================
-- Crédito-IA rodada 2 · CORRETIVA da 20261129210000 (sombra reavalia o PV quando o limite muda).
-- Aplicar LOGO DEPOIS dela, na mesma ida ao SQL Editor.
--
-- Achado da revisão (Fable, 2026-11-29): `private.credito_sombra_limite_mudou` compara
-- `limite_versao IS DISTINCT FROM <versão vigente>`. As decisões que o avaliar grava SEM limite
-- (piso_vencido_60d, piso_indeterminado, sync_defasado — o gate sai antes de ler o limite) têm
-- limite_versao NULL ⇒ NULL ≠ versão ⇒ "mudou" ⇒ o lote (10 min) reavalia, grava outra decisão
-- com NULL, e repete para sempre. Prod (psql-ro 2026-11-29): 69 PVs cuja última decisão é
-- piso_vencido_60d com limite_versao NULL e o grupo já tem limite.
--
-- Regra corrigida: mudou ⇔
--   (a) a decisão USOU um limite (limite_versao NOT NULL) e o vigente hoje tem outra versão — ou não
--       existe mais; ou
--   (b) a decisão não usou limite (NULL) e hoje há vigente E (ela foi `sem_limite` OU o vigente ganhou
--       versão depois dela — `vigente_desde > avaliado_em`). NULL por piso/sync não é "não havia limite"
--       (ausente ≠ zero): só reavalia UMA vez por versão nova (2ª opinião Fable, 2026-12-01: sem isso o PV
--       decidido `sync_defasado` na hora de uma aprovação ficava congelado).
-- A reavaliação de (a) com vigente removido grava `sem_limite`/NULL e para em (b) (sem vigente).
--
-- Prova: db/test-credito-sombra-limite.sh (PG17, migrations reais 210000 + esta; "piso vencido +
-- limite aprovado ⇒ 2 lotes ⇒ nº de decisões estável", sabotagem própria, 2 locales).
-- ⚠️ NUNCA re-aplicar a 210000 sozinha depois desta (recria o helper do laço). Conferir md5 no fecho.
-- Reversão: re-aplicar o corpo do helper da 210000 sem o bloco $guarda$.
-- ============================================================

DO $guarda$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure('private.credito_sombra_limite_mudou(uuid,text,text)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('c44fbfd70feaaa71a057e9e21c38c668', '07bfa8932e19e33f567e762906757342') THEN
    RAISE EXCEPTION 'GUARDA credito-sombra-limite-motivo: credito_sombra_limite_mudou ausente ou divergente da 210000 (md5 %)', v_md5;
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
                 -- (a) usou um limite e ele já não é o vigente (outra versão, ou não há mais vigente)
                 WHEN o.limite_versao IS NOT NULL THEN
                   o.limite_versao IS DISTINCT FROM (SELECT l.versao FROM public.credito_limite l WHERE l.grupo_user_id = o.grupo)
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
BEGIN
  FOREACH g IN ARRAY ARRAY['anon','authenticated','service_role']
                     || ARRAY(SELECT rolname::text FROM pg_roles WHERE rolname LIKE 'sandbox_exec%') LOOP
    IF has_function_privilege(g, 'private.credito_sombra_limite_mudou(uuid,text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION 'POS FALHOU: credito_sombra_limite_mudou executável por %', g;
    END IF;
  END LOOP;
  IF position('o.motivo = ''sem_limite''' IN (SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure('private.credito_sombra_limite_mudou(uuid,text,text)'))) = 0 THEN
    RAISE EXCEPTION 'POS FALHOU: credito_sombra_limite_mudou sem a regra do motivo';
  END IF;
  RAISE NOTICE 'credito-sombra-limite-motivo: OK';
END
$pos$;
