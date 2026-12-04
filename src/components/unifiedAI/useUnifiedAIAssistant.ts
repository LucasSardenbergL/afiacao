// Lógica do Assistente de Pedido IA (estado, gravação/transcrição, imagem, análise, sugestões).
// Extraída verbatim de src/components/UnifiedAIAssistant.tsx (god-component split).
import { useState, useRef, useCallback, useEffect } from 'react';
import { toast } from 'sonner';
import { decodeHtmlEntities } from '@/lib/utils';
import { invokeFunction } from '@/lib/invoke-function';
import { mensagemDeErro } from '@/lib/erro-mensagem';
import {
  type AIDescartado,
  type AIProduct,
  type AIService,
  type AISuggestion,
  type AICustomerMatch,
  type ImageAttachment,
  type RelatorioAdicaoIA,
  type UnifiedAIAssistantProps,
} from './types';
import { resumoRelatorio } from './helpers';
import { contarRelatorio } from '@/hooks/unifiedOrder/adicao-ia';
import { track } from '@/lib/analytics';
import { reduzirImagem } from './reduzirImagem';
import {
  type ItemPainelProduto,
  type ItemPainelServico,
  contarCorrecoes,
  editarQuantidade,
  grupoDaSugestao,
  itemDeSugestao,
  motivoBloqueio,
  paraAIProduct,
  paraAIService,
  produtoParaPainel,
  quantidadeEcoaProduto,
  servicoParaPainel,
  marcarContaAConferir,
  trocarProduto,
} from './correcao-painel';

export function useUnifiedAIAssistant({
  products,
  userTools,
  onItemsIdentified,
  onCustomerIdentified,
  customerUserId,
  tokenDaSelecao,
  catalogosCompletos,
  hasCustomerSelected = false,
  isLoading = false,
  precoNascimentoPorId,
  precoLoading = false,
  aoSensor,
}: UnifiedAIAssistantProps) {
  const [text, setText] = useState('');
  const [isRecording, setIsRecording] = useState(false);
  const [isTranscribing, setIsTranscribing] = useState(false);
  const [isAnalyzing, setIsAnalyzing] = useState(false);
  const [aiMessage, setAiMessage] = useState<string | null>(null);
  // PR 3.2: a lista é EDITÁVEL antes de ir ao carrinho (quantidade, SKU, remover).
  const [identifiedProducts, setIdentifiedProducts] = useState<ItemPainelProduto[]>([]);
  const [identifiedServices, setIdentifiedServices] = useState<ItemPainelServico[]>([]);
  // Chave estável por linha: o índice muda ao remover, e a linha editada não pode trocar de dono.
  const seqChaveRef = useRef(0);
  const novaChave = () => `ia${++seqChaveRef.current}`;
  const [suggestions, setSuggestions] = useState<AISuggestion[]>([]);
  const [identifiedCustomer, setIdentifiedCustomer] = useState<AICustomerMatch | null>(null);
  // PR 3.1: o que a edge descartou (com motivo) e o desfecho da última adição, por item.
  const [descartadosIA, setDescartadosIA] = useState<AIDescartado[]>([]);
  const [relatorio, setRelatorio] = useState<RelatorioAdicaoIA | null>(null);
  const [recordingDuration, setRecordingDuration] = useState(0);
  const [images, setImages] = useState<ImageAttachment[]>([]);

  const mediaRecorderRef = useRef<MediaRecorder | null>(null);
  const audioChunksRef = useRef<Blob[]>([]);
  const streamRef = useRef<MediaStream | null>(null);
  const timerRef = useRef<number | null>(null);
  const fileInputRef = useRef<HTMLInputElement>(null);
  const audioInputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    return () => {
      if (timerRef.current) clearInterval(timerRef.current);
      if (streamRef.current) streamRef.current.getTracks().forEach(t => t.stop());
    };
  }, []);

  // ─── Recording ───
  const startRecording = useCallback(async () => {
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
      });
      streamRef.current = stream;
      audioChunksRef.current = [];

      let mimeType = 'audio/webm';
      if (MediaRecorder.isTypeSupported('audio/webm;codecs=opus')) mimeType = 'audio/webm;codecs=opus';
      else if (MediaRecorder.isTypeSupported('audio/mp4')) mimeType = 'audio/mp4';
      else if (MediaRecorder.isTypeSupported('audio/ogg')) mimeType = 'audio/ogg';

      const mr = new MediaRecorder(stream, { mimeType });
      mediaRecorderRef.current = mr;

      mr.ondataavailable = (e) => { if (e.data.size > 0) audioChunksRef.current.push(e.data); };
      mr.onstop = async () => {
        stream.getTracks().forEach(t => t.stop());
        if (audioChunksRef.current.length > 0) {
          await transcribeAudio(new Blob(audioChunksRef.current, { type: mimeType }));
        }
      };
      mr.onerror = () => {
        toast.error('Erro na gravação');
        stopRecording();
      };

      mr.start(1000);
      setIsRecording(true);
      setRecordingDuration(0);
      timerRef.current = window.setInterval(() => setRecordingDuration(p => p + 1), 1000);
    } catch (err: unknown) {
      const msg = mensagemDeErro(err) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      const name = err instanceof Error ? err.name : '';
      if (name === 'NotAllowedError') {
        toast.error('Permissão negada', { description: 'Permita o acesso ao microfone.' });
      } else {
        toast.error('Erro ao gravar', { description: msg });
      }
    }
  }, []);

  const stopRecording = useCallback(() => {
    if (timerRef.current) { clearInterval(timerRef.current); timerRef.current = null; }
    if (mediaRecorderRef.current?.state !== 'inactive') mediaRecorderRef.current?.stop();
    setIsRecording(false);
  }, []);

  const transcribeAudio = async (blob: Blob) => {
    setIsTranscribing(true);
    try {
      let ext = 'webm';
      if (blob.type.includes('mp4')) ext = 'mp4';
      else if (blob.type.includes('ogg')) ext = 'ogg';
      else if (blob.type.includes('mpeg') || blob.type.includes('mp3')) ext = 'mp3';
      else if (blob.type.includes('wav')) ext = 'wav';
      else if (blob.type.includes('m4a') || blob.type.includes('x-m4a')) ext = 'm4a';

      const fd = new FormData();
      fd.append('audio', blob, `recording.${ext}`);

      const result = await invokeFunction<{ text?: string }>('elevenlabs-transcribe', fd);
      if (result.text) {
        setText(prev => prev + (prev ? ' ' : '') + result.text);
        toast.success('Transcrição concluída');
      } else {
        toast.error('Nenhum texto detectado');
      }
    } catch (e: unknown) {
      const msg = mensagemDeErro(e) ?? 'Erro sem mensagem — tente de novo ou avise a equipe.';
      toast.error('Erro na transcrição', { description: msg });
    } finally {
      setIsTranscribing(false);
    }
  };

  // ─── Audio file attachment ───
  const handleAudioFileSelect = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const files = e.target.files;
    if (!files || files.length === 0) return;

    for (let i = 0; i < files.length; i++) {
      const file = files[i];
      if (!file.type.startsWith('audio/')) {
        toast.error(`"${file.name}" não é um áudio`);
        continue;
      }
      if (file.size > 10 * 1024 * 1024) {
        toast.error(`"${file.name}" muito grande (máx 10MB)`);
        continue;
      }
      await transcribeAudio(file);
    }

    if (audioInputRef.current) audioInputRef.current.value = '';
  };

  // ─── Image ───
  const handleImageSelect = async (e: React.ChangeEvent<HTMLInputElement>) => {
    const input = e.target;
    // Copia antes de qualquer await: zerar o input esvazia o FileList vivo.
    const files = input.files ? Array.from(input.files) : [];
    if (files.length === 0) return;
    // O input da câmera é o único com `capture` (AIInputArea).
    const origem = input.hasAttribute('capture') ? 'camera' : 'galeria';

    // PR 3.4: conta local — `images` é o estado do render, não vê as fotos deste lote.
    let total = images.length;
    for (const file of files) {
      if (!file.type.startsWith('image/')) { toast.error('Selecione uma imagem'); continue; }
      if (total >= 5) { toast.error('Máximo de 5 fotos'); break; }

      // PR 3.4: reduz ANTES de recusar por tamanho; se não decodificar, segue a original.
      const r = await reduzirImagem(file);
      track('ia.foto_reducao', { motivo: r.motivo, bytes_antes: r.bytesAntes, bytes_depois: r.bytesDepois });
      if (r.blob.size > 5 * 1024 * 1024) {
        toast.error(`"${file.name}" muito grande (máx 5MB)`, {
          description: r.motivo === 'reduzida' ? 'Mesmo reduzida, a foto passou do limite.' : 'Não foi possível reduzir esta foto no aparelho.',
        });
        continue;
      }

      const blob = r.blob;
      const preview = URL.createObjectURL(blob);
      const b64 = await new Promise<string>((resolve) => {
        const reader = new FileReader();
        reader.onload = () => resolve((reader.result as string).split(',')[1]);
        reader.readAsDataURL(blob);
      });
      total++;
      setImages(prev => [...prev, { preview, base64: b64, origem, reduzida: r.motivo === 'reduzida' }]);
    }

    // Zera o input que disparou (câmera OU galeria), para a mesma foto poder ser escolhida de novo.
    input.value = '';
  };

  const removeImage = (idx: number) => {
    setImages(prev => prev.filter((_, i) => i !== idx));
  };

  const clearImages = () => {
    setImages([]);
    if (fileInputRef.current) fileInputRef.current.value = '';
  };

  // ─── Analyze ───
  const [aiFallbackActive, setAiFallbackActive] = useState(false);

  // PR 3.3: TOKEN por análise (lição dos PRs 8.1/8.2 — a resposta atrasada que mistura estado). Só a
  // análise VIGENTE aplica resultado; cancelar ou começar outra troca o token, e o que chegar depois
  // (resposta, erro ou o `finally`) não toca em nada. O AbortController corta o fetch — e, do outro
  // lado, a edge aborta a chamada ao LLM (`req.signal`), então o cancelamento também economiza token.
  const seqAnaliseRef = useRef(0);
  const analiseEmVooRef = useRef<{ id: number; controle: AbortController; inicio: number } | null>(null);
  // Desmontar com análise em voo: troca o token ANTES do abort, senão o catch do abort ainda é
  // "vigente" e sai como "Análise indisponível" + medição de erro (revisão do PR 3.3, P2).
  useEffect(() => () => {
    seqAnaliseRef.current += 1;
    analiseEmVooRef.current?.controle.abort();
  }, []);

  const cancelarAnalise = useCallback(() => {
    const voo = analiseEmVooRef.current;
    if (!voo) return;
    seqAnaliseRef.current += 1;
    analiseEmVooRef.current = null;
    voo.controle.abort();
    setIsAnalyzing(false);
    track('novo_pedido.ia_analise_cancelada', { duracao_ms: Date.now() - voo.inicio });
    toast.info('Análise cancelada', { description: 'O texto e as fotos continuam aqui — ajuste e analise de novo.' });
  }, []);

  // Trocar o cliente com análise em voo a CANCELA (revisão do Codex na Frente 3, P0): o token só
  // conhecia o número da análise, e a resposta pedida para A (ferramentas, histórico, conta) caía no
  // pedido de B. Selecionar o cliente que a própria IA achou acontece DEPOIS da resposta — sem voo, nada a fazer.
  // r2: vale também para o resultado JÁ NA TELA (não só o voo), e para a seleção que ainda não resolveu
  // o `customerUserId` (`hasCustomerSelected` muda antes). A ÚNICA troca que preserva o painel é a do
  // "Selecionar" do cliente que a própria IA achou (`confirmCustomer`), até o id dele resolver.
  const clienteDaTelaRef = useRef({ id: customerUserId, selecionado: hasCustomerSelected });
  // O cliente que o "Selecionar" da IA pôs na tela, até o id dele resolver. Só com \`user_id\` CONHECIDO
  // (revisão do Codex, r3/r4): sem ele não há como distinguir A de um B que chegue no mesmo instante
  // (pré-seleção em andamento, troca manual), e o painel é descartado como em qualquer troca.
  const selecaoPelaIARef = useRef<{ userId: string } | null>(null);
  // #4413 (P0-8): o resultado na tela vale para UMA seleção de cliente — a do token lido quando a análise
  // começou (ou a que o "Selecionar" da própria IA abriu). Com A e B ambos de id `null`, o par
  // (`hasCustomerSelected`, `customerUserId`) não muda e o efeito acima não dispara; o token muda no
  // INÍCIO de toda troca, e é ele que o "Adicionar" confere.
  const tokenDoResultadoRef = useRef<number>(tokenDaSelecao());
  // Qual análise está na tela: o "Selecionar" só adota o token para a análise em que foi clicado (uma
  // análise nova no meio da seleção não herda a autorização — Codex r1 do PR 2).
  const analiseRef = useRef(0);
  // Enquanto o "Selecionar" da IA resolve (busca do código no Omie + seleção), nada vai ao carrinho.
  const confirmandoClienteRef = useRef(false);
  useEffect(() => {
    const antes = clienteDaTelaRef.current;
    if (antes.id === customerUserId && antes.selecionado === hasCustomerSelected) return;
    clienteDaTelaRef.current = { id: customerUserId, selecionado: hasCustomerSelected };
    const marca = selecaoPelaIARef.current;
    if (marca && hasCustomerSelected) {
      if (!customerUserId) return;
      selecaoPelaIARef.current = null;
      if (marca.userId === customerUserId) return;
    }
    selecaoPelaIARef.current = null;
    const voo = analiseEmVooRef.current;
    if (voo) {
      seqAnaliseRef.current += 1;
      analiseEmVooRef.current = null;
      voo.controle.abort();
      setIsAnalyzing(false);
      track('novo_pedido.ia_analise_cancelada', { duracao_ms: Date.now() - voo.inicio, motivo: 'cliente_trocado' });
    }
    const tinhaResultado = identifiedProducts.length + identifiedServices.length + suggestions.length > 0;
    setIdentifiedProducts([]);
    setIdentifiedServices([]);
    setSuggestions([]);
    setIdentifiedCustomer(null);
    setDescartadosIA([]);
    // O comprovante da adição era do cliente anterior (r3).
    const tinhaRelatorio = relatorio !== null;
    setRelatorio(null);
    if (tinhaRelatorio && !voo && !tinhaResultado) setAiMessage(null);
    if (voo || tinhaResultado) {
      setAiMessage('O cliente mudou — a análise anterior foi descartada. Analise de novo para este cliente.');
      toast.info('Análise descartada', { description: 'O cliente mudou — o texto e as fotos continuam aqui.' });
    }
    // Dispara só na TROCA de cliente; as listas são lidas no instante da troca, não são gatilho.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [customerUserId, hasCustomerSelected]);

  const analyze = async () => {
    if (!text.trim() && images.length === 0) {
      toast.error('Digite, grave, anexe áudio ou tire uma foto');
      return;
    }
    if (isRecording) stopRecording();
    aoSensor?.('novo_pedido.ia_analise_pedida', {
      com_texto: !!text.trim(), imagens: images.length, cliente_na_tela: hasCustomerSelected,
      // PR 3.4: o ledger é o canal que o founder lê (PostHog bloqueado); props só contagens.
      imagens_camera: images.filter(i => i.origem === 'camera').length,
      imagens_reduzidas: images.filter(i => i.reduzida).length,
    });

    analiseEmVooRef.current?.controle.abort();
    tokenDoResultadoRef.current = tokenDaSelecao();
    analiseRef.current += 1;
    const id = ++seqAnaliseRef.current;
    const controle = new AbortController();
    const inicio = Date.now();
    analiseEmVooRef.current = { id, controle, inicio };
    const vigente = () => seqAnaliseRef.current === id;
    // Latência medida (PR 3.3): é o número que diz se a análise ficou mais rápida.
    const medir = (desfecho: 'itens' | 'vazio' | 'erro' | 'invalida') =>
      track('novo_pedido.ia_analise_concluida', {
        duracao_ms: Date.now() - inicio, desfecho, com_texto: !!text.trim(), imagens: images.length,
      });

    setIsAnalyzing(true);
    setAiMessage(null);
    setIdentifiedProducts([]);
    setIdentifiedServices([]);
    setSuggestions([]);
    setIdentifiedCustomer(null);
    setDescartadosIA([]);
    setRelatorio(null);
    setAiFallbackActive(false);

    try {
      const result = await invokeFunction<{
        products?: AIProduct[];
        services?: AIService[];
        suggestions?: AISuggestion[];
        customer?: AICustomerMatch | null;
        descartados?: AIDescartado[];
        message?: string;
      }>('analyze-unified-order', {
        // PR 3.3: SEM o catálogo. Até aqui iam os dois catálogos inteiros (~3,3 mil produtos) a cada
        // análise, e a edge usava só os 150 primeiros; agora ela lê e ranqueia o catálogo no servidor.
        text: text.trim() || undefined,
        imageBase64: images.length === 1 ? images[0].base64 : undefined,
        imagesBase64: images.length > 1 ? images.map(img => img.base64) : undefined,
        customerUserId: customerUserId || undefined,
        searchCustomer: !hasCustomerSelected,
        userTools: userTools.map(t => ({
          id: t.id, generated_name: t.generated_name, custom_name: t.custom_name,
          quantity: t.quantity, tool_categories: t.tool_categories,
        })),
      }, { signal: controle.signal });

      // Cancelada ou substituída enquanto voava: o que chegou não é desta análise.
      if (!vigente()) return;

      // Guard against null/undefined/non-object responses
      if (!result || typeof result !== 'object') {
        medir('invalida');
        console.error('[UnifiedOrder AI] Resposta inválida da análise:', result);
        setAiFallbackActive(true);
        setAiMessage('A análise inteligente está indisponível no momento. Você pode continuar montando o pedido manualmente.');
        return;
      }

      const prods = Array.isArray(result.products) ? result.products : [];
      const svcs = Array.isArray(result.services) ? result.services : [];
      const sugs = Array.isArray(result.suggestions) ? result.suggestions : [];
      const cust = result.customer || null;
      setDescartadosIA(Array.isArray(result.descartados) ? result.descartados : []);

      medir(prods.length > 0 || svcs.length > 0 || sugs.length > 0 || cust ? 'itens' : 'vazio');
      if (prods.length > 0 || svcs.length > 0 || sugs.length > 0 || cust) {
        setIdentifiedProducts(prods.map(p => produtoParaPainel(p, novaChave(), products)));
        setIdentifiedServices(svcs.map(sv => servicoParaPainel(sv, novaChave())));
        setSuggestions(sugs);
        setIdentifiedCustomer(cust);
        setAiMessage(result.message || `Encontrei ${prods.length} produto(s) e ${svcs.length} serviço(s).`);
      } else {
        setAiMessage(result.message || 'Não consegui identificar itens. Tente ser mais específico.');
      }
    } catch (e: unknown) {
      // O abort do Cancelar (ou a falha de uma análise já substituída) não é falha DESTA análise.
      if (!vigente()) return;
      medir('erro');
      console.error('[UnifiedOrder AI] Falha ao analisar pedido:', e);
      setAiFallbackActive(true);
      // A edge devolve motivo ACIONÁVEL no corpo (foto HEIC que precisa virar
      // JPEG, resposta truncada, créditos esgotados) e o invokeFunction o
      // propaga na mensagem do erro. Trocar isso pelo texto genérico escondia
      // do vendedor por que a foto dele não entrou na análise.
      const motivoDoServidor =
        e instanceof Error && e.name === 'EdgeFunctionError' &&
        !/non-2xx status code/i.test(e.message)
          ? e.message
          : null;
      setAiMessage(
        motivoDoServidor ??
        'A análise inteligente está indisponível no momento. Você pode continuar montando o pedido manualmente.',
      );
      toast.error(motivoDoServidor ? 'Análise não concluída' : 'Análise indisponível', {
        description:
          motivoDoServidor ?? 'Continue montando o pedido manualmente. Você pode tentar novamente depois.',
      });
    } finally {
      if (vigente()) {
        analiseEmVooRef.current = null;
        setIsAnalyzing(false);
      }
    }
  };

  // PR 3.1: o anúncio e o sensor contam o que ENTROU (o relatório por item que o carrinho devolve),
  // não o que foi pedido. Antes, "N item(ns) adicionado(s)" incluía o produto fora do catálogo e a
  // ferramenta já no pedido, que o carrinho pulava em silêncio.
  const anunciar = (
    rel: RelatorioAdicaoIA,
    via: 'confirmar' | 'sugestao',
    correcoes: ReturnType<typeof contarCorrecoes> = { qtd_editadas: 0, produtos_trocados: 0, revisados: 0 },
  ) => {
    const c = contarRelatorio(rel);
    // PR 3.2: as correções do painel vão no MESMO evento do ledger (props livres; evento novo
    // exigiria migration na allowlist) — é o que diz se o vendedor usa a correção.
    aoSensor?.('novo_pedido.ia_itens_adicionados', {
      n: c.entrou, via, aguardando_cor: c.cor, nao_entraram: c.descartado, qtd_inferida: c.inferidas,
      ...correcoes,
    });
    const resumo = resumoRelatorio(c);
    if (c.entrou === 0 && c.cor === 0) toast.error('Nenhum item entrou no pedido', { description: resumo });
    else if (c.descartado > 0 || c.inferidas > 0) toast.warning('Itens adicionados com ressalvas', { description: resumo });
    else toast.success('Itens adicionados!', { description: resumo });
    return c;
  };

  /** Itens que ainda não podem ir ao carrinho (sem produto ou sem quantidade). */
  const bloqueados = identifiedProducts.filter(p => motivoBloqueio(p)).length
    + identifiedServices.filter(sv => motivoBloqueio(sv)).length;

  // "Selecionar" da IA com o id ainda resolvendo: na tela pode já estar OUTRO cliente (pré-seleção em
  // andamento — r5). Nada vai ao carrinho até o id confirmar que é o cliente da análise.
  const aguardandoClienteDaIA = () => {
    if (selecaoPelaIARef.current && !customerUserId) {
      toast.info('Aguarde o cliente carregar', { description: 'Os itens entram assim que o cliente selecionado terminar de carregar.' });
      return true;
    }
    return false;
  };

  /** #4413 (P0-8): o cliente da tela não é mais o da análise? Descarta o painel e avisa. */
  const clienteDaAnaliseMudou = () => {
    if (confirmandoClienteRef.current) {
      toast.info('Aguarde o cliente carregar', { description: 'Os itens entram assim que o cliente selecionado terminar de carregar.' });
      return true;
    }
    if (tokenDaSelecao() === tokenDoResultadoRef.current) return false;
    const pendentes = identifiedProducts.length + identifiedServices.length + suggestions.length;
    if (pendentes > 0) aoSensor?.('novo_pedido.ia_itens_descartados', { n: pendentes, via: 'cliente_trocado' });
    setIdentifiedProducts([]);
    setIdentifiedServices([]);
    setSuggestions([]);
    setIdentifiedCustomer(null);
    setDescartadosIA([]);
    setRelatorio(null);
    setAiMessage('O cliente mudou — a análise anterior foi descartada. Analise de novo para este cliente.');
    toast.info('Análise descartada', { description: 'O cliente mudou — o texto e as fotos continuam aqui.' });
    return true;
  };

  const confirmItems = () => {
    if (clienteDaAnaliseMudou() || aguardandoClienteDaIA()) return;
    // Ausente ≠ 1: item sem quantidade (ou sem produto) não vai, e nada vai pela metade.
    if (bloqueados > 0) {
      toast.error('Há itens incompletos', { description: 'Informe a quantidade e o produto de cada item antes de adicionar.' });
      return;
    }
    const rel = onItemsIdentified({
      products: identifiedProducts.map(i => paraAIProduct(i, products)),
      services: identifiedServices.map(paraAIService),
    });
    const c = anunciar(rel, 'confirmar', contarCorrecoes(identifiedProducts, identifiedServices));
    setRelatorio(rel);
    // Nada entrou (ex.: carrinho travado no envio): os itens FICAM no painel para tentar de novo.
    if (c.entrou === 0 && c.cor === 0) return;
    // Saída que RECOMEÇA (lição dos PRs 8.1/8.2): o painel troca a análise pelo resultado da adição,
    // sem guardar a lista velha que já virou carrinho. As SUGESTÕES pendentes ficam (revisão do Codex,
    // r1 e r2): são o que ainda NÃO entrou — a outra embalagem, o item ambíguo —, e limpá-las tirava
    // do pedido, em silêncio, o que o vendedor ainda tinha de decidir.
    setText('');
    setAiMessage(suggestions.length > 0
      ? `Resultado: ${resumoRelatorio(c)}. Ainda há ${suggestions.length} sugestão(ões) para decidir.`
      : `Resultado: ${resumoRelatorio(c)}.`);
    setIdentifiedProducts([]);
    setIdentifiedServices([]);
    setDescartadosIA([]);
    setIdentifiedCustomer(null);
    clearImages();
  };

  const confirmCustomer = () => {
    // O vendedor trocou de cliente depois da análise (o token mudou): o "Selecionar" do cliente da análise não
    // vale mais — selecioná-lo agora levaria o carrinho montado para o outro (Codex r4 do PR 2).
    if (clienteDaAnaliseMudou()) return;
    if (identifiedCustomer && onCustomerIdentified) {
      // Esta troca é a ÚNICA que preserva o painel (o efeito da troca de cliente lê esta marca).
      if (identifiedCustomer.user_id && identifiedCustomer.user_id !== customerUserId) {
        selecaoPelaIARef.current = { userId: identifiedCustomer.user_id };
      }
      // O resultado passa a valer para a seleção que ESTE clique abriu. Se outra começou depois, o token da
      // tela já é maior (só cresce) e o próximo Adicionar descarta. Sem token devolvido, nada é adotado.
      confirmandoClienteRef.current = true;
      const analiseDoClique = analiseRef.current;
      Promise.resolve(onCustomerIdentified(identifiedCustomer))
        .then((token) => {
          if (typeof token === 'number' && analiseRef.current === analiseDoClique) tokenDoResultadoRef.current = token;
        })
        .catch(() => { /* a seleção falhou: o token não é adotado, e o próximo Adicionar descarta */ })
        .finally(() => { confirmandoClienteRef.current = false; });
      setIdentifiedCustomer(null);
      toast.success('Cliente selecionado!', { description: decodeHtmlEntities(identifiedCustomer.nome_fantasia || identifiedCustomer.razao_social) });
      // Note: we intentionally do NOT clear identifiedProducts/suggestions
      // so the user can add them after customer is set
    }
  };

  const acceptSuggestion = (suggestion: AISuggestion) => {
    if (clienteDaAnaliseMudou() || aguardandoClienteDaIA()) return;
    let rel: RelatorioAdicaoIA | null = null;
    if (suggestion.type === 'product' && suggestion.product_id && products.some(p => p.id === suggestion.product_id)) {
      const prod: AIProduct = {
        product_id: suggestion.product_id,
        codigo: suggestion.codigo || '',
        descricao: suggestion.descricao,
        quantity: suggestion.quantity || 1,
        // O selo confere o produto do catálogo ATUAL (o que o cartão mostra) — Codex r4 do PR 3.
        quantidade_inferida: suggestion.quantity
          ? (suggestion.quantidade_inferida
            || quantidadeEcoaProduto(suggestion.quantity, products.find(p => p.id === suggestion.product_id)))
          : true,
        ...(suggestion.notes ? { notes: suggestion.notes } : {}),
        // A conta é a do produto do catálogo (onde o item nasce), não a declarada pela IA.
        account: (products.find(p => p.id === suggestion.product_id)?.account || suggestion.account || 'oben') as 'oben' | 'colacor',
      };
      rel = onItemsIdentified({ products: [prod], services: [] });
    } else if (suggestion.type === 'product') {
      // #4413 (P0-4): sugestão SEM produto do catálogo não é adicionada por texto — o "primeiro que casa"
      // pela descrição/código desfazia o filtro de embalagem da edge. Vai para a lista editável com a
      // busca pré-preenchida, e só entra depois que o vendedor escolher o SKU.
      revisarSugestao(suggestion);
      return;
    } else if (suggestion.type === 'service' && suggestion.userToolId && suggestion.omie_codigo_servico) {
      const svc: AIService = {
        userToolId: suggestion.userToolId,
        omie_codigo_servico: suggestion.omie_codigo_servico,
        servico_descricao: suggestion.servico_descricao || suggestion.descricao,
        quantity: suggestion.quantity || 1,
        quantidade_inferida: suggestion.quantity ? suggestion.quantidade_inferida : true,
      };
      rel = onItemsIdentified({ products: [], services: [svc] });
    }
    if (!rel) return;
    const c = anunciar(rel, 'sugestao');
    setRelatorio(rel);
    // A sugestão só sai da lista quando entrou (ou foi para a cor) — a que não entrou continua lá. Sai
    // com as alternativas do MESMO grupo: escolhida a LT, a L5 não é mais pendência (Codex r2 do PR 3).
    if (c.entrou > 0 || c.cor > 0) {
      setSuggestions(prev => {
        const doGrupo = new Set(grupoDaSugestao(prev, suggestion));
        return prev.filter(s => s !== suggestion && !doGrupo.has(s));
      });
    }
  };

  const clearSuggestions = () => {
    const pendentes = identifiedProducts.length + identifiedServices.length + suggestions.length;
    if (pendentes > 0) aoSensor?.('novo_pedido.ia_itens_descartados', { n: pendentes, via: 'limpar' });
    setAiMessage(null);
    setIdentifiedProducts([]);
    setIdentifiedServices([]);
    setSuggestions([]);
    setIdentifiedCustomer(null);
    setDescartadosIA([]);
    setRelatorio(null);
  };

  const removeIdentifiedProduct = (idx: number) => {
    aoSensor?.('novo_pedido.ia_itens_descartados', { n: 1, via: 'remover' });
    setIdentifiedProducts(prev => prev.filter((_, i) => i !== idx));
  };

  // ─── PR 3.2: correção no painel ───
  const editarQuantidadeProduto = (idx: number, texto: string) => {
    const item = identifiedProducts[idx];
    if (!item) return;
    if (!item.quantidadeEditada) track('novo_pedido.ia_quantidade_editada', { tipo: 'produto' });
    // #4413 (P0-2): a conta foi escolhida para a quantidade antiga — com a nova, o vendedor confirma.
    setIdentifiedProducts(prev => prev.map((p, i) => (i === idx
      ? marcarContaAConferir({ ...editarQuantidade(p, texto), contaConfirmada: false, precosDaEscolha: undefined }, products, catalogosCompletos)
      : p)));
  };

  // O catálogo muda (o par da outra conta chega depois da edição): reconfere a conta de toda linha editada
  // que o vendedor ainda não confirmou (Codex r1 do PR 2). A linha que espera a outra conta está nesse grupo:
  // trocar o SKU sem ver a outra conta não confirma (Codex r2/r4 do PR 2).
  useEffect(() => {
    const reconferir = (p: ItemPainelProduto) => !!p.quantidadeEditada && !p.contaConfirmada;
    setIdentifiedProducts(prev => (prev.some(reconferir)
      ? prev.map(p => (reconferir(p) ? marcarContaAConferir(p, products, catalogosCompletos) : p))
      : prev));
  }, [products, catalogosCompletos]);

  // Os preços que o vendedor viu ao escolher a conta mudaram (Codex r5 do PR 2): a escolha não vale mais.
  useEffect(() => {
    const mudou = (p: ItemPainelProduto) => !!p.precosDaEscolha
      && Object.entries(p.precosDaEscolha).some(([id, preco]) => precoNascimentoPorId(id) !== preco);
    setIdentifiedProducts(prev => (prev.some(mudou)
      ? prev.map(p => (mudou(p)
        ? marcarContaAConferir({ ...p, contaConfirmada: false, precosDaEscolha: undefined }, products, catalogosCompletos)
        : p))
      : prev));
  }, [precoNascimentoPorId, products, catalogosCompletos]);

  const editarQuantidadeServico = (idx: number, texto: string) => {
    const item = identifiedServices[idx];
    if (!item) return;
    if (!item.quantidadeEditada) track('novo_pedido.ia_quantidade_editada', { tipo: 'servico' });
    setIdentifiedServices(prev => prev.map((sv, i) => (i === idx ? editarQuantidade(sv, texto) : sv)));
  };

  const trocarProdutoIdentificado = (idx: number, productId: string, origem: 'candidato' | 'busca' | 'conta') => {
    // Só troca para um produto do catálogo da tela: o painel não inventa SKU.
    const prod = products.find(p => p.id === productId);
    if (!prod || !identifiedProducts[idx]) return;
    track('novo_pedido.ia_produto_trocado', { origem });
    setIdentifiedProducts(prev => prev.map((p, i) => {
      if (i !== idx) return p;
      const trocado = trocarProduto(p, prod);
      if (!p.quantidadeEditada) return trocado;
      // Quantidade editada e SKU escolhido sem a outra conta à vista: a escolha não confirma a conta — espera o
      // catálogo e pergunta, mesmo que a edição tenha vindo ANTES de haver SKU (Codex r3 do PR 2), e segue
      // reconferida a cada mudança do catálogo até o vendedor escolher entre as duas (Codex r4 do PR 2).
      if (!catalogosCompletos) return { ...trocado, aguardandoCatalogo: true, contaConfirmada: false };
      // Sem os preços firmes a escolha não é informada — inclusive pela busca (Codex r5 do PR 2): pergunta.
      if (precoLoading) return marcarContaAConferir({ ...trocado, contaConfirmada: false }, products, true);
      const par = marcarContaAConferir(trocado, products, true).contasAConferir ?? [];
      // Sem par agora, não há conta a confirmar: a linha segue reconferida — o par pode chegar numa atualização
      // do catálogo antes do "Adicionar" (Codex r6 do PR 2).
      return par.length > 0
        ? { ...trocado, precosDaEscolha: Object.fromEntries(par.map(id => [id, precoNascimentoPorId(id)])) }
        : { ...trocado, contaConfirmada: false };
    }));
  };

  const removeIdentifiedService = (idx: number) => {
    aoSensor?.('novo_pedido.ia_itens_descartados', { n: 1, via: 'remover_servico' });
    setIdentifiedServices(prev => prev.filter((_, i) => i !== idx));
  };

  /** A sugestão (ou um candidato do ambíguo) entra na lista editável; os irmãos do grupo saem. */
  const revisarSugestao = (suggestion: AISuggestion) => {
    if (suggestion.type !== 'product') return;
    const grupo = grupoDaSugestao(suggestions, suggestion);
    track('novo_pedido.ia_sugestao_revisada', { candidatos: grupo.length });
    setIdentifiedProducts(prev => [...prev, itemDeSugestao(suggestion, grupo, products, novaChave())]);
    // Só sai das sugestões o que virou o item (ela mesma) ou um candidato dele (no catálogo carregado). O irmão
    // fora do catálogo não vira candidato — tirá-lo sumia com o pedido em silêncio (Codex r3 do PR 2).
    const absorvidas = grupo.filter(s => s === suggestion || (!!s.product_id && products.some(p => p.id === s.product_id)));
    setSuggestions(prev => prev.filter(s => !absorvidas.includes(s)));
  };

  const isProcessing = isRecording || isTranscribing || isAnalyzing || isLoading;

  return {
    // refs (file inputs)
    fileInputRef,
    audioInputRef,
    // input state
    text,
    setText,
    images,
    removeImage,
    // status
    isRecording,
    isTranscribing,
    isAnalyzing,
    isProcessing,
    recordingDuration,
    // recording / input handlers
    startRecording,
    stopRecording,
    handleAudioFileSelect,
    handleImageSelect,
    analyze,
    cancelarAnalise,
    // results
    aiMessage,
    aiFallbackActive,
    identifiedProducts,
    identifiedServices,
    suggestions,
    identifiedCustomer,
    descartadosIA,
    relatorio,
    // result handlers
    confirmItems,
    confirmCustomer,
    acceptSuggestion,
    clearSuggestions,
    removeIdentifiedProduct,
    // PR 3.2
    bloqueados,
    editarQuantidadeProduto,
    editarQuantidadeServico,
    trocarProdutoIdentificado,
    removeIdentifiedService,
    revisarSugestao,
  };
}
