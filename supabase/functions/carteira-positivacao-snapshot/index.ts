// supabase/functions/carteira-positivacao-snapshot/index.ts
// Cron mensal (dia 1) — congela o mês FECHADO anterior em carteira_positivacao_snapshot.
// Idempotente (upsert por mes,customer_user_id). Auth via x-cron-secret OU master.
//
// Body opcional { mes: 'yyyy-mm-01' } pra backfill manual de um mês específico.
// Default = mês anterior (fuso America/Sao_Paulo).
//
// Setup pg_cron (manual pós-merge):
//   SELECT cron.schedule('carteira-positivacao-snapshot-mensal', '0 8 1 * *',
//     $$ SELECT net.http_post(
//       url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/carteira-positivacao-snapshot',
//       headers := jsonb_build_object('x-cron-secret',
//         (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='CRON_SECRET' LIMIT 1))
//     ); $$);

import { createClient } from 'npm:@supabase/supabase-js@2';
import { authorizeCronOrStaff, corsHeaders } from '../_shared/auth.ts';
import { recusarHumanoNaoMaster } from '../_shared/gate-master.ts';
import {
  carregarCarteiraComElegibilidade,
  carregarContatadosNoMes,
  carregarPedidosDoMes,
  carregarVisitadosNoMes,
} from '../_shared/mapas-paginados.ts';
import type { BancoPostgrest } from '../_shared/paginate.ts';
import { montarLinhasSnapshot } from './montar-linhas.ts';
import { atenderSondaOptions } from '../_shared/sonda-cron.ts';
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from './versao.ts';

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    // Sonda de deploy por cron (F4, onda 1). Só responde com a credencial HMAC válida; sem ela o
    // preflight do browser recebe a mesma resposta de sempre, byte a byte. É o único ramo que um
    // bundle velho já interrompia antes de tudo — por isso o cron pode perguntar sem poder disparar.
    const sonda = await atenderSondaOptions(req, respostaSonda, VERSAO);
    if (sonda) return sonda;
    return new Response('ok', { headers: corsHeaders });
  }

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;

  // O parse do corpo SUBIU para cá (era depois do `createClient`): a sonda tem de decidir sem ter
  // aberto conexão — é o que o gate estrutural "a sonda responde ANTES do createClient" exige, e é
  // o que a torna o único caminho sem custo desta edge. Ver versao.ts / _shared/sonda-versao.ts.
  // O gate acima já aceita `x-cron-secret`, então a sonda não precisa de gate próprio.
  const body = await req.json().catch(() => ({} as { mes?: string }));

  const decisaoSonda = classificarSonda(body);
  if (decisaoSonda.tipo === 'sonda') {
    return new Response(JSON.stringify(respostaSonda(VERSAO)), {
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }
  if (decisaoSonda.tipo === 'ambiguo') {
    return new Response(
      JSON.stringify({ error: erroSondaAmbigua(decisaoSonda.valor, EFEITO) }),
      { status: 400, headers: { ...corsHeaders, 'Content-Type': 'application/json' } },
    );
  }

  // Humano só master: `mes` vem do corpo e o upsert regrava o mês CONGELADO de todos os clientes.
  const recusa = await recusarHumanoNaoMaster(req, auth, 'regravar o retrato mensal da carteira');
  if (recusa) return recusa;

  const supabase = createClient(
    Deno.env.get('SUPABASE_URL')!,
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  );

  // Resolve mês-alvo (default = mês anterior em BRT).
  const nowBrt = new Date(new Date().toLocaleString('en-US', { timeZone: 'America/Sao_Paulo' }));
  const inicio = body.mes
    ? new Date(`${body.mes}T00:00:00`)
    : new Date(nowBrt.getFullYear(), nowBrt.getMonth() - 1, 1);
  const fim = new Date(inicio.getFullYear(), inicio.getMonth() + 1, 1);
  const mesIso = `${inicio.getFullYear()}-${String(inicio.getMonth() + 1).padStart(2, '0')}-01`;
  const fimIso = `${fim.getFullYear()}-${String(fim.getMonth() + 1).padStart(2, '0')}-01`;

  // Leituras COMPLETAS e fail-closed (`_shared/mapas-paginados.ts`). Antes os dois laços eram
  // escritos aqui e descartavam `error`: página que falhava virava "acabou". Num snapshot
  // CONGELADO e idempotente por (mes, customer_user_id) esse parcial é o pior caso do repo —
  // o cliente que comprou é gravado com `had_order_in_month:false` e `revenue_month:0`, ou seja
  // "não consegui ler" carimbado como "não comprou", num mês fechado que ninguém recalcula
  // (docs/agent/money-path.md §2 e §6). Melhor não gravar mês nenhum do que gravar um mês falso.
  const db = supabase as unknown as BancoPostgrest;
  let assignments: Awaited<ReturnType<typeof carregarCarteiraComElegibilidade>>;
  let pedidosDoMes: Awaited<ReturnType<typeof carregarPedidosDoMes>>;
  let contatados: Set<string>;
  let visitados: Set<string>;
  try {
    assignments = await carregarCarteiraComElegibilidade(db);
    pedidosDoMes = await carregarPedidosDoMes(db, mesIso, fimIso);
    // Mesmo fail-closed dos pedidos, e pelo mesmo motivo: leitura de esforço que falha e
    // degrada para conjunto vazio grava `contacted_in_month:false` num cliente que FOI
    // contatado — "não consegui ler" carimbado como "ninguém ligou", congelado num mês que
    // ninguém recalcula. Subdimensionar o esforço infla a positivação espontânea aparente.
    contatados = await carregarContatadosNoMes(db, mesIso, fimIso);
    visitados = await carregarVisitadosNoMes(db, mesIso, fimIso);
  } catch (e) {
    const motivo = e instanceof Error ? e.message : String(e);
    console.error('[carteira-positivacao-snapshot] leitura falhou, snapshot NÃO gravado:', motivo);
    return new Response(
      JSON.stringify({ mes: mesIso, error: `leitura falhou, snapshot não gravado: ${motivo}` }),
      { status: 500, headers: { ...corsHeaders, 'Content-Type': 'application/json' } },
    );
  }

  // Montagem em `montar-linhas.ts` (pura) — o index importa `npm:` e é intestável sob
  // `--no-remote`, então a regra que decide cada campo mora onde o teste alcança.
  const rows = montarLinhasSnapshot(mesIso, assignments, pedidosDoMes, contatados, visitados);

  let upserted = 0;
  let errors = 0;
  for (let i = 0; i < rows.length; i += 500) {
    const { error } = await supabase.from('carteira_positivacao_snapshot')
      .upsert(rows.slice(i, i + 500), { onConflict: 'mes,customer_user_id' });
    if (error) errors++;
    else upserted += Math.min(500, rows.length - i);
  }

  return new Response(JSON.stringify({ mes: mesIso, total: rows.length, upserted, errors }), {
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
});
