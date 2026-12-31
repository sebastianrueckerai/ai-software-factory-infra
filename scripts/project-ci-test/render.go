// Command render prints a file of a project template as factoryd renders it
// for the project demo: render FILE [ENVIRONMENT PATH...].
package main

import (
	"log"
	"os"
	"path/filepath"
	"strings"
	"text/template"
)

func main() {
	namespaces := map[string]string{}
	for _, env := range os.Args[2:] {
		namespaces[env] = "demo-" + strings.TrimPrefix(env, "deploy/")
	}
	t := template.Must(template.New(filepath.Base(os.Args[1])).Delims("[[", "]]").Option("missingkey=error").ParseFiles(os.Args[1]))
	if err := t.Execute(os.Stdout, map[string]any{"Name": "demo", "Repository": "demo/demo", "Image": "git.example/demo/demo", "Namespaces": namespaces}); err != nil {
		log.Fatal(err)
	}
}
