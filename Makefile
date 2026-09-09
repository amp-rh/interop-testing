.PHONY: build test lint vet cover ote-test clean

GO ?= go
BINARY := ote-plugin
BUILD_DIR := _output

build:
	$(GO) build -o $(BUILD_DIR)/$(BINARY) ./cmd/ote-plugin/

test:
	$(GO) test ./pkg/... -count=1 -v

lint: vet
	@echo "Lint checks passed"

vet:
	$(GO) vet ./...

cover:
	$(GO) test ./pkg/... -count=1 -coverprofile=$(BUILD_DIR)/coverage.out
	$(GO) tool cover -func=$(BUILD_DIR)/coverage.out

ote-test: build
	$(BUILD_DIR)/$(BINARY) list
	$(BUILD_DIR)/$(BINARY) info

clean:
	rm -rf $(BUILD_DIR)
