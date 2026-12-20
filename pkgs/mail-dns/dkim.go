package main

import (
	"crypto"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"strings"
)

// DKIMSource is the sops secret a DKIM private key comes from.
type DKIMSource struct {
	SopsFile string `json:"sopsFile"`
	Key      string `json:"key"`
}

// resolveDKIM fills in each DKIM record's public key, derived from its sops
// private key, so DNS always matches the key the server signs with.
func resolveDKIM(records []Record) {
	for i, record := range records {
		if record.DKIM == nil {
			continue
		}
		var path strings.Builder
		for _, part := range strings.Split(record.DKIM.Key, "/") {
			fmt.Fprintf(&path, `[%q]`, part)
		}
		sops := exec.Command("sops", "--decrypt", "--extract", path.String(), record.DKIM.SopsFile)
		sops.Stderr = os.Stderr
		private, err := sops.Output()
		if err != nil {
			log.Fatalf("sops %s %s: %v", record.DKIM.SopsFile, record.DKIM.Key, err)
		}
		public, err := dkimPublicKey(private)
		if err != nil {
			log.Fatalf("%s %s: %v", record.DKIM.SopsFile, record.DKIM.Key, err)
		}
		records[i].Content = "v=DKIM1; k=rsa; p=" + base64.StdEncoding.EncodeToString(public)
	}
}

// dkimPublicKey is the DER public key (what DKIM's p= holds) of a PEM private key.
func dkimPublicKey(private []byte) ([]byte, error) {
	block, _ := pem.Decode(private)
	if block == nil {
		return nil, errors.New("not a PEM private key")
	}
	var key any
	var err error
	if block.Type == "RSA PRIVATE KEY" {
		key, err = x509.ParsePKCS1PrivateKey(block.Bytes)
	} else {
		key, err = x509.ParsePKCS8PrivateKey(block.Bytes)
	}
	if err != nil {
		return nil, err
	}
	signer, ok := key.(crypto.Signer)
	if !ok {
		return nil, fmt.Errorf("unsupported private key %T", key)
	}
	return x509.MarshalPKIXPublicKey(signer.Public())
}
