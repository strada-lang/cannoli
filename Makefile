# Cannoli - Preforking Web Server & Framework for Strada
#
# Build: make
# Test:  make test
# Clean: make clean
#
# Requires Strada to be installed (run 'make install' in strada directory)

# ./configure writes config.mk (compiler, install prefix, the optional
# libraries found); without it, the libraries are detected on each run below.
-include config.mk

# Overridable: make STRADA=/path/to/strada (or set in the environment).
# STRADA_FLAGS defaults to the compiler's optimized build; for quick
# development builds use:  make STRADA_FLAGS="-O0 --no-lto"
STRADA ?= strada
STRADA_FLAGS ?=
ifndef CANNOLI_CONFIGURED
# crypt(3) for htpasswd files: libcrypt on Linux, part of libc on macOS
CRYPT_LIB := $(shell tools/have_lib.sh crypt)
# brotli compression (optional: libbrotlienc; gzip only without it)
BROTLI_LIB := $(shell tools/have_lib.sh brotlienc)
BROTLI_FLAGS := $(if $(BROTLI_LIB),-D CANNOLI_HAVE_BROTLI $(BROTLI_LIB))
# HTTP/2 (optional: nghttp2's headers and library). NGHTTP2_PREFIX=DIR for a
# copy outside the system paths (DIR/include, DIR/lib).
NGHTTP2_PREFIX ?=
NGHTTP2_INC := $(if $(NGHTTP2_PREFIX),-I $(NGHTTP2_PREFIX)/include)
NGHTTP2_LDIR := $(if $(NGHTTP2_PREFIX),-L $(NGHTTP2_PREFIX)/lib)
HAVE_NGHTTP2 := $(shell tools/have_header.sh nghttp2/nghttp2.h $(NGHTTP2_INC) && echo 1)
NGHTTP2_FLAGS := $(if $(HAVE_NGHTTP2),-D CANNOLI_HAVE_NGHTTP2 $(NGHTTP2_INC) $(NGHTTP2_LDIR) -l nghttp2)
# HTTP/3 (optional: ngtcp2 with its GnuTLS backend, nghttp3, GnuTLS).
# "make quic-deps" builds pinned static copies into build/quic, which is
# used when present; QUIC_PREFIX=DIR for another copy (DIR/include, DIR/lib).
QUIC_PREFIX ?= $(if $(wildcard build/quic/lib/libngtcp2.a),build/quic)
QUIC_INC := $(if $(QUIC_PREFIX),-I $(QUIC_PREFIX)/include)
QUIC_LDIR := $(if $(QUIC_PREFIX),-L $(QUIC_PREFIX)/lib)
HAVE_HTTP3 := $(shell tools/have_header.sh ngtcp2/ngtcp2_crypto_gnutls.h $(QUIC_INC) && tools/have_header.sh nghttp3/nghttp3.h $(QUIC_INC) && tools/have_header.sh gnutls/gnutls.h && echo 1)
HTTP3_FLAGS := $(if $(HAVE_HTTP3),-D CANNOLI_HAVE_HTTP3 $(QUIC_INC) $(QUIC_LDIR) -l ngtcp2_crypto_gnutls -l ngtcp2 -l nghttp3 -l gnutls)
endif
PREFIX ?= /usr/local

SRC_DIR := src
LIB_DIR := lib
BUILD_DIR := build

# Source files in order of dependency
# Note: cannoli_obj.strada must come before router.strada (router calls Cannoli::new)
# Note: compress.strada has 'package compress;' so must come LAST (affects subsequent code)
SOURCES := \
	$(SRC_DIR)/config.strada \
	$(SRC_DIR)/mime.strada \
	$(SRC_DIR)/session.strada \
	$(SRC_DIR)/template.strada \
	$(SRC_DIR)/validation.strada \
	$(SRC_DIR)/request.strada \
	$(SRC_DIR)/log.strada \
	$(SRC_DIR)/response.strada \
	$(SRC_DIR)/tls.strada \
	$(SRC_DIR)/websocket.strada \
	$(SRC_DIR)/cannoli_obj.strada \
	$(SRC_DIR)/router.strada \
	$(SRC_DIR)/static.strada \
	$(SRC_DIR)/edge.strada \
	$(SRC_DIR)/proxy.strada \
	$(SRC_DIR)/http2.strada \
	$(SRC_DIR)/http3.strada \
	$(SRC_DIR)/vmapp.strada \
	$(SRC_DIR)/server.strada \
	$(SRC_DIR)/fastcgi.strada \
	$(SRC_DIR)/cgi.strada \
	$(SRC_DIR)/app.strada \
	$(SRC_DIR)/main.strada \
	$(LIB_DIR)/compress.strada

# Combined source file
COMBINED := $(BUILD_DIR)/cannoli.strada

# Target binary
TARGET := cannoli

# Tools
TOOLS_DIR := tools
TOOLS := $(TOOLS_DIR)/cannoli-status

.PHONY: all clean distclean test examples tools quic-deps

all: $(TARGET)
	@echo ""
	@echo "✓ Built: ./$(TARGET)"
	@echo ""
	@echo "Run './$(TARGET) --help' for usage information"

# Create build directory
$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

# Combine all source files
$(COMBINED): $(SOURCES) | $(BUILD_DIR)
	@echo "Combining source files..."
	@cat $(SOURCES) > $(COMBINED)

# Build the binary using strada wrapper
$(TARGET): $(COMBINED) $(wildcard config.mk)
	@echo "Compiling..."
	@$(STRADA) $(STRADA_FLAGS) -lffi -lz $(CRYPT_LIB) $(BROTLI_FLAGS) $(NGHTTP2_FLAGS) $(HTTP3_FLAGS) $(COMBINED) -o $(TARGET)

# Run tests
test: $(TARGET)
	@chmod +x t/run_tests.sh build_test.sh
	@./t/run_tests.sh

# Build tools
tools: $(TOOLS)
	@echo ""
	@echo "✓ Tools built: $(TOOLS)"

$(TOOLS_DIR)/cannoli-status: $(TOOLS_DIR)/cannoli-status.strada
	@echo "Building cannoli-status..."
	@$(STRADA) $(STRADA_FLAGS) $< -o $@

# Clean build artifacts
# also forget ./configure's results
distclean: clean
	rm -f config.mk config.log

# HTTP/3 libraries (static, pinned versions) into build/quic; "make" then
# builds with HTTP/3.
quic-deps:
	@tools/build_quic.sh build/quic

clean:
	@# keeps build/quic (make quic-deps); rm -rf build/quic to rebuild it
	find $(BUILD_DIR) -mindepth 1 -maxdepth 1 ! -name quic -exec rm -rf {} + 2>/dev/null || true
	rm -f $(TARGET)
	rm -f $(TOOLS)
	rm -f /tmp/cannoli_*

# Install to $(PREFIX)/bin (./configure --prefix=DIR; default /usr/local)
install: $(TARGET)
	install -d $(DESTDIR)$(PREFIX)/bin
	install -m 755 $(TARGET) $(DESTDIR)$(PREFIX)/bin/

# Development: run with auto-reload
dev: $(TARGET)
	./$(TARGET) --dev

# Help
help:
	@echo "Cannoli - Preforking Web Server & Framework for Strada"
	@echo ""
	@echo "Targets:"
	@echo "  make          - Build the cannoli binary"
	@echo "  make tools    - Build admin tools (cannoli-status)"
	@echo "  make test     - Run the test suite"
	@echo "  make clean    - Remove build artifacts"
	@echo "  make install  - Install to \$(PREFIX)/bin"
	@echo "  make quic-deps - Build the HTTP/3 libraries into build/quic"
	@echo "  make distclean - clean, and remove ./configure's config.mk"
	@echo "  make dev      - Run in development mode"
	@echo ""
	@echo "Requires: Strada installed (strada command in PATH)"
	@echo ""
	@echo "After building, run: ./cannoli --help"
