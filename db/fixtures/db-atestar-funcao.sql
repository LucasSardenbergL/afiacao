-- fixture do db/test-db-atestar.sh: só uma função (sem GRANT) — a assinatura é a única coisa que separa os overloads
CREATE OR REPLACE FUNCTION public.atestar_f(p_a numeric, p_b numeric DEFAULT 0)
RETURNS numeric LANGUAGE sql STABLE AS $f$ SELECT 1::numeric $f$;
