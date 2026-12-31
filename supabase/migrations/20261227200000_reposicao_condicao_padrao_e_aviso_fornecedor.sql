-- Pedido sugerido nasce com a condição de pagamento do fornecedor, e o pedido que saiu sem avisar o
-- fornecedor fica rastreável até alguém avisar.
--
-- Antes: o motor crava '000'/'À Vista'/'default_a_vista' em todo pedido, e a tabela
-- fornecedor_condicao_pagamento_padrao (criada para isso) nunca era lida.
--
-- Por que um gatilho e não o motor: gerar_pedidos_sugeridos_ciclo é função QUENTE (recriada inteira a cada
-- mudança, a última vence). O gatilho só age no literal do motor e não disputa o corpo com ninguém.
--
-- Fora de propósito: fornecedor com canal 'portal_b2b'. Nele a condição real vem do portal, e o disparo
-- recusa 'default_a_vista' com protocolo em mãos; trocar a origem aqui desarmaria essa trava.
-- Filho de split também fica fora: ele copia o pai, que pode já ter sido aprovado com outra condição.
SET LOCAL lock_timeout = '10s';

ALTER TABLE public.fornecedor_condicao_pagamento_padrao ADD COLUMN IF NOT EXISTS definido_por text;
ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS fornecedor_avisado_em timestamptz;
ALTER TABLE public.pedido_compra_sugerido ADD COLUMN IF NOT EXISTS fornecedor_avisado_por text;

COMMENT ON COLUMN public.pedido_compra_sugerido.fornecedor_avisado_em IS
  'Quando uma PESSOA registrou que avisou o fornecedor por fora do app. O aviso automático fica em resposta_canal.fornecedor_notificado.';

-- SECURITY DEFINER: o motor também roda como usuário logado, e sob RLS uma leitura vazia aqui viraria
-- "à vista" calado. Só lê; não recebe parâmetro.
CREATE OR REPLACE FUNCTION public.reposicao__condicao_padrao_do_fornecedor()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v RECORD;
BEGIN
  SELECT c.codigo, c.descricao, c.num_parcelas, c.dias_parcelas
    INTO v
    FROM public.fornecedor_condicao_pagamento_padrao f
    JOIN public.omie_condicao_pagamento_catalogo c
      ON c.empresa = f.empresa AND c.codigo = f.ultima_condicao_codigo AND c.ativo
   WHERE f.empresa = NEW.empresa
     AND f.fornecedor_nome = NEW.fornecedor_nome
     AND NOT EXISTS (
       SELECT 1 FROM public.fornecedor_habilitado_reposicao h
        WHERE h.empresa = NEW.empresa AND h.fornecedor_nome = NEW.fornecedor_nome
          AND h.canal_pedido = 'portal_b2b');
  -- Sem padrão, ou padrão inativo no Omie: fica 'default_a_vista', que a tela mostra como não confirmado.
  IF FOUND THEN
    NEW.condicao_pagamento_codigo := v.codigo;
    NEW.condicao_pagamento_descricao := v.descricao;
    NEW.num_parcelas := v.num_parcelas;
    NEW.dias_parcelas := v.dias_parcelas;
    NEW.condicao_origem := 'padrao_fornecedor';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.reposicao__condicao_padrao_do_fornecedor() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_condicao_padrao_do_fornecedor ON public.pedido_compra_sugerido;
CREATE TRIGGER trg_condicao_padrao_do_fornecedor
  BEFORE INSERT ON public.pedido_compra_sugerido
  FOR EACH ROW WHEN (NEW.condicao_origem = 'default_a_vista' AND NEW.split_parent_id IS NULL)
  EXECUTE FUNCTION public.reposicao__condicao_padrao_do_fornecedor();

DO $post$
DECLARE v_oid oid := 'public.reposicao__condicao_padrao_do_fornecedor()'::regprocedure;
BEGIN
  IF (SELECT count(*) FROM information_schema.columns
       WHERE table_schema = 'public'
         AND (table_name, column_name) IN (('pedido_compra_sugerido','fornecedor_avisado_em'),
              ('pedido_compra_sugerido','fornecedor_avisado_por'),
              ('fornecedor_condicao_pagamento_padrao','definido_por'))) <> 3 THEN
    RAISE EXCEPTION 'POS A1 FALHOU: colunas ausentes';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.pedido_compra_sugerido'::regclass
                  AND tgname = 'trg_condicao_padrao_do_fornecedor' AND tgfoid = v_oid AND tgenabled = 'O') THEN
    RAISE EXCEPTION 'POS A2 FALHOU: gatilho ausente ou desligado';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_oid)
     OR has_function_privilege('anon', v_oid, 'EXECUTE')
     OR has_function_privilege('authenticated', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'POS A3 FALHOU: funcao sem SECURITY DEFINER ou executavel por usuario';
  END IF;
END
$post$;
