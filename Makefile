CINCH ?= cinch-seed
CINCH_BASE ?= /usr/share/cinch/stdlib
CINCH_CLANG ?= /usr/lib/llvm/23/bin/clang
ENTRY := packages/server/src/main.cinch
ACME_ENTRY := packages/acme/src/acme.cinch
OUT := beacon

ENV := CINCH_BASE=$(CINCH_BASE) CINCH_CLANG=$(CINCH_CLANG) CINCH_BASE_ARTIFACT=0

.PHONY: all debug check bench clean

all: $(OUT)

$(OUT): $(shell find packages -name '*.cinch')
	$(ENV) $(CINCH) build --opt-level 2 $(ENTRY) -o $(OUT)

debug:
	$(ENV) $(CINCH) build --opt-level 0 $(ENTRY) -o $(OUT)

check:
	$(ENV) $(CINCH) check --model-fail-on-capped $(ACME_ENTRY)
	$(ENV) $(CINCH) check --model-fail-on-capped $(ENTRY)

bench:
	./bench/h2-vs-caddy.sh

clean:
	rm -rf $(OUT) build
