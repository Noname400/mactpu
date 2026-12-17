SWIFTC = xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET)
CC = xcrun clang
SIGN_IDENTITY ?= Apple Development
SIGN = codesign --force --options runtime --timestamp=none --sign "$(SIGN_IDENTITY)"
export MACOSX_DEPLOYMENT_TARGET = 14.0

APP = .build/mactpu.app
GUI = $(APP)/Contents/MacOS/mactpu
.PHONY: all test run clean app tui install-turbo
all: app .build/mactpu

app: $(GUI) .build/mactpu-turbo

.build/mactpu-turbo: peer.c peer.h turbo.c turbo.h turbo-helper.c smc.c smc.h Makefile | .build
	$(CC) -Wall -Wextra -Werror -O2 -DTURBO_HELPER turbo-helper.c turbo.c smc.c peer.c -framework Security -framework CoreFoundation -framework IOKit -o $@
	$(SIGN) --identifier local.mactpu.turbo $@

.build/turbo-test: turbo-test.c turbo.c turbo.h | .build
	$(CC) -Wall -Wextra -Werror turbo-test.c turbo.c -o $@

install-turbo: .build/mactpu-turbo.pkg
	sudo /usr/sbin/installer -pkg $< -target /
	cmp .build/mactpu-turbo /Library/PrivilegedHelperTools/local.mactpu.turbo

.build/mactpu-turbo.pkg: .build/mactpu-turbo Makefile installer/preinstall installer/postinstall
	@set -eu; stage=$$(mktemp -d .build/turbo-pkg.XXXXXX); trap 'rm -rf "$$stage"' EXIT; \
	/usr/bin/install -m 755 $< "$$stage/local.mactpu.turbo"; \
	chmod 1755 "$$stage"; \
	xattr -c "$$stage/local.mactpu.turbo"; \
	pkgbuild --root "$$stage" --ownership recommended --identifier local.mactpu.turbo \
	  --scripts installer --version 3.1 --install-location /Library/PrivilegedHelperTools $@

.build/mactpu-remove.pkg: installer/preinstall uninstaller/postinstall Makefile | .build
	@set -eu; stage=$$(mktemp -d .build/remove-pkg.XXXXXX); trap 'rm -rf "$$stage"' EXIT; \
	/usr/bin/install -m 755 installer/preinstall uninstaller/postinstall "$$stage/"; \
	pkgbuild --nopayload --scripts "$$stage" --identifier local.mactpu.remove --version 3.1 $@

.build/peer.o: peer.c peer.h | .build
	$(CC) -Wall -Wextra -Werror -O2 -c peer.c -o $@

.build/peer-test: peer-test.c .build/peer.o Makefile
	$(CC) -Wall -Wextra -Werror peer-test.c .build/peer.o -framework Security -framework CoreFoundation -o $@
	$(SIGN) --identifier local.mactpu.peer-test $@

.build/control.o: control.c smc.h peer.h | .build
	$(CC) -Wall -Wextra -Werror -O2 -c control.c -o $@

$(GUI): Native.swift Turbo.swift App.swift Policy.swift Icons.swift Info.plist smc.h .build/smc.o .build/control.o .build/peer.o .build/mactpu-turbo.pkg .build/mactpu-remove.pkg Makefile
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	mkdir -p .build/icons/AppIcon.iconset
	xcrun swift Icons.swift .build/icons
	iconutil -c icns .build/icons/AppIcon.iconset -o $(APP)/Contents/Resources/AppIcon.icns
	cp .build/icons/FanTemplate*.png $(APP)/Contents/Resources/
	cp .build/mactpu-turbo.pkg .build/mactpu-remove.pkg $(APP)/Contents/Resources/
	cp Info.plist $(APP)/Contents/
	$(SWIFTC) -D NATIVE -O -import-objc-header smc.h Native.swift Turbo.swift App.swift Policy.swift .build/smc.o .build/control.o .build/peer.o -framework Security -framework IOKit -o $@
	$(SIGN) $(APP)
	codesign --verify --strict $(APP)

.build:
	mkdir -p $@

.build/smc.o: smc.c smc.h Makefile | .build
	$(CC) -std=c11 -Wall -Wextra -Werror -O2 -c $< -o $@

.build/mactpu: App.swift Policy.swift smc.h .build/smc.o
	$(SWIFTC) -O -import-objc-header smc.h App.swift Policy.swift .build/smc.o -framework IOKit -o $@

.build/tests: tests.swift Policy.swift Makefile | .build
	$(SWIFTC) Policy.swift tests.swift -o $@

# No SMC, control or peer objects: session tests link only the fake transport.
.build/session-tests: session-tests.swift Turbo.swift Policy.swift App.swift Makefile | .build
	$(SWIFTC) -D NATIVE session-tests.swift Turbo.swift Policy.swift App.swift -o $@

test: .build/tests .build/mactpu app .build/turbo-test .build/peer-test .build/session-tests
	.build/peer-test
	.build/tests
	.build/session-tests
	.build/turbo-test
	.build/mactpu-turbo --supports-quiet
	.build/mactpu-turbo --probe
	python3 smoke.py
	MACTPU_TEST_APP="$(APP)" python3 native-test.py

run: app
	open $(APP)

tui: .build/mactpu
	.build/mactpu

clean:
	rm -rf .build
