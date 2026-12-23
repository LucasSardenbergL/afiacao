import { toast } from "sonner";
import { supabase } from "@/integrations/supabase/client";
import { mensagemDeErro } from "@/lib/erro-mensagem";

/** Validade do link do arquivo original (promoção/aumento). Curta de propósito: o link é
 *  portador — quem o tiver lê o arquivo sem login —, então ele nasce no clique e morre logo. */
export const VALIDADE_LINK_ARQUIVO_S = 60;

/**
 * Abre um arquivo de bucket privado numa aba nova, assinando o link NA HORA do clique.
 *
 * A aba é aberta de forma SÍNCRONA (dentro do gesto do usuário) e só depois recebe a URL:
 * `window.open` chamado após um `await` perde o gesto e o Safari barra como pop-up.
 * Falhou a assinatura → a aba em branco é fechada e o erro aparece em toast.
 *
 * Devolve `true` só quando a aba recebeu a URL assinada.
 */
export async function abrirArquivoAssinado({
  bucket,
  path,
  validadeS = VALIDADE_LINK_ARQUIVO_S,
}: {
  bucket: string;
  path: string | null | undefined;
  validadeS?: number;
}): Promise<boolean> {
  if (!path) return false;

  // Sem "noopener" no 3º argumento: com ele o window.open devolve null e não dá para
  // definir a URL depois. O vínculo com esta página é cortado zerando `opener` à mão.
  const aba = window.open("", "_blank");
  if (!aba) {
    toast.error("O navegador bloqueou a nova aba. Libere pop-ups deste site e tente de novo.");
    return false;
  }
  try {
    aba.opener = null;
  } catch {
    // alguns navegadores não deixam escrever `opener`; a aba ainda é nossa (about:blank)
  }

  try {
    const { data, error } = await supabase.storage.from(bucket).createSignedUrl(path, validadeS);
    if (error) throw new Error(error.message);
    if (!data?.signedUrl) throw new Error("o link não foi gerado");
    aba.location.href = data.signedUrl;
    return true;
  } catch (e) {
    aba.close();
    const motivo = mensagemDeErro(e) ?? "erro inesperado ao gerar o link";
    toast.error(`Não consegui abrir o arquivo: ${motivo}`);
    return false;
  }
}
