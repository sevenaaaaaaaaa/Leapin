package control

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"testing"

	"leapin.dev/windows/internal/runtime"
	"leapin.dev/windows/internal/webui"
)

func TestControlPlaneAuthAndEndpoints(t *testing.T) {
	root := t.TempDir()
	eng, err := runtime.NewEngine(root)
	if err != nil {
		t.Fatal(err)
	}
	// Use ephemeral ports so tests never conflict with a running Leapin instance.
	prof := eng.Profile()
	prof.General.MixedPort = 0
	prof.General.HTTPPort = 0
	prof.General.SOCKSPort = 0
	prof.DNS.ListenPort = 0
	if _, err := eng.UpdateProfile(prof); err != nil {
		t.Fatal(err)
	}
	if err := eng.Start(); err != nil {
		t.Fatal(err)
	}
	defer eng.Stop()

	srv, err := NewServer(eng, 0, false, webui.FS())
	if err != nil {
		t.Fatal(err)
	}
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}
	defer srv.Stop()

	base := fmt.Sprintf("http://127.0.0.1:%d", srv.Port())

	// 1. Unauthorized without token
	resp, err := http.Get(base + "/v1/status")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 401 {
		t.Fatalf("expected 401 without token, got %d", resp.StatusCode)
	}

	// 2. Authorized GET /v1/status
	req, _ := http.NewRequest("GET", base+"/v1/status", nil)
	req.Header.Set("Authorization", "Bearer "+srv.Token())
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	var st map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&st)
	resp.Body.Close()
	if resp.StatusCode != 200 || st["engineState"] != "running" {
		t.Fatalf("unexpected /v1/status: %d %+v", resp.StatusCode, st)
	}

	// 3. POST /v1/explain
	exBody := bytes.NewBufferString(`{"host":"doubleclick.net","port":443}`)
	req2, _ := http.NewRequest("POST", base+"/v1/explain", exBody)
	req2.Header.Set("X-Leapin-Token", srv.Token())
	resp2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatal(err)
	}
	var ex map[string]any
	_ = json.NewDecoder(resp2.Body).Decode(&ex)
	resp2.Body.Close()
	if resp2.StatusCode != 200 || ex["isBlocked"] != true {
		t.Fatalf("unexpected /v1/explain: %d %+v", resp2.StatusCode, ex)
	}

	// 4. Embedded UI served at /ui/
	uiResp, err := http.Get(base + "/ui/")
	if err != nil {
		t.Fatal(err)
	}
	uiResp.Body.Close()
	if uiResp.StatusCode != 200 {
		t.Fatalf("expected 200 for /ui/, got %d", uiResp.StatusCode)
	}
}
