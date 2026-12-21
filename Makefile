APP := build/DisplayControl.app
EXECUTABLE := $(APP)/Contents/MacOS/DisplayControl
SOURCES := $(wildcard Sources/*.swift)
ARCH := $(shell uname -m)

.PHONY: all run
.DELETE_ON_ERROR:
all: $(EXECUTABLE)

$(EXECUTABLE): $(SOURCES) Resources/Info.plist Makefile
	mkdir -p "$(APP)/Contents/MacOS" build/ModuleCache
	cp Resources/Info.plist "$(APP)/Contents/Info.plist"
	xcrun swiftc -swift-version 6 -target $(ARCH)-apple-macosx14.0 -O \
		-module-cache-path build/ModuleCache $(SOURCES) -o build/DisplayControl
	mv build/DisplayControl "$@"
	codesign --force --sign - "$(APP)"
	touch "$@"

run: all
	open "$(APP)"

.PHONY: test
test: build/StabilityChecks
	./build/StabilityChecks

build/StabilityChecks: $(filter-out Sources/main.swift,$(SOURCES)) Tests/StabilityChecks.swift Makefile
	mkdir -p build/ModuleCache
	xcrun swiftc -swift-version 6 -warnings-as-errors -target $(ARCH)-apple-macosx14.0 -O \
		-module-cache-path build/ModuleCache $(filter %.swift,$^) -o $@
