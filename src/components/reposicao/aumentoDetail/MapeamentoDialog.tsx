import { useState, useEffect, useMemo, useRef } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { toast } from "sonner";
import { Loader2, Trash2, Search as SearchIcon } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Checkbox } from "@/components/ui/checkbox";
import {
  Dialog,
  DialogContent,
  DialogFooter,
  DialogHeader,
  DialogTitle,
  DialogDescription,
} from "@/components/ui/dialog";
import { Item } from "./types";
import { SkuPickerDialog } from "./SkuPickerDialog";
import { fetchAllPages } from "@/lib/postgrest";
import { estadoDeLeitura, naoConsegui } from "@/lib/leitura/estado-de-leitura";
import { AvisoLeituraFalhou } from "@/components/leitura/AvisoLeituraFalhou";
import {
  type FamiliaSelecionada,
  montarLinhasMapeamento,
  salvarMapeamentoAumento,
} from "./salvar-mapeamento";


export function MapeamentoDialog({
  open,
  onOpenChange,
  item,
  onSaved,
}: {
  open: boolean;
  onOpenChange: (o: boolean) => void;
  item: Item;
  onSaved: () => void;
}) {
  const [busca, setBusca] = useState("");
  const [selecionadas, setSelecionadas] = useState<FamiliaSelecionada[]>([]);
  const [skuPickerFor, setSkuPickerFor] = useState<string | null>(null);
  const [salvando, setSalvando] = useState(false);
  // A seleção só é hidratada UMA vez por abertura, e só com a leitura FRESCA do mapeamento em mãos.
  // Sem isto: (a) leitura falhando/pendente abria o diálogo vazio e o Salvar apagava tudo com
  // "Mapeamento salvo"; (b) o cache pré-save reidratava o mapeamento antigo ao reabrir, e o 2º save
  // desfazia o 1º; (c) `data: existentes = []` criava array novo a cada render → laço do efeito.
  const [hidratado, setHidratado] = useState(false);
  const queryClient = useQueryClient();

  // Lista de famílias do Omie
  const familiasQuery = useQuery({
    queryKey: ["omie-familias-aumento"],
    enabled: open,
    queryFn: async () => {
      // Paginado: são ~3,6k produtos OBEN com família e o PostgREST corta em 1.000 em silêncio
      // (o `.limit(5000)` antigo não furava a capa) — famílias além da 1ª página sumiam do buscador.
      const linhas = await fetchAllPages(
        (de, ate) =>
          supabase
            .from("omie_products")
            .select("familia")
            .ilike("account", "oben")
            .not("familia", "is", null)
            .order("id", { ascending: true })
            .range(de, ate),
        "omie_products/familias-aumento",
      );
      const set = new Set<string>();
      linhas.forEach((r) => r.familia && set.add(r.familia));
      return Array.from(set).sort();
    },
  });
  const familiasOmie = useMemo(() => familiasQuery.data ?? [], [familiasQuery.data]);

  // Mapeamentos existentes para este item
  const mapeamentosQuery = useQuery({
    queryKey: ["mapeamentos-item", item.id],
    enabled: open,
    // Sempre relê ao abrir: o que hidrata o formulário de SUBSTITUIÇÃO não pode vir do cache.
    staleTime: 0,
    refetchOnMount: "always",
    queryFn: () =>
      // Paginado: o Salvar SUBSTITUI o mapeamento — hidratar truncado na capa de 1.000 do PostgREST
      // faria o save apagar o resto. Ordem estável pela PK.
      fetchAllPages(
        (de, ate) =>
          supabase
            .from("categoria_aumento_familia_mapeamento")
            .select("familia_omie, sku_codigo_omie_especifico")
            .eq("aumento_item_id", item.id)
            .order("id", { ascending: true })
            .range(de, ate),
        "categoria_aumento_familia_mapeamento/item",
      ),
  });

  const estadoMapeamentos = estadoDeLeitura(mapeamentosQuery);
  const mapeamentosSemLeitura = naoConsegui(estadoMapeamentos) ? estadoMapeamentos : null;

  // Instante da abertura: só hidrata dado buscado DEPOIS dela. Ref (não state) para o efeito de
  // hidratação, que roda no MESMO commit logo abaixo, já enxergar o valor novo.
  const abertoEmRef = useRef(0);
  useEffect(() => {
    if (open) abertoEmRef.current = Date.now();
    else setHidratado(false);
  }, [open]);

  // Hidrata quando abre — só com a leitura FRESCA concluída: `fetchStatus` "idle" (offline o fetch
  // fica "paused" e `isFetching` é false — o cache velho hidrataria) E dado buscado após a abertura.
  useEffect(() => {
    if (!open || hidratado) return;
    if (!mapeamentosQuery.isSuccess || mapeamentosQuery.fetchStatus !== "idle") return;
    if (mapeamentosQuery.dataUpdatedAt < abertoEmRef.current) return;
    const grouped: Record<string, FamiliaSelecionada> = {};
    for (const e of mapeamentosQuery.data) {
      if (!grouped[e.familia_omie]) {
        grouped[e.familia_omie] = {
          familia: e.familia_omie,
          apenasEspecificos: false,
          skusEspecificos: [],
        };
      }
      if (e.sku_codigo_omie_especifico !== null) {
        grouped[e.familia_omie].apenasEspecificos = true;
        grouped[e.familia_omie].skusEspecificos.push(
          e.sku_codigo_omie_especifico,
        );
      }
    }
    setSelecionadas(Object.values(grouped));
    setHidratado(true);
  }, [
    open, hidratado, mapeamentosQuery.isSuccess, mapeamentosQuery.fetchStatus,
    mapeamentosQuery.dataUpdatedAt, mapeamentosQuery.data,
  ]);

  // Fechar com o save em voo deixaria a RPC terminar depois: a reabertura poderia hidratar o estado
  // PRÉ-save e o `onSaved()` tardio fecharia o diálogo reaberto. Enquanto salva, não fecha.
  const mudarAbertura = (o: boolean) => {
    if (!o && salvando) return;
    onOpenChange(o);
  };

  const familiasFiltradas = useMemo(() => {
    const q = busca.trim().toLowerCase();
    if (!q) return familiasOmie.slice(0, 30);
    return familiasOmie.filter((f) => f.toLowerCase().includes(q)).slice(0, 50);
  }, [busca, familiasOmie]);

  const adicionarFamilia = (familia: string) => {
    if (selecionadas.find((s) => s.familia === familia)) return;
    setSelecionadas([
      ...selecionadas,
      { familia, apenasEspecificos: false, skusEspecificos: [] },
    ]);
    setBusca("");
  };

  const removerFamilia = (familia: string) => {
    setSelecionadas(selecionadas.filter((s) => s.familia !== familia));
  };

  const toggleEspecificos = (familia: string, valor: boolean) => {
    setSelecionadas(
      selecionadas.map((s) =>
        s.familia === familia
          ? { ...s, apenasEspecificos: valor, skusEspecificos: valor ? s.skusEspecificos : [] }
          : s,
      ),
    );
    if (valor) setSkuPickerFor(familia);
  };

  const salvar = async () => {
    if (!hidratado) return; // sem o mapeamento atual em mãos, "salvar" seria apagar às cegas
    const montado = montarLinhasMapeamento(selecionadas);
    if ("erro" in montado) {
      toast.error(montado.erro);
      return;
    }
    setSalvando(true);
    try {
      // UMA transação (RPC salvar_mapeamento_aumento): apaga e regrava o mapeamento do item juntos.
      await salvarMapeamentoAumento(supabase, item.id, montado.linhas);
      // Sem `await`: a próxima abertura já exige leitura fresca; esperar o refetch (com retries)
      // só deixava o diálogo preso em "salvando" e infechável depois de um save que JÁ deu certo.
      void queryClient.invalidateQueries({ queryKey: ["mapeamentos-item", item.id] });
      toast.success("Mapeamento salvo");
      onSaved();
    } catch (e) {
      toast.error(e instanceof Error ? e.message : "Erro ao salvar mapeamento");
    } finally {
      setSalvando(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={mudarAbertura}>
      <DialogContent className="max-w-3xl max-h-[85vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Mapear "{item.categoria_fornecedor}"</DialogTitle>
          <DialogDescription>
            Selecione as famílias do Omie afetadas por este aumento.
            Opcionalmente restrinja a SKUs específicos por família.
          </DialogDescription>
        </DialogHeader>

        {!hidratado && mapeamentosQuery.fetchStatus === "paused" && (
          <p className="text-sm text-status-warning" data-testid="aviso-mapeamento-offline">
            Sem conexão: o mapeamento atual não pôde ser relido. O Salvar fica bloqueado até a
            conexão voltar (para não regravar a partir de dado antigo).
          </p>
        )}
        {mapeamentosSemLeitura && (
          <AvisoLeituraFalhou
            oque="o mapeamento atual deste item (o Salvar fica bloqueado para não apagar às cegas)"
            estado={mapeamentosSemLeitura}
            testId="aviso-leitura-mapeamento"
          />
        )}

        <div className="space-y-4">
          {/* Buscador */}
          <div>
            <Label>Adicionar família</Label>
            <div className="relative mt-1.5">
              <SearchIcon className="h-4 w-4 absolute left-3 top-1/2 -translate-y-1/2 text-muted-foreground" />
              <Input
                placeholder={hidratado ? "Buscar família…" : "Carregando mapeamento atual…"}
                className="pl-9"
                // Antes da hidratação, o que se adicionasse seria sobrescrito por ela.
                disabled={!hidratado}
                value={busca}
                onChange={(e) => setBusca(e.target.value)}
              />
            </div>
            {familiasQuery.isError && (
              <p className="mt-2 text-xs text-status-warning" data-testid="aviso-familias-omie">
                Não consegui carregar a lista de famílias do Omie — a busca não vai encontrar nada agora.
              </p>
            )}
            {busca.trim() && familiasFiltradas.length > 0 && (
              <div className="mt-2 border rounded-md max-h-48 overflow-y-auto">
                {familiasFiltradas.map((f) => (
                  <button
                    key={f}
                    onClick={() => adicionarFamilia(f)}
                    className="w-full text-left px-3 py-2 text-sm hover:bg-muted"
                    disabled={!!selecionadas.find((s) => s.familia === f)}
                  >
                    {f}
                    {selecionadas.find((s) => s.familia === f) && (
                      <span className="text-xs text-muted-foreground ml-2">
                        (já adicionada)
                      </span>
                    )}
                  </button>
                ))}
              </div>
            )}
          </div>

          {/* Lista de famílias selecionadas */}
          <div className="space-y-2">
            <Label>Famílias mapeadas ({hidratado ? selecionadas.length : "…"})</Label>
            {hidratado && selecionadas.length === 0 && (
              <p className="text-sm text-muted-foreground italic">
                Nenhuma família mapeada.
              </p>
            )}
            {hidratado && selecionadas.map((s) => {
              const aplicaFamiliaInteira = !s.apenasEspecificos;
              return (
                <Card key={s.familia}>
                  <CardContent className="pt-4 space-y-3">
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-medium text-sm">{s.familia}</span>
                      <Button
                        variant="ghost"
                        size="sm"
                        onClick={() => removerFamilia(s.familia)}
                      >
                        <Trash2 className="h-4 w-4 text-destructive" />
                      </Button>
                    </div>

                    {/* Toggle principal — default = família inteira */}
                    <div
                      className={`flex items-start gap-2 rounded-md border p-2.5 ${
                        aplicaFamiliaInteira
                          ? "border-primary/40 bg-primary/5"
                          : "border-border"
                      }`}
                    >
                      <Checkbox
                        id={`fam-${s.familia}`}
                        checked={aplicaFamiliaInteira}
                        onCheckedChange={(c) =>
                          toggleEspecificos(s.familia, !(c === true))
                        }
                        className="mt-0.5"
                      />
                      <div className="flex-1 min-w-0">
                        <Label
                          htmlFor={`fam-${s.familia}`}
                          className="text-sm font-medium cursor-pointer"
                        >
                          Aplicar a TODA a família (todos os SKUs)
                        </Label>
                        <p className="text-xs text-muted-foreground mt-0.5">
                          Salva uma única linha no banco. Desmarque para escolher SKUs específicos.
                        </p>
                      </div>
                    </div>

                    {!aplicaFamiliaInteira && (
                      <div className="space-y-1.5">
                        <p className="text-xs text-muted-foreground">
                          {s.skusEspecificos.length} SKU
                          {s.skusEspecificos.length === 1 ? "" : "s"} selecionado
                          {s.skusEspecificos.length === 1 ? "" : "s"}
                        </p>
                        <Button
                          variant="outline"
                          size="sm"
                          onClick={() => setSkuPickerFor(s.familia)}
                        >
                          Selecionar SKUs
                        </Button>
                      </div>
                    )}
                  </CardContent>
                </Card>
              );
            })}
          </div>
        </div>

        <DialogFooter>
          <Button variant="ghost" onClick={() => mudarAbertura(false)} disabled={salvando}>
            Cancelar
          </Button>
          <Button onClick={salvar} disabled={salvando || !hidratado}>
            {salvando && <Loader2 className="h-4 w-4 animate-spin" />}
            Salvar mapeamento
          </Button>
        </DialogFooter>

        {/* Sub-dialog: picker de SKUs */}
        {skuPickerFor && (
          <SkuPickerDialog
            familia={skuPickerFor}
            initialSelected={
              selecionadas.find((s) => s.familia === skuPickerFor)?.skusEspecificos ?? []
            }
            onClose={() => setSkuPickerFor(null)}
            onConfirm={(skus) => {
              setSelecionadas(
                selecionadas.map((s) =>
                  s.familia === skuPickerFor
                    ? { ...s, skusEspecificos: skus }
                    : s,
                ),
              );
              setSkuPickerFor(null);
            }}
          />
        )}
      </DialogContent>
    </Dialog>
  );
}
