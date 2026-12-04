// omie-consultar-cfop-pedidos.ts — leitura SÓ LEITURA, no Omie (ConsultarPedido), do CFOP por item de PVs,
// classificados pela MESMA régua da edição (`planoCfopDaReinclusao` da edge omie-vendas-sync).
// Nasceu para fechar o N4/N5 da revisão final do /sales: ver docs/historico/sales-cfop-n4-n5.md.
//
// Uso (no Mac):  bun scripts/omie-consultar-cfop-pedidos.ts <oben|colacor|colacor_sc> <codigo_pedido> [...]
// Credenciais: ~/.config/afiacao/omie-<conta>.env. A chave NUNCA é impressa (erros passam por `redigirSegredo`).
// Saída: uma linha JSON por pedido e `FIM_OK` no fim. Exit: 0 ok · 2 uso/credencial · 1 falha da API.
// Por pedido, duas simulações da edição: reenviar os mesmos SKUs (`plano_mesmos_skus`) e incluir um SKU novo
// (`plano_sku_novo_se_herdasse`, SKU fictício, com a herança SEMPRE ligada: mede o PV; a edge só herda na Oben).
import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { redigirSegredo } from '../supabase/functions/_shared/omie-falha';
import { planoCfopDaReinclusao } from '../supabase/functions/omie-vendas-sync/edicao-omie';

type ItemLido = {
  produto?: { codigo_produto?: unknown; cfop?: unknown; descricao?: unknown };
  imposto?: { cfop?: unknown } & Record<string, unknown>;
};
interface RespostaConsultar {
  faultstring?: string;
  pedido_venda_produto?: {
    cabecalho?: { numero_pedido?: string | number; etapa?: string };
    infoCadastro?: { cancelado?: string; faturado?: string };
    det?: ItemLido[];
  };
}

const CONTAS = { oben: 'OMIE_OBEN', colacor: 'OMIE_COLACOR', colacor_sc: 'OMIE_COLACOR_SC' } as const;
const conta = process.argv[2] as keyof typeof CONTAS;
const codigos = process.argv.slice(3).map(Number);
if (!(conta in CONTAS) || codigos.length === 0 || codigos.some((c) => !Number.isSafeInteger(c) || c <= 0)) {
  console.error('uso: bun scripts/omie-consultar-cfop-pedidos.ts <oben|colacor|colacor_sc> <codigo_pedido> [...]');
  process.exit(2);
}
const arq = join(homedir(), `.config/afiacao/omie-${conta}.env`);
if (!existsSync(arq)) { console.error('sem credencial'); process.exit(2); }
const env = Object.fromEntries(
  readFileSync(arq, 'utf8').split('\n').filter((l) => l.includes('=')).map((l) => {
    const i = l.indexOf('=');
    return [l.slice(0, i).trim(), l.slice(i + 1).trim().replace(/^["']|["']$/g, '')];
  }),
);
const app_key = env[`${CONTAS[conta]}_APP_KEY`];
const app_secret = env[`${CONTAS[conta]}_APP_SECRET`];
if (!app_key || !app_secret) { console.error('credencial ilegível'); process.exit(2); }

const SKU_FICTICIO = 9_007_199_254_740_000; // nunca existe no PV: força o ramo "SKU novo herda o CFOP do PV"
const espera = (ms: number) => new Promise((r) => setTimeout(r, ms));
const texto = (v: unknown) => (typeof v === 'string' || typeof v === 'number' ? String(v).trim() : '');

try {
  for (const codigo_pedido of codigos) {
    const r = await fetch('https://app.omie.com.br/api/v1/produtos/pedido/', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ call: 'ConsultarPedido', app_key, app_secret, param: [{ codigo_pedido }] }),
      signal: AbortSignal.timeout(30_000), // sem isto um socket mudo pendura a leitura indefinidamente
    });
    const j = await r.json() as RespostaConsultar;
    // PV apagado no Omie (o espelho ainda tem o id): registra e segue — é dado da amostra, não falha da leitura.
    if (/Pedido não cadastrado/i.test(j.faultstring ?? '')) {
      console.log(JSON.stringify({ conta, codigo_pedido, nao_cadastrado: true }));
      await espera(350);
      continue;
    }
    if (!r.ok || j.faultstring) throw new Error(`HTTP ${r.status}: ${j.faultstring ?? 'sem corpo'}`);
    const p = j.pedido_venda_produto;
    // `det` no pedido ou na raiz (o mesmo drift que a edge aceita); leitura sem item é sinalizada, nunca vira "ok".
    const det: ItemLido[] = p?.det ?? (j as { det?: ItemLido[] }).det ?? [];
    const mesmos = det.map((d) => ({ omie_codigo_produto: d.produto?.codigo_produto, descricao: d.produto?.descricao }));
    const plano = (itens: typeof mesmos) => {
      const v = planoCfopDaReinclusao({ det, itens, skuNovoHerdaCfopDoPv: true }); // mede o PV; a herança por conta é da edge
      return v.ok ? { ok: true, cfops: [...new Set(v.cfops)] } : { ok: false, diagnostico: v.diagnostico };
    };
    console.log(JSON.stringify({
      conta, codigo_pedido, numero_pedido: p?.cabecalho?.numero_pedido ?? null, etapa: p?.cabecalho?.etapa ?? null,
      cancelado: p?.infoCadastro?.cancelado ?? null, faturado: p?.infoCadastro?.faturado ?? null,
      itens: det.map((d) => ({
        sku: d.produto?.codigo_produto ?? null,
        cfop_produto: texto(d.produto?.cfop) || null,
        cfop_imposto: texto(d.imposto?.cfop) || null,
        chaves_imposto: Object.keys(d.imposto ?? {}).sort(),
      })),
      leitura_sem_itens: det.length === 0,
      plano_mesmos_skus: plano(mesmos),
      // REGRA ANTIGA (herança sempre ligada): mede o PV, não a decisão da edge — que só herda na Oben (v1.68).
      plano_sku_novo_se_herdasse: plano([...mesmos, { omie_codigo_produto: SKU_FICTICIO, descricao: 'SKU novo (simulado)' }]),
    }));
    await espera(350); // ~3 chamadas/s: longe do teto do Omie
  }
  console.log('FIM_OK');
} catch (e) {
  console.error(redigirSegredo(String(e instanceof Error ? e.message : e).split(app_key).join('[k]').split(app_secret).join('[s]')));
  process.exit(1);
}
