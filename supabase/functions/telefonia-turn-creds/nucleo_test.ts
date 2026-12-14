import { igual } from "../_shared/harness-handler_test.ts";

const assertEquals = (recebido: unknown, esperado: unknown) => igual(recebido, esperado, "valor");
import { expiraEm, filtrarIceServers, montarPedidoCloudflare, TTL_SEGUNDOS } from "./nucleo.ts";

const STUN = { urls: ["stun:stun.cloudflare.com:3478", "stun:stun.cloudflare.com:53"] };
const TURN = {
  urls: [
    "turn:turn.cloudflare.com:3478?transport=udp",
    "turn:turn.cloudflare.com:3478?transport=tcp",
    "turns:turn.cloudflare.com:5349?transport=tcp",
    "turns:turn.cloudflare.com:443?transport=tcp",
  ],
  username: "u-efemero",
  credential: "c-efemera",
};

Deno.test("filtrarIceServers: resposta da Cloudflare passa inteira", () => {
  assertEquals(filtrarIceServers({ iceServers: [STUN, TURN] }), { ok: true, iceServers: [STUN, TURN] });
});

Deno.test("filtrarIceServers: aceita o formato antigo (objeto único em iceServers)", () => {
  assertEquals(filtrarIceServers({ iceServers: TURN }), { ok: true, iceServers: [TURN] });
});

Deno.test("filtrarIceServers: URL de host fora da Cloudflare ou esquema estranho cai", () => {
  const r = filtrarIceServers({
    iceServers: [
      { urls: ["stun:stun.evil.com:3478", "http://turn.cloudflare.com", "stun:cloudflare.com.evil.com:1"] },
      TURN,
    ],
  });
  assertEquals(r, { ok: true, iceServers: [TURN] });
});

Deno.test("filtrarIceServers: entrada TURN sem credencial cai inteira", () => {
  const r = filtrarIceServers({ iceServers: [STUN, { ...TURN, credential: "" }] });
  assertEquals(r, { ok: false, codigo: "resposta_invalida" });
});

Deno.test("filtrarIceServers: sem turns: na 443 é resposta inválida (é o que fura UDP bloqueado)", () => {
  const semTls443 = { ...TURN, urls: TURN.urls.filter((u) => !u.includes(":443")) };
  assertEquals(filtrarIceServers({ iceServers: [STUN, semTls443] }), { ok: false, codigo: "resposta_invalida" });
});

Deno.test("filtrarIceServers: lixo e vazio → resposta inválida", () => {
  for (const r of [null, {}, { iceServers: [] }, { iceServers: "x" }, { iceServers: [null, 3] }]) {
    assertEquals(filtrarIceServers(r), { ok: false, codigo: "resposta_invalida" });
  }
});

Deno.test("montarPedidoCloudflare: POST com Bearer, ttl no corpo e keyId codificado", () => {
  const { url, init } = montarPedidoCloudflare("k/1", "tok", TTL_SEGUNDOS);
  assertEquals(url, "https://rtc.live.cloudflare.com/v1/turn/keys/k%2F1/credentials/generate-ice-servers");
  assertEquals(init.method, "POST");
  assertEquals((init.headers as Record<string, string>).Authorization, "Bearer tok");
  assertEquals(JSON.parse(String(init.body)), { ttl: 43200 });
});

Deno.test("expiraEm: soma o TTL em ISO", () => {
  assertEquals(expiraEm(Date.UTC(2026, 11, 13, 0, 0, 0), 3600), "2026-12-13T01:00:00.000Z");
});
