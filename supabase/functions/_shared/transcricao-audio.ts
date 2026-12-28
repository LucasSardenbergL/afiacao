// transcricao-audio.ts — a ÚNICA chamada de transcrição de áudio à ElevenLabs. Quem usa: a
// `elevenlabs-transcribe` (ditado por voz do app) e, na F1.6, o agente de pedido por WhatsApp (spec §6.1).
//
// A chamada é PAGA e este módulo não consome cota nem confere credencial: isso é de quem chama, ANTES. O gate
// `ia-paga-sem-cota-gate` reconhece a edge de IA paga pelo texto `transcreverAudio(` no `index.ts` dela;
// renomear a função exige mexer lá.
//
// Nunca lança: rede, prazo estourado e resposta ilegível viram `falha`. Nada é registrado em log aqui.

import { mensagemDeErro } from "./erro-mensagem.ts";

const URL_TRANSCRICAO = "https://api.elevenlabs.io/v1/speech-to-text";
const MODELO = "scribe_v2";
const IDIOMA = "por";

/** O que a ElevenLabs devolveu além do texto. Chave ausente = ela não mandou. */
interface Extras {
  /** Palavras com tempo, como vieram. Só a edge do ditado usa. */
  words?: unknown;
  /** `transcription_id`: o que a ElevenLabs exige para apagar a transcrição guardada lá. Hoje ninguém apaga. */
  transcricaoId?: string;
}

export type ResultadoTranscricao =
  | ({ ok: true; texto: string } & Extras)
  /** Respondeu, mas sem fala. `texto` é o cru (pode ser só espaços). */
  | ({ ok: false; falha: "vazio"; texto: string } & Extras)
  /**
   * `recusado` = 4xx (inclusive 429); `transporte` = 5xx, rede, prazo ou resposta ilegível. `status` só vem
   * quando houve resposta HTTP de erro lida por inteiro. `detalhe` vem sem a chave, mas traz o que a ElevenLabs
   * escreveu: existe para o log que a edge do ditado já fazia. O agente NÃO deve registrá-lo nem gravá-lo
   * (docs/lgpd/agente-pedido-whatsapp.md §7); para ele bastam `falha` e `status`.
   */
  | { ok: false; falha: "transporte" | "recusado"; detalhe: string; status?: number };

export async function transcreverAudio(
  /** `nome` ausente → `audio`: o agente manda só bytes e tipo (docs/lgpd/agente-pedido-whatsapp.md §3.1). */
  audio: { bytes: Uint8Array; mime: string; nome?: string },
  deps: { buscar: typeof fetch; chave: string; sinal: AbortSignal },
): Promise<ResultadoTranscricao> {
  const { buscar, chave, sinal } = deps;
  // Limpa também a chave APARADA: o cabeçalho sai sem espaço nem quebra nas pontas, e é essa que voltaria no eco.
  const semChave = (texto: string) =>
    [chave, chave.trim()].filter(Boolean).reduce((t, c) => t.replaceAll(c, "[chave]"), texto);

  try {
    const formulario = new FormData();
    formulario.append(
      "file",
      new File([audio.bytes as BlobPart], audio.nome ?? "audio", { type: audio.mime }),
    );
    formulario.append("model_id", MODELO);
    formulario.append("language_code", IDIOMA);

    const resposta = await buscar(URL_TRANSCRICAO, {
      method: "POST",
      headers: { "xi-api-key": chave },
      body: formulario,
      signal: sinal,
    });

    if (!resposta.ok) {
      const detalhe = semChave(await resposta.text());
      const falha = resposta.status >= 400 && resposta.status < 500 ? "recusado" : "transporte";
      return { ok: false, falha, detalhe, status: resposta.status };
    }

    const corpo = await resposta.json();
    const texto: unknown = corpo.text || "";
    if (typeof texto !== "string") throw new TypeError("resposta com `text` que não é texto");
    const extras: Extras = {
      ...(corpo.words ? { words: corpo.words } : {}),
      ...(corpo.transcription_id && typeof corpo.transcription_id === "string" ? { transcricaoId: corpo.transcription_id } : {}),
    };
    if (!texto.trim()) return { ok: false, falha: "vazio", texto, ...extras };
    return { ok: true, texto, ...extras };
  } catch (erro) {
    const tipo = erro instanceof Error ? `${erro.name}: ` : "";
    const mensagem = mensagemDeErro(erro) ?? "falha sem mensagem na transcrição";
    return { ok: false, falha: "transporte", detalhe: semChave(tipo + mensagem) };
  }
}
