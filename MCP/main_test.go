package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

func TestRecordingAndEditingToolsAreDiscoverable(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	serverTransport, clientTransport := mcp.NewInMemoryTransports()
	server, err := newServer("unused.sock").Connect(ctx, serverTransport, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	client := mcp.NewClient(&mcp.Implementation{Name: "mcp-contract-test", Version: "1"}, nil)
	session, err := client.Connect(ctx, clientTransport, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer session.Close()
	list, err := session.ListTools(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"start_recording": "target_id", "recording_status": "recording_id",
		"pause_recording": "recording_id", "resume_recording": "recording_id", "stop_recording": "recording_id",
		"open_video": "filename", "inspect_video": "video_id", "trim_video": "source_end", "render_video": "edit",
		"join_videos": "segments", "transcribe_video": "video_id",
	}
	for _, tool := range list.Tools {
		field, exists := want[tool.Name]
		if !exists {
			continue
		}
		data, err := json.Marshal(tool.InputSchema)
		if err != nil {
			t.Fatal(err)
		}
		var contract struct{ Required []string }
		if err := json.Unmarshal(data, &contract); err != nil {
			t.Fatal(err)
		}
		for _, name := range contract.Required {
			if name == field {
				delete(want, tool.Name)
				break
			}
		}
	}
	if len(want) != 0 {
		t.Fatalf("missing tools or required arguments: %v", want)
	}
}

func TestPreviewImageIsOnlyReturnedByPreviewTool(t *testing.T) {
	for _, method := range []string{"preview_screenshot", "take_screenshot"} {
		t.Run(method, func(t *testing.T) {
			// Darwin Unix socket paths must fit in sockaddr_un.sun_path.
			dir, err := os.MkdirTemp("/tmp", "sakura-mcp-test-")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = os.RemoveAll(dir) })
			path := filepath.Join(dir, "screen.sock")
			listener, err := net.Listen("unix", path)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = listener.Close() })
			done := make(chan error, 1)
			go func() {
				conn, err := listener.Accept()
				if err != nil {
					done <- err
					return
				}
				defer conn.Close()
				var request map[string]string
				if err := json.NewDecoder(bufio.NewReader(conn)).Decode(&request); err != nil {
					done <- err
					return
				}
				if request["method"] != method {
					done <- fmt.Errorf("bridge method = %q, want %q", request["method"], method)
					return
				}
				_, err = fmt.Fprintln(conn, `{"result":{"image_base64":"YWJj","width":20,"height":10}}`)
				done <- err
			}()
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			result := call(ctx, path, method, json.RawMessage(`{"method":"forged_method"}`))
			select {
			case err := <-done:
				if err != nil {
					t.Fatal(err)
				}
			case <-ctx.Done():
				t.Fatal(ctx.Err())
			}
			if method == "take_screenshot" {
				if !result.IsError || result.StructuredContent != nil {
					t.Fatalf("unexpected image accepted by take_screenshot: %+v", result)
				}
				return
			}
			if result.IsError || len(result.Content) != 2 {
				t.Fatalf("unexpected preview result: %+v", result)
			}
			image, ok := result.Content[0].(*mcp.ImageContent)
			if !ok || string(image.Data) != "abc" || image.MIMEType != "image/jpeg" {
				t.Fatalf("unexpected preview image: %+v", result.Content[0])
			}
			if _, present := result.StructuredContent.(map[string]json.RawMessage)["image_base64"]; present {
				t.Fatal("image bytes should not also be returned as JSON")
			}
		})
	}
}
