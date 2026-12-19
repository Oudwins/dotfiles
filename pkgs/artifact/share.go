// The toolbar's temporary public links to a version, for people off the
// tailnet. This side decides what may be shared (a version that exists and
// hasn't expired) and who asked; the share service (pkgs/share), on its own
// Unix socket, keeps a copy of the version's files and decides how they get
// public, at what URL, for how long and when they stop. Each share carries the
// artifact, version and login as labels, which is how the toolbar's list is
// filtered.
package main

import (
	"archive/tar"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// toolbarShare is a share as the toolbar shows it.
type toolbarShare struct {
	ID      string    `json:"id"`
	Version int       `json:"version"`
	URL     string    `json:"url"`
	Expires time.Time `json:"expires"`
	By      string    `json:"by"`
}

// serviceShare is a share as the share service answers it.
type serviceShare struct {
	ID      string            `json:"id"`
	URL     string            `json:"url"`
	Expires time.Time         `json:"expires"`
	Labels  map[string]string `json:"labels"`
}

func (sh serviceShare) forToolbar() toolbarShare {
	version, _ := strconv.Atoi(sh.Labels["version"])
	return toolbarShare{ID: sh.ID, Version: version, URL: sh.URL, Expires: sh.Expires, By: sh.Labels["by"]}
}

// shareClient talks HTTP to the share service's socket. Starting a share
// waits for its tunnel, so there's no overall timeout.
func shareClient(socket string) *http.Client {
	return &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{Timeout: 5 * time.Second}).DialContext(ctx, "unix", socket)
		},
	}}
}

// shareCall sends a request to the share service and decodes its answer
// into value; the service's refusals reach the toolbar as they are.
func (s *server) shareCall(r *http.Request, method, target string, body io.Reader, value any) error {
	if s.shareAPI == nil {
		return errStatus(http.StatusNotFound, "sharing is off on this host")
	}
	request, err := http.NewRequestWithContext(r.Context(), method, "http://share"+target, body)
	if err != nil {
		return err
	}
	request.Header.Set("Content-Type", "application/x-tar")
	response, err := s.shareAPI.Do(request)
	if err != nil {
		return errStatus(http.StatusServiceUnavailable, "the share service isn't running")
	}
	defer response.Body.Close()
	if response.StatusCode/100 != 2 {
		message, _ := io.ReadAll(io.LimitReader(response.Body, 4096))
		return errStatus(response.StatusCode, "%s", strings.TrimSpace(string(message)))
	}
	if value == nil {
		return nil
	}
	return json.NewDecoder(response.Body).Decode(value)
}

// shares lists the running shares of an artifact.
func (s *server) shares(r *http.Request, id string) ([]toolbarShare, error) {
	var all []serviceShare
	if err := s.shareCall(r, http.MethodGet, "/shares", nil, &all); err != nil {
		return nil, err
	}
	listed := []toolbarShare{}
	for _, sh := range all {
		if sh.Labels["artifact"] == id {
			listed = append(listed, sh.forToolbar())
		}
	}
	return listed, nil
}

// startShare shares version n of id for hours: it streams the version's files
// from the bucket to the share service, as a tar.
func (s *server) startShare(r *http.Request, id string, n, hours int, by string) (toolbarShare, error) {
	if s.shareAPI == nil {
		return toolbarShare{}, errStatus(http.StatusNotFound, "sharing is off on this host")
	}
	state, err := s.load(id)
	if err != nil {
		return toolbarShare{}, err
	}
	state = s.present(state)
	var v *version
	for index := range state.Versions {
		if state.Versions[index].N == n && !state.Versions[index].Expired {
			v = &state.Versions[index]
		}
	}
	if v == nil {
		return toolbarShare{}, errStatus(http.StatusBadRequest, "no version %d", n)
	}
	entry := v.Entry
	if entry == "" && len(v.Files) > 0 && !strings.HasSuffix(v.Files[0].Path, "index.html") {
		entry = v.Files[0].Path
	}
	query := url.Values{"hours": {strconv.Itoa(hours)}, "entry": {entry},
		"label": {"artifact=" + id, "version=" + strconv.Itoa(n), "by=" + by}}

	files, archive := io.Pipe()
	go func() {
		archive.CloseWithError(s.tarVersion(r, archive, id, n, v.Files))
	}()
	var created serviceShare
	err = s.shareCall(r, http.MethodPost, "/shares?"+query.Encode(), files, &created)
	files.Close()
	if err != nil {
		return toolbarShare{}, err
	}
	return created.forToolbar(), nil
}

// tarVersion writes a version's files from the bucket to w as a tar.
func (s *server) tarVersion(r *http.Request, w io.Writer, id string, n int, files []listedFile) error {
	archive := tar.NewWriter(w)
	for _, file := range files {
		request, err := s.storageRequest(r, http.MethodGet, fmt.Sprintf("%s/@%d/%s", id, n, file.Path), "", nil)
		if err != nil {
			return err
		}
		request.Header.Set("X-Amz-Content-Sha256", emptySHA256)
		sign(request, s.accessKey, s.secretKey, s.region, time.Now())
		response, err := s.client.Do(request)
		if err != nil {
			return err
		}
		if response.StatusCode != http.StatusOK || response.ContentLength < 0 {
			response.Body.Close()
			return fmt.Errorf("storage answered %s for %s", response.Status, file.Path)
		}
		err = archive.WriteHeader(&tar.Header{Name: file.Path, Mode: 0o644, Size: response.ContentLength, Typeflag: tar.TypeReg})
		if err == nil {
			_, err = io.Copy(archive, response.Body)
		}
		response.Body.Close()
		if err != nil {
			return err
		}
	}
	return archive.Close()
}

// revokeShare stops a share of id.
func (s *server) revokeShare(r *http.Request, id, shareID string) error {
	listed, err := s.shares(r, id)
	if err != nil {
		return err
	}
	for _, sh := range listed {
		if sh.ID == shareID {
			return s.shareCall(r, http.MethodDelete, "/shares/"+url.PathEscape(shareID), nil, nil)
		}
	}
	return errStatus(http.StatusNotFound, "no share %s", shareID)
}
