-- Log não some quando se apaga o registro-pai (P2 que a revisão da 20261226030200 deixou anotado).
--
-- A 20261226030200 tornou ai_decision_audit_log e order_price_history só-inserção para a equipe, mas as duas chaves
-- estrangeiras eram ON DELETE CASCADE: apagar a decisão (ai_decisions) ou a ferramenta (user_tools), o que equipe e dono
-- da ferramenta podem fazer, apagava o log junto. Passam a ON DELETE SET NULL: o vínculo se solta, a linha fica.
--
-- Por que SET NULL e não RESTRICT: apagar o pai é legítimo (cliente remove a própria ferramenta; ai-ops-agent purga as
-- decisões pendentes a cada rodada) e não pode passar a falhar. As duas colunas já aceitam nulo, e usePriceHistory já
-- trata linha sem ferramenta (cai no preço geral do serviço). Limite: o id do pai apagado não fica guardado.
--
-- Medido em prod (psql-ro, 2026-12-26): as duas tabelas de log têm 0 linhas.
-- Prova: db/test-seg-log-sobrevive-ao-pai.sh. Sem BEGIN/COMMIT: a transação é do executor (bun run db:aplicar).

SET LOCAL lock_timeout = '5s';

DO $mig$
DECLARE
  r record;
  v_tipo "char";
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('ai_decision_audit_log', 'ai_decision_audit_log_decision_id_fkey', 'decision_id', 'ai_decisions'),
      ('order_price_history', 'order_price_history_user_tool_id_fkey', 'user_tool_id', 'user_tools')) v(tab, fk, col, pai) LOOP
    SELECT confdeltype INTO v_tipo FROM pg_constraint
     WHERE conrelid = to_regclass('public.' || r.tab) AND conname = r.fk AND contype = 'f'
       AND confrelid = to_regclass('public.' || r.pai);
    IF v_tipo IS NULL THEN
      RAISE EXCEPTION 'PRE: public.% sem a chave % para public.%', r.tab, r.fk, r.pai;
    ELSIF v_tipo = 'c' THEN
      EXECUTE format('ALTER TABLE public.%I DROP CONSTRAINT %I, ADD CONSTRAINT %I FOREIGN KEY (%I) REFERENCES public.%I(id) ON DELETE SET NULL',
                     r.tab, r.fk, r.fk, r.col, r.pai);
    ELSIF v_tipo <> 'n' THEN
      RAISE EXCEPTION 'PRE: chave % com acao de exclusao inesperada (%)', r.fk, v_tipo;
    END IF;
  END LOOP;
END
$mig$;

DO $post$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('ai_decision_audit_log', 'decision_id', 'ai_decisions'),
      ('order_price_history', 'user_tool_id', 'user_tools')) v(tab, col, pai) LOOP
    -- Exatamente uma chave para o pai, validada, que solta o vínculo; nenhuma outra que apague a linha.
    IF (SELECT count(*) FROM pg_constraint WHERE conrelid = to_regclass('public.' || r.tab) AND contype = 'f'
          AND confrelid = to_regclass('public.' || r.pai) AND confdeltype = 'n' AND convalidated) <> 1
       OR EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass('public.' || r.tab) AND contype = 'f' AND confdeltype = 'c') THEN
      RAISE EXCEPTION 'POS: public.% ainda pode sumir com o pai apagado', r.tab;
    END IF;
    -- Com NOT NULL, soltar o vínculo faria a exclusão do pai falhar.
    IF EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = to_regclass('public.' || r.tab) AND attname = r.col AND attnotnull) THEN
      RAISE EXCEPTION 'POS: public.%.% nao aceita nulo', r.tab, r.col;
    END IF;
  END LOOP;
END
$post$;
