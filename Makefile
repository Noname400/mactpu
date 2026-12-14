SWIFTC = xcrun swiftc
CC = xcrun clang
export MACOSX_DEPLOYMENT_TARGET = 14.0

APP = .build/mactpu.app
GUI = $(APP)/Contents/MacOS/mactpu
.PHONY: all test run clean app tui
all: app .build/mactpu

app: $(GUI)

$(GUI): Native.swift App.swift Policy.swift Info.plist smc.h .build/smc.o Makefile
	mkdir -p $(APP)/Contents/MacOS
	cp Info.plist $(APP)/Contents/
	$(SWIFTC) -D NATIVE -O -import-objc-header smc.h Native.swift App.swift Policy.swift .build/smc.o -framework IOKit -o $@
	codesign --force --sign - $(APP)
	codesign --verify --strict $(APP)

.build:
	mkdir -p $@

.build/smc.o: smc.c smc.h Makefile | .build
	$(CC) -std=c11 -Wall -Wextra -Werror -O2 -c $< -o $@

.build/mactpu: App.swift Policy.swift smc.h .build/smc.o
	$(SWIFTC) -O -import-objc-header smc.h App.swift Policy.swift .build/smc.o -framework IOKit -o $@

.build/tests: tests.swift Policy.swift | .build
	$(SWIFTC) Policy.swift tests.swift -o $@

test: .build/tests .build/mactpu app
	.build/tests
	python3 smoke.py
	python3 native-test.py

run: app
	open $(APP)

tui: .build/mactpu
	.build/mactpu

clean:
	rm -rf .build
