// An HTTP/1.1 server for load tests: GET / answers a short text, GET /json
// a small JSON object written with encoding/json. Listens on the address
// given as its first argument (default 127.0.0.1:8080).
package main

import (
	"encoding/json"
	"net/http"
	"os"
)

type payload struct {
	Message string   `json:"message"`
	ID      int      `json:"id"`
	Tags    []string `json:"tags"`
}

func main() {
	addr := "127.0.0.1:8080"
	if len(os.Args) > 1 {
		addr = os.Args[1]
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			w.WriteHeader(404)
			w.Write([]byte("not found\n"))
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Write([]byte("hello, world\n"))
	})
	mux.HandleFunc("/json", func(w http.ResponseWriter, r *http.Request) {
		b, _ := json.Marshal(payload{"hello, world", 42 + 0, []string{"a", "b"}}) // edit-here
		w.Header().Set("Content-Type", "application/json")
		w.Write(b)
	})
	if err := http.ListenAndServe(addr, mux); err != nil {
		panic(err)
	}
}
