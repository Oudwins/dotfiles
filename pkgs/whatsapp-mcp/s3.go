package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"
)

// Bucket is the S3 bucket media passes through: received media is put there
// for Hermes to fetch, and Hermes puts files there to send.
type Bucket struct {
	endpoint  *url.URL
	name      string
	accessKey string
	secretKey string
}

const region = "us-east-1"

func (b *Bucket) request(ctx context.Context, method, key string, body []byte) (*http.Request, error) {
	target := *b.endpoint
	target.Path = "/" + b.name + "/" + key
	target.RawPath = "/" + escapePath(b.name+"/"+key)
	request, err := http.NewRequestWithContext(ctx, method, target.String(), bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	if body == nil {
		request.Body = http.NoBody
	}
	hash := sha256.Sum256(body)
	request.Header.Set("X-Amz-Content-Sha256", hex.EncodeToString(hash[:]))
	return request, nil
}

func (b *Bucket) do(request *http.Request) (*http.Response, error) {
	sign(request, b.accessKey, b.secretKey, region, time.Now())
	return http.DefaultClient.Do(request)
}

func (b *Bucket) Put(ctx context.Context, key, contentType string, data []byte) error {
	request, err := b.request(ctx, http.MethodPut, key, data)
	if err != nil {
		return err
	}
	request.Header.Set("Content-Type", contentType)
	response, err := b.do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode/100 != 2 {
		message, _ := io.ReadAll(io.LimitReader(response.Body, 4096))
		return fmt.Errorf("put %s: %s: %s", key, response.Status, message)
	}
	return nil
}

// Get reads at most max bytes of an object.
func (b *Bucket) Get(ctx context.Context, key string, max int64) ([]byte, error) {
	request, err := b.request(ctx, http.MethodGet, key, nil)
	if err != nil {
		return nil, err
	}
	response, err := b.do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("get %s from the %s bucket: %s", key, b.name, response.Status)
	}
	return readAtMost(response.Body, max)
}

func (b *Bucket) Exists(ctx context.Context, key string) (bool, error) {
	request, err := b.request(ctx, http.MethodHead, key, nil)
	if err != nil {
		return false, err
	}
	response, err := b.do(request)
	if err != nil {
		return false, err
	}
	response.Body.Close()
	switch response.StatusCode {
	case http.StatusOK:
		return true, nil
	case http.StatusNotFound:
		return false, nil
	}
	return false, fmt.Errorf("head %s: %s", key, response.Status)
}

// escapePath percent-encodes every byte of each segment except SigV4's
// unreserved characters, so the path sent is the one signed.
func escapePath(key string) string {
	segments := strings.Split(key, "/")
	for index, segment := range segments {
		var escaped strings.Builder
		for _, char := range []byte(segment) {
			if 'A' <= char && char <= 'Z' || 'a' <= char && char <= 'z' || '0' <= char && char <= '9' || strings.IndexByte("-_.~", char) >= 0 {
				escaped.WriteByte(char)
			} else {
				fmt.Fprintf(&escaped, "%%%02X", char)
			}
		}
		segments[index] = escaped.String()
	}
	return strings.Join(segments, "/")
}

// sign adds an AWS Signature Version 4 for S3, covering the host and every
// header already set. X-Amz-Content-Sha256 must already hold the payload hash.
func sign(request *http.Request, accessKey, secretKey, region string, now time.Time) {
	timestamp := now.UTC().Format("20060102T150405Z")
	date := timestamp[:8]
	request.Header.Set("X-Amz-Date", timestamp)

	headers := map[string]string{"host": request.URL.Host}
	for name, values := range request.Header {
		headers[strings.ToLower(name)] = strings.TrimSpace(strings.Join(values, ","))
	}
	names := slices.Sorted(maps.Keys(headers))
	var canonicalHeaders strings.Builder
	for _, name := range names {
		canonicalHeaders.WriteString(name + ":" + headers[name] + "\n")
	}
	signedHeaders := strings.Join(names, ";")

	canonicalRequest := strings.Join([]string{
		request.Method,
		request.URL.EscapedPath(),
		request.URL.RawQuery,
		canonicalHeaders.String(),
		signedHeaders,
		request.Header.Get("X-Amz-Content-Sha256"),
	}, "\n")
	scope := date + "/" + region + "/s3/aws4_request"
	hash := sha256.Sum256([]byte(canonicalRequest))
	stringToSign := "AWS4-HMAC-SHA256\n" + timestamp + "\n" + scope + "\n" + hex.EncodeToString(hash[:])

	key := []byte("AWS4" + secretKey)
	for _, part := range []string{date, region, "s3", "aws4_request"} {
		key = hmacSHA256(key, part)
	}
	signature := hex.EncodeToString(hmacSHA256(key, stringToSign))
	request.Header.Set("Authorization", fmt.Sprintf(
		"AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		accessKey, scope, signedHeaders, signature,
	))
}

func hmacSHA256(key []byte, data string) []byte {
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(data))
	return mac.Sum(nil)
}
