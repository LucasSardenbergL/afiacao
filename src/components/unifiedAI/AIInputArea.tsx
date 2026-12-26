// Área de entrada do Assistente de Pedido IA (texto/voz/foto/áudio).
// Extraída verbatim de src/components/UnifiedAIAssistant.tsx (god-component split).
import { useRef } from 'react';
import { Mic, Loader2, Sparkles, X, Square, Camera, Plus, Paperclip, ImageIcon } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { cn } from '@/lib/utils';
import { track } from '@/lib/analytics';
import { type ImageAttachment } from './types';
import { formatDuration } from './helpers';

interface AIInputAreaProps {
  fileInputRef: React.RefObject<HTMLInputElement>;
  audioInputRef: React.RefObject<HTMLInputElement>;
  onImageSelect: (e: React.ChangeEvent<HTMLInputElement>) => void;
  onAudioFileSelect: (e: React.ChangeEvent<HTMLInputElement>) => void;
  images: ImageAttachment[];
  onRemoveImage: (idx: number) => void;
  text: string;
  onTextChange: (value: string) => void;
  isRecording: boolean;
  isTranscribing: boolean;
  isAnalyzing: boolean;
  isLoading: boolean;
  isProcessing: boolean;
  recordingDuration: number;
  onStartRecording: () => void;
  onStopRecording: () => void;
  onAnalyze: () => void;
  /** PR 3.3: interrompe a análise em voo — a resposta que chegar depois não aplica nada. */
  onCancelAnalysis: () => void;
  hasCustomerSelected: boolean;
}

export function AIInputArea({
  fileInputRef,
  audioInputRef,
  onImageSelect,
  onAudioFileSelect,
  images,
  onRemoveImage,
  text,
  onTextChange,
  isRecording,
  isTranscribing,
  isAnalyzing,
  isLoading,
  isProcessing,
  recordingDuration,
  onStartRecording,
  onStopRecording,
  onAnalyze,
  onCancelAnalysis,
  hasCustomerSelected,
}: AIInputAreaProps) {
  const temConteudo = text.trim().length > 0 || images.length > 0;
  const podeAnalisar = temConteudo && !isProcessing;
  // PR 3.4: câmera e galeria em inputs separados — em alguns aparelhos o `capture`
  // abre só a câmera e impede escolher da galeria. `fileInputRef` segue sendo a galeria.
  const cameraInputRef = useRef<HTMLInputElement>(null);
  const aoEscolherFoto = (origem: 'camera' | 'galeria') => (e: React.ChangeEvent<HTMLInputElement>) => {
    if (e.target.files && e.target.files.length > 0) track('ia.foto_origem', { origem });
    onImageSelect(e);
  };

  return (
    <>
      <input ref={cameraInputRef} type="file" accept="image/*" capture="environment" onChange={aoEscolherFoto('camera')} className="hidden" data-testid="ia-foto-camera" />
      <input ref={fileInputRef} type="file" accept="image/*" multiple onChange={aoEscolherFoto('galeria')} className="hidden" data-testid="ia-foto-galeria" />
      <input ref={audioInputRef} type="file" accept="audio/*" multiple onChange={onAudioFileSelect} className="hidden" />

      <div className="flex flex-wrap items-center gap-x-2 gap-y-0.5">
        <Sparkles className="w-4 h-4 text-primary" aria-hidden />
        <span className="font-semibold text-sm">Assistente de pedido</span>
        <span className="text-xs text-muted-foreground">
          {hasCustomerSelected ? 'itens por voz, texto, foto ou áudio' : 'cliente e itens de uma vez — voz, texto, foto ou áudio'}
        </span>
      </div>

      {/* Image previews */}
      {images.length > 0 && (
        <div className="flex gap-2 flex-wrap">
          {images.map((img, idx) => (
            <div key={idx} className="relative rounded-lg overflow-hidden bg-muted w-20 h-20">
              <img src={img.preview} alt={`Foto ${idx + 1}`} className="w-full h-full object-cover" />
              <button type="button" aria-label={`Remover foto ${idx + 1}`} onClick={() => onRemoveImage(idx)} className="absolute top-0.5 right-0.5 w-5 h-5 rounded-full bg-background/80 backdrop-blur flex items-center justify-center hover:bg-background">
                <X className="w-3 h-3" aria-hidden />
              </button>
            </div>
          ))}
          {images.length < 5 && (
            <button
              type="button"
              aria-label="Adicionar outra foto"
              onClick={() => fileInputRef.current?.click()}
              className="w-20 h-20 rounded-lg border-2 border-dashed border-muted-foreground/30 flex items-center justify-center text-muted-foreground hover:border-primary hover:text-primary transition-colors"
            >
              <Plus className="w-5 h-5" aria-hidden />
            </button>
          )}
        </div>
      )}

      {/* Input area */}
      <div className="relative">
        <textarea
          value={text}
          onChange={e => onTextChange(e.target.value)}
          onKeyDown={e => {
            // ⌘/Ctrl+Enter analisa sem tirar a mão do teclado (Enter puro segue quebrando linha).
            if (e.key === 'Enter' && (e.metaKey || e.ctrlKey) && podeAnalisar) { e.preventDefault(); onAnalyze(); }
          }}
          data-atalho="assistente-pedido"
          aria-label={hasCustomerSelected ? 'Descreva os itens do pedido' : 'Descreva o cliente e os itens do pedido'}
          placeholder={hasCustomerSelected
            ? "Ex: 10 discos de corte 7 pol., afiar as serras circulares"
            : "Ex: Metalúrgica São Paulo, Curitiba — 10 discos de corte 7 pol."
          }
          className={cn(
            "w-full min-h-[64px] p-3 sm:pr-40 [@media(pointer:coarse)]:pr-3 rounded-lg border bg-background text-sm resize-none",
            "focus:outline-none focus:ring-2 focus:ring-ring",
            isRecording && "border-primary ring-2 ring-primary/20"
          )}
          disabled={isAnalyzing || isLoading || isTranscribing}
        />
        {/* Tela estreita ou toque: botões ABAIXO do campo. No toque eles têm 44px cada (206px os quatro)
            e, dentro do campo, cobriam o texto digitado. Só mouse em tela larga os mantém dentro. */}
        <div data-testid="ia-botoes-entrada" className="mt-2 flex justify-end gap-1.5 sm:absolute sm:right-3 sm:top-3 sm:mt-0 [@media(pointer:coarse)]:static [@media(pointer:coarse)]:mt-2">
          {/* Audio file button */}
          <button
            type="button"
            onClick={() => audioInputRef.current?.click()}
            disabled={isProcessing}
            className="p-2 rounded-full bg-muted text-muted-foreground hover:bg-primary/10 hover:text-primary transition-all disabled:opacity-50 disabled:pointer-events-none [@media(pointer:coarse)]:p-3"
            title="Anexar áudio"
            aria-label="Anexar arquivo de áudio"
          >
            <Paperclip className="w-4 h-4" aria-hidden />
          </button>
          {/* Camera button */}
          <button
            type="button"
            onClick={() => cameraInputRef.current?.click()}
            disabled={isProcessing}
            className="p-2 rounded-full bg-muted text-muted-foreground hover:bg-primary/10 hover:text-primary transition-all disabled:opacity-50 disabled:pointer-events-none [@media(pointer:coarse)]:p-3"
            title="Tirar foto"
            aria-label="Tirar foto"
          >
            <Camera className="w-4 h-4" aria-hidden />
          </button>
          {/* Gallery button */}
          <button
            type="button"
            onClick={() => fileInputRef.current?.click()}
            disabled={isProcessing}
            className="p-2 rounded-full bg-muted text-muted-foreground hover:bg-primary/10 hover:text-primary transition-all disabled:opacity-50 disabled:pointer-events-none [@media(pointer:coarse)]:p-3"
            title="Foto da galeria"
            aria-label="Escolher foto da galeria"
          >
            <ImageIcon className="w-4 h-4" aria-hidden />
          </button>
          {/* Mic button */}
          <button
            type="button"
            onClick={() => isRecording ? onStopRecording() : onStartRecording()}
            disabled={isAnalyzing || isLoading || isTranscribing}
            className={cn(
              "p-2 rounded-full transition-all disabled:opacity-50 disabled:pointer-events-none [@media(pointer:coarse)]:p-3",
              isRecording
                ? "bg-destructive text-destructive-foreground animate-pulse"
                : "bg-muted text-muted-foreground hover:bg-primary/10 hover:text-primary"
            )}
            title={isRecording ? 'Parar gravação' : 'Gravar áudio'}
            aria-label={isRecording ? 'Parar gravação' : 'Gravar áudio'}
            aria-pressed={isRecording}
          >
            {isRecording ? <Square className="w-4 h-4" aria-hidden /> : <Mic className="w-4 h-4" aria-hidden />}
          </button>
        </div>
      </div>

      {/* Recording */}
      {isRecording && (
        <div role="status" className="flex items-center gap-2 text-destructive text-sm">
          <div aria-hidden className="w-2 h-2 rounded-full bg-destructive animate-pulse" />
          <span>Gravando... {formatDuration(recordingDuration)}</span>
        </div>
      )}

      {isTranscribing && (
        <div role="status" className="flex items-center gap-2 text-primary text-sm">
          <Loader2 className="w-4 h-4 animate-spin" aria-hidden />
          <span>Transcrevendo áudio...</span>
        </div>
      )}

      {/* Analyze button */}
      {/* Vazio: botão secundário (contorno) — o primário cinza-desabilitado parecia a ação da página. */}
      {/* PR 3.3: com análise em voo, o vendedor pode desistir — o Cancelar fica ao lado do progresso. */}
      {isAnalyzing ? (
        <div className="flex gap-2">
          <Button disabled variant="default" className="flex-1" aria-live="polite">
            <Loader2 className="w-4 h-4 mr-2 animate-spin" aria-hidden />Analisando…
          </Button>
          <Button type="button" variant="outline" onClick={onCancelAnalysis} aria-label="Cancelar análise">
            <X className="w-4 h-4 mr-1" aria-hidden />Cancelar
          </Button>
        </div>
      ) : (
        <Button
          onClick={onAnalyze}
          disabled={!podeAnalisar}
          variant={temConteudo ? 'default' : 'outline'}
          className="w-full"
        >
          <Sparkles className="w-4 h-4 mr-2" aria-hidden />
          {hasCustomerSelected ? 'Identificar itens' : 'Identificar cliente e itens'}
          {temConteudo && <kbd className="ml-2 hidden sm:inline text-[10px] opacity-70 font-sans" aria-hidden>⌘↵</kbd>}
        </Button>
      )}
    </>
  );
}
