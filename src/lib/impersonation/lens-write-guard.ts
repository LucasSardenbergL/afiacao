let lensActive = false;
// Quem quer REAGIR à lente sem o contexto (o `useLenteAtiva`) assina aqui; o guard em si não precisa.
const ouvintesLente = new Set<() => void>();
export function setLensActive(v: boolean): void {
  if (lensActive === v) return;
  lensActive = v;
  ouvintesLente.forEach((f) => f());
}
export function isLensActive(): boolean { return lensActive; }
export function assinarLente(f: () => void): () => void {
  ouvintesLente.add(f);
  return () => { ouvintesLente.delete(f); };
}

export class LensReadOnlyError extends Error {
  constructor(public readonly op: string) {
    super(`Ação "${op}" indisponível na lente (somente leitura). Saia da lente para editar.`);
    this.name = 'LensReadOnlyError';
  }
}

const BLOCKED_QUERY = new Set(['insert', 'update', 'upsert', 'delete']);
// Inclui `update` (PUT em StorageFileApi.update) além de upload/remove/move/copy.
const BLOCKED_STORAGE = new Set(['upload', 'update', 'remove', 'move', 'copy', 'createSignedUploadUrl', 'uploadToSignedUrl']);

// RPC na lente: bloqueia por PADRÃO (read-only de verdade, fail-closed). Há RPCs
// mutantes acionáveis na lente — registrar_contato_rota (lista de ligação),
// confirmar_item_picking (fila offline), ciclo_oportunidade_do_dia/
// sugerir_negociacao_paralela_hoje (geram pedidos/sugestões) — que gravariam como
// master se passassem cru. Libera leitura por convenção de nome (get_/list_) +
// allowlist explícita p/ os READs com nome em PORTUGUÊS (listar_/ciclo_/estimar_ não
// casam o prefixo `list_`). ⚠️ Só entram aqui RPCs comprovadamente PURAS de leitura
// (sem persistir nada) — ciclo_/sugerir_ são ESCRITAS e ficam de fora de propósito.
// log_impersonation_start/end_impersonation rodam no client SEM guard (supabaseUnguarded
// no ImpersonationContext) — são o bookkeeping da própria lente, não precisam estar aqui.
const RPC_READONLY_ALLOWLIST = new Set<string>([
  // Oportunidades (migration 20261223210000): conta os eventos que pedem o ciclo hoje. SELECT puro, STABLE. O gerador
  // (ciclo_oportunidade_do_dia) segue BLOQUEADO.
  'ciclo_oportunidade_eventos',
  // Radar (migration 20261029201200) — SELECT puro, sem persistir nada. A ficha mostra quem atende o lead, o aviso
  // de telefone compartilhado e os conflitos ABERTOS do lead (a RPC só lê, sob FOR SHARE).
  'radar_atendimentos_ativos',
  'radar_telefone_compartilhado',
  // Contato provável da contabilidade (migration 20261109140000): leitura STABLE. A correção
  // (radar_contato_contabil_corrigir) fica BLOQUEADA na lente.
  'radar_contato_contabil_da_empresa',
  'radar_estado_cadastro_omie',
  // Radar (migration 20261104201756) — STABLE, só lê: o "possível vínculo/sucessor de cliente" da ficha.
  'radar_possiveis_vinculos',
  // Sucessão declarada (migration 20261107013000) — STABLE, só leem: o selo da ficha e a prévia dos pedidos.
  'cliente_sucessoes_do_documento',
  'cliente_sucessao_previa',
  // Plano de rateio (migration 20261108000000 + a leitura do 20261107210000) — STABLE, só leem: o plano vigente, os
  // itens/destinos da tela do plano e a herança na ficha do vendedor. Publicar/revogar o plano ficam BLOQUEADOS.
  'cliente_sucessao_plano_do_evento',
  'cliente_sucessao_plano_itens',
  'venda_heranca_comprador',
  // Radar (migration 20261030233200) — SELECT puro da amostra de controle vigente, intercalada na fila.
  'radar_amostra_vigente',
  // Radar D2 (migration 20261106181000) — STABLE, só lê: os leads do card "Prospectar hoje" (o sensor do card é
  // outra RPC, radar_registrar_card_servido, que fica BLOQUEADA na lente de propósito).
  'radar_prospectar_hoje',
  // Radar pacote F (migration 20261107220500) — STABLE, só lê: o território que vira o recorte "Perto dos seus
  // clientes" da fila do /radar (na lente, o da persona vista).
  'radar_meu_territorio',
  // Radar O3b (migration 20261113110100) — STABLE, só lê: todos os retornos vencidos, paginados (o "Ver todos" da agenda).
  'radar_meus_retornos',
  // Radar D1 (migration 20261107140001) — STABLE, só lê: o painel do e-mail semanal (só master). As escritas
  // (radar_email_semanal_definir/_cron) ficam BLOQUEADAS na lente.
  'radar_email_semanal_painel',
  // Radar H (migration 20261107233000) — STABLE, só lê: o funil do lead empurrado (master/gestor). Os registradores
  // do 2º momento e das falhas (radar_registrar_ficha_entregue/_falha_sensor) GRAVAM e ficam BLOQUEADOS na lente.
  'radar_funil',
  'radar_funil_experimento', // pacote M (20261111134500): STABLE, só lê o experimento da coorte (mesmo gate do funil)
  // Cockpit financeiro (migration 20261101210000) — STABLE, SECURITY INVOKER, só agrega saldo de títulos sob a RLS.
  'fin_saldo_titulos_por_status',
  // Crédito (migration 20261106205557) — STABLE, só lê: o aviso de vínculo com cliente que tem título vencido.
  // O sensor (credito_vinculo_aviso_registrar) GRAVA e fica de fora de propósito.
  'credito_vinculo_aviso',
  // Extrato bancário F1 (migration 20261121123119) — STABLE, SECURITY INVOKER, leitura pura: o resumo diário da tela.
  // banco_conta_registrar_ancora / banco_extrato_marcar_conferido GRAVAM e ficam de fora de propósito.
  'banco_extrato_resumo_dia',
  // Clientes (onda C) — STABLE, SECURITY INVOKER, só SELECT (conferido em prod: provolatile='s', sem
  // INSERT/UPDATE/DELETE no corpo). É a leitura da base completa da tela /admin/customers: bloqueada,
  // a lente mostrava "não foi possível carregar os clientes" para o master inspecionando uma vendedora.
  'listar_clientes_base',
  // Lista /sales (migration 20261123120000) — STABLE, SECURITY INVOKER (conferido em prod 2026-11-27:
  // provolatile='s'; não-volátil não pode gravar). "Meus pedidos" e o valor do recorte: bloqueadas,
  // a lente via "Não foi possível carregar os pedidos" (revisão /sales #13).
  'order_feed_do_vendedor',
  'order_feed_total',
  // Payload Omie do pedido (parcelas do cupom) — STABLE, SECURITY DEFINER com gate staff, só SELECT.
  // `contato_cliente_operacional` (VOLÁTIL: grava o ledger de acesso) fica BLOQUEADA de propósito — o
  // detalhe do pedido abre sem ela na lente (revisão /sales #22).
  'staff_get_sales_order_payload',
]);
function isReadOnlyRpc(name: string): boolean {
  return name.startsWith('get_') || name.startsWith('list_') || RPC_READONLY_ALLOWLIST.has(name);
}

/**
 * Resultado "bloqueado": encadeável (qualquer método retorna a si mesmo) E thenable
 * (rejeita com LensReadOnlyError). Não lançamos síncrono de propósito: várias telas
 * de leitura disparam uma mutação no mount (ex.: snapshot via `.upsert(...).then(...)`)
 * e um throw síncrono escaparia do `.then/.catch`, quebrando a leitura. Assim,
 * `.insert().select().single()` encadeia e o `await`/`.then`/`.catch` trata a rejeição.
 * `Promise.reject` só é materializada quando há um consumidor (then/catch/finally),
 * evitando unhandledRejection em chamadas fire-and-forget.
 */
function blockedResult(op: string): unknown {
  const err = new LensReadOnlyError(op);
  const proxy: unknown = new Proxy({} as object, {
    get(_t, prop): unknown {
      if (prop === 'then') {
        return (onF?: ((v: unknown) => unknown) | null, onR?: ((e: unknown) => unknown) | null) =>
          Promise.reject(err).then(onF ?? undefined, onR ?? undefined);
      }
      if (prop === 'catch') {
        return (onR?: ((e: unknown) => unknown) | null) => Promise.reject(err).catch(onR ?? undefined);
      }
      if (prop === 'finally') {
        return (onFin?: (() => void) | null) => Promise.reject(err).finally(onFin ?? undefined);
      }
      // Qualquer método de encadeamento (.select, .eq, .single, .maybeSingle, ...)
      // permanece bloqueado e continua encadeável.
      return () => proxy;
    },
  });
  return proxy;
}

function guardMethods<T extends object>(obj: T, blocked: Set<string>): T {
  return new Proxy(obj, {
    get(targetObj, prop, receiver) {
      const orig = Reflect.get(targetObj, prop, receiver);
      if (typeof prop === 'string' && blocked.has(prop) && typeof orig === 'function') {
        return (...args: unknown[]) => {
          if (lensActive) return blockedResult(prop);
          return (orig as (...a: unknown[]) => unknown).apply(targetObj, args);
        };
      }
      return orig;
    },
  });
}

/**
 * Bloqueia `functions.invoke` na lente. Edge Functions costumam ter efeito externo
 * (enviam WhatsApp/e-mail, gravam com service_role) — escapariam do guard de
 * PostgREST/storage. Em modo lente, `invoke` é tratado como mutação por padrão
 * (conservador). Se uma function de LEITURA precisar rodar na lente, vira allowlist
 * explícita na auditoria (Fase 1.5).
 */
function guardFunctions(functions: unknown): unknown {
  if (!functions || typeof functions !== 'object') return functions;
  return new Proxy(functions as object, {
    get(fObj, fProp, fRecv) {
      if (fProp === 'invoke') {
        const orig = Reflect.get(fObj, fProp, fRecv);
        if (typeof orig === 'function') {
          return (...args: unknown[]) => {
            if (lensActive) return blockedResult('functions.invoke');
            return (orig as (...a: unknown[]) => unknown).apply(fObj, args);
          };
        }
      }
      return Reflect.get(fObj, fProp, fRecv);
    },
  });
}

/**
 * Envolve o supabase client para bloquear mutações enquanto a lente está ativa:
 * PostgREST (`from().insert/update/upsert/delete`), storage (upload/update/remove/...)
 * e `functions.invoke`. NÃO é barreira de segurança (o servidor ainda autoriza o
 * master) — torna o "somente leitura" verdade no cliente. `select`, `rpc`, `auth`,
 * realtime e `storage` de leitura passam.
 *
 * Retorna `T` (mesmo tipo do client) para preservar a tipagem da API pública.
 */
export function createLensGuardedClient<
  QB extends object,
  BK extends object,
  T extends { from: (...a: never[]) => QB; storage: { from: (...a: never[]) => BK } }
>(client: T): T {
  return new Proxy(client, {
    get(targetObj, prop, receiver) {
      if (prop === 'from') {
        return (...args: unknown[]) =>
          guardMethods((targetObj.from as (...a: unknown[]) => QB)(...args), BLOCKED_QUERY);
      }
      if (prop === 'storage') {
        // `Reflect.get` (com o receiver) preserva o getter do supabase-js; o retorno é `any`, e a
        // anotação o amarra ao tipo declarado em `T` em vez de a um formato inventado.
        const storage: T['storage'] = Reflect.get(targetObj, prop, receiver);
        return new Proxy(storage, {
          get(sObj, sProp, sRecv) {
            if (sProp === 'from') {
              return (...args: unknown[]) =>
                guardMethods((sObj.from as (...a: unknown[]) => BK)(...args), BLOCKED_STORAGE);
            }
            return Reflect.get(sObj, sProp, sRecv);
          },
        });
      }
      if (prop === 'functions') {
        return guardFunctions(Reflect.get(targetObj, prop, receiver));
      }
      if (prop === 'rpc') {
        const orig = Reflect.get(targetObj, prop, receiver);
        if (typeof orig === 'function') {
          return (...args: unknown[]) => {
            const name = typeof args[0] === 'string' ? args[0] : '';
            if (lensActive && !isReadOnlyRpc(name)) return blockedResult(`rpc:${name}`);
            return (orig as (...a: unknown[]) => unknown).apply(targetObj, args);
          };
        }
        return orig;
      }
      return Reflect.get(targetObj, prop, receiver);
    },
  }) as T;
}
