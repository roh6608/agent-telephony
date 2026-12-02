# Build, test and benchmark agent telephony. Needs only Erlang/OTP (tested with 29; no rebar3).
# The pixi environment of this repo has Erlang: "pixi run make test", or put its bin on PATH.

ERL_BIN ?= $(shell dirname "$$(command -v erlc 2>/dev/null || echo .pixi/envs/default/bin/erlc)")
ERLC := $(ERL_BIN)/erlc
ERLC_FLAGS := +debug_info -Wall -Werror -I src

SOURCES := $(wildcard src/*.erl)
BEAMS := $(patsubst src/%.erl,ebin/%.beam,$(SOURCES))

.PHONY: all test bench dialyzer clean

all: $(BEAMS) ebin/telephony.app

ebin:
	mkdir -p ebin

ebin/%.beam: src/%.erl src/atel.hrl | ebin
	$(ERLC) $(ERLC_FLAGS) -o ebin $<

ebin/telephony.app: src/telephony.app.src | ebin
	cp $< $@

test: all
	mkdir -p _build/ct
	$(ERL_BIN)/ct_run -noshell -dir test -pa $(CURDIR)/ebin -logdir _build/ct -cover_stop false

bench: all
	mkdir -p _build/bench
	$(ERLC) $(ERLC_FLAGS) -o _build/bench bench/atel_bench.erl test/atel_test_node.erl
	$(ERL_BIN)/erl -noshell -pa ebin _build/bench -eval "atel_bench:main(), halt()."

dialyzer: all
	mkdir -p _build
	[ -f _build/atel.plt ] || $(ERL_BIN)/dialyzer --build_plt --apps erts kernel stdlib --output_plt _build/atel.plt || test -f _build/atel.plt
	$(ERL_BIN)/dialyzer --plt _build/atel.plt ebin

clean:
	rm -rf ebin _build
