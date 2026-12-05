package assinatura

import (
	"crypto/ed25519"
	"encoding/base64"
	"testing"
)

// Vetor FIXO, independente de Mensagem: os bytes assinados são contrato com os conectores já
// instalados. Mudar domínio, ordem dos campos ou o "\n" final quebraria toda loja em silêncio —
// produtor e consumidor usando a MESMA função ficariam verdes juntos.
func TestMensagem_vetorFixo(t *testing.T) {
	const sha = "9a9423ceab25354c7afddc9dab6068643354b8d15ed0c711d31f7cf59c699860"
	const url = "https://fzvklzpomgnyikkfkzai.supabase.co/storage/v1/object/public/releases/sayersync/sayersync-0.3.2.exe"
	esperada := "sayersync-manifest-v1\n0.3.2\n" + sha + "\n" + url + "\n"
	got, err := Mensagem("0.3.2", sha, url)
	if err != nil || string(got) != esperada {
		t.Fatalf("mensagem canônica mudou:\n got %q\nwant %q (err=%v)", got, esperada, err)
	}
	semente := []byte("sayersync-teste-chave-ci-000000!")
	sig, _ := Assinar(semente, "0.3.2", sha, url)
	direta := base64.StdEncoding.EncodeToString(ed25519.Sign(ed25519.NewKeyFromSeed(semente), []byte(esperada)))
	if sig != direta {
		t.Fatal("Assinar não assina exatamente a mensagem canônica")
	}
	pub := ed25519.NewKeyFromSeed(semente).Public().(ed25519.PublicKey)
	if err := Verificar([]ed25519.PublicKey{pub}, "0.3.2", sha, url, direta); err != nil {
		t.Fatalf("Verificar recusou a assinatura do vetor fixo: %v", err)
	}
}

func TestVerificar_grafiasAlternativas(t *testing.T) {
	const sha = "9a9423ceab25354c7afddc9dab6068643354b8d15ed0c711d31f7cf59c699860"
	const url = "https://h.example/sayersync-0.3.2.exe"
	semente := []byte("sayersync-teste-chave-ci-000000!")
	pub := ed25519.NewKeyFromSeed(semente).Public().(ed25519.PublicKey)
	sig, _ := Assinar(semente, "0.3.2", sha, url)
	for nome, s := range map[string]string{
		"quebra_de_linha": sig[:40] + "\n" + sig[40:],
		"cr_no_fim":       sig + "\r",
		"sem_padding":     sig[:len(sig)-2],
	} {
		if err := Verificar([]ed25519.PublicKey{pub}, "0.3.2", sha, url, s); err == nil {
			t.Errorf("%s: grafia alternativa da sig foi aceita", nome)
		}
	}
	for nome, campos := range map[string][3]string{
		"versao_trocada": {"0.3.3", sha, url},
		"url_trocada":    {"0.3.2", sha, "https://h.example/sayersync-0.3.2.exe?x"},
		"sha_maiusculo":  {"0.3.2", "9A9423CEAB25354C7AFDDC9DAB6068643354B8D15ED0C711D31F7CF59C699860", url},
	} {
		if err := Verificar([]ed25519.PublicKey{pub}, campos[0], campos[1], campos[2], sig); err == nil {
			t.Errorf("%s: assinatura aceita para outros campos", nome)
		}
	}
}

func TestDecodificarChaves(t *testing.T) {
	pub := base64.StdEncoding.EncodeToString(ed25519.NewKeyFromSeed([]byte("sayersync-teste-chave-ci-000000!")).Public().(ed25519.PublicKey))
	if _, err := DecodificarChaves([]string{pub, pub[:20] + "\n" + pub[20:]}); err == nil {
		t.Error("a mesma chave em outra grafia passou como segunda chave")
	}
	if _, err := DecodificarChaves([]string{pub, pub}); err == nil {
		t.Error("chave repetida aceita")
	}
	if _, err := DecodificarChaves([]string{"curta=="}); err == nil {
		t.Error("chave curta aceita")
	}
	if ks, err := DecodificarChaves([]string{pub}); err != nil || len(ks) != 1 {
		t.Fatalf("chave válida recusada: %v", err)
	}
}
