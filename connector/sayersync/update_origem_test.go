package main

// Fixação da origem do binário (urlBinarioEsperada / clienteSemRedirectExterno) e o resgate do
// exe ausente — revisão Fable + Codex de 2026-12-04: antes, quem escrevesse o manifest apontava a
// loja para qualquer servidor (url livre, redirect seguido) e o sha vinha do mesmo manifest.

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const manifestProd = "https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync/manifest.json"

func TestUrlBinarioEsperada(t *testing.T) {
	casos := []struct {
		nome, manifest, versao, quer, erro string
	}{
		{nome: "prod", manifest: manifestProd, versao: "0.3.1",
			quer: "https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync/sayersync-0.3.1.exe"},
		{nome: "query_e_fragmento_descartados", manifest: manifestProd + "?v=1#x", versao: "1.0.0",
			quer: "https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync/sayersync-1.0.0.exe"},
		{nome: "http_recusado", manifest: strings.Replace(manifestProd, "https", "http", 1), versao: "1.0.0", erro: "não é https"},
		{nome: "outro_esquema", manifest: "file:///C:/sayersync/manifest.json", versao: "1.0.0", erro: "não é https"},
		{nome: "sem_host", manifest: "https:///releases/manifest.json", versao: "1.0.0", erro: "sem host"},
		{nome: "userinfo", manifest: "https://x:y@fzvklzpomgnyikkfkzai.supabase.co/m.json", versao: "1.0.0", erro: "sem host"},
		{nome: "versao_com_v", manifest: manifestProd, versao: "v1.0.0", erro: "semver"},
		{nome: "versao_traversal", manifest: manifestProd, versao: "../../x", erro: "semver"},
		{nome: "versao_zero_esquerda", manifest: manifestProd, versao: "1.0.01", erro: "semver"},
	}
	for _, c := range casos {
		t.Run(c.nome, func(t *testing.T) {
			got, err := urlBinarioEsperada(c.manifest, c.versao)
			if c.erro != "" {
				if err == nil || !strings.Contains(err.Error(), c.erro) {
					t.Fatalf("esperava erro contendo %q, veio got=%q err=%v", c.erro, got, err)
				}
				return
			}
			if err != nil || got != c.quer {
				t.Fatalf("got=%q err=%v, quer %q", got, err, c.quer)
			}
		})
	}
}

// doUpdate com manifest adulterado: recusa ANTES de baixar e não toca no exe.
func TestDoUpdate_urlForaDaOrigem_recusada(t *testing.T) {
	casos := []struct {
		nome     string
		adultera func(base string, m *UpdateManifest)
	}{
		{"outro_host", func(base string, m *UpdateManifest) { m.URL = "https://atacante.example/sayersync-999.0.0.exe" }},
		{"outra_pasta_mesmo_host", func(base string, m *UpdateManifest) { m.URL = base + "/releases/outra/sayersync-999.0.0.exe" }},
		{"nome_de_outra_versao", func(base string, m *UpdateManifest) { m.URL = base + "/releases/sayersync/sayersync-998.0.0.exe" }},
		{"query_extra", func(base string, m *UpdateManifest) { m.URL += "?x=1" }},
	}
	for _, c := range casos {
		t.Run(c.nome, func(t *testing.T) {
			exe := withFakeExe(t, "OLD")
			bin := []byte("NEW")
			url := serveRelease(t, "999.0.0", sha256Hex(bin), bin, c.adultera)

			installed, err := doUpdate(context.Background(), &Config{UpdateManifestURL: url}, &State{})
			if installed || err == nil || !strings.Contains(err.Error(), "url do binário recusada") {
				t.Fatalf("esperava recusa da url; installed=%v err=%v", installed, err)
			}
			if got, _ := os.ReadFile(exe); string(got) != "OLD" {
				t.Errorf("exe trocado: %q", got)
			}
		})
	}
}

// Controle positivo do caso acima: o MESMO servidor, sem adulterar, instala. Sem ele a recusa
// poderia estar vindo de outra coisa (servidor mal montado) e o teste acima seria verde-falso.
func TestDoUpdate_urlNaOrigem_instala(t *testing.T) {
	exe := withFakeExe(t, "OLD")
	bin := []byte("NEW")
	url := serveRelease(t, "999.0.0", sha256Hex(bin), bin, nil)

	installed, err := doUpdate(context.Background(), &Config{UpdateManifestURL: url}, &State{})
	if !installed || err != nil {
		t.Fatalf("esperava instalar; installed=%v err=%v", installed, err)
	}
	if got, _ := os.ReadFile(exe); string(got) != "NEW" {
		t.Errorf("exe = %q, quer NEW", got)
	}
}

// Sem permitirHTTPNoTeste, uma update_manifest_url http é recusada (falha fechada em produção).
func TestDoUpdate_manifestHTTP_recusadoEmProducao(t *testing.T) {
	exe := withFakeExe(t, "OLD")
	bin := []byte("NEW")
	url := serveRelease(t, "999.0.0", sha256Hex(bin), bin, nil)
	urlReleaseExigeHTTPS = true // serveRelease desligou; o Cleanup dele restaura o original

	installed, err := doUpdate(context.Background(), &Config{UpdateManifestURL: url}, &State{})
	if installed || err == nil || !strings.Contains(err.Error(), "não é https") {
		t.Fatalf("esperava recusa por http; installed=%v err=%v", installed, err)
	}
	if got, _ := os.ReadFile(exe); string(got) != "OLD" {
		t.Errorf("exe trocado: %q", got)
	}
}

func TestDownloadBinary_redirect(t *testing.T) {
	destino := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("BINARIO"))
	}))
	defer destino.Close()

	mux := http.NewServeMux()
	mux.HandleFunc("/fora", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, destino.URL+"/x.exe", http.StatusFound)
	})
	mux.HandleFunc("/dentro", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/final", http.StatusFound)
	})
	mux.HandleFunc("/final", func(w http.ResponseWriter, r *http.Request) { _, _ = w.Write([]byte("OK")) })
	origem := httptest.NewServer(mux)
	defer origem.Close()

	if _, err := downloadBinary(context.Background(), origem.URL+"/fora"); err == nil ||
		!strings.Contains(err.Error(), "outra origem recusado") {
		t.Errorf("redirect para outro host deveria ser recusado, err=%v", err)
	}
	got, err := downloadBinary(context.Background(), origem.URL+"/dentro")
	if err != nil || string(got) != "OK" {
		t.Errorf("redirect na mesma origem deveria funcionar: got=%q err=%v", got, err)
	}
}

// ─── resgatarExeAusente ───

func TestResgatarExeAusente_exePresente_naoMexe(t *testing.T) {
	exe := exeComPrev(t)
	resgatarExeAusente()
	if got, _ := os.ReadFile(exe); string(got) != "ATUAL" {
		t.Errorf("exe presente não pode ser trocado (downgrade): %q", got)
	}
	if got, _ := os.ReadFile(exe + ".prev"); string(got) != "ANTIGO" {
		t.Errorf(".prev mexido: %q", got)
	}
}

func TestResgatarExeAusente_exeAusente_devolvePrev(t *testing.T) {
	exe := exeComPrev(t)
	if err := os.Remove(exe); err != nil {
		t.Fatal(err)
	}
	resgatarExeAusente()
	if got, _ := os.ReadFile(exe); string(got) != "ANTIGO" {
		t.Errorf("exe ausente deveria receber o .prev: %q", got)
	}
}

func TestResgatarExeAusente_semPrev_naoQuebra(t *testing.T) {
	dir := t.TempDir()
	exe := filepath.Join(dir, "sayersync.exe")
	orig := executablePath
	executablePath = func() (string, error) { return exe, nil }
	t.Cleanup(func() { executablePath = orig })

	resgatarExeAusente() // só loga
	if _, err := os.Stat(exe); !os.IsNotExist(err) {
		t.Errorf("sem .prev não deveria criar exe: %v", err)
	}
}

// Ponta a ponta: a troca interrompida deixou o exe ausente; a próxima falha de update devolve o .prev.
func TestCheckAndApplyUpdate_falha_comExeAusente_resgata(t *testing.T) {
	exe := exeComPrev(t)
	if err := os.Remove(exe); err != nil {
		t.Fatal(err)
	}
	withRecordedRestart(t)
	url := serveRelease(t, "999.0.0", sha256Hex([]byte("outro")), []byte("NEW"), nil) // sha errado → falha

	st := &State{}
	CheckAndApplyUpdate(context.Background(), &Config{UpdateManifestURL: url}, st)

	if st.UpdateFailCount != 1 {
		t.Errorf("UpdateFailCount = %d, quer 1", st.UpdateFailCount)
	}
	if got, _ := os.ReadFile(exe); string(got) != "ANTIGO" {
		t.Errorf("exe ausente deveria ter sido resgatado do .prev: %q", got)
	}
}
