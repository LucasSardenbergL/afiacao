import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { beforeAll, describe, expect, it, vi } from "vitest";
import {
  BASE_PUBLICA_SAYERSYNC,
  CHAVES_PUBLICAS_SAYERSYNC,
  comoOctetStream,
  compararSemver,
  conferirManifestAssinado,
  lerManifestPublicado,
  montarManifest,
  parseManifest,
  proximaVersaoPatch,
  publicarRelease,
  semverValido,
  sha256Hex,
  validarVersao,
  verificarAssinaturaManifest,
  versaoDoNomeDoArquivo,
  type DepsPublicacao,
  type ManifestSayersync,
} from "../release-sayersync";

const SHA = "0a98e3c664283adf965f0c0e453bb807478d1def1928c7dad0e433b96b298476";
const OUTRO_SHA = "f".repeat(64);
const NO_AR: ManifestSayersync = montarManifest("0.2.0", OUTRO_SHA);
// Chaves de TESTE derivadas das MESMAS sementes públicas dos testes Go (update_assinatura_test.go) —
// não são as de produção. PKCS#8 de Ed25519 = prefixo fixo + semente de 32 bytes.
const PKCS8_PREFIXO = [0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20];
async function chaveDeTeste(semente: string) {
  const pkcs8 = new Uint8Array([...PKCS8_PREFIXO, ...new TextEncoder().encode(semente)]);
  const privada = await crypto.subtle.importKey("pkcs8", pkcs8, { name: "Ed25519" }, true, ["sign"]);
  const jwk = await crypto.subtle.exportKey("jwk", privada);
  const pub = btoa(String.fromCharCode(...Uint8Array.from(atob(jwk.x!.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0))));
  return { privada, pub };
}
type ChaveDeTeste = Awaited<ReturnType<typeof chaveDeTeste>>;
let TESTE: ChaveDeTeste;
let INTRUSA: ChaveDeTeste;
beforeAll(async () => {
  TESTE = await chaveDeTeste("sayersync-teste-chave-ci-000000!");
  INTRUSA = await chaveDeTeste("sayersync-teste-chave-intrusa-!!");
});
async function assinarCom(privada: CryptoKey, m: ManifestSayersync): Promise<string> {
  const msg = new TextEncoder().encode(`sayersync-manifest-v1\n${m.version}\n${m.sha256}\n${m.url}\n`);
  return btoa(String.fromCharCode(...new Uint8Array(await crypto.subtle.sign({ name: "Ed25519" }, privada, msg))));
}
const assinado = async (versao: string, sha = SHA, privada?: CryptoKey) => {
  const m = montarManifest(versao, sha);
  return { ...m, sig: await assinarCom(privada ?? TESTE.privada, m) };
};

// Vetor gerado pelo GO (assinatura.Assinar com a semente de teste do CI): prova que a mensagem que a
// aba confere é, byte a byte, a que o conector assina/confere.
const GO_PUB = "oYLHtA1azO2eCMboxV8aaDYAfVIW90yfOKjXSH2JhYA=";
const GO_VETOR: ManifestSayersync = {
  version: "0.3.2",
  sha256: "9a9423ceab25354c7afddc9dab6068643354b8d15ed0c711d31f7cf59c699860",
  url: `${BASE_PUBLICA_SAYERSYNC}/sayersync-0.3.2.exe`,
  sig: "EF2XOdCKlr7HsWBqQtoQN8i6tWLkyHvbYCFtt0KIFPOvbZ7R7oZ3z/EHX/HfPUZ02VPzYTyT4nbRqLBjQnBrAA==",
};

describe("semver", () => {
  it("aceita só X.Y.Z estrito, sem 'v' nem zero à esquerda", () => {
    expect(semverValido("0.2.1")).toBe(true);
    expect(semverValido("10.0.12")).toBe(true);
    for (const v of ["v0.2.1", "0.2", "0.2.1-rc1", "01.2.3", "0.2.1 ", "", "0.2.x"]) {
      expect(semverValido(v)).toBe(false);
    }
  });

  it("compara numericamente, não como texto", () => {
    expect(compararSemver("0.10.0", "0.9.9")).toBeGreaterThan(0);
    expect(compararSemver("0.2.1", "0.2.1")).toBe(0);
    expect(compararSemver("0.2.0", "0.2.1")).toBeLessThan(0);
    expect(() => compararSemver("v1.0.0", "1.0.0")).toThrow("versão inválida: 'v1.0.0'");
  });

  it("validarVersao rejeita igual e downgrade, aceita a 1ª e a maior", () => {
    expect(validarVersao("0.2.1", null)).toBeNull();
    expect(validarVersao("0.2.1", NO_AR)).toBeNull();
    expect(validarVersao("0.2.0", NO_AR)).toContain("A versão no ar é 0.2.0");
    expect(validarVersao("0.1.9", NO_AR)).toContain("A versão no ar é 0.2.0");
    expect(validarVersao("0.2", NO_AR)).toContain("formato X.Y.Z");
  });

  it("sugere a versão a partir do nome do release.sh", () => {
    expect(versaoDoNomeDoArquivo("sayersync-0.2.1.exe")).toBe("0.2.1");
    expect(versaoDoNomeDoArquivo("sayersync.exe")).toBeNull();
    expect(versaoDoNomeDoArquivo("sayersync-01.2.1.exe")).toBeNull();
  });
});

describe("proximaVersaoPatch", () => {
  it("sugere patch+1 da versão no ar", () => {
    expect(proximaVersaoPatch(montarManifest("0.2.3", SHA))).toBe("0.2.4");
    expect(proximaVersaoPatch(montarManifest("1.9.9", SHA))).toBe("1.9.10");
  });
  it("a sugestão passa na validação contra o manifest no ar", () => {
    const noAr = montarManifest("0.2.3", SHA);
    expect(validarVersao(proximaVersaoPatch(noAr) as string, noAr)).toBeNull();
  });
  it("sem manifest ou com versão inválida → null (sem base para sugerir)", () => {
    expect(proximaVersaoPatch(null)).toBeNull();
    expect(proximaVersaoPatch({ version: "v0.2.3", sha256: SHA, url: "x" })).toBeNull();
  });
});

describe("manifest", () => {
  it("monta {version, sha256, url} com a URL que o conector baixa", () => {
    expect(montarManifest("0.2.1", SHA)).toEqual({
      version: "0.2.1",
      sha256: SHA,
      url: "https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync/sayersync-0.2.1.exe",
    });
    expect(() => montarManifest("0.2.1", SHA.toUpperCase())).toThrow("sha256 inválido");
  });

  it("a base pública casa com o BUCKET_BASE_URL default do release.sh", () => {
    const script = readFileSync(resolve(__dirname, "../../../../connector/sayersync/release.sh"), "utf8");
    const m = /BUCKET_BASE_URL="\$\{BUCKET_BASE_URL:-([^}]+)\}"/.exec(script);
    expect(m?.[1]).toBe(BASE_PUBLICA_SAYERSYNC);
  });

  it("parseManifest recusa manifest torto em vez de tratá-lo como ausente", () => {
    expect(parseManifest(NO_AR)).toEqual(NO_AR);
    expect(() => parseManifest({ version: "0.2", sha256: SHA, url: "x" })).toThrow("malformado");
    expect(() => parseManifest(null)).toThrow("malformado");
  });

  it("sha256Hex bate com o vetor conhecido de 'abc'", async () => {
    const abc = new TextEncoder().encode("abc").buffer as ArrayBuffer;
    expect(await sha256Hex(abc)).toBe("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  });
});

describe("lerManifestPublicado", () => {
  const resposta = (status: number, corpo: unknown) =>
    (async () => new Response(JSON.stringify(corpo), { status })) as unknown as typeof fetch;

  it("objeto ausente (HTTP 400 + statusCode 404 do Storage) → null", async () => {
    expect(await lerManifestPublicado(resposta(400, { statusCode: "404", error: "not_found" }))).toBeNull();
  });

  it("bucket ausente ou erro de servidor LANÇA (não vira 'nenhum publicado')", async () => {
    await expect(lerManifestPublicado(resposta(400, { statusCode: "400", error: "Bucket not found" }))).rejects.toThrow(
      "HTTP 400",
    );
    await expect(lerManifestPublicado(resposta(500, {}))).rejects.toThrow("HTTP 500");
  });

  it("200 → manifest validado", async () => {
    expect(await lerManifestPublicado(resposta(200, NO_AR))).toEqual(NO_AR);
  });
});

describe("publicarRelease — ordem .exe → manifest", () => {
  function fakes(opts: { exe?: "ok" | "existe" | "falha"; shaNoAr?: string; manifestOk?: boolean } = {}) {
    const passos: string[] = [];
    let noAr: ManifestSayersync | null = NO_AR;
    const deps: DepsPublicacao = {
      lerManifest: async () => {
        passos.push("ler");
        return noAr;
      },
      enviarExe: async (caminho) => {
        passos.push(`exe:${caminho}`);
        if (opts.exe === "existe") return { ok: false, jaExiste: true, mensagem: "already exists" };
        if (opts.exe === "falha") return { ok: false, jaExiste: false, mensagem: "rede" };
        return { ok: true };
      },
      shaDoExePublicado: async () => {
        passos.push("sha-no-ar");
        return opts.shaNoAr ?? SHA;
      },
      gravarManifest: async (m) => {
        passos.push("manifest");
        if (opts.manifestOk === false) return { ok: false, jaExiste: false, mensagem: "403" };
        noAr = m;
        return { ok: true };
      },
      chavesConfiaveis: [TESTE.pub],
    };
    return { deps, passos };
  }
  let args: { versao: string; arquivo: Blob; sha256: string; manifestAssinado: unknown };
  beforeAll(async () => {
    args = { versao: "0.2.1", arquivo: new Blob(["x"]), sha256: SHA, manifestAssinado: await assinado("0.2.1") };
  });

  it("caminho feliz: lê, sobe o .exe, SÓ DEPOIS grava o manifest, e relê", async () => {
    const { deps, passos } = fakes();
    const r = await publicarRelease(deps, args);
    expect(passos).toEqual(["ler", "exe:sayersync/sayersync-0.2.1.exe", "manifest", "ler"]);
    expect(r).toEqual({ manifest: await assinado("0.2.1"), exeRetomado: false });
  });

  it("upload do .exe falhou → manifest NUNCA é gravado", async () => {
    const { deps, passos } = fakes({ exe: "falha" });
    await expect(publicarRelease(deps, args)).rejects.toThrow("upload do .exe falhou: rede");
    expect(passos).not.toContain("manifest");
  });

  it("downgrade/igual barra antes de subir qualquer coisa", async () => {
    const { deps, passos } = fakes();
    await expect(
      publicarRelease(deps, { ...args, versao: "0.2.0", manifestAssinado: await assinado("0.2.0") }),
    ).rejects.toThrow("A versão no ar é 0.2.0");
    expect(passos).toEqual(["ler"]);
  });

  it(".exe já no ar com o MESMO sha → retoma e grava só o manifest", async () => {
    const { deps, passos } = fakes({ exe: "existe" });
    const r = await publicarRelease(deps, args);
    expect(r.exeRetomado).toBe(true);
    expect(passos).toEqual(["ler", "exe:sayersync/sayersync-0.2.1.exe", "sha-no-ar", "manifest", "ler"]);
  });

  it(".exe já no ar com OUTRO sha → recusa e não grava manifest", async () => {
    const { deps, passos } = fakes({ exe: "existe", shaNoAr: OUTRO_SHA });
    await expect(publicarRelease(deps, args)).rejects.toThrow("já foi publicado com OUTRO binário");
    expect(passos).not.toContain("manifest");
  });

  it("manifest não gravou → erro explícito (o .exe ficou, sem ponteiro)", async () => {
    const { deps } = fakes({ manifestOk: false });
    await expect(publicarRelease(deps, args)).rejects.toThrow("gravar o manifest falhou: 403");
  });

  it("releitura que não confere → erro, nunca sucesso", async () => {
    const { deps } = fakes();
    const ler = deps.lerManifest;
    let n = 0;
    deps.lerManifest = async () => (++n === 1 ? ler() : NO_AR);
    await expect(publicarRelease(deps, args)).rejects.toThrow("a releitura não confere");
  });

  it("releitura com a MESMA versão mas sem a assinatura → erro (a loja não instalaria)", async () => {
    const { deps } = fakes();
    const ler = deps.lerManifest;
    let n = 0;
    deps.lerManifest = async () => (++n === 1 ? ler() : montarManifest("0.2.1", SHA));
    await expect(publicarRelease(deps, args)).rejects.toThrow("a releitura não confere");
  });

  it("manifest sem assinatura, de outro binário ou de chave intrusa → recusa ANTES de subir qualquer coisa", async () => {
    const bom = await assinado("0.2.1");
    for (const [manifestAssinado, msg] of [
      [montarManifest("0.2.1", SHA), "manifest sem assinatura"],
      [await assinado("0.2.1", OUTRO_SHA), "OUTRO binário"],
      [await assinado("0.2.2"), "versão 0.2.2"],
      [{ ...bom, url: "https://atacante.example/x.exe" }, "outra url"],
      [{ ...bom, extra: 1 }, "campos inesperados"],
      [{ ...bom, sig: "curta==" }, "manifest sem assinatura"],
      // formato perfeito, Ed25519 que não confere: só a verificação criptográfica pega.
      [{ ...bom, sig: "A".repeat(86) + "==" }, "NÃO confere"],
      [await assinado("0.2.1", SHA, INTRUSA.privada), "NÃO confere"],
      [null, "ilegível"],
    ] as const) {
      const { deps, passos } = fakes();
      await expect(publicarRelease(deps, { ...args, manifestAssinado })).rejects.toThrow(msg);
      expect(passos).toEqual([]);
    }
  });
});

describe("conferirManifestAssinado", () => {
  it("devolve o manifest com a sig quando bate com o .exe escolhido", async () => {
    const m = await assinado("0.3.2");
    expect(conferirManifestAssinado(m, "0.3.2", SHA)).toEqual(m);
  });
  it("parseManifest preserva a sig do manifest no ar", async () => {
    const m = await assinado("0.3.2");
    expect(parseManifest(m)).toEqual(m);
  });
});

describe("verificarAssinaturaManifest (Ed25519, WebCrypto)", () => {
  it("vetor do GO confere com a chave de teste (mensagem idêntica nas duas linguagens)", async () => {
    await expect(verificarAssinaturaManifest(GO_VETOR, [GO_PUB])).resolves.toBeUndefined();
  });
  it("a chave de teste derivada aqui é a mesma do Go (controle do vetor)", () => {
    expect(TESTE.pub).toBe(GO_PUB);
  });
  it("vetor do GO com qualquer campo trocado NÃO confere", async () => {
    for (const troca of [{ version: "0.3.3" }, { sha256: "0" + GO_VETOR.sha256.slice(1) }, { url: GO_VETOR.url + "x" }]) {
      await expect(verificarAssinaturaManifest({ ...GO_VETOR, ...troca }, [GO_PUB])).rejects.toThrow("NÃO confere");
    }
  });
  it("assinatura de teste NÃO vale contra as chaves de produção", async () => {
    await expect(verificarAssinaturaManifest(GO_VETOR)).rejects.toThrow("NÃO confere");
  });
  it("base64 fora da grafia canônica é recusado (mesmos bytes, outra grafia)", async () => {
    const sig = GO_VETOR.sig!;
    const outra = sig.slice(0, 85) + (sig[85] === "A" ? "B" : "A") + "==";
    await expect(verificarAssinaturaManifest({ ...GO_VETOR, sig: outra }, [GO_PUB])).rejects.toThrow("sem assinatura válida");
  });
  it("lista de chaves vazia recusa tudo (fail-closed)", async () => {
    await expect(verificarAssinaturaManifest(GO_VETOR, [])).rejects.toThrow("nenhuma chave confiável");
  });
  it("navegador sem Ed25519 → recusa (fail-closed), nunca 'passa sem conferir'", async () => {
    const spy = vi.spyOn(crypto.subtle, "importKey").mockRejectedValue(new DOMException("NotSupportedError"));
    try {
      await expect(verificarAssinaturaManifest(GO_VETOR, [GO_PUB])).rejects.toThrow("Ed25519");
    } finally {
      spy.mockRestore();
    }
  });
  it("as chaves da aba são EXATAMENTE as do conector (assinatura/chaves.go), na mesma ordem", () => {
    const go = readFileSync(resolve(__dirname, "../../../../connector/sayersync/assinatura/chaves.go"), "utf8");
    const bloco = go.match(/var ChavesProducao = \[\]string\{([\s\S]*?)\n\}/);
    expect(bloco).not.toBeNull();
    const chavesGo = [...bloco![1].matchAll(/^\s*"([^"]+)",/gm)].map((m) => m[1]);
    expect(chavesGo.length).toBe(2);
    expect([...CHAVES_PUBLICAS_SAYERSYNC]).toEqual(chavesGo);
  });
});

describe("upload do .exe", () => {
  it("reembala como application/octet-stream sem tocar nos bytes (o navegador marca x-msdownload)", async () => {
    const bytes = new Uint8Array([0x4d, 0x5a, 0x90, 0x00, 0x03]);
    const doNavegador = new File([bytes], "sayersync-0.2.2.exe", { type: "application/x-msdownload" });
    const enviado = comoOctetStream(doNavegador);
    expect(enviado.type).toBe("application/octet-stream");
    expect(enviado.size).toBe(bytes.length);
    expect(new Uint8Array(await enviado.arrayBuffer())).toEqual(bytes);
  });

  it("o componente sobe o .exe pelo helper (nunca o File cru)", () => {
    const fonte = readFileSync(resolve(__dirname, "../../../components/tint/PublicadorReleaseSayersync.tsx"), "utf8");
    expect(fonte).toContain(".upload(caminho, comoOctetStream(arquivo),");
  });
});
