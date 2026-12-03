-- Dono único do total da linha de pedido — porta SQL (Onda 3 da rodada 3 do Novo Pedido, fatia F1).  [money-path]
--
-- Regra (founder, 24/11/2026): linha = round(quantidade × unitário − desconto, 2), meio centavo para LONGE do zero;
-- o total do pedido é a SOMA das linhas já arredondadas. É o `round(numeric, 2)` que o gate de crédito
-- (credito_registrar_revisao, 20261121180000) e a edição (aplicar_edicao_pedido_omie, 20261202150000) já escrevem
-- INLINE, cada um por conta. Esta função é a porta SQL do MESMO cálculo que `supabase/functions/_shared/centavos-exato.ts`
-- (bloco `centavos-exato`) faz em TS e que `src/lib/pedido/centavos.ts` espelha no front.
--
-- F1 é ADITIVA: nenhum consumidor chama esta função ainda (a troca dos inline vem numa fatia própria, com pré-flight
-- do pg_get_functiondef de prod). Escalar de propósito: edição usa quantity/unit_price, crédito usa
-- quantidade/valor_unitario — um `total(jsonb)` que lesse a chave errada devolveria NULL ou soma parcial (Codex).
--
-- STRICT: operando NULL (o `null` que o JSON leva quando o TS tem NaN/undefined) devolve NULL — ausente ≠ zero.
-- Paridade TS↔SQL EXECUTANDO: db/test-centavos-paridade.sh sobre db/fixtures/centavos-grade.tsv (a mesma grade que o
-- vitest confere contra o TS).

BEGIN;

CREATE OR REPLACE FUNCTION public.valor_da_linha(
  p_quantidade numeric,
  p_unitario numeric,
  p_desconto numeric DEFAULT 0
)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
STRICT
PARALLEL SAFE
SET search_path = ''
AS $$
  SELECT round(p_quantidade * p_unitario - p_desconto, 2)
$$;

COMMENT ON FUNCTION public.valor_da_linha(numeric, numeric, numeric) IS
  'Dono único do total da linha: round(q*v - desconto, 2), meio centavo para longe do zero. Espelha _shared/centavos-exato.ts (centavos-exato). Pedido = soma das linhas. Onda 3 / F1.';

REVOKE ALL ON FUNCTION public.valor_da_linha(numeric, numeric, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.valor_da_linha(numeric, numeric, numeric) TO authenticated, service_role;

DO $post$
DECLARE
  v_oid oid := to_regprocedure('public.valor_da_linha(numeric,numeric,numeric)');
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'POS FALHOU EXISTE: public.valor_da_linha(numeric,numeric,numeric) nao existe — a porta SQL do total da linha nao foi criada';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = v_oid AND provolatile = 'i' AND proisstrict) THEN
    RAISE EXCEPTION 'POS FALHOU ATRIBUTOS: valor_da_linha nao e IMMUTABLE STRICT — NULL viraria numero ou o planner nao poderia dobrar a constante';
  END IF;
  IF public.valor_da_linha(1.0229, 1.080262) IS DISTINCT FROM 1.10
     OR public.valor_da_linha(1.5, 2.01) IS DISTINCT FROM 3.02
     OR public.valor_da_linha(3, 10.075) IS DISTINCT FROM 30.23
     OR public.valor_da_linha(1, 0.005, 0.01) IS DISTINCT FROM -0.01
     OR public.valor_da_linha(0.5, 2.01, 0.01) IS DISTINCT FROM 1.00
     OR public.valor_da_linha(1, 1, NULL) IS NOT NULL THEN
    RAISE EXCEPTION 'POS FALHOU ANCORAS: valor_da_linha nao reproduz os casos ancora (1,10 · 3,02 · 30,23 · -0,01 · 1,00 · NULL) — o total divergiria do TS';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE') OR has_function_privilege('public', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU ACL ANON: anon/PUBLIC executam valor_da_linha — REVOKE nao pegou nas duas pontas';
  END IF;
  IF NOT has_function_privilege('authenticated', v_oid, 'EXECUTE') OR NOT has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS FALHOU ACL USO: authenticated/service_role nao executam valor_da_linha — as RPCs e edges de pedido nao conseguiriam chama-la';
  END IF;
END
$post$;

COMMIT;
