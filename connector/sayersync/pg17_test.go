package main

import (
	"context"
	"database/sql"
	"fmt"
	"net/url"
	"os"
	"sort"
	"strings"
	"testing"
	"time"
)

// Testes contra um PostgreSQL 17 REAL: rodam via `bash connector/sayersync/test-pg17.sh`, que sobe
// o banco e exige a marca de PASS de cada um. Sem SAYERSYNC_PG17_URL o teste PULA — e o script
// trata o pulo como falha (ausência de dado ≠ aprovação).

func pg17(t *testing.T) string {
	t.Helper()
	url := os.Getenv("SAYERSYNC_PG17_URL")
	if url == "" {
		t.Skip("SAYERSYNC_PG17_URL ausente — rode via test-pg17.sh")
	}
	return url
}

func TestPG17_ValidateDescobreVendasItem(t *testing.T) {
	ctx := context.Background()
	db, err := Connect(ctx, pg17(t))
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	defer db.Close()

	var slots []string
	for i := 1; i <= 6; i++ {
		slots = append(slots, fmt.Sprintf("corante%d integer, qtd%d numeric", i, i))
	}
	ddl := "CREATE TABLE public.vendas_item (id bigint PRIMARY KEY, data_dosagem timestamptz, status text, " +
		strings.Join(slots, ", ") + ")"
	if _, err := db.ExecContext(ctx, "DROP TABLE IF EXISTS public.vendas_item; "+ddl); err != nil {
		t.Fatalf("DDL: %v", err)
	}

	rm, diff, err := Validate(ctx, db)
	if err != nil {
		t.Fatalf("Validate: %v", err)
	}
	est := rm.Isoladas["vendas_item"]
	if !est.OK || est.Colunas["qtd6ml"] != "qtd6" || est.Colunas["data_dosagem"] != "data_dosagem" {
		t.Fatalf("com a tabela, vendas_item deveria resolver pelo information_schema real: %+v", est)
	}
	if _, ok := diff.Missing["vendas_item"]; ok {
		t.Fatal("entidade isolada não entra em diff.Missing")
	}

	if _, err := db.ExecContext(ctx, "DROP TABLE public.vendas_item"); err != nil {
		t.Fatalf("DROP: %v", err)
	}
	rm2, diff2, err := Validate(ctx, db)
	if err != nil {
		t.Fatalf("Validate sem a tabela: %v", err)
	}
	if est2 := rm2.Isoladas["vendas_item"]; est2.OK || est2.Tabela != "" {
		t.Fatalf("sem a tabela, vendas_item fica desligada: %+v", est2)
	}
	if _, ok := diff2.Missing["vendas_item"]; ok {
		t.Fatal("sem a tabela, vendas_item continua fora de diff.Missing")
	}
}

// Fuso que EMULA o tzdata do PostgreSQL 9.3 da loja: America/Sao_Paulo com o horário de verão
// abolido em 2019 ainda ativo (outubro→fevereiro, -02). Com ele na sessão, qualquer conversão de
// fuso feita PELO POSTGRES desloca a borda de dezembro em 1 h — a armadilha do passo 0.
const fusoPG93 = "BRT3BRST,M10.3.0/0,M2.3.0/0"

func conectarComFusoPG93(t *testing.T) *sql.DB {
	t.Helper()
	ctx := context.Background()
	db, err := Connect(ctx, pg17(t)+"&timezone="+url.QueryEscape(fusoPG93))
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	// Controle: a armadilha está ARMADA (12:00 UTC de 15/12 = 10h na sessão, -02).
	var h string
	if err := db.QueryRowContext(ctx, `SELECT to_char('2026-12-15 12:00:00+00'::timestamptz, 'HH24')`).Scan(&h); err != nil || h != "10" {
		t.Fatalf("emulação do tzdata do 9.3 não armou (hora=%q err=%v) — o teste não provaria nada", h, err)
	}
	return db
}

func criarVendasItem(t *testing.T, db *sql.DB, tipoData string) {
	t.Helper()
	var slots []string
	for i := 1; i <= 6; i++ {
		slots = append(slots, fmt.Sprintf("corante%d varchar(10), qtd%d numeric(12,4)", i, i))
	}
	ddl := "DROP TABLE IF EXISTS public.vendas_item; CREATE TABLE public.vendas_item (id integer PRIMARY KEY, " +
		"data_dosagem " + tipoData + ", status varchar(20), nome_cor text, obs_dosagem text, " + strings.Join(slots, ", ") + ")"
	if _, err := db.Exec(ddl); err != nil {
		t.Fatalf("DDL: %v", err)
	}
}

func TestPG17_ExtractJanela(t *testing.T) {
	ctx := context.Background()
	db := conectarComFusoPG93(t)
	defer db.Close()
	criarVendasItem(t, db, "timestamp without time zone")
	_, err := db.Exec(`INSERT INTO public.vendas_item (id, data_dosagem, status, nome_cor, corante1, qtd1, corante2, qtd2) VALUES
		(1, '2026-12-04 00:00:00',        'dosada',  'AZUL', '12', 8.0865, '0', 0),
		(2, '2026-12-04 23:59:59.999999', 'dosada',  'AZUL', '5',  1.4630, '0', 0),
		(3, '2026-12-05 00:00:00',        'dosada',  'AZUL', '12', 1,      '0', 0),
		(4, '2026-12-03 23:59:59.999999', 'dosada',  'AZUL', '12', 1,      '0', 0),
		(5, '2026-12-04 12:00:00',        'a dosar', 'AZUL', '12', 1,      '0', 0),
		(11, '2026-07-10 00:00:00',        'dosada', 'X', '12', 1, '0', 0),
		(12, '2026-07-10 23:59:59.999999', 'dosada', 'X', '12', 1, '0', 0),
		(13, '2026-07-11 00:00:00',        'dosada', 'X', '12', 1, '0', 0)`)
	if err != nil {
		t.Fatalf("INSERT: %v", err)
	}
	rm, _, err := Validate(ctx, db)
	if err != nil || !rm.Isoladas["vendas_item"].OK {
		t.Fatalf("Validate: %v %+v", err, rm.Isoladas["vendas_item"])
	}
	ex := &pgExtractor{db: db, rm: rm}
	sp, _ := fusoSP()
	ids := func(desde, ate time.Time) (map[string]map[string]any, []string) {
		rows, err := ex.ExtractJanela(ctx, desde, ate)
		if err != nil {
			t.Fatalf("ExtractJanela: %v", err)
		}
		por := map[string]map[string]any{}
		var lista []string
		for _, r := range rows {
			por[r["id"].(string)] = r
			lista = append(lista, r["id"].(string))
		}
		sort.Strings(lista)
		return por, lista
	}

	// Dezembro: borda [00:00, 00:00) de SP pelas regras ATUAIS (-03), apesar da sessão em -02.
	dez, lista := ids(time.Date(2026, 12, 4, 0, 0, 0, 0, sp), time.Date(2026, 12, 5, 0, 0, 0, 0, sp))
	if strings.Join(lista, ",") != "1,2" {
		t.Fatalf("dezembro: esperava 1 (desde) e 2 (ate − 1 µs); o ate, a véspera, 'a dosar' e NULL ficam fora. Veio %v", lista)
	}
	if got := dez["2"]["data_dosagem"].(time.Time); !got.Equal(time.Date(2026, 12, 5, 2, 59, 59, 999999000, time.UTC)) {
		t.Fatalf("data_dosagem lida como hora de parede SP (-03): %s", got.UTC())
	}
	if dez["1"]["corante1"] != "12" || dez["1"]["qtd1ml"] != "8.0865" || dez["1"]["corante2"] != "0" {
		t.Fatalf("slots crus em texto: %+v", dez["1"])
	}
	if _, vazou := dez["1"]["nome_cor"]; vazou {
		t.Fatal("texto livre não é lido")
	}

	// Julho (sem horário de verão em nenhuma regra): controle da mesma borda.
	_, lista = ids(time.Date(2026, 7, 10, 0, 0, 0, 0, sp), time.Date(2026, 7, 11, 0, 0, 0, 0, sp))
	if strings.Join(lista, ",") != "11,12" {
		t.Fatalf("julho: esperava 11,12, veio %v", lista)
	}

	// 'dosada' sem data: fora de TODA janela → a extração falha fechada (não atesta cobertura).
	if _, err := db.Exec(`INSERT INTO public.vendas_item (id, data_dosagem, status, corante1, qtd1) VALUES (6, NULL, 'dosada', '12', 1)`); err != nil {
		t.Fatal(err)
	}
	if _, err := ex.ExtractJanela(ctx, time.Date(2026, 12, 4, 0, 0, 0, 0, sp), time.Date(2026, 12, 5, 0, 0, 0, 0, sp)); err == nil ||
		!strings.Contains(err.Error(), "data_dosagem NULL") {
		t.Fatalf("dosada sem data tem de falhar a extração, veio err=%v", err)
	}
	if _, err := db.Exec(`DELETE FROM public.vendas_item WHERE id = 6`); err != nil {
		t.Fatal(err)
	}

	// Tabela homônima VAZIA noutro schema na frente do search_path: a leitura continua em public.
	if _, err := db.Exec(`CREATE SCHEMA IF NOT EXISTS sombra; CREATE TABLE sombra.vendas_item (LIKE public.vendas_item);
		ALTER ROLE postgres SET search_path = sombra, public`); err != nil {
		t.Fatal(err)
	}
	db2 := conectarComFusoPG93(t)
	defer db2.Close()
	rows2, err := (&pgExtractor{db: db2, rm: rm}).ExtractJanela(ctx, time.Date(2026, 12, 4, 0, 0, 0, 0, sp), time.Date(2026, 12, 5, 0, 0, 0, 0, sp))
	if _, e := db.Exec(`ALTER ROLE postgres RESET search_path; DROP SCHEMA sombra CASCADE`); e != nil {
		t.Fatal(e)
	}
	if err != nil || len(rows2) != 2 {
		t.Fatalf("com sombra.vendas_item no search_path, a extração tem de ler public (2 linhas): %d, %v", len(rows2), err)
	}

	// Eixo com fuso: o to_char converteria pelo tzdata errado → recusa, fail-closed.
	if _, err := db.Exec(`ALTER TABLE public.vendas_item ALTER COLUMN data_dosagem TYPE timestamptz`); err != nil {
		t.Fatalf("ALTER: %v", err)
	}
	if _, err := ex.ExtractJanela(ctx, time.Date(2026, 12, 4, 0, 0, 0, 0, sp), time.Date(2026, 12, 5, 0, 0, 0, 0, sp)); err == nil {
		t.Fatal("data_dosagem timestamptz tem de ser recusada")
	}
	if _, err := db.Exec(`DROP TABLE public.vendas_item`); err != nil {
		t.Fatalf("DROP: %v", err)
	}
}

func TestPG17_CoranteCodigoDoCatalogo(t *testing.T) {
	ctx := context.Background()
	db, err := Connect(ctx, pg17(t))
	if err != nil {
		t.Fatalf("Connect: %v", err)
	}
	defer db.Close()
	_, err = db.Exec(`DROP TABLE IF EXISTS public.corante;
		CREATE TABLE public.corante (id integer PRIMARY KEY, codigo varchar(10), descricao text, data_alteracao timestamp);
		INSERT INTO public.corante VALUES (12, 'WP07', 'Amarelo', now()), (5, '', 'Sem código', now()), (3, NULL, 'Nulo', now())`)
	if err != nil {
		t.Fatalf("DDL: %v", err)
	}
	rm, _, err := Validate(ctx, db)
	if err != nil {
		t.Fatalf("Validate: %v", err)
	}
	// Pelo LoadLookups REAL (não pelo loader isolado): tirar a chamada de lá tem de ficar vermelho.
	lk, err := (&pgExtractor{db: db, rm: rm}).LoadLookups(ctx)
	if err != nil {
		t.Fatalf("LoadLookups: %v", err)
	}
	if lk.CoranteCodigo["12"] != "WP07" || len(lk.CoranteCodigo) != 1 || len(lk.CoranteIdent) != 3 {
		t.Fatalf("código só do catálogo e só quando existe: codigo=%v ident=%v", lk.CoranteCodigo, lk.CoranteIdent)
	}
	val, _, err := montarPreparacoes([]map[string]any{linhaVI("1", [2]any{"12", "2"}, [2]any{"5", "1"})}, lk)
	if err != nil || len(val) != 1 || *val[0].Itens[0].CodigoCoranteOrigem != "WP07" || val[0].Itens[1].CodigoCoranteOrigem != nil {
		t.Fatalf("id bruto + código do catálogo real: %+v err=%v", val, err)
	}
	if _, err := db.Exec(`DROP TABLE public.corante`); err != nil {
		t.Fatal(err)
	}
}
