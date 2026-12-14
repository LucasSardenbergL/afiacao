// Testa o CÓDIGO REAL de fornecedor.ts (e o seu uso em cabecalho.ts/rodada.ts) no runtime real (Deno).
// Roda com: deno test supabase/functions/omie-nfe-recebimento-sync/fornecedor_test.ts
import { cnpjDaChave, cnpjValido, nomeDoCadastro, resolverNomeFornecedor } from "./fornecedor.ts";
import { mapearCabecalho } from "./cabecalho.ts";
import { nomeFaltante } from "./rodada.ts";

function assertEquals(a: unknown, b: unknown, msg?: string) {
  if (JSON.stringify(a) !== JSON.stringify(b)) {
    throw new Error(msg ?? `assertEquals falhou: ${JSON.stringify(a)} !== ${JSON.stringify(b)}`);
  }
}

// Chave real (formato) da NF CC 000000077 de prod: CNPJ do emitente nas posições 7–20.
const CNPJ = "37819337000305";
const CHAVE = "422611" + CNPJ + "550010000000771000000776";
// Emitente pessoa física: "000" + CPF no lugar do CNPJ — o DV de CNPJ não fecha.
const CHAVE_CPF = "422611" + "00012345678909" + "550010000000771000000776";

Deno.test("cnpjValido: os 5 CNPJs das NF-es sem fornecedor de prod passam; DV errado e repetido não", () => {
  for (const c of ["40609708000169", "59934460000130", "29306746000100", "18189547000142", CNPJ]) {
    assertEquals(cnpjValido(c), true, `${c} deveria ser válido`);
  }
  assertEquals(cnpjValido("11222333000180"), false, "DV errado");
  assertEquals(cnpjValido("00000000000000"), false, "repetido");
  assertEquals(cnpjValido("1122233300018"), false, "13 dígitos");
});

Deno.test("cnpjDaChave: posições 7–20 da chave; CPF/chave inválida → null", () => {
  assertEquals(CHAVE.length, 44);
  assertEquals(cnpjDaChave(CHAVE), CNPJ);
  assertEquals(cnpjDaChave(CHAVE_CPF), null);
  assertEquals(cnpjDaChave("123"), null);
  assertEquals(cnpjDaChave(null), null);
});

Deno.test("mapearCabecalho: sem cCNPJ_CPF usa o CNPJ da chave; com ele, o do Omie vence", () => {
  assertEquals(mapearCabecalho({}, "wh", CHAVE, 1).cnpj_emitente, CNPJ);
  assertEquals(mapearCabecalho({ cCNPJ_CPF: "11.222.333/0001-81" }, "wh", CHAVE, 1).cnpj_emitente, "11222333000181");
  assertEquals(mapearCabecalho({}, "wh", CHAVE_CPF, 1).cnpj_emitente, "", "sem CNPJ válido: vazio, como antes");
});

Deno.test("mapearCabecalho: nome do cabeçalho vence o do cadastro; vazio/espaços contam como ausente", () => {
  assertEquals(mapearCabecalho({ cRazaoSocial: "ACME" }, "wh", CHAVE, 1, "OUTRO").razao_social_emitente, "ACME");
  assertEquals(mapearCabecalho({ cRazaoSocial: "  ", cNome: "" }, "wh", CHAVE, 1, "CADASTRO").razao_social_emitente, "CADASTRO");
  assertEquals(mapearCabecalho({}, "wh", CHAVE, 1).razao_social_emitente, null);
});

Deno.test("nomeDoCadastro: só aceita o registro com o MESMO CNPJ; falha/vazio → null", () => {
  const corpo = {
    clientes_cadastro: [
      { cnpj_cpf: "11.222.333/0001-81", razao_social: "OUTRA EMPRESA" },
      { cnpj_cpf: "37.819.337/0003-05", razao_social: " FORNECEDOR SA ", nome_fantasia: "FORN" },
    ],
  };
  assertEquals(nomeDoCadastro(corpo, CNPJ), "FORNECEDOR SA");
  assertEquals(nomeDoCadastro({ clientes_cadastro: [{ cnpj_cpf: CNPJ, nome_fantasia: "FORN" }] }, CNPJ), "FORN");
  assertEquals(nomeDoCadastro({ clientes_cadastro: [{ cnpj_cpf: "11222333000181", razao_social: "X" }] }, CNPJ), null, "outro documento");
  assertEquals(nomeDoCadastro({ faultstring: "ERROR: Não existem registros" }, CNPJ), null);
  assertEquals(nomeDoCadastro({ clientes_cadastro: [] }, CNPJ), null);
  assertEquals(nomeDoCadastro("lixo", CNPJ), null);
});

Deno.test("resolverNomeFornecedor: filtra pelo CNPJ; transporte que lança → null (fail-open)", async () => {
  let pedido: unknown = null;
  const nome = await resolverNomeFornecedor((p) => {
    pedido = p;
    return Promise.resolve({ clientes_cadastro: [{ cnpj_cpf: CNPJ, razao_social: "FORNECEDOR SA" }] });
  }, CNPJ);
  assertEquals(nome, "FORNECEDOR SA");
  assertEquals((pedido as { clientesFiltro: unknown }).clientesFiltro, { cnpj_cpf: CNPJ });
  assertEquals(await resolverNomeFornecedor(() => Promise.reject(new Error("timeout")), CNPJ), null);
  let chamou = false;
  await resolverNomeFornecedor(() => {
    chamou = true;
    return Promise.resolve({});
  }, "123");
  assertEquals(chamou, false, "CNPJ inválido não gasta chamada ao Omie");
});

Deno.test("nomeFaltante: só consulta quando o cabeçalho vem SEM nome, com o CNPJ da chave", async () => {
  const pedidos: string[] = [];
  const deps = {
    nomeDoFornecedor: (c: string) => {
      pedidos.push(c);
      return Promise.resolve("FORNECEDOR SA");
    },
  };
  assertEquals(await nomeFaltante(deps, { cRazaoSocial: "ACME" }, CHAVE), null);
  assertEquals(pedidos.length, 0, "com nome no cabeçalho, nenhuma chamada");
  assertEquals(await nomeFaltante(deps, {}, CHAVE), "FORNECEDOR SA");
  assertEquals(pedidos, [CNPJ]);
  assertEquals(await nomeFaltante(deps, {}, CHAVE_CPF), null, "sem CNPJ, sem chamada");
  assertEquals(pedidos.length, 1);
  assertEquals(await nomeFaltante({}, {}, CHAVE), null, "sem a dependência, segue sem nome");
});
