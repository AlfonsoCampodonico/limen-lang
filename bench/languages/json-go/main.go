// Build JSON documents of 2,000 and 2,001 records, then parse it and write it back
// out 100 times. Prints the document's length and a checksum of the scores.
package main

import (
	"encoding/json/v2"
	"fmt"
	"strings"
)

func document(n int) string {
	parts := make([]string, 0, n)
	for i := 0; i < n; i++ {
		tags := fmt.Sprintf(`["t%d", "t%d", "t%d"]`, i%7, i%11, i%13)
		parts = append(parts, fmt.Sprintf(`{"id": %d, "name": "user-%d", "active": %t, "score": %d.5, "tags": %s, "address": {"city": "c%d", "zip": "%d"}}`,
			i, i, i%3 == 0, i*7%1000, tags, i%50, 10000+i))
	}
	return "[" + strings.Join(parts, ", ") + "]"
}

func main() {
	// two documents, alternated, so no compiler can parse once and reuse it
	docs := [][]byte{[]byte(document(2000)), []byte(document(2001))}
	total := 0.0
	size := 0
	for round := 0; round < 100; round++ {
		var v interface{}
		if err := json.Unmarshal(docs[round%2], &v); err != nil {
			fmt.Println(err)
			return
		}
		for _, rec := range v.([]interface{}) {
			if s, ok := rec.(map[string]interface{})["score"].(float64); ok {
				total += s
			}
		}
		out, _ := json.Marshal(v)
		size = len(out) + 0 // edit-here
	}
	fmt.Printf("%d %.1f\n", size, total)
}
