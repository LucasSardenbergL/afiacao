-- ============================================================
-- cobranca_regua_sombra — Fase 0.3 + 1.2 do programa "cobrança automatizada"
-- (spec docs/superpowers/specs/2026-12-12-cobranca-automatizada-design.md §5/§6).
--
-- O QUE ENTREGA (nada é enviado — sombra):
--   1. public.cobranca_pago_fresco_motivos(company, omie_codigo_lancamento) → text[]
--      e public.cobranca_pago_fresco(...) → boolean. Predicado FAIL-CLOSED: verdadeiro só com
--      array vazio. Qualquer sinal ausente vira MOTIVO (ausente = NÃO-pago-confirmado ≠ não-pago).
--   2. public.cobranca_plano (+ _titulo, + _rodada) — ledger do "o que seria enviado hoje" por CONTA
--      (cliente × empresa credora) e dia, com o motivo de cada bloqueio (denominador do sensor).
--   3. public.cobranca_plano_gerar() — writer ÚNICO do ledger (cron diário, migration _cron).
--   4. public.cobranca_plano_reivindicar(plano_id) — reivindicação atômica que o envio da Fase 2
--      vai chamar: revalida o pago fresco NO INSTANTE do disparo e respeita o kill-switch.
--   5. public.cobranca_regua_config — 1 linha por empresa; envio_ativo nasce FALSE (kill-switch).
--
-- VERDADE DO PAGO (medido na prod em 12/12/2026, psql-ro):
--   * fin_contas_receber.data_recebimento é sempre NULL (o LIST do Omie não traz baixa) e a baixa de
--     boleto no Omie é MANUAL desde 30/06 (p90 7 d, p95 16 d). Logo "aberto no espelho" NÃO prova
--     "não pago". O predicado exige a ATESTAÇÃO de baixa automática por empresa
--     (cobranca_regua_config.baixa_automatica_desde — Fase 0.1, API nativa Omie↔Itaú/Bolecode,
--     só para títulos EMITIDOS a partir dessa data) → senão 'baixa_manual'.
--   * Frescor do espelho: só ciclo COMPLETO conta (fin_sync_log.results.<empresa>.complete = true —
--     'complete' no status também marca fatia paginada); o frescor é o INÍCIO do ciclo mais recente
--     (≈ fim do ciclo completo anterior) em ≤ frescor_horas, para o CR e para os movimentos.
--   * Baixa parcial/pendente: status 'PAGTO PARCIAL'/'PARCIAL', saldo ≠ documento, valor_recebido ≠ 0,
--     data_recebimento preenchida ou qualquer movimento de baixa (BAXR/APBR ou omie_ncodbaixa) → bloqueia.
--   * Liquidação candidata sem baixa (webhook perdido, título de mesmo valor): crédito no extrato
--     (banco_extrato_linha 'C') da empresa com valor = saldo ou = documento, desde a emissão. Qualquer
--     crédito de mesmo valor BLOQUEIA, mesmo que seja de outro título (precisão > recall). O extrato
--     precisa de COBERTURA CONTÍNUA por arquivo aceito (períodos da F1) da emissão até hoje − defasagem.
--   * Confirmação bancária POR TÍTULO (F2 do programa bancário — NÃO existe na main): sem ela,
--     'conciliacao_por_titulo_ausente'. Pagamento agrupado (1 crédito = T1+T2) não casa por valor; só a
--     F2 fecha esse buraco (achado P0 do Codex). O stub private.cobranca_conciliacao_titulo_ok é o ponto
--     que a F2 substitui.
--     Hoje o predicado é FALSO para tudo. É o estado honesto; o ledger mostra os motivos que sobram
--     à medida que a Fase 0 anda.
--
-- CONTA (nível do plano): 1 linha por (company, omie_codigo_cliente, dia) = no máximo 1 comunicação
-- por conta por dia, entre canais (chave de idempotência conta+dia, NÃO marco). Casamento por
-- (company, omie_codigo_cliente), nunca por CNPJ (3 CNPJs = 3 credores). Bloqueios de conta:
-- caso aberto em promessa/pago_informado/negociado/disputa, promessa vigente, dívida > 180 d,
-- sem contato verificado (Fase 1.1 ainda não existe ⇒ sempre bloqueia; o stub
-- private.cobranca_contato_verificado é o ponto que a 1.1 substitui) e nenhum título pago fresco.
--
-- MARCOS: D−3 (vence em 3 dias corridos) e D+7 (venceu há 7). Pré-vencimento também exige o pago
-- fresco (cliente paga adiantado). Dia = America/Sao_Paulo.
--
-- 1 ESCRITOR: só cobranca_plano_gerar insere plano/título/rodada; só cobranca_plano_reivindicar muda
-- o estado. Nenhuma policy de escrita; authenticated só lê (carteira completa ou operador ativo).
-- Re-rodar no mesmo dia NÃO duplica nem reescreve (ON CONFLICT DO NOTHING; a 1ª foto do dia vale).
--
-- Objetos NOVOS (pré-voo na prod 12/12: nenhum existe) ⇒ sem pg_get_functiondef a comparar.
-- Caminho de apply: `bun run db:aplicar` (sem BEGIN/COMMIT — a transação é do executor).
-- Prova PG17 com falsificação: db/test-cobranca-regua-sombra.sh.
-- ============================================================

-- ------------------------------------------------------------
-- 1) Config por empresa (kill-switch nasce desligado)
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.cobranca_regua_config (
  company text PRIMARY KEY CHECK (company IN ('oben', 'colacor', 'colacor_sc')),
  envio_ativo boolean NOT NULL DEFAULT false,
  -- frescor = INÍCIO do ciclo completo mais recente (≈ fim do ciclo completo anterior). Medido 12/12: o ciclo
  -- de movimentos fecha a cada 6–18 h por empresa ⇒ 36 h. Configurável, nunca acima de 72.
  frescor_horas integer NOT NULL DEFAULT 36 CHECK (frescor_horas BETWEEN 1 AND 72),
  extrato_defasagem_max_dias integer NOT NULL DEFAULT 1 CHECK (extrato_defasagem_max_dias BETWEEN 0 AND 7),
  -- atestação finita e posterior à suspensão da integração Omie↔Itaú (30/06/2026).
  baixa_automatica_desde date CHECK (baixa_automatica_desde IS NULL
                                     OR (isfinite(baixa_automatica_desde) AND baixa_automatica_desde >= DATE '2026-06-30')),
  atualizado_em timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.cobranca_regua_config IS
  'cobranca_regua_sombra: 1 linha por empresa credora. envio_ativo = kill-switch (default false). baixa_automatica_desde = atestação da Fase 0.1 (API nativa Omie↔Itaú) — títulos emitidos antes continuam ''baixa_manual''.';
INSERT INTO public.cobranca_regua_config (company) VALUES ('oben'), ('colacor'), ('colacor_sc')
ON CONFLICT (company) DO NOTHING;

-- ------------------------------------------------------------
-- 2) Ledger
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.cobranca_plano (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company text NOT NULL CHECK (company IN ('oben', 'colacor', 'colacor_sc')),
  omie_codigo_cliente bigint NOT NULL CHECK (omie_codigo_cliente > 0),
  dia date NOT NULL,
  modo text NOT NULL DEFAULT 'sombra' CHECK (modo IN ('sombra')),
  estado text NOT NULL CHECK (estado IN ('planejado', 'bloqueado', 'cancelado_revalidacao', 'reivindicado')),
  marcos text[] NOT NULL CHECK (cardinality(marcos) > 0 AND marcos <@ ARRAY['D-3', 'D+7']),
  -- marcos só dos títulos ELEGÍVEIS (um D+7 bloqueado não vira motivo de mensagem)
  marcos_elegiveis text[] NOT NULL DEFAULT '{}' CHECK (marcos_elegiveis <@ marcos),
  motivos text[] NOT NULL DEFAULT '{}',
  n_titulos integer NOT NULL CHECK (n_titulos > 0),
  n_titulos_elegiveis integer NOT NULL CHECK (n_titulos_elegiveis >= 0 AND n_titulos_elegiveis <= n_titulos),
  valor_elegivel numeric CHECK (valor_elegivel IS NULL OR (valor_elegivel <> 'NaN' AND valor_elegivel > 0)),
  gerado_em timestamptz NOT NULL DEFAULT now(),
  revalidado_em timestamptz,
  revalidacao_motivos text[],
  reivindicado_em timestamptz,
  CONSTRAINT cobranca_plano_conta_dia_key UNIQUE (company, omie_codigo_cliente, dia),
  -- 'planejado' (= seria enviado) só sem nenhum motivo e com ≥ 1 título elegível de valor positivo.
  CONSTRAINT cobranca_plano_planejado_coerente CHECK (
    estado <> 'planejado' OR (cardinality(motivos) = 0 AND n_titulos_elegiveis > 0 AND valor_elegivel IS NOT NULL
                              AND cardinality(marcos_elegiveis) > 0)),
  CONSTRAINT cobranca_plano_bloqueado_coerente CHECK (estado <> 'bloqueado' OR cardinality(motivos) > 0),
  CONSTRAINT cobranca_plano_reivindicado_coerente CHECK ((estado = 'reivindicado') = (reivindicado_em IS NOT NULL))
);
COMMENT ON TABLE public.cobranca_plano IS
  'cobranca_regua_sombra: plano do dia por conta (cliente × credor). Chave conta+dia = no máximo 1 comunicação/conta/dia. Writer único: cobranca_plano_gerar; estado só por cobranca_plano_reivindicar.';
CREATE INDEX IF NOT EXISTS idx_cobranca_plano_dia ON public.cobranca_plano (dia, company);

CREATE TABLE IF NOT EXISTS public.cobranca_plano_titulo (
  plano_id uuid NOT NULL REFERENCES public.cobranca_plano(id),
  company text NOT NULL,
  omie_codigo_lancamento bigint NOT NULL,
  marco text NOT NULL CHECK (marco IN ('D-3', 'D+7')),
  data_vencimento date NOT NULL,
  saldo numeric,
  motivos text[] NOT NULL,
  elegivel boolean GENERATED ALWAYS AS (cardinality(motivos) = 0) STORED,
  PRIMARY KEY (plano_id, omie_codigo_lancamento)
);
COMMENT ON TABLE public.cobranca_plano_titulo IS
  'cobranca_regua_sombra: títulos de cada plano com os motivos do predicado cobranca_pago_fresco_motivos no momento da geração (vazio = elegível).';

CREATE TABLE IF NOT EXISTS public.cobranca_plano_rodada (
  dia date PRIMARY KEY,
  primeira_em timestamptz NOT NULL DEFAULT now(),
  ultima_em timestamptz NOT NULL DEFAULT now(),
  n_rodadas integer NOT NULL DEFAULT 1 CHECK (n_rodadas > 0),
  contas_novas integer NOT NULL DEFAULT 0 CHECK (contas_novas >= 0),
  titulos_novos integer NOT NULL DEFAULT 0 CHECK (titulos_novos >= 0)
);
COMMENT ON TABLE public.cobranca_plano_rodada IS
  'cobranca_regua_sombra: prova de que o gerador RODOU no dia (dia sem título em marco ≠ cron parado).';

ALTER TABLE public.cobranca_regua_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cobranca_plano ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cobranca_plano_titulo ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cobranca_plano_rodada ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.cobranca_regua_config, public.cobranca_plano, public.cobranca_plano_titulo,
  public.cobranca_plano_rodada FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.cobranca_regua_config, public.cobranca_plano, public.cobranca_plano_titulo,
  public.cobranca_plano_rodada TO authenticated;
-- service_role só LÊ: a escrita é exclusiva das RPCs SECURITY DEFINER (dono = postgres). Config se muda no SQL Editor.
REVOKE ALL ON TABLE public.cobranca_regua_config, public.cobranca_plano, public.cobranca_plano_titulo,
  public.cobranca_plano_rodada FROM service_role;
GRANT SELECT ON TABLE public.cobranca_regua_config, public.cobranca_plano, public.cobranca_plano_titulo,
  public.cobranca_plano_rodada TO service_role;

-- Leitura: carteira completa (gestão). Sem policy de escrita. NÃO usar private.cobranca_operador_ativo aqui:
-- ele é fechado para authenticated (20261211100000_cobranca_operador.sql:113) e a policy roda com o privilégio
-- do invocador ⇒ 42501. O operador ganha leitura quando houver tela (Fase 1.3), por wrapper próprio.
DROP POLICY IF EXISTS cobranca_regua_config_select ON public.cobranca_regua_config;
CREATE POLICY cobranca_regua_config_select ON public.cobranca_regua_config FOR SELECT TO authenticated
  USING (coalesce((SELECT private.pode_ver_carteira_completa((SELECT auth.uid()))), false));
DROP POLICY IF EXISTS cobranca_plano_select ON public.cobranca_plano;
CREATE POLICY cobranca_plano_select ON public.cobranca_plano FOR SELECT TO authenticated
  USING (coalesce((SELECT private.pode_ver_carteira_completa((SELECT auth.uid()))), false));
DROP POLICY IF EXISTS cobranca_plano_titulo_select ON public.cobranca_plano_titulo;
CREATE POLICY cobranca_plano_titulo_select ON public.cobranca_plano_titulo FOR SELECT TO authenticated
  USING (coalesce((SELECT private.pode_ver_carteira_completa((SELECT auth.uid()))), false));
DROP POLICY IF EXISTS cobranca_plano_rodada_select ON public.cobranca_plano_rodada;
CREATE POLICY cobranca_plano_rodada_select ON public.cobranca_plano_rodada FOR SELECT TO authenticated
  USING (coalesce((SELECT private.pode_ver_carteira_completa((SELECT auth.uid()))), false));

-- ------------------------------------------------------------
-- 3) Predicado do pago fresco (por título) — fail-closed
-- ------------------------------------------------------------
-- Stub da F2 do programa bancário (conciliação por título: 'ja_registrado' / 'baixa_proposta' — spec
-- 2026-11-20-integracao-bancaria-itau-design.md). Ainda NÃO existe ⇒ nenhum título tem a confirmação bancária
-- vigente e o predicado é FALSO para todos ('conciliacao_por_titulo_ausente'). Achado P0 do Codex: a atestação
-- baixa_automatica_desde é necessária e INSUFICIENTE — 1 crédito agrupado (T1+T2) com webhook perdido não casa
-- com nenhum valor individual. A F2 substitui ESTE corpo; os demais motivos ficam como diagnóstico da sombra.
CREATE OR REPLACE FUNCTION private.cobranca_conciliacao_titulo_ok(p_company text, p_omie_codigo_lancamento bigint)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT false
$fn$;

-- Ciclo COMPLETO de sync por empresa: o fin_sync_log grava status='complete' também para fatias paginadas
-- (medido 12/12: 515/557 de sync_movimentacoes em 7 d com results.<empresa>.complete=false). Só conta linha
-- com results.<empresa>.complete = true e completed_at ≤ now(). O frescor é o INÍCIO do ciclo mais recente,
-- aproximado (para baixo) pelo fim do ciclo completo ANTERIOR. Sem 2 ciclos completos ⇒ NULL ⇒ velho.
-- 'sync_all' fica de fora: forma de results não medida (fail-closed).
-- ⚠️ P1 (Codex 2ª rodada) ANTES de ligar o envio: cursor não gravado pode fechar o mesmo ciclo 2× com
-- complete=true, e janela manual também completa. Exigir ausencia.marcou (movimentos) e fin_cr_incremental_ok (CR).
-- Nesta fatia o predicado segue falso pela F2 ausente.
CREATE OR REPLACE FUNCTION private.cobranca_sync_ciclo_inicio(p_company text, p_action text)
RETURNS timestamptz
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT l.completed_at
    FROM public.fin_sync_log l
   WHERE l.status = 'complete' AND l.action = p_action
     AND p_company = ANY (l.companies)
     AND (l.results -> p_company ->> 'complete') = 'true'
     AND l.completed_at IS NOT NULL AND isfinite(l.completed_at) AND l.completed_at <= now()
   ORDER BY l.completed_at DESC
   OFFSET 1 LIMIT 1
$fn$;

CREATE OR REPLACE FUNCTION public.cobranca_pago_fresco_motivos(p_company text, p_omie_codigo_lancamento bigint)
RETURNS text[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  c public.cobranca_regua_config%ROWTYPE;
  r public.fin_contas_receber%ROWTYPE;
  m text[] := '{}';
  v_valor_ok boolean;
  v_datas_ok boolean;
  v_ini timestamptz;
BEGIN
  SELECT * INTO c FROM public.cobranca_regua_config WHERE company = p_company;
  IF NOT FOUND THEN
    RETURN ARRAY['config_ausente'];
  END IF;
  SELECT * INTO r FROM public.fin_contas_receber
   WHERE company = p_company AND omie_codigo_lancamento = p_omie_codigo_lancamento;
  IF NOT FOUND THEN
    RETURN ARRAY['titulo_ausente'];
  END IF;

  IF r.ausente_omie_desde IS NOT NULL THEN
    m := array_append(m, 'titulo_ausente_omie');
  END IF;

  -- Status: só o vocabulário NATIVO de aberto passa. 'ABERTO'/'VENCIDO' são fallback do ingest.
  IF r.status_titulo IN ('RECEBIDO', 'PAGO', 'LIQUIDADO', 'CANCELADO') THEN
    m := array_append(m, 'titulo_fechado');
  ELSIF r.status_titulo IN ('PAGTO PARCIAL', 'PARCIAL') THEN
    m := array_append(m, 'pagamento_parcial');
  ELSIF r.status_titulo IS NULL OR r.status_titulo NOT IN ('A VENCER', 'VENCE HOJE', 'ATRASADO') THEN
    m := array_append(m, 'status_ambiguo');
  END IF;

  -- Valor: documento e saldo finitos e positivos. saldo = documento − coalesce(recebido, 0) (coluna gerada).
  v_valor_ok := r.valor_documento IS NOT NULL AND r.valor_documento <> 'NaN' AND r.valor_documento < 'Infinity'
                AND r.valor_documento > 0
                AND r.saldo IS NOT NULL AND r.saldo <> 'NaN' AND r.saldo < 'Infinity' AND r.saldo > 0;
  IF NOT v_valor_ok THEN
    m := array_append(m, 'saldo_invalido');
  ELSIF r.saldo > r.valor_documento THEN
    m := array_append(m, 'saldo_incoerente');
  ELSIF r.saldo < r.valor_documento OR r.valor_recebido IS DISTINCT FROM 0 THEN
    IF NOT ('pagamento_parcial' = ANY (m)) THEN
      m := array_append(m, 'pagamento_parcial');
    END IF;
  END IF;

  -- Datas: emissão e vencimento finitos, emissão ≤ hoje e ≤ vencimento.
  v_datas_ok := r.data_emissao IS NOT NULL AND isfinite(r.data_emissao) AND r.data_emissao <= v_hoje
                AND r.data_vencimento IS NOT NULL AND isfinite(r.data_vencimento)
                AND r.data_emissao <= r.data_vencimento;
  IF NOT v_datas_ok THEN
    m := array_append(m, 'datas_incoerentes');
  END IF;

  -- Qualquer sinal de baixa do título (inclusive cancelada/ausente: conservador).
  IF r.data_recebimento IS NOT NULL
     OR EXISTS (SELECT 1 FROM public.fin_movimentacoes mv
                 WHERE mv.company = p_company AND mv.omie_codigo_lancamento = p_omie_codigo_lancamento
                   AND (mv.omie_ncodbaixa IS NOT NULL OR mv.natureza IN ('BAXR', 'APBR')
                        OR mv.resumo_liquidado IS TRUE OR mv.resumo_val_pago > 0)) THEN
    m := array_append(m, 'baixa_registrada');
  END IF;

  v_ini := private.cobranca_sync_ciclo_inicio(p_company, 'sync_contas_receber');
  IF v_ini IS NULL OR v_ini <= now() - make_interval(hours => c.frescor_horas) THEN
    m := array_append(m, 'espelho_cr_velho');
  END IF;
  v_ini := private.cobranca_sync_ciclo_inicio(p_company, 'sync_movimentacoes');
  IF v_ini IS NULL OR v_ini <= now() - make_interval(hours => c.frescor_horas) THEN
    m := array_append(m, 'movimentos_velhos');
  END IF;

  -- Fase 0.1: baixa automática atestada e título emitido sob ela. Atestação finita é CHECK da config; atestação
  -- futura cai aqui sozinha (emissão ≥ atestação > hoje ⇒ datas incoerentes).
  IF c.baixa_automatica_desde IS NULL OR NOT v_datas_ok OR r.data_emissao < c.baixa_automatica_desde THEN
    m := array_append(m, 'baixa_manual');
  END IF;

  -- Extrato: conta ativa e COBERTURA CONTÍNUA por arquivo aceito (períodos da F1, não max(data) das linhas)
  -- de cada dia entre a emissão e hoje − defasagem. Arquivo com período no futuro não conta.
  IF NOT EXISTS (SELECT 1 FROM public.banco_conta bc WHERE bc.company = p_company AND bc.ativo) THEN
    m := array_append(m, 'extrato_sem_conta');
  ELSIF NOT v_datas_ok OR r.data_emissao > v_hoje - c.extrato_defasagem_max_dias OR EXISTS (
          SELECT 1 FROM public.banco_conta bc
           CROSS JOIN LATERAL generate_series(r.data_emissao, v_hoje - c.extrato_defasagem_max_dias, interval '1 day') g(d)
           WHERE bc.company = p_company AND bc.ativo
             AND NOT EXISTS (SELECT 1 FROM public.banco_extrato_arquivo a
                              WHERE a.banco_conta_id = bc.id AND a.status = 'aceito'
                                AND a.periodo_fim <= v_hoje
                                AND g.d::date BETWEEN a.periodo_inicio AND a.periodo_fim)) THEN
    m := array_append(m, 'extrato_sem_cobertura');
  END IF;

  -- Liquidação candidata sem baixa: crédito de mesmo valor (saldo ou documento) desde a emissão.
  IF v_valor_ok AND EXISTS (
       SELECT 1 FROM public.banco_extrato_linha l
        WHERE l.company = p_company AND l.sentido = 'C'
          AND l.data >= CASE WHEN v_datas_ok THEN r.data_emissao ELSE v_hoje - 365 END
          AND (l.valor_centavos = round(r.saldo * 100)::bigint
               OR l.valor_centavos = round(r.valor_documento * 100)::bigint)) THEN
    m := array_append(m, 'liquidacao_candidata');
  END IF;

  -- Confirmação bancária por título (F2). Ausente ⇒ falso.
  IF NOT coalesce(private.cobranca_conciliacao_titulo_ok(p_company, p_omie_codigo_lancamento), false) THEN
    m := array_append(m, 'conciliacao_por_titulo_ausente');
  END IF;

  RETURN m;
END
$fn$;
COMMENT ON FUNCTION public.cobranca_pago_fresco_motivos(text, bigint) IS
  'cobranca_regua_sombra: motivos pelos quais o título NÃO tem pago fresco confirmado (vazio = pode entrar no plano). Fail-closed.';

CREATE OR REPLACE FUNCTION public.cobranca_pago_fresco(p_company text, p_omie_codigo_lancamento bigint)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT coalesce(cardinality(public.cobranca_pago_fresco_motivos(p_company, p_omie_codigo_lancamento)) = 0, false)
$fn$;

-- ------------------------------------------------------------
-- 4) Motivos de CONTA
-- ------------------------------------------------------------
-- Stub da Fase 1.1 (contato financeiro verificado): até lá, NINGUÉM tem contato verificado.
-- Sem fallback ao perfil/Omie (spec §6 1.1). A 1.1 substitui ESTE corpo.
CREATE OR REPLACE FUNCTION private.cobranca_contato_verificado(p_company text, p_codigo bigint)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT false
$fn$;

CREATE OR REPLACE FUNCTION private.cobranca_conta_motivos(p_company text, p_codigo bigint, p_hoje date)
RETURNS text[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  m text[] := '{}';
  v_estado text;
BEGIN
  SELECT cc.estado INTO v_estado FROM public.cobranca_caso cc
   WHERE cc.company = p_company AND cc.omie_codigo_cliente = p_codigo AND cc.fechado_em IS NULL;
  IF v_estado IN ('promessa', 'pago_informado', 'negociado', 'disputa') THEN
    m := array_append(m, 'caso_' || v_estado);
  END IF;
  IF EXISTS (SELECT 1 FROM public.cobranca_promessa pr
               JOIN public.cobranca_caso cc ON cc.id = pr.caso_id
              WHERE cc.company = p_company AND cc.omie_codigo_cliente = p_codigo AND cc.fechado_em IS NULL
                AND pr.substituida_em IS NULL AND pr.data_prometida >= p_hoje) THEN
    m := array_append(m, 'promessa_vigente');
  END IF;
  IF EXISTS (SELECT 1 FROM public.fin_contas_receber r
              WHERE r.company = p_company AND r.omie_codigo_cliente = p_codigo
                AND (r.status_titulo IS NULL OR r.status_titulo NOT IN ('RECEBIDO', 'PAGO', 'LIQUIDADO', 'CANCELADO'))
                AND r.data_vencimento < p_hoje - 180
                AND (r.saldo IS NULL OR r.saldo <> 0)) THEN
    m := array_append(m, 'divida_antiga');
  END IF;
  IF NOT coalesce(private.cobranca_contato_verificado(p_company, p_codigo), false) THEN
    m := array_append(m, 'sem_contato_verificado');
  END IF;
  RETURN m;
END
$fn$;

-- ------------------------------------------------------------
-- 5) Gerador (writer único) — idempotente por conta+dia
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cobranca_plano_gerar()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_contas integer;
  v_titulos integer;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('cobranca_plano_gerar'));

  WITH alvo AS (
    SELECT r.company, r.omie_codigo_cliente, r.omie_codigo_lancamento, r.data_vencimento, r.saldo,
           CASE WHEN r.data_vencimento = v_hoje + 3 THEN 'D-3' ELSE 'D+7' END AS marco
      FROM public.fin_contas_receber r
      JOIN public.cobranca_regua_config cfg ON cfg.company = r.company
     WHERE r.omie_codigo_cliente > 0
       AND r.data_vencimento IN (v_hoje + 3, v_hoje - 7)
       AND (r.status_titulo IS NULL OR r.status_titulo NOT IN ('RECEBIDO', 'PAGO', 'LIQUIDADO', 'CANCELADO'))
  ), tit AS (
    SELECT a.*, public.cobranca_pago_fresco_motivos(a.company, a.omie_codigo_lancamento) AS motivos FROM alvo a
  ), conta AS (
    SELECT t.company, t.omie_codigo_cliente,
           array_agg(DISTINCT t.marco ORDER BY t.marco) AS marcos,
           count(*)::integer AS n,
           (count(*) FILTER (WHERE cardinality(t.motivos) = 0))::integer AS n_eleg,
           coalesce(array_agg(DISTINCT t.marco ORDER BY t.marco) FILTER (WHERE cardinality(t.motivos) = 0), '{}') AS marcos_eleg,
           sum(t.saldo) FILTER (WHERE cardinality(t.motivos) = 0) AS valor_eleg
      FROM tit t GROUP BY t.company, t.omie_codigo_cliente
  ), conta_m AS (
    SELECT c.*, private.cobranca_conta_motivos(c.company, c.omie_codigo_cliente, v_hoje)
                || CASE WHEN c.n_eleg = 0 THEN ARRAY['nenhum_titulo_pago_fresco'] ELSE '{}'::text[] END AS motivos
      FROM conta c
  ), ins AS (
    INSERT INTO public.cobranca_plano (company, omie_codigo_cliente, dia, estado, marcos, marcos_elegiveis, motivos,
                                       n_titulos, n_titulos_elegiveis, valor_elegivel)
    SELECT cm.company, cm.omie_codigo_cliente, v_hoje,
           CASE WHEN cardinality(cm.motivos) = 0 THEN 'planejado' ELSE 'bloqueado' END,
           cm.marcos, cm.marcos_eleg, cm.motivos, cm.n, cm.n_eleg, cm.valor_eleg
      FROM conta_m cm
    ON CONFLICT (company, omie_codigo_cliente, dia) DO NOTHING
    RETURNING id, company, omie_codigo_cliente
  ), tins AS (
    INSERT INTO public.cobranca_plano_titulo (plano_id, company, omie_codigo_lancamento, marco, data_vencimento, saldo, motivos)
    SELECT i.id, t.company, t.omie_codigo_lancamento, t.marco, t.data_vencimento, t.saldo, t.motivos
      FROM ins i JOIN tit t ON t.company = i.company AND t.omie_codigo_cliente = i.omie_codigo_cliente
    RETURNING 1
  )
  SELECT (SELECT count(*) FROM ins)::integer, (SELECT count(*) FROM tins)::integer INTO v_contas, v_titulos;

  INSERT INTO public.cobranca_plano_rodada AS rd (dia, contas_novas, titulos_novos)
  VALUES (v_hoje, v_contas, v_titulos)
  ON CONFLICT (dia) DO UPDATE
    SET ultima_em = now(), n_rodadas = rd.n_rodadas + 1,
        contas_novas = rd.contas_novas + EXCLUDED.contas_novas,
        titulos_novos = rd.titulos_novos + EXCLUDED.titulos_novos;

  RETURN jsonb_build_object('dia', v_hoje, 'contas_novas', v_contas, 'titulos_novos', v_titulos, 'modo', 'sombra');
END
$fn$;

-- ------------------------------------------------------------
-- 6) Reivindicação atômica (consumida pelo envio da Fase 2)
-- ------------------------------------------------------------
-- Retorno: 'inexistente' | 'estado_<estado>' | 'plano_de_outro_dia' | 'cancelado_revalidacao' |
--          'kill_switch' | 'reivindicado'. Revalida ANTES do kill-switch: baixa entre o plano e o
-- disparo cancela o plano (a mensagem mudaria) — o dia seguinte gera de novo.
-- Timeout após o envio = indeterminado, sem retry automático: a Fase 2 acrescenta os estados
-- pós-envio; 'reivindicado' nunca volta a 'planejado'.
-- ⚠️ Obrigação da Fase 2 (Codex P1): o FOR UPDATE é sobre o plano; o sync da baixa não participa desse lock.
-- Uma baixa confirmada entre a revalidação e o envio externo não é vista aqui — o envio revalida de novo
-- imediatamente antes da chamada externa (e o predicado segue falso enquanto faltar a F2).
CREATE OR REPLACE FUNCTION public.cobranca_plano_reivindicar(p_plano_id uuid)
RETURNS text
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_hoje date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  p public.cobranca_plano%ROWTYPE;
  v_motivos text[] := '{}';
  v_tit record;
  v_ativo boolean;
BEGIN
  SELECT * INTO p FROM public.cobranca_plano WHERE id = p_plano_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN 'inexistente';
  END IF;
  IF p.estado <> 'planejado' THEN
    RETURN 'estado_' || p.estado;
  END IF;
  IF p.dia <> v_hoje THEN
    RETURN 'plano_de_outro_dia';
  END IF;

  FOR v_tit IN SELECT t.omie_codigo_lancamento, t.data_vencimento, t.saldo FROM public.cobranca_plano_titulo t
                WHERE t.plano_id = p.id AND t.elegivel LOOP
    v_motivos := v_motivos || public.cobranca_pago_fresco_motivos(p.company, v_tit.omie_codigo_lancamento);
    -- o título congelado no plano tem de ser o MESMO no CR de agora (cliente, vencimento, saldo)
    IF NOT EXISTS (SELECT 1 FROM public.fin_contas_receber r
                    WHERE r.company = p.company AND r.omie_codigo_lancamento = v_tit.omie_codigo_lancamento
                      AND r.omie_codigo_cliente IS NOT DISTINCT FROM p.omie_codigo_cliente
                      AND r.data_vencimento IS NOT DISTINCT FROM v_tit.data_vencimento
                      AND r.saldo IS NOT DISTINCT FROM v_tit.saldo) THEN
      v_motivos := array_append(v_motivos, 'titulo_mudou');
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.cobranca_plano_titulo t WHERE t.plano_id = p.id AND t.elegivel)
     IS DISTINCT FROM p.n_titulos_elegiveis::bigint OR p.n_titulos_elegiveis = 0 THEN
    v_motivos := array_append(v_motivos, 'plano_incoerente');
  END IF;
  v_motivos := v_motivos || private.cobranca_conta_motivos(p.company, p.omie_codigo_cliente, v_hoje);

  IF cardinality(v_motivos) > 0 THEN
    UPDATE public.cobranca_plano
       SET estado = 'cancelado_revalidacao', revalidado_em = now(),
           revalidacao_motivos = ARRAY(SELECT DISTINCT x FROM unnest(v_motivos) x ORDER BY x)
     WHERE id = p.id;
    RETURN 'cancelado_revalidacao';
  END IF;

  SELECT cfg.envio_ativo INTO v_ativo FROM public.cobranca_regua_config cfg WHERE cfg.company = p.company;
  IF NOT coalesce(v_ativo, false) THEN
    RETURN 'kill_switch';
  END IF;

  UPDATE public.cobranca_plano SET estado = 'reivindicado', reivindicado_em = now(), revalidado_em = now()
   WHERE id = p.id;
  RETURN 'reivindicado';
END
$fn$;

-- ------------------------------------------------------------
-- 7) ACL: só service_role (e o dono, que roda o cron). Duas pontas: PUBLIC e anon.
-- ------------------------------------------------------------
REVOKE ALL ON FUNCTION public.cobranca_pago_fresco_motivos(text, bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cobranca_pago_fresco(text, bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.cobranca_contato_verificado(text, bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.cobranca_conciliacao_titulo_ok(text, bigint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.cobranca_sync_ciclo_inicio(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.cobranca_conta_motivos(text, bigint, date) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cobranca_plano_gerar() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cobranca_plano_reivindicar(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cobranca_pago_fresco_motivos(text, bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.cobranca_pago_fresco(text, bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.cobranca_plano_gerar() TO service_role;
GRANT EXECUTE ON FUNCTION public.cobranca_plano_reivindicar(uuid) TO service_role;

-- ------------------------------------------------------------
-- PÓS (postcondição positiva)
-- ------------------------------------------------------------
DO $post$
DECLARE
  f text;
  t text;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.cobranca_pago_fresco_motivos(text,bigint)', 'public.cobranca_pago_fresco(text,bigint)',
                           'private.cobranca_contato_verificado(text,bigint)', 'private.cobranca_conta_motivos(text,bigint,date)',
                           'private.cobranca_conciliacao_titulo_ok(text,bigint)', 'private.cobranca_sync_ciclo_inicio(text,text)',
                           'public.cobranca_plano_gerar()', 'public.cobranca_plano_reivindicar(uuid)'] LOOP
    IF has_function_privilege('anon', f, 'EXECUTE') OR has_function_privilege('authenticated', f, 'EXECUTE') THEN
      RAISE EXCEPTION 'PÓS FALHOU: % executável por anon/authenticated', f;
    END IF;
  END LOOP;
  FOREACH t IN ARRAY ARRAY['cobranca_regua_config', 'cobranca_plano', 'cobranca_plano_titulo', 'cobranca_plano_rodada'] LOOP
    IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class c
             WHERE c.oid = to_regclass('public.' || t)) THEN
      RAISE EXCEPTION 'PÓS FALHOU: RLS desligada em %', t;
    END IF;
    IF has_table_privilege('anon', 'public.' || t, 'SELECT') THEN
      RAISE EXCEPTION 'PÓS FALHOU: anon lê %', t;
    END IF;
    IF has_table_privilege('service_role', 'public.' || t, 'INSERT, UPDATE, DELETE, TRUNCATE')
       OR has_table_privilege('authenticated', 'public.' || t, 'INSERT, UPDATE, DELETE, TRUNCATE') THEN
      RAISE EXCEPTION 'PÓS FALHOU: escrita direta em % fora das RPCs', t;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.cobranca_regua_config WHERE NOT envio_ativo) <> 3 THEN
    RAISE EXCEPTION 'PÓS FALHOU: kill-switch não nasceu desligado nas 3 empresas';
  END IF;
  RAISE NOTICE 'cobranca_regua_sombra: PÓS OK';
END
$post$;
