.PHONY: app test clean

app:
	swift build -c release
	mkdir -p build/MacUnlock.app/Contents/MacOS
	cp .build/release/MacUnlock build/MacUnlock.app/Contents/MacOS/MacUnlock
	cp AppInfo.plist build/MacUnlock.app/Contents/Info.plist
	codesign --force --deep --sign - build/MacUnlock.app

test:
	swift test

clean:
	rm -rf .build build
