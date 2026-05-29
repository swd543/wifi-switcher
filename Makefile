PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/sbin
BINARY ?= wifi-switcher
LABEL ?= com.local.wifi-switcher
APP_SUPPORT ?= /Library/Application Support/WifiSwitcher
CONFIG ?= $(APP_SUPPORT)/config.json
LAUNCHD_PLIST ?= /Library/LaunchDaemons/$(LABEL).plist

BUILD_BINARY := .build/release/$(BINARY)
SAMPLE_CONFIG := examples/config.json
PLIST_TEMPLATE := launchd/$(LABEL).plist

.PHONY: build config install uninstall clean reinstall status logs

build:
	swift build -c release

config:
	sudo mkdir -p "$(APP_SUPPORT)"
	@if [ ! -f "$(CONFIG)" ]; then \
		sudo install -m 644 "$(SAMPLE_CONFIG)" "$(CONFIG)"; \
		echo "Created config: $(CONFIG)"; \
	else \
		echo "Keeping existing config: $(CONFIG)"; \
	fi

install: build config
	sudo mkdir -p "$(BINDIR)"
	sudo install -m 755 "$(BUILD_BINARY)" "$(BINDIR)/$(BINARY)"
	sudo install -m 644 "$(PLIST_TEMPLATE)" "$(LAUNCHD_PLIST)"
	sudo chown root:wheel "$(LAUNCHD_PLIST)"
	sudo chmod 644 "$(LAUNCHD_PLIST)"
	@sudo launchctl bootout system "$(LAUNCHD_PLIST)" 2>/dev/null || true
	sudo launchctl bootstrap system "$(LAUNCHD_PLIST)"
	sudo launchctl enable system/$(LABEL)
	sudo launchctl kickstart -k system/$(LABEL)

uninstall:
	@sudo launchctl bootout system "$(LAUNCHD_PLIST)" 2>/dev/null || true
	sudo rm -f "$(LAUNCHD_PLIST)"
	sudo rm -f "$(BINDIR)/$(BINARY)"

clean:
	swift package clean
	rm -rf .build

reinstall: uninstall
	$(MAKE) install

status:
	sudo launchctl print system/$(LABEL)

logs:
	tail -f /var/log/wifi-switcher.log
