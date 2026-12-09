# DOOM (2016) on Recomp-Framework (framework/, a git submodule): static recompilation to native arm64 macOS.
#   make gen gen-dll gen-bink   translate DOOMx64vk.exe, superscriptx64.dll and bink2w64.dll
#   make -j8 boot               build the runtime + translated game
#   make app                    build/DOOM.app (RENDERER=metal: build-metal/DOOM.app, with its shaders)
#   make kosmickrisp            build the Vulkan driver from Mesa (with the framework's patches)
#   make steam-play             register the app with NightSight Recomp (NSR), the Steam Play tool (needs NotProton)
FW        = framework
PYTHON    = .venv/bin/python
BUILD     = build
GAME_EXE ?= orig.exe
APP_NAME  = DOOM
BUNDLE_ID = com.nightsightproductions.doom-recomp
APP_CATEGORY = public.app-category.action-games
GAME_SRC  = src/game.c src/native_idtech.c src/cloud_doom.c

# The edition of the game: the Steam and GOG releases of DOOMx64vk.exe are different builds of the same code,
# so the native replacements and instruction patches sit at different addresses (the two DLLs are identical).
# Detected from the exe's SHA-256 (scripts/build.sh and setup/macos/Installer.swift check the same hashes);
# EDITION=steam or EDITION=gog overrides.
SHA_STEAM = 3d8b4393649f80bdae85c19ae2c985c45ec9ac54f74ab04a18816e30ead63c21
SHA_GOG   = a32df8ffa042090f14fe0a200f1c5d7dddf9c947fac223916c252f826f1ecf11
ifndef EDITION
EDITION := $(shell sha=$$(shasum -a 256 "$(GAME_EXE)" 2>/dev/null | cut -d' ' -f1); \
             if [ "$$sha" = $(SHA_STEAM) ]; then echo steam; elif [ "$$sha" = $(SHA_GOG) ]; then echo gog; else echo unknown; fi)
endif
ifeq ($(EDITION),gog)
NATIVE    = tools/native_gog.txt
PATCHES   = tools/patches_gog.txt
else
NATIVE    = tools/native.txt
PATCHES   = tools/patches.txt
endif
# the game's DLLs that contain code, translated as modules (rules below)
EXTRA_LIBS_FORCE = $(BUILD)/libsuperscriptx64.a $(BUILD)/libbink2w64.a

# RENDERER=metal builds build-metal/boot on the native Metal renderer (src/render): the game's Vulkan calls run on
# Metal 3 / Metal 4, with no Vulkan loader or driver (any Vulkan command without a native logs once, rn_trap.c).
# RENDERER=vulkan (the default) runs them on KosmicKrisp. The translated code (gen/) is the same for both.
RENDERER ?= vulkan
ifeq ($(RENDERER),metal)
BUILD     = build-metal
EXTRA_LIBS_FORCE += $(BUILD)/librender.a
endif

include $(FW)/recomp.mk
ifeq ($(RENDERER),metal)
FW_RT_C := $(filter-out vulkan.c,$(FW_RT_C))
LDFLAGS += -framework CoreImage -framework ImageIO
RENDER_SRC = $(wildcard src/render/*.m) $(wildcard src/render/*.c)
RENDER_OBJ = $(patsubst %,$(BUILD)/render/%.o,$(notdir $(RENDER_SRC)))
RENDER_HDR = $(wildcard src/render/*.h) $(FW_HDR)
RENDER_CFLAGS = $(CFLAGS) -O2 -Isrc/render -Wall -Wno-unused-function -Wno-unused-variable -Wno-unused-but-set-variable \
                -Werror=implicit-function-declaration
$(BUILD)/render/%.m.o: src/render/%.m $(RENDER_HDR)
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -fobjc-arc -c $< -o $@
$(BUILD)/render/%.c.o: src/render/%.c $(RENDER_HDR)
	@mkdir -p $(dir $@)
	$(CC) $(RENDER_CFLAGS) -c $< -o $@
$(BUILD)/librender.a: $(RENDER_OBJ)
	rm -f $@; ar rcs $@ $^
render: $(BUILD)/librender.a
.PHONY: render

# Shaders: a run with RT_RN_SHADER_DUMP=1 collects the engine's SPIR-V (or the capture run, scripts/build.sh:
# RT_RN_SHADER_CAPTURE=<folder>); `make RENDERER=metal shaders` converts it to Metal source in
# build-metal/shaders/source (tools/shaders.py), which the app compiles when it starts. SPIRV-Cross's command line
# tool is built from the framework's copy (framework/third_party/spirv-cross) with clang++ alone, so the build needs
# nothing beyond Apple's Command Line Tools.
SPIRV_DIR ?= $(HOME)/Library/Caches/DOOM-recomp-metal/spirv
SPIRV_CROSS ?= $(BUILD)/spirv-cross/spirv-cross
SPIRV_CROSS_SRC = main spirv_cfg spirv_cpp spirv_cross spirv_cross_parsed_ir spirv_cross_util spirv_glsl spirv_hlsl \
                  spirv_msl spirv_parser spirv_reflect
$(BUILD)/spirv-cross/spirv-cross:
	@[ -f $(FW)/third_party/spirv-cross/spirv_msl.cpp ] || git -C $(FW) submodule update --init third_party/spirv-cross
	@mkdir -p $(dir $@)
	xcrun clang++ -std=c++11 -O2 -I$(FW)/third_party/spirv-cross \
	    $(foreach f,$(SPIRV_CROSS_SRC),$(FW)/third_party/spirv-cross/$(f).cpp) -o $@
shaders: $(SPIRV_CROSS)
	$(PYTHON) -I tools/shaders.py $(SPIRV_DIR) $(BUILD)/shaders --source --spirv-cross $(SPIRV_CROSS)
.PHONY: shaders
# The app carries the Metal source in Contents/Resources/shaders_msl (rn_pipeline.m looks there first) and no Vulkan
# driver; a cold start compiles it once (about a second), macOS keeps the result.
# It also carries the converter (shaders.py and SPIRV-Cross) in Contents/Resources/shadertools, for a shader the
# engine creates after the capture run (rn_shader_late, rn_pipeline.m): an app moved away from its source tree
# still converts it.
APP_FLAGS += --no-vulkan --resource $(BUILD)/shaders/source=shaders_msl --resource $(BUILD)/shadertools=shadertools
app: $(BUILD)/shaders/source/manifest.txt $(BUILD)/shadertools/spirv-cross $(BUILD)/shadertools/shaders.py
$(BUILD)/shadertools/spirv-cross: $(SPIRV_CROSS)
	@mkdir -p $(dir $@)
	cp $< $@
$(BUILD)/shadertools/shaders.py: tools/shaders.py
	@mkdir -p $(dir $@)
	cp $< $@
$(BUILD)/shaders/source/manifest.txt:
	@echo "no Metal shaders in $(BUILD)/shaders/source: collect them (RT_RN_SHADER_DUMP=1) and run make RENDERER=metal shaders" >&2; exit 1
endif
# The game synchronizes its threads through integer flags and locks, so float and vector accesses don't need
# x86 ordering (see the framework README, "Memory ordering")
GEN_CFLAGS += -DRT_RELAX_FP

# Translating with another edition's addresses would replace the wrong functions: refuse an unknown exe.
gen: check-edition
check-edition:
	@case "$(EDITION)" in steam|gog) echo "$(GAME_EXE): $(EDITION) release" ;; \
	  *) echo "error: $(GAME_EXE) is neither the supported Steam nor the GOG release of DOOMx64vk.exe" >&2; exit 1 ;; esac
.PHONY: check-edition
# src/game.c knows the edition (the GOG release has no Steam account to talk to); a stamp per edition
# rebuilds it when the edition changes.
ifeq ($(EDITION),gog)
CFLAGS += -DDOOM_EDITION_GOG
endif
$(BUILD)/edition.$(EDITION):
	@mkdir -p $(BUILD); rm -f $(BUILD)/edition.*; touch $@
$(BUILD)/game/src/game.o: $(BUILD)/edition.$(EDITION)

# Both DLLs prefer 0x180000000, where arm64 macOS maps its shared cache, so they are translated rebased into the
# framework's DLL range (0x160000000-0x164000000).
# superscriptx64.dll (the script VM); orig_superscript.dll links to the game's copy, like orig.exe
SUPERSCRIPT_DLL ?= orig_superscript.dll
$(eval $(call MODULE_RULES,superscriptx64,$(SUPERSCRIPT_DLL),gen_superscript,--rebase 160000000,))
# RAD Bink 2 (bink2w64.dll): rebased to 0x162000000, after superscriptx64.
# It only synchronizes through kernel objects, so it needs no TSO ordering.
BINK_DLL ?= orig_bink.dll
$(eval $(call MODULE_RULES,bink2w64,$(BINK_DLL),gen_bink,--rebase 162000000 --no-abi-trim,-DRT_TSO=0))

gen-dll: gen-superscriptx64
gen-bink: gen-bink2w64
.PHONY: gen-dll gen-bink

# Steam Play: Play on DOOM's own Steam entry starts the app (framework/tools/nsr.py, NightSight Recomp)
APP_PATH ?= $(CURDIR)/$(BUILD)/$(APP_NAME).app
steam-play:
	python3 $(FW)/tools/nsr.py install
	python3 $(FW)/tools/nsr.py add --appid 379720 --app "$(APP_PATH)" --pass-paths --exe 'doomx64*.exe' \
	    --force-exe DOOMx64vk.exe --name DOOM
.PHONY: steam-play
