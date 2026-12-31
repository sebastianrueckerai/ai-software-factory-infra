module "[[.Image]]"

go 1.25.0

// the factory's Go, which builds the app and which the daily scan reads
// pin file golang
toolchain go1.26.12

// go vet, gosec and go test walk ./...; some npm packages ship .go files.
ignore ./web/node_modules
