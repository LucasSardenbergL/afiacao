/**
 * Publicação de release do conector SayerSync (connector/sayersync) pelo app.
 *
 * O conector (update.go) lê 1×/dia o `manifest.json` público do bucket `releases` e, se a versão for
 * maior que a dele, baixa o `.exe` da `url`, confere o `sha256` e se troca. Por isso a ORDEM importa:
 * o `.exe` sobe primeiro e o manifest só depois que o upload do `.exe` confirmou — um manifest
 * apontando para binário ainda ausente faz o conector falhar o download (connector/README.md).
 *
 * Lógica pura + orquestração com dependências injetadas: a tela só liga isto ao Supabase Storage.
 */

/** Base pública do bucket — TEM de casar com o `BUCKET_BASE_URL` default de connector/sayersync/release.sh. */
export const BASE_PUBLICA_SAYERSYNC =
  "https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync";
export const BUCKET_RELEASES = "releases";
export const CAMINHO_MANIFEST = "sayersync/manifest.json";
export const URL_MANIFEST = `${BASE_PUBLICA_SAYERSYNC}/manifest.json`;

export interface ManifestSayersync {
  version: string;
  sha256: string;
  url: string;
  /**
   * Assinatura Ed25519 (base64) dos 3 campos — fase 3. O conector ≥ 0.3.2 só instala manifest com
   * `sig` válida de uma chave embutida nele; a aba NÃO assina (o navegador não tem a chave): ela só
   * aceita o manifest que o founder assinou localmente com a chave de recuperação
   * (`assinar-manifest assinar --chave-arquivo …`, ver docs/runbooks/sayersync-release.md).
   */
  sig?: string;
}

/** Semver estrito X.Y.Z sem "v" e sem zero à esquerda — o mesmo formato que o update.go aceita. */
const SEMVER_RE = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
const SHA256_RE = /^[0-9a-f]{64}$/;
/** 64 bytes em base64 padrão = 86 caracteres + "==". O formato; a assinatura é conferida em `verificarAssinaturaManifest`. */
const SIG_RE = /^[A-Za-z0-9+/]{86}==$/;

/**
 * Chaves PÚBLICAS Ed25519 em que o conector confia — CÓPIA de connector/sayersync/assinatura/chaves.go
 * (um teste vitest lê o .go e exige a mesma lista, na mesma ordem). [0] CI · [1] recuperação.
 */
export const CHAVES_PUBLICAS_SAYERSYNC: readonly string[] = [
  "oMuzw2a3eHqPfSh+g3UmaZ3gsR5GFABnk9LkoqHPAr4=",
  "P3zm+mfrSTbpd7ux4cVwN31fMawMYpsRDWCscg+bWwY=",
];

/** Separação de domínio — a MESMA constante `assinatura.Dominio` do conector. */
const DOMINIO_ASSINATURA = "sayersync-manifest-v1";

/** Bytes assinados: o MESMO formato de `assinatura.Mensagem` (Go). Campos já validados pelo chamador. */
function mensagemAssinada(m: Pick<ManifestSayersync, "version" | "sha256" | "url">): Uint8Array<ArrayBuffer> {
  return new TextEncoder().encode(`${DOMINIO_ASSINATURA}\n${m.version}\n${m.sha256}\n${m.url}\n`);
}

/** base64 padrão na grafia ÚNICA dos bytes e no tamanho exato (o mesmo `decodificarCanonico` do Go). */
function base64Canonico(s: string, tamanho: number): Uint8Array<ArrayBuffer> | null {
  let bin: string;
  try {
    bin = atob(s);
  } catch {
    return null;
  }
  if (bin.length !== tamanho || btoa(bin) !== s) return null;
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}

/**
 * Confere a `sig` do manifest com Ed25519 (WebCrypto) contra as chaves embutidas no conector — o mesmo
 * que o conector fará na loja. Lança se nenhuma chave confere, e FALHA FECHADO se o navegador não
 * suporta Ed25519: sem conferir, não sobe (uma sig errada só seria descoberta com a loja recusando).
 */
export async function verificarAssinaturaManifest(
  m: ManifestSayersync,
  chaves: readonly string[] = CHAVES_PUBLICAS_SAYERSYNC,
): Promise<void> {
  const sig = m.sig ? base64Canonico(m.sig, 64) : null;
  if (!sig) throw new Error("manifest sem assinatura válida — assine com a chave de recuperação antes (runbook)");
  if (chaves.length === 0) throw new Error("nenhuma chave confiável embutida — nada pode ser publicado");
  const msg = mensagemAssinada(m);
  for (const b64 of chaves) {
    const raw = base64Canonico(b64, 32);
    if (!raw) throw new Error("chave confiável embutida inválida — corrija CHAVES_PUBLICAS_SAYERSYNC");
    let ok: boolean;
    try {
      const chave = await crypto.subtle.importKey("raw", raw, { name: "Ed25519" }, false, ["verify"]);
      ok = await crypto.subtle.verify({ name: "Ed25519" }, chave, sig, msg);
    } catch {
      throw new Error("este navegador não confere assinatura Ed25519 — use um Chrome, Edge ou Safari atualizado");
    }
    if (ok) return;
  }
  throw new Error("a assinatura do manifest NÃO confere com nenhuma chave do conector — a loja recusaria");
}

export function semverValido(v: string): boolean {
  return SEMVER_RE.test(v);
}

/** Negativo se a<b, 0 se iguais, positivo se a>b. Lança se algum não for semver estrito. */
export function compararSemver(a: string, b: string): number {
  const pa = SEMVER_RE.exec(a);
  const pb = SEMVER_RE.exec(b);
  if (!pa || !pb) throw new Error(`versão inválida: '${pa ? b : a}'`);
  for (let i = 1; i <= 3; i++) {
    const d = Number(pa[i]) - Number(pb[i]);
    if (d !== 0) return d;
  }
  return 0;
}

/**
 * Próxima versão sugerida = patch+1 da versão no ar (0.2.3 → 0.2.4). Sem manifest no ar
 * (ou com versão fora do semver estrito) → null: não há base para sugerir.
 */
export function proximaVersaoPatch(manifestAtual: ManifestSayersync | null): string | null {
  const m = manifestAtual ? SEMVER_RE.exec(manifestAtual.version) : null;
  if (!m) return null;
  return `${m[1]}.${m[2]}.${Number(m[3]) + 1}`;
}

export function nomeExe(versao: string): string {
  return `sayersync-${versao}.exe`;
}

function caminhoExe(versao: string): string {
  return `sayersync/${nomeExe(versao)}`;
}

/** Sugere a versão a partir do nome do arquivo gerado pelo release.sh (`sayersync-0.2.1.exe`). */
export function versaoDoNomeDoArquivo(nome: string): string | null {
  const m = /sayersync-(\d+\.\d+\.\d+)\.exe$/i.exec(nome);
  return m && semverValido(m[1]) ? m[1] : null;
}

/**
 * O `.exe` como `application/octet-stream`, com os MESMOS bytes. O navegador marca o arquivo como
 * `application/x-msdownload`, e o supabase-js, quando recebe um Blob/File, sobe em multipart com o
 * tipo do PRÓPRIO arquivo — a opção `contentType` do upload é ignorada nesse caminho. O bucket só
 * aceita octet-stream/json, então o upload falhava com "mime type application/x-msdownload is not
 * supported" (1ª publicação real, 2026-10-11).
 */
export function comoOctetStream(arquivo: Blob): Blob {
  return arquivo.slice(0, arquivo.size, "application/octet-stream");
}

export function montarManifest(versao: string, sha256: string): ManifestSayersync {
  if (!semverValido(versao)) throw new Error(`versão inválida: '${versao}'`);
  if (!SHA256_RE.test(sha256)) throw new Error("sha256 inválido (esperado hex minúsculo de 64 chars)");
  return { version: versao, sha256, url: `${BASE_PUBLICA_SAYERSYNC}/${nomeExe(versao)}` };
}

/**
 * Valida a versão a publicar contra o manifest no ar. `manifestAtual === null` = nenhum publicado
 * ainda (1ª versão). Devolve a mensagem de erro, ou null se pode publicar.
 */
export function validarVersao(versao: string, manifestAtual: ManifestSayersync | null): string | null {
  if (!semverValido(versao)) return "Versão deve ser no formato X.Y.Z (ex.: 0.2.1), sem \"v\".";
  if (manifestAtual && compararSemver(versao, manifestAtual.version) <= 0) {
    return `A versão no ar é ${manifestAtual.version}. Publique uma versão maior (o conector não faz downgrade).`;
  }
  return null;
}

/** Valida o que veio do bucket — manifest torto é tratado como erro, nunca como "nenhum". */
export function parseManifest(json: unknown): ManifestSayersync {
  const m = json as Partial<ManifestSayersync> | null;
  if (
    !m ||
    typeof m.version !== "string" ||
    !semverValido(m.version) ||
    typeof m.sha256 !== "string" ||
    !SHA256_RE.test(m.sha256) ||
    typeof m.url !== "string"
  ) {
    throw new Error("manifest.json no ar está malformado");
  }
  return typeof m.sig === "string"
    ? { version: m.version, sha256: m.sha256, url: m.url, sig: m.sig }
    : { version: m.version, sha256: m.sha256, url: m.url };
}

/**
 * Confere o manifest ASSINADO que o founder trouxe contra o `.exe` escolhido: mesma versão, mesmo
 * sha256, a url que o conector exige e uma `sig` no formato certo. Qualquer divergência lança —
 * assinatura de OUTRO binário não pode subir junto deste.
 */
export function conferirManifestAssinado(json: unknown, versao: string, sha256: string): ManifestSayersync {
  const esperado = montarManifest(versao, sha256);
  const m = json as Record<string, unknown> | null;
  if (!m || typeof m !== "object" || Array.isArray(m)) throw new Error("manifest.json assinado ilegível");
  const extras = Object.keys(m).filter((k) => !["version", "sha256", "url", "sig"].includes(k));
  if (extras.length) throw new Error(`manifest.json assinado tem campos inesperados: ${extras.join(", ")}`);
  if (m.version !== esperado.version) throw new Error(`o manifest assinado é da versão ${String(m.version)}, não ${versao}`);
  if (m.sha256 !== esperado.sha256) throw new Error("o manifest assinado é de OUTRO binário (sha256 diferente do .exe escolhido)");
  if (m.url !== esperado.url) throw new Error("o manifest assinado aponta para outra url");
  if (typeof m.sig !== "string" || !SIG_RE.test(m.sig)) {
    throw new Error("manifest sem assinatura — assine com a chave de recuperação antes (runbook)");
  }
  return { ...esperado, sig: m.sig };
}

export async function sha256Hex(dados: ArrayBuffer): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", dados);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

/**
 * Lê o manifest público. O Storage responde objeto ausente com HTTP 400 + `{"statusCode":"404"}`
 * (medido 2026-10-11) — só ESSE caso vira `null`. Qualquer outra falha LANÇA: sem ler o manifest
 * não dá para checar downgrade, então a tela não deixa publicar.
 */
export async function lerManifestPublicado(fetcher: typeof fetch = fetch): Promise<ManifestSayersync | null> {
  const resp = await fetcher(`${URL_MANIFEST}?t=${Date.now()}`, { cache: "no-store" });
  if (resp.ok) return parseManifest(await resp.json());
  const corpo = (await resp.json().catch(() => null)) as { statusCode?: string; error?: string } | null;
  if (corpo && (corpo.statusCode === "404" || corpo.error === "not_found")) return null;
  throw new Error(`não consegui ler o manifest no ar (HTTP ${resp.status})`);
}

export type ResultadoUpload = { ok: true } | { ok: false; jaExiste: boolean; mensagem: string };

export interface DepsPublicacao {
  enviarExe: (caminho: string, arquivo: Blob) => Promise<ResultadoUpload>;
  /** sha256 do `.exe` que JÁ está no bucket (retomada após falha entre os dois uploads). */
  shaDoExePublicado: (versao: string) => Promise<string>;
  gravarManifest: (manifest: ManifestSayersync) => Promise<ResultadoUpload>;
  lerManifest: () => Promise<ManifestSayersync | null>;
  /** Só para testes; em produção, as chaves embutidas (CHAVES_PUBLICAS_SAYERSYNC). */
  chavesConfiaveis?: readonly string[];
}

export interface ResultadoPublicacao {
  manifest: ManifestSayersync;
  /** true quando o `.exe` já estava no bucket com o MESMO sha (retomada) e só o manifest foi gravado. */
  exeRetomado: boolean;
}

/**
 * Publica: valida → sobe o `.exe` (imutável) → SÓ ENTÃO grava o manifest → relê o manifest e exige
 * que seja o que foi gravado. Se o `.exe` já existe, só segue se o binário no ar tiver o MESMO sha
 * (retomada de uma publicação que caiu entre os dois passos); binário diferente nunca é sobrescrito.
 */
export async function publicarRelease(
  deps: DepsPublicacao,
  args: { versao: string; arquivo: Blob; sha256: string; manifestAssinado: unknown },
): Promise<ResultadoPublicacao> {
  // Assinatura conferida (formato + Ed25519) ANTES de subir qualquer coisa: sem ela, nenhuma loja instalaria.
  const manifest = conferirManifestAssinado(args.manifestAssinado, args.versao, args.sha256);
  await verificarAssinaturaManifest(manifest, deps.chavesConfiaveis);
  const atual = await deps.lerManifest();
  const erroVersao = validarVersao(args.versao, atual);
  if (erroVersao) throw new Error(erroVersao);

  let exeRetomado = false;
  const up = await deps.enviarExe(caminhoExe(args.versao), args.arquivo);
  if (!up.ok) {
    if (!up.jaExiste) throw new Error(`upload do .exe falhou: ${up.mensagem}`);
    const shaNoAr = await deps.shaDoExePublicado(args.versao);
    if (shaNoAr !== args.sha256) {
      throw new Error(
        `${nomeExe(args.versao)} já foi publicado com OUTRO binário. Binário publicado não é trocado — gere uma versão nova.`,
      );
    }
    exeRetomado = true;
  }

  const gm = await deps.gravarManifest(manifest);
  if (!gm.ok) throw new Error(`o .exe subiu, mas gravar o manifest falhou: ${gm.mensagem}. Tente de novo.`);

  const relido = await deps.lerManifest();
  if (
    !relido ||
    relido.version !== manifest.version ||
    relido.sha256 !== manifest.sha256 ||
    relido.url !== manifest.url ||
    relido.sig !== manifest.sig
  ) {
    throw new Error("o manifest foi gravado, mas a releitura não confere — confira antes de avisar a loja.");
  }
  return { manifest, exeRetomado };
}
