// Fornecedor da NF-e quando o cabeçalho do `ConsultarRecebimento` vem sem ele (Recebimento Fase 0 · PR 0.5).
//
// Prod em 2026-12-13: 5 de 111 NF-es com `cnpj_emitente=''` e razão social nula — a tela mostrava
// "Fornecedor não identificado" (ex.: NF CC 000000077). Duas fontes, cada uma com a sua prova:
//  - CNPJ: a CHAVE DE ACESSO carrega o CNPJ do emitente nas posições 7–20 (1-based). Só vale com os
//    dígitos verificadores certos — emitente pessoa física (produtor rural) põe "000"+CPF ali, e o DV
//    de CNPJ não fecha: aí não há CNPJ a afirmar (fica vazio, como antes).
//  - Nome: o cadastro Omie da MESMA conta (`ListarClientes` filtrado pelo CNPJ). Só aceita o registro
//    cujo documento é o mesmo CNPJ — outro documento é indeterminado, não "o fornecedor".
// Nome é cosmético: qualquer falha da consulta devolve null (a NF-e é importada do mesmo jeito).

import { mensagemDeErro } from "../_shared/erro-mensagem.ts";

/** CNPJ (14 dígitos) com os dois dígitos verificadores válidos. */
export function cnpjValido(cnpj: string): boolean {
  if (!/^\d{14}$/.test(cnpj) || /^(\d)\1{13}$/.test(cnpj)) return false;
  const dv = (base: string) => {
    let peso = base.length - 7;
    let soma = 0;
    for (const d of base) {
      soma += Number(d) * peso;
      peso = peso === 2 ? 9 : peso - 1;
    }
    const resto = soma % 11;
    return resto < 2 ? 0 : 11 - resto;
  };
  const d1 = dv(cnpj.slice(0, 12));
  const d2 = dv(cnpj.slice(0, 12) + String(d1));
  return cnpj.endsWith(`${d1}${d2}`);
}

/** CNPJ do emitente lido da chave de acesso (44 dígitos), ou null se não houver CNPJ válido ali. */
export function cnpjDaChave(chave: string | null | undefined): string | null {
  if (!chave || !/^\d{44}$/.test(chave)) return null;
  const cnpj = chave.slice(6, 20);
  return cnpjValido(cnpj) ? cnpj : null;
}

interface ClienteCadastroOmie {
  cnpj_cpf?: string | null;
  razao_social?: string | null;
  nome_fantasia?: string | null;
}

/**
 * Razão social do cadastro Omie para o CNPJ, a partir do corpo do `ListarClientes`
 * (`clientesFiltro: { cnpj_cpf }`). Null quando: falha no corpo, nenhum registro, registro de OUTRO
 * documento, ou registro sem nome.
 */
export function nomeDoCadastro(corpo: unknown, cnpj: string): string | null {
  if (corpo === null || typeof corpo !== "object") return null;
  const c = corpo as { faultstring?: unknown; clientes_cadastro?: unknown };
  if (c.faultstring !== undefined || !Array.isArray(c.clientes_cadastro)) return null;
  for (const bruto of c.clientes_cadastro as unknown[]) {
    if (bruto === null || typeof bruto !== "object") continue;
    const r = bruto as ClienteCadastroOmie;
    if ((r.cnpj_cpf ?? "").replace(/\D/g, "") !== cnpj) continue;
    const nome = (r.razao_social ?? "").trim() || (r.nome_fantasia ?? "").trim();
    if (nome) return nome;
  }
  return null;
}

/**
 * Consulta o nome no cadastro Omie (fail-open). `listarClientes` faz a chamada real e devolve o corpo
 * (inclusive o de falha); se lançar, devolve null.
 */
export async function resolverNomeFornecedor(
  listarClientes: (param: Record<string, unknown>) => Promise<unknown>,
  cnpj: string,
): Promise<string | null> {
  if (!cnpjValido(cnpj)) return null;
  try {
    const corpo = await listarClientes({ pagina: 1, registros_por_pagina: 5, clientesFiltro: { cnpj_cpf: cnpj } });
    return nomeDoCadastro(corpo, cnpj);
  } catch (e) {
    console.warn(`[fornecedor] ListarClientes falhou (fail-open): ${mensagemDeErro(e) ?? "sem mensagem"}`);
    return null;
  }
}
