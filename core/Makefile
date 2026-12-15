# HACore build: native tests and the WebAssembly module for the web app.
#
#   make test        build and run the C test suite (needs gcc or clang)
#   make wasm        build a WebAssembly module (needs clang with wasm32 target,
#                    wasm-ld, and WASI_SYSROOT pointing at a wasi-sysroot); set WASM_OUT

CC      ?= cc
CFLAGS  ?= -std=gnu11 -O2 -Wall -Wextra -Wno-unused-parameter -Wno-sign-compare
INC      = -Isrc/include -Isrc -Isrc/rnnoise
RNN_SRC  = src/rnnoise/denoise.c src/rnnoise/kiss_fft.c src/rnnoise/pitch.c \
           src/rnnoise/celt_lpc.c src/rnnoise/rnn.c src/rnnoise/rnn_data.c
SRC      = src/ha_core.c $(RNN_SRC)

WASI_SYSROOT ?= $(HOME)/wasi-sysroot
WASI_RT      ?= $(dir $(WASI_SYSROOT))libclang_rt.builtins-wasm32.a
WASM_OUT     ?= build/ha_core.wasm
WASM_EXPORTS = ha_create ha_destroy ha_reset ha_process_buffers ha_buffer \
  ha_stage_set ha_stage_commit ha_latency_samples ha_denoise_available \
  ha_input_level_dbfs ha_output_level_dbfs ha_band_gain_db ha_band_level_db_spl \
  ha_speech_probability ha_limiter_active ha_replay ha_replay_stop \
  ha_replay_active ha_history_seconds ha_prescribe malloc free

.PHONY: test wasm clean

build/test_core: $(SRC) tests/test_core.c src/include/ha_core.h
	@mkdir -p build
	$(CC) $(CFLAGS) $(INC) -DNDEBUG $(SRC) tests/test_core.c -o $@ -lm

test: build/test_core
	./build/test_core

wasm: $(SRC) src/include/ha_core.h
	@mkdir -p $(dir $(WASM_OUT))
	clang --target=wasm32-wasi --sysroot=$(WASI_SYSROOT) -O3 -flto -std=gnu11 \
	  -mexec-model=reactor -nostartfiles $(INC) -DNDEBUG -Wno-unused-parameter \
	  $(SRC) -nodefaultlibs -lc $(WASI_RT) \
	  -Wl,--no-entry -Wl,--strip-all -Wl,--initial-memory=16777216 \
	  -Wl,--max-memory=67108864 -Wl,--allow-undefined \
	  $(addprefix -Wl$(comma)--export=,$(WASM_EXPORTS)) \
	  -o $(WASM_OUT)

comma := ,

clean:
	rm -rf build
