# Builds the guest test binaries with the current Xcode's clang.
#   make            armv7, against the patched iOS 9.3 SDK (see make-sdk.sh in
#                   HalfLife-iOS9 for the tbd fixes)
#   make ARCH=i386  i386, compiled by clang (which still targets i386) and
#                   linked by tools/i386-link.py, since Apple's ld no longer
#                   links i386; no SDK needed, Bridge32 binds imports by name
#   make ARCH=ppc   PowerPC, written in assembly (the Darwin ABI) and linked by
#                   tools/ppc-link.py; needs an LLVM with a PowerPC target

ARCH    ?= arm
SDK     ?= /Volumes/Crucial-2TB/Developer/HalfLife-iOS9/sdk/iPhoneOS9.3.sdk
CC      := xcrun clang

ifeq ($(ARCH),i386)
OUT     ?= ../../build/guest-i386
CFLAGS  := -arch i386 -target i386-apple-macos10.13 -mdynamic-no-pic -fno-asynchronous-unwind-tables \
           -fno-unwind-tables -O1 -Wall -Wno-unused-command-line-argument
LINK    := python3 ../../tools/i386-link.py
TESTS   := hello rbtree threads ipc stdio bench smc hostinfo order sse fault abi objcabi cxx classic libclassic.dylib objc objclegacy quickdraw atoms exports carbon forwarded coregraphics AppKitTest.app

.PHONY: all clean
all: $(addprefix $(OUT)/,$(TESTS))

# clang++ warns that libc++ no longer supports the target; the test uses none of it.
$(OUT)/cxx: cxx/cxx.cpp ../../tools/i386-link.py
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -std=c++17 -Wno-\#warnings -x c++ -c -o $@.o $<
	$(LINK) -o $@ $@.o

# Manual retain/release and the legacy runtime, which clang uses for i386.
$(OUT)/objc: objc/objc.m ../../tools/i386-link.py
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -fno-objc-arc -c -o $@.o $<
	$(LINK) -o $@ $@.o

$(OUT)/objclegacy: objclegacy/objclegacy.m ../../tools/i386-link.py
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -fno-objc-arc -c -o $@.o $<
	$(LINK) -o $@ $@.o

# A Mac app bundle, for tools/make-app.sh to wrap into the AppKit shell.
$(OUT)/AppKitTest.app: appkit/main.m appkit/prefix.h appkit/MainMenu.xib appkit/Info.plist ../../tools/i386-link.py
	@mkdir -p $@/Contents/MacOS $@/Contents/Resources
	$(CC) $(CFLAGS) -fno-objc-arc -Wno-deprecated-declarations -include appkit/prefix.h -c -o $(OUT)/AppKitTest.o $<
	$(LINK) -o $@/Contents/MacOS/AppKitTest $(OUT)/AppKitTest.o
	xcrun ibtool --compile $@/Contents/Resources/MainMenu.nib appkit/MainMenu.xib
	cp appkit/Info.plist $@/Contents/Info.plist

# Linked the way Mac OS X 10.4's ld did it.
$(OUT)/classic: classic/classic.c ../../tools/i386-link.py
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -c -o $@.o $<
	$(LINK) --classic --entry start -o $@ $@.o

$(OUT)/libclassic.dylib: classic/libclassic.c ../../tools/i386-link.py
	@mkdir -p $(OUT)
	$(CC) $(filter-out -mdynamic-no-pic,$(CFLAGS)) -fPIC -c -o $@.o $<
	$(LINK) --dylib -o $@ $@.o

.SECONDEXPANSION:
$(OUT)/%: $$*/$$*.c ../../tools/i386-link.py
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -c -o $@.o $<
	$(LINK) -o $@ $@.o

else ifeq ($(ARCH),ppc)
OUT     ?= ../../build/guest-ppc
LINK    := python3 ../../tools/ppc-link.py
TESTS   := hello network

.PHONY: all clean
all: $(addprefix $(OUT)/,$(TESTS))

# Assembly in the Darwin ABI, assembled by any LLVM with a PowerPC target (see
# tools/ppc-asm.py) and linked into a Mach-O by tools/ppc-link.py.
$(OUT)/%: ppc/%.s ../../tools/ppc-link.py
	@mkdir -p $(OUT)
	$(LINK) -o $@ $<

else
OUT     ?= ../../build/guest
# -marm: Xcode 27's linker writes an even LC_MAIN entry offset for Thumb code.
CFLAGS  := -arch armv7 -isysroot $(SDK) -miphoneos-version-min=9.0 -marm -O1 -Wall

TESTS   := hello cxx objc rbtree UIKitTest.app GLES1Test.app

.PHONY: all clean
all: $(addprefix $(OUT)/,$(TESTS))

$(OUT)/hello: hello/hello.c
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -o $@ $<

# No C++ standard library headers: the test only needs the runtime (libc++abi,
# re-exported by libc++) and links the libgcc helpers from libSystem.
$(OUT)/cxx: cxx/cxx.cpp
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -std=c++17 -o $@ $< -lc++

# Manual retain/release, as in iPhone OS 2-4 apps.
$(OUT)/objc: objc/objc.m
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -fno-objc-arc -o $@ $< -framework Foundation

# The libstdc++ tree helpers aren't in the SDK stubs; Bridge32 provides them.
RBTREE_SYMBOLS := __ZSt29_Rb_tree_insert_and_rebalancebPSt18_Rb_tree_node_baseS0_RS_ \
	__ZSt28_Rb_tree_rebalance_for_erasePSt18_Rb_tree_node_baseRS_ \
	__ZSt18_Rb_tree_incrementPSt18_Rb_tree_node_base __ZSt18_Rb_tree_decrementPSt18_Rb_tree_node_base
$(OUT)/rbtree: rbtree/rbtree.c
	@mkdir -p $(OUT)
	$(CC) $(CFLAGS) -o $@ $< $(foreach s,$(RBTREE_SYMBOLS),-Wl,-U,$(s))

# An app bundle, for tools/make-app.sh to wrap into the Catalyst shell.
$(OUT)/UIKitTest.app: uikit/main.m uikit/Info.plist
	@mkdir -p $@
	$(CC) $(CFLAGS) -fno-objc-arc -o $@/UIKitTest uikit/main.m -framework UIKit -framework Foundation -framework CoreGraphics
	cp uikit/Info.plist $@/Info.plist

$(OUT)/GLES1Test.app: gles1/main.m gles1/Info.plist
	@mkdir -p $@
	$(CC) $(CFLAGS) -fno-objc-arc -o $@/GLES1Test gles1/main.m -framework UIKit -framework Foundation \
		-framework OpenGLES -framework QuartzCore
	cp gles1/Info.plist $@/Info.plist

endif

clean:
	rm -rf $(OUT)
