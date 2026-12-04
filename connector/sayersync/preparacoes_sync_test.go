package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Giro de corante, Task 12: syncPreparacoes — plano → janelas → lotes. O servidor de teste
// responde POR REQUISIÇÃO (o captureServer responde por rota e não serve "o lote 2 falha").

type loteCapturado struct {
	chave string
	bruto string
	corpo LoteEnvio
}

type servidorPrep struct {
	plano   any
	planoSt int
	lotes   []loteCapturado
	// statusLote devolve o status HTTP do lote (0 = 200 ok:true).
	statusLote func(extracao string, lote int) int
}

func (s *servidorPrep) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	b, _ := io.ReadAll(r.Body)
	w.Header().Set("Content-Type", "application/json")
	switch r.URL.Path {
	case "/preparations/plano":
		st := s.planoSt
		if st == 0 {
			st = 200
		}
		w.WriteHeader(st)
		_ = json.NewEncoder(w).Encode(s.plano)
	case "/preparations":
		var l LoteEnvio
		_ = json.Unmarshal(b, &l)
		s.lotes = append(s.lotes, loteCapturado{chave: r.Header.Get("x-idempotency-key"), bruto: string(b), corpo: l})
		st := 0
		if s.statusLote != nil {
			st = s.statusLote(l.Manifesto.ExtracaoID, l.Manifesto.Lote)
		}
		if st == -1 { // HTTP 200 com ok:false — só o loteConfirmado barra
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error_count": 0})
			return
		}
		if st != 0 && st != 200 {
			w.WriteHeader(st)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": "lote_invalido"})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "sync_run_id": "run-" + strconv.Itoa(len(s.lotes))})
	default:
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	}
}

const (
	extA = "aaaaaaaa-0000-4000-8000-000000000001"
	extB = "bbbbbbbb-0000-4000-8000-000000000002"
)

func janelaJSON(ext, modo string, desde, ate time.Time) map[string]any {
	return map[string]any{"extracao_id": ext, "modo": modo, "desde": desde.Format(time.RFC3339Nano), "ate": ate.Format(time.RFC3339Nano)}
}

func planoCom(janelas ...map[string]any) map[string]any {
	if janelas == nil {
		janelas = []map[string]any{}
	}
	return map[string]any{"ok": true, "janelas": janelas, "max_lotes": 20, "motivo": nil}
}

var (
	diaA       = time.Date(2026, 12, 3, 3, 0, 0, 0, time.UTC) // meia-noite SP de 03/12
	diaB       = time.Date(2026, 12, 4, 3, 0, 0, 0, time.UTC) // meia-noite SP de 04/12
	diaC       = time.Date(2026, 12, 5, 3, 0, 0, 0, time.UTC)
	origemAgra = time.Date(2026, 12, 4, 18, 0, 0, 0, time.UTC) // 15h em SP
)

func linhasNoDia(dia time.Time, n int, prefixo string) []map[string]any {
	out := make([]map[string]any, 0, n)
	for i := 0; i < n; i++ {
		r := linhaVI(fmt.Sprintf("%s%d", prefixo, i), [2]any{"12", "1.5"})
		r["data_dosagem"] = dia.Add(time.Duration(i) * time.Second)
		out = append(out, r)
	}
	return out
}

func rodarSyncPrep(t *testing.T, s *servidorPrep, ex *fakeExtractor) (int, error) {
	t.Helper()
	ts := httptest.NewServer(s)
	t.Cleanup(ts.Close)
	if ex.originNow.IsZero() && len(ex.originNowSeq) == 0 {
		ex.originNow = origemAgra
	}
	return syncPreparacoes(context.Background(), ex, NewClient(ts.URL, "tok", "M01"), lkCorantes())
}

func TestSyncPrep_PlanoSemJanelasNaoEnvia(t *testing.T) {
	s := &servidorPrep{plano: map[string]any{"ok": true, "janelas": []any{}, "max_lotes": 20, "motivo": "em_andamento"}}
	ex := newFakeExtractor()
	if _, err := rodarSyncPrep(t, s, ex); err != nil {
		t.Fatalf("plano em_andamento é estado normal, não erro: %v", err)
	}
	if len(s.lotes) != 0 || len(ex.janelaCalls) != 0 {
		t.Fatalf("0 janelas → 0 extração e 0 POST, veio %d/%d", len(ex.janelaCalls), len(s.lotes))
	}
}

func TestSyncPrep_PlanoQuebradoEhErro(t *testing.T) {
	s := &servidorPrep{plano: map[string]any{"ok": false}, planoSt: 500}
	old := backoffsPost
	backoffsPost = []time.Duration{time.Millisecond}
	t.Cleanup(func() { backoffsPost = old })
	if _, err := rodarSyncPrep(t, s, newFakeExtractor()); err == nil {
		t.Fatal("plano indisponível é falha da entidade, nunca 'nada a fazer'")
	}
}

func TestSyncPrep_JanelaVaziaEnviaUmLoteVazio(t *testing.T) {
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "incremental", diaA, diaB))}
	if _, err := rodarSyncPrep(t, s, newFakeExtractor()); err != nil {
		t.Fatal(err)
	}
	if len(s.lotes) != 1 {
		t.Fatalf("janela sem dosagem = exatamente 1 POST, veio %d", len(s.lotes))
	}
	m := s.lotes[0].corpo.Manifesto
	if m.TotalLotes != 1 || m.NPreparacoes != 0 || m.ExtracaoID != extA || s.lotes[0].chave != extA+":1" {
		t.Fatalf("lote vazio: manifesto=%+v chave=%q", m, s.lotes[0].chave)
	}
}

func TestSyncPrep_2500LinhasTresLotesDaMesmaExtracao(t *testing.T) {
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "backfill", diaA, diaB))}
	ex := newFakeExtractor()
	ex.janelaRows = linhasNoDia(diaA, 2500, "")
	n, err := rodarSyncPrep(t, s, ex)
	if err != nil || n != 2500 {
		t.Fatalf("n=%d err=%v", n, err)
	}
	if len(s.lotes) != 3 {
		t.Fatalf("2500 linhas = 3 POSTs, veio %d", len(s.lotes))
	}
	m0 := s.lotes[0].corpo.Manifesto
	for i, l := range s.lotes {
		m := l.corpo.Manifesto
		if m.ExtracaoID != extA || m.Lote != i+1 || m.TotalLotes != 3 || m.Modo != "backfill" ||
			m.JanelaDesde != m0.JanelaDesde || m.JanelaAte != m0.JanelaAte || m.ConsultadoEm != m0.ConsultadoEm {
			t.Fatalf("lote %d fora da extração: %+v", i+1, m)
		}
		if l.chave != fmt.Sprintf("%s:%d", extA, i+1) {
			t.Fatalf("Idempotency-Key do lote %d = %q", i+1, l.chave)
		}
		ate, _ := time.Parse(time.RFC3339Nano, m.JanelaAte)
		cons, _ := time.Parse(time.RFC3339Nano, m.ConsultadoEm)
		if cons.Before(ate) {
			t.Fatalf("consultado_em %s < janela_ate %s", m.ConsultadoEm, m.JanelaAte)
		}
	}
}

func TestSyncPrep_CortaNoRelogioDaOrigem(t *testing.T) {
	// Janela até amanhã; a origem está às 15h de hoje → extrai e declara só até a origem.
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "incremental", diaB, diaC))}
	ex := newFakeExtractor()
	if _, err := rodarSyncPrep(t, s, ex); err != nil {
		t.Fatal(err)
	}
	if len(ex.janelaCalls) != 1 || !ex.janelaCalls[0][1].Equal(origemAgra) || !ex.janelaCalls[0][0].Equal(diaB) {
		t.Fatalf("ExtractJanela tem de ir até o relógio da ORIGEM: %v", ex.janelaCalls)
	}
	if got := s.lotes[0].corpo.Manifesto.JanelaAte; got != "2026-12-04T15:00:00-03:00" {
		t.Fatalf("janela_ate = %q", got)
	}
}

func TestSyncPrep_OrigemAntesDoDesdeNaoEnvia(t *testing.T) {
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "incremental", diaC, diaC.Add(24*time.Hour)))}
	ex := newFakeExtractor()
	if _, err := rodarSyncPrep(t, s, ex); err != nil {
		t.Fatal(err)
	}
	if len(s.lotes) != 0 || len(ex.janelaCalls) != 0 {
		t.Fatal("janela que a origem ainda não viveu: nada a extrair nem enviar")
	}
}

func TestSyncPrep_LoteRecusadoParaAJanelaESegueParaAProxima(t *testing.T) {
	s := &servidorPrep{
		plano: planoCom(janelaJSON(extA, "rescan", diaA, diaB), janelaJSON(extB, "incremental", diaB, diaC)),
		statusLote: func(ext string, lote int) int {
			if ext == extA && lote == 2 {
				return 422
			}
			return 0
		},
	}
	ex := newFakeExtractor()
	ex.janelaRows = append(linhasNoDia(diaA, 2500, "a"), linhasNoDia(diaB, 3, "b")...)
	_, err := rodarSyncPrep(t, s, ex)
	if err == nil {
		t.Fatal("lote recusado → a entidade falha no ciclo")
	}
	var lotesA, lotesB []int
	for _, l := range s.lotes {
		if l.corpo.Manifesto.ExtracaoID == extA {
			lotesA = append(lotesA, l.corpo.Manifesto.Lote)
		} else {
			lotesB = append(lotesB, l.corpo.Manifesto.Lote)
		}
	}
	if !slices.Equal(lotesA, []int{1, 2}) {
		t.Fatalf("o lote 3 da janela A NÃO vai depois do 2 recusado, veio %v", lotesA)
	}
	if !slices.Equal(lotesB, []int{1}) {
		t.Fatalf("a janela B vai mesmo com a A falhando, veio %v", lotesB)
	}
}

func TestSyncPrep_Http200ComOkFalseTambemParaAJanela(t *testing.T) {
	s := &servidorPrep{
		plano: planoCom(janelaJSON(extA, "rescan", diaA, diaB), janelaJSON(extB, "incremental", diaB, diaC)),
		statusLote: func(ext string, lote int) int {
			if ext == extA && lote == 2 {
				return -1
			}
			return 0
		},
	}
	ex := newFakeExtractor()
	ex.janelaRows = append(linhasNoDia(diaA, 2500, "a"), linhasNoDia(diaB, 3, "b")...)
	if _, err := rodarSyncPrep(t, s, ex); err == nil {
		t.Fatal("200 com ok:false não é confirmação")
	}
	var lotesA, lotesB []int
	for _, l := range s.lotes {
		if l.corpo.Manifesto.ExtracaoID == extA {
			lotesA = append(lotesA, l.corpo.Manifesto.Lote)
		} else {
			lotesB = append(lotesB, l.corpo.Manifesto.Lote)
		}
	}
	if !slices.Equal(lotesA, []int{1, 2}) || !slices.Equal(lotesB, []int{1}) {
		t.Fatalf("lote 3 de A retido e B enviado; veio A=%v B=%v", lotesA, lotesB)
	}
}

func TestSyncPrep_RelogioRelidoAntesDeCadaJanela(t *testing.T) {
	// A loja recua o relógio entre as janelas: a 2ª janela é cortada na leitura NOVA, não na velha.
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "cura", diaA, diaB), janelaJSON(extB, "incremental", diaB, diaC))}
	ex := newFakeExtractor()
	recuo := origemAgra.Add(-2 * time.Hour)
	ex.originNowSeq = []time.Time{origemAgra, recuo}
	if _, err := rodarSyncPrep(t, s, ex); err != nil {
		t.Fatal(err)
	}
	if len(ex.janelaCalls) != 2 || !ex.janelaCalls[1][1].Equal(recuo) {
		t.Fatalf("a 2ª janela tem de ir só até o relógio relido (%s): %v", recuo, ex.janelaCalls)
	}
	if got := s.lotes[1].corpo.Manifesto.ConsultadoEm; got != "2026-12-04T13:00:00-03:00" {
		t.Fatalf("consultado_em da 2ª janela = %q (a leitura nova)", got)
	}
}

func TestSyncPrep_SemRelogioNaJanelaFalha(t *testing.T) {
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "incremental", diaA, diaB))}
	ex := newFakeExtractor()
	ex.originNowErr = errors.New("origem caiu")
	ts := httptest.NewServer(s)
	t.Cleanup(ts.Close)
	if _, err := syncPreparacoes(context.Background(), ex, NewClient(ts.URL, "tok", "M01"), lkCorantes()); err == nil || len(s.lotes) != 0 {
		t.Fatal("sem relógio da origem na janela: falha e nenhum lote (nunca time.Now())")
	}
}

func TestSyncPrep_ClienteNuncaSaiNoCorpo(t *testing.T) {
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "incremental", diaA, diaB))}
	ex := newFakeExtractor()
	ex.janelaRows = linhasNoDia(diaA, 3, "")
	for _, r := range ex.janelaRows {
		r["cliente"] = "FULANO DA SILVA"
	}
	if _, err := rodarSyncPrep(t, s, ex); err != nil {
		t.Fatal(err)
	}
	for _, l := range s.lotes {
		if strings.Contains(l.bruto, "cliente") || strings.Contains(l.bruto, "FULANO") {
			t.Fatalf("cliente vazou no POST: %s", l.bruto)
		}
	}
}

func TestSyncPrep_DosagemForaDaJanelaFalhaFechado(t *testing.T) {
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "incremental", diaA, diaB))}
	ex := newFakeExtractor()
	ex.janelaSemFiltro = true
	ex.janelaRows = linhasNoDia(diaB, 1, "") // exatamente no `ate`: fora da janela meio-aberta
	if _, err := rodarSyncPrep(t, s, ex); err == nil || len(s.lotes) != 0 {
		t.Fatalf("dosagem fora de [desde, ate) é bug de extração: erro e 0 POST (err=%v, %d POST)", err, len(s.lotes))
	}
}

func TestSyncPrep_MaisLotesQueOPlanoPermiteNaoEnvia(t *testing.T) {
	p := planoCom(janelaJSON(extA, "backfill", diaA, diaB))
	p["max_lotes"] = 2
	s := &servidorPrep{plano: p}
	ex := newFakeExtractor()
	ex.janelaRows = linhasNoDia(diaA, 2001, "")
	if _, err := rodarSyncPrep(t, s, ex); err == nil || len(s.lotes) != 0 {
		t.Fatalf("3 lotes > max_lotes 2 → erro e 0 POST (err=%v, %d POST)", err, len(s.lotes))
	}
}

func TestSyncPrep_FalhaDaExtracaoNaoEnvia(t *testing.T) {
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "incremental", diaA, diaB))}
	ex := newFakeExtractor()
	ex.janelaErr = errors.New("coluna sumiu")
	if _, err := rodarSyncPrep(t, s, ex); err == nil || len(s.lotes) != 0 {
		t.Fatal("extração com erro → falha e nenhum lote (nunca 'janela vazia')")
	}
}

func TestSyncPrep_SemCatalogoDeCorantesNaoRoda(t *testing.T) {
	s := &servidorPrep{plano: planoCom(janelaJSON(extA, "incremental", diaA, diaB))}
	ts := httptest.NewServer(s)
	t.Cleanup(ts.Close)
	_, err := syncPreparacoes(context.Background(), newFakeExtractor(), NewClient(ts.URL, "tok", "M01"), newLookups())
	if err == nil || len(s.lotes) != 0 {
		t.Fatal("sem catálogo de corantes não dá para classificar: falha, em vez de rejeitar tudo")
	}
}

// ─── RunCycle ───

func TestRunCycle_PreparacoesVaoComOCiclo(t *testing.T) {
	c := prepararCiclo(t, schemaComVendasItem())
	c.ex.originNow = origemAgra
	c.ex.lookups = lkCorantes()
	c.ex.janelaRows = linhasNoDia(diaA, 2, "")
	c.srv.bodyFn = func(path string) any {
		if path == "/preparations/plano" {
			return planoCom(janelaJSON(extA, "incremental", diaA, diaB))
		}
		return nil
	}
	ok := RunCycle(context.Background(), c.cfg)
	if !ok {
		t.Fatalf("ciclo com preparações enviadas deveria ter sucesso; erros=%v", c.errosDoHeartbeat(t))
	}
	n := 0
	for _, r := range c.srv.requests {
		if r.Path == "/preparations" {
			n++
			if r.IdempotencyKey != extA+":1" {
				t.Fatalf("Idempotency-Key = %q", r.IdempotencyKey)
			}
		}
	}
	if n != 1 {
		t.Fatalf("esperava 1 lote em /preparations, veio %d", n)
	}
}

func TestRunCycle_PreparacaoTravadaNaoSeguraOCatalogo(t *testing.T) {
	antes := prazoPreparacoes
	prazoPreparacoes = 200 * time.Millisecond
	t.Cleanup(func() { prazoPreparacoes = antes })
	c := prepararCiclo(t, schemaComVendasItem())
	c.ex.lookups = lkCorantes()
	c.ex.janelaBloqueia = true
	salvoAntes := false
	c.ex.janelaHook = func() { // a preparação ainda NÃO terminou: o catálogo já tem de estar durável
		if st, err := LoadState(); err == nil && st.LastFullRescan != "" {
			salvoAntes = true
		}
	}
	c.srv.bodyFn = func(path string) any {
		if path == "/preparations/plano" {
			return planoCom(janelaJSON(extA, "incremental", diaA, diaB))
		}
		return nil
	}
	feito := make(chan bool, 1)
	go func() { feito <- RunCycle(context.Background(), c.cfg) }()
	select {
	case ok := <-feito:
		if ok {
			t.Fatal("preparação estourada no prazo → resultado global falso")
		}
	case <-time.After(10 * time.Second):
		t.Fatal("vendas_item travada segurou o ciclo além do prazo próprio")
	}
	if erros := c.errosDoHeartbeat(t); !slices.Contains(erros, "vendas_item") {
		t.Fatalf("a trava aparece no heartbeat: %v", erros)
	}
	if !salvoAntes {
		t.Fatal("a conclusão do catálogo (LastFullRescan) tem de estar salva ANTES de a preparação rodar")
	}
}

func TestRunCycle_PlanoQuebradoFalhaSoAPreparacao(t *testing.T) {
	old := backoffsPost
	backoffsPost = []time.Duration{time.Millisecond}
	t.Cleanup(func() { backoffsPost = old })
	c := prepararCiclo(t, schemaComVendasItem())
	c.ex.lookups = lkCorantes()
	c.srv.statusFn = func(path string) int {
		if path == "/preparations/plano" {
			return 500
		}
		return 200
	}
	if RunCycle(context.Background(), c.cfg) {
		t.Fatal("plano quebrado → resultado global falso")
	}
	if erros := c.errosDoHeartbeat(t); !slices.Contains(erros, "vendas_item") {
		t.Fatalf("falha da preparação aparece no heartbeat: %v", erros)
	}
	st, err := LoadState()
	if err != nil || st.LastFullRescan == "" {
		t.Fatal("falha isolada da preparação não impede marcar o full re-scan do catálogo")
	}
}
