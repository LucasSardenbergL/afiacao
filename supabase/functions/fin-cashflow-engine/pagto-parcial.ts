// A regra mora em `../_shared/pagto-parcial.ts` desde a A1 v2.13: o sync `omie-financeiro` (v1.24) grava o
// pago atestado na ORIGEM com a mesma regra, e a A1 continua resolvendo pela foto (mesmo resultado — o saldo
// é SUBSTITUÍDO pelo aberto do Omie, nunca descontado do que veio da coluna; ver o teste "pago já gravado").
export * from "../_shared/pagto-parcial.ts";
