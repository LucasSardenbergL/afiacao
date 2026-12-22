-- Canal WhatsApp PR-6 — follow-up (revisão adversarial retroativa de #4720): a variante do 9 não PROVA titular na série 6.
-- whatsapp_cliente_do_telefone usava private.whatsapp_consentimento_variantes para provar o titular. Esse helper foi
-- desenhado para REVOGAR (20261212090435: "revogar a mais (um fixo da série 6) só deixa de enviar") e trata 6xxx-xxxx
-- como celular antigo. Como prova, ligava a conversa do celular (37) 96123-4567 ao dono do fixo (37) 6123-4567.
-- Agora: chave exata sempre prova; variante só prova com os 8 dígitos começando em 7-9. O helper NÃO muda, e os vínculos
-- largos continuam alcançando a série 6 — lá ela só VETA. Custo aceito (precisão > recall): cadastro 6 sem o 9 e
-- conversa com o 9 (ou o inverso) fica sem cliente.
-- Muda SÓ o CTE titular. Assinatura, retorno, SECURITY e ACL iguais (REVOKE/GRANT reemitidos). Sem edge.
-- Prova: db/test-whatsapp-vinculo-telefone-cliente.sh (PG17, C e pt_BR, com falsificação).

-- PRE: o corpo vivo é o de 20261221170000 ou já o desta migration (re-aplicação idempotente)
DO $pre$
DECLARE v_md5 text;
BEGIN
  SELECT md5(p.prosrc) INTO v_md5 FROM pg_catalog.pg_proc p
   WHERE p.oid = to_regprocedure('public.whatsapp_cliente_do_telefone(text)');
  IF v_md5 IS NULL THEN
    RAISE EXCEPTION 'PRE FALHOU: whatsapp_cliente_do_telefone ausente — aplique antes 20261221170000';
  END IF;
  IF v_md5 NOT IN ('20ba9e25bef57efcf248424347e5cef5', '12970a46a4c33b29d4f18bf48107c8a0') THEN
    RAISE EXCEPTION 'PRE FALHOU: corpo alheio vivo em whatsapp_cliente_do_telefone (md5 %) — conciliar antes', v_md5;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.whatsapp_cliente_do_telefone(p_chave text)
RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp
AS $fn$
  WITH v AS (
    SELECT private.whatsapp_consentimento_variantes(p_chave) AS var
     WHERE p_chave ~ '^[0-9]{10,11}$'
       AND private.whatsapp_consentimento_chave(p_chave) = p_chave
  ), titular AS (
    SELECT DISTINCT pr.user_id AS u
      FROM v CROSS JOIN public.profiles pr
     WHERE pr.phone IS NOT NULL
       -- a chave exata sempre prova; a variante do 9 só prova quando os 8 dígitos começam em 7-9. Em 6 o número
       -- curto pode ser um FIXO de outra pessoa: (37) 6123-4567 não prova o celular (37) 96123-4567, nem o inverso
       AND private.whatsapp_consentimento_chave(pr.phone) = ANY (v.var)
       AND (private.whatsapp_consentimento_chave(pr.phone) = p_chave OR left(right(p_chave, 8), 1) <> '6')
  ), largo AS (
    SELECT k.u
      FROM v CROSS JOIN LATERAL unnest(public.whatsapp_vinculos_largos(p_chave)
                                       || private.whatsapp_consentimento_clientes_do_telefone(p_chave)) AS k(u)
     WHERE k.u IS NOT NULL
  )
  SELECT CASE
           WHEN (SELECT count(*) FROM titular) = 1
                AND NOT EXISTS (SELECT 1 FROM largo l WHERE l.u <> (SELECT t.u FROM titular t))
           THEN (SELECT t.u FROM titular t)
         END;
$fn$;
REVOKE ALL ON FUNCTION public.whatsapp_cliente_do_telefone(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_cliente_do_telefone(text) TO service_role;

-- PÓS: corpo novo vivo, SECURITY DEFINER e ACL fechado
DO $pos$
DECLARE v_cli regprocedure := to_regprocedure('public.whatsapp_cliente_do_telefone(text)');
BEGIN
  IF (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p WHERE p.oid = v_cli) IS DISTINCT FROM '12970a46a4c33b29d4f18bf48107c8a0' THEN
    RAISE EXCEPTION 'PÓS FALHOU: corpo de whatsapp_cliente_do_telefone diferente do esperado';
  END IF;
  IF NOT (SELECT p.prosecdef FROM pg_catalog.pg_proc p WHERE p.oid = v_cli) THEN
    RAISE EXCEPTION 'PÓS FALHOU: whatsapp_cliente_do_telefone não é SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', v_cli, 'EXECUTE') OR has_function_privilege('authenticated', v_cli, 'EXECUTE')
     OR has_function_privilege('public', v_cli, 'EXECUTE') OR NOT has_function_privilege('service_role', v_cli, 'EXECUTE') THEN
    RAISE EXCEPTION 'PÓS FALHOU: ACL de %', v_cli;
  END IF;
END
$pos$;
