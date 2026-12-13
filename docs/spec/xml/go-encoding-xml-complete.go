// Generator of go-encoding-xml-complete.txt: what Go's encoding/xml puts on the wire for a
// CompleteMultipartUpload whose part ETag is quoted, the way rclone sends it (M-313).
// Captured with go1.27.5 linux/amd64 in golang:alpine: `go run go-encoding-xml-complete.go`.
// Part 2 is not a real ETag; it collects the other characters EscapeText writes as references.
package main

import (
	"encoding/xml"
	"fmt"
)

type Part struct {
	PartNumber int
	ETag       string
}

type CompleteMultipartUpload struct {
	XMLName xml.Name `xml:"CompleteMultipartUpload"`
	Parts   []Part   `xml:"Part"`
}

func main() {
	b, _ := xml.Marshal(CompleteMultipartUpload{Parts: []Part{
		{1, "\"d41d8cd98f00b204e9800998ecf8427e\""},
		{2, "tab\there\nnl 'q' <&>"},
	}})
	fmt.Println(string(b))
}
