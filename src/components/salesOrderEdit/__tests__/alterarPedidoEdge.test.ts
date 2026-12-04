// Fiação da action `alterar_pedido` (edge omie-vendas-sync v1.48). As REGRAS estão provadas em Deno
// (`edicao-omie_test.ts`); isto prova que a edge AINDA as chama, e na ordem certa: toda trava antes da
// 1ª mutação no ERP, o cabeçalho antes do delete+add, e nenhum cabeçalho fabricado.
import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { DIAGNOSTICOS_CFOP } from '../recusasEdicao';

const fonte = readFileSync(resolve(process.cwd(), 'supabase/functions/omie-vendas-sync/index.ts'), 'utf8');
const inicio = fonte.indexOf('case "alterar_pedido": {');
const fim = fonte.indexOf('case "excluir_pedido": {', inicio);
const bloco = fonte.slice(inicio, fim);

function posicao(trecho: string): number {
  const i = bloco.indexOf(trecho);
  expect(i, `trecho ausente no alterar_pedido: ${trecho}`).toBeGreaterThan(-1);
  return i;
}

describe('alterar_pedido — travas antes de mutar o Omie', () => {
  it('kill switch: a chave é lida e recusa ANTES da reserva, de qualquer leitura do pedido e do Omie', () => {
    const leitura = posicao('.eq("key", CHAVE_EDICAO_DESLIGADA)');
    const recusa = posicao('blocked: "edicao_desligada"');
    expect(leitura).toBeLessThan(recusa);
    expect(bloco.slice(recusa, recusa + 160)).toMatch(/^blocked: "edicao_desligada", contexto: "edicao", motivo: recusaDesligada \};\n\s+break;/);
    expect(recusa).toBeLessThan(posicao('"pedido_edicao_omie_reivindicar"'));
    expect(recusa).toBeLessThan(posicao('.from("sales_orders")'));
    expect(recusa).toBeLessThan(posicao('assertOmieItemPricesValid(editItems)'));
  });

  // P3 da revisão Codex do /sales (2026-12-04): bundle antigo (sem `versao`) num pedido excluído/cancelado precisa
  // receber "Atualize o app", não `pedido_excluido`/`status_pedido` (que ele não conhece → "Tente novamente").
  // A ordem já estava certa desde o #4258; isto a TRAVA: versão antes de qualquer retorno que leia o pedido.
  it('versão da tela é validada (como ERRO) antes de ler o pedido e de qualquer recusa pelo estado dele', () => {
    const versao = posicao('versaoDaEdicao({');
    const recusaVersao = posicao('throw new Error(`Edição recusada: ${versaoEdit.motivo}`)');
    expect(versao).toBeLessThan(recusaVersao);
    expect(recusaVersao).toBeLessThan(posicao('.from("sales_orders")'));
    expect(recusaVersao).toBeLessThan(posicao('vereditoPedidoLocalEdicao('));
    expect(recusaVersao).toBeLessThan(posicao('"pedido_edicao_omie_reivindicar"'));
    // Entre o início do case e a recusa de versão, o único `blocked` é o kill switch (não depende do pedido).
    const antes = bloco.slice(0, recusaVersao).match(/blocked: "[a-z_]+"/g) ?? [];
    expect(antes).toEqual(['blocked: "edicao_desligada"']);
  });

  it('o bloco da action foi encontrado', () => {
    expect(inicio).toBeGreaterThan(-1);
    expect(fim).toBeGreaterThan(inicio);
  });

  it('pedido local e gêmeo são conferidos antes de qualquer escrita (trilha ATP, revisão, Omie)', () => {
    const local = posicao('vereditoPedidoLocalEdicao(');
    const gemeo = posicao('vereditoGemeoEdicao(');
    expect(local).toBeLessThan(gemeo);
    expect(gemeo).toBeLessThan(posicao('from("atp_decisoes").insert'));
    expect(gemeo).toBeLessThan(posicao('registrarRevisao(supabaseAdmin'));
  });

  it('etapa e cliente vivos são conferidos antes do cabeçalho e do delete+add', () => {
    const etapa = posicao('vereditoEtapaEdicao(lidoEdit)');
    const cliente = posicao('vereditoClienteEdicao({');
    const cabecalho = posicao('"AlterarPedidoVenda"');
    const exclusao = posicao('"ExcluirItemPedido"');
    expect(etapa).toBeLessThan(cliente);
    expect(cliente).toBeLessThan(cabecalho);
    expect(cabecalho).toBeLessThan(exclusao);
    // prazo sem escolha e sem leitura recusa antes de a revisão de crédito cair no 999 (Codex r4)
    const parcela = posicao('vereditoParcelaEdicao({ informada: editParcela, viva: omieParcelaEdit })');
    expect(cliente).toBeLessThan(parcela);
    expect(parcela).toBeLessThan(posicao('parcelaEfetiva(editParcela, omieParcelaEdit)'));
    expect(bloco).toContain('if (!vereditoParcela.permitido)');
  });

  it('cabeçalho/frete/classificação vêm da LEITURA — nada de etapa "10", previsão de hoje ou frete do zero', () => {
    expect(bloco).not.toContain('etapa: "10"');
    expect(bloco).not.toMatch(/data_previsao:\s*paraDataOmie\(hojeSP\(\)\)/);
    expect(bloco).not.toContain('modalidade: "0"');
    posicao('cabecalhoDaEdicao({');
    posicao('freteDaEdicao({');
    posicao('informacoesAdicionaisDaEdicao(lidoEdit)');
    expect(bloco).not.toContain('codigo_categoria: editConfig.codigo_categoria');
  });

  it('o payload regravado guarda a âncora do cliente para a próxima edição', () => {
    posicao('codigo_cliente: omieCodigoClienteEdit }');
  });

  // P2-7 (revisão final Fable 2026-11-29): a suíte passava com o `break` removido depois de vereditoLocal,
  // vereditoGemeo e recusaDoDespacho — a edição SEGUIA para o Omie depois de uma recusa. Toda recusa estruturada
  // (`result = { success: false, … }`) do bloco tem de terminar a action no comando seguinte.
  it('toda recusa estruturada do alterar_pedido é seguida de break (nada segue para o Omie)', () => {
    const recusas = [...bloco.matchAll(/result = \{\s*success: false,/g)];
    // 10 recusas hoje (local, posse, gêmeo, tint, ATP, parcela, desconto, crédito, despacho + a do ATP capaz):
    // menos que isso = alguém trocou uma recusa por throw/omitiu — conferir antes de baixar o piso.
    expect(recusas.length).toBeGreaterThanOrEqual(9);
    for (const m of recusas) {
      const resto = bloco.slice(m.index!);
      // fim do literal do objeto (`};`) e o comando seguinte
      const fimObjeto = resto.indexOf('};');
      expect(fimObjeto, `recusa sem fim de objeto: ${resto.slice(0, 80)}`).toBeGreaterThan(-1);
      const seguinte = resto.slice(fimObjeto + 2).trimStart();
      expect(seguinte.startsWith('break;'), `recusa NÃO seguida de break: ${resto.slice(0, 120)}`).toBe(true);
    }
  });

  it('leva 7: quantidade antes da reserva; CFOP do próprio SKU (nada de "5102"); fault definitivo libera a posse', () => {
    expect(posicao('recusaDaQuantidade(editItems)')).toBeLessThan(posicao('"pedido_edicao_omie_reivindicar"'));
    expect(bloco).not.toContain('"5102"');
    expect(bloco).not.toContain('defaultCfop');
    // o plano de CFOP é decidido ANTES do despacho (a recusa não pode vir depois de mutar o Omie)
    const plano = posicao('det: omieCurrentItems, itens: editItensEnvio,');
    expect(plano).toBeLessThan(posicao('"pedido_edicao_omie_despachar"'));
    // N5: a herança do CFOP do PV no SKU novo é allowlist por conta — só a Oben (a Colacor mistura CFOP por produto)
    expect(bloco).toContain('skuNovoHerdaCfopDoPv: editAccount === "oben",');
    expect(bloco).toContain('cfop: planoCfop.cfops[index],');
    const fault = posicao('headerErr instanceof FaultDefinitivoOmie');
    expect(fault).toBeLessThan(posicao('"pedido_edicao_omie_recusada_pelo_omie"'));
    expect(posicao('"pedido_edicao_omie_recusada_pelo_omie"')).toBeLessThan(posicao('"ExcluirItemPedido"'));
    // só com a RPC confirmando (true) a posse sai de "despachada"
    expect(bloco).toMatch(/if \(!recusadaErr && recusadaOk === true\) \{\s*posseEdicao\.fase = "nenhuma";/);
  });

  it('N4: a recusa de CFOP leva o diagnóstico à tela, e o vocabulário casa nas duas pontas', () => {
    expect(bloco).toContain('cfop_diagnostico: planoCfop.diagnostico,');
    const regras = readFileSync(resolve(process.cwd(), 'supabase/functions/omie-vendas-sync/edicao-omie.ts'), 'utf8');
    const uniao = regras.match(/export type DiagnosticoCfop = ([^;]+);/);
    expect(uniao, 'DiagnosticoCfop ausente em edicao-omie.ts').not.toBeNull();
    const daEdge = [...(uniao?.[1] ?? '').matchAll(/"([a-z_]+)"/g)].map((m) => m[1]).sort();
    expect(daEdge).toEqual([...DIAGNOSTICOS_CFOP].sort());
  });

  it('#4427: a releitura final confere o PRAZO (codigo_parcela enviado) e lança ANTES do write-back', () => {
    const releitura = posicao('vereditoParcelaReleitura({\n          enviada: editParcelaEnvio,');
    const lanca = posicao('throw new Error(parcelaNaReleitura.motivo);');
    expect(posicao('"ConsultarPedido",\n            { codigo_pedido: codigoPedido },\n            editAccount,\n            { throwOnTransient: true },')).toBeLessThan(releitura);
    expect(releitura).toBeLessThan(lanca);
    expect(lanca).toBeLessThan(posicao('supabaseAdmin.rpc("aplicar_edicao_pedido_omie"'));
    // `relida` vem da CONSULTA FINAL, nunca de um valor local: comparar a enviada consigo mesma reabriria a #4427 (Codex, nit).
    expect(bloco.slice(releitura, releitura + 260)).toMatch(
      /relida: finalConsultResult\?\.pedido_venda_produto\?\.cabecalho\?\.codigo_parcela\n\s+\?\? finalConsultResult\?\.cabecalho\?\.codigo_parcela,\n\s+\}\);/,
    );
    // A parcela enviada é a mesma que foi ao AlterarPedidoVenda (cabecalhoDaEdicao).
    expect(posicao('codigoParcela: editParcelaEnvio })')).toBeLessThan(releitura);
  });
});
