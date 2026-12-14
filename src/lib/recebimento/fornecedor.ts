/**
 * Rótulo do fornecedor na lista de NF-es (Recebimento Fase 0 · PR 0.5).
 *
 * Sem razão social, a tela dizia "Fornecedor não identificado" — mas o CNPJ do emitente está SEMPRE
 * na chave de acesso (posições 7–20). Mostra o CNPJ gravado ou, sem ele, o da chave, desde que os
 * dígitos verificadores fechem (emitente pessoa física põe "000"+CPF ali: nada a afirmar).
 * O par server-side (que grava o CNPJ/nome na importação) é
 * `supabase/functions/omie-nfe-recebimento-sync/fornecedor.ts`.
 */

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

function formatar(cnpj: string): string {
  return cnpj.replace(/^(\d{2})(\d{3})(\d{3})(\d{4})(\d{2})$/, '$1.$2.$3/$4-$5');
}

/** Nome do fornecedor; sem nome, "CNPJ 00.000.000/0000-00"; sem nada provado, null. */
export function rotuloFornecedor(linha: {
  razao_social_emitente: string | null;
  cnpj_emitente?: string | null;
  chave_acesso?: string | null;
}): string | null {
  const nome = (linha.razao_social_emitente ?? '').trim();
  if (nome) return nome;
  const gravado = (linha.cnpj_emitente ?? '').replace(/\D/g, '');
  if (cnpjValido(gravado)) return `CNPJ ${formatar(gravado)}`;
  const chave = linha.chave_acesso ?? '';
  const daChave = /^\d{44}$/.test(chave) ? chave.slice(6, 20) : '';
  return cnpjValido(daChave) ? `CNPJ ${formatar(daChave)}` : null;
}
