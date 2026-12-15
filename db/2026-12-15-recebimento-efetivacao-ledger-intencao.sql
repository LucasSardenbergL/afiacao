-- ============================================================
-- Recebimento Fase 1 · PR 1.4 — efetivação única: ledger de INTENÇÃO → RESULTADO
-- Plano: docs/superpowers/plans/2026-12-13-recebimento-estado-da-arte.md (Fase 1, PR 1.4)
-- Histórico: docs/historico/recebimento-1-4-efetivacao-unica.md
-- Money-path (estoque/fiscal): a prova do que o app pediu ao Omie antes de cada escrita.
--
-- Aditiva. `nfe_efetivacao_tentativas` ganha:
--   · fase          'intencao' (gravada ANTES da escrita no Omie, com o payload) | 'resultado';
--                   NOT NULL DEFAULT 'resultado' → as 109 linhas existentes e os escritores antigos
--                   (edge em produção, `omie-nfe-reconcile`) continuam válidos sem mudar nada;
--   · detalhe       jsonb — na intenção do AlterarRecebimento, os itens inteiros (seq, produto, qtd,
--                   unidade de estoque, decisão do 1.1). É contra ELE que a reconciliação confronta o
--                   Omie quando o app já escreveu (Codex P0.3) e que a retomada exige igual (P1.2);
--   · execucao_id / executado_por / versao — quem, qual execução, qual bundle (Codex P1.6).
-- `sucesso` passa a aceitar NULL — e SÓ na intenção, que ainda não tem desfecho. Uma intenção
-- marcada `sucesso=true` contaminaria o funil (db/consultas/recebimento-funil.sql), que conta
-- escrita bem-sucedida por `sucesso` + `operacao`. A CHECK amarra fase × sucesso nos dois sentidos.
--
-- Sem RLS nova: a tabela já tem RLS (staff lê; só service_role grava — a edge).
-- Aplicação: `bun run db:aplicar db/2026-12-15-recebimento-efetivacao-ledger-intencao.sql`
-- (o executor abre a transação; este arquivo NÃO traz BEGIN/COMMIT). Idempotente.
-- ============================================================

-- ── 0. TRAVA → PRE ────────────────────────────────────────────────────────────────────────────
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.nfe_efetivacao_tentativas IN ACCESS EXCLUSIVE MODE;

DO $pre$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'nfe_efetivacao_tentativas' AND column_name = 'sucesso'
       AND data_type = 'boolean'
  ) THEN
    RAISE EXCEPTION 'PRE FALHOU: nfe_efetivacao_tentativas.sucesso ausente ou de outro tipo — o schema não é o do pré-voo';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.nfe_efetivacao_tentativas'::regclass) THEN
    RAISE EXCEPTION 'PRE FALHOU: nfe_efetivacao_tentativas sem RLS — não é a tabela do pré-voo';
  END IF;
END
$pre$;

-- ── 1. Colunas ────────────────────────────────────────────────────────────────────────────────
ALTER TABLE public.nfe_efetivacao_tentativas
  ADD COLUMN IF NOT EXISTS fase text NOT NULL DEFAULT 'resultado',
  ADD COLUMN IF NOT EXISTS detalhe jsonb,
  ADD COLUMN IF NOT EXISTS execucao_id uuid,
  ADD COLUMN IF NOT EXISTS executado_por uuid,
  ADD COLUMN IF NOT EXISTS versao text;

ALTER TABLE public.nfe_efetivacao_tentativas ALTER COLUMN sucesso DROP NOT NULL;

DO $chk$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.nfe_efetivacao_tentativas'::regclass
       AND conname = 'nfe_efetivacao_tentativas_fase_sucesso_check'
  ) THEN
    ALTER TABLE public.nfe_efetivacao_tentativas
      ADD CONSTRAINT nfe_efetivacao_tentativas_fase_sucesso_check
      CHECK (fase IN ('intencao', 'resultado') AND ((fase = 'intencao') = (sucesso IS NULL)));
  END IF;
END
$chk$;

COMMENT ON COLUMN public.nfe_efetivacao_tentativas.fase IS
  'intencao = gravada ANTES da escrita no Omie (payload em detalhe, sucesso NULL); resultado = desfecho (sucesso booleano). PR 1.4.';
COMMENT ON COLUMN public.nfe_efetivacao_tentativas.detalhe IS
  'Payload da intenção (itens: nSequencia, nIdProduto, nQtdeRecebida, unidade_estoque, conversao_status) ou marcas do resultado (indeterminada). PR 1.4.';
COMMENT ON COLUMN public.nfe_efetivacao_tentativas.execucao_id IS 'Uma invocação da edge omie-nfe-recebimento. PR 1.4.';
COMMENT ON COLUMN public.nfe_efetivacao_tentativas.executado_por IS 'auth.users.id de quem disparou (staff). PR 1.4.';
COMMENT ON COLUMN public.nfe_efetivacao_tentativas.versao IS 'VERSAO do bundle da edge que gravou a linha. PR 1.4.';

-- ── 2. PÓS: o estado é o pretendido (aborta o apply inteiro se não) ─────────────────────────────
DO $pos$
DECLARE
  v_n integer;
  v_def text;
BEGIN
  SELECT count(*) INTO v_n FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'nfe_efetivacao_tentativas'
     AND column_name IN ('fase', 'detalhe', 'execucao_id', 'executado_por', 'versao');
  IF v_n IS DISTINCT FROM 5 THEN
    RAISE EXCEPTION 'POS FALHOU: % de 5 colunas novas no ledger', v_n;
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'nfe_efetivacao_tentativas' AND column_name = 'fase'
       AND (is_nullable <> 'NO' OR column_default IS DISTINCT FROM '''resultado''::text')
  ) THEN
    RAISE EXCEPTION 'POS FALHOU: fase não é NOT NULL DEFAULT resultado — escritor antigo quebraria';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'nfe_efetivacao_tentativas' AND column_name = 'sucesso' AND is_nullable <> 'YES'
  ) THEN
    RAISE EXCEPTION 'POS FALHOU: sucesso ainda NOT NULL — a intenção não teria como existir';
  END IF;
  -- Predicado EXATO, não LIKE (Codex código P2.3): uma CHECK pré-existente com o mesmo nome e
  -- predicado unilateral casaria o padrão e o re-apply declararia sucesso sobre a deriva.
  SELECT pg_get_constraintdef(oid) INTO v_def FROM pg_constraint
   WHERE conrelid = 'public.nfe_efetivacao_tentativas'::regclass
     AND conname = 'nfe_efetivacao_tentativas_fase_sucesso_check' AND contype = 'c' AND convalidated;
  IF v_def IS DISTINCT FROM
     'CHECK (((fase = ANY (ARRAY[''intencao''::text, ''resultado''::text])) AND ((fase = ''intencao''::text) = (sucesso IS NULL))))' THEN
    RAISE EXCEPTION 'POS FALHOU: CHECK fase × sucesso ausente, NOT VALID ou com outro predicado (atual: %)', coalesce(v_def, '<nenhuma>');
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.nfe_efetivacao_tentativas'::regclass) THEN
    RAISE EXCEPTION 'POS FALHOU: RLS desligada';
  END IF;
  RAISE NOTICE 'ledger de efetivação: fase/detalhe/execucao_id/executado_por/versao + CHECK fase×sucesso ok';
END
$pos$;
