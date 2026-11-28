// Restore do rascunho do Novo Pedido — decisão pura (follow-up Codex P1 do #4068).
//
// O carrinho do rascunho foi precificado para o cliente DELE. Restaurar sem cliente na tela punha
// esse carrinho na tela e, se a vendedora selecionasse OUTRO cliente, os itens (com preço negociado
// para o primeiro) iam no pedido do segundo. A regra: rascunho com cliente IDENTIFICADO só é
// aplicado sobre esse mesmo cliente — com a tela vazia, espera a seleção dele.

/** `codigo_cliente` 0 (cliente aberto pelo 360 sem cadastro Omie) não identifica ninguém. */
export function codigoClienteIdentifica(codigo: number | null | undefined): codigo is number {
  return typeof codigo === 'number' && Number.isFinite(codigo) && codigo > 0;
}

/** Quem é o cliente — do rascunho ou da tela. `userId` é o titular (profiles): o MESMO titular pode
 *  chegar com `codigo` 0 (aberto pelo 360 sem cadastro Omie carregado) e o rascunho com o código real.
 *  Rascunho antigo não tem `userId` → cai só no código, como sempre (fail-closed). */
export type IdentidadeRascunho = { codigo: number | null; userId: string | null };

const uid = (v: string | null | undefined): string | null => (typeof v === 'string' && v.trim() !== '' ? v : null);

/** Dois códigos Omie REAIS e diferentes = dois cadastros, mesmo que o titular seja o mesmo (duplicata de
 *  CNPJ resolvida pelo documento): precisão > recall, recusa — revisão adversarial do PR. */
const doisCadastrosReais = (a: number | null, b: number | null): boolean =>
  codigoClienteIdentifica(a) && codigoClienteIdentifica(b) && a !== b;

/** O rascunho tem dono conhecido (código Omie real OU titular)? Então só volta sobre esse dono. */
export function rascunhoIdentificaCliente(r: IdentidadeRascunho): boolean {
  return codigoClienteIdentifica(r.codigo) || uid(r.userId) !== null;
}

export type DecisaoRestore = 'recusar' | 'aplicar' | 'esperarCliente';

/**
 * Ao clicar "Restaurar". `atual` null = nenhum cliente na tela.
 * Titular dos dois lados conhecido → decide por ele (follow-up Codex do #4271: 173 do rascunho contra
 * 0 do 360, mesmo titular, era recusado). Sem titular de um lado, a regra de sempre pelo código.
 */
export function decidirRestore(rascunho: IdentidadeRascunho, atual: IdentidadeRascunho | null): DecisaoRestore {
  if (!atual) return rascunhoIdentificaCliente(rascunho) ? 'esperarCliente' : 'aplicar';
  const ur = uid(rascunho.userId), ua = uid(atual.userId);
  if (doisCadastrosReais(rascunho.codigo, atual.codigo)) return 'recusar';
  if (ur && ua) return ur === ua ? 'aplicar' : 'recusar';
  // Guard de sempre (Codex P1 anterior): os dois códigos conhecidos e diferentes → outro cliente…
  if (rascunho.codigo != null && atual.codigo != null && rascunho.codigo !== atual.codigo) {
    // …a não ser que a tela ainda não tenha nem código real (0 do 360) nem titular resolvido: espera,
    // e a pendência só aplica quando o titular (ou o código) BATER. Dois códigos Omie reais e
    // diferentes são dois cadastros — recusa sem esperar.
    return ur && !ua ? 'esperarCliente' : 'recusar';
  }
  // Nenhum guard acima pegou: os códigos não divergem (iguais, ou um falta) e falta o titular de pelo
  // menos um lado. Código 0 dos dois lados NÃO é "mesmo cliente" (revisão adversarial do #4324: todo
  // cliente aberto pelo 360 nasce com 0) — só um código Omie REAL igual identifica.
  if (codigoClienteIdentifica(rascunho.codigo) && rascunho.codigo === atual.codigo) return 'aplicar';
  // O rascunho tem titular e a tela ainda não (selectCustomer já trocou, o titular vem da rede): espera —
  // a pendência só aplica quando o titular (ou o código real) BATER.
  if (ur) return 'esperarCliente';
  // Rascunho sem titular: com código (real ou 0) era de ALGUÉM que não dá para provar ser o da tela →
  // recusa (fail-closed). Só o rascunho sem cliente nenhum (código null) aplica, como sempre.
  return rascunho.codigo != null ? 'recusar' : 'aplicar';
}

export type DecisaoPendente = 'esperar' | 'aplicar' | 'descartar';

/** Com o restore pendente, a cada troca do cliente selecionado (ou do titular dele). */
export function resolverRestorePendente(pendente: IdentidadeRascunho, selecionado: IdentidadeRascunho | null): DecisaoPendente {
  if (!selecionado) return 'esperar';
  const up = uid(pendente.userId), us = uid(selecionado.userId);
  if (doisCadastrosReais(pendente.codigo, selecionado.codigo)) return 'descartar';
  if (up && us) return up === us ? 'aplicar' : 'descartar';
  if (codigoClienteIdentifica(pendente.codigo) && selecionado.codigo === pendente.codigo) return 'aplicar';
  // O titular da seleção ainda vai chegar (dois cadastros reais já saíram acima) — sem toast de "outro cliente".
  if (up && !us) return 'esperar';
  return 'descartar';
}
