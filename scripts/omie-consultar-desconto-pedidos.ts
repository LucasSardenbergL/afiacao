// omie-consultar-desconto-pedidos.ts — leitura SÓ LEITURA, no Omie, do desconto por item de pedidos
// específicos da Oben (ConsultarPedido), com a MESMA régua da edge `omie-desconto-backfill`
// (`descontoItemOmie` + `conferirTotalPedido`). Nasceu para os 3 pedidos que o backfill recusa por
// `ambiguo` (duas linhas idênticas no mesmo pedido): ver docs/historico/sales-desconto-3-importados-oben.md.
//
// Uso (no Mac):  bun scripts/omie-consultar-desconto-pedidos.ts <codigo_pedido> [...]
// Credenciais: ~/.config/afiacao/omie-oben.env. A chave NUNCA é impressa (erros passam por `redigirSegredo`).
// Saída: uma linha JSON por pedido, e `FIM_OK` no fim. Exit: 0 ok · 2 sem credencial · 1 falha da API.
import { existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { redigirSegredo } from '../supabase/functions/_shared/omie-falha';
import { descontoItemOmie, finitoNaoNegativo } from '../supabase/functions/_shared/desconto-omie';
import { conferirTotalPedido, type ItemOmieDetalhe } from '../supabase/functions/_shared/desconto-backfill';

type ItemLido = ItemOmieDetalhe & { produto?: { valor_total?: number | string | null } | null };
interface RespostaConsultar {
  faultstring?: string;
  pedido_venda_produto?: {
    cabecalho?: { numero_pedido?: string | number; etapa?: string };
    infoCadastro?: { cancelado?: string };
    total_pedido?: { valor_descontos?: number | string | null } & Record<string, unknown>;
    det?: ItemLido[];
  };
}

const arq = join(homedir(), '.config/afiacao/omie-oben.env');
if (!existsSync(arq)) { console.error('sem credencial'); process.exit(2); }
const env = Object.fromEntries(
  readFileSync(arq, 'utf8').split('\n').filter((l) => l.includes('=')).map((l) => {
    const i = l.indexOf('=');
    return [l.slice(0, i).trim(), l.slice(i + 1).trim().replace(/^["']|["']$/g, '')];
  }),
);
const app_key = env.OMIE_OBEN_APP_KEY;
const app_secret = env.OMIE_OBEN_APP_SECRET;
if (!app_key || !app_secret) { console.error('credencial ilegível'); process.exit(2); }

const codigos = process.argv.slice(2).map(Number);
if (codigos.length === 0 || codigos.some((c) => !Number.isSafeInteger(c) || c <= 0)) {
  console.error('uso: bun scripts/omie-consultar-desconto-pedidos.ts <codigo_pedido> [...]');
  process.exit(2);
}

try {
  for (const codigo_pedido of codigos) {
    const r = await fetch('https://app.omie.com.br/api/v1/produtos/pedido/', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ call: 'ConsultarPedido', app_key, app_secret, param: [{ codigo_pedido }] }),
    });
    const j = await r.json() as RespostaConsultar;
    if (!r.ok || j.faultstring) throw new Error(`HTTP ${r.status}: ${j.faultstring ?? 'sem corpo'}`);
    const p = j.pedido_venda_produto;
    const det: ItemLido[] = p?.det ?? [];
    const itens = det.map((d) => {
      const prod = d.produto ?? {};
      const q = finitoNaoNegativo(prod.quantidade);
      const pu = finitoNaoNegativo(prod.valor_unitario);
      const bruto = q !== null && pu !== null ? q * pu : null;
      return {
        codigo_produto: prod.codigo_produto, quantidade: prod.quantidade, valor_unitario: prod.valor_unitario,
        tipo_desconto: prod.tipo_desconto ?? null, percentual_desconto: prod.percentual_desconto ?? null,
        valor_desconto: prod.valor_desconto ?? null, valor_total: prod.valor_total ?? null,
        desconto_apurado: descontoItemOmie(prod, bruto),
      };
    });
    const total = conferirTotalPedido(det, p?.total_pedido?.valor_descontos);
    console.log(JSON.stringify({
      codigo_pedido, numero_pedido: p?.cabecalho?.numero_pedido ?? null, etapa: p?.cabecalho?.etapa ?? null,
      cancelado: p?.infoCadastro?.cancelado ?? null,
      total_pedido: p?.total_pedido ?? null, conferencia_total: total, itens,
    }));
  }
  console.log('FIM_OK');
} catch (e) {
  console.error(redigirSegredo(String(e instanceof Error ? e.message : e).split(app_key).join("[k]").split(app_secret).join("[s]")));
  process.exit(1);
}
