package main

import (
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Giro de corante, Task 11: montagem das preparações a partir das linhas da vendas_item.
// Resultado do passo 0 (2026-12-04): chave = id, data = data_dosagem (timestamp SEM fuso, hora de
// parede de São Paulo), status = 'dosada', corante = id numérico em TEXTO com '0' = slot livre,
// qtd já em ml. Anomalia da origem vira `rejeitadas`, nunca item "válido" (precisão > recall).

func lkCorantes() *Lookups {
	lk := newLookups()
	for _, id := range []string{"1", "2", "5", "12", "16"} {
		lk.CoranteIdent[id] = id
	}
	lk.CoranteCodigo["12"] = "WP07"
	lk.CoranteCodigo["5"] = "WP03"
	return lk
}

var dataBase = time.Date(2026, 12, 4, 15, 30, 0, 0, time.UTC) // 12:30 em SP

// linhaVI monta uma linha LÓGICA da vendas_item (como o ExtractJanela devolve). slots: pares
// (corante, qtd) dos slots 1..n; nil = NULL na origem; os slots que faltam ficam livres ('0', '0').
func linhaVI(id string, slots ...[2]any) map[string]any {
	r := map[string]any{"id": id, "data_dosagem": dataBase}
	for i := 1; i <= 6; i++ {
		c, q := any("0"), any("0")
		if i <= len(slots) {
			c, q = slots[i-1][0], slots[i-1][1]
		}
		r[fmt.Sprintf("corante%d", i)] = c
		r[fmt.Sprintf("qtd%dml", i)] = q
	}
	return r
}

func motivoDe(t *testing.T, rej []RejeitadaEnvio, id string) string {
	t.Helper()
	for _, r := range rej {
		if r.PreparacaoID == id {
			return r.Motivo
		}
	}
	return ""
}

func TestMontar_ItemValidoComIdBrutoECodigoDoCatalogo(t *testing.T) {
	val, rej, err := montarPreparacoes([]map[string]any{
		linhaVI("101", [2]any{"12", "8.0865"}, [2]any{"0", "0"}, [2]any{"5", "1.4630"}),
	}, lkCorantes())
	if err != nil || len(rej) != 0 || len(val) != 1 {
		t.Fatalf("esperava 1 válida: val=%v rej=%v err=%v", val, rej, err)
	}
	p := val[0]
	if p.PreparacaoID != "101" || len(p.Itens) != 2 {
		t.Fatalf("preparação errada: %+v", p)
	}
	it := p.Itens[0]
	if it.Ordem != 1 || it.IDCoranteOrigem != "12" || it.CodigoCoranteOrigem == nil || *it.CodigoCoranteOrigem != "WP07" {
		t.Fatalf("item 1: id bruto '12' e código 'WP07' do catálogo, veio %+v", it)
	}
	// ml SEM conversão (passo 0: volumetotal = conteúdo + Σ qtd fecha exato) e sem peso específico.
	if it.QtdML != 8.0865 || it.PesoEspecifico != nil {
		t.Fatalf("qtd em ml crua e peso nulo, veio qtd=%v peso=%v", it.QtdML, it.PesoEspecifico)
	}
	// A ordem é o SLOT da origem (o livre do meio não é compactado).
	if p.Itens[1].Ordem != 3 || p.Itens[1].IDCoranteOrigem != "5" {
		t.Fatalf("item 2 = slot 3, veio %+v", p.Itens[1])
	}
	// RFC3339 com fuso (a edge recusa sem fuso), no µs, hora de SP.
	if p.DataDosagem != "2026-12-04T12:30:00-03:00" {
		t.Fatalf("data_dosagem = %q", p.DataDosagem)
	}
}

func TestMontar_CoranteSemCodigoNoCatalogoVaiNulo(t *testing.T) {
	val, _, err := montarPreparacoes([]map[string]any{linhaVI("7", [2]any{"16", "2"})}, lkCorantes())
	if err != nil || len(val) != 1 || val[0].Itens[0].CodigoCoranteOrigem != nil {
		t.Fatalf("sem código no catálogo → null (ausente ≠ id), veio %+v err=%v", val, err)
	}
}

func TestMontar_SlotsLivresNaoViramItem(t *testing.T) {
	// '0' com qtd 0 e NULL com NULL são slot livre; preparação só com base (sem corante) é VÁLIDA.
	val, rej, err := montarPreparacoes([]map[string]any{
		linhaVI("1", [2]any{"0", "0"}, [2]any{nil, nil}, [2]any{"0", "0.0000"}),
	}, lkCorantes())
	if err != nil || len(rej) != 0 || len(val) != 1 || val[0].Itens == nil || len(val[0].Itens) != 0 {
		t.Fatalf("base pura = válida com itens []: val=%+v rej=%v err=%v", val, rej, err)
	}
	b, _ := json.Marshal(val[0])
	if !strings.Contains(string(b), `"itens":[]`) {
		t.Fatalf("itens vazio tem de serializar como [] (a edge exige array): %s", b)
	}
}

func TestMontar_SlotParcialERejeitada(t *testing.T) {
	_, rej, err := montarPreparacoes([]map[string]any{
		linhaVI("a", [2]any{"5", "0"}),                      // corante sem quantidade
		linhaVI("b", [2]any{"0", "1.5"}),                    // quantidade no slot livre ('0' NÃO é corante)
		linhaVI("c", [2]any{"5", nil}),                      // corante com qtd NULL
		linhaVI("d", [2]any{nil, "2"}),                      // corante NULL com quantidade
		linhaVI("e", [2]any{"12", "3"}, [2]any{"0", "0.5"}), // 1 slot bom não salva a preparação
	}, lkCorantes())
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"a", "b", "c", "d", "e"} {
		if m := motivoDe(t, rej, id); m != "slot_parcial" {
			t.Errorf("%s: esperava slot_parcial, veio %q", id, m)
		}
	}
}

func TestMontar_QtdForaDaFaixa(t *testing.T) {
	val, rej, err := montarPreparacoes([]map[string]any{
		linhaVI("lim", [2]any{"12", "18000"}),       // no teto: válida
		linhaVI("acima", [2]any{"12", "18001"}),     // 1 ml acima do teto físico
		linhaVI("neg", [2]any{"12", "-1"}),          // negativa
		linhaVI("nan", [2]any{"12", "NaN"}),         // não finita
		linhaVI("lixo", [2]any{"12", "abc"}),        // não numérica
		linhaVI("frac", [2]any{"12", "18000.0001"}), // acima por fração
	}, lkCorantes())
	if err != nil {
		t.Fatal(err)
	}
	if len(val) != 1 || val[0].PreparacaoID != "lim" || val[0].Itens[0].QtdML != 18000 {
		t.Fatalf("só 'lim' (18000 ml) é válida, veio %+v", val)
	}
	for _, id := range []string{"acima", "neg", "nan", "lixo", "frac"} {
		if m := motivoDe(t, rej, id); m != "qtd_fora_da_faixa" {
			t.Errorf("%s: esperava qtd_fora_da_faixa, veio %q", id, m)
		}
	}
}

func TestMontar_CoranteForaDoCatalogo(t *testing.T) {
	_, rej, err := montarPreparacoes([]map[string]any{
		linhaVI("x", [2]any{"99", "1"}),  // id que o catálogo de corantes da origem não tem
		linhaVI("y", [2]any{" 12", "1"}), // identidade é byte a byte: nada de trim
	}, lkCorantes())
	if err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"x", "y"} {
		if m := motivoDe(t, rej, id); m != "corante_nao_resolvido" {
			t.Errorf("%s: esperava corante_nao_resolvido, veio %q", id, m)
		}
	}
}

func TestMontar_LinhaSemChaveOuDataEhErroDeExtracao(t *testing.T) {
	semID := linhaVI("")
	semData := linhaVI("9")
	semData["data_dosagem"] = nil
	for nome, r := range map[string]map[string]any{"sem id": semID, "sem data": semData} {
		if _, _, err := montarPreparacoes([]map[string]any{r}, lkCorantes()); err == nil {
			t.Errorf("%s: linha sem chave/data não é anomalia da origem — é erro (nem rejeitar dá)", nome)
		}
	}
	dup := []map[string]any{linhaVI("5", [2]any{"12", "1"}), linhaVI("5", [2]any{"12", "2"})}
	if _, _, err := montarPreparacoes(dup, lkCorantes()); err == nil {
		t.Error("id repetido na extração é erro (a edge reprovaria o lote inteiro)")
	}
}

// LGPD: o `cliente` mora em `vendas` (nunca lida), mas mesmo que uma linha o trouxesse, nenhum
// struct de envio tem onde guardá-lo.
func TestMontar_ClienteNuncaSaiNoJSON(t *testing.T) {
	r := linhaVI("55", [2]any{"12", "4"})
	r["cliente"] = "FULANO DA SILVA"
	r["nome_cor"] = "AZUL DO FULANO"
	r["obs_dosagem"] = "ligar pro fulano"
	val, rej, err := montarPreparacoes([]map[string]any{r, func() map[string]any {
		x := linhaVI("56", [2]any{"5", "0"})
		x["cliente"] = "FULANO DA SILVA"
		return x
	}()}, lkCorantes())
	if err != nil {
		t.Fatal(err)
	}
	lotes, err := montarLotes(val, rej, 20, janelaTeste(), janelaTeste().Ate)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(lotes)
	for _, proibido := range []string{"cliente", "FULANO", "nome_cor", "obs_dosagem"} {
		if strings.Contains(string(b), proibido) {
			t.Fatalf("%q vazou no payload: %s", proibido, b)
		}
	}
}

// ─── lotes ───

func janelaTeste() JanelaPlano {
	return JanelaPlano{
		ExtracaoID: "11111111-2222-3333-4444-555555555555",
		Modo:       "incremental",
		Desde:      time.Date(2026, 12, 4, 3, 0, 0, 0, time.UTC), // meia-noite SP
		Ate:        time.Date(2026, 12, 5, 3, 0, 0, 0, time.UTC),
	}
}

func TestLotes_JanelaVaziaEhUmLoteVazio(t *testing.T) {
	lotes, err := montarLotes(nil, nil, 20, janelaTeste(), janelaTeste().Ate)
	if err != nil || len(lotes) != 1 {
		t.Fatalf("janela sem dosagem = exatamente 1 lote, veio %d err=%v", len(lotes), err)
	}
	m := lotes[0].Manifesto
	if m.Lote != 1 || m.TotalLotes != 1 || m.NPreparacoes != 0 || m.PrimeiraPreparacaoID != nil || m.UltimaPreparacaoID != nil {
		t.Fatalf("manifesto do lote vazio: %+v", m)
	}
	b, _ := json.Marshal(lotes[0])
	if !strings.Contains(string(b), `"preparacoes":[]`) || !strings.Contains(string(b), `"rejeitadas":[]`) ||
		!strings.Contains(string(b), `"primeira_preparacao_id":null`) {
		t.Fatalf("lote vazio fora do contrato: %s", b)
	}
}

func TestLotes_FatiasContiguasEmOrdemDeBytes(t *testing.T) {
	var rows []map[string]any
	for i := 1; i <= 2500; i++ {
		if i%10 == 0 {
			rows = append(rows, linhaVI(strconv.Itoa(i), [2]any{"5", "0"})) // rejeitada
		} else {
			rows = append(rows, linhaVI(strconv.Itoa(i), [2]any{"12", "1"}, [2]any{"5", "2"}))
		}
	}
	val, rej, err := montarPreparacoes(rows, lkCorantes())
	if err != nil {
		t.Fatal(err)
	}
	lotes, err := montarLotes(val, rej, 20, janelaTeste(), janelaTeste().Ate)
	if err != nil || len(lotes) != 3 {
		t.Fatalf("2500 preparações = 3 lotes, veio %d err=%v", len(lotes), err)
	}
	ultimoDoAnterior := ""
	total := 0
	for i, l := range lotes {
		m := l.Manifesto
		n := len(l.Preparacoes) + len(l.Rejeitadas)
		total += n
		if m.Lote != i+1 || m.TotalLotes != 3 || m.NPreparacoes != len(l.Preparacoes) || m.NRejeitadas != len(l.Rejeitadas) {
			t.Fatalf("lote %d: contagens do manifesto ≠ corpo: %+v", i+1, m)
		}
		itens := 0
		ids := []string{}
		for _, p := range l.Preparacoes {
			itens += len(p.Itens)
			ids = append(ids, p.PreparacaoID)
		}
		for _, r := range l.Rejeitadas {
			ids = append(ids, r.PreparacaoID)
		}
		if m.NItens != itens || n > 1000 {
			t.Fatalf("lote %d: n_itens=%d corpo=%d, tamanho=%d", i+1, m.NItens, itens, n)
		}
		// Extremos EXATOS em ordem de bytes ("10" < "9"), e lotes disjuntos e contíguos.
		menor, maior := ids[0], ids[0]
		for _, id := range ids {
			if id < menor {
				menor = id
			}
			if id > maior {
				maior = id
			}
		}
		if *m.PrimeiraPreparacaoID != menor || *m.UltimaPreparacaoID != maior {
			t.Fatalf("lote %d: faixa %s..%s ≠ extremos %s..%s", i+1, *m.PrimeiraPreparacaoID, *m.UltimaPreparacaoID, menor, maior)
		}
		if ultimoDoAnterior != "" && !(ultimoDoAnterior < menor) {
			t.Fatalf("lote %d começa em %s, que não é depois do fim do anterior (%s)", i+1, menor, ultimoDoAnterior)
		}
		ultimoDoAnterior = maior
		if m.ExtracaoID != janelaTeste().ExtracaoID || m.JanelaDesde != lotes[0].Manifesto.JanelaDesde ||
			m.JanelaAte != lotes[0].Manifesto.JanelaAte || m.Modo != "incremental" {
			t.Fatalf("metadados da extração têm de ser IDÊNTICOS em todos os lotes: %+v", m)
		}
	}
	if total != 2500 {
		t.Fatalf("total %d ≠ 2500", total)
	}
}

func TestLotes_ConsultadoAntesDoAteEhErro(t *testing.T) {
	// A edge recusa consultado_em < janela_ate (manifesto_janela): o conector nem monta.
	if _, err := montarLotes(nil, nil, 20, janelaTeste(), janelaTeste().Ate.Add(-time.Microsecond)); err == nil {
		t.Fatal("consultado_em antes de janela_ate tem de ser erro")
	}
}

func TestLotes_MaisQueMaxLotesNaoMonta(t *testing.T) {
	var val []PreparacaoEnvio
	for i := 0; i < 2001; i++ {
		val = append(val, PreparacaoEnvio{PreparacaoID: fmt.Sprintf("%05d", i), DataDosagem: "x", Itens: []ItemEnvio{}})
	}
	if _, err := montarLotes(val, nil, 2, janelaTeste(), janelaTeste().Ate); err == nil {
		t.Fatal("2001 preparações com max_lotes=2 → falha FECHADA (não envia a janela)")
	}
}

// ─── fuso: hora de parede de SP pelas regras ATUAIS (não as do tzdata do PG 9.3) ───

func TestFuso_ParedeSPPelasRegrasAtuais(t *testing.T) {
	casos := []struct {
		instante time.Time
		parede   string
	}{
		// Dezembro: o tzdata do 9.3 ainda acha que é horário de verão (-02); a regra atual é -03.
		{time.Date(2026, 12, 5, 3, 0, 0, 0, time.UTC), "2026-12-05 00:00:00.000000"},
		{time.Date(2026, 12, 5, 2, 59, 59, 999999000, time.UTC), "2026-12-04 23:59:59.999999"},
		// Julho: -03 nas duas regras.
		{time.Date(2026, 7, 11, 3, 0, 0, 0, time.UTC), "2026-07-11 00:00:00.000000"},
	}
	for _, c := range casos {
		got, err := paredeSP(c.instante)
		if err != nil || got != c.parede {
			t.Errorf("paredeSP(%s) = %q, %v; esperava %q", c.instante, got, err, c.parede)
		}
		volta, err := instanteDeParedeSP(c.parede)
		if err != nil || !volta.Equal(c.instante) {
			t.Errorf("instanteDeParedeSP(%q) = %s, %v; esperava %s", c.parede, volta, err, c.instante)
		}
	}
	if _, err := instanteDeParedeSP("2026-12-05 00:00:00"); err == nil {
		t.Error("a origem entrega SEMPRE 6 casas (to_char .US): formato diferente é erro, não palpite")
	}
}

// ─── SQL do ExtractJanela: roda no PostgreSQL 9.3 da loja ───

func estadoVendasItemTeste() EstadoIsolada {
	est := EstadoIsolada{OK: true, Tabela: "vendas_item", Colunas: map[string]string{
		"id": "id", "data_dosagem": "data_dosagem", "status": "status",
	}}
	for i := 1; i <= 6; i++ {
		est.Colunas[fmt.Sprintf("corante%d", i)] = fmt.Sprintf("corante%d", i)
		est.Colunas[fmt.Sprintf("qtd%dml", i)] = fmt.Sprintf("qtd%d", i)
	}
	return est
}

func TestJanelaSQL_SoSintaxeDoPG93ESemColunaDeTextoLivre(t *testing.T) {
	q, err := consultaJanela(estadoVendasItemTeste())
	if err != nil {
		t.Fatal(err)
	}
	baixo := strings.ToLower(q)
	// Pós-9.3: FILTER (9.4, deu erro no próprio passo 0), ON CONFLICT (9.5), jsonb (9.4),
	// TABLESAMPLE/GROUPING SETS (9.5). O harness PG17 NÃO prova isso — este teste é a guarda.
	for _, proibido := range []string{"filter", "on conflict", "jsonb", "tablesample", "grouping sets", "at time zone", "timestamptz"} {
		if strings.Contains(baixo, proibido) {
			t.Errorf("consulta usa %q: %s", proibido, q)
		}
	}
	// LGPD: só id, data, status e slots. Nada de cliente/vendas/texto livre.
	for _, proibido := range []string{"cliente", "vendas\"", "nome_cor", "ambiente", "obs_dosagem", "select *"} {
		if strings.Contains(baixo, proibido) {
			t.Errorf("consulta lê %q: %s", proibido, q)
		}
	}
	// Janela meio-aberta: >= desde e < ate (nunca <=), limites como timestamp SEM fuso.
	for _, exigido := range []string{`FROM "public"."vendas_item"`, `"data_dosagem" >= $1::text::timestamp`, `"data_dosagem" < $2::text::timestamp`, `"status" = $3::text`} {
		if !strings.Contains(q, exigido) {
			t.Errorf("consulta sem %q: %s", exigido, q)
		}
	}
	est := estadoVendasItemTeste()
	est.OK = false
	if _, err := consultaJanela(est); err == nil {
		t.Error("vendas_item não resolvida → erro (nunca consulta com nome chutado)")
	}
}

// ─── paridade do teto físico com a edge e o CHECK ───

func TestParidadeQtdMlMax(t *testing.T) {
	edge, err := os.ReadFile("../../supabase/functions/tint-sync-agent/preparacoes.ts")
	if err != nil {
		t.Fatalf("lendo a edge: %v", err)
	}
	m := regexp.MustCompile(`(?m)^export const QTD_ML_MAX = (\d+);`).FindSubmatch(edge)
	if m == nil {
		t.Fatal("QTD_ML_MAX não encontrado na edge")
	}
	mig, err := os.ReadFile("../../supabase/migrations/20261028100000_tint_consumo_corante.sql")
	if err != nil {
		t.Fatalf("lendo a migration: %v", err)
	}
	c := regexp.MustCompile(`CHECK \(qtd_ml > 0 AND qtd_ml <= (\d+) AND`).FindSubmatch(mig)
	if c == nil {
		t.Fatal("CHECK de qtd_ml não encontrado na migration")
	}
	if string(m[1]) != strconv.Itoa(int(qtdMlMax)) || string(c[1]) != strconv.Itoa(int(qtdMlMax)) {
		t.Fatalf("paridade quebrada: conector=%v edge=%s CHECK=%s", qtdMlMax, m[1], c[1])
	}
}
