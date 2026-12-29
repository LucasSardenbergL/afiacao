-- ============================================================
-- Agente de pedido por WhatsApp: a releitura que falhou pesa no acerto da Sombra
--
-- Uma entrada lida como 'nao_pedido' que recebe mensagem nova e cuja releitura falha guarda o resultado antigo e ganha
-- motivo (private.agente_pedido_desistir e public.agente_pedido_gravar_resultado). A medição a tirava da conta como "não é
-- pedido": se virou pedido no Omie, o acerto saía maior que o real. Agora ela conta como não lida, e o pedido é faltou.
--
-- Só a função muda, na condição do universo e na das linhas que valem; o resto do corpo é o vivo em produção (md5 6fe97ee28f487b59145eb71bed5904e5, 2026-12-29).
-- A consulta db/consultas/agente-pedido-sombra.sql acompanha: o "pedido perdido" só olha a entrada que a função não contou.
--
-- Caminho de apply: `bun run db:aplicar` (a transação é do executor; este arquivo não traz BEGIN/COMMIT).
-- Prova executada: db/test-agente-pedido-sombra.sh.
-- ============================================================

-- Trava antes de ler: sem ela, outra sessão troca a função entre a PRE e o CREATE e é apagada calada. COST, e não STABLE,
-- porque a volatilidade é conferida abaixo e a trava a reescreveria.
DO $trava$
BEGIN
  IF to_regprocedure('public.agente_pedido_sombra_linhas(date, date)') IS NULL THEN  -- sem função não há o que travar
    RAISE EXCEPTION 'PRE_SOMBRA_RELEITURA_FALHOU: a função da F1.9 não existe';
  END IF;
  ALTER FUNCTION public.agente_pedido_sombra_linhas(date, date) COST 100;
END
$trava$;

DO $pre$
DECLARE
  v_md5 text := (SELECT md5(p.prosrc) FROM pg_catalog.pg_proc p
                  WHERE p.oid = to_regprocedure('public.agente_pedido_sombra_linhas(date, date)')
                    AND p.provolatile = 's' AND NOT p.prosecdef);
BEGIN
  IF v_md5 IS NULL OR v_md5 NOT IN ('6fe97ee28f487b59145eb71bed5904e5', 'f418d1d9019b3e7330f5b3427d70017e') THEN
    RAISE EXCEPTION 'PRE_SOMBRA_RELEITURA_FALHOU: a função viva (md5 %) não é a revisada nem esta', v_md5;
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.agente_pedido_sombra_linhas(p_de date, p_ate date)
RETURNS TABLE (entrada_id uuid, cliente_canonico uuid, situacao text, origem_da_linha text, linha_id uuid,
               order_item_id uuid, veredito text, pendencia text)
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
#variable_conflict use_column
DECLARE
  e record; l record; v_item record;
  v_passo integer;
  v_itens_usados uuid[]; v_linhas_usadas uuid[]; v_linhas uuid[];
  v_saiu boolean;
BEGIN
  IF p_de IS NULL OR p_ate IS NULL OR p_de > p_ate THEN
    RAISE EXCEPTION 'agente_pedido_sombra_linhas: periodo invalido' USING ERRCODE = '22023';
  END IF;

  FOR e IN
    WITH universo AS (
      -- SEM o corte do período: a vizinha de véspera de p_de também torna a entrada ambígua
      SELECT en.id, en.versao, en.resultado, COALESCE(a.canonical_user_id, en.cliente_user_id) AS cli,
             (en.primeira_mensagem_em AT TIME ZONE 'America/Sao_Paulo')::date AS dia
        FROM public.agente_pedido_entrada en
        LEFT JOIN public.customer_canonical_alias a ON a.alias_user_id = en.cliente_user_id AND a.status = 'active'
       WHERE en.estado = 'fechada'
         -- 'não é pedido' tem medida própria (pedido perdido), mas só sem motivo. Com motivo, a releitura falhou e ninguém
         -- leu o que chegou depois: conta como não lida
         AND (en.resultado IS DISTINCT FROM 'nao_pedido' OR en.motivo IS NOT NULL)
         AND en.resultado IS DISTINCT FROM 'antiga'            -- histórico ou reentrega
         AND en.motivo IS DISTINCT FROM 'agente_desligado'     -- o agente não estava ligado
    ), pedido AS MATERIALIZED (  -- uma vez só: a view ordena a sales_orders inteira
      SELECT p.* FROM public.agente_pedido_sombra_pedido p WHERE p.dia BETWEEN p_de AND p_ate + 2
    )
    SELECT u.id, u.versao, u.resultado, u.cli, u.dia,
           CASE WHEN u.cli IS NULL THEN 'sem_cliente'
                WHEN j.pedidos = 0 THEN 'sem_pedido_na_janela'
                WHEN EXISTS (SELECT 1 FROM universo o WHERE o.cli = u.cli AND o.id <> u.id AND abs(o.dia - u.dia) <= 2)
                  THEN 'ambiguo'
                WHEN j.max_por_conta > 1 THEN 'varios_pedidos'
                -- a gêmea ainda não sincronizou: sem itens não há o que comparar, e não é erro do agente
                WHEN j.sem_itens THEN 'pedido_sem_itens'
                ELSE 'pareado' END AS sit,
           j.ids
      FROM universo u
     CROSS JOIN LATERAL (
       SELECT count(x.id) AS pedidos, max(x.n) AS max_por_conta, bool_or(x.sem) AS sem_itens,
              array_agg(x.id) AS ids
         FROM (SELECT count(*) OVER (PARTITION BY p.account) AS n, NOT p.tem_itens AS sem, p.pedido_id AS id
                 FROM pedido p
                WHERE p.cliente_canonico = u.cli AND p.dia BETWEEN u.dia AND u.dia + 2) x) j
     WHERE u.dia BETWEEN p_de AND p_ate
     ORDER BY u.dia, u.id
  LOOP
    entrada_id := e.id; cliente_canonico := e.cli; situacao := e.sit;
    origem_da_linha := NULL; linha_id := NULL; order_item_id := NULL; veredito := NULL; pendencia := NULL;
    IF e.sit <> 'pareado' THEN
      RETURN NEXT; CONTINUE;
    END IF;
    v_itens_usados := '{}'; v_linhas_usadas := '{}'; v_saiu := false;
    -- as linhas da última versão; 'não consegui ler' não tem linha que valha: tudo é faltou
    v_linhas := ARRAY(SELECT li.id FROM public.agente_pedido_linha li
                       WHERE li.entrada_id = e.id AND li.versao = e.versao AND COALESCE(e.resultado, '') NOT IN ('nao_lida', 'nao_pedido'));

    -- Cada linha do agente e cada item do pedido casam UMA vez. Os passos vão do melhor casamento para o pior, sobre
    -- TODAS as linhas antes do passo seguinte: 1 produto e quantidade; 2 produto; 3 mesmo código na outra conta;
    -- 4 pendente com o item entre os candidatos (a de menos candidatos escolhe primeiro; em disputa cruzada pode sobrar
    -- um par sem casar, o que só REBAIXA o acerto: conta uma linha a mais, nunca um certo).
    FOR v_passo IN 1..4 LOOP
      FOR l IN SELECT li.* FROM public.agente_pedido_linha li
                WHERE li.id = ANY (v_linhas) AND li.tipo = 'produto'
                  -- 'sem_candidato' não casa com nada, mesmo que traga candidatos
                  AND CASE WHEN v_passo < 4 THEN li.product_id IS NOT NULL ELSE li.pendencia IN ('empresa', 'produto') END
                ORDER BY cardinality(li.candidatos), li.ordem LOOP
        CONTINUE WHEN l.id = ANY (v_linhas_usadas);
        SELECT oi.id, oi.quantity INTO v_item
          FROM public.order_items oi
          JOIN public.omie_products pp ON pp.id = oi.product_id
          LEFT JOIN public.omie_products pa ON pa.id = l.product_id
         WHERE oi.sales_order_id = ANY (e.ids) AND oi.id <> ALL (v_itens_usados)
           AND CASE v_passo
                 WHEN 1 THEN oi.product_id = l.product_id AND oi.quantity = l.quantidade
                 WHEN 2 THEN oi.product_id = l.product_id
                 WHEN 3 THEN pp.codigo = pa.codigo AND pp.account <> pa.account
                 ELSE oi.product_id = ANY (l.candidatos) END
         ORDER BY CASE WHEN v_passo = 4 THEN  -- o item que menos pendentes disputam: não tira de outra a única chance
                    (SELECT count(*) FROM public.agente_pedido_linha o
                      WHERE o.id = ANY (v_linhas) AND o.id <> ALL (v_linhas_usadas) AND oi.product_id = ANY (o.candidatos)) END,
                  (oi.quantity = l.quantidade) DESC NULLS LAST, oi.id
         LIMIT 1;
        CONTINUE WHEN NOT FOUND;
        v_linhas_usadas := v_linhas_usadas || l.id;
        v_itens_usados := v_itens_usados || v_item.id;
        origem_da_linha := 'ambos'; linha_id := l.id; order_item_id := v_item.id; pendencia := l.pendencia;
        veredito := CASE v_passo WHEN 1 THEN 'certo' WHEN 2 THEN 'quantidade_diferente'
                                 WHEN 3 THEN 'empresa_errada' ELSE 'pendente' END;
        v_saiu := true;
        RETURN NEXT;
      END LOOP;
    END LOOP;

    -- o que o agente trouxe e não estava no pedido; serviço não se mede (a ordem de serviço da SC não é sincronizada)
    FOR l IN SELECT li.* FROM public.agente_pedido_linha li
              WHERE li.id = ANY (v_linhas) AND li.id <> ALL (v_linhas_usadas)
              ORDER BY li.ordem LOOP
      origem_da_linha := 'agente'; linha_id := l.id; order_item_id := NULL; pendencia := l.pendencia;
      veredito := CASE l.tipo WHEN 'servico' THEN 'servico_nao_medido' ELSE 'nao_estava_no_pedido' END;
      v_saiu := true;
      RETURN NEXT;
    END LOOP;

    -- o que estava no pedido e o agente não trouxe
    FOR v_item IN SELECT oi.id FROM public.order_items oi
                   WHERE oi.sales_order_id = ANY (e.ids) AND oi.id <> ALL (v_itens_usados) ORDER BY oi.id LOOP
      origem_da_linha := 'pedido'; linha_id := NULL; order_item_id := v_item.id; pendencia := NULL;
      veredito := 'faltou';
      v_saiu := true;
      RETURN NEXT;
    END LOOP;

    -- pareada tem sempre item (pedido_sem_itens saiu antes); se um dia não tiver, a entrada não some calada
    IF NOT v_saiu THEN
      RAISE EXCEPTION 'agente_pedido_sombra_linhas: entrada pareada sem linha' USING ERRCODE = 'P0001';
    END IF;
  END LOOP;
END
$fn$;

REVOKE ALL ON FUNCTION public.agente_pedido_sombra_linhas(date, date) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.agente_pedido_sombra_linhas(date, date) TO service_role, claude_ro;

DO $pos$
DECLARE
  f regprocedure := to_regprocedure('public.agente_pedido_sombra_linhas(date, date)');
BEGIN
  IF (SELECT md5(prosrc) FROM pg_catalog.pg_proc WHERE oid = f AND provolatile = 's' AND NOT prosecdef)
     IS DISTINCT FROM 'f418d1d9019b3e7330f5b3427d70017e' THEN
    RAISE EXCEPTION 'POS_SOMBRA_RELEITURA_FALHOU: a função viva não é a deste arquivo, STABLE SECURITY INVOKER';
  END IF;
  -- a lista EXATA de quem executa: o REPLACE preserva concessão a papel que o REVOKE acima não nomeia
  IF (SELECT array_agg(DISTINCT CASE WHEN x.grantee = p.proowner THEN 'dono' WHEN x.grantee = 0 THEN 'PUBLIC' ELSE x.grantee::regrole::text END)
        FROM pg_catalog.pg_proc p, LATERAL aclexplode(p.proacl) x WHERE p.oid = f)
     IS DISTINCT FROM ARRAY['claude_ro', 'dono', 'service_role'] THEN
    RAISE EXCEPTION 'POS_SOMBRA_RELEITURA_FALHOU: acesso errado à função';
  END IF;
  PERFORM 1 FROM public.agente_pedido_sombra_linhas(date '2026-01-01', date '2026-01-02');  -- plpgsql só falha ao executar
  RAISE NOTICE 'POS_SOMBRA_RELEITURA_OK';
END
$pos$;
