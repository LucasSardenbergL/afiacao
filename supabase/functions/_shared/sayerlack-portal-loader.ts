// Trecho do script do NAVEGADOR (Browserless): espera o div#loader do portal Sayerlack sair de cima da tela.
// Interpolado como TEXTO no template `BROWSERLESS_FUNCTION` de `enviar-pedido-portal-sayerlack` e
// `sayerlack-captura-precos`. Mesma regra do #4590, que só alcançou as duas edges que LEEM a Consulta Pedidos
// (`sayerlack-portal-navegador.ts`): lá o trecho segue embutido, para não exigir redeploy de quem já está certo.
//
// Por quê: o portal cobre a tela com um div#loader enquanto carrega, e o clique real (page.click) falha com
// "Node is covered by <div#loader> at the click point" (alerta 844 em 2026-12-11; captura em 2026-12-24, 2 de 2).
// Se não sair no prazo, segue: o clique falha como antes e vira erro, nunca clique às cegas.
//
// Contrato com quem interpola (variáveis do escopo do script): page, trace, t0, budgetFor.
// Sem crase e sem cifrão-chave aqui dentro (é texto de template). Só espera: nenhum clique.
export const ESPERAR_LOADER_SUMIR = `
    const esperarLoaderSumir = async (etapa) => {
      const sumiu = await page.waitForFunction(() => {
        const l = document.querySelector('#loader');
        if (!l) return true;
        const s = window.getComputedStyle(l);
        const r = l.getBoundingClientRect();
        return s.display === 'none' || s.visibility === 'hidden' || s.pointerEvents === 'none'
          || Number(s.opacity) === 0 || r.width === 0 || r.height === 0;
      }, { timeout: budgetFor('loader-' + etapa, 15000), polling: 200 }).then(() => true).catch(() => false);
      trace.push({ step: 'loader_' + etapa, sumiu, t: Date.now() - t0 });
    };
`;
