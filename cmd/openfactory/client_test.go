package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/openfactory-org/openfactory/pkg/sdk"
)

// writeJSONLine must emit one line per value, even when the value contains
// newlines, so the output stays valid JSONL.
func TestWriteJSONLine(t *testing.T) {
	var out bytes.Buffer
	msgs := []sdk.RunMessage{
		{ID: "m1", RunID: "r1", Seq: 1, Role: "assistant", Content: "first\nsecond"},
		{ID: "m2", RunID: "r1", Seq: 2, Role: "log", Content: "done"},
	}
	for _, m := range msgs {
		if err := writeJSONLine(&out, m); err != nil {
			t.Fatal(err)
		}
	}
	lines := strings.Split(strings.TrimSuffix(out.String(), "\n"), "\n")
	if len(lines) != len(msgs) {
		t.Fatalf("got %d lines, want %d:\n%s", len(lines), len(msgs), out.String())
	}
	for i, line := range lines {
		var got sdk.RunMessage
		if err := json.Unmarshal([]byte(line), &got); err != nil {
			t.Fatalf("line %d is not JSON: %v: %q", i, err, line)
		}
		if got.ID != msgs[i].ID || got.Content != msgs[i].Content {
			t.Errorf("line %d = %+v, want %+v", i, got, msgs[i])
		}
	}
}

func TestRunLogEndJSON(t *testing.T) {
	var out bytes.Buffer
	if err := writeJSONLine(&out, runLogEnd{RunID: "r1", State: "blocked"}); err != nil {
		t.Fatal(err)
	}
	if got, want := strings.TrimSpace(out.String()), `{"run_id":"r1","state":"blocked"}`; got != want {
		t.Fatalf("runLogEnd = %q, want %q", got, want)
	}
}

func TestStreamLogsJSON(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case strings.HasSuffix(r.URL.Path, "/messages"):
			if r.URL.Query().Get("after") == "2" {
				_, _ = io.WriteString(w, `{"messages":[],"has_more":false}`)
				return
			}
			_, _ = io.WriteString(w, `{"messages":[
				{"id":"m1","run_id":"r1","seq":1,"role":"assistant","content":"hello","created_at":"2026-01-01T10:00:00Z"},
				{"id":"m2","run_id":"r1","seq":2,"role":"log","content":"step\none","created_at":"2026-01-01T10:00:01Z"}
			],"has_more":false}`)
		case strings.HasSuffix(r.URL.Path, "/runs/r1"):
			_, _ = io.WriteString(w, `{"run_id":"r1","state":"`+sdk.StateSucceeded+`"}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	c := sdk.NewClient(srv.URL, "k", sdk.WithMaxRetries(0))
	ctx := context.Background()

	t.Run("array", func(t *testing.T) {
		var out bytes.Buffer
		if err := streamLogs(ctx, &out, c, "r1", false, true); err != nil {
			t.Fatal(err)
		}
		var msgs []sdk.RunMessage
		if err := json.Unmarshal(out.Bytes(), &msgs); err != nil {
			t.Fatalf("output is not a JSON array: %v:\n%s", err, out.String())
		}
		if len(msgs) != 2 || msgs[0].ID != "m1" || msgs[1].ID != "m2" {
			t.Fatalf("messages = %+v", msgs)
		}
	})

	t.Run("follow", func(t *testing.T) {
		var out bytes.Buffer
		if err := streamLogs(ctx, &out, c, "r1", true, true); err != nil {
			t.Fatal(err)
		}
		lines := strings.Split(strings.TrimSuffix(out.String(), "\n"), "\n")
		if len(lines) != 3 {
			t.Fatalf("got %d lines, want 3:\n%s", len(lines), out.String())
		}
		var last runLogEnd
		if err := json.Unmarshal([]byte(lines[2]), &last); err != nil {
			t.Fatalf("last line is not JSON: %v: %q", err, lines[2])
		}
		if last.RunID != "r1" || last.State != sdk.StateSucceeded {
			t.Fatalf("last = %+v", last)
		}
		for i, line := range lines[:2] {
			var m sdk.RunMessage
			if err := json.Unmarshal([]byte(line), &m); err != nil {
				t.Fatalf("line %d is not JSON: %v: %q", i, err, line)
			}
		}
	})
}

func TestStreamLogsJSONEmptyArray(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"messages":[],"has_more":false}`)
	}))
	defer srv.Close()
	var out bytes.Buffer
	if err := streamLogs(context.Background(), &out, sdk.NewClient(srv.URL, "k", sdk.WithMaxRetries(0)), "r1", false, true); err != nil {
		t.Fatal(err)
	}
	if got := strings.TrimSpace(out.String()); got != "[]" {
		t.Fatalf("empty transcript = %q, want []", got)
	}
}

func TestInboxListJSONEmpty(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/inbox" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"items":[],"page_info":{"has_next_page":false}}`)
	}))
	defer srv.Close()
	var out bytes.Buffer
	root := newRootCmd()
	root.SetOut(&out)
	root.SetErr(io.Discard)
	root.SetArgs([]string{"--server", srv.URL, "--api-key", "of_test", "inbox", "list", "-o", "json"})
	if err := root.Execute(); err != nil {
		t.Fatal(err)
	}
	if got := strings.TrimSpace(out.String()); got != "[]" {
		t.Fatalf("empty inbox = %q, want []", got)
	}
}
