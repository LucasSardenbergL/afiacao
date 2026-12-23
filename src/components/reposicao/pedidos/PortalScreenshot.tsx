import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { supabase } from '@/integrations/supabase/client';
import {
  BUCKET_PORTAL_SCREENSHOTS,
  VALIDADE_LINK_SCREENSHOT_S,
  extrairPathScreenshotPortal,
  hostDe,
} from '@/lib/reposicao/portalScreenshot';

// Renova antes de vencer: com o drawer aberto, o link da tela nunca está morto.
const RENOVAR_MS = (VALIDADE_LINK_SCREENSHOT_S - 60) * 1000;

/**
 * Captura de tela do envio ao portal. `valor` é `portal_screenshot_url`: PATH do objeto (formato novo)
 * ou a URL assinada de 30 dias (legado). Nos dois casos só o PATH é aproveitado e o link é assinado
 * AGORA, com prazo curto, sob a sessão de quem abriu — a URL legada nunca vai para o DOM.
 * Valor irreconhecível, assinatura recusada ou imagem que não carrega → "Captura indisponível".
 */
export function PortalScreenshot({ valor, ativo }: { valor: string | null; ativo: boolean }) {
  // Host do NOSSO projeto: URL legada de qualquer outro host não é reconhecida.
  const hostDoProjeto = hostDe(import.meta.env.VITE_SUPABASE_URL as string | undefined);
  const path = extrairPathScreenshotPortal(valor, hostDoProjeto);
  const [imagemFalhou, setImagemFalhou] = useState<string | null>(null);

  const { data: url, isLoading, isError } = useQuery({
    queryKey: ['portal-screenshot', path],
    enabled: ativo && !!path,
    staleTime: RENOVAR_MS,
    gcTime: RENOVAR_MS,
    refetchInterval: RENOVAR_MS,
    retry: 1,
    queryFn: async () => {
      const { data, error } = await supabase.storage
        .from(BUCKET_PORTAL_SCREENSHOTS)
        .createSignedUrl(path as string, VALIDADE_LINK_SCREENSHOT_S);
      if (error) throw new Error(error.message);
      if (!data?.signedUrl) throw new Error('link não gerado');
      return data.signedUrl;
    },
  });

  if (!valor) return null;
  const indisponivel = !path || isError || (!!url && imagemFalhou === url);

  return (
    <div data-testid="portal-screenshot">
      <div className="text-muted-foreground text-xs mb-1">Screenshot do portal</div>
      {indisponivel ? (
        <p role="status" className="text-sm text-muted-foreground">Captura indisponível.</p>
      ) : isLoading || !url ? (
        <p role="status" className="text-sm text-muted-foreground">Carregando captura…</p>
      ) : (
        <a href={url} target="_blank" rel="noopener noreferrer" aria-label="Abrir a captura do portal em nova aba">
          <img
            src={url}
            alt="Confirmação do portal"
            className="rounded border max-h-72 w-auto"
            onError={() => setImagemFalhou(url)}
          />
        </a>
      )}
    </div>
  );
}
