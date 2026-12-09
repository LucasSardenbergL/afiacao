import { describe, it, expect, vi } from 'vitest';

// Só o `resolverPrecosLocaisPorConta` toca o Supabase aqui: o mapeamento produto→conta devolve o que o teste manda.
const mapeamento = vi.hoisted(() => ({ resposta: { data: [] as unknown[] | null, error: null as unknown } }));
vi.mock('@/integrations/supabase/client', () => ({
  supabase: { from: () => ({ select: () => ({ in: async () => mapeamento.resposta }) }) },
}));
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { bloqueioDePrecoNoFechamento, resolverPrecosLocaisPorConta } from '@/hooks/unifiedOrder/precos-praticados';
import type { Product, ProductCartItem } from '@/hooks/unifiedOrder/types';

// #4413 (P0-9) — política do Lucas: "provisório + trava no fechar". O comportamento está no puro
// (`bloqueioDePrecoNoFechamento`); hook e página são grandes demais para renderizar aqui, e este arquivo
// prova a FIAÇÃO (precedente: useUnifiedOrder.vendedorFechado.test.ts).
const raiz = resolve(__dirname, '../../..');
const ler = (p: string) => readFileSync(resolve(raiz, p), 'utf8');
const selecao = ler('src/hooks/unifiedOrder/useCustomerSelection.ts');
const hook = ler('src/hooks/useUnifiedOrder.ts');
const pagina = ler('src/pages/UnifiedOrder.tsx');

const PROD = { id: 'p1', codigo: 'P1', descricao: 'Fundo PU', valor_unitario: 100, estoque: 10, account: 'oben' } as Product;
const linha = (extra: Partial<ProductCartItem>): ProductCartItem => ({
  type: 'product', quantity: 1, account: 'oben', unit_price: 100, precoNascimento: 100, product: PROD, ...extra,
} as ProductCartItem);
const entrada = (extra: Partial<Parameters<typeof bloqueioDePrecoNoFechamento>[0]>) => ({
  praticados: 'ok' as const, tabelaConfirmada: false, precoCarregando: false,
  itens: [linha({})], catalogo: [PROD], precoVigente: (p: Product) => p.valor_unitario, ...extra,
});

describe('#4413 P0-9 — o puro (praticado)', () => {
  it('indisponível sem confirmação BLOQUEIA; ok ou padrão confirmado libera', () => {
    expect(bloqueioDePrecoNoFechamento(entrada({ praticados: 'indisponivel' }))?.motivo).toBe('preco_praticado_indisponivel');
    expect(bloqueioDePrecoNoFechamento(entrada({ praticados: 'indisponivel' }))?.titulo).toMatch(/não carregaram/);
    expect(bloqueioDePrecoNoFechamento(entrada({ praticados: 'indisponivel', tabelaConfirmada: true }))).toBeNull();
    expect(bloqueioDePrecoNoFechamento(entrada({}))).toBeNull();
  });
  it('OS só de serviços (sem produto): nem o praticado nem o tier carregando barram (Codex r2/r3 do PR 2)', () => {
    expect(bloqueioDePrecoNoFechamento(entrada({ itens: [], praticados: 'indisponivel', precoCarregando: true }))).toBeNull();
  });
});

describe('#4413 P0-9 — a seleção lê o praticado em modo ESTRITO', () => {
  it('o mapeamento usa `estrito: true` (a falha lança, não vira mapa vazio calado)', () => {
    expect(selecao).toContain('resolverPrecosLocaisPorConta(localPriceResult.data ?? null, { estrito: true })');
    expect(selecao).not.toMatch(/resolverPrecosLocaisPorConta\(rows\)/);
  });
  it('a falha do mapeamento OU da RPC marca o preço como indisponível', () => {
    expect(selecao).toContain("let praticadoIndisponivel = failedParts.includes('histórico de preço local');");
    expect(selecao).toMatch(/catch \(error\) \{[\s\S]{0,300}praticadoIndisponivel = true;/);
    expect(selecao).toContain("setPrecosPraticados(praticadoIndisponivel ? 'indisponivel' : 'ok');");
  });
  it('trocar ou limpar o cliente zera o estado e a confirmação (nas DUAS saídas)', () => {
    // A seleção começa em 'carregando' (Codex r4 do PR 2); limpar volta a 'ok' (sem cliente, nada a gravar).
    expect(selecao.split("setPrecosPraticados('carregando');\n").length - 1).toBe(1);
    const sel = selecao.slice(selecao.indexOf('const selectCustomer = useCallback('), selecao.indexOf('revelarClienteSelecionado(cust)'));
    expect(sel).toContain("setPrecosPraticados('carregando');");
    expect(sel).toContain('setPrecoTabelaConfirmado(false);');
    expect(selecao.split("setPrecosPraticados('ok');\n    setPrecoTabelaConfirmado(false);\n    // A nova tentativa").length - 1).toBe(1);
  });
  it('o "tentar de novo" usa a leitura estrita e respeita o token da seleção', () => {
    const ini = selecao.indexOf('const tentarPrecosPraticadosDeNovo');
    const corpo = selecao.slice(ini, selecao.indexOf('}, [customerUserId]);', ini));
    expect(corpo).toContain('await comPrazoDeLeitura(carregarPrecosPraticados(customerUserId), PRAZO_TENTAR_PRECOS_MS)');
    expect(corpo).toContain('if (selectionTokenRef.current !== token) return;');
  });
});

describe('#4413 P0-9 — o envio do pedido trava', () => {
  const ini = hook.indexOf('const submitOrder = useCallback(');
  const corpo = hook.slice(ini, hook.indexOf('executarComTravaDeEnvio(submittingRef', ini));
  it('a trava fica no envio NOVO (o reenvio idêntico passa) e retorna quando bloqueia', () => {
    const sub = hook.slice(ini, hook.indexOf('\n  }, [', ini));
    expect(sub).toMatch(/if \(decision === 'new' \|\| emConflito\) \{\s*const bloqueioPreco = bloqueioDePrecoNoFechamento\(entradaDaTravaDePreco\);\s*if \(bloqueioPreco\) \{[\s\S]{0,200}?return;/);
    expect(sub.indexOf("decision === 'conflict'")).toBeLessThan(sub.indexOf('bloqueioDePrecoNoFechamento('));
    expect(sub.indexOf('bloqueioDePrecoNoFechamento(')).toBeLessThan(sub.indexOf('persistCheckoutEnv('));
    // E não há mais trava ANTES da decisão do envelope (barrava o reenvio — Codex r3 do PR 2).
    expect(corpo).not.toContain('bloqueioDePrecoNoFechamento(');
  });
  it('o useCallback do submit depende da entrada da trava (sem closure velha)', () => {
    const deps = hook.slice(hook.indexOf('\n  }, [', ini), hook.indexOf(']);', hook.indexOf('\n  }, [', ini)));
    expect(deps).toContain('entradaDaTravaDePreco');
  });
  it('a entrada da trava junta praticado, confirmação, tier, carrinho, catálogo e preço vigente', () => {
    const e = hook.slice(hook.indexOf('const entradaDaTravaDePreco = useMemo('), hook.indexOf(']);', hook.indexOf('const entradaDaTravaDePreco = useMemo(')));
    expect(e).toContain('praticados: precosPraticados,');
    expect(e).toContain('tabelaConfirmada: precoTabelaConfirmado,');
    expect(e).toContain('precoCarregando: precoPartidaLoading,');
    expect(e).toContain('catalogo: [...catalogoPorId.values()],');
    expect(e).toContain('precoVigente: getProductPrice,');
    expect(e).toContain('}), [precosPraticados, precoTabelaConfirmado, precoPartidaLoading, cart, catalogoPorId, getProductPrice');
  });
  it('o orçamento passa pela MESMA trava antes de gravar (Codex r3 do PR 2)', () => {
    const q = hook.indexOf('const submitQuote = useCallback(');
    const corpoQ = hook.slice(q, hook.indexOf('executarComTravaDeEnvio(submittingRef', q));
    expect(corpoQ).toMatch(/const bloqueioPrecoOrc = bloqueioDePrecoNoFechamento\(entradaDaTravaDePreco\);\s*if \(bloqueioPrecoOrc\) \{[\s\S]{0,200}?return;/);
    const depsQ = hook.slice(hook.indexOf('\n  }, [', q), hook.indexOf(']);', hook.indexOf('\n  }, [', q)));
    expect(depsQ).toContain('entradaDaTravaDePreco');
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
    expect(hook).toContain('}, [precoPartidaLoading, getProductPrice, setCart, cart, catalogoPorId]);');
    // O preço sai do produto do CATÁLOGO, não do `product` salvo no rascunho (Codex r3 do PR 2).
    expect(hook).toMatch(/const atual = catalogoPorId\.get\(p\.product\.id\);\s*if \(!atual\) return c;\s*const novo = getProductPrice\(atual\);/);
  });
});

describe('#4413 P0-8 — fiação do token do cliente', () => {
  it('o "Selecionar" da IA devolve o token que a SUA seleção abriu (lido logo após a chamada síncrona)', () => {
    const ini = hook.indexOf('const handleAICustomerSelect = useCallback(');
    const corpo = hook.slice(ini, hook.indexOf('}, [selectCustomer, tokenDaSelecao]);', ini));
    expect(corpo).toContain('const tokenNoClique = tokenDaSelecao();');
    // A busca no Omie demora: se outra seleção começou nesse meio-tempo, esta não atropela (Codex r1 do PR 2).
    expect(corpo).toMatch(/if \(tokenDaSelecao\(\) !== tokenNoClique\) return undefined;\s*if \(carrinhoRef\.current !== carrinhoNoClique \|\| tintaPendenteRef\.current !== tintaNoClique\) \{[\s\S]{0,250}?return undefined;\s*\}\s*const selecao = selectCustomer\(omieCustomer\);\s*const token = tokenDaSelecao\(\);\s*await selecao;\s*return token;/);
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

describe('#4413 Codex r2/r3 do PR 2 — a linha não editada só fecha no preço vigente do catálogo', () => {
  it('fora do preço vigente barra; editada, tint, sem nascimento e já atualizada não', () => {
    const vig80 = () => 80;
    expect(bloqueioDePrecoNoFechamento(entrada({ precoVigente: vig80 }))?.descricao).toMatch(/^Fundo PU\./);
    expect(bloqueioDePrecoNoFechamento(entrada({ precoVigente: vig80, itens: [linha({ unit_price: 95 })] }))).toBeNull();
    expect(bloqueioDePrecoNoFechamento(entrada({ precoVigente: vig80, itens: [linha({ tint_formula_id: 'f1' })] }))).toBeNull();
    // Sem preço de nascimento (rascunho antigo): não dá para saber se é a tabela vencida — barra (Codex r4).
    expect(bloqueioDePrecoNoFechamento(entrada({ itens: [linha({ precoNascimento: undefined })] }))?.motivo).toBe('preco_desatualizado');
    expect(bloqueioDePrecoNoFechamento(entrada({ precoVigente: vig80, itens: [linha({ unit_price: 80, precoNascimento: 80 })] }))).toBeNull();
  });
  it('o preço vem do produto do CATÁLOGO, não do objeto salvo no rascunho (tabela antiga)', () => {
    const rascunho = linha({ product: { ...PROD, valor_unitario: 100 } }); // a tabela era 100
    const catalogo = [{ ...PROD, valor_unitario: 125 }]; // agora é 125
    expect(bloqueioDePrecoNoFechamento(entrada({ itens: [rascunho], catalogo }))?.motivo).toBe('preco_desatualizado');
  });
  it('fora do catálogo carregado não dá para conferir: barra', () => {
    expect(bloqueioDePrecoNoFechamento(entrada({ catalogo: [] }))?.motivo).toBe('preco_desatualizado');
  });
  it('tier ou config carregando barra', () => {
    expect(bloqueioDePrecoNoFechamento(entrada({ precoCarregando: true }))?.motivo).toBe('preco_carregando');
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

describe('#4413 Codex r3 do PR 2 — página', () => {
  it('"Repetir pedido" captura o token antes da leitura e desiste se o cliente mudou', () => {
    const ini = pagina.indexOf('const tokenNaRepeticao = h.tokenDaSelecao();');
    expect(ini).toBeGreaterThan(-1);
    const resto = pagina.slice(ini);
    expect(resto.indexOf(".from('sales_orders')")).toBeGreaterThan(-1);
    expect(resto).toMatch(/\.maybeSingle\(\);[\s\S]{0,200}?if \(h\.tokenDaSelecao\(\) !== tokenNaRepeticao\) \{[\s\S]{0,120}?return;/);
    expect(resto.indexOf('if (h.tokenDaSelecao() !== tokenNaRepeticao)')).toBeLessThan(resto.indexOf('h.addProductToCart(d.product, d.quantidade)'));
  });
  it('o preço do painel espera também a leitura do praticado (seleção e "Tentar de novo")', () => {
    expect(pagina).toContain('precoLoading={h.precoPartidaLoading || h.submitting || h.loadingCustomer || h.recarregandoPrecos}');
  });
});

describe('#4413 Codex r4 do PR 2 — o praticado ainda lendo', () => {
  it('o puro: carregando barra (o preço exibido é a tabela, os mapas estão vazios)', () => {
    expect(bloqueioDePrecoNoFechamento(entrada({ praticados: 'carregando' }))?.motivo).toBe('preco_carregando');
    // Nem o padrão confirmado libera enquanto lê (a confirmação é para o 'indisponivel').
    expect(bloqueioDePrecoNoFechamento(entrada({ praticados: 'carregando', tabelaConfirmada: true }))?.motivo).toBe('preco_carregando');
  });
  it('a seleção que cai antes de ler o praticado vira indisponível (com saída), nunca carregando para sempre', () => {
    expect(selecao).toMatch(/toast\.error\('Erro', \{ description: message \}\);\s*\/\/[^\n]*\n[^\n]*\n\s*if \(!isStale\(\)\) setPrecosPraticados\(atual => \(atual === 'carregando' \? 'indisponivel' : atual\)\);/);
  });
  it('o "Tentar de novo" tem prazo', () => {
    expect(selecao).toContain('await comPrazoDeLeitura(carregarPrecosPraticados(customerUserId), PRAZO_TENTAR_PRECOS_MS)');
    expect(selecao).toContain('const PRAZO_TENTAR_PRECOS_MS = 20_000;');
    expect(selecao).toMatch(/return Promise\.race\(\[p, prazo\]\)\.finally\(\(\) => clearTimeout\(timer\)\);/);
  });
});

describe('#4413 Codex r5 do PR 2', () => {
  it('a seleção da IA captura o carrinho no clique (antes da busca) e desiste se ele mudou', () => {
    const ini = hook.indexOf('const handleAICustomerSelect = useCallback(');
    const corpo = hook.slice(ini, hook.indexOf('\n  }, [', ini));
    expect(corpo.indexOf('const carrinhoNoClique = carrinhoRef.current;')).toBeGreaterThan(-1);
    expect(corpo.indexOf('const carrinhoNoClique = carrinhoRef.current;')).toBeLessThan(corpo.indexOf('await '));
    expect(hook).toContain('useEffect(() => { carrinhoRef.current = cart; }, [cart]);');
  });
  it('a 1ª leitura do praticado tem prazo: no tempo, carregando vira indisponível (com saída)', () => {
    const sel = selecao.slice(selecao.indexOf('const selectCustomer = useCallback('), selecao.indexOf('revelarClienteSelecionado(cust)'));
    expect(sel).toMatch(/setTimeout\(\(\) => \{\s*if \(!isStale\(\)\) setPrecosPraticados\(atual => \(atual === 'carregando' \? 'indisponivel' : atual\)\);\s*\}, PRAZO_TENTAR_PRECOS_MS\);/);
  });
  it('"Tentar de novo" sem cadastro do cliente avisa (não fica mudo)', () => {
    expect(selecao).toMatch(/const tentarPrecosPraticadosDeNovo = useCallback\(async \(\) => \{\s*if \(!customerUserId\) \{\s*\/\/[^\n]*\n\s*toast\.error\(/);
  });
});

describe('#4413 Codex r5 do PR 2 — mapeamento do praticado VAZIO no modo estrito', () => {
  const linhas = [{ product_id: 'p1', unit_price: 65 }];
  it('a RPC devolveu preço e o mapeamento veio vazio sem erro: estrito LANÇA (não vira tabela calada)', async () => {
    mapeamento.resposta = { data: [], error: null };
    await expect(resolverPrecosLocaisPorConta(linhas, { estrito: true })).rejects.toThrow('mapeamento do praticado vazio');
  });
  it('controle: mapeamento com o produto resolve; cliente sem histórico (RPC vazia) não lança', async () => {
    mapeamento.resposta = { data: [{ id: 'p1', omie_codigo_produto: 10, account: 'oben' }], error: null };
    const r = await resolverPrecosLocaisPorConta(linhas, { estrito: true });
    expect(Object.values(r.oben)).toEqual([65]);
    await expect(resolverPrecosLocaisPorConta([], { estrito: true })).resolves.toBeTruthy();
  });
});

describe('#4413 Codex r6 do PR 2', () => {
  it('resposta NULA da RPC (404 de corpo vazio) não é "sem histórico": estrito lança; a seleção não troca null por []', async () => {
    await expect(resolverPrecosLocaisPorConta(null, { estrito: true })).rejects.toThrow('praticado sem resposta');
    await expect(resolverPrecosLocaisPorConta(null)).resolves.toBeTruthy(); // fora do estrito, o legado degrada
    expect(selecao).toContain('resolverPrecosLocaisPorConta(localPriceResult.data ?? null, { estrito: true })');
    expect(selecao).not.toContain('localPriceResult.data || null');
  });
  it('a 1ª leitura não sobrescreve o que o "Tentar de novo" publicou (geração da leitura)', () => {
    const sel = selecao.slice(selecao.indexOf('const selectCustomer = useCallback('), selecao.indexOf('const tentarPrecosPraticadosDeNovo'));
    expect(sel).toContain('const minhaLeitura = ++leituraPraticadoRef.current;');
    expect(sel).toMatch(/if \(leituraPraticadoRef\.current === minhaLeitura\) \{\s*setPrecosPraticados\(praticadoIndisponivel \? 'indisponivel' : 'ok'\);[\s\S]{0,500}?setCustomerPricesOben\(\{ \.\.\.precosPorConta\.oben \}\);/);
    const ret = selecao.slice(selecao.indexOf('const tentarPrecosPraticadosDeNovo'), selecao.indexOf('}, [customerUserId]);', selecao.indexOf('const tentarPrecosPraticadosDeNovo')));
    expect(ret).toContain('const minhaLeitura = ++leituraPraticadoRef.current;');
    expect(ret).toContain('if (selectionTokenRef.current !== token || leituraPraticadoRef.current !== minhaLeitura) return;');
  });
  it('gravado o pedido (ou o orçamento), a confirmação do padrão não passa para o próximo', () => {
    expect(hook).toMatch(/const limparCamposDoPedido = useCallback\(\(\) => \{[\s\S]{0,500}?desfazerConfirmacaoDoPadrao\(\);\s*\}, \[desfazerConfirmacaoDoPadrao\]\);/);
    expect(selecao).toContain('const desfazerConfirmacaoDoPadrao = useCallback(() => setPrecoTabelaConfirmado(false), []);');
  });
  it('a seleção da IA desiste também se a base tintométrica em preparação mudou', () => {
    expect(hook).toContain('if (carrinhoRef.current !== carrinhoNoClique || tintaPendenteRef.current !== tintaNoClique) {');
    expect(hook).toContain('useEffect(() => { tintaPendenteRef.current = tintPendingProduct; }, [tintPendingProduct]);');
  });
});

