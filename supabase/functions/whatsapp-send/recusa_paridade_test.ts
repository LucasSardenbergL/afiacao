// A edge não importa código de outra edge: recusa.ts é cópia. Divergir faria uma delas repetir o que a outra não repete.
import { igual } from "../_shared/harness-handler_test.ts";

Deno.test("recusa.ts é a cópia verbatim da whatsapp-send-template", async () => {
  const ler = (p: string) => Deno.readTextFile(new URL(p, import.meta.url));
  const [, ...corpo] = (await ler("./recusa.ts")).split("\n");
  igual(corpo.join("\n"), await ler("../whatsapp-send-template/recusa.ts"), "cópia divergente");
});
