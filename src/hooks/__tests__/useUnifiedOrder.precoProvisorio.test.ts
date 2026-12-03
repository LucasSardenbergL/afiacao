import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { bloqueioPorPrecoPraticado, linhasComPrecoDesatualizado } from '@/hooks/unifiedOrder/precos-praticados';
import type { ProductCartItem } from '@/hooks/unifiedOrder/types';

// #4413 (P0-9) — política do Lucas: "provisório + trava no fechar". O comportamento está no puro
// (`bloqueioPorPrecoPraticado`); hook e página são grandes demais para renderizar aqui, e este arquivo
// prova a FIAÇÃO (precedente: useUnifiedOrder.vendedorFechado.test.ts).
const raiz = resolve(__dirname, '../../..');
const ler = (p: string) => readFileSync(resolve(raiz, p), 'utf8');
const selecao = ler('src/hooks/unifiedOrder/useCustomerSelection.ts');
const hook = ler('src/hooks/useUnifiedOrder.ts');
const pagina = ler('src/pages/UnifiedOrder.tsx');

describe('#4413 P0-9 — o puro', () => {
  it('indisponível sem confirmação BLOQUEIA; ok ou tabela confirmada libera', () => {
    expect(bloqueioPorPrecoPraticado('indisponivel', false)).toMatch(/não carregaram/);
    expect(bloqueioPorPrecoPraticado('indisponivel', true)).toBeNull();
    // OS só de serviços: o praticado é preço de produto e não trava o fechamento (Codex r2 do PR 2).
    expect(bloqueioPorPrecoPraticado('indisponivel', false, false)).toBeNull();
    expect(hook).toContain("bloqueioPorPrecoPraticado(precosPraticados, precoTabelaConfirmado, cart.some(i => i.type === 'product'))");
    expect(bloqueioPorPrecoPraticado('ok', false)).toBeNull();
  });
});

describe('#4413 P0-9 — a seleção lê o praticado em modo ESTRITO', () => {
  it('o mapeamento usa `estrito: true` (a falha lança, não vira mapa vazio calado)', () => {
    expect(selecao).toContain('resolverPrecosLocaisPorConta(localPriceResult.data || null, { estrito: true })');
    expect(selecao).not.toMatch(/resolverPrecosLocaisPorConta\(rows\)/);
  });
  it('a falha do mapeamento OU da RPC marca o preço como indisponível', () => {
    expect(selecao).toContain("let praticadoIndisponivel = failedParts.includes('histórico de preço local');");
    expect(selecao).toMatch(/catch \(error\) \{[\s\S]{0,300}praticadoIndisponivel = true;/);
    expect(selecao).toContain("setPrecosPraticados(praticadoIndisponivel ? 'indisponivel' : 'ok');");
  });
  it('trocar ou limpar o cliente zera o estado e a confirmação (nas DUAS saídas)', () => {
    expect(selecao.split("setPrecosPraticados('ok');\n    setPrecoTabelaConfirmado(false);").length - 1).toBe(2);
  });
  it('o "tentar de novo" usa a leitura estrita e respeita o token da seleção', () => {
    const ini = selecao.indexOf('const tentarPrecosPraticadosDeNovo');
    const corpo = selecao.slice(ini, selecao.indexOf('}, [customerUserId]);', ini));
    expect(corpo).toContain('await carregarPrecosPraticados(customerUserId)');
    expect(corpo).toContain('if (selectionTokenRef.current !== token) return;');
  });
});

describe('#4413 P0-9 — o envio do pedido trava', () => {
  const ini = hook.indexOf('const submitOrder = useCallback(');
  const corpo = hook.slice(ini, hook.indexOf('executarComTravaDeEnvio(submittingRef', ini));
  it('o submit chama o puro e retorna quando bloqueia', () => {
    expect(corpo).toMatch(/bloqueioPorPrecoPraticado\(precosPraticados, precoTabelaConfirmado, cart\.some\(i => i\.type === 'product'\)\);\s*if \(bloqueioPreco\) \{[\s\S]*?return;/);
  });
  it('o useCallback do submit depende do estado e da confirmação (sem closure velha)', () => {
    const deps = hook.slice(hook.indexOf('\n  }, [', ini), hook.indexOf(']);', hook.indexOf('\n  }, [', ini)));
    expect(deps).toContain('precosPraticados');
    expect(deps).toContain('precoTabelaConfirmado');
  });
  it('a página mostra o aviso com "Tentar de novo" e "Usar preço padrão" (este, travado durante a tentativa)', () => {
    expect(pagina).toContain("h.precosPraticados === 'indisponivel'");
    expect(pagina).toContain('h.tentarPrecosPraticadosDeNovo()');
    expect(pagina).toMatch(/disabled=\{h\.recarregandoPrecos\}\s*onClick=\{h\.confirmarPrecoDeTabela\}/);
  });
  it('trocar ou limpar o cliente solta o "Carregando…" da tentativa anterior (nos dois resets)', () => {
    const n = selecao.split("setPrecoTabelaConfirmado(false);\n    // A nova tentativa do cliente anterior não pode deixar o botão preso em \"Carregando…\" (Codex r1 do PR 2).\n    setRecarregandoPrecos(false);").length - 1;
    expect(n).toBe(2);
  });
  it('o item que entra depois de o preço firmar reprecifica: o carrinho entra nas dependências da reprecificação', () => {
    // Rascunho restaurado e "Repetir pedido" pela closure velha (Codex r1/r2 do PR 2).
    expect(hook).toContain('}, [precoPartidaLoading, getProductPrice, setCart, cart]);');
  });
});

describe('#4413 P0-8 — fiação do token do cliente', () => {
  it('o "Selecionar" da IA devolve o token que a SUA seleção abriu (lido logo após a chamada síncrona)', () => {
    const ini = hook.indexOf('const handleAICustomerSelect = useCallback(');
    const corpo = hook.slice(ini, hook.indexOf('}, [selectCustomer, tokenDaSelecao]);', ini));
    expect(corpo).toContain('const tokenNoClique = tokenDaSelecao();');
    // A busca no Omie demora: se outra seleção começou nesse meio-tempo, esta não atropela (Codex r1 do PR 2).
    expect(corpo).toMatch(/if \(tokenDaSelecao\(\) !== tokenNoClique\) return undefined;\s*const selecao = selectCustomer\(omieCustomer\);\s*const token = tokenDaSelecao\(\);\s*await selecao;\s*return token;/);
  });
  it('a seleção carimba o token ANTES do 1º await', () => {
    const ini = selecao.indexOf('const selectCustomer = useCallback(async');
    const antesDoAwait = selecao.slice(ini, selecao.indexOf('await', ini));
    expect(antesDoAwait).toContain('const myToken = ++selectionTokenRef.current;');
  });
  it('a página passa o token ao assistente', () => {
    expect(pagina).toContain('tokenDaSelecao={h.tokenDaSelecao}');
  });
});

describe('#4413 Codex r2 do PR 2 — envio novo só com a linha no preço vigente', () => {
  const linha = (extra: Partial<ProductCartItem>): ProductCartItem => ({
    type: 'product', quantity: 1, account: 'oben', unit_price: 100, precoNascimento: 100,
    product: { id: 'p1', codigo: 'P1', descricao: 'Fundo PU', valor_unitario: 100, estoque: 10, account: 'oben' },
    ...extra,
  } as ProductCartItem);
  const vigente80 = () => 80;

  it('o puro: a linha não editada fora do preço vigente aparece; editada, tint e já atualizada não', () => {
    expect(linhasComPrecoDesatualizado([linha({})], vigente80)).toEqual(['Fundo PU']);
    expect(linhasComPrecoDesatualizado([linha({ unit_price: 95 })], vigente80)).toEqual([]); // vendedor editou
    expect(linhasComPrecoDesatualizado([linha({ tint_formula_id: 'f1' })], vigente80)).toEqual([]);
    expect(linhasComPrecoDesatualizado([linha({ precoNascimento: undefined })], vigente80)).toEqual([]);
    expect(linhasComPrecoDesatualizado([linha({ unit_price: 80, precoNascimento: 80 })], vigente80)).toEqual([]);
  });

  const ini = hook.indexOf('const submitOrder = useCallback(');
  const corpo = hook.slice(ini, hook.indexOf('\n  }, [', ini));
  it('o submit barra o envio NOVO (preço desatualizado ou tier carregando) e deixa o reenvio idêntico passar', () => {
    expect(corpo).toMatch(/if \(decision === 'new'\) \{\s*const desatualizadas = precoPartidaLoading\s*\? null\s*: linhasComPrecoDesatualizado\(\[\.\.\.obenProductItems, \.\.\.colacorProductItems\], getProductPrice\);\s*if \(desatualizadas === null \|\| desatualizadas\.length > 0\) \{[\s\S]{0,600}?return;/);
    // A trava vem DEPOIS do ramo de conflito e ANTES de gravar o envelope.
    expect(corpo.indexOf("decision === 'conflict'")).toBeLessThan(corpo.indexOf('linhasComPrecoDesatualizado('));
    expect(corpo.indexOf('linhasComPrecoDesatualizado(')).toBeLessThan(corpo.indexOf('persistCheckoutEnv('));
  });
  it('o useCallback do submit depende do tier e do preço vigente (sem closure velha)', () => {
    const deps = hook.slice(hook.indexOf('\n  }, [', ini), hook.indexOf(']);', hook.indexOf('\n  }, [', ini)));
    expect(deps).toContain('precoPartidaLoading, getProductPrice');
  });
});

describe('#4413 Codex r2 do PR 2 — a página entrega ao assistente o estado dos DOIS catálogos', () => {
  it('catalogosCompletos exige as duas contas ok', () => {
    expect(pagina).toContain("catalogosCompletos={h.estadoCatalogoOben === 'ok' && h.estadoCatalogoColacor === 'ok'}");
  });
});

describe('#4413 Codex r2 do PR 2 — a pré-seleção por deep-link não atropela a escolha do vendedor', () => {
  it('captura o token antes da leitura do perfil e desiste se ele mudou', () => {
    const ini = hook.indexOf('const selectCustomerByUserId = useCallback(');
    const corpo = hook.slice(ini, hook.indexOf('\n  }, [', ini));
    expect(corpo.indexOf('const tokenNaChamada = tokenDaSelecao();')).toBeGreaterThan(-1);
    expect(corpo.indexOf('const tokenNaChamada = tokenDaSelecao();')).toBeLessThan(corpo.indexOf('await Promise.all('));
    expect(corpo).toMatch(/if \(tokenDaSelecao\(\) !== tokenNaChamada\) return;\s*if \(omieCustomer\) await selectCustomer\(omieCustomer\);/);
    expect(hook).toContain('}, [selectCustomer, tokenDaSelecao, user?.id]);');
  });
});

