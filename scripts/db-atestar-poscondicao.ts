#!/usr/bin/env bun
/**
 * db-atestar-poscondicao.ts — a PÓS-CONDIÇÃO read-only de uma migration aplicada FORA do envelope.
 * ============================================================================================
 *
 * ## Por que existe (rodada 2 do vigia do Publish, M2)
 *
 * O vigia só libera o front por migration quando há recibo `aplicada` em `public.db_aplicacoes` —
 * e só o `bun run db:aplicar` grava recibo. Migration colada no SQL Editor (ou aplicada pelo MCP)
 * nunca ganha recibo, e o front fica RETIDO até alguém gravar `liberar` à mão. O `db:aplicar --atestar`
 * fecha esse buraco SEM virar declaração pura: o recibo só nasce depois que o BANCO mostra o efeito.
 *
 * ## Regra (endurecimento de 2026-12-05, revisão Codex: 7 P0 de verde falso)
 *
 * **Prova inteira ou NAO_PROVAVEL.** O dano é só um: igualdade falsa (o banco diverge do arquivo e a
 * prova diz OK). Normalização imperfeita que dá FALTA num estado certo é falso VERMELHO — aceitável, cai
 * no `--pos`. Por isso:
 *   · nome não prova nada: função pela assinatura exata + argumentos/defaults + retorno + corpo + atributos;
 *     tabela por coluna (tipo/typmod/nullable/default/ORDEM) e constraints, sem extras; índice pela
 *     definição inteira; policy por comando/papéis/permissiva/predicado; trigger por evento/função/ligado;
 *   · a normalização é do PRÓPRIO servidor (`format_type(to_regtype…)`, `quote_ident`, `to_regprocedure`,
 *     `pg_get_*def`): tipo desconhecido vira NULL e a comparação vira FALTA;
 *   · o que não normaliza no servidor read-only é NAO_PROVAVEL: VIEW, predicado de policy ≠ true/false,
 *     CHECK, WHEN de trigger, DEFAULT fora da lista branca, ADD COLUMN com DEFAULT (o valor das linhas
 *     antigas não está no catálogo), DROP TABLE seguido de CREATE (os dados), DO (passar em READ ONLY não
 *     prova que o ramo rodou), `SET search_path` de topo, nome sem schema explícito;
 *   · cada comando é lido por TOKENS e o parser precisa consumir todos: sobra de token = NAO_PROVAVEL
 *     (é o que impedia COMMENT ON/SET/NOTIFY de "engolir" o comando seguinte);
 *   · estado FINAL por objeto, em ordem ("último vence"): DROP depois de CREATE pede ausência; ALTER
 *     FUNCTION depois de CREATE sobrescreve o atributo; GRANT/REVOKE por (objeto, papel, privilégio).
 *
 * Uso: bun scripts/db-atestar-poscondicao.ts <arquivo.sql>
 *   stdout: o SQL da pós-condição (para o psql-ro), terminando em `POSCONDICAO_FIM n=<N>`
 *   stderr: `NAO_PROVAVEL <comando resumido> (motivo)` por comando sem prova automática
 *   exit: 0 = tudo provável · 3 = há NAO_PROVAVEL (o SQL sai mesmo assim) · 2 = mecânica
 */
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { mensagemDeErro } from '@/lib/erro-mensagem';

export type Checagem = { objeto: string; sql: string };
/** um efeito no estado final: `chave` recebe `checagens` (substituindo); `limpa` apaga antes as chaves com esse prefixo */
export type Efeito = { chave: string; checagens: Checagem[]; limpa?: string };
export type Classificacao =
  | { tipo: 'checagens'; checagens: Checagem[]; efeitos: Efeito[]; tabela?: Tabela; altera?: Altera }
  | { tipo: 'ignorado'; motivo: string }
  // `chave`: o objeto que o comando não provável deixa em estado DESCONHECIDO (quando o parser chegou a ler
  // o nome). O plano esquece o que um comando ANTERIOR tinha dito dele — senão o DROP de antes segue
  // pedindo ausência de um objeto que o CREATE recriou (#4663: falso vermelho que nem o --pos desfazia).
  | { tipo: 'nao_provavel'; resumo: string; chave?: string };
type Tabela = { s: string; n: string; cols: string[]; ncons: number };
type Altera = { s: string; n: string; cols: string[]; cons: string[] };

// ─────────────────────────────────────────────────────────────────────────────────────────────────
// Tokenizador
// ─────────────────────────────────────────────────────────────────────────────────────────────────
export type Tok = { k: 'id' | 'qid' | 'str' | 'num' | 'op' | 'dol'; v: string; e?: boolean; ini: number; fim: number };

const ID_INI = /[A-Za-z_\u0080-￿]/;
const ID_CHR = /[A-Za-z0-9_$\u0080-￿]/;
const OP_CHR = /[+\-*/<>=~!@#%^&|`?]/;

/** string '…' (ou E'…' com `esc`): devolve [valor, índice após o fecho]. Sem fecho → lança. */
function lerString(sql: string, i: number, esc: boolean): [string, number] {
  let j = i + 1;
  let v = '';
  for (;;) {
    if (j >= sql.length) throw new Error('string sem fechamento');
    const c = sql[j];
    if (esc && c === '\\') {
      if (j + 1 >= sql.length) throw new Error('string sem fechamento');
      const d = sql[j + 1];
      v += d === "'" || d === '\\' ? d : `\\${d}`;
      j += 2;
      continue;
    }
    if (c === "'") {
      if (sql[j + 1] === "'") { v += "'"; j += 2; continue; }
      return [v, j + 1];
    }
    v += c;
    j++;
  }
}

/** Tokens do SQL, sem comentários. Comentário/string/identificador/dollar-quote sem fecho → lança (MECANICA). */
export function tokenizar(sql: string): Tok[] {
  const out: Tok[] = [];
  const n = sql.length;
  let i = 0;
  while (i < n) {
    const c = sql[i];
    const d = sql[i + 1];
    if (/\s/.test(c)) { i++; continue; }
    // o Postgres termina o comentário de linha em LF **ou CR** (scan.l): CR isolado não pode engolir o comando seguinte
    if (c === '-' && d === '-') { while (i < n && sql[i] !== '\n' && sql[i] !== '\r') i++; continue; }
    if (c === '/' && d === '*') {
      let prof = 1;
      let j = i + 2;
      while (j < n && prof > 0) {
        if (sql[j] === '/' && sql[j + 1] === '*') { prof++; j += 2; continue; }
        if (sql[j] === '*' && sql[j + 1] === '/') { prof--; j += 2; continue; }
        j++;
      }
      if (prof > 0) throw new Error('comentário /* sem fechamento');
      i = j;
      continue;
    }
    if (c === "'") { const [v, j] = lerString(sql, i, false); out.push({ k: 'str', v, ini: i, fim: j }); i = j; continue; }
    if (c === '"') {
      let j = i + 1;
      let v = '';
      for (;;) {
        if (j >= n) throw new Error('identificador entre aspas sem fechamento');
        if (sql[j] === '"') { if (sql[j + 1] === '"') { v += '"'; j += 2; continue; } break; }
        v += sql[j];
        j++;
      }
      if (v === '') throw new Error('identificador entre aspas vazio');
      out.push({ k: 'qid', v, ini: i, fim: j + 1 });
      i = j + 1;
      continue;
    }
    if (c === '$') {
      // `$` só abre dollar-quote aqui: dentro de identificador (`a$b$`) ele é consumido pelo ramo do identificador
      const m = /^\$([A-Za-z_\u0080-￿][A-Za-z0-9_\u0080-￿]*)?\$/.exec(sql.slice(i, i + 256));
      if (m) {
        const tag = m[0];
        const f = sql.indexOf(tag, i + tag.length);
        if (f < 0) throw new Error(`dollar-quote ${tag} sem fechamento`);
        out.push({ k: 'dol', v: sql.slice(i + tag.length, f), ini: i, fim: f + tag.length });
        i = f + tag.length;
        continue;
      }
      let j = i + 1;
      while (j < n && /[0-9]/.test(sql[j])) j++;
      out.push({ k: 'op', v: sql.slice(i, j), ini: i, fim: j });
      i = j;
      continue;
    }
    if (ID_INI.test(c)) {
      let j = i + 1;
      while (j < n && ID_CHR.test(sql[j])) j++;
      const w = sql.slice(i, j);
      if ((w === 'E' || w === 'e') && sql[j] === "'") {
        const [v, k] = lerString(sql, j, true);
        out.push({ k: 'str', v, e: true, ini: i, fim: k });
        i = k;
        continue;
      }
      // o Postgres só baixa a caixa de A-Z (identificador não-ASCII sem aspas fica como está)
      out.push({ k: 'id', v: w.replace(/[A-Z]/g, (x) => x.toLowerCase()), ini: i, fim: j });
      i = j;
      continue;
    }
    if (/[0-9]/.test(c) || (c === '.' && d !== undefined && /[0-9]/.test(d))) {
      const m = /^(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?/.exec(sql.slice(i));
      const v = m ? m[0] : c;
      out.push({ k: 'num', v, ini: i, fim: i + v.length });
      i += v.length;
      continue;
    }
    if (c === ':' && d === ':') { out.push({ k: 'op', v: '::', ini: i, fim: i + 2 }); i += 2; continue; }
    if ('(),;[].:'.includes(c)) { out.push({ k: 'op', v: c, ini: i, fim: i + 1 }); i++; continue; }
    if (OP_CHR.test(c)) {
      let j = i + 1;
      while (j < n && OP_CHR.test(sql[j]) && !(sql[j] === '-' && sql[j + 1] === '-') && !(sql[j] === '/' && sql[j + 1] === '*')) j++;
      out.push({ k: 'op', v: sql.slice(i, j), ini: i, fim: j });
      i = j;
      continue;
    }
    throw new Error(`caractere inesperado ${JSON.stringify(c)} na posição ${i}`);
  }
  return out;
}

/** Separa o arquivo em comandos (texto cru de cada um), pelo `;` de topo do tokenizador. */
export function separarComandos(sql: string): string[] {
  const out: string[] = [];
  let atual: Tok[] = [];
  const fecha = () => {
    if (atual.length) out.push(sql.slice(atual[0].ini, atual[atual.length - 1].fim).trim());
    atual = [];
  };
  for (const t of tokenizar(sql)) {
    if (t.k === 'op' && t.v === ';') fecha();
    else atual.push(t);
  }
  fecha();
  return out;
}

// ─────────────────────────────────────────────────────────────────────────────────────────────────
// Literais e nomes
// ─────────────────────────────────────────────────────────────────────────────────────────────────
/** literal SQL seguro */
export function lit(s: string): string {
  return `'${s.replace(/'/g, "''")}'`;
}
/** identificador SEMPRE entre aspas (para o texto que o to_regclass lê) */
const qi = (s: string) => `"${s.replace(/"/g, '""')}"`;
/** identificador com aspas só quando precisa (para a assinatura que o to_regprocedure lê e para rótulos) */
const qs = (s: string) => (/^[a-z_][a-z0-9_$]*$/.test(s) ? s : qi(s));
const regclass = (s: string, n: string) => `to_regclass(${lit(`${qi(s)}.${qi(n)}`)})`;
const okSe = (cond: string, rotulo: string): Checagem => ({
  objeto: rotulo,
  sql: `SELECT CASE WHEN ${cond} THEN 'OK' ELSE 'FALTA' END || ' ' || ${lit(rotulo)}`,
});
const md5 = (s: string) => createHash('md5').update(s, 'utf8').digest('hex');
const fmtTipo = (t: string) => `format_type(to_regtype(${lit(t)}), NULL)`;
const fmtTipoMod = (t: string) => `format_type(to_regtype(${lit(t)}), to_regtypemod(${lit(t)}))`;
/** a função pela assinatura EXATA (nunca pelo nome: overloads) — o único lugar que resolve função */
const procOid = (sig: string) => `to_regprocedure(${lit(sig)})`;
const roleOid = (r: string) => (r === 'PUBLIC' ? '0::oid' : `(SELECT oid FROM pg_roles WHERE rolname = ${lit(r)})`);

class NP extends Error { chave?: string }
/** roda `f` sabendo QUAL objeto ele descreve: o NP que escapar carrega a chave (ver Classificacao) */
function sobreObjeto<T>(chave: string, f: () => T): T {
  try { return f(); } catch (e) { if (e instanceof NP && e.chave === undefined) e.chave = chave; throw e; }
}

class Cur {
  i = 0;
  constructor(readonly t: Tok[]) {}
  get fim() { return this.i >= this.t.length; }
  pk(o = 0): Tok | undefined { return this.t[this.i + o]; }
  ehKw(w: string, o = 0) { const x = this.pk(o); return !!x && x.k === 'id' && x.v === w; }
  kw(...ws: string[]) {
    for (let j = 0; j < ws.length; j++) if (!this.ehKw(ws[j], j)) return false;
    this.i += ws.length;
    return true;
  }
  exige(...ws: string[]) { if (!this.kw(...ws)) throw new NP(`esperava ${ws.join(' ')}`); }
  ehOp(v: string, o = 0) { const x = this.pk(o); return !!x && x.k === 'op' && x.v === v; }
  op(v: string) { if (this.ehOp(v)) { this.i++; return true; } return false; }
  exigeOp(v: string) { if (!this.op(v)) throw new NP(`esperava ${v}`); }
  ident(): string {
    const x = this.pk();
    if (x && (x.k === 'id' || x.k === 'qid')) { this.i++; return x.v; }
    throw new NP('esperava identificador');
  }
  /** `schema.nome` — schema EXPLÍCITO obrigatório (o search_path da sessão que aplicou não é conhecido) */
  qnome(): [string, string] {
    const a = this.ident();
    if (!this.op('.')) throw new NP(`nome sem schema explícito: ${a}`);
    const b = this.ident();
    if (this.ehOp('.')) throw new NP('nome com 3 partes');
    return [a, b];
  }
  /** lista `( a, b )` de identificadores */
  idents(): string[] {
    this.exigeOp('(');
    const out = [this.ident()];
    while (this.op(',')) out.push(this.ident());
    this.exigeOp(')');
    return out;
  }
  /** tokens até `para(tok)` no nível 0 de parênteses (ou `,`/`)` de nível 0, ou o fim) */
  ate(para: (x: Tok) => boolean): Tok[] {
    const out: Tok[] = [];
    let prof = 0;
    while (!this.fim) {
      const x = this.pk() as Tok;
      if (prof === 0 && (para(x) || (x.k === 'op' && (x.v === ',' || x.v === ')')))) break;
      if (x.k === 'op' && (x.v === '(' || x.v === '[')) prof++;
      if (x.k === 'op' && (x.v === ')' || x.v === ']')) prof--;
      out.push(x);
      this.i++;
    }
    return out;
  }
  fimOuNP() { if (!this.fim) throw new NP(`sobra a partir de "${this.t.slice(this.i, this.i + 4).map((x) => x.v).join(' ')}"`); }
}

/** nome de tipo como texto para o to_regtype; recusa o que não é nome de tipo puro */
function renderTipo(ts: Tok[]): string {
  if (ts.length === 0) throw new NP('tipo ausente');
  let s = '';
  for (const x of ts) {
    if (x.k === 'str' || x.k === 'dol') throw new NP('literal dentro de tipo');
    if (x.k === 'op' && !['(', ')', ',', '[', ']', '.'].includes(x.v)) throw new NP(`operador dentro de tipo: ${x.v}`);
    const p = x.k === 'qid' ? qi(x.v) : x.v;
    if (s && !/[([.,]$/.test(s) && !/^[)\].,([]/.test(p)) s += ' ';
    s += p;
  }
  if (/^(small|big)?serial[248]?$/.test(s)) throw new NP(`${s} (sequência implícita)`);
  return s;
}

/** DEFAULT da lista branca → função (tipo-alvo formatado no servidor) → expressão SQL do texto que o catálogo guarda */
function lerDefault(ts: Tok[]): (tt: string) => string {
  const [a, b, c2] = ts;
  if (ts.length === 1 && a.k === 'num' && /^\d+(\.\d+)?$/.test(a.v)) return () => lit(a.v);
  if (ts.length === 1 && a.k === 'id' && (a.v === 'true' || a.v === 'false')) return () => lit(a.v);
  if (ts.length === 1 && a.k === 'id' && a.v === 'null') return (tt) => `'NULL::' || ${tt}`;
  if (ts.length === 1 && a.k === 'id' && (a.v === 'current_date' || a.v === 'current_timestamp')) return () => lit(a.v.toUpperCase());
  if (ts.length === 3 && a.k === 'id' && (a.v === 'now' || a.v === 'gen_random_uuid') && b.k === 'op' && b.v === '(' && c2.k === 'op' && c2.v === ')') return () => lit(`${a.v}()`);
  if (a.k === 'str' && !a.e) {
    if (ts.length === 1) return (tt) => `quote_literal(${lit(a.v)}) || '::' || ${tt}`;
    if (b.k === 'op' && b.v === '::') {
      const t2 = renderTipo(ts.slice(2));
      return () => `quote_literal(${lit(a.v)}) || '::' || ${fmtTipo(t2)}`;
    }
  }
  throw new NP(`DEFAULT fora da lista branca: ${ts.map((x) => x.v).join(' ').slice(0, 40)}`);
}

// ─────────────────────────────────────────────────────────────────────────────────────────────────
// Função
// ─────────────────────────────────────────────────────────────────────────────────────────────────
const TIPO_MULTI = new Set(['double', 'character', 'char', 'national', 'bit', 'timestamp', 'time', 'interval']);
type Param = { nome?: string; tipo: string; dflt?: (tt: string) => string };

/** `( p1, p2 )` — só IN; nome opcional; DEFAULT da lista branca */
function lerParams(c: Cur, comDefault: boolean): Param[] {
  c.exigeOp('(');
  const out: Param[] = [];
  if (c.op(')')) return out;
  for (;;) {
    if (c.kw('out') || c.kw('inout') || c.kw('variadic')) throw new NP('parâmetro OUT/INOUT/VARIADIC');
    c.kw('in');
    const ts = c.ate((x) => x.k === 'id' && x.v === 'default' || (x.k === 'op' && x.v === '='));
    const [t0, t1] = ts;
    const semNome = ts.length === 1
      || (t1?.k === 'op' && ['(', '[', '.'].includes(t1.v))
      || (t0?.k === 'id' && TIPO_MULTI.has(t0.v) && t1?.k === 'id' && ['precision', 'varying', 'with', 'without', 'zone', 'character'].includes(t1.v));
    const p: Param = semNome ? { tipo: renderTipo(ts) } : { nome: t0.k === 'id' || t0.k === 'qid' ? t0.v : (() => { throw new NP('nome de parâmetro'); })(), tipo: renderTipo(ts.slice(1)) };
    if (c.kw('default') || c.op('=')) {
      if (!comDefault) throw new NP('DEFAULT aqui');
      p.dflt = lerDefault(c.ate(() => false));
    }
    out.push(p);
    if (c.op(')')) return out;
    c.exigeOp(',');
  }
}

const sigDe = (s: string, n: string, ps: Param[]) => `${qs(s)}.${qs(n)}(${ps.map((p) => p.tipo).join(', ')})`;
const CLAUSULA_FN = new Set(['language', 'as', 'immutable', 'stable', 'volatile', 'security', 'external', 'set', 'strict', 'called', 'returns', 'parallel', 'cost', 'rows', 'leakproof', 'not', 'window', 'support', 'transform', 'begin', 'reset']);

/** valores de `SET search_path {TO|=} a, "b", 'c'` → expressão SQL do proconfig */
function lerSearchPath(c: Cur): string {
  if (!(c.kw('to') || c.op('='))) throw new NP('SET sem TO/=');
  const els: string[] = [];
  for (;;) {
    const x = c.pk();
    if (!x || !(x.k === 'id' || x.k === 'qid' || (x.k === 'str' && !x.e))) throw new NP('valor de search_path');
    if (x.k === 'id' && (x.v === 'from' || x.v === 'default')) throw new NP('SET … FROM CURRENT/DEFAULT');
    els.push(x.v);
    c.i++;
    if (!c.op(',')) break;
  }
  return `ARRAY['search_path=' || ${els.map((e) => `quote_ident(${lit(e)})`).join(` || ', ' || `)}]`;
}

/** atributos da função que um ALTER FUNCTION pode mudar: um por chave, "último vence" */
type Atrib = 'volatil' | 'secdef' | 'strict' | 'leakproof' | 'parallel' | 'config';
const ATRIB: Record<Atrib, (v: string) => string> = {
  volatil: (v) => `p.provolatile = ${lit(v)}`,
  // SECURITY DEFINER roda com o dono: prova o dono (todas as 537 SECURITY DEFINER de public em prod são do postgres)
  secdef: (v) => (v === 't' ? `p.prosecdef AND p.proowner = ${roleOid('postgres')}` : 'NOT p.prosecdef'),
  strict: (v) => (v === 't' ? 'p.proisstrict' : 'NOT p.proisstrict'),
  leakproof: (v) => (v === 't' ? 'p.proleakproof' : 'NOT p.proleakproof'),
  parallel: (v) => `p.proparallel = ${lit(v)}`,
  config: (v) => (v === '' ? 'p.proconfig IS NULL' : `p.proconfig = ${v}`),
};

/** uma cláusula de atributo (CREATE ou ALTER FUNCTION) → [atributo, valor]; null = não é atributo */
function lerAtrib(c: Cur): [Atrib, string] | null {
  if (c.kw('immutable')) return ['volatil', 'i'];
  if (c.kw('stable')) return ['volatil', 's'];
  if (c.kw('volatile')) return ['volatil', 'v'];
  if (c.kw('security', 'definer') || c.kw('external', 'security', 'definer')) return ['secdef', 't'];
  if (c.kw('security', 'invoker') || c.kw('external', 'security', 'invoker')) return ['secdef', 'f'];
  if (c.kw('strict') || c.kw('returns', 'null', 'on', 'null', 'input')) return ['strict', 't'];
  if (c.kw('called', 'on', 'null', 'input')) return ['strict', 'f'];
  if (c.kw('not', 'leakproof')) return ['leakproof', 'f'];
  if (c.kw('leakproof')) return ['leakproof', 't'];
  if (c.kw('parallel')) {
    if (c.kw('safe')) return ['parallel', 's'];
    if (c.kw('restricted')) return ['parallel', 'r'];
    if (c.kw('unsafe')) return ['parallel', 'u'];
    throw new NP('PARALLEL desconhecido');
  }
  if (c.kw('set')) {
    if (!c.kw('search_path')) throw new NP('SET de GUC diferente de search_path');
    return ['config', lerSearchPath(c)];
  }
  if (c.kw('reset')) {
    if (!c.kw('search_path')) throw new NP('RESET diferente de search_path');
    return ['config', ''];
  }
  return null;
}

function efeitosAtrib(sig: string, a: Atrib, v: string): Efeito {
  const rot = `funcao ${sig} ${a}`;
  return { chave: `funcao:${sig}#${a}`, checagens: [okSe(`EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = ${procOid(sig)} AND ${ATRIB[a](v)})`, `${rot}=${a === 'config' ? (v ? 'search_path' : 'nenhum') : v}`)] };
}

function criarFuncao(c: Cur): Classificacao {
  const [s, n] = c.qnome();
  const params = lerParams(c, true);
  const sig = sigDe(s, n, params);
  let ret: string | null = null;
  let retset = false;
  let lang: string | null = null;
  let corpo: string | null = null;
  let cost: string | null = null;
  let rows: string | null = null;
  const at: Record<Atrib, string> = { volatil: 'v', secdef: 'f', strict: 'f', leakproof: 'f', parallel: 'u', config: '' };
  while (!c.fim) {
    const a = lerAtrib(c); // antes do RETURNS: `RETURNS NULL ON NULL INPUT` é atributo, não tipo de retorno
    if (a) { at[a[0]] = a[1]; continue; }
    if (c.kw('returns')) {
      if (c.kw('setof')) { retset = true; ret = `'SETOF ' || ${fmtTipo(renderTipo(c.ate((x) => x.k === 'id' && CLAUSULA_FN.has(x.v))))}`; continue; }
      if (c.kw('table')) {
        retset = true;
        c.exigeOp('(');
        const cols: string[] = [];
        for (;;) {
          const nome = c.ident();
          cols.push(`quote_ident(${lit(nome)}) || ' ' || ${fmtTipo(renderTipo(c.ate(() => false)))}`);
          if (c.op(')')) break;
          c.exigeOp(',');
        }
        ret = `'TABLE(' || ${cols.join(` || ', ' || `)} || ')'`;
        continue;
      }
      ret = fmtTipo(renderTipo(c.ate((x) => x.k === 'id' && CLAUSULA_FN.has(x.v))));
      continue;
    }
    if (c.kw('language')) {
      const x = c.pk();
      if (!x || !(x.k === 'id' || (x.k === 'str' && !x.e))) throw new NP('LANGUAGE');
      lang = x.v.toLowerCase();
      c.i++;
      continue;
    }
    if (c.kw('as')) {
      const x = c.pk();
      if (!x || x.k !== 'dol') throw new NP('corpo sem dollar-quote');
      corpo = x.v;
      c.i++;
      if (c.ehOp(',')) throw new NP('AS com objeto/símbolo (C)');
      continue;
    }
    if (c.kw('cost')) { const x = c.pk(); if (x?.k !== 'num') throw new NP('COST'); cost = x.v; c.i++; continue; }
    if (c.kw('rows')) { const x = c.pk(); if (x?.k !== 'num') throw new NP('ROWS'); rows = x.v; c.i++; continue; }
    throw new NP(`cláusula de função não provável: ${c.pk()?.v}`);
  }
  if (!ret) throw new NP('função sem RETURNS');
  if (corpo === null) throw new NP('função sem corpo dollar-quoted');
  if (lang !== 'sql' && lang !== 'plpgsql') throw new NP(`LANGUAGE ${lang ?? '(ausente)'}`);
  const args = params.length === 0
    ? "''"
    : params.map((p) => [p.nome !== undefined ? `quote_ident(${lit(p.nome)}) || ' ' || ` : '', fmtTipo(p.tipo), p.dflt ? ` || ' DEFAULT ' || ${p.dflt(fmtTipo(p.tipo))}` : ''].join('')).join(` || ', ' || `);
  const rot = `funcao ${sig} corpo md5=${md5(corpo).slice(0, 12)}`;
  const ident = okSe(
    `EXISTS (SELECT 1 FROM pg_proc p WHERE p.oid = ${procOid(sig)} AND p.prokind = 'f'`
      + ` AND md5(p.prosrc) = ${lit(md5(corpo))}`
      + ` AND p.prolang = (SELECT l.oid FROM pg_language l WHERE l.lanname = ${lit(lang)})`
      + ` AND pg_get_function_arguments(p.oid) = ${args}`
      + ` AND pg_get_function_result(p.oid) = ${ret}`
      + ` AND p.procost = ${cost ?? '100'} AND p.prorows = ${rows ?? (retset ? '1000' : '0')})`,
    rot,
  );
  const efeitos: Efeito[] = [{ chave: `funcao:${sig}`, checagens: [ident], limpa: `funcao:${sig}#` }];
  for (const a of Object.keys(at) as Atrib[]) efeitos.push(efeitosAtrib(sig, a, at[a]));
  return comEfeitos(efeitos);
}

function alterarFuncao(c: Cur): Classificacao {
  const [s, n] = c.qnome();
  const sig = sigDe(s, n, lerParams(c, false));
  const efeitos: Efeito[] = [];
  while (!c.fim) {
    const a = lerAtrib(c);
    if (!a) throw new NP(`ALTER FUNCTION não provável: ${c.pk()?.v}`);
    efeitos.push(efeitosAtrib(sig, a[0], a[1]));
  }
  if (!efeitos.length) throw new NP('ALTER FUNCTION sem ação');
  return comEfeitos(efeitos);
}

// ─────────────────────────────────────────────────────────────────────────────────────────────────
// Tabela, coluna, constraint
// ─────────────────────────────────────────────────────────────────────────────────────────────────
type Ref = { s: string; n: string; cols?: string[]; del: string; upd: string };
type Con = { tipo: 'p' | 'u' | 'f'; nome?: string; cols: string[]; ref?: Ref };
type Coluna = { nome: string; tipo: string; notnull: boolean; dflt?: (tt: string) => string; dfltNull?: boolean };
const PARADA_COL = new Set(['not', 'null', 'default', 'primary', 'unique', 'references', 'check', 'generated', 'constraint', 'collate']);

function lerAcao(c: Cur): string {
  if (c.kw('no', 'action')) return 'a';
  if (c.kw('restrict')) return 'r';
  if (c.kw('cascade')) return 'c';
  if (c.kw('set', 'null')) { if (c.ehOp('(')) throw new NP('SET NULL (colunas)'); return 'n'; }
  if (c.kw('set', 'default')) { if (c.ehOp('(')) throw new NP('SET DEFAULT (colunas)'); return 'd'; }
  throw new NP('ação de FK');
}
function lerRef(c: Cur): Ref {
  const [s, n] = c.qnome();
  const r: Ref = { s, n, del: 'a', upd: 'a' };
  if (c.ehOp('(')) r.cols = c.idents();
  c.kw('match', 'simple');
  for (;;) {
    if (c.kw('on', 'delete')) { r.del = lerAcao(c); continue; }
    if (c.kw('on', 'update')) { r.upd = lerAcao(c); continue; }
    return r;
  }
}

function lerColuna(c: Cur, cons: Con[]): Coluna {
  const nome = c.ident();
  const col: Coluna = { nome, tipo: renderTipo(c.ate((x) => x.k === 'id' && PARADA_COL.has(x.v))), notnull: false };
  while (!c.fim && !c.ehOp(',') && !c.ehOp(')')) {
    if (c.kw('not', 'null')) { col.notnull = true; continue; }
    if (c.kw('null')) continue;
    if (c.kw('default')) {
      const ts = c.ate((x) => x.k === 'id' && PARADA_COL.has(x.v));
      if (ts.length === 1 && ts[0].k === 'id' && ts[0].v === 'null') { col.dfltNull = true; continue; }
      col.dflt = lerDefault(ts);
      continue;
    }
    if (c.kw('primary', 'key')) { col.notnull = true; cons.push({ tipo: 'p', cols: [nome] }); continue; }
    if (c.kw('unique')) { if (c.ehKw('nulls')) throw new NP('UNIQUE NULLS'); cons.push({ tipo: 'u', cols: [nome] }); continue; }
    if (c.kw('references')) { cons.push({ tipo: 'f', cols: [nome], ref: lerRef(c) }); continue; }
    throw new NP(`restrição de coluna não provável: ${c.pk()?.v}`);
  }
  return col;
}

/** `PRIMARY KEY (…)` / `UNIQUE (…)` / `FOREIGN KEY (…) REFERENCES …` (o CONSTRAINT nome já foi lido) */
function lerConTabela(c: Cur, nome?: string): Con {
  if (c.kw('primary', 'key')) return { tipo: 'p', nome, cols: c.idents() };
  if (c.kw('unique')) { if (c.ehKw('nulls')) throw new NP('UNIQUE NULLS'); return { tipo: 'u', nome, cols: c.idents() }; }
  if (c.kw('foreign', 'key')) { const cols = c.idents(); c.exige('references'); return { tipo: 'f', nome, cols, ref: lerRef(c) }; }
  throw new NP(`constraint não provável: ${c.pk()?.v}`);
}

// LEFT JOIN: coluna ausente vira NULL na posição (o JOIN interno a apagava e `UNIQUE (a, b)` sem `b` casava `UNIQUE (a)`)
const attnums = (rel: string, cols: string[]) =>
  `(SELECT array_agg(a.attnum ORDER BY u.o)::int2[] FROM unnest(ARRAY[${cols.map(lit).join(', ')}]::text[]) WITH ORDINALITY u(n, o) LEFT JOIN pg_attribute a ON a.attrelid = ${rel} AND a.attname = u.n AND a.attnum > 0 AND NOT a.attisdropped)`;

function checagemCon(s: string, t: string, k: Con): Checagem {
  const rel = regclass(s, t);
  const conds = [
    `k.conrelid = ${rel}`, `k.contype = ${lit(k.tipo)}`, `k.conkey = ${attnums('k.conrelid', k.cols)}`,
    'NOT k.condeferrable', 'k.convalidated',
    // a constraint desligada por trigger interno desativado (D) ou só-réplica (R) também tem convalidated=true
    "NOT EXISTS (SELECT 1 FROM pg_trigger tg WHERE tg.tgconstraint = k.oid AND tg.tgenabled <> 'O')",
  ];
  if (k.nome) conds.push(`k.conname = ${lit(k.nome)}`);
  if (k.tipo !== 'f') conds.push('NOT (SELECT x.indnullsnotdistinct FROM pg_index x WHERE x.indexrelid = k.conindid)');
  if (k.ref) {
    const alvo = regclass(k.ref.s, k.ref.n);
    conds.push(`k.confrelid = ${alvo}`);
    conds.push(k.ref.cols
      ? `k.confkey = ${attnums(alvo, k.ref.cols)}`
      : `k.confkey = (SELECT pk.conkey FROM pg_constraint pk WHERE pk.conrelid = ${alvo} AND pk.contype = 'p')`);
    conds.push(`k.confdeltype = ${lit(k.ref.del)}`, `k.confupdtype = ${lit(k.ref.upd)}`, "k.confmatchtype = 's'", 'k.confdelsetcols IS NULL');
  }
  const rot = `constraint ${k.tipo}${k.nome ? ` ${k.nome}` : ''} (${k.cols.join(', ')})${k.ref ? ` -> ${k.ref.s}.${k.ref.n}(${k.ref.cols?.join(', ') ?? 'pk'}) del=${k.ref.del} upd=${k.ref.upd}` : ''} em ${s}.${t}`;
  return okSe(`EXISTS (SELECT 1 FROM pg_constraint k WHERE ${conds.join(' AND ')})`, rot);
}

function checagemColuna(s: string, t: string, col: Coluna): Checagem {
  const conds = [
    `at.attrelid = ${regclass(s, t)}`, `at.attname = ${lit(col.nome)}`, 'at.attnum > 0', 'NOT at.attisdropped',
    // TABELA: uma view homônima com a coluna certa também tem a linha em pg_attribute
    "(SELECT c.relkind FROM pg_class c WHERE c.oid = at.attrelid) = 'r'",
    `format_type(at.atttypid, at.atttypmod) = ${fmtTipoMod(col.tipo)}`,
    col.notnull ? 'at.attnotnull' : 'NOT at.attnotnull',
    "at.attidentity = ''", "at.attgenerated = ''",
    'at.attcollation = (SELECT ty.typcollation FROM pg_type ty WHERE ty.oid = at.atttypid)',
    col.dflt
      ? `at.atthasdef AND pg_get_expr((SELECT d.adbin FROM pg_attrdef d WHERE d.adrelid = at.attrelid AND d.adnum = at.attnum), at.attrelid) = ${col.dflt('format_type(at.atttypid, NULL)')}`
      : 'NOT at.atthasdef',
  ];
  const rot = `coluna ${s}.${t}.${col.nome} ${col.tipo}${col.notnull ? ' not null' : ''}${col.dflt ? ' default' : ''}`;
  return okSe(`EXISTS (SELECT 1 FROM pg_attribute at WHERE ${conds.join(' AND ')})`, rot);
}

function criarTabela(c: Cur, unlogged: boolean): Classificacao {
  c.kw('if', 'not', 'exists');
  const [s, t] = c.qnome();
  c.exigeOp('(');
  const cols: Coluna[] = [];
  const cons: Con[] = [];
  for (;;) {
    if (c.ehKw('primary') || c.ehKw('unique') || c.ehKw('foreign')) cons.push(lerConTabela(c));
    else if (c.kw('constraint')) { const nome = c.ident(); cons.push(lerConTabela(c, nome)); }
    else if (c.ehKw('check') || c.ehKw('exclude') || c.ehKw('like')) throw new NP(`${c.pk()?.v.toUpperCase()} em CREATE TABLE`);
    else cols.push(lerColuna(c, cons));
    if (c.op(')')) break;
    c.exigeOp(',');
  }
  c.fimOuNP();
  const rot = `tabela ${s}.${t}`;
  const checagens: Checagem[] = [
    okSe(`EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = ${regclass(s, t)} AND c.relkind = 'r' AND c.relpersistence = ${lit(unlogged ? 'u' : 'p')})`, rot),
    ...cols.map((col) => checagemColuna(s, t, col)),
    ...cons.map((k) => checagemCon(s, t, k)),
  ];
  return comEfeitos([{ chave: `rel:${s}.${t}`, checagens, limpa: `rel:${s}.${t}#` }], { tabela: { s, n: t, cols: cols.map((x) => x.nome), ncons: cons.length } });
}

function alterarTabela(c: Cur): Classificacao {
  c.kw('if', 'exists');
  c.kw('only');
  const [s, t] = c.qnome();
  const efeitos: Efeito[] = [];
  const altera: Altera = { s, n: t, cols: [], cons: [] };
  for (;;) {
    if (c.kw('enable', 'row', 'level', 'security')) {
      efeitos.push({ chave: `rel:${s}.${t}#rls`, checagens: [okSe(`EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = ${regclass(s, t)} AND c.relrowsecurity)`, `rls ligada em ${s}.${t}`)] });
    } else if (c.kw('add', 'constraint')) {
      const nome = c.ident();
      const k = lerConTabela(c, nome);
      altera.cons.push(nome);
      efeitos.push({ chave: `rel:${s}.${t}#con:${nome}`, checagens: [checagemCon(s, t, k)] });
    } else if (c.kw('add')) {
      if (c.ehKw('primary') || c.ehKw('unique') || c.ehKw('foreign') || c.ehKw('check') || c.ehKw('exclude')) throw new NP('ADD de constraint sem nome');
      c.kw('column');
      c.kw('if', 'not', 'exists');
      const cons: Con[] = [];
      const col = lerColuna(c, cons);
      // o DEFAULT de hoje no catálogo não diz o valor das linhas que já existiam quando a coluna nasceu
      if (col.dflt) throw new NP('ADD COLUMN com DEFAULT (o valor das linhas antigas não está no catálogo)');
      if (cons.length) throw new NP('ADD COLUMN com constraint inline');
      altera.cols.push(col.nome);
      efeitos.push({ chave: `rel:${s}.${t}#col:${col.nome}`, checagens: [checagemColuna(s, t, col)] });
    } else {
      throw new NP(`ação de ALTER TABLE não provável: ${c.pk()?.v}`);
    }
    if (c.fim) break;
    c.exigeOp(',');
  }
  return comEfeitos(efeitos, { altera });
}

// ─────────────────────────────────────────────────────────────────────────────────────────────────
// Índice, policy, trigger, extensão
// ─────────────────────────────────────────────────────────────────────────────────────────────────
function criarIndice(c: Cur, unico: boolean): Classificacao {
  c.kw('concurrently');
  c.kw('if', 'not', 'exists');
  if (c.ehKw('on')) throw new NP('índice sem nome');
  const n = c.ident();
  c.exige('on');
  if (c.ehKw('only')) throw new NP('ON ONLY');
  const [s, t] = c.qnome();
  let am = 'btree';
  if (c.kw('using')) am = c.ident();
  const cols = c.idents();
  c.fimOuNP();
  const def = `'CREATE ${unico ? 'UNIQUE ' : ''}INDEX ' || quote_ident(${lit(n)}) || ' ON ' || quote_ident(${lit(s)}) || '.' || quote_ident(${lit(t)}) || ' USING ' || ${lit(am)} || ' (' || ${cols.map((x) => `quote_ident(${lit(x)})`).join(` || ', ' || `)} || ')'`;
  // VÁLIDO: um CREATE INDEX CONCURRENTLY que falha deixa o índice INVÁLIDO para trás (existe, não serve)
  const rot = `indice ${s}.${n} ${unico ? 'unico ' : ''}em ${s}.${t} ${am} (${cols.join(', ')}) valido`;
  return comEfeitos([{
    chave: `rel:${s}.${n}`,
    checagens: [okSe(`EXISTS (SELECT 1 FROM pg_index x WHERE x.indexrelid = ${regclass(s, n)} AND x.indrelid = ${regclass(s, t)} AND x.indisvalid AND pg_get_indexdef(x.indexrelid) = ${def})`, rot)],
  }]);
}

const CMD_POLICY: Record<string, string> = { all: '*', select: 'r', insert: 'a', update: 'w', delete: 'd' };
/** predicado de policy: só `true`/`false` (o servidor read-only não normaliza expressão arbitrária) */
function lerPredicado(c: Cur): string {
  c.exigeOp('(');
  const x = c.pk();
  if (!x || x.k !== 'id' || (x.v !== 'true' && x.v !== 'false')) throw new NP('predicado de policy diferente de true/false');
  c.i++;
  c.exigeOp(')');
  return x.v;
}
function roles(c: Cur): string[] {
  const out: string[] = [];
  for (;;) {
    const x = c.pk();
    if (x?.k === 'id' && ['current_user', 'session_user', 'current_role', 'group'].includes(x.v)) throw new NP(`papel ${x.v}`);
    const r = x?.k === 'id' && x.v === 'public' ? (c.i++, 'PUBLIC') : c.ident();
    if (!out.includes(r)) out.push(r);
    if (!c.op(',')) return out;
  }
}

function criarPolicy(c: Cur): Classificacao {
  const p = c.ident();
  c.exige('on');
  const [s, t] = c.qnome();
  return sobreObjeto(`policy:${s}.${t}.${p}`, () => corpoPolicy(c, p, s, t));
}
function corpoPolicy(c: Cur, p: string, s: string, t: string): Classificacao {
  let perm = true;
  let cmd = '*';
  let rs = ['PUBLIC'];
  let qual: string | null = null;
  let wc: string | null = null;
  if (c.kw('as')) { if (c.kw('restrictive')) perm = false; else c.exige('permissive'); }
  if (c.kw('for')) { const x = c.ident(); if (!(x in CMD_POLICY)) throw new NP(`FOR ${x}`); cmd = CMD_POLICY[x]; }
  if (c.kw('to')) rs = roles(c);
  if (c.kw('using')) qual = lerPredicado(c);
  if (c.kw('with', 'check')) wc = lerPredicado(c);
  c.fimOuNP();
  const expr = (campo: string, v: string | null) => (v === null ? `p.${campo} IS NULL` : `pg_get_expr(p.${campo}, p.polrelid) = ${lit(v)}`);
  const conds = [
    `p.polrelid = ${regclass(s, t)}`, `p.polname = ${lit(p)}`, `p.polcmd = ${lit(cmd)}`, perm ? 'p.polpermissive' : 'NOT p.polpermissive',
    `(SELECT array_agg(r ORDER BY r) FROM unnest(p.polroles) r) = (SELECT array_agg(r ORDER BY r) FROM unnest(ARRAY[${rs.map(roleOid).join(', ')}]::oid[]) r)`,
    expr('polqual', qual), expr('polwithcheck', wc),
  ];
  const rot = `policy ${p} em ${s}.${t} cmd=${cmd} ${perm ? 'permissiva' : 'restritiva'} para ${rs.join(',')} using=${qual ?? '-'} check=${wc ?? '-'}`;
  return comEfeitos([{ chave: `policy:${s}.${t}.${p}`, checagens: [okSe(`EXISTS (SELECT 1 FROM pg_policy p WHERE ${conds.join(' AND ')})`, rot)] }]);
}

function criarTrigger(c: Cur): Classificacao {
  const g = c.ident();
  let tipo = 0;
  if (c.kw('before')) tipo |= 2;
  else if (c.kw('instead', 'of')) tipo |= 64;
  else c.exige('after');
  for (;;) {
    if (c.kw('insert')) tipo |= 4;
    else if (c.kw('delete')) tipo |= 8;
    else if (c.kw('truncate')) tipo |= 32;
    else if (c.kw('update')) { if (c.ehKw('of')) throw new NP('UPDATE OF'); tipo |= 16; }
    else throw new NP('evento de trigger');
    if (!c.kw('or')) break;
  }
  c.exige('on');
  const [s, t] = c.qnome();
  return sobreObjeto(`trigger:${s}.${t}.${g}`, () => corpoTrigger(c, g, s, t, tipo));
}
function corpoTrigger(c: Cur, g: string, s: string, t: string, tipoEventos: number): Classificacao {
  let tipo = tipoEventos;
  if (c.kw('for')) {
    c.kw('each');
    if (c.kw('row')) tipo |= 1;
    else c.exige('statement');
  }
  if (!(c.kw('execute', 'function') || c.kw('execute', 'procedure'))) throw new NP(`cláusula de trigger não provável: ${c.pk()?.v}`);
  const [fs, fn] = c.qnome();
  c.exigeOp('(');
  c.exigeOp(')');
  c.fimOuNP();
  const fsig = `${qs(fs)}.${qs(fn)}()`;
  const conds = [
    `tg.tgrelid = ${regclass(s, t)}`, `tg.tgname = ${lit(g)}`, 'NOT tg.tgisinternal', `tg.tgfoid = ${procOid(fsig)}`,
    `tg.tgtype = ${tipo}`, "tg.tgenabled = 'O'", 'tg.tgnargs = 0', 'tg.tgqual IS NULL', 'cardinality(tg.tgattr::int2[]) = 0',
    'tg.tgconstraint = 0', 'tg.tgoldtable IS NULL', 'tg.tgnewtable IS NULL',
  ];
  const rot = `trigger ${g} em ${s}.${t} tipo=${tipo} -> ${fsig} ligado`;
  return comEfeitos([{ chave: `trigger:${s}.${t}.${g}`, checagens: [okSe(`EXISTS (SELECT 1 FROM pg_trigger tg WHERE ${conds.join(' AND ')})`, rot)] }]);
}

// ─────────────────────────────────────────────────────────────────────────────────────────────────
// GRANT / REVOKE
// ─────────────────────────────────────────────────────────────────────────────────────────────────
const PRIV_TABELA = ['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN'];
/** privilégio de tabela que também existe por COLUNA (attacl): o REVOKE de tabela só está provado sem a de coluna */
const PRIV_COLUNA = ['SELECT', 'INSERT', 'UPDATE', 'REFERENCES'];
type AlvoAcl = { kind: 'f'; sig: string } | { kind: 'r'; s: string; n: string };

function checagemAcl(alvo: AlvoAcl, role: string, priv: string, esperado: boolean): Checagem {
  const nome = alvo.kind === 'f' ? alvo.sig : `${alvo.s}.${alvo.n}`;
  const rotulo = `acl ${alvo.kind === 'f' ? 'funcao' : 'tabela'} ${nome} ${role} ${priv}=${esperado ? 'sim' : 'nao'}`;
  const oid = alvo.kind === 'f' ? `${procOid(alvo.sig)}` : regclass(alvo.s, alvo.n);
  const acl = alvo.kind === 'f'
    ? `SELECT 1 FROM pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a WHERE p.oid = ${oid}`
    : `SELECT 1 FROM pg_class p, aclexplode(coalesce(p.relacl, acldefault('r', p.relowner))) a WHERE p.oid = ${oid}`;
  const g = roleOid(role);
  let tem = `EXISTS (${acl} AND a.grantee = ${g} AND a.privilege_type = ${lit(priv)})`;
  if (alvo.kind === 'r' && !esperado && PRIV_COLUNA.includes(priv)) {
    tem = `(${tem} OR EXISTS (SELECT 1 FROM pg_attribute at, aclexplode(at.attacl) a WHERE at.attrelid = ${oid} AND at.attnum > 0 AND a.grantee = ${g} AND a.privilege_type = ${lit(priv)}))`;
  }
  const papel = role === 'PUBLIC' ? '' : ` WHEN NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = ${lit(role)}) THEN 'FALTA'`;
  return { objeto: rotulo, sql: `SELECT CASE WHEN ${oid} IS NULL THEN 'FALTA'${papel} WHEN ${tem} = ${esperado} THEN 'OK' ELSE 'FALTA' END || ' ' || ${lit(rotulo)}` };
}

function grantRevoke(c: Cur, grant: boolean): Classificacao {
  if (!grant && c.ehKw('grant')) throw new NP('GRANT OPTION FOR');
  let privs: string[];
  if (c.kw('all')) { c.kw('privileges'); privs = ['ALL']; }
  else {
    privs = [];
    for (;;) {
      const x = c.pk();
      if (!x || x.k !== 'id') throw new NP('privilégio');
      privs.push(x.v.toUpperCase());
      c.i++;
      if (c.ehOp('(')) throw new NP('privilégio de coluna');
      if (!c.op(',')) break;
    }
  }
  c.exige('on');
  const funcao = c.kw('function');
  if (!funcao) c.kw('table');
  const x = c.pk();
  if (x?.k === 'id' && ['all', 'schema', 'sequence', 'procedure', 'routine', 'type', 'database', 'domain', 'foreign', 'language', 'large', 'tablespace', 'parameter'].includes(x.v)) throw new NP(`alvo ${x.v.toUpperCase()}`);
  const alvos: AlvoAcl[] = [];
  for (;;) {
    const [s, n] = c.qnome();
    alvos.push(funcao ? { kind: 'f', sig: sigDe(s, n, lerParams(c, false)) } : { kind: 'r', s, n });
    if (!c.op(',')) break;
  }
  c.exige(grant ? 'to' : 'from');
  const rs = roles(c);
  if (!grant) { if (!c.kw('restrict')) c.kw('cascade'); }
  c.fimOuNP(); // WITH GRANT OPTION, GRANTED BY → sobra → NAO_PROVAVEL
  const todos = funcao ? ['EXECUTE'] : PRIV_TABELA;
  const lista = privs[0] === 'ALL' ? todos : privs;
  if (lista.some((p) => !todos.includes(p))) throw new NP(`privilégio não provável: ${lista.join(',')}`);
  const efeitos: Efeito[] = [];
  for (const a of alvos) {
    const nome = a.kind === 'f' ? a.sig : `${a.s}.${a.n}`;
    for (const r of rs) for (const p of lista) efeitos.push({ chave: `acl:${a.kind}|${nome}|${r}|${p}`, checagens: [checagemAcl(a, r, p, grant)] });
  }
  return comEfeitos(efeitos);
}

// ─────────────────────────────────────────────────────────────────────────────────────────────────
// DROP
// ─────────────────────────────────────────────────────────────────────────────────────────────────
function drop(c: Cur): Classificacao {
  const fimDrop = () => { if (c.kw('cascade')) throw new NP('DROP … CASCADE (o que mais caiu não está no arquivo)'); c.kw('restrict'); c.fimOuNP(); };
  if (c.ehKw('trigger') || c.ehKw('policy')) {
    const k = c.ident();
    c.kw('if', 'exists');
    const nome = c.ident();
    c.exige('on');
    const [s, t] = c.qnome();
    fimDrop();
    const q = k === 'trigger'
      ? `SELECT 1 FROM pg_trigger tg WHERE tg.tgrelid = ${regclass(s, t)} AND tg.tgname = ${lit(nome)}`
      : `SELECT 1 FROM pg_policy p WHERE p.polrelid = ${regclass(s, t)} AND p.polname = ${lit(nome)}`;
    // a tabela tem de existir: "ausente" numa tabela que nem existe não é o efeito do DROP
    return comEfeitos([{ chave: `${k}:${s}.${t}.${nome}`, checagens: [okSe(`${regclass(s, t)} IS NOT NULL AND NOT EXISTS (${q})`, `${k} ${nome} em ${s}.${t} ausente`)] }]);
  }
  if (c.kw('function')) {
    c.kw('if', 'exists');
    const [s, n] = c.qnome();
    const sig = sigDe(s, n, lerParams(c, false));
    fimDrop();
    return comEfeitos([{ chave: `funcao:${sig}`, checagens: [okSe(`${procOid(sig)} IS NULL`, `funcao ${sig} ausente`)], limpa: `funcao:${sig}#` }]);
  }
  let tipo: string | null = null;
  if (c.kw('materialized', 'view')) tipo = 'materialized view';
  else if (c.kw('view')) tipo = 'view';
  else if (c.kw('table')) tipo = 'table';
  else if (c.kw('index')) { tipo = 'index'; c.kw('concurrently'); }
  if (!tipo) throw new NP('DROP de tipo não provável');
  c.kw('if', 'exists');
  const [s, n] = c.qnome();
  fimDrop();
  return comEfeitos([{ chave: `rel:${s}.${n}`, checagens: [okSe(`${regclass(s, n)} IS NULL`, `${tipo} ${s}.${n} ausente`)], limpa: `rel:${s}.${n}#` }], { dropTabela: tipo === 'table' ? `rel:${s}.${n}` : undefined });
}

// ─────────────────────────────────────────────────────────────────────────────────────────────────
// classificar / planejar
// ─────────────────────────────────────────────────────────────────────────────────────────────────
type Extra = { tabela?: Tabela; altera?: Altera; dropTabela?: string };
function comEfeitos(efeitos: Efeito[], extra: Extra = {}): Classificacao & { dropTabela?: string } {
  return { tipo: 'checagens', checagens: efeitos.flatMap((e) => e.checagens), efeitos, ...extra };
}

const GUC_IGNORAVEL = new Set(['statement_timeout', 'lock_timeout', 'client_min_messages', 'idle_in_transaction_session_timeout']);

function classificarTokens(c: Cur): Classificacao {
  const t = c.t;
  const so = (...ws: string[]) => t.length === ws.length && ws.every((w, j) => t[j].k === 'id' && t[j].v === w);
  if (so('begin') || so('commit') || so('begin', 'transaction') || so('begin', 'work') || so('commit', 'transaction') || so('commit', 'work') || so('start', 'transaction') || so('end')) {
    return { tipo: 'ignorado', motivo: 'envelope de transação' };
  }
  if (c.kw('comment', 'on')) {
    // forma exata: o objeto (sem literal), `IS`, e UM literal/NULL no fim — nada depois
    const k = t.length;
    const fimOk = k >= 5 && t[k - 2].k === 'id' && t[k - 2].v === 'is' && ((t[k - 1].k === 'str') || (t[k - 1].k === 'id' && t[k - 1].v === 'null'));
    if (fimOk && t.slice(2, k - 2).every((x) => x.k === 'id' || x.k === 'qid' || (x.k === 'op' && ['.', '(', ')', ','].includes(x.v)))) return { tipo: 'ignorado', motivo: 'COMMENT ON (metadado)' };
    throw new NP('COMMENT ON fora da forma exata');
  }
  if (c.kw('notify', 'pgrst')) {
    if (c.op(',')) { const x = c.pk(); if (x?.k !== 'str') throw new NP('NOTIFY payload'); c.i++; }
    c.fimOuNP();
    return { tipo: 'ignorado', motivo: 'NOTIFY pgrst (recarga de cache, sem estado)' };
  }
  if (c.kw('set')) {
    if (!c.kw('local')) c.kw('session');
    const g = c.ident();
    if (g === 'search_path') throw new NP('SET search_path (muda a resolução de nomes do arquivo)');
    if (!GUC_IGNORAVEL.has(g)) throw new NP(`SET ${g}`);
    if (!(c.kw('to') || c.op('='))) throw new NP('SET sem TO/=');
    const x = c.pk();
    if (!x || !['str', 'num', 'id'].includes(x.k)) throw new NP('valor de SET');
    c.i++;
    c.fimOuNP();
    return { tipo: 'ignorado', motivo: 'SET de sessão' };
  }
  if (c.ehKw('do')) throw new NP('bloco DO (passar em READ ONLY não prova que o ramo rodou)');
  if (c.kw('create')) {
    const replace = c.kw('or', 'replace');
    if (c.kw('function')) return criarFuncao(c);
    if (replace && c.kw('trigger')) return criarTrigger(c);
    if (replace) throw new NP('CREATE OR REPLACE de tipo não provável (VIEW: a query não normaliza em read-only)');
    if (c.kw('unlogged', 'table')) return criarTabela(c, true);
    if (c.kw('table')) return criarTabela(c, false);
    if (c.kw('unique', 'index')) return criarIndice(c, true);
    if (c.kw('index')) return criarIndice(c, false);
    if (c.kw('policy')) return criarPolicy(c);
    if (c.kw('trigger')) return criarTrigger(c);
    if (c.kw('extension')) {
      c.kw('if', 'not', 'exists');
      const e = c.ident();
      let schema: string | null = null;
      c.kw('with');
      if (c.kw('schema')) schema = c.ident();
      c.fimOuNP();
      const cond = `EXISTS (SELECT 1 FROM pg_extension x WHERE x.extname = ${lit(e)}${schema ? ` AND x.extnamespace = (SELECT oid FROM pg_namespace WHERE nspname = ${lit(schema)})` : ''})`;
      return comEfeitos([{ chave: `ext:${e}`, checagens: [okSe(cond, `extensao ${e}${schema ? ` em ${schema}` : ''}`)] }]);
    }
    throw new NP('CREATE de tipo não provável');
  }
  if (c.kw('alter', 'table')) return alterarTabela(c);
  if (c.kw('alter', 'function')) return alterarFuncao(c);
  if (c.kw('grant')) return grantRevoke(c, true);
  if (c.kw('revoke')) return grantRevoke(c, false);
  if (c.kw('drop')) return drop(c);
  throw new NP('comando sem prova automática');
}

export function classificar(cmd: string): Classificacao {
  const resumo = cmd.replace(/\s+/g, ' ').trim().slice(0, 120);
  try {
    return classificarTokens(new Cur(tokenizar(cmd)));
  } catch (e) {
    if (e instanceof NP) return { tipo: 'nao_provavel', resumo: `${resumo} (${e.message})`, chave: e.chave };
    throw e;
  }
}

export interface Plano { sql: string; naoProvaveis: string[]; nChecagens: number }

export function planejar(fonte: string): Plano {
  const estado = new Map<string, Checagem[]>();
  const tabelas = new Map<string, Tabela>();
  const extraCols = new Map<string, string[]>();
  const extraCons = new Map<string, Set<string>>();
  const naoProvaveis: string[] = [];
  const recriadas = new Set<string>(); // tabelas com DROP TABLE no arquivo
  for (const cmd of separarComandos(fonte)) {
    const c = classificar(cmd) as Classificacao & Extra;
    if (c.tipo === 'nao_provavel') { naoProvaveis.push(c.resumo); if (c.chave) estado.delete(c.chave); continue; }
    if (c.tipo === 'ignorado') continue;
    if (c.tabela && recriadas.has(`rel:${c.tabela.s}.${c.tabela.n}`)) {
      // DROP TABLE e CREATE TABLE: o catálogo da nova não diz nada sobre os dados que o DROP levou
      naoProvaveis.push(`${cmd.replace(/\s+/g, ' ').slice(0, 120)} (CREATE TABLE depois de DROP TABLE: os dados não estão no catálogo)`);
      continue;
    }
    if (c.dropTabela) recriadas.add(c.dropTabela);
    for (const e of c.efeitos) {
      if (e.limpa) for (const k of [...estado.keys()]) if (k.startsWith(e.limpa)) estado.delete(k);
      estado.delete(e.chave);
      estado.set(e.chave, e.checagens);
      if (e.chave.startsWith('rel:') && !e.chave.includes('#')) tabelas.delete(e.chave);
    }
    if (c.tabela) tabelas.set(`rel:${c.tabela.s}.${c.tabela.n}`, c.tabela);
    if (c.altera) {
      const k = `rel:${c.altera.s}.${c.altera.n}`;
      const cols = extraCols.get(k) ?? [];
      for (const x of c.altera.cols) if (!cols.includes(x)) cols.push(x);
      extraCols.set(k, cols);
      const cons = extraCons.get(k) ?? new Set<string>();
      for (const x of c.altera.cons) cons.add(x);
      extraCons.set(k, cons);
    }
  }
  const checagens = [...estado.values()].flat();
  // tabela criada pelo arquivo: sem coluna nem constraint ALÉM das do arquivo, e na ORDEM do arquivo
  for (const [k, tb] of tabelas) {
    const rel = regclass(tb.s, tb.n);
    const cols = [...tb.cols];
    for (const x of extraCols.get(k) ?? []) if (!cols.includes(x)) cols.push(x);
    const ncons = tb.ncons + (extraCons.get(k)?.size ?? 0);
    checagens.push(okSe(`(SELECT array_agg(a.attname::text ORDER BY a.attnum) FROM pg_attribute a WHERE a.attrelid = ${rel} AND a.attnum > 0 AND NOT a.attisdropped) = ARRAY[${cols.map(lit).join(', ')}]::text[]`, `colunas ${tb.s}.${tb.n} = (${cols.join(', ')})`));
    checagens.push(okSe(`(SELECT count(*) FROM pg_constraint k WHERE k.conrelid = ${rel} AND k.contype IN ('p', 'u', 'f', 'c', 'x')) = ${ncons}`, `constraints ${tb.s}.${tb.n} = ${ncons}`));
  }
  const linhas = checagens.map((c) => `${c.sql};`);
  linhas.push(`SELECT 'POSCONDICAO_FIM n=' || ${checagens.length};`);
  return { sql: `${linhas.join('\n')}\n`, naoProvaveis, nChecagens: checagens.length };
}

export function main(argv: string[]): number {
  const arq = argv[0];
  if (!arq || argv.length !== 1) {
    console.error('uso: bun scripts/db-atestar-poscondicao.ts <arquivo.sql>');
    return 2;
  }
  let fonte: string;
  try {
    fonte = readFileSync(arq, 'utf8');
  } catch (e) {
    console.error(`MECANICA: não li ${arq}: ${mensagemDeErro(e) ?? 'erro sem mensagem'}`);
    return 2;
  }
  let p: Plano;
  try {
    p = planejar(fonte);
  } catch (e) {
    console.error(`MECANICA: ${mensagemDeErro(e) ?? 'erro sem mensagem'}`);
    return 2;
  }
  process.stdout.write(p.sql);
  for (const n of p.naoProvaveis) console.error(`NAO_PROVAVEL ${n}`);
  return p.naoProvaveis.length > 0 ? 3 : 0;
}

if (import.meta.main) process.exit(main(process.argv.slice(2)));
