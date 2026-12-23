// supabase/functions/scoring-recalc-batch/index.ts
//
// Cron noturno (03:00 BRT = 06:00 UTC) que:
//   1. Drena a fila score_recalc_pending (chamadas inseridas que ainda não recalcularam)
//   2. Recalcula todos os pares (customer_user_id, farmer_id) com calls nos últimos 30 dias
//
// Invoca scoring-recalc-client internamente via fetch.
// Auth cron via header x-cron-secret (CRON_SECRET env var).
//
// pg_cron: `scoring-recalc-batch-nightly` JÁ ESTÁ ATIVO em produção (`'0 6 * * *'`, conferido em
// `cron.job` 2026-07-21). O bloco abaixo é o comando REAL que está rodando — serve para DR ou para
// recriar (`cron.schedule` faz upsert por nome → idempotente), NÃO é um setup pendente:
//   SELECT cron.schedule('scoring-recalc-batch-nightly', '0 6 * * *',
//     $$ SELECT net.http_post(
//       url := 'https://fzvklzpomgnyikkfkzai.supabase.co/functions/v1/scoring-recalc-batch',
//       headers := jsonb_build_object('Content-Type', 'application/json',
//         'x-cron-secret', (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'CRON_SECRET' LIMIT 1)),
//       timeout_milliseconds := 55000
//     ); $$
//   );
//
// Este bloco documentava `current_setting('app.cron_shared_key', true)` — GUC que não existe no
// projeto. O `true` (missing_ok) devolve NULL calado, o header sai nulo e a edge responde 401, com
// `cron.job_run_details` marcando `succeeded` mesmo assim (só registra o ENQUEUE do net.http_post;
// a verdade HTTP está em `net._http_response`). Quem criou o cron não seguiu o comentário — ele
// descrevia um setup que nunca existiu. Nenhum dos crons vivos usa a GUC.
//
// `timeout_milliseconds` também faltava, e é obrigatório: o default do pg_net é 5s e mataria o
// batch em silêncio. 55000 é o valor em prod; o teto padrão da casa é 150000 (docs/agent/sync.md)
// — alinhar os dois é follow-up, não deste PR.
//
// Schedule é UTC (`cron.timezone` vazio, #1510): '0 6' = 03:00 BRT, como diz o cabeçalho acima.

import { createClient } from 'npm:@supabase/supabase-js@2';
import { authorizeCronOrStaff, corsHeaders } from '../_shared/auth.ts';
import { recusarHumanoNaoMaster } from '../_shared/gate-master.ts';
import { carregarExcluidosDaCarteira, carregarOwnerMap } from '../_shared/mapas-paginados.ts';
import type { BancoPostgrest } from '../_shared/paginate.ts';
import { classificarSonda, EFEITO, erroSondaAmbigua, respostaSonda, VERSAO } from './versao.ts';

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders });

  const auth = await authorizeCronOrStaff(req);
  if (!auth.ok) return auth.response;

  // Sonda de versão ({"probe":true}) — ANTES do createClient, para seguir sendo o único caminho
  // sem custo. Ver `versao.ts` (que documenta o custo do bundle VELHO) e `_shared/sonda-versao.ts`.
  // O gate acima já aceita `x-cron-secret`, que é como o founder invoca do SQL Editor, então a
  // sonda não precisa de gate próprio.
  const corpoBruto = await req.json().catch(() => ({}));
  const decisaoSonda = classificarSonda(corpoBruto);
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
  // O lote chama o *-client com x-cron-secret: sem este gate, employee contornava por aqui o gate de lá.
  const recusaMaster = await recusarHumanoNaoMaster(req, auth, 'recalcular os scores');
  if (recusaMaster) return recusaMaster;

  const supabase = createClient(
    Deno.env.get('SUPABASE_URL')!,
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
  );

  const clientUrl = `${Deno.env.get('SUPABASE_URL')!}/functions/v1/scoring-recalc-client`;
  // Internal cron-to-cron auth: pass the same CRON_SECRET the batch itself accepted.
  const cronSecret = Deno.env.get('CRON_SECRET') ?? '';
  if (!cronSecret) {
    console.warn('[scoring-recalc-batch] CRON_SECRET not set; downstream calls to scoring-recalc-client will be rejected');
  }

  // 1. Drena fila pendente (chamadas inseridas hoje que ainda não recalcularam)
  const drainResp = await fetch(clientUrl, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'x-cron-secret': cronSecret,
    },
    body: JSON.stringify({ drain_queue: true, max_drain: 500 }),
  });
  const drained = await drainResp.json().catch(() => ({}));

  // 2. Decay diário: recalcula só os clientes COM atividade (call) nos últimos 30d,
  //    mapeando farmer_id = DONO da carteira (Opção A; codex 2026-05-24). Garante o
  //    refresh do decay temporal (um sinal de 30 dias atrás muda de peso todo dia)
  //    sem fan-out da carteira inteira (~6908 estouraria o timeout de 50s). O backfill
  //    completo da carteira é feito pela fila no rollout, não aqui.
  //    ANTI-DRIFT: o dono vem de carteira_assignments, nunca do farmer_id da ligação.

  // ownerMap (customer_user_id → owner_user_id) e excluídos: leitura COMPLETA e fail-closed
  // em `_shared/mapas-paginados.ts`. Antes o laço era escrito aqui e descartava `error`, então
  // página que falhava virava "acabou" — e o efeito não era "menos linhas", era TROCA DE REGRA:
  // com o ownerMap parcial o `?? p.farmer_id` lá embaixo assume o volante e atribui o score a
  // QUEM LIGOU em vez do dono, exatamente o que o ANTI-DRIFT acima proíbe; e o excluído some do
  // Set e volta ao fan-out. Melhor não recalcular do que recalcular errado em silêncio
  // (docs/agent/money-path.md §6/§7).
  let ownerMap: Map<string, string>;
  let flaggeds: Set<string>;
  try {
    const db = supabase as unknown as BancoPostgrest;
    ownerMap = await carregarOwnerMap(db);
    flaggeds = await carregarExcluidosDaCarteira(db);
  } catch (e) {
    const motivo = e instanceof Error ? e.message : String(e);
    console.error('[scoring-recalc-batch] leitura da carteira falhou:', motivo);
    return new Response(
      JSON.stringify({ error: `leitura da carteira falhou: ${motivo}`, drained }),
      { status: 500, headers: { ...corsHeaders, 'Content-Type': 'application/json' } },
    );
  }

  const { data: pairs, error: pErr } = await supabase
    .from('farmer_calls')
    .select('customer_user_id, farmer_id')
    .gte('started_at', new Date(Date.now() - 30 * 24 * 3600 * 1000).toISOString())
    .not('customer_user_id', 'is', null);

  if (pErr) {
    return new Response(JSON.stringify({ error: pErr.message }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }

  // Dedup por CLIENTE (1 score por cliente); farmer_id = dono (fallback: quem ligou).
  const unique = new Map<string, { customer_user_id: string; farmer_id: string }>();
  for (const p of (pairs ?? []) as Array<{ customer_user_id: string; farmer_id: string }>) {
    if (flaggeds.has(p.customer_user_id)) continue;
    unique.set(p.customer_user_id, {
      customer_user_id: p.customer_user_id,
      farmer_id: ownerMap.get(p.customer_user_id) ?? p.farmer_id,
    });
  }

  // Process pairs in concurrent batches to fit within edge function 50s timeout.
  // 10 concurrent × ~500ms each = ~5s per batch, so 200 pairs = ~10s total.
  const CONCURRENCY = 10;
  const allPairs = Array.from(unique.values());
  const results: Array<{ customer_user_id: string; farmer_id: string; ok: boolean }> = [];

  for (let i = 0; i < allPairs.length; i += CONCURRENCY) {
    const chunk = allPairs.slice(i, i + CONCURRENCY);
    const chunkResults = await Promise.all(
      chunk.map(async (pair) => {
        try {
          const r = await fetch(clientUrl, {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'x-cron-secret': cronSecret,
            },
            body: JSON.stringify(pair),
          });
          const j = await r.json().catch(() => ({}));
          return { ...pair, ok: r.ok, ...j };
        } catch (err) {
          return { ...pair, ok: false, error: String(err) };
        }
      }),
    );
    results.push(...chunkResults);
  }

  return new Response(JSON.stringify({
    drained,
    recalculated: results.length,
    errors: results.filter((r) => !r.ok).length,
  }), {
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
});
